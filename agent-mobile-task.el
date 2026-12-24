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
