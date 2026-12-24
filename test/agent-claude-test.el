;;; agent-claude-test.el --- Tests for agent-claude -*- lexical-binding: t -*-

;; Tests for pure and near-pure helper functions in agent-claude.el.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'json)
(require 'agent-account)
(require 'agent-claude)
(require 'agent-capture)
(require 'wid-edit)

(ert-deftest agent-claude-table-clipped ()
  (let ((file (make-temp-file "agent-table"))
        (reply "| Product | Details | Result |\n|---|---|---|\n| [Example](https://example.org/long) | Some long text spanning multiple lines | Yes |")
        (box "  ┌─────────────────────────────────────…\n  │   Product    …\n  ├─────────────────…\n  │ Example (https://example.org/long)…\n  └─────────────────…"))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (json-serialize
                     (list :type "assistant"
                           :message (list :role "assistant"
                                          :content (vector (list :type "text" :text reply)))))
                    "\n"))
          (with-temp-buffer
            (insert (propertize "# Heading\n- bold\n  code\n" 'face 'bold)
                    box "\n❯ input")
            (let ((raw (buffer-string)))
              (cl-letf (((symbol-function 'agent-claude--session-transcript)
                         (lambda (_) file)))
                (agent-claude--table-refresh (current-buffer))
                (should (= 1 (length agent-claude--table-overlays)))
                (let* ((ov (car agent-claude--table-overlays))
                       (s (overlay-get ov 'display)))
                  (should (equal box (buffer-substring (overlay-start ov) (overlay-end ov))))
                  (should (string-match-p "Result" s))
                  (should (string-match-p "Yes" s))
                  (should (equal (get-text-property (string-match "Example" s) 'agent-url s)
                                 "https://example.org/long"))
                  (should (cl-every (lambda (line) (<= (string-width line) 41))
                                    (split-string s "\n"))))
                (should (equal-including-properties raw (buffer-string)))
                (erase-buffer)
                (insert "  ┌──────┐\n  │ Name │\n  └──────┘")
                (agent-claude--table-refresh (current-buffer))
                (should-not agent-claude--table-overlays))))
          (should-not (agent-claude--table-parse reply "Product" '("│ Wrong …")))
          (should-not (agent-claude--table-parse
                       (concat "~~~\n" reply "\n~~~") "Product" '("│ Example …"))))
      (delete-file file))))

(ert-deftest agent-claude-table-visible-tail ()
  (let* ((reply "| Name | Status |\n|---|---|\n| A | One |\n| B | Two |\n| C | Three |")
         (rows (agent-claude--table-parse reply nil '("│ B …" "│ C …"))))
    (should (equal rows '(("Name" "Status") ("B" "Two") ("C" "Three"))))
    (should-not (agent-claude--table-parse reply nil '("│ A …" "│ B …")))
    (should-not (agent-claude--table-render rows 10))))

;;;; Isolation

;; Session events schedule a `claude agents' query for the session's config
;; directory, which is the user's own unless a test mocks it.  The shared
;; helper cancels the timer of a query a test leaves scheduled; its state is
;; forgotten here, so a later test does not see a query as scheduled or
;; running.  A query a test starts without mocking it runs a command that
;; cannot start, never the real one.
(setq agent-claude-agents-command '("agent-claude-test-unmocked-query"))

(defun agent-claude-test--isolate-queries (run test)
  "Call RUN on TEST, then forget the status queries it left."
  (unwind-protect
      (funcall run test)
    (dolist (table (list agent-claude--agents-timers
                         agent-claude--agents-queries
                         agent-claude--agents-rerun
                         agent-claude--agents-awaited
                         agent-claude--agents-status))
      (clrhash table))))

(advice-add 'ert-run-test :around #'agent-claude-test--isolate-queries)

;;;; Handoff

(ert-deftest agent-claude-test-handoff-file-default-matches-skill ()
  "Use the path written by the Claude `/handoff' skill."
  (should (equal (alist-get 'claude-code agent-handoff-files)
                 "/tmp/claude-code-handoff.md")))

;;;; Prompt submission

(ert-deftest agent-claude-test-submit-command-targets-explicit-buffer ()
  "Submit commands to the explicit Claude buffer without prompting."
  (let (events)
    (with-temp-buffer
      (let ((buf (current-buffer))
            (claude-code-terminal-backend 'eat))
        (cl-letf (((symbol-function 'claude-code--buffer-p)
                   (lambda (candidate) (eq candidate buf)))
                  ((symbol-function 'claude-code--get-or-prompt-for-buffer)
                   (lambda () (error "Should not prompt for a buffer")))
                  ((symbol-function 'claude-code--term-send-string)
                   (lambda (_backend string)
                     (push (list (current-buffer) string) events)))
                  ((symbol-function 'display-buffer) #'ignore)
                  ((symbol-function 'sit-for) #'ignore))
          (should (eq (agent-claude-submit-command "/session-retro" buf)
                      buf))
          (should (equal (nreverse events)
                         (list (list buf "/session-retro")
                               (list buf (kbd "RET"))))))))))

(ert-deftest agent-claude-test-sending-never-displays-session ()
  "Insert, submit and send Return without showing a hidden session.
Sends also come from timers and other programs, where showing the
session would split the window the user is working in."
  (let ((buf (generate-new-buffer " *agent-claude-test-hidden*"))
        (claude-code-terminal-backend 'eat))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (cl-letf (((symbol-function 'claude-code--buffer-p)
                     (lambda (candidate) (eq candidate buf)))
                    ((symbol-function 'claude-code--term-send-string) #'ignore)
                    ((symbol-function 'sleep-for) #'ignore)
                    ((symbol-function 'run-at-time) #'ignore))
            (agent-claude-send-command "text" buf)
            (agent-claude-send-return buf)
            (agent-claude-submit-command "/exit" buf)
            (should (one-window-p))
            (should-not (get-buffer-window buf t))))
      (kill-buffer buf))))

;;;; Session event translation

(ert-deftest agent-claude-test-handle-stop-marks-awaiting-input ()
  "Mark Claude sessions awaiting input on CLI stop events."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (agent-alert-on-ready nil))
    (unwind-protect
        (progn
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name buf)))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-idle-prompt-emits-idle-prompt-event ()
  "Translate idle_prompt notifications into idle-prompt session events."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        emitted)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-session-event)
                   (lambda (buffer event) (setq emitted (list buffer event)))))
          (agent-claude--handle-notification
           (list :type 'notification
                 :buffer-name (buffer-name buf)
                 :json-data "{\"notification_type\":\"idle_prompt\"}"))
          (should (equal emitted (list buf 'idle-prompt))))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-permission-prompt-uses-backend-label ()
  "Title permission alerts with the registered backend label."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        notified)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude-notify)
                   (lambda (title message &optional blocking buffer)
                     (setq notified (list title message blocking buffer)))))
          (agent-claude--handle-notification
           (list :type 'notification
                 :buffer-name (buffer-name buf)
                 :json-data "{\"notification_type\":\"permission_prompt\"}"))
          (should (equal notified
                         (list "Claude Code needs approval"
                               "project: permission request pending"
                               'blocking buf))))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-new-prompt-id-marks-session-busy ()
  "Treat a fresh statusline prompt id as the start of a turn.
Claude Code reports no turn-start hook, so this is how turns the user
did not type become visible."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'awaiting-input)
      (setq-local agent--session-state-changed-at 100.0)
      (setq-local agent-claude--status-polled-at 200.0)
      (setq-local agent-claude--status-data '(:prompt_id "turn-one"))
      (agent-claude--detect-turn-start '(:prompt_id "turn-two") buf)
      (should (eq (buffer-local-value 'agent--session-state buf) 'busy)))))

(ert-deftest agent-claude-test-unchanged-prompt-id-leaves-state-alone ()
  "Do not disturb a waiting session while the same turn id persists."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'awaiting-input)
      (setq-local agent-claude--status-polled-at 200.0)
      (setq-local agent-claude--status-data '(:prompt_id "turn-one"))
      (agent-claude--detect-turn-start '(:prompt_id "turn-one") buf)
      (should (eq (buffer-local-value 'agent--session-state buf)
                  'awaiting-input)))))

(ert-deftest agent-claude-test-first-poll-does-not-mark-busy ()
  "Do not infer a turn start merely from beginning to observe a session."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'awaiting-input)
      (setq-local agent-claude--status-data nil)
      (agent-claude--detect-turn-start '(:prompt_id "turn-one") buf)
      (should (eq (buffer-local-value 'agent--session-state buf)
                  'awaiting-input)))))

(ert-deftest agent-claude-test-turn-shorter-than-poll-stays-waiting ()
  "Do not resurrect a turn that started and finished between two polls.
Its stop event has already landed, so marking the session busy would
strand it there until the next turn."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent-claude--status-polled-at 200.0)
      (setq-local agent--session-state 'awaiting-input)
      (setq-local agent--session-state-changed-at 100.0)
      (cl-letf (((symbol-function 'float-time) (lambda (&optional _) 205.0))
                ((symbol-function 'agent--scroll-to-bottom) #'ignore)
                ((symbol-function 'agent--refresh-display-names-deferred) #'ignore))
        (agent-session-event buf 'stop))
      (should (= agent--session-state-changed-at 100.0))
      (setq-local agent-claude--status-data '(:prompt_id "turn-one"))
      (agent-claude--detect-turn-start '(:prompt_id "turn-two") buf)
      (should (eq (buffer-local-value 'agent--session-state buf)
                  'awaiting-input)))))

(ert-deftest agent-claude-test-activity-event-marks-session-busy ()
  "Return a session to busy on evidence of work, with no user submission.
This is the case Claude Code reports no hook for: a turn the user did
not start, such as one resumed after a background task finishes."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local agent--session-state 'awaiting-input))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy)))
      (kill-buffer buf))))

;; Hook wrappers deliver events in the background, so a tool event can
;; land after the stop event of the turn it belongs to.
(ert-deftest agent-claude-test-activity-sent-before-stop-is-ignored ()
  "Ignore an activity event sent before the session last began waiting."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local agent--session-state 'awaiting-input)
            (setq-local agent--session-last-waiting-event-at 200.0))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("199.5")))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("200.5")))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy)))
      (kill-buffer buf))))

;; While Emacs is stalled, a turn's stop can be delivered after the next
;; turn has started.
(ert-deftest agent-claude-test-stop-sent-before-turn-began-is-ignored ()
  "Ignore a stop sent before the event that began the current turn."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (agent-alert-on-ready nil)
        (now (float-time)))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local agent--session-state 'awaiting-input)
            (setq-local agent--session-last-waiting-event-at (- now 100)))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args (list (number-to-string (- now 10)))))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name buf)
                 :args (list (number-to-string (- now 20)))))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name buf)
                 :args (list (number-to-string (- now 5)))))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-stop-before-emacs-submission-is-ignored ()
  "Ignore a stop sent before Emacs applied the prompt that began the turn."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (agent-alert-on-ready nil)
        (now (float-time)))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local agent--session-state 'busy)
            (setq-local agent--session-state-changed-at now))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name buf)
                 :args (list (number-to-string (- now 1)))))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name buf)
                 :args (list (number-to-string (+ now 1)))))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-stop-without-send-time-applies ()
  "Apply a stop that carries no send time, as the old Stop hook sent."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (agent-alert-on-ready nil))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local agent--session-state 'busy)
            (setq-local agent--session-state-changed-at (float-time)))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name buf)))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-subagent-activity-leaves-waiting-session ()
  "Ignore a background subagent's tool hooks while the session waits.
The main turn has ended, or the main thread waits at a dialog, so the
subagent's work says nothing about whether the session needs the user."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local agent--session-state 'awaiting-input))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("200.5" "sub-1")))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("200.5" "")))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-subagent-dialog-resumes-on-its-own-activity ()
  "End a wait at a subagent's dialog only on that subagent's tool hook."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude-notify) #'ignore))
          (with-current-buffer buf (setq-local agent--session-state 'busy))
          (agent-claude--handle-notification
           (list :type 'notification
                 :buffer-name (buffer-name buf)
                 :json-data (concat "{\"notification_type\":\"permission_prompt\","
                                    "\"agent_id\":\"sub-1\"}")))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input))
          (should (equal (buffer-local-value 'agent-claude--blocking-agent buf)
                         "sub-1"))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("9999999999" "sub-2")))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("9999999999" "sub-1")))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy))
          (should-not (buffer-local-value 'agent-claude--blocking-agent buf)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-main-dialog-ignores-subagent-activity ()
  "Keep a session blocked on a main-thread dialog while a subagent works."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude-notify) #'ignore))
          (with-current-buffer buf (setq-local agent--session-state 'busy))
          (agent-claude--handle-notification
           (list :type 'notification
                 :buffer-name (buffer-name buf)
                 :json-data "{\"notification_type\":\"permission_prompt\"}"))
          (should (eq (buffer-local-value 'agent-claude--blocking-agent buf)
                      'main))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name buf)
                 :args '("9999999999" "sub-1")))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-blocked-hook-event-marks-session-waiting ()
  "Mark sessions blocked when the CLI reports they cannot proceed alone."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (progn
          (with-current-buffer buf (setq-local agent--session-state 'busy))
          (agent-claude--handle-session-state
           (list :type 'blocked :buffer-name (buffer-name buf)))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-session-state-handler-ignores-other-events ()
  "Leave state alone for unrelated events and never consume the hook.
`claude-code-event-hook' runs with `run-hook-with-args-until-success',
so a non-nil return would stop later handlers from seeing the event."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (progn
          (with-current-buffer buf (setq-local agent--session-state 'busy))
          (should-not (agent-claude--handle-session-state
                       (list :type 'notification :buffer-name (buffer-name buf))))
          (should (eq (buffer-local-value 'agent--session-state buf) 'busy))
          (should-not (agent-claude--handle-session-state
                       (list :type 'activity :buffer-name "*claude:~/gone/*"))))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-permission-prompt-marks-session-blocked ()
  "Show sessions stopped at a permission dialog as waiting for the user.
Claude reaches these from inside a turn, so without this the session
reads as busy while it is in fact blocked on an answer."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude-notify) #'ignore))
          (with-current-buffer buf (setq-local agent--session-state 'busy))
          (agent-claude--handle-notification
           (list :type 'notification
                 :buffer-name (buffer-name buf)
                 :json-data "{\"notification_type\":\"permission_prompt\"}"))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-elicitation-dialog-marks-session-blocked ()
  "Show sessions stopped at an MCP input dialog as waiting for the user."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude-notify) #'ignore))
          (with-current-buffer buf (setq-local agent--session-state 'busy))
          (agent-claude--handle-notification
           (list :type 'notification
                 :buffer-name (buffer-name buf)
                 :json-data "{\"notification_type\":\"elicitation_dialog\"}"))
          (should (eq (buffer-local-value 'agent--session-state buf)
                      'awaiting-input)))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-blocked-event-does-not-alert-ready ()
  "Do not fire a ready alert for `blocked' events.
The backend has already alerted about the dialog, so a second
notification would double-report the same interruption."
  (with-temp-buffer
    (let ((buf (current-buffer))
          notified)
      (cl-letf (((symbol-function 'agent--session-notify-ready)
                 (lambda (&rest _) (setq notified t))))
        (agent-session-event buf 'blocked)
        (should (eq (buffer-local-value 'agent--session-state buf)
                    'awaiting-input))
        (should-not notified)))))

(ert-deftest agent-claude-test-note-submission-emits-submit-event ()
  "Return Claude sessions to busy when a prompt is sent."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'awaiting-input)
      (cl-letf (((symbol-function 'claude-code--buffer-p)
                 (lambda (candidate) (eq candidate buf))))
        (agent-claude--note-submission))
      (should (eq agent--session-state 'busy)))))

(ert-deftest agent-claude-test-note-submission-ignores-other-buffers ()
  "Do not emit submit events from non-Claude buffers."
  (with-temp-buffer
    (setq-local agent--session-state 'awaiting-input)
    (cl-letf (((symbol-function 'claude-code--buffer-p)
               (lambda (_candidate) nil)))
      (agent-claude--note-submission))
    (should (eq agent--session-state 'awaiting-input))))

;;;; Terminal idle detection

(defun agent-claude-test--with-fake-process (body)
  "Run BODY in a temp buffer that has a live dummy process."
  (with-temp-buffer
    (let ((proc (start-process "agent-claude-test-idle" (current-buffer)
                               "sleep" "30")))
      (unwind-protect
          (funcall body)
        (delete-process proc)))))

(ert-deftest agent-claude-test-terminal-waiting-detects-idle-prompt ()
  "An idle prompt with no interrupt hint is waiting even when state is stale."
  (agent-claude-test--with-fake-process
   (lambda ()
     (insert "\u2727 Baked for 59s\n\n\u276f \u00a0\n")
     (setq agent--session-state 'busy)
     (setq agent--session-state-changed-at (- (float-time) 60))
     (should (agent-claude--terminal-waiting-p (current-buffer))))))

(ert-deftest agent-claude-test-terminal-waiting-respects-running-turn ()
  "The interrupt hint means a turn is running, whatever the prompt shows."
  (agent-claude-test--with-fake-process
   (lambda ()
     (insert "\u2727 Baking\u2026 (esc to interrupt)\n\n\u276f \u00a0\n")
     (setq agent--session-state 'busy)
     (setq agent--session-state-changed-at (- (float-time) 60))
     (should-not (agent-claude--terminal-waiting-p (current-buffer))))))

(ert-deftest agent-claude-test-terminal-waiting-respects-spinner-line ()
  "The elapsed-time spinner line means a turn is running."
  (agent-claude-test--with-fake-process
   (lambda ()
     (insert "\u2722 Billowing\u2026 (4m 35s \u00b7 \u2193 6.7k tokens)\n\n\u276f \u00a0\n")
     (setq agent--session-state 'busy)
     (setq agent--session-state-changed-at (- (float-time) 60))
     (should-not (agent-claude--terminal-waiting-p (current-buffer))))))

(ert-deftest agent-claude-test-terminal-waiting-respects-background-task-wait ()
  "Waiting on a background task is a running turn, not user-blocked."
  (agent-claude-test--with-fake-process
   (lambda ()
     (insert "Waiting for task (esc to give additional instructions)\n\u276f \u00a0\n")
     (setq agent--session-state 'busy)
     (setq agent--session-state-changed-at (- (float-time) 60))
     (should-not (agent-claude--terminal-waiting-p (current-buffer))))))

(ert-deftest agent-claude-test-terminal-waiting-trusts-fresh-busy-state ()
  "A busy state younger than the grace period wins over the screen."
  (agent-claude-test--with-fake-process
   (lambda ()
     (insert "\u276f \u00a0\n")
     (setq agent--session-state 'busy)
     (setq agent--session-state-changed-at (float-time))
     (should-not (agent-claude--terminal-waiting-p (current-buffer))))))

(ert-deftest agent-claude-test-terminal-waiting-needs-process ()
  "A dead terminal never reports as waiting."
  (with-temp-buffer
    (insert "\u276f \u00a0\n")
    (should-not (agent-claude--terminal-waiting-p (current-buffer)))))

;;;; Background task detection

(defconst agent-claude-test--stop-payload
  "{\"session_id\":\"s\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false,\"background_tasks\":[{\"id\":\"boi38yr6f\",\"type\":\"shell\",\"status\":\"running\",\"description\":\"sleep 40\",\"command\":\"sleep 40\"},{\"id\":\"a460d36ea76c0bc45\",\"type\":\"subagent\",\"status\":\"completed\",\"description\":\"Run task\",\"agent_type\":\"general-purpose\"}],\"session_crons\":[]}"
  "A Stop hook payload as Claude Code 2.1.288 sends it, trimmed.")

(defmacro agent-claude-test--with-tasks-session (&rest body)
  "Run BODY in a session buffer whose status directory is a temporary one."
  (declare (indent 0) (debug t))
  `(let ((agent-claude-status-directory (make-temp-file "claude-status" t)))
     (unwind-protect
         (with-temp-buffer
           (setq agent-claude--status-uuid "test-uuid")
           ,@body)
       (delete-directory agent-claude-status-directory t))))

(defvar agent-claude-test--tasks-tick 0
  "Seconds added to successive tasks-file modification times.")

(defun agent-claude-test--write-tasks (payload)
  "Store hook PAYLOAD as the current session's tasks file."
  (let ((file (agent-claude--tasks-file (current-buffer))))
    (with-temp-file file (insert payload))
    ;; Give each write a distinct modification time.
    (set-file-times file (time-add (current-time)
                                   (cl-incf agent-claude-test--tasks-tick)))))

(ert-deftest agent-claude-test-running-tasks-keeps-running-tasks ()
  "Only tasks whose status is running count."
  (should (equal (agent-claude--running-tasks
                  (json-parse-string agent-claude-test--stop-payload
                                     :object-type 'plist :array-type 'list))
                 '(("boi38yr6f" . "shell")))))

(ert-deftest agent-claude-test-running-tasks-skips-stopping-subagent ()
  "A SubagentStop payload's own subagent is not background work.
Its subagent's shell is, as in a session whose subagent finished while
its shell kept running."
  (should (equal (agent-claude--running-tasks
                  '(:hook_event_name "SubagentStop" :agent_id "a1"
                    :background_tasks ((:id "a1" :type "subagent"
                                        :status "running")
                                       (:id "b1" :type "shell"
                                        :status "running"))))
                 '(("b1" . "shell")))))

(ert-deftest agent-claude-test-running-tasks-skips-artifact-watch ()
  "A Monitor Claude Code arms on publishing an artifact is not work.
A Monitor the agent started, which carries its command, still is."
  (should (equal (agent-claude--running-tasks
                  '(:hook_event_name "Stop"
                    :background_tasks
                    ((:id "s1" :type "monitor" :status "running"
                      :description "live updates for artifact https://claude.ai/artifact/X (auto-armed on publish)")
                     (:id "m1" :type "monitor" :status "running"
                      :description "Watch the deploy log"
                      :command "tail -f deploy.log"))))
                 '(("m1" . "monitor")))))

(ert-deftest agent-claude-test-running-tasks-requires-the-field ()
  "A payload without `background_tasks' is an error, not an empty list."
  (should-error (agent-claude--running-tasks '(:hook_event_name "Stop")))
  (should-not (agent-claude--running-tasks
               '(:hook_event_name "Stop" :background_tasks nil))))

(ert-deftest agent-claude-test-has-background-tasks-reads-tasks-file ()
  "The latest tasks file decides whether the session has background work."
  (agent-claude-test--with-tasks-session
    (should-not (agent-claude--has-background-tasks-p (current-buffer)))
    (agent-claude-test--write-tasks agent-claude-test--stop-payload)
    (should (agent-claude--has-background-tasks-p (current-buffer)))
    (agent-claude-test--write-tasks
     "{\"hook_event_name\":\"Stop\",\"background_tasks\":[]}")
    (should-not (agent-claude--has-background-tasks-p (current-buffer)))))

(ert-deftest agent-claude-test-tasks-file-without-field-warns ()
  "A tasks file lacking `background_tasks' warns instead of passing silently."
  (agent-claude-test--with-tasks-session
    (agent-claude-test--write-tasks "{\"hook_event_name\":\"Stop\"}")
    (let (warnings)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type message &rest _) (push message warnings))))
        (should-not (agent-claude--background-tasks (current-buffer))))
      (should (string-match-p "no background_tasks field" (car warnings))))))

(ert-deftest agent-claude-test-record-background-tasks-script ()
  "The hook script stores its payload where the session reads it."
  (agent-claude-test--with-tasks-session
    (let ((process-environment
           (append (list "AGENT_SESSION_UUID=test-uuid"
                         (concat "AGENT_CLAUDE_STATUS_DIR="
                                 agent-claude-status-directory))
                   process-environment)))
      (with-temp-buffer
        (insert agent-claude-test--stop-payload)
        (should (zerop (call-process-region
                        (point-min) (point-max)
                        (expand-file-name "hooks/record-background-tasks.sh"
                                          agent-claude--package-directory)
                        nil nil nil)))))
    (should (equal (agent-claude--background-tasks (current-buffer))
                   '("boi38yr6f")))
    (should (equal (directory-files agent-claude-status-directory nil "tasks")
                   (list (file-name-nondirectory
                          (agent-claude--tasks-file (current-buffer))))))))

(defun agent-claude-test--write-activity (time kind text)
  "Record activity TEXT of KIND at TIME for the current session."
  (let ((dir (agent-claude--activity-directory (current-buffer))))
    (make-directory dir t)
    (with-temp-file (expand-file-name (format "%.6f.%s" time kind) dir)
      (insert text))))

(ert-deftest agent-claude-test-derived-status-newest-wins-in-any-order ()
  "The newest activity wins however the writes landed, and older files go."
  (agent-claude-test--with-tasks-session
    (cl-letf (((symbol-function 'claude-code--buffer-p) (lambda (_) t)))
      (agent-claude-test--write-activity 20.0 "action" "Running the tests")
      (agent-claude-test--write-activity 10.0 "action" "Reading init.el")
      (should (equal (agent-claude--derived-status (current-buffer))
                     (cons 20.0 "Running the tests")))
      (should (equal (directory-files
                      (agent-claude--activity-directory (current-buffer))
                      nil "action")
                     (list "20.000000.action"))))))

(ert-deftest agent-claude-test-derived-status-prefers-current-todo ()
  "The to-do item in progress beats tool calls, but only within the busy spell."
  (agent-claude-test--with-tasks-session
    (cl-letf (((symbol-function 'claude-code--buffer-p) (lambda (_) t)))
      (setq-local agent--session-state-changed-at 5.0)
      (agent-claude-test--write-activity 10.0 "todo" "Writing tests")
      (agent-claude-test--write-activity 12.0 "action" "Running the tests")
      (should (equal (agent-claude--derived-status (current-buffer))
                     (cons 10.0 "Writing tests")))
      (setq-local agent--session-state-changed-at 11.0)
      (should (equal (agent-claude--derived-status (current-buffer))
                     (cons 12.0 "Running the tests")))
      (setq-local agent--session-state-changed-at 5.0)
      (agent-claude-test--write-activity 13.0 "todo" "")
      (should (equal (agent-claude--derived-status (current-buffer))
                     (cons 12.0 "Running the tests"))))))

(ert-deftest agent-claude-test-derived-status-ignores-other-buffers ()
  "Buffers that are not Claude sessions have no derived status."
  (agent-claude-test--with-tasks-session
    (cl-letf (((symbol-function 'claude-code--buffer-p) (lambda (_) nil)))
      (agent-claude-test--write-activity 1.0 "action" "Reading init.el")
      (should-not (agent-claude--derived-status (current-buffer))))))

(ert-deftest agent-claude-test-record-activity-script ()
  "The hook script records tool calls and to-dos, skipping subagents."
  (agent-claude-test--with-tasks-session
    (cl-letf (((symbol-function 'claude-code--buffer-p) (lambda (_) t)))
      (let ((dir (agent-claude--activity-directory (current-buffer))))
        (dolist (payload
                 '("{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"make\",\"description\":\"Run the test suite\"}}"
                   "{\"agent_id\":\"sub\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"/x/y.el\"}}"
                   "{\"tool_name\":\"ToolSearch\",\"tool_input\":{\"query\":\"todo\"}}"
                   "{\"tool_name\":\"TodoWrite\",\"tool_input\":{\"todos\":[{\"content\":\"Fix\",\"status\":\"in_progress\",\"activeForm\":\"Fixing the parser\"}]}}"))
          (should (zerop (agent-claude-test--run-hook
                          "hooks/record-activity.sh" payload))))
        (with-timeout (5 (ert-fail "record-activity.sh wrote nothing"))
          (while (or (not (file-directory-p dir))
                     (< (length (directory-files dir nil "\\`[0-9]")) 2))
            (sleep-for 0.05)))
        (let ((latest (agent-claude--latest-activity dir)))
          (should (equal (cdr (alist-get "action" latest nil nil #'equal))
                         "Run the test suite"))
          (should (equal (cdr (alist-get "todo" latest nil nil #'equal))
                         "Fixing the parser")))))))

(ert-deftest agent-claude-test-session-settings-include-activity-hook ()
  "Sessions agent starts get the activity hook on PreToolUse."
  (let* ((settings (agent-claude--session-settings nil))
         (entries (gethash "PreToolUse" (gethash "hooks" settings))))
    (should (seq-some (lambda (entry)
                        (seq-some (lambda (hook)
                                    (string-match-p "record-activity\\.sh"
                                                    (gethash "command" hook)))
                                  (gethash "hooks" entry)))
                      entries))))

(defun agent-claude-test--run-hook (script payload)
  "Run hook SCRIPT on PAYLOAD as the current session's CLI would.
Return the exit status."
  (let ((process-environment
         (append (list "AGENT_SESSION_UUID=test-uuid"
                       (concat "AGENT_CLAUDE_STATUS_DIR="
                               agent-claude-status-directory))
                 process-environment)))
    (with-temp-buffer
      (insert payload)
      (call-process-region (point-min) (point-max)
                           (expand-file-name script
                                             agent-claude--package-directory)
                           nil nil nil))))

(defconst agent-claude-test--teammate-stop-payload
  "{\"session_id\":\"s\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false,\"background_tasks\":[{\"id\":\"thrq022zj\",\"type\":\"teammate\",\"status\":\"running\",\"description\":\"Ping test teammate\"}],\"session_crons\":[]}"
  "A Stop hook payload listing a teammate, as Claude Code 2.1.296 sends it.
It is the same whether the teammate is working or idle.")

(defun agent-claude-test--teammate-event (event)
  "Return a hook payload for EVENT from teammate `apinger-1', trimmed."
  (format "{\"session_id\":\"s\",\"hook_event_name\":\"%s\",\"agent_id\":\"apinger-1\",\"agent_type\":\"pinger\"%s}"
          event
          (pcase event
            ("TeammateIdle" ",\"teammate_name\":\"pinger\"")
            ("SubagentStop" (concat ",\"background_tasks\":[{\"id\":\"thrq022zj\","
                                    "\"type\":\"teammate\",\"status\":\"running\"}]"))
            (_ ""))))

(ert-deftest agent-claude-test-teammate-counts-only-while-working ()
  "A teammate task counts while the teammate works, not once it is idle.
Replays the hook sequence a lead with one teammate produced: the
teammate starts, goes idle, takes a message, and goes idle again,
while every Stop lists it as running."
  (agent-claude-test--with-tasks-session
    (let ((has (lambda () (agent-claude--has-background-tasks-p
                           (current-buffer))))
          (hook (lambda (payload)
                  (should (zerop (agent-claude-test--run-hook
                                  "hooks/record-background-tasks.sh"
                                  payload))))))
      (funcall hook (agent-claude-test--teammate-event "SubagentStart"))
      (funcall hook agent-claude-test--teammate-stop-payload)
      (should (funcall has))
      (funcall hook (agent-claude-test--teammate-event "SubagentStop"))
      (funcall hook (agent-claude-test--teammate-event "TeammateIdle"))
      (funcall hook agent-claude-test--teammate-stop-payload)
      (should-not (funcall has))
      (funcall hook (agent-claude-test--teammate-event "SubagentStart"))
      (should (funcall has))
      (funcall hook (agent-claude-test--teammate-event "TeammateIdle"))
      (should-not (funcall has)))))

(ert-deftest agent-claude-test-idle-teammate-keeps-other-tasks ()
  "An idle teammate does not hide the session's other background tasks."
  (agent-claude-test--with-tasks-session
    (agent-claude-test--write-tasks
     (replace-regexp-in-string
      "\\]," (concat ",{\"id\":\"boi38yr6f\",\"type\":\"shell\","
                     "\"status\":\"running\"}],")
      agent-claude-test--teammate-stop-payload))
    (should (equal (agent-claude--background-tasks (current-buffer))
                   '("boi38yr6f")))))

(ert-deftest agent-claude-test-agent-hooks-write-no-tasks-file ()
  "SubagentStart and TeammateIdle carry no task list and leave the file alone."
  (agent-claude-test--with-tasks-session
    (dolist (event '("SubagentStart" "TeammateIdle"))
      (agent-claude-test--run-hook "hooks/record-background-tasks.sh"
                                   (agent-claude-test--teammate-event event)))
    (should-not (file-exists-p (agent-claude--tasks-file (current-buffer))))))

(ert-deftest agent-claude-test-record-session-id-writes-on-change ()
  "The status line's session id is written once per change."
  (agent-claude-test--with-tasks-session
    (let ((file (agent-claude--session-id-file (current-buffer))))
      (agent-claude--record-session-id (current-buffer) "s1")
      (should (equal (with-temp-buffer (insert-file-contents file)
                                       (buffer-string))
                     "s1"))
      (delete-file file)
      (agent-claude--record-session-id (current-buffer) "s1")
      (should-not (file-exists-p file))
      (agent-claude--record-session-id (current-buffer) "s2")
      (should (file-exists-p file)))))

(ert-deftest agent-claude-test-tasks-hook-drops-foreign-session ()
  "A payload from another session, such as a child `claude -p', is dropped."
  (agent-claude-test--with-tasks-session
    (agent-claude--record-session-id (current-buffer) "parent")
    (agent-claude-test--run-hook
     "hooks/record-background-tasks.sh"
     "{\"session_id\":\"child\",\"hook_event_name\":\"Stop\",\"background_tasks\":[]}")
    (should-not (file-exists-p (agent-claude--tasks-file (current-buffer))))
    (agent-claude-test--run-hook
     "hooks/record-background-tasks.sh"
     (replace-regexp-in-string "\"s\"" "\"parent\""
                               agent-claude-test--stop-payload))
    (should (equal (agent-claude--background-tasks (current-buffer))
                   '("boi38yr6f")))))

(ert-deftest agent-claude-test-session-owner-check ()
  "Only a payload naming a different recorded session is foreign."
  (agent-claude-test--with-tasks-session
    (let ((check (lambda (payload)
                   (let ((process-environment
                          (append (list "AGENT_SESSION_UUID=test-uuid"
                                        (concat "AGENT_CLAUDE_STATUS_DIR="
                                                agent-claude-status-directory))
                                  process-environment)))
                     (zerop (call-process
                             "bash" nil nil nil "-c"
                             ". \"$1\"; agent_hook_foreign_p \"$2\"" "check"
                             (expand-file-name "hooks/session-owner.sh"
                                               agent-claude--package-directory)
                             payload))))))
      (should-not (funcall check "{\"session_id\":\"child\"}"))
      (agent-claude--record-session-id (current-buffer) "parent")
      (should (funcall check "{\"session_id\":\"child\"}"))
      (should-not (funcall check "{\"session_id\":\"parent\"}"))
      (should-not (funcall check "{\"hook_event_name\":\"Stop\"}")))))

(ert-deftest agent-claude-test-stop-from-another-session-is-ignored ()
  "A Stop whose payload names another session leaves the session busy."
  (agent-claude-test--with-tasks-session
    (agent-claude--record-session-id (current-buffer) "parent")
    (let (events)
      (cl-letf (((symbol-function 'agent-session-event)
                 (lambda (_buffer event) (push event events))))
        (dolist (id '("child" "parent"))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name)
                 :json-data (format "{\"session_id\":\"%s\"}" id)))))
      (should (equal events '(stop))))))

(ert-deftest agent-claude-test-hook-from-another-process-is-ignored ()
  "An event reporting as another process's UUID leaves the session alone."
  (agent-claude-test--with-tasks-session
    (let (events)
      (cl-letf (((symbol-function 'agent-session-event)
                 (lambda (_buffer event) (push event events))))
        (dolist (uuid '("starter-uuid" "test-uuid" "" nil))
          (agent-claude--handle-stop
           (list :type 'stop :buffer-name (buffer-name)
                 :args (list nil "" uuid)))
          (agent-claude--handle-session-state
           (list :type 'activity :buffer-name (buffer-name)
                 :args (list nil "" uuid)))))
      (should (equal (seq-count (lambda (event) (eq event 'stop)) events) 3))
      (should (equal (seq-count (lambda (event) (eq event 'activity)) events)
                     3)))))

(defun agent-claude-test--owner (session-id)
  "Return the contents of SESSION-ID's owner file, or nil when it has none."
  (let ((file (agent-claude--owner-file session-id)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (buffer-string)))))

(ert-deftest agent-claude-test-record-session-id-keeps-one-owner-file ()
  "A session's owner file follows its id and goes with the session."
  (agent-claude-test--with-tasks-session
    (agent-claude--record-session-id (current-buffer) "s1")
    (should (equal (agent-claude-test--owner "s1")
                   (format "test-uuid\n%s\n" (buffer-name))))
    (setq agent--launch-name "*claude:launch*")
    (agent-claude--record-session-id (current-buffer) "s2")
    (should-not (agent-claude-test--owner "s1"))
    (should (equal (agent-claude-test--owner "s2")
                   "test-uuid\n*claude:launch*\n"))
    (agent-claude--cleanup-status-file)
    (should-not (agent-claude-test--owner "s2"))))

(ert-deftest agent-claude-test-owner-file-taken-by-another-session-is-kept ()
  "Cleaning up a session leaves an owner file another session has taken."
  (agent-claude-test--with-tasks-session
    (agent-claude--record-session-id (current-buffer) "s1")
    (with-temp-buffer
      (setq agent-claude--status-uuid "later-uuid")
      (agent-claude--record-session-id (current-buffer) "s1"))
    (agent-claude--cleanup-status-file)
    (should (string-prefix-p "later-uuid\n" (agent-claude-test--owner "s1")))))

(ert-deftest agent-claude-test-scripts-report-as-the-recorded-owner ()
  "A payload naming a recorded session is that session's, whatever the environment.
A session Claude Code runs in its background service has the environment
of the session that started the service, here the test session."
  (agent-claude-test--with-tasks-session
    (agent-claude--record-session-id (current-buffer) "starter")
    (let ((starter (current-buffer)))
      (with-temp-buffer
        (setq agent-claude--status-uuid "attached-uuid")
        (agent-claude--record-session-id (current-buffer) "background")
        (agent-claude-test--run-hook
         "hooks/record-background-tasks.sh"
         (replace-regexp-in-string "\"s\"" "\"background\""
                                   agent-claude-test--stop-payload))
        (agent-claude-test--run-hook "etc/claude-code-statusline.sh"
                                     "{\"session_id\":\"background\"}")
        (should (equal (agent-claude--background-tasks (current-buffer))
                       '("boi38yr6f")))
        (should (equal (plist-get (agent-claude--parse-status-file) :session_id)
                       "background"))
        (should-not (file-exists-p (agent-claude--tasks-file starter)))
        (should-not (file-exists-p (with-current-buffer starter
                                     (agent-claude--status-file))))))))

(ert-deftest agent-claude-test-status-line-of-unrecorded-session-uses-environment ()
  "A status line naming a session Emacs has not recorded is the environment's."
  (agent-claude-test--with-tasks-session
    (agent-claude-test--run-hook "etc/claude-code-statusline.sh"
                                 "{\"session_id\":\"new\"}")
    (should (equal (plist-get (agent-claude--parse-status-file) :session_id)
                   "new"))))

(ert-deftest agent-claude-test-has-background-tasks-ignores-footer-counts ()
  "Footer task counts are not evidence; the fleet count spans all sessions."
  (with-temp-buffer
    (insert "⏵⏵ auto mode on · 1 shell · ← 2 agents\n")
    (should-not (agent-claude--has-background-tasks-p (current-buffer)))))

(ert-deftest agent-claude-test-has-background-tasks-detects-remote-control ()
  "Detect Claude's active Remote Control task UI as background work."
  (with-temp-buffer
    (insert "Remote Control active\n")
    (insert "  \342\227\257 general-purpose  Implement Task 6.8\n")
    (insert "13s\n")
    (should (agent-claude--has-background-tasks-p (current-buffer)))))

;;;; Restart

(ert-deftest agent-claude-test-restart-prompts-when-active-account-differs ()
  "Prompt for the restart account when it differs from the session account."
  (let ((dir (make-temp-file "claude-restart" t))
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        captured-account captured-resume-id prompt-choices)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*claude:~/project/:default*" t)
          (setq-local agent--session
                      (agent-session-create :backend 'claude-code
                                            :account "work"))
          (let ((agent-claude-accounts
                 `(("work" . ,(expand-file-name "work" dir))
                   ("personal" . ,(expand-file-name "personal" dir))))
                (agent-account--current (make-hash-table :test #'eq)))
            (puthash 'claude-code "personal" agent-account--current)
            (cl-letf (((symbol-function 'agent--force-kill-buffer) #'ignore)
                      ((symbol-function 'agent-claude--current-session-id)
                       (lambda () "0c5e1c5e-claude-session"))
                      ((symbol-function 'completing-read)
                       (lambda (_prompt choices &rest _args)
                         (setq prompt-choices choices)
                         "work"))
                      ((symbol-function 'agent-start-session)
                       (cl-function
                        (lambda (session &key resume-id &allow-other-keys)
                          (setq captured-account
                                (agent-session-account session))
                          (setq captured-resume-id resume-id)
                          (current-buffer)))))
              (agent-restart))))
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory dir t))
    (should (equal prompt-choices '("personal" "work")))
    (should (equal captured-account "work"))
    (should (equal captured-resume-id "0c5e1c5e-claude-session"))))

(ert-deftest agent-claude-test-parse-status-file-tolerates-partial-write ()
  "A status file caught empty or mid-write parses as nil instead of signaling.
An error escaping the status poll leaves its timer marked triggered
when `debug-on-error' is set, and Emacs never runs it again."
  (let ((agent-claude-status-directory (make-temp-file "claude-status" t)))
    (unwind-protect
        (with-temp-buffer
          (setq agent-claude--status-uuid "partial-write")
          (dolist (contents '("" "{\"session_id\":"))
            (with-temp-file (agent-claude--status-file)
              (insert contents))
            (should-not (agent-claude--parse-status-file))))
      (delete-directory agent-claude-status-directory t))))

(ert-deftest agent-claude-test-status-file-name-avoids-sanitizer-collisions ()
  "Distinct buffer names get distinct status files in the UUID-less fallback."
  (let (file-a file-b)
    (with-temp-buffer
      (rename-buffer "*claude:~/foo/bar/:default*" t)
      (setq file-a (agent-claude--status-file)))
    (with-temp-buffer
      (rename-buffer "*claude:~/foo_bar/:default*" t)
      (setq file-b (agent-claude--status-file)))
    (should-not (equal file-a file-b))))

(ert-deftest agent-claude-test-status-file-keyed-by-uuid ()
  "Two buffers with the same name but different UUIDs get distinct files."
  (with-temp-buffer
    (setq-local agent-claude--status-uuid "uuid-a")
    (let ((a (agent-claude--status-file)))
      (setq-local agent-claude--status-uuid "uuid-b")
      (should-not (equal a (agent-claude--status-file))))))

(ert-deftest agent-claude-test-status-uuid-env-shape ()
  "The env hook returns one AGENT_SESSION_UUID entry."
  (let ((entries (agent-claude--status-uuid-env "buf" "/tmp/")))
    (should (= (length entries) 1))
    (should (string-prefix-p "AGENT_SESSION_UUID=" (car entries)))))

(defun agent-claude-test--env-uuid (entries)
  "Return the UUID in the AGENT_SESSION_UUID entry of ENTRIES."
  (string-remove-prefix "AGENT_SESSION_UUID=" (car entries)))

(ert-deftest agent-claude-test-status-uuid-survives-an-overlapping-start ()
  "A start that runs between another's two hooks takes nothing from it.
Each buffer keeps the UUID its own process was started with, whatever
starts while it is being set up."
  (let ((a (generate-new-buffer "*claude:~/a/:default*"))
        (b (generate-new-buffer "*claude:~/a/:second*")))
    (unwind-protect
        (let ((uuid-a (agent-claude-test--env-uuid
                       (agent-claude--status-uuid-env (buffer-name a) "~/a/")))
              (uuid-b (agent-claude-test--env-uuid
                       (agent-claude--status-uuid-env (buffer-name b) "~/a/"))))
          (with-current-buffer b (agent-claude--capture-status-uuid))
          (with-current-buffer a (agent-claude--capture-status-uuid))
          (should (equal (buffer-local-value 'agent-claude--status-uuid a) uuid-a))
          (should (equal (buffer-local-value 'agent-claude--status-uuid b) uuid-b)))
      (kill-buffer a)
      (kill-buffer b))))

(ert-deftest agent-claude-test-status-uuid-kept-without-a-new-one ()
  "A start hook with no UUID waiting for its buffer keeps the one it has."
  (let ((a (generate-new-buffer "*claude:~/a/:default*")))
    (unwind-protect
        (let ((uuid (agent-claude-test--env-uuid
                     (agent-claude--status-uuid-env (buffer-name a) "~/a/"))))
          (with-current-buffer a
            (agent-claude--capture-status-uuid)
            (agent-claude--capture-status-uuid)
            (should (equal agent-claude--status-uuid uuid))))
      (kill-buffer a))))

;;;; Session settings

(defmacro agent-claude-test--with-session-dir (&rest body)
  "Run BODY with session settings written to a temporary directory."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "agent-claude-session" t))
          (agent-claude-session-settings-directory dir))
     (unwind-protect (progn ,@body)
       (delete-directory dir t))))

(defun agent-claude-test--hook-commands (settings event)
  "Return the commands SETTINGS runs for hook EVENT."
  (mapcan (lambda (group)
            (mapcar (lambda (hook) (gethash "command" hook))
                    (agent-claude--json-list (gethash "hooks" group))))
          (agent-claude--json-list (gethash event (gethash "hooks" settings)))))

(defun agent-claude-test--start-switches (extra &optional program-switches)
  "Return what `claude-code--start' receives for EXTRA and PROGRAM-SWITCHES.
The value is (PROGRAM-SWITCHES-SEEN . EXTRA-SWITCHES-SEEN)."
  (let ((claude-code-program-switches program-switches)
        (agent-claude-use-session-settings t))
    (agent-claude--start-with-session-settings
     (lambda (_arg extra-switches &rest _)
       (cons claude-code-program-switches extra-switches))
     nil extra)))

(ert-deftest agent-claude-test-cleanup-settings-are-private ()
  "Only the resumed process gets medium effort and standard speed."
  (agent-claude-test--with-session-dir
    (let* ((user (expand-file-name "user.json" agent-claude-session-settings-directory))
           (original "{\"fastMode\":true,\"effortLevel\":\"high\",\"language\":\"es\"}")
           (claude-code-program-switches (list "--settings" user))
           (session (agent-session-create :backend 'claude-code :directory "/tmp/"))
           (claude-code-terminal-backend 'eat)
           switches stopped)
      (with-temp-file user (insert original))
      (cl-letf (((symbol-function 'agent-claude--background-attach-id)
                 (lambda (&rest _) (unless stopped "attached")))
                ((symbol-function 'agent-claude--stop-background)
                 (lambda (id _dir) (setq stopped id)))
                ((symbol-function 'agent-claude-cli-conversation-session) #'identity)
                ((symbol-function 'agent-claude--record-session-id) #'ignore)
                ((symbol-function 'agent--set-session) #'ignore)
                ((symbol-function 'agent-claude--start-with-overrides)
                 (lambda (_dir _instance extra)
                   (setq switches (cdr (agent-claude-test--start-switches
                                        extra claude-code-program-switches)))
                   (current-buffer))))
        (agent-claude--start-session
         session :resume-id "same" :model "opus" :effort "medium"
         :cleanup-settings (agent-claude--cleanup-settings-file))
        (should (equal stopped "attached"))
        (should (equal (cadr (member "--resume" switches)) "same"))
        (should (equal (cadr (member "--effort" switches)) "medium"))
        (let ((settings (agent-claude--read-settings-value
                         (cadr (member "--settings" switches)))))
          (should (eq (gethash "fastMode" settings) :false))
          (should (equal (gethash "language" settings) "es")))
        (agent-claude--start-session session :resume-id "same")
        (should-not (member "--effort" switches))
        (should (eq (gethash "fastMode" (agent-claude--read-settings-value
                                         (cadr (member "--settings" switches)))) t))
        (should (equal original (with-temp-buffer
                                  (insert-file-contents user) (buffer-string))))))))

(ert-deftest agent-claude-test-cleanup-resumes-before-skills ()
  "Wait for the same session and its new settings before submitting a skill."
  (with-temp-buffer
    (let ((new (current-buffer))
          (agent-before-exit-step-functions nil)
          (agent-before-exit-skill-names '("cleanup"))
          (agent-before-exit-skill-directories nil)
          (agent-claude-use-session-settings t)
          next sent)
      (cl-letf (((symbol-function 'agent--before-exit-start-watchdog) #'ignore)
                ((symbol-function 'agent--session-unstarted-p) #'ignore)
                ((symbol-function 'agent-session-display-state) (lambda (&rest _) 'idle))
                ((symbol-function 'get-buffer-process) #'always)
                ((symbol-function 'agent-claude--terminal-waiting-p) #'always)
                ((symbol-function 'agent-send-refusal) #'ignore)
                ((symbol-function 'agent-claude--has-background-tasks-p) #'ignore)
                ((symbol-function 'agent-claude--current-session-id) (lambda () "same"))
                ((symbol-function 'agent-claude--resumable-p) #'always)
                ((symbol-function 'agent-claude--background-attach-id) #'ignore)
                ((symbol-function 'agent-claude--cleanup-settings-file) (lambda () "private"))
                ((symbol-function 'agent--send-to-background) #'ignore)
                ((symbol-function 'agent--restart-session)
                 (lambda (_buffer _account _instance options)
                   (should (equal options '(:model "opus" :effort "medium"
                                            :cleanup-settings "private")))
                   new))
                ((symbol-function 'run-at-time)
                 (lambda (_seconds _repeat fn &rest args)
                   (setq next (lambda () (apply fn args)))))
                ((symbol-function 'agent-submit-when-unlocked)
                 (lambda (cmd buffer &rest _) (push (cons cmd buffer) sent))))
        (setq-local agent--backend 'claude-code)
        (with-temp-buffer
          (setq-local agent--session (agent-session-create :backend 'claude-code :id "same")
                      agent-claude--status-data '(:model (:id "opus") :fast_mode t
                                                  :effort (:level "high")))
          (should-not (agent-run-skill-before-exit 'claude-code (current-buffer)))
          (funcall next))
        (funcall next)
        (should-not sent)
        (setq-local agent-claude--status-data '(:session_id "same" :fast_mode :false
                                                :effort (:level "medium")))
        (funcall next)
        (should (equal sent (list (cons "/cleanup" new))))))))

(ert-deftest agent-claude-test-session-settings-carry-every-hook ()
  "The session settings hold the status line and every hook agent needs."
  (let ((settings (agent-claude--session-settings)))
    (should (agent-claude--agent-statusline-p (gethash "statusLine" settings)))
    (dolist (event '("Stop" "Notification" "UserPromptSubmit" "PreToolUse"
                     "PostToolUse" "PostToolUseFailure" "SubagentStart"
                     "StopFailure" "SubagentStop"))
      (should (agent-claude-test--hook-commands settings event)))
    (should (equal (agent-claude-test--hook-commands settings "Stop")
                   (list (agent-claude--state-hook-command "stop")
                         (agent-claude--background-hook-command))))))

;; A Stop hook that waits on Emacs holds the turn open for as long as the
;; server is stalled, up to Claude Code's ten-minute hook timeout.
(ert-deftest agent-claude-test-stop-hook-runs-in-background ()
  "The Stop hook goes through fire-and-forget.sh with a timeout."
  (let* ((settings (agent-claude--session-settings))
         (group (seq-find (lambda (group)
                            (seq-some (lambda (hook)
                                        (string-match-p
                                         "/notify-emacs-state\\.sh stop\\'"
                                         (gethash "command" hook)))
                                      (gethash "hooks" group)))
                          (gethash "Stop" (gethash "hooks" settings))))
         (hook (aref (gethash "hooks" group) 0)))
    (should (string-match-p "/fire-and-forget\\.sh " (gethash "command" hook)))
    (should (equal (gethash "timeout" hook) 5))))

(ert-deftest agent-claude-test-ensure-stop-hook-replaces-older-checkout ()
  "Replace a Stop hook pointing at a previously loaded checkout."
  (let ((settings (json-parse-string
                   (concat "{\"hooks\": {\"Stop\": [{\"hooks\": [{\"type\": \"command\", "
                           "\"command\": \"/old/agent/hooks/fire-and-forget.sh "
                           "/old/agent/hooks/notify-emacs-state.sh stop\"}]}]}}"))))
    (agent-claude--ensure-stop-hook settings)
    (should (equal (agent-claude-test--hook-commands settings "Stop")
                   (list (agent-claude--stop-hook-command))))))

(ert-deftest agent-claude-test-session-settings-ignore-package-override ()
  "Session settings name the loaded checkout even when an override is set."
  (let* ((agent-claude-settings-package-directory "/nonexistent/agent/")
         (json (json-serialize (agent-claude--session-settings))))
    (should-not (string-match-p "/nonexistent/" json))
    (should (string-match-p (regexp-quote agent-claude--package-directory) json))))

(ert-deftest agent-claude-test-session-settings-keep-a-foreign-status-line ()
  "A status line the user passes is kept; agent's hooks are still added."
  (let* ((base (json-parse-string
                "{\"statusLine\": {\"type\": \"command\", \"command\": \"mine\"}}"))
         (settings (agent-claude--session-settings base)))
    (should (equal (gethash "command" (gethash "statusLine" settings)) "mine"))
    (should (agent-claude-test--hook-commands settings "Stop"))
    (should-not (gethash "hooks" base))))

(ert-deftest agent-claude-test-start-adds-one-settings-switch ()
  "A session started without `--settings' gets exactly one, pointing at agent's file."
  (agent-claude-test--with-session-dir
    (pcase-let ((`(,program . ,extra)
                 (agent-claude-test--start-switches '("--resume"))))
      (should (equal program nil))
      (should (equal (seq-take extra 2) '("--resume" "--settings")))
      (should (= (seq-count (lambda (s) (equal s "--settings")) extra) 1))
      (should (file-exists-p (nth 2 extra)))
      (should (equal (nth 2 extra)
                     (cadr (cdr (agent-claude-test--start-switches nil))))))))

(ert-deftest agent-claude-test-start-merges-inline-user-settings ()
  "Inline JSON the caller passes is merged, not overridden."
  (agent-claude-test--with-session-dir
    (pcase-let* ((user "{\"hooks\": {\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"user-stop\"}]}]}}")
                 (`(,_ . ,extra)
                  (agent-claude-test--start-switches (list "--settings" user))))
      (should (= (seq-count (lambda (s) (equal s "--settings")) extra) 1))
      (let ((settings (agent-claude--read-json-object (cadr (member "--settings" extra)))))
        (should (member "user-stop" (agent-claude-test--hook-commands settings "Stop")))
        (should (agent-claude--agent-statusline-p (gethash "statusLine" settings)))))))

(ert-deftest agent-claude-test-start-merges-program-switch-settings-file ()
  "A settings file in `claude-code-program-switches' moves into agent's file."
  (agent-claude-test--with-session-dir
    (let ((user-file (expand-file-name "user.json" agent-claude-session-settings-directory)))
      (with-temp-file user-file
        (insert "{\"env\": {\"FOO\": \"1\"}}"))
      (pcase-let ((`(,program . ,extra)
                   (agent-claude-test--start-switches
                    nil (list "--chrome" (concat "--settings=" user-file)))))
        (should (equal program '("--chrome")))
        (let ((settings (agent-claude--read-json-object (cadr (member "--settings" extra)))))
          (should (equal (gethash "FOO" (gethash "env" settings)) "1")))))))

(ert-deftest agent-claude-test-start-without-session-settings ()
  "With the option off, the switches pass through unchanged."
  (let ((agent-claude-use-session-settings nil)
        (claude-code-program-switches '("--settings" "x")))
    (should (equal (agent-claude--start-with-session-settings
                    (lambda (_arg extra &rest _) (cons claude-code-program-switches extra))
                    nil '("--resume"))
                   '(("--settings" "x") "--resume")))))

(ert-deftest agent-claude-test-session-settings-files-coexist ()
  "Different settings produce different files, and neither is overwritten."
  (agent-claude-test--with-session-dir
    (let ((plain (agent-claude--session-settings-file))
          (merged (agent-claude--session-settings-file
                   (json-parse-string "{\"env\": {\"A\": \"1\"}}"))))
      (should-not (equal plain merged))
      (should (file-exists-p plain))
      (should (file-exists-p merged))
      (should (= (file-modes plain) #o600))
      (should (equal (agent-claude--session-settings-file) plain)))))

;; `write-region' encodes a string with the current buffer's coding system.
(ert-deftest agent-claude-test-session-settings-file-keeps-text-outside-ascii ()
  "Settings outside ASCII are written as UTF-8 whatever the buffer's coding."
  (agent-claude-test--with-session-dir
    (let ((file (with-temp-buffer
                  (setq buffer-file-coding-system 'iso-latin-1)
                  (agent-claude--session-settings-file
                   (json-parse-string "{\"env\": {\"A\": \"‘x’ café\"}}")))))
      (should (equal (gethash "A" (gethash "env" (with-temp-buffer
                                                   (let ((coding-system-for-read 'utf-8))
                                                     (insert-file-contents file))
                                                   (json-parse-buffer))))
                     "‘x’ café")))))

(ert-deftest agent-claude-test-mode-installs-and-removes-start-advice ()
  "The start advice exists only while the mode is on."
  (let ((was agent-claude-mode))
    (unwind-protect
        (progn
          (agent-claude-mode 1)
          (should (advice-member-p #'agent-claude--start-with-session-settings
                                   'claude-code--start))
          (agent-claude-mode -1)
          (should-not (advice-member-p #'agent-claude--start-with-session-settings
                                       'claude-code--start)))
      (agent-claude-mode (if was 1 -1)))))

;;;; Global settings cleanup

(defconst agent-claude-test--global-settings
  (concat
   "{\"statusLine\": {\"type\": \"command\", \"command\": \"AGENT_CLAUDE_STATUS_DIR=/t /old/elpaca/sources/agent/etc/claude-code-statusline.sh\"},"
   " \"hooks\": {"
   "\"Stop\": ["
   "{\"matcher\": \"\", \"hooks\": [{\"type\": \"command\", \"command\": \"/old/elpaca/sources/claude-code/bin/claude-code-hook-wrapper stop\"}]},"
   "{\"hooks\": [{\"type\": \"command\", \"command\": \"/x/bin/claude-code-hook-wrapper stop\"}, {\"type\": \"command\", \"command\": \"mine\"}]},"
   "{\"hooks\": [{\"type\": \"command\", \"command\": \"/old/My\\\\ Drive/agent/hooks/record-background-tasks.sh\"}, {\"type\": \"command\", \"command\": \"keep-me\"}]}],"
   "\"Notification\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"/old/agent/hooks/fire-and-forget.sh /old/agent/hooks/notify-emacs-notification.sh\"}]},"
   "{\"hooks\": [{\"type\": \"command\", \"command\": \"/dotfiles/claude/hooks/fire-and-forget.sh /dotfiles/claude/hooks/notify-emacs-notification.sh\"}]}]}}")
  "Global settings mixing agent entries from an old checkout with the user's.")

(ert-deftest agent-claude-test-remove-global-config-keeps-foreign-entries ()
  "Remove agent's entries from any checkout path, keeping everything else."
  (let ((file (make-temp-file "agent-claude-global" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file file (insert agent-claude-test--global-settings))
          (should (= (length (agent-claude-global-config-entries file)) 4))
          (should (= (agent-claude-remove-global-config file) 4))
          (let ((settings (agent-claude--read-json-object file)))
            (should-not (gethash "statusLine" settings))
            (should (equal (agent-claude-test--hook-commands settings "Stop")
                           '("/x/bin/claude-code-hook-wrapper stop" "mine" "keep-me")))
            (should (equal (agent-claude-test--hook-commands settings "Notification")
                           '("/dotfiles/claude/hooks/fire-and-forget.sh /dotfiles/claude/hooks/notify-emacs-notification.sh"))))
          (should-not (agent-claude-global-config-entries file)))
      (delete-file file))))

(ert-deftest agent-claude-test-remove-global-config-keeps-a-foreign-status-line ()
  "A status line agent did not write survives."
  (let ((file (make-temp-file "agent-claude-global" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"statusLine\": {\"type\": \"command\", \"command\": \"mine\"}}"))
          (should (= (agent-claude-remove-global-config file) 0))
          (should (gethash "statusLine" (agent-claude--read-json-object file))))
      (delete-file file))))

;;;; Server environment

(ert-deftest agent-claude-test-server-env-names-the-running-socket ()
  "The env hook points emacsclient at this Emacs's server socket."
  (require 'server)
  (let ((server-process t)
        (server-use-tcp nil)
        (server-name "agent-test")
        (server-socket-dir "/tmp/emacs501/"))
    (should (equal (agent-claude--server-env "buf" "/tmp/")
                   '("EMACS_SOCKET_NAME=/tmp/emacs501/agent-test")))))

(ert-deftest agent-claude-test-server-env-names-the-tcp-server-file ()
  "A TCP server is named through its server file."
  (require 'server)
  (let ((server-process t)
        (server-use-tcp t)
        (server-name "agent-test")
        (server-auth-dir "/tmp/auth/"))
    (should (equal (agent-claude--server-env "buf" "/tmp/")
                   '("EMACS_SERVER_FILE=/tmp/auth/agent-test")))))

(ert-deftest agent-claude-test-server-env-without-server ()
  "Add nothing when this Emacs runs no server."
  (require 'server)
  (let ((server-process nil))
    (should-not (agent-claude--server-env "buf" "/tmp/"))))

;;;; Theme sync

(defun agent-claude-test--json-theme (file)
  "Return the `theme' value from JSON FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (gethash "theme" (json-parse-buffer))))

(ert-deftest agent-claude-test-sync-theme-writes-config-files ()
  "Persist theme changes to Claude Code JSON config files."
  (let* ((dir (make-temp-file "claude-theme" t))
         (settings (expand-file-name ".claude/settings.json" dir))
         (legacy (expand-file-name ".claude.json" dir))
         (account (expand-file-name "account/.claude.json" dir)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory settings) t)
          (make-directory (file-name-directory account) t)
          (with-temp-file settings
            (insert "{\"theme\":\"light\",\"other\":1}"))
          (with-temp-file legacy
            (insert "{\"theme\":\"light\",\"other\":1}"))
          (with-temp-file account
            (insert "{\"theme\":\"light\"}"))
          (cl-letf (((symbol-function 'agent-claude--theme-config-files)
                     (lambda () (list settings legacy account))))
            (should (= (agent-claude--sync-theme "dark") 3))
            (should (equal (agent-claude-test--json-theme settings)
                           "dark"))
            (should (equal (agent-claude-test--json-theme legacy)
                           "dark"))
            (should (equal (agent-claude-test--json-theme account)
                           "dark"))))
      (delete-directory dir t))))

(ert-deftest agent-claude-test-theme-config-files-prefers-settings ()
  "Sync modern settings files before legacy `.claude.json' files."
  (let* ((dir (make-temp-file "claude-theme" t))
         (settings (expand-file-name "settings.json" dir))
         (missing-settings (expand-file-name "missing/settings.json" dir))
         (legacy (expand-file-name ".claude.json" dir))
         (missing-legacy (expand-file-name "missing/.claude.json" dir)))
    (unwind-protect
        (progn
          (with-temp-file settings (insert "{}"))
          (with-temp-file legacy (insert "{}"))
          (cl-letf (((symbol-function 'agent-claude--all-claude-settings-paths)
                     (lambda () (list settings missing-settings)))
                    ((symbol-function 'agent-claude--all-claude-json-paths)
                     (lambda () (list legacy missing-legacy))))
            (should (equal (agent-claude--theme-config-files)
                           (list settings legacy)))))
      (delete-directory dir t))))

(ert-deftest agent-claude-test-sync-theme-skips-unchanged-config ()
  "Avoid rewriting Claude Code JSON files when the theme already matches."
  (let* ((dir (make-temp-file "claude-theme" t))
         (canonical (expand-file-name ".claude.json" dir)))
    (unwind-protect
        (progn
          (with-temp-file canonical
            (insert "{\"theme\":\"dark\"}"))
          (cl-letf (((symbol-function 'agent-claude--theme-config-files)
                     (lambda () (list canonical))))
            (should (= (agent-claude--sync-theme "dark") 0))))
      (delete-directory dir t))))

(ert-deftest agent-claude-test-sync-theme-errors-on-invalid-json ()
  "Do not overwrite an existing invalid Claude Code JSON file."
  (let* ((dir (make-temp-file "claude-theme" t))
         (canonical (expand-file-name ".claude.json" dir)))
    (unwind-protect
        (progn
          (with-temp-file canonical
            (insert "{"))
          (cl-letf (((symbol-function 'agent-claude--theme-config-files)
                     (lambda () (list canonical))))
            (should-error (agent-claude--sync-theme "dark")))
          (should (equal (with-temp-buffer
                           (insert-file-contents canonical)
                           (buffer-string))
                         "{")))
      (delete-directory dir t))))

;;;; Status accessors

(ert-deftest agent-claude-test-status-model-present ()
  "Return display_name when model data is present."
  (let ((agent-claude--status-data
         '(:model (:display_name "Claude Opus 4"))))
    (should (equal (agent-claude-status-model) "Claude Opus 4"))))

(ert-deftest agent-claude-test-status-model-nil ()
  "Return nil when status data has no model."
  (let ((agent-claude--status-data nil))
    (should-not (agent-claude-status-model))))

(ert-deftest agent-claude-test-status-effort-present ()
  "Return level when effort data is present."
  (let ((agent-claude--status-data '(:effort (:level "high"))))
    (should (equal (agent-claude-status-effort) "high"))))

(ert-deftest agent-claude-test-status-effort-nil ()
  "Return nil when status data has no effort."
  (let ((agent-claude--status-data nil))
    (should-not (agent-claude-status-effort))))

;;;;; Effort stepping

(defmacro agent-claude-test--with-effort-session (level screen &rest body)
  "Run BODY in a session reporting effort LEVEL whose screen is SCREEN.
Bind `sent' to the list of submitted commands, newest first.  Timers
do not run; `submit' stands for the delayed submission."
  (declare (indent 2))
  `(with-temp-buffer
     (setq-local agent-claude--status-data (list :effort (list :level ,level)))
     (insert ,screen)
     (let ((sent nil))
       (cl-letf (((symbol-function 'agent-claude-submit-command)
                  (lambda (cmd _buffer) (push cmd sent)))
                 ((symbol-function 'run-at-time) #'ignore))
         (cl-flet ((submit () (agent-claude--submit-pending-effort
                               (current-buffer) 10)))
           ,@body)))))

(defconst agent-claude-test--empty-prompt-screen
  "✻ Done\n────────────────────────\n❯\u00a0\n────────────────────────\n  ? for shortcuts"
  "A Claude screen whose input box is empty.")

(ert-deftest agent-claude-test-step-effort-quick-steps-submit-once ()
  "Two quick steps up from medium submit xhigh alone."
  (agent-claude-test--with-effort-session "medium"
      agent-claude-test--empty-prompt-screen
    (agent-claude--step-effort (current-buffer) 1)
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (should (equal sent '("/effort xhigh")))))

(ert-deftest agent-claude-test-step-effort-stacks-before-status-catches-up ()
  "A step after a submission starts from the level requested."
  (agent-claude-test--with-effort-session "medium"
      agent-claude-test--empty-prompt-screen
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (should (equal sent '("/effort xhigh" "/effort high")))))

(ert-deftest agent-claude-test-step-effort-follows-status-once-it-changes ()
  "A level the status line reports after a step wins over the request."
  (agent-claude-test--with-effort-session "medium"
      agent-claude-test--empty-prompt-screen
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (setq-local agent-claude--status-data '(:effort (:level "low")))
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (should (equal (car sent) "/effort medium"))))

(ert-deftest agent-claude-test-step-effort-stops-at-ends ()
  "Stepping past the highest level submits nothing."
  (agent-claude-test--with-effort-session "max"
      agent-claude-test--empty-prompt-screen
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (should-not sent)))

(ert-deftest agent-claude-test-step-effort-refuses-typed-input ()
  "Text in the input box blocks the submission instead of being merged."
  (agent-claude-test--with-effort-session "medium"
      "✻ Done\n────────────────────────\n❯\u00a0half a prompt\n────────────────────────\n  ? for shortcuts"
    (agent-claude--step-effort (current-buffer) 1)
    (submit)
    (should-not sent)
    (should-not agent-claude--pending-effort)))

(ert-deftest agent-claude-test-change-setting-submits-the-command ()
  "Each setting is changed by the CLI's own command."
  (agent-claude-test--with-effort-session "medium" ""
    (cl-letf (((symbol-function 'agent-send-refusal) #'ignore))
      (agent-backend-change-setting 'claude-code (current-buffer) 'model "opus")
      (agent-backend-change-setting 'claude-code (current-buffer) 'effort "max")
      (should (equal (agent-claude--current-effort) "max"))
      (agent-backend-change-setting 'claude-code (current-buffer) 'fast t)
      (agent-backend-change-setting 'claude-code (current-buffer) 'fast nil)
      (should (equal (reverse sent)
                     '("/model opus" "/effort max" "/fast on" "/fast off"))))))

(ert-deftest agent-claude-test-change-setting-refuses-a-dialog ()
  "Nothing is typed into a session that would take it as keystrokes."
  (agent-claude-test--with-effort-session "medium" ""
    (cl-letf (((symbol-function 'agent-send-refusal)
               (lambda (_) "a dialog is open")))
      (should-error (agent-backend-change-setting 'claude-code (current-buffer) 'effort "max")
                    :type 'user-error)
      (should-not sent)
      (should (equal (agent-claude--current-effort) "medium")))))

(ert-deftest agent-claude-test-offered-model-matches-the-reported-one ()
  "The model the status line names is found among those offered."
  (with-temp-buffer
    (pcase-dolist (`(,id ,offered)
                   '(("claude-opus-5-5" "opus") ("claude-fable-5-2[1m]" "fable")
                     ("claude-other-1" nil) (nil nil)))
      (setq-local agent-claude--status-data (list :model (list :id id)))
      (should (equal (agent-claude--offered-model (current-buffer)) offered)))))

(ert-deftest agent-claude-test-status-cost-present ()
  "Return total_cost_usd when cost data is present."
  (let ((agent-claude--status-data
         '(:cost (:total_cost_usd 0.42))))
    (should (= (agent-claude-status-cost) 0.42))))

(ert-deftest agent-claude-test-status-cost-nil ()
  "Return nil when status data has no cost."
  (let ((agent-claude--status-data nil))
    (should-not (agent-claude-status-cost))))

(ert-deftest agent-claude-test-status-context-percent ()
  "Return used_percentage from context_window data."
  (let ((agent-claude--status-data
         '(:context_window (:used_percentage 73.5))))
    (should (= (agent-claude-status-context-percent) 73.5))))

(ert-deftest agent-claude-test-status-context-percent-nil ()
  "Return nil when no context_window data."
  (let ((agent-claude--status-data nil))
    (should-not (agent-claude-status-context-percent))))

(ert-deftest agent-claude-test-status-token-count ()
  "Return total_input_tokens from context_window data."
  (let ((agent-claude--status-data
         '(:context_window (:total_input_tokens 50000))))
    (should (= (agent-claude-status-token-count) 50000))))

(ert-deftest agent-claude-test-status-token-count-nil ()
  "Return nil when no context_window data."
  (let ((agent-claude--status-data nil))
    (should-not (agent-claude-status-token-count))))

(ert-deftest agent-claude-test-status-lines-added ()
  "Return total_lines_added from cost data."
  (let ((agent-claude--status-data
         '(:cost (:total_lines_added 120))))
    (should (= (agent-claude-status-lines-added) 120))))

(ert-deftest agent-claude-test-status-lines-removed ()
  "Return total_lines_removed from cost data."
  (let ((agent-claude--status-data
         '(:cost (:total_lines_removed 30))))
    (should (= (agent-claude-status-lines-removed) 30))))

(ert-deftest agent-claude-test-status-duration-ms ()
  "Return total_duration_ms from cost data."
  (let ((agent-claude--status-data
         '(:cost (:total_duration_ms 12500))))
    (should (= (agent-claude-status-duration-ms) 12500))))

(ert-deftest agent-claude-test-status-cache-read-tokens ()
  "Return cache_read_input_tokens from current_usage."
  (let ((agent-claude--status-data
         '(:context_window (:current_usage (:cache_read_input_tokens 8000)))))
    (should (= (agent-claude-status-cache-read-tokens) 8000))))

(ert-deftest agent-claude-test-status-cache-read-tokens-nil ()
  "Return nil when current_usage is missing."
  (let ((agent-claude--status-data
         '(:context_window (:used_percentage 50))))
    (should-not (agent-claude-status-cache-read-tokens))))

(ert-deftest agent-claude-test-status-cache-total-tokens-all-fields ()
  "Sum input_tokens, cache_creation_input_tokens, and cache_read_input_tokens."
  (let ((agent-claude--status-data
         '(:context_window
           (:current_usage (:input_tokens 100
                            :cache_creation_input_tokens 200
                            :cache_read_input_tokens 300)))))
    (should (= (agent-claude-status-cache-total-tokens) 600))))

(ert-deftest agent-claude-test-status-cache-total-tokens-partial ()
  "Missing sub-fields default to zero in the sum."
  (let ((agent-claude--status-data
         '(:context_window
           (:current_usage (:cache_read_input_tokens 500)))))
    (should (= (agent-claude-status-cache-total-tokens) 500))))

(ert-deftest agent-claude-test-status-cache-total-tokens-nil ()
  "Return nil when current_usage is absent."
  (let ((agent-claude--status-data
         '(:context_window (:used_percentage 50))))
    (should-not (agent-claude-status-cache-total-tokens))))

;;;; Usage polling

(ert-deftest agent-claude-test-fetch-usage-requests-endpoint-with-token ()
  "Request the usage endpoint with the account's OAuth token."
  (let (request)
    (cl-letf (((symbol-function 'agent-claude-cli-oauth-token)
               (lambda (_config-dir) "token"))
              ((symbol-function 'agent-usage-http-get)
               (lambda (&rest args) (setq request args) :started)))
      (should (eq (agent-claude--usage-fetch "personal" #'ignore) :started))
      (should (equal (nth 0 request) agent-claude-cli-usage-endpoint))
      (should (equal (cdr (assoc "Authorization" (nth 1 request)))
                     "Bearer token"))
      (should (eq (nth 2 request) #'agent-claude--handle-usage-response)))))

(ert-deftest agent-claude-test-fetch-usage-reports-start-failure ()
  "Report a request that cannot start as a network failure, once."
  (let ((calls 0)
        (debug-on-error t)
        reported)
    (cl-letf (((symbol-function 'agent-claude-cli-oauth-token)
               (lambda (_config-dir) "token"))
              ((symbol-function 'agent-usage-http-get)
               (lambda (&rest _args)
                 (cl-incf calls)
                 (error "Searching for program: No such file or directory, curl"))))
      (agent-claude--usage-fetch
       "personal" (lambda (usage) (push usage reported)))
      (should (= calls 1))
      (should (plist-get (car reported) :network)))))

(ert-deftest agent-claude-test-fetch-usage-reports-missing-token ()
  "Report failure without a request when the account has no OAuth token."
  (let (reported called)
    (cl-letf (((symbol-function 'agent-claude-cli-oauth-token) #'ignore)
              ((symbol-function 'agent-usage-http-get)
               (lambda (&rest _args) (setq called t))))
      (agent-claude--usage-fetch
       "personal" (lambda (usage) (setq reported (list usage))))
      (should-not called)
      (should (stringp (plist-get (car reported) :error))))))

(ert-deftest agent-claude-test-normalize-usage ()
  "Normalize the usage endpoint's windows into the shared plist shape."
  (let ((usage (agent-claude--normalize-usage
                '(:five_hour (:utilization 42 :resets_at "2026-08-22T18:00:00Z")
                  :seven_day (:utilization 100 :resets_at "2026-08-25T00:00:00Z")))))
    (should (= (plist-get usage :session-pct) 42.0))
    (should (= (plist-get usage :weekly-pct) 100.0))
    (should (plist-get usage :limited))
    (should (equal (agent-usage-iso-time (plist-get usage :session-reset))
                   "2026-08-22T18:00:00Z"))))

(ert-deftest agent-claude-test-status-usage-reads-shared-store ()
  "Read session usage from the shared store keyed by the buffer's account."
  (let ((agent-usage--data (make-hash-table :test #'equal))
        (agent-usage-cache-file (make-temp-file "agent-usage")))
    (unwind-protect
        (with-temp-buffer
          (agent--set-session
           (current-buffer)
           (agent-session-create :backend 'claude-code :account "personal"
                                 :directory "~/repo/"))
          (agent-usage-record 'claude-code "personal"
                              '(:session-pct 12.0 :weekly-pct 34.0
                                :session-reset 1787423929.0))
          (should (= (agent-claude-status-session-usage) 12.0))
          (should (= (agent-claude-status-weekly-usage) 34.0))
          (should (equal (agent-claude-status-session-reset)
                         "2026-08-22T18:38:49Z"))
          (should-not (agent-claude-status-weekly-reset)))
      (delete-file agent-usage-cache-file))))

;;;; Display names

(ert-deftest agent-claude-test-display-name-adds-branch-suffix ()
  "Append Claude branch suffixes via the shared display-name hook."
  (with-temp-buffer
    (rename-buffer "*claude:~/repo/unique-claude-display-test/:default*" t)
    (let ((agent-claude--original-session-id "original-session")
          (agent-claude--status-data
           '(:session_id "branched-session-id")))
      (should (equal (agent-display-name (current-buffer))
                     "unique-claude-display-test:branched")))))

;;;; Batch parse stream JSON

(ert-deftest agent-claude-test-batch-parse-stream-json-assistant-text ()
  "Extract assistant text from stream-json output."
  (let* ((line1 (json-encode '(:type "assistant"
                                :message (:content [(:type "text" :text "Hello world")]))))
         (line2 (json-encode '(:type "result"
                                :total_cost_usd 0.05
                                :session_id "sess-123"
                                :num_turns 1
                                :subtype "success")))
         (raw (concat line1 "\n" line2))
         (result (agent-claude--parse-stream-json raw)))
    (should (equal (plist-get result :text) "Hello world"))
    (should (= (plist-get result :cost) 0.05))
    (should (equal (plist-get result :session-id) "sess-123"))))

(ert-deftest agent-claude-test-batch-parse-stream-json-multiple-blocks ()
  "Multiple assistant text blocks are joined with double newlines."
  (let* ((line1 (json-encode '(:type "assistant"
                                :message (:content [(:type "text" :text "Part one")]))))
         (line2 (json-encode '(:type "assistant"
                                :message (:content [(:type "text" :text "Part two")]))))
         (line3 (json-encode '(:type "result" :total_cost_usd 0.1
                                :session_id "s1" :num_turns 2 :subtype "success")))
         (raw (concat line1 "\n" line2 "\n" line3))
         (result (agent-claude--parse-stream-json raw)))
    (should (equal (plist-get result :text) "Part one\n\nPart two"))))

(ert-deftest agent-claude-test-batch-parse-stream-json-no-text ()
  "Produce fallback message when no assistant text is captured."
  (let* ((line (json-encode '(:type "result" :total_cost_usd 0.0
                               :session_id "s99" :num_turns 0 :subtype "timeout")))
         (raw line)
         (result (agent-claude--parse-stream-json raw)))
    (should (string-match-p "No assistant text captured" (plist-get result :text)))
    (should (string-match-p "s99" (plist-get result :text)))))

(ert-deftest agent-claude-test-batch-parse-stream-json-cost-usd-fallback ()
  "Use cost_usd when total_cost_usd is absent."
  (let* ((line (json-encode '(:type "result" :cost_usd 0.03
                               :session_id "s1" :num_turns 1 :subtype "ok")))
         (result (agent-claude--parse-stream-json line)))
    (should (= (plist-get result :cost) 0.03))))

(ert-deftest agent-claude-test-batch-parse-stream-json-malformed-lines ()
  "Malformed JSON lines are silently skipped."
  (let* ((good (json-encode '(:type "result" :total_cost_usd 0.01
                               :session_id "s1" :num_turns 1 :subtype "ok")))
         (raw (concat "not valid json\n" good))
         (result (agent-claude--parse-stream-json raw)))
    (should (= (plist-get result :cost) 0.01))))

(ert-deftest agent-claude-test-batch-parse-stream-json-empty-input ()
  "Empty input returns zero cost and fallback text."
  (let ((result (agent-claude--parse-stream-json "")))
    (should (= (plist-get result :cost) 0))
    (should (string-match-p "No assistant text captured" (plist-get result :text)))))

;;;; Batch build args

(ert-deftest agent-claude-test-batch-build-args-minimal ()
  "Build args with only required settings (no optional overrides)."
  (let ((claude-code-program "claude")
        (agent-claude-batch-max-turns 10)
        (agent-claude-batch-permission-mode nil)
        (agent-claude-batch-allowed-tools nil)
        (agent-claude-batch-system-prompt nil)
        (agent-claude-batch-model nil))
    (should (equal (agent-claude--build-cli-args "do stuff")
                   '("claude" "-p" "do stuff"
                     "--output-format" "stream-json"
                     "--verbose"
                     "--max-turns" "10")))))

(ert-deftest agent-claude-test-batch-build-args-with-tools ()
  "Include --allowedTools when batch-allowed-tools is set."
  (let ((claude-code-program "claude")
        (agent-claude-batch-max-turns 5)
        (agent-claude-batch-permission-mode nil)
        (agent-claude-batch-allowed-tools '("Read" "Write"))
        (agent-claude-batch-system-prompt nil)
        (agent-claude-batch-model nil))
    (let ((args (agent-claude--build-cli-args "test")))
      (should (member "--allowedTools" args))
      (should (member "Read,Write" args)))))

(ert-deftest agent-claude-test-batch-build-args-with-system-prompt ()
  "Include --append-system-prompt when batch-system-prompt is set."
  (let ((claude-code-program "claude")
        (agent-claude-batch-max-turns 5)
        (agent-claude-batch-permission-mode nil)
        (agent-claude-batch-allowed-tools nil)
        (agent-claude-batch-system-prompt "Be concise")
        (agent-claude-batch-model nil))
    (let ((args (agent-claude--build-cli-args "test")))
      (should (member "--append-system-prompt" args))
      (should (member "Be concise" args)))))

(ert-deftest agent-claude-test-batch-build-args-with-model ()
  "Include --model when batch-model is set."
  (let ((claude-code-program "claude")
        (agent-claude-batch-max-turns 5)
        (agent-claude-batch-permission-mode nil)
        (agent-claude-batch-allowed-tools nil)
        (agent-claude-batch-system-prompt nil)
        (agent-claude-batch-model "opus"))
    (let ((args (agent-claude--build-cli-args "test")))
      (should (member "--model" args))
      (should (member "opus" args)))))

(ert-deftest agent-claude-test-batch-build-args-all-options ()
  "All optional flags appear when all batch variables are set."
  (let ((claude-code-program "/usr/bin/claude")
        (agent-claude-batch-max-turns 20)
        (agent-claude-batch-permission-mode "bypassPermissions")
        (agent-claude-batch-allowed-tools '("Bash" "Read"))
        (agent-claude-batch-system-prompt "Be thorough")
        (agent-claude-batch-model "sonnet"))
    (let ((args (agent-claude--build-cli-args "hello")))
      (should (equal (car args) "/usr/bin/claude"))
      (should (member "--permission-mode" args))
      (should (member "bypassPermissions" args))
      (should (member "--allowedTools" args))
      (should (member "Bash,Read" args))
      (should (member "--append-system-prompt" args))
      (should (member "Be thorough" args))
      (should (member "--model" args))
      (should (member "sonnet" args))
      (should (member "--max-turns" args))
      (should (member "20" args)))))

(ert-deftest agent-claude-test-batch-env-preserves-api-key-without-account ()
  "Preserve `ANTHROPIC_API_KEY' when no account config is active."
  (let ((process-environment '("ANTHROPIC_API_KEY=key"
                               "ANTHROPIC_AUTH_TOKEN=token"
                               "CLAUDE_CODE=1"))
        (agent-claude-accounts nil)
        (agent-account--current (make-hash-table :test #'eq)))
    (should (member "ANTHROPIC_API_KEY=key"
                    (agent-claude--exec-process-environment "/tmp/")))
    (should (member "ANTHROPIC_AUTH_TOKEN=token"
                    (agent-claude--exec-process-environment "/tmp/")))))

(ert-deftest agent-claude-test-batch-env-strips-api-key-with-account ()
  "Strip conflicting auth when `CLAUDE_CONFIG_DIR' is set."
  (let ((process-environment '("ANTHROPIC_API_KEY=key"
                               "ANTHROPIC_AUTH_TOKEN=token"
                               "CLAUDE_CODE=1"))
        (agent-claude-accounts '(("work" . "/tmp/claude-work")))
        (agent-account--current (make-hash-table :test #'eq)))
    (puthash 'claude-code "work" agent-account--current)
    (let ((env (agent-claude--exec-process-environment "/tmp/")))
      (should (member "CLAUDE_CONFIG_DIR=/tmp/claude-work" env))
      (should-not (member "ANTHROPIC_API_KEY=key" env))
      (should-not (member "ANTHROPIC_AUTH_TOKEN=token" env))
      (should-not (member "CLAUDE_CODE=1" env)))))

(ert-deftest agent-claude-test-account-env-shadows-api-key-with-account ()
  "Shadow inherited API-key auth when an interactive account is active."
  (let ((agent-claude-accounts '(("work" . "/tmp/claude-work")))
        (agent-account--current (make-hash-table :test #'eq)))
    (puthash 'claude-code "work" agent-account--current)
    (should (equal (agent-claude-account-env "*claude*" "/tmp/project/")
                   '("CLAUDE_CONFIG_DIR=/tmp/claude-work"
                     "ANTHROPIC_API_KEY"
                     "ANTHROPIC_AUTH_TOKEN"
                     "CLAUDE_CODE")))))

(ert-deftest agent-claude-test-run-prompt-slot-normalizes-success ()
  "Translate the rich claude result plist into the normalized callback."
  (let (got)
    (cl-letf (((symbol-function 'agent-claude--run-prompt)
               (lambda (_prompt &rest kwargs)
                 (funcall (plist-get kwargs :callback)
                          '(:exit-code 0 :duration 1.0 :cost 0.01
                            :text "done" :session-id "sid" :raw "")))))
      (agent-claude-run-prompt "p" :directory "/tmp/"
                               :callback (cl-function
                                          (lambda (text &key error)
                                            (setq got (list text error)))))
      (should (equal got '("done" nil))))))

(ert-deftest agent-claude-test-run-prompt-slot-reports-error ()
  "Pass a non-nil :error to the normalized callback on failure."
  (let (got)
    (cl-letf (((symbol-function 'agent-claude--run-prompt)
               (lambda (_prompt &rest kwargs)
                 (funcall (plist-get kwargs :callback)
                          '(:exit-code 2 :duration 1.0 :cost 0
                            :text "boom" :session-id nil :raw "")))))
      (agent-claude-run-prompt "p"
                               :callback (cl-function
                                          (lambda (text &key error)
                                            (setq got (list text error)))))
      (should (equal (car got) "boom"))
      (should (string-match-p "exit code 2" (cadr got))))))

(ert-deftest agent-claude-test-diff-file-in-session-uses-directory-boundary ()
  "Do not treat sibling paths with the same prefix as inside a session."
  (let* ((session-dir (make-temp-file "agent-proj" t))
         (sibling-dir (concat (directory-file-name session-dir) "-other")))
    (unwind-protect
        (progn
          (make-directory sibling-dir)
          (with-temp-buffer
            (setq default-directory (file-name-as-directory sibling-dir))
            (cl-letf (((symbol-function 'monet--session-directory)
                       (lambda (_session) session-dir)))
              (should-not
               (agent-claude--diff-file-in-session-p
                (current-buffer) 'session)))))
      (delete-directory session-dir t)
      (delete-directory sibling-dir t))))

;;;; Has statusline key

(ert-deftest agent-claude-test-has-statusline-key-present ()
  "Return non-nil when buffer contains a statusLine JSON key."
  (with-temp-buffer
    (insert "{\n  \"statusLine\": {}\n}")
    (should (agent-claude--has-statusline-key-p))))

(ert-deftest agent-claude-test-has-statusline-key-absent ()
  "Return nil when buffer lacks a statusLine JSON key."
  (with-temp-buffer
    (insert "{\n  \"someOtherKey\": true\n}")
    (should-not (agent-claude--has-statusline-key-p))))

(ert-deftest agent-claude-test-has-statusline-key-empty ()
  "Return nil in an empty buffer."
  (with-temp-buffer
    (should-not (agent-claude--has-statusline-key-p))))

;;;; Has stop hook

(ert-deftest agent-claude-test-has-stop-hook-present ()
  "Return non-nil when buffer contains a Stop JSON key."
  (with-temp-buffer
    (insert "{\n  \"hooks\": {\n    \"Stop\": []\n  }\n}")
    (should (agent-claude--has-stop-hook-p))))

(ert-deftest agent-claude-test-has-stop-hook-absent ()
  "Return nil when buffer lacks a Stop JSON key."
  (with-temp-buffer
    (insert "{\n  \"hooks\": {}\n}")
    (should-not (agent-claude--has-stop-hook-p))))

(ert-deftest agent-claude-test-has-stop-hook-empty ()
  "Return nil in an empty buffer."
  (with-temp-buffer
    (should-not (agent-claude--has-stop-hook-p))))

;;;; Settings setup

(defun agent-claude-test--executable ()
  "Return a temporary executable file path."
  (let ((file (make-temp-file "agent-exec")))
    (set-file-modes file #o755)
    file))

(ert-deftest agent-claude-test-ensure-statusline-config-valid-empty-json ()
  "Write a valid statusLine object into an empty settings object."
  (let ((settings (make-temp-file "statusline-test" nil ".json"))
        (script (agent-claude-test--executable)))
    (unwind-protect
        (let ((agent-claude-statusline-script script))
          (with-temp-file settings (insert "{}"))
          (should (agent-claude-ensure-statusline-config settings))
          (let* ((data (agent-claude--read-json-object settings))
                 (statusline (gethash "statusLine" data)))
            (should (hash-table-p statusline))
            (should (string-match-p (regexp-quote script)
                                    (gethash "command" statusline)))
            (should (string-match-p "AGENT_CLAUDE_STATUS_DIR="
                                    (gethash "command" statusline)))
            (should (= (gethash "padding" statusline) 0))))
      (delete-file settings)
      (delete-file script))))

(ert-deftest agent-claude-test-ensure-statusline-config-replaces-stale-agent-command ()
  "Replace stale agent-owned statusLine commands."
  (let ((settings (make-temp-file "statusline-test" nil ".json"))
        (script (agent-claude-test--executable)))
    (unwind-protect
        (let ((agent-claude-statusline-script script))
          (with-temp-file settings
            (insert "{"
                    "\"statusLine\":{"
                    "\"type\":\"command\","
                    "\"command\":\"~/My\\\\ Drive/dotfiles/emacs/extras/etc/claude-code-statusline.sh\","
                    "\"padding\":0"
                    "}}"))
          (should (agent-claude-ensure-statusline-config settings))
          (let* ((data (agent-claude--read-json-object settings))
                 (statusline (gethash "statusLine" data))
                 (command (gethash "command" statusline)))
            (should (string-match-p (regexp-quote script) command))
            (should (string-match-p "AGENT_CLAUDE_STATUS_DIR=" command))))
      (delete-file settings)
      (delete-file script))))

(ert-deftest agent-claude-test-ensure-statusline-config-preserves-custom-command ()
  "Do not replace unrelated user statusLine commands."
  (let ((settings (make-temp-file "statusline-test" nil ".json"))
        (script (agent-claude-test--executable)))
    (unwind-protect
        (let ((agent-claude-statusline-script script))
          (with-temp-file settings
            (insert "{"
                    "\"statusLine\":{"
                    "\"type\":\"command\","
                    "\"command\":\"/usr/bin/custom-statusline\","
                    "\"padding\":0"
                    "}}"))
          (should-not (agent-claude-ensure-statusline-config settings))
          (let* ((data (agent-claude--read-json-object settings))
                 (statusline (gethash "statusLine" data)))
            (should (equal (gethash "command" statusline)
                           "/usr/bin/custom-statusline"))))
      (delete-file settings)
      (delete-file script))))

(ert-deftest agent-claude-test-ensure-hooks-config-valid-empty-json ()
  "Write Stop and Notification hooks into an empty settings object."
  (let ((settings (make-temp-file "hooks-test" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file settings (insert "{}"))
          (should (agent-claude-ensure-stop-hook-config settings))
          (should (agent-claude-ensure-notification-hook-config settings))
          (let* ((data (agent-claude--read-json-object settings))
                 (hooks (gethash "hooks" data)))
            (should (hash-table-p hooks))
            (should (gethash "Stop" hooks))
            (should (gethash "Notification" hooks))))
      (delete-file settings))))

(ert-deftest agent-claude-test-source-directory-follows-build-symlink ()
  "Resolve a compiled build file to the checkout its source links to."
  (let* ((checkout (file-truename (make-temp-file "agent-src" t)))
         (build (make-temp-file "agent-build" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "agent-claude.el" checkout))
          (make-symbolic-link (expand-file-name "agent-claude.el" checkout)
                              (expand-file-name "agent-claude.el" build))
          (with-temp-file (expand-file-name "agent-claude.elc" build))
          (should (equal (agent-claude--source-directory
                          (expand-file-name "agent-claude.elc" build))
                         (file-name-as-directory checkout))))
      (delete-directory checkout t)
      (delete-directory build t))))

(ert-deftest agent-claude-test-bundled-helpers-exist ()
  "Find every bundled helper the setup commands install."
  (dolist (file (list agent-claude-statusline-script
                      (expand-file-name "fire-and-forget.sh"
                                        agent-claude--hooks-directory)
                      (expand-file-name "notify-emacs-notification.sh"
                                        agent-claude--hooks-directory)
                      (expand-file-name "notify-emacs-state.sh"
                                        agent-claude--hooks-directory)))
    (should (file-executable-p file))))

(ert-deftest agent-claude-test-ensure-state-hook-config-adds-each-event ()
  "Write one state hook per forwarded event, and only once."
  (let ((settings (make-temp-file "hooks-test" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file settings (insert "{}"))
          (should (agent-claude-ensure-state-hook-config settings))
          (should-not (agent-claude-ensure-state-hook-config settings))
          (let ((hooks (gethash "hooks"
                                (agent-claude--read-json-object settings))))
            (pcase-dolist (`(,name . ,type) agent-claude--state-hook-events)
              (let ((entries (append (gethash name hooks) nil)))
                (should (= (length entries) 1))
                (should (string-suffix-p
                         (concat "notify-emacs-state.sh " type)
                         (gethash "command"
                                  (aref (gethash "hooks" (car entries))
                                        0))))))))
      (delete-file settings))))

(ert-deftest agent-claude-test-ensure-state-hooks-replaces-other-checkouts ()
  "Replace a state hook from another checkout and keep unrelated commands."
  (let* ((settings (make-hash-table :test #'equal))
         (stale "/old/agent/hooks/fire-and-forget.sh /old/agent/hooks/notify-emacs-state.sh activity")
         (other (make-hash-table :test #'equal))
         (entry (make-hash-table :test #'equal))
         (hooks (make-hash-table :test #'equal)))
    (puthash "command" "other-tool --flag" other)
    (puthash "matcher" "" entry)
    (puthash "hooks" (vector (agent-claude--hook-command stale 5) other) entry)
    (puthash "PreToolUse" (vector entry) hooks)
    (puthash "hooks" hooks settings)
    (agent-claude--ensure-state-hooks settings)
    (let ((commands (mapcan (lambda (entry)
                              (mapcar (lambda (hook) (gethash "command" hook))
                                      (append (gethash "hooks" entry) nil)))
                            (append (gethash "PreToolUse" hooks) nil))))
      (should (member "other-tool --flag" commands))
      (should-not (member stale commands))
      (should (equal (seq-filter (lambda (command)
                                   (string-match-p "notify-emacs-state" command))
                                 commands)
                     (list (agent-claude--state-hook-command "activity")))))))

(ert-deftest agent-claude-test-ensure-background-hooks-installs-once ()
  "Install the tasks hook under each background hook, replacing stale copies."
  (let* ((settings (make-hash-table :test #'equal))
         (stale "AGENT_CLAUDE_STATUS_DIR=/x /old/agent/hooks/record-background-tasks.sh")
         (hooks (make-hash-table :test #'equal)))
    (puthash "Stop" (vector (agent-claude--hook-entry stale 5)) hooks)
    (puthash "hooks" hooks settings)
    (agent-claude--ensure-background-hooks settings)
    (agent-claude--ensure-background-hooks settings)
    (dolist (name agent-claude--background-hook-events)
      (should (equal (mapcan (lambda (entry)
                               (mapcar (lambda (hook) (gethash "command" hook))
                                       (append (gethash "hooks" entry) nil)))
                             (append (gethash name hooks) nil))
                     (list (agent-claude--background-hook-command)))))))

(ert-deftest agent-claude-test-settings-path-follows-configured-directory ()
  "Re-root bundled helpers under the configured settings directory."
  (let ((helper (expand-file-name "hooks/notify-emacs-state.sh"
                                  agent-claude--package-directory)))
    (let ((agent-claude-settings-package-directory nil))
      (should (equal (agent-claude--settings-path helper) helper)))
    (let ((agent-claude-settings-package-directory "/stable/agent/"))
      (should (equal (agent-claude--settings-path helper)
                     "/stable/agent/hooks/notify-emacs-state.sh"))
      (should (equal (agent-claude--settings-path "/elsewhere/tool.sh")
                     "/elsewhere/tool.sh")))))

(ert-deftest agent-claude-test-state-hook-script-forwards-event ()
  "Forward TYPE, the buffer name, and a send time to emacsclient."
  (let* ((bin (make-temp-file "agent-bin" t))
         (log (expand-file-name "args" bin))
         (script (expand-file-name "notify-emacs-state.sh"
                                   agent-claude--hooks-directory))
         (process-environment
          (append (list (concat "PATH=" bin ":" (getenv "PATH"))
                        "CLAUDE_BUFFER_NAME=*claude:\"q\"*")
                  (seq-remove (lambda (var)
                                (string-prefix-p "AGENT_SESSION_UUID=" var))
                              process-environment))))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "emacsclient" bin)
            (insert "#!/bin/sh\nprintf '%s\\n' \"$@\" > " log "\n"))
          (set-file-modes (expand-file-name "emacsclient" bin) #o755)
          (with-temp-buffer
            (insert "{}")
            (call-process-region (point-min) (point-max) script
                                 nil nil nil "activity"))
          (let* ((args (with-temp-buffer
                         (insert-file-contents log)
                         (split-string (buffer-string) "\n" t)))
                 (form (car (read-from-string (nth 2 args)))))
            (should (equal (seq-take args 2) '("--timeout=10" "--eval")))
            (should (equal (nth 1 (cadr form)) 'activity))
            (should (equal (nth 2 form) "*claude:\"q\"*"))
            (should (< (abs (- (string-to-number (nth 3 form)) (float-time)))
                       60))
            (should (equal (nth 4 form) ""))))
      (delete-directory bin t))))

(ert-deftest agent-claude-test-state-hook-script-forwards-agent-id ()
  "Forward the agent_id of a hook that fired inside a subagent."
  (let* ((bin (make-temp-file "agent-bin" t))
         (log (expand-file-name "args" bin))
         (script (expand-file-name "notify-emacs-state.sh"
                                   agent-claude--hooks-directory))
         (process-environment
          (append (list (concat "PATH=" bin ":" (getenv "PATH"))
                        "CLAUDE_BUFFER_NAME=*claude:~/repo/:default*")
                  (seq-remove (lambda (var)
                                (string-prefix-p "AGENT_SESSION_UUID=" var))
                              process-environment))))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "emacsclient" bin)
            (insert "#!/bin/sh\nprintf '%s\\n' \"$@\" > " log "\n"))
          (set-file-modes (expand-file-name "emacsclient" bin) #o755)
          (with-temp-buffer
            (insert "{\"session_id\":\"s\",\"agent_id\":\"a-1\","
                    "\"tool_input\":{\"agent_id\":\"nested\"}}")
            (call-process-region (point-min) (point-max) script
                                 nil nil nil "activity"))
          (let ((form (car (read-from-string
                            (nth 2 (with-temp-buffer
                                    (insert-file-contents log)
                                    (split-string (buffer-string) "\n" t)))))))
            (should (equal (nth 4 form) "a-1"))))
      (delete-directory bin t))))

(ert-deftest agent-claude-test-state-hook-script-skips-non-emacs-sessions ()
  "Do not call emacsclient for a Claude session outside Emacs."
  (let* ((bin (make-temp-file "agent-bin" t))
         (log (expand-file-name "args" bin))
         (script (expand-file-name "notify-emacs-state.sh"
                                   agent-claude--hooks-directory))
         (process-environment
          (cons (concat "PATH=" bin ":" (getenv "PATH"))
                (seq-remove (lambda (var)
                              (string-prefix-p "CLAUDE_BUFFER_NAME=" var))
                            process-environment))))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "emacsclient" bin)
            (insert "#!/bin/sh\ntouch " log "\n"))
          (set-file-modes (expand-file-name "emacsclient" bin) #o755)
          (call-process script nil nil nil "activity")
          (should-not (file-exists-p log)))
      (delete-directory bin t))))

;;;; Session state file

(defun agent-claude-test--state-hook-sends-p (status-dir uuid)
  "Return non-nil when the state hook calls emacsclient for an activity event.
Run the hook as session UUID with state files in STATUS-DIR."
  (let* ((bin (make-temp-file "agent-bin" t))
         (log (expand-file-name "called" bin))
         (process-environment
          (append (list (concat "PATH=" bin ":" (getenv "PATH"))
                        "CLAUDE_BUFFER_NAME=*claude:~/repo/:default*"
                        (concat "AGENT_SESSION_UUID=" uuid)
                        (concat "AGENT_CLAUDE_STATUS_DIR=" status-dir))
                  process-environment)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "emacsclient" bin)
            (insert "#!/bin/sh\ntouch " log "\n"))
          (set-file-modes (expand-file-name "emacsclient" bin) #o755)
          (with-temp-buffer
            (insert "{}")
            (call-process-region (point-min) (point-max)
                                 (expand-file-name "notify-emacs-state.sh"
                                                   agent-claude--hooks-directory)
                                 nil nil nil "activity"))
          (file-exists-p log))
      (delete-directory bin t))))

(ert-deftest agent-claude-test-state-hook-skips-only-busy-sessions ()
  "Skip emacsclient while Emacs records the session busy, and only then."
  (let ((agent-claude-status-directory
         (file-name-as-directory (make-temp-file "agent-status" t))))
    (unwind-protect
        (with-temp-buffer
          (setq-local agent-claude--status-uuid "uuid-state")
          (cl-letf (((symbol-function 'agent-claude--publisher-token)
                     (lambda (_) "uuid-state")))
            (should (agent-claude-test--state-hook-sends-p
                     agent-claude-status-directory "uuid-state"))
            (agent-claude--record-state (current-buffer) 'busy)
            (should-not (agent-claude-test--state-hook-sends-p
                         agent-claude-status-directory "uuid-state"))
            (should (agent-claude-test--state-hook-sends-p
                     agent-claude-status-directory "uuid-other"))
            (agent-claude--record-state (current-buffer) 'awaiting-input)
            (should (agent-claude-test--state-hook-sends-p
                     agent-claude-status-directory "uuid-state"))
            (agent-claude--record-state (current-buffer) 'busy)
            (agent-claude--cleanup-status-file)
            (should (agent-claude-test--state-hook-sends-p
                     agent-claude-status-directory "uuid-state"))))
      (delete-directory agent-claude-status-directory t))))

(ert-deftest agent-claude-test-state-change-records-state-file ()
  "A lifecycle transition rewrites the session's state file."
  (let ((agent-claude-status-directory
         (file-name-as-directory (make-temp-file "agent-status" t))))
    (unwind-protect
        (with-temp-buffer
          (setq-local agent-claude--status-uuid "uuid-transition")
          (cl-letf (((symbol-function 'agent-claude--publisher-token)
                     (lambda (_) "uuid-transition")))
            (agent--session-set-state (current-buffer) 'busy)
            (let ((file (agent-claude--state-file (current-buffer))))
              (should (equal (with-temp-buffer
                               (insert-file-contents file)
                               (buffer-string))
                             "busy")))))
      (delete-directory agent-claude-status-directory t))))

;;;; Interrupt detection

(ert-deftest agent-claude-test-interrupt-marks-idle-terminal-waiting ()
  "Mark a busy session waiting when its terminal is idle after an escape."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'busy)
      (setq-local agent--session-state-changed-at 100.0)
      (cl-letf (((symbol-function 'agent-claude--terminal-waiting-p)
                 (lambda (&optional _) t))
                ((symbol-function 'agent--scroll-to-bottom) #'ignore)
                ((symbol-function 'agent--refresh-display-names-deferred)
                 #'ignore))
        (agent-claude--check-interrupt buf 150.0))
      (should (eq agent--session-state 'awaiting-input)))))

(ert-deftest agent-claude-test-interrupt-check-needs-idle-terminal ()
  "Leave a session busy when the escape did not end its turn."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'busy)
      (setq-local agent--session-state-changed-at 100.0)
      (cl-letf (((symbol-function 'agent-claude--terminal-waiting-p)
                 (lambda (&optional _) nil)))
        (agent-claude--check-interrupt buf 150.0))
      (should (eq agent--session-state 'busy)))))

(ert-deftest agent-claude-test-interrupt-check-yields-to-later-state ()
  "Skip the check when the session changed state after the escape."
  (with-temp-buffer
    (let ((buf (current-buffer)))
      (setq-local agent--session-state 'busy)
      (setq-local agent--session-state-changed-at 160.0)
      (cl-letf (((symbol-function 'agent-claude--terminal-waiting-p)
                 (lambda (&optional _) t)))
        (agent-claude--check-interrupt buf 150.0))
      (should (eq agent--session-state 'busy)))))

;;;; Session capture

(ert-deftest agent-claude-test-capture-session-stores-account ()
  "Replace a stale accountless struct when re-capturing the session."
  (with-temp-buffer
    (rename-buffer "*claude:~/repo/claude-capture-session-test/:default*" t)
    ;; Simulate lazy backfill running before the start binding existed.
    (agent--set-session
     (current-buffer)
     (agent-session-create :backend 'claude-code
                           :directory "~/repo/claude-capture-session-test/"))
    (let ((agent-account--starting '(claude-code . "personal")))
      (agent--capture-session (current-buffer))
      (let ((session (agent-session (current-buffer))))
        (should session)
        (should (eq (agent-session-backend session) 'claude-code))
        (should (equal (agent-session-account session) "personal"))
        (should (equal (agent-session-directory session)
                       "~/repo/claude-capture-session-test/"))
        (should (equal (agent-session-instance session) "default"))))))

;;;; Session id recording

(ert-deftest agent-claude-test-read-status-notes-session-id ()
  "Record the native session id from the status poll on the session struct."
  (with-temp-buffer
    (agent--set-session (current-buffer)
                        (agent-session-create :backend 'claude-code
                                              :directory "~/project/"))
    (cl-letf (((symbol-function 'agent-claude--parse-status-file)
               (lambda () '(:session_id "sid-1" :prompt_id "p1"))))
      (agent-claude--read-status (cons nil nil) (current-buffer))
      (should (equal (agent-session-id (agent-session)) "sid-1")))))

;;;; Parameterized session start

(ert-deftest agent-claude-test-start-session-injects-parameters ()
  "Route directory, instance, account, and switches through the wrapper."
  (let ((buffer (generate-new-buffer " *claude-test-session*"))
        captured-dir captured-instance captured-switches captured-account)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-sync) #'ignore)
                  ((symbol-function 'claude-code--start)
                   (lambda (_arg switches &optional _force-prompt _force-switch)
                     (setq captured-dir (claude-code--directory))
                     (setq captured-instance
                           (claude-code--prompt-for-instance-name
                            "/elsewhere/" nil))
                     (setq captured-switches switches)
                     (setq captured-account (cdr-safe agent-account--starting))
                     buffer)))
          (let ((session (agent-session-create
                          :backend 'claude-code
                          :account "work"
                          :directory "/tmp/project/"
                          :instance "fix")))
            (should (eq (agent-start-session
                         session :resume-id "abc" :fork t
                         :initial-prompt "continue")
                        buffer))
            (should (equal captured-dir "/tmp/project/"))
            (should (equal captured-instance "fix"))
            (should (equal captured-switches
                           '("--resume" "abc" "--fork-session" "--" "continue")))
            (should (equal captured-account "work"))
            (should (eq (agent-session buffer) session))))
      (kill-buffer buffer))))

;;;;; Model and effort

(ert-deftest agent-claude-test-start-session-passes-model-and-effort ()
  "A model and an effort become switches, ahead of the first prompt."
  (let ((buffer (generate-new-buffer " *claude-test-session*"))
        captured)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-sync) #'ignore)
                  ((symbol-function 'claude-code--start)
                   (lambda (_arg switches &optional _force-prompt _force-switch)
                     (push switches captured)
                     buffer)))
          (let ((start (lambda (&rest options)
                         (apply #'agent-start-session
                                (agent-session-create :backend 'claude-code
                                                      :directory "/tmp/project/"
                                                      :instance "fix")
                                options)
                         (car captured))))
            (should (equal (funcall start :model "opus" :effort "high"
                                    :initial-prompt "--model sonnet")
                           '("--model" "opus" "--effort" "high"
                             "--" "--model sonnet")))
            (should (equal (funcall start :effort "max") '("--effort" "max")))
            (should (equal (funcall start :model "haiku") '("--model" "haiku")))
            (should-not (funcall start))))
      (kill-buffer buffer))))

(ert-deftest agent-claude-test-start-settings-reach-new-sessions-only ()
  "`agent-start-settings' gives a new session its settings, and no other."
  (let ((buffer (generate-new-buffer " *claude-test-session*"))
        captured)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-sync) #'ignore)
                  ((symbol-function 'agent-claude--fast-settings-file)
                   (lambda (enabled) (if enabled "fast-on" "fast-off")))
                  ((symbol-function 'agent-claude--background-attach-id) #'ignore)
                  ((symbol-function 'agent-claude--record-session-id) #'ignore)
                  ((symbol-function 'agent-claude--conversation-resume-id)
                   (lambda (_session id _fork) id))
                  ((symbol-function 'claude-code--start)
                   (lambda (_arg switches &rest _) (setq captured switches) buffer)))
          (cl-flet ((start (&rest options)
                      (apply #'agent-start-session
                             (agent-session-create :backend 'claude-code
                                                   :directory "/tmp/project/"
                                                   :instance "fix")
                             options)
                      captured))
            (let ((agent-start-settings '(:model "opus" :effort "low" :fast on)))
              (should (equal (start) '("--settings" "fast-on" "--model" "opus"
                                       "--effort" "low")))
              (should (equal (start :effort "max")
                             '("--settings" "fast-on" "--model" "opus"
                               "--effort" "max")))
              (should (equal (start :resume-id "abc") '("--resume" "abc"))))
            (let ((agent-start-settings '(:fast off)))
              (should (equal (start) '("--settings" "fast-off"))))
            (should-not (start))))
      (kill-buffer buffer))))

(ert-deftest agent-claude-test-fast-settings-file-sets-fast-mode ()
  "The settings file says whether fast mode is on."
  (let (settings)
    (cl-letf (((symbol-function 'agent-claude--session-settings-file)
               (lambda (base) (setq settings base) "file")))
      (let ((claude-code-program-switches nil))
        (agent-claude--fast-settings-file t)
        (should (eq t (gethash "fastMode" settings)))
        (agent-claude--cleanup-settings-file)
        (should (eq :false (gethash "fastMode" settings)))))))

(ert-deftest agent-claude-test-model-survives-the-vterm-shell ()
  "With the vterm terminal a model's name comes through the shell unchanged."
  (let ((claude-code-terminal-backend 'vterm)
        (model "claude-opus-5-5[1m]"))
    (should (equal (with-temp-buffer
                     (call-process
                      "/bin/sh" nil t nil "-c"
                      (concat "sh -c 'printf \"%s\\0\" \"$@\"' sh "
                              (mapconcat #'identity
                                         (agent-claude--setting-arguments
                                          model "high")
                                         " ")))
                     (split-string (buffer-string) "\0" t))
                   (list "--model" model "--effort" "high"))))
  (let ((claude-code-terminal-backend 'eat))
    (should (equal (agent-claude--setting-arguments "a[1m]" nil)
                   '("--model" "a[1m]")))))

(ert-deftest agent-claude-test-models-and-efforts-offered ()
  "The backend offers the option's models and the CLI's effort levels."
  (let ((backend (agent-backend 'claude-code))
        (agent-claude-models '("opus" "sonnet")))
    (should (equal (funcall (agent-backend-models backend)) '("opus" "sonnet")))
    (should (equal (funcall (agent-backend-efforts backend) "opus")
                   '("low" "medium" "high" "xhigh" "max")))
    (should (equal (funcall (agent-backend-efforts backend) nil)
                   agent-claude-effort-levels))))

;;;;; The first prompt

(defconst agent-claude-test--prompts
  '("continue"
    "- fix this\n- and that"
    "--settings /etc/passwd"
    "-p"
    "$(echo no) `echo no` 'single' \"double\" ; & | > /dev/null \\ *"
    "/brief"
    "  spaces   kept  ")
  "First prompts that must reach the CLI as the text they are.")

(ert-deftest agent-claude-test-first-prompt-follows-a-separator ()
  "A first prompt is passed after \"--\", whatever it begins with."
  (dolist (prompt agent-claude-test--prompts)
    (should (equal (agent-claude--prompt-arguments prompt) (list "--" prompt))))
  (should-not (agent-claude--prompt-arguments nil)))

(ert-deftest agent-claude-test-first-prompt-survives-the-vterm-shell ()
  "With the vterm terminal a first prompt comes through the shell unchanged.
claude-code.el joins the program and its switches with spaces and has a
shell run the result, which is what the command here does with a program
that prints its arguments."
  (let ((claude-code-terminal-backend 'vterm))
    (dolist (prompt agent-claude-test--prompts)
      (let ((command (concat "sh -c 'printf \"%s\\0\" \"$@\"' sh "
                             (mapconcat #'identity
                                        (agent-claude--prompt-arguments prompt)
                                        " "))))
        (should (equal (with-temp-buffer
                         (call-process "/bin/sh" nil t nil "-c" command)
                         (split-string (buffer-string) "\0" t))
                       (list "--" prompt)))))))

(ert-deftest agent-claude-test-split-prompt ()
  "The switches and the first prompt's arguments are told apart."
  (should (equal (agent-claude--split-prompt '("--resume" "abc" "--" "-x"))
                 '(("--resume" "abc") "--" "-x")))
  (should (equal (agent-claude--split-prompt '("--resume" "abc"))
                 '(("--resume" "abc"))))
  (should (equal (agent-claude--split-prompt nil) '(nil))))

(ert-deftest agent-claude-test-session-settings-go-before-the-first-prompt ()
  "Agent's `--settings' precedes the prompt, which is not read for a switch."
  (agent-claude-test--with-session-dir
    (let ((plain (cdr (agent-claude-test--start-switches '("--resume" "abc")))))
      (dolist (prompt agent-claude-test--prompts)
        (should (equal (cdr (agent-claude-test--start-switches
                             (list "--resume" "abc" "--" prompt)))
                       (append plain (list "--" prompt))))))))

(ert-deftest agent-claude-test-auto-mode-switch-goes-before-the-first-prompt ()
  "claude-code.el's auto mode switch is not left to follow a first prompt."
  (let ((claude-code--auto-mode-enabled t)
        seen)
    (cl-letf (((symbol-function 'claude-code--start)
               (lambda (_arg switches &rest _)
                 (setq seen (cons claude-code--auto-mode-enabled switches)))))
      (agent-claude--start-with-overrides "/tmp/" "one"
                                          '("--resume" "abc" "--" "-hello"))
      (should (equal seen '(nil "--resume" "abc" "--enable-auto-mode"
                                "--" "-hello")))
      (agent-claude--start-with-overrides "/tmp/" "one" '("--resume" "abc"))
      (should (equal seen '(t "--resume" "abc")))
      (let ((claude-code--auto-mode-enabled nil))
        (agent-claude--start-with-overrides "/tmp/" "one" '("--" "-hello"))
        (should (equal seen '(nil "--" "-hello")))))))

(define-error 'agent-claude-test--terminal "Terminal arguments captured")

(defun agent-claude-test--terminal-switches (prompt)
  "Return the arguments a new session's terminal is made with for PROMPT.
`claude-code--start' runs for real, with agent's settings advice around
it, up to the point where it makes the terminal."
  (let ((claude-code-program-switches '("--chrome"))
        (claude-code--auto-mode-enabled t)
        (agent-claude-use-session-settings t)
        (advised (advice-member-p #'agent-claude--start-with-session-settings
                                  'claude-code--start)))
    (unless advised
      (advice-add 'claude-code--start :around
                  #'agent-claude--start-with-session-settings))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-code--term-make)
                   (lambda (_backend _name _program &optional switches)
                     (signal 'agent-claude-test--terminal (list switches)))))
          (condition-case caught
              (agent-claude--start-with-overrides
               temporary-file-directory "first-prompt-test"
               (append '("--resume" "abc")
                       (agent-claude--prompt-arguments prompt)))
            (agent-claude-test--terminal (cadr caught))))
      (unless advised
        (advice-remove 'claude-code--start
                       #'agent-claude--start-with-session-settings)))))

(ert-deftest agent-claude-test-first-prompt-is-the-last-terminal-argument ()
  "Every switch reaches the terminal before \"--\", and the prompt after it."
  (agent-claude-test--with-session-dir
    (dolist (prompt agent-claude-test--prompts)
      (let* ((switches (agent-claude-test--terminal-switches prompt))
             (options (butlast switches 2)))
        (should (equal (last switches 2) (list "--" prompt)))
        (should-not (member "--" options))
        (should (equal (take 3 options) '("--chrome" "--resume" "abc")))
        (should (member "--enable-auto-mode" options))
        (should (file-exists-p (cadr (member "--settings" options))))))
    (let ((switches (agent-claude-test--terminal-switches nil)))
      (should-not (member "--" switches))
      (should (equal (last switches) '("--enable-auto-mode"))))))

(ert-deftest agent-claude-test-start-session-attaches-background-session ()
  "Attach to a resumed session that is still running in the background.
The buffer is recorded as that session's owner at once, since the
session's own process does not carry the buffer's environment."
  (let ((buffer (generate-new-buffer " *claude-test-session*"))
        (claude-code-program-switches '("--chrome"))
        (agent-claude-status-directory (make-temp-file "claude-status" t))
        captured-switches captured-program-switches)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-sync) #'ignore)
                  ((symbol-function 'agent-claude--background-attach-id)
                   (lambda (session-id _dir)
                     (and (equal session-id "abc-full") "abc")))
                  ((symbol-function 'claude-code--start)
                   (lambda (_arg switches &optional _force-prompt _force-switch)
                     (setq captured-switches switches)
                     (setq captured-program-switches
                           claude-code-program-switches)
                     (with-current-buffer buffer
                       (setq agent-claude--status-uuid "attach-uuid"))
                     buffer)))
          (let ((session (agent-session-create
                          :backend 'claude-code
                          :directory "/tmp/project/")))
            (agent-start-session session :resume-id "abc-full")
            (should (equal captured-switches '("attach" "abc")))
            (should-not captured-program-switches)
            (should (equal (agent-claude-test--owner "abc-full")
                           (format "attach-uuid\n%s\n" (buffer-name buffer))))
            (agent-start-session session :resume-id "other")
            (should (equal captured-switches '("--resume" "other")))
            (should (equal captured-program-switches '("--chrome")))))
      (kill-buffer buffer)
      (delete-directory agent-claude-status-directory t))))

(ert-deftest agent-claude-test-start-session-records-a-resumed-session ()
  "A resumed session takes its owner file from the buffer that ran it before.
An Emacs that exits leaves its owner files behind, and the status line
script reports as the owner on file, so the new buffer would never read
its status.  A fork gets a new id and leaves the file alone."
  (let ((buffer (generate-new-buffer " *claude-test-session*"))
        (agent-claude-status-directory (make-temp-file "claude-status" t)))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-sync) #'ignore)
                  ((symbol-function 'agent-claude--background-attach-id)
                   #'ignore)
                  ((symbol-function 'agent-claude-cli-conversation-session)
                   #'identity)
                  ((symbol-function 'claude-code--start)
                   (lambda (&rest _)
                     (with-current-buffer buffer
                       (setq agent-claude--status-uuid "new-uuid"))
                     buffer)))
          (dolist (id '("resumed" "forked"))
            (with-temp-buffer
              (setq agent-claude--status-uuid "old-uuid")
              (agent-claude--write-owner (current-buffer) id)))
          (agent-start-session (agent-session-create :backend 'claude-code
                                                     :directory "/tmp/project/")
                               :resume-id "forked" :fork t)
          (should (string-prefix-p "old-uuid\n"
                                   (agent-claude-test--owner "forked")))
          (agent-start-session (agent-session-create :backend 'claude-code
                                                     :directory "/tmp/project/")
                               :resume-id "resumed")
          (should (equal (agent-claude-test--owner "resumed")
                         (format "new-uuid\n%s\n" (buffer-name buffer))))
          (agent-claude-test--run-hook "etc/claude-code-statusline.sh"
                                       "{\"session_id\":\"resumed\"}")
          (should (equal (with-current-buffer buffer
                           (plist-get (agent-claude--parse-status-file)
                                      :session_id))
                         "resumed")))
      (kill-buffer buffer)
      (delete-directory agent-claude-status-directory t))))

;;;; Resuming a session with no conversation

(defun agent-claude-test--resume-switches (id live &rest options)
  "Return the switches and session id after resuming ID with OPTIONS.
LIVE is the id running in the background, if any.  Session `empty' has no
conversation of its own and continued `real'."
  (let ((buffer (generate-new-buffer " *claude-test-session*"))
        (session (agent-session-create :backend 'claude-code
                                       :directory "/tmp/project/"))
        captured)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-account-sync) #'ignore)
                  ((symbol-function 'agent-claude--background-attach-id)
                   (lambda (session-id _dir)
                     (and (equal session-id live) session-id)))
                  ((symbol-function 'agent-claude-cli-conversation-session)
                   (lambda (session-id)
                     (if (equal session-id "empty") "real" session-id)))
                  ((symbol-function 'claude-code--start)
                   (lambda (_arg switches &optional _force-prompt _force-switch)
                     (setq captured switches)
                     buffer)))
          (apply #'agent-start-session session :resume-id id options)
          (list captured (agent-session-id session)))
      (kill-buffer buffer))))

(ert-deftest agent-claude-test-start-session-resumes-the-conversation ()
  "A resumed session with no conversation resumes the one it continued."
  (should (equal (agent-claude-test--resume-switches "empty" nil)
                 '(("--resume" "real") "real"))))

(ert-deftest agent-claude-test-start-session-attaches-a-live-empty-session ()
  "An empty session still running in the background is attached to."
  (should (equal (car (agent-claude-test--resume-switches "empty" "empty"))
                 '("attach" "empty"))))

(ert-deftest agent-claude-test-start-session-forks-the-conversation ()
  "A fork of an empty session forks the conversation and takes no id."
  (should (equal (agent-claude-test--resume-switches "empty" nil :fork t)
                 '(("--resume" "real" "--fork-session") nil))))

(ert-deftest agent-claude-test-start-session-keeps-a-real-conversation ()
  "A session holding its own conversation resumes under its own id."
  (should (equal (agent-claude-test--resume-switches "real" nil)
                 '(("--resume" "real") "real"))))

;;;; Minor mode

(ert-deftest agent-claude-test-snippet-start-hook-function-is-autoloaded ()
  "Source-loaded Claude hooks reference an available snippet command."
  (should (memq 'agent-setup-scroll-keys
                agent-claude--start-hook-functions))
  (should (fboundp 'agent-setup-scroll-keys))
  (should (memq 'agent-setup-snippet-keys
                agent-claude--start-hook-functions))
  (should (fboundp 'agent-setup-snippet-keys)))

(ert-deftest agent-claude-test-mode-runs-event-handlers-first ()
  "Run the state handlers ahead of other packages' event functions.
`claude-code-event-hook' stops at the first non-nil return, so a
function added by another package that returns a value must not hide
stop events from agent."
  (let ((claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (agent-scroll-keys-global-mode nil)
        (kill-buffer-query-functions kill-buffer-query-functions)
        seen)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude--handle-stop)
                   (lambda (message) (setq seen (plist-get message :type)) nil)))
          (add-hook 'claude-code-event-hook (lambda (_message) 'added-before))
          (agent-claude-mode 1)
          (add-hook 'claude-code-event-hook (lambda (_message) 'added-after))
          (run-hook-with-args-until-success
           'claude-code-event-hook
           '(:type stop :buffer-name "*agent-claude-test-no-such-buffer*"))
          (should (eq seen 'stop)))
      (agent-claude-mode -1))))

(ert-deftest agent-claude-test-mode-symmetric ()
  "Enabling then disabling the mode leaves global state untouched."
  (let ((claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (agent-scroll-keys-global-mode nil)
        (kill-buffer-query-functions kill-buffer-query-functions))
    (agent-claude-mode 1)
    (should (memq #'agent-claude--handle-stop claude-code-event-hook))
    (should (memq #'agent-claude-account-env
                  claude-code-process-environment-functions))
    (should (eq claude-code-notification-function
                #'claude-code-default-notification))
    (should agent-scroll-keys-global-mode)
    (should (advice-member-p #'agent-claude--note-submission
                             'claude-code--do-send-command))
    (should (advice-member-p #'agent-claude--send-escape-in-current-buffer
                             'claude-code-send-escape))
    (agent-claude-mode -1)
    (should-not (memq #'agent-claude--handle-stop claude-code-event-hook))
    (should-not claude-code-start-hook)
    (should-not claude-code-process-environment-functions)
    (should (eq claude-code-notification-function #'ignore))
    (should-not agent-scroll-keys-global-mode)
    (should-not (advice-member-p #'agent-claude--note-submission
                                 'claude-code--do-send-command))
    (should-not (advice-member-p #'agent-claude--send-escape-in-current-buffer
                                 'claude-code-send-escape))
    (should-not agent-claude--monet-gc-timer)))

;;;; Parent-session markers

(defun agent-claude-test--session-environment ()
  "Return the environment `claude-code--start' would give a new session."
  (append (apply #'append
                 (mapcar (lambda (func) (funcall func "*claude*" "/tmp/"))
                         claude-code-process-environment-functions))
          process-environment))

(ert-deftest agent-claude-test-mode-unsets-parent-session-markers-last ()
  "The marker function runs after the other environment functions."
  (let ((claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (agent-scroll-keys-global-mode nil)
        (kill-buffer-query-functions kill-buffer-query-functions))
    (add-hook 'claude-code-process-environment-functions #'ignore)
    (agent-claude-mode 1)
    (unwind-protect
        (should (eq (car (last claude-code-process-environment-functions))
                    #'agent-claude--parent-session-env))
      (agent-claude-mode -1))))

(ert-deftest agent-claude-test-session-env-unsets-parent-session-markers ()
  "A session started inside another drops that session's markers only."
  (let ((process-environment '("CLAUDECODE=1"
                               "CLAUDE_CODE_CHILD_SESSION=1"
                               "CLAUDE_CODE_SESSION_ID=outer"
                               "CLAUDE_CODE_SSE_PORT=1111"
                               "CLAUDE_CODE_USE_BEDROCK=1"))
        (claude-code-process-environment-functions
         (list (lambda (_buffer-name _dir) '("CLAUDE_CODE_SSE_PORT=2222"))
               #'agent-claude--parent-session-env)))
    (let ((process-environment (agent-claude-test--session-environment)))
      (should-not (getenv "CLAUDECODE"))
      (should-not (getenv "CLAUDE_CODE_CHILD_SESSION"))
      (should-not (getenv "CLAUDE_CODE_SESSION_ID"))
      (should (equal (getenv "CLAUDE_CODE_SSE_PORT") "2222"))
      (should (equal (getenv "CLAUDE_CODE_USE_BEDROCK") "1")))))

(ert-deftest agent-claude-test-batch-env-unsets-parent-session-markers ()
  "A non-interactive run drops the markers of the session around Emacs."
  (let ((process-environment '("CLAUDECODE=1"
                               "CLAUDE_CODE_CHILD_SESSION=1"
                               "CLAUDE_CODE_USE_BEDROCK=1"))
        (agent-claude-accounts nil)
        (agent-account--current (make-hash-table :test #'eq)))
    (let ((process-environment
           (agent-claude--exec-process-environment "/tmp/")))
      (should-not (getenv "CLAUDECODE"))
      (should-not (getenv "CLAUDE_CODE_CHILD_SESSION"))
      (should (equal (getenv "CLAUDE_CODE_USE_BEDROCK") "1")))))

(ert-deftest agent-claude-test-mode-registers-existing-session-teardown ()
  "Enabling the mode registers teardown for already-live Claude buffers."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (kill-buffer-query-functions kill-buffer-query-functions))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-usage--poll) #'ignore)
                  ((symbol-function 'agent-claude--monet-install) #'ignore)
                  ((symbol-function 'agent-claude--monet-remove) #'ignore)
                  ((symbol-function 'claude-code--find-all-claude-buffers)
                   (lambda () (list buf))))
          (agent-claude-mode -1)
          (agent-claude-mode 1)
          (with-current-buffer buf
            (should (memq #'agent--session-teardown-current
                          kill-buffer-hook))
            (should (= (length agent--teardown-functions) 1))))
      (agent-claude-mode -1)
      (kill-buffer buf))))

(ert-deftest agent-claude-test-mode-adopts-existing-monet-session ()
  "Enabling the mode records Monet ownership for already-live buffers."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t))
        (sessions (make-hash-table :test 'equal))
        (claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (kill-buffer-query-functions kill-buffer-query-functions))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-usage--poll) #'ignore)
                  ((symbol-function 'agent-claude--monet-install) #'ignore)
                  ((symbol-function 'agent-claude--monet-remove) #'ignore)
                  ((symbol-function 'claude-code--buffer-p)
                   (lambda (candidate) (eq candidate buf)))
                  ((symbol-function 'claude-code--find-all-claude-buffers)
                   (lambda () (list buf)))
                  ((symbol-function 'monet--session-server)
                   (lambda (_session) proc)))
          (puthash (buffer-name buf) 'session sessions)
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude-mode -1)
            (agent-claude-mode 1)
            (with-current-buffer buf
              (should (equal agent-claude--monet-key (buffer-name buf)))
              (should (eq agent-claude--monet-server proc)))))
      (agent-claude-mode -1)
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-existing-monet-session-teardown-survives-orphaning ()
  "Retrofitted teardown closes an existing server after Monet drops it."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t))
        (sessions (make-hash-table :test 'equal))
        (claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (kill-buffer-query-functions kill-buffer-query-functions))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-usage--poll) #'ignore)
                  ((symbol-function 'agent-claude--monet-install) #'ignore)
                  ((symbol-function 'agent-claude--monet-remove) #'ignore)
                  ((symbol-function 'claude-code--buffer-p)
                   (lambda (candidate) (eq candidate buf)))
                  ((symbol-function 'claude-code--find-all-claude-buffers)
                   (lambda () (list buf)))
                  ((symbol-function 'monet--session-server)
                   (lambda (_session) proc)))
          (puthash (buffer-name buf) 'session sessions)
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude-mode -1)
            (agent-claude-mode 1)
            (remhash (buffer-name buf) monet--sessions)
            (agent--session-teardown buf)
            (should-not (process-live-p proc))))
      (agent-claude-mode -1)
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer buf))))

(ert-deftest agent-claude-test-mode-does-not-duplicate-existing-teardown ()
  "Mode re-enable does not duplicate teardown registered before reload."
  (let ((buf (generate-new-buffer "*claude:~/repo/project/:default*"))
        (claude-code-notification-function #'ignore)
        (claude-code-start-hook nil)
        (claude-code-event-hook nil)
        (claude-code-process-environment-functions nil)
        (kill-buffer-query-functions kill-buffer-query-functions))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-usage--poll) #'ignore)
                  ((symbol-function 'agent-claude--monet-install) #'ignore)
                  ((symbol-function 'agent-claude--monet-remove) #'ignore)
                  ((symbol-function 'claude-code--find-all-claude-buffers)
                   (lambda () (list buf))))
          (with-current-buffer buf
            (add-hook 'kill-buffer-hook
                      #'agent--session-teardown-current nil t)
            (push #'ignore agent--teardown-functions))
          (agent-claude-mode -1)
          (agent-claude-mode 1)
          (with-current-buffer buf
            (should (= (length agent--teardown-functions) 1))))
      (agent-claude-mode -1)
      (kill-buffer buf))))

(ert-deftest agent-claude-test-usage-polling-refcount ()
  "Stop usage polling only when the last Claude session is torn down."
  (let ((buf-a (generate-new-buffer " *claude-usage-a*"))
        (buf-b (generate-new-buffer " *claude-usage-b*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-usage--poll) #'ignore)
                  ((symbol-function 'claude-code--find-all-claude-buffers)
                   (lambda () (list buf-a buf-b))))
          (agent-claude-start-usage-polling)
          (should agent-usage--timer)
          (agent-claude--maybe-stop-usage-polling buf-a)
          (should agent-usage--timer)
          (cl-letf (((symbol-function 'claude-code--find-all-claude-buffers)
                     (lambda () (list buf-b))))
            (agent-claude--maybe-stop-usage-polling buf-b)
            (should-not agent-usage--timer)))
      (agent-claude-stop-usage-polling)
      (kill-buffer buf-a)
      (kill-buffer buf-b))))

;;;; Modeline

(ert-deftest agent-claude-test-modeline-survives-doom-modeline-enable ()
  "Turning `doom-modeline-mode' on keeps the session's `ai-session' modeline."
  (skip-unless (require 'doom-modeline nil t))
  (doom-modeline-def-modeline 'ai-session '(bar) '(time))
  (let ((buf (generate-new-buffer "*claude:agent-test-modeline*"))
        (doom-modeline-mode-hook nil)
        (was-on doom-modeline-mode))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-code--find-all-claude-buffers)
                   (lambda () (list buf))))
          (add-hook 'doom-modeline-mode-hook #'agent-claude--reapply-modelines)
          (with-current-buffer buf
            (doom-modeline-set-modeline 'ai-session))
          (doom-modeline-mode 1)
          (should (equal (buffer-local-value 'mode-line-format buf)
                         '("%e" (:eval (doom-modeline-format--ai-session))))))
      (unless was-on (doom-modeline-mode -1))
      (kill-buffer buf))))

;;;; Monet leak reaping

(ert-deftest agent-claude-test-monet-close-server-kills-live-process ()
  "`agent-claude--monet-close-server' terminates a live server process."
  (let ((proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t)))
    (unwind-protect
        (progn
          (should (process-live-p proc))
          (agent-claude--monet-close-server proc)
          (should-not (process-live-p proc)))
      (when (process-live-p proc) (delete-process proc)))))

(ert-deftest agent-claude-test-monet-close-on-disconnect-reaps-server ()
  "Disconnect handler closes the session's leaked server process.
Reproduces the leak where `monet--on-close-server' dropped the
session but left its listening server alive until the GC sweep."
  (let ((proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t)))
    (unwind-protect
        (cl-letf (((symbol-function 'monet--session-server)
                   (lambda (_session) proc)))
          (should (process-live-p proc))
          (agent-claude--monet-close-server-on-disconnect 'fake-session)
          (should-not (process-live-p proc)))
      (when (process-live-p proc) (delete-process proc)))))

(ert-deftest agent-claude-test-monet-teardown-uses-started-key ()
  "Session teardown stops the Monet key captured when the server started."
  (let ((buffer (generate-new-buffer "*claude:renamed*"))
        (sessions (make-hash-table :test 'equal))
        (agent-claude--pending-monet-key nil)
        stopped)
    (unwind-protect
        (cl-letf (((symbol-function 'claude-code--buffer-p)
                   (lambda (candidate) (eq candidate buffer)))
                  ((symbol-function 'agent-usage--poll) #'ignore)
                  ((symbol-function 'agent-claude--monet-stop-session)
                   (lambda (key) (push key stopped))))
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude--monet-cleanup-before-start
             (lambda (_key _directory) 'session)
             "*claude:original*" "/tmp/project/")
            (with-current-buffer buffer
              (dolist (fn agent-claude--start-hook-functions)
                (when (memq fn '(agent-claude--capture-monet-key
                                 agent-claude--register-session-teardown))
                  (funcall fn))))
            (agent--session-teardown buffer)
            (should (equal stopped '("*claude:original*")))))
      (agent-claude-stop-usage-polling)
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest agent-claude-test-monet-start-captures-server-process ()
  "Capture the Monet server process owned by the started Claude session."
  (let ((buffer (generate-new-buffer "*claude:renamed*"))
        (proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t))
        (agent-claude--pending-monet-key nil))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-code--buffer-p)
                   (lambda (candidate) (eq candidate buffer)))
                  ((symbol-function 'monet--session-server)
                   (lambda (_session) proc)))
          (agent-claude--monet-cleanup-before-start
           (lambda (_key _directory) 'session)
           "*claude:original*" "/tmp/project/")
          (with-current-buffer buffer
            (agent-claude--capture-monet-key))
          (should (equal (buffer-local-value 'agent-claude--monet-key buffer)
                         "*claude:original*"))
          (should (local-variable-p 'agent-claude--monet-server buffer))
          (should (eq (buffer-local-value 'agent-claude--monet-server buffer)
                      proc)))
      (when (process-live-p proc) (delete-process proc))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest agent-claude-test-monet-teardown-closes-captured-server-without-session ()
  "Session teardown closes a captured Monet server missing from Monet's table."
  (let ((buffer (generate-new-buffer "*claude:renamed*"))
        (sessions (make-hash-table :test 'equal))
        (proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t)))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-code--buffer-p)
                   (lambda (candidate) (eq candidate buffer)))
                  ((symbol-function 'agent-usage--poll) #'ignore))
          (cl-progv '(monet--sessions) (list sessions)
            (with-current-buffer buffer
              (set (make-local-variable 'agent-claude--monet-key)
                   "*claude:original*")
              (set (make-local-variable 'agent-claude--monet-server) proc)
              (agent-claude--register-session-teardown))
            (agent--session-teardown buffer)
            (should-not (process-live-p proc))))
      (agent-claude-stop-usage-polling)
      (when (process-live-p proc) (delete-process proc))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest agent-claude-test-monet-gc-ignores-foreign-websocket-server ()
  "GC sweep leaves unregistered websocket servers from other packages alone.
Reproduces the false positive where atomic-chrome's listening server on
its fixed port was reported and deleted as a leaked monet server."
  (let ((foreign (make-network-process :name "websocket server on port 64292"
                                       :server t
                                       :host 'local
                                       :service t
                                       :noquery t))
        (agent-claude--monet-owned-servers nil)
        (sessions (make-hash-table :test 'equal))
        reported)
    (unwind-protect
        (cl-letf (((symbol-function 'agent--report-leak)
                   (lambda (&rest args) (push args reported))))
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude--monet-gc-orphaned-servers))
          (should (process-live-p foreign))
          (should-not reported))
      (when (process-live-p foreign) (delete-process foreign)))))

(ert-deftest agent-claude-test-monet-gc-reaps-registered-orphan ()
  "GC sweep reports and closes a registered server with no monet session."
  (let ((server (make-network-process :name "websocket server on port 0"
                                      :server t
                                      :host 'local
                                      :service t
                                      :noquery t))
        (agent-claude--monet-owned-servers nil)
        (sessions (make-hash-table :test 'equal))
        reported)
    (unwind-protect
        (cl-letf (((symbol-function 'agent--report-leak)
                   (lambda (&rest args) (push args reported))))
          (agent-claude--monet-register-server server)
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude--monet-gc-orphaned-servers))
          (should-not (process-live-p server))
          (should (= (length reported) 1))
          (should-not (memq server agent-claude--monet-owned-servers)))
      (when (process-live-p server) (delete-process server)))))

(ert-deftest agent-claude-test-monet-gc-keeps-registered-active-server ()
  "GC sweep leaves a registered server that monet still tracks."
  (let ((server (make-network-process :name "websocket server on port 0"
                                      :server t
                                      :host 'local
                                      :service t
                                      :noquery t))
        (agent-claude--monet-owned-servers nil)
        (sessions (make-hash-table :test 'equal))
        reported)
    (unwind-protect
        (cl-letf (((symbol-function 'agent--report-leak)
                   (lambda (&rest args) (push args reported)))
                  ((symbol-function 'monet--session-server)
                   (lambda (_session) server)))
          (puthash "*claude:active*" 'fake-session sessions)
          (agent-claude--monet-register-server server)
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude--monet-gc-orphaned-servers))
          (should (process-live-p server))
          (should-not reported)
          (should (memq server agent-claude--monet-owned-servers)))
      (when (process-live-p server) (delete-process server)))))

(ert-deftest agent-claude-test-monet-start-registers-server ()
  "Starting a monet session registers its server for the GC sweep."
  (let ((proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t))
        (agent-claude--monet-owned-servers nil)
        (agent-claude--pending-monet-key nil)
        (agent-claude--pending-monet-server nil)
        (sessions (make-hash-table :test 'equal)))
    (unwind-protect
        (cl-letf (((symbol-function 'monet--session-server)
                   (lambda (_session) proc)))
          (cl-progv '(monet--sessions) (list sessions)
            (agent-claude--monet-cleanup-before-start
             (lambda (_key _directory) 'session)
             "*claude:original*" "/tmp/project/"))
          (should (memq proc agent-claude--monet-owned-servers)))
      (when (process-live-p proc) (delete-process proc)))))

(ert-deftest agent-claude-test-monet-adopt-registers-server ()
  "Adopting an existing monet session registers its server for the sweep."
  (let ((buffer (generate-new-buffer "*claude:existing*"))
        (proc (make-process :name "agent-test-monet-server"
                            :command '("sleep" "60")
                            :noquery t))
        (agent-claude--monet-owned-servers nil)
        (sessions (make-hash-table :test 'equal)))
    (unwind-protect
        (cl-letf (((symbol-function 'monet--session-server)
                   (lambda (_session) proc)))
          (puthash (buffer-name buffer) 'fake-session sessions)
          (cl-progv '(monet--sessions) (list sessions)
            (with-current-buffer buffer
              (agent-claude--adopt-existing-monet-session)))
          (should (memq proc agent-claude--monet-owned-servers)))
      (when (process-live-p proc) (delete-process proc))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest agent-claude-test-session-headers-scan-the-transcript-project ()
  "Scan the project directory named by the buffer's status file."
  (let ((scanned nil))
    (cl-letf (((symbol-function 'agent-claude--parse-status-file)
               (lambda () '(:session_id "abc"
                            :transcript_path "/tmp/proj/abc.jsonl")))
              ((symbol-function 'agent-claude-cli-scan-session-headers)
               (lambda (dir) (setq scanned dir) 'headers)))
      (should (eq (agent-claude--session-headers (current-buffer)) 'headers))
      (should (equal scanned "/tmp/proj/")))))

(ert-deftest agent-claude-test-session-headers-without-a-status-file ()
  "Return nil rather than signalling when the status file is unavailable."
  (cl-letf (((symbol-function 'agent-claude--parse-status-file)
             (lambda () nil)))
    (should-not (agent-claude--session-headers (current-buffer)))))

;; Resuming an id the CLI never wrote a transcript for fails at once.
(ert-deftest agent-claude-test-resumable-p-looks-in-the-account-projects ()
  "A session id is resumable when the account holds its transcript."
  (let ((home (make-temp-file "agent-claude-home" t)))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-claude--account-config-dir)
                   (lambda (account) (should (equal account "work")) home)))
          (should-not (agent-claude--resumable-p "abc-123" "work"))
          (make-directory (expand-file-name "projects/-w-proj" home) t)
          (write-region "" nil (expand-file-name "projects/-w-proj/abc-123.jsonl"
                                                 home))
          (should (agent-claude--resumable-p "abc-123" "work")))
      (delete-directory home t))))

(provide 'agent-claude-test)

;;;; Session status reported by Claude Code

(defmacro agent-claude-test--with-reported-status (entry state &rest body)
  "Run BODY in a session buffer in STATE whose config dir has result ENTRY.
ENTRY is stored for the config directory /cfg/ unless it is nil.  The
session id is \"s1\".  Queries are recorded in `queries' instead of run:
the directory for an immediate one, (scheduled DIR) for a scheduled one."
  (declare (indent 2) (debug t))
  `(let ((agent-claude--agents-status (make-hash-table :test #'equal))
         (queries nil))
     (when ,entry (puthash "/cfg/" ,entry agent-claude--agents-status))
     (cl-letf (((symbol-function 'agent-claude--session-id) (lambda (_) "s1"))
               ((symbol-function 'agent-claude--session-config-dir)
                (lambda (_) "/cfg/"))
               ((symbol-function 'agent-claude--query-agents-status)
                (lambda (dir) (push dir queries)))
               ((symbol-function 'agent-claude--schedule-agents-query)
                (lambda (dir) (push (list 'scheduled dir) queries)))
               ((symbol-function 'agent-session-snoozed-p) #'ignore))
       (with-temp-buffer
         (setq agent--session-state ,state)
         ,@body))))

(defun agent-claude-test--result (status &optional started)
  "Return a current result listing session s1 with STATUS.
STARTED defaults to now; STATUS nil leaves s1 out."
  (let ((sessions (make-hash-table :test #'equal)))
    (when status (puthash "s1" (list :status status) sessions))
    (list :started (or started (float-time)) :sessions sessions)))

(ert-deftest agent-claude-test-reported-idle-means-a-current-idle-reading ()
  "Only a current reading of idle counts, not waiting, busy or a stale one."
  (agent-claude-test--with-reported-status
      (agent-claude-test--result "idle") 'busy
    (should (agent-claude--reported-idle-p (current-buffer)))
    (setq agent-claude--status-event-at (+ (float-time) 60))
    (should-not (agent-claude--reported-idle-p (current-buffer))))
  (dolist (status '("waiting" "busy" nil))
    (agent-claude-test--with-reported-status
        (agent-claude-test--result status) 'busy
      (should-not (agent-claude--reported-idle-p (current-buffer)))))
  (agent-claude-test--with-reported-status nil 'busy
    (should-not (agent-claude--reported-idle-p (current-buffer)))))

(ert-deftest agent-claude-test-parse-agents-json-keeps-interactive ()
  "Only interactive sessions are kept, keyed by session id."
  (let ((table (agent-claude--parse-agents-json
                "[{\"kind\":\"background\",\"sessionId\":\"b1\",\"state\":\"blocked\"},
                  {\"kind\":\"interactive\",\"sessionId\":\"i1\",\"status\":\"waiting\",
                   \"waitingFor\":\"permission prompt\"}]")))
    (should (equal (hash-table-keys table) '("i1")))
    (should (equal (gethash "i1" table)
                   '(:status "waiting" :waiting-for "permission prompt")))))

(ert-deftest agent-claude-test-reported-idle-shows-waiting ()
  "Claude Code's idle wins over a state machine stuck at busy."
  (agent-claude-test--with-reported-status (agent-claude-test--result "idle") 'busy
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'waiting))))

(ert-deftest agent-claude-test-reported-waiting-shows-waiting ()
  "A session waiting on a permission prompt shows waiting."
  (agent-claude-test--with-reported-status (agent-claude-test--result "waiting") 'busy
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'waiting))))

(ert-deftest agent-claude-test-reported-busy-after-turn-shows-background ()
  "Busy after the turn ended is background work, whatever hooks counted."
  (agent-claude-test--with-reported-status (agent-claude-test--result "busy")
      'awaiting-input
    (cl-letf (((symbol-function 'agent-claude--has-background-tasks-p) #'ignore))
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'background-waiting)))))

(ert-deftest agent-claude-test-reported-idle-ignores-hook-task-list ()
  "Idle shows waiting even when the hook task list reports work."
  (agent-claude-test--with-reported-status (agent-claude-test--result "idle")
      'awaiting-input
    (cl-letf (((symbol-function 'agent-claude--has-background-tasks-p)
               (lambda (_) t)))
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'waiting)))))

(ert-deftest agent-claude-test-reported-busy-during-turn-shows-busy ()
  "Busy during a turn shows busy."
  (agent-claude-test--with-reported-status (agent-claude-test--result "busy") 'busy
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'busy))))

(ert-deftest agent-claude-test-result-older-than-event-defers-to-hooks ()
  "A result from before the latest hook event does not decide waiting."
  (agent-claude-test--with-reported-status
      (agent-claude-test--result "idle" (- (float-time) 5)) 'busy
    (setq agent-claude--status-event-at (float-time))
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'busy))
    (setq agent--session-state 'awaiting-input)
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'waiting))))

(ert-deftest agent-claude-test-submit-after-idle-result-shows-busy ()
  "A prompt sent from Emacs is not shown waiting from the previous turn's idle.
No hook reaches Emacs for such a turn's start: the state hook drops
activity events while the state file already reads busy."
  (dolist (event '(submit user-submit))
    (agent-claude-test--with-reported-status
        (agent-claude-test--result "idle" (- (float-time) 1)) 'awaiting-input
      (cl-letf (((symbol-function 'claude-code--buffer-p) (lambda (_) t)))
        (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                    'waiting))
        (setq queries nil)
        (agent-session-event (current-buffer) event)
        (should (eq agent--session-state 'busy))
        (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                    'busy))
        (should (member '(scheduled "/cfg/") queries))))))

(ert-deftest agent-claude-test-submit-while-busy-still-invalidates-result ()
  "A submit that changes no state still stops an older idle result deciding."
  (agent-claude-test--with-reported-status
      (agent-claude-test--result "idle" (- (float-time) 1)) 'busy
    (cl-letf (((symbol-function 'claude-code--buffer-p) (lambda (_) t)))
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'waiting))
      (agent-session-event (current-buffer) 'submit)
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'busy)))))

(ert-deftest agent-claude-test-session-event-ignores-other-backends ()
  "A session event in a buffer that is not a Claude session queries nothing."
  (agent-claude-test--with-reported-status nil 'busy
    (cl-letf (((symbol-function 'claude-code--buffer-p) #'ignore))
      (agent-claude--refresh-status-on-session-event (current-buffer) 'submit)
      (should-not queries)
      (should (= agent-claude--status-event-at 0)))))

(ert-deftest agent-claude-test-status-unknown-cases ()
  "No result, a failed query, or a current result without the session is unknown."
  (agent-claude-test--with-reported-status nil 'awaiting-input
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'unknown))
    (should (equal (delete-dups queries) '("/cfg/"))))
  (agent-claude-test--with-reported-status
      (list :started (float-time) :error "boom") 'awaiting-input
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'unknown)))
  (agent-claude-test--with-reported-status (agent-claude-test--result nil)
      'awaiting-input
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'unknown))))

(ert-deftest agent-claude-test-absent-from-older-result-is-not-unknown ()
  "A session missing from a result older than its latest event is not unknown."
  (agent-claude-test--with-reported-status
      (agent-claude-test--result nil (- (float-time) 5)) 'awaiting-input
    (setq agent-claude--status-event-at (float-time))
    (cl-letf (((symbol-function 'agent-claude--has-background-tasks-p) #'ignore))
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'waiting)))))

(ert-deftest agent-claude-test-stale-result-requests-a-query ()
  "Reading a result older than the maximum age queries again; a fresh one does not."
  (agent-claude-test--with-reported-status (agent-claude-test--result "idle") 'busy
    (agent-session-display-state (current-buffer) 'claude-code)
    (should-not queries))
  (agent-claude-test--with-reported-status
      (agent-claude-test--result
       "idle" (- (float-time) agent-claude-agents-status-max-age 1))
      'busy
    (agent-session-display-state (current-buffer) 'claude-code)
    (should queries)
    (should (equal (delete-dups queries) '("/cfg/")))))

(ert-deftest agent-claude-test-hook-traffic-refreshes-without-staling ()
  "Hook traffic queries when there is no recent result, and stales nothing."
  (agent-claude-test--with-reported-status nil 'busy
    (should-not (agent-claude--refresh-status-on-event
                 (list :buffer-name (buffer-name (current-buffer)))))
    (should (= agent-claude--status-event-at 0))
    (should (equal queries '("/cfg/"))))
  (agent-claude-test--with-reported-status
      (agent-claude-test--result
       "idle" (- (float-time) agent-claude-agents-status-min-interval 1))
      'busy
    (agent-claude--refresh-status-on-event
     (list :buffer-name (buffer-name (current-buffer))))
    (should (equal queries '("/cfg/")))))

(ert-deftest agent-claude-test-hook-traffic-respects-minimum-interval ()
  "Hook traffic starts no query while the last one is recent or one is pending."
  (agent-claude-test--with-reported-status (agent-claude-test--result "idle") 'busy
    (agent-claude--refresh-status-on-event
     (list :buffer-name (buffer-name (current-buffer))))
    (should-not queries))
  (agent-claude-test--with-reported-status nil 'busy
    (let ((agent-claude--agents-timers (make-hash-table :test #'equal)))
      (puthash "/cfg/" (run-at-time 60 nil #'ignore) agent-claude--agents-timers)
      (agent-claude--refresh-status-on-event
       (list :buffer-name (buffer-name (current-buffer))))
      (should-not queries)
      ;; A timer that fired but died before its function ran blocks nothing.
      (cancel-timer (gethash "/cfg/" agent-claude--agents-timers))
      (agent-claude--refresh-status-on-event
       (list :buffer-name (buffer-name (current-buffer))))
      (should (equal queries '("/cfg/"))))))

(ert-deftest agent-claude-test-result-needs-settle-time-after-event ()
  "A result read sooner than the settle time after an event is not current.
Claude Code still reports idle at the instant a prompt is sent."
  (let ((event (- (float-time) 10)))
    (agent-claude-test--with-reported-status
        (agent-claude-test--result
         "idle" (+ event (/ agent-claude-status-settle-time 2.0)))
        'busy
      (setq agent-claude--status-event-at event)
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'busy)))
    (agent-claude-test--with-reported-status
        (agent-claude-test--result
         "idle" (+ event agent-claude-status-settle-time 0.1))
        'busy
      (setq agent-claude--status-event-at event)
      (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                  'waiting)))))

(ert-deftest agent-claude-test-scheduled-query-runs-once-after-settle ()
  "Scheduling twice runs one query, after the settle time."
  (let ((agent-claude--agents-timers (make-hash-table :test #'equal))
        (agent-claude-status-settle-time 0.05)
        (started nil))
    (cl-letf (((symbol-function 'agent-claude--query-agents-status)
               (lambda (dir) (push dir started))))
      (agent-claude--schedule-agents-query "/cfg/")
      (agent-claude--schedule-agents-query "/cfg/")
      (should-not started)
      ;; In short waits, not one: once a repeating timer has run during a
      ;; wait, Emacs runs no later timer until the wait ends, and the
      ;; package keeps two repeating timers running.
      (dotimes (_ 20)
        (sleep-for 0.02))
      (should (equal started '("/cfg/")))
      (should-not (gethash "/cfg/" agent-claude--agents-timers)))))

(defun agent-claude-test--run-query (command)
  "Run a real query with COMMAND for /cfg/ and return the stored result."
  (let ((agent-claude--agents-status (make-hash-table :test #'equal))
        (agent-claude--agents-queries (make-hash-table :test #'equal))
        (agent-claude--agents-rerun (make-hash-table :test #'equal))
        (agent-claude-agents-command command))
    (cl-letf (((symbol-function 'claude-code--find-all-claude-buffers) #'ignore)
              ((symbol-function 'display-warning) #'ignore))
      (agent-claude--query-agents-status "/cfg/")
      ;; Waiting on the query's process would return at once after it
      ;; exits, without running sentinels, so the result could never land.
      (with-timeout (10 (ert-fail "The query never finished"))
        (while (gethash "/cfg/" agent-claude--agents-queries)
          (accept-process-output nil 0.1)))
      (gethash "/cfg/" agent-claude--agents-status))))

(ert-deftest agent-claude-test-query-reads-stdout-only ()
  "The query parses stdout and ignores warnings Claude Code prints on stderr."
  (let ((result (agent-claude-test--run-query
                 '("sh" "-c" "echo 'a settings warning' >&2; printf '[{\"kind\":\"interactive\",\"sessionId\":\"s1\",\"status\":\"busy\"}]'"))))
    (should-not (plist-get result :error))
    (should (equal (gethash "s1" (plist-get result :sessions))
                   '(:status "busy" :waiting-for nil)))))

(ert-deftest agent-claude-test-query-failure-is-an-error-result ()
  "A failing command stores an error, which shows sessions as unknown."
  (let ((result (agent-claude-test--run-query '("sh" "-c" "exit 3"))))
    (should (string-match-p "status 3" (plist-get result :error)))))

(ert-deftest agent-claude-test-query-passes-config-dir ()
  "The query runs with CLAUDE_CONFIG_DIR set to the config directory."
  (let ((result (agent-claude-test--run-query
                 '("sh" "-c" "printf '[{\"kind\":\"interactive\",\"sessionId\":\"%s\",\"status\":\"idle\"}]' \"$CLAUDE_CONFIG_DIR\""))))
    (should (gethash "/cfg" (plist-get result :sessions)))))

(ert-deftest agent-claude-test-disagreement-logged-once-per-change ()
  "A difference from the hooks is logged once, and again only when it changes."
  (agent-claude-test--with-reported-status (agent-claude-test--result "idle")
      'awaiting-input
    (let ((buffer (current-buffer)) (logged nil))
      (cl-letf (((symbol-function 'claude-code--find-all-claude-buffers)
                 (lambda () (list buffer)))
                ((symbol-function 'agent-claude--has-background-tasks-p)
                 (lambda (_) t))
                ((symbol-function 'message)
                 (lambda (&rest args)
                   (push (cons inhibit-message (apply #'format args)) logged))))
        (agent-claude--log-status-disagreements "/cfg/")
        (agent-claude--log-status-disagreements "/cfg/")
        (should (= (length logged) 1))
        (should (car (car logged)))
        (should (string-match-p "reports waiting, hooks alone say background-waiting"
                                (cdr (car logged))))))))

(ert-deftest agent-claude-test-query-finishes-outside-its-sentinel ()
  "The sentinel only schedules finishing, so finishing never nests in it.
Finishing kills buffers, which runs other processes' sentinels; inside a
sentinel those nested without bound and froze Emacs."
  (let ((agent-claude--agents-status (make-hash-table :test #'equal))
        (agent-claude--agents-queries (make-hash-table :test #'equal))
        (agent-claude--agents-rerun (make-hash-table :test #'equal))
        (agent-claude-agents-command '("true"))
        (finished nil))
    (cl-letf (((symbol-function 'agent-claude--finish-agents-query)
               (lambda (&rest args) (push args finished))))
      (agent-claude--query-agents-status "/cfg/")
      (let* ((process (gethash "/cfg/" agent-claude--agents-queries))
             (sentinel (process-sentinel process)))
        (set-process-sentinel process #'ignore)
        (while (process-live-p process)
          (accept-process-output process 0.05))
        (funcall sentinel process "finished\n")
        (should-not finished)
        (sleep-for 0.1)
        (should (= (length finished) 1))
        (kill-buffer (process-get process :stderr))
        (kill-buffer (process-buffer process))))))

(defun agent-claude-test--register-query (command age)
  "Register a query for /cfg/ running COMMAND that began AGE seconds ago.
Nothing collects its result.  Return its process."
  (let* ((stderr (generate-new-buffer " *claude-agents-stderr*" t))
         (process (make-process
                   :name "claude-agents" :command command :noquery t
                   :buffer (generate-new-buffer " *claude-agents*" t)
                   :stderr stderr :connection-type 'pipe
                   :sentinel #'ignore)))
    (process-put process :stderr stderr)
    (process-put process :started (- (float-time) age))
    (puthash "/cfg/" process agent-claude--agents-queries)
    process))

(defun agent-claude-test--wait-until (predicate)
  "Let processes and timers run until PREDICATE returns non-nil."
  (with-timeout (10 (ert-fail "The condition never held"))
    (while (not (funcall predicate))
      (accept-process-output nil 0.05))))

(ert-deftest agent-claude-test-exited-unfinished-query-blocks-another ()
  "A query that exited but whose result is not stored yet queues a rerun."
  (let ((process (agent-claude-test--register-query '("true") 0)))
    (agent-claude-test--wait-until (lambda () (not (process-live-p process))))
    (cl-letf (((symbol-function 'agent-claude--start-agents-query)
               (lambda (&rest _) (error "Started a duplicate query"))))
      (agent-claude--query-agents-status "/cfg/"))
    (should (eq (gethash "/cfg/" agent-claude--agents-queries) process))
    (should (gethash "/cfg/" agent-claude--agents-rerun))
    (agent-claude--release-agents-query process)))

(ert-deftest agent-claude-test-overdue-query-is-replaced ()
  "A query whose result was lost, or that hangs, gives way to a new one."
  (dolist (command '(("true") ("sleep" "60")))
    (let ((old (agent-claude-test--register-query
                command (1+ agent-claude-agents-query-timeout)))
          (agent-claude-agents-command '("echo" "[]")))
      (when (equal command '("true"))
        (agent-claude-test--wait-until (lambda () (not (process-live-p old)))))
      (cl-letf (((symbol-function 'claude-code--find-all-claude-buffers)
                 #'ignore))
        (agent-claude--query-agents-status "/cfg/")
        (agent-claude-test--wait-until
         (lambda () (gethash "/cfg/" agent-claude--agents-status))))
      (should-not (plist-get (gethash "/cfg/" agent-claude--agents-status)
                             :error))
      (should-not (gethash "/cfg/" agent-claude--agents-queries))
      (should-not (gethash "/cfg/" agent-claude--agents-awaited))
      (agent-claude-test--wait-until (lambda () (not (process-live-p old))))
      (should-not (buffer-live-p (process-buffer old)))
      (should-not (buffer-live-p (process-get old :stderr)))
      (clrhash agent-claude--agents-status))))

(ert-deftest agent-claude-test-recovers-when-finishing-exceeds-lisp-depth ()
  "Status refreshes again after the timer that collects a result dies.
On 2026-12-06 it ran with `max-lisp-eval-depth' used up, and no query
for the account ever ran again."
  (let ((agent-claude-agents-command '("echo" "[]"))
        (agent-claude-agents-query-timeout 0.5)
        (finish (symbol-function 'agent-claude--finish-agents-query))
        (died nil))
    (cl-letf (((symbol-function 'claude-code--find-all-claude-buffers) #'ignore)
              ((symbol-function 'agent-claude--finish-agents-query)
               (lambda (&rest args)
                 (if died
                     (apply finish args)
                   (setq died t)
                   (let ((debug-on-error nil))
                     (signal 'excessive-lisp-nesting '(1601)))))))
      (agent-claude--query-agents-status "/cfg/")
      (agent-claude-test--wait-until (lambda () died))
      (should (gethash "/cfg/" agent-claude--agents-queries))
      (sleep-for 0.6)
      (should (agent-claude--agents-result-overdue-p "/cfg/"))
      (agent-claude--query-agents-status "/cfg/")
      (agent-claude-test--wait-until
       (lambda () (gethash "/cfg/" agent-claude--agents-status)))
      (should-not (agent-claude--agents-result-overdue-p "/cfg/")))))

(ert-deftest agent-claude-test-discarded-query-cannot-finish ()
  "A discarded query that finishes late leaves its successor alone."
  (let ((old (agent-claude-test--register-query '("true") 0))
        (new (agent-claude-test--register-query '("true") 0)))
    (agent-claude--finish-agents-query old "/cfg/" 1.0)
    (should (eq (gethash "/cfg/" agent-claude--agents-queries) new))
    (should-not (gethash "/cfg/" agent-claude--agents-status))
    (mapc #'agent-claude--release-agents-query (list old new))))

(ert-deftest agent-claude-test-overdue-result-shows-unknown ()
  "A session shows unknown once a requested result is overdue, not before.
This holds also for a reading no later session event has made stale."
  (agent-claude-test--with-reported-status (agent-claude-test--result "idle")
      'awaiting-input
    (puthash "/cfg/" (- (float-time) (/ agent-claude-agents-query-timeout 2.0))
             agent-claude--agents-awaited)
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'waiting))
    (puthash "/cfg/" (- (float-time) agent-claude-agents-query-timeout 1)
             agent-claude--agents-awaited)
    (should (eq (agent-session-display-state (current-buffer) 'claude-code)
                'unknown))))

(ert-deftest agent-claude-test-query-that-cannot-start-is-an-error-result ()
  "A query whose process cannot start stores an error and leaks no buffers."
  (let* ((count (lambda ()
                  (seq-count (lambda (b)
                               (string-prefix-p " *claude-agents"
                                                (buffer-name b)))
                             (buffer-list))))
         (before (funcall count))
         (result (agent-claude-test--run-query
                  '("/nonexistent/agent-claude-test-command"))))
    (should (plist-get result :error))
    (should (= (funcall count) before))))

;;;; Session transcript

(defmacro agent-claude-test--with-transcripts (config &rest body)
  "Run BODY in a session buffer with CONFIG bound to a config directory."
  (declare (indent 1))
  `(let ((,config (file-name-as-directory
                   (make-temp-file "agent-claude-config-" t))))
     (unwind-protect
         (with-temp-buffer
           (cl-letf (((symbol-function 'agent-claude--session-config-dir)
                      (lambda (_) ,config)))
             ,@body))
       (delete-directory ,config t))))

(defun agent-claude-test--write-transcript (config project id)
  "Write a one-line transcript for ID under PROJECT in CONFIG; return its path."
  (let* ((directory (expand-file-name (concat "projects/" project) config))
         (file (expand-file-name (concat id ".jsonl") directory)))
    (make-directory directory t)
    (with-temp-file file
      (insert "{\"type\":\"user\",\"message\":{\"content\":\"hello\"}}\n"))
    file))

(ert-deftest agent-claude-test-session-transcript-uses-session-directory ()
  "The transcript is looked for first where the session's directory says."
  (agent-claude-test--with-transcripts config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "abc-123"
                                      :directory "/some/project/"))
    (agent-claude-test--write-transcript config "-other" "abc-123")
    (let ((expected (agent-claude-test--write-transcript
                     config "-some-project" "abc-123")))
      (should (equal (agent-claude--session-transcript (current-buffer))
                     expected)))))

(ert-deftest agent-claude-test-session-transcript-searches-account-projects ()
  "A transcript under another project of the account is still found."
  (agent-claude-test--with-transcripts config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "abc-123"
                                      :directory "/some/project/"))
    (let ((expected (agent-claude-test--write-transcript
                     config "-other" "abc-123")))
      (should (equal (agent-claude--session-transcript (current-buffer))
                     expected)))))

(ert-deftest agent-claude-test-session-transcript-refuses-odd-ids ()
  "An id that could name another file finds nothing."
  (agent-claude-test--with-transcripts config
    (agent-claude-test--write-transcript config "-p" "secret")
    (dolist (id '("../-p/secret" "*" "sec*" "a/b" ""))
      (setq-local agent--session
                  (agent-session-create :backend 'claude-code :id id
                                        :directory "/p/"))
      (should-not (agent-claude--session-transcript (current-buffer))))))

(ert-deftest agent-claude-test-session-history-nil-without-a-transcript ()
  "No id, or no file yet, means no history rather than an error."
  (agent-claude-test--with-transcripts _config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :directory "/p/"))
    (should-not (agent-claude--session-history (current-buffer) 1000))
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "unwritten"
                                      :directory "/p/"))
    (should-not (agent-claude--session-history (current-buffer) 1000))))

(ert-deftest agent-claude-test-session-history-lost-without-a-status-link ()
  "A running session with neither an id nor a status UUID has lost its transcript.
With the UUID it is only waiting for its first status poll."
  (agent-claude-test--with-transcripts _config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :directory "/p/"))
    (cl-letf (((symbol-function 'get-buffer-process) (lambda (_) 'proc))
              ((symbol-function 'process-live-p) (lambda (p) (eq p 'proc))))
      (should (stringp (plist-get (agent-claude--session-history
                                   (current-buffer) 1000)
                                  :lost)))
      (setq-local agent-claude--status-uuid "uuid")
      (should-not (agent-claude--session-history (current-buffer) 1000)))))

(ert-deftest agent-claude-test-session-history-reads-the-transcript ()
  "The backend reads the conversation from the session's transcript."
  (agent-claude-test--with-transcripts config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "abc-123"
                                      :directory "/p/"))
    (agent-claude-test--write-transcript config "-p" "abc-123")
    (let ((history (agent-claude--session-history (current-buffer) 1000)))
      (should (equal (plist-get (car (plist-get history :messages)) :text)
                     "hello")))
    (should (eq (agent-backend-session-history (agent-backend 'claude-code))
                #'agent-claude--session-history))))

(ert-deftest agent-claude-test-reply-status-reads-the-transcript ()
  "A Claude session's last reply and its status line come from its transcript."
  (agent-claude-test--with-transcripts config
    (setq-local agent--backend 'claude-code)
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "abc-123"
                                      :directory "/p/"))
    (let ((file (agent-claude-test--write-transcript config "-p" "abc-123")))
      (should-not (agent-session-reply-status (current-buffer)))
      (with-temp-buffer
        (insert (json-serialize
                 (list :type "assistant" :timestamp "2026-11-15T12:00:00Z"
                       :message (list :role "assistant"
                                      :content (vector
                                                (list :type "text"
                                                      :text "Merged.\n\nStatus: waiting on you: push it")))))
                "\n"
                (json-serialize
                 (list :type "assistant"
                       :message (list :role "assistant"
                                      :content (vector
                                                (list :type "tool_use"
                                                      :name "Bash")))))
                "\n")
        (append-to-file (point-min) (point-max) file)))
    (should (equal (agent-session-last-reply (current-buffer))
                   (list :text "Merged.\n\nStatus: waiting on you: push it"
                         :timestamp "2026-11-15T12:00:00Z")))
    (should (equal (agent-session-reply-status (current-buffer))
                   (list :status 'waiting :detail "push it"
                         :line "Status: waiting on you: push it")))))

(defun agent-claude-test--show-screen (&rest lines)
  "Replace the current buffer's text with LINES, `rule' being a full rule."
  (erase-buffer)
  (dolist (line lines)
    (insert (if (eq line 'rule) (make-string 40 ?─) line) "\n")))

(ert-deftest agent-claude-test-input-state-ignores-a-gray-suggestion ()
  "A suggestion drawn gray, as on a light theme, is not unsent text.
Claude Code 2.1.350 draws it so.  Typed text has the default color, and a
typed command a hue."
  (with-temp-buffer
    (setq-local agent--backend 'claude-code)
    (cl-flet ((input (&rest face)
                (agent-claude-test--show-screen
                 "⏺ Done." "" 'rule
                 (concat "❯\u00a0" (propertize "/effort" 'face face))
                 'rule "  ⏵⏵ auto mode on")
                (plist-get (agent-claude--input-state (current-buffer)) :input)))
      (dolist (gray '("#585858" "#5f5f5f" "gray30"))
        (should-not (input :foreground gray :inherit '(eat-term-font-0))))
      (dolist (color '("#5F5FFF" "black" "white" nil))
        (should (equal (input :foreground color :inherit '(eat-term-font-0))
                       "/effort"))))))

(ert-deftest agent-claude-test-set-draft-aside ()
  "A draft is stashed with C-s, unless another is already in the stash."
  (with-temp-buffer
    (setq-local agent--backend 'claude-code)
    (let ((agent-claude--stash-wait 0) (buffer (current-buffer)) (works t) sent)
      (cl-letf (((symbol-function 'claude-code--term-send-string)
                 (lambda (_ string)
                   (push string sent)
                   (when works
                     (agent-claude-test--show-screen
                      "                draft stashed" 'rule "❯" 'rule "  m")))))
        (agent-claude-test--show-screen
         'rule "❯\u00a0half a thought" 'rule "  m")
        (should (eq (agent-claude--set-draft-aside buffer) t))
        (should (equal sent '("\C-s")))
        (should (equal (agent-claude--take-draft-aside buffer) "half a thought"))
        (should-not (agent-claude--take-draft-aside buffer))
        (setq sent nil)
        (agent-claude-test--show-screen
         "                draft stashed" 'rule "❯\u00a0another" 'rule "  m")
        (should (stringp (agent-claude--set-draft-aside buffer)))
        (should-not sent)
        (agent-claude-test--show-screen
         "          ctrl+y to paste deleted text · draft stashed"
         'rule "❯\u00a0another" 'rule "  m")
        (should (stringp (agent-claude--set-draft-aside buffer)))
        (should-not sent)
        (agent-claude-test--show-screen
         "⏺ The screen said draft stashed" 'rule "❯\u00a0another" 'rule "  m")
        (should (eq (agent-claude--set-draft-aside buffer) t))
        (agent-claude--take-draft-aside buffer)
        (setq works nil)
        (agent-claude-test--show-screen
         'rule "❯\u00a0half a thought" 'rule "  m")
        (should (stringp (agent-claude--set-draft-aside buffer)))
        (should-not (agent-claude--take-draft-aside buffer))))
    (setq-local agent--backend 'codex)
    (should-not (agent-claude--set-draft-aside (current-buffer)))))

(ert-deftest agent-claude-test-a-restored-draft-is-not-the-text-submitted ()
  "Return is not sent again for a text that the draft back in the box contains."
  (with-temp-buffer
    (setq-local agent--backend 'claude-code)
    (let ((buffer (current-buffer)))
      (agent-claude-test--show-screen 'rule "❯\u00a0ok, half a thought" 'rule "  m")
      (should-not (agent-claude--prompt-pending-p "ok" buffer))
      (should-not (agent-claude--prompt-pending-p "ok" buffer "ok, half a thought"))
      (agent-claude-test--show-screen 'rule "❯\u00a0ok" 'rule "  m")
      (should (agent-claude--prompt-pending-p "ok" buffer "ok, half a thought"))
      (should-not (agent-claude--prompt-pending-p "ok" buffer "ok")))))

(ert-deftest agent-claude-test-prompt-pending-in-a-wrapped-prompt ()
  "A long text left in the prompt is recognized across the terminal's wraps."
  (with-temp-buffer
    (setq-local agent--backend 'claude-code)
    (let ((text "please write the tests for the parser and then update the manual"))
      (agent-claude-test--show-screen
       'rule "❯\u00a0please write the tests for the parser"
       "  and then update the manual" 'rule "  m")
      (should (agent-claude--prompt-pending-p text (current-buffer)))
      (should (agent-claude--prompt-pending-p (concat text " as well")
                                              (current-buffer)))
      (agent-claude-test--show-screen 'rule "❯" 'rule "  m")
      (should-not (agent-claude--prompt-pending-p text (current-buffer))))))

(ert-deftest agent-claude-test-input-state-reads-the-screen ()
  "A Claude session's input box is read from its screen.
A suggested prompt drawn faint in an empty box is not unsent text."
  (with-temp-buffer
    (setq-local agent--backend 'claude-code)
    (let ((faint '(:foreground "#8a8a8a"
                   :inherit (eat-term-faint eat-term-font-0))))
      (agent-claude-test--show-screen
       "⏺ Done." "" "✻ Worked for 3s" 'rule
       (concat "❯ " (propertize "continue with the tests" 'face faint))
       'rule "  ⏵⏵ auto mode on")
      (should (equal (agent-claude--input-state (current-buffer))
                     '(:box t :input nil :dialog nil)))
      (should-not (agent-send-refusal (current-buffer)))
      (agent-claude-test--show-screen
       "⏺ Done." "" 'rule "❯ half a thought" 'rule "  ⏵⏵ auto mode on")
      (should (equal (agent-send-refusal (current-buffer))
                     "input box holds unsent text"))
      (agent-claude-test--show-screen
       "⏺ Bash(make clean)" 'rule " Do you want to proceed?"
       " ❯ 1. Yes" "   2. No" "" " Esc to cancel")
      (should (equal (agent-send-refusal (current-buffer)) "a dialog is open"))
      (agent-claude-test--show-screen "Resuming the conversation")
      (should (equal (agent-send-refusal (current-buffer))
                     "the input box is not showing")))))

(ert-deftest agent-claude-test-input-state-leaves-other-buffers ()
  "The Claude input-state function answers only for Claude sessions."
  (with-temp-buffer
    (setq-local agent--backend 'codex)
    (should-not (agent-claude--input-state (current-buffer))))
  (should (memq #'agent-claude--input-state
                agent-session-input-state-functions)))

(ert-deftest agent-claude-test-session-history-names-the-session ()
  "The result names the session, so a reader sees a change of transcript."
  (agent-claude-test--with-transcripts config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "abc-123"
                                      :directory "/p/"))
    (agent-claude-test--write-transcript config "-p" "abc-123")
    (should (equal (plist-get (agent-claude--session-history
                               (current-buffer) 1000)
                              :session)
                   "abc-123"))))

(ert-deftest agent-claude-test-searched-transcript-is-remembered ()
  "A search result is reused for that session id while the file exists."
  (agent-claude-test--with-transcripts config
    (setq-local agent--session
                (agent-session-create :backend 'claude-code :id "abc-123"
                                      :directory "/p/"))
    (let ((file (agent-claude-test--write-transcript config "-other" "abc-123"))
          (searches 0)
          (original (symbol-function 'agent-claude-cli--session-file)))
      (cl-letf (((symbol-function 'agent-claude-cli--session-file)
                 (lambda (&rest args)
                   (setq searches (1+ searches))
                   (apply original args))))
        (should (equal (agent-claude--session-transcript (current-buffer)) file))
        (should (equal (agent-claude--session-transcript (current-buffer)) file))
        (should (= searches 1))
        (delete-file file)
        (should-not (agent-claude--session-transcript (current-buffer)))
        (should (= searches 2))))))

(ert-deftest agent-claude-test-interrupt-sends-escape-in-session ()
  "The backend's interrupt runs `claude-code-send-escape' in the session."
  (should (eq (agent-backend-interrupt (agent-backend 'claude-code))
              #'agent-claude--interrupt))
  (with-temp-buffer
    (let ((buffer (current-buffer)) called-in)
      (with-temp-buffer
        (cl-letf (((symbol-function 'claude-code-send-escape)
                   (lambda () (setq called-in (current-buffer)))))
          (agent-claude--interrupt buffer)))
      (should (eq called-in buffer)))))

;;;; Exiting a background session

(defun agent-claude-test--exit-background (attach-id stop-ok)
  "Run `agent-claude--exit-background' on a test buffer.
ATTACH-ID is what the background query returns; STOP-OK is whether
`claude stop' succeeds.  Return (RESULT STOPPED KILLED)."
  (let ((buffer (generate-new-buffer " *claude-test-exit*"))
        stopped killed result)
    (unwind-protect
        (cl-letf (((symbol-function 'agent--detect-backend)
                   (lambda (_buffer) 'claude-code))
                  ((symbol-function 'agent-claude--session-identity)
                   (lambda (_buffer) "abc-full"))
                  ((symbol-function 'agent-claude--background-attach-id)
                   (lambda (session-id _dir)
                     (and (equal session-id "abc-full") attach-id)))
                  ((symbol-function 'agent-claude--stop-background)
                   (lambda (id _dir) (setq stopped id) stop-ok))
                  ((symbol-function 'agent--force-kill-buffer)
                   (lambda (b) (setq killed b))))
          (setq result (agent-claude--exit-background buffer))
          (list result stopped (eq killed buffer)))
      (kill-buffer buffer))))

(ert-deftest agent-claude-test-exit-background-stops-and-kills ()
  "Stop a background session with `claude stop' and kill its buffer."
  (should (equal (agent-claude-test--exit-background "abc" t)
                 '(t "abc" t))))

(ert-deftest agent-claude-test-exit-background-leaves-foreground ()
  "Leave a session that is not in the background to `/exit'."
  (should (equal (agent-claude-test--exit-background nil t)
                 '(nil nil nil))))

(ert-deftest agent-claude-test-exit-background-failed-stop ()
  "Fall back to `/exit' when `claude stop' fails, without killing."
  (let ((inhibit-message t))
    (should (equal (agent-claude-test--exit-background "abc" nil)
                   '(nil "abc" nil)))))

(ert-deftest agent-claude-test-exit-session-prefers-backend-exit ()
  "Submit no `/exit' when the backend's `:exit' ended the session."
  (let (submitted)
    (cl-letf (((symbol-function 'agent--session-unstarted-p) #'ignore)
              ((symbol-function 'agent--backend-exit) (lambda (_b) t))
              ((symbol-function 'agent-submit)
               (lambda (text _b) (setq submitted text))))
      (agent--exit-session (current-buffer))
      (should-not submitted))
    (cl-letf (((symbol-function 'agent--session-unstarted-p) #'ignore)
              ((symbol-function 'agent--backend-exit) #'ignore)
              ((symbol-function 'agent-submit)
               (lambda (text _b) (setq submitted text))))
      (agent--exit-session (current-buffer))
      (should (equal submitted "/exit")))))

(ert-deftest agent-claude-test-registers-exit-function ()
  "Register the background-session exit for Claude Code."
  (should (memq #'agent-claude--exit-background
                agent-exit-session-functions)))

(ert-deftest agent-claude-test-exit-background-ignores-other-backends ()
  "Leave a session of another backend alone."
  (cl-letf (((symbol-function 'agent--detect-backend)
             (lambda (_buffer) 'codex))
            ((symbol-function 'agent-claude--session-identity)
             (lambda (_buffer) (error "Should not be called"))))
    (should-not (agent-claude--exit-background (current-buffer)))))

;;;; Account settings

(defun agent-claude-test--write-json (file object)
  "Write OBJECT, an alist, as JSON to FILE."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (insert (json-encode object))))

(defun agent-claude-test--settings (home)
  "Return HOME's `settings.json' as an alist."
  (json-read-file (expand-file-name "settings.json" home)))

(defun agent-claude-test--touch-later (file)
  "Give FILE a modification time later than any written so far."
  (set-file-times file (time-add nil 5)))

(defmacro agent-claude-test--with-settings-homes (bindings &rest body)
  "Run BODY with BINDINGS of temporary canonical and account homes.
BINDINGS is (ROOT CANONICAL HOME...); each is bound to a directory."
  (declare (indent 1))
  (let ((root (car bindings)))
    `(let* ((,root (file-name-as-directory (make-temp-file "agent-settings" t)))
            ,@(mapcar (lambda (name)
                        `(,name (file-name-as-directory
                                 (expand-file-name ,(symbol-name name) ,root))))
                      (cdr bindings)))
       (unwind-protect
           (progn ,@body)
         (delete-directory ,root t)))))

(ert-deftest agent-claude-test-settings-seeded-from-canonical-link ()
  "A home linked to the canonical settings gets its own file with its values."
  (agent-claude-test--with-settings-homes (root canonical personal)
    (agent-claude-test--write-json (expand-file-name "settings.json" canonical)
                                   '((model . "opus") (hooks . ((a . 1)))))
    (make-directory personal t)
    (make-symbolic-link (expand-file-name "settings.json" canonical)
                        (expand-file-name "settings.json" personal))
    (agent-claude--reconcile-settings canonical (list personal))
    (should-not (file-symlink-p (expand-file-name "settings.json" personal)))
    (should (equal (agent-claude-test--settings personal)
                   '((model . "opus") (hooks . ((a . 1))))))))

(ert-deftest agent-claude-test-settings-model-stays-in-its-account ()
  "A model chosen in one account changes neither the canonical nor another."
  (agent-claude-test--with-settings-homes (root canonical personal forethought)
    (agent-claude-test--write-json (expand-file-name "settings.json" canonical)
                                   '((model . "opus") (theme . "dark")))
    (agent-claude--reconcile-settings canonical (list personal))
    (agent-claude--reconcile-settings canonical (list forethought))
    (let ((file (expand-file-name "settings.json" personal)))
      (agent-claude-test--write-json file '((model . "fable") (theme . "dark")))
      (agent-claude-test--touch-later file))
    (agent-claude--reconcile-settings canonical (list personal))
    (agent-claude--reconcile-settings canonical (list forethought))
    (should (equal (cdr (assq 'model (agent-claude-test--settings personal)))
                   "fable"))
    (should (equal (cdr (assq 'model (agent-claude-test--settings forethought)))
                   "opus"))
    (should (equal (cdr (assq 'model (agent-claude-test--settings canonical)))
                   "opus"))))

(ert-deftest agent-claude-test-settings-shared-key-reaches-every-account ()
  "A shared key changed in one account goes to the canonical file and on."
  (agent-claude-test--with-settings-homes (root canonical personal forethought)
    (agent-claude-test--write-json (expand-file-name "settings.json" canonical)
                                   '((model . "opus") (fastMode . t)))
    (agent-claude--reconcile-settings canonical (list personal))
    (agent-claude--reconcile-settings canonical (list forethought))
    (let ((file (expand-file-name "settings.json" personal)))
      (agent-claude-test--write-json file '((model . "opus") (fastMode . :json-false)))
      (agent-claude-test--touch-later file))
    (agent-claude--reconcile-settings canonical (list personal))
    (agent-claude--reconcile-settings canonical (list forethought))
    (dolist (home (list canonical personal forethought))
      (should (eq (cdr (assq 'fastMode (agent-claude-test--settings home)))
                  :json-false)))))

(ert-deftest agent-claude-test-settings-canonical-change-keeps-local-values ()
  "A canonical change reaches an account without overwriting its model."
  (agent-claude-test--with-settings-homes (root canonical personal)
    (let ((canonical-file (expand-file-name "settings.json" canonical)))
      (agent-claude-test--write-json canonical-file '((model . "opus")))
      (agent-claude--reconcile-settings canonical (list personal))
      (let ((file (expand-file-name "settings.json" personal)))
        (agent-claude-test--write-json file '((model . "fable")))
        (agent-claude-test--touch-later file))
      (agent-claude-test--write-json canonical-file
                                     '((model . "sonnet") (hooks . ((b . 2)))))
      (agent-claude--reconcile-settings canonical (list personal))
      (should (equal (agent-claude-test--settings personal)
                     '((model . "fable") (hooks . ((b . 2)))))))))

(ert-deftest agent-claude-test-settings-pool-shares-latest-choice ()
  "Accounts of one pool take the effort most recently chosen in either."
  (agent-claude-test--with-settings-homes (root canonical one two)
    (agent-claude-test--write-json
     (expand-file-name "settings.json" canonical)
     '((modelSettings . ((opus . ((effortLevel . "high")))))))
    (agent-claude--reconcile-settings canonical (list one two))
    (let ((file (expand-file-name "settings.json" two)))
      (agent-claude-test--write-json
       file '((modelSettings . ((opus . ((effortLevel . "low")))))))
      (agent-claude-test--touch-later file))
    (agent-claude--reconcile-settings canonical (list one two))
    (dolist (home (list one two))
      (should (equal (agent-claude-test--settings home)
                     '((modelSettings . ((opus . ((effortLevel . "low")))))))))))

(ert-deftest agent-claude-test-settings-unchanged-file-not-rewritten ()
  "Reconciling twice leaves a home's file untouched the second time."
  (agent-claude-test--with-settings-homes (root canonical personal)
    (agent-claude-test--write-json (expand-file-name "settings.json" canonical)
                                   '((model . "opus") (b . 1) (a . 2)))
    (agent-claude--reconcile-settings canonical (list personal))
    (let* ((file (expand-file-name "settings.json" personal))
           (before (file-attribute-inode-number (file-attributes file))))
      (agent-claude--reconcile-settings canonical (list personal))
      (should (equal (file-attribute-inode-number (file-attributes file))
                     before)))))

;;;; Accounts option

(ert-deftest agent-claude-test-accounts-type-accepts-documented-entries ()
  "Accept bare and plist account entries, and reject malformed ones."
  (let ((type (widget-convert (get 'agent-claude-accounts 'custom-type))))
    (dolist (value '(nil
                     (("work" . "~/work"))
                     (("work" :home "~/work"))
                     (("a" . "~/a") ("b" :home "~/b" :pool "p"))
                     (("a" :home "~/a" :pool "p" :chrome-profile "Work"))))
      (should (widget-apply type :match value)))
    (dolist (value '("~/work" (("work" . 1)) ((work . "~/work"))
                     (("work" :home 1)) (("work" :home "~/work" :pool 1))))
      (should-not (widget-apply type :match value)))))

(ert-deftest agent-claude-test-start-defaults-are-those-in-force ()
  "The defaults are the account's, with its effort for the model at hand.
The account's `effortLevel' counts for nothing, as in the CLI, and a
project's settings come before the account's."
  (let* ((root (make-temp-file "agent-claude-defaults-" t))
         (home (expand-file-name "home/" root))
         (project (expand-file-name "project/" root))
         (agent-claude-accounts `(("work" . ,home)))
         (process-environment
          (append '("ANTHROPIC_MODEL" "CLAUDE_CODE_EFFORT_LEVEL")
                  process-environment)))
    (cl-flet ((defaults (model)
                (agent-claude--start-defaults "work" project model)))
      (unwind-protect
          (progn
            (make-directory home t)
            (make-directory (expand-file-name ".claude/" project) t)
            (should (equal (defaults nil) '(:model nil :effort nil)))
            (with-temp-file (expand-file-name "settings.json" home)
              (insert "{\"model\":\"opus\",\"effortLevel\":\"max\","
                      "\"modelSettings\":{"
                      "\"claude-opus-4-7\":{\"effortLevel\":\"xhigh\"},"
                      "\"claude-opus-5-5\":{\"effortLevel\":\"medium\"},"
                      "\"claude-fable-5-2\":{\"effortLevel\":\"high\"}}}"))
            (should (equal (defaults nil) '(:model "opus" :effort "medium")))
            (should (equal (defaults "fable") '(:model "fable" :effort "high")))
            (should (equal (plist-get (defaults "claude-opus-4-7[1m]") :effort)
                           "xhigh"))
            (should-not (plist-get (defaults "haiku") :effort))
            (with-temp-file (expand-file-name ".claude/settings.json" project)
              (insert "{\"model\":\"sonnet\",\"effortLevel\":\"low\"}"))
            (should (equal (defaults nil) '(:model "sonnet" :effort "low"))))
        (delete-directory root t)))))

;;; agent-claude-test.el ends here
