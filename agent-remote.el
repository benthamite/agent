;;; agent-remote.el --- Control AI sessions from a phone -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; Author: Pablo Stafforini
;; URL: https://github.com/benthamite/agent
;; Version: 0.1
;; Package-Requires: ((emacs "30.0"))

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A small HTTP server that lets a phone watch and unblock the running
;; AI sessions.  `agent-remote-mode' serves a touch-friendly page and a
;; JSON API on the machine's Tailscale address: the page lists every
;; session with its state and account, shows a session's recent
;; output and, on request, its past conversation from the session's
;; transcript, sends typed replies, images and single keys to it, restarts it
;; under another account when it has run out of usage, starts a new
;; session in any folder it lets the phone browse to, snoozes it and exits it.
;; Because it drives the session buffers themselves, it reaches Claude and Codex
;; sessions under every account alike.
;;
;; Only the private HTTPS proxy reaches the loopback listener.  Verify
;; each installation and separate notifications from interactive work.

;;; Code:

(require 'agent)
(require 'agent-report)
(require 'iso8601)
(require 'emacs-mobile-bridge)
(require 'emacs-mobile-access)
(require 'url-util)

;;;; Forward declarations

(defvar agent-claude--status-data)
(defvar codex--app-server-service-tier)
(defvar eat-terminal)
(defvar agent-log-redact-enabled)
(declare-function agent-log-redact-text "agent-log-redact" (text))
(declare-function eat-term-size "eat" (terminal))

;;;; User options

(defgroup agent-remote nil
  "Control AI sessions from a phone over Tailscale."
  :group 'agent)

(defcustom agent-remote-origin nil
  "Dedicated private HTTPS origin for the Android app, without a slash."
  :type '(choice (const nil) string)
  :group 'agent-remote)

(defcustom agent-remote-host nil
  "Address the phone uses to reach the remote-control server.
When nil, use this machine's Tailscale IPv4 address as reported by
`agent-remote-tailscale-program'.  Requests must name this address in
their Host header."
  :type '(choice (const :tag "Tailscale address" nil) string)
  :group 'agent-remote)

(defcustom agent-remote-listen-address "0.0.0.0"
  "Legacy setting.  The private proxy listener always binds to loopback."
  :type 'string
  :group 'agent-remote)

(defcustom agent-remote-allowed-networks '("100.64.0.0/10")
  "IPv4 networks, in CIDR notation, whose connections the server accepts.
The default is the range Tailscale assigns to tailnet devices.
Connections from any other address are closed without a response."
  :type '(repeat string)
  :group 'agent-remote)

(defcustom agent-remote-port 8787
  "TCP port the remote-control server listens on."
  :type 'natnum
  :group 'agent-remote)

(defcustom agent-remote-tailscale-program
  (or (executable-find "tailscale")
      "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
  "Tailscale command-line program used to look up this machine's address."
  :type 'file
  :group 'agent-remote)

(defcustom agent-remote-output-lines 300
  "Maximum number of trailing lines of session output sent to the phone."
  :type 'natnum
  :group 'agent-remote)

(defcustom agent-remote-new-session-directory "~/"
  "Folder the new-session sheet starts in when opened from the session list.
Opened from a session, the sheet starts in that session's folder."
  :type 'directory
  :group 'agent-remote)

(defcustom agent-remote-folder-bookmarks nil
  "Folders the new-session sheet offers as bookmarks, besides its own.
Each is a directory name.  Folders bookmarked from the phone, by a long
press on a folder, are kept in `agent-remote-bookmarks-file' and follow
these; the phone can remove those but not these."
  :type '(repeat directory)
  :group 'agent-remote)

(defcustom agent-remote-bookmarks-file
  (locate-user-emacs-file "agent-remote-bookmarks.eld")
  "File keeping the folders bookmarked from the phone, as a list of names."
  :type 'file
  :group 'agent-remote)

(defcustom agent-remote-notify-file
  (locate-user-emacs-file "agent-remote-notify.eld")
  "File keeping which sessions notify the phone.
See `agent-remote--notify-choice' for its contents."
  :type 'file
  :group 'agent-remote)

(defcustom agent-remote-history-bytes (* 4 1024 1024)
  "Most bytes of a session's transcript that one history request reads.
A request runs on Emacs's main thread, at roughly 12 ms per MiB, so
this bounds how long it can hold Emacs up.  Most of a transcript is not
conversation: expect 2 to 15 KiB of text per MiB read."
  :type 'natnum
  :group 'agent-remote)

;;;; Internal state

(defconst agent-remote--attachment-limit (* 16 1024 1024)
  "Most characters of base64 one image attachment may take.
The page shrinks images well below this before sending them.")

(defconst agent-remote--package-directory
  (file-name-directory
   (file-truename
    (concat (file-name-sans-extension (or load-file-name buffer-file-name))
            ".el")))
  "Absolute path to the source checkout holding this library.
Resolved through the `.el' file because Elpaca's build directory holds
only the Lisp files, not the bundled `etc/' directory.")

(defconst agent-remote--page-file
  (expand-file-name "etc/agent-remote.html" agent-remote--package-directory)
  "Absolute path to the bundled phone page.")

(defconst agent-remote--library-hash
  (with-temp-buffer
    (insert-file-contents
     (expand-file-name "agent-remote.el" agent-remote--package-directory))
    (secure-hash 'md5 (current-buffer)))
  "MD5 of this library's source as it stood when the library was loaded.
Part of `agent-remote--version': the API's shape is whatever was
loaded, whatever the file now says.")

(defvar agent-remote--page-hash nil
  "Cache of the page file's MD5, as (MODIFICATION-TIME . HASH).")

(defconst agent-remote--version-placeholder "__AGENT_REMOTE_VERSION__"
  "Text in the page that serving it replaces with `agent-remote--version'.")

(defconst agent-remote--backlog 128
  "How many connections may wait for the server to accept them.
Emacs's default is 5.  On 12 Dec 2026 phone connections were held
before Emacs could accept them, filling those 5 slots, and the kernel
then refused every new connection, the phone's included, until the
held ones were released minutes later.  What held them was not
established; a larger backlog keeps a few held connections from
locking the phone out, without removing their cause.")

(defconst agent-remote--idle-timeout 330
  "Seconds a connection may stay open with no request before it is closed.
The phone keeps an unused connection for five minutes, so it normally
closes first; a server that closed first could do so just as the phone
sent its next request.")

(defvar agent-remote--server nil
  "The listening server process, or nil when the server is stopped.")

(defconst agent-remote--notification-limit 50
  "Most notifications kept for the phone to fetch.")

(defconst agent-remote--notification-wait 45
  "Seconds a request for notifications waits for one before answering.
The phone app asks again at once, so a request is always waiting; it
must answer before the app's own read timeout, 90 seconds.")

(defvar agent-remote--notifications nil
  "Notifications kept for the phone, newest first.
Each is a plist with `:seq', `:time', `:id', `:name', `:title',
`:message' and `:blocking'.")

(defvar agent-remote--notification-seq 0
  "Sequence number of the latest notification recorded.")

(defvar agent-remote--notification-epoch
  (format "%x" (truncate (float-time)))
  "Stamp of this Emacs's notification numbering.
The phone sends back the stamp with the last number it has seen, so
that numbers from an earlier Emacs are not mistaken for this one's.")

(defvar agent-remote--notification-waiters nil
  "Functions answering requests that wait for a notification.
Each is called once, with no arguments, when a notification arrives,
when its request's wait runs out, or when the server stops.")

;;;; Server lifecycle

;;;###autoload
(define-minor-mode agent-remote-mode
  "Serve the phone control page for AI sessions over Tailscale.
Use `agent-remote-origin' through a private proxy to `agent-remote-port'."
  :global t
  :group 'agent-remote
  (if agent-remote-mode
      (condition-case err
          (progn
            (agent-remote--start)
            (add-hook 'agent-notify-functions
                      #'agent-remote--record-notification)
            (agent-remote--warn-about-app-nap))
        (error
         (setq agent-remote-mode nil)
         (signal (car err) (cdr err))))
    (remove-hook 'agent-notify-functions #'agent-remote--record-notification)
    (agent-remote--stop)))

;;;; App Nap

(defun agent-remote--warn-about-app-nap ()
  "Warn when macOS App Nap may throttle this Emacs behind a locked screen.
A locked screen hides every Emacs window, so App Nap lowers Emacs to
background priority about a minute later, and the page's requests
then take seconds and time out until the screen is unlocked."
  (when-let* ((bundle (agent-remote--bundle-id))
              ((not (agent-remote--app-nap-disabled-p bundle))))
    (display-warning
     'agent-remote
     "App Nap will slow this Emacs while the screen is locked, and the phone page will time out; run `M-x agent-remote-disable-app-nap' and restart Emacs"
     :warning)))

(defun agent-remote--bundle-id ()
  "Return the bundle identifier of the macOS app running Emacs, or nil.
Nil outside macOS and for an Emacs not run from an application bundle."
  (let ((info (expand-file-name "../Info" invocation-directory)))
    (when (and (eq system-type 'darwin)
               (file-exists-p (concat info ".plist")))
      (agent-remote--defaults "read" info "CFBundleIdentifier"))))

(defun agent-remote--app-nap-disabled-p (bundle)
  "Return non-nil when App Nap is turned off for the app BUNDLE names."
  (equal (agent-remote--defaults "read" bundle "NSAppSleepDisabled") "1"))

(defun agent-remote--defaults (&rest args)
  "Run the macOS `defaults' program with ARGS and return its first line.
Return nil when it fails, as it does for a key that is not set."
  (with-temp-buffer
    (when (eql 0 (apply #'call-process "defaults" nil '(t nil) nil args))
      (car (split-string (buffer-string) "\n" t)))))

;;;###autoload
(defun agent-remote-disable-app-nap ()
  "Keep macOS App Nap from throttling Emacs while the screen is locked.
Write the NSAppSleepDisabled default for the app running Emacs.  Emacs
reads it at launch, so it takes effect once Emacs is restarted."
  (interactive)
  (let ((bundle (or (agent-remote--bundle-id)
                    (user-error "This Emacs is not a macOS application"))))
    (agent-remote--defaults "write" bundle "NSAppSleepDisabled" "-bool" "YES")
    (unless (agent-remote--app-nap-disabled-p bundle)
      (user-error "Could not write the NSAppSleepDisabled default for %s"
                  bundle))
    (message "App Nap is off for %s once Emacs is restarted" bundle)))

(defun agent-remote--start ()
  "Start the private proxy target and retire any previous listener."
  (agent-remote--stop)
  (require 'emacs-mobile-access)
  (unless (and (stringp agent-remote-origin)
               (string-match-p "\\`https://[a-z0-9.-]+\\(?::[0-9]+\\)?\\'" agent-remote-origin))
    (user-error "Configure a private HTTPS origin for Agents"))
  (setq agent-remote--server
        (emacs-mobile-bridge-start
         "agent-remote" agent-remote-port
         (lambda (peer) (equal (seq-take peer 4) [127 0 0 1]))
         #'agent-remote--private :host "127.0.0.1" :backlog agent-remote--backlog
         :limit (* 32 1024 1024) :idle agent-remote--idle-timeout
         :headers #'agent-remote--headers))
  (process-put agent-remote--server :authority (substring agent-remote-origin 8)))

(defvar agent-remote--references (make-hash-table :test #'equal))
(defvar-local agent-remote--instance nil)

(defun agent-remote--instance (buffer)
  "Return a handle bound to BUFFER and its current session."
  (with-current-buffer buffer
    (let ((identity (list (agent--session-identity buffer)
                          (get-buffer-process buffer)
                          (agent--session-account-name buffer)
                          default-directory)))
      (unless (and agent-remote--instance
                   (equal identity (cdr agent-remote--instance)))
        (setq agent-remote--instance
              (cons (emacs-mobile-access--random) identity)))
      (car agent-remote--instance))))

(defun agent-remote--private (request)
  "Admit REQUEST from the private proxy, then verify the app."
  (let* ((headers (plist-get request :headers))
         (peer (cdr (assoc "x-forwarded-for" headers))))
    (if (and (equal (cdr (assoc "x-forwarded-proto" headers)) "https")
             (stringp peer)
             (or (member (concat peer "/128") agent-remote-allowed-networks)
                 (and (string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)\\{3\\}\\'" peer)
                      (agent-remote--peer-allowed-p
                       (vconcat (mapcar #'string-to-number (split-string peer "\\.")) [0])))))
        (emacs-mobile-access-dispatch
         "Agents" agent-remote-origin request
         (lambda () (emacs-mobile-access-page (agent-remote--page)))
         #'agent-remote--authorized)
      (emacs-mobile-access--denied))))

(defun agent-remote--alert (event record)
  "Build a generic alert for EVENT with a short-lived link for RECORD."
  (let ((buffer (and (plist-get event :id) (get-buffer (plist-get event :id)))))
    (list :seq (plist-get event :seq) :time (plist-get event :time)
          :title "Agents" :message "A session needs attention"
          :id (and buffer
                   (emacs-mobile-access--issue
                    agent-remote--references
                    (list (alist-get 'id record) buffer (agent-remote--instance buffer))
                    600)))))

(defun agent-remote--alerts (request)
  "Deliver only generic alerts to the background service for REQUEST."
  (let* ((record (plist-get request :enrollment))
         (response (agent-remote--notifications-response request))
         (clean (lambda (reply)
                  (let ((data (json-parse-string (nth 2 reply) :object-type 'plist)))
                    (agent-remote--json
                     (list :epoch (plist-get data :epoch) :last (plist-get data :last)
                           :notifications
                           (vconcat (mapcar (lambda (event) (agent-remote--alert event record))
                                            (plist-get data :notifications)))))))))
    (if (eq (car response) :defer)
        (list :defer (lambda (done)
                       (funcall (cadr response)
                                (lambda (r) (funcall done (funcall clean r))))))
      (funcall clean response))))

(defun agent-remote--resolve (request)
  "Resolve an unexpired navigation reference for REQUEST."
  (pcase-let ((`(,owner ,buffer ,instance)
               (emacs-mobile-access--take agent-remote--references
                                          (agent-remote--query-param request "ref"))))
    (unless (and (equal owner (alist-get 'id (plist-get request :enrollment)))
                 (buffer-live-p buffer) (equal instance (agent-remote--instance buffer)))
      (user-error "Alert expired. Select the session from the list"))
    (agent-remote--json (list :id (buffer-name buffer) :name (agent-display-name buffer)))))

(defun agent-remote--clean (value)
  "Redact all string fields in the live display VALUE."
  (let ((redactor (or (agent-remote--redactor)
                      (user-error "Enable agent-log redaction to view the session"))))
    (cl-labels ((clean (x)
                  (cond ((stringp x) (funcall redactor x))
                        ((vectorp x) (vconcat (mapcar #'clean x)))
                        ((consp x) (mapcar #'clean x))
                        (t x))))
      (clean value))))

(defun agent-remote--input (buffer)
  "Return a known input target in BUFFER or stop for desktop review."
  (let ((backend (agent--detect-backend buffer)))
    (unless (or (eq backend 'claude-code)
                (and (eq backend 'codex) (boundp 'codex-terminal-backend)
                     (eq 'app-server (buffer-local-value 'codex-terminal-backend buffer))
                     (not (agent-session-terminal-p buffer))))
      (user-error "This backend cannot verify permission dialogs. Use Emacs"))
    (let ((input (run-hook-with-args-until-success
                  'agent-session-input-state-functions buffer)))
      (unless (or (plist-get input :box) (plist-get input :dialog))
        (user-error "Cannot verify the current prompt. Refresh"))
      input)))

(defun agent-remote--review (request path args buffer)
  "Review REQUEST to PATH with ARGS and the state of BUFFER."
  (let* ((id (and buffer (agent-remote--instance buffer)))
         (backend (and buffer (agent--detect-backend buffer)))
         (target (and buffer
                      (format "%s\n%s · %s\n%s" (buffer-name buffer) backend
                              (agent--session-account-name buffer)
                              (buffer-local-value 'default-directory buffer))))
         (effect
          (pcase path
            ("/api/new"
             (let* ((file-name-handler-alist nil)
                    (dir (file-truename (agent-remote--directory (alist-get 'directory args))))
                    (name (intern-soft (alist-get 'backend args)))
                    (selection (alist-get 'account args))
                    (account (if selection (agent--selected-account name selection)
                               (agent-account-resolve name nil dir))))
               (unless (assq name agent-backends) (user-error "Unknown backend"))
               (setf (alist-get 'directory args) dir (alist-get 'account args) account)
               (setq request (plist-put request :body (json-serialize args)))
               (format "Start %s as %s\n%s" name (or account "default") dir)))
            ("/api/report"
             (let ((text (string-trim (alist-get 'text args))))
               (format "Publish a GitHub issue in %s\n%s\n\n%s"
                       agent-report-repository (agent-report-title text)
                       (agent-report-body text "the phone"))))
            ("/api/key"
             (let* ((state (agent-remote--input buffer))
                    (key (alist-get 'key args))
                    (screen (agent-remote--buffer-tail buffer))
                    (card (plist-get (agent-session-screen-state buffer screen) :card))
                    (dialog (plist-get state :dialog))
                    (text (if dialog card (or (plist-get state :input) ""))))
               (unless (and (assoc key agent-session-keys) (stringp text)
                            (or (not dialog) (not (string-blank-p text)))
                            (equal text (agent-remote--clean text)))
                 (user-error "Review this input in Emacs"))
               (format "Send %s to %s\n%s\n\n%s" key
                       (if dialog "this dialog" "the prompt") target text)))
            ("/api/restart"
             (let* ((selection (alist-get 'account args))
                    (account (agent--selected-account backend selection)))
               (setq request (plist-put request :reviewed-account account))
               (format "Restart and resume under %s. Set the default to %s.\n%s"
                       account selection target)))
            ("/api/exit"
             (format "Exit %s exit work\n%s"
                     (if (eq :false (alist-get 'skills args)) "without" "with") target))
            ("/api/settings"
             (format "Change %s to %s\n%s" (alist-get 'setting args)
                     (alist-get 'value args) target))
            (_ (user-error "Unknown operation")))))
    (emacs-mobile-access-confirm-action
     request "Review Agents action" effect
     (list id (and buffer (agent-remote--model buffer))
           (and buffer (agent-remote--effort buffer))
           (and buffer (agent-remote--fast-mode buffer))
           (and (equal path "/api/key") (agent-remote--buffer-tail buffer)))
     (lambda () (agent-remote--dispatch request)))))

(defun agent-remote--authorized (request)
  "Classify each authenticated REQUEST before it reaches the session API."
  (condition-case err
      (let* ((path (plist-get request :path))
             (get (equal "GET" (plist-get request :method)))
             (role (plist-get request :access))
             (record (plist-get request :enrollment))
             (request (plist-put request :headers
                                 (list (cons "host" (agent-remote--authority))
                                       (cons "x-agent-remote" "1")))))
        (unless (emacs-mobile-access-active-p record) (user-error "Revoked"))
        (cond
         ((and get (eq role 'alerts) (equal path "/api/notifications"))
          (agent-remote--alerts request))
         ((not (eq role 'control)) (emacs-mobile-access--denied))
         ((and get (equal path "/api/resolve")) (agent-remote--resolve request))
         ((and get (equal path "/api/output"))
          (let* ((buffer (agent-remote--session-buffer (agent-remote--query-param request "id")))
                 (output (agent-remote--output request)))
            (dolist (field '(:output :screen))
              (when (plist-get output field)
                (setq output (plist-put output field
                                        (agent-remote--clean (plist-get output field))))))
            (agent-remote--json (plist-put output :instance (agent-remote--instance buffer)))))
         ((and get (member path '("/api/sessions" "/api/history" "/api/accounts"
                                  "/api/settings" "/api/icons" "/api/backends"
                                  "/api/directories")))
          (when (equal path "/api/history") (agent-remote--clean ""))
          (agent-remote--dispatch request))
         ((or get (not (equal "POST" (plist-get request :method))))
          (emacs-mobile-access--denied))
         ((member path '("/api/attach" "/api/snooze" "/api/notify" "/api/bookmark"))
          (agent-remote--dispatch request))
         (t
          (let* ((args (agent-remote--json-body request))
                 (buffer (unless (member path '("/api/new" "/api/report"))
                           (agent-remote--session-buffer (alist-get 'id args)))))
            (if (equal path "/api/send")
                (progn
                  (unless (equal (alist-get 'instance args) (agent-remote--instance buffer))
                    (user-error "Session changed. Review before sending"))
                  (when (plist-get (agent-remote--input buffer) :dialog)
                    (user-error "Review the permission dialog separately"))
                  (agent-remote--dispatch request))
              (agent-remote--review request path args buffer))))))
    (user-error (agent-remote--error "409 Conflict" (cadr err)))
    (error (agent-remote--error "400 Bad Request" "Cannot establish the effect. Refresh"))))

(defun agent-remote--authority ()
  "Return the host and port requests must name, as \"HOST:PORT\".
Look the host up on first use and cache it on `agent-remote--server'.
Signal a `user-error' when the host cannot be determined."
  (or (process-get agent-remote--server :authority)
      (let ((authority (format "%s:%d" (agent-remote--host)
                               (process-contact agent-remote--server
                                                :service))))
        (process-put agent-remote--server :authority authority)
        authority)))

(defun agent-remote--stop ()
  "Stop the remote-control server if it is running.
Requests still waiting for a notification are answered first."
  (agent-remote--wake-notification-waiters)
  (emacs-mobile-bridge-stop agent-remote--server)
  (setq agent-remote--server nil))

(defun agent-remote--headers ()
  "Return the application version for this reply."
  (list (cons "X-Agent-Remote-Version" (agent-remote--version))))

(defun agent-remote--host ()
  "Return the address to listen on.
Use `agent-remote-host' when set, else this machine's Tailscale address."
  (or agent-remote-host
      (agent-remote--tailscale-address)))

(defun agent-remote--tailscale-address ()
  "Return this machine's Tailscale IPv4 address.
Signal an error when Tailscale is unavailable or not connected."
  (unless (and agent-remote-tailscale-program
               (file-executable-p agent-remote-tailscale-program))
    (user-error "Tailscale program not found: %s"
                agent-remote-tailscale-program))
  (let ((address (car (ignore-errors
                        (process-lines agent-remote-tailscale-program
                                       "ip" "-4")))))
    (unless (and address
                 (string-match-p "\\`[0-9]+\\(\\.[0-9]+\\)\\{3\\}\\'" address))
      (user-error "Tailscale reported no IPv4 address; is it connected?"))
    address))

;;;; HTTP transport

(defun agent-remote--peer-allowed-p (address)
  "Return non-nil when ADDRESS lies in `agent-remote-allowed-networks'.
ADDRESS is an IPv4 address vector as returned by `process-contact',
whose final element is the port."
  (and (vectorp address)
       (= (length address) 5)
       (seq-some (lambda (network)
                   (and (not (string-match-p ":" network))
                        (agent-remote--address-in-network-p address network)))
                 agent-remote-allowed-networks)))

(defun agent-remote--address-in-network-p (address network)
  "Return non-nil when IPv4 vector ADDRESS lies in CIDR string NETWORK."
  (pcase-let* ((`(,base ,bits) (split-string network "/"))
               (prefix (string-to-number bits))
               (mask (logand #xffffffff (ash #xffffffff (- 32 prefix)))))
    (= (logand (agent-remote--address-number address) mask)
       (logand (agent-remote--address-number
                (vconcat (mapcar #'string-to-number (split-string base "\\."))))
               mask))))

(defun agent-remote--address-number (address)
  "Return the first four octets of vector ADDRESS as one integer."
  (+ (ash (aref address 0) 24) (ash (aref address 1) 16)
     (ash (aref address 2) 8) (aref address 3)))

;;;; Routing

(defun agent-remote--dispatch (request)
  "Return the response to REQUEST.
A request that must wait, such as on the network, returns (:defer FN)
instead: FN is called with a function that sends the response, and
must call it exactly once, without signaling."
  (condition-case err
      (let ((method (plist-get request :method))
            (path (plist-get request :path)))
        (cond
         ((not (agent-remote--authority-ok-p request))
          (agent-remote--error "421 Misdirected Request" "Wrong host"))
         ((and (equal method "GET") (equal path "/"))
          (list "200 OK" "text/html; charset=utf-8" (agent-remote--page)))
         ((and (equal method "GET") (equal path "/api/sessions"))
          (agent-remote--json
           (list :sessions (agent-remote--sessions)
                 :notify (if (car (agent-remote--notify-choice)) t :false))))
         ((and (equal method "GET") (equal path "/api/output"))
          (agent-remote--json (agent-remote--output request)))
         ((and (equal method "GET") (equal path "/api/history"))
          (agent-remote--json (agent-remote--history request)))
         ((and (equal method "GET") (equal path "/api/accounts"))
          (agent-remote--json (agent-remote--accounts request)))
         ((and (equal method "GET") (equal path "/api/settings"))
          (agent-remote--json (agent-remote--settings request)))
         ((and (equal method "GET") (equal path "/api/icons"))
          (agent-remote--json (agent-remote--icons)))
         ((and (equal method "GET") (equal path "/api/backends"))
          (agent-remote--json (agent-remote--backends request)))
         ((and (equal method "GET") (equal path "/api/directories"))
          (agent-remote--json (agent-remote--directories request)))
         ((and (equal method "GET") (equal path "/api/notifications"))
          (agent-remote--notifications-response request))
         ((not (equal method "POST"))
          (agent-remote--error "405 Method Not Allowed" "Method not allowed"))
         ((not (assoc "x-agent-remote" (plist-get request :headers)))
          (agent-remote--error "403 Forbidden" "Missing X-Agent-Remote header"))
         ((equal path "/api/send")
          (agent-remote--json (agent-remote--send request)))
         ((equal path "/api/attach")
          (agent-remote--json (agent-remote--attach request)))
         ((equal path "/api/key")
          (agent-remote--json (agent-remote--key request)))
         ((equal path "/api/restart")
          (agent-remote--json (agent-remote--restart request)))
         ((equal path "/api/new")
          (agent-remote--json (agent-remote--new request)))
         ((equal path "/api/report")
          (agent-remote--report request))
         ((equal path "/api/exit")
          (agent-remote--json (agent-remote--exit request)))
         ((equal path "/api/snooze")
          (agent-remote--json (agent-remote--snooze request)))
         ((equal path "/api/settings")
          (agent-remote--json (agent-remote--change-setting request)))
         ((equal path "/api/notify")
          (agent-remote--json (agent-remote--notify request)))
         ((equal path "/api/bookmark")
          (agent-remote--json (agent-remote--bookmark request)))
         (t (agent-remote--error "404 Not Found" "Not found"))))
    (user-error (agent-remote--error "400 Bad Request" (cadr err)))
    (error (agent-remote--error "500 Internal Server Error"
                                (error-message-string err)))))

(defun agent-remote--authority-ok-p (request)
  "Return non-nil when REQUEST's Host header names this server."
  (let ((authority (ignore-error user-error (agent-remote--authority))))
    (and authority
         (equal (cdr (assoc "host" (plist-get request :headers)))
                authority))))

(defun agent-remote--page ()
  "Return the bundled phone page, stamped with `agent-remote--version'."
  (with-temp-buffer
    (insert-file-contents agent-remote--page-file)
    (string-replace agent-remote--version-placeholder
                    (agent-remote--version)
                    (buffer-string))))

(defun agent-remote--version ()
  "Return a stamp that changes whenever the page or the loaded API does.
Every response carries it, and the page compares it with the one it was
served with: a phone that kept an older page open across an update then
reloads instead of misreading the newer API's answers."
  (emacs-mobile-bridge-version agent-remote--library-hash (agent-remote--page-hash)))

(defun agent-remote--page-hash ()
  "Return the page file's MD5, rehashing only when the file changes."
  (let ((modified (file-attribute-modification-time
                   (file-attributes agent-remote--page-file))))
    (unless (equal modified (car agent-remote--page-hash))
      (setq agent-remote--page-hash
            (cons modified
                  (with-temp-buffer
                    (insert-file-contents agent-remote--page-file)
                    (secure-hash 'md5 (current-buffer))))))
    (cdr agent-remote--page-hash)))

(defun agent-remote--json (object)
  "Return a 200 response carrying OBJECT as JSON."
  (list "200 OK" "application/json"
        (json-serialize object :null-object nil)))

(defun agent-remote--error (status message)
  "Return an error response with STATUS and MESSAGE as JSON."
  (list status "application/json"
        (json-serialize (list :error message))))

;;;; Notifications

(defun agent-remote--record-notification (title message buffer blocking)
  "Keep a notification for the phone and answer the requests awaiting one.
TITLE and MESSAGE are its text, BUFFER the session buffer it concerns or
nil, and BLOCKING non-nil when the session waits on the user's answer.
Those of a session that does not notify the phone are dropped.  Runs from
`agent-notify-functions'."
  (when (or (not (buffer-live-p buffer)) (agent-remote--notifies-p buffer))
    (agent-remote--keep-notification title message buffer blocking)))

(defun agent-remote--keep-notification (title message buffer blocking)
  "Keep a notification and answer the requests awaiting one.
TITLE, MESSAGE, BUFFER and BLOCKING are as
`agent-remote--record-notification' takes them."
  (let ((live (buffer-live-p buffer)))
    (setq agent-remote--notification-seq (1+ agent-remote--notification-seq))
    (push (list :seq agent-remote--notification-seq
                :time (truncate (float-time))
                :id (and live (buffer-name buffer))
                :name (and live (agent-display-name buffer))
                :title title
                :message message
                :blocking (if blocking t :false))
          agent-remote--notifications))
  (when-let* ((tail (nthcdr (1- agent-remote--notification-limit)
                            agent-remote--notifications)))
    (setcdr tail nil))
  (agent-remote--wake-notification-waiters))

(defun agent-remote--notify-choice ()
  "Return which sessions notify the phone, as (DEFAULT . EXCEPTIONS).
DEFAULT is non-nil when a session does unless it was chosen not to, and
EXCEPTIONS lists the names of the session buffers that go the other way.
Until something is chosen every session notifies.  The choice is kept in
a file, under names and not in the buffers, so that it outlives a
restart of a session or of Emacs."
  (or (agent--read-data-file agent-remote-notify-file)
      (list t)))

(defun agent-remote--notifies-p (buffer)
  "Return non-nil when session BUFFER notifies the phone."
  (pcase-let ((`(,default . ,exceptions) (agent-remote--notify-choice)))
    (xor default (member (buffer-name buffer) exceptions))))

(defun agent-remote--notify (request)
  "Set which sessions notify the phone as REQUEST's JSON body says.
The body's `on' is true or false.  It is for the session named by `id',
or, without one, for every session, those still to come included.  With
`only' true the session named becomes the only one that notifies.  Once
no session is left that does, neither do those still to come.  Return
`any', whether some session still notifies."
  (let* ((args (agent-remote--json-body request))
         (id (alist-get 'id args))
         (name (and id (buffer-name (agent-remote--session-buffer id))))
         (on (eq (alist-get 'on args) t)))
    (agent--write-data-file
     agent-remote-notify-file
     (cond ((null name) (list on))
           ((eq (alist-get 'only args) t) (list nil name))
           (t (agent-remote--notify-choice-with name on))))
    (let ((any (or (and on (null name))
                   (seq-some #'agent-remote--notifies-p
                             (agent-session-buffers)))))
      (unless any
        (agent--write-data-file agent-remote-notify-file (list nil)))
      (list :ok t :any (if any t :false)))))

(defun agent-remote--notify-choice-with (name on)
  "Return the present choice with the session buffer NAME notifying if ON.
Names of sessions that are gone are dropped."
  (pcase-let* ((`(,default . ,exceptions) (agent-remote--notify-choice))
               (live (mapcar #'buffer-name (agent-session-buffers)))
               (others (seq-filter (lambda (other)
                                     (and (member other live)
                                          (not (equal other name))))
                                   exceptions)))
    (cons default (if (xor default on) (cons name others) others))))

(defun agent-remote--wake-notification-waiters ()
  "Answer every request waiting for a notification."
  (mapc #'funcall (copy-sequence agent-remote--notification-waiters)))

(defun agent-remote--notifications-response (request)
  "Return the response to REQUEST for notifications.
Its query names the `epoch' and the number `after' which the phone has
seen everything; without `after' only the latest number is returned, so
that a phone starting to listen is not shown old notifications.  With
`wait' set to 1 and nothing new, the answer is deferred until a
notification arrives or `agent-remote--notification-wait' runs out."
  (let ((after (agent-remote--notifications-after request)))
    (if (and after
             (equal (agent-remote--query-param request "wait") "1")
             (null (agent-remote--notifications-since after)))
        (list :defer (lambda (send)
                       (agent-remote--await-notification after send)))
      (agent-remote--json (agent-remote--notifications-reply after)))))

(defun agent-remote--notifications-after (request)
  "Return the number after which REQUEST wants notifications, or nil.
A request naming another `epoch' than this Emacs's has seen none of
this Emacs's notifications, so it gets every one kept."
  (when-let* ((after (agent-remote--query-param request "after")))
    (if (equal (agent-remote--query-param request "epoch")
               agent-remote--notification-epoch)
        (string-to-number after)
      0)))

(defun agent-remote--notifications-since (after)
  "Return the notifications numbered above AFTER, oldest first."
  (nreverse (seq-filter (lambda (n) (> (plist-get n :seq) after))
                        agent-remote--notifications)))

(defun agent-remote--notifications-reply (after)
  "Return the reply listing the notifications numbered above AFTER.
With AFTER nil, list none."
  (list :epoch agent-remote--notification-epoch
        :last agent-remote--notification-seq
        :notifications (vconcat (and after
                                     (agent-remote--notifications-since
                                      after)))))

(defun agent-remote--await-notification (after send)
  "Call SEND with the reply for AFTER once a notification arrives.
Give up after `agent-remote--notification-wait' seconds and send the
reply then, empty."
  (let (timer waiter)
    (setq waiter
          (lambda ()
            (cancel-timer timer)
            (setq agent-remote--notification-waiters
                  (delq waiter agent-remote--notification-waiters))
            (funcall send (agent-remote--json
                           (agent-remote--notifications-reply after)))))
    (setq timer (run-at-time agent-remote--notification-wait nil waiter))
    (push waiter agent-remote--notification-waiters)
    (list :cancel
          (lambda ()
            (cancel-timer timer)
            (setq agent-remote--notification-waiters
                  (delq waiter agent-remote--notification-waiters))))))

;;;; Session API

;; The time comes from the transcript rather than from session events, so
;; that it survives a restart of Emacs or of the session, and a turn that a
;; finished background task starts does not count as a prompt.
(defvar-local agent-remote--prompt-search nil
  "What is known of the last prompt in this session's transcript.
A plist of `:session', the conversation read; `:after' and `:before',
the offsets where the part read so far ends and starts; and `:time', the
last prompt's time in seconds since the epoch, or nil while none is
found.")

(defun agent-remote--sessions ()
  "Return a vector describing every live session for the phone."
  (vconcat (mapcar #'agent-remote--session-summary (agent-session-buffers))))

(defun agent-remote--session-summary (buffer &optional unread)
  "Return a plist describing session BUFFER for the phone.
UNREAD non-nil means not to read its transcript, so that `:prompted' is
the time last found there."
  (let ((changed (buffer-local-value 'agent--session-state-changed-at buffer)))
    (list :id (buffer-name buffer)
          :name (agent-display-name buffer)
          :project (agent--buffer-session-name buffer)
          :backend (symbol-name (or (agent--detect-backend buffer) 'unknown))
          :account (agent--session-account-name buffer)
          :model (agent-remote--model buffer)
          :effort (or (agent-remote--effort buffer) "")
          :fast (agent-remote--fast-mode buffer)
          :notify (if (agent-remote--notifies-p buffer) t :false)
          :state (symbol-name (agent-session-display-state buffer))
          :changed (and changed (truncate changed))
          :prompted (if unread
                        (plist-get (buffer-local-value
                                    'agent-remote--prompt-search buffer)
                                   :time)
                      (agent-remote--prompted-at buffer))
          :snoozed (if (agent-session-snoozed-p buffer) t :false))))

(defun agent-remote--prompted-at (buffer)
  "Return when session BUFFER was last sent a prompt, or nil if not known.
The time is in whole seconds since the epoch.  A call reads only what
the transcript gained since the last one and, until a prompt is found,
one stretch further back, so that a long transcript never holds Emacs
up.  A failure to read gives nil, because neither the list of sessions
nor a poll of one must fail with it."
  (when-let* ((reader (agent--session-history-reader buffer)))
    (with-current-buffer buffer
      (condition-case nil
          (progn
            (setq agent-remote--prompt-search
                  (agent-remote--search-prompt
                   agent-remote--prompt-search
                   (apply-partially reader buffer)))
            (plist-get agent-remote--prompt-search :time))
        (error nil)))))

(defun agent-remote--search-prompt (search read)
  "Return SEARCH brought up to date with the transcript that READ reads.
SEARCH is as `agent-remote--prompt-search'.  READ is called with a
number of bytes and the offsets before and after which to read, as a
`:session-history' function is after its buffer."
  (let* ((probe (funcall read 0))
         (size (plist-get probe :size))
         (known (and search
                     size
                     (equal (plist-get search :session)
                            (plist-get probe :session))
                     (<= (plist-get search :after) size)))
         (newer (and known (< (plist-get search :after) size)
                     (funcall read agent--reply-max-bytes nil
                              (plist-get search :after)))))
    (cond ((null size) nil)
          ((or (not known) (plist-get newer :gap))
           (agent-remote--search-prompt-from-end read))
          (t
           (agent-remote--search-prompt-back
            (list :session (plist-get search :session)
                  :after (or (plist-get newer :after)
                             (plist-get search :after))
                  :before (plist-get search :before)
                  :time (or (agent-remote--last-prompt-time newer)
                            (plist-get search :time)))
            read)))))

(defun agent-remote--search-prompt-from-end (read)
  "Return a new prompt search of the last stretch READ reads.
READ and the value are as in `agent-remote--search-prompt'."
  (let ((history (funcall read agent--reply-max-bytes)))
    (list :session (plist-get history :session)
          :after (plist-get history :after)
          :before (plist-get history :before)
          :time (agent-remote--last-prompt-time history))))

(defun agent-remote--search-prompt-back (search read)
  "Return SEARCH after one stretch further back, if it has no prompt yet.
SEARCH and READ are as in `agent-remote--search-prompt'."
  (if (or (plist-get search :time) (zerop (plist-get search :before)))
      search
    (let ((history (funcall read agent--reply-max-bytes
                            (plist-get search :before))))
      (list :session (plist-get search :session)
            :after (plist-get search :after)
            :before (plist-get history :before)
            :time (agent-remote--last-prompt-time history)))))

(defun agent-remote--last-prompt-time (history)
  "Return the time of the last prompt in HISTORY, or nil if it has none.
HISTORY is as a `:session-history' function returns it, and the time is
in whole seconds since the epoch."
  (when-let* ((prompt (agent--last-message (plist-get history :messages)
                                           "user"))
              (timestamp (plist-get prompt :timestamp)))
    (truncate (float-time (encode-time (iso8601-parse timestamp))))))

(declare-function agent-claude--current-effort "agent-claude")
(declare-function agent-codex-status-effort "agent-codex")
(declare-function agent-codex-fast-status "agent-codex")
(declare-function agent-claude-status-model "agent-claude")
(declare-function agent-codex-status-model "agent-codex")

(defun agent-remote--effort (buffer)
  "Return the name of session BUFFER's reasoning effort level, or nil.
It is nil when the level is not known yet."
  (with-current-buffer buffer
    (pcase (agent--detect-backend buffer)
      ('claude-code (agent-claude--current-effort))
      ('codex (agent-codex-status-effort)))))

(defun agent-remote--fast-mode (buffer)
  "Return t when session BUFFER is in fast mode and `:false' when it is not.
Return nil when that is not known yet."
  (with-current-buffer buffer
    (pcase (agent--detect-backend buffer)
      ('claude-code (plist-get agent-claude--status-data :fast_mode))
      ('codex (agent-codex-fast-status)))))

(defun agent-remote--model (buffer)
  "Return the name of the model session BUFFER runs, or nil if not known."
  (with-current-buffer buffer
    (pcase (agent--detect-backend buffer)
      ('claude-code (agent-claude-status-model))
      ('codex (agent-codex-status-model)))))

(defun agent-remote--settings (request)
  "Return what the settings of REQUEST's session are and can be.
`locked' is why they cannot be changed, or null."
  (let* ((buffer (agent-remote--session-buffer
                  (agent-remote--query-param request "id")))
         (settings (or (agent-session-settings buffer)
                       (list :locked "This session's settings cannot be \
changed from here"))))
    (list :models (vconcat (mapcar (pcase-lambda (`(,name . ,label))
                                     (list :name name :label label))
                                   (plist-get settings :models)))
          :model (plist-get settings :model)
          :modelName (agent-remote--model buffer)
          :efforts (vconcat (plist-get settings :efforts))
          :effort (agent-remote--effort buffer)
          :fast (agent-remote--fast-mode buffer)
          :locked (plist-get settings :locked)
          :note (plist-get settings :note)
          :fastNote (plist-get settings :fast-note))))

(defun agent-remote--change-setting (request)
  "Change the setting REQUEST's JSON body names of the session it names.
The body's `setting' is \"model\", \"effort\" or \"fast\", and `value' a
name or level that `agent-remote--settings' lists, or true or false."
  (let* ((args (agent-remote--json-body request))
         (buffer (agent-remote--session-buffer (alist-get 'id args)))
         (setting (pcase (alist-get 'setting args)
                    ("model" 'model)
                    ("effort" 'effort)
                    ("fast" 'fast)
                    (_ (user-error "No such setting")))))
    (agent-change-session-setting
     buffer setting
     (if (eq setting 'fast)
         (eq (alist-get 'value args) t)
       (alist-get 'value args)))
    (list :ok t)))

(defun agent-remote--output (request)
  "Return the session summary and recent output named by REQUEST.
`screen' is what the output shows that the transcript cannot, for a
backend that can tell, `terminal' whether the session takes keys, and
`columns' the terminal's width, at which the screen's lines wrap.
When REQUEST has `after', `history' is what the session's transcript
gained since that byte offset; the phone page polls this, so polling
costs only file status checks while nothing is new."
  (let* ((buffer (agent-remote--session-buffer
                  (agent-remote--query-param request "id")))
         (after (agent-remote--offset-param request "after"))
         (backend (agent-backend (agent--detect-backend buffer)))
         (output (agent-remote--buffer-tail buffer))
         (terminal (agent-session-terminal-p buffer)))
    (append (agent-remote--session-summary buffer (not after))
            (list :output (substring-no-properties output)
                  :terminal (if terminal t :false)
                  :columns (and terminal
                                (with-current-buffer buffer
                                  (car (eat-term-size eat-terminal)))))
            (agent-remote--output-screen buffer output)
            (and after (agent-remote--output-history backend buffer after)))))

(defun agent-remote--output-screen (buffer output)
  "Return a plist with `:screen', the state of screen text OUTPUT, or nil.
OUTPUT is the screen of session BUFFER, which
`agent-session-screen-state' reads.  Without the state the page shows
the whole screen, so a failure here is safe to swallow."
  (when-let* ((state (ignore-errors
                       (agent-session-screen-state buffer output))))
    (list :screen (list :status (plist-get state :status)
                        :mode (plist-get state :mode)
                        :running (if (plist-get state :running) t :false)
                        :writing (plist-get state :writing)
                        :card (plist-get state :card)
                        :options (vconcat (plist-get state :options))
                        :input (plist-get state :input)))))

(defun agent-remote--output-history (backend buffer after)
  "Return a plist with `:history' from byte offset AFTER, or nil.
BACKEND and BUFFER are the session's.  A failure leaves the poll's other
fields intact, and the next poll asks again from the same offset."
  (when-let* ((reader (and backend (agent-backend-session-history backend)))
              (history (ignore-errors
                         (funcall reader buffer agent-remote-history-bytes
                                  nil after)))
              ((not (plist-get history :lost))))
    (list :history (agent-remote--history-response history))))

(defun agent-remote--query-param (request name)
  "Return the UTF-8 decoded query parameter NAME of REQUEST, or nil."
  (when-let* ((value (cadr (assoc name (plist-get request :query)))))
    (decode-coding-string value 'utf-8-unix)))

(defun agent-remote--buffer-tail (buffer)
  "Return the last `agent-remote-output-lines' lines of BUFFER as text.
See `agent-screen-tail' for the text's form."
  (agent-screen-tail buffer agent-remote-output-lines))

(defun agent-remote--history (request)
  "Return a bounded stretch of the past conversation of REQUEST's session.
The session comes from REQUEST's `id', and its transcript from the
session buffer alone; `before' and `after' are only byte offsets into
it.  The stretch holds at most `agent-remote-history-bytes' bytes.  A
session without a transcript gets `available' false.  When its backend
keeps transcripts, `pending' true says one is still to come, as it is
for a session with no prompt yet, and its phone page shows an empty
conversation.  Otherwise the page shows just the screen, under the
reason in `lost' when the backend says the transcript exists but cannot
be found."
  (let* ((buffer (agent-remote--session-buffer
                  (agent-remote--query-param request "id")))
         (before (agent-remote--offset-param request "before"))
         (after (agent-remote--offset-param request "after"))
         (backend (agent-backend (agent--detect-backend buffer)))
         (reader (and backend (agent-backend-session-history backend)))
         (history (and reader
                       (funcall reader buffer agent-remote-history-bytes
                                before after))))
    (cond ((plist-get history :lost)
           (list :available :false :pending :false
                 :lost (plist-get history :lost)))
          (history
           (append (agent-remote--history-response history)
                   (unless (or before after)
                     (when-let* ((session (agent-session buffer))
                                 (base (agent-remote--file-base
                                        (agent-session-directory session))))
                       (list :fileBase base)))))
          (t (list :available :false :pending (if reader t :false))))))

(defun agent-remote--file-base (directory)
  "Return the GitHub file URL prefix for DIRECTORY, or nil.
Resolve the checkout only when opening a transcript, never on each poll.
A missing Git executable, checkout or origin leaves relative links as text."
  (when (and directory (not (file-remote-p directory)))
    (let ((default-directory (file-name-as-directory
                              (expand-file-name directory))))
      (condition-case nil
          (pcase (process-lines "git" "rev-parse" "--show-prefix"
                                "--abbrev-ref" "HEAD")
            (`(,prefix ,branch)
             (unless (equal branch "HEAD")
               (when-let* ((origin (car (process-lines "git" "remote"
                                                       "get-url" "origin"))))
                 (agent-remote--github-base origin branch prefix)))))
        (error nil)))))

(defun agent-remote--github-base (origin branch prefix)
  "Build a GitHub file URL for ORIGIN, BRANCH and directory PREFIX.
Accept only known GitHub remote forms and never forward user information."
  (when (string-match
         (concat "\\`\\(?:https://github\\.com/\\|git@github\\.com:"
                 "\\|ssh://git@github\\.com/\\)"
                 "\\([a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+?\\)\\(?:\\.git\\)?/?\\'")
         origin)
    (let ((repo (match-string 1 origin)))
      (unless (member (file-name-nondirectory repo) '("." ".."))
        (concat "https://github.com/" repo "/blob/"
                (mapconcat #'url-hexify-string
                           (split-string (concat branch "/" prefix) "/")
                           "/"))))))

(defun agent-remote--offset-param (request name)
  "Return query parameter NAME of REQUEST as a byte offset, or nil if absent.
Signal a user error when it is not a natural number."
  (when-let* ((value (agent-remote--query-param request name)))
    (unless (string-match-p "\\`[0-9]+\\'" value)
      (user-error "Bad offset: %s" name))
    (string-to-number value)))

(defun agent-remote--history-response (history)
  "Return the response describing HISTORY, with its text redacted.
HISTORY is a plist as `agent-util-jsonl-history' returns.
`redacted' says whether secrets were looked for, so the page can warn
when they were not."
  (let ((redactor (agent-remote--redactor)))
    (list :available t
          :session (plist-get history :session)
          :redacted (if redactor t :false)
          :messages (vconcat
                     (mapcar (lambda (message)
                               (agent-remote--history-message message redactor))
                             (plist-get history :messages)))
          :before (plist-get history :before)
          :after (plist-get history :after)
          :size (plist-get history :size)
          :gap (if (plist-get history :gap) t :false))))

(defun agent-remote--redactor ()
  "Return the function that redacts secrets from text, or nil if there is none.
`agent-log' is optional, so there is none when it is not installed, when
it fails to load, or when `agent-log-redact-enabled' is nil.  Loading
`agent-log-redact' also turns on its redaction of rendered logs."
  (when (and (ignore-errors (require 'agent-log-redact nil t))
             agent-log-redact-enabled)
    #'agent-log-redact-text))

(defun agent-remote--history-message (message redactor)
  "Return a copy of history MESSAGE whose text went through REDACTOR.
A nil REDACTOR leaves the text as it is.  When REDACTOR fails, as a
regexp can on very long text, hide the text rather than serve it
unredacted."
  (let ((text (plist-get message :text)))
    (list :role (plist-get message :role)
          :time (plist-get message :time)
          :text (if redactor
                    (condition-case nil
                        (funcall redactor text)
                      (error "[hidden: secret redaction failed]"))
                  text))))

(defun agent-remote--send (request)
  "Submit the text in REQUEST's JSON body to the session it names.
The text counts as a prompt the user typed in the session, see
`agent-reply-as-user', which a reply written in Emacs does too.
Refuse when `agent-reply' finds the text could go astray: a dialog would
take it as keystrokes, so its first characters would answer or dismiss
the dialog, and while the anger lock is active the session's hook would
block the text, and the page would show as sent a reply that was lost.
Text left unsent in the session's input box does not stop a reply: it is
set aside, and is back in the box afterwards.  The page keeps the text
of a refused reply."
  (let* ((args (agent-remote--json-body request))
         (buffer (agent-remote--session-buffer (alist-get 'id args)))
         (text (alist-get 'text args)))
    (unless (and (stringp text) (not (string-blank-p text)))
      (user-error "Nothing to send"))
    (when-let* ((refusal (agent-reply-as-user text buffer)))
      (user-error "Not sent: %s" refusal))
    (list :ok t)))

(defun agent-remote--attach (request)
  "Save the base64 image in REQUEST's JSON body and return its file name.
The body's `data' holds a JPEG or PNG image, which goes to a temporary
file only this user can read, as an image pasted into a prompt does; see
`agent--save-image'.  A reply naming the file gives it to the session.
The system's temporary-file cleanup removes the file."
  (let* ((data (alist-get 'data (agent-remote--json-body request)))
         (bytes (and (stringp data)
                     (<= (length data) agent-remote--attachment-limit)
                     (ignore-errors (base64-decode-string data))))
         (extension (and bytes (agent-remote--image-extension bytes))))
    (unless extension
      (user-error "Not a JPEG or PNG image of a usable size"))
    (list :ok t :path (agent--save-image bytes extension))))

(defun agent-remote--image-extension (bytes)
  "Return the file extension for image BYTES, or nil if not a known image."
  (cond ((string-prefix-p "\xff\xd8\xff" bytes) ".jpg")
        ((string-prefix-p "\x89PNG\r\n\x1a\n" bytes) ".png")))

(defun agent-remote--key (request)
  "Send the key named in REQUEST's JSON body to the session it names.
The key is one of those `agent-session-keys' names, which
`agent-session-send-key' sends."
  (let ((args (agent-remote--json-body request)))
    (agent-session-send-key
     (agent-remote--session-buffer (alist-get 'id args))
     (alist-get 'key args))
    (list :ok t)))

(defun agent-remote--accounts (request)
  "Return the accounts the session named by REQUEST can restart under.
The result lists the backend's pools and accounts in the order
`agent-account-select' offers them, with each account's latest usage."
  (let* ((buffer (agent-remote--session-buffer
                  (agent-remote--query-param request "id")))
         (backend (agent--detect-backend buffer)))
    (list :account (agent--session-account-name buffer)
          :selected (agent-account-current backend)
          :choices (vconcat
                    (mapcar (lambda (name)
                              (agent-remote--account-choice backend name))
                            (agent-account-selection-names backend))))))

(defun agent-remote--account-choice (backend name)
  "Return a plist describing BACKEND's account or pool NAME for the phone."
  (if (agent-account-pool-p backend name)
      (list :name name :pool t
            :members (vconcat (agent-account-pool-members backend name)))
    (let ((usage (agent-usage-get backend name)))
      (list :name name :pool :false
            :weekly (plist-get usage :weekly-pct)
            :session (plist-get usage :session-pct)
            :stale (if (and usage (not (agent-usage-fresh-p usage))) t :false)
            :limited (if (agent-account--limited-p backend name) t :false)
            :loggedIn (if (agent-account-logged-in-p backend name) t :false)))))

(defun agent-remote--restart (request)
  "Restart the session named in REQUEST's JSON body under its account.
Return the name of the new session buffer, which the phone follows."
  (let* ((args (agent-remote--json-body request))
         (buffer (agent-remote--session-buffer (alist-get 'id args)))
         (account (alist-get 'account args)))
    (unless (stringp account)
      (user-error "No account given"))
    (list :ok t
          :id (buffer-name
               (if-let* ((reviewed (plist-get request :reviewed-account)))
                   (agent-restart-with-account buffer account reviewed)
                 (agent-restart-with-account buffer account))))))

(defun agent-remote--icons ()
  "Return a table of each backend's name to its icon's SVG source.
A backend without an icon is left out, and the page names it in text."
  (let ((icons (make-hash-table :test #'equal)))
    (pcase-dolist (`(,name . ,backend) agent-backends)
      (when-let* ((svg (agent-backend-icon-svg backend)))
        (puthash (symbol-name name) svg icons)))
    icons))

(defun agent-remote--backends (request)
  "Return what the new-session sheet opened from REQUEST starts with.
REQUEST's `id', when given, names the session the sheet was opened
from: the browser then starts in its directory and its backend comes
first.  Without one the browser starts in
`agent-remote-new-session-directory'.  Each backend lists the accounts
and pools a session can start under, in `agent-account-select' order.
`bookmarks' are the folders `agent-remote--bookmarks' returns."
  (let* ((id (agent-remote--query-param request "id"))
         (buffer (and id (agent-remote--session-buffer id)))
         (own (and buffer (agent--detect-backend buffer)))
         (backends (mapcar #'car agent-backends)))
    (list :directory (if buffer
                         (agent-session-directory (agent-session buffer))
                       agent-remote-new-session-directory)
          :bookmarks (agent-remote--bookmarks)
          :choices (vconcat
                    (mapcar (lambda (backend)
                              (list :name (symbol-name backend)
                                    :label (or (agent-backend-label
                                                (agent-backend backend))
                                               (symbol-name backend))
                                    :accounts (vconcat
                                               (agent-account-selection-names
                                                backend))))
                            (if (memq own backends)
                                (cons own (delq own backends))
                              backends))))))

(defun agent-remote--directories (request)
  "Return the folder that REQUEST's `path' names and the folders in it.
Each folder is a plist of its `:name' and `:modified', the time it last
changed in seconds since the epoch, so the page can sort by either.
File name handlers stay off, so that no path a client sends can make
Emacs open a remote connection on its main thread."
  (let* ((file-name-handler-alist nil)
         (directory (agent-remote--directory
                     (agent-remote--query-param request "path")))
         (parent (file-name-directory (directory-file-name directory))))
    (list :path (abbreviate-file-name directory)
          :parent (unless (equal parent directory)
                    (abbreviate-file-name parent))
          :folders (vconcat (agent-remote--subdirectories directory)))))

(defun agent-remote--bookmarks ()
  "Return the bookmarked folders as a vector of plists.
Each has the folder's `:path', its `:name', and `:removable', true for
a folder bookmarked from the phone.  Those set in
`agent-remote-folder-bookmarks' come first, and a folder in both counts
as set there."
  (let ((seen nil)
        (bookmarks nil))
    (dolist (entry (append (mapcar (lambda (path) (cons path :false))
                                   agent-remote-folder-bookmarks)
                           (mapcar (lambda (path) (cons path t))
                                   (agent-remote--phone-bookmarks))))
      (let ((path (abbreviate-file-name
                   (file-name-as-directory (expand-file-name (car entry) "~/")))))
        (unless (member path seen)
          (push path seen)
          (push (list :path path
                      :name (file-name-nondirectory (directory-file-name path))
                      :removable (cdr entry))
                bookmarks))))
    (vconcat (nreverse bookmarks))))

(defun agent-remote--phone-bookmarks ()
  "Return the folders bookmarked from the phone, as directory names."
  (agent--read-data-file agent-remote-bookmarks-file))

(defun agent-remote--bookmark (request)
  "Add or remove the bookmark REQUEST's JSON body names.
The body's `path' is the folder and `bookmarked' true to add it or false
to remove it, so that a repeated request cannot undo the first.  Only a
folder bookmarked from the phone can be removed.  Return the bookmarks."
  (let* ((args (agent-remote--json-body request))
         (file-name-handler-alist nil)
         (wanted (eq (alist-get 'bookmarked args) t))
         (path (abbreviate-file-name
                (if wanted
                    (agent-remote--directory (alist-get 'path args))
                  (file-name-as-directory
                   (expand-file-name (or (alist-get 'path args) "") "~/")))))
         (saved (agent-remote--phone-bookmarks))
         (set-in-emacs (seq-find (lambda (folder)
                                   (equal (file-name-as-directory
                                           (expand-file-name folder "~/"))
                                          (expand-file-name path)))
                                 agent-remote-folder-bookmarks)))
    (cond
     (wanted
      (unless (or set-in-emacs (member path saved))
        (agent--write-data-file agent-remote-bookmarks-file
                                (append saved (list path)))))
     (set-in-emacs
      (user-error "%s is bookmarked in Emacs's configuration; remove it there"
                  path))
     ((member path saved)
      (agent--write-data-file agent-remote-bookmarks-file
                              (remove path saved))))
    (list :bookmarks (agent-remote--bookmarks))))

(defun agent-remote--directory (path)
  "Return PATH as an absolute directory name, relative to home.
Signal a user error unless PATH names an existing directory."
  (let ((directory (and (stringp path)
                        (file-name-as-directory
                         (expand-file-name path "~/")))))
    (unless (and directory (file-directory-p directory))
      (user-error "Not a folder: %s" path))
    directory))

(defun agent-remote--subdirectories (directory)
  "Return DIRECTORY's subdirectories, sorted by name ignoring case.
Each is a plist of its `:name' and `:modified' time in whole seconds.
A symbolic link counts when it leads to a directory, and its time is
that directory's."
  (sort (seq-keep
         (lambda (entry)
           (let* ((name (car entry))
                  (attributes (cdr entry))
                  (type (file-attribute-type attributes)))
             (when (stringp type)
               (setq attributes
                     (file-attributes
                      (file-truename (expand-file-name name directory)))
                     type (file-attribute-type attributes)))
             (when (eq type t)
               (list :name name
                     :modified (truncate
                                (float-time (file-attribute-modification-time
                                             attributes)))))))
         (directory-files-and-attributes
          directory nil directory-files-no-dot-files-regexp t))
        :key (lambda (folder) (downcase (plist-get folder :name)))
        :in-place t))

(defun agent-remote--new (request)
  "Start a session as REQUEST's JSON body says.
The body's `directory' is where it runs, its `backend' names its
backend, and its optional `account' names the account or pool to run
under; without one Emacs picks the account as it would for a session
started there from Emacs.  Return the new session buffer's name and
display name, which the phone follows."
  (let* ((args (agent-remote--json-body request))
         (directory (let ((file-name-handler-alist nil))
                      (agent-remote--directory (alist-get 'directory args))))
         (name (alist-get 'backend args))
         (backend (and (stringp name) (intern-soft name)))
         (account (alist-get 'account args)))
    (unless backend
      (user-error "No backend given"))
    (unless (or (null account) (stringp account))
      (user-error "Account must be a name"))
    (let ((buffer (agent-start-session-in
                   (abbreviate-file-name directory) backend account)))
      (list :ok t
            :id (buffer-name buffer)
            :name (agent-display-name buffer)))))

(defun agent-remote--report (request)
  "File the report in REQUEST's JSON body, `text', as a GitHub issue.
The GitHub CLI runs without blocking Emacs, so the response is
deferred until it finishes: the issue's URL, or why it was not filed."
  (let ((text (alist-get 'text (agent-remote--json-body request))))
    (unless (and (stringp text) (not (string-blank-p text)))
      (user-error "No report given"))
    (list :defer
          (lambda (reply)
            (agent-report-file
             (string-trim text) "the phone"
             (lambda (url) (funcall reply (agent-remote--json (list :ok t :url url))))
             (lambda (failure)
               (funcall reply (agent-remote--error "502 Bad Gateway" failure))))))))

(defun agent-remote--exit (request)
  "Exit the session named in REQUEST's JSON body.
The body's `skills' is false to skip the before-exit skills."
  (let* ((args (agent-remote--json-body request))
         (buffer (agent-remote--session-buffer (alist-get 'id args))))
    (agent-exit-buffer buffer (eq (alist-get 'skills args) :false))
    (list :ok t)))

(defun agent-remote--snooze (request)
  "Snooze or unsnooze the session named in REQUEST's JSON body.
The body's `snoozed' is true to snooze and false to unsnooze, so that a
repeated request cannot undo the first.  A snooze from the phone is
indefinite."
  (let* ((args (agent-remote--json-body request))
         (buffer (agent-remote--session-buffer (alist-get 'id args)))
         (wanted (eq (alist-get 'snoozed args) t)))
    (unless (eq wanted (and (agent-session-snoozed-p buffer) t))
      (agent-toggle-snooze buffer))
    (list :ok t)))

(defun agent-remote--json-body (request)
  "Return REQUEST's body parsed as a JSON object, as an alist."
  (condition-case nil
      (json-parse-string (plist-get request :body) :object-type 'alist)
    (json-error (user-error "Request body is not valid JSON"))))

(defun agent-remote--session-buffer (id)
  "Return the live session buffer whose name is ID.
Signal a user error when no session has that name."
  (let ((buffer (and (stringp id) (get-buffer id))))
    (unless (and buffer (memq buffer (agent-session-buffers)))
      (user-error "No such session: %s" id))
    buffer))

;;;; Loading again

;; The mode's own function runs only when the mode is toggled.  Loading
;; this file again while the mode is on, as when the package is updated
;; in a running Emacs, therefore installs what this version needs.
(when agent-remote-mode
  (add-hook 'agent-notify-functions #'agent-remote--record-notification))

(provide 'agent-remote)

;;; agent-remote.el ends here
