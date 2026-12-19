;;; agent-new-session-test.el --- Tests for starting a session from a prompt -*- lexical-binding: t -*-

;; `agent-new-session' opens a buffer for the first prompt of a new
;; session and starts the session once the prompt is sent, out of sight.
;; These tests cover that buffer, what it starts, and what becomes of a
;; prompt whose session ends before taking it.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'agent)
(require 'agent-auto)

;;;; Fixture

(defvar agent-new-session-test--started nil
  "What the backends of the tests were asked to start, the latest first.
Each element is a list (BUFFER SESSION OPTIONS).")

(defvar agent-new-session-test--fail nil
  "Non-nil makes the backends of the tests refuse to start a session.")

(defun agent-new-session-test--start (session &rest options)
  "Stand in for a backend's start function, for SESSION and OPTIONS.
As a backend does, make the session's buffer, show it and return it."
  (when agent-new-session-test--fail
    (user-error "The backend would not start"))
  (let ((buffer (generate-new-buffer
                 (format "*%s:%s:%s*" (agent-session-backend session)
                         (agent-session-directory session)
                         (or (agent-session-instance session) "default")))))
    (push (list buffer session options) agent-new-session-test--started)
    (agent--set-session buffer session)
    (pop-to-buffer buffer)
    buffer))

(defun agent-new-session-test--sessions (backend)
  "Return the live buffers the tests started for BACKEND."
  (seq-filter (lambda (buffer)
                (and (buffer-live-p buffer)
                     (eq (agent-session-backend
                          (buffer-local-value 'agent--session buffer))
                         backend)))
              (mapcar #'car agent-new-session-test--started)))

(defun agent-new-session-test--register (backend label &rest slots)
  "Register BACKEND, labeled LABEL, which starts sessions in ~/repo/project/.
SLOTS are further keys of the backend, as `agent-register-backend' takes
them."
  (apply
   #'agent-register-backend
   backend
   :label label
   :buffer-p (lambda (buffer)
               (memq buffer (agent-new-session-test--sessions backend)))
   :find-all-buffers (lambda () (agent-new-session-test--sessions backend))
   :ambient-directory (lambda () "~/repo/project/")
   :start-session #'agent-new-session-test--start
   slots))

(defun agent-new-session-test--efforts (model)
  "Return the effort levels of MODEL for the backend `one' of the tests.
The model \"beta\" has no \"medium\" level."
  (if (equal model "beta")
      '("low" "high")
    '("low" "medium" "high")))

(defun agent-new-session-test--compose-buffers ()
  "Return every buffer in which a new session's prompt is being written."
  (seq-filter (lambda (buffer)
                (with-current-buffer buffer
                  (derived-mode-p 'agent-new-session-mode)))
              (buffer-list)))

(defmacro agent-new-session-test--with-backends (&rest body)
  "Run BODY with the backends `one' and `two' registered, `one' first.
Each starts a plain buffer and shows it, as a backend does.  A session
of `one' can be given a model, \"alpha\" or \"beta\", and an effort as
it starts; one of `two' cannot, and neither has one set.  Nothing may
be asked: a question in the minibuffer fails the test.  The windows are
put back afterwards, and the buffers the tests made are killed."
  (declare (indent 0) (debug t))
  `(let ((agent-backends nil)
         (agent-new-session-backend nil)
         (agent-new-session-models nil)
         (agent-new-session-efforts nil)
         (agent-new-session-test--started nil)
         (agent-new-session-test--fail nil)
         (kill-ring nil)
         (kill-ring-yank-pointer nil))
     (agent-new-session-test--register 'two "Two")
     (agent-new-session-test--register
      'one "One"
      :models (lambda () '("alpha" "beta"))
      :efforts #'agent-new-session-test--efforts)
     (unwind-protect
         (save-window-excursion
           (cl-letf (((symbol-function 'completing-read)
                      (lambda (&rest _) (ert-fail "asked a question")))
                     ((symbol-function 'read-string)
                      (lambda (&rest _) (ert-fail "asked a question"))))
             ,@body))
       (let ((agent-session-being-replaced t))
         (dolist (entry agent-new-session-test--started)
           (when (buffer-live-p (car entry))
             (kill-buffer (car entry)))))
       (mapc #'kill-buffer (agent-new-session-test--compose-buffers)))))

(defun agent-new-session-test--write (text)
  "Open the compose buffer from the current buffer and write TEXT in it.
Leave the compose buffer current, as the command does."
  (agent-new-session)
  (insert text))

(defun agent-new-session-test--latest ()
  "Return the (BUFFER SESSION OPTIONS) of the session started last."
  (car agent-new-session-test--started))

;;;; The compose buffer

(ert-deftest agent-new-session-test-menu-starts-from-a-prompt ()
  "The menu's `n' writes a prompt, and nothing in it starts an empty session."
  (should (eq (plist-get (cdr (transient-get-suffix 'agent-menu "n")) :command)
              'agent-new-session))
  (should (commandp 'agent-start-new-session)))

(ert-deftest agent-new-session-test-opens-a-buffer-and-asks-nothing ()
  "The command shows an empty buffer whose header starts with the settings."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (should (equal (buffer-name) agent--new-session-buffer-name))
      (should (derived-mode-p 'agent-new-session-mode 'agent-compose-mode))
      (should (eq (window-buffer) (current-buffer)))
      (should (equal (buffer-string) ""))
      (should (equal agent--new-session-context
                     '(:backend one :directory "~/repo/project/"
                                :selection nil :model nil :effort nil)))
      (should (string-prefix-p "backend: One (s-b), dir: project (s-d)"
                               header-line-format))
      (should-not agent-new-session-test--started))))

(ert-deftest agent-new-session-test-buffer-says-what-its-session-is-like ()
  "A buffer that stands for other sessions says where a new one would run."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (setq-local agent--new-session-context-function
                  (lambda ()
                    (list :backend 'two :directory "~/repo/other/"
                          :selection nil)))
      (agent-new-session)
      (should (equal agent--new-session-context
                     '(:backend two :directory "~/repo/other/"
                                :selection nil :model nil :effort nil)))
      (agent--compose-hide (current-buffer)))
    (with-temp-buffer
      (setq-local agent--new-session-context-function #'ignore)
      (agent-new-session)
      (should (equal agent--new-session-context
                     '(:backend one :directory "~/repo/project/"
                                :selection nil :model nil :effort nil))))))

(ert-deftest agent-new-session-test-buffer-says-where-a-compose-buffer-shows ()
  "A buffer with a layout of its own says how a compose buffer is shown."
  (agent-new-session-test--with-backends
    (delete-other-windows)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((origin (selected-window)))
        (setq-local agent--compose-display-action-function
                    (lambda ()
                      '((display-buffer-in-direction) (direction . above))))
        (agent-new-session)
        (should (eq (window-in-direction 'below) origin))
        (agent--compose-hide (current-buffer))
        (select-window origin)
        (setq-local agent--compose-display-action-function #'ignore)
        (agent-new-session)
        (should (eq (window-in-direction 'above) origin))
        (agent--compose-hide (current-buffer))
        (select-window origin)
        (setq-local agent--compose-display-action-function
                    (lambda () (ert-fail "asked though an action was given")))
        (agent--compose-show (get-buffer agent--new-session-buffer-name)
                             '((display-buffer-in-direction)
                               (direction . above)))
        (should (eq (window-in-direction 'below) origin))))))

(defconst agent-new-session-test--keys
  '(("s-c" . agent-compose-send)
    ("s-k" . agent-compose-cancel)
    ("s-b" . agent-new-session-next-backend)
    ("s-d" . agent-new-session-set-directory)
    ("s-a" . agent-new-session-set-account)
    ("s-o" . agent-new-session-set-model)
    ("s-e" . agent-new-session-set-effort))
  "The keys of the buffer a new session's prompt is written in.")

(ert-deftest agent-new-session-test-keys ()
  "The compose buffer binds sending, cancelling and the three changes."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (dolist (binding agent-new-session-test--keys)
        (should (eq (key-binding (kbd (car binding))) (cdr binding)))))))

(ert-deftest agent-new-session-test-header-names-the-keys ()
  "The header gives every key, whether or not the mode has run before.
The keymap of a derived mode gets its parent the first time the mode is
turned on, so the keys are looked up in the keymap that binds them."
  (agent-new-session-test--with-backends
    (let ((agent-new-session-mode-map
           (let ((map (copy-keymap agent-new-session-mode-map)))
             (set-keymap-parent map nil)
             map)))
      (let ((header (agent--new-session-header
                     (agent--new-session-default-context))))
        (should-not (string-search "M-x" header))
        (dolist (binding agent-new-session-test--keys)
          (should (string-search (car binding) header)))))))

(ert-deftest agent-new-session-test-backend-offered ()
  "The backend is the option's, else the session's, else the first registered."
  (agent-new-session-test--with-backends
    (should (eq (agent--new-session-default-backend) 'one))
    (let ((agent-new-session-backend 'two))
      (should (eq (agent--new-session-default-backend) 'two)))
    (let ((agent-new-session-backend 'gone))
      (should (eq (agent--new-session-default-backend) 'one)))
    (let ((session (agent-new-session-test--start
                    (agent-session-create :backend 'two
                                          :directory "~/repo/other/"))))
      (with-current-buffer session
        (should (eq (agent--new-session-default-backend) 'two))
        (let ((agent-new-session-backend 'one))
          (should (eq (agent--new-session-default-backend) 'one))))))
  (let ((agent-backends nil))
    (should-error (agent--new-session-default-backend) :type 'user-error)))

(ert-deftest agent-new-session-test-next-backend-drops-a-chosen-account ()
  "Taking the next backend drops the account, which belonged to the old one."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (cl-letf (((symbol-function 'agent-account-selection-names)
                 (lambda (_) '("work"))))
        (agent-new-session-set-account "work"))
      (should (equal (plist-get agent--new-session-context :selection) "work"))
      (agent-test-helper-with-messages messages
        (agent-new-session-next-backend)
        (should (string-search "New Two session in ~/repo/project/" messages)))
      (should (eq (plist-get agent--new-session-context :backend) 'two))
      (should-not (plist-get agent--new-session-context :selection))
      (agent-new-session-next-backend)
      (should (eq (plist-get agent--new-session-context :backend) 'one)))))

;;;; Model and effort

(ert-deftest agent-new-session-test-header-shows-the-values ()
  "The header gives each value before its key, and follows every change."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (should (equal (substring-no-properties header-line-format)
                     (concat "backend: One (s-b), dir: project (s-d), "
                             "account: none (s-a), model: default (s-o), "
                             "effort: default (s-e), "
                             "start (s-c, C-u shows it), cancel (s-k), "
                             "image (s-y)")))
      (agent-new-session-set-model "beta")
      (agent-new-session-set-effort "high")
      (should (string-search "model: beta (s-o), effort: high (s-e)"
                             header-line-format))
      (agent-new-session-next-backend)
      (should (string-search "backend: Two (s-b)" header-line-format))
      (should (string-search "model: default (s-o)" header-line-format)))))

(ert-deftest agent-new-session-test-header-shows-the-defaults-in-force ()
  "A setting not chosen is shown as what the backend says it will be.
The backend is asked about the first member of a pool, and about the
model chosen in the buffer.  A percent sign is doubled."
  (agent-new-session-test--with-backends
    (agent-new-session-test--register
     'one "One"
     :accounts '(("a" :home "~/a" :pool "p") ("b" :home "~/b" :pool "p"))
     :models (lambda () '("alpha" "beta"))
     :efforts #'agent-new-session-test--efforts)
    (cl-letf (((symbol-function 'agent-account-current) (lambda (_) "p"))
              ((symbol-function 'agent-backend-start-defaults)
               (lambda (_backend account _directory model)
                 (list :model (or model (concat "m%" account))
                       :effort (if model "low" "high")))))
      (with-temp-buffer
        (agent-new-session)
        (should (string-search
                 "account: p (s-a), model: m%%a (s-o), effort: high (s-e)"
                 header-line-format))
        (agent-new-session-set-model "beta")
        (should (string-search "model: beta (s-o), effort: low (s-e)"
                               header-line-format))
        (should-not (plist-get agent--new-session-context :effort))))))

(ert-deftest agent-new-session-test-model-and-effort-reach-the-backend ()
  "A model and an effort set in the buffer are what the session starts with."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session-test--write "do the thing")
      (agent-test-helper-with-messages messages
        (agent-new-session-set-model "beta")
        (agent-new-session-set-effort "high")
        (should (string-search
                 "New One session in ~/repo/project/, on beta, at high effort"
                 messages)))
      (agent-compose-send)
      (let ((options (nth 2 (agent-new-session-test--latest))))
        (should (equal (plist-get options :initial-prompt) "do the thing"))
        (should (equal (plist-get options :model) "beta"))
        (should (equal (plist-get options :effort) "high"))))))

(ert-deftest agent-new-session-test-no-setting-passes-no-key ()
  "A session given no model and no effort starts as it did without them."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session-test--write "do the thing")
      (agent-new-session-set-model "beta")
      (agent-new-session-set-model nil)
      (agent-test-helper-with-messages messages
        (agent-new-session-set-effort nil)
        (should (string-search "New One session in ~/repo/project/" messages))
        (should-not (string-search " on " messages))
        (should-not (string-search "effort" messages)))
      (agent-compose-send)
      (should (equal (nth 2 (agent-new-session-test--latest))
                     '(:initial-prompt "do the thing"))))))

(ert-deftest agent-new-session-test-effort-belongs-to-the-model ()
  "An effort the model lacks is refused, and dropped when the model changes."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (agent-new-session-set-effort "medium")
      (agent-new-session-set-model "beta")
      (should-not (plist-get agent--new-session-context :effort))
      (should-error (agent-new-session-set-effort "medium") :type 'user-error)
      (agent-new-session-set-effort "high")
      (agent-new-session-set-model "alpha")
      (should (equal (plist-get agent--new-session-context :effort) "high"))
      (should (equal (plist-get agent--new-session-context :model) "alpha")))))

(ert-deftest agent-new-session-test-model-and-effort-are-offered ()
  "The backend's models and the model's efforts are offered, the CLI's own first.
Another model's name may be typed; an effort must be one of the levels."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (let (asked answer)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt table _predicate require-match &rest _)
                     (push (list prompt (all-completions "" table)
                                 require-match)
                           asked)
                     answer)))
          (setq answer "gamma-2")
          (call-interactively #'agent-new-session-set-model)
          (should (equal (car asked)
                         '("One model: "
                           ("the CLI's own" "alpha" "beta") nil)))
          (should (equal (plist-get agent--new-session-context :model)
                         "gamma-2"))
          (setq answer "beta")
          (call-interactively #'agent-new-session-set-model)
          (setq answer "high")
          (call-interactively #'agent-new-session-set-effort)
          (should (equal (car asked)
                         '("One effort: " ("the CLI's own" "low" "high") t)))
          (should (equal (plist-get agent--new-session-context :effort)
                         "high"))
          (setq answer "the CLI's own")
          (call-interactively #'agent-new-session-set-effort)
          (call-interactively #'agent-new-session-set-model)
          (should-not (plist-get agent--new-session-context :model))
          (should-not (plist-get agent--new-session-context :effort)))))))

(ert-deftest agent-new-session-test-backend-without-models-says-so ()
  "A backend whose sessions take no model or effort refuses both."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (let ((agent-new-session-backend 'two))
        (agent-new-session))
      (should (string-search
               "A Two session takes no model"
               (cadr (should-error
                      (call-interactively #'agent-new-session-set-model)
                      :type 'user-error))))
      (should-error (agent-new-session-set-model "alpha") :type 'user-error)
      (should-error (agent-new-session-set-effort "high") :type 'user-error)
      (should-not (plist-get agent--new-session-context :model)))))

(ert-deftest agent-new-session-test-options-set-the-model-and-effort ()
  "A backend's entries in the two options are what its sessions start with.
The next backend's replace them, and one chosen in the buffer is not kept."
  (agent-new-session-test--with-backends
    (let ((agent-new-session-models '((one . "alpha")))
          (agent-new-session-efforts '((one . "medium") (two . "max"))))
      (with-temp-buffer
        (agent-new-session-test--write "do the thing")
        (should (equal (plist-get agent--new-session-context :model) "alpha"))
        (should (equal (plist-get agent--new-session-context :effort) "medium"))
        (agent-new-session-set-model "beta")
        (agent-new-session-next-backend)
        (should-not (plist-get agent--new-session-context :model))
        (should (equal (plist-get agent--new-session-context :effort) "max"))
        (agent-new-session-next-backend)
        (should (equal (plist-get agent--new-session-context :model) "alpha"))
        (should (equal (plist-get agent--new-session-context :effort) "medium"))
        (agent-compose-send)
        (let ((options (nth 2 (agent-new-session-test--latest))))
          (should (equal (plist-get options :model) "alpha"))
          (should (equal (plist-get options :effort) "medium")))))))

(ert-deftest agent-new-session-test-untaken-prompt-keeps-its-model ()
  "A prompt whose session ends before its first turn comes back with its settings."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session-test--write "do the thing")
      (agent-new-session-set-model "beta")
      (agent-new-session-set-effort "low")
      (agent-compose-send))
    (kill-buffer (car (agent-new-session-test--latest)))
    (with-current-buffer agent--new-session-buffer-name
      (should (equal (buffer-string) "do the thing"))
      (should (equal (plist-get agent--new-session-context :model) "beta"))
      (should (equal (plist-get agent--new-session-context :effort) "low")))))

(ert-deftest agent-new-session-test-lone-backend-has-no-next ()
  "With one backend registered the backend stays and the user is told."
  (agent-new-session-test--with-backends
    (setq agent-backends (list (assq 'one agent-backends)))
    (with-temp-buffer
      (agent-new-session)
      (agent-test-helper-with-messages messages
        (agent-new-session-next-backend)
        (should (string-search "No other backend" messages)))
      (should (eq (plist-get agent--new-session-context :backend) 'one)))))

(ert-deftest agent-new-session-test-directory-keeps-a-chosen-account ()
  "Another directory keeps the account, and a build tree gives its source."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (cl-letf (((symbol-function 'agent-account-selection-names)
                 (lambda (_) '("work")))
                ((symbol-function 'agent--session-source-directory)
                 (lambda (directory)
                   (if (string-search "/builds/" directory)
                       "/elpaca/sources/pkg/"
                     directory))))
        (agent-new-session-set-account "work")
        (agent-new-session-set-directory "/elpaca/builds/pkg")
        (should (equal (plist-get agent--new-session-context :directory)
                       "/elpaca/sources/pkg/"))
        (should (equal (plist-get agent--new-session-context :selection)
                       "work"))
        (agent-new-session-set-directory "/somewhere/else")
        (should (equal (plist-get agent--new-session-context :directory)
                       "/somewhere/else/"))))))

(ert-deftest agent-new-session-test-directory-must-exist ()
  "A directory that does not exist is refused and the old one kept."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (let ((agent-test-helper-check-directories t))
        (should-error (agent-new-session-set-directory "/no/such/directory")
                      :type 'user-error))
      (should (equal (plist-get agent--new-session-context :directory)
                     "~/repo/project/")))))

(ert-deftest agent-new-session-test-account-is-read-and-named ()
  "An account or pool is chosen from the backend's own, or given back."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session)
      (let (offered answer)
        (cl-letf (((symbol-function 'agent-account-selection-names)
                   (lambda (_) '("pool" "work")))
                  ((symbol-function 'agent-account-list)
                   (lambda (_) '(("work" . "~/h/"))))
                  ((symbol-function 'agent-account-directory-selection)
                   (lambda (&rest _) "pool"))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (setq offered (all-completions "" table))
                     answer)))
          (setq answer "work")
          (agent-test-helper-with-messages messages
            (call-interactively #'agent-new-session-set-account)
            (should (string-search " as work, chosen here" messages)))
          (should (equal offered
                         (list agent--new-session-own-account "pool" "work")))
          (should (equal (plist-get agent--new-session-context :selection)
                         "work"))
          (setq answer agent--new-session-own-account)
          (agent-test-helper-with-messages messages
            (call-interactively #'agent-new-session-set-account)
            (should (string-search " as pool" messages)))
          (should-not (plist-get agent--new-session-context :selection))
          (should-error (agent-new-session-set-account "nope")
                        :type 'user-error))))))

(ert-deftest agent-new-session-test-account-label ()
  "The label is the directory's rule, else the selection, else the default."
  (agent-new-session-test--with-backends
    (let ((context '(:backend one :directory "~/repo/project/" :selection nil))
          (accounts nil) (rule nil) (current nil))
      (cl-letf (((symbol-function 'agent-account-list) (lambda (_) accounts))
                ((symbol-function 'agent-account-directory-selection)
                 (lambda (&rest _) rule))
                ((symbol-function 'agent-account-current) (lambda (_) current))
                ((symbol-function 'agent-account-route)
                 (lambda (&rest _) (ert-fail "routed a pool for a label"))))
        (should-not (agent--new-session-account-label context))
        (setq accounts '(("work" . "~/h/")))
        (should (equal (agent--new-session-account-label context)
                       "the default account"))
        (setq current "personal")
        (should (equal (agent--new-session-account-label context) "personal"))
        (setq rule "pool")
        (should (equal (agent--new-session-account-label context) "pool"))
        (should (equal (agent--new-session-account-label
                        (plist-put (copy-sequence context) :selection "work"))
                       "work, chosen here"))))))

(ert-deftest agent-new-session-test-commands-need-the-compose-buffer ()
  "The three changes are refused in a buffer that writes no new session."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (should-error (agent-new-session-next-backend) :type 'user-error)
      (should-error (agent-new-session-set-directory "/tmp/") :type 'user-error)
      (should-error (agent-new-session-set-account nil) :type 'user-error)
      (should-error (agent-compose-send) :type 'user-error))))

(ert-deftest agent-new-session-test-draft-is-shown-again ()
  "Text left unsent is there the next time, with what it was written for."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (agent-new-session-test--write "half a thought")
      (agent-new-session-next-backend)
      (agent--compose-hide (current-buffer)))
    (let ((agent-new-session-backend 'one))
      (with-temp-buffer
        (agent-new-session)
        (should (equal (buffer-string) "half a thought"))
        (should (eq (plist-get agent--new-session-context :backend) 'two))
        (erase-buffer)
        (agent--compose-hide (current-buffer)))
      (with-temp-buffer
        (agent-new-session)
        (should (eq (plist-get agent--new-session-context :backend) 'one))))))

(ert-deftest agent-new-session-test-cancel-saves-the-text ()
  "Cancelling closes the buffer and leaves its text on the kill ring."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (let ((origin (current-buffer)))
        (switch-to-buffer origin)
        (agent-new-session-test--write "  not this time\n")
        (let ((compose (current-buffer)))
          (agent-compose-cancel)
          (should-not (buffer-live-p compose))
          (should (equal (car kill-ring) "not this time"))
          (should (eq (window-buffer) origin))
          (should-not agent-new-session-test--started))
        (agent-new-session)
        (agent-compose-cancel)
        (should (equal kill-ring '("not this time")))))))

;;;; Starting the session

(ert-deftest agent-new-session-test-starts-out-of-sight-with-the-prompt ()
  "The text is the first prompt, and the screen is as it was before."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (insert "some text the user is reading")
      (goto-char 6)
      (let ((origin (current-buffer)))
        (delete-other-windows)
        (switch-to-buffer origin)
        (let ((window (selected-window))
              (windows (window-list)))
          (agent-new-session-test--write "\n  fix the parser\n- and its tests\n\n")
          (let ((compose (current-buffer)))
            (agent-test-helper-with-messages messages
              (agent-compose-send)
              (should (string-search "Started " messages))
              (should (string-search " in ~/repo/project/" messages)))
            (should-not (buffer-live-p compose)))
          (pcase-let ((`(,buffer ,session ,options)
                       (agent-new-session-test--latest)))
            (should (equal (plist-get options :initial-prompt)
                           "fix the parser\n- and its tests"))
            (should (eq (agent-session-backend session) 'one))
            (should (equal (agent-session-directory session)
                           "~/repo/project/"))
            (should (equal (agent-session-instance session) "default"))
            (should-not (agent-session-account session))
            (should-not (get-buffer-window buffer t))
            (should-not (agent-session-snoozed-p buffer)))
          (should (eq (selected-window) window))
          (should (equal (window-list) windows))
          (should (eq (window-buffer window) origin))
          (should (eq (current-buffer) origin))
          (should (= (point) 6))
          (should (= (window-point window) 6)))))))

(ert-deftest agent-new-session-test-prefix-argument-shows-the-session ()
  "With a prefix argument the session is started with the prompt and shown."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (agent-new-session-test--write "look into it")
      (agent-test-helper-with-messages messages
        (agent-compose-send '(4))
        (should-not (string-search "Started " messages)))
      (pcase-let ((`(,buffer ,_session ,options)
                   (agent-new-session-test--latest)))
        (should (equal (plist-get options :initial-prompt) "look into it"))
        (should (eq (window-buffer) buffer))
        (should (buffer-local-value 'agent--first-prompt buffer)))
      (should-not (agent-new-session-test--compose-buffers)))))

(ert-deftest agent-new-session-test-empty-text-starts-a-shown-session ()
  "No text starts a session with no first prompt, which is shown."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (agent-new-session-test--write "  \n\t ")
      (agent-compose-send)
      (pcase-let ((`(,buffer ,_session ,options)
                   (agent-new-session-test--latest)))
        (should (plist-member options :initial-prompt))
        (should-not (plist-get options :initial-prompt))
        (should (eq (window-buffer) buffer))
        (should-not (buffer-local-value 'agent--first-prompt buffer)))
      (should-not (agent-new-session-test--compose-buffers)))))

(ert-deftest agent-new-session-test-second-session-takes-a-free-name ()
  "A second session in the directory is named new-1 and nothing is asked.
The first is the directory's default instance, which the fixture's
buffer name then records as \"default\"."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (dolist (_ '(1 2 3))
        (agent-new-session-test--write "go")
        (agent-compose-send))
      (should (equal (mapcar (lambda (entry)
                               (agent-session-instance (cadr entry)))
                             agent-new-session-test--started)
                     '("new-2" "new-1" "default"))))))

(ert-deftest agent-new-session-test-starts-from-the-writing-window ()
  "The session starts from the buffer the prompt was written from."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (let ((origin (current-buffer))
            from)
        (switch-to-buffer origin)
        (agent-new-session-test--write "go")
        (cl-letf (((symbol-function 'agent-start-session)
                   (lambda (&rest _)
                     (setq from (current-buffer))
                     (generate-new-buffer " *started*"))))
          (unwind-protect
              (agent-compose-send)
            (when-let* ((buffer (get-buffer " *started*")))
              (kill-buffer buffer))))
        (should (eq from origin))))))

(ert-deftest agent-new-session-test-chosen-account-and-pool-are-routed ()
  "A chosen account starts the session; a pool starts it under a member."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (cl-letf (((symbol-function 'agent-account-selection-names)
                 (lambda (_) '("pool" "work" "home")))
                ((symbol-function 'agent-account-list)
                 (lambda (_) '(("work" . "~/h/") ("home" . "~/h2/"))))
                ((symbol-function 'agent-account-pool-p)
                 (lambda (_ name) (equal name "pool")))
                ((symbol-function 'agent-account-route) (lambda (&rest _) "home"))
                ((symbol-function 'agent-account-home) (lambda (&rest _) "~/h/"))
                ((symbol-function 'agent-account-logged-in-p)
                 (lambda (&rest _) t))
                ((symbol-function 'agent-account-sync) #'ignore))
        (agent-new-session-test--write "go")
        (agent-new-session-set-account "work")
        (agent-compose-send)
        (should (equal (agent-session-account
                        (cadr (agent-new-session-test--latest)))
                       "work"))
        (agent-new-session-test--write "go")
        (agent-new-session-set-account "pool")
        (agent-compose-send)
        (should (equal (agent-session-account
                        (cadr (agent-new-session-test--latest)))
                       "home"))))))

(ert-deftest agent-new-session-test-no-choice-persists-no-account ()
  "With no account chosen, the directory's is taken and none is saved."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let (resolved)
        (cl-letf (((symbol-function 'agent-account-resolve)
                   (lambda (backend prompt-p directory)
                     (push (list backend prompt-p directory) resolved)
                     nil))
                  ((symbol-function 'agent-account-set)
                   (lambda (&rest _) (ert-fail "saved a selection"))))
          (agent-new-session-test--write "go")
          (agent-compose-send))
        (should resolved)
        (dolist (call resolved)
          (should (equal call '(one nil "~/repo/project/"))))))))

(ert-deftest agent-new-session-test-anger-lock-keeps-the-draft ()
  "While the anger lock is active nothing starts and the text stays."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (agent-new-session-test--write "do the thing")
      (let ((compose (current-buffer)))
        (agent-test-helper-with-anger-lock 600
          (let ((err (should-error (agent-compose-send) :type 'user-error)))
            (should (string-search "anger lock" (cadr err)))))
        (should-not agent-new-session-test--started)
        (should (buffer-live-p compose))
        (should (eq (window-buffer) compose))
        (should (equal (buffer-string) "do the thing"))
        (agent-test-helper-with-anger-lock 600
          (erase-buffer)
          (agent-compose-send))
        (should (= (length agent-new-session-test--started) 1))))))

(ert-deftest agent-new-session-test-failed-start-keeps-the-draft ()
  "A start that fails shows the buffer again, text and backend as they were."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (agent-new-session-test--write "do the thing")
      (agent-new-session-next-backend)
      (let ((compose (current-buffer))
            (agent-new-session-test--fail t))
        (should-error (agent-compose-send) :type 'user-error)
        (should (buffer-live-p compose))
        (should (eq (window-buffer) compose))
        (should (eq (current-buffer) compose))
        (should (equal (buffer-string) "do the thing"))
        (should (eq (plist-get agent--new-session-context :backend) 'two))
        (should-not agent-new-session-test--started)
        (setq agent-new-session-test--fail nil)
        (agent-compose-send)
        (should-not (buffer-live-p compose))
        (should (eq (agent-session-backend
                     (nth 1 (agent-new-session-test--latest)))
                    'two))))))

(ert-deftest agent-new-session-test-quit-during-start-keeps-the-draft ()
  "Quitting while the session starts shows the buffer again with its text."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (agent-new-session-test--write "do the thing")
      (let ((compose (current-buffer)))
        (cl-letf (((symbol-function 'agent-start-session)
                   (lambda (&rest _) (signal 'quit nil))))
          (should (eq (condition-case nil
                          (agent-compose-send)
                        (quit 'quit))
                      'quit)))
        (should (eq (window-buffer) compose))
        (should (equal (with-current-buffer compose (buffer-string))
                       "do the thing"))))))

;;;; The first prompt, until the session takes it

(defun agent-new-session-test--start-with (text)
  "Start a session out of sight with first prompt TEXT; return its buffer."
  (agent-new-session-test--write text)
  (agent-compose-send)
  (car (agent-new-session-test--latest)))

(ert-deftest agent-new-session-test-first-prompt-is-kept-until-the-turn ()
  "The prompt is kept with its context until an event shows it was taken."
  (agent-new-session-test--with-backends
    (dolist (event '(submit user-submit activity stop idle-prompt blocked))
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (let ((session (agent-new-session-test--start-with "go")))
          (should (equal (buffer-local-value 'agent--first-prompt session)
                         '(:backend one :directory "~/repo/project/"
                                    :selection nil :model nil
                                    :effort nil :text "go")))
          (agent-session-event session event)
          (should-not (buffer-local-value 'agent--first-prompt session))
          (agent-test-helper-with-messages messages
            (kill-buffer session)
            (should-not (string-search "first turn" messages)))
          (should-not (agent-new-session-test--compose-buffers)))))))

(ert-deftest agent-new-session-test-first-turn-reported-as-codex-does ()
  "The prompt counts as taken at the end of a turn whose start came too early.
Codex submits a first prompt while it starts the session, so its
`submit' comes before the prompt is kept and before the session's screen
is looked at, and it reports the end of the turn as `idle-prompt'."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let* ((start (symbol-function 'agent-new-session-test--start))
             (session
              (cl-letf (((symbol-function 'agent-new-session-test--start)
                         (lambda (session &rest options)
                           (let ((buffer (apply start session options)))
                             (agent-session-event buffer 'submit)
                             buffer))))
                (agent-new-session-test--start-with "go"))))
        (should (buffer-local-value 'agent--first-prompt session))
        (should (timerp (buffer-local-value 'agent--start-dialog-timer
                                            session)))
        (agent-session-event session 'idle-prompt)
        (should-not (buffer-local-value 'agent--first-prompt session))
        (should-not (buffer-local-value 'agent--start-dialog-timer session))
        (agent-test-helper-with-messages messages
          (kill-buffer session)
          (should-not (string-search "first turn" messages)))
        (should-not (agent-new-session-test--compose-buffers))))))

(ert-deftest agent-new-session-test-exit-request-keeps-the-first-prompt ()
  "A session asked to exit before its first turn still gives its prompt back."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((session (agent-new-session-test--start-with "go")))
        (agent-session-event session 'exit-request)
        (should (buffer-local-value 'agent--first-prompt session))
        (agent-test-helper-with-messages messages
          (kill-buffer session)
          (should (string-search "ended before its first turn" messages)))
        (with-current-buffer (get-buffer agent--new-session-buffer-name)
          (should (equal (buffer-string) "go")))))))

(ert-deftest agent-new-session-test-untaken-prompt-returns-to-a-buffer ()
  "A session killed before its first turn leaves its prompt in a buffer."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (let ((origin (current-buffer)))
        (switch-to-buffer origin)
        (agent-new-session)
        (agent-new-session-next-backend)
        (insert "look into\nthe failing job")
        (agent-compose-send)
        (let ((session (car (agent-new-session-test--latest)))
              (windows (window-list)))
          (agent-test-helper-with-messages messages
            (kill-buffer session)
            (should (string-search "ended before its first turn" messages))
            (should (string-search agent--new-session-buffer-name messages)))
          (should (equal (window-list) windows))
          (should (eq (window-buffer) origin))
          (let ((draft (get-buffer agent--new-session-buffer-name)))
            (should-not (get-buffer-window draft t))
            (with-current-buffer draft
              (should (equal (buffer-string) "look into\nthe failing job"))
              (should (equal agent--new-session-context
                             '(:backend two :directory "~/repo/project/"
                                        :selection nil :model nil
                                        :effort nil)))
              (should (eq agent--compose-send-function
                          #'agent--new-session-send)))))))))

(ert-deftest agent-new-session-test-untaken-prompt-spares-a-draft ()
  "A returned prompt goes to a second buffer when the first holds a draft."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((session (agent-new-session-test--start-with "the first")))
        (agent-new-session-test--write "the second, unsent")
        (agent--compose-hide (current-buffer))
        (agent-test-helper-with-messages messages
          (kill-buffer session)
          (should (string-search (concat agent--new-session-buffer-name "<2>")
                                 messages)))
        (should (equal (sort (mapcar (lambda (buffer)
                                       (with-current-buffer buffer
                                         (buffer-string)))
                                     (agent-new-session-test--compose-buffers))
                             #'string<)
                       '("the first" "the second, unsent")))))))

(ert-deftest agent-new-session-test-replaced-session-returns-no-prompt ()
  "A session another takes the place of gives no prompt back."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((session (agent-new-session-test--start-with "go")))
        (let ((agent-session-being-replaced t))
          (kill-buffer session))
        (should-not (agent-new-session-test--compose-buffers))))))

(ert-deftest agent-new-session-test-return-never-blocks-the-kill ()
  "An error while putting a prompt back is reported and the buffer dies."
  (agent-new-session-test--with-backends
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((session (agent-new-session-test--start-with "go")))
        (cl-letf (((symbol-function 'agent--new-session-draft)
                   (lambda (_) (error "No buffer for you"))))
          (agent-test-helper-with-messages messages
            (kill-buffer session)
            (should (string-search "could not be put back" messages))))
        (should-not (buffer-live-p session))))))

;;;; Pasting an image

(defconst agent-new-session-test--png
  (base64-decode-string
   (concat "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEUlEQVR4nGM4Y5yG"
           "FTEMLQkA+UZZQaNAEfcAAAAASUVORK5CYII="))
  "The bytes of a small PNG image.")

(defmacro agent-new-session-test--with-clipboard (contents &rest body)
  "Run BODY in a compose buffer, with a clipboard that holds CONTENTS.
CONTENTS is an alist of the types the clipboard offers, as symbols, and
the data it gives for each.  The image files BODY makes are deleted."
  (declare (indent 1) (debug t))
  `(let ((contents ,contents)
         (temporary-file-directory
          (file-name-as-directory (make-temp-file "agent-image-test-" t))))
     (unwind-protect
         (cl-letf (((symbol-function 'gui-get-selection)
                    (lambda (_selection type)
                      (if (eq type 'TARGETS)
                          (vconcat '(TARGETS) (mapcar #'car contents))
                        (alist-get type contents)))))
           (with-temp-buffer
             (agent-compose-mode)
             ,@body))
       (delete-directory temporary-file-directory t))))

(defun agent-new-session-test--file-bytes (file)
  "Return the contents of FILE as a string of bytes."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(ert-deftest agent-new-session-test-paste-keys-are-bound ()
  "Pasting in a compose buffer goes through the command that sees images."
  (with-temp-buffer
    (agent-new-session-mode)
    (should (eq (key-binding [remap yank]) 'agent-compose-yank))
    (should (eq (key-binding (kbd "s-y")) 'agent-compose-attach-image))))

(ert-deftest agent-new-session-test-paste-attaches-an-image ()
  "Pasting with an image alone in the clipboard saves it and names its file."
  (agent-new-session-test--with-clipboard
      `((image/png . ,agent-new-session-test--png)
        (image/tiff . "not read"))
    (insert "Look at")
    (let ((kill-ring (list "old text")))
      (agent-test-helper-with-messages messages
        (agent-compose-yank)
        (should (string-search "Attached the image" messages))))
    (let ((file (string-trim (string-remove-prefix "Look at" (buffer-string)))))
      (should (string-prefix-p "Look at /" (buffer-string)))
      (should (string-suffix-p ".png" file))
      (should (file-in-directory-p file temporary-file-directory))
      (should (equal (agent-new-session-test--file-bytes file)
                     agent-new-session-test--png))
      (should (equal (file-modes file) #o600)))))

(ert-deftest agent-new-session-test-file-name-is-set-off-from-the-text ()
  "The name of an attached file has a space on each side that has text."
  (agent-new-session-test--with-clipboard
      `((image/jpeg . "\xff\xd8\xff bytes"))
    (insert "beforeafter")
    (goto-char 7)
    (agent-compose-attach-image)
    (should (string-match-p "\\`before /.*\\.jpg after\\'" (buffer-string)))
    (erase-buffer)
    (agent-compose-attach-image)
    (should (string-match-p "\\`/.*\\.jpg\\'" (buffer-string)))))

(ert-deftest agent-new-session-test-paste-with-text-is-a-plain-paste ()
  "With text in the clipboard, alone or beside an image, pasting is `yank'."
  (dolist (contents `(((STRING . "words"))
                      ((STRING . "words")
                       (image/png . ,agent-new-session-test--png))
                      nil))
    (agent-new-session-test--with-clipboard contents
      (let ((kill-ring (list "killed text"))
            (interprogram-paste-function #'ignore))
        (setq kill-ring-yank-pointer kill-ring)
        (agent-compose-yank)
        (should (equal (buffer-string) "killed text"))
        (should (eq this-command 'yank))))))

(ert-deftest agent-new-session-test-attach-takes-the-image-beside-text ()
  "The attach command takes the image whatever else the clipboard holds."
  (agent-new-session-test--with-clipboard
      `((STRING . "words") (image/png . ,agent-new-session-test--png))
    (agent-compose-attach-image)
    (should (string-suffix-p ".png" (buffer-string)))))

(ert-deftest agent-new-session-test-attach-without-an-image-is-refused ()
  "The attach command says so when the clipboard holds no image, or an empty one."
  (dolist (contents '(((STRING . "words")) ((image/png . "")) nil))
    (agent-new-session-test--with-clipboard contents
      (should (equal (cadr (should-error (agent-compose-attach-image)
                                         :type 'user-error))
                     "The clipboard holds no image"))
      (should (equal (buffer-string) ""))
      (should-not (directory-files temporary-file-directory nil
                                   "\\`agent-image-")))))

(ert-deftest agent-new-session-test-other-image-is-converted-to-png ()
  "An image that is neither PNG nor JPEG is converted, and only the PNG stays."
  (agent-new-session-test--with-clipboard '((image/tiff . "II*\0 bytes"))
    (let (ran)
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (program &rest _) (concat "/bin/" program)))
                ((symbol-function 'call-process)
                 (lambda (program _infile _destination _display &rest arguments)
                   (setq ran (cons program arguments))
                   (should (equal (agent-new-session-test--file-bytes
                                   (nth 3 arguments))
                                  "II*\0 bytes"))
                   0)))
        (agent-compose-yank))
      (let ((file (buffer-string)))
        (should (string-suffix-p ".png" file))
        (should (equal (seq-take ran 4) '("/bin/sips" "-s" "format" "png")))
        (should (string-suffix-p ".tiff" (nth 4 ran)))
        (should (equal (seq-drop ran 5) (list "--out" file)))
        (should (equal (directory-files temporary-file-directory nil
                                        "\\`agent-image-")
                       (list (file-name-nondirectory file))))))))

(ert-deftest agent-new-session-test-failed-conversion-leaves-nothing ()
  "A conversion that fails, or has no program, is an error and leaves no file."
  (dolist (case '((found . "Could not convert the image in the clipboard to PNG")
                  (missing . "No `sips' to convert the clipboard's TIFF image")))
    (agent-new-session-test--with-clipboard '((image/tiff . "II*\0 bytes"))
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (program &rest _)
                   (and (eq (car case) 'found) (concat "/bin/" program))))
                ((symbol-function 'call-process) (lambda (&rest _) 1)))
        (should (equal (cadr (should-error (agent-compose-attach-image)
                                           :type 'user-error))
                       (format-message (cdr case)))))
      (should (equal (buffer-string) ""))
      (should-not (directory-files temporary-file-directory nil
                                   "\\`agent-image-")))))

(ert-deftest agent-new-session-test-real-conversion-gives-a-png ()
  "On a Mac the image is converted for real, and the result is a PNG."
  (skip-unless (executable-find "sips"))
  (let* ((temporary-file-directory
          (file-name-as-directory (make-temp-file "agent-image-test-" t)))
         (png (agent--save-image agent-new-session-test--png ".png"))
         (tiff (make-temp-file "agent-image-" nil ".tiff")))
    (unwind-protect
        (progn
          (should (eq 0 (call-process "sips" nil nil nil "-s" "format" "tiff"
                                      png "--out" tiff)))
          (let ((converted (agent--session-image tiff)))
            (should-not (file-exists-p tiff))
            (should (equal (file-modes converted) #o600))
            (should (string-prefix-p
                     "\x89PNG"
                     (agent-new-session-test--file-bytes converted)))))
      (delete-directory temporary-file-directory t))))

;;;; Out of sight

(ert-deftest agent-new-session-test-out-of-sight-asks-nothing ()
  "The helper binds the variable that forbids questions, and returns."
  (should (equal (agent--call-out-of-sight
                  (lambda (a b) (list agent-inhibit-prompts a b)) 1 2)
                 '(t 1 2))))

(ert-deftest agent-new-session-test-task-sessions-start-the-same-way ()
  "A session started for a task goes through the same helper."
  (let (called)
    (cl-letf (((symbol-function 'agent--call-out-of-sight)
               (lambda (function &rest arguments)
                 (setq called (cons function arguments))
                 'buffer)))
      (should (eq (agent-auto--start-out-of-sight 'session "name" :a 1)
                  'buffer))
      (should (equal called
                     '(agent--start-named-session session "name" :a 1))))))

(provide 'agent-new-session-test)

;;; agent-new-session-test.el ends here
