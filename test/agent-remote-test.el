;;; agent-remote-test.el --- Tests for agent-remote -*- lexical-binding: t -*-

;; Tests for the phone remote-control server in agent-remote.el.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'cl-lib)
(require 'agent-remote)
(require 'agent-claude-cli)

;;;; Helpers

;; Exercise the inner HTTP router on an isolated loopback socket.  The
;; production entry point is covered separately with the real access policy.
(defun agent-remote-test--start ()
  "Start the remote-control server, replacing any running one.
The server starts even when Tailscale is disconnected; the address
requests must name is looked up when the first request arrives."
  (agent-remote--stop)
  (setq agent-remote--server
        (emacs-mobile-bridge-start
         "agent-remote" agent-remote-port
         #'agent-remote--peer-allowed-p #'agent-remote--dispatch
         :host agent-remote-listen-address :backlog agent-remote--backlog
         :limit (+ agent-remote--attachment-limit (* 1024 1024))
         :idle agent-remote--idle-timeout :headers #'agent-remote--headers))
  (let ((authority (ignore-error user-error (agent-remote--authority))))
    (message "agent-remote: serving %s"
             (if authority
                 (format "http://%s/" authority)
               (format "on port %d; Tailscale address not yet known"
                       (process-contact agent-remote--server :service))))))

(defmacro agent-remote-test--with-server (&rest body)
  "Run BODY with the remote server listening on a free loopback port."
  (declare (indent 0))
  `(let ((agent-remote-host "127.0.0.1")
         (agent-remote-listen-address "127.0.0.1")
         (agent-remote-allowed-networks '("127.0.0.0/8"))
         (agent-remote-port t)
         (agent-remote--server nil))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-remote--start) #'agent-remote-test--start))
           (agent-remote--start) ,@body)
       (agent-remote--stop))))

(defun agent-remote-test--request (raw)
  "Send RAW to the running test server and return the full response text."
  (let* ((port (process-contact agent-remote--server :service))
         (response "")
         (client (make-network-process
                  :name "agent-remote-test-client" :host "127.0.0.1"
                  :service port :coding 'binary
                  :filter (lambda (_proc data)
                            (setq response (concat response data))))))
    (unwind-protect
        (progn
          (process-send-string client raw)
          (with-timeout (5 (error "No response from server"))
            (while (process-live-p client)
              (accept-process-output nil 0.05)))
          (decode-coding-string response 'utf-8-unix))
      (delete-process client))))

(defun agent-remote-test--http (method path &optional body headers host)
  "Send an HTTP METHOD request for PATH with BODY and extra HEADERS.
HOST overrides the Host header, which defaults to the server's own.
The request asks the server to close the connection after answering."
  (let ((bytes (encode-coding-string (or body "") 'utf-8-unix)))
    (agent-remote-test--request
     (concat (format "%s %s HTTP/1.1\r\n" method path)
             (format "Host: %s\r\n"
                     (or host (process-get agent-remote--server :authority)))
             "Connection: close\r\n"
             (mapconcat (lambda (h) (concat h "\r\n")) headers "")
             (format "Content-Length: %d\r\n\r\n" (length bytes))
             bytes))))

(defun agent-remote-test--status (response)
  "Return the numeric status code of RESPONSE."
  (string-to-number (nth 1 (split-string response " "))))

(defun agent-remote-test--json (response)
  "Return the JSON body of RESPONSE parsed as an alist."
  (json-parse-string (cadr (split-string response "\r\n\r\n"))
                     :object-type 'alist :array-type 'list))

;;;; Loading

(ert-deftest agent-remote-test-loads ()
  "Loading the test file provides the `agent-remote' feature."
  (should (featurep 'agent-remote)))

;;;; Request parsing

(ert-deftest agent-remote-test-parse-incomplete-headers ()
  "A request whose headers have not all arrived is not parsed."
  (should-not (emacs-mobile-bridge-parse "GET / HTTP/1.1\r\nHost: x\r\n")))

(ert-deftest agent-remote-test-parse-waits-for-body ()
  "A request whose body is shorter than its Content-Length is not parsed."
  (should-not (emacs-mobile-bridge-parse
               "POST /api/send HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc")))

(ert-deftest agent-remote-test-parse-complete-request ()
  "A complete request yields its method, path, query, headers and body."
  (let ((request (emacs-mobile-bridge-parse
                  (concat "POST /api/output?id=%2Afoo%20bar%2A HTTP/1.1\r\n"
                          "Host: h:1\r\nContent-Length: 2\r\n\r\nhi"))))
    (should (equal (plist-get request :method) "POST"))
    (should (equal (plist-get request :path) "/api/output"))
    (should (equal (agent-remote--query-param request "id") "*foo bar*"))
    (should (equal (cdr (assoc "host" (plist-get request :headers))) "h:1"))
    (should (equal (plist-get request :body) "hi"))))

(ert-deftest agent-remote-test-parse-utf8-body ()
  "Content-Length counts bytes, and the body is decoded as UTF-8."
  (let* ((bytes (encode-coding-string "{\"text\":\"¿sí?\"}" 'utf-8-unix))
         (request (emacs-mobile-bridge-parse
                   (concat (format "POST /api/send HTTP/1.1\r\nContent-Length: %d\r\n\r\n"
                                   (length bytes))
                           bytes))))
    (should (equal (plist-get request :body) "{\"text\":\"¿sí?\"}"))))

;;;; Connection reuse

(defun agent-remote-test--get (path)
  "Return the text of an HTTP/1.1 GET request for PATH on the test server."
  (format "GET %s HTTP/1.1\r\nHost: %s\r\n\r\n"
          path (process-get agent-remote--server :authority)))

(defmacro agent-remote-test--with-client (client response &rest body)
  "Run BODY with CLIENT connected to the test server.
RESPONSE is bound to a function returning the text received so far."
  (declare (indent 2))
  (let ((received (make-symbol "received")))
    `(let* ((,received "")
            (,client (make-network-process
                      :name "agent-remote-test-client" :host "127.0.0.1"
                      :service (process-contact agent-remote--server :service)
                      :coding 'binary
                      :filter (lambda (_proc data)
                                (setq ,received (concat ,received data)))))
            (,response (lambda () ,received)))
       (unwind-protect (progn ,@body)
         (delete-process ,client)))))

(defun agent-remote-test--await (predicate)
  "Wait until PREDICATE returns non-nil, or signal after five seconds."
  (with-timeout (5 (error "Timed out waiting on the test server"))
    (while (not (funcall predicate))
      (accept-process-output nil 0.05))))

(defun agent-remote-test--count (text)
  "Return how many responses TEXT holds."
  (let ((count 0) (start 0))
    (while (string-match "HTTP/1\\.1 [0-9]+" text start)
      (setq count (1+ count) start (match-end 0)))
    count))

(ert-deftest agent-remote-test-parse-length-and-keep-alive ()
  "A parsed request says how long it is and whether its connection stays."
  (let* ((first "GET /a HTTP/1.1\r\nHost: x\r\n\r\n")
         (request (emacs-mobile-bridge-parse (concat first "GET /b"))))
    (should (= (plist-get request :length) (length first)))
    (should (plist-get request :keep-alive)))
  (should-not (plist-get (emacs-mobile-bridge-parse
                          "GET / HTTP/1.1\r\nConnection: Close\r\n\r\n")
                         :keep-alive))
  (should-not (plist-get (emacs-mobile-bridge-parse "GET / HTTP/1.0\r\n\r\n")
                         :keep-alive))
  (should (plist-get (emacs-mobile-bridge-parse
                      "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
                     :keep-alive)))

(ert-deftest agent-remote-test-connection-serves-several-requests ()
  "A connection stays open and answers each request sent on it."
  (agent-remote-test--with-server
    (agent-remote-test--with-client client response
      (process-send-string client (agent-remote-test--get "/api/icons"))
      (agent-remote-test--await
       (lambda () (= (agent-remote-test--count (funcall response)) 1)))
      (should (string-match-p "Connection: keep-alive" (funcall response)))
      (should (process-live-p client))
      (process-send-string client (agent-remote-test--get "/api/icons"))
      (agent-remote-test--await
       (lambda () (= (agent-remote-test--count (funcall response)) 2)))
      (should (process-live-p client)))))

(ert-deftest agent-remote-test-connection-serves-requests-sent-together ()
  "Two requests sent in one write are both answered, in order."
  (agent-remote-test--with-server
    (agent-remote-test--with-client client response
      (process-send-string
       client (concat (agent-remote-test--get "/api/icons")
                      (agent-remote-test--get "/no-such-path")))
      (agent-remote-test--await
       (lambda () (= (agent-remote-test--count (funcall response)) 2)))
      (should (string-match-p "\\`HTTP/1\\.1 200 " (funcall response)))
      (should (string-match-p "HTTP/1\\.1 405 " (funcall response))))))

(ert-deftest agent-remote-test-connection-close-is-honoured ()
  "A request asking for the connection to be closed gets it closed."
  (agent-remote-test--with-server
    (let ((response (agent-remote-test--http "GET" "/api/icons")))
      (should (string-match-p "Connection: close" response)))))

(ert-deftest agent-remote-test-idle-connection-is-closed ()
  "A connection with no request for the idle timeout is closed."
  (let ((agent-remote--idle-timeout 0.2))
    (agent-remote-test--with-server
      (agent-remote-test--with-client client response
        (process-send-string client (agent-remote-test--get "/api/icons"))
        (agent-remote-test--await
         (lambda () (= (agent-remote-test--count (funcall response)) 1)))
        (agent-remote-test--await
         (lambda () (not (process-live-p client))))))))

(ert-deftest agent-remote-test-stop-closes-open-connections ()
  "Stopping the server closes the connections it kept open."
  (agent-remote-test--with-server
    (agent-remote-test--with-client client response
      (process-send-string client (agent-remote-test--get "/api/icons"))
      (agent-remote-test--await
       (lambda () (= (agent-remote-test--count (funcall response)) 1)))
      (agent-remote--stop)
      (agent-remote-test--await
       (lambda () (not (process-live-p client)))))))

;;;; Host lookup

(ert-deftest agent-remote-test-host-prefers-option ()
  "An explicit `agent-remote-host' is used without asking Tailscale."
  (let ((agent-remote-host "10.0.0.5"))
    (cl-letf (((symbol-function 'agent-remote--tailscale-address)
               (lambda () (error "Should not be called"))))
      (should (equal (agent-remote--host) "10.0.0.5")))))

(ert-deftest agent-remote-test-missing-tailscale-errors ()
  "A missing Tailscale program is reported instead of guessing an address."
  (let ((agent-remote-host nil)
        (agent-remote-tailscale-program "/nonexistent/tailscale"))
    (should-error (agent-remote--host) :type 'user-error)))

(ert-deftest agent-remote-test-starts-before-tailscale ()
  "The server starts while Tailscale is down and serves once it is up."
  (let ((address nil))
    (cl-letf (((symbol-function 'agent-remote--tailscale-address)
               (lambda ()
                 (or address (user-error "Tailscale reported no address")))))
      (agent-remote-test--with-server
        (let ((agent-remote-host nil)
              port)
          (agent-remote--start)
          (setq port (process-contact agent-remote--server :service))
          (should (process-live-p agent-remote--server))
          (should (= (agent-remote-test--status
                      (agent-remote-test--http
                       "GET" "/" nil nil (format "127.0.0.1:%d" port)))
                     421))
          (setq address "127.0.0.1")
          (should (= (agent-remote-test--status
                      (agent-remote-test--http
                       "GET" "/" nil nil (format "127.0.0.1:%d" port)))
                     200)))))))

;;;; Peer filtering

(ert-deftest agent-remote-test-address-in-network ()
  "CIDR matching honours the prefix length."
  (should (agent-remote--address-in-network-p [100 99 24 38 5000]
                                              "100.64.0.0/10"))
  (should (agent-remote--address-in-network-p [100 127 255 255 1]
                                              "100.64.0.0/10"))
  (should-not (agent-remote--address-in-network-p [100 128 0 1 1]
                                                  "100.64.0.0/10"))
  (should-not (agent-remote--address-in-network-p [192 168 68 104 1]
                                                  "100.64.0.0/10")))

(ert-deftest agent-remote-test-peer-must-be-ipv4-address ()
  "Anything but an IPv4 address vector is refused."
  (let ((agent-remote-allowed-networks '("0.0.0.0/0")))
    (should (agent-remote--peer-allowed-p [10 0 0 1 80]))
    (should-not (agent-remote--peer-allowed-p nil))
    (should-not (agent-remote--peer-allowed-p [0 0 0 0 0 0 0 1 80]))))

(ert-deftest agent-remote-test-disallowed-peer-gets-no-response ()
  "A connection from outside the allowed networks is closed unanswered."
  (agent-remote-test--with-server
    (let ((agent-remote-allowed-networks '("100.64.0.0/10")))
      (should (equal (agent-remote-test--http "GET" "/api/sessions") "")))))

;;;; Security checks over a live connection

(ert-deftest agent-remote-test-respond-to-closed-connection ()
  "Answering a client that has hung up does not signal."
  (agent-remote-test--with-server
    (let* ((port (process-contact agent-remote--server :service))
           (server-side nil))
      (cl-letf (((symbol-function 'emacs-mobile-bridge--filter)
                 (lambda (proc _data) (setq server-side proc))))
        (let ((client (make-network-process
                       :name "agent-remote-test-client" :host "127.0.0.1"
                       :service port :coding 'binary)))
          (process-send-string client "x")
          (with-timeout (5 (error "Server never saw the client"))
            (while (not server-side)
              (accept-process-output nil 0.05)))
          (delete-process client)))
      (with-timeout (5 (error "Server never saw the hang-up"))
        (while (process-live-p server-side)
          (accept-process-output nil 0.05)))
      (emacs-mobile-bridge-respond
       server-side (list "200 OK" "text/plain" (make-string 200000 ?x))))))

(ert-deftest agent-remote-test-respond-on-live-connection-signals ()
  "A send error on a connection that is still live is not dropped."
  (cl-letf (((symbol-function 'process-send-string)
             (lambda (&rest _) (error "Boom")))
            ((symbol-function 'process-live-p) (lambda (_) t)))
    (should-error (emacs-mobile-bridge-respond 'proc (list "200 OK" "text/plain" "")))))

(ert-deftest agent-remote-test-rejects-foreign-host ()
  "A request naming another host is refused, defeating DNS rebinding."
  (agent-remote-test--with-server
    (let ((response (agent-remote-test--http "GET" "/api/sessions" nil nil
                                             "evil.example:80")))
      (should (= (agent-remote-test--status response) 421)))))

(ert-deftest agent-remote-test-post-requires-custom-header ()
  "A state-changing request without X-Agent-Remote is refused."
  (agent-remote-test--with-server
    (let ((response (agent-remote-test--http
                     "POST" "/api/send" "{\"id\":\"x\",\"text\":\"hi\"}"
                     '("Content-Type: text/plain"))))
      (should (= (agent-remote-test--status response) 403)))))

(ert-deftest agent-remote-test-serves-page ()
  "The root path serves the bundled HTML page."
  (agent-remote-test--with-server
    (let ((response (agent-remote-test--http "GET" "/")))
      (should (= (agent-remote-test--status response) 200))
      (should (string-match-p "text/html" response))
      (should (string-match-p "<title>Agents</title>" response)))))

;; A page left open across an update reloads when the stamp it was
;; served with no longer matches the server's.
(ert-deftest agent-remote-test-page-and-responses-carry-the-version ()
  "The served page and every response carry the same version stamp."
  (agent-remote-test--with-server
    (let ((page (agent-remote-test--http "GET" "/"))
          (api (agent-remote-test--http "GET" "/api/sessions"))
          (version (agent-remote--version)))
      (should (string-match-p (regexp-quote
                               (format "PAGE_VERSION = \"%s\"" version))
                              page))
      (should-not (string-search agent-remote--version-placeholder page))
      (dolist (response (list page api))
        (should (string-match-p
                 (regexp-quote (format "X-Agent-Remote-Version: %s\r\n"
                                       version))
                 response))))))

(ert-deftest agent-remote-test-version-follows-page-changes ()
  "Editing the page file changes the version stamp."
  (let* ((file (make-temp-file "agent-remote-page" nil ".html" "one"))
         (agent-remote--page-file file)
         (agent-remote--page-hash nil))
    (unwind-protect
        (let ((before (agent-remote--version)))
          (should (equal before (agent-remote--version)))
          (with-temp-file file (insert "two"))
          (set-file-times file (time-add (current-time) 10))
          (should-not (equal before (agent-remote--version))))
      (delete-file file))))

;;;; Session API

(defmacro agent-remote-test--with-session (var &rest body)
  "Run BODY with VAR bound to a temporary buffer registered as a session."
  (declare (indent 1))
  `(let ((,var (generate-new-buffer "*claude:~/proj/:default*")))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-session-buffers)
                    (lambda () (list ,var)))
                   ((symbol-function 'agent-display-name) (lambda (_) "proj"))
                   ((symbol-function 'agent--buffer-session-name)
                    (lambda (_) "proj-dir"))
                   ((symbol-function 'agent--detect-backend) (lambda (_) 'claude))
                   ((symbol-function 'agent--session-account-name)
                    (lambda (_) "personal"))
                   ((symbol-function 'agent-remote--model)
                    (lambda (_) "Opus 5.5"))
                   ((symbol-function 'agent-remote--effort)
                    (lambda (_) "high"))
                   ((symbol-function 'agent-remote--fast-mode)
                    (lambda (_) :false))
                   ((symbol-function 'agent-session-display-state)
                    (lambda (_) 'waiting))
                   ((symbol-function 'agent-session-snoozed-p) #'ignore))
           ,@body)
       (kill-buffer ,var))))

(ert-deftest agent-remote-test-lists-sessions ()
  "The sessions endpoint describes each live session."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer
      (setq-local agent--session-state-changed-at 1000.5))
    (agent-remote-test--with-server
      (let* ((response (agent-remote-test--http "GET" "/api/sessions"))
             (session (car (alist-get 'sessions
                                      (agent-remote-test--json response)))))
        (should (= (agent-remote-test--status response) 200))
        (should (equal (alist-get 'id session) (buffer-name buffer)))
        (should (equal (alist-get 'name session) "proj"))
        (should (equal (alist-get 'project session) "proj-dir"))
        (should (equal (alist-get 'account session) "personal"))
        (should (equal (alist-get 'effort session) "high"))
        (should (eq (alist-get 'fast session 'missing) :false))
        (should (equal (alist-get 'state session) "waiting"))
        (should (equal (alist-get 'changed session) 1000))
        (should (eq (alist-get 'snoozed session) :false))))))

(defun agent-remote-test--jsonl-reader (file)
  "Return a `:session-history' function that reads FILE.
Each line of FILE has the role and the time of one message."
  (lambda (_buffer bytes &optional before after)
    (append (list :session "s")
            (agent-util-jsonl-history
             file bytes before after
             (lambda (entry)
               (list (list :role (plist-get entry :role) :text "text"
                           :time (plist-get entry :time))))))))

(defun agent-remote-test--add-message (file role time)
  "Append a message of ROLE at TIME, an ISO 8601 string, to FILE."
  (write-region (format "{\"role\":\"%s\",\"time\":\"%s\"}\n" role time)
                nil file t 'silent))

(ert-deftest agent-remote-test-prompted-at-follows-the-transcript ()
  "The time is the last prompt's, whatever turns come after it."
  (let ((file (make-temp-file "agent-remote-transcript")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent--session-history-reader)
                   (lambda (_) (agent-remote-test--jsonl-reader file))))
          (with-temp-buffer
            (should-not (agent-remote--prompted-at (current-buffer)))
            (agent-remote-test--add-message file "user" "1970-01-01T00:10:00.500Z")
            (should (equal (agent-remote--prompted-at (current-buffer)) 600))
            (agent-remote-test--add-message file "assistant" "1970-01-01T00:20:00Z")
            (should (equal (agent-remote--prompted-at (current-buffer)) 600))
            (agent-remote-test--add-message file "user" "1970-01-01T00:30:00Z")
            (should (equal (agent-remote--prompted-at (current-buffer)) 1800))))
      (delete-file file))))

(ert-deftest agent-remote-test-prompted-at-looks-back-a-stretch-at-a-time ()
  "A prompt behind much other text is found over several calls."
  (let ((file (make-temp-file "agent-remote-transcript"))
        (agent--reply-max-bytes 200)
        (calls 1))
    (unwind-protect
        (cl-letf (((symbol-function 'agent--session-history-reader)
                   (lambda (_) (agent-remote-test--jsonl-reader file))))
          (agent-remote-test--add-message file "user" "1970-01-01T00:10:00Z")
          (dotimes (_ 20)
            (agent-remote-test--add-message file "assistant" "1970-01-01T00:20:00Z"))
          (with-temp-buffer
            (should-not (agent-remote--prompted-at (current-buffer)))
            (while (and (< calls 20)
                        (not (agent-remote--prompted-at (current-buffer))))
              (cl-incf calls))
            (should (< 1 calls 20))
            (should (equal (agent-remote--prompted-at (current-buffer)) 600))
            (agent-remote-test--add-message file "user" "1970-01-01T00:30:00Z")
            (dotimes (_ 20)
              (agent-remote-test--add-message file "assistant"
                                              "1970-01-01T00:40:00Z"))
            (dotimes (_ 20) (agent-remote--prompted-at (current-buffer)))
            (should (equal (agent-remote--prompted-at (current-buffer)) 1800))))
      (delete-file file))))

(ert-deftest agent-remote-test-prompted-at-without-a-transcript ()
  "A session whose transcript is missing or lost has no time, and no error."
  (dolist (reader (list nil #'ignore (lambda (&rest _) '(:lost "gone"))
                        (lambda (&rest _) (signal 'file-missing '("gone")))))
    (cl-letf (((symbol-function 'agent--session-history-reader)
               (lambda (_) reader)))
      (with-temp-buffer
        (should-not (agent-remote--prompted-at (current-buffer)))))))

;; Adding a backend slot for this would change the layout of a struct with
;; live instances, which a running Emacs refuses to reload.
(ert-deftest agent-remote-test-effort-of-each-backend ()
  "A session's effort is read from its backend, and is nil when unknown."
  (require 'agent-claude)
  (require 'agent-codex)
  (with-temp-buffer
    (let ((backend 'claude-code))
      (cl-letf (((symbol-function 'agent--detect-backend)
                 (lambda (_) backend)))
        (should-not (agent-remote--effort (current-buffer)))
        (setq-local agent-claude--status-data '(:effort (:level "xhigh")))
        (should (equal (agent-remote--effort (current-buffer)) "xhigh"))
        (setq backend 'codex)
        (setq-local codex-reasoning-effort "ultra")
        (should (equal (agent-remote--effort (current-buffer)) "ultra"))
        (setq backend 'other)
        (should-not (agent-remote--effort (current-buffer)))))))

(ert-deftest agent-remote-test-fast-mode-of-each-backend ()
  "Fast mode is on, off, or unknown until the backend reports it."
  (require 'agent-claude)
  (require 'agent-codex)
  (with-temp-buffer
    (let ((backend 'claude-code)
          (configured "default"))
      (cl-letf (((symbol-function 'agent--detect-backend)
                 (lambda (_) backend))
                ((symbol-function 'agent-codex--toml-get)
                 (lambda (_file key &rest _)
                   (and (equal key "service_tier") configured))))
        (should-not (agent-remote--fast-mode (current-buffer)))
        (setq-local agent-claude--status-data '(:fast_mode t))
        (should (eq (agent-remote--fast-mode (current-buffer)) t))
        (setq-local agent-claude--status-data '(:fast_mode :false))
        (should (eq (agent-remote--fast-mode (current-buffer)) :false))
        (setq backend 'codex)
        (should-not (agent-remote--fast-mode (current-buffer)))
        (setq configured "fast")
        (should-not (agent-remote--fast-mode (current-buffer)))
        (setq-local codex--app-server-service-tier "default")
        (should (eq (agent-remote--fast-mode (current-buffer)) :false))
        (setq-local codex--app-server-service-tier "fast")
        (should (eq (agent-remote--fast-mode (current-buffer)) t))
        (with-temp-buffer
          (should-not (agent-remote--fast-mode (current-buffer))))))))

(ert-deftest agent-remote-test-output-drops-trailing-blank-lines ()
  "The output endpoint returns the buffer tail without screen padding."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer (insert "line 1\nline 2\n\n   \n"))
    (agent-remote-test--with-server
      (let ((response (agent-remote-test--http
                       "GET" (concat "/api/output?id="
                                     (url-hexify-string (buffer-name buffer))))))
        (should (equal (alist-get 'output (agent-remote-test--json response))
                       "line 1\nline 2"))))))

(ert-deftest agent-remote-test-output-limits-lines ()
  "Only the last `agent-remote-output-lines' lines are returned."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer (insert "a\nb\nc\nd"))
    (let ((agent-remote-output-lines 2))
      (should (equal (agent-remote--buffer-tail buffer) "c\nd")))))

(ert-deftest agent-remote-test-buffer-tail-marks-faint-text ()
  "Text a terminal draws faint is marked; other faces are dropped."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer
      (insert (propertize "❯ " 'face '(:inherit (eat-term-font-0)))
              (propertize "continue" 'face '(:foreground "#8a8a8a"
                                             :inherit (eat-term-faint eat-term-font-0)))))
    (let ((tail (agent-remote--buffer-tail buffer)))
      (should (equal tail "❯ continue"))
      (should-not (get-text-property 0 'agent-faint tail))
      (should-not (get-text-property 0 'face tail))
      (should (get-text-property 2 'agent-faint tail))
      (should (get-text-property 9 'agent-faint tail)))))

;;;; History

(defconst agent-remote-test--transcript
  (concat
   "{\"type\":\"user\",\"timestamp\":\"2026-11-04T10:00:00Z\",\"message\":{\"content\":\"older question\"}}\n"
   "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{}}]}}\n"
   "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"older ñ answer\"}]}}\n")
  "A fixture transcript.")

(defmacro agent-remote-test--with-history (buffer &rest body)
  "Run BODY with session BUFFER reading history from a fixture transcript.
BODY can refer to the transcript as `file'."
  (declare (indent 1))
  `(let ((file (make-temp-file "agent-remote-transcript-" nil ".jsonl")))
     (unwind-protect
         (let ((coding-system-for-write 'utf-8-unix)
               (backend (agent-backend--create
                         :session-history
                         (lambda (_buffer bytes &optional before after)
                           (agent-claude-cli-transcript-history
                            file bytes before after)))))
           (write-region agent-remote-test--transcript nil file nil 'silent)
           (agent-remote-test--with-session ,buffer
             (cl-letf (((symbol-function 'agent-backend) (lambda (_) backend))
                       ((symbol-function 'agent-remote--redactor) #'ignore))
               (agent-remote-test--with-server ,@body))))
       (delete-file file))))

(defun agent-remote-test--history-path (buffer &optional query)
  "Return the history path for session BUFFER, with extra QUERY text."
  (concat "/api/history?id=" (url-hexify-string (buffer-name buffer))
          (or query "")))

(ert-deftest agent-remote-test-github-base ()
  "Build HTTPS links from known origins without forwarding credentials."
  (dolist (remote '("git@github.com:org/repo.git" "https://github.com/org/repo"
                    "ssh://git@github.com/org/repo.git"))
    (should (equal (agent-remote--github-base remote "topic/a" "some dir/")
                   "https://github.com/org/repo/blob/topic/a/some%20dir/")))
  (should (equal (agent-remote--github-base "git@github.com:o/r" "main" "")
                 "https://github.com/o/r/blob/main/"))
  (dolist (remote '("https://user@github.com/org/repo" "git@other.com:o/r"
                    "https://github.com.example.org/org/repo"))
    (should-not (agent-remote--github-base remote "main" ""))))

(ert-deftest agent-remote-test-history-file-base ()
  "Resolve file links once from the session directory on opening history."
  (agent-remote-test--with-history buffer
    (cl-letf (((symbol-function 'agent-session)
               (lambda (buf)
                 (should (eq buf buffer))
                 (agent-session-create :directory "/example/")))
              ((symbol-function 'agent-remote--file-base)
               (lambda (dir) (should (equal dir "/example/")) "base/")))
      (dolist (query '(nil "&before=50"))
        (let ((data (agent-remote-test--json
                     (agent-remote-test--http
                      "GET" (agent-remote-test--history-path buffer query)))))
          (should (equal (alist-get 'fileBase data) (unless query "base/"))))))))

(ert-deftest agent-remote-test-history-returns-conversation ()
  "The history endpoint returns the messages and how much there is."
  (agent-remote-test--with-history buffer
    (let* ((response (agent-remote-test--http
                      "GET" (agent-remote-test--history-path buffer)))
           (data (agent-remote-test--json response)))
      (should (= (agent-remote-test--status response) 200))
      (should (eq (alist-get 'available data) t))
      (should (equal (mapcar (lambda (m) (alist-get 'role m))
                             (alist-get 'messages data))
                     '("user" "tool" "assistant")))
      (should (equal (alist-get 'text (car (alist-get 'messages data)))
                     "older question"))
      (should (equal (alist-get 'text (nth 2 (alist-get 'messages data)))
                     "older ñ answer"))
      (should (= (alist-get 'before data) 0))
      (should (= (alist-get 'size data)
                 (string-bytes agent-remote-test--transcript)))
      (should (eq (alist-get 'redacted data) :false)))))

(ert-deftest agent-remote-test-history-is-bounded-by-the-option ()
  "A request reads no more than `agent-remote-history-bytes'."
  (agent-remote-test--with-history buffer
    (let* ((agent-remote-history-bytes 60)
           (data (agent-remote-test--json
                  (agent-remote-test--http
                   "GET" (agent-remote-test--history-path buffer)))))
      (should (> (alist-get 'before data) 0)))))

(ert-deftest agent-remote-test-history-takes-offsets-only ()
  "Offsets must be numbers, and nothing in a request can name a file."
  (agent-remote-test--with-history buffer
    (should (= 400 (agent-remote-test--status
                    (agent-remote-test--http
                     "GET" (agent-remote-test--history-path
                            buffer "&before=../../etc/passwd")))))
    (should (= 400 (agent-remote-test--status
                    (agent-remote-test--http
                     "GET" (agent-remote-test--history-path buffer "&after=-1")))))
    (let ((other (make-temp-file "agent-remote-other-" nil ".jsonl"
                                 "{\"type\":\"user\",\"message\":{\"content\":\"other file\"}}\n")))
      (unwind-protect
          (let ((response (agent-remote-test--http
                           "GET" (agent-remote-test--history-path
                                  buffer (concat "&file=" other "&path=" other)))))
            (should-not (string-search "other file" response))
            (should (string-search "older question" response))
            (should-not (string-search (file-name-nondirectory file) response)))
        (delete-file other)))))

(ert-deftest agent-remote-test-history-requires-a-session-and-the-right-host ()
  "History obeys the same session and authority checks as the rest."
  (agent-remote-test--with-history buffer
    (should (= 400 (agent-remote-test--status
                    (agent-remote-test--http "GET" "/api/history?id=nope"))))
    (should (= 400 (agent-remote-test--status
                    (agent-remote-test--http "GET" "/api/history"))))
    (should (= 421 (agent-remote-test--status
                    (agent-remote-test--http
                     "GET" (agent-remote-test--history-path buffer)
                     nil nil "evil.example:80"))))))

(ert-deftest agent-remote-test-history-unavailable-without-a-reader ()
  "A backend with no transcript support, like Codex, gets `available' false."
  (agent-remote-test--with-session buffer
    (cl-letf (((symbol-function 'agent-backend)
               (lambda (_) (agent-backend--create))))
      (agent-remote-test--with-server
        (let ((data (agent-remote-test--json
                     (agent-remote-test--http
                      "GET" (agent-remote-test--history-path buffer)))))
          (should (eq (alist-get 'available data) :false)))))))

(ert-deftest agent-remote-test-history-unavailable-without-a-transcript ()
  "A session with no transcript yet gets `available' false."
  (agent-remote-test--with-session buffer
    (cl-letf (((symbol-function 'agent-backend)
               (lambda (_) (agent-backend--create :session-history #'ignore))))
      (agent-remote-test--with-server
        (let ((data (agent-remote-test--json
                     (agent-remote-test--http
                      "GET" (agent-remote-test--history-path buffer)))))
          (should (eq (alist-get 'available data) :false)))))))

(ert-deftest agent-remote-test-history-says-when-a-transcript-is-lost ()
  "A transcript the backend cannot locate is reported, not shown as pending.
Polls carry no history for it."
  (agent-remote-test--with-session buffer
    (cl-letf (((symbol-function 'agent-backend)
               (lambda (_) (agent-backend--create
                            :session-history
                            (lambda (&rest _) (list :lost "Lost it."))))))
      (agent-remote-test--with-server
        (let ((data (agent-remote-test--json
                     (agent-remote-test--http
                      "GET" (agent-remote-test--history-path buffer)))))
          (should (eq (alist-get 'available data) :false))
          (should (eq (alist-get 'pending data) :false))
          (should (equal (alist-get 'lost data) "Lost it.")))
        (should-not (alist-get 'history
                               (agent-remote-test--json
                                (agent-remote-test--http
                                 "GET" (concat "/api/output?after=0&id="
                                               (url-hexify-string
                                                (buffer-name buffer)))))))))))

(ert-deftest agent-remote-test-output-never-reads-history ()
  "The polled output endpoint does not touch the transcript."
  (agent-remote-test--with-session buffer
    (cl-letf (((symbol-function 'agent-backend)
               (lambda (_) (agent-backend--create
                            :session-history
                            (lambda (&rest _) (error "History was read"))))))
      (agent-remote-test--with-server
        (should (= 200 (agent-remote-test--status
                        (agent-remote-test--http
                         "GET" (concat "/api/output?id="
                                       (url-hexify-string (buffer-name buffer)))))))))))

(ert-deftest agent-remote-test-output-with-after-brings-what-is-new ()
  "A poll with `after' carries only what the transcript gained."
  (agent-remote-test--with-history buffer
    (let* ((size (string-bytes agent-remote-test--transcript))
           (path (concat "/api/output?id=" (url-hexify-string (buffer-name buffer))))
           (quiet (agent-remote-test--json
                   (agent-remote-test--http "GET" (format "%s&after=%d" path size))))
           (history (alist-get 'history quiet)))
      (should (null (alist-get 'messages history)))
      (should (= (alist-get 'after history) size))
      (with-temp-buffer
        (insert "{\"type\":\"user\",\"message\":{\"content\":\"new one\"}}\n")
        (write-region nil nil file t 'silent))
      (let ((grown (alist-get 'history
                              (agent-remote-test--json
                               (agent-remote-test--http
                                "GET" (format "%s&after=%d" path size))))))
        (should (equal (mapcar (lambda (m) (alist-get 'text m))
                               (alist-get 'messages grown))
                       '("new one")))
        (should (> (alist-get 'after grown) size))))))

(ert-deftest agent-remote-test-output-survives-a-failing-reader ()
  "A failing transcript read leaves the poll's screen intact."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer (insert "screen"))
    (cl-letf (((symbol-function 'agent-backend)
               (lambda (_) (agent-backend--create
                            :session-history
                            (lambda (&rest _) (error "Read failed"))))))
      (let ((data (agent-remote--output
                   (list :query (list (list "id" (buffer-name buffer))
                                      (list "after" "10"))))))
        (should (equal (plist-get data :output) "screen"))
        (should-not (plist-member data :history))))))

(ert-deftest agent-remote-test-output-carries-the-screen-state ()
  "The backend's reading of the screen reaches the page, if it has one."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer (insert "screen"))
    (let ((path (concat "/api/output?id=" (url-hexify-string (buffer-name buffer)))))
      (cl-letf (((symbol-function 'agent-backend)
                 (lambda (_) (agent-backend--create
                              :screen-state
                              (lambda (text)
                                (should (equal text "screen"))
                                (list :status "Forging…" :running t
                                      :card "A dialog" :options '("1" "2")
                                      :input "Not sent"))))))
        (agent-remote-test--with-server
          (let ((state (alist-get 'screen
                                  (agent-remote-test--json
                                   (agent-remote-test--http "GET" path)))))
            (should (equal (alist-get 'status state) "Forging…"))
            (should (eq (alist-get 'running state) t))
            (should (equal (alist-get 'card state) "A dialog"))
            (should (equal (alist-get 'options state) '("1" "2")))
            (should (equal (alist-get 'input state) "Not sent")))))
      (cl-letf (((symbol-function 'agent-backend)
                 (lambda (_) (agent-backend--create))))
        (agent-remote-test--with-server
          (should-not (alist-get 'screen
                                 (agent-remote-test--json
                                  (agent-remote-test--http "GET" path)))))))))

(ert-deftest agent-remote-test-history-message-redacts ()
  "Message text goes through the redactor, and is hidden if that fails."
  (let ((message '(:role "user" :text "secret" :time "t")))
    (should (equal (agent-remote--history-message message #'upcase)
                   '(:role "user" :time "t" :text "SECRET")))
    (should (equal (plist-get (agent-remote--history-message
                               message (lambda (_) (error "Stack overflow")))
                              :text)
                   "[hidden: secret redaction failed]"))
    (should (equal (plist-get (agent-remote--history-message message nil) :text)
                   "secret"))))

(ert-deftest agent-remote-test-history-reports-redaction ()
  "The response says whether a redactor ran."
  (should (eq (plist-get (cl-letf (((symbol-function 'agent-remote--redactor)
                                    (lambda () #'identity)))
                           (agent-remote--history-response '(:messages nil)))
                         :redacted)
              t))
  (should (eq (plist-get (cl-letf (((symbol-function 'agent-remote--redactor)
                                    #'ignore))
                           (agent-remote--history-response '(:messages nil)))
                         :redacted)
              :false)))

(ert-deftest agent-remote-test-redactor-absent-without-agent-log ()
  "Without `agent-log' there is no redactor, and no error."
  (let ((load-path nil)
        (features (remq 'agent-log-redact features)))
    (should-not (agent-remote--redactor))))

(ert-deftest agent-remote-test-redactor-uses-agent-log ()
  "With `agent-log' installed, a token in the history is redacted."
  (skip-unless (locate-library "agent-log-redact"))
  (let ((redactor (agent-remote--redactor))
        (token (concat "ghp_" (make-string 40 ?a))))
    (should (eq redactor 'agent-log-redact-text))
    (should-not (string-search token (funcall redactor (concat "x " token))))
    (let ((agent-log-redact-enabled nil))
      (should-not (agent-remote--redactor)))))

(defun agent-remote-test--input-state (state)
  "Return an input-state hook function reporting STATE for every buffer."
  (lambda (_buffer) state))

(ert-deftest agent-remote-test-send-submits-text ()
  "The send endpoint submits the text to the named session."
  (agent-remote-test--with-session buffer
    (let ((agent-session-input-state-functions
           (list (agent-remote-test--input-state (list :box t))))
          submitted)
      (cl-letf (((symbol-function 'agent-submit)
                 (lambda (text buf) (setq submitted (list text buf)))))
        (agent-remote-test--with-server
          (let ((response (agent-remote-test--http
                           "POST" "/api/send"
                           (json-serialize (list :id (buffer-name buffer)
                                                 :text "¿sí?"))
                           '("X-Agent-Remote: 1"))))
            (should (= (agent-remote-test--status response) 200))
            (should (equal submitted (list "¿sí?" buffer)))))))))

(ert-deftest agent-remote-test-send-counts-as-a-typed-prompt ()
  "A reply sent from the page counts as a prompt the user typed, once sent."
  (agent-remote-test--with-session buffer
    (let ((state (list :box t))
          (agent-session-event-functions nil)
          events)
      (add-hook 'agent-session-event-functions
                (lambda (buf event) (push (cons event buf) events)))
      (let ((agent-session-input-state-functions
             (list (lambda (_buffer) state))))
        (cl-letf (((symbol-function 'agent-submit) #'ignore))
          (agent-remote-test--with-server
            (agent-remote-test--http
             "POST" "/api/send"
             (json-serialize (list :id (buffer-name buffer) :text "go on"))
             '("X-Agent-Remote: 1"))
            (should (member (cons 'user-submit buffer) events))
            (setq events nil
                  state (list :dialog t))
            (should (= (agent-remote-test--status
                        (agent-remote-test--http
                         "POST" "/api/send"
                         (json-serialize (list :id (buffer-name buffer)
                                               :text "go on"))
                         '("X-Agent-Remote: 1")))
                       400))
            (should-not (assq 'user-submit events))))))))

(ert-deftest agent-remote-test-send-refuses-while-a-dialog-shows ()
  "Text is not sent to a session whose screen shows a dialog.
The dialog would take the text as keystrokes: its first characters would
answer or dismiss it, and only the rest would reach the prompt."
  (agent-remote-test--with-session buffer
    (let ((agent-session-input-state-functions
           (list (agent-remote-test--input-state (list :dialog t))))
          submitted)
      (cl-letf (((symbol-function 'agent-submit)
                 (lambda (text buf) (setq submitted (list text buf)))))
        (agent-remote-test--with-server
          (let ((response (agent-remote-test--http
                           "POST" "/api/send"
                           (json-serialize (list :id (buffer-name buffer)
                                                 :text "a long reply"))
                           '("X-Agent-Remote: 1"))))
            (should (= (agent-remote-test--status response) 400))
            (should (string-match-p "dialog"
                                    (alist-get 'error
                                               (agent-remote-test--json response))))
            (should-not submitted)))))))

(ert-deftest agent-remote-test-send-sets-unsent-text-aside ()
  "A reply goes past text left unsent in the box, set aside beforehand."
  (agent-remote-test--with-session buffer
    (let* ((agent-session-input-state-functions
            (list (agent-remote-test--input-state
                   (list :box t :input "half a thought"))))
           calls
           (agent-session-draft-aside-functions
            (list (lambda (buf) (push (list 'aside buf) calls) t))))
      (cl-letf (((symbol-function 'agent-submit)
                 (lambda (text buf) (push (list text buf) calls))))
        (should (equal (agent-remote--send
                        (list :body (json-serialize
                                     (list :id (buffer-name buffer)
                                           :text "hi"))))
                       '(:ok t)))
        (should (equal (nreverse calls)
                       (list (list 'aside buffer) (list "hi" buffer))))))))

(ert-deftest agent-remote-test-send-keeps-a-draft-while-the-lock-is-active ()
  "A draft is not set aside for a reply that the anger lock stops."
  (agent-remote-test--with-session buffer
    (let* ((agent-session-input-state-functions
            (list (agent-remote-test--input-state
                   (list :box t :input "half a thought"))))
           aside
           (agent-session-draft-aside-functions
            (list (lambda (_) (setq aside t)))))
      (cl-letf (((symbol-function 'agent-anger-lock-refusal)
                 (lambda () "locked"))
                ((symbol-function 'agent-submit) #'ignore))
        (should-error (agent-remote--send
                       (list :body (json-serialize
                                    (list :id (buffer-name buffer)
                                          :text "hi"))))
                      :type 'user-error)
        (should-not aside)))))

(ert-deftest agent-remote-test-send-refuses-over-a-draft-it-cannot-set-aside ()
  "A reply is not sent over unsent text that no backend can set aside.
It would be joined to what is already in the box."
  (agent-remote-test--with-session buffer
    (let ((agent-session-input-state-functions
           (list (agent-remote-test--input-state
                  (list :box t :input "half a thought"))))
          (agent-session-draft-aside-functions nil)
          submitted)
      (cl-letf (((symbol-function 'agent-submit)
                 (lambda (text buf) (setq submitted (list text buf)))))
        (let ((err (should-error
                    (agent-remote--send
                     (list :body (json-serialize
                                  (list :id (buffer-name buffer) :text "hi"))))
                    :type 'user-error)))
          (should (equal (cadr err) "Not sent: input box holds unsent text")))
        (should-not submitted)))))

(ert-deftest agent-remote-test-send-refuses-while-the-anger-lock-is-active ()
  "Text is not sent while the anger lock is active, and the page is told why.
The session's hook would block it, and the page would show as sent a
reply that was lost.  The same text goes once the lock has expired."
  (agent-remote-test--with-session buffer
    (let ((agent-session-input-state-functions
           (list (agent-remote-test--input-state (list :box t))))
          (request (list :body (json-serialize
                                (list :id (buffer-name buffer) :text "hi"))))
          submitted)
      (cl-letf (((symbol-function 'agent-submit)
                 (lambda (text buf) (setq submitted (list text buf)))))
        (agent-test-helper-with-anger-lock 30
          (should (string-match-p
                   "\\`Not sent: the anger lock is active for another [0-9]+ s\\'"
                   (cadr (should-error (agent-remote--send request)
                                       :type 'user-error))))
          (should-not submitted)
          (should-not agent--anger-lock-queue)
          (agent-test-helper-set-anger-lock -1)
          (should (equal (agent-remote--send request) '(:ok t)))
          (should (equal submitted (list "hi" buffer))))))))

(ert-deftest agent-remote-test-send-rejects-unknown-session ()
  "Sending to a buffer that is not a session is refused."
  (agent-remote-test--with-session _buffer
    (agent-remote-test--with-server
      (let ((response (agent-remote-test--http
                       "POST" "/api/send"
                       "{\"id\":\"*scratch*\",\"text\":\"hi\"}"
                       '("X-Agent-Remote: 1"))))
        (should (= (agent-remote-test--status response) 400))))))

(ert-deftest agent-remote-test-key-sends-terminal-sequence ()
  "The key endpoint sends the mapped sequence to the session terminal."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer (setq-local eat-terminal 'fake-terminal))
    (let (sent)
      (cl-letf (((symbol-function 'eat-term-send-string)
                 (lambda (terminal string) (setq sent (list terminal string)))))
        (agent-session-send-key buffer "down")
        (should (equal sent '(fake-terminal "\e[B")))))))

(ert-deftest agent-remote-test-escape-goes-through-backend-interrupt ()
  "Escape uses the backend's interrupt function, even without a terminal."
  (agent-remote-test--with-session buffer
    (let* (called-with
           (backend (agent-backend--create
                     :interrupt (lambda (buf) (setq called-with buf)))))
      (cl-letf (((symbol-function 'agent-backend) (lambda (_) backend))
                ((symbol-function 'eat-term-send-string)
                 (lambda (&rest _) (error "Should not send raw escape"))))
        (agent-session-send-key buffer "esc")
        (should (eq called-with buffer))))))

(ert-deftest agent-remote-test-escape-without-interrupt-is-raw ()
  "Escape to a backend without an interrupt function goes to the terminal."
  (agent-remote-test--with-session buffer
    (with-current-buffer buffer (setq-local eat-terminal 'fake-terminal))
    (let (sent)
      (cl-letf (((symbol-function 'agent-backend)
                 (lambda (_) (agent-backend--create)))
                ((symbol-function 'eat-term-send-string)
                 (lambda (terminal string) (setq sent (list terminal string)))))
        (agent-session-send-key buffer "esc")
        (should (equal sent '(fake-terminal "\e")))))))

(ert-deftest agent-remote-test-keys-need-a-terminal ()
  "A key other than escape to a session without a terminal is refused."
  (agent-remote-test--with-session buffer
    (should-error (agent-session-send-key buffer "down") :type 'user-error)))

(ert-deftest agent-remote-test-output-says-whether-session-takes-keys ()
  "The output endpoint says whether the session has a terminal."
  (agent-remote-test--with-session buffer
    (agent-remote-test--with-server
      (let ((query (concat "/api/output?id="
                           (url-hexify-string (buffer-name buffer)))))
        (should (eq (alist-get 'terminal (agent-remote-test--json
                                          (agent-remote-test--http "GET" query)))
                    :false))
        (with-current-buffer buffer (setq-local eat-terminal 'fake-terminal))
        (cl-letf (((symbol-function 'eat-term-size) (lambda (_) '(140 . 40))))
          (let ((response (agent-remote-test--json
                           (agent-remote-test--http "GET" query))))
            (should (eq (alist-get 'terminal response) t))
            (should (equal (alist-get 'columns response) 140))))))))

(ert-deftest agent-remote-test-every-digit-is-a-key ()
  "A dialog's option or a notice's can have any digit."
  (dolist (digit (number-sequence 0 9))
    (should (equal (cdr (assoc (number-to-string digit) agent-session-keys))
                   (number-to-string digit)))))

(ert-deftest agent-remote-test-unknown-key-rejected ()
  "A key name outside the allowed set is refused."
  (agent-remote-test--with-session buffer
    (agent-remote-test--with-server
      (let ((response (agent-remote-test--http
                       "POST" "/api/key"
                       (json-serialize (list :id (buffer-name buffer)
                                             :key "rm -rf"))
                       '("X-Agent-Remote: 1"))))
        (should (= (agent-remote-test--status response) 400))))))

(ert-deftest agent-remote-test-accounts-lists-choices-with-usage ()
  "The accounts endpoint lists pools and accounts with their usage."
  (agent-remote-test--with-session buffer
    (cl-letf (((symbol-function 'agent-account-current) (lambda (_) "p"))
              ((symbol-function 'agent-account-selection-names)
               (lambda (_) '("p" "e1")))
              ((symbol-function 'agent-account-pool-p)
               (lambda (_ name) (equal name "p")))
              ((symbol-function 'agent-account-pool-members)
               (lambda (&rest _) '("e1")))
              ((symbol-function 'agent-usage-get)
               (lambda (&rest _) (list :weekly-pct 100.0 :session-pct 20.0
                                       :fetched-at (float-time))))
              ((symbol-function 'agent-account-logged-in-p) (lambda (&rest _) t)))
      (agent-remote-test--with-server
        (let* ((data (agent-remote-test--json
                      (agent-remote-test--http
                       "GET" (concat "/api/accounts?id="
                                     (url-hexify-string (buffer-name buffer))))))
               (choices (alist-get 'choices data)))
          (should (equal (alist-get 'account data) "personal"))
          (should (equal (alist-get 'selected data) "p"))
          (should (equal (mapcar (lambda (c) (alist-get 'name c)) choices)
                         '("p" "e1")))
          (should (equal (alist-get 'members (car choices)) '("e1")))
          (should (eq (alist-get 'limited (cadr choices)) t))
          (should (equal (alist-get 'weekly (cadr choices)) 100.0)))))))

(ert-deftest agent-remote-test-restart-uses-chosen-account ()
  "The restart endpoint restarts the session with the chosen account."
  (agent-remote-test--with-session buffer
    (let (called)
      (cl-letf (((symbol-function 'agent-restart-with-account)
                 (lambda (buf account) (setq called (list buf account)) buf)))
        (agent-remote-test--with-server
          (let ((response (agent-remote-test--http
                           "POST" "/api/restart"
                           (json-serialize (list :id (buffer-name buffer)
                                                 :account "work"))
                           '("X-Agent-Remote: 1"))))
            (should (= (agent-remote-test--status response) 200))
            (should (equal (alist-get 'id (agent-remote-test--json response))
                           (buffer-name buffer)))
            (should (equal called (list buffer "work")))))))))

(ert-deftest agent-remote-test-backends-lists-own-backend-first ()
  "The backends endpoint offers the session's own backend first."
  (agent-remote-test--with-session buffer
    (let ((agent-backends
           (list (cons 'codex (agent-backend--create :label "Codex"))
                 (cons 'claude (agent-backend--create)))))
      (cl-letf (((symbol-function 'agent-session)
                 (lambda (_) (agent-session-create :backend 'claude
                                                   :directory "~/proj/"))))
        (agent-remote-test--with-server
          (let ((data (agent-remote-test--json
                       (agent-remote-test--http
                        "GET" (concat "/api/backends?id="
                                      (url-hexify-string
                                       (buffer-name buffer)))))))
            (should (equal (alist-get 'directory data) "~/proj/"))
            (should (equal (mapcar (lambda (c) (alist-get 'name c))
                                   (alist-get 'choices data))
                           '("claude" "codex")))
            (should (equal (mapcar (lambda (c) (alist-get 'label c))
                                   (alist-get 'choices data))
                           '("claude" "Codex")))))))))

(ert-deftest agent-remote-test-icons-maps-backends-to-their-svg ()
  "The icons endpoint gives each backend's SVG and skips one without it."
  (let ((agent-backends
         (list (cons 'codex (agent-backend--create :icon-svg "<svg>c</svg>"))
               (cons 'claude (agent-backend--create)))))
    (agent-remote-test--with-server
      (should (equal (agent-remote-test--json
                      (agent-remote-test--http "GET" "/api/icons"))
                     '((codex . "<svg>c</svg>")))))))

(ert-deftest agent-remote-test-history-says-when-transcript-is-pending ()
  "A backend that keeps transcripts promises one a new session lacks."
  (agent-remote-test--with-session buffer
    (dolist (case '((t . t) (nil . :false)))
      (let ((backend (agent-backend--create
                      :session-history (and (car case) #'ignore))))
        (cl-letf (((symbol-function 'agent-backend) (lambda (_) backend)))
          (agent-remote-test--with-server
            (let ((data (agent-remote-test--json
                         (agent-remote-test--http
                          "GET" (concat "/api/history?id="
                                        (url-hexify-string
                                         (buffer-name buffer)))))))
              (should (eq (alist-get 'available data) :false))
              (should (eq (alist-get 'pending data) (cdr case))))))))))

(ert-deftest agent-remote-test-backends-without-session-starts-at-option ()
  "Opened from the session list, the sheet starts in the configured folder."
  (let ((agent-backends (list (cons 'claude (agent-backend--create))))
        (agent-remote-new-session-directory "~/repos/"))
    (cl-letf (((symbol-function 'agent-account-selection-names)
               (lambda (_) '("pool" "personal" "work"))))
      (agent-remote-test--with-server
        (let ((data (agent-remote-test--json
                     (agent-remote-test--http "GET" "/api/backends"))))
          (should (equal (alist-get 'directory data) "~/repos/"))
          (should (equal (mapcar (lambda (c) (alist-get 'name c))
                                 (alist-get 'choices data))
                         '("claude")))
          (should (equal (alist-get 'accounts (car (alist-get 'choices data)))
                         '("pool" "personal" "work"))))))))

(defun agent-remote-test--bookmark (path bookmarked)
  "Ask the server to set PATH's bookmark to BOOKMARKED; return the response."
  (agent-remote-test--http
   "POST" "/api/bookmark"
   (json-serialize (list :path path :bookmarked bookmarked))
   '("X-Agent-Remote: 1")))

(ert-deftest agent-remote-test-bookmarks-from-emacs-and-the-phone ()
  "Bookmarks set in Emacs come first; the phone adds and removes its own."
  (let* ((root (file-name-as-directory
                (file-truename (make-temp-file "agent-remote" t))))
         (agent-remote-bookmarks-file (expand-file-name "bookmarks.eld" root))
         (set (expand-file-name "set" root))
         (added (abbreviate-file-name (expand-file-name "added/" root)))
         (agent-remote-folder-bookmarks (list set))
         (agent-backends (list (cons 'claude (agent-backend--create)))))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-selection-names) #'ignore))
          (make-directory set)
          (make-directory added)
          (agent-remote-test--with-server
            (let ((paths (lambda (response)
                           (mapcar (lambda (m) (list (alist-get 'path m)
                                                     (alist-get 'removable m)))
                                   (alist-get 'bookmarks
                                              (agent-remote-test--json response))))))
              (should (equal (funcall paths (agent-remote-test--http "GET" "/api/backends"))
                             (list (list (abbreviate-file-name (concat set "/")) :false))))
              ;; Adding twice keeps one, and a folder set in Emacs is not added.
              (agent-remote-test--bookmark added t)
              (agent-remote-test--bookmark set t)
              (should (equal (funcall paths (agent-remote-test--bookmark added t))
                             (list (list (abbreviate-file-name (concat set "/")) :false)
                                   (list added t))))
              (should (equal (agent--read-data-file agent-remote-bookmarks-file)
                             (list added)))
              ;; Only the phone's own can be removed.
              (should (= (agent-remote-test--status
                          (agent-remote-test--bookmark set :false))
                         400))
              (should (equal (funcall paths (agent-remote-test--bookmark added :false))
                             (list (list (abbreviate-file-name (concat set "/")) :false))))
              (should (= (agent-remote-test--status
                          (agent-remote-test--bookmark
                           (expand-file-name "missing/" root) t))
                         400)))))
      (delete-directory root t))))

(ert-deftest agent-remote-test-directories-lists-folders ()
  "The directories endpoint lists folders and links to them, and no files."
  (let ((root (file-name-as-directory
               (file-truename (make-temp-file "agent-remote" t)))))
    (unwind-protect
        (progn
          (dolist (name '("beta" "Alpha" ".hidden"))
            (make-directory (expand-file-name name root)))
          (write-region "" nil (expand-file-name "file.txt" root))
          (make-symbolic-link (expand-file-name "beta" root)
                              (expand-file-name "link" root))
          (make-symbolic-link (expand-file-name "missing" root)
                              (expand-file-name "broken" root))
          (make-symbolic-link (expand-file-name "file.txt" root)
                              (expand-file-name "file-link" root))
          (agent-remote-test--with-server
            (let ((data (agent-remote-test--json
                         (agent-remote-test--http
                          "GET" (concat "/api/directories?path="
                                        (url-hexify-string root))))))
              (should (equal (alist-get 'path data)
                             (abbreviate-file-name root)))
              (should (equal (alist-get 'parent data)
                             (abbreviate-file-name
                              (file-name-directory
                               (directory-file-name root)))))
              (should (equal (mapcar (lambda (folder) (alist-get 'name folder))
                                     (alist-get 'folders data))
                             '(".hidden" "Alpha" "beta" "link")))
              (should (seq-every-p (lambda (folder)
                                     (natnump (alist-get 'modified folder)))
                                   (alist-get 'folders data))))))
      (delete-directory root t))))

(ert-deftest agent-remote-test-directories-give-modification-times ()
  "Each folder carries its own modification time, a link its target's."
  (let ((root (file-name-as-directory
               (file-truename (make-temp-file "agent-remote" t)))))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "old" root))
          (make-directory (expand-file-name "new" root))
          (set-file-times (expand-file-name "old" root) 1000000000)
          (set-file-times (expand-file-name "new" root) 1700000000)
          (make-symbolic-link (expand-file-name "old" root)
                              (expand-file-name "link" root))
          (agent-remote-test--with-server
            (let ((folders (alist-get 'folders
                                      (agent-remote-test--json
                                       (agent-remote-test--http
                                        "GET" (concat "/api/directories?path="
                                                      (url-hexify-string root)))))))
              (should (equal (mapcar (lambda (folder)
                                       (cons (alist-get 'name folder)
                                             (alist-get 'modified folder)))
                                     folders)
                             '(("link" . 1000000000) ("new" . 1700000000)
                               ("old" . 1000000000)))))))
      (delete-directory root t))))

(ert-deftest agent-remote-test-directories-root-has-no-parent ()
  "The file system's root has no folder above it."
  (agent-remote-test--with-server
    (let ((data (agent-remote-test--json
                 (agent-remote-test--http
                  "GET" "/api/directories?path=%2F"))))
      (should (equal (alist-get 'path data) "/"))
      (should (eq (alist-get 'parent data) :null)))))

(ert-deftest agent-remote-test-directories-refuses-non-folders ()
  "A missing path, a missing folder and a file are client errors."
  (let ((file (make-temp-file "agent-remote")))
    (unwind-protect
        (agent-remote-test--with-server
          (dolist (query (list ""
                               "?path=%2Fno%2Fsuch%2Ffolder"
                               (concat "?path=" (url-hexify-string file))))
            (should (= (agent-remote-test--status
                        (agent-remote-test--http
                         "GET" (concat "/api/directories" query)))
                       400))))
      (delete-file file))))

(ert-deftest agent-remote-test-directories-never-opens-a-remote-path ()
  "A remote-looking path is an ordinary missing folder, with no handler run."
  (let ((file-name-handler-alist
         (cons (cons "\\`/fake:" (lambda (&rest _) (error "Handler ran")))
               file-name-handler-alist)))
    (agent-remote-test--with-server
      (should (= (agent-remote-test--status
                  (agent-remote-test--http
                   "GET" "/api/directories?path=%2Ffake%3Ahost%3A%2F"))
                 400)))))

(ert-deftest agent-remote-test-new-starts-session-in-directory ()
  "The new endpoint starts a session in the chosen folder and returns it."
  (agent-remote-test--with-session buffer
    (let ((directory (file-name-as-directory temporary-file-directory))
          called)
      (cl-letf (((symbol-function 'agent-start-session-in)
                 (lambda (dir backend &optional account)
                   (setq called (list dir backend account))
                   buffer)))
        (agent-remote-test--with-server
          (let ((response (agent-remote-test--http
                           "POST" "/api/new"
                           (json-serialize (list :directory directory
                                                 :backend "codex"))
                           '("X-Agent-Remote: 1"))))
            (should (= (agent-remote-test--status response) 200))
            (should (equal (alist-get 'id (agent-remote-test--json response))
                           (buffer-name buffer)))
            (should (equal (alist-get 'name (agent-remote-test--json response))
                           (agent-display-name buffer)))
            (should (equal called
                           (list (abbreviate-file-name
                                  (expand-file-name directory))
                                 'codex nil)))))))))

(ert-deftest agent-remote-test-new-passes-the-chosen-account ()
  "The new endpoint starts the session under the account the phone chose."
  (agent-remote-test--with-session buffer
    (let (called)
      (cl-letf (((symbol-function 'agent-start-session-in)
                 (lambda (_dir backend &optional account)
                   (setq called (list backend account))
                   buffer)))
        (agent-remote-test--with-server
          (should (= (agent-remote-test--status
                      (agent-remote-test--http
                       "POST" "/api/new"
                       (json-serialize
                        (list :directory temporary-file-directory
                              :backend "claude" :account "work"))
                       '("X-Agent-Remote: 1")))
                     200))
          (should (equal called '(claude "work"))))))))

(ert-deftest agent-remote-test-report-answers-once-filed ()
  "The report endpoint answers with the issue's URL once it is filed.
Filing is asynchronous, so the response waits for it."
  (let (filed)
    (cl-letf (((symbol-function 'agent-report-file)
               (lambda (text origin on-success _on-failure)
                 (setq filed (list text origin))
                 (run-with-timer 0.2 nil on-success
                                 "https://github.com/o/r/issues/1"))))
      (agent-remote-test--with-server
        (let ((response (agent-remote-test--http
                         "POST" "/api/report"
                         (json-serialize (list :text "  Add sorting \n"))
                         '("X-Agent-Remote: 1"))))
          (should (= (agent-remote-test--status response) 200))
          (should (equal (alist-get 'url (agent-remote-test--json response))
                         "https://github.com/o/r/issues/1"))
          (should (equal filed '("Add sorting" "the phone"))))))))

(ert-deftest agent-remote-test-report-says-why-not-filed ()
  "A report that could not be filed answers with the reason."
  (cl-letf (((symbol-function 'agent-report-file)
             (lambda (_text _origin _on-success on-failure)
               (funcall on-failure "not logged in"))))
    (agent-remote-test--with-server
      (let ((response (agent-remote-test--http
                       "POST" "/api/report"
                       (json-serialize (list :text "x"))
                       '("X-Agent-Remote: 1"))))
        (should (= (agent-remote-test--status response) 502))
        (should (equal (alist-get 'error (agent-remote-test--json response))
                       "not logged in"))))))

(ert-deftest agent-remote-test-report-refuses-empty-text ()
  "The report endpoint files nothing without a report."
  (cl-letf (((symbol-function 'agent-report-file)
             (lambda (&rest _) (error "Should not file"))))
    (agent-remote-test--with-server
      (let ((response (agent-remote-test--http
                       "POST" "/api/report"
                       (json-serialize (list :text " "))
                       '("X-Agent-Remote: 1"))))
        (should (= (agent-remote-test--status response) 400))))))

(ert-deftest agent-remote-test-new-refuses-missing-folder ()
  "The new endpoint starts nothing in a folder that does not exist."
  (let (called)
    (cl-letf (((symbol-function 'agent-start-session-in)
               (lambda (&rest _) (setq called t))))
      (agent-remote-test--with-server
        (should (= (agent-remote-test--status
                    (agent-remote-test--http
                     "POST" "/api/new"
                     (json-serialize (list :directory "/no/such/folder"
                                           :backend "claude"))
                     '("X-Agent-Remote: 1")))
                   400))
        (should-not called)))))

(ert-deftest agent-remote-test-attach-saves-image ()
  "The attach endpoint saves an image byte for byte in a private file."
  (let ((bytes (concat "\xff\xd8\xff" (unibyte-string 0 200 255 10 13))))
    (agent-remote-test--with-server
      (let* ((response (agent-remote-test--http
                        "POST" "/api/attach"
                        (json-serialize
                         (list :data (base64-encode-string bytes t)))
                        '("X-Agent-Remote: 1")))
             (file (alist-get 'path (agent-remote-test--json response))))
        (unwind-protect
            (progn
              (should (= (agent-remote-test--status response) 200))
              (should (string-suffix-p ".jpg" file))
              (should (= (file-modes file) #o600))
              (should (equal (with-temp-buffer
                               (set-buffer-multibyte nil)
                               (insert-file-contents-literally file)
                               (buffer-string))
                             bytes)))
          (delete-file file))))))

(ert-deftest agent-remote-test-attach-recognizes-png ()
  "A PNG signature gets a PNG file name."
  (should (equal (agent-remote--image-extension "\x89PNG\r\n\x1a\nrest") ".png")))

(ert-deftest agent-remote-test-attach-refuses-other-data ()
  "Anything but a JPEG or PNG image, of a usable size, is refused."
  (cl-letf (((symbol-function 'make-temp-file)
             (lambda (&rest _) (error "A file was created"))))
    (agent-remote-test--with-server
      (dolist (data (list (base64-encode-string "#!/bin/sh\n" t)
                          "not base64!"
                          7
                          (make-string (1+ agent-remote--attachment-limit) ?A)))
        (should (= (agent-remote-test--status
                    (agent-remote-test--http
                     "POST" "/api/attach"
                     (json-serialize (list :data data))
                     '("X-Agent-Remote: 1")))
                   400))))))

(ert-deftest agent-remote-test-exit-passes-skills-choice ()
  "The exit endpoint skips the before-exit skills only when told to."
  (agent-remote-test--with-session buffer
    (let (calls)
      (cl-letf (((symbol-function 'agent-exit-buffer)
                 (lambda (buf without-skills) (push (list buf without-skills) calls))))
        (agent-remote-test--with-server
          (dolist (skills '(t :false))
            (should (= (agent-remote-test--status
                        (agent-remote-test--http
                         "POST" "/api/exit"
                         (json-serialize (list :id (buffer-name buffer)
                                               :skills skills))
                         '("X-Agent-Remote: 1")))
                       200))))
        (should (equal (reverse calls) (list (list buffer nil)
                                             (list buffer t))))))))

(ert-deftest agent-remote-test-snooze-sets-the-requested-state ()
  "The snooze endpoint toggles only when the session is in the other state."
  (agent-remote-test--with-session buffer
    (let (snoozed calls)
      (cl-letf (((symbol-function 'agent-session-snoozed-p)
                 (lambda (_) snoozed))
                ((symbol-function 'agent-toggle-snooze)
                 (lambda (buf &optional hours)
                   (push (list buf hours) calls)
                   (setq snoozed (not snoozed)))))
        (agent-remote-test--with-server
          (dolist (wanted '(t t :false :false))
            (should (= (agent-remote-test--status
                        (agent-remote-test--http
                         "POST" "/api/snooze"
                         (json-serialize (list :id (buffer-name buffer)
                                               :snoozed wanted))
                         '("X-Agent-Remote: 1")))
                       200))
            (should (eq snoozed (eq wanted t)))))
        (should (equal calls (list (list buffer nil) (list buffer nil))))))))

(ert-deftest agent-remote-test-settings-are-listed-and-changed ()
  "The settings endpoint lists a session's choices and changes one."
  (agent-remote-test--with-session buffer
    (let (changes)
      (cl-letf (((symbol-function 'agent-session-settings)
                 (lambda (_) (list :models '(("opus" . "Opus") ("fable" . "Fable"))
                                   :model "opus" :efforts '("low" "high"))))
                ((symbol-function 'agent-change-session-setting)
                 (lambda (&rest change)
                   (when (equal (nth 2 change) "bad") (user-error "Refused"))
                   (push change changes))))
        (agent-remote-test--with-server
          (let ((listed (agent-remote-test--json
                         (agent-remote-test--http
                          "GET" (concat "/api/settings?id="
                                        (url-hexify-string (buffer-name buffer)))))))
            (should (equal (alist-get 'models listed)
                           '(((name . "opus") (label . "Opus"))
                             ((name . "fable") (label . "Fable")))))
            (should (equal (alist-get 'efforts listed) '("low" "high")))
            (should (equal (alist-get 'modelName listed) "Opus 5.5"))
            (should (eq (alist-get 'locked listed) :null)))
          (pcase-dolist (`(,setting ,value ,status)
                         '(("model" "fable" 200) ("effort" "low" 200)
                           ("fast" t 200) ("fast" :false 200)
                           ("model" "bad" 400) ("other" "x" 400)))
            (should (= status
                       (agent-remote-test--status
                        (agent-remote-test--http
                         "POST" "/api/settings"
                         (json-serialize (list :id (buffer-name buffer)
                                               :setting setting :value value))
                         '("X-Agent-Remote: 1"))))))
          (should (equal (reverse changes)
                         (list (list buffer 'model "fable")
                               (list buffer 'effort "low")
                               (list buffer 'fast t)
                               (list buffer 'fast nil)))))))))

(defmacro agent-remote-test--with-notify-sessions (names &rest body)
  "Run BODY with a session buffer for each of NAMES and no saved choice.
Bind `notifying' to a function returning the names that notify, and
`choose' to one that posts its arguments, a plist, to the endpoint and
returns whether any session still notifies."
  (declare (indent 1))
  `(let* ((agent-remote-notify-file (make-temp-name
                                     (expand-file-name "notify" temporary-file-directory)))
          (buffers (mapcar #'get-buffer-create ,names)))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-session-buffers)
                    (lambda () (seq-filter #'buffer-live-p buffers)))
                   ((symbol-function 'agent-display-name) #'buffer-name))
           (cl-flet ((notifying ()
                       (mapcar #'buffer-name
                               (seq-filter #'agent-remote--notifies-p
                                           (agent-session-buffers))))
                     (choose (&rest body)
                       (plist-get (agent-remote--notify
                                   (list :body (json-serialize body)))
                                  :any)))
             ,@body))
       (mapc #'kill-buffer (seq-filter #'buffer-live-p buffers))
       (when (file-exists-p agent-remote-notify-file)
         (delete-file agent-remote-notify-file)))))

(ert-deftest agent-remote-test-notify-is-chosen-per-session ()
  "A session's choice leaves the others alone, and one for all covers all."
  (agent-remote-test--with-notify-sessions '("nt-a" "nt-b" "nt-c")
    (should (equal (notifying) '("nt-a" "nt-b" "nt-c")))
    (should (eq (choose :id "nt-a" :on :false) t))
    (choose :id "nt-a" :on :false)
    (should (equal (notifying) '("nt-b" "nt-c")))
    (choose :id "nt-a" :on t)
    (should (equal (notifying) '("nt-a" "nt-b" "nt-c")))
    (choose :id "nt-b" :on t :only t)
    (should (equal (notifying) '("nt-b")))
    (choose :id "nt-c" :on t)
    (should (equal (notifying) '("nt-b" "nt-c")))
    (choose :on t)
    (should (equal (notifying) '("nt-a" "nt-b" "nt-c")))
    (should (eq (choose :on :false) :false))
    (should-not (notifying))
    (should-error (choose :id "nt-none" :on t) :type 'user-error)))

(ert-deftest agent-remote-test-notify-off-for-the-last-covers-new-sessions ()
  "Turning the last session off leaves a new one off, and a name outlives it."
  (agent-remote-test--with-notify-sessions '("nt-a" "nt-b")
    (choose :id "nt-a" :on :false)
    (should (eq (choose :id "nt-b" :on :false) :false))
    (push (get-buffer-create "nt-new") buffers)
    (should-not (notifying))
    (choose :id "nt-a" :on t)
    (kill-buffer "nt-a")
    (setq buffers (list (get-buffer-create "nt-a")))
    (should (equal (notifying) '("nt-a")))))

(ert-deftest agent-remote-test-notify-for-all-holds-without-sessions ()
  "Turning notifications on with no session running keeps them on."
  (agent-remote-test--with-notify-sessions nil
    (should (eq (choose :on t) t))
    (should (car (agent-remote--notify-choice)))))

(ert-deftest agent-remote-test-silenced-session-records-nothing ()
  "The phone gets only the notifications of the sessions that notify."
  (agent-remote-test--with-notify-sessions '("nt-a" "nt-b")
    (let ((agent-remote--notifications nil)
          (agent-remote--notification-seq 0)
          (agent-remote--notification-waiters nil))
      (choose :id "nt-a" :on :false)
      (agent-remote--record-notification "a" "m" (get-buffer "nt-a") t)
      (agent-remote--record-notification "b" "m" (get-buffer "nt-b") nil)
      (agent-remote--record-notification "none" "m" nil nil)
      (should (equal (mapcar (lambda (n) (plist-get n :title))
                             agent-remote--notifications)
                     '("none" "b"))))))

(ert-deftest agent-remote-test-connections-are-cleaned-up ()
  "Closed client connections do not accumulate as processes."
  (agent-remote-test--with-server
    (dotimes (_ 3) (agent-remote-test--http "GET" "/api/sessions"))
    (accept-process-output nil 0.2)
    (should-not (cl-find-if (lambda (p)
                              (and (string-prefix-p "agent-remote" (process-name p))
                                   (not (eq p agent-remote--server))
                                   (not (string-prefix-p "agent-remote-test"
                                                         (process-name p)))))
                            (process-list)))))

;;;; App Nap

(defmacro agent-remote-test--with-defaults (settings &rest body)
  "Run BODY with `defaults' reading and writing the alist SETTINGS.
Keys are (DOMAIN . KEY) pairs; the variable `settings' holds them."
  (declare (indent 1))
  `(let ((settings ,settings)
         (invocation-directory "/Applications/Emacs.app/Contents/MacOS/")
         (system-type 'darwin))
     (cl-letf (((symbol-function 'file-exists-p) (lambda (_) t))
               ((symbol-function 'agent-remote--defaults)
                (lambda (verb domain key &rest _)
                  (pcase verb
                    ("read" (cdr (assoc (cons domain key) settings)))
                    ("write" (push (cons (cons domain key) "1") settings)
                     "")))))
       ,@body)))

(ert-deftest agent-remote-test-warns-while-app-nap-is-on ()
  "Turning the mode on warns when App Nap can throttle Emacs, and only then."
  (dolist (case '((nil . t) ("1" . nil)))
    (let (warned)
      (agent-remote-test--with-defaults
          `((("/Applications/Emacs.app/Contents/Info" . "CFBundleIdentifier")
             . "org.gnu.Emacs")
            (("org.gnu.Emacs" . "NSAppSleepDisabled") . ,(car case)))
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (&rest _) (setq warned t))))
          (agent-remote--warn-about-app-nap)))
      (should (eq warned (cdr case))))))

(ert-deftest agent-remote-test-disable-app-nap-writes-the-default ()
  "The command turns App Nap off for the app running Emacs."
  (agent-remote-test--with-defaults
      '((("/Applications/Emacs.app/Contents/Info" . "CFBundleIdentifier")
         . "org.gnu.Emacs"))
    (agent-remote-disable-app-nap)
    (should (agent-remote--app-nap-disabled-p "org.gnu.Emacs"))))

(ert-deftest agent-remote-test-no-app-nap-warning-off-macos ()
  "Outside macOS there is no bundle and no warning."
  (let ((system-type 'gnu/linux))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (&rest _) (error "Should not warn"))))
      (should-not (agent-remote--bundle-id))
      (agent-remote--warn-about-app-nap))))

;;;; Notifications

(defmacro agent-remote-test--with-notifications (&rest body)
  "Run BODY with an empty notification feed of its own."
  (declare (indent 0))
  `(let ((agent-remote--notifications nil)
         (agent-remote--notification-seq 0)
         (agent-remote--notification-epoch "e1")
         (agent-remote-notify-file (make-temp-name
                                    (expand-file-name "notify" temporary-file-directory)))
         (agent-remote--notification-waiters nil))
     ,@body))

(defun agent-remote-test--notifications (query)
  "Return the parsed reply to a notifications request with QUERY."
  (agent-remote-test--json
   (agent-remote-test--http "GET" (concat "/api/notifications?" query))))

(ert-deftest agent-remote-test-notify-reaches-feed ()
  "A notification from `agent-notify' is kept for the phone with its session."
  (agent-remote-test--with-notifications
    (agent-remote-test--with-session buffer
      (let ((agent-notify-functions '(agent-remote--record-notification))
            (agent-alert-on-ready nil))
        (cl-letf (((symbol-function 'message) #'ignore))
          (agent-notify "Claude Code ready" "proj: waiting" nil nil buffer)))
      (let ((n (car agent-remote--notifications)))
        (should (= (plist-get n :seq) 1))
        (should (equal (plist-get n :id) (buffer-name buffer)))
        (should (equal (plist-get n :name) "proj"))
        (should (equal (plist-get n :title) "Claude Code ready"))
        (should (eq (plist-get n :blocking) :false))))))

(ert-deftest agent-remote-test-feed-keeps-latest ()
  "The feed keeps only the latest `agent-remote--notification-limit'."
  (agent-remote-test--with-notifications
    (dotimes (_ (+ agent-remote--notification-limit 5))
      (agent-remote--record-notification "t" "m" nil nil))
    (should (= (length agent-remote--notifications)
               agent-remote--notification-limit))
    (should (= (plist-get (car (last agent-remote--notifications)) :seq) 6))))

(ert-deftest agent-remote-test-notifications-sync-and-since ()
  "Without `after' only the latest number comes back; with it, what is newer."
  (agent-remote-test--with-notifications
    (agent-remote--record-notification "one" "m" nil 'blocking)
    (agent-remote--record-notification "two" "m" nil nil)
    (agent-remote-test--with-server
      (let ((sync (agent-remote-test--notifications "")))
        (should (equal (alist-get 'epoch sync) "e1"))
        (should (= (alist-get 'last sync) 2))
        (should-not (alist-get 'notifications sync)))
      (let ((since (agent-remote-test--notifications "epoch=e1&after=1")))
        (should (equal (mapcar (lambda (n) (alist-get 'title n))
                               (alist-get 'notifications since))
                       '("two"))))
      (let ((other (agent-remote-test--notifications "epoch=old&after=7")))
        (should (equal (mapcar (lambda (n) (alist-get 'title n))
                               (alist-get 'notifications other))
                       '("one" "two")))
        (should (eq (alist-get 'blocking
                               (car (alist-get 'notifications other)))
                    t))))))

(ert-deftest agent-remote-test-notifications-wait-for-one ()
  "A waiting request is answered when a notification arrives."
  (agent-remote-test--with-notifications
    (agent-remote-test--with-server
      (let* ((port (process-contact agent-remote--server :service))
             (response "")
             (client (make-network-process
                      :name "agent-remote-test-wait" :host "127.0.0.1"
                      :service port :coding 'binary
                      :filter (lambda (_proc data)
                                (setq response (concat response data))))))
        (unwind-protect
            (progn
              (process-send-string
               client
               (format (concat "GET /api/notifications?epoch=e1&after=0&wait=1"
                               " HTTP/1.1\r\nHost: %s\r\n"
                               "Connection: close\r\n\r\n")
                       (process-get agent-remote--server :authority)))
              (accept-process-output nil 0.3)
              (should (equal response ""))
              (should (= (length agent-remote--notification-waiters) 1))
              (agent-remote--record-notification "ready" "m" nil nil)
              (with-timeout (5 (error "No response from server"))
                (while (process-live-p client)
                  (accept-process-output nil 0.05)))
              (should-not agent-remote--notification-waiters)
              (should (equal (mapcar (lambda (n) (alist-get 'title n))
                                     (alist-get 'notifications
                                                (agent-remote-test--json
                                                 response)))
                             '("ready"))))
          (delete-process client))))))

(ert-deftest agent-remote-test-notifications-wait-runs-out ()
  "A waiting request is answered empty once its wait runs out."
  (agent-remote-test--with-notifications
    (let ((agent-remote--notification-wait 0.2))
      (agent-remote-test--with-server
        (let ((reply (agent-remote-test--notifications
                      "epoch=e1&after=0&wait=1")))
          (should (= (alist-get 'last reply) 0))
          (should-not (alist-get 'notifications reply))
          (should-not agent-remote--notification-waiters))))))

(ert-deftest agent-remote-test-mode-installs-notification-hook ()
  "The mode records notifications only while it is on."
  (let ((agent-notify-functions nil))
    (cl-letf (((symbol-function 'agent-remote--start) #'ignore)
              ((symbol-function 'agent-remote--stop) #'ignore)
              ((symbol-function 'agent-remote--warn-about-app-nap) #'ignore))
      (unwind-protect
          (progn
            (agent-remote-mode 1)
            (should (memq #'agent-remote--record-notification
                          agent-notify-functions))
            (agent-remote-mode -1)
            (should-not (memq #'agent-remote--record-notification
                              agent-notify-functions)))
        (agent-remote-mode -1)))))

(ert-deftest agent-remote-test-no-address-only-access ()
  (let ((agent-remote-origin "https://private.test:8444")
        (agent-remote-port t) (agent-remote--server nil)
        (agent-remote-allowed-networks '("100.65.1.1/32")))
    (unwind-protect
        (progn
          (agent-remote--start)
          (should (equal (seq-take (process-contact agent-remote--server :local) 4)
                         [127 0 0 1]))
          (should (= 403 (agent-remote-test--status
                          (agent-remote-test--http "GET" "/api/sessions"))))
          (let ((request '(:method "GET" :path "/api/sessions"
                           :headers (("host" . "private.test:8444")
                                     ("x-forwarded-proto" . "https")
                                     ("x-forwarded-for" . "100.65.1.1")))))
            (should (equal (car (agent-remote--private request)) "403 Forbidden"))
            (should (equal (car (agent-remote--private
                                 (plist-put (copy-sequence request) :path "/"))) "200 OK"))))
      (agent-remote--stop))))

(ert-deftest agent-remote-test-alerts-cannot-act-or-read ()
  (cl-letf (((symbol-function 'emacs-mobile-access-active-p) (lambda (_) t))
            ((symbol-function 'agent-remote--authority) (lambda () "test")))
    (dolist (request '((:method "POST" :path "/api/send") (:method "GET" :path "/api/output")))
      (should (equal "403 Forbidden"
                     (car (agent-remote--authorized (cons :access (cons 'alerts request)))))))
    (let ((event '(:id "absent" :title "sensitive" :name "private" :message "message text")))
      (should-not (string-match-p "sensitive\\|private\\|message text"
                                  (json-serialize (agent-remote--alert event nil) :null-object nil))))))

(ert-deftest agent-remote-test-ordinary-prompt-and-changed-dialog ()
  (with-temp-buffer
    (let* ((b (current-buffer))
           (dialog nil) (screen "One") (calls 0)
           (req '(:method "POST" :path "/api/send" :access control :enrollment ((id . "a"))
                  :operation "test" :body "{\"instance\":\"i\",\"id\":\"s\",\"key\":\"1\"}"))
           (agent-session-input-state-functions
            (list (lambda (_) (if dialog '(:dialog t) '(:box t))))))
      (cl-letf (((symbol-function 'emacs-mobile-access-active-p) (lambda (_) t))
                ((symbol-function 'agent-remote--authority) (lambda () "test"))
                ((symbol-function 'agent-remote--session-buffer) (lambda (_) b))
                ((symbol-function 'agent-remote--instance) (lambda (_) "i"))
                ((symbol-function 'agent--detect-backend) (lambda (_) 'claude-code))
                ((symbol-function 'agent--session-account-name) (lambda (_) "A"))
                ((symbol-function 'agent-remote--model) #'ignore)
                ((symbol-function 'agent-remote--effort) #'ignore)
                ((symbol-function 'agent-remote--fast-mode) #'ignore)
                ((symbol-function 'agent-remote--buffer-tail) (lambda (_) screen))
                ((symbol-function 'agent-session-screen-state) (lambda (&rest _) (list :card screen)))
                ((symbol-function 'agent-remote--redactor) (lambda () #'identity))
                ((symbol-function 'agent-remote--dispatch)
                 (lambda (_) (cl-incf calls) '("200 OK"))))
        (should (equal "200 OK" (car (agent-remote--authorized req))))
        (setq dialog t)
        (should (equal "409 Conflict" (car (agent-remote--authorized req))))
        (let ((key (plist-put (copy-sequence req) :path "/api/key")))
          (should (equal "200 OK" (car (agent-remote--authorized key))))
          (setq screen "")
          (should (equal "409 Conflict" (car (agent-remote--authorized key)))))
        (should (= 2 calls))))))

(ert-deftest agent-remote-test-actions-run-without-confirmation ()
  "Carry out every session action on the first request."
  (let ((agent-backends '((stub))) (done nil))
    (cl-letf (((symbol-function 'emacs-mobile-access-active-p) (lambda (_) t))
              ((symbol-function 'agent-remote--authority) (lambda () "test"))
              ((symbol-function 'agent-remote--session-buffer) (lambda (_) (current-buffer)))
              ((symbol-function 'agent-remote--directory) (lambda (_) temporary-file-directory))
              ((symbol-function 'agent--detect-backend) (lambda (_) 'stub))
              ((symbol-function 'agent--selected-account) (lambda (&rest _) "A"))
              ((symbol-function 'agent-account-resolve) (lambda (&rest _) "A"))
              ((symbol-function 'agent-remote--dispatch)
               (lambda (request) (push (plist-get request :path) done) '("200 OK"))))
      (dolist (path '("/api/new" "/api/report" "/api/restart" "/api/exit" "/api/settings"))
        (should (equal "200 OK"
                       (car (agent-remote--authorized
                             (list :method "POST" :path path :access 'control
                                   :enrollment '((id . "a"))
                                   :body "{\"id\":\"s\",\"backend\":\"stub\",\"text\":\"x\"}")))))
        (should (equal path (car done))))
      (should (= 5 (length done)))
      (should (equal "409 Conflict"
                     (car (agent-remote--authorized
                           (list :method "POST" :path "/api/other" :access 'control
                                 :enrollment '((id . "a")) :body "{\"id\":\"s\"}"))))))))

(ert-deftest agent-remote-test-task-review-binds-the-actual-reply ()
  (require 'agent-mobile-task)
  (with-temp-buffer
    (org-mode)
    (insert "* TODO A task\n")
    (goto-char (point-min))
    (let* ((record '((id . "d") (state . "open") (proposer . "session")
                     (items . [((question . "Reply?") (recommended . 0) (why . "Context")
                                (options . [((label . "Yes")
                                             (effect . ((kind . "send") (to . "protean:1")
                                                        (instruction . "Reply") (text . "Hello"))))]))])))
           (request '((action . "answer") (choices . [0])))
           (context '(:source "protean:1" :delivery "Only to Alice in thread T as A"))
           (draft "Current body")
           (agent-decision-draft-functions (list (lambda (_) draft)))
           (agent-decision-stale-functions nil)
           (agent-auto-backend nil)
           carried)
      (cl-letf (((symbol-function 'agent-decision-read) (lambda () record))
                ((symbol-function 'agent-auto--backend) (lambda () 'stub))
                ((symbol-function 'agent-account-resolve) (lambda (&rest _) "test"))
                ((symbol-function 'agent-auto--session-plan)
                 (lambda (msg) (list :how "fake" :directory "/tmp/" :text msg)))
                ((symbol-function 'agent-auto--carry-out)
                 (lambda (_ answer approval) (setq carried (list answer approval)))))
        (should-error (agent-mobile-task-plan '((action . "answer") (choices . [1])) context))
        (let* ((plan (agent-mobile-task-plan request context))
               (text (plist-get plan :text)))
          (should (string-match-p "thread T" text))
          (should (string-match-p "Current body" text))
          (should-not carried)
          (setq draft "Changed")
          (should-error (funcall (plist-get plan :run)))
          (should-not carried)
          (let ((new (agent-mobile-task-plan request context)))
            (should-not (equal (plist-get new :basis) (plist-get plan :basis)))
            (funcall (plist-get new :run))
            (should (cadr carried))))))))

(ert-deftest agent-remote-test-linked-navigation-is-device-specific ()
  "Bind a link to a live session and a separate Agents enrollment."
  (require 'agent-mobile-task)
  (let* ((source '((service . "Protean") (device . "Phone") (id . "p")))
         (other '((service . "Agents") (device . "Tablet") (id . "t")))
         (target '((service . "Agents") (device . "Phone") (id . "a")))
         (devices (list source other))
         (emacs-mobile-access-devices '(("Protean" "Phone") ("Agents" "Tablet" "Phone")))
         (agent-remote--references (make-hash-table :test #'equal))
         (agent-recorded-session-functions (list (lambda () (list :buffer (current-buffer))))))
    (cl-letf (((symbol-function 'emacs-mobile-access--devices) (lambda () devices))
              ((symbol-function 'agent-remote--instance) (lambda (_) "current")))
      (should-not (agent-mobile-task--navigation source))
      (push target devices)
      (let* ((ref (agent-mobile-task--navigation source))
             (wrong (list :enrollment other :query (list (list "ref" ref)))))
        (should-error (agent-remote--resolve wrong) :type 'user-error))
      (let* ((ref (agent-mobile-task--navigation source))
             (right (list :enrollment target :query (list (list "ref" ref)))))
        (cl-letf (((symbol-function 'agent-display-name) (lambda (_) "Target")))
          (should (string-search "Target" (nth 2 (agent-remote--resolve right))))
          (should-error (agent-remote--resolve right) :type 'user-error)))
      (setq devices (list target other))
      (should-not (agent-mobile-task--navigation source)))))

(provide 'agent-remote-test)

;;; agent-remote-test.el ends here
