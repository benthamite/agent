;;; agent-capture-test.el --- Tests for agent-capture -*- lexical-binding: t -*-

;; Tests for the prompt capture helpers in agent-capture.el.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'cl-lib)
(require 'agent-capture)

(defun agent-capture-test--backend (&rest keys)
  "Return a minimal valid backend plist extended with KEYS."
  (append
   keys
   (list :buffer-p (lambda (_buffer) nil)
         :find-all-buffers (lambda () nil)
         :start-session #'ignore
         :label "Test")))

;;;; Loading

(ert-deftest agent-capture-test-loads ()
  "Loading the test file provides the `agent-capture' feature."
  (should (featurep 'agent-capture)))

;;;; Prompt capture

(ert-deftest agent-capture-test-prompt-capture-file-is-session-specific ()
  "Build prompt capture paths from stable session identity."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory temporary-file-directory))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-capture-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (setq-local agent--session
                    (agent-session-create :backend 'one :account "work"))
        (should
         (string-prefix-p
          (expand-file-name "one-" temporary-file-directory)
          (agent-capture--file 'one buf)))))))

(ert-deftest agent-capture-test-move-file-renames-and-follows-buffer ()
  "Moving to a new file renames it, and a visiting buffer follows."
  (let* ((dir (make-temp-file "agent-capture" t))
         (from (expand-file-name "a.org" dir))
         (to (expand-file-name "b.org" dir)))
    (unwind-protect
        (progn
          (with-temp-file from (insert "#+title: x\n\n* Prompt A\n\nAlpha\n"))
          (let ((buffer (find-file-noselect from)))
            (with-current-buffer buffer
              (goto-char (point-max))
              (insert "more\n"))
            (agent-capture-move-file from to)
            (should-not (file-exists-p from))
            (should (equal (buffer-local-value 'buffer-file-name buffer) to))
            (should (string-match-p "Alpha\nmore"
                                    (with-temp-buffer
                                      (insert-file-contents to)
                                      (buffer-string))))
            (kill-buffer buffer)))
      (delete-directory dir t))))

(ert-deftest agent-capture-test-move-file-appends-to-existing ()
  "Moving onto a file that holds prompts appends the moved entries."
  (let* ((dir (make-temp-file "agent-capture" t))
         (from (expand-file-name "a.org" dir))
         (to (expand-file-name "b.org" dir)))
    (unwind-protect
        (progn
          (with-temp-file from (insert "#+title: x\n\n* Prompt A\n\nAlpha\n"))
          (with-temp-file to (insert "#+title: y\n\n* Prompt B\n\nBeta"))
          (agent-capture-move-file from to)
          (should-not (file-exists-p from))
          (should (equal (mapcar (lambda (p) (plist-get p :text))
                                 (agent-capture--read-prompts to))
                         '("Beta" "Alpha"))))
      (delete-directory dir t))))

(ert-deftest agent-capture-test-open-file-leaves-point-below-new-heading ()
  "A capture buffer already shown in a window ends below the new heading."
  (let* ((file (make-temp-file "agent-capture" nil ".org"))
         (agent-prompt-capture-auto-save-delay nil))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-display-name) (lambda (_) "test")))
          (save-window-excursion
            (delete-other-windows)
            (let ((session (current-buffer))
                  (capture-window (split-window-right)))
              (agent-capture--open-file file 'one session)
              (insert "First prompt")
              (set-window-point capture-window (point-min))
              (select-window (next-window capture-window))
              (switch-to-buffer session)
              (agent-capture--open-file file 'one session)
              (should (eq (selected-window) capture-window)))
            (should (= (window-point (selected-window)) (point-max)))
            (should (= (point) (point-max)))
            (should (save-excursion
                      (forward-line -2)
                      (looking-at-p ":END:")))))
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-file file))))

(ert-deftest agent-capture-test-read-captured-prompts-skips-empty-and-inserted ()
  "Read pending nonempty Org prompt capture entries."
  (let ((file (make-temp-file "agent-prompts" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "* Empty\n")
            (insert ":PROPERTIES:\n:CREATED: [2026-05-17 Sun 10:00]\n:END:\n\n")
            (insert "* Inserted\n")
            (insert ":PROPERTIES:\n")
            (insert ":CREATED: [2026-05-17 Sun 10:01]\n")
            (insert ":INSERTED: [2026-05-17 Sun 10:02]\n")
            (insert ":END:\n\n")
            (insert "Already used\n")
            (insert "* Use this\n")
            (insert ":PROPERTIES:\n:CREATED: [2026-05-17 Sun 10:03]\n:END:\n\n")
            (insert "First line\nSecond line\n"))
          (let ((prompts (agent-capture--read-prompts file)))
            (should (= (length prompts) 1))
            (should (equal (plist-get (car prompts) :title) "Use this"))
            (should (equal (plist-get (car prompts) :text)
                           "First line\nSecond line"))))
      (delete-file file))))

(ert-deftest agent-capture-test-insert-captured-prompt-sends-selected-text ()
  "Insert the selected persisted prompt into the session, and show it."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory
         (make-temp-file "agent-prompts" t))
        sent displayed)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-capture-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :find-all-buffers (lambda () (list buf))
              :send-string (lambda (text target)
                              (setq sent (list text target)))))
            (let ((file (agent-capture--file 'one buf)))
              (make-directory (file-name-directory file) t)
              (with-temp-file file
                (insert "* Prompt A\n\nAlpha\n")
                (insert "* Prompt B\n\nBeta\n")))
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (cadr candidates)))
                      ((symbol-function 'display-buffer)
                       (lambda (buffer &rest _) (push buffer displayed))))
              (agent-insert-captured-prompt buf)
              (should (equal sent (list "Beta" buf)))
              (should (equal displayed (list buf)))
              (let ((pending (agent-capture--prompts 'one buf)))
                (should (= (length pending) 1))
                (should (equal (plist-get (car pending) :text) "Alpha")))
              (let ((all (agent-capture--prompts 'one buf t)))
                (should (= (length all) 1))
                (should (equal (plist-get (car all) :text) "Alpha"))))))
      (delete-directory agent-prompt-capture-directory t))))

(defmacro agent-capture-test--with-session (prompts &rest body)
  "Run BODY with `buf' a session whose capture file holds PROMPTS.
PROMPTS is a list of (TITLE . TEXT).  `sent' collects what is sent."
  (declare (indent 1) (debug t))
  `(let ((agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (agent-prompt-capture-auto-save-delay nil)
         sent)
     (unwind-protect
         (with-temp-buffer
           (rename-buffer "*one:~/repo/project/:default*" t)
           (let ((buf (current-buffer)))
             (apply #'agent-register-backend
                    'one
                    (agent-capture-test--backend
                     :buffer-p (lambda (candidate) (eq candidate buf))
                     :find-all-buffers (lambda () (list buf))
                     :send-string (lambda (text target)
                                    (setq sent (list text target)))))
             (let ((file (agent-capture--file 'one buf)))
               (make-directory (file-name-directory file) t)
               (with-temp-file file
                 (dolist (prompt ,prompts)
                   (insert "* " (car prompt) "\n:PROPERTIES:\n:CREATED: x\n:END:\n\n"
                           (cdr prompt) "\n")))
               ,@body)))
       (dolist (buffer (buffer-list))
         (when (and (buffer-file-name buffer)
                    (string-prefix-p agent-prompt-capture-directory
                                     (buffer-file-name buffer)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-capture-test-insert-all-sends-numbered-list ()
  "Insert every pending prompt as one numbered message, clear them, show it."
  (agent-capture-test--with-session '(("Prompt A" . "Alpha\nsecond line")
                                      ("Prompt B" . "Beta"))
    (let (displayed)
      (cl-letf (((symbol-function 'display-buffer)
                 (lambda (buffer &rest _) (push buffer displayed))))
        (agent-insert-all-captured-prompts buf))
      (should (equal sent (list "1. Alpha\n   second line\n\n2. Beta" buf)))
      (should (equal displayed (list buf)))
      (should-not (agent-capture--prompts 'one buf t)))))

(ert-deftest agent-capture-test-insert-all-single-prompt-is-plain ()
  "A single pending prompt is inserted without a number."
  (agent-capture-test--with-session '(("Prompt A" . "Alpha"))
    (agent-insert-all-captured-prompts buf)
    (should (equal sent (list "Alpha" buf)))))

(ert-deftest agent-capture-test-insert-all-uses-selected-headings ()
  "From a capture file, an active region limits the prompts to its headings."
  (agent-capture-test--with-session '(("Prompt A" . "Alpha")
                                      ("Prompt B" . "Beta")
                                      ("Prompt C" . "Gamma"))
    (let ((session buf))
      (with-current-buffer (find-file-noselect (agent-capture--file 'one session))
        (org-mode)
        (transient-mark-mode 1)
        (goto-char (point-min))
        (search-forward "* Prompt B")
        (beginning-of-line)
        (push-mark (point) t t)
        (search-forward "Gamma")
        (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
          (agent-insert-all-captured-prompts))
        (should (equal sent (list "1. Beta\n\n2. Gamma" session)))
        (should (equal (mapcar (lambda (p) (plist-get p :text))
                               (agent-capture--prompts 'one session t))
                       '("Alpha")))))))

(ert-deftest agent-capture-test-delete-keeps-capture-mode ()
  "Removing a prompt leaves the capture buffer's minor mode on."
  (agent-capture-test--with-session '(("Prompt A" . "Alpha")
                                      ("Prompt B" . "Beta"))
    (with-current-buffer (find-file-noselect (agent-capture--file 'one buf))
      (org-mode)
      (agent-prompt-capture-mode 1)
      (agent-capture--delete-prompt
       (car (agent-capture--prompts 'one buf)))
      (should agent-prompt-capture-mode))))

(ert-deftest agent-capture-test-captured-prompt-candidate-previews-body ()
  "Show a truncated prompt body preview in completion candidates."
  (let* ((text (concat "First line\nSecond line with extra spacing "
                       (make-string 120 ?x)))
         (prompt (list :title "Prompt A"
                       :created "[2026-05-17 Sun 10:03]"
                       :text text))
         (candidate (agent-capture--prompt-candidate prompt)))
    (should (string-prefix-p
             "[2026-05-17 Sun 10:03] Prompt A: First line Second line"
             candidate))
    (should (string-suffix-p "..." candidate))
    (should (eq (get-text-property 0 'agent-prompt candidate) prompt))))

(provide 'agent-capture-test)
;;;; Following a conversation

(defvar agent-capture-test--sessions nil
  "The live session buffers of the test under way.")

(defmacro agent-capture-test--with-conversations (&rest body)
  "Run BODY with backend `one' registered and a capture directory of its own.
Its sessions are the live buffers `agent-capture-test--session' made."
  (declare (indent 0) (debug t))
  `(let ((agent-backends nil)
         (agent-capture-test--sessions nil)
         (agent-prompt-capture-directory
          (file-name-as-directory (make-temp-file "agent-prompts" t)))
         (agent-prompt-capture-auto-save-delay nil))
     (unwind-protect
         (progn
           (apply #'agent-register-backend
                  'one
                  (agent-capture-test--backend
                   :buffer-p (lambda (buffer)
                               (memq buffer agent-capture-test--sessions))
                   :find-all-buffers
                   (lambda ()
                     (seq-filter #'buffer-live-p agent-capture-test--sessions))))
           ,@body)
       (mapc #'kill-buffer
             (seq-filter #'buffer-live-p agent-capture-test--sessions))
       (delete-directory agent-prompt-capture-directory t))))

(defun agent-capture-test--session (instance &optional id)
  "Return a new session buffer named INSTANCE whose session id is ID."
  (let ((buffer (generate-new-buffer (format "*one:/tmp/:%s*" instance))))
    (with-current-buffer buffer
      (setq-local agent--session
                  (agent-session-create :backend 'one :directory "/tmp/"
                                        :instance instance :id id)))
    (push buffer agent-capture-test--sessions)
    buffer))

(defun agent-capture-test--capture (buffer text &optional id)
  "Write a capture file for session BUFFER holding one prompt, TEXT.
Its header records session ID when that is non-nil."
  (let ((file (agent-capture--file 'one buffer)))
    (with-temp-file file
      (insert "#+title: Agent prompt captures\n#+agent_session: x\n")
      (when id (insert "#+agent_session_id: " id "\n"))
      (insert "\n* Prompt\n:PROPERTIES:\n:CREATED: x\n:END:\n\n" text "\n"))
    file))

(defun agent-capture-test--texts (buffer)
  "Return the text of each prompt pending for session BUFFER."
  (mapcar (lambda (prompt) (plist-get prompt :text))
          (agent-capture--prompts 'one buffer)))

(ert-deftest agent-capture-test-capture-records-the-session-id ()
  "A prompt captured in a session whose id is known records that id."
  (agent-capture-test--with-conversations
    (let* ((buffer (agent-capture-test--session "a" "S1"))
           (file (agent-capture--file 'one buffer)))
      (cl-letf (((symbol-function 'agent-display-name) (lambda (_) "a")))
        (save-window-excursion
          (agent-capture--open-file file 'one buffer)
          (insert "Alpha")
          (save-buffer)
          (kill-buffer)))
      (should (equal (agent-capture--recorded-session-id file) "S1"))
      (should (equal (agent-capture-test--texts buffer) '("Alpha"))))))

(ert-deftest agent-capture-test-prompts-follow-a-resume-under-another-name ()
  "A conversation closed with a prompt pending gets it back when resumed.
The resumed session has another instance name, and learns its id after
it starts, as one picked from the backend's list of past sessions."
  (agent-capture-test--with-conversations
    (let* ((closed (agent-capture-test--session "a" "S1"))
           (file (agent-capture-test--capture closed "Alpha" "S1")))
      (kill-buffer closed)
      (let ((resumed (agent-capture-test--session "b")))
        (should-not (agent-capture-test--texts resumed))
        (agent--note-session-id resumed "S1")
        (should (equal (agent-capture-test--texts resumed) '("Alpha")))
        (should-not (file-exists-p file))))))

(ert-deftest agent-capture-test-prompts-follow-a-resume-by-id ()
  "A session started to resume a known id gets that conversation's prompts.
They are appended to those already captured under its name."
  (agent-capture-test--with-conversations
    (let ((closed (agent-capture-test--session "a" "S1")))
      (agent-capture-test--capture closed "Alpha" "S1")
      (kill-buffer closed)
      (let ((resumed (agent-capture-test--session "b" "S1")))
        (agent-capture-test--capture resumed "Beta")
        (agent--captured-prompts-follow resumed)
        (should (equal (agent-capture-test--texts resumed)
                       '("Beta" "Alpha")))))))

(ert-deftest agent-capture-test-new-session-leaves-a-closed-ones-prompts ()
  "A new session under a closed one's name is not offered its prompts.
They wait for the closed conversation, which gets them when resumed."
  (agent-capture-test--with-conversations
    (let ((closed (agent-capture-test--session "a" "S1")))
      (agent-capture-test--capture closed "Alpha" "S1")
      (kill-buffer closed))
    (let ((fresh (agent-capture-test--session "a")))
      (agent--note-session-id fresh "S2")
      (should-not (agent-capture-test--texts fresh))
      (let ((resumed (agent-capture-test--session "c")))
        (agent--note-session-id resumed "S1")
        (should (equal (agent-capture-test--texts resumed) '("Alpha")))
        (should-not (agent-capture-test--texts fresh))))))

(ert-deftest agent-capture-test-prompts-stay-when-the-session-changes-id ()
  "A session whose id changes, as after `/clear', keeps its prompts.
Its capture file then records the new id."
  (agent-capture-test--with-conversations
    (let* ((buffer (agent-capture-test--session "a" "S1"))
           (file (agent-capture-test--capture buffer "Alpha" "S1")))
      (agent--note-session-id buffer "S2")
      (should (equal (agent-capture-test--texts buffer) '("Alpha")))
      (should (equal (agent-capture--recorded-session-id file) "S2")))))

(ert-deftest agent-capture-test-file-without-an-id-stays-and-records-one ()
  "A capture file that records no id stays with the session under its name."
  (agent-capture-test--with-conversations
    (let* ((buffer (agent-capture-test--session "a"))
           (file (agent-capture-test--capture buffer "Alpha")))
      (agent--note-session-id buffer "S1")
      (should (equal (agent-capture-test--texts buffer) '("Alpha")))
      (should (equal (agent-capture--recorded-session-id file) "S1")))))

(ert-deftest agent-capture-test-live-sessions-prompts-are-not-taken ()
  "Prompts of a live session stay with it when another reports its id."
  (agent-capture-test--with-conversations
    (let ((first (agent-capture-test--session "a" "S1"))
          (second (agent-capture-test--session "b")))
      (agent-capture-test--capture first "Alpha" "S1")
      (agent--note-session-id second "S1")
      (should (equal (agent-capture-test--texts first) '("Alpha")))
      (should-not (agent-capture-test--texts second)))))

(ert-deftest agent-capture-test-id-in-a-prompt-is-not-the-files-id ()
  "A line in a prompt that looks like the header's is not read as the id."
  (agent-capture-test--with-conversations
    (let* ((buffer (agent-capture-test--session "a"))
           (file (agent-capture-test--capture
                  buffer "#+agent_session_id: S9")))
      (should-not (agent-capture--recorded-session-id file)))))

;;; agent-capture-test.el ends here
