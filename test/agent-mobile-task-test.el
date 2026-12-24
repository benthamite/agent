;;; agent-mobile-task-test.el --- Tests for agent-mobile-task -*- lexical-binding: t -*-

;; Tests for the preset of the sessions a task app starts and for what
;; such an app asks about a session.  The start itself is tested with the
;; key it mirrors, in agent-auto-test.el.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'agent-mobile-task)

(defmacro agent-mobile-task-test--with (&rest body)
  "Run BODY with two backends, no preset and a preset file of its own."
  (declare (indent 0))
  `(let* ((directory (file-name-as-directory (make-temp-file "agent-mobile-task" t)))
          (agent-mobile-task-preset-file (expand-file-name "preset.eld" directory))
          (agent-mobile-task--preset 'unread)
          (agent-mobile-task--accounts nil)
          (agent-account-directory-rules nil)
          (agent-todo-backend 'one)
          (agent-backends
           (list (cons 'one (agent-backend--create
                             :name 'one :label "One"
                             :models (lambda () '("small" "large"))
                             :efforts (lambda (model)
                                        (if (equal model "large") '("low" "high") '("low")))
                             :start-defaults (lambda (_account _directory model)
                                               (list :model (or model "small")
                                                     :effort "low"))))
                 (cons 'two (agent-backend--create :name 'two :label "Two")))))
     (unwind-protect (progn ,@body)
       (delete-directory directory t))))

(ert-deftest agent-mobile-task-test-the-preset-is-kept-in-its-file ()
  (agent-mobile-task-test--with
    (should-not (agent-mobile-task-preset))
    (agent-mobile-task-configure 'one "large" "high" 'on)
    (should (equal '(:backend one :model "large" :effort "high" :fast on)
                   (agent-mobile-task-preset)))
    (setq agent-mobile-task--preset 'unread)
    (should (equal '(:backend one :model "large" :effort "high" :fast on)
                   (agent-mobile-task-preset)))
    (agent-mobile-task-configure nil nil nil nil)
    (setq agent-mobile-task--preset 'unread)
    (should-not (agent-mobile-task-preset))))

(ert-deftest agent-mobile-task-test-a-preset-the-backend-lacks-is-refused ()
  (agent-mobile-task-test--with
    (dolist (arguments '((three nil nil nil)
                         (one "huge" nil nil)
                         (one "small" "high" nil)
                         (two "small" nil nil)
                         (one nil nil maybe)))
      (should-error (apply #'agent-mobile-task-configure arguments) :type 'user-error))
    (should-not (agent-mobile-task-preset))
    (should-not (file-exists-p agent-mobile-task-preset-file))))

(ert-deftest agent-mobile-task-test-the-choices-are-those-of-the-backend ()
  (agent-mobile-task-test--with
    (let ((choices (agent-mobile-task-preset-choices)))
      (should (eq 'one (plist-get choices :backend)))
      (should (equal '((one . "One") (two . "Two")) (plist-get choices :backends)))
      (should (equal '("small" "large") (plist-get choices :models)))
      (should (equal '("low") (plist-get choices :efforts)))
      (should (equal "small" (plist-get choices :default-model)))
      (should-not (plist-get choices :model)))
    (agent-mobile-task-configure 'one "large" "high" 'off)
    (let ((choices (agent-mobile-task-preset-choices)))
      (should (equal '("low" "high") (plist-get choices :efforts)))
      (should (equal '("large" "high" off)
                     (mapcar (lambda (key) (plist-get choices key))
                             '(:model :effort :fast)))))
    (let ((choices (agent-mobile-task-preset-choices 'two)))
      (should (eq 'two (plist-get choices :backend)))
      (should-not (plist-get choices :models))
      (should (equal "large" (plist-get choices :model))))
    (should (equal '("low") (plist-get (agent-mobile-task-preset-choices 'one "small")
                                       :efforts)))))

(ert-deftest agent-mobile-task-test-a-start-applies-the-preset-and-nothing-else-does ()
  (agent-mobile-task-test--with
    (let ((calls nil))
      (cl-letf (((symbol-function 'agent-mobile-task-start)
                 (lambda (marker &optional settings)
                   (push (list marker settings agent-todo-backend) calls)
                   '(started))))
        (should (equal '(started) (agent-mobile-task-start-preset 'here)))
        (agent-mobile-task-configure 'two nil nil nil)
        (agent-mobile-task-start-preset 'here)
        (agent-mobile-task-configure 'one "large" "high" 'on)
        (agent-mobile-task-start-preset 'there)
        (setf (alist-get 'one agent-backends nil t) nil)
        (agent-mobile-task-start-preset 'there))
      (should (equal '((here nil one)
                       (here nil two)
                       (there (:model "large" :effort "high" :fast on) one)
                       (there (:model "large" :effort "high" :fast on) one))
                     (reverse calls)))
      (should (eq 'one agent-todo-backend))
      (should-not agent-start-settings))))

(ert-deftest agent-mobile-task-test-the-place-changes-with-what-a-start-depends-on ()
  (agent-mobile-task-test--with
    (let ((selection "work"))
      (cl-letf (((symbol-function 'agent-account-directory-selection)
                 (lambda (backend _directory) (list backend selection))))
        (should-not (agent-mobile-task-place nil))
        (let ((first (agent-mobile-task-place "~/alpha")))
          (should (equal first (agent-mobile-task-place "~/alpha")))
          (should-not (equal first (agent-mobile-task-place "~/beta")))
          (agent-mobile-task-configure 'one "large" nil nil)
          (let ((second (agent-mobile-task-place "~/alpha")))
            (should-not (equal first second))
            (agent-mobile-task-configure 'two nil nil nil)
            (should-not (equal second (agent-mobile-task-place "~/alpha"))))
          (agent-mobile-task-configure nil nil nil nil)
          (should (equal first (agent-mobile-task-place "~/alpha")))
          (setq selection "home"
                agent-account-directory-rules '(("~/alpha" . "home")))
          (should-not (equal first (agent-mobile-task-place "~/alpha"))))))))

(ert-deftest agent-mobile-task-test-the-state-of-a-recorded-session ()
  (agent-mobile-task-test--with
    (with-temp-buffer
      (let ((session (current-buffer))
            (dialog nil))
        (cl-letf (((symbol-function 'agent-auto--session-buffer)
                   (lambda (recorded) (and (equal recorded "abc") session)))
                  ((symbol-function 'agent-session-display-state) (lambda (&rest _) 'busy))
                  ((symbol-function 'agent-session-dialog-p) (lambda (_) dialog)))
          (should-not (agent-mobile-task-state nil))
          (should-not (agent-mobile-task-state "gone"))
          (should (eq session (agent-mobile-task-session "abc")))
          (should (equal "busy" (agent-mobile-task-state "abc")))
          (setq dialog t)
          (should (equal "dialog" (agent-mobile-task-state "abc"))))))))

(ert-deftest agent-mobile-task-test-the-outcome-says-what-stopped-a-session ()
  (let ((dialog nil)
        (buffer (generate-new-buffer " *agent-mobile-task-test*")))
    (cl-letf (((symbol-function 'agent-session-dialog-p) (lambda (_) dialog)))
      (unwind-protect
          (let ((process (make-pipe-process :name "agent-mobile-task-test" :buffer buffer
                                            :noquery t)))
            (should-not (agent-mobile-task-outcome buffer process))
            (setq dialog t)
            (should (string-match-p "dialog" (agent-mobile-task-outcome buffer process)))
            (setq dialog nil)
            (delete-process process)
            (should (string-match-p "ended" (agent-mobile-task-outcome buffer process)))
            (should-not (agent-mobile-task-outcome buffer nil))
            (kill-buffer buffer)
            (should (string-match-p "ended" (agent-mobile-task-outcome buffer nil))))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest agent-mobile-task-test-opening-a-session-says-why-it-cannot ()
  (with-temp-buffer
    (let ((session (current-buffer))
          (identity nil)
          (link nil))
      (cl-letf (((symbol-function 'agent--session-identity) (lambda (&rest _) identity))
                ((symbol-function 'agent-mobile-task-link)
                 (lambda (source buffer) (and link (list link source buffer)))))
        (should (string-match-p
                 "still starting"
                 (cadr (should-error (agent-mobile-task-open 'device session)
                                     :type 'user-error))))
        (setq identity "id")
        (should (string-match-p
                 "Pair the Agents app"
                 (cadr (should-error (agent-mobile-task-open 'device session)
                                     :type 'user-error))))
        (setq link "link")
        (should (equal (list "link" 'device session)
                       (agent-mobile-task-open 'device session)))
        (should (string-match-p
                 "no longer open"
                 (cadr (should-error (agent-mobile-task-open
                                      'device (with-temp-buffer (current-buffer)))
                                     :type 'user-error))))))))

(ert-deftest agent-mobile-task-test-stopping-interrupts-the-turn ()
  (let ((sent nil))
    (cl-letf (((symbol-function 'agent-session-send-key)
               (lambda (buffer key) (setq sent (list buffer key)))))
      (agent-mobile-task-stop 'session)
      (should (equal '(session "esc") sent)))))

(provide 'agent-mobile-task-test)
;;; agent-mobile-task-test.el ends here
