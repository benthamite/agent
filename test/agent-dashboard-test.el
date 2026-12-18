;;; agent-dashboard-test.el --- Tests for the list of open sessions -*- lexical-binding: t -*-

;; `agent-dashboard' lists the open sessions with what each waits for,
;; and acts on the one at point.  These tests cover what a line says,
;; the orders, the preview, the guards on a reply and on a dialog key,
;; and the timer that keeps the list current.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'agent)
(require 'agent-auto)
(require 'agent-dashboard)

(defvar eat-terminal)

;;;; Fixture

(defconst agent-dashboard-test--file (or load-file-name buffer-file-name)
  "This file, beside whose directory the package's libraries are.")

(defvar agent-dashboard-test--sessions nil
  "The session buffers of the test under way, in the order they were made.")

(defvar agent-dashboard-test--sent nil
  "What was submitted to sessions, each a cons (TEXT . BUFFER), latest first.")

(defvar agent-dashboard-test--keys nil
  "The keys sent to terminals, each a cons (BUFFER . INPUT), latest first.")

(defvar agent-dashboard-test--reads 0
  "How many times a transcript was read, not counting the looks at its size.")

(defvar agent-dashboard-test--events nil
  "The session events seen, each a cons (EVENT . BUFFER), latest first.")

(defvar-local agent-dashboard-test--transcript nil
  "The transcript of this test session, or nil while it has none.
A plist of `:messages', `:size' and `:modified', or of `:lost'.")

(defvar-local agent-dashboard-test--background nil
  "Non-nil when this test session has background work running.")

(defconst agent-dashboard-test--dialog
  (concat "Allow this command?\n\n  rm -rf build\n\n"
          "❯ 1. Yes\n  2. Yes, and don't ask again\n"
          "  3. No, and tell Claude what to do differently (esc)")
  "A screen that shows a dialog with three options.")

(defun agent-dashboard-test--screen-state (text)
  "Read TEXT as the screen of a test session.
It shows a dialog when it has numbered options, and an input box
otherwise.  A screen that reads \"unreadable\" cannot be read."
  (when (equal text "unreadable")
    (error "The screen made no sense"))
  (let (labels)
    (dolist (line (split-string text "\n"))
      (when (string-match "\\`[ ❯]*\\([0-9]\\)\\. \\(.*\\)\\'" line)
        (push (cons (match-string 1 line) (match-string 2 line)) labels)))
    (if labels
        (list :dialog t :card text :options (mapcar #'car (reverse labels))
              :labels (reverse labels))
      (list :box t))))

(defun agent-dashboard-test--history (buffer bytes &optional _before _after)
  "Stand in for a `:session-history' function, for BUFFER and BYTES.
A session whose transcript is the symbol `broken' cannot be read."
  (let ((transcript (buffer-local-value 'agent-dashboard-test--transcript
                                        buffer)))
    (when (eq transcript 'broken)
      (error "The transcript is gone"))
    (when transcript
      (when (> bytes 0)
        (cl-incf agent-dashboard-test--reads))
      (if (plist-get transcript :lost)
          (list :lost (plist-get transcript :lost))
        (list :session (agent-session-id
                        (buffer-local-value 'agent--session buffer))
              :messages (and (> bytes 0) (plist-get transcript :messages))
              :before 0
              :size (plist-get transcript :size)
              :modified (plist-get transcript :modified))))))

(defun agent-dashboard-test--register (backend &rest slots)
  "Register BACKEND, which reads no screen unless SLOTS give it a reader."
  (apply #'agent-register-backend
         backend
         :label (capitalize (symbol-name backend))
         :buffer-p (lambda (buffer)
                     (agent-dashboard-test--of-backend-p buffer backend))
         :find-all-buffers
         (lambda ()
           (seq-filter (lambda (buffer)
                         (agent-dashboard-test--of-backend-p buffer backend))
                       agent-dashboard-test--sessions))
         :start-session #'ignore
         :ambient-directory
         (lambda ()
           (if agent--session
               (agent-session-directory agent--session)
             "~/elsewhere/"))
         :background-tasks-p
         (lambda (buffer)
           (buffer-local-value 'agent-dashboard-test--background buffer))
         :session-history #'agent-dashboard-test--history
         :submit (lambda (text &optional buffer)
                   (push (cons text buffer) agent-dashboard-test--sent))
         slots))

(defun agent-dashboard-test--of-backend-p (buffer backend)
  "Return non-nil when BUFFER is a live test session of BACKEND."
  (and (buffer-live-p buffer)
       (memq buffer agent-dashboard-test--sessions)
       (eq (agent-session-backend (buffer-local-value 'agent--session buffer))
           backend)))

(defun agent-dashboard-test--session (name &rest properties)
  "Make a test session named NAME and return its buffer.
PROPERTIES say what it is like.  `:state' is `waiting', `busy' or, by
default, not known.  `:changed' and `:started' are how many seconds ago
its state changed and it started.  `:snoozed', `:background' and
`:account' are what they say.  `:screen' is the text on its screen, and
`:backend' its backend, `one' by default.  `:directory' is where it
runs."
  (let ((buffer (generate-new-buffer (format "*session:%s*" name)))
        (backend (or (plist-get properties :backend) 'one)))
    (with-current-buffer buffer
      (setq-local agent--session
                  (agent-session-create
                   :backend backend :instance name :id (concat "id-" name)
                   :directory (or (plist-get properties :directory) "~/repo/")
                   :account (plist-get properties :account))
                  agent--backend backend
                  agent--display-name-cache name
                  agent--session-state
                  (pcase (plist-get properties :state)
                    ('waiting 'awaiting-input)
                    ('busy 'busy)
                    (_ 'unknown))
                  agent--session-state-changed-at
                  (agent-dashboard-test--ago (plist-get properties :changed))
                  agent--session-started-at
                  (agent-dashboard-test--ago (plist-get properties :started))
                  agent--snoozed (plist-get properties :snoozed)
                  agent-dashboard-test--background
                  (plist-get properties :background)
                  eat-terminal buffer)
      (insert (or (plist-get properties :screen) "")))
    (setq agent-dashboard-test--sessions
          (append agent-dashboard-test--sessions (list buffer)))
    buffer))

(defun agent-dashboard-test--ago (seconds)
  "Return the float time SECONDS ago, or nil when SECONDS is nil."
  (and seconds (- (float-time) seconds)))

(defun agent-dashboard-test--say (buffer role text)
  "Add to the transcript of session BUFFER a message of ROLE that reads TEXT.
Each message records a later time than the one before it."
  (with-current-buffer buffer
    (let* ((messages (and (listp agent-dashboard-test--transcript)
                          (plist-get agent-dashboard-test--transcript
                                     :messages)))
           (count (1+ (length messages))))
      (setq agent-dashboard-test--transcript
            (list :messages
                  (append messages
                          (list (list :role role :text text
                                      :time (format "2026-12-17T10:%02d:00.000Z"
                                                    count))))
                  :size (* 100 count)
                  :modified (float count))))))

(defun agent-dashboard-test--show-screen (buffer text)
  "Make TEXT what the screen of session BUFFER shows."
  (with-current-buffer buffer
    (erase-buffer)
    (insert text)))

(defun agent-dashboard-test--cleanup ()
  "Kill the buffers a dashboard test made."
  (dolist (buffer (buffer-list))
    (when (and (buffer-live-p buffer)
               (or (memq buffer agent-dashboard-test--sessions)
                   (member (buffer-name buffer)
                           (list agent-dashboard--buffer-name
                                 agent-dashboard--preview-buffer-name))
                   (with-current-buffer buffer
                     (derived-mode-p 'agent-compose-mode))))
      (let ((agent-session-being-replaced t)
            (kill-buffer-query-functions nil))
        (kill-buffer buffer)))))

(defmacro agent-dashboard-test--with-sessions (&rest body)
  "Run BODY with two backends registered and no session yet.
The backend `one' reads its sessions' screens and `two' reads none.
Sessions are made with `agent-dashboard-test--session'.  A session's
input box is empty, so a reply reaches it.  A question fails the test
unless BODY answers it.  The windows are put back afterwards and the
buffers the test made are killed."
  (declare (indent 0) (debug t))
  `(let ((agent-backends nil)
         (agent-dashboard-test--sessions nil)
         (agent-dashboard-test--sent nil)
         (agent-dashboard-test--keys nil)
         (agent-dashboard-test--reads 0)
         (agent-dashboard-test--events nil)
         (agent-dashboard-preview t)
         (agent-hide-snoozed-sessions nil)
         (agent-session-annotation-functions nil)
         (agent-session-input-state-functions
          (list (lambda (_buffer) (list :box t))))
         (agent-session-event-functions
          (list (lambda (buffer event)
                  (push (cons event buffer) agent-dashboard-test--events))))
         (kill-ring nil)
         (kill-ring-yank-pointer nil))
     (agent-dashboard-test--register 'two)
     (agent-dashboard-test--register
      'one :screen-state #'agent-dashboard-test--screen-state)
     (unwind-protect
         (save-window-excursion
           (delete-other-windows)
           (cl-letf (((symbol-function 'eat-term-send-string)
                      (lambda (terminal input)
                        (push (cons terminal input)
                              agent-dashboard-test--keys)))
                     ((symbol-function 'read-string)
                      (lambda (&rest _) (ert-fail "asked a question")))
                     ((symbol-function 'y-or-n-p)
                      (lambda (&rest _) (ert-fail "asked a question"))))
             ,@body))
       (agent-dashboard-test--cleanup))))

(defun agent-dashboard-test--open ()
  "Open the dashboard and return its buffer, which is then current."
  (agent-dashboard)
  (current-buffer))

(defun agent-dashboard-test--goto (session)
  "Put point on the line of SESSION in the dashboard, and the preview on it."
  (should (agent-dashboard--goto-session session))
  (agent-dashboard--update-preview))

(defun agent-dashboard-test--listed ()
  "Return the names of the sessions the dashboard lists, top first."
  (let (names)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((session (tabulated-list-get-id)))
          (push (agent-display-name session) names))
        (forward-line 1)))
    (nreverse names)))

(defun agent-dashboard-test--ids ()
  "Return the session buffers the dashboard lists, top first."
  (mapcar #'car tabulated-list-entries))

(defun agent-dashboard-test--cells (session)
  "Return the text SESSION has in each column, as an alist by column name."
  (cl-mapcar #'cons
             (mapcar #'car agent-dashboard--columns)
             (cdr (agent-dashboard--line (agent-dashboard--row session)))))

(defun agent-dashboard-test--marked-lines ()
  "Return the names of the sessions whose line begins with a mark, top first."
  (let (names)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when (looking-at-p (regexp-quote agent-dashboard--mark-tag))
          (push (agent-display-name (tabulated-list-get-id)) names))
        (forward-line 1)))
    (nreverse names)))

(defun agent-dashboard-test--status (session)
  "Return the status the dashboard would show for SESSION, without faces."
  (substring-no-properties (plist-get (agent-dashboard--row session) :status)))

(defun agent-dashboard-test--read-dialog ()
  "Let the time pass that a dialog must be in the preview before a key."
  (with-current-buffer agent-dashboard--preview-buffer-name
    (should agent-dashboard--preview-dialog-since)
    (setq agent-dashboard--preview-dialog-since
          (- agent-dashboard--preview-dialog-since
             agent-dashboard--read-seconds
             1))))

(defun agent-dashboard-test--line ()
  "Return the number of the line point is on in the list, the first being 1."
  (line-number-at-pos))

(defun agent-dashboard-test--preview ()
  "Return the text the preview shows."
  (with-current-buffer agent-dashboard--preview-buffer-name
    (buffer-string)))

(defun agent-dashboard-test--timers (buffer)
  "Return the timers that keep dashboard BUFFER current."
  (seq-filter (lambda (timer)
                (and (eq (timer--function timer) #'agent-dashboard--tick)
                     (equal (timer--args timer) (list buffer))))
              timer-list))

;;;; The command and its keys

(ert-deftest agent-dashboard-test-menu-opens-the-dashboard ()
  "The menu's `d' is the dashboard, which loads when it is first called."
  (should (eq (plist-get (cdr (transient-get-suffix 'agent-menu "d")) :command)
              'agent-dashboard))
  (should (commandp 'agent-dashboard)))

(ert-deftest agent-dashboard-test-keys-act-on-the-session-at-point ()
  "Every key of the list is bound in its buffer."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--open)
    (pcase-dolist (`(,key . ,command)
                   '(("RET" . agent-dashboard-visit)
                     ("SPC" . agent-dashboard-scroll-preview)
                     ("DEL" . agent-dashboard-scroll-preview-back)
                     ("r" . agent-dashboard-reply)
                     ("0" . agent-dashboard-answer)
                     ("1" . agent-dashboard-answer)
                     ("9" . agent-dashboard-answer)
                     ("y" . agent-dashboard-answer-yes)
                     ("n" . agent-dashboard-answer-no)
                     ("z" . agent-dashboard-toggle-snooze)
                     ("Z" . agent-dashboard-toggle-snoozed-view)
                     ("m" . agent-dashboard-mark)
                     ("u" . agent-dashboard-unmark)
                     ("U" . agent-dashboard-unmark-all)
                     ("x" . agent-dashboard-exit)
                     ("X" . agent-dashboard-exit-without-skills)
                     ("c" . agent-new-session)
                     ("o" . agent-dashboard-next-order)
                     ("g" . agent-dashboard-refresh)
                     ("q" . agent-dashboard-quit)))
      (should (eq (key-binding (kbd key)) command)))))

(ert-deftest agent-dashboard-test-lists-the-open-sessions ()
  "Each open session has a line, whatever its backend."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting :changed 10)
    (agent-dashboard-test--session "beta" :state 'busy :changed 20
                                   :backend 'two)
    (agent-dashboard-test--open)
    (should (equal (sort (agent-dashboard-test--listed) #'string<)
                   '("alpha" "beta")))
    (should (eq major-mode 'agent-dashboard-mode))
    (should (eq (window-buffer) (current-buffer)))))

(ert-deftest agent-dashboard-test-snoozed-sessions-are-left-out-until-shown ()
  "The list leaves snoozed sessions out, as the switcher does, until its key."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting :changed 10)
    (agent-dashboard-test--session "gamma" :state 'waiting :snoozed t)
    (agent-dashboard-test--session "delta" :state 'busy :snoozed t)
    (let ((agent-hide-snoozed-sessions t))
      (agent-dashboard-test--open))
    (should (equal (agent-dashboard-test--listed) '("alpha")))
    (should (string-search "2 snoozed hidden" (agent-dashboard--mode-line)))
    (agent-test-helper-with-messages messages
      (agent-dashboard-toggle-snoozed-view)
      (should (string-search "Snoozed sessions shown" messages)))
    (should (equal (sort (agent-dashboard-test--listed) #'string<)
                   '("alpha" "delta" "gamma")))
    (should-not (string-search "hidden" (agent-dashboard--mode-line)))
    (agent-dashboard-toggle-snoozed-view)
    (should (equal (agent-dashboard-test--listed) '("alpha")))))

(ert-deftest agent-dashboard-test-snoozed-view-starts-as-the-option-says ()
  "With `agent-hide-snoozed-sessions' nil the list shows the snoozed ones."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting :changed 10)
    (agent-dashboard-test--session "gamma" :state 'waiting :snoozed t)
    (agent-dashboard-test--open)
    (should (equal (agent-dashboard-test--listed) '("alpha" "gamma")))
    (should-not (string-search "hidden" (agent-dashboard--mode-line)))))

(ert-deftest agent-dashboard-test-tick-sees-a-session-snoozed-elsewhere ()
  "A session snoozed or unsnoozed elsewhere leaves or joins the list by itself."
  (agent-dashboard-test--with-sessions
    (let* ((session (agent-dashboard-test--session "alpha" :state 'waiting))
           (hidden (agent-dashboard-test--session "beta" :state 'waiting
                                                  :snoozed t))
           (dashboard (let ((agent-hide-snoozed-sessions t))
                        (agent-dashboard-test--open))))
      (should (equal (agent-dashboard-test--listed) '("alpha")))
      (with-current-buffer hidden
        (setq agent--snoozed nil))
      (agent-dashboard--tick dashboard)
      (should (equal (sort (agent-dashboard-test--listed) #'string<)
                     '("alpha" "beta")))
      (with-current-buffer session
        (setq agent--snoozed t))
      (agent-dashboard--tick dashboard)
      (should (equal (agent-dashboard-test--listed) '("beta")))
      (should (string-search "1 snoozed hidden" (agent-dashboard--mode-line))))))

(ert-deftest agent-dashboard-test-no-session-leaves-an-empty-list ()
  "With no session open the list is empty and the preview says so."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--open)
    (should-not (agent-dashboard-test--listed))
    (should (string-search "No session on this line"
                           (agent-dashboard-test--preview)))
    (should-error (agent-dashboard-visit) :type 'user-error)))

;;;; What a line says

(ert-deftest agent-dashboard-test-status-is-what-the-reply-ends-with ()
  "A session that waits shows what the status line of its last reply says."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (pcase-dolist (`(,line . ,status)
                     '(("Status: waiting on you: pick a name" . "pick a name")
                       ("Status: waiting on you" . "Waiting on you")
                       ("Status: done" . "Done")
                       ("**Status: done, pending verification: the deploy at 5pm**"
                        . "Verify: the deploy at 5pm")
                       ("Status: in progress: the tests next"
                        . "In progress: the tests next")))
        (agent-dashboard-test--say session "assistant"
                                   (concat "Here is what I did.\n\n" line))
        (should (equal (agent-dashboard-test--status session) status))))))

(ert-deftest agent-dashboard-test-status-falls-back-to-what-is-known ()
  "Without a status line: a current published status, then the last line."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (should (equal (agent-dashboard-test--status session) ""))
      (agent-dashboard-test--say session "assistant"
                                 "I looked.\n\nShall I push it?\n\n")
      (should (equal (agent-dashboard-test--status session) "Shall I push it?"))
      (with-current-buffer session
        (setq-local agent--session-published-status "Waiting  for\nyour call"))
      (should (equal (agent-dashboard-test--status session)
                     "Waiting for your call"))
      (with-current-buffer session
        (setq-local agent--session-published-status-stale t))
      (should (equal (agent-dashboard-test--status session)
                     "Shall I push it?")))))

(ert-deftest agent-dashboard-test-status-of-a-working-session-is-its-summary ()
  "A working session shows what it is doing, not how its last reply ended."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'busy))
          (agent-session-state-summary-functions
           (list (lambda (_buffer) "Running the tests"))))
      (agent-dashboard-test--say session "assistant" "Status: done")
      (should (equal (agent-dashboard-test--status session)
                     "Running the tests"))
      (let ((agent-session-state-summary-functions nil))
        (should (equal (agent-dashboard-test--status session) ""))))))

(ert-deftest agent-dashboard-test-status-shows-a-dialog-first ()
  "A dialog on the screen is what a session waits for, whatever its state."
  (agent-dashboard-test--with-sessions
    (dolist (state '(waiting busy nil))
      (let* ((session (agent-dashboard-test--session
                       (format "s-%s" state) :state state
                       :screen agent-dashboard-test--dialog))
             (row (agent-dashboard--row session)))
        (agent-dashboard-test--say session "assistant" "Status: done")
        (should (equal (agent-dashboard-test--status session)
                       "Dialog: Allow this command? · rm -rf build"))
        (should (equal (plist-get row :dialog) agent-dashboard-test--dialog))
        (should (equal (plist-get row :options) '("1" "2" "3")))
        (should (eq (get-text-property 0 'face (plist-get row :status))
                    'agent-dashboard-dialog))))))

(ert-deftest agent-dashboard-test-status-of-a-dialog-leaves-its-options-out ()
  "The line of a dialog says what it asks, not the options it offers."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen "Push to main?\n\n❯ 1. Yes, and bypass\n  2. No")))
      (should (equal (agent-dashboard-test--status session)
                     "Dialog: Push to main?"))
      (should (equal (plist-get (agent-dashboard--row session) :options)
                     '("1" "2")))
      (agent-dashboard-test--show-screen session "❯ 1. Yes\n  2. No")
      (should (equal (agent-dashboard-test--status session)
                     "Dialog: ❯ 1. Yes · 2. No")))))

(ert-deftest agent-dashboard-test-status-says-why-a-session-was-not-read ()
  "A screen or a transcript that cannot be read shows as such on its line."
  (agent-dashboard-test--with-sessions
    (let ((screen (agent-dashboard-test--session "alpha" :state 'waiting
                                                 :screen "unreadable"))
          (transcript (agent-dashboard-test--session "beta" :state 'waiting)))
      (with-current-buffer transcript
        (setq agent-dashboard-test--transcript 'broken))
      (should (equal (agent-dashboard-test--status screen)
                     "Not read: The screen made no sense"))
      (should (equal (agent-dashboard-test--status transcript)
                     "Not read: The transcript is gone"))
      (agent-dashboard-test--open)
      (should (equal (sort (agent-dashboard-test--listed) #'string<)
                     '("alpha" "beta"))))))

(ert-deftest agent-dashboard-test-backend-that-reads-no-screen-has-no-dialog ()
  "A session whose backend reads no screen never shows a dialog."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting :backend 'two
                    :screen agent-dashboard-test--dialog)))
      (should-not (plist-get (agent-dashboard--row session) :dialog))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (should-error (agent-dashboard-answer "1") :type 'user-error)
      (should-not agent-dashboard-test--keys))))

(ert-deftest agent-dashboard-test-line-shows-state-age-project-and-name ()
  "A line gives the state in the switcher's face, its age, the project and name."
  (agent-dashboard-test--with-sessions
    (let ((cells (agent-dashboard-test--cells
                  (agent-dashboard-test--session
                   "alpha" :state 'waiting :changed 125 :account "work"
                   :directory "~/code/widgets/"))))
      (should (equal (mapcar (lambda (cell)
                               (cons (car cell)
                                     (substring-no-properties (cdr cell))))
                             cells)
                     '(("State" . "waiting") ("For" . "2m") ("" . "")
                       ("Project" . "widgets") ("Session" . "alpha")
                       ("Task" . "") ("Status" . ""))))
      (should (eq (get-text-property 0 'face (alist-get "State" cells
                                                         nil nil #'equal))
                  'agent-waiting)))
    (let ((cells (agent-dashboard-test--cells
                  (agent-dashboard-test--session
                   "beta" :state 'waiting :background t))))
      (should (equal (substring-no-properties
                      (alist-get "State" cells nil nil #'equal))
                     "waiting+bg"))
      (should (equal (alist-get "For" cells nil nil #'equal) "")))
    (should (equal (substring-no-properties
                    (alist-get "State"
                               (agent-dashboard-test--cells
                                (agent-dashboard-test--session
                                 "gamma" :state 'busy))
                               nil nil #'equal))
                   "working"))
    (should (equal (substring-no-properties
                    (alist-get "State"
                               (agent-dashboard-test--cells
                                (agent-dashboard-test--session "delta"))
                               nil nil #'equal))
                   "unknown"))))

(ert-deftest agent-dashboard-test-session-with-no-name-is-the-default-one ()
  "A session started without a name goes by \"default\" in its project."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (with-current-buffer session
        (setf (agent-session-instance agent--session) nil))
      (should (equal (plist-get (agent-dashboard--row session) :instance)
                     "default"))
      (should (equal (plist-get (agent-dashboard--row session) :project)
                     "repo")))))

(ert-deftest agent-dashboard-test-columns-are-as-wide-as-what-they-hold ()
  "Each column but the last fits its widest text, or its name, and no more."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting :changed 125
                                   :account "work")
    (agent-dashboard-test--open)
    (should (equal (mapcar (lambda (column) (seq-take column 2))
                           (append tabulated-list-format nil))
                   '(("State" 7) ("For" 3) ("Project" 7) ("Session" 7)
                     ("Status" 0))))
    (should (plist-get (nthcdr 3 (aref tabulated-list-format 1)) :right-align))
    (agent-dashboard-test--session
     "a-session-whose-name-is-quite-long" :state 'waiting :background t
     :changed 400000 :directory "~/code/a-project-with-a-long-name/")
    (agent-dashboard--draw)
    (should (equal (mapcar (lambda (column) (seq-take column 2))
                           (append tabulated-list-format nil))
                   '(("State" 10) ("For" 3) ("Project" 24) ("Session" 34)
                     ("Status" 0))))
    (should-not (string-search "work" (buffer-string)))))

(ert-deftest agent-dashboard-test-icon-has-a-column-of-its-own ()
  "A backend's icon has a narrow column with no name, only when there is one."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (agent-dashboard-test--open)
    (should-not (seq-some (lambda (column) (equal (car column) ""))
                          tabulated-list-format))
    (agent-dashboard-test--register 'three :icon "@@")
    (let ((iconed (agent-dashboard-test--session "beta" :state 'waiting
                                                 :backend 'three)))
      (agent-dashboard--draw)
      (should (equal (mapcar (lambda (column) (seq-take column 2))
                             (append tabulated-list-format nil))
                     '(("State" 7) ("For" 3) ("" 2) ("Project" 7)
                       ("Session" 7) ("Status" 0))))
      (should (equal (aref (cadr (assq iconed tabulated-list-entries)) 2)
                     "@@")))))

(ert-deftest agent-dashboard-test-icon-that-is-an-image-is-measured ()
  "An image counts for the characters it covers, not for the one that shows it."
  (let ((icon (propertize " " 'display '(image :type svg :data "<svg/>"))))
    (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
              ((symbol-function 'image-size) (lambda (&rest _) '(15 . 15)))
              ((symbol-function 'frame-char-width) (lambda (&rest _) 6)))
      (should (= (agent-dashboard--icon-columns icon) 3)))
    (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) nil)))
      (should (= (agent-dashboard--icon-columns icon) 1)))
    (should (= (agent-dashboard--icon-columns "CC") 2))
    (should (= (agent-dashboard--icon-columns "") 0))))

(ert-deftest agent-dashboard-test-snoozed-line-is-in-italics-and-dimmed ()
  "A snoozed session's line is set aside by its faces, with no mark in its text."
  (agent-dashboard-test--with-sessions
    (let ((cells (agent-dashboard-test--cells
                  (agent-dashboard-test--session
                   "alpha" :state 'waiting :snoozed t))))
      (should (equal (substring-no-properties
                      (alist-get "State" cells nil nil #'equal))
                     "waiting"))
      (dolist (name '("State" "Project" "Session"))
        (let ((faces (ensure-list
                      (get-text-property
                       0 'face (alist-get name cells nil nil #'equal)))))
          (should (memq 'agent-snoozed faces))
          (should (memq 'shadow faces)))))))

(ert-deftest agent-dashboard-test-task-column-is-there-when-a-session-has-one ()
  "The column of tasks shows only while some session works on a task."
  (agent-dashboard-test--with-sessions
    (let ((plain (agent-dashboard-test--session "alpha" :state 'waiting))
          (tasked (agent-dashboard-test--session "beta" :state 'waiting)))
      (agent-dashboard-test--open)
      (should-not (seq-some (lambda (column) (equal (car column) "Task"))
                            tabulated-list-format))
      (cl-letf (((symbol-function 'agent-auto-session-task-title)
                 (lambda (buffer) (and (eq buffer tasked) "Fix the build"))))
        (agent-dashboard--draw)
        (should (equal (mapcar #'car (append tabulated-list-format nil))
                       '("State" "For" "Project" "Session" "Task" "Status")))
        (should (equal (aref (cadr (assq tasked tabulated-list-entries)) 4)
                       "Fix the build"))
        (should (equal (aref (cadr (assq plain tabulated-list-entries)) 4) ""))
        (setq tabulated-list-sort-key '("Task" . nil)))
      (agent-dashboard--draw)
      (should-not tabulated-list-sort-key)
      (should (equal (mapcar #'car (append tabulated-list-format nil))
                     '("State" "For" "Project" "Session" "Status"))))))

;;;; Order

(ert-deftest agent-dashboard-test-attention-puts-first-what-needs-you ()
  "By default: dialogs, waiting, waiting with work, unknown, working, snoozed."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "working" :state 'busy :changed 1)
    (agent-dashboard-test--session "snoozed" :state 'waiting :changed 2
                                   :snoozed t)
    (agent-dashboard-test--session "unknown")
    (agent-dashboard-test--session "waited-long" :state 'waiting :changed 500)
    (agent-dashboard-test--session "background" :state 'waiting :changed 3
                                   :background t)
    (agent-dashboard-test--session "waited-short" :state 'waiting :changed 5)
    (agent-dashboard-test--session "dialog" :state 'busy :changed 900
                                   :screen agent-dashboard-test--dialog)
    (agent-dashboard-test--open)
    (should (equal (agent-dashboard-test--listed)
                   '("dialog" "waited-short" "waited-long" "background"
                     "unknown" "working" "snoozed")))))

(ert-deftest agent-dashboard-test-next-order-goes-through-the-orders ()
  "The orders follow one another, each named as it is taken."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "old-busy" :state 'busy :changed 5
                                   :started 900)
    (agent-dashboard-test--session "new-waiting" :state 'waiting :changed 50
                                   :started 10)
    (agent-dashboard-test--session "undated" :state 'waiting :changed 20)
    (agent-dashboard-test--open)
    (should (equal (agent-dashboard-test--listed)
                   '("undated" "new-waiting" "old-busy")))
    (should (string-search "attention" (agent-dashboard--mode-line)))
    (agent-test-helper-with-messages messages
      (agent-dashboard-next-order)
      (should (equal (agent-dashboard-test--listed)
                     '("old-busy" "undated" "new-waiting")))
      (should (string-search "latest change" messages))
      (should (string-search "latest change" (agent-dashboard--mode-line))))
    (agent-dashboard-next-order)
    (should (equal (agent-dashboard-test--listed)
                   '("new-waiting" "old-busy" "undated")))
    (agent-dashboard-next-order)
    (should (eq agent-dashboard--order 'attention))))

(ert-deftest agent-dashboard-test-column-sort-lasts-until-the-next-order ()
  "Sorting by a column holds until `o', which goes back to the order it had."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "zeta" :state 'waiting :changed 5)
    (agent-dashboard-test--session "alpha" :state 'busy :changed 50)
    (agent-dashboard-test--open)
    (should (equal (agent-dashboard-test--listed) '("zeta" "alpha")))
    (setq tabulated-list-sort-key '("Session" . nil))
    (agent-dashboard--draw)
    (should (equal (agent-dashboard-test--listed) '("alpha" "zeta")))
    (should (string-search "column Session" (agent-dashboard--mode-line)))
    (setq tabulated-list-sort-key '("State" . nil))
    (agent-dashboard--draw)
    (should (equal (agent-dashboard-test--listed) '("zeta" "alpha")))
    (setq tabulated-list-sort-key '("For" . nil))
    (agent-dashboard--draw)
    (should (equal (agent-dashboard-test--listed) '("zeta" "alpha")))
    (agent-dashboard-next-order)
    (should-not tabulated-list-sort-key)
    (should (eq agent-dashboard--order 'attention))
    (should (equal (agent-dashboard-test--listed) '("zeta" "alpha")))))

(ert-deftest agent-dashboard-test-sorted-column-has-room-for-its-mark ()
  "The column the list is sorted by is wider by its mark, as soon as it is."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "zeta" :state 'waiting :changed 5)
    (agent-dashboard-test--session "alpha" :state 'busy :changed 50)
    (agent-dashboard-test--open)
    (cl-flet ((widths ()
                (mapcar (lambda (column) (seq-take column 2))
                        (append tabulated-list-format nil))))
      (should (equal (widths) '(("State" 7) ("For" 3) ("Project" 7)
                                ("Session" 7) ("Status" 0))))
      (should (memq #'agent-dashboard--fit-sorted-column post-command-hook))
      (agent-dashboard--fit-sorted-column)
      (should (equal (widths) '(("State" 7) ("For" 3) ("Project" 7)
                                ("Session" 7) ("Status" 0))))
      (tabulated-list-sort 3)
      (should (equal (car tabulated-list-sort-key) "Session"))
      (agent-dashboard--fit-sorted-column)
      (should (equal (widths) '(("State" 7) ("For" 3) ("Project" 7)
                                ("Session" 9) ("Status" 0))))
      (should (string-search "Session ▼" (format "%s" header-line-format)))
      (should (equal (agent-dashboard-test--listed) '("alpha" "zeta")))
      (tabulated-list-sort 1)
      (agent-dashboard--fit-sorted-column)
      (should (equal (widths) '(("State" 7) ("For" 5) ("Project" 7)
                                ("Session" 7) ("Status" 0))))
      (agent-dashboard-next-order)
      (should (equal (widths) '(("State" 7) ("For" 3) ("Project" 7)
                                ("Session" 7) ("Status" 0)))))))

;;;; Drawing

(ert-deftest agent-dashboard-test-point-stays-on-its-session ()
  "Drawing again leaves point on the session it was on, wherever that went."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "first" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "second" :state 'waiting
                                                 :changed 50)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto second)
      (move-to-column 3)
      (with-current-buffer first
        (setq-local agent--session-state 'busy))
      (agent-dashboard--draw)
      (should (equal (agent-dashboard-test--listed) '("second" "first")))
      (should (eq (tabulated-list-get-id) second))
      (should (= (current-column) 3)))))

(ert-deftest agent-dashboard-test-point-stays-in-a-window-that-is-not-selected ()
  "A window showing the list keeps its session when another is selected."
  (agent-dashboard-test--with-sessions
    (let* ((first (agent-dashboard-test--session "first" :state 'waiting
                                                 :changed 5))
           (second (agent-dashboard-test--session "second" :state 'waiting
                                                  :changed 50))
           (dashboard (agent-dashboard-test--open))
           (window (selected-window)))
      (agent-dashboard-test--goto second)
      (select-window (get-buffer-window agent-dashboard--preview-buffer-name))
      (with-current-buffer first
        (setq-local agent--session-state 'busy))
      (agent-dashboard--tick dashboard)
      (with-current-buffer dashboard
        (should (equal (agent-dashboard-test--listed) '("second" "first")))
        (should (eq (tabulated-list-get-id (window-point window)) second))))))

(ert-deftest agent-dashboard-test-window-keeps-the-line-it-starts-at ()
  "Drawing a long list again leaves its window scrolled to where it was."
  (agent-dashboard-test--with-sessions
    (let ((sessions (mapcar (lambda (n)
                              (agent-dashboard-test--session
                               (format "s%02d" n) :state 'waiting
                               :changed (* 10 n)))
                            (number-sequence 1 40)))
          (agent-dashboard-preview nil))
      (agent-dashboard-test--open)
      (goto-char (point-min))
      (forward-line 20)
      (set-window-start (selected-window) (point))
      (forward-line 3)
      (let ((session (tabulated-list-get-id)))
        (with-current-buffer (car sessions)
          (setq-local agent--snoozed t))
        (agent-dashboard--draw)
        (should (equal (agent-display-name (car (last (agent-dashboard-test--ids))))
                       "s01"))
        (should (= (count-lines (point-min) (window-start)) 20))
        (should (eq (tabulated-list-get-id) session))))))

(ert-deftest agent-dashboard-test-point-keeps-its-line-when-its-session-ends ()
  "When the session at point ends, point stays on the line it was on."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "first" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "second" :state 'waiting
                                                 :changed 50))
          (third (agent-dashboard-test--session "third" :state 'waiting
                                                :changed 500)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto second)
      (kill-buffer second)
      (agent-dashboard--draw)
      (should (eq (tabulated-list-get-id) third))
      (kill-buffer third)
      (agent-dashboard--draw)
      (should (eq (tabulated-list-get-id) first)))))

(ert-deftest agent-dashboard-test-ended-session-at-point-is-no-session ()
  "A key pressed on a session that has just ended acts on nothing."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (kill-buffer session)
      (should-error (agent-dashboard-reply) :type 'user-error)
      (should-not (agent-dashboard-test--listed)))))

;;;; Keeping current

(ert-deftest agent-dashboard-test-tick-draws-only-what-changed ()
  "The timer draws the list again when a line would change, or after a while."
  (agent-dashboard-test--with-sessions
    (let* ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                   :changed 5))
           (dashboard (agent-dashboard-test--open))
           (drawn 0)
           (draw (symbol-function 'agent-dashboard--draw)))
      (cl-letf (((symbol-function 'agent-dashboard--draw)
                 (lambda (&rest arguments)
                   (cl-incf drawn)
                   (apply draw arguments))))
        (agent-dashboard--tick dashboard)
        (should (= drawn 0))
        (with-current-buffer session
          (setq-local agent--session-state 'busy))
        (agent-dashboard--tick dashboard)
        (should (= drawn 1))
        (agent-dashboard--tick dashboard)
        (should (= drawn 1))
        (agent-dashboard-test--say session "assistant" "Status: done")
        (with-current-buffer session
          (setq-local agent--session-state 'awaiting-input))
        (agent-dashboard--tick dashboard)
        (should (= drawn 2))
        (with-current-buffer dashboard
          (setq agent-dashboard--drawn-at
                (- (float-time) agent-dashboard--redraw-interval 1)))
        (agent-dashboard--tick dashboard)
        (should (= drawn 3))
        (agent-dashboard--tick dashboard t)
        (should (= drawn 4))))))

(ert-deftest agent-dashboard-test-tick-does-nothing-out-of-sight ()
  "While no window shows the list, the timer reads no session."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let ((dashboard (agent-dashboard-test--open))
          (read 0))
      (agent-dashboard-quit)
      (should-not (get-buffer-window dashboard))
      (cl-letf (((symbol-function 'agent-dashboard--read-rows)
                 (lambda () (cl-incf read) nil)))
        (agent-dashboard--tick dashboard)
        (agent-dashboard--tick dashboard t))
      (should (= read 0)))))

(ert-deftest agent-dashboard-test-tick-notes-why-it-could-not-refresh ()
  "A refresh that fails says so in the mode line, and once in the messages."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let ((dashboard (agent-dashboard-test--open)))
      (agent-test-helper-with-messages messages
        (cl-letf (((symbol-function 'agent-dashboard--read-rows)
                   (lambda () (error "No sessions to be had"))))
          (agent-dashboard--tick dashboard)
          (agent-dashboard--tick dashboard))
        (should (equal agent-dashboard--failure "No sessions to be had"))
        (should (string-search "not refreshed: No sessions to be had"
                               (agent-dashboard--mode-line)))
        (should (= (length (split-string messages "\n" t)) 1)))
      (agent-dashboard--tick dashboard t)
      (should-not agent-dashboard--failure))))

(ert-deftest agent-dashboard-test-timer-is-one-and-ends-with-the-buffer ()
  "The list has one timer, also after the library is loaded again."
  (agent-dashboard-test--with-sessions
    (let* ((dashboard (agent-dashboard-test--open))
           (timer (car (agent-dashboard-test--timers dashboard))))
      (should (= (length (agent-dashboard-test--timers dashboard)) 1))
      (load (expand-file-name "../agent-dashboard.el"
                              (file-name-directory agent-dashboard-test--file))
            nil t)
      (should (= (length (agent-dashboard-test--timers dashboard)) 1))
      (should-not (eq (car (agent-dashboard-test--timers dashboard)) timer))
      (kill-buffer dashboard)
      (should-not (agent-dashboard-test--timers dashboard))
      (should-not (get-buffer agent-dashboard--preview-buffer-name))))
  (agent-dashboard-test--with-sessions
    (let ((dashboard (agent-dashboard-test--open)))
      (fundamental-mode)
      (should-not (agent-dashboard-test--timers dashboard)))))

;;;; The preview

(ert-deftest agent-dashboard-test-preview-opens-below-the-list ()
  "The preview opens with the list, below it, unless the option says not to."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let* ((dashboard (agent-dashboard-test--open))
           (preview (get-buffer-window agent-dashboard--preview-buffer-name)))
      (should preview)
      (should (eq (selected-window) (get-buffer-window dashboard)))
      (should (eq (window-in-direction 'below) preview))))
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let ((agent-dashboard-preview nil))
      (agent-dashboard-test--open)
      (should-not (get-buffer-window agent-dashboard--preview-buffer-name))
      (agent-dashboard-scroll-preview)
      (should (get-buffer-window agent-dashboard--preview-buffer-name))
      (should (string-search "# alpha" (agent-dashboard-test--preview))))))

(ert-deftest agent-dashboard-test-preview-shows-the-session-at-point ()
  "The preview gives where the session stands, its last prompt and its reply."
  (agent-dashboard-test--with-sessions
    (let ((alpha (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 125 :account "work"))
          (beta (agent-dashboard-test--session "beta" :state 'busy
                                               :changed 5 :snoozed t))
          (agent-session-annotation-functions
           (list (lambda (buffer)
                   (and (equal (agent-display-name buffer) "alpha")
                        "Renaming the module")))))
      (agent-dashboard-test--say alpha "user" "Rename it, please.")
      (agent-dashboard-test--say alpha "assistant"
                                 "Two names fit.\n\nStatus: waiting on you: pick one")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto alpha)
      (let ((text (agent-dashboard-test--preview)))
        (dolist (part '("# alpha" "- State: waiting for you, for 2m"
                        "- Account: work" "- About: Renaming the module"
                        "- Status: pick one" "## Your last prompt"
                        "Rename it, please." "## Its last reply"
                        "Two names fit."))
          (should (string-search part text)))
        (should (< (string-search "## Your last prompt" text)
                   (string-search "## Its last reply" text))))
      (agent-dashboard--goto-session beta)
      (agent-dashboard--follow (current-buffer))
      (let ((text (agent-dashboard-test--preview)))
        (should (string-search "# beta" text))
        (should (string-search "- State: working, for 5s, snoozed" text))
        (should (string-search "No conversation to show yet" text))
        (should-not (string-search "alpha" text)))
      (agent-dashboard-test--say beta "tool" "ls")
      (agent-dashboard--draw)
      (should (string-search "Nothing was written in its conversation yet"
                             (agent-dashboard-test--preview))))))

(ert-deftest agent-dashboard-test-preview-puts-an-unanswered-prompt-last ()
  "A prompt that came after the last reply is shown after it, as unanswered."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'busy)))
      (agent-dashboard-test--say session "user" "First question")
      (agent-dashboard-test--say session "assistant" "First answer")
      (agent-dashboard-test--say session "tool" "ls")
      (agent-dashboard-test--say session "user" "Second question")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (let ((text (agent-dashboard-test--preview)))
        (should (string-search "First answer" text))
        (should (string-search "Second question" text))
        (should-not (string-search "First question" text))
        (should (< (string-search "## Its last reply" text)
                   (string-search "## Your prompt since, not answered yet"
                                  text)))))))

(ert-deftest agent-dashboard-test-preview-shows-a-dialog-whole ()
  "The preview gives the whole dialog and the keys that answer it."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (let ((text (agent-dashboard-test--preview)))
        (should (string-search "## Dialog on its screen" text))
        (should (string-search agent-dashboard-test--dialog text))
        (should (string-search "Press 1, 2, 3 in the list" text))
        (should (string-search "No conversation to show yet" text))))))

(ert-deftest agent-dashboard-test-preview-shows-the-start-of-a-long-prompt ()
  "A long prompt is cut to its first lines, with how many more there are."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--say
       session "user" (mapconcat (lambda (n) (format "line %d" n))
                                 (number-sequence 1 20) "\n"))
      (agent-dashboard-test--say session "assistant" "Read.")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (let ((text (agent-dashboard-test--preview)))
        (should (string-search "line 12\n" text))
        (should-not (string-search "line 13" text))
        (should (string-search "[… 8 more lines]" text))))))

(ert-deftest agent-dashboard-test-preview-says-when-a-conversation-is-lost ()
  "A conversation the backend cannot find is said to be so, with the reason."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (with-current-buffer session
        (setq agent-dashboard-test--transcript '(:lost "the link was lost")))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (should (string-search
               "Its conversation cannot be shown: the link was lost"
               (agent-dashboard-test--preview)))
      (with-current-buffer session
        (setq agent-dashboard-test--transcript 'broken))
      (agent-dashboard--draw)
      (should (string-search
               "This session could not be read: The transcript is gone"
               (agent-dashboard-test--preview))))))

(ert-deftest agent-dashboard-test-preview-keeps-its-place-within-a-turn ()
  "The preview stays where it was scrolled to until the session writes again."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (agent-dashboard-test--say session "user" "Go on.")
      (agent-dashboard-test--say
       session "assistant" (mapconcat (lambda (n) (format "paragraph %d" n))
                                      (number-sequence 1 40) "\n"))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (let ((window (get-buffer-window agent-dashboard--preview-buffer-name)))
        (with-current-buffer (window-buffer window)
          (goto-char (point-min))
          (forward-line 20)
          (set-window-start window (point)))
        (with-current-buffer session
          (setq-local agent--session-state-changed-at (- (float-time) 3000)))
        (agent-dashboard--draw)
        (should (string-search "for 50m" (agent-dashboard-test--preview)))
        (with-current-buffer (window-buffer window)
          (should (= (count-lines (point-min) (window-start window)) 20)))
        (agent-dashboard-test--say session "assistant" "A new reply.")
        (agent-dashboard--draw)
        (should (string-search "A new reply." (agent-dashboard-test--preview)))
        (should (= (window-start window) 1))))))

(ert-deftest agent-dashboard-test-preview-keeps-point-and-mark-within-a-turn ()
  "What changes above the place you read leaves point and mark where they were."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (agent-dashboard-test--say
       session "assistant" (mapconcat (lambda (n) (format "paragraph %d" n))
                                      (number-sequence 1 40) "\n"))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (with-current-buffer agent-dashboard--preview-buffer-name
        (goto-char (point-min))
        (search-forward "paragraph 30")
        (set-marker (mark-marker) (match-beginning 0))
        (search-forward "paragraph 35"))
      (with-current-buffer session
        (setq-local agent--session-state-changed-at (- (float-time) 3000)))
      (agent-dashboard--draw)
      (with-current-buffer agent-dashboard--preview-buffer-name
        (should (string-search "for 50m" (buffer-string)))
        (should (looking-back "paragraph 35" (line-beginning-position)))
        (should (save-excursion (goto-char (mark-marker))
                                (looking-at-p "paragraph 30")))))))

(ert-deftest agent-dashboard-test-preview-shows-a-dialog-that-comes-from-the-top ()
  "A dialog that comes while the preview is scrolled down is shown from the top."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (agent-dashboard-test--say
       session "assistant" (mapconcat (lambda (n) (format "paragraph %d" n))
                                      (number-sequence 1 40) "\n"))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (let ((window (get-buffer-window agent-dashboard--preview-buffer-name)))
        (with-current-buffer (window-buffer window)
          (goto-char (point-min))
          (forward-line 20)
          (set-window-start window (point)))
        (agent-dashboard-test--show-screen session agent-dashboard-test--dialog)
        (agent-dashboard--draw)
        (should (= (window-start window) 1))
        (should (string-search "## Dialog on its screen"
                               (agent-dashboard-test--preview)))))))

(ert-deftest agent-dashboard-test-replace-text-changes-only-what-differs ()
  "Text is replaced where it differs, and markers elsewhere stay in their text."
  (pcase-dolist (`(,old ,new)
                 '(("head 5s\nbody one\nbody two" "head 12m\nbody one\nbody two")
                   ("body one\nbody two" "body one\nbody two\nbody three")
                   ("one two three" "one three")
                   ("aaa" "aa")
                   ("aa" "aaa")
                   ("same" "same")
                   ("" "new")
                   ("old" "")
                   ("día — uno" "día — dos")))
    (with-temp-buffer
      (insert old)
      (agent-dashboard--replace-text new)
      (should (equal (buffer-string) new))))
  (with-temp-buffer
    (insert "head 5s\nbody one\nbody two")
    (let ((marker (copy-marker (- (point-max) 3))))
      (agent-dashboard--replace-text "head 12m\nbody one\nbody two")
      (should (equal (buffer-substring marker (point-max)) "two")))))

(ert-deftest agent-dashboard-test-time-suffix-is-for-a-full-time-only ()
  "A time is shown for a full ISO 8601 time, and nothing for anything else."
  (should (string-match-p "\\` ([0-9]+ [[:alpha:]]+ [0-9][0-9]:[0-9][0-9])\\'"
                          (agent-dashboard--time-suffix
                           "2001-02-03T04:05:06.789Z")))
  (should (string-match-p "\\` ([0-9][0-9]:[0-9][0-9])\\'"
                          (agent-dashboard--time-suffix
                           (format-time-string "%FT%T%z"))))
  (dolist (other '(nil "" "yesterday" "2026-12-17" 17))
    (should (equal (agent-dashboard--time-suffix other) ""))))

(ert-deftest agent-dashboard-test-transcript-is-read-again-only-when-changed ()
  "A transcript is read once for as long as it stays the size it was."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--say session "assistant" "Status: done")
      (agent-dashboard-test--open)
      (agent-dashboard--draw)
      (agent-dashboard--draw)
      (should (= agent-dashboard-test--reads 1))
      (agent-dashboard-test--say session "assistant" "Status: waiting on you")
      (agent-dashboard--draw)
      (agent-dashboard--draw)
      (should (= agent-dashboard-test--reads 2)))))

(ert-deftest agent-dashboard-test-scroll-keys-scroll-the-preview ()
  "The scroll keys move through the preview, and the list stays selected."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--say
       session "assistant" (mapconcat (lambda (n) (format "paragraph %d" n))
                                      (number-sequence 1 200) "\n"))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (let ((window (get-buffer-window agent-dashboard--preview-buffer-name))
            (dashboard (selected-window)))
        (agent-dashboard-scroll-preview)
        (should (> (window-start window) 1))
        (should (eq (selected-window) dashboard))
        (agent-dashboard-scroll-preview-back)
        (should (= (window-start window) 1))
        (should (eq (selected-window) dashboard))
        (agent-test-helper-with-messages messages
          (agent-dashboard-scroll-preview-back)
          (should (string-search "This is where its preview begins" messages)))
        (dotimes (_ 80)
          (agent-dashboard-scroll-preview))
        (agent-test-helper-with-messages messages
          (agent-dashboard-scroll-preview)
          (should (string-search "This is where its preview ends" messages)))
        (should (eq (selected-window) dashboard))))))

;;;; Going to a session and leaving

(ert-deftest agent-dashboard-test-visit-shows-the-session-in-this-window ()
  "Going to a session closes the preview and shows it where the list was."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-visit)
      (should (eq (window-buffer) session))
      (should (one-window-p))
      (should (get-buffer agent-dashboard--buffer-name)))))

(ert-deftest agent-dashboard-test-quit-closes-the-list-and-its-preview ()
  "Leaving the dashboard takes the list and the preview off the screen."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let ((before (window-buffer)))
      (agent-dashboard-test--open)
      (agent-dashboard-quit)
      (should (one-window-p))
      (should (eq (window-buffer) before)))
    (agent-dashboard-test--open)
    (select-window (get-buffer-window agent-dashboard--preview-buffer-name))
    (agent-dashboard-preview-quit)
    (should (one-window-p))
    (should (equal (buffer-name (window-buffer)) agent-dashboard--buffer-name))))

;;;; Snoozing, exiting, starting

(ert-deftest agent-dashboard-test-snooze-key-snoozes-and-unsnoozes ()
  "The snooze key asks for how long, and unsnoozes without asking."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (agent-dashboard-toggle-snooze))
      (should (agent-session-snoozed-p session))
      (should (equal (agent-dashboard-test--listed) '("alpha")))
      (should-not (string-search "(z)" (buffer-string)))
      (agent-dashboard-test--goto session)
      (agent-dashboard-toggle-snooze)
      (should-not (agent-session-snoozed-p session)))))

(ert-deftest agent-dashboard-test-session-snoozed-leaves-the-list ()
  "While snoozed sessions are left out, snoozing one takes it off the list."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50)))
      (let ((agent-hide-snoozed-sessions t))
        (agent-dashboard-test--open))
      (agent-dashboard-test--goto first)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (agent-dashboard-toggle-snooze))
      (should (equal (agent-dashboard-test--listed) '("beta")))
      (should (eq (tabulated-list-get-id) second))
      (should (string-search "1 snoozed hidden" (agent-dashboard--mode-line))))))

(ert-deftest agent-dashboard-test-point-stays-on-the-line-of-a-session-snoozed ()
  "Snoozing leaves point where the next session comes; unsnoozing follows."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (should (= (agent-dashboard-test--line) 1))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (agent-dashboard-toggle-snooze))
      (should (equal (agent-dashboard-test--listed) '("beta" "alpha")))
      (should (= (agent-dashboard-test--line) 1))
      (should (eq (tabulated-list-get-id) second))
      (should-not agent-dashboard--released)
      (agent-dashboard-test--goto first)
      (agent-dashboard-toggle-snooze)
      (should (equal (agent-dashboard-test--listed) '("alpha" "beta")))
      (should (eq (tabulated-list-get-id) first)))))

(ert-deftest agent-dashboard-test-point-follows-a-session-that-moves-by-itself ()
  "A session that moves in the list without being dealt with keeps point."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (with-current-buffer first
        (setq-local agent--session-state 'busy))
      (agent-dashboard--draw)
      (should (equal (agent-dashboard-test--listed) '("beta" "alpha")))
      (should (eq (tabulated-list-get-id) first))
      (should (buffer-live-p second)))))

(ert-deftest agent-dashboard-test-release-ends-when-the-session-does-not-move ()
  "A session dealt with that stays where it is keeps point, and is followed later."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5)))
      (agent-dashboard-test--session "beta" :state 'waiting :changed 50)
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard--release (list first))
      (agent-dashboard--draw)
      (should (eq (tabulated-list-get-id) first))
      (should (agent-dashboard--released-p first))
      (setcdr agent-dashboard--released
              (- (float-time) agent-dashboard--release-seconds 1))
      (should-not (agent-dashboard--released-p first))
      (with-current-buffer first
        (setq-local agent--session-state 'busy))
      (agent-dashboard--draw)
      (should (eq (tabulated-list-get-id) first)))))

(ert-deftest agent-dashboard-test-list-window-fits-the-sessions-that-come ()
  "The list's window takes a line for each session that comes, from the preview."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let* ((dashboard (agent-dashboard-test--open))
           (window (get-buffer-window dashboard))
           (preview (get-buffer-window agent-dashboard--preview-buffer-name))
           (total (+ (window-total-height window)
                     (window-total-height preview)))
           (before (window-total-height window)))
      (should (= before (agent-dashboard--list-lines total)))
      (dolist (name '("beta" "gamma" "delta" "epsilon"))
        (agent-dashboard-test--session name :state 'waiting))
      (agent-dashboard--draw)
      (should (= (length agent-dashboard--drawn-rows) 5))
      (should (= (window-total-height window)
                 (agent-dashboard--list-lines total)))
      (should (> (window-total-height window) before))
      (should (= (+ (window-total-height window)
                    (window-total-height preview))
                 total))
      (window-resize window -1)
      (let ((by-hand (window-total-height window)))
        (agent-dashboard--draw)
        (should (= (window-total-height window) by-hand))))))

(ert-deftest agent-dashboard-test-list-window-keeps-its-height ()
  "A window that opens under the dashboard takes its lines from the preview."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let* ((dashboard (agent-dashboard-test--open))
           (window (get-buffer-window dashboard))
           (preview (get-buffer-window agent-dashboard--preview-buffer-name))
           (side (generate-new-buffer " *agent-dashboard-test-side*")))
      (unwind-protect
          (dolist (name '(nil "beta"))
            (when name
              (agent-dashboard-test--session name :state 'waiting)
              (agent-dashboard--draw))
            (let ((list-lines (window-total-height window))
                  (preview-lines (window-total-height preview)))
              (should (window-preserved-size window))
              (let ((below (display-buffer
                            side '(display-buffer-in-side-window
                                   (side . bottom) (window-height . 5)))))
                (should (= (window-total-height window) list-lines))
                (should (< (window-total-height preview) preview-lines))
                (delete-window below))
              (should (= (window-total-height window) list-lines))
              (should (= (window-total-height preview) preview-lines))))
        (kill-buffer side)))))

(ert-deftest agent-dashboard-test-exit-keys-exit-without-asking ()
  "The exit keys exit the session as the menu's keys do in it, and ask nothing."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting))
          (exited nil))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (cl-letf (((symbol-function 'agent-exit)
                 (lambda () (push (list 'with-skills (current-buffer)) exited)))
                ((symbol-function 'agent-exit-without-skills)
                 (lambda () (push (list 'without (current-buffer)) exited))))
        (agent-dashboard-exit)
        (should (equal exited (list (list 'with-skills session))))
        (agent-dashboard-exit-without-skills)
        (should (equal (car exited) (list 'without session)))))))

;;;; Marked sessions

(ert-deftest agent-dashboard-test-mark-keys-mark-and-unmark ()
  "A mark shows at the start of the line, moves on, and outlasts a redraw."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50))
          (third (agent-dashboard-test--session "gamma" :state 'busy)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard-mark)
      (should (eq (tabulated-list-get-id) second))
      (agent-dashboard-mark)
      (should (equal (agent-dashboard-test--marked-lines) '("alpha" "beta")))
      (should (string-search "2 marked" (agent-dashboard--mode-line)))
      (agent-dashboard--draw)
      (should (equal (agent-dashboard-test--marked-lines) '("alpha" "beta")))
      (should (eq (get-text-property (point-min) 'face) 'agent-dashboard-mark))
      (should-not (buffer-modified-p))
      (agent-dashboard-test--goto first)
      (agent-dashboard-unmark)
      (should (equal (agent-dashboard-test--marked-lines) '("beta")))
      (should (equal agent-dashboard--marked (list second)))
      (agent-dashboard-unmark-all)
      (should-not (agent-dashboard-test--marked-lines))
      (should-not agent-dashboard--marked)
      (should-not (string-search "marked" (agent-dashboard--mode-line)))
      (should (buffer-live-p third)))))

(ert-deftest agent-dashboard-test-mark-is-lost-with-the-line ()
  "A session that ends, or that the list leaves out, is no longer marked."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting))
          (second (agent-dashboard-test--session "beta" :state 'waiting)))
      (let ((agent-hide-snoozed-sessions t))
        (agent-dashboard-test--open))
      (agent-dashboard-test--goto first)
      (agent-dashboard-mark)
      (agent-dashboard-test--goto second)
      (agent-dashboard-mark)
      (with-current-buffer first
        (setq agent--snoozed t))
      (agent-dashboard--draw)
      (should (equal agent-dashboard--marked (list second)))
      (let ((agent-session-being-replaced t)
            (kill-buffer-query-functions nil))
        (kill-buffer second))
      (agent-dashboard--draw)
      (should-not agent-dashboard--marked))))

(ert-deftest agent-dashboard-test-exit-key-exits-the-marked-sessions ()
  "With sessions marked, the exit key exits them all and not the one at point."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50))
          (third (agent-dashboard-test--session "gamma" :state 'busy))
          (exited nil))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard-mark)
      (agent-dashboard-mark)
      (should (eq (tabulated-list-get-id) third))
      (cl-letf (((symbol-function 'agent-exit)
                 (lambda () (push (current-buffer) exited))))
        (agent-test-helper-with-messages messages
          (agent-dashboard-exit)
          (should (string-search "Exiting 2 sessions" messages))))
      (should (equal (reverse exited) (list first second)))
      (should-not agent-dashboard--marked)
      (should-not (agent-dashboard-test--marked-lines)))))

(ert-deftest agent-dashboard-test-exit-stops-at-a-session-that-fails ()
  "An error from one session leaves those after it marked and not exited."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50))
          (exited nil))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard-mark)
      (agent-dashboard-mark)
      (cl-letf (((symbol-function 'agent-exit)
                 (lambda ()
                   (when (eq (current-buffer) second)
                     (user-error "It cannot be exited"))
                   (push (current-buffer) exited))))
        (should-error (agent-dashboard-exit) :type 'user-error))
      (should (equal exited (list first)))
      (should (equal agent-dashboard--marked (list second))))))

(ert-deftest agent-dashboard-test-snooze-key-snoozes-the-marked-sessions ()
  "With sessions marked, the snooze key asks once and snoozes those awake."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50 :snoozed t))
          (third (agent-dashboard-test--session "gamma" :state 'busy))
          (asked 0))
      (agent-dashboard-test--open)
      (dolist (session (list first second))
        (agent-dashboard-test--goto session)
        (agent-dashboard-mark))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) (cl-incf asked) "")))
        (agent-dashboard-toggle-snooze))
      (should (= asked 1))
      (should (agent-session-snoozed-p first))
      (should (agent-session-snoozed-p second))
      (should-not (agent-session-snoozed-p third))
      (dolist (session (list first second))
        (agent-dashboard-test--goto session)
        (agent-dashboard-mark))
      (agent-dashboard-toggle-snooze)
      (should-not (agent-session-snoozed-p first))
      (should-not (agent-session-snoozed-p second))
      (should-not agent-dashboard--marked))))

(ert-deftest agent-dashboard-test-reply-goes-to-the-marked-sessions ()
  "With sessions marked, one reply is written for them and sent to each."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50))
          (third (agent-dashboard-test--session "gamma" :state 'waiting
                                                :changed 500)))
      (let ((dashboard (agent-dashboard-test--open)))
        (agent-dashboard-test--goto first)
        (agent-dashboard-mark)
        (agent-dashboard-mark)
        (agent-dashboard-reply)
        (should (string-search "Reply to 2 sessions" header-line-format))
        (insert "Go on.")
        (agent-test-helper-with-messages messages
          (agent-compose-send)
          (should (string-search "Sent to 2 sessions" messages)))
        (should (equal (sort (mapcar #'cdr agent-dashboard-test--sent)
                             (lambda (a b)
                               (string< (buffer-name a) (buffer-name b))))
                       (list first second)))
        (should (equal (mapcar #'car agent-dashboard-test--sent)
                       '("Go on." "Go on.")))
        (should (buffer-live-p third))
        (with-current-buffer dashboard
          (should-not agent-dashboard--marked))))))

(ert-deftest agent-dashboard-test-reply-stays-for-the-sessions-not-sent-it ()
  "A reply to several is sent where it can be, and stays for the others alone."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50)))
      (agent-dashboard-test--say second "assistant" "Shall I push?")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard-mark)
      (agent-dashboard-mark)
      (agent-dashboard-reply)
      (insert "Yes.")
      (let ((reply (current-buffer)))
        (agent-dashboard-test--say second "assistant" "Or shall I delete it?")
        (let ((message (cadr (should-error (agent-compose-send)
                                           :type 'user-error))))
          (should (string-search "Sent to alpha" message))
          (should (string-search "beta has moved on" message)))
        (should (equal agent-dashboard-test--sent (list (cons "Yes." first))))
        (should (buffer-live-p reply))
        (should (equal (buffer-string) "Yes."))
        (should (equal (mapcar #'car agent-dashboard--reply-targets)
                       (list second)))
        (should (string-search "Reply to beta" header-line-format))
        (agent-compose-send)
        (should (equal (car agent-dashboard-test--sent) (cons "Yes." second)))
        (should (= (length agent-dashboard-test--sent) 2))
        (should-not (buffer-live-p reply))))))

(ert-deftest agent-dashboard-test-new-session-is-like-the-one-at-point ()
  "A new session written from a line takes its backend and its directory."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting :backend 'two
                    :directory "~/repo/other/"))
          (agent-new-session-backend nil))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (should (eq (key-binding (kbd "c")) 'agent-new-session))
      (let ((preview (get-buffer-window agent-dashboard--preview-buffer-name)))
        (agent-new-session)
        (should (derived-mode-p 'agent-new-session-mode))
        (should (eq (plist-get agent--new-session-context :backend) 'two))
        (should (equal (plist-get agent--new-session-context :directory)
                       "~/repo/other/"))
        (should (eq (window-in-direction 'above) preview))))))

(ert-deftest agent-dashboard-test-new-session-has-the-backend-the-user-set ()
  "With a backend set, a new session written from a line has that backend."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting :backend 'two
                    :directory "~/repo/other/"))
          (agent-new-session-backend 'one))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-new-session)
      (should (eq (plist-get agent--new-session-context :backend) 'one))
      (should (equal (plist-get agent--new-session-context :directory)
                     "~/repo/other/")))))

(ert-deftest agent-dashboard-test-open-dashboard-is-set-up-on-reload ()
  "A dashboard open while the library is loaded again gets what it needs."
  (agent-dashboard-test--with-sessions
    (agent-dashboard-test--session "alpha" :state 'waiting)
    (let ((dashboard (agent-dashboard-test--open)))
      (kill-local-variable 'agent--new-session-context-function)
      (kill-local-variable 'agent--compose-display-action-function)
      (setq agent-dashboard--released (cons (current-buffer) (float-time)))
      (load (expand-file-name "../agent-dashboard.el"
                              (file-name-directory agent-dashboard-test--file))
            nil t)
      (with-current-buffer dashboard
        (should (eq agent--new-session-context-function
                    #'agent-dashboard--new-session-context))
        (should (eq agent--compose-display-action-function
                    #'agent-dashboard--compose-action))
        (should (memq #'agent-dashboard--follow-point post-command-hook))
        (should (memq #'agent-dashboard--fit-sorted-column
                      post-command-hook))
        (should-not agent-dashboard--released)
        (agent-dashboard--draw)))))

(ert-deftest agent-dashboard-test-reply-that-names-no-session-stays ()
  "A reply buffer that says no session, as one from before an update, is kept."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (insert "Yes.")
      (setq agent-dashboard--reply-targets nil)
      (let ((reply (current-buffer)))
        (should (string-search
                 "no longer says which session"
                 (cadr (should-error (agent-compose-send) :type 'user-error))))
        (should (buffer-live-p reply))
        (should (equal (buffer-string) "Yes."))
        (should-not agent-dashboard-test--sent)))))

(ert-deftest agent-dashboard-test-new-session-on-an-empty-line ()
  "On a line with no session the key is the plain command."
  (agent-dashboard-test--with-sessions
    (let ((agent-new-session-backend 'two))
      (agent-dashboard-test--open)
      (agent-new-session)
      (should (derived-mode-p 'agent-new-session-mode))
      (should (eq (plist-get agent--new-session-context :backend) 'two))
      (should (equal (plist-get agent--new-session-context :directory)
                     "~/elsewhere/")))))

;;;; Replying

(ert-deftest agent-dashboard-test-reply-is-sent-as-your-own-prompt ()
  "A reply written from the list reaches the session and counts as typed."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (agent-dashboard-test--say session "assistant" "Status: waiting on you")
      (let ((dashboard (agent-dashboard-test--open)))
        (agent-dashboard-test--goto session)
        (agent-dashboard-reply)
        (should (derived-mode-p 'agent-dashboard-reply-mode))
        (should (string-search "Reply to alpha" header-line-format))
        (should (eq (key-binding (kbd "C-c C-c")) 'agent-compose-send))
        (insert "  Take the first.  \n")
        (let ((reply (current-buffer)))
          (agent-test-helper-with-messages messages
            (agent-compose-send)
            (should (string-search "Sent to alpha" messages)))
          (should (equal agent-dashboard-test--sent
                         (list (cons "Take the first." session))))
          (should (member (cons 'user-submit session)
                          agent-dashboard-test--events))
          (should-not (buffer-live-p reply))
          (should (eq (window-buffer) dashboard))
          (with-current-buffer dashboard
            (should (string-search "working" (buffer-string)))))))))

(ert-deftest agent-dashboard-test-point-stays-on-the-line-of-a-session-replied-to ()
  "Once a reply is sent, point is on the line where the next session comes."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (second (agent-dashboard-test--session "beta" :state 'waiting
                                                 :changed 50)))
      (let ((dashboard (agent-dashboard-test--open)))
        (agent-dashboard-test--goto first)
        (should (= (agent-dashboard-test--line) 1))
        (agent-dashboard-reply)
        (insert "Go on.")
        (agent-compose-send)
        (should (eq (window-buffer) dashboard))
        (with-current-buffer dashboard
          (should (equal (agent-dashboard-test--listed) '("beta" "alpha")))
          (should (eq (tabulated-list-get-id (window-point)) second))
          (should (= (line-number-at-pos (window-point)) 1)))
        (should (string-search "# beta" (agent-dashboard-test--preview)))))))

(ert-deftest agent-dashboard-test-reply-is-held-when-the-session-wrote-since ()
  "A reply begun before the session wrote again is not sent the first time."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (agent-dashboard-test--say session "assistant" "Shall I push?")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (insert "Yes, push.")
      (let ((reply (current-buffer)))
        (agent-dashboard-test--say session "assistant"
                                   "On second thought, shall I delete it?")
        (should-error (agent-compose-send) :type 'user-error)
        (should-not agent-dashboard-test--sent)
        (should (buffer-live-p reply))
        (should (equal (buffer-string) "Yes, push."))
        (should (string-search "shall I delete it"
                               (agent-dashboard-test--preview)))
        (agent-compose-send)
        (should (equal agent-dashboard-test--sent
                       (list (cons "Yes, push." session))))))))

(ert-deftest agent-dashboard-test-reply-is-held-when-the-state-changed ()
  "A reply begun in another spell of the session's state is held once too."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 50)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (insert "Go.")
      (with-current-buffer session
        (setq-local agent--session-state-changed-at (float-time)))
      (should-error (agent-compose-send) :type 'user-error)
      (should-not agent-dashboard-test--sent)
      (agent-compose-send)
      (should (equal (caar agent-dashboard-test--sent) "Go.")))))

(ert-deftest agent-dashboard-test-reply-is-not-held-when-background-work-ends ()
  "Background work that ends while a session waits holds no reply to it."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 50 :background t)))
      (agent-dashboard-test--say session "assistant" "Shall I push?")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (insert "Yes.")
      (with-current-buffer session
        (setq agent-dashboard-test--background nil))
      (should (eq (agent-session-display-state session) 'waiting))
      (agent-compose-send)
      (should (equal (caar agent-dashboard-test--sent) "Yes.")))))

(ert-deftest agent-dashboard-test-reply-to-an-unreadable-session-opens-nothing ()
  "A session whose transcript cannot be read gets no reply buffer."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (with-current-buffer session
        (setq agent-dashboard-test--transcript 'broken))
      (let ((dashboard (agent-dashboard-test--open)))
        (agent-dashboard-test--goto session)
        (should (string-search "The transcript is gone"
                               (cadr (should-error (agent-dashboard-reply)))))
        (should (eq (current-buffer) dashboard))
        (should-not (seq-find (lambda (buffer)
                                (string-prefix-p "*agent-reply"
                                                 (buffer-name buffer)))
                              (buffer-list)))))))

(ert-deftest agent-dashboard-test-reply-to-a-working-session-joins-its-turn ()
  "What a working session writes meanwhile does not hold a reply to it."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'busy
                                                  :changed 5)))
      (agent-dashboard-test--say session "assistant" "Looking.")
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (insert "Also check the tests.")
      (agent-dashboard-test--say session "assistant" "Still looking.")
      (agent-compose-send)
      (should (equal (caar agent-dashboard-test--sent)
                     "Also check the tests.")))))

(ert-deftest agent-dashboard-test-reply-that-cannot-be-sent-stays ()
  "A reply stays in its buffer when it is empty, refused or has no session."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (let ((reply (current-buffer)))
        (should-error (agent-compose-send) :type 'user-error)
        (insert "Go.")
        (let ((agent-session-input-state-functions
               (list (lambda (_buffer) (list :box nil :dialog t)))))
          (should (string-search
                   "a dialog is open"
                   (cadr (should-error (agent-compose-send)
                                       :type 'user-error)))))
        (should-not agent-dashboard-test--sent)
        (kill-buffer session)
        (should-error (agent-compose-send) :type 'user-error)
        (should (buffer-live-p reply))
        (should (equal (buffer-string) "Go."))))))

(ert-deftest agent-dashboard-test-reply-begun-earlier-is-found-again ()
  "Text begun for a session is there when the reply key is pressed again."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5))
          (other (agent-dashboard-test--session "beta" :state 'waiting
                                                :changed 50)))
      (let ((dashboard (agent-dashboard-test--open)))
        (agent-dashboard-test--goto session)
        (agent-dashboard-reply)
        (insert "Half a thought")
        (let ((reply (current-buffer))
              (basis (cdar agent-dashboard--reply-targets)))
          (agent-dashboard-test--say session "assistant" "More.")
          (select-window (get-buffer-window dashboard))
          (agent-dashboard-reply)
          (should (eq (current-buffer) reply))
          (should (equal (buffer-string) "Half a thought"))
          (should (equal (cdar agent-dashboard--reply-targets) basis))
          (select-window (get-buffer-window dashboard))
          (agent-dashboard-test--goto other)
          (agent-dashboard-reply)
          (should-not (eq (current-buffer) reply))
          (should (equal (mapcar #'car agent-dashboard--reply-targets)
                         (list other))))))))

(ert-deftest agent-dashboard-test-empty-reply-buffer-is-bound-afresh ()
  "A reply buffer left empty is bound to where its session stands now."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting
                                                  :changed 5)))
      (let ((dashboard (agent-dashboard-test--open)))
        (agent-dashboard-test--goto session)
        (agent-dashboard-reply)
        (let ((reply (current-buffer)))
          (agent-dashboard-test--say session "assistant" "More.")
          (select-window (get-buffer-window dashboard))
          (agent-dashboard--draw)
          (agent-dashboard-reply)
          (should (eq (current-buffer) reply))
          (insert "Fine.")
          (agent-compose-send)
          (should (equal (caar agent-dashboard-test--sent) "Fine.")))))))

(ert-deftest agent-dashboard-test-cancelled-reply-is-on-the-kill-ring ()
  "Giving a reply up closes its buffer and keeps its text to yank."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session "alpha" :state 'waiting)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-reply)
      (insert "Never mind")
      (agent-compose-cancel)
      (should (equal (car kill-ring) "Never mind"))
      (should-not agent-dashboard-test--sent)
      (should-not (agent-dashboard--reply-draft (list session))))))

;;;; Answering a dialog

(ert-deftest agent-dashboard-test-digit-answers-the-dialog-the-preview-shows ()
  "A digit goes to the session when the preview shows the dialog as it is."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-test--read-dialog)
      (agent-test-helper-with-messages messages
        (agent-dashboard-answer "2")
        (should (string-search "Answered alpha with 2" messages)))
      (should (equal agent-dashboard-test--keys (list (cons session "2")))))))

(ert-deftest agent-dashboard-test-digit-waits-until-the-dialog-could-be-read ()
  "A key pressed as a dialog comes into the preview is not sent, nor held down."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-test-helper-with-messages messages
        (agent-dashboard-answer "1")
        (should (string-search "then press 1 again" messages)))
      (should-not agent-dashboard-test--keys)
      (with-current-buffer agent-dashboard--preview-buffer-name
        (setq agent-dashboard--preview-dialog-since
              (- (float-time) (* 0.6 agent-dashboard--read-seconds))))
      (agent-dashboard-answer "1")
      (should-not agent-dashboard-test--keys)
      (with-current-buffer agent-dashboard--preview-buffer-name
        (should (< (- (float-time) agent-dashboard--preview-dialog-since)
                   (* 0.5 agent-dashboard--read-seconds))))
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-answer "1")
      (should (equal agent-dashboard-test--keys (list (cons session "1")))))))

(ert-deftest agent-dashboard-test-digit-waits-when-the-preview-was-out-of-sight ()
  "A dialog in a preview just opened again has to be read again."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-test--read-dialog)
      (agent-dashboard--close-preview)
      (agent-dashboard-scroll-preview)
      (should (get-buffer-window agent-dashboard--preview-buffer-name))
      (agent-dashboard-answer "1")
      (should-not agent-dashboard-test--keys)
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-answer "1")
      (should (equal agent-dashboard-test--keys (list (cons session "1")))))))

(ert-deftest agent-dashboard-test-key-pressed-twice-answers-one-dialog ()
  "After an answer point is on the next session, whose dialog a key must wait for."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session
                  "alpha" :state 'waiting :changed 5
                  :screen agent-dashboard-test--dialog))
          (second (agent-dashboard-test--session
                   "beta" :state 'waiting :changed 50
                   :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard-test--read-dialog)
      (cl-letf (((symbol-function 'eat-term-send-string)
                 (lambda (terminal input)
                   (push (cons terminal input) agent-dashboard-test--keys)
                   (with-current-buffer terminal
                     (erase-buffer)
                     (setq-local agent--session-state 'busy)))))
        (agent-dashboard-answer "1")
        (should (equal agent-dashboard-test--keys (list (cons first "1"))))
        (should (equal (agent-dashboard-test--listed) '("beta" "alpha")))
        (should (eq (tabulated-list-get-id) second))
        (should (string-search "# beta" (agent-dashboard-test--preview)))
        (agent-dashboard-answer "1")
        (agent-dashboard-answer "1")
        (should (equal agent-dashboard-test--keys (list (cons first "1"))))
        (agent-dashboard-test--read-dialog)
        (agent-dashboard-answer "1")
        (should (equal (car agent-dashboard-test--keys) (cons second "1")))))))

(ert-deftest agent-dashboard-test-digit-waits-until-the-dialog-was-shown ()
  "With the preview closed, the first press opens it and sends nothing."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog))
          (agent-dashboard-preview nil))
      (agent-dashboard-test--open)
      (should (agent-dashboard--goto-session session))
      (agent-test-helper-with-messages messages
        (agent-dashboard-answer "1")
        (should (string-search "then press 1 again" messages)))
      (should-not agent-dashboard-test--keys)
      (should (string-search "rm -rf build" (agent-dashboard-test--preview)))
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-answer "1")
      (should (equal agent-dashboard-test--keys (list (cons session "1")))))))

(ert-deftest agent-dashboard-test-digit-waits-when-the-dialog-changed ()
  "A dialog that changed since it was shown is shown again before a key goes."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-test--show-screen
       session "Delete the repository?\n\n❯ 1. Yes\n  2. No")
      (agent-dashboard-answer "1")
      (should-not agent-dashboard-test--keys)
      (should (string-search "Delete the repository?"
                             (agent-dashboard-test--preview)))
      (should (string-search "Dialog: Delete the repository?"
                             (with-current-buffer agent-dashboard--buffer-name
                               (buffer-string))))
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-answer "1")
      (should (equal agent-dashboard-test--keys (list (cons session "1")))))))

(ert-deftest agent-dashboard-test-digit-waits-when-another-line-was-shown ()
  "The dialog of a line the preview has not shown yet is shown first."
  (agent-dashboard-test--with-sessions
    (let ((first (agent-dashboard-test--session
                  "alpha" :state 'waiting :changed 5
                  :screen agent-dashboard-test--dialog))
          (second (agent-dashboard-test--session
                   "beta" :state 'waiting :changed 50
                   :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto first)
      (agent-dashboard-test--read-dialog)
      (should (agent-dashboard--goto-session second))
      (agent-dashboard-answer "3")
      (should-not agent-dashboard-test--keys)
      (should (string-search "# beta" (agent-dashboard-test--preview)))
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-answer "3")
      (should (equal agent-dashboard-test--keys (list (cons second "3")))))))

(ert-deftest agent-dashboard-test-digit-is-refused-without-dialog-or-option ()
  "A digit does nothing for a session with no dialog or no such option."
  (agent-dashboard-test--with-sessions
    (let ((plain (agent-dashboard-test--session "alpha" :state 'waiting
                                                :changed 5))
          (asking (agent-dashboard-test--session
                   "beta" :state 'waiting :changed 50
                   :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto plain)
      (should-error (agent-dashboard-answer "1") :type 'user-error)
      (agent-dashboard-test--goto asking)
      (should-error (agent-dashboard-answer "7") :type 'user-error)
      (agent-dashboard-test--show-screen asking "")
      (should-error (agent-dashboard-answer "1") :type 'user-error)
      (should-not agent-dashboard-test--keys)
      (should-not (string-search "Dialog:" (buffer-string))))))

(ert-deftest agent-dashboard-test-yes-and-no-choose-the-option-that-says-so ()
  "The Yes and No keys send the digit of the option labelled so."
  (agent-dashboard-test--with-sessions
    (let ((session (agent-dashboard-test--session
                    "alpha" :state 'waiting
                    :screen agent-dashboard-test--dialog)))
      (agent-dashboard-test--open)
      (agent-dashboard-test--goto session)
      (agent-dashboard-test--read-dialog)
      (agent-dashboard-answer-yes)
      (should (equal (car agent-dashboard-test--keys) (cons session "1")))
      (agent-dashboard-answer-no)
      (should (equal (car agent-dashboard-test--keys) (cons session "3")))
      (agent-dashboard-test--show-screen
       session "Go on?\n\n❯ 1. Yes, and bypass every check\n  2. Yes, once")
      (agent-dashboard--draw)
      (should-error (agent-dashboard-answer-yes) :type 'user-error)
      (should-error (agent-dashboard-answer-no) :type 'user-error)
      (should (= (length agent-dashboard-test--keys) 2)))))

(ert-deftest agent-dashboard-test-option-labelled-never-chooses-among-several ()
  "A word names the option labelled so alone, else the only one beginning so."
  (should (equal (agent-dashboard--option-labelled
                  '(("1" . "Yes") ("2" . "Yes, and don't ask again")
                    ("3" . "No, and tell Claude what to do differently (esc)"))
                  "Yes")
                 "1"))
  (should (equal (agent-dashboard--option-labelled
                  '(("1" . "Yes") ("2" . "Yes, always") ("3" . "No, never"))
                  "No")
                 "3"))
  (should (equal (agent-dashboard--option-labelled
                  '(("1" . "yes, go on") ("2" . "Not now")) "Yes")
                 "1"))
  (should-not (agent-dashboard--option-labelled
               '(("1" . "Yes, once") ("2" . "Yes, always")) "Yes"))
  (should-not (agent-dashboard--option-labelled
               '(("1" . "Not now") ("2" . "Nothing")) "No"))
  (should-not (agent-dashboard--option-labelled nil "Yes")))

(provide 'agent-dashboard-test)
;;; agent-dashboard-test.el ends here
