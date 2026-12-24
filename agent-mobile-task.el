;;; agent-mobile-task.el --- Review task actions in a paired app -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The desktop task owner builds the plan from Org.  Only an authenticated
;; request can call its action.  No key emulation.

;;; Code:

(require 'agent-auto)
(require 'agent-decision)
(require 'agent-remote)

(defun agent-mobile-task--open ()
  "Read the current decision without repairing interrupted writes."
  (let ((record (agent-decision-read)))
    (unless (and record (equal (agent-decision-state record) "open"))
      (user-error "This decision is no longer open"))
    (agent-auto--open-decision)))

(defun agent-mobile-task--questions (record)
  "Describe RECORD and all current drafts without executing an option."
  (let ((drafts (agent-decision-drafts record)))
    (vconcat
     (cl-loop for item in (agent-decision-items record) for i from 0
              collect
              (list :question (agent-decision-get item 'question)
                    :why (agent-decision-get item 'why)
                    :recommended (agent-decision-recommended item)
                    :options
                    (vconcat
                     (cl-loop for option in (agent-decision-options item) for j from 0
                              for effect = (agent-decision-effect option)
                              collect
                              (list :label (agent-decision-get option 'label)
                                    :kind (agent-decision-kind effect)
                                    :target (agent-decision-get effect 'to_label)
                                    :text (alist-get (cons i j) drafts nil nil #'equal)))))))))

(defun agent-mobile-task--answer (record request)
  "Validate every index of REQUEST against RECORD before building its answer."
  (if (equal "comment" (alist-get 'action request))
      (let ((text (alist-get 'text request)))
        (unless (and (agent-auto--comments-p record)
                     (stringp text) (not (string-blank-p text)))
          (user-error "Comment unavailable"))
        (agent-decision-comment record text))
    (let ((indexes (alist-get 'choices request))
          (items (agent-decision-items record)))
      (unless (and (vectorp indexes) (= (length items) (length indexes)))
        (user-error "Answer each question"))
      (agent-decision-answer
       record
       (cl-loop for j across indexes for item in items for i from 0
                unless (and (natnump j) (< j (length (agent-decision-options item))))
                do (user-error "Invalid option")
                collect (cons i j))
       (agent-decision-drafts record)))))

(defun agent-mobile-task--prepare (description plan run &optional state)
  "Return a review of DESCRIPTION and PLAN, with RUN and result STATE."
  (when (stringp plan) (user-error "%s" plan))
  (let* ((directory (plist-get plan :directory))
         (buffer (plist-get plan :buffer))
         (task (plist-get plan :task))
         (backend (and plan (or (plist-get plan :backend)
                                (and buffer (agent--detect-backend buffer))
                                (plist-get task :backend) (agent-auto--backend))))
         (account (cond (buffer (agent--session-account-name buffer))
                        (backend (agent-account-resolve
                                  backend nil (or (plist-get task :directory) directory)))))
         (approval (and plan (agent-auto--approval-hash directory (plist-get plan :text)))))
    (when buffer
      (let ((input (agent-remote--input buffer)))
        (when (or (plist-get input :dialog) (agent-send-refusal buffer))
          (user-error "The session is waiting for input. Review it in Agents"))))
    (list :text (if (not plan) description
                  (format "%s\n\n%s · %s%s\n%s" description backend (or account "default")
                          (cond (buffer (concat " · " (buffer-name buffer)))
                                (task (concat " · " (plist-get task :session)))
                                (t ""))
                          (agent-auto--approval-text (list plan))))
          :basis (list backend account directory approval (plist-get task :session)
                       (and buffer (agent-remote--instance buffer))
                       agent-auto-instructions agent-auto-decision-instructions)
          :run (lambda ()
                 (let ((agent-account--starting (and account (cons backend account)))
                       (agent-inhibit-prompts t))
                   (funcall run approval)
                   (or state "submitted"))))))

(defun agent-mobile-task--decision (request context)
  "Build a current answer plan from REQUEST and trusted task CONTEXT."
  (let* ((record (agent-mobile-task--open))
         (marker (point-marker))
         (subject (agent-auto--decision-subject marker))
         (drafts (agent-decision-drafts record))
         (reply (agent-mobile-task--answer record request))
         (chosen (agent-decision-chosen reply))
         (comment (agent-decision-get reply 'comment))
         (descriptions nil)
         (delivery nil))
    (dolist (choice chosen)
      (let* ((effect (agent-decision-effect (nth 1 choice)))
             (kind (agent-decision-kind effect)))
        (pcase kind
          ("command"
           (let ((explanation (cdr (assoc (agent-decision-get effect 'command)
                                          (plist-get context :commands)))))
             (unless explanation (user-error "Review this command at the desktop"))
             (push explanation descriptions)))
          ("send"
           (unless (and (equal (agent-decision-get effect 'to) (plist-get context :source))
                        (stringp (nth 2 choice)) (not (string-blank-p (nth 2 choice)))
                        (plist-get context :delivery) (not delivery))
             (user-error "Check the exact destination and draft at the desktop"))
           (setq delivery (plist-get context :delivery)))
          ("session")
          (_ (user-error "Unknown decision effect")))
        (push (format "%s\n%s" (agent-decision-get (car choice) 'question)
                      (agent-decision-get (nth 1 choice) 'label))
              descriptions)))
    (let* ((agent-auto--delivery-scope delivery)
           (plan (and (agent-auto--for-session-p reply)
                      (agent-auto--session-plan (agent-auto--answer-message reply marker)))))
      (agent-mobile-task--prepare
       (if comment (concat "Submit comment\n" comment)
         (string-join (nreverse descriptions) "\n"))
       plan
       (lambda (approval)
         (let ((agent-auto--delivery-scope delivery))
           (agent-auto--still-open marker record subject)
           (unless (equal drafts
                          (agent-auto--at-task marker (lambda () (agent-decision-drafts record))))
             (user-error "Draft changed"))
           (agent-auto--carry-out marker reply approval)))
       (if plan "submitted" "recorded")))))

(defun agent-mobile-task--navigation (source)
  "Issue a single-use link for the same device's Agents app as SOURCE.
Only the session already attached to the current task is eligible."
  (agent-mobile-task-link
   source (plist-get (run-hook-with-args-until-success
                      'agent-recorded-session-functions)
                     :buffer)))

(defun agent-mobile-task-link (source buffer)
  "Issue a single-use link to the session BUFFER for the device of SOURCE.
SOURCE is the enrollment of the app that asks, and the link opens in the
Agents app paired on the same device.  Return nil when there is none."
  (when (and (member (alist-get 'service source) '("Protean" "Tasks"))
             (emacs-mobile-access-active-p source))
    (when-let* (((buffer-live-p buffer))
                (target (seq-find
                         (lambda (record)
                           (emacs-mobile-access--same record "Agents" (alist-get 'device source)))
                         (emacs-mobile-access--devices)))
                ((emacs-mobile-access-active-p target)))
      (emacs-mobile-access--issue
       agent-remote--references
       (list (alist-get 'id target) buffer (agent-remote--instance buffer)) 600))))

(defun agent-mobile-task-start (marker &optional settings)
  "Act on the task at MARKER as `agent-act-on-tasks' does, asking nothing.
That is for a paired device whose user swiped the task, which stands for
the approval its text can need.  SETTINGS are the `agent-start-settings'
of a new session.  No session is shown.  Return (STATE . BUFFER): STATE
is `started', `resumed' or `running', and BUFFER the task's session.
Signal a `user-error' that says why when there is no session to show."
  (let* ((recorded (agent-auto--at-task marker #'agent-auto--recorded-session-p))
         (context (unless recorded
                    (agent-auto--at-task marker #'agent-auto--context-now)))
         (directory (plist-get context :directory)))
    (unless (or recorded (and directory (file-directory-p directory)))
      (user-error "This task has no existing directory to start in"))
    (let* ((approval (unless recorded
                       (agent-auto--approval-hash
                        directory (or (plist-get context :payload) ""))))
           (outcome (let ((agent-inhibit-prompts t)
                          (agent-start-settings settings))
                      (car (agent-auto--start-unshown (list marker) (list approval)))))
           (buffer (agent-auto--at-task
                    marker
                    (lambda ()
                      (plist-get (run-hook-with-args-until-success
                                  'agent-recorded-session-functions)
                                 :buffer)))))
      (when (stringp outcome)
        (user-error "%s" outcome))
      (cons (if (and recorded (eq outcome 'started)) 'resumed outcome)
            buffer))))

;;;; The sessions a task app starts

(defcustom agent-mobile-task-preset-file
  (locate-user-emacs-file "agent-mobile-task-preset.eld")
  "File keeping the preset of the sessions a task app starts.
See `agent-mobile-task-preset' for its contents."
  :type 'file
  :group 'agent-remote)

(defvar agent-mobile-task--preset 'unread
  "The preset of the sessions a task app starts, or `unread'.")

(defun agent-mobile-task-preset ()
  "Return the preset of the sessions a task app starts, a plist or nil.
It has `:backend', a key of `agent-backends', and the `:model', `:effort'
and `:fast' of `agent-start-settings', each only if it was chosen.  It
applies to the sessions `agent-mobile-task-start-preset' starts and to no
other."
  (when (eq agent-mobile-task--preset 'unread)
    (setq agent-mobile-task--preset
          (when (file-readable-p agent-mobile-task-preset-file)
            (with-temp-buffer
              (insert-file-contents agent-mobile-task-preset-file)
              (read (current-buffer))))))
  agent-mobile-task--preset)

(defun agent-mobile-task-configure (backend model effort fast)
  "Set the preset to BACKEND on MODEL at EFFORT, with FAST mode `on' or `off'.
BACKEND is a key of `agent-backends'.  A nil one leaves that setting as
`agent-act-on-tasks' has it.  Signal a `user-error' when BACKEND has no
such MODEL or MODEL no such EFFORT."
  (unless (or (null backend) (agent-backend backend))
    (user-error "Unknown agent"))
  (unless (memq fast '(nil on off))
    (user-error "Unknown fast mode"))
  (let ((choices (agent-mobile-task-preset-choices backend model)))
    (unless (or (null model) (member model (plist-get choices :models)))
      (user-error "Unknown model"))
    (unless (or (null effort) (member effort (plist-get choices :efforts)))
      (user-error "This model has no effort level %s" effort)))
  (setq agent-mobile-task--preset
        (append (and backend (list :backend backend))
                (and model (list :model model)) (and effort (list :effort effort))
                (and fast (list :fast fast))))
  (with-temp-file agent-mobile-task-preset-file
    (let ((print-length nil) (print-level nil))
      (prin1 agent-mobile-task--preset (current-buffer)))))

(defun agent-mobile-task-preset-choices (&optional backend model)
  "Return the preset and what it can be set to, as a plist.
`:backend' is the backend its sessions start with, `:backends' every one
as (KEY . LABEL), and `:model', `:effort' and `:fast' what was chosen.
`:models' and `:efforts' are what that backend offers, the efforts being
those of the chosen model, and `:default-model' and `:default-effort'
what a session gets that is given neither.  With BACKEND, a key of
`agent-backends', describe instead what that one and its MODEL offer."
  (let* ((preset (agent-mobile-task-preset))
         (name (or backend (agent-mobile-task--backend)))
         (model (if backend model (plist-get preset :model)))
         (struct (or (agent-backend name) (user-error "Unknown agent")))
         (defaults (when-let* ((function (agent-backend-start-defaults struct)))
                     (ignore-errors (funcall function nil "~/" model))))
         (models (agent-backend-models struct))
         (efforts (agent-backend-efforts struct)))
    (list :backend name
          :backends (mapcar (lambda (entry)
                              (cons (car entry) (agent-backend-label (cdr entry))))
                            agent-backends)
          :models (and models (funcall models))
          :efforts (and efforts (funcall efforts (or model (plist-get defaults :model))))
          :default-model (plist-get defaults :model)
          :default-effort (plist-get defaults :effort)
          :model (plist-get preset :model)
          :effort (plist-get preset :effort)
          :fast (plist-get preset :fast))))

(defun agent-mobile-task--backend ()
  "Return the backend of the sessions a task app starts, a key of `agent-backends'."
  (or (agent-mobile-task--chosen-backend) agent-todo-backend (agent-auto--backend)))

(defun agent-mobile-task--chosen-backend ()
  "Return the backend the preset names, if it is still registered, or nil."
  (when-let* ((chosen (plist-get (agent-mobile-task-preset) :backend))
              ((agent-backend chosen)))
    chosen))

(defun agent-mobile-task-start-preset (marker)
  "Act on the task at MARKER as `agent-mobile-task-start' does, with the preset.
A new session starts with the backend and the settings of
`agent-mobile-task-preset'.  Return (STATE . BUFFER), as that function
does."
  ;; It is the option `agent-act-on-tasks' reads.
  (let ((agent-todo-backend (or (agent-mobile-task--chosen-backend)
                                agent-todo-backend)))
    (agent-mobile-task-start
     marker (cl-loop for (key value) on (agent-mobile-task-preset) by #'cddr
                     unless (eq key :backend) append (list key value)))))

(defvar agent-mobile-task--accounts nil
  "Accounts of the directories seen, as (BACKEND RULES TABLE).
They hold as long as BACKEND and RULES are what new sessions use.")

(defun agent-mobile-task-place (directory)
  "Return what a session started on a task in DIRECTORY depends on, or nil.
That is a list of DIRECTORY, the account or pool chosen for it and the
preset.  A caller that showed a task compares it with `equal' before it
starts a session, to tell whether the session would still be the one its
user saw.  Return nil when DIRECTORY is nil."
  (when directory
    ;; Listing tasks needs no backend; starting a session says when there is none.
    (let ((backend (ignore-errors (agent-mobile-task--backend))))
      (unless (and (nth 2 agent-mobile-task--accounts)
                   (eq backend (nth 0 agent-mobile-task--accounts))
                   (equal agent-account-directory-rules (nth 1 agent-mobile-task--accounts)))
        (setq agent-mobile-task--accounts
              (list backend (copy-tree agent-account-directory-rules)
                    (make-hash-table :test #'equal))))
      (list directory
            (with-memoization (gethash directory (nth 2 agent-mobile-task--accounts))
              (or (ignore-errors (agent-account-directory-selection
                                  backend (expand-file-name directory)))
                  'none))
            (agent-mobile-task-preset)))))

(defun agent-mobile-task-session (recorded)
  "Return the live buffer of the session a task records as RECORDED, or nil.
RECORDED is the value of the task's `agent-auto-session-property'."
  (and recorded (agent-auto--session-buffer recorded)))

(defun agent-mobile-task-state (recorded)
  "Return the state of the live session a task records as RECORDED, or nil.
It is the name of what `agent-session-display-state' returns, or
\"dialog\" when the session waits at a dialog."
  (when-let* ((buffer (agent-mobile-task-session recorded)))
    (if (agent-session-dialog-p buffer)
        "dialog"
      (symbol-name (agent-session-display-state buffer)))))

(defun agent-mobile-task-outcome (buffer process)
  "Return what stopped the session a start led to, or nil if nothing did.
BUFFER is the buffer the start returned and PROCESS the process it had
then.  The answer is a sentence for the user of the app: that the session
ended, or that it waits at a dialog, as one does that asks whether to
trust its directory.  A start returns before either can be known."
  (cond ((not (and (buffer-live-p buffer) (eq process (get-buffer-process buffer))
                   (or (null process) (process-live-p process))))
         "The session ended; start it again or look in Emacs")
        ((agent-session-dialog-p buffer)
         "The session waits at a dialog; answer it in Agents")))

(defun agent-mobile-task-stop (buffer)
  "Interrupt the turn of session BUFFER, leaving the session open."
  (agent-session-send-key buffer "esc"))

(defun agent-mobile-task-open (source buffer)
  "Return a single-use link to the session BUFFER for the device of SOURCE.
It is the link of `agent-mobile-task-link'.  Signal a `user-error' that
says why when there is none: the session is gone, it has no id yet, which
comes a moment after it starts, or the device has no Agents app paired."
  (unless (buffer-live-p buffer)
    (user-error "That session is no longer open"))
  (unless (ignore-errors (agent--session-identity buffer))
    (user-error "The session is still starting; try again in a moment"))
  (or (agent-mobile-task-link source buffer)
      (user-error "Pair the Agents app on this device first")))

(defun agent-mobile-task--delegate (request title marker)
  "Prepare a delegation REQUEST for TITLE at MARKER."
  (let* ((choice (alist-get 'backend request))
         (backend (and (stringp choice)
                       (seq-find (lambda (key) (equal (symbol-name key) choice))
                                 (mapcar #'car agent-backends))))
         (agent-auto-backend backend)
         (text (alist-get 'text request))
         (source (agent-auto--task-text)))
    (unless (and backend (stringp text) (not (string-blank-p text)))
      (user-error "Choose an available agent and review the brief"))
    (when-let* ((reason (agent-auto--delegate-problem title))) (user-error "%s" reason))
    (agent-mobile-task--prepare
     "Delegate this task to an unattended session"
     (list :title title :how "a new unattended session"
           :directory (agent-auto--task-directory) :backend backend :text text)
     (lambda (approval)
       (let* ((agent-auto-backend backend)
              (result (agent-auto--delegate-task marker approval (cons source text))))
         (unless (eq result 'started) (error "%s" result)))))))

;;;###autoload
(defun agent-mobile-task-plan (request context)
  "Describe the current task or prepare REQUEST with trusted CONTEXT.
An action returns its review, comparison data and a zero-argument
function.  The caller must authenticate the request before use."
  (let* ((action (alist-get 'action request))
         (marker (point-marker))
         (title (substring-no-properties (org-get-heading t t t t)))
         (text (alist-get 'text request)))
    (pcase action
      ('nil
       (let* ((decision (agent-decision-read))
              (open (and decision (equal (agent-decision-state decision) "open")))
              (record (and open (agent-mobile-task--open)))
              (delegate (not (agent-auto--delegate-problem title))))
         (list :questions (if record (agent-mobile-task--questions record) [])
               :comments (and record (agent-auto--comments-p record) t)
               :linked (and (agent-auto--recorded-session-p) t)
               :delegate delegate
               :brief (and delegate (agent-auto--task-text))
               :backends (when delegate (vconcat (mapcar (lambda (b) (symbol-name (car b)))
                                                        agent-backends)))
               :backend (when delegate (symbol-name (agent-auto--backend))))))
      ("navigate" (agent-mobile-task--navigation (plist-get context :enrollment)))
      ((or "answer" "comment") (agent-mobile-task--decision request context))
      ("drop"
       (let ((record (agent-mobile-task--open))
             (subject (agent-auto--decision-subject marker)))
         (agent-mobile-task--prepare
          "Drop the open questions without answering them" nil
          (lambda (_)
            (agent-auto--still-open marker record subject)
            (agent-auto--at-task-saving marker #'agent-decision-drop)) "recorded")))
      ("delegate" (agent-mobile-task--delegate request title marker))
      ("start"
       (when (agent-auto--recorded-session-p) (user-error "Session already linked"))
       (let ((context (agent-auto--context-now)))
         (agent-mobile-task--prepare
          "Start an interactive task session"
          (list :title title :how "a new session, given this text only"
                :backend (or (plist-get context :backend) (bound-and-true-p agent-todo-backend))
                :directory (plist-get context :directory) :text (plist-get context :payload))
          (lambda (approval)
            (unless (eq 'started (agent-auto--start-marked-task marker approval))
              (error "Task session did not start"))))))
      ("resume"
       (unless (and (stringp text) (not (string-blank-p text))) (user-error "Empty request"))
       (agent-mobile-task--prepare
        "Continue the linked session" (agent-auto--session-plan text t)
        (lambda (approval)
          (when-let* ((reason (agent-auto--carry-to-session marker text t approval)))
            (error "%s" reason)))))
      ("reply"
       (let* ((draft (plist-get context :draft))
              (where (plist-get context :delivery)))
         (unless (and (stringp draft) (not (string-blank-p draft)) where)
           (user-error "Review the destination in Emacs"))
         (let ((message (format
                         (concat "The user approved this one reply, exactly once. "
                                 "If delivery is uncertain, stop and ask. %s\n"
                                 "Body as a JSON string, with no other content:\n%s")
                         where (decode-coding-string (json-serialize draft) 'utf-8-unix))))
           (agent-mobile-task--prepare
            "Authorize the session to deliver this exact reply"
            (agent-auto--session-plan message)
            (lambda (approval)
              (when-let* ((reason (agent-auto--carry-to-session marker message nil approval)))
                (error "%s" reason)))))))
      ("report"
       (agent-mobile-task--prepare
        "Start a diagnostic session"
        (list :title title :how "a new session, given this text only"
              :backend (plist-get context :backend) :directory (plist-get context :directory)
              :text (plist-get context :report))
        (lambda (_) (funcall (plist-get context :start) (plist-get context :report)))))
      (_ (user-error "Unknown task operation")))))

(provide 'agent-mobile-task)
;;; agent-mobile-task.el ends here
