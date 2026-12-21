;;; agent-test.el --- Tests for agent -*- lexical-binding: t -*-

;; Tests for pure and near-pure helper functions in agent.el.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'cl-lib)
(require 'agent)
(require 'agent-capture)
(require 'agent-util)

(defvar server-eval-args-left)

(defun agent-test--backend (&rest keys)
  "Return a minimal valid backend plist extended with KEYS."
  (append
   keys
   (list :buffer-p (lambda (_buffer) nil)
         :find-all-buffers (lambda () nil)
         :start-session #'ignore
         :label "Test")))

(defun agent-test--terminal-page-up ()
  "Simulate a terminal mode PageUp binding."
  (interactive))

(defun agent-test--terminal-page-down ()
  "Simulate a terminal mode PageDown binding."
  (interactive))

(defvar agent-test--terminal-navigation-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [prior] #'agent-test--terminal-page-up)
    (define-key map [next] #'agent-test--terminal-page-down)
    map)
  "Keymap simulating terminal navigation bindings.")

(define-minor-mode agent-test--terminal-navigation-mode
  "Minor mode simulating terminal navigation key capture."
  :keymap agent-test--terminal-navigation-mode-map)

;;;; Theme sync

(ert-deftest agent-test-sync-theme-dispatches-to-backends ()
  "Dispatch theme sync to all registered backend handlers."
  (let ((agent-backends nil)
        (seen nil))
    (apply #'agent-register-backend
     'one
     (agent-test--backend
      :sync-theme (lambda (theme) (push (cons 'one theme) seen))))
    (apply #'agent-register-backend
     'two
     (agent-test--backend
      :sync-theme (lambda (theme) (push (cons 'two theme) seen))))
    (cl-letf (((symbol-function 'frame-parameter)
               (lambda (_frame param)
                 (when (eq param 'background-mode) 'dark))))
      (agent--do-sync-theme t)
      (should (equal (sort seen (lambda (a b)
                                  (string< (symbol-name (car a))
                                           (symbol-name (car b)))))
                     '((one . "dark") (two . "dark")))))))

(ert-deftest agent-test-sync-theme-before-start-respects-toggle ()
  "Do not sync immediately when `agent-sync-theme' is disabled."
  (let ((agent-sync-theme nil)
        (called nil))
    (cl-letf (((symbol-function 'agent--do-sync-theme)
               (lambda () (setq called t))))
      (agent-sync-theme-now)
      (should-not called))))

;;;; Backend registration

(ert-deftest agent-test-register-backend-requires-session-keys ()
  "Reject backend registrations that are missing required keys."
  (let ((agent-backends nil))
    (should-error
     (apply #'agent-register-backend 'bad (list :buffer-p #'ignore)))))

;;;; gptel response handling

(ert-deftest agent-test-gptel-response-text-accepts-final-response ()
  "Return final gptel response text unchanged."
  (should (equal (agent--gptel-response-text "agent, gptel") "agent, gptel")))

(ert-deftest agent-test-gptel-response-text-ignores-reasoning-event ()
  "Ignore gptel reasoning events sent before final response text."
  (should-not (agent--gptel-response-text '(reasoning . "thinking"))))

;;;; Backtrace debugging

(ert-deftest agent-test-debug-backtrace-excerpt-truncates-long-lines ()
  "Truncate oversized backtrace lines while keeping the frame names."
  (let* ((long (concat "  json-serialize(" (make-string 10000 ?x) ")"))
         (excerpt (agent--debug-backtrace-excerpt (concat "short\n" long))))
    (should (string-prefix-p "short\n  json-serialize(" excerpt))
    (should (< (length excerpt) 1000))))

(ert-deftest agent-test-debug-backtrace-excerpt-keeps-short-content ()
  "Return short backtrace content unchanged."
  (should (equal (agent--debug-backtrace-excerpt "a\nb") "a\nb")))

(ert-deftest agent-test-debug-backtrace-excerpt-caps-total-size ()
  "Cap the total excerpt size for backtraces with many lines."
  (let* ((line (make-string 200 ?y))
         (contents (mapconcat #'identity (make-list 5000 line) "\n")))
    (should (<= (length (agent--debug-backtrace-excerpt contents))
                agent--debug-backtrace-size-limit))))

;;;; Page scrolling

(ert-deftest agent-test-scroll-to-bottom-ignores-global-eat-terminal ()
  "Ignore stale global EAT state in a nonterminal session buffer."
  (let ((was-bound (boundp 'eat-terminal))
        (old-default (and (boundp 'eat-terminal)
                          (default-value 'eat-terminal)))
        called)
    (unwind-protect
        (progn
          (set-default 'eat-terminal 'stale-terminal)
          (with-temp-buffer
            (should-not (local-variable-p 'eat-terminal))
            (cl-letf (((symbol-function 'eat-term-display-cursor)
                       (lambda (_terminal)
                         (setq called t)
                         (point-min))))
              (agent--scroll-to-bottom (current-buffer)))
            (should-not called)))
      (if was-bound
          (set-default 'eat-terminal old-default)
        (makunbound 'eat-terminal)))))

(ert-deftest agent-test-setup-scroll-keys-overrides-terminal-navigation ()
  "Make PageUp and PageDown scroll instead of reaching terminal keymaps."
  (let ((minor-mode-overriding-map-alist nil))
    (with-temp-buffer
      (setq-local eat-terminal 'terminal)
      (agent-test--terminal-navigation-mode 1)
      (cl-letf (((symbol-function 'agent--detect-backend)
                 (lambda (_buffer) 'claude-code)))
        (agent-setup-scroll-keys))
      (should agent-scroll-keys-mode)
      (should (assq 'agent-scroll-keys-mode
                    minor-mode-overriding-map-alist))
      (should (eq (key-binding (kbd "<prior>") t)
                  #'agent-scroll-page-up))
      (should (eq (key-binding (kbd "<next>") t)
                  #'agent-scroll-page-down))
      (should (eq (key-binding (kbd "<kp-prior>") t)
                  #'agent-scroll-page-up))
      (should (eq (key-binding (kbd "<kp-next>") t)
                  #'agent-scroll-page-down)))))

(ert-deftest agent-test-setup-scroll-keys-ignores-non-eat-sessions ()
  "Leave non-Eat session buffers alone."
  (with-temp-buffer
    (cl-letf (((symbol-function 'agent--detect-backend)
               (lambda (_buffer) 'codex)))
      (agent-setup-scroll-keys))
    (should-not agent-scroll-keys-mode)))

(ert-deftest agent-test-setup-scroll-keys-updates-existing-buffers ()
  "Apply PageUp and PageDown scrolling to existing terminal buffers."
  (let ((eat-buffer (generate-new-buffer " *agent-eat*"))
        (other-buffer (generate-new-buffer " *agent-other*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent--find-all-buffers)
                   (lambda () (list eat-buffer other-buffer)))
                  ((symbol-function 'agent--detect-backend)
                   (lambda (buffer)
                     (and (eq buffer eat-buffer) 'claude-code))))
          (with-current-buffer eat-buffer
            (setq-local eat-terminal 'terminal))
          (agent-setup-scroll-keys-in-existing-buffers)
          (with-current-buffer eat-buffer
            (should agent-scroll-keys-mode)
            (should (eq (key-binding (kbd "<prior>") t)
                        #'agent-scroll-page-up))
            (should (eq (key-binding (kbd "<next>") t)
                        #'agent-scroll-page-down)))
          (with-current-buffer other-buffer
            (should-not agent-scroll-keys-mode)))
      (kill-buffer eat-buffer)
      (kill-buffer other-buffer))))

(ert-deftest agent-test-scroll-page-keys-send-terminal-wheel-events ()
  "PageUp and PageDown drive the terminal mouse-wheel path."
  (let ((agent-scroll-wheel-events 8)
        events)
    (with-temp-buffer
      (setq-local eat-terminal 'terminal)
      (cl-letf (((symbol-function 'eat-self-input)
                 (lambda (count event)
                   (push (list count (event-basic-type event)) events))))
        (agent-scroll-page-up)
        (agent-scroll-page-down)))
    (should (equal (nreverse events)
                   '((8 wheel-up) (8 wheel-down))))))

(ert-deftest agent-test-global-scroll-mode-preserves-nonterminal-page-keys ()
  "Keep PageUp and PageDown local to a selected nonterminal buffer."
  (let ((agent-scroll-keys-global-mode t))
    (with-temp-buffer
      (agent-test--terminal-navigation-mode 1)
      (should (eq (key-binding (kbd "<prior>") t)
                  #'agent-test--terminal-page-up))
      (should (eq (key-binding (kbd "<next>") t)
                  #'agent-test--terminal-page-down)))))

(ert-deftest agent-test-clear-global-scroll-keymap-removes-legacy-state ()
  "Remove global PageUp bindings left behind by a package reload."
  (let* ((map (make-sparse-keymap))
         (agent-scroll-keys-global-mode-map map)
         (minor-mode-map-alist
          (cons (cons 'agent-scroll-keys-global-mode map)
                minor-mode-map-alist)))
    (define-key map [prior] #'agent-scroll-page-up)
    (agent--clear-global-scroll-keymap)
    (should-not agent-scroll-keys-global-mode-map)
    (should-not (assq 'agent-scroll-keys-global-mode
                      minor-mode-map-alist))))

(ert-deftest agent-test-scroll-commands-ignore-visible-unselected-terminal ()
  "Keep scroll commands in the selected nonterminal window."
  (let ((terminal-buffer (generate-new-buffer " *agent-visible-eat*"))
        (other-buffer (generate-new-buffer " *agent-visible-other*"))
        events
        originals)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer other-buffer)
          (let ((terminal-window (split-window-right)))
            (set-window-buffer terminal-window terminal-buffer)
            (with-current-buffer terminal-buffer
              (setq-local eat-terminal 'terminal))
            (cl-letf (((symbol-function 'agent--detect-backend)
                       (lambda (buffer)
                         (and (eq buffer terminal-buffer) 'claude-code)))
                      ((symbol-function 'agent--send-terminal-wheel)
                       (lambda (&rest args) (push args events))))
              (agent--scroll-down-command
               (lambda () (push 'down originals)))
              (agent--scroll-up-command
               (lambda () (push 'up originals)))))
          (should-not events)
          (should (equal (nreverse originals) '(down up))))
      (kill-buffer terminal-buffer)
      (kill-buffer other-buffer))))

(ert-deftest agent-test-scroll-down-command-redirects-in-terminals ()
  "Redirect `scroll-down-command' itself in agent terminal buffers."
  (let (events)
    (with-temp-buffer
      (setq-local eat-terminal 'terminal)
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (cl-letf (((symbol-function 'agent--detect-backend)
                   (lambda (_buffer) 'claude-code))
                  ((symbol-function 'agent--send-terminal-wheel)
                   (lambda (event window)
                     (push (list event (eq window (selected-window)))
                           events))))
          (agent--scroll-down-command #'ignore)
          (agent--scroll-up-command #'ignore))))
    (should (equal (nreverse events)
                   '((wheel-up t) (wheel-down t))))))

(ert-deftest agent-test-scroll-command-advice-installs-symmetrically ()
  "Enable and disable scroll command advice with global scroll mode."
  (let ((agent-scroll-keys-global-mode nil))
    (unwind-protect
        (progn
          (agent-scroll-keys-global-mode 1)
          (should (advice-member-p #'agent--scroll-down-command
                                   'scroll-down-command))
          (should (advice-member-p #'agent--scroll-up-command
                                   'scroll-up-command))
          (agent-scroll-keys-global-mode -1)
          (should-not (advice-member-p #'agent--scroll-down-command
                                       'scroll-down-command))
          (should-not (advice-member-p #'agent--scroll-up-command
                                       'scroll-up-command)))
      (agent-scroll-keys-global-mode -1))))

;;;; Session keys and display names

(ert-deftest agent-test-session-name-handles-directory-without-trailing-slash ()
  "Extract the project name when the buffer directory lacks a trailing slash."
  (should (equal (agent--session-name
                  "*codex:~/work/projects/access-management:default*")
                 "access-management")))

(ert-deftest agent-test-session-name-standard ()
  "Extract the project name from a standard session buffer name."
  (should (equal (agent--session-name "*claude:~/path/to/project/:default*")
                 "project")))

(ert-deftest agent-test-session-name-named-instance ()
  "Extract the project name regardless of instance name."
  (should (equal (agent--session-name "*claude:~/repos/my-app/:worktree-1*")
                 "my-app")))

(ert-deftest agent-test-session-name-deep-path ()
  "Extract the project name from a deeply nested path."
  (should (equal (agent--session-name
                  "*claude:~/Documents/repos/org/subdir/:main*")
                 "subdir")))

(ert-deftest agent-test-session-name-non-matching ()
  "Return the buffer name unchanged when it does not match the pattern."
  (should (equal (agent--session-name "*scratch*") "*scratch*")))

(ert-deftest agent-test-session-name-no-trailing-star ()
  "Return the buffer name unchanged when the trailing asterisk is missing."
  (should (equal (agent--session-name "*claude:~/path/to/project/:default")
                 "*claude:~/path/to/project/:default")))

(ert-deftest agent-test-ensure-session-keys-assigns-home-row-keys ()
  "Assign home-row keys to all active backend buffers."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq)))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/a/:default*" t)
      (let ((one (current-buffer)))
        (with-temp-buffer
          (rename-buffer "*one:~/repo/b/:default*" t)
          (let ((two (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (buf)
                          (string-prefix-p "*one:" (buffer-name buf)))
              :find-all-buffers (lambda () (list one two))))
            (agent--ensure-all-session-keys)
            (should (equal (gethash one agent--session-keys) "a"))
            (should (equal (gethash two agent--session-keys) "s"))))))))

(ert-deftest agent-test-display-name-appends-backend-suffix ()
  "Append backend display suffixes after the shared base name."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq)))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :find-all-buffers (lambda () (list buf))
          :display-name-suffix (lambda (_buffer) "branch")))
        (should (equal (agent-display-name buf) "project:branch"))))))

(ert-deftest agent-test-session-account-is-a-column-of-its-own ()
  "Render the session account between the name and the annotation."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq))
        (agent-session-annotation-functions
         (list (lambda (_buffer) "summary"))))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/a/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :find-all-buffers (lambda () (list buf))))
        (setq-local agent--session
                    (agent-session-create :backend 'one :account "work"))
        (puthash buf "a" agent--session-keys)
        (should (equal (car (agent-test--switcher-labels))
                       "a work summary"))))))

(ert-deftest agent-test-session-account-column-is-dimmed ()
  "Carry `agent-session-account' on the account, not on the name."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq))
        (agent-session-annotation-functions nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/a/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :find-all-buffers (lambda () (list buf))))
        (setq-local agent--session
                    (agent-session-create :backend 'one :account "work"))
        (puthash buf "a" agent--session-keys)
        (let ((label (car (agent-test--switcher-labels))))
          (should (eq (get-text-property (string-search "work" label)
                                         'face label)
                      'agent-session-account))
          (should-not (get-text-property 0 'face label)))))))

(ert-deftest agent-test-accountless-sessions-have-no-account-column ()
  "Leave the account column out when no session records an account.
An empty column would indent every annotation past nothing."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "summary"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (equal (car (agent-test--switcher-labels))
                     "project summary")))))

(ert-deftest agent-test-sessions-are-listed-by-key-not-by-account ()
  "Order the switcher by home-row key, whatever account each runs under.
Grouping by account moved a session whenever its neighbours changed
account; the key a session answers to is the one thing about it that
does not move."
  (let* ((agent-backends nil)
         (agent--session-keys (make-hash-table :test 'eq))
         (agent-session-annotation-functions nil)
         (buffers (mapcar #'generate-new-buffer
                          '("*one:~/repo/first/:default*"
                            "*one:~/repo/second/:default*"
                            "*one:~/repo/third/:default*"))))
    (unwind-protect
        (progn
          (apply #'agent-register-backend
                 'one
                 (agent-test--backend
                  :buffer-p (lambda (candidate) (memq candidate buffers))
                  :find-all-buffers (lambda () buffers)))
          (cl-loop for buf in buffers
                   for key in '("a" "s" "d")
                   for account in '("work" "home" "work")
                   do (with-current-buffer buf
                        (setq-local agent--session
                                    (agent-session-create :backend 'one
                                                          :account account)))
                   do (puthash buf key agent--session-keys))
          (should (equal (mapcar #'car (agent--session-suffix-specs))
                         '("a" "s" "d"))))
      (mapc #'kill-buffer buffers))))

;;;; Switcher annotation width

(ert-deftest agent-test-switcher-column-width-counts-key-and-description ()
  "Measure a transient column as its widest formatted cell.
Transient formats a suffix as \" %k %d\", so a cell is two columns
wider than its key and description together."
  (let ((column (vector 'transient-column
                        '(:description "Actions")
                        '((transient-suffix :key "w"
                                            :description "jump to waiting"
                                            :command ignore)
                          (transient-suffix :key "e"
                                            :description "new session"
                                            :command ignore)))))
    (should (= (agent--switcher-column-width column)
               (+ 2 1 (length "jump to waiting"))))))

(ert-deftest agent-test-switcher-column-width-uses-heading-when-widest ()
  "Fall back to the column heading when it is wider than every cell."
  (let ((column (vector 'transient-column
                        '(:description "A very wide heading")
                        '((transient-suffix :key "w"
                                            :description "x"
                                            :command ignore)))))
    (should (= (agent--switcher-column-width column)
               (length "A very wide heading")))))

(ert-deftest agent-test-switcher-column-width-measures-childless-column ()
  "Measure a column with no children as the width of its heading.
The switcher's own Sessions column is childless in the static layout:
its suffixes are added at setup time."
  (let ((column (vector 'transient-column '(:description "Sessions") nil)))
    (should (= (agent--switcher-column-width column) (length "Sessions")))))

(ert-deftest agent-test-switcher-column-width-rejects-computed-heading ()
  "Signal when a column heading is present but not a string.
Transient permits a function there, whose width this arithmetic cannot
measure; treating it as zero would understate the column."
  (let ((column (vector 'transient-column
                        '(:description ignore)
                        '((transient-suffix :key "w"
                                            :description "x"
                                            :command ignore)))))
    (should-error (agent--switcher-column-width column))))

(ert-deftest agent-test-switcher-sessions-column-offset-starts-at-zero ()
  "Start the Sessions column at zero now that it is the only column."
  (should (zerop (agent--switcher-sessions-column-offset))))

(ert-deftest agent-test-switcher-sessions-column-offset-requires-a-sessions-column ()
  "Signal when no column of the layout is headed \"Sessions\".
Summing every column instead would yield a plausible but wrong offset,
and annotations narrower than the frame allows."
  (cl-letf (((symbol-function 'agent--switcher-columns)
             (lambda ()
               (list (vector 'transient-column
                             '(:description "Actions")
                             '((transient-suffix :key "w"
                                                 :description "jump to waiting"
                                                 :command ignore)))))))
    (should-error (agent--switcher-sessions-column-offset))))

(ert-deftest agent-test-annotation-width-honors-max-width ()
  "Cap annotations at `agent-session-annotation-max-width' when set."
  (let ((agent-session-annotation-max-width 12))
    (should (= (agent--session-annotation-width 30) 12))))

(ert-deftest agent-test-annotation-width-fits-the-frame ()
  "Fit annotations to the frame when no maximum width is set.
The switcher window spans the frame, so the room left over is the
frame width minus the Sessions column offset, the three columns
transient spends on \" k \", the padded label, the one column of the
separator space before the annotation, and two trailing columns."
  (let ((agent-session-annotation-max-width nil))
    (cl-letf (((symbol-function 'frame-width) (lambda (&optional _) 100)))
      (should (= (agent--session-annotation-width 20)
                 (- 100 (agent--switcher-sessions-column-offset)
                    3 20 1 2))))))

(ert-deftest agent-test-annotation-width-caps-rather-than-overrides ()
  "Never let `agent-session-annotation-max-width' widen an annotation.
The option is a maximum, so a value larger than the frame fits yields
the frame fit."
  (let ((agent-session-annotation-max-width 500))
    (cl-letf (((symbol-function 'frame-width) (lambda (&optional _) 100)))
      (should (= (agent--session-annotation-width 20)
                 (- 100 (agent--switcher-sessions-column-offset)
                    3 20 1 2))))))

(ert-deftest agent-test-annotation-width-has-a-floor ()
  "Never return a width below 20 columns, however narrow the frame."
  (let ((agent-session-annotation-max-width nil))
    (cl-letf (((symbol-function 'frame-width) (lambda (&optional _) 30)))
      (should (= (agent--session-annotation-width 20) 20)))))

;;;; Snoozing

(defmacro agent-test--with-two-sessions (&rest body)
  "Run BODY with buffers `a' and `b' registered under one backend.
They hold session keys \"a\" and \"s\" and are killed afterwards.
Snoozed sessions are listed, whatever `agent-hide-snoozed-sessions'
defaults to, so a test that hides them says so."
  (declare (indent 0) (debug t))
  `(let ((agent-backends nil)
         (agent-hide-snoozed-sessions nil)
         (agent--session-keys (make-hash-table :test 'eq))
         (agent-session-annotation-functions nil)
         (a (generate-new-buffer "*one:~/repo/first/:default*"))
         (b (generate-new-buffer "*one:~/repo/second/:default*")))
     (unwind-protect
         (progn
           (apply #'agent-register-backend
                  'one
                  (agent-test--backend
                   :buffer-p (lambda (candidate) (memq candidate (list a b)))
                   :find-all-buffers (lambda () (list a b))))
           (puthash a "a" agent--session-keys)
           (puthash b "s" agent--session-keys)
           ,@body)
       (kill-buffer a)
       (kill-buffer b))))

(ert-deftest agent-test-toggle-snooze-flips-the-flag ()
  "Snooze a session on the first toggle and unsnooze it on the second."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a)
    (should (agent-session-snoozed-p a))
    (should-not (agent-session-snoozed-p b))
    (agent-toggle-snooze a)
    (should-not (agent-session-snoozed-p a))))

(ert-deftest agent-test-toggle-wake-ups-flips-the-flag ()
  "Refuse wake-ups by default, accept them after one toggle, refuse after two."
  (agent-test--with-two-sessions
    (should-not (agent-session-accepts-wake-ups-p a))
    (agent-toggle-wake-ups a)
    (should (agent-session-accepts-wake-ups-p a))
    (should-not (agent-session-accepts-wake-ups-p b))
    (agent-toggle-wake-ups a)
    (should-not (agent-session-accepts-wake-ups-p a))))

(ert-deftest agent-test-open-review-file-opens-the-function-s-file ()
  "Open the file `agent-review-file-function' returns for the session."
  (agent-test--with-two-sessions
    (let* ((file (make-temp-file "agent-review" nil ".md"))
           (agent-review-file-function (lambda (buf) (and (eq buf a) file))))
      (unwind-protect
          (progn
            (agent-open-review-file a)
            (should (equal (buffer-file-name) file))
            (kill-buffer)
            (should-error (agent-open-review-file b) :type 'user-error))
        (delete-file file)))))

(ert-deftest agent-test-process-review-file-saves-and-submits ()
  "Save the visited review file, submit the prompt naming it, show the session."
  (agent-test--with-two-sessions
    (let* ((file (make-temp-file "agent-review" nil ".md"))
           (agent-review-file-function (lambda (_) file))
           (agent-review-process-prompt "process %s")
           submitted displayed)
      (unwind-protect
          (cl-letf (((symbol-function 'agent-submit)
                     (lambda (string buf) (setq submitted (list string buf))))
                    ((symbol-function 'display-buffer)
                     (lambda (buffer &rest _) (push buffer displayed))))
            (with-current-buffer (find-file-noselect file)
              (insert "{>>send<<}")
              (agent-process-review-file a)
              (should-not (buffer-modified-p))
              (kill-buffer))
            (should (equal submitted (list (concat "process " file) a)))
            (should (equal displayed (list a))))
        (delete-file file)))))

(ert-deftest agent-test-open-review-file-requires-the-option ()
  "Signal a user error when `agent-review-file-function' is unset."
  (agent-test--with-two-sessions
    (let ((agent-review-file-function nil))
      (should-error (agent-open-review-file a) :type 'user-error))))

(ert-deftest agent-test-menu-shows-monitor-only-with-review-file-function ()
  "Show the Monitor heading and keys only when the review file option is set."
  (let ((heading nil))
    (letrec ((walk (lambda (node)
                     (cond
                      ((vectorp node) (mapc walk (append node nil)))
                      ((consp node)
                       (when (equal (plist-get (cdr node) :description) "Monitor")
                         (setq heading node))
                       (mapc walk node))))))
      (funcall walk (get 'agent-menu 'transient--layout)))
    (should (eq (plist-get (cdr heading) :if) 'agent--monitor-menu-p)))
  (dolist (key '("m m" "m f" "m p"))
    (should (eq (plist-get (cdr (transient-get-suffix 'agent-menu key)) :if)
                'agent--monitor-menu-p)))
  (let ((agent-review-file-function nil))
    (should-not (agent--monitor-menu-p)))
  (let ((agent-review-file-function #'ignore))
    (should (agent--monitor-menu-p))))

(ert-deftest agent-test-snoozed-sessions-are-listed-last ()
  "List snoozed sessions after every active one, keeping their keys."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a)
    (should (equal (mapcar #'car (agent--session-suffix-specs)) '("s" "a")))))

(ert-deftest agent-test-hide-snoozed-sessions-drops-them-from-the-switcher ()
  "Leave snoozed sessions out of the switcher when the option is set."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a)
    (let ((agent-hide-snoozed-sessions t))
      (should (equal (mapcar #'car (agent--session-suffix-specs)) '("s"))))))

(ert-deftest agent-test-switcher-offers-snoozed-view-only-when-hiding ()
  "End the switcher with `z' to the snoozed view only when it hides any."
  (agent-test--with-two-sessions
    (let ((agent-hide-snoozed-sessions t))
      (should (equal (mapcar #'car (agent--switcher-specs)) '("a" "s")))
      (agent-toggle-snooze a)
      (should (equal (mapcar #'car (agent--switcher-specs)) '("s" "z")))
      (agent-toggle-snooze b)
      (should (equal (mapcar #'car (agent--switcher-specs)) '("z"))))
    (let ((agent-hide-snoozed-sessions nil))
      (should (equal (mapcar #'car (agent--switcher-specs)) '("a" "s"))))))

(ert-deftest agent-test-switcher-snoozed-view-lists-snoozed-sessions ()
  "List only snoozed sessions in the snoozed view, then `z' to go back."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a)
    (let ((agent-hide-snoozed-sessions t)
          (agent--listing-snoozed t))
      (let ((specs (agent--switcher-specs)))
        (should (equal (mapcar #'car specs) '("a" "z")))
        (should (eq (nth 2 (car (last specs)))
                    'agent--switcher-toggle-snoozed-view))))))

(defmacro agent-test--with-face-colors (backgrounds &rest body)
  "Run BODY with every face red and face backgrounds from BACKGROUNDS.
BACKGROUNDS is an alist from face to color; any other face's background
is white."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'face-foreground)
              (lambda (&rest _) "#ff0000"))
             ((symbol-function 'face-background)
              (lambda (face &rest _)
                (alist-get face ,backgrounds "#ffffff"))))
     ,@body))

(ert-deftest agent-test-switcher-snoozed-view-uses-state-faces ()
  "Color snoozed sessions by state, unfaded, in the snoozed view."
  (agent-test--with-two-sessions
    (with-current-buffer a
      (setq-local agent--session-state 'awaiting-input))
    (agent-toggle-snooze a)
    (let ((agent-hide-snoozed-sessions t))
      (let ((agent--listing-snoozed t))
        (should (eq (plist-get (cdddr (car (agent--switcher-specs))) :face)
                    'agent-waiting)))
      (agent-test--with-face-colors '((default . "#000000"))
        (should (equal (agent--session-face a (agent-session-display-state a))
                       '(agent-snoozed (:foreground "#8c0000"))))))))

(ert-deftest agent-test-session-keys-leave-z-to-the-switcher ()
  "Never assign `z', which the switcher binds to its view toggle."
  (should-not (member "z" agent--session-key-pool)))

(ert-deftest agent-test-menu-toggles-hide-snoozed-sessions ()
  "Bind the hide-snoozed option to `-z' in `agent-menu'."
  (should (eq (plist-get (cdr (transient-get-suffix 'agent-menu "-z")) :command)
              'agent--infix-hide-snoozed-sessions)))

(ert-deftest agent-test-menu-task-backend ()
  "Choose a task backend with `-b' and restore prompting."
  (require 'agent-todo)
  (let* ((command (plist-get (cdr (transient-get-suffix 'agent-menu "-b"))
                             :command))
         (object (clone (get command 'transient--suffix)))
         (agent-backends '((first . t) (second . t)))
         (choice "second"))
    (cl-progv '(agent-todo-backend) '(first)
      (transient-init-value object)
      (should (equal (transient-format-value object) "first"))
      (cl-letf (((symbol-function 'transient--show) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _)
                   (should (assoc choice choices))
                   choice)))
        (transient-infix-set object (transient-infix-read object))
        (should (eq (agent-todo-chosen-backend) 'second))
        (setq choice "Ask when needed")
        (transient-infix-set object (transient-infix-read object))
        (should-not (agent-todo-chosen-backend))
        (should (equal (transient-format-value object) choice))))))

(ert-deftest agent-test-menu-toggles-name-sessions-from-summary ()
  "Bind the option that names sessions from summaries to `-n' in `agent-menu'."
  (should (eq (plist-get (cdr (transient-get-suffix 'agent-menu "-n")) :command)
              'agent--infix-name-sessions-from-summary))
  (let ((agent-name-sessions-from-summary t)
        (object (clone (get 'agent--infix-name-sessions-from-summary
                            'transient--suffix))))
    (transient-init-value object)
    (cl-letf (((symbol-function 'transient--show) #'ignore))
      (transient-infix-set object (transient-infix-read object)))
    (should-not agent-name-sessions-from-summary)))

(ert-deftest agent-test-snoozed-session-wears-the-snoozed-face ()
  "Render a snoozed session in `agent-snoozed' over its faded state color."
  (agent-test--with-two-sessions
    (with-current-buffer a
      (setq-local agent--session-state 'awaiting-input))
    (agent-toggle-snooze a)
    (agent-test--with-face-colors '((default . "#000000"))
      (let ((face (plist-get (nthcdr 3 (agent--session-suffix-spec a "a"))
                             :face)))
        (should (functionp face))
        (should (equal (funcall face nil)
                       '(agent-snoozed (:foreground "#8c0000"))))))
    (should (eq (plist-get (nthcdr 3 (agent--session-suffix-spec b "s")) :face)
                'agent-unknown))))

(ert-deftest agent-test-snoozed-face-keeps-the-state-without-rgb ()
  "Keep a snoozed session's state face unfaded when a color is not RGB."
  (agent-test--with-two-sessions
    (with-current-buffer a
      (setq-local agent--session-state 'awaiting-input))
    (agent-toggle-snooze a)
    (agent-test--with-face-colors '((default . nil))
      (should (equal (agent--session-face a 'waiting)
                     '(agent-snoozed agent-waiting))))))

(ert-deftest agent-test-session-state-faces ()
  "Give each display state the face the phone page's color matches."
  (should (eq (agent--session-state-face 'waiting) 'agent-waiting))
  (should (eq (agent--session-state-face 'background-waiting)
              'agent-waiting-with-background))
  (should (eq (agent--session-state-face 'busy) 'agent-busy))
  (should (eq (agent--session-state-face 'unknown) 'agent-unknown)))

;;;; Tab bar

(defun agent-test--tab-bar-label ()
  "Return the label of the tab-bar item counting the sessions, or nil."
  (nth 2 (car (agent-tab-bar-format-sessions))))

(ert-deftest agent-test-tab-bar-counts-sessions-by-state ()
  "Show one count for each state, in the face of that state."
  (agent-test--with-two-sessions
    (with-current-buffer a
      (setq-local agent--session-state 'awaiting-input))
    (let ((label (agent-test--tab-bar-label)))
      (should (equal (substring-no-properties label) " 1 0 0 1 0 "))
      (should (equal (mapcar (lambda (position)
                               (get-text-property position 'face label))
                             '(1 3 5 7 9))
                     '(agent-waiting agent-waiting-with-background
                       agent-busy agent-unknown agent-snoozed))))
    (with-current-buffer b
      (setq-local agent--session-state 'running))
    (should (equal (substring-no-properties (agent-test--tab-bar-label))
                   " 1 0 1 0 "))))

(ert-deftest agent-test-tab-bar-shows-one-item-whatever-the-sessions ()
  "Show a single item, not one for each session."
  (agent-test--with-two-sessions
    (should (= (length (agent-tab-bar-format-sessions)) 1))))

(ert-deftest agent-test-tab-bar-counts-snoozed-sessions-apart ()
  "Count a snoozed session as snoozed, not under its state, hidden or not."
  (agent-test--with-two-sessions
    (dolist (buffer (list a b))
      (with-current-buffer buffer
        (setq-local agent--session-state 'awaiting-input)))
    (agent-toggle-snooze a)
    (should (equal (substring-no-properties (agent-test--tab-bar-label))
                   " 1 0 0 1 "))
    (agent-toggle-snooze b)
    (let ((agent-hide-snoozed-sessions t))
      (should (equal (substring-no-properties (agent-test--tab-bar-label))
                     " 0 0 0 2 ")))))

(ert-deftest agent-test-tab-bar-shows-nothing-without-sessions ()
  "Show no item while there is no session."
  (let ((agent--session-keys (make-hash-table :test 'eq)))
    (should-not (agent-tab-bar-format-sessions))))

(ert-deftest agent-test-tab-bar-item-opens-the-menu ()
  "Invoking the counts calls `agent-menu', which lists the sessions."
  (agent-test--with-two-sessions
    (should (eq (nth 3 (car (agent-tab-bar-format-sessions))) 'agent-menu))))

(ert-deftest agent-test-tab-bar-refresh-redraws-only-on-change ()
  "Re-render the tab bar only when a count changed."
  (agent-test--with-two-sessions
    (let ((redraws 0))
      (cl-letf (((symbol-function 'force-mode-line-update)
                 (lambda (&rest _) (setq redraws (1+ redraws)))))
        (agent-tab-bar-format-sessions)
        (agent--tab-bar-refresh)
        (should (= redraws 0))
        (with-current-buffer a
          (setq-local agent--session-state 'awaiting-input))
        (agent--tab-bar-refresh)
        (should (= redraws 1))))))

(ert-deftest agent-test-tab-bar-mode-places-segment-before-right-alignment ()
  "Insert the segment before right-aligned entries and remove it again."
  (let ((tab-bar-format '(tab-bar-format-global tab-bar-format-align-right
                                                 tab-bar-format-spofy))
        (agent-tab-bar-mode nil))
    (unwind-protect
        (progn
          (agent-tab-bar-mode 1)
          (should (equal tab-bar-format
                         '(tab-bar-format-global agent-tab-bar-format-sessions
                                                 tab-bar-format-align-right
                                                 tab-bar-format-spofy)))
          (agent-tab-bar-mode -1)
          (should (equal tab-bar-format
                         '(tab-bar-format-global tab-bar-format-align-right
                                                 tab-bar-format-spofy))))
      (agent-tab-bar-mode -1))))

(ert-deftest agent-test-tab-bar-mode-toggle-keeps-segment-order ()
  "Turning the mode off and on keeps the segment before a later entry."
  (let ((tab-bar-format '(tab-bar-format-global))
        (agent--tab-bar-added-align-right nil)
        (agent--tab-bar-format-successor nil)
        (agent--tab-bar-timer nil)
        (agent-tab-bar-mode nil))
    (unwind-protect
        (progn
          (agent-tab-bar-mode 1)
          ;; A package such as spofy adds itself before the alignment.
          (setq tab-bar-format '(tab-bar-format-global
                                 agent-tab-bar-format-sessions
                                 tab-bar-format-spofy
                                 tab-bar-format-align-right))
          (agent-tab-bar-mode -1)
          (should (equal tab-bar-format
                         '(tab-bar-format-global tab-bar-format-spofy)))
          (agent-tab-bar-mode 1)
          (should (equal tab-bar-format
                         '(tab-bar-format-global
                           agent-tab-bar-format-sessions
                           tab-bar-format-spofy
                           tab-bar-format-align-right))))
      (agent-tab-bar-mode -1))))

(ert-deftest agent-test-tab-bar-mode-toggle-keeps-entries-right-aligned ()
  "Turning the mode off and on keeps a later entry on the right."
  (let ((tab-bar-format '(tab-bar-format-global))
        (agent--tab-bar-added-align-right nil)
        (agent--tab-bar-format-successor nil)
        (agent--tab-bar-timer nil)
        (agent-tab-bar-mode nil)
        (expected '(tab-bar-format-global
                    agent-tab-bar-format-sessions
                    tab-bar-format-align-right
                    tab-bar-format-spofy)))
    (unwind-protect
        (progn
          (agent-tab-bar-mode 1)
          ;; A package such as spofy adds itself after the alignment.
          (setq tab-bar-format (append tab-bar-format '(tab-bar-format-spofy)))
          (should (equal tab-bar-format expected))
          (agent-tab-bar-mode -1)
          (should (equal tab-bar-format
                         '(tab-bar-format-global
                           tab-bar-format-align-right
                           tab-bar-format-spofy)))
          (agent-tab-bar-mode 1)
          (should (equal tab-bar-format expected)))
      (agent-tab-bar-mode -1))))

(ert-deftest agent-test-tab-bar-mode-reenable-keeps-one-timer ()
  "Enabling the mode while it is on leaves a single refresh timer."
  (let ((tab-bar-format '(tab-bar-format-global))
        (agent--tab-bar-added-align-right nil)
        (agent--tab-bar-format-successor nil)
        (agent--tab-bar-timer nil)
        (agent-tab-bar-mode nil)
        (count-timers
         (lambda ()
           (seq-count (lambda (timer)
                        (eq (timer--function timer) #'agent--tab-bar-refresh))
                      timer-list))))
    (unwind-protect
        (progn
          (agent-tab-bar-mode 1)
          (agent-tab-bar-mode 1)
          (should (= (funcall count-timers) 1))
          (agent-tab-bar-mode -1)
          (should (= (funcall count-timers) 0)))
      (agent-tab-bar-mode -1))))

(ert-deftest agent-test-tab-bar-mode-adds-and-removes-its-own-alignment ()
  "Add right alignment after the segment when none exists, then drop it."
  (let ((tab-bar-format '(tab-bar-format-global))
        (agent-tab-bar-mode nil))
    (unwind-protect
        (progn
          (agent-tab-bar-mode 1)
          (should (equal tab-bar-format
                         '(tab-bar-format-global agent-tab-bar-format-sessions
                                                 tab-bar-format-align-right)))
          (agent-tab-bar-mode -1)
          (should (equal tab-bar-format '(tab-bar-format-global))))
      (agent-tab-bar-mode -1))))

(ert-deftest agent-test-jump-to-waiting-skips-snoozed-sessions ()
  "Skip a snoozed session even when it started waiting most recently."
  (agent-test--with-two-sessions
    (let (switched)
      (dolist (pair (list (cons a 200.0) (cons b 100.0)))
        (with-current-buffer (car pair)
          (setq-local agent--session-state 'awaiting-input)
          (setq-local agent--session-state-changed-at (cdr pair))))
      (agent-toggle-snooze a)
      (cl-letf (((symbol-function 'switch-to-buffer)
                 (lambda (buffer) (setq switched buffer))))
        (agent-jump-to-waiting))
      (should (eq switched b)))))

(ert-deftest agent-test-snoozed-session-fires-no-ready-alert ()
  "Suppress the ready alert for a snoozed session."
  (agent-test--with-two-sessions
    (let (alerts)
      (cl-letf (((symbol-function 'agent-notify)
                 (lambda (&rest args) (push args alerts))))
        (agent-toggle-snooze a)
        (agent--session-notify-ready a)
        (should-not alerts)
        (agent--session-notify-ready b)
        (should (= (length alerts) 1))))))

(ert-deftest agent-test-timed-snooze-schedules-expiry-in-hours ()
  "Arm a timed snooze's expiry timer the given number of hours out."
  (agent-test--with-two-sessions
    (let (delay)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (secs _repeat fn &rest args)
                   (setq delay secs)
                   (cons fn args))))
        (agent-toggle-snooze a 2))
      (should (agent-session-snoozed-p a))
      (should (= delay (* 2 3600))))))

(ert-deftest agent-test-indefinite-snooze-arms-no-timer ()
  "Arm no expiry timer when the snooze was given no duration."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a)
    (should (agent-session-snoozed-p a))
    (should-not (buffer-local-value 'agent--snooze-timer a))))

(ert-deftest agent-test-unsnooze-cancels-the-expiry-timer ()
  "Cancel a timed snooze's expiry timer when toggled off early."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a 3)
    (let ((timer (buffer-local-value 'agent--snooze-timer a)))
      (should (memq timer timer-list))
      (agent-toggle-snooze a)
      (should-not (memq timer timer-list))
      (should-not (buffer-local-value 'agent--snooze-timer a)))))

(ert-deftest agent-test-snooze-expiry-unsnoozes-and-realerts ()
  "Unsnooze at expiry and fire the alert a waiting session suppressed."
  (agent-test--with-two-sessions
    (let (alerts)
      (cl-letf (((symbol-function 'agent-notify)
                 (lambda (&rest args) (push args alerts))))
        (agent-toggle-snooze a 1)
        (with-current-buffer a
          (setq-local agent--session-state 'awaiting-input))
        (agent--snooze-expire a)
        (should-not (agent-session-snoozed-p a))
        (should-not (buffer-local-value 'agent--snooze-timer a))
        (should (= (length alerts) 1))))))

(ert-deftest agent-test-snooze-expiry-stays-quiet-when-not-waiting ()
  "Fire no alert at expiry when the session is not awaiting input."
  (agent-test--with-two-sessions
    (let (alerts)
      (cl-letf (((symbol-function 'agent-notify)
                 (lambda (&rest args) (push args alerts))))
        (agent-toggle-snooze a 1)
        (with-current-buffer a
          (setq-local agent--session-state 'busy))
        (agent--snooze-expire a)
        (should-not (agent-session-snoozed-p a))
        (should-not alerts)))))

;;;; Session user state across resumes

(ert-deftest agent-test-user-state-round-trips-onto-a-resumed-buffer ()
  "Give a resumed session its snooze, remaining time, wake-ups and key."
  (agent-test--with-two-sessions
    (agent-toggle-snooze a 2)
    (agent-toggle-wake-ups a)
    (let ((state (agent--session-user-state a)))
      (agent--set-snoozed a nil)
      (with-current-buffer a (setq agent--accepts-wake-ups nil))
      (remhash a agent--session-keys)
      (puthash a "d" agent--session-keys)
      (agent--restore-session-user-states (list (cons a state)))
      (unwind-protect
          (progn
            (should (agent-session-snoozed-p a))
            (should (< (- (* 2 3600) 60) (agent--snooze-remaining a)
                       (1+ (* 2 3600))))
            (should (agent-session-accepts-wake-ups-p a))
            (should (equal (gethash a agent--session-keys) "a")))
        (agent--set-snoozed a nil)))))

(ert-deftest agent-test-indefinite-snooze-is-restored-without-a-timer ()
  "Restore an indefinite snooze as indefinite."
  (agent-test--with-two-sessions
    (agent--restore-session-user-states
     (list (cons a (list :snoozed t :snooze-until nil))))
    (should (agent-session-snoozed-p a))
    (should-not (buffer-local-value 'agent--snooze-timer a))))

(ert-deftest agent-test-expired-snooze-is-not-restored ()
  "Leave a session unsnoozed when its recorded snooze ran out meanwhile."
  (agent-test--with-two-sessions
    (agent--restore-session-user-states
     (list (cons a (list :snoozed t :snooze-until (- (float-time) 10)))))
    (should-not (agent-session-snoozed-p a))))

(ert-deftest agent-test-restored-sessions-trade-keys ()
  "Let resumed sessions reclaim keys that other resumed sessions took."
  (agent-test--with-two-sessions
    (agent--restore-session-user-states
     (list (cons a (list :key "s")) (cons b (list :key "a"))))
    (should (equal (gethash a agent--session-keys) "s"))
    (should (equal (gethash b agent--session-keys) "a"))))

(ert-deftest agent-test-restored-session-yields-a-key-held-outside ()
  "Give a resumed session a free key when a session outside the set holds its own."
  (agent-test--with-two-sessions
    (agent--restore-session-user-states (list (cons a (list :key "s"))))
    (should (equal (gethash b agent--session-keys) "s"))
    (should (equal (gethash a agent--session-keys) "a"))))

;;;; Switcher annotations

(defun agent-test--switcher-label (buffer)
  "Return the switcher label BUFFER would render with, unpadded."
  (nth 1 (agent--session-suffix-spec buffer "a")))

(defun agent-test--switcher-labels ()
  "Return the labels the switcher renders for every keyed session.
Padded exactly as the menu pads them, and ordered by home-row key."
  (mapcar (lambda (spec) (nth 1 spec))
          (agent--session-suffix-specs (agent--session-label-pad)
                                       (agent--session-account-pad))))

(defun agent-test--annotation-column (label)
  "Return the display column LABEL's \"summary\" annotation starts at.
Measured in columns rather than characters, since those differ for a
double-width name and only the column is what lines up on screen."
  (string-width (substring label 0 (string-search "summary" label))))

(defmacro agent-test--with-session-buffer (name &rest body)
  "Run BODY with a registered single-session backend buffer named NAME.
The buffer is bound to `buf' and holds session key \"a\"."
  (declare (indent 1) (debug t))
  `(let ((agent-backends nil)
         (agent--session-keys (make-hash-table :test 'eq)))
     (with-temp-buffer
       (rename-buffer ,name t)
       (let ((buf (current-buffer)))
         (apply #'agent-register-backend
                'one
                (agent-test--backend
                 :buffer-p (lambda (candidate) (eq candidate buf))
                 :find-all-buffers (lambda () (list buf))))
         (puthash buf "a" agent--session-keys)
         ,@body))))

(ert-deftest agent-test-session-published-status-is-explicit-and-isolated ()
  "Publish only to the matching session without changing state age."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session
                (agent-session-create :backend 'one :id "session-1"))
    (setq-local agent--session-state 'busy
                agent--session-state-changed-at 100.0)
    (should (agent-session-set-status (buffer-name buf) 'one
                                     "Testing  pagination\nfix" "session-1"))
    (should (equal (agent-session-state-summary buf) "Testing pagination fix"))
    (should (= agent--session-state-changed-at 100.0))
    (should-error (agent-session-set-status (buffer-name buf) 'one
                                           "Wrong session" "session-2")
                  :type 'user-error)
    (let ((agent-session-status-token-functions (list (lambda (_) "process-1"))))
      (should-error (agent-session-set-status (buffer-name buf) 'one
                                             "Old process" nil "process-2")
                    :type 'user-error)
      (should (agent-session-set-status (buffer-name buf) 'one
                                       "Testing pagination fix" nil "process-1")))
    (should-error (agent-session-set-status (buffer-name buf) 'other "Wrong backend")
                  :type 'user-error)
    (should-error (agent-session-set-status (buffer-name buf) 'one
                                           (make-string 161 ?x)) :type 'user-error)
    (should (equal (agent-session-state-summary buf) "Testing pagination fix"))
    (agent--session-set-state buf 'awaiting-input)
    (should (agent-session-state-summary buf))
    (agent-session-event buf 'submit)
    (should (equal (agent-session-state-summary buf) "Testing pagination fix"))))

(ert-deftest agent-test-session-status-goes-to-the-session-with-the-identity ()
  "A status names its session by identity; the buffer name is a fallback.
A publisher run by a CLI's background service inherits the buffer name
and process token of the session that started the service."
  (agent-test--with-session-buffer "*one:~/repo/starter/:default*"
    (setq-local agent--session
                (agent-session-create :backend 'one :id "session-1"))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/attached/:default*" t)
      (let ((other (current-buffer))
            (agent-session-status-token-functions
             (list (lambda (buffer) (and (eq buffer buf) "process-1")))))
        (setq-local agent--session
                    (agent-session-create :backend 'one :id "session-2"))
        (puthash other "b" agent--session-keys)
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (memq candidate (list buf other)))
                :find-all-buffers (lambda () (list buf other))))
        (should (agent-session-set-status (buffer-name buf) 'one "Attached work"
                                          "session-2" "process-1"))
        (should (equal (agent-session-state-summary other) "Attached work"))
        (should-not (agent--session-published-status buf))
        (should-error (agent-session-set-status (buffer-name buf) 'one
                                                "Unknown session"
                                                "session-3" "process-1")
                      :type 'user-error)
        (setf (agent-session-id (agent-session buf)) nil)
        (should (agent-session-set-status (buffer-name buf) 'one "Early status"
                                          "session-3" "process-1"))
        (should (equal (agent--session-published-status buf) "Early status"))
        (should-not (agent-session-id (agent-session buf)))
        (should-error (agent-session-set-status (buffer-name buf) 'one
                                                "No token" "session-3")
                      :type 'user-error)))))

(ert-deftest agent-test-session-published-status-survives-activity-turns ()
  "Keep the status current through notification turns."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session
                (agent-session-create :backend 'one :id "session-1"))
    (agent-session-set-status (buffer-name buf) 'one "Running overnight cases")
    (agent-session-event buf 'stop)
    (agent-session-event buf 'activity)
    (should (eq agent--session-state 'busy))
    (should (equal (agent-session-state-summary buf) "Running overnight cases"))
    (agent-session-event buf 'blocked)
    (agent-session-event buf 'activity)
    (should-not (get-text-property
                 0 'face (agent-session-state-summary buf)))))

(ert-deftest agent-test-session-published-status-goes-stale-on-prompts ()
  "Keep a status after a prompt, marked stale until the agent republishes.
Most prompts start turns too short for the agent to publish in, so
clearing the status there would leave the session blank."
  (dolist (event '(submit user-submit))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (setq-local agent--session
                  (agent-session-create :backend 'one :id "session-1"))
      (agent-session-set-status (buffer-name buf) 'one "Fixing the parser")
      (agent-session-event buf 'stop)
      (agent-session-event buf event)
      (let ((status (agent-session-state-summary buf)))
        (should (equal status "Fixing the parser"))
        (should (eq (get-text-property 0 'face status)
                    'agent-session-stale-status)))
      (agent-session-set-status (buffer-name buf) 'one "Testing the parser")
      (let ((status (agent-session-state-summary buf)))
        (should (equal status "Testing the parser"))
        (should-not (get-text-property 0 'face status))))))

(ert-deftest agent-test-session-status-prefers-current-published ()
  "A current published status wins over a fresh derived one."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session-state 'busy
                agent--session-state-changed-at 100.0
                agent--session-published-status "Fixing the parser"
                agent--session-published-status-stale nil
                agent--session-published-status-at 110.0
                agent--session-derived-status (cons 120.0 "Reading init.el"))
    (should (equal (agent-session-state-summary buf) "Fixing the parser"))))

(ert-deftest agent-test-session-status-fresh-derived-beats-stale-published ()
  "In a new turn, a fresh derived status replaces the stale published one."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session-state 'busy
                agent--session-state-changed-at 200.0
                agent--session-published-status "Fixing the parser"
                agent--session-published-status-stale t
                agent--session-published-status-at 110.0
                agent--session-derived-status (cons 205.0 "Running the tests"))
    (let ((status (agent-session-state-summary buf)))
      (should (equal status "Running the tests"))
      (should-not (get-text-property 0 'face status)))))

(ert-deftest agent-test-session-status-stale-shows-most-recent ()
  "Without a current status, the more recent stale one is shown dimmed."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session-state 'awaiting-input
                agent--session-state-changed-at 300.0
                agent--session-published-status "Fixing the parser"
                agent--session-published-status-stale t
                agent--session-published-status-at 110.0
                agent--session-derived-status (cons 250.0 "Running the tests"))
    (let ((status (agent-session-state-summary buf)))
      (should (equal status "Running the tests"))
      (should (eq (get-text-property 0 'face status)
                  'agent-session-stale-status)))
    (setq-local agent--session-published-status-at 260.0)
    (should (equal (agent-session-state-summary buf) "Fixing the parser"))))

(ert-deftest agent-test-session-status-derived-from-earlier-spell-is-stale ()
  "A derived status from before the present busy spell is dimmed until replaced."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session-state 'busy
                agent--session-state-changed-at 400.0
                agent--session-derived-status (cons 350.0 "Running the tests"))
    (let ((status (agent-session-state-summary buf)))
      (should (equal status "Running the tests"))
      (should (eq (get-text-property 0 'face status)
                  'agent-session-stale-status)))
    (let ((agent-session-derived-status-functions
           (list (lambda (_) (cons 405.0 "Editing init.el")))))
      (agent--refresh-derived-status buf)
      (let ((status (agent-session-state-summary buf)))
        (should (equal status "Editing init.el"))
        (should-not (get-text-property 0 'face status))))))

(ert-deftest agent-test-session-derived-status-refresh-only-busy ()
  "The timer refreshes busy sessions and leaves waiting ones alone."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (let* ((calls 0)
           (agent-session-derived-status-functions
            (list (lambda (_) (setq calls (1+ calls)) (cons 1.0 "Working")))))
      (cl-letf (((symbol-function 'agent--find-all-buffers) (lambda () (list buf))))
        (setq-local agent--session-state 'awaiting-input)
        (agent--refresh-derived-statuses)
        (should (= calls 0))
        (setq-local agent--session-state 'busy)
        (agent--refresh-derived-statuses)
        (should (= calls 1))
        (should (equal agent--session-derived-status (cons 1.0 "Working")))))))

(ert-deftest agent-test-session-detail-label-keeps-stale-face ()
  "Render a stale status in its own face over the annotation face."
  (let ((agent-session-state-summary-functions
         (list (lambda (_) (propertize "Old work" 'face
                                       'agent-session-stale-status))))
        (agent--session-detail-widths '(0 0 10)))
    (with-temp-buffer
      (let* ((label (agent--session-detail-label (current-buffer) "name" nil))
             (start (string-search "Old work" label)))
        (should (equal (get-text-property start 'face label)
                       '(agent-session-stale-status
                         agent-session-annotation)))))))

(ert-deftest agent-test-session-published-status-uses-native-identity ()
  "Accept startup identities and reject stale publishers despite cached ids."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session (agent-session-create :backend 'one))
    (let ((native-id "current"))
      (setf (agent-backend-session-identity (agent-backend 'one))
            (lambda (_) native-id))
      (should (agent-session-set-status (buffer-name buf) 'one
                                       "Checking startup" "current"))
      (should (equal (agent-session-id agent--session) "current"))
      (setq native-id "replacement")
      (should-error (agent-session-set-status (buffer-name buf) 'one
                                             "Stale publisher" "current")
                    :type 'user-error)
      (should (agent-session-set-status (buffer-name buf) 'one
                                       "Checking replacement" "replacement"))
      (should (equal (agent-session-id agent--session) "replacement"))
      (setq native-id nil)
      (should-error (agent-session-set-status (buffer-name buf) 'one
                                             "Unknown identity" "replacement")
                    :type 'user-error))))

(ert-deftest agent-test-session-published-status-clears-on-identity-change ()
  "A replacement conversation must not inherit its predecessor's status."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (setq-local agent--session
                (agent-session-create :backend 'one :id "session-1"))
    (agent-session-set-status (buffer-name buf) 'one "Awaiting review")
    (agent--note-session-id buf "session-2")
    (should-not (agent-session-state-summary buf))))

(ert-deftest agent-test-session-state-age-preserves-transition ()
  "Duplicate events and summary updates must not reset state age."
  (with-temp-buffer
    (let ((now 100.0))
      (cl-letf (((symbol-function 'float-time) (lambda (&optional _) now)))
        (agent--session-set-state (current-buffer) 'busy)
        (setq now 225.0)
        (agent--session-set-state (current-buffer) 'busy)
        (should (equal (agent--session-state-age (current-buffer)) "2m"))
        (agent--session-set-state (current-buffer) 'awaiting-input)
        (should (equal (agent--session-state-age (current-buffer)) "0s"))))))

(ert-deftest agent-test-session-detail-columns-fit ()
  "Keep both summaries and age in the available switcher width."
  (let ((agent-session-annotation-functions
         (list (lambda (_) "Session summary")))
        (agent-session-state-summary-functions
         (list (lambda (_) "Testing the pagination fix"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (setq-local agent--session-state-changed-at (- (float-time) 125))
      (cl-letf (((symbol-function 'frame-width) (lambda (&optional _) 90)))
        (let ((label (car (agent-test--switcher-labels))))
          (should (string-match-p "Session summary +2m +Testing" label))
          (should (<= (+ (string-width label)
                         (agent--switcher-sessions-column-offset) 3) 90)))))))

(ert-deftest agent-test-session-label-is-plain-without-annotation-function ()
  "Render session labels exactly as before when nothing annotates them."
  (let ((agent-session-annotation-functions nil))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (equal (agent-test--switcher-label buf) "project")))))

(ert-deftest agent-test-session-label-appends-annotation ()
  "Append the annotation after the session name."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "Fix the parser"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (let ((label (agent-test--switcher-label buf)))
        (should (string-prefix-p "project" label))
        (should (string-suffix-p "Fix the parser" label))))))

(ert-deftest agent-test-session-annotation-is-dimmed ()
  "Carry `agent-session-annotation' on the annotation, not the name."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "Fix the parser"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (let* ((label (agent-test--switcher-label buf))
             (start (string-search "Fix" label)))
        (should (eq (get-text-property start 'face label)
                    'agent-session-annotation))
        (should-not (get-text-property 0 'face label))))))

(ert-deftest agent-test-session-annotation-collapses-whitespace ()
  "Collapse a multi-line annotation into a single line.
Form feed and vertical tab count as whitespace here too.  Emacs
displays them as ^L and ^K, so letting them through would put control
characters in the menu, which is the layout damage collapsing
whitespace exists to prevent."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "Fix the\n  parser\n"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (string-suffix-p "Fix the parser"
                               (agent-test--switcher-label buf)))))
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "Fix the\f \vparser"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (string-suffix-p "Fix the parser"
                               (agent-test--switcher-label buf))))))

(ert-deftest agent-test-session-annotation-lets-errors-surface ()
  "Let an error from the annotation function reach the caller.
Catching it would leave the switcher quietly unannotated, hiding a
broken integration rather than reporting it."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) (error "Annotation function failed")))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should-error (agent-test--switcher-label buf)))))

(ert-deftest agent-test-session-annotation-takes-the-first-answer ()
  "Take the first non-nil answer, passing over functions that decline.
The hook exists so several sources can offer an annotation; a function
that returns nil must leave the session to the ones after it rather
than settling it as unannotated."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) nil)
               (lambda (_buffer) "second answer")
               (lambda (_buffer) "third answer"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (string-suffix-p "second answer"
                               (agent-test--switcher-label buf))))))

(ert-deftest agent-test-session-annotation-stops-at-the-first-answer ()
  "Leave later functions uncalled once one has answered.
`run-hook-with-args-until-success' stops at the first non-nil answer,
so a costly provider installed behind a cheap one is not paid for."
  (let* ((called nil)
         (agent-session-annotation-functions
          (list (lambda (_buffer) "first answer")
                (lambda (_buffer) (setq called t) "second answer"))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (string-suffix-p "first answer"
                               (agent-test--switcher-label buf)))
      (should-not called))))

(ert-deftest agent-test-blank-annotation-counts-as-none ()
  "Treat a blank annotation as no annotation, leaving the label plain."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "   "))))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (equal (agent-test--switcher-label buf) "project")))))

(ert-deftest agent-test-session-annotation-is-truncated ()
  "Truncate an annotation that exceeds the available width."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "A very long annotation that will not fit")))
        (agent-session-annotation-max-width 10))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (let* ((label (agent-test--switcher-label buf))
             (annotation (substring label (1+ (length "project")))))
        (should (<= (string-width annotation) 10))
        (should (string-suffix-p (truncate-string-ellipsis) annotation))))))

(ert-deftest agent-test-zero-width-cap-leaves-the-label-bare ()
  "Render the bare label when the width cap leaves no room at all.
A cap of zero is a legal `natnum', and spending padding and a
separator on an empty annotation would render a label with trailing
whitespace and nothing after it."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) "A summary with nowhere to go")))
        (agent-session-annotation-max-width 0))
    (agent-test--with-session-buffer "*one:~/repo/project/:default*"
      (should (equal (agent--session-label buf 20 0) "project")))))

(ert-deftest agent-test-session-annotations-align-across-accounts ()
  "Start every annotation at one column, whatever account it belongs to.
Accounts of unequal width would leave the annotations ragged unless
the account column is padded as well."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq))
        (agent-session-annotation-functions
         (list (lambda (_buffer) "summary"))))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/a/:default*" t)
      (let ((short (current-buffer)))
        (with-temp-buffer
          (rename-buffer "*one:~/repo/much-longer-name/:default*" t)
          (let ((long (current-buffer)))
            (apply #'agent-register-backend
                   'one
                   (agent-test--backend
                    :buffer-p (lambda (candidate)
                                (memq candidate (list short long)))
                    :find-all-buffers (lambda () (list short long))))
            (with-current-buffer short
              (setq-local agent--session
                          (agent-session-create :backend 'one
                                                :account "work")))
            (with-current-buffer long
              (setq-local agent--session
                          (agent-session-create :backend 'one
                                                :account "personal")))
            (puthash short "a" agent--session-keys)
            (puthash long "s" agent--session-keys)
            (let ((labels (agent-test--switcher-labels)))
              (should (= (length labels) 2))
              (should (apply #'= (mapcar (lambda (label)
                                           (string-search "summary" label))
                                         labels))))))))))

(ert-deftest agent-test-session-annotations-align-on-display-columns ()
  "Start annotations at one display column, not one character index.
A double-width name fills more columns than it has characters, so
padding it by character count leaves its annotation further right than
everyone else's.  Measure the display width of the text before each
annotation: a character index would agree across these two labels even
when the columns they land on do not."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq))
        (agent-session-annotation-functions
         (list (lambda (_buffer) "summary"))))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/ab/:default*" t)
      (let ((narrow (current-buffer)))
        (with-temp-buffer
          (rename-buffer "*one:~/repo/日本語/:default*" t)
          (let ((wide (current-buffer)))
            (apply #'agent-register-backend
                   'one
                   (agent-test--backend
                    :buffer-p (lambda (candidate)
                                (memq candidate (list narrow wide)))
                    :find-all-buffers (lambda () (list narrow wide))))
            (puthash narrow "a" agent--session-keys)
            (puthash wide "s" agent--session-keys)
            ;; Guard the premise: without double-width characters this
            ;; test would pass whatever the padding counted.
            (should (= (string-width "日本語") 6))
            (let ((columns (mapcar #'agent-test--annotation-column
                                   (agent-test--switcher-labels))))
              (should (= (length columns) 2))
              (should (apply #'= columns)))))))))

(ert-deftest agent-test-menu-mixes-annotated-and-plain-sessions ()
  "Clear every name in the menu, including the ones with no annotation.
The plain session's name is the longest here, so the column the other
two annotations share has to start beyond it.  The plain label itself
is still bare: the pad decides where annotations start, not how a
label without one ends."
  (let* ((agent-backends nil)
         (agent--session-keys (make-hash-table :test 'eq))
         (agent-session-annotation-functions
          (list (lambda (buffer)
                  (unless (string-match-p "plain" (buffer-name buffer))
                    "summary"))))
         (buffers (mapcar #'generate-new-buffer
                          '("*one:~/repo/ab/:default*"
                            "*one:~/repo/longer/:default*"
                            "*one:~/repo/plain-and-much-longer/:default*"
                            "*one:~/repo/plain-short/:default*"))))
    (unwind-protect
        (progn
          (apply #'agent-register-backend
                 'one
                 (agent-test--backend
                  :buffer-p (lambda (candidate) (memq candidate buffers))
                  :find-all-buffers (lambda () buffers)))
          (cl-loop for buf in buffers
                   for key in '("a" "s" "d" "f")
                   do (puthash buf key agent--session-keys))
          (let* ((labels (agent-test--switcher-labels))
                 (annotated (seq-filter (lambda (label)
                                          (string-search "summary" label))
                                        labels))
                 (columns (mapcar #'agent-test--annotation-column
                                  annotated)))
            (should (= (length labels) 4))
            (should (= (length annotated) 2))
            ;; Each plain label is exactly its name: no padding, no
            ;; separator, no trailing whitespace.  The short one is
            ;; what makes this bite -- padding the longest name in the
            ;; menu adds nothing, so it would pass either way.
            (should (member "plain-and-much-longer" labels))
            (should (member "plain-short" labels))
            (should (apply #'= columns))
            ;; The shared column clears every name in the menu, the
            ;; unannotated ones included.
            (should (> (car columns)
                       (string-width "plain-and-much-longer")))))
      (mapc #'kill-buffer buffers))))

(ert-deftest agent-test-session-label-pad-counts-unannotated-sessions ()
  "Pad for every session, annotated or not.
The annotations share one column, and it has to clear every name in
the menu: a name measured out of the pad would run past that column
and leave the name list ragged.  So a session with nothing after it
still widens the pad, even though it is not itself padded."
  (let ((agent-session-annotation-functions
         (list (lambda (_buffer) nil))))
    (agent-test--with-session-buffer "*one:~/repo/much-longer-name/:default*"
      (should (= (agent--session-label-pad)
                 (string-width "much-longer-name"))))))

;;;; Display state

(ert-deftest agent-test-display-state-unknown-before-any-event ()
  "Report unknown for sessions that have never seen a session event.
Reporting busy here would present the `defvar-local' initializer as an
observation."
  (let ((agent-backends nil))
    (with-temp-buffer
      (should (eq (agent-session-display-state (current-buffer)) 'unknown)))))

(ert-deftest agent-test-display-state-busy-after-submit ()
  "Report busy once a submit event has been observed."
  (let ((agent-backends nil))
    (with-temp-buffer
      (agent-session-event (current-buffer) 'submit)
      (should (eq (agent-session-display-state (current-buffer)) 'busy)))))

(ert-deftest agent-test-unknown-session-is-not-waiting ()
  "Do not offer unknown sessions to `agent-jump-to-waiting'."
  (let ((agent-backends nil))
    (with-temp-buffer
      (should-not (agent--session-waiting-p (current-buffer))))))

(ert-deftest agent-test-display-state-waiting-after-awaiting-input ()
  "Report waiting once the session state machine awaits input."
  (let ((agent-backends nil))
    (with-temp-buffer
      (setq-local agent--session-state 'awaiting-input)
      (should (eq (agent-session-display-state (current-buffer)) 'waiting)))))

(ert-deftest agent-test-display-state-busy-backend-suppresses-stale-waiting ()
  "Suppress stale waiting state while the backend reports busy."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :busy-p (lambda (_buffer) t)))
        (setq-local agent--session-state 'awaiting-input)
        (should (eq (agent-session-display-state buf) 'busy))))))

(ert-deftest agent-test-display-state-background-tasks-mark-amber ()
  "Report background-waiting for waiting sessions with background work."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :background-tasks-p (lambda (_buffer) t)))
        (setq-local agent--session-state 'awaiting-input)
        (should (eq (agent-session-display-state buf)
                    'background-waiting))))))

(ert-deftest agent-test-display-state-steering-overrides-busy ()
  "Report background-waiting for busy sessions accepting steering input."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :waiting-p (lambda (_buffer) t)
          :busy-p (lambda (_buffer) t)
          :background-tasks-p (lambda (_buffer) t)))
        (should (eq (agent-session-display-state buf)
                    'background-waiting))))))

(ert-deftest agent-test-jump-to-waiting-picks-most-recent ()
  "Jump to the session that most recently started waiting."
  (let ((agent-backends nil)
        (a (generate-new-buffer "agent-wait-a"))
        (b (generate-new-buffer "agent-wait-b"))
        switched)
    (unwind-protect
        (progn
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :buffer-p (lambda (candidate) (memq candidate (list a b)))
            :find-all-buffers (lambda () (list a b))))
          (with-current-buffer a
            (setq-local agent--session-state 'awaiting-input)
            (setq-local agent--session-state-changed-at 100.0))
          (with-current-buffer b
            (setq-local agent--session-state 'awaiting-input)
            (setq-local agent--session-state-changed-at 200.0))
          (cl-letf (((symbol-function 'switch-to-buffer)
                     (lambda (buffer) (setq switched buffer))))
            (agent-jump-to-waiting))
          (should (eq switched b)))
      (kill-buffer a)
      (kill-buffer b))))

(ert-deftest agent-test-waiting-with-background-work-displays-amber ()
  "Use the background-waiting state when the backend reports work."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :find-all-buffers (lambda () (list buf))
          :background-tasks-p (lambda (_buffer) t)))
        (setq-local agent--session-state 'awaiting-input)
        (should (eq (agent-session-display-state buf 'one)
                    'background-waiting))))))

;;;; Skills

(ert-deftest agent-test-run-skill-distinguishes-backends ()
  "Run the selected backend skill when names collide."
  (let* ((agent-backends nil)
         (dir-one (make-temp-file "agent-skills-one" t))
         (dir-two (make-temp-file "agent-skills-two" t))
         ran)
    (unwind-protect
        (progn
          (dolist (dir (list dir-one dir-two))
            (make-directory (expand-file-name "audit" dir) t)
            (with-temp-file (expand-file-name "audit/SKILL.md" dir)
              (insert "---\nname: audit\n---\nAudit.\n")))
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :label "One"
            :skill-roots (lambda () (list (cons dir-one 'file)))
            :run-prompt (cl-function
                         (lambda (prompt &key directory callback)
                           (ignore directory callback)
                           (setq ran (list 'one prompt))))))
          (apply #'agent-register-backend
           'two
           (agent-test--backend
            :label "Two"
            :skill-roots (lambda () (list (cons dir-two 'file)))
            :run-prompt (cl-function
                         (lambda (prompt &key directory callback)
                           (ignore directory callback)
                           (setq ran (list 'two prompt))))))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (&rest _args) "audit [Two]")))
            (agent-run-skill)
            (should (eq (car ran) 'two))
            (should (string-match-p "audit" (cadr ran)))))
      (delete-directory dir-one t)
      (delete-directory dir-two t))))

(ert-deftest agent-test-skill-result-does-not-modify-new-user-buffer ()
  "Display skill output in a result buffer, not an unrelated new buffer."
  (let ((unrelated (get-buffer-create "*agent-unrelated*"))
        (result-buffer "*Agent skill: proofread*"))
    (unwind-protect
        (progn
          (with-current-buffer unrelated
            (erase-buffer)
            (insert "#+title: User buffer\nBody\n"))
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
            (agent--display-skill-result "proofread" "ok" nil))
          (with-current-buffer unrelated
            (should (equal (buffer-string) "#+title: User buffer\nBody\n")))
          (should (get-buffer result-buffer)))
      (when (buffer-live-p unrelated)
        (kill-buffer unrelated))
      (when-let* ((buf (get-buffer result-buffer)))
        (kill-buffer buf)))))

(ert-deftest agent-test-force-kill-buffer-ignores-query-functions ()
  "Kill buffers even when unrelated query functions would veto it."
  (let ((buf (generate-new-buffer "agent-force-kill-test")))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (add-hook 'kill-buffer-query-functions (lambda () nil) nil t))
          (agent--force-kill-buffer buf)
          (should-not (buffer-live-p buf)))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest agent-test-add-process-exit-hook-composes-with-sentinel ()
  "Run the original sentinel and stacked exit hooks once each on exit."
  (let* ((buf (generate-new-buffer " *agent-exit-hook*"))
         (events nil)
         (proc (make-process :name "agent-exit-hook-test" :buffer buf
                             :command '("true") :connection-type 'pipe)))
    (unwind-protect
        (progn
          (set-process-sentinel proc (lambda (_p _e) (push 'orig events)))
          (agent--add-process-exit-hook
           buf (lambda (_buffer) (push 'hook events)))
          (agent--add-process-exit-hook
           buf (lambda (_buffer) (push 'hook2 events)))
          (while (process-live-p proc)
            (accept-process-output proc 0.1))
          (with-timeout (2 (ert-fail "sentinel never ran"))
            (while (< (length events) 3)
              (sit-for 0.05)))
          (should (= (length events) 3))
          (should (memq 'orig events))
          (should (memq 'hook events))
          (should (memq 'hook2 events)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest agent-test-setup-kill-on-exit-honors-before-kill-check ()
  "Do not kill the buffer when the backend before-kill-check vetoes."
  (let ((agent-backends nil)
        (hook-fn nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :before-kill-check (lambda (_buffer) nil)))
        (cl-letf (((symbol-function 'get-buffer-process)
                   (lambda (_b) 'fake-proc))
                  ((symbol-function 'agent--add-process-exit-hook)
                   (lambda (_buffer fn) (setq hook-fn fn))))
          (agent-setup-kill-on-exit))
        (funcall hook-fn buf)
        (should (buffer-live-p buf))))))

(ert-deftest agent-test-setup-kill-on-exit-keeps-a-failed-session ()
  "Keep the buffer of a session whose process exits with an error code."
  (agent-test--kill-on-exit-after '("false")
    (lambda (buf) (should (buffer-live-p buf)))))

(ert-deftest agent-test-setup-kill-on-exit-kills-a-finished-session ()
  "Kill the buffer of a session whose process exits successfully."
  (agent-test--kill-on-exit-after '("true")
    (lambda (buf) (should-not (buffer-live-p buf)))))

(defun agent-test--kill-on-exit-after (command check)
  "Run COMMAND as a session process with kill-on-exit, then call CHECK.
CHECK receives the session buffer once the process has exited and its
sentinel has run."
  (let ((agent-backends nil)
        (buf (generate-new-buffer "*one:~/repo/project/:default*")))
    (unwind-protect
        (with-current-buffer buf
          (apply #'agent-register-backend
                 'one
                 (agent-test--backend
                  :buffer-p (lambda (candidate) (eq candidate buf))))
          (let ((proc (make-process :name "agent-kill-on-exit-test" :buffer buf
                                    :command command :connection-type 'pipe
                                    :sentinel #'ignore))
                (inhibit-message t))
            (agent-setup-kill-on-exit)
            (while (process-live-p proc)
              (accept-process-output proc 0.1))
            (sit-for 0.2)
            (funcall check buf)))
      (when (buffer-live-p buf)
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf))))))

(ert-deftest agent-test-exit-runs-before-exit-functions ()
  "Abort exit when a before-exit function returns nil."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        ran
        seen)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (add-hook 'agent-before-exit-functions
                  (lambda (backend buffer)
                    (setq seen (list backend buffer))
                    nil))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq ran t))))
          (agent-exit))
        (should (equal seen (list 'one buf)))
        (should-not ran)))))

(ert-deftest agent-test-exit-proceeds-after-before-exit-functions ()
  "Exit when every before-exit function returns non-nil."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        ran)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (add-hook 'agent-before-exit-functions (lambda (_backend _buffer) t))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq ran t))))
          (agent-exit))
        (should ran)))))

(ert-deftest agent-test-exit-snoozes-session-before-chain ()
  "Snooze the session before the before-exit functions run."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        snoozed-during-chain)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (add-hook 'agent-before-exit-functions
                  (lambda (_backend buffer)
                    (setq snoozed-during-chain
                          (agent-session-snoozed-p buffer))
                    nil))
        (agent-exit)
        (should snoozed-during-chain)
        (should (agent-session-snoozed-p buf))
        ;; A repeated exit request keeps the session snoozed.
        (agent-exit)
        (should (agent-session-snoozed-p buf))))))

(ert-deftest agent-test-exit-sends-session-to-background ()
  "Move the session off its window, which stays, before the chain runs."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        (other (generate-new-buffer "*agent-exit-other*"))
        shown-during-chain)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer other)
          (with-temp-buffer
            (rename-buffer "*one:~/repo/project/:default*" t)
            (let ((buf (current-buffer))
                  (window (selected-window)))
              (switch-to-buffer buf)
              (apply #'agent-register-backend
                     'one
                     (agent-test--backend
                      :buffer-p (lambda (candidate) (eq candidate buf))))
              (add-hook 'agent-before-exit-functions
                        (lambda (_backend buffer)
                          (setq shown-during-chain
                                (get-buffer-window-list buffer nil t))
                          nil))
              (with-current-buffer buf
                (agent-exit))
              (should-not shown-during-chain)
              (should (window-live-p window))
              (should (eq (window-buffer window) other))
              (should (eq (car (last (buffer-list))) buf)))))
      (kill-buffer other))))

(ert-deftest agent-test-exit-declined-confirmation-leaves-session-unsnoozed ()
  "Do not snooze the session when the exit is declined at confirmation."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent--confirm-no-captured-prompts)
                   (lambda (&rest _) nil)))
          (agent-exit))
        (should-not (agent-session-snoozed-p buf))))))

(ert-deftest agent-test-exit-buffer-skips-skills-on-request ()
  "`agent-exit-buffer' drops the before-exit skills only when asked."
  (let ((agent-backends nil)
        (agent-before-exit-functions (list #'agent-run-skill-before-exit))
        chains)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent--run-before-exit-functions)
                   (lambda (&rest _) (push agent-before-exit-functions chains) t))
                  ((symbol-function 'agent--exit-session) #'ignore)
                  ((symbol-function 'agent-capture-pending-count)
                   (lambda (&rest _) 0)))
          (agent-exit-buffer buf)
          (agent-exit-buffer buf t))
        (should (equal chains (list nil (list #'agent-run-skill-before-exit))))
        (should-not (buffer-local-value 'agent-warn-kill-with-branches buf))))))

(ert-deftest agent-test-exit-buffer-refuses-captured-prompts ()
  "`agent-exit-buffer' refuses, rather than prompts, over captured prompts."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent-capture-pending-count)
                   (lambda (&rest _) 2))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_) (error "Should not exit"))))
          (should-error (agent-exit-buffer buf) :type 'user-error))
        (should-not (agent-session-snoozed-p buf))))))

(ert-deftest agent-test-free-instance-name ()
  "A new session gets the default instance only when none runs there."
  (let ((buffers (list (cons 'one "~/a/") (cons 'one "~/a/")
                       (cons 'two "~/b/")))
        (instances '(nil "new-1" nil)))
    (cl-letf (((symbol-function 'agent-session-buffers)
               (lambda () (number-sequence 0 2)))
              ((symbol-function 'agent-session)
               (lambda (i)
                 (agent-session-create :backend (car (nth i buffers))
                                       :directory (cdr (nth i buffers))
                                       :instance (nth i instances)))))
      (should (equal (agent--free-instance-name 'one "~/a/" "new") "new-2"))
      (should (equal (agent--free-instance-name 'two "~/b/" "new") "new-1"))
      (should-not (agent--free-instance-name 'two "~/a/" "new")))))

(ert-deftest agent-test-start-session-in-uses-directory ()
  "`agent-start-session-in' starts BACKEND in DIRECTORY, unprompted."
  (let ((agent-backends nil)
        started)
    (apply #'agent-register-backend 'one (agent-test--backend))
    (cl-letf (((symbol-function 'agent-start-session)
               (lambda (session &rest _) (setq started session) 'buffer)))
      (should (eq (agent-start-session-in "~/somewhere/" 'one) 'buffer))
      (should-error (agent-start-session-in "~/somewhere/" 'nope)
                    :type 'user-error))
    (should (eq (agent-session-backend started) 'one))
    (should (equal (agent-session-directory started) "~/somewhere/"))
    (should-not (agent-session-instance started))
    (should-not (agent-session-account started))))

(ert-deftest agent-test-start-session-in-uses-chosen-account ()
  "`agent-start-session-in' runs under a chosen account, routing a pool."
  (let ((agent-backends nil)
        started)
    (apply #'agent-register-backend 'one (agent-test--backend))
    (cl-letf (((symbol-function 'agent-start-session)
               (lambda (session &rest _) (setq started session) 'buffer))
              ((symbol-function 'agent-account-selection-names)
               (lambda (_) '("pool" "work")))
              ((symbol-function 'agent-account-pool-p)
               (lambda (_ name) (equal name "pool")))
              ((symbol-function 'agent-account-route) (lambda (&rest _) "work"))
              ((symbol-function 'agent-account-home) (lambda (&rest _) "~/h/")))
      (agent-start-session-in "~/somewhere/" 'one "work")
      (should (equal (agent-session-account started) "work"))
      (agent-start-session-in "~/somewhere/" 'one "pool")
      (should (equal (agent-session-account started) "work"))
      (should-error (agent-start-session-in "~/somewhere/" 'one "nope")
                    :type 'user-error))))

(ert-deftest agent-test-start-session-beside-uses-session-directory ()
  "`agent-start-session-beside' starts in the session's directory."
  (let ((agent-backends nil)
        started)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent-start-session)
                   (lambda (session &rest _) (setq started session) buf)))
          (should (eq (agent-start-session-beside buf 'one) buf))
          (should-error (agent-start-session-beside buf 'nope)
                        :type 'user-error))
        (should (eq (agent-session-backend started) 'one))
        (should (equal (agent-session-directory started)
                       (agent-session-directory (agent-session buf))))))))

(ert-deftest agent-test-exit-runs-configured-skills-without-threshold ()
  "Run configured skills on every normal exit regardless of session age."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        (agent-before-exit-skill-name "session-retro")
        submitted)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :submit (lambda (command _buffer) (push command submitted))
          :skill-command-prefix "$"))
        (add-hook 'agent-before-exit-functions #'agent-run-skill-before-exit)
        (setq-local agent--session-state 'awaiting-input)
        (should-not (boundp 'agent-before-exit-skill-min-duration-seconds))
        (unwind-protect
            (progn
              (agent-exit)
              (should (equal submitted '("$session-retro"))))
          (agent--before-exit-reset))))))

(ert-deftest agent-test-exit-without-skills-skips-before-exit-skills ()
  "Exit normally without submitting configured before-exit skills."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        (agent-before-exit-skill-names '("update-log"))
        other-ran
        submitted)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :submit (lambda (command _buffer) (push command submitted))
          :skill-command-prefix (lambda () "$")))
        (add-hook 'agent-before-exit-functions #'agent-run-skill-before-exit)
        (add-hook 'agent-before-exit-functions
                  (lambda (_backend _buffer) (setq other-ran t)))
        (setq-local agent--before-exit '(:queue ("update-log") :state running))
        (setq-local agent--session-state 'awaiting-input)
        (agent-exit-without-skills)
        (should (equal submitted '("/exit")))
        (should other-ran)
        (should agent--before-exit)))))

(ert-deftest agent-test-exit-confirms-when-captured-prompts-pending ()
  "Abort exit when pending captured prompts exist and confirmation is declined."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        prompted
        ran)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (let ((file (agent-capture--file 'one buf)))
              (make-directory (file-name-directory file) t)
              (with-temp-file file
                (insert "* Prompt A\n\nAlpha\n")))
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (prompt)
                         (setq prompted prompt)
                         nil))
                      ((symbol-function 'agent--exit-session)
                       (lambda (_buffer) (setq ran t))))
              (agent-exit))
            (should (string-match-p "1 captured prompt" prompted))
            (should-not ran)))
      (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-exit-skips-capture-confirmation-without-prompts ()
  "Do not prompt for capture confirmation when no captured prompts exist."
  (let ((agent-backends nil)
        (agent-before-exit-functions nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        prompted
        ran)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (_prompt)
                         (setq prompted t)
                         nil))
                      ((symbol-function 'agent--exit-session)
                       (lambda (_buffer) (setq ran t))))
              (agent-exit))
            (should-not prompted)
            (should ran)))
      (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-restart-keeps-captured-prompts-unprompted ()
  "Restarting a session with captured prompts neither asks nor loses them."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        killed)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :session-identity (lambda (_buffer) "sid-123")))
            (let ((file (agent-capture--file 'one buf)))
              (make-directory (file-name-directory file) t)
              (with-temp-file file
                (insert "* Prompt A\n\nAlpha\n")))
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (&rest _) (ert-fail "Unexpected prompt")))
                      ((symbol-function 'agent-restart--account)
                       (lambda (&rest _) nil))
                      ((symbol-function 'agent-start-session)
                       (lambda (&rest _) buf))
                      ((symbol-function 'agent--force-kill-buffer)
                       (lambda (_buffer) (setq killed t))))
              (agent-restart))
            (should killed)
            (should (= (agent-capture-pending-count 'one buf) 1))))
      (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-restart-resumes-with-session-identity ()
  "Restart resumes the exact session id, still snoozed if it was."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        (new (generate-new-buffer " *agent-restarted*"))
        killed
        resumed)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :session-identity (lambda (_buffer) "sid-123")))
            (cl-letf (((symbol-function 'agent--force-kill-buffer)
                       (lambda (_buffer) (setq killed t)))
                      ((symbol-function 'agent-restart--account)
                       (lambda (_backend _account _directory) nil))
                      ((symbol-function 'agent-start-session)
                       (cl-function
                        (lambda (session &key initial-prompt resume-id)
                          (ignore initial-prompt)
                          (setq resumed (list (agent-session-backend session)
                                              resume-id))
                          new))))
              (agent-toggle-snooze buf)
              (agent-restart))
            (should killed)
            (should (equal resumed '(one "sid-123")))
            (should (agent-session-snoozed-p new))))
      (kill-buffer new)
      (delete-directory agent-prompt-capture-directory t))))

;; A session started for a task shows the task's name even when it is
;; alone in its directory, and has to keep showing it afterwards.
(ert-deftest agent-test-restart-keeps-a-session-named ()
  "Restart a named session into one that is still named."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        (new (generate-new-buffer " *agent-restarted*")))
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:fix-it*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :session-identity (lambda (_buffer) "sid-123")))
            (cl-letf (((symbol-function 'agent--force-kill-buffer) #'ignore)
                      ((symbol-function 'agent-restart--account)
                       (lambda (_backend _account _directory) nil))
                      ((symbol-function 'agent-start-session)
                       (lambda (&rest _) new)))
              (agent--mark-named buf t)
              (agent-restart))
            (should (buffer-local-value 'agent--named new))))
      (kill-buffer new)
      (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-start-named-session-shows-its-name ()
  "Start a session under a given name and show that name when it is alone.
A live session holding the name makes it NAME-N.  A session started
without a name shows its project alone."
  (let ((agent-backends nil)
        (agent-account-directory-rules nil)
        buffers)
    (unwind-protect
        (progn
          (apply #'agent-register-backend
                 'one
                 (agent-test--backend
                  :buffer-p (lambda (&optional b) (memq b buffers))
                  :find-all-buffers (lambda () buffers)
                  :start-session
                  (lambda (session &rest _)
                    (let ((buffer (generate-new-buffer " *agent-named*")))
                      (agent--set-session buffer session)
                      (push buffer buffers)
                      buffer))))
          (cl-letf (((symbol-function 'agent-session-buffers)
                     (lambda () buffers))
                    ((symbol-function 'read-string)
                     (lambda (&rest _) (error "Asked for a name"))))
            (let ((plain (agent-start-session
                          (agent-session-create :backend 'one
                                                :directory "/tmp/plain/")))
                  (first (agent--start-named-session
                          (agent-session-create :backend 'one
                                                :directory "/tmp/repo/")
                          "fix-it"))
                  (second (agent--start-named-session
                           (agent-session-create :backend 'one
                                                 :directory "/tmp/repo/")
                           "fix-it" :initial-prompt "Go")))
              (should (equal (agent-display-name plain) "plain"))
              (should-not (buffer-local-value 'agent--named plain))
              (should (equal (agent-display-name first) "repo:fix-it"))
              (should (equal (agent-display-name second) "repo:fix-it-1"))
              (kill-buffer second)
              (setq buffers (delq second buffers))
              (agent--refresh-display-names)
              (should (equal (agent-display-name first) "repo:fix-it"))
              (should (eq (plist-get (agent--session-user-state first) :named)
                          'task)))))
      (mapc #'kill-buffer (seq-filter #'buffer-live-p buffers)))))

(ert-deftest agent-test-restart-without-identity-does-not-kill ()
  "Restart refuses to kill the buffer when no session id exists."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        killed)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :session-identity (lambda (_buffer) nil)))
            (cl-letf (((symbol-function 'agent--force-kill-buffer)
                       (lambda (_buffer) (setq killed t))))
              (should-error (agent-restart) :type 'user-error))
            (should-not killed)))
      (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-restart-logged-out-account-does-not-kill ()
  "Restart refuses to kill the buffer when the account is logged out."
  (let* ((home (make-temp-file "agent-test-account" t))
         (agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (agent-account--current (make-hash-table :test #'eq))
         killed
         started)
    (puthash 'one "work" agent-account--current)
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :session-identity (lambda (_buffer) "sid-123")
              :accounts `(("work" . ,home))
              :credential-file "auth.json"
              :start-session (lambda (&rest _) (setq started t))))
            (cl-letf (((symbol-function 'agent--force-kill-buffer)
                       (lambda (_buffer) (setq killed t))))
              (should-error (agent-restart) :type 'user-error))
            (should-not killed)
            (should-not started)
            (should (buffer-live-p buf))))
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory home t))))

(ert-deftest agent-test-restart-account-without-selection-does-not-prompt ()
  "Restart a session that ran without an account without forcing one.
Neither the session nor the persisted selection names an account, so the
restart reuses the backend's ambient default instead of prompting for --
and globally persisting -- an account the session never had."
  (let* ((home (make-temp-file "agent-test-account" t))
         (agent-backends nil)
         (agent-account--current (make-hash-table :test #'eq))
         prompted)
    (unwind-protect
        (progn
          (apply #'agent-register-backend
           'one
           (agent-test--backend :accounts `(("work" . ,home))))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (&rest _) (setq prompted t) "work"))
                    ((symbol-function 'agent-account-set)
                     (lambda (&rest _) (setq prompted t) "work")))
            (should-not (agent-restart--account 'one nil)))
          (should-not prompted))
      (delete-directory home t))))

(ert-deftest agent-test-restart-account-routes-selected-pool ()
  "Restart routes away from an exhausted member without prompting."
  (let* ((home (make-temp-file "agent-test-account" t))
         (agent-backends nil)
         (agent-account--current (make-hash-table :test #'eq))
         (agent-account--routed (make-hash-table :test #'equal))
         (agent-usage--data (make-hash-table :test #'equal))
         (agent-usage-cache-file (expand-file-name "usage" home)))
    (unwind-protect
        (progn
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :accounts `(("e1" :home ,home :pool "p")
                        ("e2" :home ,home :pool "p"))))
          (puthash 'one "p" agent-account--current)
          (puthash '(one . "p") "e2" agent-account--routed)
          (agent-usage-record 'one "e1" '(:weekly-pct 30.0))
          (agent-usage-record 'one "e2" '(:weekly-pct 100.0))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (&rest _) (ert-fail "Unexpected account prompt")))
                    ((symbol-function 'agent-usage-refresh-pool) #'ignore))
            (should (equal (agent-restart--account 'one "e2") "e1"))
            (should (equal (agent-restart--account 'one "e1") "e1"))
            (should (equal (agent-account-current 'one) "p"))))
      (delete-directory home t))))

(ert-deftest agent-test-restart-account-prompts-outside-selected-pool ()
  "A selected pool does not silently replace an unrelated session account."
  (let ((agent-backends nil)
        (agent-account--current (make-hash-table :test #'eq))
        choices)
    (apply #'agent-register-backend
     'one
     (agent-test--backend
      :accounts '(("e1" :home "/tmp/e1" :pool "p")
                  ("personal" :home "/tmp/personal"))))
    (puthash 'one "p" agent-account--current)
    (cl-letf (((symbol-function 'agent-account-route) (lambda (&rest _) "e1"))
              ((symbol-function 'completing-read)
               (lambda (_prompt candidates &rest _)
                 (setq choices candidates)
                 "personal")))
      (should (equal (agent-restart--account 'one "personal") "personal"))
      (should (equal choices '("e1" "personal"))))))

(ert-deftest agent-test-restart-account-uses-directory-rule ()
  "A directory rule, not the persisted selection, decides the restart account."
  (let* ((root (file-name-as-directory (make-temp-file "agent-test-rule" t)))
         (agent-backends nil)
         (agent-account--current (make-hash-table :test #'eq))
         (agent-account-directory-rules `((,root . "work"))))
    (unwind-protect
        (progn
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :accounts '(("work" :home "/tmp/work")
                        ("personal" :home "/tmp/personal"))))
          (puthash 'one "personal" agent-account--current)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (&rest _) (ert-fail "Unexpected account prompt"))))
            (should (equal (agent-restart--account 'one "work" root) "work"))))
      (delete-directory root t))))

(ert-deftest agent-test-restart-reroutes-with-session-identity ()
  "Rerouting changes the account while retaining the conversation identity."
  (let ((agent-backends nil)
        (agent-account--current (make-hash-table :test #'eq))
        killed resumed)
    (with-temp-buffer
      (setq-local agent--session
                  (agent-session-create :backend 'one :account "e2"
                                        :directory "~/repo/" :instance "test"
                                        :id "sid-123"))
      (apply #'agent-register-backend
       'one
       (agent-test--backend
        :accounts '(("e1" :home "/tmp/e1" :pool "p")
                    ("e2" :home "/tmp/e2" :pool "p"))
        :session-identity (lambda (_buffer) "sid-123")))
      (puthash 'one "p" agent-account--current)
      (cl-letf (((symbol-function 'agent-account-route) (lambda (&rest _) "e1"))
                ((symbol-function 'agent--confirm-no-captured-prompts)
                 (lambda (&rest _) t))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) (ert-fail "Unexpected account prompt")))
                ((symbol-function 'agent--force-kill-buffer)
                 (lambda (_buffer) (setq killed t)))
                ((symbol-function 'agent-start-session)
                 (lambda (session &rest options)
                   (setq resumed
                         (list (agent-session-account session)
                               (agent-session-directory session)
                               (agent-session-instance session)
                               (plist-get options :resume-id)))
                   (current-buffer))))
        (agent-restart))
      (should killed)
      (should (equal resumed '("e1" "~/repo/" "test" "sid-123"))))))

(ert-deftest agent-test-restart-without-restart-options-omits-extras ()
  "Restart backends lacking restart-options with only the resume id."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
        (captured 'unset))
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/project/:default*" t)
          (let ((buf (current-buffer)))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :session-identity (lambda (_buffer) "sid-123")))
            (cl-letf (((symbol-function 'agent--force-kill-buffer) #'ignore)
                      ((symbol-function 'agent-restart--account)
                       (lambda (_backend _account _directory) nil))
                      ((symbol-function 'agent-start-session)
                       (lambda (_session &rest options)
                         (setq captured options)
                         buf)))
              (agent-restart))
            (should (equal captured '(:resume-id "sid-123")))))
      (delete-directory agent-prompt-capture-directory t))))

;;;; Restart with account

(defmacro agent-test--with-restartable-session (&rest body)
  "Run BODY in a session of backend `one' whose account is \"e2\".
Backend `one' has accounts e1 and e2 in pool p and personal outside it.
Inside BODY, `killed' and `resumed' record the kill and the resumed
session's account and id, and `synced' the synced selections."
  (declare (indent 0))
  `(let ((agent-backends nil)
         (agent-account--current (make-hash-table :test #'eq))
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         killed resumed synced)
     (unwind-protect
         (with-temp-buffer
           (setq-local agent--session
                       (agent-session-create :backend 'one :account "e2"
                                             :directory "~/repo/"
                                             :instance "test"
                                             :id "sid-123"))
           (apply #'agent-register-backend
            'one
            (agent-test--backend
             :accounts '(("e1" :home "/tmp/e1" :pool "p")
                         ("e2" :home "/tmp/e2" :pool "p")
                         ("personal" :home "/tmp/personal"))
             :session-identity (lambda (_buffer) "sid-123")))
           (puthash 'one "e2" agent-account--current)
           (cl-letf (((symbol-function 'agent-account--save) #'ignore)
                     ((symbol-function 'agent-account-sync-selection)
                      (lambda (_backend selection) (push selection synced)))
                     ((symbol-function 'completing-read)
                      (lambda (&rest _) (ert-fail "Unexpected prompt")))
                     ((symbol-function 'yes-or-no-p)
                      (lambda (&rest _) (ert-fail "Unexpected prompt")))
                     ((symbol-function 'agent--force-kill-buffer)
                      (lambda (_buffer) (setq killed t)))
                     ((symbol-function 'agent-start-session)
                      (lambda (session &rest options)
                        (setq resumed
                              (list (agent-session-account session)
                                    (plist-get options :resume-id)))
                        (current-buffer))))
             ,@body))
       (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-restart-with-account-selects-and-resumes ()
  "Restarting with an account selects it and resumes the session under it."
  (agent-test--with-restartable-session
    (should (eq (agent-restart-with-account (current-buffer) "personal")
                (current-buffer)))
    (should killed)
    (should (equal resumed '("personal" "sid-123")))
    (should (equal (agent-account-current 'one) "personal"))
    (should (equal synced '("personal")))))

(ert-deftest agent-test-restart-with-account-routes-pool ()
  "Restarting with a pool selects the pool and resumes under a member."
  (agent-test--with-restartable-session
    (cl-letf (((symbol-function 'agent-account-route) (lambda (&rest _) "e1")))
      (agent-restart-with-account (current-buffer) "p"))
    (should (equal resumed '("e1" "sid-123")))
    (should (equal (agent-account-current 'one) "p"))))

(ert-deftest agent-test-restart-with-account-rejects-unknown-account ()
  "An unknown account leaves the session and the selection untouched."
  (agent-test--with-restartable-session
    (should-error (agent-restart-with-account (current-buffer) "nope")
                  :type 'user-error)
    (should-not killed)
    (should (equal (agent-account-current 'one) "e2"))))

(ert-deftest agent-test-restart-with-account-logged-out-keeps-session ()
  "A logged-out account leaves the session and the selection untouched."
  (agent-test--with-restartable-session
    (cl-letf (((symbol-function 'agent-account-logged-in-p)
               (lambda (_backend account) (not (equal account "personal")))))
      (should-error (agent-restart-with-account (current-buffer) "personal")
                    :type 'user-error))
    (should-not killed)
    (should-not synced)
    (should (equal (agent-account-current 'one) "e2"))))

(ert-deftest agent-test-restart-with-account-carries-captured-prompts ()
  "Captured prompts follow the session to its new account, unprompted."
  (agent-test--with-restartable-session
    (let ((old (agent-capture--file 'one (current-buffer))))
      (make-directory (file-name-directory old) t)
      (with-temp-file old
        (insert "* Prompt A\n\nAlpha\n"))
      (agent-restart-with-account (current-buffer) "personal")
      (should killed)
      (should-not (file-exists-p old))
      (should (equal (mapcar (lambda (p) (plist-get p :text))
                             (agent-capture--prompts 'one (current-buffer)))
                     '("Alpha"))))))

(ert-deftest agent-test-rename-session-carries-captured-prompts ()
  "Renaming a session moves its captured prompts to the new name."
  (agent-test--with-restartable-session
    (rename-buffer "*one:~/repo/:test*" t)
    (let ((old (agent-capture--file 'one (current-buffer))))
      (make-directory (file-name-directory old) t)
      (with-temp-file old
        (insert "* Prompt A\n\nAlpha\n"))
      (cl-letf (((symbol-function 'agent--instance-holders)
                 (lambda (_backend _directory) nil)))
        (agent-rename-session (current-buffer) "renamed"))
      (should-not killed)
      (should-not (file-exists-p old))
      (should (equal (mapcar (lambda (p) (plist-get p :text))
                             (agent-capture--prompts 'one (current-buffer)))
                     '("Alpha"))))))

(defmacro agent-test--with-two-backends (&rest body)
  "Run BODY with backends `one' and `two' registered and prompts forbidden.
Bind `started', the backends started; any completion prompt fails the test."
  (declare (debug t))
  `(let ((agent-backends nil)
         (agent-inhibit-prompts t)
         (started nil))
     (dolist (name '(one two))
       (apply #'agent-register-backend
              name
              (agent-test--backend
               :start-session (lambda (session &rest _)
                                (push (agent-session-backend session) started)))))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (&rest _) (ert-fail "prompted"))))
       ,@body)))

(ert-deftest agent-test-inhibit-prompts-refuses-a-backend-choice ()
  "No backend is the default, so an inhibited choice signals, naming the way out."
  (agent-test--with-two-backends
   (let ((err (should-error (agent-start-new-session) :type 'user-error)))
     (should (string-search "agent-start-session" (cadr err))))
   (with-temp-buffer
     (should-error (agent--resolve-backend) :type 'user-error))
   (should-not started)))

(ert-deftest agent-test-inhibit-prompts-starts-a-lone-backend ()
  "A single registered backend needs no question, inhibited or not."
  (agent-test--with-two-backends
   (setq agent-backends (list (assq 'one agent-backends)))
   (agent-start-new-session)
   (should (equal started '(one)))))

(ert-deftest agent-test-backend-choice-still-asks-when-not-inhibited ()
  "Without the variable, several backends still prompt."
  (agent-test--with-two-backends
   (let ((agent-inhibit-prompts nil)
         asked)
     (cl-letf (((symbol-function 'completing-read)
                (lambda (&rest _) (setq asked t) "Test")))
       (agent-start-new-session))
     (should asked)
     (should started))))

(defmacro agent-test--counting-backend-prompts (&rest body)
  "Run BODY with two backends, prompts allowed, and `asked' counting them.
The backends carry the labels \"One\" and \"Two\", and every prompt
answers \"Two\"."
  (declare (debug t))
  `(agent-test--with-two-backends
    (let ((agent-inhibit-prompts nil)
          (asked 0))
      (dolist (entry agent-backends)
        (setf (agent-backend-label (cdr entry))
              (capitalize (symbol-name (car entry)))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (cl-incf asked) "Two")))
        (with-temp-buffer
          ,@body)))))

(ert-deftest agent-test-reuse-backend-choice-asks-once-per-binding ()
  "Inside one binding the backend is asked once; after it, asked again."
  (agent-test--counting-backend-prompts
   (let ((agent-reuse-backend-choice t))
     (should (eq (agent--resolve-backend) 'two))
     (should (eq (agent--resolve-backend) 'two))
     (should (eq agent-reuse-backend-choice 'two)))
   (should (= asked 1))
   (should-not agent-reuse-backend-choice)
   (should (eq (agent--resolve-backend) 'two))
   (should (= asked 2))
   (should (eq (agent--resolve-backend) 'two))
   (should (= asked 3))
   (should-not agent-reuse-backend-choice)))

(ert-deftest agent-test-reuse-backend-choice-takes-a-named-backend ()
  "A binding that names a registered backend never asks."
  (agent-test--counting-backend-prompts
   (let ((agent-reuse-backend-choice 'one))
     (should (eq (agent--resolve-backend) 'one)))
   (should (= asked 0))))

(ert-deftest agent-test-reuse-backend-choice-leaves-a-lone-backend-alone ()
  "With one backend registered nothing is asked and nothing is stored."
  (agent-test--counting-backend-prompts
   (setq agent-backends (list (assq 'one agent-backends)))
   (let ((agent-reuse-backend-choice t))
     (should (eq (agent--resolve-backend) 'one))
     (should (eq (agent--resolve-backend) 'one))
     (should (eq agent-reuse-backend-choice t)))
   (should (= asked 0))))

(ert-deftest agent-test-reuse-backend-choice-does-not-lift-inhibit-prompts ()
  "An inhibited choice is refused, remembered backend or not."
  (agent-test--counting-backend-prompts
   (let ((agent-inhibit-prompts t))
     (let ((agent-reuse-backend-choice t))
       (should-error (agent--resolve-backend) :type 'user-error)
       (should (eq agent-reuse-backend-choice t)))
     (let ((agent-reuse-backend-choice 'two))
       (should-error (agent--resolve-backend) :type 'user-error)))
   (should (= asked 0))))

(ert-deftest agent-test-inhibit-prompts-takes-a-free-instance-name ()
  "An inhibited second session in a directory takes new-N without asking."
  (agent-test--with-two-backends
   (cl-letf (((symbol-function 'agent--instance-holders)
              (lambda (_backend _directory)
                (list (cons "default" (current-buffer)) (cons "new-1" nil))))
             ((symbol-function 'read-string)
              (lambda (&rest _) (ert-fail "prompted"))))
     (let ((session (agent-session-create :backend 'one :directory "/tmp/")))
       (agent-start-session session)
       (should (equal (agent-session-instance session) "new-2")))
     (let ((agent-inhibit-prompts nil)
           (session (agent-session-create :backend 'one :directory "/tmp/")))
       (cl-letf (((symbol-function 'read-string)
                  (lambda (_prompt &optional _initial _history default)
                    default)))
         (agent-start-session session))
       (should (equal (agent-session-instance session) "new-2")))
     (should (equal started '(one one))))))

(ert-deftest agent-test-start-session-refuses-a-missing-directory ()
  "A session in a directory that does not exist is refused before it starts.
The backend would otherwise leave a buffer with no process, as Protean's
reopen of a session in a deleted folder did on 19 Nov 2026."
  (agent-test--with-two-backends
   (let ((agent-test-helper-check-directories t)
         (missing (agent-session-create
                   :backend 'one :directory "/nonexistent/agent-test/"))
         (present (agent-session-create
                   :backend 'one :directory temporary-file-directory)))
     (should-error (agent-start-session missing) :type 'user-error)
     (should-not started)
     (agent-start-session present)
     (should (equal started '(one))))))

(ert-deftest agent-test-second-session-takes-the-typed-name ()
  "A name typed for a second session in a directory becomes its instance."
  (agent-test--with-two-backends
   (cl-letf (((symbol-function 'agent--instance-holders)
              (lambda (_backend _directory)
                (list (cons "default" (current-buffer)))))
             ((symbol-function 'read-string)
              (lambda (&rest _) " tests ")))
     (let ((agent-inhibit-prompts nil)
           (session (agent-session-create :backend 'one :directory "/tmp/"))
           (buffer (generate-new-buffer " new")))
       (unwind-protect
           (cl-letf (((agent-backend-start-session (agent-backend 'one))
                      (lambda (&rest _) buffer)))
             (should (eq (agent-start-session session) buffer))
             (should (equal (agent-session-instance session) "tests"))
             (should (buffer-local-value 'agent--named buffer)))
         (kill-buffer buffer))))))

(ert-deftest agent-test-offered-instance-name-is-not-named ()
  "Taking the offered new-N name leaves the session unnamed."
  (agent-test--with-two-backends
   (cl-letf (((symbol-function 'agent--instance-holders)
              (lambda (_backend _directory)
                (list (cons "default" (current-buffer))))))
     (let ((session (agent-session-create :backend 'one :directory "/tmp/")))
       (should-not (agent--read-typed-instance-name session))
       (should (equal (agent-session-instance session) "new-1"))))))

(ert-deftest agent-test-session-named-from-summary-is-not-asked-a-name ()
  "A second session takes new-N unasked when summaries will name it.
With nothing to name it later, or the option off, it is asked."
  (agent-test--with-two-backends
   (let ((agent-inhibit-prompts nil)
         (asked 0))
     (cl-letf (((symbol-function 'agent--instance-holders)
                (lambda (_backend _directory)
                  (list (cons "default" (current-buffer)))))
               ((symbol-function 'read-string)
                (lambda (&rest _) (cl-incf asked) "typed")))
       (pcase-dolist (`(,option ,functions ,instance)
                      '((t (ignore) "new-1")
                        (t nil "typed")
                        (nil (ignore) "typed")))
         (let ((agent-name-sessions-from-summary option)
               (agent-session-name-functions functions))
           (should (equal (agent--read-instance-name 'one "/tmp/")
                          instance))))
       (should (= asked 2))))))

(defmacro agent-test--with-nameable-sessions (specs &rest body)
  "Run BODY with a session buffer of backend `one' for each of SPECS.
Each of SPECS is (VARIABLE INSTANCE ID), INSTANCE and ID being evaluated:
VARIABLE is bound to a session buffer in ~/repo/ with that instance name
and conversation id.  `names' is bound to a hash table from buffer to the
name `agent-session-name-functions' gives it."
  (declare (indent 1) (debug t))
  `(let* ((agent-backends nil)
          (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
          (agent-name-sessions-from-summary t)
          (names (make-hash-table :test #'eq))
          (agent-session-name-functions
           (list (lambda (buffer) (gethash buffer names))))
          ,@(mapcar (lambda (spec)
                      `(,(car spec) (generate-new-buffer " *agent-nameable*")))
                    specs)
          (buffers (list ,@(mapcar #'car specs))))
     (unwind-protect
         (progn
           ,@(mapcar
              (lambda (spec)
                `(with-current-buffer ,(car spec)
                   (setq-local agent--session
                               (agent-session-create
                                :backend 'one :directory "~/repo/"
                                :instance ,(nth 1 spec) :id ,(nth 2 spec)))
                   (rename-buffer (agent-session-buffer-name agent--session))))
              specs)
           (apply #'agent-register-backend
                  'one
                  (agent-test--backend
                   :buffer-p (lambda (candidate) (memq candidate buffers))
                   :find-all-buffers (lambda () buffers)))
           ,@body)
       (mapc #'kill-buffer buffers)
       (delete-directory agent-prompt-capture-directory t))))

(defun agent-test--instance (buffer)
  "Return the instance name of session BUFFER."
  (agent-session-instance (agent-session buffer)))

(ert-deftest agent-test-name-sessions-names-a-session-once-per-conversation ()
  "A session is named from its summary once, and again in a new conversation."
  (agent-test--with-nameable-sessions ((first nil "id-1") (second "new-1" "id-2"))
    (agent-name-sessions)
    (should-not (agent-test--instance first))
    (puthash first "parser-fix" names)
    (puthash second "parser-fix" names)
    (agent-name-sessions)
    (should (equal (buffer-name first) "*one:~/repo/:parser-fix*"))
    (should (equal (agent-display-name first) "repo:parser-fix"))
    (should (eq (agent-session-buffer-for-name "*one:~/repo/*") first))
    (should (equal (agent-test--instance second) "parser-fix-1"))
    (should (equal (plist-get (agent--session-user-state first) :named) "id-1"))
    (puthash first "another-name" names)
    (agent-name-sessions)
    (should (equal (agent-test--instance first) "parser-fix"))
    (setf (agent-session-id (agent-session first)) "id-3")
    (agent-name-sessions)
    (should (equal (agent-test--instance first) "another-name"))
    (should (equal (buffer-local-value 'agent--named first) "id-3"))))

(ert-deftest agent-test-name-sessions-leaves-chosen-names-alone ()
  "Only a session nobody named, whose conversation is known, is named."
  (agent-test--with-nameable-sessions
      ((typed "new-2" "id-1") (given "fix-the-build" "id-2")
       (unknown "new-3" nil) (resumed "resume-1a2b3c4d" "id-4")
       (branched "branch-142233" "id-5") (restored "default-1" "id-6"))
    (with-current-buffer typed (setq agent--named t))
    (dolist (buffer buffers)
      (puthash buffer (format "name-%s" (agent-test--instance buffer)) names))
    (let ((agent-name-sessions-from-summary nil))
      (agent-name-sessions))
    (should (equal (agent-test--instance resumed) "resume-1a2b3c4d"))
    (agent-name-sessions)
    (should (equal (mapcar #'agent-test--instance buffers)
                   '("new-2" "fix-the-build" "new-3" "name-resume-1a2b3c4d"
                     "name-branch-142233" "name-default-1")))))

(ert-deftest agent-test-name-sessions-renames-a-session-started-for-a-task ()
  "A session has its task's name only until its summary gives it one."
  (agent-test--with-nameable-sessions
      ((early "fix-the-build" nil) (task "fix-the-docs" "id-2"))
    (dolist (buffer buffers)
      (agent--mark-named buffer 'task))
    (agent-name-sessions)
    (should (equal (agent-display-name task) "repo:fix-the-docs"))
    (puthash early "build-fix" names)
    (puthash task "docs-fix" names)
    (let ((agent-name-sessions-from-summary nil))
      (agent-name-sessions))
    (should (equal (agent-test--instance task) "fix-the-docs"))
    (agent-name-sessions)
    (should (equal (agent-test--instance early) "fix-the-build"))
    (should (equal (agent-display-name task) "repo:docs-fix"))
    (should (equal (buffer-local-value 'agent--named task) "id-2"))
    (setf (agent-session-id (agent-session early)) "id-1")
    (agent-name-sessions)
    (should (equal (agent-display-name early) "repo:build-fix"))))

(ert-deftest agent-test-name-sessions-survives-a-name-that-cannot-be-given ()
  "A name that cannot name a session is reported and the rest are named."
  (agent-test--with-nameable-sessions ((bad "new-1" "id-1") (good "new-2" "id-2"))
    (puthash bad "not/a:name" names)
    (puthash good "parser-fix" names)
    (let ((debug-on-error nil)
          (inhibit-message t))
      (agent-name-sessions))
    (should (equal (agent-test--instance bad) "new-1"))
    (should (equal (agent-test--instance good) "parser-fix"))))

(ert-deftest agent-test-named-flag-survives-a-resume ()
  "A renamed session's resumed buffer still shows its instance name."
  (with-temp-buffer
    (let ((agent--session-keys (make-hash-table :test #'eq)))
      (agent--restore-session-user-states
       (list (cons (current-buffer) (list :named t))))
      (should (eq agent--named t))
      (agent--restore-session-user-states
       (list (cons (current-buffer) (list :named "id-1"))))
      (should (equal agent--named "id-1")))))

(ert-deftest agent-test-first-session-in-a-directory-is-not-asked-a-name ()
  "Only a second session in a directory is asked for a name."
  (agent-test--with-two-backends
   (cl-letf (((symbol-function 'agent--instance-holders)
              (lambda (_backend _directory) nil))
             ((symbol-function 'read-string)
              (lambda (&rest _) (ert-fail "prompted"))))
     (let ((agent-inhibit-prompts nil)
           (session (agent-session-create :backend 'one :directory "/tmp/")))
       (agent-start-session session)
       (should-not (agent-session-instance session))))))

(ert-deftest agent-test-check-instance-name ()
  "Refuse empty, unparsable and taken names; a session may keep its own."
  (let ((mine (generate-new-buffer " mine"))
        (other (generate-new-buffer " other")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent--instance-holders)
                   (lambda (_backend _directory)
                     (list (cons "a" mine) (cons "b" other)))))
          (should (equal (agent--check-instance-name 'one "/tmp/" "c") "c"))
          (should (equal (agent--check-instance-name 'one "/tmp/" "a" mine) "a"))
          (dolist (bad '("" "x:y" "x*" "x/y" "x\\y" "b"))
            (should-error (agent--check-instance-name 'one "/tmp/" bad mine)
                          :type 'user-error)))
      (kill-buffer mine)
      (kill-buffer other))))

(ert-deftest agent-test-rename-session-renames-in-place ()
  "Renaming changes the buffer name without restarting or asking."
  (let ((agent-backends nil)
        (agent-prompt-capture-directory (make-temp-file "agent-prompts" t)))
    (unwind-protect
        (with-temp-buffer
          (rename-buffer "*one:~/repo/:old*" t)
          (let ((buf (current-buffer)))
            (setq-local agent--session
                        (agent-session-create :backend 'one :account "work"
                                              :directory "~/repo/"
                                              :instance "old"))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :find-all-buffers (lambda () (list buf))))
            (cl-letf (((symbol-function 'agent--restart-session)
                       (lambda (&rest _) (ert-fail "Unexpected restart")))
                      ((symbol-function 'y-or-n-p)
                       (lambda (&rest _) (ert-fail "Unexpected prompt")))
                      ((symbol-function 'yes-or-no-p)
                       (lambda (&rest _) (ert-fail "Unexpected prompt"))))
              (should (equal (agent-display-name buf) "repo"))
              (agent-rename-session buf "new")
              (should (equal (buffer-name buf) "*one:~/repo/:new*"))
              (should (equal (agent-display-name buf) "repo:new"))
              (should (plist-get (agent--session-user-state buf) :named))
              (should (equal (agent-session-instance (agent-session buf)) "new"))
              (should (eq (agent-session-buffer-for-name "*one:~/repo/:old*") buf))
              (should (equal (agent-session-current-name "*one:~/repo/:old*")
                             "*one:~/repo/:new*"))
              (should (equal (agent-session-current-name "*other*") "*other*"))
              (should (equal (sort (mapcar #'car (agent--instance-holders
                                                  'one "~/repo/"))
                                   #'string<)
                             '("new" "old")))
              (agent-rename-session buf "third")
              (should (equal (buffer-local-value 'agent--launch-name buf)
                             "*one:~/repo/:old*"))
              (should-error (agent-rename-session buf "third") :type 'user-error))))
      (delete-directory agent-prompt-capture-directory t))))

(ert-deftest agent-test-inhibit-prompts-starts-the-first-session-in-a-directory ()
  "No session in the directory means no instance question."
  (agent-test--with-two-backends
   (agent-start-session
    (agent-session-create :backend 'one :directory "/nonexistent-agent-test/"))
   (should (equal started '(one)))))

(ert-deftest agent-test-start-session-refuses-id-without-resume-id ()
  "A session carrying an id must say it means to resume, before any spawn."
  (let ((agent-backends nil)
        started)
    (apply #'agent-register-backend
           'one
           (agent-test--backend
            :start-session (lambda (&rest _) (setq started t))))
    (should-error
     (agent-start-session
      (agent-session-create :backend 'one :directory "/tmp/" :id "x"))
     :type 'user-error)
    (should-not started)
    (agent-start-session
     (agent-session-create :backend 'one :directory "/tmp/" :id "x")
     :resume-id "x")
    (should started)))

(ert-deftest agent-test-handoff-session-drops-source-id ()
  "A handoff's new session has no id, with or without a new directory."
  (let ((source (agent-session-create :backend 'one :account "a"
                                      :directory "/src/" :instance "i"
                                      :id "source-id")))
    (dolist (directory '(nil "/dst/"))
      (let ((target (agent--handoff-target-session source directory)))
        (should-not (agent-session-id target))
        (should (equal (agent-session-account target) "a"))
        (should (equal (agent-session-instance target) "i"))
        (should (equal (agent-session-directory target)
                       (or directory "/src/")))))
    (should (equal (agent-session-id source) "source-id"))))

(ert-deftest agent-test-handoff-carries-source-session ()
  "Start the handoff session with the source buffer's account and directory."
  (let* ((agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (dir (file-name-as-directory (make-temp-file "agent-handoff" t)))
         (handoff-file (expand-file-name "handoff.md" dir))
         killed started)
    (unwind-protect
        (with-temp-buffer
          (let ((buf (current-buffer)))
            (setq default-directory dir)
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (with-temp-file handoff-file (insert "continue\n"))
            (let ((agent-handoff-files '((one . "handoff.md"))))
              (cl-letf (((symbol-function 'agent--handoff-file)
                         (lambda (_backend) handoff-file))
                        ((symbol-function 'agent-session)
                         (lambda (&optional _buffer)
                           (agent-session-create :backend 'one :account "work"
                                                 :directory dir)))
                        ((symbol-function 'agent--force-kill-buffer)
                         (lambda (buffer) (setq killed buffer)))
                        ((symbol-function 'agent-start-session)
                         (cl-function
                          (lambda (session &key initial-prompt &allow-other-keys)
                            (setq started (list (agent-session-account session)
                                                (agent-session-directory session)
                                                initial-prompt))))))
                (agent-handoff)))
            (should (eq killed buf))
            (should (equal started (list "work" dir "continue")))))
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory dir t))))

(ert-deftest agent-test-handoff-keeps-a-session-named ()
  "Hand a named session off to one that is still named."
  (let* ((agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (dir (file-name-as-directory (make-temp-file "agent-handoff" t)))
         (handoff-file (expand-file-name "handoff.md" dir))
         (new (generate-new-buffer " *agent-handed-off*")))
    (unwind-protect
        (with-temp-buffer
          (let ((buf (current-buffer)))
            (setq default-directory dir)
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (with-temp-file handoff-file (insert "continue\n"))
            (let ((agent-handoff-files '((one . "handoff.md"))))
              (cl-letf (((symbol-function 'agent--handoff-file)
                         (lambda (_backend) handoff-file))
                        ((symbol-function 'agent-session)
                         (lambda (&optional _buffer)
                           (agent-session-create :backend 'one
                                                 :directory dir
                                                 :instance "fix-it")))
                        ((symbol-function 'agent--force-kill-buffer) #'ignore)
                        ((symbol-function 'agent-start-session)
                         (lambda (&rest _) new)))
                (setq agent--named t)
                (agent-handoff)))
            (should (buffer-local-value 'agent--named new))))
      (kill-buffer new)
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory dir t))))

(ert-deftest agent-test-handoff-front-matter-selects-target-directory ()
  "Start the handoff session in the file's target directory."
  (let* ((agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (source-dir (file-name-as-directory
                      (make-temp-file "agent-handoff-source" t)))
         (target-dir (file-name-as-directory
                      (make-temp-file "agent-handoff-target" t)))
         (handoff-file (expand-file-name "handoff.md" source-dir))
         killed started)
    (unwind-protect
        (with-temp-buffer
          (let ((buf (current-buffer)))
            (setq default-directory source-dir)
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (with-temp-file handoff-file
              (insert "---\ntarget-directory: "
                      (file-relative-name target-dir source-dir)
                      "\n---\n\ncontinue elsewhere\n"))
            (cl-letf (((symbol-function 'agent--handoff-file)
                       (lambda (_backend) handoff-file))
                      ((symbol-function 'agent-session)
                       (lambda (&optional _buffer)
                         (agent-session-create :backend 'one :account "work"
                                               :directory source-dir)))
                      ((symbol-function 'agent--force-kill-buffer)
                       (lambda (buffer) (setq killed buffer)))
                      ((symbol-function 'agent-start-session)
                       (cl-function
                        (lambda (session &key initial-prompt
                                          &allow-other-keys)
                          (setq started
                                (list (agent-session-directory session)
                                      initial-prompt))))))
              (agent-handoff))
            (should (eq killed buf))
            (should (equal started
                           (list (agent-session--normalize-directory target-dir)
                                 "continue elsewhere")))))
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory source-dir t)
      (delete-directory target-dir t))))

(ert-deftest agent-test-handoff-api-directory-overrides-file-metadata ()
  "Prefer an explicit handoff directory to file metadata."
  (let* ((agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (source-dir (file-name-as-directory
                      (make-temp-file "agent-handoff-source" t)))
         (file-dir (file-name-as-directory
                    (make-temp-file "agent-handoff-file-target" t)))
         (api-dir (file-name-as-directory
                   (make-temp-file "agent-handoff-api-target" t)))
         (handoff-file (expand-file-name "handoff.md" source-dir))
         started)
    (unwind-protect
        (with-temp-buffer
          (let ((buf (current-buffer)))
            (setq default-directory source-dir)
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (with-temp-file handoff-file
              (insert "---\ntarget-directory: " file-dir
                      "\n---\ncontinue\n"))
            (cl-letf (((symbol-function 'agent--handoff-file)
                       (lambda (_backend) handoff-file))
                      ((symbol-function 'agent-session)
                       (lambda (&optional _buffer)
                         (agent-session-create :backend 'one
                                               :directory source-dir)))
                      ((symbol-function 'agent--force-kill-buffer) #'ignore)
                      ((symbol-function 'agent-start-session)
                       (lambda (session &rest _options)
                         (setq started session))))
              (agent-handoff nil api-dir))
            (should
             (equal (agent-session-directory started)
                    (agent-session--normalize-directory api-dir)))))
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory source-dir t)
      (delete-directory file-dir t)
      (delete-directory api-dir t))))

(ert-deftest agent-test-handoff-rejects-missing-target-before-killing-source ()
  "Keep the source session when the target directory does not exist."
  (let* ((agent-backends nil)
         (agent-prompt-capture-directory (make-temp-file "agent-prompts" t))
         (source-dir (file-name-as-directory
                      (make-temp-file "agent-handoff-source" t)))
         (handoff-file (expand-file-name "handoff.md" source-dir))
         (missing (expand-file-name "missing" source-dir))
         killed)
    (unwind-protect
        (with-temp-buffer
          (let ((buf (current-buffer)))
            (setq default-directory source-dir)
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))))
            (with-temp-file handoff-file (insert "continue\n"))
            (cl-letf (((symbol-function 'agent--handoff-file)
                       (lambda (_backend) handoff-file))
                      ((symbol-function 'agent-session)
                       (lambda (&optional _buffer)
                         (agent-session-create :backend 'one
                                               :directory source-dir)))
                      ((symbol-function 'agent--force-kill-buffer)
                       (lambda (_buffer) (setq killed t))))
              (should-error (agent-handoff nil missing) :type 'user-error)
              (should-not killed))))
      (delete-directory agent-prompt-capture-directory t)
      (delete-directory source-dir t))))

(ert-deftest agent-test-handoff-from-emacsclient-carries-target-directory ()
  "Pass the optional second client argument to `agent-handoff'."
  (let ((server-eval-args-left '("*codex:project*" "/tmp/target"))
        captured)
    (cl-letf (((symbol-function 'agent-handoff)
               (lambda (&rest args) (setq captured args))))
      (agent-handoff-from-emacsclient))
    (should (equal captured '("*codex:project*" "/tmp/target")))
    (should-not server-eval-args-left)))

(ert-deftest agent-test-run-skill-before-exit-submits-codex-skill ()
  "Submit a Codex skill and abort the first exit globally by default."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (agent-before-exit-skill-directories nil)
        events)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))
          :send-return (lambda (&optional _buffer) (push 'return events))))
        (should-not (agent-run-skill-before-exit 'codex buf))
        (should (equal (nreverse events)
                       '((command "$session-retro") return)))
        (should (eq (plist-get agent--before-exit :state) 'running))
        (should-not (plist-get agent--before-exit :queue))
        (should (numberp (plist-get agent--before-exit :started-at)))
        (should-not (agent-run-skill-before-exit 'codex buf))))))

(ert-deftest agent-test-before-exit-chain-advances-on-stop-events ()
  "Advance a two-skill chain across stop events, then close."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("update-log" "session-retro"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (events nil)
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :submit (lambda (cmd &optional _buffer) (push cmd events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should-not (agent-run-skill-before-exit 'codex buf))
          (should (equal events '("$update-log")))
          (should-not exited)
          (should (agent--before-exit-transition buf 'step))
          (should (equal events '("$session-retro" "$update-log")))
          (should-not exited)
          (should (agent--before-exit-transition buf 'step))
          (should exited)
          (should (eq (plist-get agent--before-exit :state) 'closing)))))))

(ert-deftest agent-test-before-exit-user-submit-cancels-armed-chain ()
  "A user-typed prompt disarms a chain so a later stop cannot fire it."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("update-log" "session-retro"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (events nil)
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :submit (lambda (cmd &optional _buffer) (push cmd events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should-not (agent-run-skill-before-exit 'codex buf))
          (should (equal events '("$update-log")))
          (agent-session-event buf 'user-submit)
          (should-not agent--before-exit)
          (should (eq agent--session-state 'busy))
          (should-not (agent--before-exit-transition buf 'step))
          (should (equal events '("$update-log")))
          (should-not exited))))))

(ert-deftest agent-test-before-exit-receipt-success-advances-chain ()
  "Advance a gated entry only after an explicit success receipt."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names
         '(("update-log" :args "--auto" :receipt t) "learning-capture"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        events
        receipt-directory)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (command &optional _buffer) (push command events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil)))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should (string-match-p
                   "\\`/update-log --auto --receipt-file " (car events)))
          (let ((receipt (plist-get agent--before-exit :receipt-file)))
            (setq receipt-directory (file-name-directory receipt))
            (should-not (file-exists-p receipt))
            (with-temp-file receipt
              (insert "{\"status\":\"success\"}\n")))
          (should (agent--before-exit-transition buf 'step))
          (should (equal (car events) "/learning-capture"))
          (should-not (file-exists-p receipt-directory)))))))

(ert-deftest agent-test-before-exit-receipt-no-op-closes-session ()
  "Close after a gated entry writes an explicit no-op receipt."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '(("update-log" :receipt t)))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (_command &optional _buffer))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (with-temp-file (plist-get agent--before-exit :receipt-file)
            (insert "{\"status\":\"no-op\"}"))
          (should (agent--before-exit-transition buf 'step))
          (should exited)
          (should (eq (plist-get agent--before-exit :state) 'closing)))))))

(ert-deftest agent-test-before-exit-receipt-failure-stops-chain ()
  "Keep the session open when a gated entry reports failure."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names
         '(("update-log" :receipt t) "must-not-run"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        events
        warnings
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (command &optional _buffer) (push command events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _args) (push message warnings))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (with-temp-file (plist-get agent--before-exit :receipt-file)
            (insert "{\"status\":\"failure\","
                    "\"message\":\"commit failed\"}"))
          (should-not (agent--before-exit-transition buf 'step))
          (should-not agent--before-exit)
          (should-not exited)
          (should (= (length events) 1))
          (should (string-match-p "commit failed" (car warnings))))))))

(ert-deftest agent-test-before-exit-receipt-held-stops-chain-quietly ()
  "Hold the session for the user when a gated entry reports held."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names
         '(("skill-audit" :receipt t) "must-not-run"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        events
        warnings
        notices
        alerts
        exited
        receipt-directory)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :notify (lambda (title _message &rest _) (push title alerts))
          :submit (lambda (command &optional _buffer) (push command events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args)))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _args) (push message warnings)))
                  ((symbol-function 'message)
                   (lambda (format-string &rest args)
                     (push (apply #'format format-string args) notices))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (let ((receipt (plist-get agent--before-exit :receipt-file)))
            (setq receipt-directory (file-name-directory receipt))
            (with-temp-file receipt
              (insert "{\"status\":\"held\","
                      "\"message\":\"3 proposals await approval\"}")))
          (agent-session-event buf 'stop)
          (agent-session-event buf 'idle-prompt)
          (should-not agent--before-exit)
          (should-not exited)
          (should-not warnings)
          (should (= (length events) 1))
          (should-not (file-exists-p receipt-directory))
          (should (eq agent--session-state 'awaiting-input))
          (should (equal alerts '("Test ready")))
          (should (cl-some (lambda (notice)
                             (and (string-match-p "skill-audit" notice)
                                  (string-match-p "3 proposals await approval"
                                                  notice)))
                           notices))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should (= (length events) 2))
          (should (string-match-p "\\`/skill-audit --receipt-file "
                                  (car events)))
          (should (plist-get agent--before-exit :receipt-file)))))))

(ert-deftest agent-test-before-exit-stopped-functions-hear-of-a-chain-that-stops ()
  "Tell `agent-before-exit-stopped-functions' of a chain that stops short.
The functions get the session buffer and the reason when a skill holds
the exit and when its receipt is missing, once the chain is reset.  A
chain that runs to the exit tells them nothing, and neither does one the
user cancels by submitting a prompt."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '(("update-log" :receipt t)))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (agent-before-exit-step-functions nil)
        stopped
        exited)
    (with-temp-buffer
      (let* ((buf (current-buffer))
             (agent-before-exit-stopped-functions
              (list (lambda (buffer reason)
                      (push (list buffer reason
                                  (buffer-local-value 'agent--before-exit
                                                      buffer))
                            stopped))))
             (receipt (lambda (text)
                        (with-temp-file (plist-get agent--before-exit
                                                   :receipt-file)
                          (insert text)))))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))
                :skill-command-prefix "/"
                :submit #'ignore))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   #'ignore)
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args)))
                  ((symbol-function 'display-warning) #'ignore)
                  ((symbol-function 'message) #'ignore))
          (should-not (agent-run-skill-before-exit 'one buf))
          (funcall receipt "{\"status\":\"held\",\"message\":\"3 proposals await approval\"}")
          (agent-session-event buf 'stop)
          (should (equal stopped
                         (list (list buf "3 proposals await approval" nil))))
          (setq stopped nil)
          (should-not (agent-run-skill-before-exit 'one buf))
          (agent-session-event buf 'stop)
          (should (equal stopped
                         (list (list buf "no receipt file was written" nil))))
          (setq stopped nil)
          (should-not (agent-run-skill-before-exit 'one buf))
          (funcall receipt "{\"status\":\"success\"}")
          (agent-session-event buf 'stop)
          (should exited)
          (should-not stopped)
          (setq agent--before-exit nil)
          (should-not (agent-run-skill-before-exit 'one buf))
          (agent-session-event buf 'user-submit)
          (should-not agent--before-exit)
          (should-not stopped))))))

(ert-deftest agent-test-before-exit-missing-receipt-stops-chain ()
  "Keep the session open when a gated entry writes no receipt."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names
         '(("update-log" :receipt t) "must-not-run"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        warnings)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit #'ignore))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _args) (push message warnings))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should-not (agent--before-exit-transition buf 'step))
          (should-not agent--before-exit)
          (should (string-match-p "no receipt" (car warnings))))))))

(ert-deftest agent-test-before-exit-missing-receipt-waits-while-busy ()
  "Defer a missing receipt while the backend still reports the session busy."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '(("update-log" :receipt t)))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (busy t)
        warnings exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit #'ignore
          :idle-p (lambda (_buffer) (not busy))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _args) (push message warnings))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (let ((file (plist-get agent--before-exit :receipt-file)))
            (should-not (agent--before-exit-transition buf 'stop))
            (should (eq (plist-get agent--before-exit :state) 'running))
            (should-not warnings)
            (with-temp-file file (insert "{\"status\":\"success\"}"))
            (setq busy nil)
            (should (agent--before-exit-transition buf 'stop))
            (should (eq (plist-get agent--before-exit :state) 'closing))
            (should-not exited)
            (should-not warnings)))))))

(ert-deftest agent-test-before-exit-missing-receipt-waits-for-background ()
  "Defer a missing receipt while the ended turn left background work running.
A closeout skill that waits on a subagent or a background shell ends
its turn, and writes its receipt only in the turn that work wakes."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '(("update-log" :receipt t)))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (background t)
        warnings exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit #'ignore
          :idle-p (lambda (_buffer) t)
          :turn-end-background-p (lambda (_buffer) background)))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _args) (push message warnings))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (let ((file (plist-get agent--before-exit :receipt-file)))
            (should-not (agent--before-exit-transition buf 'stop))
            (should (eq (plist-get agent--before-exit :state) 'running))
            (should-not warnings)
            (with-temp-file file (insert "{\"status\":\"success\"}"))
            (setq background nil)
            (should (agent--before-exit-transition buf 'stop))
            (should (eq (plist-get agent--before-exit :state) 'closing))
            (should-not exited)
            (should-not warnings)))))))

(ert-deftest agent-test-before-exit-missing-receipt-fails-without-background ()
  "Fail a missing receipt once the turn ends with no background work."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '(("update-log" :receipt t)))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        warnings)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit #'ignore
          :idle-p (lambda (_buffer) t)
          :turn-end-background-p (lambda (_buffer) nil)))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _args) (push message warnings))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should-not (agent--before-exit-transition buf 'stop))
          (should-not agent--before-exit)
          (should (string-match-p "no receipt" (car warnings))))))))

(ert-deftest agent-test-before-exit-invalid-receipt-is-rejected ()
  "Reject malformed JSON and unknown closeout statuses."
  (let ((file (make-temp-file "agent-invalid-receipt")))
    (unwind-protect
        (progn
          (with-temp-file file (insert "not json"))
          (should
           (eq (plist-get (agent--before-exit-read-receipt file) :status)
               'invalid))
          (with-temp-file file (insert "{\"status\":\"done\"}"))
          (should
           (eq (plist-get (agent--before-exit-read-receipt file) :status)
               'invalid)))
      (delete-file file))))

(ert-deftest agent-test-before-exit-plain-learning-entry-needs-no-receipt ()
  "Keep an ungated learning capture independent of closeout receipts."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names
         '("session-learning-capture" ("update-log" :receipt t)))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        events)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (command &optional _buffer) (push command events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil)))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should (equal events '("/session-learning-capture")))
          (should-not (plist-get agent--before-exit :receipt-file))
          (should (agent--before-exit-transition buf 'step))
          (should (string-match-p
                   "\\`/update-log --receipt-file " (car events)))
          (should (plist-get agent--before-exit :receipt-file))
          (agent--before-exit-reset))))))

(ert-deftest agent-test-before-exit-counts-stop-idle-prompt-pair-once ()
  "Do not count Stop and its later idle prompt as two completions."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("first" "second"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        events
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (command &optional _buffer) (push command events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (agent-session-event buf 'stop)
          (should (equal events '("/second" "/first")))
          (agent-session-event buf 'idle-prompt)
          (should-not exited)
          (should (eq (plist-get agent--before-exit :state) 'running))
          (agent-session-event buf 'idle-prompt)
          (should exited))))))

(ert-deftest agent-test-before-exit-waits-for-active-turn-before-first-skill ()
  "Do not steer the first exit skill into an active user turn."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("update-log"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (busy t)
        events
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :busy-p (lambda (_buffer) busy)
          :skill-command-prefix "/"
          :submit (lambda (command &optional _buffer) (push command events))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should-not events)
          (should (eq (plist-get agent--before-exit :state)
                      'waiting-for-idle))
          (setq busy nil)
          (should (agent--before-exit-transition buf 'step))
          (should (equal events '("/update-log")))
          (should (eq (plist-get agent--before-exit :state) 'running))
          (should-not exited)
          (should (agent--before-exit-transition buf 'step))
          (should exited))))))

(ert-deftest agent-test-exit-kills-buffer-without-deleting-window ()
  "Kill the session buffer after its skill chain but preserve its window."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("update-log"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil))
    (save-window-excursion
      (delete-other-windows)
      (let* ((other (current-buffer))
             (buf (generate-new-buffer "*one:~/repo/project/:default*"))
             (other-window (selected-window))
             (window (split-window-right)))
        (unwind-protect
            (progn
              (set-window-buffer other-window buf)
              (set-window-buffer window buf)
              (select-window window)
              (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))
                :skill-command-prefix "/"
                :submit (lambda (_command &optional _buffer))))
              (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                         (lambda (_buffer) nil))
                        ((symbol-function 'agent--exit-session)
                         (lambda (buffer) (kill-buffer buffer)))
                        ((symbol-function 'run-at-time)
                         (lambda (_time _repeat function &rest args)
                           (apply function args))))
                (with-current-buffer buf
                  (setq-local agent--session-state 'awaiting-input)
                  (agent-exit))
                (should (window-live-p window))
                (set-window-buffer window other)
                (should (agent--before-exit-transition buf 'step))
                (should-not (buffer-live-p buf))
                (should (window-live-p window))
                (should (window-live-p other-window))))
          (when (buffer-live-p buf) (kill-buffer buf))
          (when (buffer-live-p other) (set-window-buffer nil other)))))))

(ert-deftest agent-test-sending-never-displays-session ()
  "Keep a hidden session out of windows even when its backend shows it.
Sends also come from timers, the phone and other programs, where
showing the session would split the window the user is working in."
  (let ((agent-backends nil))
    (save-window-excursion
      (delete-other-windows)
      (let ((buf (generate-new-buffer "*one:~/repo/project/:default*"))
            (show (lambda (&rest args) (display-buffer (car (last args))))))
        (unwind-protect
            (dolist (submit (list nil show))
              (apply #'agent-register-backend
                     'one
                     (agent-test--backend
                      :buffer-p (lambda (candidate) (eq candidate buf))
                      :send-string show
                      :send-return show
                      :submit submit))
              (agent-send-string "text" buf)
              (agent-send-return buf)
              (agent-submit "text" buf)
              (should (one-window-p))
              (should-not (get-buffer-window buf t)))
          (kill-buffer buf))))))

(ert-deftest agent-test-before-exit-skills-stay-in-background ()
  "Keep delayed before-exit skill submissions out of visible windows."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("update-log"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (busy t)
        submitted)
    (save-window-excursion
      (delete-other-windows)
      (let* ((other (generate-new-buffer " *agent-background-origin*"))
             (buf (generate-new-buffer "*one:~/repo/project/:default*"))
             (window (selected-window)))
        (unwind-protect
            (progn
              (set-window-buffer window other)
              (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))
                :busy-p (lambda (_buffer) busy)
                :skill-command-prefix "/"
                :submit (lambda (command &optional buffer)
                          (push command submitted)
                          (display-buffer buffer))))
              (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                         (lambda (_buffer) nil)))
                (with-current-buffer buf (setq-local agent--session-state 'awaiting-input)
                  (agent-exit))
                (setq busy nil)
                (should (agent--before-exit-transition buf 'step))
                (should (equal submitted '("/update-log")))
                (should (eq (selected-window) window))
                (should (eq (window-buffer window) other))
                (should-not (get-buffer-window buf t))))
          (when (buffer-live-p buf) (kill-buffer buf))
          (when (buffer-live-p other) (kill-buffer other)))))))

(ert-deftest agent-test-before-exit-progress-renews-timeout-and-kills-buffer ()
  "Give each progressing skill a full timeout before killing the buffer."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names '("first" "second"))
        (agent-before-exit-skill-name nil)
        (agent-before-exit-skill-directories nil)
        (agent-before-exit-timeout 600)
        canceled
        timers
        (timer-count 0))
    (let ((buf (generate-new-buffer " *agent-progressing-exit*")))
      (unwind-protect
          (progn
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (eq candidate buf))
              :skill-command-prefix "/"
              :submit (lambda (command &optional _buffer)
                        (when (equal command "/exit")
                          (kill-buffer buf)))))
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (time _repeat function &rest args)
                         (if (zerop time)
                             (apply function args)
                           (let ((timer (list 'watchdog
                                              (cl-incf timer-count))))
                             (push (list timer function args) timers)
                             timer))))
                      ((symbol-function 'cancel-timer)
                       (lambda (timer) (push timer canceled))))
              (with-current-buffer buf
                (should-not (agent-run-skill-before-exit 'one buf)))
              (let* ((state (buffer-local-value 'agent--before-exit buf))
                     (first-watchdog (plist-get state :timer)))
                (should (agent--before-exit-transition buf 'step))
                (unless (member first-watchdog canceled)
                  (let ((timer (cl-find first-watchdog timers
                                        :key #'car :test #'equal)))
                    (apply (nth 1 timer) (nth 2 timer))))
                (agent--before-exit-transition buf 'step)
                (should-not (buffer-live-p buf)))))
        (when (buffer-live-p buf)
          (kill-buffer buf))))))

(ert-deftest agent-test-before-exit-veto-defers-exactly-one-stop ()
  "Defer chain advance while the backend vetoes, then proceed."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (agent-before-exit-skill-directories nil)
        (ready nil)
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :submit (lambda (_cmd &optional _buffer))
          :before-exit-ready-to-close-p (lambda (_buffer) ready)))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil))
                  ((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should-not (agent-run-skill-before-exit 'codex buf))
          (should-not (agent--before-exit-transition buf 'step))
          (should-not exited)
          (should (eq (plist-get agent--before-exit :state) 'running))
          (setq ready t)
          (should (agent--before-exit-transition buf 'step))
          (should exited))))))

(ert-deftest agent-test-before-exit-timeout-warns-and-keeps-exit-armed ()
  "Warn on timeout but exit when the skill eventually finishes."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (agent-before-exit-skill-directories nil)
        (agent-before-exit-timeout 600)
        watchdog
        messages
        exited)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :submit (lambda (_cmd &optional _buffer))))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq exited t)))
                  ((symbol-function 'run-at-time)
                   (lambda (time _repeat function &rest args)
                     (if (zerop time)
                         (apply function args)
                       (when (equal time agent-before-exit-timeout)
                         (setq watchdog (cons function args)))
                       'agent-test-timer)))
                  ((symbol-function 'cancel-timer) #'ignore)
                  ((symbol-function 'message)
                   (lambda (fmt &rest args)
                     (push (apply #'format fmt args) messages))))
          (should-not (agent-run-skill-before-exit 'codex buf))
          (should watchdog)
          (apply (car watchdog) (cdr watchdog))
          (should (eq (plist-get agent--before-exit :state) 'running))
          (should-not exited)
          (should (cl-some (lambda (m) (string-match-p "timed out" m))
                           messages))
          (should (agent--before-exit-transition buf 'step))
          (should exited)
          (should (eq (plist-get agent--before-exit :state) 'closing)))))))

;; A chain whose Stop hook was lost: `fire' runs the armed watchdog, and
;; `idle' and `reported' are what the two idle sources currently answer.
(defmacro agent-test--with-armed-chain (skills &rest body)
  "Run BODY with a chain of SKILLS armed in a stub Claude session.
Bind `buf', the session buffer; `sent', the commands submitted; `idle' and
`reported', which set the backend's two idle sources; `exited', non-nil once
the session exits; `armed', the number of watchdogs started; and `fire',
a function that runs the latest watchdog."
  (declare (indent 1) (debug t))
  `(let ((agent-backends nil)
         (agent-before-exit-skill-names ,skills)
         (agent-before-exit-skill-name nil)
         (agent-before-exit-skill-directories nil)
         (agent-before-exit-timeout 600)
         (idle nil) (reported nil) (sent nil) (exited nil) (armed 0)
         (watchdog nil))
     (with-temp-buffer
       (let* ((buf (current-buffer))
              (fire (lambda () (apply (car watchdog) (cdr watchdog)))))
         (ignore fire)
         (apply #'agent-register-backend
                'claude-code
                (agent-test--backend
                 :buffer-p (lambda (candidate) (eq candidate buf))
                 :skill-command-prefix "/"
                 :idle-p (lambda (_buffer) idle)
                 :reported-idle-p (lambda (_buffer) reported)
                 :submit (lambda (cmd &optional _buffer) (push cmd sent))))
         (agent--set-session
          buf (agent-session-create :backend 'claude-code :id "s1"))
         (cl-letf (((symbol-function 'agent--exit-session)
                    (lambda (_buffer) (setq exited t)))
                   ((symbol-function 'run-at-time)
                    (lambda (time _repeat function &rest args)
                      (if (zerop time)
                          (apply function args)
                        (setq armed (1+ armed)
                              watchdog (cons function args))
                        'agent-test-timer)))
                   ((symbol-function 'cancel-timer) #'ignore)
                   ((symbol-function 'display-warning) #'ignore))
           (unwind-protect
               (progn ,@body)
             (agent--before-exit-reset)))))))

(ert-deftest agent-test-before-exit-watchdog-advances-when-both-sources-agree ()
  "A lost stop advances a running chain once screen and report say idle."
  (agent-test--with-armed-chain '("capture" "update-log")
    (agent-run-skill-before-exit 'claude-code buf)
    (should (equal sent '("/capture")))
    (setq idle t reported t)
    (funcall fire)
    (should (equal sent '("/update-log" "/capture")))
    (should (eq (plist-get agent--before-exit :state) 'running))
    (should (= armed 2))
    (funcall fire)
    (should exited)
    (should (eq (plist-get agent--before-exit :state) 'closing))
    (should (= armed 2))))

(ert-deftest agent-test-before-exit-watchdog-needs-both-sources ()
  "Either idle source alone leaves a running chain waiting, and re-arms."
  (dolist (answers '((t nil) (nil t) (nil nil)))
    (agent-test--with-armed-chain '("capture" "update-log")
      (agent-run-skill-before-exit 'claude-code buf)
      (setq idle (car answers) reported (cadr answers))
      (funcall fire)
      (should (equal sent '("/capture")))
      (should (eq (plist-get agent--before-exit :state) 'running))
      (should-not exited)
      (should (plist-get agent--before-exit :timer))
      (should (= armed 2)))))

(ert-deftest agent-test-before-exit-watchdog-keeps-checking-until-idle ()
  "A skill that outlasts the first watchdog still advances on a later one."
  (agent-test--with-armed-chain '("capture" "update-log")
    (agent-run-skill-before-exit 'claude-code buf)
    (funcall fire)
    (funcall fire)
    (should (equal sent '("/capture")))
    (should (= armed 3))
    (setq idle t reported t)
    (funcall fire)
    (should (equal sent '("/update-log" "/capture")))))

(ert-deftest agent-test-before-exit-watchdog-without-report-keeps-waiting ()
  "A backend with no second source never advances a running chain itself."
  (agent-test--with-armed-chain '("capture")
    (setf (agent-backend-reported-idle-p (agent-backend 'claude-code)) nil)
    (agent-run-skill-before-exit 'claude-code buf)
    (setq idle t reported t)
    (funcall fire)
    (should-not exited)
    (should (eq (plist-get agent--before-exit :state) 'running))
    (should (= armed 2))))

(ert-deftest agent-test-before-exit-watchdog-missing-receipt-stops-chain ()
  "A lost stop on a receipt-gated skill with no receipt never closes."
  (agent-test--with-armed-chain '(("update-log" :receipt t))
    (agent-run-skill-before-exit 'claude-code buf)
    (setq idle t reported t)
    (cl-letf* ((messages nil)
               ((symbol-function 'message)
                (lambda (fmt &rest args)
                  (push (apply #'format fmt args) messages))))
      (funcall fire)
      (should-not exited)
      (should-not agent--before-exit)
      (should (= armed 1))
      (should-not (cl-some (lambda (m) (string-match-p "timed out" m))
                           messages)))))

(ert-deftest agent-test-before-exit-watchdog-re-arms-waiting-for-idle ()
  "A chain still waiting for idle is checked again, and starts once idle."
  (agent-test--with-armed-chain '("capture")
    (agent-session-event buf 'submit)
    (agent-run-skill-before-exit 'claude-code buf)
    (should (eq (plist-get agent--before-exit :state) 'waiting-for-idle))
    (funcall fire)
    (should-not sent)
    (should (= armed 2))
    (setq idle t)
    (funcall fire)
    (should (equal sent '("/capture")))
    (should (eq (plist-get agent--before-exit :state) 'running))))

;; A CLI started with a bare `--resume' shows its picker with no session id
;; and raises no session event, so text submitted to it becomes search text.
(defmacro agent-test--with-exit-session (id state &rest body)
  "Run BODY with a stub session having ID and STATE and one configured skill.
Bind `buf', the session buffer; `sent', the commands submitted; and
`killed', the buffers killed by force."
  (declare (indent 2) (debug t))
  `(let ((agent-backends nil)
         (agent-before-exit-functions (list #'agent-run-skill-before-exit))
         (agent-before-exit-skill-names '("capture"))
         (agent-before-exit-skill-name nil)
         (agent-before-exit-skill-directories nil)
         (sent nil) (killed nil))
     (with-temp-buffer
       (let ((buf (current-buffer)))
         (apply #'agent-register-backend
                'claude-code
                (agent-test--backend
                 :buffer-p (lambda (candidate) (eq candidate buf))
                 :skill-command-prefix "/"
                 :submit (lambda (cmd &optional _buffer) (push cmd sent))))
         (agent--set-session
          buf (agent-session-create :backend 'claude-code :id ,id))
         (setq-local agent--session-state ,state)
         (cl-letf (((symbol-function 'agent--force-kill-buffer)
                    (lambda (buffer) (push buffer killed)))
                   ((symbol-function 'agent--before-exit-start-watchdog)
                    #'ignore)
                   ((symbol-function 'agent-toggle-snooze) #'ignore))
           (unwind-protect
               (progn ,@body)
             (agent--before-exit-reset)))))))

(ert-deftest agent-test-exit-in-picker-kills-without-submitting ()
  "`agent-exit' sends a session in a picker no skill and no `/exit' text."
  (agent-test--with-exit-session nil 'unknown
    (agent-exit)
    (should-not sent)
    (should-not agent--before-exit)
    (should (equal killed (list buf)))))

(ert-deftest agent-test-exit-without-skills-in-picker-kills-without-submitting ()
  "`agent-exit-without-skills' sends a session in a picker no `/exit' text."
  (agent-test--with-exit-session nil 'unknown
    (agent-exit-without-skills)
    (should-not sent)
    (should (equal killed (list buf)))))

(ert-deftest agent-test-exit-with-slow-first-poll-keeps-its-skills ()
  "A session with a turn behind it runs its skills before its id is known."
  (dolist (state '(busy awaiting-input))
    (agent-test--with-exit-session nil state
      (agent-exit)
      (should-not killed)
      (should agent--before-exit))))

(ert-deftest agent-test-exit-with-known-id-keeps-its-skills ()
  "A session whose id is known runs its skills before any session event."
  (agent-test--with-exit-session "s1" 'unknown
    (agent-exit)
    (should (equal sent '("/capture")))
    (should-not killed)))

(ert-deftest agent-test-exit-session-submits-exit-to-a-started-session ()
  "A started session gets `/exit', and a chain's close is never a kill."
  (dolist (state '(busy awaiting-input closing))
    (agent-test--with-exit-session nil state
      (agent--exit-session buf)
      (should (equal sent '("/exit")))
      (should-not killed))))

(ert-deftest agent-test-run-skill-before-exit-submits-in-matching-directory ()
  "Submit a Codex skill in explicitly configured directories."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (events nil))
    (with-temp-buffer
      (let* ((dir (file-name-as-directory default-directory))
             (buf (current-buffer))
             (agent-before-exit-skill-directories (list dir)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))
          :send-return (lambda (&optional _buffer) (push 'return events))))
        (agent--set-session
         buf (agent-session-create :backend 'codex :directory dir :id "s1"))
        (should-not (agent-run-skill-before-exit 'codex buf))
        (should (equal (nreverse events)
                       '((command "$session-retro") return)))))))

(ert-deftest agent-test-run-skill-before-exit-prefers-submit-command ()
  "Submit before-exit skills through a backend's atomic submit function."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        events)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :submit (lambda (cmd &optional _buffer)
                            (push (list 'submit cmd) events))
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))
          :send-return (lambda (&optional _buffer) (push 'return events))))
        (should-not (agent-run-skill-before-exit 'codex buf))
        (should (equal (nreverse events)
                       '((submit "$session-retro"))))))))

(ert-deftest agent-test-run-skill-before-exit-uses-claude-slash ()
  "Submit Claude skills with slash syntax."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (events nil))
    (with-temp-buffer
      (let* ((dir (file-name-as-directory default-directory))
             (buf (current-buffer))
             (agent-before-exit-skill-directories (list dir)))
        (apply #'agent-register-backend
         'claude-code
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))
          :send-return (lambda (&optional _buffer) (push 'return events))))
        (agent--set-session
         buf (agent-session-create :backend 'claude-code :directory dir :id "s1"))
        (should-not (agent-run-skill-before-exit 'claude-code buf))
        (should (equal (nreverse events)
                       '((command "/session-retro") return)))))))

(ert-deftest agent-test-run-skill-before-exit-skips-other-directories ()
  "Do not submit before-exit skills outside configured directories."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (agent-before-exit-skill-directories '("/tmp/not-this-repo/"))
        called)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :send-string (lambda (&rest _args) (setq called t))))
        (agent--set-session
         buf (agent-session-create :backend 'codex
                                   :directory default-directory))
        (should (agent-run-skill-before-exit 'codex buf))
        (should-not called)))))

(ert-deftest agent-test-run-skill-before-exit-matches-expanded-directory ()
  "Match sessions under configured directories that use `~'."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        (events nil))
    (with-temp-buffer
      (let* ((dir (expand-file-name "~/tmp/agent-before-exit-test/"))
             (buf (current-buffer))
             (agent-before-exit-skill-directories '("~/tmp/")))
        (apply #'agent-register-backend
         'codex
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "$"
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))
          :send-return (lambda (&optional _buffer) (push 'return events))))
        (agent--set-session
         buf (agent-session-create :backend 'codex :directory dir :id "s1"))
        (should-not (agent-run-skill-before-exit 'codex buf))
        (should (equal (nreverse events)
                       '((command "$session-retro") return)))))))

(ert-deftest agent-test-run-skill-before-exit-skips-unknown-backends ()
  "Do not abort exit when BACKEND has no skill command prefix."
  (let ((agent-backends nil)
        (agent-before-exit-skill-name "session-retro")
        called)
    (with-temp-buffer
      (let* ((dir (file-name-as-directory default-directory))
             (buf (current-buffer))
             (agent-before-exit-skill-directories (list dir)))
        (apply #'agent-register-backend
         'other
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :send-string (lambda (&rest _args) (setq called t))))
        (agent--set-session
         buf (agent-session-create :backend 'other :directory dir))
        (should (agent-run-skill-before-exit 'other buf))
        (should-not called)))))

(ert-deftest agent-test-before-exit-step-closes-pending-session ()
  "Exit a session when its before-exit chain has drained."
  (let ((agent-backends nil)
        ran)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (setq-local agent--before-exit (list :queue nil :state 'running))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq ran t)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (apply function args))))
          (should (agent--before-exit-transition buf 'step))
          (should ran)
          (should (eq (plist-get agent--before-exit :state) 'closing)))))))

(ert-deftest agent-test-before-exit-step-ignores-idle-sessions ()
  "Do not consume stop events in sessions without a running chain."
  (let ((agent-backends nil)
        ran)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq ran t))))
          (should-not (agent--before-exit-transition buf 'step)))
        (should-not ran)))))

(ert-deftest agent-test-before-exit-step-honors-backend-veto ()
  "Do not close while a backend reports unaccepted prompt input."
  (let ((agent-backends nil)
        ran)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :before-exit-ready-to-close-p (lambda (_buffer) nil)))
        (setq-local agent--before-exit '(:queue nil :state running))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq ran t))))
          (should-not (agent--before-exit-transition buf 'step)))
        (should-not ran)
        (should (eq (plist-get agent--before-exit :state) 'running))))))

(ert-deftest agent-test-blocked-event-does-not-advance-before-exit-chain ()
  "Mark the session blocked without treating the event as skill completion."
  (let ((agent-backends nil)
        submitted)
    (with-temp-buffer
      (let ((buf (current-buffer))
            (queue '("second")))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (command &optional _buffer)
                    (push command submitted))))
        (setq-local agent--before-exit
                    (list :queue queue :state 'running :timer nil))
        (agent-session-event buf 'blocked)
        (should (eq agent--session-state 'awaiting-input))
        (should (equal (plist-get agent--before-exit :queue) queue))
        (should (eq (plist-get agent--before-exit :state) 'running))
        (should-not submitted)))))

(ert-deftest agent-test-before-exit-step-advances-to-next-skill ()
  "Submit the next queued skill instead of exiting while the chain has more."
  (let ((agent-backends nil)
        (events nil)
        ran)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :skill-command-prefix "/"
          :submit (lambda (cmd &optional _buffer) (push cmd events))))
        (setq-local agent--before-exit
                    (list :queue (list (list "update-log" :args "--auto"))
                          :state 'running))
        (cl-letf (((symbol-function 'agent--exit-session)
                   (lambda (_buffer) (setq ran t))))
          (should (agent--before-exit-transition buf 'step)))
        (should (equal events '("/update-log --auto")))
        (should-not ran)
        (should-not (plist-get agent--before-exit :queue))
        (should (eq (plist-get agent--before-exit :state) 'running))))))

(defmacro agent-test--with-chain (buffer submitted exited backend-keys &rest body)
  "Evaluate BODY in a session buffer whose before-exit chain can run.
BUFFER is a symbol, bound to the buffer.  SUBMITTED is a symbol, bound
to the texts submitted to it, the latest first, and EXITED one that is
set once the session is exited.  BACKEND-KEYS is a form giving more
slots of the backend, which takes slash commands.  No skill is
configured, and no watchdog runs."
  (declare (indent 4) (debug (symbolp symbolp symbolp form body)))
  `(let ((agent-backends nil)
         (agent-before-exit-skill-names nil)
         (agent-before-exit-skill-name nil)
         (agent-before-exit-skill-directories nil)
         (agent-before-exit-step-functions nil)
         ,submitted ,exited)
     (with-temp-buffer
       (let ((,buffer (current-buffer)))
         (apply #'agent-register-backend
                'one
                (apply #'agent-test--backend
                       :buffer-p (lambda (candidate) (eq candidate ,buffer))
                       :skill-command-prefix "/"
                       :submit (lambda (text &optional _buffer)
                                 (push text ,submitted))
                       ,backend-keys))
         (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                    (lambda (_buffer) nil))
                   ((symbol-function 'agent--exit-session)
                    (lambda (_buffer) (setq ,exited t)))
                   ((symbol-function 'run-at-time)
                    (lambda (_time _repeat function &rest args)
                      (apply function args))))
           ,@body)))))

(ert-deftest agent-test-before-exit-steps-run-before-the-skills ()
  "Run the steps the hook gives before the skills, each as a turn of its own.
A step's prompt is submitted as it stands, its `:finish' function is
called with the buffer when its turn ends, and the chain then goes on to
the skills and exits after the last."
  (agent-test--with-chain buf submitted exited nil
    (let* ((finished nil)
           (agent-before-exit-skill-names '("update-log"))
           (agent-before-exit-step-functions
            (list (lambda (buffer)
                    (and (eq buffer buf)
                         (list :name "note" :prompt "Write the note."
                               :finish (lambda (buffer)
                                         (push buffer finished)))))
                  #'ignore)))
      (should-not (agent-run-skill-before-exit 'one buf))
      (should (equal submitted '("Write the note.")))
      (should-not finished)
      (should (agent--before-exit-transition buf 'step))
      (should (equal finished (list buf)))
      (should (equal submitted '("/update-log" "Write the note.")))
      (should-not exited)
      (should (agent--before-exit-transition buf 'step))
      (should (equal finished (list buf)))
      (should exited))))

(ert-deftest agent-test-before-exit-step-alone-makes-a-chain ()
  "Run a step where no skill is configured, and exit after it."
  (agent-test--with-chain buf submitted exited nil
    (let ((agent-before-exit-step-functions
           (list (lambda (_buffer) (list :name "note" :prompt "Write it.")))))
      (should-not (agent-run-skill-before-exit 'one buf))
      (should (equal submitted '("Write it.")))
      (should (agent--before-exit-transition buf 'step))
      (should exited))))

(ert-deftest agent-test-before-exit-step-never-stops-the-chain ()
  "Go on with the chain whatever a step does.
A `:finish' function that signals an error is reported and the next
entry is submitted; a function of the hook that signals gives no step,
and the steps of the others still run."
  (agent-test--with-chain buf submitted exited nil
    (let ((agent-before-exit-skill-names '("update-log"))
          (agent-before-exit-step-functions
           (list (lambda (_buffer) (error "No step from here"))
                 (lambda (_buffer)
                   (list :name "note" :prompt "Write the note."
                         :finish (lambda (_buffer) (error "Could not read it")))))))
      (agent-test-helper-with-messages messages
        (should-not (agent-run-skill-before-exit 'one buf))
        (should (string-match-p "No step from here" messages))
        (should (equal submitted '("Write the note.")))
        (should (agent--before-exit-transition buf 'step))
        (should (string-match-p "note step .* failed: Could not read it"
                                messages)))
      (should (equal submitted '("/update-log" "Write the note.")))
      (should (agent--before-exit-transition buf 'step))
      (should exited))))

(ert-deftest agent-test-before-exit-step-waits-for-its-own-turn ()
  "Leave a step whose work is not there while the session still works.
The stop event then belongs to an earlier turn.  Once the backend shows
the session idle the step is finished, done or not, and the chain goes
on; a step whose work is there is finished whatever the backend shows."
  (let ((busy t) (done nil) finished)
    (agent-test--with-chain buf submitted exited
        (list :idle-p (lambda (_buffer) (not busy)))
      (let ((agent-before-exit-step-functions
             (list (lambda (_buffer)
                     (list :name "note" :prompt "Write the note."
                           :done-p (lambda (_buffer) done)
                           :finish (lambda (_buffer) (setq finished t)))))))
        (setq busy nil)
        (should-not (agent-run-skill-before-exit 'one buf))
        (setq busy t)
        (should-not (agent--before-exit-transition buf 'step))
        (should-not finished)
        (should-not exited)
        (setq done t)
        (should (agent--before-exit-transition buf 'step))
        (should finished)
        (should exited)))
    (setq busy t done nil finished nil)
    (agent-test--with-chain buf submitted exited
        (list :idle-p (lambda (_buffer) (not busy)))
      (let ((agent-before-exit-step-functions
             (list (lambda (_buffer)
                     (list :name "note" :prompt "Write the note."
                           :done-p (lambda (_buffer) done)
                           :finish (lambda (_buffer) (setq finished t)))))))
        (setq busy nil)
        (should-not (agent-run-skill-before-exit 'one buf))
        (should (agent--before-exit-transition buf 'step))
        (should finished)
        (should exited)))))

(ert-deftest agent-test-before-exit-step-goes-on-at-the-idle-prompt ()
  "Finish a step that waited at its stop when the idle prompt follows.
The screen can lag behind the stop event and still show the session
working; the idle prompt of the same turn, which a skill counts once
with its stop, is looked at for a step, so the chain goes on then and
not only when its watchdog fires."
  (let ((busy nil) finished)
    (agent-test--with-chain buf submitted exited
        (list :idle-p (lambda (_buffer) (not busy)))
      (let ((agent-before-exit-step-functions
             (list (lambda (_buffer)
                     (list :name "note" :prompt "Write the note."
                           :done-p #'ignore
                           :finish (lambda (_buffer) (setq finished t)))))))
        (should-not (agent-run-skill-before-exit 'one buf))
        (setq busy t)
        (agent-session-event buf 'stop)
        (should-not finished)
        (setq busy nil)
        (agent-session-event buf 'idle-prompt)
        (should finished)
        (should exited)))))

(ert-deftest agent-test-before-exit-step-needs-a-backend-that-takes-text ()
  "Skip a step on a backend that text cannot be sent to."
  (let ((agent-backends nil)
        (agent-before-exit-skill-names nil)
        (agent-before-exit-skill-name nil)
        (agent-before-exit-step-functions
         (list (lambda (_buffer) (list :name "note" :prompt "Write it.")))))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent--before-exit-start-watchdog)
                   (lambda (_buffer) nil)))
          (should (agent-run-skill-before-exit 'one buf))
          (should-not agent--before-exit))))))

(ert-deftest agent-test-discover-all-skills-skips-non-invocable ()
  "Do not expose skills marked `user-invocable: false' interactively."
  (let* ((agent-backends nil)
         (root (make-temp-file "agent-skills" t)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "visible" root) t)
          (with-temp-file (expand-file-name "visible/SKILL.md" root)
            (insert "---\nname: visible\n---\n"))
          (make-directory (expand-file-name "hidden" root) t)
          (with-temp-file (expand-file-name "hidden/SKILL.md" root)
            (insert "---\nname: hidden\nuser-invocable: false\n---\n"))
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :skill-roots (lambda () (list (cons root 'file)))))
          (should (equal (mapcar (lambda (skill) (plist-get skill :name))
                                 (agent-discover-skills 'one))
                         '("hidden" "visible")))
          (should (equal (mapcar (lambda (skill) (plist-get skill :name))
                                 (agent--discover-all-skills))
                         '("visible"))))
      (delete-directory root t))))

;;;; Alerts

(ert-deftest agent-test-alert-visual-keeps-echo-area-quiet ()
  "A visual style cannot echo or log a second copy."
  (require 'alert)
  (let ((agent-alert-on-ready t)
        (agent-alert-style 'visual)
        result)
    (cl-letf (((symbol-function 'alert)
               (lambda (&rest _) (setq result (list inhibit-message message-log-max)))))
      (agent--alert-visual "Ready" "Waiting"))
    (should (equal result '(t nil)))))

(ert-deftest agent-test-notify-echoes-only-without-visual-alert ()
  "Echo the notification only when no visual alert shows it."
  (require 'alert)
  (dolist (case '((t visual t) (t sound nil) (nil visual nil)))
    (let ((agent-alert-on-ready (nth 0 case))
          (agent-alert-style (nth 1 case))
          (agent-alert-sound nil)
          (pulsed nil)
          messages)
      (cl-letf (((symbol-function 'alert) #'ignore)
                ((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (push (cons inhibit-message (apply #'format fmt args))
                         messages))))
        (agent-notify "Ready" "s: waiting" (lambda () (setq pulsed t))))
      (should pulsed)
      (should (equal messages
                     (list (cons (nth 2 case) "Ready: s: waiting")))))))

(ert-deftest agent-test-notify-always-echoes-blocking-request ()
  "Echo a blocking request even when a visual alert shows it."
  (require 'alert)
  (let ((agent-alert-on-ready t)
        (agent-alert-style 'visual)
        messages)
    (cl-letf (((symbol-function 'alert) #'ignore)
              ((symbol-function 'message)
               (lambda (fmt &rest args)
                 (push (cons inhibit-message (apply #'format fmt args))
                       messages))))
      (agent-notify "Needs approval" "s: pending" nil 'blocking))
    (should (equal messages '((nil . "Needs approval: s: pending"))))))

(ert-deftest agent-test-alert-sound-error-is-nonfatal ()
  "Report sound playback errors without signaling."
  (let ((sound-file (make-temp-file "agent-test-sound" nil ".aiff"))
        messages)
    (unwind-protect
        (let ((agent-alert-style 'sound)
              (agent-alert-sound sound-file))
          (cl-letf (((symbol-function 'play-sound-file)
                     (lambda (_file) (error "no sound support")))
                    ((symbol-function 'message)
                     (lambda (format-string &rest args)
                       (push (apply #'format format-string args) messages))))
            (should (condition-case nil
                        (progn
                          (agent--alert-sound)
                          t)
                      (error nil)))
            (should (member "AI alert sound failed: no sound support" messages))))
      (delete-file sound-file))))

(ert-deftest agent-test-alert-indicator-active ()
  "Return the bell-on icon when alerts are enabled."
  (let ((agent-alert-on-ready t))
    (should (equal (agent-alert-indicator) "🔔"))))

(ert-deftest agent-test-alert-indicator-inactive ()
  "Return the bell-off icon when alerts are disabled."
  (let ((agent-alert-on-ready nil))
    (should (equal (agent-alert-indicator) "🔕"))))

(ert-deftest agent-test-parse-skill-frontmatter-argument-metadata ()
  "Parse shared skill argument metadata from frontmatter."
  (let ((file (make-temp-file "skill" nil ".md")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "---\n")
            (insert "name: convert\n")
            (insert "description: Convert citations\n")
            (insert "argument-hint: FILE\n")
            (insert "argument-choices: a, b\n")
            (insert "argument-default: a\n")
            (insert "argument-multiple: false\n")
            (insert "user-invocable: false\n")
            (insert "model: gpt-5.5\n")
            (insert "---\n"))
          (let ((meta (agent-parse-skill-frontmatter file)))
            (should (equal (plist-get meta :name) "convert"))
            (should (equal (plist-get meta :argument-choices) '("a" "b")))
            (should (equal (plist-get meta :argument-default) "a"))
            (should-not (plist-get meta :argument-multiple))
            (should-not (plist-get meta :user-invocable))
            (should (equal (plist-get meta :model) "gpt-5.5"))))
      (delete-file file))))

;;;; Session identity

(ert-deftest agent-test-session-buffer-name-claude-directory-only ()
  "Derive a Claude buffer name from a session without an instance."
  (should (equal (agent-session-buffer-name
                  (agent-session-create :backend 'claude-code
                                        :directory "~/repos/proj/"))
                 "*claude:~/repos/proj/*")))

(ert-deftest agent-test-session-buffer-name-claude-with-instance ()
  "Derive a Claude buffer name from a session with an instance."
  (should (equal (agent-session-buffer-name
                  (agent-session-create :backend 'claude-code
                                        :directory "~/repos/proj/"
                                        :instance "tests"))
                 "*claude:~/repos/proj/:tests*")))

(ert-deftest agent-test-session-buffer-name-codex-directory-only ()
  "Derive a Codex buffer name from a session without an instance."
  (should (equal (agent-session-buffer-name
                  (agent-session-create :backend 'codex
                                        :directory "~/repos/proj/"))
                 "*codex:~/repos/proj/*")))

(ert-deftest agent-test-session-buffer-name-codex-with-instance ()
  "Derive a Codex buffer name from a session with an instance."
  (should (equal (agent-session-buffer-name
                  (agent-session-create :backend 'codex
                                        :directory "~/repos/proj/"
                                        :instance "tests"))
                 "*codex:~/repos/proj/:tests*")))

(ert-deftest agent-test-session-lazily-backfills-from-buffer-name ()
  "Backfill a session struct by parsing a legacy buffer name."
  (let ((agent-backends nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/backfill-proj/:tests*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (let* ((agent-account--starting '(one . "work"))
               (session (agent-session buf)))
          (should session)
          (should (eq (agent-session-backend session) 'one))
          (should (equal (agent-session-directory session)
                         "~/repo/backfill-proj/"))
          (should (equal (agent-session-instance session) "tests"))
          (should (equal (agent-session-account session) "work"))
          (should (eq (buffer-local-value 'agent--session buf) session))
          (should (eq (buffer-local-value 'agent--backend buf) 'one)))))))

(ert-deftest agent-test-session-returns-nil-for-non-session-buffer ()
  "Return nil for buffers that belong to no registered backend."
  (let ((agent-backends nil))
    (with-temp-buffer
      (should-not (agent-session (current-buffer))))))

(ert-deftest agent-test-session-round-trips-native-buffer-name ()
  "Round-trip a native session buffer name through the session struct."
  (let ((agent-backends nil))
    (with-temp-buffer
      (rename-buffer "*claude:~/repo/roundtrip-proj/:tests*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'claude-code
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (should (equal (agent-session-buffer-name (agent-session buf))
                       (buffer-name buf)))))))

(ert-deftest agent-test-session-prefers-explicitly-set-struct ()
  "Return the explicitly stored struct instead of re-deriving one."
  (with-temp-buffer
    (let ((session (agent-session-create :backend 'codex
                                         :directory "~/repos/proj/")))
      (agent--set-session (current-buffer) session)
      (should (eq (agent-session (current-buffer)) session)))))

(ert-deftest agent-test-session-buffer-name-normalizes-directory ()
  "Normalize raw session directories when deriving the buffer name."
  (let ((directory "/tmp/agent-test-dir"))
    (make-directory directory t)
    (unwind-protect
        (should (equal (agent-session-buffer-name
                        (agent-session-create :backend 'codex
                                              :directory directory))
                       (format "*codex:%s*"
                               (file-name-as-directory
                                (file-truename directory)))))
      (delete-directory directory))))

(ert-deftest agent-test-capture-session-replaces-stale-struct ()
  "Re-capture session identity over an earlier accountless struct."
  (let ((agent-backends nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/recapture-proj/:tests*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))))
        (agent--set-session
         buf
         (agent-session-create :backend 'one
                               :directory "~/repo/recapture-proj/"))
        (let* ((agent-account--starting '(one . "work"))
               (session (agent--capture-session buf)))
          (should (equal (agent-session-account session) "work"))
          (should (eq (buffer-local-value 'agent--session buf) session)))))))

(ert-deftest agent-test-display-name-prefers-session-struct ()
  "Use the stored session identity instead of buffer-name parsing."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))
                :find-all-buffers (lambda () (list buf))))
        (agent--set-session
         buf
         (agent-session-create :backend 'one
                               :directory "~/repo/struct-name-wins/"))
        (should (equal (agent-display-name buf) "struct-name-wins"))))))

(ert-deftest agent-test-account-column-reads-the-struct-account ()
  "Fill the switcher's account column from the session struct."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))))
        (agent--set-session
         buf
         (agent-session-create :backend 'one
                               :account "struct-account"
                               :directory "~/repo/a/"))
        (should (equal (agent--session-account-name buf)
                       "struct-account"))))))

(ert-deftest agent-test-account-column-is-blank-without-an-account ()
  "Leave the account column blank when the session records none.
Naming the backend there instead would present a tool as an account."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))))
        (agent--set-session
         buf
         (agent-session-create :backend 'one :directory "~/repo/a/"))
        (should (equal (agent--session-account-name buf) ""))))))

;;;; Session id recording

(ert-deftest agent-test-note-session-id-records-and-fires-hook-once ()
  "Record a new id on the struct and fire the hook exactly once."
  (with-temp-buffer
    (agent--set-session (current-buffer)
                        (agent-session-create :backend 'claude-code
                                              :directory "~/project/"))
    (let* ((fired 0)
           (agent-session-id-functions
            (list (lambda (_buffer) (cl-incf fired)))))
      (agent--note-session-id (current-buffer) "abc-123")
      (agent--note-session-id (current-buffer) "abc-123")
      (should (equal (agent-session-id (agent-session)) "abc-123"))
      (should (= fired 1)))))

(ert-deftest agent-test-note-session-id-updates-on-change ()
  "Record a changed id, as on a Claude branch switch, and re-fire the hook."
  (with-temp-buffer
    (agent--set-session (current-buffer)
                        (agent-session-create :backend 'claude-code
                                              :directory "~/project/"))
    (let* ((fired 0)
           (agent-session-id-functions
            (list (lambda (_buffer) (cl-incf fired)))))
      (agent--note-session-id (current-buffer) "abc-123")
      (agent--note-session-id (current-buffer) "def-456")
      (should (equal (agent-session-id (agent-session)) "def-456"))
      (should (= fired 2)))))

(ert-deftest agent-test-note-session-id-ignores-nil-and-empty ()
  "Ignore nil and empty ids."
  (with-temp-buffer
    (agent--set-session (current-buffer)
                        (agent-session-create :backend 'claude-code
                                              :directory "~/project/"))
    (agent--note-session-id (current-buffer) nil)
    (agent--note-session-id (current-buffer) "")
    (should (null (agent-session-id (agent-session))))))

(ert-deftest agent-test-start-session-seeds-resume-id ()
  "Seed the session id on a non-fork resume and leave it nil on a fork."
  (let (started
        (agent-backends nil))
    (cl-letf (((symbol-function 'agent-account-resolve) (lambda (&rest _) nil))
              ((symbol-function 'agent-account-sync) #'ignore))
      (apply #'agent-register-backend
             'one
             (agent-test--backend
              :start-session (lambda (session &rest _)
                               (setq started session)
                               (current-buffer))))
      (agent-start-session (agent-session-create :backend 'one)
                           :resume-id "res-1")
      (should (equal (agent-session-id started) "res-1"))
      (agent-start-session (agent-session-create :backend 'one)
                           :resume-id "res-2" :fork t)
      (should (null (agent-session-id started))))))

(ert-deftest agent-test-history-errors-without-agent-log ()
  "Signal a clear `user-error' when the agent-log package is missing."
  (let ((real-require (symbol-function 'require)))
    (cl-letf (((symbol-function 'require)
               (lambda (feature &optional filename noerror)
                 (if (eq feature 'agent-log)
                     nil
                   (funcall real-require feature filename noerror)))))
      (should-error (agent-history) :type 'user-error))))

(ert-deftest agent-test-session-buffers-returns-backend-buffers ()
  "Return each backend's live buffers from `agent-session-buffers'."
  (with-temp-buffer
    (let ((buf (current-buffer))
          (agent-backends nil))
      (apply #'agent-register-backend
             'one
             (agent-test--backend
              :find-all-buffers (lambda () (list buf))))
      (should (equal (agent-session-buffers) (list buf))))))

;;;; Backend struct registry

(ert-deftest agent-test-register-backend-rejects-unknown-keyword ()
  "Signal an error when registering a backend with an unknown keyword."
  (let ((agent-backends nil))
    (should-error
     (apply #'agent-register-backend
      'bad
      (agent-test--backend :bogus-slot #'ignore)))))

(ert-deftest agent-test-registered-backend-is-struct ()
  "Store registrations as `agent-backend' structs keyed by name."
  (let ((agent-backends nil))
    (apply #'agent-register-backend 'one (agent-test--backend))
    (let ((struct (agent-backend 'one)))
      (should (agent-backend-p struct))
      (should (eq (agent-backend-name struct) 'one))
      (should (equal (agent-backend-label struct) "Test")))))

(ert-deftest agent-test-register-backend-accepts-keyword-spread ()
  "Register a backend from spread keyword arguments."
  (let ((agent-backends nil))
    (agent-register-backend
     'kwspread
     :buffer-p (lambda (_buffer) nil)
     :find-all-buffers (lambda () nil)
     :start-session #'ignore
     :label "Spread")
    (let ((struct (agent-backend 'kwspread)))
      (should (agent-backend-p struct))
      (should (eq (agent-backend-name struct) 'kwspread))
      (should (equal (agent-backend-label struct) "Spread"))
      (should (eq (agent-backend-start-session struct) #'ignore)))))

(ert-deftest agent-test-backend-lookup-returns-nil-when-unregistered ()
  "Return nil from `agent-backend' for unregistered backend names."
  (let ((agent-backends nil))
    (apply #'agent-register-backend 'one (agent-test--backend :program "one-cli"))
    (should (equal (agent-backend-program (agent-backend 'one)) "one-cli"))
    (should-not (agent-backend 'unregistered))))

(ert-deftest agent-test-detect-backend-resolves-with-struct-registry ()
  "Resolve a buffer's backend through struct-based registrations."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (should (eq (agent--detect-backend buf) 'one))))))

(ert-deftest agent-test-backend-accepts-the-new-capability-slots ()
  "Register a backend that supplies every slot the unified menu dispatches on."
  (let ((agent-backends nil))
    (agent-register-backend
     'stub
     :buffer-p #'ignore
     :find-all-buffers #'ignore
     :start-session #'ignore
     :resume #'ignore
     :session-headers #'ignore
     :session-prompt #'ignore
     :prepare-fork #'ignore)
    (let ((struct (agent-backend 'stub)))
      (should (agent-backend-resume struct))
      (should (agent-backend-session-headers struct))
      (should (agent-backend-session-prompt struct))
      (should (agent-backend-prepare-fork struct)))))

(ert-deftest agent-test-backend-capability-slots-are-optional ()
  "A backend that supplies none of the new slots still registers."
  (let ((agent-backends nil))
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore)
    (let ((struct (agent-backend 'stub)))
      (should-not (agent-backend-resume struct))
      (should-not (agent-backend-session-headers struct))
      (should-not (agent-backend-session-prompt struct))
      (should-not (agent-backend-prepare-fork struct)))))

(ert-deftest agent-test-start-session-dispatches-to-backend ()
  "Dispatch session starts to the backend's start-session function."
  (let* ((agent-backends nil)
         (buffer (generate-new-buffer " *agent-test-session*"))
         (session (agent-session-create :backend 'one :directory "/tmp/"))
         captured)
    (unwind-protect
        (progn
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :start-session (lambda (sess &rest options)
                             (setq captured (cons sess options))
                             buffer)))
          (should (eq (agent-start-session session :resume-id "abc") buffer))
          (should (eq (car captured) session))
          (should (equal (plist-get (cdr captured) :resume-id) "abc")))
      (kill-buffer buffer))))

(ert-deftest agent-test-start-session-rejects-unsupported-backend ()
  "Signal a user error for backends without start-session support."
  (let ((agent-backends nil)
        (session (agent-session-create :backend 'codex :directory "/tmp/")))
    (should-error (agent-start-session session) :type 'user-error)))

(ert-deftest agent-test-start-session-binds-starting-account ()
  "Bind `agent-account--starting' and sync before the backend start call."
  (let ((agent-backends nil)
        (events nil))
    (apply #'agent-register-backend
     'one
     (agent-test--backend
      :start-session (lambda (_session &rest _)
                       (push (cons 'start agent-account--starting) events))))
    (cl-letf (((symbol-function 'agent-account-sync)
               (lambda (backend account)
                 (push (cons 'sync (cons backend account)) events))))
      (agent-start-session
       (agent-session-create :backend 'one :account "work")))
    (should (equal (nreverse events)
                   '((sync . (one . "work"))
                     (start . (one . "work")))))))

(ert-deftest agent-test-start-session-backfills-account-from-current ()
  "Fill an accountless session's account slot from the active account."
  (let ((agent-backends nil)
        (agent-account--current (make-hash-table :test #'eq))
        (events nil)
        captured-account captured-starting)
    (puthash 'one "work" agent-account--current)
    (apply #'agent-register-backend
     'one
     (agent-test--backend
      :accounts '(("work" . "/tmp/agent-test-work/"))
      :start-session (lambda (session &rest _)
                       (setq captured-account (agent-session-account session)
                             captured-starting agent-account--starting))))
    (cl-letf (((symbol-function 'agent-account-sync)
               (lambda (backend account)
                 (push (cons backend account) events))))
      (let ((session (agent-session-create :backend 'one)))
        (agent-start-session session)
        (should (equal (agent-session-account session) "work"))))
    (should (equal captured-account "work"))
    (should (equal captured-starting '(one . "work")))
    (should (equal events '((one . "work"))))))

(ert-deftest agent-test-start-session-applies-directory-rule ()
  "Resolve an accountless session's account from its ambient directory."
  (let* ((root (file-name-as-directory (make-temp-file "agent-test-rule" t)))
         (agent-backends nil)
         (agent-account--current (make-hash-table :test #'eq))
         (agent-account-directory-rules `((,root . "work")))
         captured)
    (unwind-protect
        (progn
          (puthash 'one "personal" agent-account--current)
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :accounts '(("work" . "/tmp/agent-test-work/")
                        ("personal" . "/tmp/agent-test-personal/"))
            :ambient-directory (lambda () root)
            :start-session (lambda (session &rest _)
                             (setq captured
                                   (list (agent-session-directory session)
                                         (agent-session-account session)
                                         agent-account--starting)))))
          (cl-letf (((symbol-function 'agent-account-sync) #'ignore))
            (agent-start-session (agent-session-create :backend 'one))
            (should (equal captured `(,root "work" (one . "work"))))
            (agent-start-session
             (agent-session-create :backend 'one :account "personal"))
            (should (equal (cdr captured) '("personal" (one . "personal"))))))
      (delete-directory root t))))

(ert-deftest agent-test-start-new-session-applies-directory-rule ()
  "Start a new session under the account its ambient directory's rule names."
  (let* ((root (file-name-as-directory (make-temp-file "agent-test-rule" t)))
         (agent-backends nil)
         (agent-account--current (make-hash-table :test #'eq))
         (agent-account-directory-rules `((,root . "work")))
         captured)
    (unwind-protect
        (progn
          (puthash 'one "personal" agent-account--current)
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :accounts '(("work" . "/tmp/agent-test-work/")
                        ("personal" . "/tmp/agent-test-personal/"))
            :ambient-directory (lambda () root)
            :start-session (lambda (session &rest _)
                             (setq captured (agent-session-account session)))))
          (cl-letf (((symbol-function 'agent-account-sync) #'ignore))
            (agent--start-new-session-for-backend 'one))
          (should (equal captured "work"))
          (should (equal (agent-account-current 'one) "personal")))
      (delete-directory root t))))

(ert-deftest agent-test-start-session-blocks-logged-out-account ()
  "Refuse to start a session for an account with missing credentials."
  (let* ((home (make-temp-file "agent-test-account" t))
         (agent-backends nil)
         started)
    (unwind-protect
        (progn
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :accounts `(("work" . ,home))
            :credential-file "auth.json"
            :start-session (lambda (&rest _) (setq started t))))
          (should-error
           (agent-start-session
            (agent-session-create :backend 'one :account "work"))
           :type 'user-error)
          (should-not started))
      (delete-directory home t))))

(ert-deftest agent-test-start-session-allows-logged-in-account ()
  "Start a session normally when the account's credentials exist."
  (let* ((home (make-temp-file "agent-test-account" t))
         (agent-backends nil)
         started)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "auth.json" home)
            (insert "{\"token\": \"x\"}"))
          (apply #'agent-register-backend
           'one
           (agent-test--backend
            :accounts `(("work" . ,home))
            :credential-file "auth.json"
            :start-session (lambda (&rest _) (setq started t))))
          (cl-letf (((symbol-function 'agent-account-sync) #'ignore))
            (agent-start-session
             (agent-session-create :backend 'one :account "work")))
          (should started))
      (delete-directory home t))))

(ert-deftest agent-test-account-sync-reads-backend-account-slots ()
  "Sync shared symlinks through the real backend registry slots."
  (let* ((root (make-temp-file "agent-account-sync" t))
         (canonical (expand-file-name "canonical/" root))
         (home (expand-file-name "home/" root))
         (agent-backends nil)
         (inits nil))
    (unwind-protect
        (progn
          (make-directory canonical t)
          (with-temp-file (expand-file-name "settings.json" canonical)
            (insert "{\"shared\": true}"))
          (apply #'agent-register-backend
           'throwaway
           (agent-test--backend
            :accounts `(("work" . ,home))
            :canonical-home canonical
            :shared-config-items '("settings.json")
            :account-init (lambda (account) (push account inits))))
          (agent-account-sync 'throwaway "work")
          (let ((link (expand-file-name "settings.json" home)))
            (should (file-symlink-p link))
            (should (equal (file-truename link)
                           (file-truename
                            (expand-file-name "settings.json" canonical)))))
          (should (equal inits '("work"))))
      (delete-directory root t))))

;;;; Session state machine

(ert-deftest agent-test-session-event-stop-marks-awaiting-input ()
  "Transition sessions to awaiting-input on stop events."
  (let ((agent-backends nil)
        (agent-alert-on-ready nil))
    (with-temp-buffer
      (agent-session-event (current-buffer) 'stop)
      (should (eq agent--session-state 'awaiting-input))
      (should (floatp agent--session-state-changed-at)))))

(ert-deftest agent-test-session-event-idle-prompt-alerts ()
  "Fire the ready alert on idle-prompt events."
  (let ((agent-backends nil)
        notified)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (cl-letf (((symbol-function 'agent-notify)
                 (lambda (title message &rest _)
                   (setq notified (list title message)))))
        (agent-session-event (current-buffer) 'idle-prompt))
      (should (eq agent--session-state 'awaiting-input))
      (should (equal notified
                     '("Session ready"
                       "project: waiting for your response"))))))

(ert-deftest agent-test-notify-ready-dispatches-backend-notify ()
  "Dispatch the ready alert through the backend's notify slot."
  (let ((agent-backends nil)
        notified fallback)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :notify (lambda (title message &optional blocking buffer)
                    (setq notified (list title message blocking buffer)))))
        (cl-letf (((symbol-function 'agent-notify)
                   (lambda (&rest args) (setq fallback args))))
          (agent--session-notify-ready buf))
        (should (equal notified
                       (list "Test ready"
                             "project: waiting for your response"
                             nil buf)))
        (should-not fallback)))))

(ert-deftest agent-test-notify-ready-falls-back-to-agent-notify ()
  "Fall back to `agent-notify' when the backend lacks a notify slot."
  (let ((agent-backends nil)
        notified)
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (cl-letf (((symbol-function 'agent-notify)
                   (lambda (title message &rest _)
                     (setq notified (list title message)))))
          (agent--session-notify-ready buf))
        (should (equal notified
                       '("Test ready"
                         "project: waiting for your response")))))))

(ert-deftest agent-test-notify-ready-prefers-struct-name ()
  "Derive the ready-alert project name from the session struct.
A uniquified buffer name defeats buffer-name parsing, but the
stored struct still yields the project name."
  (let ((agent-backends nil)
        notified)
    (with-temp-buffer
      (rename-buffer "*claude:~/x/:a*<2>" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (setq-local agent--session
                    (agent-session-create :backend 'one
                                          :directory "~/repo/project/"
                                          :instance "a"))
        (cl-letf (((symbol-function 'agent-notify)
                   (lambda (title message &rest _)
                     (setq notified (list title message)))))
          (agent--session-notify-ready buf))
        (should (equal notified
                       '("Test ready"
                         "project: waiting for your response")))))))

(ert-deftest agent-test-session-event-stop-does-not-alert ()
  "Do not fire the ready alert on bare stop events."
  (let ((agent-backends nil)
        notified)
    (with-temp-buffer
      (cl-letf (((symbol-function 'agent-notify)
                 (lambda (&rest args) (setq notified args))))
        (agent-session-event (current-buffer) 'stop))
      (should-not notified))))

(ert-deftest agent-test-session-event-submit-marks-busy ()
  "Return sessions to busy when input is submitted while awaiting input."
  (with-temp-buffer
    (setq-local agent--session-state 'awaiting-input)
    (agent-session-event (current-buffer) 'submit)
    (should (eq agent--session-state 'busy))))

(ert-deftest agent-test-session-event-exit-request-marks-closing ()
  "Mark sessions closing on exit-request events."
  (with-temp-buffer
    (agent-session-event (current-buffer) 'exit-request)
    (should (eq agent--session-state 'closing))))

(ert-deftest agent-test-session-event-records-transition-times ()
  "Record a fresh timestamp on every session event."
  (let ((agent-backends nil)
        (agent-alert-on-ready nil))
    (with-temp-buffer
      (agent-session-event (current-buffer) 'stop)
      (let ((first agent--session-state-changed-at))
        (should (floatp first))
        (agent-session-event (current-buffer) 'submit)
        (should (>= agent--session-state-changed-at first))))))

(ert-deftest agent-test-session-event-rejects-unknown-events ()
  "Signal an error for unknown session events."
  (with-temp-buffer
    (should-error (agent-session-event (current-buffer) 'bogus))))

(ert-deftest agent-test-session-event-ignores-dead-buffers ()
  "Ignore session events delivered for killed buffers."
  (let ((buf (generate-new-buffer "agent-dead-test")))
    (kill-buffer buf)
    (should-not (agent-session-event buf 'stop))))

(ert-deftest agent-test-session-event-chain-suppresses-ready-alert ()
  "Suppress the ready alert when the before-exit chain consumes the event."
  (let ((agent-backends nil)
        notified)
    (with-temp-buffer
      (cl-letf (((symbol-function 'agent-notify)
                 (lambda (&rest args) (setq notified args)))
                ((symbol-function 'agent--before-exit-transition)
                 (lambda (_buffer _event) t)))
        (agent-session-event (current-buffer) 'idle-prompt))
      (should (eq agent--session-state 'awaiting-input))
      (should-not notified))))

(ert-deftest agent-test-session-event-submit-when-busy-is-noop ()
  "Ignore submit events when the session is already busy.
Backend submission hooks can multi-fire and fire on no-turn
submissions; a redundant submit must not refresh the transition
timestamp."
  (with-temp-buffer
    (setq-local agent--session-state 'busy)
    (agent-session-event (current-buffer) 'submit)
    (should (eq agent--session-state 'busy))
    (should-not agent--session-state-changed-at)))

;;;; Core send wrappers

(ert-deftest agent-test-send-string-emits-submit-and-dispatches ()
  "Emit a submit event, then dispatch to the backend send slot."
  (let ((agent-backends nil)
        events)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :send-string (lambda (cmd &optional buffer)
                          (push (list cmd buffer agent--session-state)
                                events))))
        (setq-local agent--session-state 'awaiting-input)
        (agent-send-string "hello" buf)
        (should (equal events (list (list "hello" buf 'busy))))))))

(ert-deftest agent-test-submit-prefers-atomic-submit-command ()
  "Dispatch through the backend's atomic submit slot when present."
  (let ((agent-backends nil)
        events)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :submit (lambda (cmd &optional _buffer)
                            (push (list 'submit cmd) events))
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))))
        (agent-submit "/retro" buf)
        (should (equal events '((submit "/retro"))))))))

(ert-deftest agent-test-submit-falls-back-to-send-and-return ()
  "Compose send-command and send-return when no atomic submit exists."
  (let ((agent-backends nil)
        events)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :send-string (lambda (cmd &optional _buffer)
                          (push (list 'command cmd) events))
          :send-return (lambda (&optional _buffer) (push 'return events))))
        (agent-submit "/retro" buf)
        (should (equal (nreverse events) '((command "/retro") return)))))))

(ert-deftest agent-test-send-return-emits-submit-event ()
  "Return sessions to busy when the pending prompt is submitted."
  (let ((agent-backends nil)
        sent)
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))
          :send-return (lambda (&optional _buffer) (setq sent t))))
        (setq-local agent--session-state 'awaiting-input)
        (agent-send-return buf)
        (should sent)
        (should (eq agent--session-state 'busy))))))

(ert-deftest agent-test-send-string-rejects-slotless-backends ()
  "Signal a user error when the backend lacks the send slot."
  (let ((agent-backends nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
         'one
         (agent-test--backend
          :buffer-p (lambda (candidate) (eq candidate buf))))
        (should-error (agent-send-string "hello" buf) :type 'user-error)))))

(ert-deftest agent-test-session-teardown-runs-once ()
  "Teardown runs registered closures exactly once and releases the key."
  (let ((calls 0))
    (with-temp-buffer
      (push (lambda () (setq calls (1+ calls))) agent--teardown-functions)
      (puthash (current-buffer) "a" agent--session-keys)
      (agent--session-teardown (current-buffer))
      (agent--session-teardown (current-buffer))
      (should (= calls 1))
      (should-not (gethash (current-buffer) agent--session-keys)))))

(ert-deftest agent-test-session-key-owns-its-buffer-kill-cleanup ()
  "Assigning a key also arranges its release when the buffer dies."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq)))
    (let ((buf (generate-new-buffer " *agent-key-owner*")))
      (apply #'agent-register-backend
       'one
       (agent-test--backend
        :buffer-p (lambda (candidate) (eq candidate buf))))
      (with-current-buffer buf (agent--assign-session-key))
      (should (gethash buf agent--session-keys))
      (kill-buffer buf)
      (should-not (gethash buf agent--session-keys)))))

(ert-deftest agent-test-kill-then-resume-does-not-report-key-leak ()
  "Resuming after process teardown and buffer kill reports no key leak."
  (let ((agent-backends nil)
        (agent--session-keys (make-hash-table :test 'eq))
        buffers warnings)
    (let ((old (generate-new-buffer " *agent-key-old*"))
          new)
      (unwind-protect
          (progn
            (setq buffers (list old))
            (apply #'agent-register-backend
             'one
             (agent-test--backend
              :buffer-p (lambda (candidate) (memq candidate buffers))
              :find-all-buffers (lambda () buffers)))
            (cl-letf (((symbol-function 'agent--report-leak)
                       (lambda (&rest warning) (push warning warnings))))
              (with-current-buffer old
                (agent--install-session-teardown)
                (agent--assign-session-key)
                (agent--session-teardown old))
              (agent--ensure-all-session-keys)
              (kill-buffer old)
              (setq new (generate-new-buffer " *agent-key-new*")
                    buffers (list new))
              (with-current-buffer new (agent--assign-session-key))
              (should-not warnings)
              (should (gethash new agent--session-keys))))
        (when (buffer-live-p old) (kill-buffer old))
        (when (buffer-live-p new) (kill-buffer new))))))

(ert-deftest agent-test-session-teardown-survives-erroring-closure ()
  "An erroring closure does not abort the rest of teardown."
  (let ((ran nil))
    (with-temp-buffer
      (push (lambda () (setq ran t)) agent--teardown-functions)
      (push (lambda () (error "boom")) agent--teardown-functions)
      (let ((warning-minimum-log-level :emergency))
        (agent--session-teardown (current-buffer)))
      (should ran))))

(defun agent-test--menu-keys ()
  "Return every key bound in `agent-menu', flattened.
Groups are vectors of (CLASS PLIST CHILDREN) and suffixes are lists of
\(CLASS . PLIST), so a key lives in the cdr of a suffix node."
  (let ((keys nil))
    (letrec ((walk (lambda (node)
                     (cond
                      ((vectorp node) (mapc walk (append node nil)))
                      ((consp node)
                       (when-let* ((key (plist-get (cdr node) :key)))
                         (push key keys))
                       (mapc walk node))))))
      (funcall walk (get 'agent-menu 'transient--layout)))
    (nreverse keys)))

(defun agent-test--key-prefix-clashes (keys)
  "Return (PREFIX . KEY) for each of KEYS that is a proper prefix of another.
Keys are compared as event sequences, so \"p\" clashes with \"p c\", and
\"-\" with \"-c\", which is the two events - and c."
  (let (clashes)
    (dolist (prefix keys)
      (dolist (key keys)
        (let ((short (append (kbd prefix) nil))
              (long (append (kbd key) nil)))
          (when (and (< (length short) (length long))
                     (equal short (take (length short) long)))
            (push (cons prefix key) clashes)))))
    (nreverse clashes)))

(ert-deftest agent-test-key-prefix-clashes-finds-them ()
  "The check catches both a spaced prefix and a dashed one."
  (should (equal (agent-test--key-prefix-clashes '("p c" "p" "x"))
                 '(("p" . "p c"))))
  (should (equal (agent-test--key-prefix-clashes '("-" "-c"))
                 '(("-" . "-c"))))
  (should-not (agent-test--key-prefix-clashes '("p c" "p i" "-c" "x"))))

(ert-deftest agent-test-menu-keys-are-not-prefixes-of-each-other ()
  "No `agent-menu' key is a proper prefix of another.
Such a key breaks the whole menu when it opens, not at definition."
  (let ((keys (agent-test--menu-keys)))
    (should (> (length keys) 20))
    (should-not (agent-test--key-prefix-clashes keys))))

(ert-deftest agent-test-menu-reserved-prefixes-are-as-documented ()
  "The prefixes the comment on `agent-menu' lists are the real ones."
  (should (equal (sort (delete-dups
                        (delq nil
                              (mapcar (lambda (key)
                                        (let ((events (append (kbd key) nil)))
                                          (when (cdr events)
                                            (string (car events)))))
                                      (agent-test--menu-keys))))
                       #'string<)
                 '("-" "a" "g" "m" "p" "t"))))

(ert-deftest agent-test-menu-has-no-backend-column ()
  "Build the whole menu statically, with no per-backend group."
  (should-not (fboundp 'agent-menu--backend-children))
  (should-not (fboundp 'agent-menu--backend-column))
  (should-not (memq 'menu-suffixes
                    (mapcar #'car (cdr (cl-struct-slot-info 'agent-backend))))))

(ert-deftest agent-test-menu-binds-the-unified-commands ()
  "Bind every unified session command in the static layout."
  (let ((keys (agent-test--menu-keys)))
    (dolist (key '("l" "o" "r" "s" "b" "a l" "a u" "n" "d" "X" "-a" "-c" "-w"
                   "g s" "g r" "g d"
                   "t ." "t r" "p c" "p i" "p a"))
      (should (member key keys)))
    (dolist (key '("O" "b s" "H" "F" "U" "-x" "-A" "T" "K" "f" "S" "m" "g" "t"
                   "." "e" "N" "B" "L" "u" "a" "c" "p" "i" "b n"
                   "t a" "t c" "t o"))
      (should-not (member key keys))))
  (dolist (binding '(("o" . agent-resume)
                     ("n" . agent-new-session)
                     ("d" . agent-dashboard)
                     ("g r" . agent-restore-sessions)
                     ("g s" . agent-save-session-group)
                     ("g d" . agent-delete-session-group)
                     ("r" . agent-restart)
                     ("R" . agent-rename-session)
                     ("s" . agent-select-session)))
    (should (eq (plist-get (cdr (transient-get-suffix 'agent-menu (car binding)))
                           :command)
                (cdr binding)))))

(ert-deftest agent-test-menu-has-no-alert-toggle-command ()
  "Toggle alerts through the option infix alone, not a command."
  (should-not (fboundp 'agent-toggle-alert)))

;;;; Act on thing at point

(defvar slack-current-buffer)

(ert-deftest agent-test-extractor-at-point-finds-a-backtrace ()
  "Route a backtrace buffer to the backtrace debugger."
  (with-temp-buffer
    (rename-buffer "*Backtrace*" t)
    (should (eq (agent--extractor-at-point) 'agent--backtrace-context))))

(ert-deftest agent-test-extractor-at-point-finds-a-slack-message ()
  "Route a Slack room buffer to the Slack message router."
  (with-temp-buffer
    (let ((slack-current-buffer 'room))
      (should (eq (agent--extractor-at-point) 'agent-slack-context)))))

(ert-deftest agent-test-resume-session-id-is-parsed ()
  "Find the session id in a Claude Code resume command."
  (should (equal (agent--resume-session-id
                  "x\nResume: `claude --resume 0e4735ae-23ff-4f00-8dc9-bd349a863723`")
                 "0e4735ae-23ff-4f00-8dc9-bd349a863723"))
  (should-not (agent--resume-session-id "session 0e4735ae-23ff-4f00-8dc9-bd349a863723"))
  (should-not (agent--resume-session-id nil)))

(ert-deftest agent-test-extractor-at-point-finds-a-resume-message ()
  "A Slack message with a resume command routes to the resume extractor."
  (with-temp-buffer
    (let ((slack-current-buffer 'room))
      (insert (propertize "first message\n" 'ts "1.0"))
      (insert (propertize "Needs you\nResume: `claude --resume 0e4735ae-23ff-4f00-8dc9-bd349a863723`\n" 'ts "2.0"))
      (goto-char (point-min))
      (should (eq (agent--extractor-at-point) 'agent-slack-context))
      (search-forward "Needs you")
      (should (eq (agent--extractor-at-point) 'agent-slack-resume-context)))))

(ert-deftest agent-test-extractor-origin-picks-account ()
  "A thing whose origin a rule names is routed under that rule's account."
  (let ((agent-account-origin-rules '(("\\`slack:Work\\'" . "work")))
        target)
    (put 'agent-test--origin-extractor 'agent-origin-function
         (lambda () "slack:Work"))
    (fset 'agent-test--origin-extractor
          (lambda (callback) (funcall callback '(:text "hi"))))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'stub))
              ((symbol-function 'agent-account-selection-names)
               (lambda (_) '("work" "personal")))
              ((symbol-function 'agent-account-current)
               (lambda (_) "personal"))
              ((symbol-function 'agent--deliver-context)
               (lambda (_context _existing _origin resolved)
                 (setq target resolved))))
      (agent--act-on-context 'agent-test--origin-extractor nil)
      (should (equal target '(stub . "work")))
      (put 'agent-test--origin-extractor 'agent-origin-function
           (lambda () "slack:Other"))
      (agent--act-on-context 'agent-test--origin-extractor nil)
      (should (equal target '(stub . "personal"))))))

(ert-deftest agent-test-session-naming-extractor-prompts-for-nothing ()
  "Acting on a thing that names a session resolves no backend."
  (let (delivered)
    (cl-letf (((symbol-function 'agent--resolve-backend-account)
               (lambda (&rest _) (error "Should not resolve a backend")))
              ((symbol-function 'agent--deliver-context)
               (lambda (context existing _origin target)
                 (setq delivered (list context existing target)))))
      (should-error (agent--act-on-context
                     (lambda (callback) (funcall callback '(:resume-id "abc")))
                     nil))
      (should-not delivered)
      (put 'agent-test--naming-extractor 'agent-names-session t)
      (fset 'agent-test--naming-extractor
            (lambda (callback) (funcall callback '(:resume-id "abc"))))
      (agent--act-on-context 'agent-test--naming-extractor nil)
      (should (equal delivered '((:resume-id "abc") nil nil))))))

(ert-deftest agent-test-resume-context-shows-a-live-session ()
  "A resume context whose session has a buffer shows that buffer."
  (with-temp-buffer
    (let ((buffer (current-buffer))
          shown)
      (cl-letf (((symbol-function 'agent--buffer-for-session-id)
                 (lambda (id) (and (equal id "abc") buffer)))
                ((symbol-function 'agent-start-session)
                 (lambda (&rest _) (error "Should not start a session")))
                ((symbol-function 'pop-to-buffer)
                 (lambda (b &rest _) (setq shown b))))
        (should (eq (agent--deliver-context
                     '(:resume-id "abc" :backend claude-code :directory "/w/")
                     t nil nil)
                    buffer))
        (should (eq shown buffer))))))

;; A session resumed from a thing took a name made from its id, which
;; nobody recognises in a list of sessions.  A context can now give the
;; name the session had.
(ert-deftest agent-test-resume-context-takes-the-name-given ()
  "Resume under the instance name the context gives, for either backend.
A live session holding the name makes it NAME-N, and a context that
gives none still gets a name made from the session id."
  (dolist (backend '(claude-code codex))
    (let ((holders nil) started)
      (cl-letf (((symbol-function 'agent--buffer-for-session-id) #'ignore)
                ((symbol-function 'agent--check-resumable) #'ignore)
                ((symbol-function 'agent--instance-holders)
                 (lambda (holder-backend directory)
                   (should (eq holder-backend backend))
                   (should (equal directory "/w/"))
                   holders))
                ((symbol-function 'agent-start-session)
                 (lambda (session &rest options)
                   (push (cons session options) started)
                   (current-buffer)))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (let ((context (list :resume-id "0f46dece-80e4" :backend backend
                             :directory "/w" :instance "fix-the-build")))
          (agent--resume-context-session context)
          (should (equal (agent-session-instance (caar started))
                         "fix-the-build"))
          (should (eq (agent-session-backend (caar started)) backend))
          (should (equal (plist-get (cdar started) :resume-id)
                         "0f46dece-80e4"))
          (setq holders (list (cons "fix-the-build" (current-buffer))
                              (cons "fix-the-build-1" (current-buffer))))
          (agent--resume-context-session context)
          (should (equal (agent-session-instance (caar started))
                         "fix-the-build-2")))
        (agent--resume-context-session
         (list :resume-id "0f46dece-80e4" :backend backend :directory "/w"))
        (should (equal (agent-session-instance (caar started))
                       "resume-0f46dece"))))))

(ert-deftest agent-test-resume-context-shows-a-live-session-in-place ()
  "A live session takes the selected window, or the window showing it.
Popping it to another window split the frame, as the session switcher
never does."
  (save-window-excursion
    (delete-other-windows)
    (let ((origin (generate-new-buffer " *agent-test-origin*"))
          (session (generate-new-buffer " *agent-test-session*"))
          (context '(:resume-id "abc" :backend claude-code :directory "/w/")))
      (unwind-protect
          (cl-letf (((symbol-function 'agent--buffer-for-session-id)
                     (lambda (_id) session)))
            (switch-to-buffer origin)
            (agent--resume-context-session context)
            (should (one-window-p))
            (should (eq (window-buffer (selected-window)) session))
            (switch-to-buffer origin)
            (let ((origin-window (selected-window))
                  (other (split-window)))
              (set-window-buffer other session)
              (agent--resume-context-session context)
              (should (eq (selected-window) other))
              (should (eq (window-buffer origin-window) origin))
              (should (= (length (window-list)) 2))))
        (kill-buffer origin)
        (kill-buffer session)))))

(ert-deftest agent-test-resume-context-resumes-a-closed-session ()
  "A resume context with no live buffer resumes the session in its directory."
  (with-temp-buffer
    (let ((buffer (current-buffer))
          started)
      (cl-letf (((symbol-function 'agent--buffer-for-session-id) #'ignore)
                ((symbol-function 'agent--check-resumable) #'ignore)
                ((symbol-function 'agent-start-session)
                 (lambda (session &rest options)
                   (setq started (list session options))
                   buffer))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (should (eq (agent--deliver-context
                     '(:resume-id "0e4735ae-23ff" :backend claude-code
                       :directory "/w/proj")
                     nil nil nil)
                    buffer))
        (let ((session (car started)))
          (should (eq (agent-session-backend session) 'claude-code))
          (should (equal (agent-session-directory session) "/w/proj/"))
          (should (equal (agent-session-instance session) "resume-0e4735ae"))
          (should (equal (cadr started) '(:resume-id "0e4735ae-23ff"))))))))

;; A task whose session was closed before its first message records an
;; id with no transcript.  Acting on the task resumed that id, and the
;; CLI exited at once with "No conversation found".
(ert-deftest agent-test-resume-context-refuses-a-session-with-nothing-to-resume ()
  "An id the backend has no conversation for is refused before any start.
The check is asked under the account the directory resolves to when the
context names none, and a recorded session that fails it leads to the
question whether to start a new one."
  (let (asked started)
    (cl-letf* ((backend (agent-backend--create
                         :resumable-p
                         (lambda (id account)
                           (push (list id account) asked)
                           nil)))
               ((symbol-function 'agent-backend)
                (lambda (_name) backend))
               ((symbol-function 'agent-account-resolve)
                (lambda (_backend _prompt directory)
                  (should (equal directory "/w/proj/"))
                  "work"))
               ((symbol-function 'agent--buffer-for-session-id) #'ignore)
               ((symbol-function 'agent-start-session)
                (lambda (&rest args) (push args started)))
               ((symbol-function 'agent--start-named-session)
                (lambda (&rest args) (push args started)))
               ((symbol-function 'pop-to-buffer) #'ignore))
      (let ((context '(:resume-id "1b103b71-516c" :backend claude-code
                       :directory "/w/proj" :instance "fix-it")))
        (should-error (agent--resume-context-session context))
        (should (equal asked '(("1b103b71-516c" "work"))))
        (should-not started)
        (let ((question nil))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (prompt) (setq question prompt) t)))
            (should-not (agent--recorded-session-buffer context)))
          (should (string-match-p "no conversation to resume" question)))
        (should-not started)))))

(ert-deftest agent-test-extractor-at-point-finds-a-forge-topic ()
  "Route a topic in a Magit-derived buffer to the Forge router."
  (with-temp-buffer
    (setq major-mode 'magit-mode)
    (cl-letf (((symbol-function 'forge-notification-at-point) (lambda (&optional _) nil))
              ((symbol-function 'forge-topic-at-point) (lambda (&optional _) 'topic)))
      (should (eq (agent--extractor-at-point) 'agent-forge-context)))))

(ert-deftest agent-test-extractor-at-point-ignores-a-forge-buffer-without-a-topic ()
  "Fall through when a Magit-derived buffer holds no topic at point."
  (with-temp-buffer
    (setq major-mode 'magit-mode)
    (cl-letf (((symbol-function 'forge-notification-at-point) (lambda (&optional _) nil))
              ((symbol-function 'forge-topic-at-point) (lambda (&optional _) nil)))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-finds-a-notification ()
  "Route the notification at point to the Forge router.
A notification about no topic goes there too: Github notifies about
check suites, commits and releases as well, and those name a repository
and a URL, which is what routing needs."
  (with-temp-buffer
    (setq major-mode 'forge-notifications-mode)
    (cl-letf (((symbol-function 'forge-notification-at-point)
               (lambda (&optional _) 'notification))
              ((symbol-function 'forge-topic-at-point) (lambda (&optional _) nil)))
      (should (eq (agent--extractor-at-point) 'agent-forge-context)))))

(ert-deftest agent-test-extractor-at-point-falls-through-without-forge ()
  "Fall through in a Magit buffer when `forge' is not loaded.
A Magit buffer can be current with `forge' unloaded, and its lookups are
not autoloaded, so the predicate must answer nil rather than raise."
  (with-temp-buffer
    (setq major-mode 'magit-mode)
    (cl-letf (((symbol-function 'forge-notification-at-point) nil)
              ((symbol-function 'forge-topic-at-point) nil))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-never-consults-forge-elsewhere ()
  "Leave `forge' alone in buffers that cannot hold a topic."
  (with-temp-buffer
    (cl-letf (((symbol-function 'forge-topic-at-point)
               (lambda (&optional _) (error "Consulted forge"))))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-finds-an-email ()
  "Route a mu4e buffer holding a message to the email extractor."
  (with-temp-buffer
    (setq major-mode 'mu4e-view-mode)
    (cl-letf (((symbol-function 'mu4e-message-at-point) (lambda (&optional _) 'msg)))
      (should (eq (agent--extractor-at-point) 'agent-mu4e-context)))))

(ert-deftest agent-test-extractor-at-point-ignores-a-mu4e-buffer-without-a-message ()
  "Fall through when a mu4e buffer holds no message at point."
  (with-temp-buffer
    (setq major-mode 'mu4e-headers-mode)
    (cl-letf (((symbol-function 'mu4e-message-at-point) (lambda (&optional _) nil)))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-never-consults-mu4e-elsewhere ()
  "Leave mu4e alone in buffers that cannot hold a message."
  (with-temp-buffer
    (cl-letf (((symbol-function 'mu4e-message-at-point)
               (lambda (&optional _) (error "Consulted mu4e"))))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-finds-a-telegram-message ()
  "Route a telega chat buffer holding a message to the Telegram extractor."
  (with-temp-buffer
    (setq major-mode 'telega-chat-mode)
    (cl-letf (((symbol-function 'telega-msg-at) (lambda (&rest _) '(:id 1))))
      (should (eq (agent--extractor-at-point) 'agent-telega-context)))))

(ert-deftest agent-test-extractor-at-point-ignores-a-telega-buffer-without-a-message ()
  "Fall through when a telega buffer holds no message at point."
  (with-temp-buffer
    (setq major-mode 'telega-root-mode)
    (cl-letf (((symbol-function 'telega-msg-at) (lambda (&rest _) nil)))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-never-consults-telega-elsewhere ()
  "Leave telega alone in buffers that cannot hold a message."
  (with-temp-buffer
    (cl-letf (((symbol-function 'telega-msg-at)
               (lambda (&rest _) (error "Consulted telega"))))
      (should-not (agent--extractor-at-point)))))

(ert-deftest agent-test-extractor-at-point-finds-an-org-todo ()
  "Route an org TODO heading to the TODO sender."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Fix the thing\n")
    (goto-char (point-min))
    (should (eq (agent--extractor-at-point) 'agent-todo-context))))

(ert-deftest agent-test-extractor-at-point-ignores-an-org-heading-without-a-todo ()
  "Require a TODO state, not merely an org heading."
  (with-temp-buffer
    (org-mode)
    (insert "* Just a heading\n")
    (goto-char (point-min))
    (should-not (agent--extractor-at-point))))

(ert-deftest agent-test-extractor-at-point-takes-the-first-match ()
  "Take the earliest matching entry when two predicates match."
  (let ((agent-at-point-things '((always . first-extractor)
                                 (always . second-extractor))))
    (should (eq (agent--extractor-at-point) 'first-extractor))))

;; `defvar' leaves a variable that has a value alone, so an Emacs that
;; loaded the file before a thing was added to the list never got it,
;; however often the file was loaded again.
(ert-deftest agent-test-at-point-things-gain-new-defaults-on-reload ()
  "Load the file again and find the things it declares in the list.
An Emacs that loaded an older version of the file, and whose user added
a thing, gets the entries that version lacked, each in its place, and
keeps the user's entry where it was.  Once the file knows what it
declared before, an entry the user removed stays removed."
  (pcase-let
      ((`(,defaults ,upgraded ,pruned)
        (agent-test-helper-batch-eval
         '(progn
            (require 'agent)
            (let ((source (locate-library "agent.el"))
                  (defaults (copy-sequence agent-at-point-things))
                  (lacking '(agent--slack-resume-at-point-p
                             agent--org-linear-issue-at-point-p))
                  upgraded)
              (setq agent-at-point-things
                    (cons '(my-thing-p . my-thing-context)
                          (seq-remove (lambda (thing)
                                        (memq (car thing) lacking))
                                      agent-at-point-things)))
              (makunbound 'agent--at-point-things-declared)
              (load source nil t)
              (setq upgraded (copy-sequence agent-at-point-things))
              (setq agent-at-point-things
                    (seq-remove (lambda (thing)
                                  (eq (car thing) 'agent--mu4e-message-at-point-p))
                                agent-at-point-things))
              (load source nil t)
              (list defaults upgraded agent-at-point-things))))))
    (should (assq 'agent--org-linear-issue-at-point-p defaults))
    (should (equal upgraded (cons '(my-thing-p . my-thing-context) defaults)))
    (should (equal pruned
                   (seq-remove (lambda (thing)
                                 (eq (car thing) 'agent--mu4e-message-at-point-p))
                               upgraded)))))

(ert-deftest agent-test-merge-default-things ()
  "Bring a list of things up to date with the entries now declared.
A new entry goes before the default that follows it, or at the end; an
entry no longer declared goes; the user's entries, replacements and
removals stay."
  (let ((old '((a-p . a) (c-p . c)))
        (new '((a-p . a) (b-p . b) (c-p . c) (d-p . d))))
    (should (equal (agent--merge-default-things old old new) new))
    (should (equal (agent--merge-default-things old nil new) new))
    (should (equal (agent--merge-default-things
                    '((mine-p . mine) (c-p . c) (a-p . a)) old new)
                   '((mine-p . mine) (b-p . b) (c-p . c) (a-p . a) (d-p . d))))
    (should (equal (agent--merge-default-things '((c-p . c)) old new)
                   '((b-p . b) (c-p . c) (d-p . d))))
    (should (equal (agent--merge-default-things
                    '((a-p . a) (b-p . my-b) (c-p . c)) old new)
                   '((a-p . a) (b-p . my-b) (c-p . c) (d-p . d))))
    (should (equal (agent--merge-default-things
                    '((a-p . a) (mine-p . mine) (c-p . c)) old '((c-p . c)))
                   '((mine-p . mine) (c-p . c))))
    (should (equal (agent--merge-default-things
                    '((a-p . my-a) (c-p . c)) old '((c-p . c)))
                   '((a-p . my-a) (c-p . c))))))

(ert-deftest agent-test-act-on-thing-at-point-errors-without-a-thing ()
  "Signal a user error when nothing at point is actionable."
  (with-temp-buffer
    (should-error (agent-act-on-thing-at-point) :type 'user-error)))

(defun agent-test--context-extractor (context)
  "Return an extractor that yields CONTEXT immediately."
  (lambda (callback) (funcall callback context)))

(ert-deftest agent-test-anchored-context-starts-a-session-in-its-directory ()
  "Start the new session in the directory the thing carries."
  (let ((started nil))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
              ((symbol-function 'agent-project-read)
               (lambda (&rest _) (error "Consulted the project reader")))
              ((symbol-function 'agent--start-session-in)
               (lambda (_backend dir &optional _prompt _name)
                 (setq started dir)
                 (current-buffer)))
              ((symbol-function 'agent-send-string) #'ignore)
              ((symbol-function 'display-buffer) #'ignore))
      (agent--act-on-context
       (agent-test--context-extractor '(:directory "/tmp/anchored/" :payload "url"))
       nil))
    (should (equal started "/tmp/anchored/"))))

(ert-deftest agent-test-unanchored-context-reads-a-project ()
  "Choose a project from the account's sources when nothing is anchored."
  (let ((asked nil)
        (started nil))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
              ((symbol-function 'agent-account-current) (lambda (_) "epoch"))
              ((symbol-function 'agent-project-read)
               (lambda (account text _prompt callback &optional _suggestion)
                 (setq asked (list account text))
                 (funcall callback "/tmp/chosen/")))
              ((symbol-function 'agent--start-session-in)
               (lambda (_backend dir &optional _prompt _name)
                 (setq started dir)
                 (current-buffer)))
              ((symbol-function 'agent-send-string) #'ignore)
              ((symbol-function 'display-buffer) #'ignore))
      (agent--act-on-context
       (agent-test--context-extractor '(:text "hello" :payload "url"))
       nil))
    (should (equal asked '("epoch" "hello")))
    (should (equal started "/tmp/chosen/"))))

(ert-deftest agent-test-suggested-directory-leads-the-project-choice ()
  "Hand a suggested directory to the project reader instead of starting there.
A context that suggests a directory is still read for a project, so
every route ends in the same choice, with the suggestion selected."
  (let ((suggested nil)
        (started nil))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
              ((symbol-function 'agent-account-current) (lambda (_) "epoch"))
              ((symbol-function 'agent-project-read)
               (lambda (_account _text _prompt callback &optional suggestion)
                 (setq suggested suggestion)
                 (funcall callback suggestion)))
              ((symbol-function 'agent--start-session-in)
               (lambda (_backend dir &optional _prompt _name)
                 (setq started dir)
                 (current-buffer)))
              ((symbol-function 'agent-send-string) #'ignore)
              ((symbol-function 'display-buffer) #'ignore))
      (agent--act-on-context
       (agent-test--context-extractor
        '(:suggested-directory "/tmp/clone/" :text "hello" :payload "url"))
       nil))
    (should (equal suggested "/tmp/clone/"))
    (should (equal started "/tmp/clone/"))))

(ert-deftest agent-test-unanchored-context-keeps-the-resolved-account ()
  "Keep the backend account resolved before asynchronous extraction."
  (let ((account "epoch")
        asked)
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
              ((symbol-function 'agent-account-current) (lambda (_) account))
              ((symbol-function 'agent-project-read)
               (lambda (selected _text _prompt _callback &optional _suggestion)
                 (setq asked selected))))
      (agent--act-on-context
       (lambda (callback)
         (setq account "personal")
         (funcall callback '(:text "hello" :payload "url")))
       nil))
    (should (equal asked "epoch"))))

(ert-deftest agent-test-prefix-argument-targets-a-running-session ()
  "Send to a chosen running session instead of starting one."
  (with-temp-buffer
    (let ((sent nil)
          (target (current-buffer)))
      (cl-letf (((symbol-function 'agent--read-session-buffer) (lambda () target))
                ((symbol-function 'agent--resolve-backend)
                 (lambda () (error "Resolved a backend")))
                ((symbol-function 'agent--start-session-in)
                 (lambda (&rest _) (error "Started a session")))
                ((symbol-function 'agent-send-string)
                 (lambda (string buffer) (setq sent (cons string buffer))))
                ((symbol-function 'display-buffer) #'ignore))
        (agent--act-on-context
         (agent-test--context-extractor '(:text "hello" :payload "url"))
         t))
      (should (equal sent (cons "url" target))))))

(ert-deftest agent-test-before-delivery-functions-can-refuse ()
  "Ask the before-delivery hook before a thing is sent to a running session.
Each function gets the context and the session buffer, in the buffer the
command was invoked from.  When one returns nil nothing is sent, the
delivery hook and the after thunk do not run, and the command ends with
a `user-error'.  The hook is not run for a session started for the
thing."
  (with-temp-buffer
    (let* ((origin (current-buffer))
           (target (generate-new-buffer " *agent-test-target*"))
           (context (list :text "t" :payload "do it" :submit t
                          :after (lambda () (error "Ran the after thunk"))))
           (allow nil)
           asked sent delivered)
      (unwind-protect
          (cl-letf (((symbol-function 'agent--read-session-buffer)
                     (lambda () target))
                    ((symbol-function 'agent-submit)
                     (lambda (string _buffer) (push string sent)))
                    ((symbol-function 'agent--start-session-in)
                     (lambda (&rest _) target))
                    ((symbol-function 'agent--resolve-backend) (lambda () 'test))
                    ((symbol-function 'display-buffer) #'ignore))
            (let ((agent-recorded-session-functions nil)
                  (agent-before-delivery-functions
                   (list (lambda (&rest arguments)
                           (push (cons (current-buffer) arguments) asked)
                           allow)))
                  (agent-delivery-functions
                   (list (lambda (&rest _) (setq delivered t)))))
              (should-error (agent--act-on-context
                             (agent-test--context-extractor context) t)
                            :type 'user-error)
              (should (equal asked (list (list origin context target))))
              (should-not sent)
              (should-not delivered)
              (setq allow t
                    context (list :text "t" :payload "do it" :submit t))
              (agent--act-on-context (agent-test--context-extractor context) t)
              (should (equal sent '("do it")))
              (should delivered)
              (setq asked nil allow nil)
              (agent--act-on-context
               (agent-test--context-extractor
                (list :directory "/tmp/anchored/" :payload "do it" :submit t))
               nil)
              (should-not asked)))
        (kill-buffer target)))))

(ert-deftest agent-test-context-submits-when-it-asks ()
  "Submit the payload when the context says so, and run its after thunk."
  (with-temp-buffer
    (let ((submitted nil)
          (after nil)
          (target (current-buffer)))
      (cl-letf (((symbol-function 'agent--read-session-buffer) (lambda () target))
                ((symbol-function 'agent-submit)
                 (lambda (string _buffer) (setq submitted string)))
                ((symbol-function 'agent-send-string)
                 (lambda (&rest _) (error "Sent without submitting")))
                ((symbol-function 'display-buffer) #'ignore))
        (agent--act-on-context
         (agent-test--context-extractor
          (list :text "t" :payload "do it" :submit t
                :after (lambda () (setq after t))))
         t))
      (should (equal submitted "do it"))
      (should after))))

(ert-deftest agent-test-submitted-payload-starts-the-new-session ()
  "Give a new session the submitted payload as its initial prompt.
Nothing sequences typed input against a session whose CLI has only just
been spawned, and the directory may be one the CLI opens with a trust
prompt, which the typed text would answer instead of the model."
  (let ((prompt 'unset))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
              ((symbol-function 'agent-start-session)
               (lambda (_session &rest options)
                 (setq prompt (plist-get options :initial-prompt))
                 (current-buffer)))
              ((symbol-function 'agent-submit)
               (lambda (&rest _) (error "Typed into a new session")))
              ((symbol-function 'agent-send-string)
               (lambda (&rest _) (error "Typed into a new session")))
              ((symbol-function 'display-buffer) #'ignore))
      (agent--act-on-context
       (agent-test--context-extractor
        '(:directory "/tmp/anchored/" :payload "do it" :submit t))
       nil))
    (should (equal prompt "do it"))))

(ert-deftest agent-test-unsubmitted-payload-is-typed-in ()
  "Type an unsubmitted payload in, leaving the new session's prompt empty.
It is meant to sit in the prompt for the user to edit, so it must not go
to the model as an initial prompt."
  (let ((prompt 'unset)
        (sent nil))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
              ((symbol-function 'agent-start-session)
               (lambda (_session &rest options)
                 (setq prompt (plist-get options :initial-prompt))
                 (current-buffer)))
              ((symbol-function 'agent-submit)
               (lambda (&rest _) (error "Submitted an unsubmitted payload")))
              ((symbol-function 'agent-send-string)
               (lambda (string _buffer) (setq sent string)))
              ((symbol-function 'display-buffer) #'ignore))
      (agent--act-on-context
       (agent-test--context-extractor
        '(:directory "/tmp/anchored/" :payload "url"))
       nil))
    (should-not prompt)
    (should (equal sent "url"))))

(ert-deftest agent-test-read-session-buffer-without-sessions-signals ()
  "Signal a user error when no session is running."
  (cl-letf (((symbol-function 'agent--find-all-buffers) (lambda () nil)))
    (should-error (agent--read-session-buffer) :type 'user-error)))

(ert-deftest agent-test-after-thunk-runs-in-the-origin-buffer ()
  "Run the after thunk where the command was invoked, not in the session.
Starting a session pops to its buffer and makes it current, so a thunk
that acts on the thing at point would otherwise act on the terminal."
  (let ((session (generate-new-buffer " *agent-test-session*"))
        (ran nil))
    (unwind-protect
        (with-temp-buffer
          (rename-buffer " *agent-test-origin*" t)
          (let ((origin (buffer-name)))
            (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'test))
                      ((symbol-function 'agent--start-session-in)
                       (lambda (&rest _) (set-buffer session) session))
                      ((symbol-function 'agent-send-string) #'ignore)
                      ((symbol-function 'display-buffer) #'ignore))
              (agent--act-on-context
               (agent-test--context-extractor
                (list :directory "/tmp/anchored/" :payload "url"
                      :after (lambda () (setq ran (buffer-name)))))
               nil))
            (should (equal ran origin))))
      (kill-buffer session))))

(ert-deftest agent-test-backend-is-resolved-before-extraction ()
  "Resolve the backend where the command was invoked.
An asynchronous extractor calls back after the user may have moved to
another buffer, whose backend the new session must not adopt."
  (let ((elsewhere (generate-new-buffer " *agent-test-elsewhere*"))
        (started nil))
    (unwind-protect
        (with-temp-buffer
          (let ((origin (current-buffer)))
            (cl-letf (((symbol-function 'agent--resolve-backend)
                       (lambda () (if (eq (current-buffer) origin) 'origin 'elsewhere)))
                      ((symbol-function 'agent--start-session-in)
                       (lambda (backend _dir &optional _prompt _name)
                         (setq started backend)
                         (current-buffer)))
                      ((symbol-function 'agent-send-string) #'ignore)
                      ((symbol-function 'display-buffer) #'ignore))
              (agent--act-on-context
               (lambda (callback)
                 (set-buffer elsewhere)
                 (funcall callback '(:directory "/tmp/anchored/" :payload "url")))
               nil))
            (should (eq started 'origin))))
      (kill-buffer elsewhere))))

(ert-deftest agent-test-backtrace-context-carries-the-file-and-submits ()
  "Describe a backtrace as an anchored, submitted context.
Saving the backtrace unwinds the calling frame, so the context is
produced by a scheduled function rather than by the extractor itself."
  (let ((agent-backtrace-file "/tmp/bt.txt")
        (saved nil)
        (scheduled nil)
        (context nil))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_secs _repeat function &rest args)
                 (setq scheduled (cons function args))))
              ((symbol-function 'agent-save-backtrace)
               (lambda () (setq saved t) "/tmp/ignored.txt"))
              ((symbol-function 'agent--debug-read-package-directory)
               (lambda (_file callback) (funcall callback "/tmp/pkg/"))))
      (agent--backtrace-context (lambda (c) (setq context c)))
      (should saved)
      (should-not context)
      (apply (car scheduled) (cdr scheduled)))
    (should (equal (plist-get context :directory) "/tmp/pkg/"))
    (should (plist-get context :submit))
    (should (string-match-p "/tmp/bt.txt" (plist-get context :payload)))))

(ert-deftest agent-test-backtrace-for-a-running-session-identifies-nothing ()
  "Skip package identification when the instructions go to a running session.
Identifying the package costs a model request and a package prompt, and
the directory both pay for is never read: the session the instructions
reach is already somewhere."
  (with-temp-buffer
    (let ((agent-backtrace-file "/tmp/bt.txt")
          (target (current-buffer))
          (scheduled nil)
          (submitted nil))
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (_secs _repeat function &rest args)
                   (setq scheduled (cons function args))))
                ((symbol-function 'agent-save-backtrace)
                 (lambda () "/tmp/bt.txt"))
                ((symbol-function 'agent--debug-read-package-directory)
                 (lambda (&rest _)
                   (error "Asked a model to identify a package")))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) (error "Prompted for a package")))
                ((symbol-function 'agent--read-session-buffer)
                 (lambda () target))
                ((symbol-function 'agent-submit)
                 (lambda (string _buffer) (setq submitted string)))
                ((symbol-function 'display-buffer) #'ignore))
        (agent--act-on-context #'agent--backtrace-context t)
        (apply (car scheduled) (cdr scheduled)))
      (should (string-match-p "/tmp/bt.txt" submitted)))))

(ert-deftest agent-test-menu-slack-command-is-autoloaded ()
  "Source-loaded core menu references an available Slack command."
  (should (fboundp 'agent-act-on-slack-message)))

(ert-deftest agent-test-main-file-declares-backend-dependencies ()
  "Package metadata declares the backends the split modules hard-require.
Elpaca byte-compiles the package with only the main file's declared
dependencies on the load path, so an undeclared backend silently fails
byte-compilation of the module that requires it."
  (let ((requires (with-temp-buffer
                    (insert-file-contents (locate-library "agent.el" t))
                    (require 'lisp-mnt)
                    (lm-header "package-requires"))))
    (should requires)
    (dolist (backend '(claude-code codex))
      (should (assq backend (car (read-from-string requires)))))))

;;;; Branch navigation

(defun agent-test--branch-sessions (specs)
  "Return a session hash table from SPECS, a list of (ID PARENT TIMESTAMP)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (spec specs table)
      (puthash (nth 0 spec)
               (list :session-id (nth 0 spec)
                     :forked-from (nth 1 spec)
                     :timestamp (nth 2 spec))
               table))))

(ert-deftest agent-test-branch-root-follows-the-fork-chain ()
  "Walk up the fork chain to the session that has no recorded parent."
  (let ((sessions (agent-test--branch-sessions
                   '(("a" nil "2026-08-01T10:00:00Z")
                     ("b" "a" "2026-08-01T11:00:00Z")
                     ("c" "b" "2026-08-01T12:00:00Z")))))
    (should (equal (agent--branch-root "c" sessions) "a"))
    (should (equal (agent--branch-root "a" sessions) "a"))))

(ert-deftest agent-test-branch-root-stops-on-an-unknown-parent ()
  "Treat a parent outside the scanned set as the top of the chain."
  (let ((sessions (agent-test--branch-sessions '(("b" "missing" nil)))))
    (should (equal (agent--branch-root "b" sessions) "b"))))

(ert-deftest agent-test-branch-children-are-sorted-by-timestamp ()
  "Order each parent's children oldest first."
  (let* ((sessions (agent-test--branch-sessions
                    '(("a" nil "2026-08-01T10:00:00Z")
                      ("c" "a" "2026-08-01T12:00:00Z")
                      ("b" "a" "2026-08-01T11:00:00Z"))))
         (map (agent--branch-children-map sessions)))
    (should (equal (gethash "a" map) '("b" "c")))))

(ert-deftest agent-test-branch-tree-members-collect-every-descendant ()
  "Collect the root and everything reachable from it."
  (let* ((sessions (agent-test--branch-sessions
                    '(("a" nil nil) ("b" "a" nil) ("c" "b" nil))))
         (members (agent--branch-tree-members
                   "a" (agent--branch-children-map sessions))))
    (should (= (hash-table-count members) 3))
    (should (gethash "c" members))))

(ert-deftest agent-test-branch-format-tree-marks-the-current-session ()
  "Draw the tree with connectors and a marker on the current session."
  (let* ((sessions (make-hash-table :test #'equal)))
    (puthash "a" '(:session-id "a" :forked-from nil :first-prompt "root"
                   :timestamp nil)
             sessions)
    (puthash "b" '(:session-id "b" :forked-from "a" :first-prompt "child"
                   :timestamp nil)
             sessions)
    (let* ((tree (agent--branch-format-tree
                  "a" sessions (agent--branch-children-map sessions) "b")))
      (should (equal (mapcar #'cdr tree) '("a" "b")))
      (should (string-match-p "\\`root" (car (nth 0 tree))))
      (should (string-match-p "└─ child" (car (nth 1 tree))))
      (should (string-suffix-p " *" (car (nth 1 tree)))))))

(ert-deftest agent-test-branch-enrich-sessions-uses-the-backend-slot ()
  "Enrich only the tree members, through the backend's session-prompt slot."
  (let ((agent-backends nil)
        (headers (agent-test--branch-sessions '(("a" nil nil) ("b" "a" nil))))
        (members (make-hash-table :test #'equal)))
    (puthash "a" t members)
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore
     :session-prompt (lambda (header)
                       (append (list :first-prompt "enriched") header)))
    (let ((enriched (agent--branch-enrich-sessions 'stub headers members)))
      (should (= (hash-table-count enriched) 1))
      (should (equal (plist-get (gethash "a" enriched) :first-prompt)
                     "enriched"))
      (should (equal (plist-get (gethash "a" enriched) :session-id) "a")))))

(ert-deftest agent-test-branch-enrich-sessions-falls-back-to-identity ()
  "Leave headers unchanged for a backend with no session-prompt slot.
A future backend may track lineage without supplying prompt text; the
enriched headers must still carry `:session-id' and `:forked-from' so
the branch tree can be built from them."
  (let* ((agent-backends nil)
         (headers (agent-test--branch-sessions '(("a" nil nil) ("b" "a" nil))))
         (members (make-hash-table :test #'equal)))
    (puthash "a" t members)
    (puthash "b" t members)
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore)
    (let ((enriched (agent--branch-enrich-sessions 'stub headers members)))
      (should (= (hash-table-count enriched) 2))
      (should (equal (gethash "a" enriched) (gethash "a" headers)))
      (should (equal (gethash "b" enriched) (gethash "b" headers)))
      (should (equal (plist-get (gethash "b" enriched) :session-id) "b"))
      (should (equal (plist-get (gethash "b" enriched) :forked-from) "a")))))

(ert-deftest agent-test-confirm-kill-branches-honors-the-option ()
  "Ask nothing when `agent-warn-kill-with-branches' is nil.
The Claude-era option was defined and toggled but never read, so this
is the behavior the toggle always claimed to have."
  (let ((agent-backends nil)
        (agent-warn-kill-with-branches nil)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity (lambda (_buf) "a")
           :session-headers
           (lambda (&rest _) (error "must not scan when the option is off")))
          (should (agent--confirm-kill-branches buffer 'stub)))
      (kill-buffer buffer))))

(ert-deftest agent-test-confirm-kill-branches-allows-a-lone-session ()
  "Allow the kill without prompting when the session has no branches."
  (let ((agent-backends nil)
        (agent-warn-kill-with-branches t)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity (lambda (_buf) "a")
           :session-headers
           (lambda (_buf &optional _d)
             (let ((table (make-hash-table :test #'equal)))
               (puthash "a" '(:session-id "a" :forked-from nil) table)
               table)))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (&rest _) (error "must not prompt"))))
            (should (agent--confirm-kill-branches buffer 'stub))))
      (kill-buffer buffer))))

(ert-deftest agent-test-confirm-kill-branches-prompts-with-a-count ()
  "Prompt, naming how many branches the session has, and obey the answer."
  (let ((agent-backends nil)
        (agent-warn-kill-with-branches t)
        (asked nil)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity (lambda (_buf) "a")
           :session-headers
           (lambda (_buf &optional _d)
             (let ((table (make-hash-table :test #'equal)))
               (puthash "a" '(:session-id "a" :forked-from nil) table)
               (puthash "b" '(:session-id "b" :forked-from "a") table)
               table)))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (prompt) (setq asked prompt) nil)))
            (should-not (agent--confirm-kill-branches buffer 'stub))
            (should (string-match-p "1 branch" asked))))
      (kill-buffer buffer))))

(ert-deftest agent-test-confirm-kill-branches-counts-a-descendants-only-scan ()
  "Count correctly when the scan omits the anchor's own header.
A real bounded scan is free to return only the descendants of the id
it was given; `agent--branch-tree-members' seeds itself with that id
regardless, so the count must come out the same as when the anchor's
own header is included."
  (let ((agent-backends nil)
        (agent-warn-kill-with-branches t)
        (asked nil)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity (lambda (_buf) "a")
           :session-headers
           (lambda (_buf &optional _d)
             (let ((table (make-hash-table :test #'equal)))
               (puthash "b" '(:session-id "b" :forked-from "a") table)
               table)))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (prompt) (setq asked prompt) nil)))
            (should-not (agent--confirm-kill-branches buffer 'stub))
            (should (string-match-p "1 branch" asked))))
      (kill-buffer buffer))))

(ert-deftest agent-test-confirm-kill-branches-survives-a-broken-scan ()
  "Allow the kill when the scan signals, rather than trapping the buffer."
  (let ((agent-backends nil)
        (agent-warn-kill-with-branches t)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity (lambda (_buf) "a")
           :session-headers (lambda (&rest _) (error "boom")))
          (should (agent--confirm-kill-branches buffer 'stub)))
      (kill-buffer buffer))))

(ert-deftest agent-test-buffer-for-session-id-matches-the-session-struct ()
  "Find the live buffer whose session struct carries the given id."
  (let ((buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setq-local agent--session
                        (agent-session-create :backend 'stub :id "abc")))
          (cl-letf (((symbol-function 'agent-session-buffers)
                     (lambda () (list buffer))))
            (should (eq (agent--buffer-for-session-id "abc") buffer))
            (should-not (agent--buffer-for-session-id "zzz"))))
      (kill-buffer buffer))))

(ert-deftest agent-test-buffer-for-session-id-falls-back-to-backend-identity ()
  "Find a freshly forked buffer whose struct id has not been noted yet.
A forked session has not submitted anything, so `agent--note-session-id'
has never run and the struct's id slot is still nil, even though the
backend can report the real id directly."
  (let ((agent-backends nil)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity (lambda (_buf) "fork-id"))
          (with-current-buffer buffer
            (setq-local agent--backend 'stub)
            (setq-local agent--session (agent-session-create :backend 'stub)))
          (cl-letf (((symbol-function 'agent-session-buffers)
                     (lambda () (list buffer))))
            (should (eq (agent--buffer-for-session-id "fork-id") buffer))
            (should (equal (agent-session-id (agent-session buffer))
                            "fork-id"))))
      (kill-buffer buffer))))

(ert-deftest agent-test-buffer-for-session-id-survives-a-broken-identity-lookup ()
  "Keep searching past a buffer whose backend identity lookup signals.
Claude's `session-identity' raises a `user-error' when the status file
is missing or names no session id, deliberately, so the fallback must
not let that abort the search for other buffers."
  (let ((agent-backends nil)
        (broken (generate-new-buffer " *agent-test-session-broken*"))
        (found (generate-new-buffer " *agent-test-session-found*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers #'ignore
           :start-session #'ignore
           :session-identity
           (lambda (buf)
             (if (eq buf broken)
                 (user-error "No session id")
               "fork-id")))
          (dolist (buf (list broken found))
            (with-current-buffer buf
              (setq-local agent--backend 'stub)
              (setq-local agent--session (agent-session-create :backend 'stub))))
          (cl-letf (((symbol-function 'agent-session-buffers)
                     (lambda () (list broken found))))
            (should (eq (agent--buffer-for-session-id "fork-id") found))))
      (kill-buffer broken)
      (kill-buffer found))))

(ert-deftest agent-test-switch-branch-refuses-a-lone-session ()
  "Say so rather than opening a one-entry picker."
  (let ((agent-backends nil)
        (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p (lambda (buf) (eq buf buffer))
           :find-all-buffers (lambda () (list buffer))
           :start-session #'ignore
           :session-identity (lambda (_buf) "abc")
           :session-headers
           (lambda (_buf &optional _d)
             (let ((table (make-hash-table :test #'equal)))
               (puthash "abc" '(:session-id "abc" :forked-from nil) table)
               table)))
          (with-current-buffer buffer
            (setq-local agent--backend 'stub)
            (should-error (agent-switch-branch) :type 'user-error)))
      (kill-buffer buffer))))

(ert-deftest agent-test-switch-branch-switches-to-a-live-branch ()
  "Switch to the selected branch's existing buffer instead of resuming it."
  (let ((agent-backends nil)
        (parent (generate-new-buffer " *agent-test-parent*"))
        (child (generate-new-buffer " *agent-test-child*"))
        (switched nil))
    (unwind-protect
        (progn
          (with-current-buffer child
            (setq-local agent--session
                        (agent-session-create :backend 'stub :id "b")))
          (agent-register-backend
           'stub :buffer-p #'ignore
           :find-all-buffers (lambda () (list parent child))
           :start-session #'ignore
           :session-identity (lambda (_buf) "a")
           :session-prompt (lambda (header)
                             (append (list :first-prompt "p") header))
           :session-headers
           (lambda (_buf &optional _d)
             (let ((table (make-hash-table :test #'equal)))
               (puthash "a" '(:session-id "a" :forked-from nil) table)
               (puthash "b" '(:session-id "b" :forked-from "a") table)
               table)))
          (cl-letf (((symbol-function 'consult--read)
                     (lambda (candidates &rest _)
                       (cl-find-if (lambda (c) (string-match-p "└─" c))
                                   candidates)))
                    ((symbol-function 'switch-to-buffer)
                     (lambda (buf &rest _) (setq switched buf))))
            (with-current-buffer parent
              (setq-local agent--backend 'stub)
              (agent-switch-branch))
            (should (eq switched child))))
      (kill-buffer parent)
      (kill-buffer child))))

(ert-deftest agent-test-create-branch-forks-the-current-session ()
  "Fork the current session id through the backend's start-session slot."
  (let ((agent-backends nil)
        (buffer (generate-new-buffer " *agent-test-session*"))
        (started nil))
    (unwind-protect
        (progn
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers (lambda () (list buffer))
           :start-session (lambda (session &rest options)
                            (setq started (cons session options))
                            buffer)
           :session-identity (lambda (_buf) "abc-123"))
          (with-current-buffer buffer
            (setq-local agent--backend 'stub)
            (agent-create-branch))
          (should (equal (plist-get (cdr started) :resume-id) "abc-123"))
          (should (plist-get (cdr started) :fork))
          (should (string-prefix-p "branch-"
                                   (agent-session-instance (car started)))))
      (kill-buffer buffer))))

(ert-deftest agent-test-create-branch-outside-a-session-errors ()
  "Refuse to branch from a buffer that is not a session."
  (with-temp-buffer
    (should-error (agent-create-branch) :type 'user-error)))

(defun agent-test--init-git-repo (dir)
  "Initialize a git repository at DIR with one commit."
  (let ((default-directory dir))
    (call-process "git" nil nil nil "init" "-q")
    (call-process "git" nil nil nil "config" "user.email" "test@example.com")
    (call-process "git" nil nil nil "config" "user.name" "Test")
    (write-region "x" nil (expand-file-name "README" dir))
    (call-process "git" nil nil nil "add" "README")
    (call-process "git" nil nil nil "commit" "-q" "-m" "init")))

(ert-deftest agent-test-create-branch-removes-worktree-on-start-failure ()
  "Remove the worktree and its branch when the fork fails to start.
The worktree must not outlive a session that never started, and the
original start-session error must still reach the caller rather than
being masked by a cleanup error."
  (let* ((agent-backends nil)
         (repo (file-name-as-directory (make-temp-file "agent-branch-repo" t)))
         (agent-branch-worktree-directory
          (file-name-as-directory (make-temp-file "agent-branch-worktrees" t)))
         (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-test--init-git-repo repo)
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers (lambda () (list buffer))
           :start-session (lambda (&rest _) (error "boom"))
           :session-identity (lambda (_buf) "abc-123"))
          (with-current-buffer buffer
            (setq default-directory repo)
            (setq-local agent--backend 'stub)
            (let ((err (should-error (agent-create-branch t) :type 'error)))
              (should (equal (cadr err) "boom"))))
          (should-not (directory-files-recursively
                       agent-branch-worktree-directory ""))
          (let ((branches
                 (let ((default-directory repo))
                   (with-temp-buffer
                     (call-process "git" nil t nil "branch" "--list"
                                   "agent-branch-*")
                     (string-trim (buffer-string))))))
            (should (string-empty-p branches))))
      (kill-buffer buffer)
      (delete-directory repo t)
      (delete-directory agent-branch-worktree-directory t))))

(ert-deftest agent-test-create-branch-removes-worktree-on-user-error ()
  "Remove the worktree when the fork refuses to start with a `user-error'.
A backend that rejects an unforkable session signals `user-error'
rather than a plain `error' -- the cleanup and error propagation in
`agent-create-branch' must treat it the same way, since `user-error'
is itself a kind of `error' and nothing here should special-case it."
  (let* ((agent-backends nil)
         (repo (file-name-as-directory (make-temp-file "agent-branch-repo" t)))
         (agent-branch-worktree-directory
          (file-name-as-directory (make-temp-file "agent-branch-worktrees" t)))
         (buffer (generate-new-buffer " *agent-test-session*")))
    (unwind-protect
        (progn
          (agent-test--init-git-repo repo)
          (agent-register-backend
           'stub :buffer-p #'ignore :find-all-buffers (lambda () (list buffer))
           :start-session (lambda (&rest _) (user-error "not forkable yet"))
           :session-identity (lambda (_buf) "abc-123"))
          (with-current-buffer buffer
            (setq default-directory repo)
            (setq-local agent--backend 'stub)
            (let ((err (should-error (agent-create-branch t)
                                     :type 'user-error)))
              (should (equal (cadr err) "not forkable yet"))))
          (should-not (directory-files-recursively
                       agent-branch-worktree-directory ""))
          (let ((branches
                 (let ((default-directory repo))
                   (with-temp-buffer
                     (call-process "git" nil t nil "branch" "--list"
                                   "agent-branch-*")
                     (string-trim (buffer-string))))))
            (should (string-empty-p branches))))
      (kill-buffer buffer)
      (delete-directory repo t)
      (delete-directory agent-branch-worktree-directory t))))

(ert-deftest agent-test-branch-worktree-directory-default ()
  "Branch worktrees go under ~/repos/.worktrees/ unless configured otherwise."
  (should (equal (eval (car (get 'agent-branch-worktree-directory
                                 'standard-value))
                       t)
                 "~/repos/.worktrees/")))

(ert-deftest agent-test-branch-worktree-goes-under-the-repository-name ()
  "A branch worktree lives at BASE/REPO/BRANCH, also when made from a worktree.
REPO is the repository's name, not that of the worktree it was made from."
  (let* ((root (file-name-as-directory (make-temp-file "agent-branch-test" t)))
         (repo (file-name-as-directory (expand-file-name "myrepo" root)))
         (agent-branch-worktree-directory
          (file-name-as-directory (expand-file-name "worktrees" root))))
    (unwind-protect
        (progn
          (make-directory repo)
          (agent-test--init-git-repo repo)
          (let* ((first (agent--make-branch-worktree repo "101010"))
                 (second (agent--make-branch-worktree (car first) "202020")))
            (should (equal first
                           (cons (expand-file-name
                                  "myrepo/agent-branch-101010/"
                                  agent-branch-worktree-directory)
                                 "agent-branch-101010")))
            (should (file-exists-p (expand-file-name "README" (car first))))
            (should (equal (agent--git-repository-name (car first)) "myrepo"))
            (should (equal (car second)
                           (expand-file-name "myrepo/agent-branch-202020/"
                                             agent-branch-worktree-directory)))))
      (delete-directory root t))))

(ert-deftest agent-test-repository-name-of-a-separate-git-directory ()
  "A git directory kept apart from its work tree names the repository."
  (let* ((root (file-name-as-directory (make-temp-file "agent-branch-test" t)))
         (work (expand-file-name "work" root)))
    (unwind-protect
        (progn
          (call-process "git" nil nil nil "init" "-q"
                        (concat "--separate-git-dir="
                                (expand-file-name "store.git" root))
                        work)
          (should (equal (agent--git-repository-name work) "store")))
      (delete-directory root t))))

(ert-deftest agent-test-prepare-fork-is-skipped-without-a-slot ()
  "Do nothing when the backend registers no fork preparation."
  (let ((agent-backends nil))
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore)
    (should-not (agent--prepare-fork 'stub "abc" "/a/" "/b/"))))

(ert-deftest agent-test-prepare-fork-calls-the-registered-slot ()
  "Call a registered prepare-fork slot with id, source dir, target dir."
  (let ((agent-backends nil)
        (received nil))
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore
     :prepare-fork (lambda (session-id from-dir to-dir)
                     (setq received (list session-id from-dir to-dir))))
    (agent--prepare-fork 'stub "abc" "/a/" "/b/")
    (should (equal received '("abc" "/a/" "/b/")))))

(ert-deftest agent-test-resume-calls-the-backend-slot-with-the-prefix ()
  "Hand the raw prefix argument to the backend's resume command."
  (let ((agent-backends nil)
        (received 'unset))
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore
     :resume (lambda (arg) (setq received arg)))
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'stub)))
      (agent-resume '(4))
      (should (equal received '(4))))))

(ert-deftest agent-test-resume-without-a-slot-errors ()
  "Say which backend cannot resume rather than failing obscurely."
  (let ((agent-backends nil))
    (agent-register-backend
     'stub :buffer-p #'ignore :find-all-buffers #'ignore
     :start-session #'ignore)
    (cl-letf (((symbol-function 'agent--resolve-backend) (lambda () 'stub)))
      (should-error (agent-resume nil) :type 'user-error))))

;;;; Account infix

(ert-deftest agent-test-account-summary-lists-every-backend ()
  "Show one backend per entry, sorted, with its current account."
  (let ((agent-backends nil))
    (agent-register-backend
     'zeta :buffer-p #'ignore :find-all-buffers #'ignore :start-session #'ignore)
    (agent-register-backend
     'alpha :buffer-p #'ignore :find-all-buffers #'ignore :start-session #'ignore)
    (cl-letf (((symbol-function 'agent-account-current)
               (lambda (backend) (when (eq backend 'alpha) "work"))))
      (should (equal (agent--account-summary) "alpha: work  zeta: default")))))

(ert-deftest agent-test-account-infix-renders-summary-unquoted ()
  "Render the account summary as plain text, not as a printed Lisp string."
  (let ((obj (agent--account-variable)))
    (oset obj value "alpha: work  zeta: default")
    (let ((rendered (transient-format-value obj)))
      (should (equal (substring-no-properties rendered)
                     "alpha: work  zeta: default"))
      (should-not (string-match-p "\"" rendered))
      (should (eq (get-text-property 0 'face rendered) 'transient-value)))))

(ert-deftest agent-test-account-infix-reads-the-backend-explicitly ()
  "Prompt for the backend instead of inferring it from the current buffer."
  (let ((obj (agent--account-variable))
        selected)
    (cl-letf (((symbol-function 'agent--resolve-backend)
               (lambda () (error "Inferred a backend from the buffer")))
              ((symbol-function 'agent-account--read-backend)
               (lambda (&optional _) 'claude-code))
              ((symbol-function 'agent-account--prompt) (lambda (_) "epoch"))
              ((symbol-function 'agent-account-set)
               (lambda (backend account)
                 (setq selected (cons backend account))))
              ((symbol-function 'agent-account-sync) #'ignore)
              ((symbol-function 'agent--account-summary) (lambda () "summary"))
              ((symbol-function 'transient--show) #'ignore))
      (transient-infix-set obj (transient-infix-read obj)))
    (should (equal selected '(claude-code . "epoch")))))

;;;; Session registry

(ert-deftest agent-test-session-registry-promotes-dead-instances ()
  "Sessions of dead Emacs instances become the previous sessions."
  (let* ((self '(:pid 1 :start (0 1)))
         (live '(:pid 2 :start (0 2) :saved 5.0 :sessions ((:id "live"))))
         (dead-a '(:pid 3 :start (0 3) :saved 7.0 :sessions ((:id "a"))))
         (dead-b '(:pid 4 :start (0 4) :saved 9.0 :sessions ((:id "b"))))
         (registry (list :previous '(:saved 1.0 :sessions ((:id "old")))
                         :instances (list '(:pid 1 :start (0 1) :saved 3.0
                                                 :sessions ((:id "stale")))
                                          live dead-a dead-b))))
    (cl-letf (((symbol-function 'agent--emacs-instance-live-p)
               (lambda (instance) (eq instance live))))
      (let ((updated (agent--session-registry-update
                      registry self '((:id "mine")) 10.0)))
        (should (equal (plist-get updated :previous)
                       '(:saved 9.0 :sessions ((:id "a") (:id "b")))))
        (should (equal (plist-get updated :instances)
                       (list '(:pid 1 :start (0 1) :saved 10.0
                                    :sessions ((:id "mine")))
                             live)))))))

(ert-deftest agent-test-session-registry-empty-dead-clears-previous ()
  "Only the Emacs that closed last is offered, even when it had no sessions."
  (let ((registry '(:previous (:saved 1.0 :sessions ((:id "old")))
                              :instances ((:pid 3 :start (0 3) :saved 7.0
                                                :sessions nil)))))
    (cl-letf (((symbol-function 'agent--emacs-instance-live-p) #'ignore))
      (should-not (plist-get (agent--session-registry-update
                              registry '(:pid 1 :start (0 1)) nil 10.0)
                             :previous)))))

(ert-deftest agent-test-session-registry-keeps-previous-within-one-emacs ()
  "Later saves of the same Emacs keep the previous sessions on offer."
  (let ((registry '(:previous (:saved 1.0 :sessions ((:id "old")))
                              :instances ((:pid 1 :start (0 1) :saved 7.0
                                                :sessions nil)))))
    (should (equal (plist-get (agent--session-registry-update
                               registry '(:pid 1 :start (0 1)) nil 10.0)
                              :previous)
                   '(:saved 1.0 :sessions ((:id "old")))))))

(ert-deftest agent-test-emacs-instance-live-p-checks-start-time ()
  "A reused pid with a different start time is not the recorded Emacs."
  (let ((self (agent--emacs-instance)))
    (should (agent--emacs-instance-live-p self))
    (should-not (agent--emacs-instance-live-p
                 (list :pid (emacs-pid) :start '(0 1))))))

(ert-deftest agent-test-session-registry-promotes-restarted-emacs ()
  "The sessions of an Emacs that `restart-emacs' replaced become previous.
The replaced Emacs leaves the same process behind, so only its start-up
time tells it from the Emacs that replaced it."
  (let* ((self (agent--emacs-instance))
         (replaced (append (list :pid (plist-get self :pid)
                                 :start (plist-get self :start)
                                 :init (1- (plist-get self :init)))
                           '(:saved 7.0 :sessions ((:id "before-restart")))))
         (updated (agent--session-registry-update
                   (list :instances (list replaced)) self nil 10.0)))
    (should (equal (plist-get updated :previous)
                   '(:saved 7.0 :sessions ((:id "before-restart")))))
    (should (equal (plist-get updated :instances)
                   (list (append self '(:saved 10.0 :sessions nil)))))))

(ert-deftest agent-test-emacs-instance-live-p-rejects-replaced-emacs ()
  "An earlier Emacs in this Emacs's process is not running."
  (let ((self (agent--emacs-instance)))
    (should-not (agent--emacs-instance-live-p
                 (plist-put (copy-sequence self) :init
                            (1- (plist-get self :init)))))))

(ert-deftest agent-test-same-emacs-instance-p-without-init ()
  "An instance recorded without a start-up time matches on its process."
  (let ((self (agent--emacs-instance)))
    (should (agent--same-emacs-instance-p
             (list :pid (plist-get self :pid) :start (plist-get self :start))
             self))))

(ert-deftest agent-test-session-registry-entry-records-resume-state ()
  "Entries carry the identity and restart options of live sessions only."
  (let ((agent-backends nil))
    (with-temp-buffer
      (rename-buffer "*one:~/repo/project/:default*" t)
      (let ((buf (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate buf))
                :restart-options (lambda (_buffer) '(:terminal-backend eat))))
        (agent--set-session buf (agent-session-create
                                 :backend 'one :account "acct"
                                 :directory "~/repo/project/"
                                 :instance "default"))
        (should-not (agent--session-registry-entry buf))
        (setf (agent-session-id (agent-session buf)) "sid-1")
        (should (equal (agent--session-registry-entry buf)
                       '(:backend one :account "acct"
                                  :directory "~/repo/project/"
                                  :instance "default" :id "sid-1"
                                  :options (:terminal-backend eat)
                                  :state (:snoozed nil :snooze-until nil
                                                   :wake-ups nil :key nil
                                                   :named nil))))
        (setq agent--teardown-done t)
        (should-not (agent--session-registry-entry buf))))))

(ert-deftest agent-test-restore-sessions-resumes-previous ()
  "Restore resumes previous sessions and keeps only the failures recorded."
  (let* ((agent-session-registry-file (make-temp-file "agent-sessions"))
         (ok '(:backend one :account "a" :directory "~/ok/" :instance nil
                        :id "sid-ok" :options (:x 1)))
         (bad '(:backend one :account "a" :directory "~/bad/" :instance nil
                         :id "sid-bad" :options nil))
         (live '(:backend one :account "a" :directory "~/live/" :instance nil
                          :id "sid-live" :options nil))
         started)
    (unwind-protect
        (progn
          (agent--write-session-registry
           (list :previous (list :saved 100.0 :sessions (list ok bad live))
                 :instances nil))
          (cl-letf (((symbol-function 'agent--session-registry-entries)
                     #'ignore)
                    ((symbol-function 'agent--buffer-for-session-id)
                     (lambda (id) (equal id "sid-live")))
                    ((symbol-function 'agent-start-session)
                     (lambda (session &rest options)
                       (when (equal (agent-session-directory session) "~/bad/")
                         (error "Boom"))
                       (push (cons (agent-session-account session) options)
                             started)
                       (current-buffer))))
            (with-temp-buffer
              (agent-restore-sessions 'previous)))
          (should (equal started '(("a" :resume-id "sid-ok" :x 1))))
          (should (equal (plist-get (agent--read-session-registry) :previous)
                         (list :saved 100.0 :sessions (list bad)))))
      (delete-file agent-session-registry-file))))

(ert-deftest agent-test-menu-snooze-label-follows-session ()
  "The `z' entry says what it will do to the session the menu came from."
  (agent-test--with-session-buffer "*one:~/repo/project/:default*"
    (let ((transient--original-buffer buf)
          (snoozed nil))
      (cl-letf (((symbol-function 'agent-session-snoozed-p)
                 (lambda (_) snoozed)))
        (should (equal (agent--snooze-description) "snooze"))
        (setq snoozed t)
        (should (equal (agent--snooze-description) "unsnooze"))))
    (let ((transient--original-buffer (get-buffer-create " *not a session*")))
      (should (equal (agent--snooze-description) "snooze")))))

;;;; Restore choices

(ert-deftest agent-test-restore-choice-offers-previous-and-groups ()
  "The prompt offers the previous Emacs's pending sessions and every group."
  (let* ((agent-session-registry-file (make-temp-file "agent-sessions"))
         (agent-session-groups-file (make-temp-file "agent-groups"))
         offered)
    (unwind-protect
        (cl-letf (((symbol-function 'agent--session-registry-entries) #'ignore)
                  ((symbol-function 'agent--buffer-for-session-id)
                   (lambda (id) (equal id "live")))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (setq offered (all-completions "" table))
                     (car offered))))
          (agent--write-session-groups
           '(("work" :saved 50.0 :sessions ((:id "w")))))
          (agent--write-session-registry
           '(:previous (:saved 100.0 :sessions ((:id "gone") (:id "live")))
                       :instances nil))
          (should (eq (agent--read-restore-choice) 'previous))
          (should (equal offered (list agent--previous-emacs-choice "work")))
          (agent--write-session-registry
           '(:previous (:saved 100.0 :sessions ((:id "live"))) :instances nil))
          (should (equal (agent--read-restore-choice) "work"))
          (should (equal offered '("work")))
          (agent--write-session-groups nil)
          (should-error (agent--read-restore-choice) :type 'user-error))
      (delete-file agent-session-registry-file)
      (delete-file agent-session-groups-file))))

;;;; Named session groups

(ert-deftest agent-test-save-session-group-records-live-sessions ()
  "Saving records the live sessions and replaces a same-named group."
  (let* ((agent-session-groups-file (make-temp-file "agent-groups"))
         (one '(:backend one :id "sid-1"))
         (two '(:backend one :id "sid-2"))
         (entries (list one)))
    (unwind-protect
        (progn
          (delete-file agent-session-groups-file)
          (cl-letf (((symbol-function 'agent--session-registry-entries)
                     (lambda () entries))
                    ((symbol-function 'y-or-n-p)
                     (lambda (prompt) (string-prefix-p "Replace" prompt))))
            (agent-save-session-group "work")
            (agent-save-session-group "other")
            (setq entries (list one two))
            (agent-save-session-group "work"))
          (let ((groups (agent--read-session-groups)))
            (should (equal (mapcar #'car groups) '("work" "other")))
            (should (equal (plist-get (cdr (assoc "work" groups)) :sessions)
                           (list one two)))))
      (when (file-exists-p agent-session-groups-file)
        (delete-file agent-session-groups-file)))))

(ert-deftest agent-test-save-session-group-closes-saved-on-request ()
  "Saving exits the saved sessions without skills when the user agrees."
  (let ((agent-session-groups-file (make-temp-file "agent-groups"))
        (buffer (generate-new-buffer " *agent-group-test*"))
        exited)
    (delete-file agent-session-groups-file)
    (unwind-protect
        (cl-letf (((symbol-function 'agent--session-registry-entries)
                   (lambda () '((:backend one :id "sid-1")
                                (:backend one :id "sid-gone"))))
                  ((symbol-function 'agent--buffer-for-session-id)
                   (lambda (id) (and (equal id "sid-1") buffer)))
                  ((symbol-function 'agent-exit-without-skills)
                   (lambda () (push (current-buffer) exited)))
                  ((symbol-function 'y-or-n-p) #'ignore))
          (agent-save-session-group "work")
          (should-not exited)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t)))
            (agent-save-session-group "work"))
          (should (equal exited (list buffer))))
      (kill-buffer buffer)
      (when (file-exists-p agent-session-groups-file)
        (delete-file agent-session-groups-file)))))

(ert-deftest agent-test-save-session-group-refuses-without-sessions ()
  "Saving with no resumable session signals instead of writing a group."
  (let ((agent-session-groups-file (make-temp-file "agent-groups")))
    (unwind-protect
        (progn
          (delete-file agent-session-groups-file)
          (cl-letf (((symbol-function 'agent--session-registry-entries)
                     #'ignore))
            (should-error (agent-save-session-group "work")
                          :type 'user-error))
          (should-not (file-exists-p agent-session-groups-file)))
      (when (file-exists-p agent-session-groups-file)
        (delete-file agent-session-groups-file)))))

(ert-deftest agent-test-restore-session-group-resumes-non-live ()
  "Restoring resumes the group's non-live sessions and keeps the group."
  (let* ((agent-session-groups-file (make-temp-file "agent-groups"))
         (ok '(:backend one :account "a" :directory "~/ok/" :instance nil
                        :id "sid-ok" :options (:x 1)))
         (live '(:backend one :account "a" :directory "~/live/" :instance nil
                          :id "sid-live" :options nil))
         (groups (list (cons "work" (list :saved 100.0
                                          :sessions (list ok live)))))
         started)
    (unwind-protect
        (progn
          (agent--write-session-groups groups)
          (cl-letf (((symbol-function 'agent--buffer-for-session-id)
                     (lambda (id) (equal id "sid-live")))
                    ((symbol-function 'agent-start-session)
                     (lambda (session &rest options)
                       (push (cons (agent-session-directory session) options)
                             started)
                       (current-buffer))))
            (with-temp-buffer
              (agent-restore-sessions "work"))
            (should-error (agent-restore-sessions "missing")
                          :type 'user-error))
          (should (equal started '(("~/ok/" :resume-id "sid-ok" :x 1))))
          (should (equal (agent--read-session-groups) groups)))
      (delete-file agent-session-groups-file))))

(ert-deftest agent-test-restore-session-group-renames-taken-instance ()
  "Restoring resumes under a free name when a live session took the instance."
  (let* ((agent-session-groups-file (make-temp-file "agent-groups"))
         (agent-backends nil)
         (entry '(:backend one :account "a" :directory "~/home/"
                           :instance nil :id "sid-old" :options nil))
         started)
    (with-temp-buffer
      (let ((holder (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate holder))
                :find-all-buffers (lambda () (list holder))))
        (agent--set-session holder (agent-session-create
                                    :backend 'one :directory "~/home/"
                                    :id "sid-new"))
        (unwind-protect
            (progn
              (agent--write-session-groups
               (list (cons "work" (list :saved 1.0 :sessions (list entry)))))
              (cl-letf (((symbol-function 'agent--buffer-for-session-id)
                         #'ignore)
                        ((symbol-function 'agent-start-session)
                         (lambda (session &rest options)
                           (push (cons (agent-session-instance session)
                                       options)
                                 started)
                           (current-buffer))))
                (with-temp-buffer
                  (agent-restore-sessions "work")))
              (should (equal started '(("default-1" :resume-id "sid-old")))))
          (delete-file agent-session-groups-file))))))

(ert-deftest agent-test-restore-session-group-restores-snooze ()
  "Restoring a group snoozes again the sessions that were snoozed when saved."
  (let ((agent-session-groups-file (make-temp-file "agent-groups"))
        (entry '(:backend one :account "a" :directory "~/ok/" :instance nil
                          :id "sid-ok" :options nil
                          :state (:snoozed t :snooze-until nil :wake-ups t))))
    (unwind-protect
        (with-temp-buffer
          (agent--write-session-groups
           (list (cons "work" (list :saved 1.0 :sessions (list entry)))))
          (let ((resumed (current-buffer)))
            (cl-letf (((symbol-function 'agent--buffer-for-session-id)
                       #'ignore)
                      ((symbol-function 'agent-start-session)
                       (lambda (_session &rest _options) resumed)))
              (agent-restore-sessions "work"))
            (should (agent-session-snoozed-p resumed))
            (should (agent-session-accepts-wake-ups-p resumed))))
      (delete-file agent-session-groups-file))))

(ert-deftest agent-test-start-session-refuses-taken-instance ()
  "Refuse to start under an instance a live session in the directory holds."
  (let ((agent-backends nil)
        started)
    (with-temp-buffer
      (let ((holder (current-buffer)))
        (apply #'agent-register-backend
               'one
               (agent-test--backend
                :buffer-p (lambda (candidate) (eq candidate holder))
                :find-all-buffers (lambda () (list holder))
                :start-session (lambda (session &rest _)
                                 (push (agent-session-instance session)
                                       started))))
        (agent--set-session holder (agent-session-create
                                    :backend 'one :directory "~/home/"
                                    :instance "aaa"))
        (cl-letf (((symbol-function 'agent-account-resolve) #'ignore))
          (should-error (agent-start-session
                         (agent-session-create
                          :backend 'one
                          :directory (expand-file-name "~/home/")
                          :instance "aaa")
                         :resume-id "sid")
                        :type 'user-error)
          (agent-start-session (agent-session-create
                                :backend 'one :directory "~/home/"
                                :instance "bbb")))
        (should (equal started '("bbb")))))))

(ert-deftest agent-test-delete-session-group-removes-only-named ()
  "Deleting removes the named group and keeps the others."
  (let ((agent-session-groups-file (make-temp-file "agent-groups")))
    (unwind-protect
        (progn
          (agent--write-session-groups
           (list (cons "work" (list :saved 1.0 :sessions nil))
                 (cons "other" (list :saved 2.0 :sessions nil))))
          (agent-delete-session-group "work")
          (should (equal (mapcar #'car (agent--read-session-groups))
                         '("other"))))
      (delete-file agent-session-groups-file))))

;;;; Session replies

(defun agent-test--history-entry-messages (entry)
  "Return the message a test transcript line ENTRY records."
  (list (list :role (plist-get entry :role)
              :text (plist-get entry :text)
              :time (plist-get entry :time))))

(defun agent-test--transcript-line (role text &optional time)
  "Return a test transcript line of ROLE saying TEXT at TIME."
  (concat (json-serialize (list :role role :text text :time (or time "t")))
          "\n"))

(defmacro agent-test--with-transcript-session (lines &rest body)
  "Run BODY with `buf' a session whose transcript holds LINES.
LINES is a list of strings evaluated once.  The session's backend reads
the transcript with `agent-util-jsonl-history'."
  (declare (indent 1) (debug t))
  `(let ((file (make-temp-file "agent-test-transcript" nil ".jsonl")))
     (unwind-protect
         (progn
           (with-temp-file file
             (apply #'insert ,lines))
           (agent-test--with-session-buffer "*one:~/repo/:default*"
             (setf (agent-backend-session-history (agent-backend 'one))
                   (lambda (_buffer bytes &optional before after)
                     (agent-util-jsonl-history
                      file bytes before after
                      #'agent-test--history-entry-messages)))
             ,@body))
       (delete-file file))))

(ert-deftest agent-test-reply-status-reads-each-status ()
  "Each of the four statuses is read with its detail."
  (dolist (case '(("Status: done" done "")
                  ("Status: done, pending verification: deploy at 18:00"
                   pending-verification "deploy at 18:00")
                  ("Status: waiting on you: approve the merge"
                   waiting "approve the merge")
                  ("Status: in progress: CI run next" in-progress "CI run next")))
    (let ((status (agent--reply-text-status
                   (concat "Done the work.\n\n" (car case)))))
      (should (equal status (list :status (nth 1 case)
                                  :detail (nth 2 case)
                                  :line (car case)))))))

(ert-deftest agent-test-reply-status-tolerates-markup ()
  "Emphasis, list marks, case and a final period do not hide the status."
  (dolist (line '("**Status: done**" "Status: **done**." "- status: Done"
                  "  Status: done.  "))
    (should (eq (plist-get (agent--reply-text-status line) :status) 'done)))
  (should (equal (plist-get (agent--reply-text-status
                             "**Status: waiting on you:** pick a name**")
                            :detail)
                 "pick a name")))

(ert-deftest agent-test-reply-status-last-status-line-wins ()
  "Only the last status line counts, wherever it sits."
  (let ((status (agent--reply-text-status
                 (concat "Status: done\nI was wrong.\n"
                         "Status: in progress: tests next\nTrailing note."))))
    (should (eq (plist-get status :status) 'in-progress))
    (should (equal (plist-get status :line) "Status: in progress: tests next"))))

(ert-deftest agent-test-reply-status-nil-without-a-status-line ()
  "A reply without a status line, or with an unknown status, reads nil."
  (should-not (agent--reply-text-status "All finished, nothing else."))
  (should-not (agent--reply-text-status "The Status: done line goes last."))
  (should-not (agent--reply-text-status "Status: blocked on CI"))
  (should-not (agent--reply-text-status "Status: donezo")))

(ert-deftest agent-test-session-last-reply-is-the-last-assistant-prose ()
  "The last reply skips later tool calls and prompts, and keeps its time."
  (agent-test--with-transcript-session
      (list (agent-test--transcript-line "user" "Do it" "t1")
            (agent-test--transcript-line "assistant" "Working on it." "t2")
            (agent-test--transcript-line "tool" "Bash" "t3")
            (agent-test--transcript-line "assistant" "Done.\n\nStatus: done" "t4")
            (agent-test--transcript-line "tool" "Read" "t5")
            (agent-test--transcript-line "user" "Thanks" "t6"))
    (should (equal (agent-session-last-reply buf)
                   (list :text "Done.\n\nStatus: done" :timestamp "t4")))
    (should (equal (agent-session-reply-status buf)
                   (list :status 'done :detail "" :line "Status: done")))))

(ert-deftest agent-test-session-last-reply-joins-one-entry ()
  "Text blocks of one transcript entry, sharing its time, form one reply."
  (agent-test--with-transcript-session
      (list (agent-test--transcript-line "assistant" "Earlier." "t1")
            (agent-test--transcript-line "assistant" "First part." "t2")
            (agent-test--transcript-line "assistant" "Status: done" "t2"))
    (should (equal (plist-get (agent-session-last-reply buf) :text)
                   "First part.\nStatus: done"))))

(ert-deftest agent-test-session-last-reply-reads-back-past-tool-output ()
  "A reply further back than one read is found by reading further back."
  (let ((agent--reply-chunk-bytes 200))
    (agent-test--with-transcript-session
        (cons (agent-test--transcript-line
               "assistant" "Status: waiting on you: say yes" "t1")
              (make-list 10 (agent-test--transcript-line
                             "tool" (make-string 120 ?x) "t2")))
      (should (eq (plist-get (agent-session-reply-status buf) :status)
                  'waiting)))))

(ert-deftest agent-test-session-last-reply-gives-up-at-the-limit ()
  "A reply further back than `agent--reply-max-bytes' is not looked for."
  (let ((agent--reply-chunk-bytes 200)
        (agent--reply-max-bytes 400))
    (agent-test--with-transcript-session
        (cons (agent-test--transcript-line "assistant" "Status: done" "t1")
              (make-list 10 (agent-test--transcript-line
                             "tool" (make-string 120 ?x) "t2")))
      (should-not (agent-session-last-reply buf)))))

(ert-deftest agent-test-session-last-reply-nil-without-a-reply ()
  "No transcript, a lost one, no reader or no assistant text reads nil."
  (agent-test--with-transcript-session
      (list (agent-test--transcript-line "user" "Hello" "t1"))
    (should-not (agent-session-last-reply buf))
    (should-not (agent-session-reply-status buf))
    (setf (agent-backend-session-history (agent-backend 'one))
          (lambda (&rest _) nil))
    (should-not (agent-session-last-reply buf))
    (setf (agent-backend-session-history (agent-backend 'one))
          (lambda (&rest _) (list :lost "gone")))
    (should-not (agent-session-reply-status buf))
    (setf (agent-backend-session-history (agent-backend 'one)) nil)
    (should-not (agent-session-last-reply buf)))
  (let ((dead (generate-new-buffer " *dead*" t)))
    (kill-buffer dead)
    (should-not (agent-session-last-reply dead))))

;;;; Guarded delivery

(defmacro agent-test--with-delivery-session (input-state &rest body)
  "Run BODY with `buf' a waiting session whose input box is INPUT-STATE.
INPUT-STATE is the plist its input-state function returns.  The session
changed state long ago and its transcript changed just now.  `sent'
collects the texts submitted to it."
  (declare (indent 1) (debug t))
  `(agent-test--with-session-buffer "*one:~/repo/:default*"
     (let* ((sent nil)
            (modified (float-time))
            (agent-session-input-state-functions
             (list (lambda (buffer) (and (eq buffer buf) ,input-state)))))
       (ignore modified)
       (setf (agent-backend-submit (agent-backend 'one))
             (lambda (text _buffer) (push text sent))
             (agent-backend-session-history (agent-backend 'one))
             (lambda (&rest _) (list :messages nil :modified modified)))
       (setq-local agent--session-state 'awaiting-input
                   agent--session-state-changed-at (- (float-time) 1000))
       ,@body)))

(ert-deftest agent-test-send-refusal-reads-the-input-box ()
  "A dialog, a missing box or unsent text stop a send; an empty box does not."
  (dolist (case '(((:box t) nil)
                  ((:box nil :dialog t) "a dialog is open")
                  ((:box t :dialog t) "a dialog is open")
                  ((:box nil) "the input box is not showing")
                  ((:box t :input "half a thought")
                   "input box holds unsent text")))
    (agent-test--with-delivery-session (car case)
      (should (equal (agent-send-refusal buf) (cadr case))))))

(ert-deftest agent-test-send-refusal-without-an-answer ()
  "A session no input-state function answers for, or none at all, is refused."
  (agent-test--with-delivery-session nil
    (should (equal (agent-send-refusal buf) "the input box cannot be read")))
  (with-temp-buffer
    (let ((agent-backends nil))
      (should (equal (agent-send-refusal (current-buffer)) "no live session"))))
  (let ((dead (generate-new-buffer " *dead*" t)))
    (kill-buffer dead)
    (should (equal (agent-send-refusal dead) "no live session"))))

(ert-deftest agent-test-send-refusal-ignores-a-busy-session ()
  "Only the input box decides a send; a busy session queues it."
  (agent-test--with-delivery-session (list :box t)
    (setq-local agent--session-state 'busy)
    (should-not (agent-send-refusal buf))
    (should (equal (agent-deliver-refusal buf) "session is busy"))))

(ert-deftest agent-test-deliver-submits-to-a-waiting-session ()
  "A waiting session with an empty box, quiet for a while, gets the text."
  (agent-test--with-delivery-session (list :box t)
    (should-not (agent-deliver buf "Please continue."))
    (should (equal sent '("Please continue.")))))

(ert-deftest agent-test-deliver-refuses-an-unsafe-input-box ()
  "Unsent text or a dialog stop a delivery, which then sends nothing."
  (agent-test--with-delivery-session (list :box t :input "draft")
    (should (equal (agent-deliver buf "hi") "input box holds unsent text"))
    (should-not sent))
  (agent-test--with-delivery-session (list :dialog t)
    (should (equal (agent-deliver buf "hi") "a dialog is open"))
    (should-not sent)))

(ert-deftest agent-test-deliver-refuses-busy-and-unknown-sessions ()
  "A busy session, or one in an unknown state, that is still writing is refused."
  (agent-test--with-delivery-session (list :box t)
    (setq-local agent--session-state 'busy)
    (should (equal (agent-deliver buf "hi") "session is busy"))
    (setq-local agent--session-state 'unknown)
    (should (equal (agent-deliver buf "hi") "session state is unknown"))
    (should-not sent)))

(ert-deftest agent-test-deliver-reaches-a-stalled-session ()
  "A session reading busy whose transcript is long still takes a delivery."
  (agent-test--with-delivery-session (list :box t)
    (setq-local agent--session-state 'busy)
    (setq modified (- (float-time) (1+ agent-deliver-silence-time)))
    (should-not (agent-deliver buf "Are you stuck?"))
    (should (equal sent '("Are you stuck?"))))
  (agent-test--with-delivery-session (list :box t)
    (setq-local agent--session-state 'busy)
    (setq modified (- (float-time) 100000))
    (let ((agent-deliver-silence-time nil))
      (should (equal (agent-deliver buf "hi") "session is busy")))
    (setf (agent-backend-session-history (agent-backend 'one)) nil)
    (should (equal (agent-deliver buf "hi") "session is busy"))))

(ert-deftest agent-test-deliver-refuses-an-exiting-session ()
  "A session running its before-exit chain is not delivered to."
  (agent-test--with-delivery-session (list :box t)
    (setq-local agent--before-exit (list :state 'waiting-for-idle))
    (should (equal (agent-deliver buf "hi") "session is exiting"))
    (setq-local agent--before-exit nil
                agent--session-state 'closing)
    (should (equal (agent-deliver buf "hi") "session is exiting"))
    (should-not sent)))

(ert-deftest agent-test-deliver-waits-after-a-change-of-state ()
  "A delivery within the quiet time of a change of state is refused."
  (agent-test--with-delivery-session (list :box t)
    (setq-local agent--session-state-changed-at (- (float-time) 3))
    (let ((agent-deliver-quiet-time 15))
      (should (equal (agent-deliver buf "hi") "session changed state 3 s ago")))
    (let ((agent-deliver-quiet-time 0))
      (should-not (agent-deliver buf "hi")))
    (should (equal sent '("hi")))))

(ert-deftest agent-test-deliver-refuses-empty-text ()
  "Nothing is sent when there is nothing to send."
  (agent-test--with-delivery-session (list :box t)
    (should (equal (agent-deliver buf "  \n") "nothing to send"))
    (should (equal (agent-deliver buf nil) "nothing to send"))
    (should-not sent)))

;;;; Anger lock

(defconst agent-test--lock-another
  "the anger lock is active for another [0-9]+ s"
  "Regexp matching the reason a running anger lock gives.")

(ert-deftest agent-test-anger-lock-remaining-reads-the-lock-file ()
  "The lock runs until the time its file names, and a bad file is no lock.
The file is read as the lock's hook reads it, and is never changed."
  (agent-test-helper-with-anger-lock nil
    (should (= (agent-anger-lock-remaining) 0))
    (should-not (agent-anger-lock-refusal))
    (agent-test-helper-set-anger-lock 30)
    (should (< 29 (agent-anger-lock-remaining) 30.01))
    (should (string-match-p (concat "\\`" agent-test--lock-another "\\'")
                            (agent-anger-lock-refusal)))
    (let ((text (agent-test-helper-anger-lock-text)))
      (agent-anger-lock-remaining)
      (should (equal (agent-test-helper-anger-lock-text) text)))
    (agent-test-helper-set-anger-lock -5)
    (should (= (agent-anger-lock-remaining) 0))
    (dolist (text '("" "soon" "12 apples" "nan" "-inf"))
      (agent-test-helper-set-anger-lock text)
      (should (= (agent-anger-lock-remaining) 0)))
    (agent-test-helper-set-anger-lock " Infinity\n")
    (should (equal (agent-anger-lock-refusal)
                   "the anger lock is active for an unbounded time"))))

(ert-deftest agent-test-anger-lock-file-is-the-hooks-own ()
  "The lock is read from where its hook keeps it."
  (let ((process-environment (cons "XDG_STATE_HOME=/somewhere/state"
                                   process-environment)))
    (should (equal (agent--anger-lock-file)
                   "/somewhere/state/anger-lock/locked-until")))
  (let ((process-environment (cons "XDG_STATE_HOME" process-environment)))
    (should (equal (agent--anger-lock-file)
                   (expand-file-name "~/.local/state/anger-lock/locked-until")))))

(ert-deftest agent-test-anger-lock-wait-refusal-names-a-lock-too-long ()
  "Only a lock that would outlast the wait is a reason to send nothing."
  (agent-test-helper-with-anger-lock 30
    (let ((agent-anger-lock-wait-limit 60))
      (should-not (agent-anger-lock-wait-refusal)))
    (let ((agent-anger-lock-wait-limit 10))
      (should (string-match-p
               (concat "\\`" agent-test--lock-another "; nothing was sent\\'")
               (agent-anger-lock-wait-refusal))))
    (agent-test-helper-set-anger-lock nil)
    (let ((agent-anger-lock-wait-limit 0))
      (should-not (agent-anger-lock-wait-refusal)))))

(ert-deftest agent-test-submit-when-unlocked-sends-at-once-without-a-lock ()
  "With no lock, or an expired one, the prompt is submitted as it comes."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock nil
      (should (eq (agent-submit-when-unlocked "go on" buf) 'sent))
      (agent-test-helper-set-anger-lock -5)
      (should (eq (agent-submit-when-unlocked "again" buf) 'sent))
      (should (equal sent '("again" "go on")))
      (should-not agent--anger-lock-queue)
      (should-not agent-test-helper-anger-lock-delays))))

(ert-deftest agent-test-submit-when-unlocked-holds-prompts-until-the-lock-expires ()
  "A prompt sent while the lock is active waits and goes when it expires.
Nothing is sent meanwhile.  The prompts go in the order they came, one
that comes while others wait goes after them, and the lock's file is
never changed."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 30
      (let ((lock (agent-test-helper-anger-lock-text))
            failed)
        (should (eq (agent-submit-when-unlocked
                     "one" buf (lambda (reason) (push reason failed)))
                    'waiting))
        (should (eq (agent-submit-when-unlocked "two" buf) 'waiting))
        (should-not sent)
        (should (= (length agent-test-helper-anger-lock-delays) 1))
        (should (< 29 (car agent-test-helper-anger-lock-delays) 30.01))
        (agent--anger-lock-drain)
        (should-not sent)
        (should (equal (mapcar #'car agent--anger-lock-queue) '("one" "two")))
        (should (= (length agent-test-helper-anger-lock-delays) 2))
        (should (equal (agent-test-helper-anger-lock-text) lock))
        (agent-test-helper-set-anger-lock -1)
        (should (eq (agent-submit-when-unlocked "three" buf) 'waiting))
        (agent--anger-lock-drain)
        (should (equal sent '("three" "two" "one")))
        (should-not agent--anger-lock-queue)
        (should-not agent--anger-lock-timer)
        (should-not failed)))))

(ert-deftest agent-test-submit-when-unlocked-is-sent-by-a-timer ()
  "A held-back prompt goes by itself when the lock expires.
The caller has its answer at once and Emacs is not kept waiting."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-directory directory
      (let ((process-environment
             (cons (concat "XDG_STATE_HOME=" (directory-file-name directory))
                   process-environment))
            (agent--anger-lock-queue nil)
            (agent--anger-lock-timer nil)
            (started (float-time)))
        (agent-test-helper-set-anger-lock 0.3)
        (should (eq (agent-submit-when-unlocked "go on" buf) 'waiting))
        (should (< (- (float-time) started) 0.2))
        (should-not sent)
        (should (timerp agent--anger-lock-timer))
        (while (and (not sent) (< (- (float-time) started) 10))
          (accept-process-output nil 0.05))
        (should (equal sent '("go on")))
        (should (>= (- (float-time) started) 0.3))
        (should-not agent--anger-lock-timer)))))

(ert-deftest agent-test-submit-when-unlocked-fails-when-the-lock-outlasts-the-wait ()
  "A lock that would outlast the wait sends nothing and tells the sender.
The prompt fails without delay, it is not sent when the lock expires
either, and the lock's file is left as it was."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 600
      (let ((agent-anger-lock-wait-limit 60)
            (lock (agent-test-helper-anger-lock-text))
            failed)
        (should (eq (agent-submit-when-unlocked
                     "go on" buf (lambda (reason) (push reason failed)))
                    'waiting))
        (should (equal agent-test-helper-anger-lock-delays '(0)))
        (agent--anger-lock-drain)
        (should-not sent)
        (should (= (length failed) 1))
        (should (string-match-p
                 (concat "\\`" agent-test--lock-another "; nothing was sent\\'")
                 (car failed)))
        (should-not agent--anger-lock-queue)
        (should (equal (agent-test-helper-anger-lock-text) lock))
        (agent-test-helper-set-anger-lock -1)
        (agent--anger-lock-drain)
        (should-not sent)))))

(ert-deftest agent-test-submit-when-unlocked-warns-when-nobody-hears-the-failure ()
  "A prompt that fails with no failure function, or a broken one, warns."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock "inf"
      (let (warned)
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warned))))
          (agent-submit-when-unlocked "go on" buf)
          (agent-submit-when-unlocked
           "and on" buf (lambda (_reason) (error "No such task")))
          (agent--anger-lock-drain))
        (should-not sent)
        (should (= (length warned) 2))
        (should (string-search (buffer-name buf) (cadr warned)))
        (should (string-search
                 "the anger lock is active for an unbounded time; nothing was sent"
                 (cadr warned)))
        (should (string-search "reporting it failed: No such task"
                               (car warned)))))))

(ert-deftest agent-test-submit-when-unlocked-a-restarted-lock-fails-what-cannot-wait ()
  "A lock restarted during the wait fails the prompts whose wait it outlasts.
Each prompt waits for as long as the limit allowed when it came, and one
that can still wait is settled when the lock expires, not before."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 10
      (let (failed)
        (let ((agent-anger-lock-wait-limit 60))
          (agent-submit-when-unlocked
           "short" buf (lambda (reason) (push reason failed))))
        (let ((agent-anger-lock-wait-limit 6000))
          (agent-submit-when-unlocked
           "long" buf (lambda (reason) (push reason failed))))
        (agent-test-helper-set-anger-lock 600)
        (agent--anger-lock-drain)
        (should (= (length failed) 1))
        (should (equal (mapcar #'car agent--anger-lock-queue) '("long")))
        (should (< 599 (car agent-test-helper-anger-lock-delays) 600.01))
        (should-not sent)
        (agent-test-helper-set-anger-lock -1)
        (agent--anger-lock-drain)
        (should (equal sent '("long")))))))

(ert-deftest agent-test-submit-when-unlocked-asks-again-where-the-text-would-go ()
  "A held-back prompt is not typed into a dialog that opened while it waited.
Nor is it sent to a session that closed meanwhile."
  (let ((box (list :box t)))
    (agent-test--with-delivery-session box
      (agent-test-helper-with-anger-lock 30
        (let ((gone (generate-new-buffer " *agent-test-gone*"))
              failed)
          (agent-submit-when-unlocked
           "go on" buf (lambda (reason) (push reason failed)))
          (agent-submit-when-unlocked
           "you too" gone (lambda (reason) (push reason failed)))
          (setq box (list :dialog t))
          (kill-buffer gone)
          (agent-test-helper-set-anger-lock -1)
          (agent--anger-lock-drain)
          (should-not sent)
          (should (equal failed '("no live session" "a dialog is open"))))))))

(ert-deftest agent-test-submit-when-unlocked-drops-what-is-no-longer-wanted ()
  "A held-back prompt whose sender no longer wants it is dropped quietly."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 30
      (let (failed warned)
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warned))))
          (agent-submit-when-unlocked
           "cancelled" buf (lambda (reason) (push reason failed)) #'ignore)
          (agent-submit-when-unlocked "kept" buf nil #'always)
          (agent-test-helper-set-anger-lock -1)
          (agent--anger-lock-drain))
        (should (equal sent '("kept")))
        (should-not failed)
        (should-not warned)))))

(ert-deftest agent-test-submit-when-unlocked-one-error-fails-one-prompt ()
  "A prompt that cannot be settled fails alone, and the rest are still sent.
The error of a submit that fails reaches the prompt's sender."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 30
      (let (failed)
        (setf (agent-backend-submit (agent-backend 'one))
              (lambda (text _buffer)
                (if (equal text "broken")
                    (error "The terminal is gone")
                  (push text sent))))
        (agent-submit-when-unlocked
         "unknown" buf (lambda (reason) (push reason failed))
         (lambda () (error "No such chain")))
        (agent-submit-when-unlocked
         "broken" buf (lambda (reason) (push reason failed)))
        (agent-submit-when-unlocked "fine" buf)
        (agent-test-helper-set-anger-lock -1)
        (agent--anger-lock-drain)
        (should (equal sent '("fine")))
        (should (equal failed '("The terminal is gone" "No such chain")))
        (should-not agent--anger-lock-queue)))))

(ert-deftest agent-test-deliver-refuses-while-the-anger-lock-is-active ()
  "A delivery made while the lock is active is refused, to be tried again.
The caller is told how long the lock has to run, and nothing is sent or
held back.  The session's own reasons come first."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 30
      (should (string-match-p (concat "\\`" agent-test--lock-another "\\'")
                              (agent-deliver buf "hi")))
      (setq-local agent--session-state 'busy)
      (should (equal (agent-deliver buf "hi") "session is busy"))
      (setq-local agent--session-state 'awaiting-input)
      (should-not sent)
      (should-not agent--anger-lock-queue)
      (agent-test-helper-set-anger-lock -1)
      (should-not (agent-deliver buf "hi"))
      (should (equal sent '("hi"))))))

(ert-deftest agent-test-submit-for-command-waits-or-says-why-not ()
  "A command's prompt waits for a short lock and is refused for a long one."
  (agent-test--with-delivery-session (list :box t)
    (agent-test-helper-with-anger-lock 600
      (should (string-match-p
               (concat "\\`Not sent: " agent-test--lock-another
                       "; nothing was sent\\'")
               (cadr (should-error (agent--submit-for-command "go" buf)
                                   :type 'user-error))))
      (should-not agent--anger-lock-queue)
      (agent-test-helper-set-anger-lock 30)
      (agent-test-helper-with-messages messages
        (should (eq (agent--submit-for-command "go" buf) 'waiting))
        (should (string-search "gets the prompt when it expires" messages)))
      (should-not sent)
      (agent-test-helper-set-anger-lock -1)
      (agent--anger-lock-drain)
      (should (equal sent '("go")))
      (should (eq (agent--submit-for-command "more" buf) 'sent))
      (should (equal sent '("more" "go"))))))

(ert-deftest agent-test-process-review-file-waits-for-the-anger-lock ()
  "The review prompt is held back while the lock is active, and says so."
  (agent-test--with-delivery-session (list :box t)
    (let* ((file (make-temp-file "agent-review" nil ".md"))
           (agent-review-file-function (lambda (_) file))
           (agent-review-process-prompt "process %s"))
      (unwind-protect
          (agent-test-helper-with-anger-lock 30
            (cl-letf (((symbol-function 'display-buffer) #'ignore))
              (agent-test-helper-with-messages messages
                (agent-process-review-file buf)
                (should-not (string-search "Asked" messages))
                (should (string-search "The anger lock is active" messages))))
            (should-not sent)
            (agent-test-helper-set-anger-lock -1)
            (agent--anger-lock-drain)
            (should (equal sent (list (concat "process " file)))))
        (delete-file file)))))

(ert-deftest agent-test-reply-as-user-counts-as-a-typed-prompt ()
  "A reply sent from Emacs is followed by the event of a typed prompt."
  (agent-test--with-delivery-session (list :box t)
    (let* ((events nil)
           (agent-session-event-functions
            (list (lambda (buffer event)
                    (push (list event (eq buffer buf) (car sent)) events)))))
      (should-not (agent-reply-as-user "go on" buf))
      (should (equal sent '("go on")))
      (should (member '(user-submit t "go on") events)))))

(ert-deftest agent-test-reply-as-user-refused-is-no-prompt ()
  "A reply that is not sent gives its reason and emits no event."
  (dolist (case '(((:box nil :dialog t) "a dialog is open")
                  ((:box nil) "the input box is not showing")))
    (agent-test--with-delivery-session (car case)
      (let* ((events nil)
             (agent-session-event-functions
              (list (lambda (_buffer event) (push event events)))))
        (should (equal (agent-reply-as-user "go on" buf) (cadr case)))
        (should-not sent)
        (should-not events))))
  (agent-test--with-delivery-session (list :box t)
    (let* ((events nil)
           (agent-session-event-functions
            (list (lambda (_buffer event) (push event events)))))
      (agent-test-helper-with-anger-lock 30
        (should (string-search "anger lock" (agent-reply-as-user "go on" buf))))
      (should-not sent)
      (should-not events))))

(ert-deftest agent-test-reply-as-user-cancels-an-armed-exit ()
  "A reply sent from Emacs cancels the exit chain, as a typed prompt does.
`agent-reply', by which a program passes a reply on, leaves it armed."
  (agent-test--with-delivery-session (list :box t)
    (cl-letf (((symbol-function 'agent--before-exit-cancel-watchdog) #'ignore)
              ((symbol-function 'agent--before-exit-cleanup-receipt) #'ignore))
      (setq-local agent--before-exit (list :state 'waiting-for-idle))
      (should-not (agent-reply "from the phone" buf))
      (should agent--before-exit)
      (setq-local agent--session-state 'awaiting-input)
      (agent-test-helper-with-messages messages
        (should-not (agent-reply-as-user "from Emacs" buf))
        (should (string-search "before-exit chain cancelled" messages)))
      (should-not agent--before-exit))))

;;;; Keys, screen and start time of a session

(ert-deftest agent-test-send-key-sends-the-terminal-sequence ()
  "A named key reaches the session's terminal as the input it stands for."
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (setq-local eat-terminal 'fake-terminal)
    (let (sent)
      (cl-letf (((symbol-function 'eat-term-send-string)
                 (lambda (terminal string) (push (list terminal string) sent))))
        (agent-session-send-key buf "down")
        (agent-session-send-key buf "2")
        (agent-session-send-key buf "esc")
        (should (equal (reverse sent)
                       '((fake-terminal "\e[B") (fake-terminal "2")
                         (fake-terminal "\e"))))
        (should-error (agent-session-send-key buf "f1") :type 'user-error)
        (should (= (length sent) 3))))))

(ert-deftest agent-test-send-key-escape-interrupts-through-the-backend ()
  "An escape goes to the backend's interrupt function, terminal or not."
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (let (interrupted)
      (setf (agent-backend-interrupt (agent-backend 'one))
            (lambda (buffer) (setq interrupted buffer)))
      (cl-letf (((symbol-function 'eat-term-send-string)
                 (lambda (&rest _) (ert-fail "sent a raw escape"))))
        (agent-session-send-key buf "esc")
        (should (eq interrupted buf))))))

(ert-deftest agent-test-send-key-needs-a-terminal ()
  "A key other than escape is refused for a session with no terminal."
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (should-not (agent-session-terminal-p buf))
    (should-error (agent-session-send-key buf "1") :type 'user-error)
    (setq-local eat-terminal 'fake-terminal)
    (should (agent-session-terminal-p buf))))

(ert-deftest agent-test-screen-state-is-what-the-backend-reads ()
  "The screen's state is what the backend reads from its text, if it reads."
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (insert "line one\nline two\n\n\n")
    (should-not (agent-session-screen-state buf))
    (setf (agent-backend-screen-state (agent-backend 'one))
          (lambda (text) (list :card text)))
    (should (equal (agent-session-screen-state buf)
                   '(:card "line one\nline two")))
    (should (equal (agent-session-screen-state buf "given")
                   '(:card "given"))))
  (let ((agent-backends nil))
    (with-temp-buffer
      (should-not (agent-session-screen-state (current-buffer))))))

(ert-deftest agent-test-start-time-is-set-once ()
  "A buffer's first identity dates it, and a later one does not."
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (cl-letf (((symbol-function 'agent--install-session-teardown) #'ignore)
              ((symbol-function 'agent--schedule-session-registry-save)
               #'ignore))
      (should-not agent--session-started-at)
      (let ((before (float-time)))
        (agent--set-session buf (agent-session-create :backend 'one))
        (should (<= before agent--session-started-at (float-time))))
      (let ((first agent--session-started-at))
        (setq-local agent--session-started-at (- first 100))
        (agent--set-session buf (agent-session-create :backend 'one))
        (should (= agent--session-started-at (- first 100)))))))

(ert-deftest agent-test-start-time-is-not-invented-for-a-known-session ()
  "A session that had its identity before start times existed gets none."
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (cl-letf (((symbol-function 'agent--install-session-teardown) #'ignore)
              ((symbol-function 'agent--schedule-session-registry-save)
               #'ignore))
      (setq-local agent--session (agent-session-create :backend 'one))
      (agent--set-session buf (agent-session-create :backend 'one))
      (should-not agent--session-started-at))))

(ert-deftest agent-test-start-time-is-inherited ()
  "The session that replaces another keeps the time the first started."
  (should (memq 'agent--session-started-at agent-session-inherited-variables))
  (agent-test--with-session-buffer "*one:~/repo/:default*"
    (setq-local agent--session-started-at 1234.5)
    (let ((inheritance (agent--session-inheritance buf)))
      (with-temp-buffer
        (setq-local agent--session-started-at 9999.0)
        (agent--inherit-session-variables (current-buffer) inheritance)
        (should (= agent--session-started-at 1234.5))))))

(ert-deftest agent-test-last-message-is-the-last-of-its-role ()
  "The last message of a role joins the parts its transcript entry has."
  (let ((messages '((:role "user" :text "First" :time "t1")
                    (:role "assistant" :text "Answer" :time "t2")
                    (:role "user" :text "Second" :time "t3")
                    (:role "user" :text "[image]" :time "t3")
                    (:role "tool" :text "ls" :time "t4"))))
    (should (equal (agent--last-message messages "user")
                   '(:text "Second\n[image]" :timestamp "t3")))
    (should (equal (agent--last-message messages "assistant")
                   '(:text "Answer" :timestamp "t2")))
    (should (equal (agent--last-reply messages)
                   (agent--last-message messages "assistant")))
    (should-not (agent--last-message '((:role "tool" :text "ls" :time "t1"))
                                     "user"))
    (should-not (agent--last-message nil "assistant"))))

(ert-deftest agent-test-only-known-senders-call-agent-submit ()
  "No function of the package submits a prompt past the anger lock by mistake.
`agent-submit' sends whatever the lock says, so only the functions that
`agent-submit-when-unlocked' names may call it.  A new sender calls that
function instead, or is added here with the reason it need not."
  (should (equal (agent-test--agent-submit-callers)
                 '(("agent.el" "agent-deliver" "agent-reply"
                    "agent-submit-when-unlocked"
                    "agent--anger-lock-send" "agent--exit-session")))))

(defun agent-test--agent-submit-callers ()
  "Return the functions of the package that call `agent-submit'.
Each element is a file's name followed by its callers, in the file's
order, and the files are in alphabetical order."
  (let ((directory (file-name-directory (locate-library "agent.el")))
        callers)
    (dolist (file (directory-files directory nil "\\`agent[^/]*\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents (expand-file-name file directory))
        (let (names)
          (while (re-search-forward "(agent-submit[ \n]" nil t)
            (save-excursion
              (re-search-backward "^(\\(?:cl-\\)?defun \\([^ \n]+\\)")
              (push (match-string 1) names)))
          (when names
            (push (cons file (nreverse names)) callers)))))
    (nreverse callers)))

(ert-deftest agent-test-before-exit-command-waits-for-the-anger-lock ()
  "A chain command due while the lock is active is sent when it expires.
No stop event advances the chain meanwhile, and it then goes on as it
does without a lock."
  (agent-test--with-chain buf submitted exited nil
    (let ((agent-before-exit-skill-names '("update-log" "session-retro"))
          (agent-session-input-state-functions
           (list (lambda (_buffer) (list :box t)))))
      (agent-test-helper-with-anger-lock 30
        (agent-test-helper-with-messages messages
          (should-not (agent-run-skill-before-exit 'one buf))
          (should (string-search
                   "Waiting for the anger lock to start /update-log" messages)))
        (should-not submitted)
        (should (plist-get agent--before-exit :held))
        (should-not (agent--before-exit-transition buf 'stop))
        (should-not (agent--before-exit-transition buf 'step))
        (should-not submitted)
        (should (= (length (plist-get agent--before-exit :queue)) 1))
        (agent-test-helper-set-anger-lock -1)
        (agent--anger-lock-drain)
        (should (equal submitted '("/update-log")))
        (should-not (plist-get agent--before-exit :held))
        (should (agent--before-exit-transition buf 'step))
        (should (equal submitted '("/session-retro" "/update-log")))
        (should-not exited)
        (should (agent--before-exit-transition buf 'step))
        (should exited)))))

(ert-deftest agent-test-before-exit-stops-when-the-anger-lock-outlasts-the-wait ()
  "A chain whose command cannot wait for the lock stops, with nothing sent.
A warning says why and the stopped functions hear of it, so that the
session is not left waiting for a command it never got."
  (agent-test--with-chain buf submitted exited nil
    (let* ((agent-before-exit-skill-names '("update-log"))
           (stopped nil)
           (warned nil)
           (agent-before-exit-stopped-functions
            (list (lambda (buffer detail) (push (list buffer detail) stopped)))))
      (agent-test-helper-with-anger-lock 600
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warned))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (should (plist-get agent--before-exit :held))
          (agent--anger-lock-drain))
        (should-not submitted)
        (should-not agent--before-exit)
        (should (= (length warned) 1))
        (should (string-match-p
                 (concat "update-log closeout stopped: " agent-test--lock-another
                         "; nothing was sent\\'")
                 (car warned)))
        (should (eq (caar stopped) buf))
        (should-not exited)))))

(ert-deftest agent-test-before-exit-held-command-is-dropped-with-its-chain ()
  "A command held back for the lock is not sent once its chain is cancelled.
A chain started afresh holds its own command, and only that one is sent."
  (agent-test--with-chain buf submitted exited nil
    (let ((agent-before-exit-skill-names '("update-log"))
          (agent-session-input-state-functions
           (list (lambda (_buffer) (list :box t))))
          warned)
      (agent-test-helper-with-anger-lock 30
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warned))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (agent-session-event buf 'user-submit)
          (should-not agent--before-exit)
          (setq-local agent--session-state 'awaiting-input)
          (should-not (agent-run-skill-before-exit 'one buf))
          (should (= (length agent--anger-lock-queue) 2))
          (agent-test-helper-set-anger-lock -1)
          (agent--anger-lock-drain))
        (should (equal submitted '("/update-log")))
        (should-not (plist-get agent--before-exit :held))
        (should-not warned)
        (should-not exited)))))

(ert-deftest agent-test-before-exit-held-command-refused-stops-the-chain ()
  "A held-back chain command that would go astray stops the chain instead."
  (agent-test--with-chain buf submitted exited nil
    (let ((agent-before-exit-skill-names '("update-log"))
          (agent-session-input-state-functions
           (list (lambda (_buffer) (list :dialog t))))
          warned)
      (agent-test-helper-with-anger-lock 30
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warned))))
          (should-not (agent-run-skill-before-exit 'one buf))
          (agent-test-helper-set-anger-lock -1)
          (agent--anger-lock-drain))
        (should-not submitted)
        (should-not agent--before-exit)
        (should (string-search "closeout stopped: a dialog is open"
                               (car warned)))
        (should-not exited)))))

;;;; A dialog before a session's first turn

(defmacro agent-test--with-dialog-session (dialog buffer brief &rest body)
  "Evaluate BODY with BUFFER a session of a stub backend started with BRIEF.
The session's screen shows a dialog while the variable DIALOG is
non-nil.  It is started through `agent-start-session', with no task."
  (declare (indent 3) (debug (symbolp symbolp form body)))
  `(let ((agent-backends nil)
         (agent-account-directory-rules nil)
         (agent-start-dialog-owner-functions nil)
         (,dialog nil)
         (buffers nil))
     (unwind-protect
         (progn
           (apply #'agent-register-backend
                  'one
                  (agent-test--backend
                   :buffer-p (lambda (&optional b) (memq b buffers))
                   :find-all-buffers (lambda () buffers)
                   :start-session
                   (lambda (session &rest _)
                     (let ((buffer (generate-new-buffer " *agent-dialog*")))
                       (agent--set-session buffer session)
                       (push buffer buffers)
                       buffer))))
           (cl-letf (((symbol-function 'agent-session-buffers)
                      (lambda () buffers))
                     ((symbol-function 'read-string)
                      (lambda (&rest _) (error "Asked for a name"))))
             (let ((agent-session-input-state-functions
                    (list (lambda (_buffer) (list :box (not ,dialog)
                                                  :dialog ,dialog))))
                   (,buffer (agent-start-session
                             (agent-session-create
                              :backend 'one
                              :directory (make-temp-name "/tmp/agent-dialog-"))
                             :initial-prompt ,brief)))
               ,@body)))
       (let ((kill-buffer-query-functions nil))
         (mapc #'kill-buffer (seq-filter #'buffer-live-p buffers))))))

(ert-deftest agent-test-start-dialog-is-said-once ()
  "Say once that a session started with a brief and no task shows a dialog.
The session is looked at many times; it leaves its snooze, and is no
longer looked at once it has been said."
  (agent-test--with-dialog-session dialog buffer "Do the thing"
    (let ((timer (buffer-local-value 'agent--start-dialog-timer buffer)))
      (should (timerp timer))
      (should (memq timer timer-list))
      (agent--set-snoozed buffer t)
      (agent-test-helper-with-messages messages
        (dotimes (_ 3) (agent--check-start-dialog buffer))
        (should (equal messages "")))
      (should (agent-session-snoozed-p buffer))
      (setq dialog t)
      (agent-test-helper-with-messages messages
        (dotimes (_ 5) (agent--check-start-dialog buffer))
        (should (equal messages
                       (format "agent: %s waits at a dialog that needs an answer\n"
                               (buffer-name buffer)))))
      (should-not (agent-session-snoozed-p buffer))
      (should-not (buffer-local-value 'agent--start-dialog-timer buffer))
      (should-not (memq timer timer-list)))))

(ert-deftest agent-test-start-dialog-look-stops-at-the-first-turn ()
  "Stop looking at a session's screen once its first turn began or ended.
The end counts too: Codex reports the first turn only by its end."
  (dolist (event '(submit user-submit activity stop idle-prompt blocked))
    (agent-test--with-dialog-session dialog buffer "Do the thing"
      (let ((timer (buffer-local-value 'agent--start-dialog-timer buffer)))
        (should (memq timer timer-list))
        (agent-session-event buffer event)
        (should-not (buffer-local-value 'agent--start-dialog-timer buffer))
        (should-not (memq timer timer-list))
        (should (timerp timer))))))

(ert-deftest agent-test-start-dialog-look-stops-when-killed ()
  "Stop looking at a session's screen once its buffer is killed."
  (agent-test--with-dialog-session dialog buffer "Do the thing"
    (let ((timer (buffer-local-value 'agent--start-dialog-timer buffer))
          (kill-buffer-query-functions nil))
      (kill-buffer buffer)
      (should-not (memq timer timer-list))
      (setq dialog t)
      (agent-test-helper-with-messages messages
        (agent--check-start-dialog buffer)
        (should (equal messages ""))))))

(ert-deftest agent-test-start-dialog-needs-a-brief ()
  "Leave the screen of a session started without a brief alone."
  (agent-test--with-dialog-session dialog buffer nil
    (should-not (buffer-local-value 'agent--start-dialog-timer buffer))))

(ert-deftest agent-test-start-dialog-leaves-an-owned-session ()
  "Leave a session whose dialogs a module looks after to that module."
  (agent-test--with-dialog-session dialog buffer "Do the thing"
    (let ((agent-start-dialog-owner-functions (list (lambda (_buffer) t))))
      (setq dialog t)
      (agent--set-snoozed buffer t)
      (agent-test-helper-with-messages messages
        (agent--check-start-dialog buffer)
        (should (equal messages "")))
      (should (agent-session-snoozed-p buffer))
      (should-not (buffer-local-value 'agent--start-dialog-timer buffer)))))

(ert-deftest agent-test-notify-runs-notify-functions ()
  "Pass every notification to `agent-notify-functions', alerts on or off."
  (let ((agent-alert-on-ready nil)
        (calls nil))
    (let ((agent-notify-functions
           (list (lambda (&rest args) (push args calls))
                 (lambda (&rest _) (error "Listener failed")))))
      (cl-letf (((symbol-function 'message) #'ignore))
        (with-temp-buffer
          (agent-notify "Needs approval" "s: pending" nil 'blocking
                        (current-buffer))
          (should (equal calls (list (list "Needs approval" "s: pending"
                                           (current-buffer) 'blocking)))))))))

(provide 'agent-test)
;;; agent-test.el ends here
