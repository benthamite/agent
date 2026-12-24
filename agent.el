;;; agent.el --- Shared extensions for AI coding CLI tools -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; Author: Pablo Stafforini
;; URL: https://github.com/benthamite/agent
;; Version: 0.1
;; Package-Requires: ((emacs "30.0") (transient "0.9") (consult "1.0") (agent-transcript "0.1.0") (emacs-mobile-bridge "0.1") (claude-code "0.1") (codex "0.1"))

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

;; Shared abstractions for AI coding CLI tool extensions.
;; Provides backend-agnostic session management, notifications, and
;; terminal integration for packages like `agent-claude' and
;; `agent-codex'.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'eieio)
(require 'iso8601)
(require 'json)
(require 'subr-x)
(eval-and-compile (require 'transient))
(require 'agent-account)
(require 'agent-usage)
(require 'agent-project)

;;;; Split-module autoloads

(autoload 'agent-capture-prompt "agent-capture" nil t)
(autoload 'agent-insert-captured-prompt "agent-capture" nil t)
(autoload 'agent-act-on-slack-message "agent-slack" nil t)
(autoload 'agent-act-on-forge-notification "agent-forge" nil t)
(autoload 'agent-act-on-email "agent-mu4e" nil t)
(autoload 'agent-act-on-telegram-message "agent-telega" nil t)
(autoload 'agent-act-on-linear-issue "agent-org-linear" nil t)
(autoload 'agent-setup-snippet-keys "agent-snippet" nil t)
(autoload 'agent-report "agent-report" nil t)
(autoload 'agent-dashboard "agent-dashboard" nil t)
(autoload 'agent-setup "agent-setup" nil t)
(autoload 'agent-slack-context "agent-slack")
(autoload 'agent-slack-resume-context "agent-slack")
(autoload 'agent-forge-context "agent-forge")
(autoload 'agent-mu4e-context "agent-mu4e")
(autoload 'agent-telega-context "agent-telega")
(autoload 'agent-todo-context "agent-todo")
(autoload 'agent-todo-chosen-backend "agent-todo")
(autoload 'agent-org-linear-context "agent-org-linear")
(autoload 'agent-org-linear-origin "agent-org-linear")
(autoload 'agent-slack-origin "agent-slack")
(autoload 'agent-mu4e-origin "agent-mu4e")

;;;; Custom group

(defgroup agent ()
  "Shared extensions for AI coding CLI tools."
  :group 'tools)

(defcustom agent-before-exit-functions nil
  "Abnormal hook run before `agent-exit' exits a session.
Each function is called with two arguments: the resolved BACKEND
symbol and the session BUFFER.  If any function returns nil, the
exit is aborted."
  :type 'hook
  :group 'agent)

(defcustom agent-before-exit-skill-name nil
  "Skill name to submit before exiting matching AI sessions.
When nil or empty, `agent-run-skill-before-exit' does nothing.  This is the
single-skill fallback used when `agent-before-exit-skill-names' is nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :group 'agent)

(defcustom agent-before-exit-skill-names nil
  "Ordered skills to submit before exiting matching AI sessions.
Each entry is either a skill-name string, or a list whose car is the skill
name and whose cdr is a plist accepting `:directories' (a list of directories
that restrict where the skill runs, overriding
`agent-before-exit-skill-directories') and `:args' (a string appended to the
submitted command).  An entry with `:receipt' non-nil must write a JSON result
to the path supplied through `--receipt-file'.  Its `status' must be `success',
`no-op', `held', or `failure'.  `success' and `no-op' advance the chain.
`held' means the skill finished its work but needs the user: the chain stops
without a warning, the session stays open awaiting input, and the receipt's
`message' is shown.  `failure', a missing receipt, or an invalid one stops the
chain with a warning.  After `held' or `failure', the next `agent-exit' starts
the chain again from its first entry.

Skills are submitted in order, each after the previous one finishes, and the
session exits after the last.  When nil, `agent-before-exit-skill-name' is used
as a single-skill fallback."
  :type '(repeat sexp)
  :group 'agent)

(defcustom agent-before-exit-skill-directories nil
  "Directories whose sessions should run the before-exit skills.
When nil, run a configured skill before exiting every session.  An entry in
`agent-before-exit-skill-names' may override this with its own `:directories'."
  :type '(repeat directory)
  :group 'agent)

(defvar agent-before-exit-step-functions nil
  "Abnormal hook supplying the steps `agent-exit' runs before its skills.
Each function is called with the session buffer when the before-exit
chain starts, and returns nil, for no step, or a step: a plist.  `:name'
is a string naming the step in messages.  `:prompt' is the text
submitted to the session, as it stands.  `:done-p', when given, is a
function of the session buffer returning non-nil once the step has left
what it was asked for, such as a file it was to write.  `:finish', when
given, is a function of the session buffer called once, when the turn
the prompt started has ended.

The steps run first, in the order of the hook, each as a turn of its
own, and the skills of `agent-before-exit-skill-names' follow.  A step
never stops the chain: when its turn has ended, `:finish' is called and
the chain goes on, whatever the turn did and whatever `:finish' returns
or signals.  A turn that ended without `:done-p' holding is waited for
only while the backend still shows the session working, or reports
background work the turn left running, as for a skill that has not
written its receipt.  A function that signals an error gives no step.")

(defvar agent-before-exit-stopped-functions nil
  "Abnormal hook run when a before-exit chain stops short of the exit.
Each function is called with the session buffer and a string saying why,
when a skill of the chain held the exit for the user, or its receipt was
missing, invalid or a failure.  The chain has been reset by then and the
session stays open, so a module that had a session exited for the user
learns here that it was not.  The hook is not run for a chain the user
cancels by submitting a prompt.")

(defcustom agent-before-exit-timeout 600
  "Seconds between checks on an unfinished before-exit skill.
The watchdog restarts whenever the chain advances to another skill.
Each time the current skill runs this long without finishing, the
watchdog checks whether its stop event was lost, and advances the chain
if so; see `agent--before-exit-timeout'.  Otherwise it warns and keeps
the exit request armed, so that the session closes when the skill
eventually finishes."
  :type 'number
  :group 'agent)

(defvar-local agent--before-exit nil
  "State of the before-exit skill chain in this session buffer.
Nil when no chain has started.  Otherwise a plist with keys
`:queue' (entries not yet submitted: the steps of
`agent-before-exit-step-functions', each a cons of `:step' and its
plist, then the skill entries), `:state'
\\(`waiting-for-idle', `running', or `closing'), `:started-at'
\\(`float-time' when the chain started), and `:timer' (the watchdog
timer, or nil).  `:current-entry' names the running entry,
and `:receipt-file' is its expected closeout receipt, or nil for
an ungated entry.  `:last-completion' records the last accepted
`stop' or `idle-prompt' event so their duplicate pair advances the
chain only once.  `:hold' is the token of the command the chain last
submitted, and `:held' is non-nil while that command waits for the
anger lock; see `agent--before-exit-submit'.  Only
`agent--before-exit-transition' may set this variable, and the
functions that cancel the chain for the user or settle a held-back
command.")

;;;; Backend registry

(cl-defstruct (agent-backend
               (:constructor agent-backend--create)
               (:copier nil))
  "Static description of one registered AI agent backend."
  name label icon program
  buffer-p find-all-buffers find-buffers-for-dir
  start-session ambient-directory session-identity restart-options resume
  send-string send-return submit
  waiting-p busy-p background-tasks-p status-unknown-p display-name-suffix
  notify
  account-env-var accounts account-file shared-config-items canonical-home
  account-init credential-file login-args usage-fetch
  ;; `exec-prompt' is unused since batch TODOs were removed; it keeps its
  ;; place so the slots after it stay where a reloading Emacs expects them.
  run-prompt exec-prompt skill-roots skill-command-prefix
  session-headers session-prompt prepare-fork
  sync-theme
  before-exit-ready-to-close-p before-kill-check idle-p reported-idle-p
  session-history screen-state
  ;; New slots go last: a running Emacs that reloads this file keeps its
  ;; registered backends, and earlier slots must stay where they were.
  icon-svg interrupt turn-end-background-p step-effort resumable-p
  models efforts start-defaults)

(defvar agent-backends nil
  "Alist of registered AI backends.
Each entry is (NAME . STRUCT) where NAME is the backend symbol
and STRUCT is an `agent-backend'.")

(defvar-local agent--backend nil
  "Cached backend symbol for this buffer.")

(defconst agent--required-backend-keys
  '(:buffer-p :find-all-buffers :start-session)
  "Backend slots required by the shared session layer.")

(defconst agent--backend-slot-names
  (mapcar #'car (cdr (cl-struct-slot-info 'agent-backend)))
  "Slot names accepted by `agent-register-backend'.")

(defun agent-register-backend (name &rest slots)
  "Register NAME as an AI agent backend built from SLOTS.
SLOTS is a keyword-value list whose keywords match `agent-backend'
slot names, e.g. (:buffer-p #\\='fn :label \"Codex\").  Signal an
error when SLOTS contains an unknown keyword or lacks a key in
`agent--required-backend-keys'.

Backends whose sessions carry launch state beyond the
`agent-session' identity provide the optional `:restart-options'
key: a function called with the session buffer before
`agent-restart' kills it, returning a plist of extra keyword
options passed through to `agent-start-session' when the session
is resumed.

Backends that support the unified session commands provide the
optional capability keys `:resume' (resume a past session, called
with a prefix argument), `:session-headers' (return a hash table of
session id to a header plist with `:session-id', `:forked-from' and
`:timestamp', called with a session buffer and an optional session id
whose descendants are the only ones the caller needs),
`:session-prompt' (enrich one header with `:first-prompt'),
`:prepare-fork' (prepare a fork of a session recorded under one
directory to run in another), and `:session-history' (read a bounded
stretch of a session's past conversation, called with a session buffer,
a byte limit, and optional BEFORE and AFTER byte offsets, returning nil
when the session has no transcript yet, a plist with only `:lost', the
reason, when it has one that cannot be found, else a plist as
`agent-util-jsonl-history' documents), and `:screen-state'
(read what a session's screen shows that its transcript cannot, called
with the screen's text, returning a plist as
`agent-claude-cli-screen-state' documents).  A backend that omits a key
does not support the commands that dispatch on it.

The optional `:resumable-p' key is a function called with a session id
and the account it would be resumed under, which may be nil.  It
returns non-nil when the backend holds a conversation to resume under
that id.  A session closed before its first message has an id but no
transcript, and resuming it only starts a CLI that exits with an error.
Without the key every id is taken to be resumable.

The optional `:icon-svg' key is the SVG source of the backend's icon,
for displays outside Emacs such as the phone page of `agent-remote'.

The optional `:interrupt' key is a function of a session buffer that
interrupts the session's running turn as escape typed in Emacs would,
so the session notices the interruption.  Without it, an interrupt
from outside Emacs is a raw escape sent to the session's terminal.

The optional `:ambient-directory' key is a function of no arguments
returning the directory a session started from the current buffer
would run in when no directory is given.  `agent-start-session' uses
it to know a session's directory before resolving its account, so
`agent-account-directory-rules' can apply.

The optional `:idle-p' key is a function of a session buffer returning
non-nil when the session's own display shows it idle.  The optional
`:reported-idle-p' key is a function of a session buffer returning
non-nil when a source independent of that display reports the session
idle, with nothing left for the user to answer.  A running before-exit
chain whose stop event was lost advances only when both agree; see
`agent--before-exit-timeout'.

The optional `:turn-end-background-p' key is a function of a session
buffer returning non-nil when the turn that just ended left background
work running, such as a subagent or a background shell.  It is read the
moment a stop event arrives, so it must not depend on a source that
lags that event.  A before-exit skill that ends its turn this way has
not finished, so its missing receipt is not yet a failure; see
`agent--before-exit-accept-receipt-p'.

The optional `:step-effort' key is a function of a session buffer and
a nonzero integer DELTA that moves the session's reasoning effort DELTA
levels up, or down when DELTA is negative, stopping at the highest or
lowest level.  `agent-effort-increase' and `agent-effort-decrease'
dispatch on it.

A backend whose sessions can be given a model and a reasoning effort as
they start provides the optional keys `:models' and `:efforts', and its
`:start-session' function then takes the keys `:model' and `:effort',
each a string, and `:fast', the symbol `on' or `off', or nil for the
fast mode the backend is set up to use.  `:models' is a function of no argument that returns the
names of the models to offer, and `:efforts' a function of a model's
name, or nil for the model a session gets when none is named, that
returns that model's effort levels, lowest first.  The compose buffer of
`agent-new-session' offers them.

The optional `:start-defaults' key says what such a session gets when it
is not given a model or an effort.  It is a function of an account's
name, which may be nil, a directory, and the name of the model the
session is given, or nil for none.  It returns a plist of `:model' and
`:effort', each a string, or nil where the backend cannot tell.  The
compose buffer of `agent-new-session' shows them.

Multi-account backends provide the optional account keys read by
`agent-account': `:account-env-var' (environment variable naming
the account config home), `:accounts' (alist of (NAME . HOME) or
(NAME :home HOME :pool POOL ...) entries),
`:account-file' (file persisting the current account name),
`:shared-config-items' (items symlinked from the canonical home
into each account home), `:canonical-home' (the backend's default
config directory), `:account-init' (function called with the
account name after syncing), `:credential-file' (account-local
credentials file inside the account home, used to detect
logged-out accounts), `:login-args' (arguments appended to
`:program' to run the backend's login flow; see
`agent-account-login'), and `:usage-fetch' (function called with
an account name and a callback that receives a normalized usage
plist or a failure from `agent-usage-failure'; see `agent-usage').
The `:accounts', `:account-file', `:shared-config-items',
`:canonical-home', `:credential-file', and `:login-args' values
may each be a literal value, a function returning one, or a symbol
naming a variable, resolved at read time by
`agent-account--backend-value'."
  (agent--validate-backend name slots)
  (setf (alist-get name agent-backends)
        (apply #'agent-backend--create :name name slots)))

(defun agent--validate-backend (name plist)
  "Signal an error if backend NAME's PLIST is invalid.
PLIST must contain only keywords naming `agent-backend' slots and
must include every key in `agent--required-backend-keys'."
  (let ((rest plist))
    (while rest
      (let ((key (car rest)))
        (unless (and (keywordp key)
                     (memq (intern (substring (symbol-name key) 1))
                           agent--backend-slot-names))
          (error "AI backend `%s' has unknown slot keyword `%S'" name key))
        (setq rest (cddr rest)))))
  (dolist (key agent--required-backend-keys)
    (unless (plist-get plist key)
      (error "AI backend `%s' is missing required key `%s'" name key))))

(defun agent-backend (name)
  "Return the registered `agent-backend' struct for NAME, or nil."
  (alist-get name agent-backends))

(defun agent--detect-backend (&optional buffer)
  "Detect which AI backend BUFFER belongs to.
Try each registered backend's buffer predicate.  Return the
backend name symbol or nil."
  (let ((buf (or buffer (current-buffer))))
    (or (buffer-local-value 'agent--backend buf)
        (let ((found (cl-find-if
                      (lambda (entry)
                        (funcall (agent-backend-buffer-p (cdr entry)) buf))
                      agent-backends)))
          (when found
            (with-current-buffer buf
              (setq agent--backend (car found)))
            (car found))))))

(defun agent-backend-icon-string (backend &optional face)
  "Return the icon string for the backend named BACKEND.
BACKEND is a backend name symbol.  FACE is passed to the icon
function to control the rendering color; see `agent-svg-icon'.
The icon slot can be a string or a function; if a function, it is
called with FACE to produce the icon."
  (let ((icon (when-let* ((struct (agent-backend backend)))
                (agent-backend-icon struct))))
    (if (functionp icon) (funcall icon face) (or icon ""))))

(defun agent-svg-icon (svg-data &optional face)
  "Return a propertized string displaying SVG-DATA as an inline icon.
FACE determines the color and height; it defaults to `default'.
The SVG should use \"currentColor\" for fill or stroke attributes,
which this function replaces with the foreground color of FACE.
For mode-line display, pass `mode-line-active' (not `mode-line',
whose foreground may not match the active mode-line in Emacs 29+).
Falls back to an empty string when SVG support is unavailable."
  (if (not (image-type-available-p 'svg))
      ""
    (let* ((face (or face 'default))
           (fg (face-foreground face nil t))
           (h (window-font-height nil face))
           (colored (replace-regexp-in-string "currentColor" (or fg "#000") svg-data t t))
           (img (create-image colored 'svg t :height h :ascent 'center)))
      (propertize " " 'display img 'rear-nonsticky '(display)))))

(defun agent--find-all-buffers ()
  "Return all active AI session buffers across all backends."
  (let (result)
    (dolist (entry agent-backends)
      (let ((bufs (funcall (agent-backend-find-all-buffers (cdr entry)))))
        (setq result (nconc result bufs))))
    result))

(defun agent--session-name (buffer-name)
  "Extract the project name from BUFFER-NAME.
Given \"*claude:~/path/to/project/:default*\" or
\"*codex:~/path/to/project/:default*\", return \"project\"."
  (if-let* ((directory (agent--session-directory-from-buffer-name buffer-name))
            (name (file-name-nondirectory
                   (directory-file-name directory)))
            ((not (string-empty-p name))))
      name
    buffer-name))

(defun agent--session-directory-from-buffer-name (buffer-name)
  "Return the directory encoded in AI session BUFFER-NAME."
  (when-let* ((payload (agent--session-buffer-payload buffer-name)))
    (let ((separator (agent--buffer-name-instance-separator payload)))
      (if separator
          (substring payload 0 separator)
        payload))))

(defun agent--session-instance-from-buffer-name (buffer-name)
  "Return the instance name encoded in AI session BUFFER-NAME, or nil."
  (when-let* ((payload (agent--session-buffer-payload buffer-name))
              (separator (agent--buffer-name-instance-separator payload)))
    (substring payload (1+ separator))))

(defun agent--session-buffer-payload (buffer-name)
  "Return the payload encoded in AI session BUFFER-NAME."
  (when (and (stringp buffer-name)
             (string-match "\\`\\*[^:]+:\\(.+\\)\\*\\'" buffer-name))
    (match-string 1 buffer-name)))

(defun agent--buffer-name-instance-separator (payload)
  "Return the instance separator position in session buffer PAYLOAD."
  (let ((search-end (length payload))
        separator)
    (while (and (not separator)
                (setq separator (cl-position ?: payload
                                             :from-end t
                                             :end search-end)))
      (let ((suffix (substring payload (1+ separator))))
        (when (or (string-empty-p suffix)
                  (string-match-p "[/\\\\]" suffix))
          (setq search-end separator
                separator nil))))
    separator))

;;;; Session identity

(cl-defstruct (agent-session (:constructor agent-session-create) (:copier nil))
  "Canonical identity of one AI agent session."
  (backend nil :documentation "Backend symbol: `claude-code' or `codex'.")
  (account nil :documentation "Account name string, or nil for default.")
  (directory nil :documentation "Abbreviated absolute project directory,
with a trailing slash.")
  (instance nil :documentation "Instance name string, or nil for default.")
  (id nil :documentation "CLI session id string, or nil until known.
It records an id and never selects a conversation: to resume one, pass
`:resume-id' to `agent-start-session', which refuses a set id without it."))

(defvar agent-start-settings nil
  "Settings for the new sessions started while this is bound, or nil.
A plist of `:model', `:effort' and `:fast' as a backend's
`:start-session' function takes them.  A caller of a command that starts
a session, such as `agent-act-on-tasks', binds it to give that session
settings of its own.  A setting the start itself names comes first, and a
resumed session keeps the settings it has.")

(cl-defun agent-start-session (session &rest options
                                       &key initial-prompt resume-id
                                       &allow-other-keys)
  "Start SESSION through its backend's `start-session' function.
SESSION is an `agent-session' whose backend, account, directory, and
instance slots parameterize the new session; nil slots fall back to
the backend's ambient defaults.  The id slot does not select a
conversation, so a SESSION carrying an id without RESUME-ID signals a
`user-error': pass RESUME-ID to resume, and leave the slot nil to start
fresh.  A nil directory slot is filled first
from the backend's `:ambient-directory' function, when it has one, and
a nil account slot is then filled from `agent-account-resolve' for
that directory, so `agent-account-directory-rules' apply and the
recorded identity always matches the environment the backend spawns
with (still nil when the backend has no accounts configured).
INITIAL-PROMPT is submitted as the first user message; until the
session's first turn begins, its screen is looked at for a dialog that
holds the prompt back, see `agent--watch-start-dialog'.  RESUME-ID
resumes that session id instead of starting fresh; a non-fork
RESUME-ID also seeds the session's `id' slot, because that identity is
already known, while a fork acquires a fresh id that only the backend
can report.  Remaining OPTIONS are passed through to the backend,
which may support extras such as `:fork' (both backends) or
`:terminal-backend' \(Codex).  When SESSION carries an account,
defensively sync its config home with `agent-account-sync' and bind
`agent-account--starting' around the backend call so
`process-environment' hooks see the account at spawn time.  Signal a
`user-error' before spawning anything when the account is logged out
per `agent-account-logged-in-p', since the backend would only produce
authentication failures.  Signal a `user-error' too when SESSION names
an instance that a live session in the same directory already holds:
the backend would hand back that session's buffer, still running its
own conversation, and SESSION would overwrite its identity.  Signal one
also when the directory does not exist, before any buffer is made: the
backend would leave a session buffer with no process behind.

This is the entry point for starting sessions from Lisp.  Nothing here
prompts for an account.  The one question left is the instance name of a
second session in a directory, asked by `agent--read-instance-name' when
SESSION names none, where an empty answer takes a free \"new-N\" name;
with `agent-inhibit-prompts' bound, or when the session will be named
from its summary, that name is taken without asking.
Return the new session buffer."
  (when (and (agent-session-id session) (not resume-id))
    (user-error "Session id `%s' would start a fresh session; pass :resume-id to resume it"
                (agent-session-id session)))
  (let* ((backend (agent-session-backend session))
         (directory (or (agent-session-directory session)
                        (setf (agent-session-directory session)
                              (agent--ambient-directory backend))))
         (account (or (agent-session-account session)
                      (setf (agent-session-account session)
                            (agent-account-resolve backend nil directory)))))
    (agent--check-start-directory directory)
    (when-let* ((instance (agent-session-instance session))
                ((stringp directory))
                (holder (assoc instance
                               (agent--instance-holders backend directory))))
      (user-error "Instance `%s' in %s is already taken by %s"
                  instance directory (buffer-name (cdr holder))))
    (let ((typed (unless (agent-session-instance session)
                   (agent--read-typed-instance-name session))))
      (agent-check-session-start backend account)
      (when (and resume-id (not (plist-get options :fork)))
        (setf (agent-session-id session) resume-id))
      (when account
        (agent-account-sync backend account))
      (let ((agent-account--starting (and account (cons backend account)))
            ;; The first value of a key is the one that counts.
            (options (if resume-id options (append options agent-start-settings)))
            ;; A timer can start another session while this one starts.
            (agent-start-settings nil))
        (agent--watch-start-dialog
         (agent--captured-prompts-follow
          (agent--mark-named
           (apply (agent-backend-start-session (agent-backend backend))
                  session options)
           typed))
         initial-prompt)))))

(defun agent--check-start-directory (directory)
  "Signal a `user-error' when DIRECTORY is a string naming no directory."
  (when (and (stringp directory) (not (file-directory-p directory)))
    (user-error "Directory %s does not exist" directory)))

(defvar agent-start-dialog-interval 10
  "Seconds between looks at a new session's screen for a dialog.
See `agent--watch-start-dialog'.")

(defvar agent-start-dialog-owner-functions nil
  "Abnormal hook telling whether a module looks after a session's dialogs.
Each function is called with a session buffer that is being watched by
`agent--watch-start-dialog'.  When one returns non-nil, the session is
left to it and its screen is no longer looked at.")

(defvar-local agent--start-dialog-timer nil
  "Timer looking at this session's screen for a dialog, or nil.
Set by `agent--watch-start-dialog' until the session's first turn
begins.")

(defun agent--watch-start-dialog (buffer brief)
  "Look at the screen of session BUFFER for a dialog until its first turn.
Only a session started with BRIEF, its first prompt, non-nil is looked
at.  A dialog a session opens before its first turn, as Claude Code's
question whether to trust a directory it has not seen, comes with no
event: the brief waits behind it and nothing reports the wait.  So the
screen is looked at every `agent-start-dialog-interval' seconds until
an event shows that the first turn began or ended, see
`agent--first-turn-events', or the buffer is killed; see
`agent--check-start-dialog'.  Return BUFFER."
  (when (and brief (bufferp buffer) (buffer-live-p buffer))
    (agent--stop-start-dialog-watch buffer)
    (with-current-buffer buffer
      (setq agent--start-dialog-timer
            (run-with-timer agent-start-dialog-interval
                            agent-start-dialog-interval
                            #'agent--check-start-dialog buffer))
      (add-hook 'kill-buffer-hook #'agent--stop-start-dialog-watch-current
                nil t)))
  buffer)

(defun agent--check-start-dialog (buffer)
  "Say once that session BUFFER, before its first turn, shows a dialog.
Only a session whose screen `agent--watch-start-dialog' still looks at
is looked at.  A session that a function of
`agent-start-dialog-owner-functions' looks after is left to it.  One
that shows a dialog is said in the echo area, since somebody has to
answer it, and leaves any snooze it is in: no turn of the user's has
begun in it, so nobody is watching it, and the dialog needs him at its
terminal.  The screen is then no longer looked at.  Being run from a
timer, this never signals."
  (condition-case err
      (when (and (buffer-live-p buffer)
                 (buffer-local-value 'agent--start-dialog-timer buffer))
        (cond
         ((run-hook-with-args-until-success
           'agent-start-dialog-owner-functions buffer)
          (agent--stop-start-dialog-watch buffer))
         ((agent-session-dialog-p buffer)
          (agent--stop-start-dialog-watch buffer)
          (message "agent: %s waits at a dialog that needs an answer"
                   (buffer-name buffer))
          (when (agent-session-snoozed-p buffer)
            (agent--set-snoozed buffer nil)))))
    (error (message "agent: looking at a session's screen: %s"
                    (error-message-string err)))))

(defun agent--stop-start-dialog-watch (buffer)
  "Stop looking at the screen of session BUFFER for a dialog."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (timerp agent--start-dialog-timer)
        (cancel-timer agent--start-dialog-timer))
      (setq agent--start-dialog-timer nil)
      (remove-hook 'kill-buffer-hook #'agent--stop-start-dialog-watch-current
                   t))))

(defun agent--stop-start-dialog-watch-current ()
  "Stop looking at the current session's screen for a dialog."
  (agent--stop-start-dialog-watch (current-buffer)))

(defun agent--read-typed-instance-name (session)
  "Set SESSION's instance from `agent--read-instance-name'.
Return non-nil when the user typed a name rather than taking the
\"new-N\" name offered."
  (let* ((backend (agent-session-backend session))
         (directory (agent-session-directory session))
         (offered (and (stringp directory)
                       (agent--free-instance-name backend directory "new")))
         (name (agent--read-instance-name backend directory)))
    (setf (agent-session-instance session) name)
    (and name (not (equal name offered)))))

(defun agent--mark-named (buffer named)
  "Record on session BUFFER that its name was chosen for it, when NAMED.
NAMED is a value of the variable `agent--named'.  Return BUFFER."
  (when named
    (with-current-buffer buffer
      (setq agent--named named))
    (agent--refresh-display-names))
  buffer)

(defun agent--read-instance-name (backend directory)
  "Read the instance name of a new BACKEND session in DIRECTORY.
Return nil, the default instance, without asking when DIRECTORY is not
a string or no BACKEND session runs there.  Otherwise offer the first
free \"new-N\" name, which an empty answer takes, so a session can
start without the user thinking of a name.  With `agent-inhibit-prompts'
non-nil, or when the session will be named from its summary, return that
name without asking."
  (when-let* (((stringp directory))
              (default (agent--free-instance-name backend directory "new")))
    (let ((name (if (or agent-inhibit-prompts
                        (agent--names-from-summary-p))
                    default
                  (string-trim
                   (read-string
                    (format-prompt "Name for the new session in %s" default
                                   (abbreviate-file-name directory))
                    nil nil default)))))
      (agent--check-instance-name
       backend directory (if (string-empty-p name) default name)))))

(defcustom agent-name-sessions-from-summary t
  "Whether a session is named after what it is about, without asking.
When non-nil, starting a second session in a directory no longer asks
for a name: the session takes the first free \"new-N\" name, and is
renamed once `agent-session-name-functions' can tell what it is about.
The first session in a directory, and a resumed or branched one, is
renamed in the same way.  A session is renamed once for each
conversation.  One started for a task has the task's name until then.
One whose name was chosen for it, by you or by the Lisp code that
started it, keeps that name.

While `agent-session-name-functions' is empty nothing can name a
session, so the name is asked for as if this option were nil.  The
`agent-log' package adds a function there."
  :type 'boolean
  :group 'agent)

(defcustom agent-session-name-functions nil
  "Abnormal hook supplying a name for a live session buffer.
Each function is called with the session buffer and returns a short name
for what the session is about, such as \"parser-unicode-fix\", or nil
while it has none.  The first non-nil answer is the one used.  See
`agent-name-sessions-from-summary'.

`agent-name-sessions' runs this hook.  An integration that adds a
function here calls that function when it has new names to give."
  :type 'hook
  :group 'agent)

(defun agent--names-from-summary-p ()
  "Return non-nil when sessions get their names from their summaries.
See `agent-name-sessions-from-summary'."
  (and agent-name-sessions-from-summary agent-session-name-functions))

(defun agent--check-instance-name (backend directory name &optional buffer)
  "Return NAME if it can name a BACKEND session in DIRECTORY.
Signal a `user-error' when NAME is empty, contains a character that
would break parsing it back out of the session's buffer name, or is
held by a live BACKEND session in DIRECTORY other than BUFFER."
  (when (string-empty-p name)
    (user-error "Session name cannot be empty"))
  (when (string-match-p "[:*/\\\n]" name)
    (user-error "Session name cannot contain `:', `*', `/', `\\' or newlines"))
  (when-let* ((holder (assoc name (agent--instance-holders backend directory)))
              ((not (eq (cdr holder) buffer))))
    (user-error "Session name `%s' in %s is already taken by %s"
                name directory (buffer-name (cdr holder))))
  name)

(defun agent--ambient-directory (backend)
  "Return the directory a new BACKEND session would run in, or nil.
Call BACKEND's `:ambient-directory' function and map the result to its
source checkout with `agent--session-source-directory'.  Return nil when
BACKEND declares no such function."
  (when-let* ((struct (agent-backend backend))
              (fn (agent-backend-ambient-directory struct))
              (directory (funcall fn)))
    (agent--session-source-directory directory)))

(defun agent-check-session-start (backend account)
  "Signal a `user-error' unless a BACKEND session can start under ACCOUNT.
Refuse backends that cannot start a parameterized session, and accounts
that `agent-account-logged-in-p' reports as logged out, since the
backend would only produce authentication failures.  Callers that
destroy an existing session before starting the replacement, such as
`agent-restart', must run this first so a refused start leaves the
original session intact."
  (unless (when-let* ((struct (agent-backend backend)))
            (agent-backend-start-session struct))
    (user-error "Backend `%s' does not support parameterized session start"
                backend))
  (when (and account (not (agent-account-logged-in-p backend account)))
    (user-error
     "%s account `%s' is logged out; run `agent-account-login' to log back in"
     (or (agent-backend-label (agent-backend backend)) backend) account)))

(defvar-local agent--session nil
  "The `agent-session' struct for this buffer, or nil.")

(defun agent-session (&optional buffer)
  "Return the `agent-session' struct for BUFFER, or nil.
BUFFER defaults to the current buffer.  When BUFFER has no stored
struct yet, lazily backfill one with `agent--capture-session' so
sessions created before the struct existed keep working during
the migration."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (if-let* ((session (buffer-local-value 'agent--session buf)))
          (agent--complete-session buf session)
        (agent--capture-session buf)))))

(defun agent--complete-session (buffer session)
  "Fill missing identity slots in SESSION from BUFFER.
Keep the account recorded on SESSION when present, because it names
the account that launched the session and may intentionally differ
from the currently selected account."
  (if (agent--session-complete-p buffer session)
      session
    (when-let* ((captured (agent--derive-session buffer)))
      (unless (agent-session-backend session)
        (setf (agent-session-backend session)
              (agent-session-backend captured)))
      (unless (agent-session-account session)
        (setf (agent-session-account session)
              (agent-session-account captured)))
      (unless (agent-session-directory session)
        (setf (agent-session-directory session)
              (agent-session-directory captured)))
      (unless (agent-session-instance session)
        (setf (agent-session-instance session)
              (agent-session-instance captured)))
      (agent--set-session buffer session))
    session))

(defun agent--session-complete-p (buffer session)
  "Return non-nil when SESSION has all identity available from BUFFER."
  (and (agent-session-backend session)
       (agent-session-directory session)
       (or (agent-session-instance session)
           (not (agent--session-instance-from-buffer-name
                 (buffer-name buffer))))))

(defun agent--capture-session (buffer)
  "Construct, store, and return the `agent-session' struct for BUFFER.
Derive the backend with `agent--detect-backend', the directory
and instance by parsing BUFFER's name, and the account from the
in-flight `agent-account--starting' binding when it belongs to
the backend, falling back to the account resolved for the directory.
Return nil when BUFFER belongs to no registered backend or its
name encodes no directory."
  (when-let* ((session (agent--derive-session buffer)))
    (agent--set-session buffer session)))

(defun agent--derive-session (buffer)
  "Return a session identity derived from BUFFER, or nil."
  (when-let* ((backend (agent--detect-backend buffer))
              (name (buffer-name buffer))
              (directory (agent--session-directory-from-buffer-name name)))
    (let ((account (or (and (eq (car-safe agent-account--starting) backend)
                            (cdr agent-account--starting))
                       (agent-account-resolve backend nil directory))))
      (agent-session-create
       :backend backend
       :account account
       :directory directory
       :instance (agent--session-instance-from-buffer-name name)))))

(defun agent-session-buffer-name (session)
  "Return the buffer name encoding SESSION's identity.
SESSION is an `agent-session' struct.  Follows the CLI packages'
naming convention: \"*claude:DIR*\" or \"*claude:DIR:INSTANCE*\"
for the `claude-code' backend, and \"*codex:DIR*\" or
\"*codex:DIR:INSTANCE*\" for the `codex' backend."
  (let ((prefix (pcase (agent-session-backend session)
                  ('claude-code "claude")
                  (backend (symbol-name backend))))
        (instance (agent-session-instance session)))
    (format "*%s:%s%s*" prefix
            (agent-session--normalize-directory
             (agent-session-directory session))
            (if instance (format ":%s" instance) ""))))

(defun agent-session--normalize-directory (directory)
  "Return DIRECTORY normalized for session identity.
Resolves symlinks, abbreviates the home directory, and ensures a
trailing slash, matching the directory form the backend CLIs encode
in their native buffer names."
  (abbreviate-file-name (file-name-as-directory (file-truename directory))))

(defvar-local agent--session-started-at nil
  "When this session's buffer got its identity, as a float time, or nil.
`agent--set-session' sets it the first time the buffer is given an
identity, which is when the session starts or is first seen.  A buffer
that takes the place of another in `agent-handoff' or a restart keeps
the time of the one it replaces, since the session goes on in it.  Nil
for a session that had its identity before this variable existed.")

(defun agent--set-session (buffer session)
  "Store SESSION as BUFFER's `agent--session' and return SESSION.
Also cache SESSION's backend symbol in `agent--backend' and
install `agent--session-teardown' so every captured or started
session releases its resources exactly once.  A buffer given its first
identity gets the time in `agent--session-started-at'."
  (with-current-buffer buffer
    (unless (or agent--session agent--session-started-at)
      (setq agent--session-started-at (float-time)))
    (setq agent--session session)
    (setq agent--backend (agent-session-backend session)))
  (agent--install-session-teardown buffer)
  (agent--schedule-session-registry-save)
  session)

(defcustom agent-session-id-functions nil
  "Abnormal hook run when a live session's native id is recorded or changes.
Each function is called with the session buffer, after the `id' slot of
the buffer's `agent-session' struct has been updated.  Read the new
value with (agent-session-id (agent-session BUFFER))."
  :type 'hook
  :group 'agent)

(defcustom agent-session-state-summary-functions nil
  "Abnormal hook supplying an explicit state description for a live session buffer.
Each function receives the buffer and returns a string or nil.  The first
non-nil string is shown after the session summary and state age.  Functions
must read cached data without I/O or other side effects."
  :type 'hook
  :group 'agent)

(defvar agent-session-state-change-functions nil
  "Abnormal hook run after a session's lifecycle state changes.
Each function receives the session buffer and its new state symbol.")

(defvar agent-session-event-functions nil
  "Abnormal hook run for every event delivered to a session.
Each function receives the session buffer and the event symbol, before
`agent-session-event' applies the event, including an event that will
leave the state unchanged.")

(defvar agent-session-inherited-variables nil
  "Buffer-local variables a session passes on to the session replacing it.
`agent-handoff' and the restart commands kill a session's buffer and
start another in its place.  Each variable in this list that has a
buffer-local value in the buffer killed gets the same value in the new
buffer, so a module that keeps what it knows about a session in a
buffer-local variable keeps knowing it across the replacement.")

;; Added at each load, since the `defvar' above leaves a list that is
;; already there as it is.
(add-to-list 'agent-session-inherited-variables 'agent--session-started-at)

(defvar agent-session-being-replaced nil
  "Non-nil while a session's buffer is killed for another to take its place.
`agent-handoff' and the restart commands bind it around the kill, so a
function on `kill-buffer-hook' can tell a session that goes on in a new
buffer from one that is closed.")

(defvar agent-delivery-functions nil
  "Abnormal hook run when the thing at point has been delivered to a session.
Each function is called with the context plist the thing's extractor
gave and the session buffer, in the buffer the command was invoked from
and before the context's `:after' thunk.  It is run for a session
started for the thing and for a running session it was sent to; see
`agent-at-point-things' for the context.")

(defvar agent-before-delivery-functions nil
  "Abnormal hook run before the thing at point is sent to a running session.
Each function is called with the context plist the thing's extractor
gave and the session buffer, in the buffer the command was invoked from,
before anything is typed into the session.  When a function returns nil
nothing is sent, `agent-delivery-functions' do not run, and the command
ends with a `user-error'; a function that asks the user something
returns nil for a declined question.  The hook is not run for a session
started for the thing.")

(defvar agent-before-new-session-functions nil
  "Abnormal hook run before a session is started for the thing at point.
Each function is called with the context plist the thing's extractor
gave and the directory the session is to run in, once that directory is
known, in the buffer current then, before the session is started.  When
a function returns nil no session is started, nothing is sent, and the
command ends with a `user-error'; a function can instead signal a
`user-error' of its own, which says why.  The hook is not run for a
running session the thing is sent to, nor for a session resumed.")

(defvar agent-recorded-session-functions nil
  "Abnormal hook finding the session the thing at point already has.
`agent-act-on-thing-at-point' and the commands built on it run it before
anything is extracted or asked, with no arguments, in the buffer the
command was invoked from.  The first function to return non-nil decides:
its value is a context plist naming a session, which is shown, and
nothing is sent.  A context with `:buffer' names a live session buffer.
One with `:resume-id', `:backend' and `:directory', and optionally
`:account' and `:instance', names a past session, which is resumed,
under the instance name `:instance' gives when it gives one.  One with
`:lost' names a session that can be neither shown nor resumed, the value
saying which.  For such a session, and for one that signals an error
when resumed, the user is asked whether to start a new session, since
that session is given the thing again: the thing is then routed as if no
function had answered, and the command is refused when the user
declines or `agent-inhibit-prompts' forbids asking.
`agent-delivery-functions' then run with the context and the session
buffer, so the context can carry what they need, such as `:todo'.  A
function only looks the session up and asks nothing, so the hook can be
run to learn what a thing records.  The hook is not run with a prefix
argument.")

(defvar agent-session-status-token-functions nil
  "Hook returning a backend's publisher process token for a session buffer.")

(defvar agent-session-input-state-functions nil
  "Hook telling what text sent to a session buffer now would reach.
Each backend adds one function, called with a session buffer, which
returns nil for a buffer of another backend and otherwise a plist:
`:box' is non-nil when the session's input box shows; `:input' is the
text in the box not yet submitted, or nil, a placeholder or suggestion
that the box shows faint or gray being no text; and `:dialog' is non-nil
when a dialog or picker shows in place of the box, which would take
typed text as keystrokes.  `agent-send-refusal' asks it, and refuses a
session no function answers for.")

(defvar agent-session-draft-aside-functions nil
  "Hook setting aside the unsent text in a session buffer's input box.
`agent-reply' runs it so that a reply does not join that text.  Each
backend that can do so adds one function, called with a session buffer
whose input box holds text, which returns nil for a buffer of another
backend, t once a submitted text would go alone and leave the draft in
the box, or else a string saying why it could not.")

(defvar-local agent--session-published-status nil
  "Concise current-state description explicitly published by this agent.")

(defvar-local agent--session-published-status-stale nil
  "Non-nil when a prompt was sent after the agent last published its status.")

(defvar-local agent--session-published-status-at nil
  "Float time at which the agent last published its status, or nil.")

(defcustom agent-session-derived-status-functions nil
  "Abnormal hook deriving what a session is doing from its activity.
Each function is called with a session buffer and returns a cons of the
float time of the session's latest activity and a one-line description
of it, such as \"Running the test suite\", or nil to leave the session
to the functions after it.  It runs from a timer, never while the
session switcher or the mode line renders, so it may read files.
Backends add a function here; an agent that publishes its own status
takes precedence over what is derived (see `agent--session-status').
Nil disables derived statuses."
  :type 'hook
  :group 'agent)

(defvar-local agent--session-derived-status nil
  "Cons of the time and text of this session's latest derived status.")

(defconst agent--derived-status-interval 2
  "Seconds between refreshes of the derived status of busy sessions.")

(defvar agent--derived-status-timer nil
  "Timer refreshing the derived status of busy sessions.")

(defvar agent--session-switcher-timer nil
  "Timer refreshing state ages in the open session switcher.")

(defvar agent--session-detail-widths nil
  "Dynamically bound widths of the summary, age, and state-description columns.")

(defcustom agent-session-annotation-functions nil
  "Abnormal hook supplying a short annotation for a live session buffer.
Each function is called with the session buffer and returns a
single-line string to show after the session name in the session
switcher, or nil to leave the session to the functions after it.  The
first non-nil answer is the one shown.  Whitespace is collapsed and
long annotations are truncated, so a function may return whatever text
it has.

Each function must be cheap and free of side effects: opening the
switcher calls it for every live session, and the menu is opened often
enough that slow work here is felt directly.

Nil, the default, shows session names alone.  Optional integrations
add a function here; `agent' renders whatever it returns and never
depends on where the text comes from."
  :type 'hook
  :group 'agent)

(defun agent--note-session-id (buffer id)
  "Record ID as the native session id of the session in BUFFER.
Do nothing unless BUFFER is live, belongs to a session, and ID is a
non-empty string that differs from the recorded id.  Run
`agent-session-id-functions' with BUFFER after recording, so optional
integrations can observe identity changes without reading private
variables."
  (when (and (buffer-live-p buffer)
             (stringp id)
             (not (string-empty-p id)))
    (when-let* ((session (agent-session buffer)))
      (unless (equal (agent-session-id session) id)
        (let ((previous (agent-session-id session)))
          (setf (agent-session-id session) id)
          (with-current-buffer buffer
            (setq agent--session-published-status nil
                  agent--session-published-status-stale nil))
          (agent--schedule-session-registry-save)
          (agent--captured-prompts-follow buffer previous)
          (run-hook-with-args 'agent-session-id-functions buffer))))))

(defun agent--captured-prompts-follow (buffer &optional previous)
  "Bring to session BUFFER the prompts captured for its conversation.
PREVIOUS is the id the session had until now, or nil; see
`agent-capture-follow-session'.  Do nothing when `agent-capture' is not
installed.  An error is reported and not signaled, since this runs as a
session starts or reports its id, which it must not stop.  Return
BUFFER."
  (when (and (bufferp buffer) (buffer-live-p buffer)
             (require 'agent-capture nil t))
    (when-let* ((backend (agent--detect-backend buffer)))
      (with-demoted-errors "agent: captured prompts could not follow their session: %S"
        (agent-capture-follow-session backend buffer previous))))
  buffer)

(defun agent-session-buffers ()
  "Return all live AI session buffers across registered backends."
  (agent--find-all-buffers))

;;;; Customization

(defcustom agent-protect-buffers t
  "When non-nil, prompt for confirmation before killing AI session buffers."
  :type 'boolean
  :group 'agent)

(defcustom agent-alert-style 'both
  "Style of alert when an AI session finishes responding.
Only takes effect when `agent-alert-on-ready' is non-nil."
  :type '(choice (const :tag "Visual notification only" visual)
                 (const :tag "Sound only" sound)
                 (const :tag "Both visual and sound" both))
  :group 'agent)

(defcustom agent-alert-sound nil
  "Path to the sound file played when a session finishes responding.
When nil, sound alerts are disabled even if `agent-alert-style'
is `sound' or `both'."
  :type '(choice (const :tag "No sound" nil) file)
  :group 'agent)

(defcustom agent-alert-sound-player nil
  "External program used to play `agent-alert-sound'.
When nil, `agent--alert-sound' uses `play-sound-file' when
that function is available."
  :type '(choice (const :tag "Use Emacs sound support" nil) string)
  :group 'agent)

(defcustom agent-backtrace-file
  (expand-file-name "agent-backtrace.el" temporary-file-directory)
  "File where `agent-save-backtrace' writes Emacs backtraces."
  :type 'file
  :group 'agent)

(define-obsolete-variable-alias 'agent-claude-debug-backtrace-model
  'agent-debug-backtrace-model "0.2")
(make-obsolete-variable 'agent-codex-debug-backtrace-model
                        'agent-debug-backtrace-model "0.2")

(defcustom agent-debug-backtrace-model 'gemini-flash-lite-latest
  "GPtel model for identifying candidate packages from a backtrace."
  :type 'symbol
  :group 'agent)

(define-obsolete-variable-alias 'agent-claude-debug-backtrace-backend
  'agent-debug-backtrace-backend "0.2")
(make-obsolete-variable 'agent-codex-debug-backtrace-backend
                        'agent-debug-backtrace-backend "0.2")

(defcustom agent-debug-backtrace-backend "Gemini"
  "GPtel backend name for backtrace analysis."
  :type 'string
  :group 'agent)

(defcustom agent-handoff-files
  '((claude-code . "/tmp/claude-code-handoff.md")
    (codex . "/tmp/codex-handoff.md"))
  "Alist mapping backend symbols to handoff files written by /handoff."
  :type '(alist :key-type symbol :value-type file)
  :group 'agent)

(defcustom agent-alert-on-ready nil
  "When non-nil, alert the user when an AI session finishes responding."
  :type 'boolean
  :group 'agent)

(defcustom agent-hide-snoozed-sessions t
  "When non-nil, leave snoozed sessions out of the switcher and the dashboard.
A hidden session keeps its key and its buffer, and unsnoozing it brings
it back.  Toggled by `-z' in `agent-menu'.  The dashboard starts as this
says, and `agent-dashboard-toggle-snoozed-view' shows the snoozed
sessions there, or leaves them out, without changing it."
  :type 'boolean
  :group 'agent)

(defcustom agent-review-file-function nil
  "Function that returns the review file of a session, or nil.
It is called with the session buffer.  A tool that collects items
for the user to review on a session's behalf, such as a message
monitor's draft replies, can point this at its file, and
`agent-open-review-file' then opens it."
  :type '(choice (const :tag "None" nil) function)
  :group 'agent)

(defcustom agent-review-process-prompt
  "Process my review file %s. Each of my comments in it is my instruction \
about the item it is attached to (in CriticMarkup, {>>comment<<} after the \
{==highlighted==} text): for example to send a draft as it is, to change it, \
or to drop it. Carry out every comment, then update the file to show what \
was done and remove the comments you handled."
  "Prompt that `agent-process-review-file' submits to the session.
The review file's name replaces the %s."
  :type 'string
  :group 'agent)

(defcustom agent-sync-theme nil
  "When non-nil, sync AI CLI themes with the current Emacs theme.
Theme changes are persisted through registered backend
`:sync-theme' handlers.  This intentionally updates configuration
files instead of sending slash commands to active terminal sessions,
so it does not inject text into a running conversation."
  :type 'boolean
  :group 'agent)

(defcustom agent-sigwinch-delay 0.5
  "Delay in seconds before sending SIGWINCH to fix terminal rendering."
  :type 'number
  :group 'agent)

(defcustom agent-branch-worktree-directory "~/repos/.worktrees/"
  "Base directory for git worktrees created by `agent-create-branch'.
Each isolated branch gets a worktree at REPO/BRANCH under this
directory, where REPO is the name of the repository and BRANCH that of
the branch, so a repository's worktrees sit together, apart from any
checkout, and the branch's filesystem and git state stay separate from
the parent session's."
  :type 'directory
  :group 'agent)

(defcustom agent-warn-kill-with-branches t
  "When non-nil, warn before killing a session that has branches.
If the session being killed has other sessions forked from it, a
second confirmation prompt is shown after the standard kill-protection
prompt."
  :type 'boolean
  :group 'agent)

(defcustom agent-session-annotation-max-width nil
  "Maximum display width of session annotations in the session switcher.
Annotations are always fitted to the switcher window, which is as wide
as the frame.  An integer narrows them further, to at most that many
columns; it never widens them past what the frame holds.  Nil applies
no cap beyond the frame fit.  Annotations longer than the available
width are truncated with an ellipsis.  Zero leaves no room at all, so
every session renders as the bare label it would have without an
annotation."
  :type '(choice (const :tag "Fit the frame" nil)
                 (natnum :tag "Columns"))
  :group 'agent)

(defcustom agent-tab-bar-refresh-interval 1
  "Seconds between checks for session changes by `agent-tab-bar-mode'.
Some states, such as background work, are read from files or the
terminal and announce no event, so the tab bar is re-rendered whenever a check
finds that the number of sessions in a state changed."
  :type 'number
  :group 'agent)

;;;; Faces

(defface agent-waiting
  '((t :inherit success))
  "Face for sessions waiting for user input in the session switcher."
  :group 'agent)

(defface agent-waiting-with-background
  '((((class color) (background dark)) :foreground "#c9a14a")
    (((class color) (background light)) :foreground "#8f6a1f")
    (t :inherit warning))
  "Face for sessions waiting for user input while background work runs.
Applied in the session switcher when the backend's
`:background-tasks-p' reports ongoing work, to distinguish
these sessions from `agent-waiting' (truly idle).  Its gold matches
the one the phone page uses for this state, as `agent-waiting' and
`agent-busy' match its green and red."
  :group 'agent)

(defface agent-busy
  '((t :inherit error))
  "Face for sessions working on a turn in the session switcher."
  :group 'agent)

(defface agent-unknown
  '((t :inherit shadow))
  "Face for sessions whose state has never been observed.
Applied in the session switcher when no session event has reached a
buffer, so that an unknown state is not presented as a known one."
  :group 'agent)

(defface agent-snoozed
  '((t :slant italic))
  "Face for snoozed sessions in the session switcher.
Applied to the whole entry of a session marked with
`agent-toggle-snooze', over its state color faded toward the
background, so that a session set aside as not actionable stands back
from those that want attention while its state still shows.  A
foreground set here takes precedence over the faded state color."
  :group 'agent)

(defconst agent--snoozed-color-strength 0.55
  "How much of its state color a snoozed session's entry keeps, from 0 to 1.
The rest is the background's color.  It matches the phone page, which
fades a snoozed card's state color by the same proportion.")

(defface agent-session-account
  '((t :inherit shadow))
  "Face for the account column in the session switcher.
Applied to the account each session runs under, so that a session's
name stays the prominent part of its entry."
  :group 'agent)

(defface agent-session-annotation
  '((t :inherit shadow))
  "Face for session annotations in the session switcher.
Applied to the text `agent-session-annotation-functions' returns, so
that a session's name stays the prominent part of its entry.
Transient adds a suffix's own face behind the faces a string already
carries, so annotations stay dim even next to a name colored by
`agent-waiting'."
  :group 'agent)

(defface agent-session-stale-status
  '((t :inherit agent-session-annotation :slant italic))
  "Face for a published status that predates the session's latest prompt.
The agent has not described its current work since that prompt, so the
status may describe the previous task."
  :group 'agent)

;;;; State variables

(defconst agent--home-row-keys '("a" "s" "d" "f" "j" "k" "l" ";")
  "Home row keys assigned to AI sessions, in allocation order.")

(defconst agent--fallback-keys
  '("g" "h" "q" "r" "t" "y" "u" "i" "o" "p"
    "x" "c" "v" "b" "n" "m")
  "Fallback keys used when home-row keys are exhausted.
Excludes \"w\" and \"e\", which are reserved for actions in
`agent--session-switcher', and \"z\", which there switches between
active and snoozed sessions.")

(defconst agent--session-key-pool
  (append agent--home-row-keys agent--fallback-keys)
  "Full pool of keys for AI session assignment, home row first.")

(defvar agent--session-keys (make-hash-table :test 'eq)
  "Map from live AI session buffer to its assigned key.")

(defvar-local agent--display-name-cache nil
  "Cached display name for the modeline.")

(defvar-local agent--session-state 'unknown
  "Lifecycle state of this AI session buffer.
One of the symbols `unknown', `busy', `awaiting-input', and `closing'.
Buffers start as `unknown' because no session event has been observed
yet; assuming `busy' would report a state that was never seen.
Only `agent-session-event' may set this variable.")

(defvar-local agent--session-last-waiting-event-at nil
  "Time of the last waiting event, including repeated state reports.")

(defvar-local agent--session-state-changed-at nil
  "Value of `float-time' at this session's last state transition.")

(defvar-local agent--snoozed nil
  "Non-nil when this AI session is snoozed.
A snoozed session is one the user has set aside as not actionable for
now: it keeps its key and stays reachable, but the switcher lists it
last and dimmed, `agent-jump-to-waiting' skips it, and it fires no
ready alert.  Set only by `agent--set-snoozed', and cleared by it or by
`agent--snooze-expire' when a timed snooze runs out.")

(defvar-local agent--accepts-wake-ups nil
  "Non-nil when this AI session accepts wake-ups from external tools.
A wake-up is a prompt that a tool outside Emacs, such as a message
monitor, submits to an idle session through `agent-submit'.  Off by
default; set only by `agent-toggle-wake-ups' and by
`agent--apply-session-user-state' when a session is resumed.")

(defvar-local agent--snooze-timer nil
  "Pending timer ending this session's timed snooze, or nil.
Armed by `agent--set-snoozed' when the snooze was given a duration; an
indefinite snooze arms no timer.")

(defvar agent--sync-theme-timer nil
  "Pending timer for deferred theme sync, or nil.")

;;;; Forward declarations

(defvar eat-terminal)
(defvar eat-term-scrollback-size)
(declare-function eat-self-input "eat" (n &optional e))
(declare-function eat-term-send-string "eat" (terminal string))
(declare-function eat-term-display-cursor "eat" (terminal))
(declare-function eat-term-set-scrollback-size "eat" (terminal size))
(declare-function alert "alert")
(declare-function elpaca-get "elpaca")
(declare-function elpaca-source-dir "elpaca")
(declare-function elpaca--queued "elpaca")
(declare-function elpaca<-build-dir "elpaca")
(declare-function find-library-name "find-func")
(declare-function project-root "project" (project))
(declare-function org-get-todo-state "org" ())
(declare-function org-entry-get "org" (epom property &optional inherit literal-nil))
(declare-function org-before-first-heading-p "org" ())
(declare-function org-get-at-bol "org-macs" (property))
(declare-function forge-notification-at-point "forge-notify" (&optional demand))
(declare-function forge-topic-at-point "forge-topic" (&optional demand))
(declare-function mu4e-message-at-point "mu4e-message" (&optional noerror))
(declare-function telega-msg-at "telega-msg" (&optional pos msg-predicate))
(declare-function agent-log-menu "agent-log" ())
(declare-function agent-send-todo-at-point "agent-todo"
                  (&optional existing))
(declare-function agent-capture-confirm-no-pending "agent-capture"
                  (backend buffer action))
(declare-function agent-capture-pending-count "agent-capture"
                  (backend buffer))
(declare-function agent-capture--file "agent-capture" (backend buffer))
(declare-function agent-capture-move-file "agent-capture" (from to))
(declare-function agent-capture-follow-session "agent-capture"
                  (backend buffer &optional previous))
(declare-function consult--read "consult" (table &rest options))

;;;; Theme sync

(defun agent-sync-theme (&rest _)
  "Sync registered AI backend themes with Emacs in a deferred timer."
  (interactive)
  (when agent-sync-theme
    (unless agent--sync-theme-timer
      (setq agent--sync-theme-timer
            (run-at-time 0 nil #'agent--do-sync-theme)))))

(defun agent-sync-theme-now (&rest _)
  "Sync registered AI backend themes with Emacs immediately.
This is useful before starting a CLI process, so the process reads
the current persisted theme at startup."
  (interactive)
  (when agent-sync-theme
    (when agent--sync-theme-timer
      (cancel-timer agent--sync-theme-timer)
      (setq agent--sync-theme-timer nil))
    (agent--do-sync-theme t)))

(defun agent--do-sync-theme (&optional force)
  "Perform the actual AI backend theme sync.
When FORCE is non-nil, sync even if `agent-sync-theme' is nil."
  (setq agent--sync-theme-timer nil)
  (when (or force agent-sync-theme)
    (let ((theme (agent--theme)))
      (dolist (entry agent-backends)
        (when-let* ((sync-fn (agent-backend-sync-theme (cdr entry))))
          (condition-case err
              (funcall sync-fn theme)
            (error
             (message "agent: failed to sync %s theme: %S"
                      (car entry) err))))))))

(defun agent--theme ()
  "Return \"light\" or \"dark\" based on the current frame background mode."
  (if (eq (frame-parameter nil 'background-mode) 'dark) "dark" "light"))

;;;; Session teardown

(defvar-local agent--teardown-functions nil
  "Functions run once when this session buffer is torn down.
Backends push closures onto this list at session start.  Each
closure is called with no arguments, inside the session buffer,
by `agent--session-teardown'.")

(defvar-local agent--teardown-done nil
  "Non-nil once `agent--session-teardown' has run for this buffer.")

(defun agent--install-session-teardown (&optional buffer)
  "Arrange for session BUFFER to be torn down exactly once.
BUFFER defaults to the current buffer.  Installs a buffer-local
`kill-buffer-hook' entry and a process-exit hook so teardown runs
whether the buffer is killed first or the CLI process exits first."
  (let ((buf (or buffer (current-buffer))))
    (with-current-buffer buf
      (add-hook 'kill-buffer-hook #'agent--session-teardown-current nil t))
    (agent--add-process-exit-hook buf #'agent--session-teardown)))

(defun agent--session-teardown-current ()
  "Run `agent--session-teardown' for the current buffer."
  (agent--session-teardown (current-buffer)))

(defun agent--session-teardown (buffer)
  "Release every per-session resource owned by session BUFFER.
Runs BUFFER's `agent--teardown-functions', releases its session
key, and schedules a display-name refresh.  Idempotent: only the
first call has any effect."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless agent--teardown-done
        (setq agent--teardown-done t)
        (dolist (fn agent--teardown-functions)
          (condition-case err
              (funcall fn)
            (error
             (agent--report-leak "teardown function" "%S signaled: %S" fn err))))
        (setq agent--teardown-functions nil)
        (remhash buffer agent--session-keys)
        (agent--schedule-session-registry-save)
        (agent--refresh-display-names-deferred)))))

(defun agent--report-leak (kind format &rest args)
  "Report a leaked KIND resource described by FORMAT and ARGS.
Primary cleanup is owned by `agent--session-teardown'; safety
nets call this so escaping resources surface as warnings instead
of being silently mopped up."
  (display-warning
   'agent (format "leaked %s: %s" kind (apply #'format format args))
   :warning))

;;;; Home-row session keys

(defun agent--purge-dead-session-keys ()
  "Drop dead buffers from `agent--session-keys', reporting each as a leak.
A dead entry here means buffer-kill cleanup and session teardown
both failed to release its key."
  (let (dead)
    (maphash (lambda (buf _) (unless (buffer-live-p buf) (push buf dead)))
             agent--session-keys)
    (dolist (buf dead)
      (agent--report-leak "session key" "dead buffer %s still held a key" buf)
      (remhash buf agent--session-keys))))

(defun agent--assign-session-key ()
  "Assign a key from `agent--session-key-pool' to the current buffer."
  (when (agent--detect-backend (current-buffer))
    (unless (gethash (current-buffer) agent--session-keys)
      (agent--purge-dead-session-keys)
      (let ((used (hash-table-values agent--session-keys)))
        (when-let* ((key (cl-find-if (lambda (k) (not (member k used)))
                                      agent--session-key-pool)))
          (agent--record-session-key (current-buffer) key))))))

(defun agent--record-session-key (buffer key)
  "Record KEY for BUFFER and arrange release when BUFFER is killed."
  (with-current-buffer buffer
    (add-hook 'kill-buffer-hook #'agent--release-session-key-current nil t))
  (puthash buffer key agent--session-keys))

(defun agent--release-session-key-current ()
  "Release the session key owned by the current buffer."
  (remhash (current-buffer) agent--session-keys))

(defun agent--ensure-all-session-keys ()
  "Ensure every active AI session buffer has a session key."
  (agent--purge-dead-session-keys)
  (dolist (buf (agent--find-all-buffers))
    (unless (gethash buf agent--session-keys)
      (let ((used (hash-table-values agent--session-keys)))
        (when-let* ((key (cl-find-if (lambda (k) (not (member k used)))
                                      agent--session-key-pool)))
          (agent--record-session-key buf key))))))

(defun agent--session-key-index (key)
  "Return the index of KEY in `agent--session-key-pool'."
  (or (cl-position key agent--session-key-pool :test #'string=) 99))

;;;; Display names

(defun agent--buffer-session-name (buffer)
  "Return the session name for BUFFER.
Prefers the directory stored in BUFFER's `agent-session' struct,
falling back to parsing the buffer name."
  (if-let* ((session (agent-session buffer))
            (directory (agent-session-directory session)))
      (agent--directory-project-name directory)
    (agent--session-name (buffer-name buffer))))

(defun agent--directory-project-name (directory)
  "Return the project name for DIRECTORY, its last path component."
  (let ((name (file-name-nondirectory (directory-file-name directory))))
    (if (string-empty-p name) directory name)))

(defun agent--qualified-session-name (buffer)
  "Return a qualified session name for BUFFER.
Includes the instance name when present for disambiguation.
Prefers BUFFER's `agent-session' fields, falling back to parsing
the buffer's name."
  (let* ((session (agent-session buffer))
         (project (agent--buffer-session-name buffer))
         (instance
          (if session
              (agent-session-instance session)
            (agent--session-instance-from-buffer-name (buffer-name buffer)))))
    (if instance
        (format "%s:%s" project instance)
      project)))

(defun agent-display-name (&optional buffer)
  "Return the display name for BUFFER.
Use the project name alone when it is unique among active sessions,
or \"project:instance\" when multiple sessions share the same project
or the user chose BUFFER's instance name, as `agent--named' records.  Appends the backend's display suffix when provided.
Returns the cached value when available."
  (let ((buf (or buffer (current-buffer))))
    (or (buffer-local-value 'agent--display-name-cache buf)
        (agent--compute-display-name buf))))

(defun agent--compute-display-name (buffer)
  "Compute the display name for BUFFER by scanning active sessions."
  (let* ((name (agent--buffer-session-name buffer))
         (backend (agent--detect-backend buffer))
         (all-bufs (if backend
                       (funcall (agent-backend-find-all-buffers
                                 (agent-backend backend)))
                     (agent--find-all-buffers)))
         (others (cl-remove buffer all-bufs))
         (sibling-names (mapcar #'agent--buffer-session-name others))
         (base (if (or (member name sibling-names)
                       (buffer-local-value 'agent--named buffer))
                   (agent--qualified-session-name buffer)
                 name)))
    (agent--display-name-with-suffix buffer backend base)))

(defun agent--display-name-with-suffix (buffer backend base)
  "Return BASE plus BACKEND's display suffix for BUFFER, when any."
  (if-let* ((struct (and backend (agent-backend backend)))
            (suffix-fn (agent-backend-display-name-suffix struct))
            (suffix (funcall suffix-fn buffer)))
      (format "%s:%s" base suffix)
    base))

(defun agent--refresh-display-names ()
  "Recompute and cache display names for all AI session buffers."
  (dolist (buf (agent--find-all-buffers))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq agent--display-name-cache
              (agent--compute-display-name buf))))))

(defun agent--refresh-display-names-deferred ()
  "Refresh AI display names after the current hook finishes."
  (run-at-time 0 nil #'agent--refresh-display-names))

;;;; Session switcher

;;;###autoload
(defun agent-select-session ()
  "Select an existing AI session using a transient menu with home-row keys.
Signal a user error when no sessions are active."
  (interactive)
  (unless (agent--find-all-buffers)
    (user-error "No active AI sessions"))
  (agent--ensure-all-session-keys)
  (transient-setup 'agent--session-switcher))

(defun agent-start-new-session ()
  "Start a new session, prompting for backend if multiple are registered."
  (interactive)
  (agent--start-new-session-for-backend (agent-read-backend)))

(defun agent-read-backend ()
  "Return a registered backend symbol, asking only when there are several."
  (let ((backends agent-backends))
    (cond
     ((null backends) (user-error "No AI backends registered"))
     ((= (length backends) 1) (caar backends))
     (t
      (agent--refuse-backend-prompt)
      (let* ((names (mapcar (lambda (e)
                              (cons (or (agent-backend-label (cdr e))
                                        (symbol-name (car e)))
                                    (car e)))
                            backends))
             (choice (completing-read "Backend: " (mapcar #'car names) nil t)))
        (cdr (assoc choice names)))))))

(defun agent--start-new-session-for-backend (backend)
  "Start a new BACKEND session in its ambient directory.
The account is the one `agent-account-resolve' picks for that
directory, prompting for a selection when none is persisted, unless
`agent-inhibit-prompts' is non-nil."
  (let ((directory (agent--ambient-directory backend)))
    (agent-start-session
     (agent-session-create :backend backend
                           :directory directory
                           :account (agent-account-resolve
                                     backend t directory)))))

(defun agent--refuse-backend-prompt ()
  "Signal a `user-error' if asking for a backend is inhibited.
No backend is the default, so `agent-inhibit-prompts' cannot pick one."
  (when agent-inhibit-prompts
    (user-error "Several backends are registered and `agent-inhibit-prompts' forbids asking; name one with `agent-start-session'")))

(defun agent-start-session-beside (buffer backend)
  "Start a new BACKEND session in the directory of session BUFFER.
Behave as `agent-start-session-in' does for that directory.  Return the
new session buffer."
  (let ((session (or (agent-session buffer)
                     (user-error "Not an AI session buffer: %s" buffer))))
    (agent-start-session-in (agent-session-directory session) backend)))

(defun agent-start-session-in (directory backend &optional selection)
  "Start a new BACKEND session in DIRECTORY.
SELECTION, when non-nil, names the account or pool to run under, as
`agent-account-selection-names' lists them; a pool is routed to one of
its members.  Never prompts: without SELECTION the account is the one
`agent-account-resolve' picks for DIRECTORY without prompting.  When a
BACKEND session already runs there the new one gets the first free
instance name of the form \"new-N\".  Return the new session buffer."
  (unless (assq backend agent-backends)
    (user-error "No AI backend named `%s'" backend))
  (agent-start-session
   (agent-session-create
    :backend backend
    :directory directory
    :account (and selection (agent--selected-account backend selection))
    :instance (agent--free-instance-name backend directory "new"))))

(defun agent--selected-account (backend selection)
  "Return the configured BACKEND account that SELECTION stands for.
SELECTION is an account or pool name; a pool is routed to a member."
  (unless (member selection (agent-account-selection-names backend))
    (user-error "No %s account or pool named `%s'" backend selection))
  (agent-restart--ensure-account
   backend (agent-account--route-selection backend selection)))

(defun agent--start-named-session (session name &rest options)
  "Start SESSION under the instance name NAME and return its buffer.
NAME becomes NAME-N when a live session of SESSION's backend in its
directory holds NAME, so nothing is asked.  The session is marked as
named for its task, see `agent--named', so its display name always shows
the instance, and `agent-name-sessions' renames it once its summary
gives it a name.  OPTIONS are those of `agent-start-session'.  This is
how a session started for a task takes the task's name."
  (setf (agent-session-instance session)
        (agent--unique-instance-name (agent-session-backend session)
                                     (agent-session-directory session)
                                     name))
  (agent--mark-named (apply #'agent-start-session session options) 'task))

(defun agent--unique-instance-name (backend directory name)
  "Return NAME, or NAME-N, as an instance name free in DIRECTORY.
NAME itself is returned unless a live BACKEND session in DIRECTORY holds
it, and then NAME-N for the smallest free N."
  (if (assoc name (agent--instance-holders backend directory))
      (agent--free-instance-name backend directory name)
    name))

(defun agent--free-instance-name (backend directory prefix)
  "Return an instance name no live BACKEND session in DIRECTORY uses.
Return nil, the default instance, when no BACKEND session runs in
DIRECTORY; otherwise return PREFIX-N for the smallest free N."
  (let ((taken (mapcar #'car (agent--instance-holders backend directory))))
    (when taken
      (let ((n 1))
        (while (member (format "%s-%d" prefix n) taken)
          (setq n (1+ n)))
        (format "%s-%d" prefix n)))))

(defun agent--instance-holders (backend directory)
  "Return (INSTANCE . BUFFER) for each live BACKEND session in DIRECTORY.
INSTANCE is \"default\" for a session started without one.  Directories
are compared expanded, so an abbreviated DIRECTORY matches.  A renamed
session also holds the instance it was started with, since its CLI
still names it by that name."
  (let ((dir (file-name-as-directory (expand-file-name directory))))
    (mapcan (lambda (buf)
              (when-let* ((s (agent-session buf))
                          ((eq (agent-session-backend s) backend))
                          (own (agent-session-directory s))
                          ((equal (file-name-as-directory
                                   (expand-file-name own))
                                  dir)))
                (cons (cons (or (agent-session-instance s) "default") buf)
                      (when-let* ((launch (and (bufferp buf)
                                               (buffer-local-value
                                                'agent--launch-name buf))))
                        (list (cons (or (agent--session-instance-from-buffer-name
                                         launch)
                                        "default")
                                    buf))))))
            (agent-session-buffers))))

(defvar-local agent--launch-name nil
  "Name this session buffer had when its CLI started, once it is renamed.
The CLI's hooks and helpers name the buffer by that name for as long as
the process runs.")
(put 'agent--launch-name 'permanent-local t)

(defvar-local agent--named nil
  "Non-nil when this session's instance name was chosen for it.
Set by `agent-rename-session', when a session starts under a name typed
at `agent--read-instance-name', and when it starts under the name of the
task it was started for; see `agent--start-named-session'.  The display
name then shows the
instance even when no other session shares the directory.  A restart,
a resume from the registry and a handoff carry it over.

The value is t for a name that stays, and `task' for the name of a task,
which stays until `agent-name-sessions' has a better one.  For a name
that function gave, it is the id of the conversation the name describes,
so a session that goes on to another conversation, as after a handoff,
is named again.")
(put 'agent--named 'permanent-local t)

(defun agent-session-buffer-for-name (name)
  "Return the live session buffer the CLI knows as NAME, or nil.
That is the buffer named NAME or, for a renamed session, the buffer
whose CLI was started under NAME."
  (or (get-buffer name)
      (seq-find (lambda (buf)
                  (equal (buffer-local-value 'agent--launch-name buf) name))
                (buffer-list))))

(defun agent-session-current-name (name)
  "Return the current name of the session buffer the CLI knows as NAME.
Return NAME itself when no live session answers to it."
  (if-let* ((buffer (and (stringp name) (agent-session-buffer-for-name name))))
      (buffer-name buffer)
    name))

(transient-define-prefix agent--session-switcher ()
  "Switch to an existing AI session."
  [["Sessions"
    :class transient-column
    :setup-children agent--session-switcher-children]])

(defvar agent--listing-snoozed nil
  "Non-nil while the switcher builds its view of snoozed sessions.
`agent--session-listed-p' then admits snoozed sessions only.  Bound by
`agent--session-switcher-children' from the switcher's scope.")

(defun agent--session-switcher-children (_)
  "Build transient suffixes for the session switcher, one per session.
Labels are built in two passes, because aligning the account and the
annotation columns needs the widest name and the widest account, which
are only known once every session has been measured.  A switcher whose
scope is `snoozed' lists the snoozed sessions instead of the others.
The last suffix, when there is one, switches between the two views."
  (let ((agent--listing-snoozed (eq (transient-scope) 'snoozed)))
    (transient-parse-suffixes
     'agent--session-switcher
     (apply #'vector (agent--switcher-specs)))))

(defun agent--switcher-specs ()
  "Return the switcher's suffix specs: its sessions, then its view toggle.
Which sessions are listed follows `agent--listing-snoozed'."
  (append (agent--session-suffix-specs (agent--session-label-pad)
                                       (agent--session-account-pad))
          (when-let* ((label (agent--switcher-view-toggle-label)))
            (list (list "z" label 'agent--switcher-toggle-snoozed-view)))))

(defun agent--switcher-view-toggle-label ()
  "Return the label of the switcher's view toggle, or nil to omit it.
The snoozed view always offers the way back.  The ordinary view offers
the snoozed one only while `agent-hide-snoozed-sessions' keeps snoozed
sessions out of it and at least one live session is snoozed."
  (cond (agent--listing-snoozed "show active sessions")
        ((and agent-hide-snoozed-sessions
              (cl-some (lambda (buf)
                         (and (buffer-live-p buf)
                              (agent-session-snoozed-p buf)))
                       (hash-table-keys agent--session-keys)))
         "show snoozed sessions")))

(transient-define-suffix agent--switcher-toggle-snoozed-view ()
  "Reopen the session switcher on the other view.
Switch from the active sessions to the snoozed ones, or back."
  :transient 'transient--do-replace
  (interactive)
  (transient-setup 'agent--session-switcher nil nil
                   :scope (unless (eq (transient-scope 'agent--session-switcher)
                                      'snoozed)
                            'snoozed)))

(defun agent--session-suffix-specs (&optional name-pad account-pad)
  "Return the switcher's suffix specs, in `agent--ordered-session-keys' order.
NAME-PAD and ACCOUNT-PAD are the widths to pad the name and account
columns to; nil pads nothing."
  (let ((agent--session-detail-widths
         (agent--session-detail-widths (or name-pad 0) (or account-pad 0))))
    (mapcar (lambda (entry)
              (agent--session-suffix-spec
               (cdr entry) (car entry) name-pad account-pad))
            (agent--ordered-session-keys))))

(defun agent--ordered-session-keys ()
  "Return (KEY . BUFFER) for each live session, active sessions first.
Within each group the entries are sorted by home-row key.  One flat
list rather than one list per account, so that a session is found by
the key it always answers to instead of by the account it happens to
run under.  Snoozed sessions come after every active one, so the
sessions worth toggling between sit together at the start; a snoozed
session keeps its key, so moving it does not change how it is
reached.  Sessions that `agent--session-listed-p' rejects are left
out."
  (let (active snoozed)
    (maphash (lambda (buf key)
               (when (agent--session-listed-p buf)
                 (if (agent-session-snoozed-p buf)
                     (push (cons key buf) snoozed)
                   (push (cons key buf) active))))
             agent--session-keys)
    (append (agent--sort-specs-by-key active)
            (agent--sort-specs-by-key snoozed))))

(defun agent--session-listed-p (buffer)
  "Return non-nil when session BUFFER belongs in the switcher.
That is when it is live and not hidden by `agent-hide-snoozed-sessions'.
While `agent--listing-snoozed' is non-nil, it is when BUFFER is live and
snoozed."
  (and (buffer-live-p buffer)
       (if agent--listing-snoozed
           (agent-session-snoozed-p buffer)
         (not (and agent-hide-snoozed-sessions
                   (agent-session-snoozed-p buffer))))))

(defun agent--sort-specs-by-key (specs)
  "Return SPECS sorted by the position of their key in the key pool.
Each spec is a list or cons cell whose car is its key."
  (sort specs (lambda (a b)
                (< (agent--session-key-index (car a))
                   (agent--session-key-index (car b))))))

(defconst agent--switcher-suffix-padding 2
  "Columns a transient suffix spends beyond its key and description.
Transient formats a suffix as \" %k %d\": one leading space and one
separator.")

(defconst agent--switcher-column-padding 2
  "Columns transient leaves between adjacent menu columns.
Matches the padding `transient--column-stops' adds between columns.")

(defconst agent--switcher-session-key-width 1
  "Display width of a session key in the switcher.
Every key in `agent--session-key-pool' is one character wide.")

(defconst agent--session-annotation-separator-width 1
  "Columns between a padded session label and its annotation.
`agent--session-label' joins the two with a single space, which the
width available to an annotation has to allow for.")

(defconst agent--session-annotation-margin 2
  "Columns left empty to the right of a session annotation.
Keeps an annotation clear of the window's last column, where a
character would wrap onto the next line.")

(defconst agent--session-annotation-min-width 20
  "Fewest columns a session annotation may occupy when fitted to the frame.
A frame too narrow for the full fit yields a short annotation rather
than none.")

(defun agent--switcher-columns ()
  "Return the column vectors of the session switcher's layout.
Read the layout through `transient--get-children', which rejects a
layout whose representation this arithmetic does not understand."
  (aref (car (transient--get-children 'agent--session-switcher)) 2))

(defun agent--switcher-column-width (column)
  "Return the display width of COLUMN in the switcher's layout.
A transient column is as wide as its widest cell: its heading, or one
of its suffixes formatted as \" KEY DESCRIPTION\".  A column with no
heading is as wide as its widest suffix.  Signal an error when a
heading is present but is not a string, since transient computes such
a heading only at display time and its width is not known here."
  (let ((heading (plist-get (aref column 1) :description)))
    (when (and heading (not (stringp heading)))
      (error "Non-string column heading in `agent--session-switcher' layout: %S"
             heading))
    (apply #'max
           (if heading (string-width heading) 0)
           (mapcar (lambda (suffix)
                     (+ agent--switcher-suffix-padding
                        (string-width (or (plist-get (cdr suffix) :key) ""))
                        (string-width (or (plist-get (cdr suffix) :description)
                                          ""))))
                   (aref column 2)))))

(defun agent--switcher-sessions-column-offset ()
  "Return the column at which the switcher's Sessions column starts.
Transient places each column two columns past the widest cell of the
one before it, so the room left for annotations depends on the columns
to the left of Sessions.  Measuring the prefix's own layout keeps that
number correct when an action is added or renamed.  Assumes
`transient-align-variable-pitch' is nil, since transient measures
columns in pixels rather than characters when it is set."
  (let ((offset 0))
    (cl-dolist
        (column (agent--switcher-columns)
                (error "No Sessions column in `agent--session-switcher' layout"))
      (when (equal (plist-get (aref column 1) :description) "Sessions")
        (cl-return offset))
      (setq offset (+ offset
                      agent--switcher-column-padding
                      (agent--switcher-column-width column))))))

(defun agent--session-annotation-width (prefix)
  "Return the display width available to a session annotation.
PREFIX is the width of everything a label holds before its annotation:
the padded name column, and the account column with the space that
separates the two.  Fit the annotation to the switcher window, which
spans the frame, and never return less than
`agent--session-annotation-min-width' columns, so a narrow frame
yields a short annotation rather than none.  The fit accounts for
everything the line spends before and after the annotation: the
columns left of the Sessions column, the key and the padding transient
formats a suffix with, PREFIX, the separator space
`agent--session-label' inserts, and the trailing margin.  When
`agent-session-annotation-max-width' is an integer it caps that fit: it
can only narrow the annotation, never widen it past what the frame
holds."
  (let ((fit (max agent--session-annotation-min-width
                  (- (frame-width)
                     (agent--switcher-sessions-column-offset)
                     agent--switcher-suffix-padding
                     agent--switcher-session-key-width
                     prefix
                     agent--session-annotation-separator-width
                     agent--session-annotation-margin))))
    (if agent-session-annotation-max-width
        (min agent-session-annotation-max-width fit)
      fit)))

(defun agent--session-label-base (buffer)
  "Return BUFFER's switcher label without any annotation."
  (let* ((backend (agent--detect-backend buffer))
         (icon (when backend (agent-backend-icon-string backend)))
         (name (agent-display-name buffer)))
    (if (and icon (not (string-empty-p icon)))
        (format "%s %s" icon name)
      name)))

(defun agent--session-annotation (buffer)
  "Return the annotation for session BUFFER, or nil for none.
The text is the first non-nil answer from
`agent-session-annotation-functions'.  Whitespace is collapsed to
single spaces so a multi-line answer cannot break the menu's layout,
and an answer that is blank or not a string counts as no annotation."
  (let ((text (run-hook-with-args-until-success
               'agent-session-annotation-functions buffer)))
    (when (stringp text)
      (let ((line (string-trim
                   (replace-regexp-in-string "[ \t\n\r\f\v]+" " " text))))
        (unless (string-empty-p line) line)))))

(defun agent--session-label (buffer name-pad account-pad)
  "Return BUFFER's switcher label: name, account, and annotation.
NAME-PAD and ACCOUNT-PAD are the display widths of the name and the
account columns, so that every column starts where it starts on the
other lines; padding to a character count instead would push the
columns of a name containing double-width characters to the right.
Trailing padding is trimmed, so a session with nothing to its right
keeps the bare columns rather than a run of spaces.  A session whose
annotation has no room left to it renders as if it had none, since
padding and a separator around nothing is not a label anyone asked
for; that happens when `agent-session-annotation-max-width' caps the
width at zero."
  (let* ((prefix (agent--session-label-prefix buffer name-pad account-pad))
         (annotation (agent--session-annotation buffer))
         (width (and annotation
                     (agent--session-annotation-width
                      (string-width prefix)))))
    (if agent--session-detail-widths
        (agent--session-detail-label buffer prefix annotation)
      (if (or (not annotation) (<= width 0))
          (string-trim-right prefix)
        (concat prefix
                " "
                (propertize (truncate-string-to-width
                             annotation width nil nil t)
                            'face 'agent-session-annotation))))))

(defun agent-session-set-status
    (buffer-name backend text &optional session-id process-token)
  "Publish TEXT as the current state of a BACKEND session.
The session is the live one whose native identity is SESSION-ID.  When
there is none, it is the one the CLI knows as BUFFER-NAME, which the
publisher takes from its environment.  That environment names the
session that started the publisher's process, which need not be the
session it runs in, so a named session whose identity is known must
have SESSION-ID when one is supplied, and a publisher that supplies no
PROCESS-TOKEN must supply the named session's identity.  PROCESS-TOKEN,
when supplied, must match the named session's publisher process token.
Reject missing sessions, mismatched identities, and text longer than 160
characters.  Collapse whitespace; empty text clears the status.  This does
not change the session's lifecycle state or its state-transition timestamp."
  (let* ((owner (and session-id
                     (agent--session-buffer-with-identity backend session-id)))
         (buffer (or owner
                     (agent--session-buffer-named
                      buffer-name backend session-id process-token))))
    (unless (stringp text)
      (user-error "Status must be a string"))
    (let ((status (string-trim
                   (replace-regexp-in-string "[ \t\n\r\f\v]+" " " text))))
      (when (> (length status) 160)
        (user-error "Status must be at most 160 characters"))
      (when owner (agent--note-session-id buffer session-id))
      (with-current-buffer buffer
        (setq agent--session-published-status
              (unless (string-empty-p status) status)
              agent--session-published-status-stale nil
              agent--session-published-status-at (float-time))
        (force-mode-line-update)))
    (agent--refresh-session-switcher)
    t))

(defun agent--session-buffer-with-identity (backend session-id)
  "Return the live BACKEND session buffer whose native identity is SESSION-ID.
Return nil when there is none."
  (seq-find (lambda (buffer)
              (and (eq backend (agent-session-backend (agent-session buffer)))
                   (equal session-id
                          (agent--session-native-identity buffer backend))))
            (agent-session-buffers)))

(defun agent--session-native-identity (buffer backend)
  "Return the native identity of BACKEND session BUFFER, or nil if unknown.
Use the recorded identity only for backends without an identity resolver."
  (if-let* ((definition (agent-backend backend))
            (resolver (agent-backend-session-identity definition)))
      (ignore-errors (funcall resolver buffer))
    (agent-session-id (agent-session buffer))))

(defun agent--session-buffer-named (buffer-name backend session-id process-token)
  "Return the live BACKEND session buffer the CLI knows as BUFFER-NAME.
Signal a `user-error' when there is none, or when SESSION-ID or
PROCESS-TOKEN say the publisher runs in another session, as
`agent-session-set-status' describes."
  (let* ((buffer (agent-session-buffer-for-name buffer-name))
         (session (and buffer (agent-session buffer))))
    (unless (and session (memq buffer (agent-session-buffers)))
      (user-error "No live agent session named %s" buffer-name))
    (unless (eq backend (agent-session-backend session))
      (user-error "Backend does not match session %s" buffer-name))
    (when (and session-id
               (or (agent--session-native-identity buffer backend)
                   (not process-token)))
      (user-error "Session identity does not match %s" buffer-name))
    (when (and process-token
               (not (equal process-token
                           (run-hook-with-args-until-success
                            'agent-session-status-token-functions buffer))))
      (user-error "Publisher process does not match %s" buffer-name))
    buffer))

(defun agent--session-published-status (buffer)
  "Return BUFFER's explicitly published state description.
A status published before the latest prompt carries the face
`agent-session-stale-status'."
  (when-let* ((status (buffer-local-value 'agent--session-published-status
                                          buffer)))
    (if (buffer-local-value 'agent--session-published-status-stale buffer)
        (propertize status 'face 'agent-session-stale-status)
      status)))

(defun agent--refresh-session-switcher ()
  "Refresh status text and ages when the session switcher is open."
  (when (and transient--prefix
             (eq (oref transient--prefix command) 'agent--session-switcher)
             (not (active-minibuffer-window)))
    (transient--refresh-transient)))

(defun agent--session-status (buffer)
  "Return what BUFFER's session is doing, or nil.
A status the agent published wins while it is current, that is, until
the next prompt.  Otherwise a status derived from the session's
activity wins while it is current, that is, from an activity of the
present busy spell.  Otherwise the more recent of the two is shown with
the face `agent-session-stale-status'."
  (with-current-buffer buffer
    (let ((derived agent--session-derived-status))
      (cond
       ((and agent--session-published-status
             (not agent--session-published-status-stale))
        agent--session-published-status)
       ((agent--derived-status-current-p derived)
        (cdr derived))
       ((agent--latest-stale-status derived)
        (propertize (agent--latest-stale-status derived)
                    'face 'agent-session-stale-status))))))

(defun agent--derived-status-current-p (derived)
  "Return non-nil when DERIVED describes the current buffer's busy spell.
DERIVED is a cons of an activity's float time and its text."
  (and derived
       (eq agent--session-state 'busy)
       agent--session-state-changed-at
       (>= (car derived) agent--session-state-changed-at)))

(defun agent--latest-stale-status (derived)
  "Return the newer of the published status and DERIVED's text, or nil.
DERIVED is a cons of an activity's float time and its text."
  (let ((published agent--session-published-status)
        (published-at (or agent--session-published-status-at 0)))
    (cond ((and published derived)
           (if (> (car derived) published-at) (cdr derived) published))
          (published)
          (derived (cdr derived)))))

(defun agent--refresh-derived-statuses ()
  "Refresh the derived status of every busy session."
  (dolist (buffer (agent--find-all-buffers))
    (when (eq (buffer-local-value 'agent--session-state buffer) 'busy)
      (agent--refresh-derived-status buffer))))

(defun agent--refresh-derived-status (buffer &rest _)
  "Store BUFFER's latest derived status and redisplay its mode line if new.
Extra arguments, as from `agent-session-state-change-functions', are
ignored, so a turn's last activity is caught when the session stops."
  (when (buffer-live-p buffer)
    (let ((status (with-demoted-errors "agent derived status: %S"
                    (run-hook-with-args-until-success
                     'agent-session-derived-status-functions buffer))))
      (when (and status
                 (not (equal status (buffer-local-value
                                     'agent--session-derived-status buffer))))
        (with-current-buffer buffer
          (setq agent--session-derived-status status)
          (force-mode-line-update))))))

;; `agent--session-status' includes the published status; an Emacs that
;; loaded an older agent has the published-status function here instead.
(remove-hook 'agent-session-state-summary-functions
             #'agent--session-published-status)
(add-hook 'agent-session-state-summary-functions #'agent--session-status t)
(add-hook 'agent-session-state-change-functions #'agent--refresh-derived-status)
(when (timerp agent--derived-status-timer)
  (cancel-timer agent--derived-status-timer))
(setq agent--derived-status-timer
      (run-with-timer agent--derived-status-interval
                      agent--derived-status-interval
                      #'agent--refresh-derived-statuses))
(when (timerp agent--session-switcher-timer)
  (cancel-timer agent--session-switcher-timer))
(setq agent--session-switcher-timer
      (run-with-timer 5 5 #'agent--refresh-session-switcher))

(defun agent--session-state-age (buffer)
  "Return time since BUFFER's last state transition, or an empty string."
  (when-let* ((since (buffer-local-value 'agent--session-state-changed-at buffer)))
    (let ((seconds (max 0 (floor (- (float-time) since)))))
      (cond ((< seconds 60) (format "%ds" seconds))
            ((< seconds 3600) (format "%dm" (/ seconds 60)))
            ((< seconds 86400) (format "%dh" (/ seconds 3600)))
            (t (format "%dd" (/ seconds 86400)))))))

(defun agent-session-state-summary (buffer)
  "Return BUFFER's published state description as a single line, or nil."
  (when-let* ((text (run-hook-with-args-until-success
                    'agent-session-state-summary-functions buffer))
              ((stringp text)))
    (let ((line (string-trim
                 (replace-regexp-in-string "[ \t\n\r\f\v]+" " " text))))
      (unless (string-empty-p line) line))))

(defun agent--session-detail-widths (name-pad account-pad)
  "Allocate summary columns after NAME-PAD and ACCOUNT-PAD display columns."
  (let* ((age (agent--session-column-width
               (lambda (buffer) (or (agent--session-state-age buffer) ""))))
         (state (agent--session-column-width
                 (lambda (buffer) (or (agent-session-state-summary buffer) ""))))
         (summary (agent--session-column-width
                   (lambda (buffer) (or (agent--session-annotation buffer) ""))))
         (available (max 0 (- (frame-width)
                              (agent--switcher-sessions-column-offset)
                              agent--switcher-suffix-padding
                              agent--switcher-session-key-width
                              name-pad account-pad
                              (agent--session-icon-overflow)
                              (if (> account-pad 0) 1 0)
                              agent--session-annotation-margin 3 age))))
    (when (or (> age 0) (> state 0))
      (when agent-session-annotation-max-width
        (setq summary (min summary agent-session-annotation-max-width)))
      (let ((summary-width (min summary
                                (max (/ available 2) (- available state)))))
        (list summary-width age (min state (- available summary-width)))))))

(defun agent--session-icon-overflow ()
  "Return extra display columns occupied by graphical backend icons."
  (if (not (display-graphic-p)) 0
    (let ((extra 0))
      (maphash (lambda (buffer _key)
                 (when (agent--session-listed-p buffer)
                   (let ((text (agent--session-label-base buffer)))
                     (setq extra
                           (max extra
                                (- (ceiling (/ (float (string-pixel-width text))
                                               (frame-char-width)))
                                   (string-width text)))))))
               agent--session-keys)
      extra)))

(defun agent--session-detail-label (buffer prefix annotation)
  "Join BUFFER's PREFIX, ANNOTATION, state age, and state description."
  (string-trim-right
   (concat prefix " "
           (mapconcat
            #'identity
            (cl-loop for text in (list (or annotation "")
                                      (or (agent--session-state-age buffer) "")
                                      (or (agent-session-state-summary buffer) ""))
                     for width in agent--session-detail-widths
                     when (> width 0)
                     collect (let ((cell (agent--pad-to
                                          (truncate-string-to-width
                                           text width nil nil t)
                                          width)))
                               (add-face-text-property
                                0 (length cell) 'agent-session-annotation t cell)
                               cell))
            " "))))

(defun agent--session-label-prefix (buffer name-pad account-pad)
  "Return BUFFER's name and account columns, padded and joined.
NAME-PAD and ACCOUNT-PAD are the display widths of the two columns.
A zero ACCOUNT-PAD leaves the account column out altogether, which is
what happens when no live session records an account."
  (let ((name (agent--pad-to (agent--session-label-base buffer) name-pad)))
    (if (zerop account-pad)
        name
      (concat name
              " "
              (agent--pad-to
               (propertize (agent--session-account-name buffer)
                           'face 'agent-session-account)
               account-pad)))))

(defun agent--pad-to (text width)
  "Return TEXT padded with spaces to WIDTH display columns.
TEXT already that wide, or wider, is returned unchanged."
  (concat text (make-string (max 0 (- width (string-width text))) ?\s)))

(defun agent--session-account-name (buffer)
  "Return the account recorded in BUFFER's session, or an empty string.
A backend with no accounts configured, and a session captured before
its account was known, leave the column blank rather than borrowing
the backend's own name for it."
  (or (when-let* ((session (agent-session buffer)))
        (agent-session-account session))
      ""))

(defun agent--session-label-pad ()
  "Return the width to pad session names to in the switcher.
The widest name in the menu, counting every live session and not only
the annotated ones, so that the columns to the right start clear of
every name on screen and no name runs past the column they share.  The
cost is that one long name pushes every account and annotation to the
right; that was chosen over a name column left ragged by the sessions
that have nothing after them."
  (agent--session-column-width #'agent--session-label-base))

(defun agent--session-account-pad ()
  "Return the width to pad session accounts to in the switcher.
Zero when no live session records an account, which drops the account
column instead of indenting every annotation past an empty one."
  (agent--session-column-width #'agent--session-account-name))

(defun agent--session-column-width (cell)
  "Return the width of the switcher column CELL fills.
CELL is called with a live session buffer and returns that session's
text for the column.  The width is the widest of those texts, and zero
when there are no sessions.  Assumes every backend's icon occupies one
column, since `string-width' counts an icon's image as the single
character it is displayed over however wide the image draws; a backend
whose icon renders wider than that would sit off the column shared by
the rest."
  (let ((widths (list 0)))
    (maphash (lambda (buf _key)
               (when (agent--session-listed-p buf)
                 (push (string-width (funcall cell buf)) widths)))
             agent--session-keys)
    (apply #'max widths)))

(defun agent--session-suffix-spec (buf key &optional name-pad account-pad)
  "Build a transient suffix spec for BUF bound to KEY.
NAME-PAD and ACCOUNT-PAD are the widths to pad the name and account
columns to, so that the columns line up across the switcher; nil pads
nothing."
  (let* ((backend (agent--detect-backend buf))
         (label (agent--session-label buf (or name-pad 0) (or account-pad 0)))
         (state (agent-session-display-state buf backend))
         (cmd (make-symbol (format "ai-switch-%s" key)))
         (spec (list key label cmd)))
    ;; A transient suffix's face must be a face name or a function
    ;; returning a face, so the list a snoozed session gets is wrapped.
    (when-let* ((face (agent--session-face buf state)))
      (setq spec (append spec (list :face (if (facep face)
                                               face
                                             (lambda (_suffix) face))))))
    (fset cmd (lambda () (interactive) (switch-to-buffer buf)))
    spec))

(defun agent--session-face (buffer state)
  "Return the face for session BUFFER in display STATE, or nil for none.
A snoozed session takes `agent-snoozed' over its state face's color
faded toward the default background, so the result is then a list of
faces.  In the switcher's snoozed view,
where every session listed is snoozed, the state face is used as it is."
  (let ((face (agent--session-state-face state)))
    (if (and (agent-session-snoozed-p buffer)
             (not agent--listing-snoozed))
        (if-let* ((faded (agent--faded-face face 'default)))
            (list 'agent-snoozed faded)
          'agent-snoozed)
      face)))

(defun agent--faded-face (face background)
  "Return FACE's foreground faded toward BACKGROUND's background.
The result is an anonymous face keeping `agent--snoozed-color-strength'
of FACE's color.  When either color is not known as RGB, as for a
terminal's unspecified background, return FACE itself, unfaded, so the
state still shows.  Return nil when FACE is nil."
  (when face
    (let ((fg (when-let* ((color (face-foreground face nil t)))
                (color-name-to-rgb color)))
          (bg (when-let* ((color (face-background background nil t)))
                (color-name-to-rgb color))))
      (if (and fg bg)
          (list :foreground
                (apply #'color-rgb-to-hex
                       (append (color-blend fg bg agent--snoozed-color-strength)
                               '(2))))
        face))))

(defun agent--session-state-face (state)
  "Return the session-switcher face for display STATE, or nil for none."
  (pcase state
    ('waiting 'agent-waiting)
    ('background-waiting 'agent-waiting-with-background)
    ('busy 'agent-busy)
    ('unknown 'agent-unknown)
    (_ nil)))

(defun agent--session-waiting-p (buffer &optional backend)
  "Return non-nil when BUFFER is blocked on user input.
BACKEND defaults to the detected backend."
  (memq (agent-session-display-state buffer backend)
        '(waiting background-waiting)))

(defun agent-session-display-state (buffer &optional backend)
  "Return the switcher display state for session BUFFER.
BACKEND defaults to the detected backend.  The result is one of the
symbols `busy', `waiting', `background-waiting', and `unknown'.

A session is waiting only when it is blocked on the user, meaning it
has stopped and will not proceed until the user submits something.
Being able to type into the prompt mid-turn is not waiting.

A backend whose `:status-unknown-p' reports that it cannot currently
tell the session's state displays it as `unknown' rather than guessing.
Backends that observe a protocol report authoritatively through
`:waiting-p' and `:busy-p', and those answers win.  Otherwise the
session-event state machine decides, and a session that has never
received an event displays as `unknown' rather than guessing.
Waiting sessions whose backend reports work via `:background-tasks-p'
display as `background-waiting'."
  (let ((backend (or backend (agent--detect-backend buffer)))
        (state (buffer-local-value 'agent--session-state buffer)))
    (cond
     ((agent--backend-status-unknown-p buffer backend) 'unknown)
     ((agent--backend-waiting-p buffer backend)
      (agent--waiting-display-state buffer backend))
     ((agent--backend-busy-p buffer backend) 'busy)
     ((eq state 'awaiting-input)
      (agent--waiting-display-state buffer backend))
     ((eq state 'unknown) 'unknown)
     (t 'busy))))

(defun agent--waiting-display-state (buffer backend)
  "Return the waiting display state for BUFFER according to BACKEND.
Sessions with reported background work are distinguished from idle ones."
  (if (agent--backend-background-tasks-p buffer backend)
      'background-waiting
    'waiting))

(defun agent--backend-waiting-p (buffer backend)
  "Return non-nil when BACKEND reports BUFFER is accepting input."
  (when-let* ((struct (and backend (agent-backend backend)))
              (fn (agent-backend-waiting-p struct)))
    (funcall fn buffer)))

(defun agent--backend-busy-p (buffer backend)
  "Return non-nil when BACKEND reports BUFFER is actively responding."
  (when-let* ((struct (and backend (agent-backend backend)))
              (fn (agent-backend-busy-p struct)))
    (funcall fn buffer)))

(defun agent--backend-status-unknown-p (buffer backend)
  "Return non-nil when BACKEND reports it cannot tell BUFFER's state."
  (when-let* ((struct (and backend (agent-backend backend)))
              (fn (agent-backend-status-unknown-p struct)))
    (funcall fn buffer)))

(defun agent--backend-background-tasks-p (buffer backend)
  "Return non-nil when BACKEND reports background work in BUFFER."
  (when-let* ((struct (and backend (agent-backend backend)))
              (fn (agent-backend-background-tasks-p struct)))
    (funcall fn buffer)))

;;;; Writing a prompt in a buffer

(defvar-local agent--compose-send-function nil
  "Function that sends the text written in this compose buffer.
`agent-compose-send' calls it in the buffer with the text, trimmed, and
its raw prefix argument.  The function takes the buffer off the screen
and kills it once the text is sent, with `agent--compose-done', and
signals an error to leave it as it is.")

(defconst agent--compose-display-action
  '((display-buffer-reuse-window display-buffer-below-selected)
    (window-height . 0.3))
  "How a compose buffer is shown when its command names no other way.")

(defvar-local agent--compose-display-action-function nil
  "Function that says how a compose buffer opened from this buffer is shown.
It is called with no argument, in the buffer the command that opens the
compose buffer was called from, and returns a `display-buffer' action,
or nil for `agent--compose-display-action'.  A buffer whose windows have
a layout of their own, such as the dashboard, sets it.")

(defvar-keymap agent-compose-mode-map
  :doc "Keymap for `agent-compose-mode'.")

;; The keys are set outside the `defvar-keymap', whose value form runs
;; only the first time: loading the package again in a running Emacs, as
;; an update does, would otherwise leave the keymap with the keys of the
;; old code.  Keys the user bound in the keymap stay.
(keymap-set agent-compose-mode-map "s-c" #'agent-compose-send)
(keymap-set agent-compose-mode-map "s-k" #'agent-compose-cancel)
(keymap-set agent-compose-mode-map "<remap> <yank>" #'agent-compose-yank)

(defconst agent--clipboard-image-types
  '((image/png . ".png") (image/jpeg . ".jpg") (image/tiff . ".tiff"))
  "The types of image read from the clipboard, each with its file extension.
The first type the clipboard offers is the one read.")

(defconst agent--clipboard-text-types
  '(STRING UTF8_STRING TEXT COMPOUND_TEXT text/plain
           text/plain\;charset=utf-8)
  "The types under which a clipboard offers plain text.")

(defconst agent--session-image-extensions '(".png" ".jpg")
  "The extensions of the image files a session can be given as they are.")

(define-derived-mode agent-compose-mode text-mode "Agent-Compose"
  "Mode for writing a prompt that a command of this package then sends.
\\[agent-compose-send] sends the text and \\[agent-compose-cancel] gives
it up.  Pasting, with \\[agent-compose-yank], attaches the image the
clipboard holds when it holds an image and no text, and
\\[agent-compose-attach-image] attaches it whatever else is there.")

(defun agent-compose-send (&optional arg)
  "Send the text written in the current buffer.
What sending does is up to the command that opened the buffer, which
also says what the raw prefix argument ARG means."
  (interactive "P")
  (unless agent--compose-send-function
    (user-error "Nothing sends the text of this buffer"))
  (funcall agent--compose-send-function (string-trim (buffer-string)) arg))

(defun agent-compose-cancel ()
  "Give up the text being written and close its buffer.
Text that is not blank is put on the kill ring first."
  (interactive)
  (let ((text (string-trim (buffer-string))))
    (unless (string-empty-p text)
      (kill-new text))
    (agent--compose-done (current-buffer))
    (message (if (string-empty-p text)
                 "Cancelled"
               "Cancelled; the text is on the kill ring"))))

(defun agent-compose-yank (&optional arg)
  "Paste as `yank' does, or attach the image the clipboard holds.
When the clipboard holds an image and no text, which `yank' would pass
over for the last text killed, attach the image as
`agent-compose-attach-image' does.  Otherwise call `yank' with the raw
prefix argument ARG."
  (interactive "*P")
  (if (agent--clipboard-image-alone-p)
      (agent-compose-attach-image)
    (yank arg)))

(defun agent-compose-attach-image ()
  "Save the image the clipboard holds and insert the name of its file.
The image goes to a temporary file only this user can read, which the
system's cleanup of temporary files removes in time.  The name of the
file is inserted at point, and a session sent a text that names the file
reads the image.  A PNG or JPEG image is saved as it is; another is
converted to PNG with `sips', which macOS provides."
  (interactive "*")
  (let ((file (agent--save-clipboard-image)))
    (agent--insert-file-name file)
    (message "Attached the image in the clipboard: %s" file)))

(defun agent--clipboard-image-alone-p ()
  "Return non-nil when the clipboard holds an image and no plain text."
  (let ((targets (agent--clipboard-targets)))
    (and (agent--clipboard-image-type targets)
         (not (seq-some (lambda (type) (memq type targets))
                        agent--clipboard-text-types)))))

(defun agent--clipboard-targets ()
  "Return the types of data the clipboard offers, as a list of symbols.
The list is empty where Emacs cannot ask, as on a text terminal."
  (let ((targets (gui-get-selection 'CLIPBOARD 'TARGETS)))
    (if (vectorp targets)
        (append targets nil)
      (ensure-list targets))))

(defun agent--clipboard-image-type (targets)
  "Return the type of image to read from a clipboard that offers TARGETS.
TARGETS is a list of symbols.  The type is the first of those in
`agent--clipboard-image-types' that is among them, or nil."
  (seq-find (lambda (type) (memq type targets))
            (mapcar #'car agent--clipboard-image-types)))

(defun agent--save-clipboard-image ()
  "Save the image the clipboard holds and return the name of its file.
The file is one a session can read, see `agent--session-image'.  Signal
a `user-error' when the clipboard holds no image."
  (let* ((type (agent--clipboard-image-type (agent--clipboard-targets)))
         (data (and type (gui-get-selection 'CLIPBOARD type))))
    (unless (and (stringp data) (not (string-empty-p data)))
      (user-error "The clipboard holds no image"))
    (agent--session-image
     (agent--save-image data (alist-get type agent--clipboard-image-types)))))

(defun agent--save-image (data extension)
  "Write image DATA to a new temporary file and return the name of the file.
DATA is a string of bytes and EXTENSION the extension of the file, with
its period.  Only this user can read the file, and the system's cleanup
of temporary files removes it."
  (let ((file (make-temp-file "agent-image-" nil extension))
        (coding-system-for-write 'binary))
    (write-region data nil file nil 'silent)
    file))

(defun agent--session-image (file)
  "Return an image file a session can read that holds the image in FILE.
That is FILE itself when its extension is among
`agent--session-image-extensions'.  Otherwise the image is converted to
PNG with `sips', FILE is deleted and the PNG file is returned.  Signal a
`user-error', and delete FILE, when the image cannot be converted."
  (if (member (file-name-extension file t) agent--session-image-extensions)
      file
    (unwind-protect
        (agent--convert-image-to-png file)
      (delete-file file))))

(defun agent--convert-image-to-png (file)
  "Convert the image in FILE to a new temporary PNG file and return its name.
The conversion is made by `sips', which macOS provides, and the PNG file
is one only this user can read, whatever `sips' made of its permissions.
Signal a `user-error' when that program is missing or fails."
  (let ((sips (or (executable-find "sips")
                  (user-error "No `sips' to convert the clipboard's %s image"
                              (upcase (file-name-extension file)))))
        (png (make-temp-file "agent-image-" nil ".png")))
    (unless (eq 0 (call-process sips nil nil nil
                                "-s" "format" "png" file "--out" png))
      (delete-file png)
      (user-error "Could not convert the image in the clipboard to PNG"))
    (set-file-modes png #o600)
    png))

(defun agent--insert-file-name (file)
  "Insert the name of FILE at point, with a space between it and other text."
  (unless (or (bolp) (memq (char-before) '(?\s ?\t)))
    (insert " "))
  (insert file)
  (unless (or (eolp) (memq (char-after) '(?\s ?\t)))
    (insert " ")))

(defun agent--compose-show (buffer &optional action)
  "Show compose BUFFER and select its window.
ACTION is a `display-buffer' action.  It defaults to what the function
in `agent--compose-display-action-function' returns in the current
buffer, and without one to `agent--compose-display-action'."
  (pop-to-buffer buffer
                 (or action
                     (and agent--compose-display-action-function
                          (funcall agent--compose-display-action-function))
                     agent--compose-display-action)))

(defun agent--compose-hide (buffer)
  "Take compose BUFFER off every window that shows it, and keep it.
A window made for it is deleted and one it took over shows what it
showed before, as `quit-restore-window' does, which also selects the
window that was selected before BUFFER was shown."
  (dolist (window (get-buffer-window-list buffer nil t))
    (quit-restore-window window 'bury)))

(defun agent--compose-done (buffer)
  "Take compose BUFFER off the screen and kill it."
  (agent--compose-hide buffer)
  (kill-buffer buffer))

;;;; New session from a prompt

(defcustom agent-new-session-backend nil
  "The backend of a session that `agent-new-session' starts.
A symbol that names a registered backend, such as `claude-code' or
`codex'.  With nil, or a backend that is not registered, the command
takes the backend of the session it is called from, and elsewhere the
first one registered.  The compose buffer names the backend it will
start, and `agent-new-session-next-backend' changes it there for that
one session: the choice is not remembered."
  :type '(choice (const :tag "That of the session at hand, else the first"
                        nil)
                 (symbol :tag "Backend"))
  :group 'agent)

(defcustom agent-new-session-models nil
  "The model of a session that `agent-new-session' starts, by backend.
An alist of (BACKEND . MODEL): BACKEND a symbol that names a backend and
MODEL the name its CLI takes, such as (claude-code . \"opus\").  A
backend with no entry starts with the model its CLI is set up to use.
`agent-new-session-set-model' changes the model in the compose buffer
for that one session: the choice is not remembered."
  :type '(alist :key-type (symbol :tag "Backend")
                :value-type (string :tag "Model"))
  :group 'agent)

(defcustom agent-new-session-efforts nil
  "The effort of a session that `agent-new-session' starts, by backend.
An alist of (BACKEND . EFFORT): BACKEND a symbol that names a backend
and EFFORT one of its reasoning effort levels, such as
\(claude-code . \"high\").  A backend with no entry starts at the effort
its CLI is set up to use.  `agent-new-session-set-effort' changes the
effort in the compose buffer for that one session: the choice is not
remembered."
  :type '(alist :key-type (symbol :tag "Backend")
                :value-type (string :tag "Effort"))
  :group 'agent)

(defconst agent--new-session-buffer-name "*agent-new-session*"
  "Name of the buffer in which the first prompt of a new session is written.")

(defvar-local agent--new-session-context nil
  "Where the session this compose buffer describes will run.
A plist.  `:backend' is the backend's name and `:directory' the
directory.  `:selection' is the account or pool chosen in the buffer,
or nil for the one `agent-start-session' takes for the directory.
`:model' and `:effort' are the model and the reasoning effort the
session starts with, each a string, or nil for the one the backend's CLI
is set up to use.")

(defvar-local agent--first-prompt nil
  "The first prompt of this session while its first turn has not begun.
A plist as `agent--new-session-context' describes, with the prompt
under `:text'.  `agent-new-session' sets it in the session it starts,
and `agent-session-event' clears it at the first event that shows a
turn of the session began or ended.  A session killed while it is set
never took its prompt, which `agent--return-first-prompt' then puts
back in a compose buffer.")

(defvar-keymap agent-new-session-mode-map
  :doc "Keymap for `agent-new-session-mode'.")

;; Set outside the `defvar-keymap' for the reason given at
;; `agent-compose-mode-map'.
(keymap-set agent-new-session-mode-map "s-b"
            #'agent-new-session-next-backend)
(keymap-set agent-new-session-mode-map "s-d"
            #'agent-new-session-set-directory)
(keymap-set agent-new-session-mode-map "s-a"
            #'agent-new-session-set-account)
(keymap-set agent-new-session-mode-map "s-o"
            #'agent-new-session-set-model)
(keymap-set agent-new-session-mode-map "s-e"
            #'agent-new-session-set-effort)

(define-derived-mode agent-new-session-mode agent-compose-mode "Agent-New"
  "Mode for writing the first prompt of a new session.
See `agent-new-session', which opens the buffer."
  (setq agent--compose-send-function #'agent--new-session-send))

;;;###autoload
(defun agent-new-session ()
  "Write the first prompt of a new session, which starts once it is sent.
A buffer opens below the selected window for the prompt.  Nothing is
asked: the session will run `agent-new-session-backend', which you set,
or without it the backend of the session this is called from, else the
first one registered; in the directory a session started from
here runs in; under the account that directory gets.  In the buffer
\\<agent-new-session-mode-map>\\[agent-new-session-next-backend] takes
the next backend, \\[agent-new-session-set-directory] another directory
and \\[agent-new-session-set-account] another account or pool; the echo
area then names all three.  \\[agent-new-session-set-model] gives the
session a model and \\[agent-new-session-set-effort] a reasoning effort,
which it has from its first turn; without them it starts with those of
`agent-new-session-models' and `agent-new-session-efforts', else with
the ones its CLI is set up to use.

\\<agent-compose-mode-map>\\[agent-compose-send] starts the session with
the text as its first prompt, out of sight: the windows stay as they are
and the echo area names the session, which is then found in the session
switcher.  With a prefix argument, or with no text, the session is shown
instead, as any new session is.  \\[agent-compose-cancel] gives the
prompt up.  A second session in a directory takes a free \"new-N\" name
without asking.

Text left unsent in the buffer is still there, with the backend,
directory, account, model and effort it was written for, when this is
called again."
  (interactive)
  (agent--compose-new-session (agent--new-session-default-context)))

(defun agent--compose-new-session (context &optional action)
  "Show the buffer in which a new session's first prompt is written.
CONTEXT, as `agent--new-session-context' describes, is where the
session will run unless the buffer holds a draft written for another.
ACTION is as for `agent--compose-show'."
  (agent--compose-show (agent--new-session-buffer context) action))

(defvar-local agent--new-session-context-function nil
  "Function that says where a session started from this buffer would run.
It is called with no argument and returns a context, as
`agent--new-session-context' describes, or nil to leave it to the
buffer's own backend and directory.  A buffer that stands for other
sessions, such as the dashboard, sets it.")

(defun agent--new-session-default-context ()
  "Return where a session started from the current buffer would run.
See `agent--new-session-context'.  No account is chosen, and the model
and effort are the backend's in `agent-new-session-models' and
`agent-new-session-efforts'.  A buffer says where itself with
`agent--new-session-context-function'."
  (let ((context
         (or (and agent--new-session-context-function
                  (funcall agent--new-session-context-function))
             (let ((backend (agent--new-session-default-backend)))
               (list :backend backend
                     :directory (or (agent--ambient-directory backend)
                                    (agent--session-source-directory
                                     default-directory))
                     :selection nil)))))
    (append context (agent--new-session-preset (plist-get context :backend)))))

(defun agent--new-session-preset (backend)
  "Return the model and effort a new session of BACKEND starts with.
A plist of `:model' and `:effort', each the backend's entry in
`agent-new-session-models' and `agent-new-session-efforts', or nil."
  (list :model (alist-get backend agent-new-session-models)
        :effort (alist-get backend agent-new-session-efforts)))

(defun agent--new-session-default-backend ()
  "Return the backend `agent-new-session' offers in the current buffer.
That is `agent-new-session-backend' when it names a registered backend,
else the buffer's own when it is a session, else the first one
registered.  What the command started last has no say: a backend chosen
for one session in the compose buffer is not the next session's."
  (or (agent--registered-backend agent-new-session-backend)
      (agent--detect-backend)
      (caar agent-backends)
      (user-error "No AI backends registered")))

(defun agent--registered-backend (backend)
  "Return BACKEND when it names a registered backend, else nil."
  (and backend (assq backend agent-backends) backend))

(defun agent--new-session-buffer (context)
  "Return the buffer in which a new session's first prompt is written.
A buffer that holds a draft keeps its text and its own context, and its
header line is made again, since the account and the settings it names
may have changed.  One that holds none is made ready for a session in
CONTEXT."
  (let ((buffer (get-buffer-create agent--new-session-buffer-name)))
    (if (agent--new-session-draft-p buffer)
        (with-current-buffer buffer
          (agent--new-session-set-context agent--new-session-context))
      (agent--new-session-prepare buffer context))
    buffer))

(defun agent--new-session-draft-p (buffer)
  "Return non-nil when BUFFER holds text written for a new session."
  (with-current-buffer buffer
    (and (derived-mode-p 'agent-new-session-mode)
         agent--new-session-context
         (not (string-blank-p (buffer-string))))))

(defun agent--new-session-prepare (buffer context)
  "Make BUFFER an empty compose buffer for a new session in CONTEXT."
  (with-current-buffer buffer
    (agent-new-session-mode)
    (erase-buffer)
    (agent--new-session-set-context context)))

(defun agent--new-session-set-context (context)
  "Make CONTEXT where the current compose buffer's session will run.
CONTEXT is as `agent--new-session-context' describes.  The header line
is made to show it."
  (setq agent--new-session-context context
        header-line-format (agent--new-session-header context)))

(defun agent--new-session-header (context)
  "Return the header line of a compose buffer for a new session in CONTEXT.
CONTEXT is as `agent--new-session-context' describes.  The header gives
each setting with its value and then the key that changes it, and after
them the keys that act on the prompt, which are the part to lose in a
window too narrow for it all.  The directory goes by its last component;
the echo area names it in full when a setting changes.  Percent signs
are doubled, since a header line reads them as constructs."
  (let ((settings (agent--new-session-effective-settings context)))
    (string-replace
     "%" "%%"
     (string-join
      (append
       (mapcar
        (pcase-lambda (`(,name ,value ,command))
          (format "%s: %s (%s)" name value
                  (agent--key-text 'agent-new-session-mode-map command)))
        `(("dir" ,(agent--new-session-directory-label context)
           agent-new-session-set-directory)
          ("account" ,(agent--new-session-account-name context)
           agent-new-session-set-account)
          ("backend" ,(agent--backend-name (plist-get context :backend))
           agent-new-session-next-backend)
          ("model" ,(or (plist-get settings :model) "default")
           agent-new-session-set-model)
          ("effort" ,(or (plist-get settings :effort) "default")
           agent-new-session-set-effort)))
       (list (format "start (%s, %s shows it)"
                     (agent--key-text 'agent-compose-mode-map
                                      'agent-compose-send)
                     (agent--key-text 'global-map 'universal-argument))
             (format "cancel (%s)"
                     (agent--key-text 'agent-compose-mode-map
                                      'agent-compose-cancel))))
      ", "))))

(defun agent--key-text (map command)
  "Return the key that runs COMMAND in the keymap MAP names, as help shows it."
  (substitute-command-keys (format "\\<%s>\\[%s]" map command)))

(defun agent--new-session-directory-label (context)
  "Return the last component of the directory of CONTEXT.
The home directory and the root are named as they are abbreviated."
  (let* ((directory (directory-file-name
                     (abbreviate-file-name (plist-get context :directory))))
         (name (file-name-nondirectory directory)))
    (if (string-empty-p name) directory name)))

(defun agent--new-session-account-name (context)
  "Return the name of the account or pool a session in CONTEXT gets.
\"none\" stands for a backend without accounts, and \"default\" for one
whose accounts have none selected."
  (cond ((agent--new-session-selection context))
        ((agent-account-list (plist-get context :backend)) "default")
        (t "none")))

(defun agent--new-session-effective-settings (context)
  "Return the model and effort a session in CONTEXT will start with.
A plist of `:model' and `:effort'.  What CONTEXT does not set is what the
backend says its CLI is set up to use, with its `:start-defaults', or nil
when it does not say."
  (let* ((backend (plist-get context :backend))
         (model (plist-get context :model))
         (effort (plist-get context :effort))
         (function (agent-backend-start-defaults (agent-backend backend)))
         (defaults (and function
                        (not (and model effort))
                        (funcall function
                                 (agent--new-session-settings-account context)
                                 (plist-get context :directory)
                                 model))))
    (list :model (or model (plist-get defaults :model))
          :effort (or effort (plist-get defaults :effort)))))

(defun agent--new-session-settings-account (context)
  "Return the account whose settings a session in CONTEXT would read, or nil.
A pool stands for its first member: which one the session gets is decided
as it starts, and the members of a pool share their model and effort."
  (let ((backend (plist-get context :backend))
        (selection (agent--new-session-selection context)))
    (if (and selection (agent-account-pool-p backend selection))
        (car (agent-account-pool-members backend selection))
      selection)))

(defun agent--backend-name (backend)
  "Return the name BACKEND goes by in text: its label, else its symbol."
  (or (when-let* ((struct (agent-backend backend)))
        (agent-backend-label struct))
      (symbol-name backend)))

(defun agent--new-session-account-label (context)
  "Return how the account of a session in CONTEXT is named to the user.
That is the account or pool chosen in the buffer, marked as chosen, else
the one the directory gets: the one its rule names, else the current
selection, else the backend's default.  A pool is named and not routed,
which happens when the session starts.  Nil when the backend has no
accounts."
  (if-let* ((chosen (plist-get context :selection)))
      (format "%s, chosen here" chosen)
    (when (agent-account-list (plist-get context :backend))
      (or (agent--new-session-selection context)
          "the default account"))))

(defun agent--new-session-selection (context)
  "Return the account or pool a session in CONTEXT gets, or nil for none.
That is the one chosen in the buffer, else the one the directory's rule
names, else the current selection."
  (let ((backend (plist-get context :backend)))
    (or (plist-get context :selection)
        (and (agent-account-list backend)
             (or (agent-account-directory-selection
                  backend (plist-get context :directory))
                 (agent-account-current backend))))))

(defun agent-new-session-next-backend ()
  "Make the session being written run the next registered backend.
An account chosen in the buffer is dropped, since accounts belong to a
backend, and so are its model and effort, for those the next backend has
in `agent-new-session-models' and `agent-new-session-efforts'."
  (interactive)
  (let* ((context (agent--new-session-current-context))
         (names (mapcar #'car agent-backends))
         (next (or (cadr (memq (plist-get context :backend) names))
                   (car names))))
    (if (eq next (plist-get context :backend))
        (message "No other backend is registered")
      (apply #'agent--new-session-change :backend next :selection nil
             (agent--new-session-preset next)))))

(defun agent--new-session-current-context ()
  "Return where the current compose buffer's session will run.
Signal a `user-error' in a buffer that is not writing a new session."
  (or (and (derived-mode-p 'agent-new-session-mode)
           agent--new-session-context)
      (user-error "This buffer is not writing a new session")))

(defun agent--new-session-change (&rest changes)
  "Apply CHANGES to where the current compose buffer's session will run.
CHANGES is a plist of the keys `agent--new-session-context' describes.
The header line shows them, and the echo area says in full what the
session will be."
  (let ((context (copy-sequence (agent--new-session-current-context))))
    (while changes
      (setq context (plist-put context (pop changes) (pop changes))))
    (agent--new-session-set-context context)
    (message "%s" (agent--new-session-description context))))

(defun agent--new-session-description (context)
  "Return a sentence that says what session CONTEXT describes.
A model or an effort is named only when the session is given one."
  (let ((account (agent--new-session-account-label context))
        (model (plist-get context :model))
        (effort (plist-get context :effort)))
    (format "New %s session in %s%s%s%s"
            (agent--backend-name (plist-get context :backend))
            (abbreviate-file-name (plist-get context :directory))
            (if account (concat " as " account) "")
            (if model (concat ", on " model) "")
            (if effort (format ", at %s effort" effort) ""))))

(defun agent-new-session-set-directory (directory)
  "Make the session being written run in DIRECTORY.
A directory inside a package's build tree stands for the source it was
built from, as for any session.  An account chosen in the buffer is
kept."
  (interactive
   (list (read-directory-name
          "Start the session in: "
          (plist-get (agent--new-session-current-context) :directory) nil t)))
  (agent--new-session-current-context)
  (let ((directory (agent--session-source-directory
                    (file-name-as-directory (expand-file-name directory)))))
    (agent--check-start-directory directory)
    (agent--new-session-change :directory directory)))

(defun agent-new-session-set-account (selection)
  "Make the session being written run under SELECTION.
SELECTION names an account or a pool of the session's backend, or is nil
for the account the session's directory gets."
  (interactive (list (agent--new-session-read-selection)))
  (let ((backend (plist-get (agent--new-session-current-context) :backend)))
    (unless (or (null selection)
                (member selection (agent-account-selection-names backend)))
      (user-error "No %s account or pool named `%s'" backend selection))
    (agent--new-session-change :selection selection)))

(defconst agent--new-session-own-account "the directory's own"
  "What `agent-new-session-set-account' offers for no chosen account.")

(defun agent--new-session-read-selection ()
  "Read the account or pool of the session being written, or nil for none.
Nil stands for the account the session's directory gets."
  (let* ((backend (plist-get (agent--new-session-current-context) :backend))
         (names (or (agent-account-selection-names backend)
                    (user-error "%s has no accounts configured"
                                (agent--backend-name backend))))
         (choice (completing-read
                  (format "%s account: " (agent--backend-name backend))
                  (agent-account--selection-table
                   backend (cons agent--new-session-own-account names))
                  nil t)))
    (unless (equal choice agent--new-session-own-account)
      choice)))

(defconst agent--new-session-own-setting "the CLI's own"
  "What the compose buffer offers for no chosen model or effort.")

(defun agent-new-session-set-model (model)
  "Make the session being written start with MODEL.
MODEL is a name the backend's CLI takes, or nil for the model the CLI is
set up to use.  Interactively the backend's models are offered, and any
other name may be typed.  An effort chosen in the buffer is kept when
MODEL has that level, and dropped when it has not."
  (interactive (list (agent--new-session-read-setting
                      "model" (agent--new-session-models) nil)))
  (let ((effort (plist-get (agent--new-session-current-context) :effort)))
    (agent--new-session-models)
    (agent--new-session-change
     :model model
     :effort (and effort
                  (car (member effort (agent--new-session-efforts model)))))))

(defun agent-new-session-set-effort (effort)
  "Make the session being written start at reasoning effort EFFORT.
EFFORT is one of the levels of the session's model, or nil for the
effort the backend's CLI is set up to use."
  (interactive
   (list (agent--new-session-read-setting
          "effort"
          (agent--new-session-efforts
           (plist-get (agent--new-session-current-context) :model))
          t)))
  (let ((levels (agent--new-session-efforts
                 (plist-get (agent--new-session-current-context) :model))))
    (unless (or (null effort) (member effort levels))
      (user-error "No effort level named `%s': the levels are %s"
                  effort (string-join levels ", ")))
    (agent--new-session-change :effort effort)))

(defun agent--new-session-models ()
  "Return the models the backend of the session being written offers.
Signal a `user-error' when its sessions take no model as they start."
  (let ((backend (plist-get (agent--new-session-current-context) :backend)))
    (funcall (or (agent-backend-models (agent-backend backend))
                 (user-error "A %s session takes no model as it starts"
                             (agent--backend-name backend))))))

(defun agent--new-session-efforts (model)
  "Return the effort levels of MODEL for the session being written.
MODEL is a model's name, or nil for the one the backend's CLI is set up
to use.  Signal a `user-error' when the backend's sessions take no
effort as they start."
  (let ((backend (plist-get (agent--new-session-current-context) :backend)))
    (funcall (or (agent-backend-efforts (agent-backend backend))
                 (user-error "A %s session takes no effort as it starts"
                             (agent--backend-name backend)))
             model)))

(defun agent--new-session-read-setting (what choices require-match)
  "Read the WHAT of the session being written among CHOICES, or nil.
WHAT is the word the prompt names the setting by.  Nil stands for the
one the backend's CLI is set up to use, which is offered first.  A text
that is not among CHOICES is refused when REQUIRE-MATCH is non-nil."
  (let* ((backend (plist-get (agent--new-session-current-context) :backend))
         (choice (completing-read
                  (format "%s %s: " (agent--backend-name backend) what)
                  (agent--new-session-setting-table
                   (cons agent--new-session-own-setting choices))
                  nil require-match)))
    (unless (or (string-empty-p choice)
                (equal choice agent--new-session-own-setting))
      choice)))

(defun agent--new-session-setting-table (choices)
  "Return a completion table of CHOICES that keeps them in their order."
  (lambda (string predicate action)
    (if (eq action 'metadata)
        '(metadata (display-sort-function . identity)
                   (cycle-sort-function . identity))
      (complete-with-action action choices string predicate))))

(defun agent--new-session-send (text arg)
  "Start the session the current compose buffer describes.
TEXT is its first prompt, and the empty string starts it with none.  The
session starts out of sight, by `agent--call-out-of-sight', unless ARG
is non-nil or TEXT is empty, when it is shown as any new session is.

Nothing is started with a prompt while the anger lock is active, which
would hold the prompt back: the buffer is left as it is.  Otherwise the
buffer leaves the screen before the session starts, so that the session
starts from the window the prompt was written from, and is killed once
the session has started.  When the start fails or is quit, the buffer is
shown again with its text and the error is signaled."
  (let ((compose (current-buffer))
        (context (agent--new-session-current-context))
        (prompt (unless (string-empty-p text) text)))
    (when-let* ((refusal (and prompt (agent-anger-lock-refusal))))
      (user-error "No session started: %s" refusal))
    (agent--compose-hide compose)
    (let ((session (condition-case err
                       (with-current-buffer (window-buffer)
                         (agent--new-session-start context prompt
                                                   (or arg (not prompt))))
                     ((error quit)
                      (agent--compose-show compose)
                      (signal (car err) (cdr err))))))
      (kill-buffer compose)
      (agent--new-session-started session context prompt
                                  (or arg (not prompt))))))

(defun agent--new-session-start (context prompt shown)
  "Start a session in CONTEXT with first prompt PROMPT; return its buffer.
CONTEXT is as `agent--new-session-context' describes and PROMPT a string
or nil.  The session is shown when SHOWN is non-nil and otherwise starts
out of sight.  Nothing is asked either way: a second session in the
directory takes a free \"new-N\" name.  The backend is passed the model
and the effort CONTEXT sets, and neither key otherwise."
  (let* ((backend (plist-get context :backend))
         (directory (plist-get context :directory))
         (selection (plist-get context :selection))
         (session (agent-session-create
                   :backend backend
                   :directory directory
                   :account (and selection
                                 (agent--selected-account backend selection))
                   :instance (agent--free-instance-name backend directory
                                                        "new")))
         (options (append (list :initial-prompt prompt)
                          (agent--new-session-start-settings context))))
    (if shown
        (apply #'agent-start-session session options)
      (apply #'agent--call-out-of-sight #'agent-start-session session
             options))))

(defun agent--new-session-start-settings (context)
  "Return the start options for the model and effort CONTEXT names.
A plist of `:model' and `:effort', with only the ones CONTEXT sets: a
backend that takes neither is never passed a key it does not know."
  (append (when-let* ((model (plist-get context :model)))
            (list :model model))
          (when-let* ((effort (plist-get context :effort)))
            (list :effort effort))))

(defun agent--call-out-of-sight (function &rest arguments)
  "Call FUNCTION with ARGUMENTS and leave the screen as it was.
Return what FUNCTION returns.  This is how a session is started that
nobody is to see start: nothing is asked, since `agent-inhibit-prompts'
is bound, and the windows, the current buffer and its point are as they
were afterwards.  Point is kept apart from the windows: putting a window
back moves the point of its buffer to the window's, and a caller with
point on a task's heading must still have it there.

Buffers are not kept from being displayed while FUNCTION runs.  A
backend may show its new buffer in a window and then delete that window,
as claude-code.el does for a vterm session, and with nothing displayed
the window it deleted would be the selected one."
  (save-excursion
    (save-window-excursion
      (let ((agent-inhibit-prompts t))
        (apply function arguments)))))

(defun agent--new-session-started (buffer context prompt shown)
  "Record that session BUFFER was started in CONTEXT with PROMPT.
PROMPT is kept until the session takes it, see `agent--first-prompt',
and unless SHOWN is non-nil the echo area names the session nobody saw
start."
  (when prompt
    (agent--keep-first-prompt
     buffer (plist-put (copy-sequence context) :text prompt)))
  (unless shown
    (message "Started %s in %s"
             (agent-display-name buffer)
             (abbreviate-file-name (plist-get context :directory)))))

(defun agent--keep-first-prompt (buffer kept)
  "Keep KEPT as the first prompt session BUFFER has yet to take.
KEPT is a value of `agent--first-prompt'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq agent--first-prompt kept)
      (add-hook 'kill-buffer-hook #'agent--return-first-prompt nil t))))

(defun agent--forget-first-prompt (buffer)
  "Forget the first prompt kept for session BUFFER, which has taken it."
  (when (buffer-local-value 'agent--first-prompt buffer)
    (with-current-buffer buffer
      (setq agent--first-prompt nil)
      (remove-hook 'kill-buffer-hook #'agent--return-first-prompt t))))

(defun agent--return-first-prompt ()
  "Put the first prompt the current session never took in a compose buffer.
This runs as the session's buffer is killed.  A session that ends before
its first turn, because its CLI could not start or was closed at a
dialog, would take with it a prompt nobody else holds.  The text goes
back to a compose buffer for the same backend, directory and account,
which is not shown, and the echo area says where it is.  Nothing is
done for a session another takes the place of.  An error is reported and
not signaled, since it would keep the buffer from being killed."
  (when (and agent--first-prompt (not agent-session-being-replaced))
    (let ((kept agent--first-prompt)
          (name (buffer-name)))
      (setq agent--first-prompt nil)
      (with-demoted-errors "agent: a first prompt could not be put back: %S"
        (message "agent: %s ended before its first turn; its prompt is in %s"
                 name (buffer-name (agent--new-session-draft kept)))))))

(defun agent--new-session-draft (kept)
  "Return a compose buffer that holds the first prompt KEPT, not shown.
KEPT is a value of `agent--first-prompt'.  The buffer is the one
`agent-new-session' shows, unless that holds a draft already, and then a
new one."
  (let* ((usual (get-buffer agent--new-session-buffer-name))
         (buffer (if (and usual (agent--new-session-draft-p usual))
                     (generate-new-buffer agent--new-session-buffer-name)
                   (get-buffer-create agent--new-session-buffer-name))))
    (with-current-buffer buffer
      (agent-new-session-mode)
      (erase-buffer)
      (insert (plist-get kept :text))
      (agent--new-session-set-context
       (list :backend (plist-get kept :backend)
             :directory (plist-get kept :directory)
             :selection (plist-get kept :selection)
             :model (plist-get kept :model)
             :effort (plist-get kept :effort))))
    buffer))

;;;; Tab bar

(defvar agent--tab-bar-timer nil
  "Timer that re-renders the tab bar when a session changes.")

(defvar agent--tab-bar-signature nil
  "The value of `agent--tab-bar-counts' the tab bar last showed.
Compared by `agent--tab-bar-refresh' against the current value, so that
the tab bar is re-rendered only when a count changed.")

(defvar agent--tab-bar-format-successor nil
  "The `tab-bar-format' entry that followed the sessions segment when removed.")

(defvar agent--tab-bar-added-align-right nil
  "Non-nil when `agent-tab-bar-mode' added `tab-bar-format-align-right'.")

(defconst agent--tab-bar-states
  '((waiting . "waiting")
    (background-waiting . "waiting with background work")
    (busy . "busy")
    (unknown . "in an unknown state")
    (snoozed . "snoozed"))
  "What the tab bar counts, each a cons (STATE . DESCRIPTION).
STATE is a display state, or `snoozed' for the snoozed sessions, which
are counted apart whatever their state.  The counts are shown in this
order.")

;;;###autoload
(define-minor-mode agent-tab-bar-mode
  "Show in the tab bar how many AI sessions are in each state.
Three counts are shown, each in the face `agent-select-session' gives
that state: sessions waiting for input in `agent-waiting', sessions
waiting while background work runs in `agent-waiting-with-background',
and sessions working on a turn in `agent-busy'.  A fourth, in
`agent-unknown', counts sessions never observed and is shown only when
there are some.  The last, in `agent-snoozed', counts the snoozed
sessions, which are left out of the other counts whatever their state.
Nothing is shown while there is no session.  Clicking the counts opens
`agent-menu', which lists the sessions themselves.  The segment is
inserted into `tab-bar-format' before any right-aligned entries."
  :global t
  :group 'agent
  (if agent-tab-bar-mode
      (progn
        (agent--tab-bar-insert-format)
        (agent--tab-bar-install))
    (when agent--tab-bar-timer
      (cancel-timer agent--tab-bar-timer)
      (setq agent--tab-bar-timer nil))
    (agent--tab-bar-remove-format))
  (setq agent--tab-bar-signature nil)
  (force-mode-line-update t))

(defun agent--tab-bar-install ()
  "Start the refresh timer of `agent-tab-bar-mode'.
The timer replaces any timer already running the refresh, so the end of
this file calls this when the file is loaded while the mode is on: an
Emacs that turned the mode on with an older version of the file then
runs this version's timer, without the mode being toggled.  The segment
is put into `tab-bar-format' only when the mode is turned on, never by
loading the file."
  (cancel-function-timers #'agent--tab-bar-refresh)
  (setq agent--tab-bar-timer
        (run-with-timer agent-tab-bar-refresh-interval
                        agent-tab-bar-refresh-interval
                        #'agent--tab-bar-refresh)))

(defun agent--tab-bar-insert-format ()
  "Insert `agent-tab-bar-format-sessions' into `tab-bar-format'.
The segment goes back before the entry it preceded when the mode was
last turned off, so that turning the mode off and on keeps the order;
otherwise it goes before any right-aligned entries.  When
`tab-bar-format' has no `tab-bar-format-align-right', add one at the
end, so that the entries it is pushed against stay on the right."
  (unless (memq 'agent-tab-bar-format-sessions tab-bar-format)
    (let* ((tail (or (memq agent--tab-bar-format-successor tab-bar-format)
                     (memq 'tab-bar-format-align-right tab-bar-format)))
           (head (take (- (length tab-bar-format) (length tail))
                       tab-bar-format)))
      (unless (memq 'tab-bar-format-align-right tab-bar-format)
        (setq agent--tab-bar-added-align-right t
              tail (append tail '(tab-bar-format-align-right))))
      (setq tab-bar-format
            (append head '(agent-tab-bar-format-sessions) tail)))))

(defun agent--tab-bar-remove-format ()
  "Remove the sessions segment, and any alignment it added, from the tab bar.
Remember the entry after the segment, for `agent--tab-bar-insert-format'."
  (setq agent--tab-bar-format-successor
        (cadr (memq 'agent-tab-bar-format-sessions tab-bar-format)))
  (setq tab-bar-format (delq 'agent-tab-bar-format-sessions
                             (copy-sequence tab-bar-format)))
  ;; Entries added after the alignment since then rely on it, so it stays.
  (when (and agent--tab-bar-added-align-right
             (eq (car (last tab-bar-format)) 'tab-bar-format-align-right))
    (setq tab-bar-format (delq 'tab-bar-format-align-right tab-bar-format)
          agent--tab-bar-added-align-right nil)))

(defun agent--tab-bar-counts ()
  "Return the number of sessions in each of `agent--tab-bar-states'.
The result is a list of numbers in the order of that constant.  A
snoozed session is set aside as not actionable, so it is counted as
snoozed and not under its state."
  (let ((counts (mapcar (lambda (state) (cons (car state) 0))
                        agent--tab-bar-states)))
    (maphash (lambda (buf _key)
               (when (buffer-live-p buf)
                 (when-let* ((cell (assq (if (agent-session-snoozed-p buf)
                                             'snoozed
                                           (agent-session-display-state buf))
                                         counts)))
                   (setcdr cell (1+ (cdr cell))))))
             agent--session-keys)
    (mapcar #'cdr counts)))

(defun agent-tab-bar-format-sessions ()
  "Return a tab-bar item counting the AI sessions in each state.
The item shows one number for each of `agent--tab-bar-states', in the
face of its state, `agent-snoozed' for the snoozed sessions; the count
of sessions in an unknown state is left out while it is zero.  Invoking
the item calls `agent-menu'.  Return nil when there is no session.
For use in `tab-bar-format'; see `agent-tab-bar-mode'."
  (let ((counts (agent--tab-bar-counts)))
    (setq agent--tab-bar-signature counts)
    (when (seq-some #'cl-plusp counts)
      (let ((shown (seq-remove
                    (pcase-lambda (`(,state . ,count))
                      (and (eq state 'unknown) (zerop count)))
                    (cl-mapcar #'cons
                               (mapcar #'car agent--tab-bar-states)
                               counts))))
        `((agent-sessions
           menu-item
           ,(concat " "
                    (mapconcat
                     (pcase-lambda (`(,state . ,count))
                       (propertize (number-to-string count)
                                   'face (if (eq state 'snoozed)
                                             'agent-snoozed
                                           (agent--session-state-face
                                            state))))
                     shown " ")
                    " ")
           agent-menu
           :help ,(concat
                   (mapconcat
                    (pcase-lambda (`(,state . ,count))
                      (format "%d %s" count
                              (alist-get state agent--tab-bar-states)))
                    shown ", ")
                   "; click to list the sessions")))))))

(defun agent--tab-bar-refresh ()
  "Re-render the tab bar if a count changed since it was last shown."
  (unless (equal (agent--tab-bar-counts) agent--tab-bar-signature)
    (force-mode-line-update t)))

;;;; Snoozing

(defun agent-session-snoozed-p (buffer)
  "Return non-nil when session BUFFER is snoozed."
  (buffer-local-value 'agent--snoozed buffer))

;;;###autoload
(defun agent-toggle-snooze (&optional buffer hours)
  "Snooze session BUFFER, or unsnooze it when it is already snoozed.
BUFFER defaults to the current session buffer, and is prompted for
when the current buffer is not a session or with a prefix argument.
When snoozing, HOURS bounds the snooze: after that many hours the
session unsnoozes by itself, firing the ready alert at that point if
it is waiting for input.  Interactively, HOURS is read from the
minibuffer; leave it blank to snooze indefinitely, as a nil HOURS
does.  A snoozed session is set aside as not actionable for now: the
switcher lists it last in `agent-snoozed' over its faded state color,
`agent-jump-to-waiting' skips it, and it fires no ready alert, while
its key and its buffer stay as they were.  The snooze, with what is
left of its duration, survives `agent-restart' and is recorded by
`agent-save-session-group' and the session registry, so restoring the
session restores it too."
  (interactive
   (let ((buf (agent--resolve-session-buffer
               (and current-prefix-arg (agent--read-session-buffer)))))
     (list buf (unless (agent-session-snoozed-p buf)
                 (agent--read-snooze-hours)))))
  (let* ((buf (agent--resolve-session-buffer buffer))
         (snoozed (not (agent-session-snoozed-p buf))))
    (agent--set-snoozed buf snoozed (and snoozed hours (* hours 3600)))
    (message "%s %s" (agent-display-name buf)
             (cond ((and snoozed hours)
                    (format "snoozed for %s hour%s" hours
                            (if (= hours 1) "" "s")))
                   (snoozed "snoozed")
                   (t "unsnoozed")))))

(defun agent--set-snoozed (buffer snoozed &optional seconds)
  "Snooze session BUFFER when SNOOZED is non-nil, and unsnooze it otherwise.
A snooze given SECONDS ends by itself after that many seconds; without
them it is indefinite.  Any pending expiry is cancelled first."
  (with-current-buffer buffer
    (agent--cancel-snooze-timer)
    (setq agent--snoozed (and snoozed t))
    (when (and snoozed seconds)
      (setq agent--snooze-timer
            (run-at-time seconds nil #'agent--snooze-expire buffer))))
  (agent--schedule-session-registry-save))

(defun agent--snooze-remaining (buffer)
  "Return the seconds left in session BUFFER's timed snooze, or nil.
Return nil when BUFFER is not snoozed or its snooze is indefinite."
  (when-let* ((timer (buffer-local-value 'agent--snooze-timer buffer)))
    (- (timer-until timer nil))))

(defun agent--read-snooze-hours ()
  "Read a snooze duration in hours, or nil for an indefinite snooze."
  (let ((input (string-trim
                (read-string "Snooze for hours (blank for indefinitely): "))))
    (unless (string-empty-p input)
      (let ((hours (string-to-number input)))
        (unless (> hours 0)
          (user-error "Snooze duration must be a positive number of hours"))
        hours))))

(defun agent--cancel-snooze-timer ()
  "Cancel the current buffer's pending snooze-expiry timer, if any."
  (when agent--snooze-timer
    (cancel-timer agent--snooze-timer)
    (setq agent--snooze-timer nil)))

(defun agent--snooze-expire (buffer)
  "End session BUFFER's timed snooze.
Runs from the timer armed by `agent-toggle-snooze': clears the snoozed
mark and fires the ready alert that snoozing suppressed when the
session is waiting for input."
  (when (and (buffer-live-p buffer) (agent-session-snoozed-p buffer))
    (with-current-buffer buffer
      (setq agent--snoozed nil)
      (setq agent--snooze-timer nil))
    (agent--schedule-session-registry-save)
    (when (agent--session-waiting-p buffer)
      (agent--session-notify-ready buffer))))

;;;; Wake-ups

(defun agent-session-accepts-wake-ups-p (buffer)
  "Return non-nil when session BUFFER accepts wake-ups from external tools.
Tools that submit unrequested prompts to idle sessions consult this
before waking BUFFER."
  (buffer-local-value 'agent--accepts-wake-ups buffer))

;;;###autoload
(defun agent-toggle-wake-ups (&optional buffer)
  "Let external tools wake session BUFFER, or stop letting them.
BUFFER defaults to the current session buffer, and is prompted for
when the current buffer is not a session or with a prefix argument.
Sessions accept no wake-ups until this turns them on.  Like a snooze,
the setting survives `agent-restart' and restoring the session."
  (interactive
   (list (agent--resolve-session-buffer
          (and current-prefix-arg (agent--read-session-buffer)))))
  (let ((buf (agent--resolve-session-buffer buffer)))
    (with-current-buffer buf
      (setq agent--accepts-wake-ups (not agent--accepts-wake-ups))
      (force-mode-line-update)
      (agent--schedule-session-registry-save)
      (message "%s %s wake-ups" (agent-display-name buf)
               (if agent--accepts-wake-ups "accepts" "no longer accepts")))))

(defun agent-open-review-file (&optional buffer)
  "Open the review file of session BUFFER.
BUFFER defaults to the current session buffer, and is prompted for
when the current buffer is not a session or with a prefix argument.
The file comes from `agent-review-file-function'."
  (interactive
   (list (agent--resolve-session-buffer
          (and current-prefix-arg (agent--read-session-buffer)))))
  (find-file (agent--review-file (agent--resolve-session-buffer buffer))))

(defun agent-process-review-file (&optional buffer)
  "Ask session BUFFER to act on the user's comments in its review file.
Save the review file first if a buffer visits it with unsaved changes,
then submit `agent-review-process-prompt' with the file's name.  BUFFER
defaults to the current session buffer, and is prompted for when the
current buffer is not a session or with a prefix argument."
  (interactive
   (list (agent--resolve-session-buffer
          (and current-prefix-arg (agent--read-session-buffer)))))
  (let* ((buf (agent--resolve-session-buffer buffer))
         (file (agent--review-file buf)))
    (when-let* ((visiting (find-buffer-visiting file)))
      (with-current-buffer visiting
        (when (buffer-modified-p) (save-buffer))))
    (let ((outcome (agent--submit-for-command
                    (format agent-review-process-prompt file) buf)))
      (display-buffer buf)
      (when (eq outcome 'sent)
        (message "Asked %s to process %s" (agent-display-name buf)
                 (abbreviate-file-name file))))))

(defun agent--review-file (buffer)
  "Return session BUFFER's review file, or signal a user error."
  (unless agent-review-file-function
    (user-error "Set `agent-review-file-function' to use review files"))
  (or (funcall agent-review-file-function buffer)
      (user-error "%s has no review file" (agent-display-name buffer))))

;;;; Buffer protection

(defun agent-protect-buffer ()
  "Prompt for confirmation before killing AI session buffers.
Returns t if the buffer should be killed, nil otherwise."
  (or (not agent-protect-buffers)
      (not (agent--detect-backend (current-buffer)))
      (not (process-live-p (get-buffer-process (current-buffer))))
      (yes-or-no-p "Kill AI session buffer? ")))

;;;; Session exit

(defun agent-kill-session-buffer ()
  "Kill the current AI session buffer, bypassing confirmation.
Terminates the CLI process if still running, then kills the
buffer.  Signals an error unless the current buffer is an AI
session."
  (interactive)
  (unless (agent--detect-backend (current-buffer))
    (user-error "Not in an AI session buffer"))
  (agent--force-kill-buffer (current-buffer)))

(defun agent--force-kill-buffer (buffer)
  "Terminate the process in BUFFER and kill it without confirmation."
  (when-let* ((proc (get-buffer-process buffer)))
    (set-process-query-on-exit-flag proc nil)
    (set-process-sentinel proc #'ignore)
    (delete-process proc))
  (with-current-buffer buffer
    (let ((kill-buffer-query-functions nil))
      (kill-buffer (current-buffer)))))

;;;; Alert and notification system

(defvar agent-notify-functions nil
  "Abnormal hook run by `agent-notify' for every notification.
Each function is called with TITLE, MESSAGE, BUFFER and BLOCKING: the
notification's title and text, the session buffer it concerns or nil,
and non-nil when the session cannot continue until the user answers.
It runs whatever `agent-alert-on-ready' says, so that a listener such
as the phone app decides for itself whether to alert.")

(defun agent-notify (title message &optional pulse blocking buffer)
  "Show notification with TITLE and MESSAGE.
When `agent-alert-on-ready' is non-nil, dispatch to the configured
alert style.  PULSE, when non-nil, is a function called with no
arguments to pulse the mode line.  A ready notice is echoed only when
no visual alert carries it; otherwise it goes to the *Messages* buffer
only, so one session event does not also fill the echo area.  With
BLOCKING non-nil, the session cannot continue until the user answers,
such as an approval request, so the text is always echoed: a desktop
notification can be hidden, for instance by Do Not Disturb.  BUFFER is
the session buffer the notification concerns, or nil; it is passed on
to `agent-notify-functions'."
  (let ((inhibit-message (and (not blocking) (agent--alert-visual-p))))
    (message "%s: %s" title message))
  (when pulse (funcall pulse))
  (agent--alert-route title message)
  (with-demoted-errors "agent-notify-functions: %S"
    (run-hook-with-args 'agent-notify-functions
                        title message buffer blocking)))

(defun agent--alert-route (title message)
  "Fire the configured visual/sound alert for TITLE and MESSAGE."
  (when agent-alert-on-ready
    (agent--alert-visual title message)
    (agent--alert-sound)))

(defun agent--alert-visual (title message)
  "Show a visual notification with TITLE and MESSAGE.
Suppress the extra copy styles such as `osx-notifier' echo and log.
`agent-notify' has already logged the full notification."
  (when (agent--alert-visual-p)
    (let ((inhibit-message t)
          (message-log-max nil))
      (alert message :title title))))

(defun agent--alert-visual-p ()
  "Return non-nil when a ready alert is shown as a visual notification."
  (and agent-alert-on-ready
       (memq agent-alert-style '(visual both))
       (require 'alert nil t)
       (fboundp 'alert)))

(defun agent--alert-sound ()
  "Play the configured alert sound."
  (when (memq agent-alert-style '(sound both))
    (when-let* ((sound agent-alert-sound))
      (if (not (file-exists-p sound))
          (message "AI alert sound file not found: %s" sound)
        (cond
         ((fboundp 'play-sound-file)
          (condition-case err
              (play-sound-file sound)
            (error
             (message "AI alert sound failed: %s"
                      (error-message-string err)))))
         ((and agent-alert-sound-player
               (executable-find agent-alert-sound-player))
          (start-process "agent-alert-sound" nil
                         agent-alert-sound-player sound))
         (agent-alert-sound-player
          (message "AI alert sound player not found: %s"
                   agent-alert-sound-player))
         (t
          (message "No Emacs sound support or `agent-alert-sound-player'")))))))

;;;; Session state machine

(defconst agent--first-turn-events
  '(submit user-submit activity stop idle-prompt blocked)
  "The session events that show a turn of a session began or ended.
The first of them ends what waits for the first turn of a session
started with a prompt: the look at its screen for a dialog, see
`agent--watch-start-dialog', and the keeping of that prompt, see
`agent--first-prompt'.  The end of a turn counts as much as its
beginning, since the beginning may be reported too early to be seen:
Codex submits a first prompt while it starts the session, before the
session's caller can wait for the event, and reports the end of the turn
as `idle-prompt'.")

(defun agent-session-event (buffer event)
  "Apply session EVENT to BUFFER's state machine.
EVENT is one of the symbols `stop', `idle-prompt', `blocked',
`submit', `user-submit', `activity', and `exit-request'.  A
`user-submit' event is a prompt the user typed and sent from the
terminal; it cancels any armed before-exit chain in BUFFER, since
the user is evidently still working there, and then counts as a
`submit'.  A `blocked' event marks the
session as waiting on the user without firing a ready alert, for cases
where the backend has already alerted, such as a permission or input
dialog.  An `activity' event marks the session busy on evidence that it
is working, for backends whose CLI reports no turn start.
This function is the single owner of
`agent--session-state'; backends translate raw CLI events into
calls to it and never set session state directly.  Every event first
runs `agent-session-event-functions'.  A `submit'
event delivered while BUFFER is already busy is ignored, because
backend submission hooks can fire multiple times per submission
and on submissions that start no turn.  Any of
`agent--first-turn-events' shows that a turn of the session began or
ended, so the screen of a session started with a first prompt is no
longer looked at for a dialog holding it back, see
`agent--watch-start-dialog', and that prompt is no longer kept for it,
see `agent--first-prompt'.

A `submit' or `user-submit' marks the agent's published status as
stale, since a prompt sent from Emacs may give the agent new work; it
stays visible, dimmed, until the agent publishes again, because most
prompts start turns too short for the agent to publish in, and a
cleared status would leave the session blank.  An `activity' event
leaves it current: a turn started by a background notification usually
continues the work the status already describes."
  (when (buffer-live-p buffer)
    (run-hook-with-args 'agent-session-event-functions buffer event)
    (when (memq event agent--first-turn-events)
      (agent--stop-start-dialog-watch buffer)
      (agent--forget-first-prompt buffer))
    (pcase event
      ((or 'stop 'idle-prompt 'blocked)
       (agent--session-event-awaiting-input buffer event))
      ((or 'submit 'activity)
       (unless (eq (buffer-local-value 'agent--session-state buffer) 'busy)
         (when (eq event 'submit)
           (agent--session-mark-published-status-stale buffer))
         (agent--session-set-state buffer 'busy)))
      ('user-submit
       (agent--session-mark-published-status-stale buffer)
       (agent--before-exit-cancel-for-user buffer)
       (agent-session-event buffer 'submit))
      ('exit-request
       (agent--session-set-state buffer 'closing))
      (_ (error "Unknown agent session event: %s" event)))))

(defun agent--session-event-awaiting-input (buffer event)
  "Transition BUFFER to `awaiting-input' and run the ready side effects.
EVENT is `stop', `idle-prompt', or `blocked'.  Completion events
advance the before-exit chain first; when it consumes the event,
the ready alert, scrolling, and display-name refresh are
suppressed.  A `blocked' event never advances the chain.  The
ready alert fires only for `idle-prompt' events."
  (with-current-buffer buffer
    (setq agent--session-last-waiting-event-at (float-time)))
  (agent--session-set-state buffer 'awaiting-input)
  (unless (and (memq event '(stop idle-prompt))
               (agent--before-exit-transition buffer event))
    (when (eq event 'idle-prompt)
      (agent--session-notify-ready buffer))
    (agent--scroll-to-bottom buffer)
    (agent--refresh-display-names-deferred)))

(defun agent--session-mark-published-status-stale (buffer)
  "Mark the status the agent in BUFFER last published as stale."
  (with-current-buffer buffer
    (setq agent--session-published-status-stale t)
    (force-mode-line-update)))

(defun agent--session-set-state (buffer state)
  "Set BUFFER's session state to STATE and record the transition time."
  (with-current-buffer buffer
    (unless (eq agent--session-state state)
      (setq agent--session-state state)
      (setq agent--session-state-changed-at (float-time))
      (run-hook-with-args 'agent-session-state-change-functions buffer state))))

(defun agent--session-notify-ready (buffer)
  "Fire the ready alert for session BUFFER, unless it is snoozed.
Dispatch through the backend's `:notify' function when one is
registered, falling back to `agent-notify'.  Either is called with the
title, the message, nil for BLOCKING and BUFFER."
  (let* ((backend (agent--detect-backend buffer))
         (struct (and backend (agent-backend backend)))
         (label (or (and struct (agent-backend-label struct))
                    "Session"))
         (name (agent--buffer-session-name buffer))
         (notify (or (and struct (agent-backend-notify struct))
                     #'agent-notify)))
    (unless (agent-session-snoozed-p buffer)
      (funcall notify
             (format "%s ready" label)
             (format "%s: waiting for your response" name)
             nil buffer))))

;;;###autoload
(defun agent-jump-to-waiting ()
  "Switch to the AI session that most recently started waiting for input.
Snoozed sessions are skipped, since they were set aside as not
actionable."
  (interactive)
  (let (best-buf best-time)
    (dolist (buf (agent--find-all-buffers))
      (when (and (buffer-live-p buf) (not (agent-session-snoozed-p buf)))
        (let ((ts (and (agent--session-waiting-p buf)
                       (buffer-local-value 'agent--session-state-changed-at
                                           buf))))
          (when (and ts (or (null best-time) (> ts best-time)))
            (setq best-buf buf best-time ts)))))
    (if best-buf
        (switch-to-buffer best-buf)
      (message "No sessions waiting for input"))))

(defun agent-alert-indicator ()
  "Return a bell icon reflecting the current alert state."
  (if agent-alert-on-ready "🔔" "🔕"))

;;;; Scroll to bottom

(defun agent--eat-terminal-p ()
  "Return non-nil when the current buffer owns a live EAT terminal."
  (and (local-variable-p 'eat-terminal)
       (bound-and-true-p eat-terminal)))

(defun agent--scroll-to-bottom (buffer)
  "Scroll BUFFER and its windows to the terminal cursor."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (agent--eat-terminal-p)
        (let ((cursor-pos (eat-term-display-cursor eat-terminal)))
          (goto-char cursor-pos)
          (dolist (window (get-buffer-window-list nil nil t))
            (set-window-point window cursor-pos)
            (with-selected-window window
              (goto-char cursor-pos)
              (recenter -1))))))))

;;;; Page scrolling

(defcustom agent-scroll-wheel-events 8
  "Number of terminal wheel events sent by one PageUp/PageDown press."
  :type 'natnum
  :group 'agent)

(defvar agent-scroll-keys-mode-map (make-sparse-keymap)
  "Keymap for `agent-scroll-keys-mode'.")

(defvar agent-scroll-keys-global-mode-map nil
  "Obsolete global PageUp/PageDown keymap cleared during package load.")

;; The keys are set outside the `defvar', whose value form runs only the
;; first time, and in the keymap that is there: loading the package again
;; in a running Emacs, as an update does, then gives the keys of the new
;; code to the session buffers that hold the keymap, and keeps the keys
;; the user bound in it.
(define-key agent-scroll-keys-mode-map [prior] #'agent-scroll-page-up)
(define-key agent-scroll-keys-mode-map [next] #'agent-scroll-page-down)
(define-key agent-scroll-keys-mode-map [kp-prior] #'agent-scroll-page-up)
(define-key agent-scroll-keys-mode-map [kp-next] #'agent-scroll-page-down)
(define-key agent-scroll-keys-mode-map [remap scroll-down-command]
            #'agent-scroll-page-up)
(define-key agent-scroll-keys-mode-map [remap scroll-up-command]
            #'agent-scroll-page-down)

(define-minor-mode agent-scroll-keys-mode
  "Minor mode making PageUp and PageDown scroll AI terminal sessions."
  :keymap agent-scroll-keys-mode-map)

(define-minor-mode agent-scroll-keys-global-mode
  "Global mode redirecting scroll commands in selected AI terminals."
  :global t
  (if agent-scroll-keys-global-mode
      (agent--scroll-command-advice-add)
    (agent--scroll-command-advice-remove)))

(defun agent--clear-global-scroll-keymap ()
  "Remove obsolete global PageUp/PageDown bindings."
  (setq agent-scroll-keys-global-mode-map nil
        minor-mode-map-alist
        (assq-delete-all 'agent-scroll-keys-global-mode
                         minor-mode-map-alist)))

(agent--clear-global-scroll-keymap)

(defun agent-scroll-page-up ()
  "Scroll the current AI terminal session upward."
  (interactive)
  (agent--send-terminal-wheel 'wheel-up))

(defun agent-scroll-page-down ()
  "Scroll the current AI terminal session downward."
  (interactive)
  (agent--send-terminal-wheel 'wheel-down))

(defun agent--terminal-scroll-window-p (window)
  "Return non-nil when WINDOW displays an agent EAT terminal."
  (and (window-live-p window)
       (with-current-buffer (window-buffer window)
         (and (agent--eat-terminal-p)
              (agent--detect-backend (current-buffer))))))

(defconst agent--scroll-command-advice
  '((scroll-down-command :around agent--scroll-down-command)
    (scroll-up-command :around agent--scroll-up-command))
  "The advice of `agent-scroll-keys-global-mode', each a list of arguments.
The arguments are those of `advice-add'.")

(defun agent--scroll-command-advice-add ()
  "Install scroll-command advice for agent terminal buffers, each once.
An advice already in place stays where it is.  Calling this again
changes nothing, so the end of this file calls it when the file is
loaded while `agent-scroll-keys-global-mode' is on: an Emacs that turned
the mode on with an older version of the file then has what this version
installs, without the mode being toggled."
  (pcase-dolist (`(,symbol ,how ,function) agent--scroll-command-advice)
    (unless (advice-member-p function symbol)
      (advice-add symbol how function))))

(defun agent--scroll-command-advice-remove ()
  "Remove scroll-command advice for agent terminal buffers."
  (pcase-dolist (`(,symbol ,_how ,function) agent--scroll-command-advice)
    (advice-remove symbol function)))

(defun agent--scroll-down-command (original &rest args)
  "Send PageUp-like `scroll-down-command' calls to AI terminals.
ORIGINAL and ARGS describe the wrapped command call."
  (if-let* ((window (agent--scroll-command-redirect-window)))
      (agent--send-terminal-wheel 'wheel-up window)
    (apply original args)))

(defun agent--scroll-up-command (original &rest args)
  "Send PageDown-like `scroll-up-command' calls to AI terminals.
ORIGINAL and ARGS describe the wrapped command call."
  (if-let* ((window (agent--scroll-command-redirect-window)))
      (agent--send-terminal-wheel 'wheel-down window)
    (apply original args)))

(defun agent--scroll-command-redirect-window ()
  "Return the AI terminal window a scroll command should target."
  (let ((window (selected-window)))
    (and (agent--terminal-scroll-window-p window) window)))

(defun agent--send-terminal-wheel (event &optional window)
  "Send terminal mouse wheel EVENT to WINDOW or the current AI terminal."
  (let ((buffer (if window (window-buffer window) (current-buffer))))
    (with-current-buffer buffer
      (unless (agent--eat-terminal-p)
        (user-error "Not in an EAT terminal session"))
      (let* ((window (or window
                         (get-buffer-window buffer t)
                         (selected-window)))
             (position (agent--terminal-wheel-position window)))
        (eat-self-input agent-scroll-wheel-events (list event position))))))

(defun agent--terminal-wheel-position (window)
  "Return a mouse position near the center of WINDOW."
  (or (posn-at-x-y (/ (max 1 (window-body-width window t)) 2)
                   (/ (max 1 (window-body-height window t)) 2)
                   window)
      (posn-at-x-y 10 10 window)))

;;;###autoload
(defun agent-setup-scroll-keys ()
  "Make PageUp and PageDown scroll the current AI terminal buffer."
  (interactive)
  (when (and (agent--detect-backend (current-buffer))
             (agent--eat-terminal-p))
    (agent-scroll-keys-mode 1)
    (setq minor-mode-overriding-map-alist
          (assq-delete-all 'agent-scroll-keys-mode
                           minor-mode-overriding-map-alist))
    (push (cons 'agent-scroll-keys-mode agent-scroll-keys-mode-map)
          minor-mode-overriding-map-alist)))

(defun agent-setup-scroll-keys-in-existing-buffers ()
  "Make PageUp and PageDown scroll all existing AI terminal buffers."
  (dolist (buffer (agent--find-all-buffers))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (agent-setup-scroll-keys)))))

;;;; Terminal rendering fix

(defun agent-fix-rendering ()
  "Send SIGWINCH to fix terminal rendering after startup."
  (interactive)
  (when-let* ((proc (get-buffer-process (current-buffer))))
    (agent--send-sigwinch-after-delay (current-buffer))))

(defun agent--send-sigwinch-after-delay (buffer)
  "Send SIGWINCH to the process in BUFFER after a short delay."
  (run-at-time agent-sigwinch-delay nil
               #'agent--send-sigwinch buffer))

(defun agent--send-sigwinch (buffer)
  "Send SIGWINCH to the process in BUFFER."
  (when (buffer-live-p buffer)
    (when-let* ((proc (get-buffer-process buffer)))
      (signal-process proc 'SIGWINCH))))

;;;; Scrollback truncation fix

(defun agent-disable-scrollback-truncation ()
  "Disable eat's default scrollback limit for the current buffer.
Without this, eat truncates terminal output to
`eat-term-scrollback-size' lines, causing older AI session output
to vanish."
  (interactive)
  (when (agent--eat-terminal-p)
    (if (fboundp 'eat-term-set-scrollback-size)
        (eat-term-set-scrollback-size eat-terminal most-positive-fixnum)
      (setq-local eat-term-scrollback-size nil))))

;;;; Escape key fix

(defun agent--send-escape-in-current-buffer (orig-fn)
  "When already in an AI buffer, send escape directly without prompting.
ORIG-FN is the original escape command."
  (if (agent--detect-backend (current-buffer))
      (when (agent--eat-terminal-p)
        (eat-term-send-string eat-terminal (kbd "ESC")))
    (funcall orig-fn)))

;;;; Session keys

(defvar-keymap agent-session-keys-mode-map
  :doc "Keymap active in every agent session buffer.
The package binds nothing here; bind session commands in it, such as
`agent-effort-increase' and `agent-effort-decrease'.")

(define-minor-mode agent-session-keys-mode
  "Minor mode giving agent session buffers `agent-session-keys-mode-map'."
  :keymap agent-session-keys-mode-map)

(defun agent-setup-session-keys ()
  "Enable `agent-session-keys-mode' in the current session buffer."
  (when (agent--detect-backend (current-buffer))
    (agent-session-keys-mode 1)))

(defun agent-setup-session-keys-in-existing-buffers ()
  "Enable `agent-session-keys-mode' in every live session buffer."
  (dolist (buffer (agent--find-all-buffers))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (agent-setup-session-keys)))))

;;;; Reasoning effort

(defun agent-effort-increase ()
  "Raise the current session's reasoning effort one level."
  (interactive)
  (agent--step-effort 1))

(defun agent-effort-decrease ()
  "Lower the current session's reasoning effort one level."
  (interactive)
  (agent--step-effort -1))

(defun agent--step-effort (delta)
  "Move the current session's reasoning effort DELTA levels.
The current buffer must be a session buffer whose backend registers
`:step-effort'."
  (let* ((buffer (current-buffer))
         (name (or (agent--detect-backend buffer)
                   (user-error "Not in an agent session buffer")))
         (backend (agent-backend name))
         (function (or (agent-backend-step-effort backend)
                       (user-error "%s sessions cannot change effort from Emacs"
                                   (agent-backend-label backend)))))
    (funcall function buffer delta)))

;;;; Settings of a running session

;; These are generic functions and not backend slots because a running
;; Emacs cannot load a struct whose slots changed.

(cl-defgeneric agent-backend-session-settings (_backend _buffer)
  "Return what session BUFFER's settings can be changed to, or nil.
BACKEND is the backend's name, on which methods specialize.  The result
is a plist of `:models', an alist of each name to choose by to the name
to show; `:model', the one of those names in use; `:efforts', the
levels, lowest first; `:locked', why none of them can be changed, or
nil; and `:note' and `:fast-note', what the user should know before a
change, or nil.  Nil stands for a backend that cannot change them."
  nil)

(cl-defgeneric agent-backend-change-setting (backend buffer setting value)
  "Change SETTING of session BUFFER to VALUE.
BACKEND is the backend's name, on which methods specialize.  SETTING and
VALUE are as `agent-change-session-setting' takes them, which calls this
after checking them.  Signal a `user-error' when the change cannot be
made.")

(defun agent-session-settings (buffer)
  "Return what session BUFFER's settings can be changed to, or nil.
The plist is as `agent-backend-session-settings' describes it."
  (agent-backend-session-settings (agent--detect-backend buffer) buffer))

(defun agent-change-session-setting (buffer setting value)
  "Change SETTING of the running session BUFFER to VALUE.
SETTING is `model', `effort' or `fast'.  VALUE is a name or a level that
`agent-session-settings' lists, or, for `fast', non-nil to turn fast mode
on.  Signal a `user-error' when the session cannot change it now."
  (let ((settings (or (agent-session-settings buffer)
                      (user-error "This session's settings cannot be changed"))))
    (when-let* ((reason (plist-get settings :locked)))
      (user-error "%s" reason))
    (unless (pcase setting
              ('model (assoc value (plist-get settings :models)))
              ('effort (member value (plist-get settings :efforts)))
              ('fast t))
      (user-error "Cannot set %s to %s" setting value))
    (agent-backend-change-setting (agent--detect-backend buffer)
                                  buffer setting value)))

;;;; Screen text

(defun agent-screen-tail (buffer lines)
  "Return the last LINES lines of session BUFFER's screen as text.
Trailing blank lines, which terminal buffers pad their screens with,
are dropped.  The text has no properties but `agent-faint', which marks
what the terminal draws faint or gray, by `agent--faint-face-p': a
placeholder or a suggestion in an input box is drawn so, and is not text
the session holds.  A backend's `:screen-state' function reads this
text."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-max))
      (skip-chars-backward " \t\n")
      (let* ((end (point))
             (start (progn (forward-line (- 1 lines))
                           (point)))
             (text (buffer-substring-no-properties start end))
             (position start))
        (while (< position end)
          (let ((next (next-single-property-change position 'face nil end)))
            (when (agent--faint-face-p (get-text-property position 'face))
              (put-text-property (- position start) (- next start)
                                 'agent-faint t text))
            (setq position next)))
        text))))

(defun agent--faint-face-p (face)
  "Return non-nil when FACE, a terminal's face property, draws faint or gray.
Claude Code draws a suggestion with the terminal's faint attribute on a
dark theme, and since 2.1.350 at the latest in a gray of its own on a
light one.  The shade depends on the theme, so any gray counts.  Text
typed into an input box has the terminal's default color, or a hue."
  (and (consp face)
       (or (memq 'eat-term-faint (ensure-list (plist-get face :inherit)))
           (agent--gray-color-p (plist-get face :foreground)))))

(defun agent--gray-color-p (color)
  "Return non-nil when COLOR, a color name or hex string, is a shade of gray.
Black and white are not.  The answer does not depend on the display."
  (when-let* (((stringp color))
              (values (tty-color-standard-values color)))
    (and (apply #'= values)
         (< 0 (car values) 65535))))

(defconst agent--screen-state-lines 300
  "Lines of a session's screen `agent-session-screen-state' reads by default.")

(defun agent-session-screen-state (buffer &optional text)
  "Return what the screen of session BUFFER shows, as its backend reads it.
The value is what the backend's `:screen-state' function returns: a
plist as `agent-claude-cli-screen-state' documents, with the spinner,
the message being written, the input box and a dialog that shows in its
place.  It is nil for a backend that reads no screen.  TEXT is the
screen's text when the caller already holds it, as `agent-screen-tail'
returns it, and defaults to the screen's last
`agent--screen-state-lines' lines."
  (when-let* ((backend (agent--detect-backend buffer))
              (struct (agent-backend backend))
              (function (agent-backend-screen-state struct)))
    (funcall function
             (or text (agent-screen-tail buffer agent--screen-state-lines)))))

(defconst agent-session-keys
  '(("enter" . "\r") ("esc" . "\e") ("tab" . "\t") ("shift-tab" . "\e[Z")
    ("up" . "\e[A") ("down" . "\e[B") ("left" . "\e[D") ("right" . "\e[C")
    ("ctrl-c" . "\C-c") ("backspace" . "\d")
    ("0" . "0") ("1" . "1") ("2" . "2") ("3" . "3") ("4" . "4") ("5" . "5")
    ("6" . "6") ("7" . "7") ("8" . "8") ("9" . "9")
    ("y" . "y") ("n" . "n"))
  "Alist mapping the names of the keys a session can be sent to terminal input.
`agent-session-send-key' sends them.")

(defun agent-session-send-key (buffer key)
  "Send the key named KEY to session BUFFER.
KEY is one of the names in `agent-session-keys'; any other signals a
`user-error'.  This is how a dialog on the session's screen is answered
from outside its terminal.  An escape goes through the backend's
`:interrupt' function when it has one, so the session notices when the
escape interrupts a running turn, and so it reaches a session that has
no terminal.  Any other key needs a terminal, and signals a `user-error'
for a session without one; see `agent-session-terminal-p'."
  (let* ((input (or (cdr (assoc key agent-session-keys))
                    (user-error "Unknown key: %s" key)))
         (backend (agent-backend (agent--detect-backend buffer)))
         (interrupt (and (equal key "esc") backend
                         (agent-backend-interrupt backend))))
    (if interrupt
        (funcall interrupt buffer)
      (unless (agent-session-terminal-p buffer)
        (user-error "Session has no terminal to send keys to"))
      (with-current-buffer buffer
        (eat-term-send-string eat-terminal input)))))

(defun agent-session-terminal-p (buffer)
  "Return non-nil when session BUFFER has a terminal that takes keys."
  (with-current-buffer buffer
    (and (agent--eat-terminal-p) t)))

;;;; Session replies

(defconst agent--reply-chunk-bytes 262144
  "Bytes of transcript read at a time when looking for a session's last reply.")

(defconst agent--reply-max-bytes 2097152
  "Bytes of transcript read at most when looking for a session's last reply.
A reply further back than this, behind long tool output, is not found.")

(defconst agent--status-line-regexp
  "\\`[^[:alnum:]]*Status:[ \t]*\\(.*?\\)[ \t*]*\\'"
  "Regexp matching a reply's status line, such as \"Status: done\".
Markup before the word, such as a list mark or emphasis, is allowed.
Group 1 is what follows the colon, without trailing emphasis.")

(defconst agent--reply-status-patterns
  '((pending-verification
     . "\\`\\(?:done[ \t]*[,;:—–-]?[ \t]*\\)?pending verification\\b")
    (done . "\\`done\\b")
    (waiting . "\\`waiting on you\\b")
    (in-progress . "\\`in[ -]progress\\b"))
  "Alist of each reply status to the regexp matching its status line.
Each regexp is matched, ignoring case, against what follows \"Status:\",
and the first that matches wins, so `done, pending verification' is not
read as `done'.  What follows the match is the status's detail.")

(defun agent-session-last-reply (buffer)
  "Return the last prose the agent in session BUFFER wrote, or nil.
The result is a plist of `:text', the text of the agent's last message,
and `:timestamp', the ISO 8601 time its transcript records for it.  Tool
calls and thinking are not prose.  A prompt may have been submitted
since, so the reply need not answer the latest prompt.

Nil when BUFFER is no live session, its backend reads no transcripts
\(it has no `:session-history'), the session has no transcript yet, or
the agent wrote nothing in the last `agent--reply-max-bytes' bytes of
it.  The transcript is read backwards, `agent--reply-chunk-bytes' at a
time, and never whole."
  (when-let* ((reader (agent--session-history-reader buffer)))
    (let ((before nil) (spent 0) (reply nil) (done nil))
      (while (not (or reply done))
        (let ((history (funcall reader buffer agent--reply-chunk-bytes before)))
          (setq reply (agent--last-reply (plist-get history :messages))
                before (plist-get history :before)
                spent (+ spent agent--reply-chunk-bytes)
                done (or (null before) (zerop before)
                         (>= spent agent--reply-max-bytes)))))
      reply)))

(defun agent--session-history-reader (buffer)
  "Return the `:session-history' function of session BUFFER's backend, or nil."
  (when-let* ((name (and (buffer-live-p buffer) (agent--detect-backend buffer)))
              (backend (agent-backend name)))
    (agent-backend-session-history backend)))

(defun agent--last-reply (messages)
  "Return the last assistant message in MESSAGES as a reply plist, or nil.
The plist is as `agent--last-message' returns it."
  (agent--last-message messages "assistant"))

(defun agent--last-message (messages role)
  "Return the last message of ROLE in MESSAGES as a plist, or nil.
MESSAGES are as a `:session-history' function returns them, and ROLE is
\"user\" or \"assistant\".  The plist has `:text' and `:timestamp', the
time the transcript records for the message.  The messages of ROLE just
before it with the same time come from the same transcript entry, and
are joined to it."
  (let* ((of-role-p (lambda (message)
                      (equal (plist-get message :role) role)))
         (tail (seq-drop-while (lambda (message)
                                 (not (funcall of-role-p message)))
                               (reverse messages))))
    (when tail
      (let* ((time (plist-get (car tail) :time))
             (parts (seq-take-while (lambda (message)
                                      (and (funcall of-role-p message)
                                           (equal (plist-get message :time)
                                                  time)))
                                    tail)))
        (list :text (string-join (nreverse (mapcar (lambda (message)
                                                     (plist-get message :text))
                                                   parts))
                                 "\n")
              :timestamp time)))))

(defun agent-session-reply-status (buffer)
  "Return the status the last reply in session BUFFER ends with, or nil.
Every reply is expected to end with a status line, one of
\"Status: done\", \"Status: done, pending verification: X at WHEN\",
\"Status: waiting on you: X\" and \"Status: in progress: X next\".  The
result is a plist of `:status', one of the symbols `done',
`pending-verification', `waiting' and `in-progress'; `:detail', the text
after the status's name without its leading separator, which is empty
for a bare \"Status: done\"; and `:line', the status line as written.

The last reply is the one `agent-session-last-reply' returns, and its
last line that starts with \"Status:\", after any markup, is the one
read, ignoring case.  Nil when there is no last reply, when it has no
status line, or when that line names none of the four statuses."
  (when-let* ((reply (agent-session-last-reply buffer)))
    (agent--reply-text-status (plist-get reply :text))))

(defun agent--reply-text-status (text)
  "Return the status the last status line of reply TEXT reports, or nil.
The result is as `agent-session-reply-status' documents."
  (let ((case-fold-search t))
    (when-let* ((line (seq-find (lambda (line)
                                  (string-match-p agent--status-line-regexp line))
                                (reverse (mapcar #'string-trim
                                                 (split-string text "\n")))))
                ((string-match agent--status-line-regexp line))
                (body (replace-regexp-in-string
                       "\\`[*_]+" "" (match-string 1 line))))
      (seq-some (pcase-lambda (`(,status . ,regexp))
                  (when (string-match regexp body)
                    (list :status status
                          :detail (replace-regexp-in-string
                                   "\\`[ \t*]*[,;:.—–-]*[ \t*]*" ""
                                   (substring body (match-end 0)))
                          :line line)))
                agent--reply-status-patterns))))

;;;; Core send wrappers

(defun agent-send-string (string &optional buffer)
  "Insert STRING into session BUFFER's prompt without submitting it.
BUFFER defaults to the current session buffer, prompting for one
when the current buffer is not a session.  Emits a `submit'
session event before dispatching so stale waiting state clears.
Never displays BUFFER, as `agent--dispatch-send' explains."
  (agent--dispatch-send :send-string (list string) buffer))

(defun agent-submit (string &optional buffer)
  "Insert STRING into session BUFFER's prompt and submit it.
BUFFER defaults to the current session buffer.  Prefer the
backend's atomic `:submit'; fall back to `:send-string' followed
by `:send-return' when the backend registers none.  Never displays
BUFFER, as `agent--dispatch-send' explains.

STRING is sent whatever the anger lock says, so a caller in Emacs
does not call this directly: while that lock is active the session's
hook blocks the prompt and it is lost.  Use `agent-submit-when-unlocked',
which waits for the lock, or `agent-deliver', which refuses; see the
former for who is left to call this."
  (let* ((buf (agent--resolve-session-buffer buffer))
         (backend (agent--detect-backend buf))
         (struct (and backend (agent-backend backend))))
    (if (and struct (agent-backend-submit struct))
        (agent--dispatch-send :submit (list string) buf)
      (agent--dispatch-send :send-string (list string) buf)
      (when-let* ((send-return-fn (and struct
                                       (agent-backend-send-return struct))))
        (agent--call-without-display send-return-fn buf)))))

(defun agent-send-return (&optional buffer)
  "Submit the pending prompt in session BUFFER.
BUFFER defaults to the current session buffer.  Emits a `submit'
session event before dispatching to the backend's `:send-return'.
Never displays BUFFER, as `agent--dispatch-send' explains."
  (agent--dispatch-send :send-return nil buffer))

(defun agent--dispatch-send (slot args buffer)
  "Emit a `submit' event for BUFFER and call its backend SLOT with ARGS.
SLOT is one of `:send-string', `:submit', and `:send-return'.
BUFFER is resolved with `agent--resolve-session-buffer' and
appended to ARGS.

The slot never displays BUFFER: sends also come from timers, the phone
and other programs, and showing the session then would split whatever
window the user is working in.  A command that wants the session shown
displays it itself."
  (let* ((buf (agent--resolve-session-buffer buffer))
         (backend (agent--detect-backend buf))
         (fn (when-let* ((struct (and backend (agent-backend backend))))
               (pcase slot
                 (:send-string (agent-backend-send-string struct))
                 (:submit (agent-backend-submit struct))
                 (:send-return (agent-backend-send-return struct))))))
    (unless fn
      (user-error "Backend `%s' does not support `%s'" backend slot))
    (agent-session-event buf 'submit)
    (apply #'agent--call-without-display fn (append args (list buf)))))

(defun agent--call-without-display (function &rest args)
  "Call FUNCTION with ARGS, keeping any buffer it displays out of windows."
  (let ((display-buffer-overriding-action
         '(display-buffer-no-window (allow-no-window . t))))
    (apply function args)))

(defun agent--resolve-session-buffer (&optional buffer)
  "Return an AI session buffer from BUFFER, current context, or prompt."
  (cond
   ((and (buffer-live-p buffer)
         (agent--detect-backend buffer))
    buffer)
   ((agent--detect-backend (current-buffer))
    (current-buffer))
   (t
    (agent--read-session-buffer))))

(defun agent--read-session-buffer ()
  "Prompt for and return an active AI session buffer."
  (let ((buffers (agent--find-all-buffers)))
    (unless buffers
      (user-error "No AI sessions"))
    (if (= (length buffers) 1)
        (car buffers)
      (let* ((candidates
              (mapcar (lambda (buf)
                        (propertize (agent--session-candidate-label buf)
                                    'agent-buffer buf))
                      buffers))
             (choice (completing-read "Session: " candidates nil t)))
        (or (get-text-property 0 'agent-buffer choice)
            (get-text-property
             0 'agent-buffer
             (cl-find choice candidates :test #'string=)))))))

(defun agent--session-candidate-label (buffer)
  "Return a completion label for session BUFFER."
  (let* ((backend (agent--detect-backend buffer))
         (label (when-let* ((struct (and backend (agent-backend backend))))
                  (agent-backend-label struct)))
         (account (when-let* ((session (agent-session buffer)))
                    (agent-session-account session))))
    (string-join (delq nil (list label account (agent-display-name buffer)))
                 " ")))

;;;; Guarded delivery

(defcustom agent-deliver-silence-time 600
  "Seconds of transcript silence after which a busy session takes a delivery.
`agent-deliver' refuses a session that reads busy, or whose state is
unknown, unless its transcript has not changed for this many seconds:
such a session is most likely stalled, whatever its state reads, as
when its stop event was lost.  Claude queues text delivered while it
works, and Codex adds it to the running turn.  Nil means never: only a
session that reads waiting takes a delivery."
  :type '(choice (const :tag "Never" nil) number)
  :group 'agent)

(defcustom agent-deliver-quiet-time 15
  "Seconds `agent-deliver' waits after a session's state changes.
A delivery sooner than this after the session's last change of state,
such as the end of a turn, is refused: a state just reached may not
have settled, and the user may be about to answer the turn that just
ended.  Zero turns the wait off."
  :type 'number
  :group 'agent)

(defun agent-deliver (buffer text)
  "Submit TEXT to session BUFFER, unless that is unsafe now.
Return nil when TEXT was submitted, or else a short string naming why it
was not: \"nothing to send\" when TEXT is empty, or a reason that
`agent-deliver-refusal' gives.  This is how a program sends a message
nobody in the session asked for: it never types into an input box
holding unsent text or into an open dialog, never into a busy session,
and never within `agent-deliver-quiet-time' of a change of state.  An
error while submitting is signaled, not returned."
  (or (and (or (not (stringp text)) (string-blank-p text)) "nothing to send")
      (agent-deliver-refusal buffer)
      (ignore (agent-submit text buffer))))

(defun agent-deliver-refusal (buffer)
  "Return why `agent-deliver' would refuse session BUFFER now, or nil.
The reasons, in the order they are checked, are those of
`agent-send-refusal'; \"session is exiting\" while its before-exit
chain runs; \"session is busy\", or \"session state is unknown\", when
it does not read waiting and its transcript changed within
`agent-deliver-silence-time' seconds; \"session changed state N s
ago\" within `agent-deliver-quiet-time' seconds of a change of state;
and the reason `agent-anger-lock-refusal' gives while that lock is
active, since the session's hook would block the text and it would be
lost.  The caller tries again later, as after any refusal."
  (or (agent-send-refusal buffer)
      (agent--deliver-state-refusal buffer)
      (agent--deliver-quiet-refusal buffer)
      (agent-anger-lock-refusal)))

(defconst agent--unsent-text-refusal "input box holds unsent text"
  "Reason `agent-send-refusal' gives when text would join a draft.")

(defun agent-send-refusal (buffer)
  "Return why text sent to session BUFFER now could go astray, or nil.
Every program that sends a message to a session asks this first:
`bin/agent-send', `agent-deliver' and, for the phone page, `agent-reply',
which unsent text does not stop.  The reasons are
\"no live session\" when BUFFER is none; \"a dialog is open\" when a
dialog or picker shows in place of the input box, which would take the
text as keystrokes; \"the input box is not showing\"; \"input box holds
unsent text\" when it holds text typed or inserted but not submitted,
which the text sent would join; and \"the input box cannot be read\"
when no function in `agent-session-input-state-functions' answers for
BUFFER.  A suggestion that an empty box shows is not unsent text.
Whether the session is busy is not checked: a busy session queues what
it is sent."
  (if (not (and (buffer-live-p buffer) (agent--detect-backend buffer)))
      "no live session"
    (let ((state (run-hook-with-args-until-success
                  'agent-session-input-state-functions buffer)))
      (cond ((null state) "the input box cannot be read")
            ((plist-get state :dialog) "a dialog is open")
            ((not (plist-get state :box)) "the input box is not showing")
            ((plist-get state :input) agent--unsent-text-refusal)))))

(defun agent-reply (text buffer)
  "Submit TEXT, a reply written away from its terminal, to session BUFFER.
Return nil when TEXT was submitted, or else a short string naming why it
was not: a reason `agent-send-refusal' or `agent-anger-lock-refusal'
gives.  Text left unsent in the input box does not stop a reply, as it
stops the messages of programs: the functions of
`agent-session-draft-aside-functions' keep the two apart, and the draft
is still in the box afterwards.  A draft that cannot be set aside safely
does stop it."
  (or (let ((refusal (agent-send-refusal buffer)))
        (unless (equal refusal agent--unsent-text-refusal) refusal))
      (agent-anger-lock-refusal)
      (agent--set-draft-aside buffer)
      (ignore (agent-submit text buffer))))

(defun agent-reply-as-user (text buffer)
  "Submit TEXT to session BUFFER as a prompt the user wrote for it.
This is for a reply the user wrote away from the session's terminal: in
Emacs, as in the dashboard, or on the phone page.  Return what
`agent-reply' returns, which sends it: nil when TEXT was submitted, or
else why it was not.  A submitted TEXT also counts as the user's own
prompt, as one typed in the session's terminal does: the event
`user-submit' follows it, which cancels a before-exit chain armed in
BUFFER and makes a session started unattended the user's.  `agent-reply'
alone does neither."
  (let ((refusal (agent-reply text buffer)))
    (unless refusal
      (agent-session-event buffer 'user-submit))
    refusal))

(defun agent--set-draft-aside (buffer)
  "Set aside the text left unsent in session BUFFER's input box, if any.
Return nil when a submitted text would go alone, or why it would not."
  (when (equal (agent-send-refusal buffer) agent--unsent-text-refusal)
    (let ((result (run-hook-with-args-until-success
                   'agent-session-draft-aside-functions buffer)))
      (cond ((stringp result) result)
            ((null result) agent--unsent-text-refusal)))))

(defun agent-session-dialog-p (buffer)
  "Return non-nil when session BUFFER shows a dialog in place of its input box.
That is what the function of `agent-session-input-state-functions' that
answers for BUFFER says."
  (plist-get (run-hook-with-args-until-success
              'agent-session-input-state-functions buffer)
             :dialog))

(defun agent--deliver-state-refusal (buffer)
  "Return why session BUFFER's state rules out a delivery now, or nil."
  (let ((state (agent-session-display-state buffer)))
    (cond ((or (buffer-local-value 'agent--before-exit buffer)
               (eq (buffer-local-value 'agent--session-state buffer) 'closing))
           "session is exiting")
          ((memq state '(waiting background-waiting)) nil)
          ((agent--session-stalled-p buffer) nil)
          ((eq state 'busy) "session is busy")
          (t "session state is unknown"))))

(defun agent--session-stalled-p (buffer)
  "Return non-nil when session BUFFER's transcript has long been still.
Long means `agent-deliver-silence-time' seconds.  A session with no
transcript, or whose backend reads none, is never stalled."
  (when-let* ((limit agent-deliver-silence-time)
              (reader (agent--session-history-reader buffer))
              (modified (plist-get (funcall reader buffer 0) :modified)))
    (>= (- (float-time) modified) limit)))

(defun agent--deliver-quiet-refusal (buffer)
  "Return why session BUFFER's recent change of state rules out a delivery.
Return nil when its state last changed `agent-deliver-quiet-time'
seconds ago or more."
  (when-let* ((changed (buffer-local-value 'agent--session-state-changed-at
                                           buffer))
              (age (- (float-time) changed))
              ((< age agent-deliver-quiet-time)))
    (format "session changed state %d s ago" (floor age))))

;;;; Anger lock

(defcustom agent-anger-lock-wait-limit 60
  "Seconds a prompt waits for the anger lock before giving up.
The anger lock is a `UserPromptSubmit' hook of the user's.  While its
lock file names a time in the future, the hook blocks every prompt in
every session, and the CLI drops a blocked prompt.
`agent-submit-when-unlocked' holds a prompt back until the lock
expires, but for no longer than this: when the lock would last longer,
the prompt is not sent and its sender is told."
  :type 'number
  :group 'agent)

(defvar agent--anger-lock-queue nil
  "Prompts held back while the anger lock is active, oldest first.
Each is a list (STRING BUFFER DEADLINE ON-FAILURE WANTED-P), as
`agent-submit-when-unlocked' took it.  DEADLINE is the time, in seconds
since the epoch, by which the lock must have expired.")

(defvar agent--anger-lock-timer nil
  "Timer that runs `agent--anger-lock-drain', or nil when none is pending.")

(defconst agent--anger-lock-number-regexp
  (rx bos (? (any "+-"))
      (or (seq (+ digit) (? "." (* digit))) (seq "." (+ digit)))
      (? "e" (? (any "+-")) (+ digit))
      eos)
  "Regexp matching the text of a number in the anger lock's file.
The text is matched in lower case.")

(defun agent-submit-when-unlocked (string buffer &optional on-failure wanted-p)
  "Submit STRING to session BUFFER once the anger lock has expired.
This is how Emacs submits a prompt that nothing will send again: one
sent while the lock is active is blocked by the session's hook and lost.
With no lock, submit STRING now with `agent-submit' and return `sent'.
With a lock, hold STRING back, return `waiting', and submit it from a
timer when the lock expires, after any prompt held back before it.
Emacs is not blocked meanwhile, and the lock is only read, never
changed.

A held-back STRING is not sent when the lock would outlast
`agent-anger-lock-wait-limit' seconds, or when `agent-send-refusal'
refuses BUFFER at the time the lock expires, as it does for a session
that is gone or shows a dialog.  ON-FAILURE is then called with a string
saying why; when ON-FAILURE is nil a warning says so.  This happens from
a timer, after this function has returned.  A caller that must answer
at once asks `agent-anger-lock-wait-refusal' first.

WANTED-P, when non-nil, is called with no arguments just before a
held-back STRING is submitted.  When it returns nil STRING is dropped
without a word: whatever asked for it was cancelled meanwhile.

`agent-submit' itself is left to the senders that answer for the lock
in another way.  A program outside Emacs waits for the lock itself and
needs to know at once that its prompt went, as `bin/agent-send' does.
`agent-deliver' and `agent-reply', which the phone page calls, refuse
while the lock is active, and what called them tries again.  `/exit' is
a command of the CLI and not a prompt.  Text the user types in the
terminal goes to the lock's hook, which judges it."
  (if (and (null agent--anger-lock-queue)
           (<= (agent-anger-lock-remaining) 0))
      (progn (agent-submit string buffer) 'sent)
    (setq agent--anger-lock-queue
          (nconc agent--anger-lock-queue
                 (list (list string buffer
                             (+ (float-time) agent-anger-lock-wait-limit)
                             on-failure wanted-p))))
    (let ((inhibit-message t))
      (message "agent: holding a prompt for %s until the anger lock expires"
               (buffer-name buffer)))
    (agent--anger-lock-schedule)
    'waiting))

(defun agent--submit-for-command (string buffer)
  "Submit STRING to session BUFFER for a command the user ran.
Return `sent', or `waiting' when the anger lock is active: STRING is
then held back until the lock expires, as `agent-submit-when-unlocked'
describes, and the echo area says so.  Signal a `user-error', with
nothing sent, when the lock would outlast the wait."
  (when-let* ((reason (agent-anger-lock-wait-refusal)))
    (user-error "Not sent: %s" reason))
  (let ((outcome (agent-submit-when-unlocked string buffer)))
    (when (eq outcome 'waiting)
      (message "The anger lock is active; %s gets the prompt when it expires"
               (agent-display-name buffer)))
    outcome))

(defun agent-anger-lock-remaining ()
  "Return the seconds the anger lock still has to run, or 0 when it is not set.
The lock is only read; see `agent--anger-lock-until'."
  (max 0.0 (- (agent--anger-lock-until) (float-time))))

(defun agent--anger-lock-until ()
  "Return the time the anger lock expires, in seconds since the epoch.
The lock's hook keeps that time in the file `agent--anger-lock-file'
names.  Return 0 when the file is missing, unreadable or does not hold a
number: the hook takes such a file for no lock.  An infinite time, which
the hook would honor, is returned as such.  Nothing is written."
  (let ((text (condition-case nil
                  (with-temp-buffer
                    (insert-file-contents (agent--anger-lock-file))
                    (downcase (string-trim (buffer-string))))
                (error ""))))
    (cond ((string-match-p "\\`\\+?inf\\(?:inity\\)?\\'" text) 1.0e+INF)
          ((string-match-p agent--anger-lock-number-regexp text)
           (float (string-to-number text)))
          (t 0.0))))

(defun agent--anger-lock-file ()
  "Return the name of the file that holds the anger lock's expiry.
It is resolved as the lock's hook resolves it."
  (expand-file-name "anger-lock/locked-until"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state")))

(defun agent-anger-lock-refusal ()
  "Return why a prompt would be lost to the anger lock now, or nil.
The reason says how long the lock still has to run.  This is for a
sender whose caller tries again later, as `agent-deliver' is."
  (let ((remaining (agent-anger-lock-remaining)))
    (when (> remaining 0)
      (format "the anger lock is active for %s"
              (agent--anger-lock-duration remaining)))))

(defun agent-anger-lock-wait-refusal ()
  "Return why a prompt cannot wait for the anger lock to expire, or nil.
It cannot when the lock would outlast `agent-anger-lock-wait-limit'
seconds.  This is for a sender that must tell its caller at once that
nothing will be sent, before it calls `agent-submit-when-unlocked'."
  (let ((remaining (agent-anger-lock-remaining)))
    (when (> remaining agent-anger-lock-wait-limit)
      (agent--anger-lock-outlasts remaining))))

(defun agent--anger-lock-outlasts (seconds)
  "Return the reason a prompt is not sent when the lock runs SECONDS more."
  (format "the anger lock is active for %s; nothing was sent"
          (agent--anger-lock-duration seconds)))

(defun agent--anger-lock-duration (seconds)
  "Return how long SECONDS more is, as text such as \"another 12 s\"."
  (if (< seconds 1e9)
      (format "another %d s" (ceiling seconds))
    "an unbounded time"))

(defun agent--anger-lock-schedule ()
  "Arrange for `agent--anger-lock-drain' to run when it next has work.
That is when the lock expires, or at once when the lock outlasts the
deadline of a prompt held back, so that a prompt which cannot wait fails
without delay."
  (unless agent--anger-lock-timer
    (let* ((remaining (agent-anger-lock-remaining))
           (expiry (+ (float-time) remaining)))
      (setq agent--anger-lock-timer
            (run-at-time (if (seq-some (lambda (entry) (> expiry (nth 2 entry)))
                                       agent--anger-lock-queue)
                             0
                           remaining)
                         nil #'agent--anger-lock-drain)))))

(defun agent--anger-lock-drain ()
  "Settle the prompts held back for the anger lock, oldest first.
With the lock expired each is submitted.  While it is still active, each
prompt whose deadline it outlasts fails and the others keep waiting.  An
error while one prompt is settled fails that prompt and no other."
  (setq agent--anger-lock-timer nil)
  (let ((expiry (+ (float-time) (agent-anger-lock-remaining)))
        (held agent--anger-lock-queue))
    (setq agent--anger-lock-queue nil)
    (dolist (entry held)
      (condition-case err
          (agent--anger-lock-settle entry expiry)
        (error (agent--anger-lock-fail entry (error-message-string err)))))
    (when agent--anger-lock-queue
      (agent--anger-lock-schedule))))

(defun agent--anger-lock-settle (entry expiry)
  "Submit held-back ENTRY, fail it, or keep it waiting.
ENTRY is an element of `agent--anger-lock-queue'.  EXPIRY is the time
the anger lock expires, which is not in the future when it is not
active."
  (let ((now (float-time)))
    (cond ((> expiry (nth 2 entry))
           (agent--anger-lock-fail
            entry (agent--anger-lock-outlasts (- expiry now))))
          ((> expiry now)
           (setq agent--anger-lock-queue
                 (nconc agent--anger-lock-queue (list entry))))
          (t (agent--anger-lock-send entry)))))

(defun agent--anger-lock-send (entry)
  "Submit held-back ENTRY now, the anger lock having expired.
Time has passed since its sender looked at the session, so
`agent-send-refusal' is asked first, and its refusal fails ENTRY.  An
ENTRY nobody wants any more is dropped."
  (pcase-let ((`(,string ,buffer ,_ ,_ ,wanted-p) entry))
    (if-let* ((refusal (agent-send-refusal buffer)))
        (agent--anger-lock-fail entry refusal)
      (when (or (null wanted-p) (funcall wanted-p))
        (agent-submit string buffer)))))

(defun agent--anger-lock-fail (entry reason)
  "Tell the sender of held-back ENTRY that it was not sent, for REASON.
Call the entry's failure function with REASON.  Warn instead when it has
none, or when that function itself fails."
  (pcase-let ((`(,_ ,buffer ,_ ,on-failure ,_) entry))
    (condition-case err
        (if on-failure
            (funcall on-failure reason)
          (agent--anger-lock-warn buffer reason))
      (error (agent--anger-lock-warn
              buffer (format "%s (reporting it failed: %s)"
                             reason (error-message-string err)))))))

(defun agent--anger-lock-warn (buffer reason)
  "Warn that a prompt held back for session BUFFER was not sent, for REASON."
  (display-warning
   'agent
   (format "A prompt was not sent to %s: %s"
           (if (buffer-live-p buffer) (buffer-name buffer) "a closed session")
           reason)
   :warning))

;;;; Orchestration

(defvar agent--context-wants-directory t
  "Whether the extractor now running should resolve a working directory.
`agent--act-on-context' binds this to nil when the payload is bound for
a session that is already running, since that session has a directory of
its own and the one an extractor would resolve is discarded.  Finding
one is not free: a backtrace pays a model request and a package prompt
for it, and a Forge topic reads the account's project sources for it.
An extractor that would resolve a directory reads this and omits
`:directory' from its context when it is nil.  It is read while the
extractor runs, so an extractor that defers its work carries the answer
over itself.")

(defvar agent--context-account nil
  "The account the extractor now running is resolving a directory for.
`agent--act-on-context' binds this to the account of the backend that
will run the session, because project sources are scoped by account: an
extractor looking a directory up in them has to ask the same account the
core will start the session for.  Bound like
`agent--context-wants-directory', and nil when no account is selected or
the payload is bound for a session that is already running.")

(defvar agent-reuse-backend-choice nil
  "Non-nil means ask which backend to use once and reuse the answer.
It is for callers that start several sessions in one command.  Bind it
to t with `let' around the loop: the first choice among several
registered backends is asked as usual and stored in this variable, and
later choices inside the same binding return that backend without
asking.  The stored backend goes away with the binding.  A caller that
already knows the backend can bind the variable to its name instead.
It does not lift `agent-inhibit-prompts', which still refuses the choice
whatever this variable holds.")

(defun agent--resolve-backend ()
  "Return the backend for the current context.
If in a session buffer, use that backend.  If only one backend is
registered, use it.  Otherwise, prompt, or signal a `user-error' when
`agent-inhibit-prompts' is non-nil.  While `agent-reuse-backend-choice'
is non-nil, prompt once and return the same backend afterwards."
  (or (agent--detect-backend)
      (if (= (length agent-backends) 1)
          (caar agent-backends)
        (agent--refuse-backend-prompt)
        (or (agent--reused-backend-choice)
            (let ((backend (agent--read-backend)))
              (when agent-reuse-backend-choice
                (setq agent-reuse-backend-choice backend))
              backend)))))

(defun agent--reused-backend-choice ()
  "Return the backend `agent-reuse-backend-choice' holds, or nil.
The value t, which asks for the next choice to be remembered, and the
name of a backend no longer registered both count as none."
  (and (assq agent-reuse-backend-choice agent-backends)
       agent-reuse-backend-choice))

(defun agent--read-backend ()
  "Read a registered backend in the minibuffer and return its name."
  (let* ((entries (mapcar (lambda (e)
                            (cons (or (agent-backend-label (cdr e))
                                      (symbol-name (car e)))
                                  (car e)))
                          agent-backends))
         (labels (mapcar #'car entries))
         (affixate (lambda (cands)
                     (mapcar (lambda (c)
                               (let* ((sym (cdr (assoc c entries)))
                                      (icon (agent-backend-icon-string sym)))
                                 (list c
                                       (if (string-empty-p icon) ""
                                         (concat icon " "))
                                       "")))
                             cands)))
         (choice (completing-read
                  "Backend: "
                  (lambda (str pred action)
                    (if (eq action 'metadata)
                        `(metadata (affixation-function . ,affixate))
                      (complete-with-action action labels str pred)))
                  nil t)))
    (cdr (assoc choice entries))))

(defun agent--run-before-exit-functions (backend buffer)
  "Return non-nil if BACKEND session BUFFER should exit."
  (catch 'abort
    (dolist (fn agent-before-exit-functions t)
      (unless (funcall fn backend buffer)
        (throw 'abort nil)))))

(defun agent--confirm-no-captured-prompts (backend buffer action)
  "Confirm ACTION for BACKEND session BUFFER when captures are pending.
Return non-nil when ACTION may proceed.  Defer to `agent-capture' when
it is installed; otherwise allow ACTION, since no prompts can have
been captured without it."
  (if (require 'agent-capture nil t)
      (agent-capture-confirm-no-pending backend buffer action)
    t))

(defun agent-run-skill-before-exit (backend buffer)
  "Submit the before-exit steps and skills for BUFFER before BACKEND exits it.
Member of `agent-before-exit-functions'.  Return nil to delay the
exit while the chain runs, and t when there is nothing to run.  The
steps are those `agent-before-exit-step-functions' give."
  (with-current-buffer buffer
    (setq agent--backend backend))
  (not (agent--before-exit-transition buffer 'start)))

(defun agent--before-exit-transition (buffer event)
  "Advance the before-exit chain in BUFFER for EVENT.
EVENT is one of the symbols `start', `step', and `timeout'.  This
function is the only writer of `agent--before-exit'.  Return
non-nil when the chain consumed the event."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase event
        ('start (agent--before-exit-start buffer))
        ((or 'step 'stop 'idle-prompt)
         (agent--before-exit-step buffer event))
        ('timeout (agent--before-exit-timeout buffer))
        (_ (error "Unknown before-exit event: %s" event))))))

(defun agent--before-exit-start (buffer)
  "Start the before-exit chain in BUFFER.
The chain is the steps `agent-before-exit-step-functions' give for
BUFFER, then the skills that apply to it.
Return non-nil when a chain started and the exit must wait.
An existing chain also returns non-nil so a repeated exit request
cannot bypass it.  Return nil when no step or skill applies, nothing
could be submitted, or `agent--session-unstarted-p' holds, since a skill
has no conversation to work on there and its text could land in a
picker."
  (cond
   (agent--before-exit
    (message "Before-exit chain already armed (%s); use `agent-exit-without-skills' to bypass it"
             (plist-get agent--before-exit :state))
    t)
   ((agent--session-unstarted-p buffer) nil)
   (t
    (let* ((backend (agent--detect-backend buffer))
           (queue (append (agent--before-exit-steps buffer)
                          (agent--before-exit-skill-queue backend buffer)))
           (busy (and (eq (agent-session-display-state buffer backend) 'busy)
                      (not (agent--backend-affirms-idle-p backend buffer)))))
      (when queue
        (cl-pushnew #'agent--before-exit-teardown agent--teardown-functions)
        (setq agent--before-exit
              (list :queue queue
                    :state (if busy
                               'waiting-for-idle
                             'running)
                    :started-at (float-time)
                    :timer (agent--before-exit-start-watchdog buffer)))
        (if (eq (plist-get agent--before-exit :state) 'waiting-for-idle)
            (progn
              (message "Session is busy; before-exit skills will start when it goes idle (watchdog in %ss)"
                       agent-before-exit-timeout)
              t)
          (if (agent--before-exit-prepare backend buffer)
              t
            (agent--before-exit-reset)
            nil)))))))

(defun agent--before-exit-steps (buffer)
  "Return the steps `agent-before-exit-step-functions' give for BUFFER.
Each is a cons of `:step' and the plist a function returned, in the
order of the hook.  A function that signals an error gives no step, so
that a step can never keep a session from being exited."
  (let (steps)
    (run-hook-wrapped
     'agent-before-exit-step-functions
     (lambda (function)
       (condition-case err
           (when-let* ((step (funcall function buffer)))
             (push (cons :step step) steps))
         (error (message "agent: %s gave no before-exit step: %s"
                         function (error-message-string err))))
       nil))
    (nreverse steps)))

(defun agent--before-exit-step-entry-p (entry)
  "Return non-nil when chain ENTRY is a step and not a skill.
See `agent-before-exit-step-functions'."
  (eq (car-safe entry) :step))

(defun agent--session-unstarted-p (buffer)
  "Return non-nil when session BUFFER shows no sign of a conversation.
That is when its session has no native id and no session event has ever
reached it, as while a CLI started with a bare `--resume' shows its
picker, where submitted text would become search text.  Both conditions
are needed: a real session whose first status poll is merely slow has
already had an event from the prompt that started its turn, so it keeps
its before-exit skills.  A session that reached this state has run no
turn, so skipping its skills loses nothing."
  (when-let* ((session (agent-session buffer)))
    (and (null (agent-session-id session))
         (eq (buffer-local-value 'agent--session-state buffer) 'unknown))))

(defun agent--before-exit-step (buffer &optional completion)
  "Advance BUFFER's running before-exit chain on a stop event.
COMPLETION is `stop', `idle-prompt', or nil for a synthetic step.
Submit the next queued skill, or schedule the exit once the queue
is drained.  When the backend's readiness veto applies, leave the
chain untouched so it is re-checked on the next stop event.
Return non-nil when the chain consumed the event.
While the chain's command is held back for the anger lock, no event
advances it: the stop of an idle session is not that command's."
  (when (and (memq (plist-get agent--before-exit :state)
                   '(waiting-for-idle running))
             (not (plist-get agent--before-exit :held)))
    (if (agent--before-exit-duplicate-completion-p completion)
        (progn
          (setq agent--before-exit
                (plist-put agent--before-exit :last-completion nil))
          nil)
      (when completion
        (setq agent--before-exit
              (plist-put agent--before-exit :last-completion completion)))
      (let ((backend (agent--detect-backend buffer)))
        (pcase (plist-get agent--before-exit :state)
          ('waiting-for-idle
           (when (agent--before-exit-ready-to-close-p backend buffer)
             (setq agent--before-exit
                   (plist-put agent--before-exit :state 'running))
             (agent--before-exit-restart-watchdog buffer)
             (unless (agent--before-exit-prepare backend buffer)
               (agent--before-exit-close buffer backend))
             t))
          ('running
           (when (agent--before-exit-ready-to-close-p backend buffer)
             (when (agent--before-exit-accept-receipt-p buffer)
               (if (and (plist-get agent--before-exit :queue)
                        (agent--before-exit-submit-next buffer))
                   (progn
                     (agent--before-exit-restart-watchdog buffer)
                     t)
                 (agent--before-exit-close buffer backend))))))))))

(defun agent--before-exit-accept-receipt-p (buffer)
  "Return non-nil if BUFFER's current entry has an accepted receipt.
A step is not judged by a receipt; see `agent--before-exit-finish-step'.
Ungated entries need no receipt.  A held receipt stops the chain
without a warning and keeps BUFFER open for the user.  A missing,
invalid, or failed receipt stops the chain with a warning and keeps
BUFFER open.  A receipt that is
missing is not a failure while either of two things holds, so the chain
stays armed and re-checks on the next event.  The backend may still
show the session working: the completion event then belongs to an
earlier turn (a late Stop hook or a stray idle notification).  Or the
turn may have ended with background work still running: the skill is
waiting on a subagent or a background shell, and will resume and write
its receipt when that work reports back."
  (if-let* ((entry (plist-get agent--before-exit :current-entry))
            ((agent--before-exit-step-entry-p entry)))
      (agent--before-exit-finish-step buffer (cdr entry))
    (agent--before-exit-accept-skill-receipt-p buffer)))

(defun agent--before-exit-finish-step (buffer step)
  "Finish STEP, the step of BUFFER's chain whose turn has ended.
Return non-nil when the chain may go on, which it may whatever the turn
did: STEP's `:finish' function is called with BUFFER, and an error it
signals is reported and otherwise ignored.  Return nil, leaving the
step for the next event, only while its `:done-p' function does not
hold and the turn cannot have been the step's own or has not finished:
the backend still shows the session working, or reports background work
the turn left running.  The next event is then looked at whatever it is,
also the idle prompt that follows a stop: a screen that lagged behind
the stop shows the session idle by then, and the chain goes on without
waiting for its watchdog.  See `agent-before-exit-step-functions'."
  (let ((backend (agent--detect-backend buffer))
        (done-p (plist-get step :done-p))
        (name (plist-get step :name)))
    (if (and done-p
             (not (funcall done-p buffer))
             (or (agent--backend-denies-idle-p backend buffer)
                 (agent--backend-turn-end-background-p backend buffer)))
        (progn
          (setq agent--before-exit
                (plist-put agent--before-exit :last-completion nil))
          (message "agent: the %s step of %s has not finished; waiting"
                   name (buffer-name buffer))
          nil)
      (when-let* ((finish (plist-get step :finish)))
        (condition-case err
            (funcall finish buffer)
          (error (message "agent: the %s step of %s failed: %s"
                          name (buffer-name buffer)
                          (error-message-string err)))))
      t)))

(defun agent--before-exit-accept-skill-receipt-p (buffer)
  "Return non-nil if the skill BUFFER's chain is running has an accepted receipt.
See `agent--before-exit-accept-receipt-p'."
  (if-let* ((file (plist-get agent--before-exit :receipt-file)))
      (let ((result (agent--before-exit-read-receipt file))
            (backend (agent--detect-backend buffer)))
        (cond
         ((and (eq (plist-get result :status) 'missing)
               (agent--backend-denies-idle-p backend buffer))
          (message "agent: no receipt yet and %s is still working; waiting"
                   (buffer-name buffer))
          nil)
         ((and (eq (plist-get result :status) 'missing)
               (agent--backend-turn-end-background-p backend buffer))
          (message "agent: no receipt yet and %s has background work running; waiting"
                   (buffer-name buffer))
          nil)
         ((memq (plist-get result :status) '(success no-op))
          (agent--before-exit-cleanup-receipt)
          t)
         ((eq (plist-get result :status) 'held)
          (agent--before-exit-cleanup-receipt)
          (agent--before-exit-hold buffer result))
         (t
          (agent--before-exit-cleanup-receipt)
          (agent--before-exit-fail buffer result))))
    t))

(defun agent--backend-denies-idle-p (backend buffer)
  "Return non-nil when BACKEND's idle probe reports BUFFER as still working.
Unlike `agent--backend-affirms-idle-p', a backend without an
`:idle-p' probe returns nil here, so it cannot defer a decision it has
no evidence for."
  (when-let* ((struct (agent-backend backend))
              (fn (agent-backend-idle-p struct)))
    (not (funcall fn buffer))))

(defun agent--backend-turn-end-background-p (backend buffer)
  "Return non-nil when BACKEND reports background work left by BUFFER's turn.
A backend without a `:turn-end-background-p' probe returns nil, so it
cannot defer a decision it has no evidence for."
  (when-let* ((struct (agent-backend backend))
              (fn (agent-backend-turn-end-background-p struct)))
    (funcall fn buffer)))

(defun agent--before-exit-read-receipt (file)
  "Return the validated closeout receipt from FILE.
The result is a plist whose `:status' is `success', `no-op',
`held', `failure', `missing', or `invalid'."
  (if (not (file-readable-p file))
      '(:status missing :message "no receipt file was written")
    (condition-case err
        (let* ((data (with-temp-buffer
                       (let ((coding-system-for-read 'utf-8))
                         (insert-file-contents file))
                       (json-parse-buffer :object-type 'plist
                                          :array-type 'list
                                          :null-object nil
                                          :false-object nil)))
               (status (plist-get data :status)))
          (cond
           ((equal status "success") (plist-put data :status 'success))
           ((equal status "no-op") (plist-put data :status 'no-op))
           ((equal status "held") (plist-put data :status 'held))
           ((equal status "failure") (plist-put data :status 'failure))
           (t (list :status 'invalid
                    :message (format "invalid receipt status `%s'" status)))))
      (error (list :status 'invalid
                   :message (format "invalid receipt: %s"
                                    (error-message-string err)))))))

(defun agent--before-exit-hold (buffer result)
  "Stop BUFFER's closeout chain because receipt RESULT holds it for the user.
Show the receipt's message as a notice rather than a warning, reset
the chain so that a later exit request starts it afresh, and mark
BUFFER as awaiting input.  The completion event that delivered the
receipt is left unconsumed, so the usual ready alert still fires.
`agent-before-exit-stopped-functions' are then run.  Return nil."
  (let* ((skill (agent--before-exit-current-skill-name))
         (detail (or (plist-get result :message) "no message given")))
    (agent--before-exit-reset)
    (message "agent: %s needs your input before exit: %s" skill detail)
    (when (buffer-live-p buffer)
      (agent--session-set-state buffer 'awaiting-input))
    (run-hook-with-args 'agent-before-exit-stopped-functions buffer detail)
    nil))

(defun agent--before-exit-current-skill-name ()
  "Return the name of the running before-exit skill entry, or a placeholder."
  (let ((entry (plist-get agent--before-exit :current-entry)))
    (or (and entry (agent--before-exit-skill-entry-name entry))
        "before-exit skill")))

(defun agent--before-exit-fail (buffer result)
  "Stop BUFFER's closeout chain because of receipt RESULT.
The chain is reset, a warning says why, and
`agent-before-exit-stopped-functions' are run.  Return nil."
  (let* ((skill (agent--before-exit-current-skill-name))
         (detail (or (plist-get result :message)
                     (format "status `%s'" (plist-get result :status))))
         (message-text (format "agent: %s closeout stopped: %s"
                               skill detail)))
    (agent--before-exit-reset)
    (display-warning 'agent message-text :warning)
    (message "%s" message-text)
    (when (buffer-live-p buffer)
      (agent--session-set-state buffer 'awaiting-input))
    (run-hook-with-args 'agent-before-exit-stopped-functions buffer detail)
    nil))

(defun agent--before-exit-duplicate-completion-p (completion)
  "Return non-nil when COMPLETION duplicates the last completion event."
  (let ((last (plist-get agent--before-exit :last-completion)))
    (and (memq completion '(stop idle-prompt))
         (memq last '(stop idle-prompt))
         (not (eq completion last)))))

(defun agent--before-exit-restart-watchdog (buffer)
  "Restart BUFFER's watchdog after its before-exit chain advances."
  (agent--before-exit-cancel-watchdog)
  (setq agent--before-exit
        (plist-put agent--before-exit :timer
                   (agent--before-exit-start-watchdog buffer))))

(defun agent--before-exit-timeout (buffer)
  "Advance BUFFER's before-exit chain if it missed a stop, or keep waiting.
When `agent--before-exit-missed-stop-p' holds, take the step the stop
event would have taken, so a receipt-gated entry is still judged by its
receipt.  A chain that is still armed afterwards warns, unless the step
started the next skill, and is checked again after another
`agent-before-exit-timeout' seconds, since a lost stop may be the reason
it is still waiting."
  (when agent--before-exit
    (setq agent--before-exit
          (plist-put agent--before-exit :timer nil))
    (when (and (plist-get agent--before-exit :held)
               (eq (car (plist-get agent--before-exit :hold)) 'prepare))
      (agent--before-exit-fail buffer '(:message "Exit settings timed out")))
    (unless (and agent--before-exit
                 (agent--before-exit-missed-stop-p buffer)
                 (agent--before-exit-step buffer))
      (when (agent--before-exit-awaiting-stop-p)
        (message "agent: before-exit skill timed out in %s; waiting for completion"
                 (buffer-name buffer))))
    (when (and (agent--before-exit-awaiting-stop-p)
               (not (plist-get agent--before-exit :timer)))
      (agent--before-exit-restart-watchdog buffer))
    t))

(defun agent--before-exit-missed-stop-p (buffer)
  "Return non-nil when BUFFER's chain seems to have missed its stop event.
A chain waiting for the turn that preceded it needs only the backend's
`:idle-p' probe.  A running chain also needs `:reported-idle-p': there a
wrong answer submits the next skill into a turn still in progress, and
the screen alone cannot tell, since a permission dialog can look like
the input prompt."
  (let ((backend (agent--detect-backend buffer)))
    (and (agent--backend-affirms-idle-p backend buffer)
         (or (eq (plist-get agent--before-exit :state) 'waiting-for-idle)
             (agent--backend-reports-idle-p backend buffer)))))

(defun agent--before-exit-awaiting-stop-p ()
  "Return non-nil when the current buffer's chain awaits a stop event."
  (memq (plist-get agent--before-exit :state) '(waiting-for-idle running)))

(defun agent--before-exit-close (buffer backend)
  "Mark BUFFER's chain as closing and schedule BACKEND's exit."
  (agent--before-exit-cancel-watchdog)
  (agent--before-exit-cleanup-receipt)
  (setq agent--before-exit (plist-put agent--before-exit :state 'closing))
  (agent-session-event buffer 'exit-request)
  (run-at-time 0 nil #'agent--exit-after-before-exit-skill backend buffer)
  t)

(cl-defgeneric agent--prepare-exit-settings (_backend _buffer _hold _done)
  "Prepare BACKEND session BUFFER for cleanup, returning nil if ready.
For asynchronous changes return non-nil and call DONE with nil on success
or a failure message.  If cleanup resumed in another buffer, pass that
buffer as the second argument.  Check HOLD before doing deferred work."
  nil)

(defun agent--before-exit-prepare (backend buffer)
  "Let BACKEND prepare BUFFER before submitting its first cleanup command."
  (let* ((hold (list 'prepare))
         (done (lambda (failure &optional replacement)
                 (agent--before-exit-prepared
                  backend (or replacement buffer) hold failure))))
    (setq agent--before-exit
          (plist-put (plist-put agent--before-exit :hold hold) :held t))
    (or (condition-case err
            (agent--prepare-exit-settings backend buffer hold done)
          (error (funcall done (error-message-string err)) t))
        (and (agent--before-exit-release buffer hold)
             (agent--before-exit-submit-next buffer)))))

(defun agent--before-exit-prepared (backend buffer hold failure)
  "Release HOLD in BACKEND session BUFFER, stopping on FAILURE."
  (when (agent--before-exit-release buffer hold)
    (with-current-buffer buffer
      (cond (failure (agent--before-exit-fail buffer (list :message failure)))
            ((agent--before-exit-submit-next buffer)
             (agent--before-exit-restart-watchdog buffer))
            (t (agent--before-exit-close buffer backend))))))

(defun agent--before-exit-resumed (buffer chain)
  "Continue CHAIN in resumed BUFFER, rebuilding steps owned by the old buffer."
  (with-current-buffer buffer
    (cl-pushnew #'agent--before-exit-teardown agent--teardown-functions)
    (setq agent--before-exit
          (plist-put chain :queue
                     (append (agent--before-exit-steps buffer)
                             (seq-remove #'agent--before-exit-step-entry-p
                                         (plist-get chain :queue)))))
    (agent--before-exit-restart-watchdog buffer)))

(defun agent--before-exit-submit-next (buffer)
  "Submit the next queued before-exit step or skill in BUFFER.
Skip entries that yield no command, and return non-nil when one
is submitted."
  (let ((backend (agent--detect-backend buffer))
        sent)
    (while (and (not sent) (plist-get agent--before-exit :queue))
      (let* ((queue (plist-get agent--before-exit :queue))
             (entry (car queue))
             (command (agent--before-exit-skill-command backend entry)))
        (setq agent--before-exit
              (plist-put agent--before-exit :queue (cdr queue)))
        (when command
          (agent--before-exit-cleanup-receipt)
          (let ((receipt-file
                 (and (agent--before-exit-skill-entry-receipt-p entry)
                      (agent--before-exit-make-receipt-file))))
            (setq agent--before-exit
                  (plist-put agent--before-exit :current-entry entry))
            (setq agent--before-exit
                  (plist-put agent--before-exit :receipt-file receipt-file))
            (when receipt-file
              (setq command
                    (concat command " --receipt-file "
                            (shell-quote-argument receipt-file)))))
          (agent--before-exit-announce
           entry command (agent--before-exit-submit command buffer))
          (setq sent t))))
    sent))

(defun agent--before-exit-announce (entry command outcome)
  "Say that chain ENTRY, which COMMAND runs, started or waits to start.
OUTCOME is what `agent--before-exit-submit' returned for COMMAND."
  (message "%s %s; this session will close when the before-exit skills finish"
           (if (eq outcome 'waiting)
               "Waiting for the anger lock to start"
             "Started")
           (if (agent--before-exit-step-entry-p entry)
               (format "the %s step"
                       (agent--before-exit-skill-entry-name entry))
             command)))

(defun agent--before-exit-submit (command buffer)
  "Submit COMMAND, the chain's next command, to BUFFER; return how it went.
The value is that of `agent-submit-when-unlocked', which holds COMMAND
back while the anger lock is active, since a prompt sent then is blocked
and lost.  The chain records a token for COMMAND as `:hold', and is
`:held' while COMMAND waits: no event advances it then.  A held-back
COMMAND that cannot be sent stops the chain."
  (let* ((hold (list command))
         (outcome (agent-submit-when-unlocked
                   command buffer
                   (lambda (reason)
                     (agent--before-exit-not-sent buffer hold reason))
                   (lambda () (agent--before-exit-release buffer hold)))))
    (setq agent--before-exit
          (plist-put (plist-put agent--before-exit :hold hold)
                     :held (eq outcome 'waiting)))
    outcome))

(defun agent--before-exit-release (buffer hold)
  "Return non-nil when BUFFER's chain still waits to send the command of HOLD.
HOLD is the token `agent--before-exit-submit' recorded for the command.
The chain is then held no longer, since the command is about to be sent.
Nil means the chain was reset meanwhile, so the command must not be
sent."
  (when (and (agent--before-exit-hold-p buffer hold)
             (plist-get (buffer-local-value 'agent--before-exit buffer) :held))
    (with-current-buffer buffer
      (setq agent--before-exit (plist-put agent--before-exit :held nil)))
    t))

(defun agent--before-exit-not-sent (buffer hold reason)
  "Stop BUFFER's chain because the command of HOLD was not sent, for REASON.
HOLD is the token `agent--before-exit-submit' recorded for the command.
A chain that was reset meanwhile is left alone."
  (when (agent--before-exit-hold-p buffer hold)
    (with-current-buffer buffer
      (agent--before-exit-fail buffer (list :message reason)))))

(defun agent--before-exit-hold-p (buffer hold)
  "Return non-nil when HOLD is the token of the command BUFFER's chain is on."
  (and (buffer-live-p buffer)
       (eq (plist-get (buffer-local-value 'agent--before-exit buffer) :hold)
           hold)))

(defun agent--before-exit-make-receipt-file ()
  "Return a nonexistent receipt path in a new private directory."
  (let ((directory (make-temp-file "agent-closeout-" t)))
    (set-file-modes directory #o700)
    (expand-file-name "receipt.json" directory)))

(defun agent--before-exit-cleanup-receipt ()
  "Remove the current closeout receipt directory, if any."
  (when-let* ((file (plist-get agent--before-exit :receipt-file))
              (directory (file-name-directory file)))
    (when (file-directory-p directory)
      (delete-directory directory t))
    (setq agent--before-exit
          (plist-put agent--before-exit :receipt-file nil))))

(defun agent--before-exit-reset ()
  "Clear the current buffer's chain state and watchdog."
  (agent--before-exit-cancel-watchdog)
  (agent--before-exit-cleanup-receipt)
  (setq agent--before-exit nil))

(defun agent--before-exit-start-watchdog (buffer)
  "Return a timer that warns when BUFFER's chain reaches the timeout."
  (run-at-time agent-before-exit-timeout nil
               #'agent--before-exit-watchdog-fire buffer))

(defun agent--before-exit-watchdog-fire (buffer)
  "Warn about BUFFER's before-exit chain when the watchdog expires."
  (when (buffer-live-p buffer)
    (agent--before-exit-transition buffer 'timeout)))

(defun agent--before-exit-cancel-watchdog ()
  "Cancel the current buffer's before-exit watchdog timer, if any."
  (when-let* ((timer (plist-get agent--before-exit :timer)))
    (cancel-timer timer)
    (setq agent--before-exit (plist-put agent--before-exit :timer nil))))

(defun agent--before-exit-cancel-for-user (buffer)
  "Cancel BUFFER's before-exit chain because the user submitted a prompt.
A chain that stays armed after the user resumes work would fire its
next skill into that work on the next stop event."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and agent--before-exit
                 (memq (plist-get agent--before-exit :state)
                       '(waiting-for-idle running)))
        (agent--before-exit-reset)
        (message "agent: before-exit chain cancelled in %s; the user submitted a prompt"
                 (buffer-name buffer))))))

(defun agent--before-exit-teardown ()
  "Cancel the before-exit watchdog at session teardown.
Member of `agent--teardown-functions', registered when a chain
starts."
  (agent--before-exit-cancel-watchdog)
  (agent--before-exit-cleanup-receipt))

(defun agent--before-exit-ready-to-close-p (backend buffer)
  "Return non-nil when BUFFER can close after a before-exit skill.
BACKEND may veto closing while the submitted command is still
unaccepted at the prompt."
  (if-let* ((struct (agent-backend backend))
            (fn (agent-backend-before-exit-ready-to-close-p struct)))
      (funcall fn buffer)
    t))

(defun agent--backend-affirms-idle-p (backend buffer)
  "Return non-nil when BACKEND's close-readiness probe affirms BUFFER is idle.
The `:idle-p' probe supplies positive idle evidence, so a backend
without one returns nil here.  It is separate from
`:before-exit-ready-to-close-p' on purpose: that veto runs on every
chain step, where a probe with observation lag (such as a screen
scrape not yet redrawn at the moment a stop event fires) would
strand the chain, while this probe is consulted only when arming
and when the watchdog fires."
  (when-let* ((struct (agent-backend backend))
              (fn (agent-backend-idle-p struct)))
    (funcall fn buffer)))

(defun agent--backend-reports-idle-p (backend buffer)
  "Return non-nil when BACKEND's `:reported-idle-p' reports BUFFER idle.
A backend without that source returns nil, so it never advances a
running chain on the watchdog."
  (when-let* ((struct (agent-backend backend))
              (fn (agent-backend-reported-idle-p struct)))
    (funcall fn buffer)))

(defun agent--exit-after-before-exit-skill (_backend buffer)
  "Exit the session in BUFFER without re-running before-exit hooks."
  (when (buffer-live-p buffer)
    (agent--exit-session buffer)))

(defun agent--before-exit-skill-queue (backend buffer)
  "Return the ordered before-exit skill entries applicable to BUFFER.
Return nil when no configured entry matches its directory."
  (seq-filter
   (lambda (entry)
     (agent--before-exit-skill-directory-match-p
      backend buffer (agent--before-exit-skill-entry-directories entry)))
   (agent--before-exit-skill-entries)))

(defun agent--before-exit-skill-entries ()
  "Return the configured ordered before-exit skill entries.
Use `agent-before-exit-skill-names' when set; otherwise fall back to a
single-entry list built from `agent-before-exit-skill-name'."
  (or agent-before-exit-skill-names
      (and agent-before-exit-skill-name
           (not (string-empty-p agent-before-exit-skill-name))
           (list agent-before-exit-skill-name))))

(defun agent--before-exit-skill-entry-name (entry)
  "Return the name of before-exit ENTRY, a skill or a step."
  (cond ((agent--before-exit-step-entry-p entry)
         (or (plist-get (cdr entry) :name) "before-exit"))
        ((consp entry) (car entry))
        (t entry)))

(defun agent--before-exit-skill-entry-directories (entry)
  "Return the directory restriction for before-exit ENTRY.
Fall back to `agent-before-exit-skill-directories' when ENTRY sets none."
  (or (and (consp entry) (plist-get (cdr entry) :directories))
      agent-before-exit-skill-directories))

(defun agent--before-exit-skill-entry-args (entry)
  "Return the extra command-argument string for before-exit ENTRY, or nil."
  (and (consp entry) (plist-get (cdr entry) :args)))

(defun agent--before-exit-skill-entry-receipt-p (entry)
  "Return non-nil when before-exit ENTRY requires a closeout receipt."
  (and (consp entry) (plist-get (cdr entry) :receipt)))

(defun agent--before-exit-skill-directory-match-p (backend buffer directories)
  "Return non-nil if BACKEND session BUFFER lies within DIRECTORIES.
A nil DIRECTORIES matches every session."
  (or (null directories)
      (when-let* ((directory (agent--buffer-directory backend buffer)))
        (cl-some (lambda (candidate)
                   (file-in-directory-p directory (file-truename candidate)))
                 directories))))

(defun agent--buffer-directory (_backend buffer)
  "Return the normalized directory for BUFFER's session.
_BACKEND is unused; the directory comes from BUFFER's
`agent-session' struct."
  (when-let* ((session (agent-session buffer))
              (directory (agent-session-directory session)))
    (file-name-as-directory (file-truename directory))))

(defun agent--before-exit-skill-command (backend entry)
  "Return the interactive command string for before-exit ENTRY on BACKEND.
Append ENTRY's `:args' when present.  A step's command is its prompt,
on a backend that text can be sent to."
  (when-let* ((struct (agent-backend backend)))
    (if (agent--before-exit-step-entry-p entry)
        (and (or (agent-backend-submit struct)
                 (agent-backend-send-string struct))
             (plist-get (cdr entry) :prompt))
      (when-let* ((prefix (agent-backend-skill-command-prefix struct)))
        (let ((args (agent--before-exit-skill-entry-args entry)))
          (concat prefix (agent--before-exit-skill-entry-name entry)
                  (and args (concat " " args))))))))

(defun agent--skill-argument-candidates (skill)
  "Return completion candidates for SKILL's arguments.
SKILL is a plist.  If the skill has an :argument-source glob,
resolve it relative to the skill's directory and return file stems.
If it has :argument-choices, return those.  Otherwise return nil."
  (or (when-let* ((source (plist-get skill :argument-source))
                  (skill-dir (file-name-directory (plist-get skill :path))))
        (let ((pattern (expand-file-name source skill-dir)))
          (mapcar (lambda (f)
                    (file-name-sans-extension (file-name-nondirectory f)))
                  (file-expand-wildcards pattern))))
      (plist-get skill :argument-choices)))

(defun agent-parse-skill-frontmatter (file)
  "Parse skill frontmatter from FILE and return a plist.
Recognizes :name, :description, :argument-hint, :argument-source,
:argument-choices, :argument-default, :argument-multiple,
:user-invocable, and :model."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (when (looking-at-p "---")
      (forward-line 1)
      (let ((start (point))
            (result nil))
        (when (re-search-forward "^---$" nil t)
          (dolist (line (split-string
                         (buffer-substring-no-properties
                          start (line-beginning-position))
                         "\n" t))
            (when (string-match "^\\([a-z0-9_-]+\\): *\\(.*\\)$" line)
              (setq result
                    (agent--put-skill-frontmatter-field
                     result
                     (match-string 1 line)
                     (agent--clean-skill-frontmatter-value
                      (match-string 2 line)))))))
        result))))

(defun agent--clean-skill-frontmatter-value (value)
  "Return normalized frontmatter VALUE."
  (let ((val (string-trim value)))
    (if (string-match "^[\"']\\(.*\\)[\"']$" val)
        (match-string 1 val)
      val)))

(defun agent--put-skill-frontmatter-field (plist key value)
  "Return PLIST with frontmatter KEY set to VALUE when recognized."
  (pcase key
    ("name" (plist-put plist :name value))
    ("description" (plist-put plist :description value))
    ("argument-hint" (plist-put plist :argument-hint value))
    ("argument-source" (plist-put plist :argument-source value))
    ("argument-choices"
     (plist-put plist :argument-choices
                (mapcar #'string-trim (split-string value "," t))))
    ("argument-default" (plist-put plist :argument-default value))
    ("argument-multiple"
     (plist-put plist :argument-multiple
                (not (string= (downcase value) "false"))))
    ("user-invocable"
     (plist-put plist :user-invocable
                (not (string= (downcase value) "false"))))
    ("model" (plist-put plist :model value))
    (_ plist)))

(defun agent--discover-all-skills ()
  "Discover user-invocable skills from all registered backends.
Calls `agent-discover-skills' for each backend, filters out skills
marked `user-invocable: false', and returns a combined list of
skill plists, each augmented with `:backend'."
  (let (all-skills)
    (dolist (entry agent-backends)
      (dolist (skill (agent-discover-skills (car entry)))
        (unless (and (plist-member skill :user-invocable)
                     (not (plist-get skill :user-invocable)))
          (push (plist-put (copy-sequence skill) :backend (car entry))
                all-skills))))
    (sort all-skills (lambda (a b)
                       (string< (plist-get a :name) (plist-get b :name))))))

(defun agent--skill-candidate (skill)
  "Return a unique completion candidate for SKILL."
  (let* ((backend (plist-get skill :backend))
         (label (or (when-let* ((struct (agent-backend backend)))
                      (agent-backend-label struct))
                    (symbol-name backend))))
    (propertize (format "%s [%s]" (plist-get skill :name) label)
                'agent-skill skill)))

(defun agent--skill-candidates (skills)
  "Return completion candidates for SKILLS with embedded skill plists."
  (mapcar #'agent--skill-candidate skills))

(defun agent--skill-from-candidate (candidate candidates)
  "Return the skill plist for CANDIDATE from CANDIDATES."
  (or (get-text-property 0 'agent-skill candidate)
      (get-text-property 0 'agent-skill
                         (cl-find candidate candidates :test #'string=))))

;;;###autoload
(defun agent-handoff (&optional buffer-name target-directory)
  "Close the current session and start a new one with the handoff prompt.
The /handoff skill must have been run first to write the handoff
file.  BUFFER-NAME optionally names the source session buffer; it
defaults to the current buffer.  TARGET-DIRECTORY optionally
selects the new session directory and takes precedence over a
`target-directory' value in the handoff file's YAML front matter.
Without either value, the new session starts in the source
directory.  The account is preserved and the handoff contents are
passed as the initial prompt."
  (interactive)
  (let* ((source (agent--handoff-source-buffer buffer-name))
         (source-session (agent--handoff-session source))
         (backend (agent-session-backend source-session))
         (handoff (agent--read-handoff (agent--handoff-file backend)))
         (source-directory (agent-session-directory source-session))
         (requested-directory
          (or (and target-directory
                   (not (string-empty-p target-directory))
                   target-directory)
              (plist-get handoff :target-directory)))
         (resolved-directory
          (and requested-directory
               (agent--handoff-resolve-directory requested-directory
                                                 source-directory)))
         (session (agent--handoff-target-session
                   source-session resolved-directory)))
    (when (and source
               (not (agent--confirm-no-captured-prompts
                     backend source "Handoff")))
      (user-error "Handoff aborted"))
    (let ((named (and source (buffer-local-value 'agent--named source)))
          (inherited (agent--kill-handoff-source
                      backend source source-directory)))
      (agent--inherit-session-variables
       (agent--mark-named
        (agent-start-session session :initial-prompt
                             (plist-get handoff :prompt))
        named)
       inherited))))

(defun agent--handoff-source-buffer (buffer-name)
  "Return the session buffer named BUFFER-NAME, or the current buffer.
Return nil when neither names a live session buffer."
  (cond
   ((and buffer-name (not (string-empty-p buffer-name)))
    (let ((buffer (agent-session-buffer-for-name buffer-name)))
      (unless buffer
        (user-error "No session buffer named `%s'" buffer-name))
      (unless (agent--detect-backend buffer)
        (user-error "Buffer `%s' is not an AI session" buffer-name))
      buffer))
   ((agent--detect-backend (current-buffer))
    (current-buffer))))

(defun agent--handoff-session (source)
  "Return the session to hand off to, derived from SOURCE.
Without a SOURCE buffer, build a session for a prompted backend in
`default-directory'."
  (if source
      (agent-session source)
    (agent-session-create :backend (agent--resolve-backend)
                          :directory default-directory)))

(defun agent--handoff-file (backend)
  "Return the handoff file configured for BACKEND."
  (or (alist-get backend agent-handoff-files)
      (user-error "No handoff file configured for backend `%s'" backend)))

(defun agent--read-handoff-file (file)
  "Return the trimmed contents of handoff FILE, validating it."
  (plist-get (agent--read-handoff file) :prompt))

(defun agent--read-handoff (file)
  "Return the prompt and optional target directory from handoff FILE."
  (unless (file-exists-p file)
    (user-error "No handoff file at %s — run /handoff first" file))
  (let* ((contents (with-temp-buffer
                     (insert-file-contents file)
                     (string-trim (buffer-string))))
         (metadata (agent--handoff-front-matter contents))
         (prompt (if metadata
                     (plist-get metadata :prompt)
                   contents)))
    (when (string-empty-p prompt)
      (user-error "Handoff file is empty — run /handoff first"))
    (list :prompt prompt
          :target-directory (and metadata
                                 (plist-get metadata :target-directory)))))

(defun agent--handoff-front-matter (contents)
  "Return Agent handoff metadata from CONTENTS, or nil.
Recognize YAML front matter only when it contains a
`target-directory' field, so ordinary Markdown front matter stays
part of the prompt."
  (when (string-match "\\`---[ \t]*\r?\n" contents)
    (let ((header-start (match-end 0)))
      (when (string-match "^---[ \t]*\r?\n" contents header-start)
        (let* ((header-end (match-beginning 0))
               (prompt-start (match-end 0))
               (header (substring contents header-start header-end)))
          (when (string-match
                 "^target-directory:[ \t]*\\(.*\\)[ \t]*\r?$" header)
            (list :target-directory (string-trim (match-string 1 header))
                  :prompt (string-trim (substring contents prompt-start)))))))))

(defun agent--handoff-resolve-directory (directory base-directory)
  "Return existing DIRECTORY as an absolute path relative to BASE-DIRECTORY."
  (when (string-empty-p directory)
    (user-error "Handoff target directory is empty"))
  (let ((expanded (expand-file-name directory base-directory)))
    (unless (file-directory-p expanded)
      (user-error "Handoff target directory does not exist: %s" expanded))
    (agent-session--normalize-directory expanded)))

(defun agent--handoff-target-session (session directory)
  "Return a new session for a handoff from SESSION, without its id.
A handoff starts a fresh conversation, so the source's id does not carry
over.  DIRECTORY replaces SESSION's directory when non-nil."
  (agent-session-create
   :backend (agent-session-backend session)
   :account (agent-session-account session)
   :directory (or directory (agent-session-directory session))
   :instance (agent-session-instance session)))

(defun agent--kill-handoff-source (backend source dir)
  "Kill SOURCE, or the single existing BACKEND buffer in DIR.
The fallback handles emacsclient invocations that reach Emacs
without the requesting buffer name; leaving that buffer alive
would trigger an instance-name prompt and break unattended loops.
Return what the buffer killed passes on to its successor, as
`agent--session-inheritance' does."
  (when-let* ((target (or source
                          (agent--single-session-buffer-for-dir backend dir))))
    (prog1 (agent--session-inheritance target)
      (let ((agent-session-being-replaced t))
        (agent--force-kill-buffer target)))))

(defun agent--session-inheritance (buffer)
  "Return what session BUFFER passes on to the session replacing it.
The result is an alist of each variable in
`agent-session-inherited-variables' that is buffer-local in BUFFER and
its value there."
  (delq nil (mapcar (lambda (variable)
                      (when (local-variable-p variable buffer)
                        (cons variable
                              (buffer-local-value variable buffer))))
                    agent-session-inherited-variables)))

(defun agent--inherit-session-variables (buffer inheritance)
  "Set in session BUFFER the variables INHERITANCE records; return BUFFER.
INHERITANCE is as `agent--session-inheritance' returns it for the
session BUFFER replaces."
  (when inheritance
    (with-current-buffer buffer
      (pcase-dolist (`(,variable . ,value) inheritance)
        (set (make-local-variable variable) value))))
  buffer)

(defun agent--single-session-buffer-for-dir (backend dir)
  "Return the only BACKEND session buffer for DIR, or signal on ambiguity."
  (let* ((find-fn (when-let* ((struct (agent-backend backend)))
                    (agent-backend-find-buffers-for-dir struct)))
         (buffers (and find-fn (funcall find-fn dir))))
    (pcase buffers
      ('nil nil)
      (`(,buffer) buffer)
      (_ (user-error "Multiple sessions already exist for %s"
                     (abbreviate-file-name dir))))))

(defvar server-eval-args-left)

;;;###autoload
(defun agent-handoff-from-emacsclient ()
  "Run `agent-handoff' with client-provided arguments.
The first value in `server-eval-args-left' names the session
buffer that requested the handoff.  The optional second value is
the target directory."
  (interactive)
  (let ((buffer-name (car server-eval-args-left))
        (target-directory (cadr server-eval-args-left)))
    (setq server-eval-args-left nil)
    (agent-handoff buffer-name target-directory)))

;;;###autoload
(defun agent-run-skill ()
  "Discover and run a skill from any registered backend.
Shows an aggregated list of all skills with an indication of
the backend next to each."
  (interactive)
  (let* ((skills (agent--discover-all-skills))
         (_ (unless skills (user-error "No user-invocable skills found")))
         (skill-candidates (agent--skill-candidates skills))
         (max-cand-len (apply #'max (mapcar #'length skill-candidates)))
         (annotate
          (lambda (cand)
            (when-let* ((skill (agent--skill-from-candidate
                                cand skill-candidates)))
              (let ((desc (or (plist-get skill :description) "")))
                (concat (make-string (- (+ max-cand-len 2) (length cand)) ?\s)
                        (propertize desc 'face 'completions-annotations))))))
         (candidate (completing-read
                     "Skill: "
                     (lambda (str pred action)
                       (if (eq action 'metadata)
                           `(metadata (annotation-function . ,annotate))
                         (complete-with-action
                          action skill-candidates str pred)))
                     nil t))
         (skill (agent--skill-from-candidate candidate skill-candidates))
         (backend (plist-get skill :backend))
         ;; Prompt for arguments using skill metadata
         (hint (plist-get skill :argument-hint))
         (candidates (agent--skill-argument-candidates skill))
         (default (plist-get skill :argument-default))
         (multiple-p (plist-get skill :argument-multiple))
         (args (cond
                ((and candidates multiple-p)
                 (let ((selected (completing-read-multiple
                                  (format "Arguments %s: " (or hint ""))
                                  candidates)))
                   (when selected (string-join selected " "))))
                (candidates
                 (let ((selected (completing-read
                                  (format "Arguments%s: "
                                          (cond
                                           ((and hint default)
                                            (format " %s (default %s)" hint default))
                                           (hint (format " %s" hint))
                                           (default (format " (default %s)" default))
                                           (t "")))
                                  candidates nil nil nil nil default)))
                   (unless (string-empty-p selected) selected)))
                (hint
                 (let ((input (read-string (format "Arguments %s: " hint))))
                   (unless (string-empty-p input) input))))))
    (agent--run-skill backend skill args)))

(defun agent--run-skill (backend skill arguments)
  "Run SKILL plist with ARGUMENTS through BACKEND's run-prompt slot."
  (let ((run (or (when-let* ((struct (agent-backend backend)))
                   (agent-backend-run-prompt struct))
                 (user-error "Backend `%s' does not register run-prompt"
                             backend)))
        (name (plist-get skill :name)))
    (message "Running skill %s..." name)
    (funcall run (agent--skill-prompt skill arguments)
             :directory default-directory
             :callback
             (cl-function
              (lambda (text &key error)
                (agent--display-skill-result name text error))))))

(defun agent--skill-prompt (skill arguments)
  "Return the CLI prompt for SKILL plist with ARGUMENTS.
Skills from `slash' roots use the backend CLI's native slash
expansion; skills from `file' roots point the CLI at the skill
file directly."
  (let ((name (plist-get skill :name))
        (args (and arguments (not (string-empty-p arguments)) arguments)))
    (if (eq (plist-get skill :style) 'slash)
        (if args (format "/%s %s" name args) (format "/%s" name))
      (format (string-join
               '("Run the skill `%s`%s."
                 ""
                 "Skill file: %s"
                 ""
                 "Read the skill file first and follow its instructions exactly."
                 "Resolve relative paths mentioned by the skill relative to the skill file's directory.%s")
               "\n")
              name
              (if args (format " with these arguments: %s" args) "")
              (plist-get skill :path)
              (if args (format "\n\nArguments: %s" args) "")))))

(defun agent--display-skill-result (name text error)
  "Display skill NAME output TEXT, noting ERROR when non-nil."
  (let ((buf (get-buffer-create (format "*Agent skill: %s*" name))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "#+title: %s — %s\n" name
                        (format-time-string "%Y-%m-%d %H:%M:%S")))
        (when error
          (insert (format "#+error: %s\n" error)))
        (insert "\n")
        (insert (or text "(no output)"))
        (unless (string-suffix-p "\n" (or text "")) (insert "\n")))
      (org-mode)
      (goto-char (point-min)))
    (pop-to-buffer buf)
    (message "Skill %s %s" name (if error (format "failed: %s" error) "complete"))))

(defun agent-discover-skills (backend)
  "Discover all skills for BACKEND from its registered skill roots.
Return a list of skill plists with :name, :description, :path,
:style, and the argument metadata recognized by
`agent-parse-skill-frontmatter'.  Later roots shadow earlier ones."
  (let ((roots-fn (when-let* ((struct (agent-backend backend)))
                    (agent-backend-skill-roots struct)))
        (skills (make-hash-table :test #'equal)))
    (dolist (root (and roots-fn (funcall roots-fn)))
      (let ((dir (car root))
            (style (cdr root)))
        (when (file-directory-p dir)
          (dolist (file (file-expand-wildcards
                         (expand-file-name "*/SKILL.md" dir)))
            (when-let* ((meta (agent-parse-skill-frontmatter file))
                        (name (plist-get meta :name)))
              (puthash name (append meta (list :path file :style style))
                       skills))))))
    (let (result)
      (maphash (lambda (_name skill) (push skill result)) skills)
      (sort result (lambda (a b)
                     (string< (plist-get a :name) (plist-get b :name)))))))

;;;###autoload
(defun agent-debug-backtrace (&optional existing)
  "Route the backtrace in the current buffer to an AI session.
Save it to `agent-backtrace-file', ask `gptel' which packages the
backtrace implicates, let the user pick one, and start a session in that
package's source directory with instructions to read the saved backtrace
and fix the bug.  With prefix argument EXISTING send those instructions
to a running session instead."
  (interactive "P")
  (agent--act-on-context #'agent--backtrace-context existing))

(defun agent--backtrace-context (callback)
  "Call CALLBACK with the context for the backtrace in this buffer.
Saving the backtrace kills its buffer, which exits the debugger's
`recursive-edit' and unwinds this frame, so identification is scheduled
to run after the current command rather than called here.  The scheduled
call runs after `agent--context-wants-directory' has been unbound again,
so its value is read here and handed over."
  (let ((file (expand-file-name agent-backtrace-file))
        (wants-directory agent--context-wants-directory))
    (run-with-timer 0 nil #'agent--backtrace-context-for-file
                    file wants-directory callback)
    (agent-save-backtrace)))

(defconst agent--backtrace-prompt
  "Read the backtrace at %s. Identify the bug, fix it, and commit the fix."
  "Prompt submitted for a saved backtrace, formatted with its file path.")

(defun agent--backtrace-context-for-file (file wants-directory callback)
  "Call CALLBACK with the context for backtrace FILE.
WANTS-DIRECTORY non-nil identifies the package the backtrace implicates
and anchors the context in its source directory, which costs a model
request and a prompt; nil skips both and leaves the context unanchored,
since a session that is already running is where the instructions are
going either way."
  (let ((context (list :payload (format agent--backtrace-prompt file)
                       :submit t)))
    (if wants-directory
        (agent--debug-read-package-directory
         file
         (lambda (directory)
           (funcall callback (append (list :directory directory) context))))
      (funcall callback context))))

;;;###autoload
(defun agent-save-backtrace ()
  "Save the current Emacs backtrace and return its file path."
  (interactive)
  (unless (string-match-p "\\*Backtrace\\*" (buffer-name))
    (user-error "Not in a backtrace buffer"))
  (let ((file (expand-file-name agent-backtrace-file))
        (contents (buffer-string)))
    (make-directory (file-name-directory file) t)
    (with-temp-buffer
      (insert contents)
      (write-region (point-min) (point-max) file nil 'silent))
    (kill-new file)
    (kill-buffer)
    (message "Backtrace saved to %s" (abbreviate-file-name file))
    file))

(defun agent--session-source-directory (directory)
  "Resolve DIRECTORY to its registered Elpaca source when in a build tree.
Use the package's source root, since build layouts can rearrange source
files.  Leave directories outside registered build trees unchanged.
Refuse a missing source instead of starting in a replaceable build tree."
  (if-let* (((fboundp 'elpaca--queued))
             (entry
              (cl-find-if
               (lambda (entry)
                 (when-let* ((build (elpaca<-build-dir (cdr entry))))
                   (string-prefix-p
                    (file-name-as-directory (expand-file-name build))
                    (file-name-as-directory (expand-file-name directory)))))
               (elpaca--queued))))
      (let ((source (elpaca-source-dir (cdr entry))))
        (if (and source (file-directory-p source))
            (file-name-as-directory (expand-file-name source))
          (user-error "Elpaca source directory is missing: %s" source)))
    directory))

(defun agent--package-source-directory (package)
  "Return a source directory for PACKAGE, or nil."
  (or (when-let* ((entry (and (fboundp 'elpaca-get) (elpaca-get package)))
                  ((fboundp 'elpaca-source-dir)))
        (elpaca-source-dir entry))
      (when (require 'find-func nil t)
        (condition-case nil
            (file-name-directory (find-library-name (symbol-name package)))
          (error nil)))))

(defvar gptel-backend)
(defvar gptel-include-reasoning)
(defvar gptel-model)
(defvar gptel-use-tools)
(defvar gptel--known-backends)
(declare-function gptel-request "gptel")

(defun agent--gptel-response-text (response)
  "Return final text from gptel RESPONSE, or nil.
Custom gptel callbacks may receive non-text events such as
reasoning blocks before the final response."
  (when (stringp response)
    response))

(defun agent--debug-read-package-directory (backtrace-file callback)
  "Identify candidate packages from BACKTRACE-FILE and let the user choose.
Ask a light LLM to list all packages implicated in the backtrace,
then present the list via `completing-read' and call CALLBACK with the
source directory of the package the user selects."
  (unless (file-exists-p backtrace-file)
    (user-error "Backtrace file not found: %s" backtrace-file))
  (unless (and (require 'gptel nil t) (fboundp 'gptel-request))
    (user-error "Package `gptel' is required for backtrace debugging"))
  (message "Identifying packages from backtrace...")
  (let ((contents (agent--debug-backtrace-excerpt
                   (with-temp-buffer
                     (insert-file-contents backtrace-file)
                     (buffer-string))))
        (gptel-backend (alist-get agent-debug-backtrace-backend
                                  gptel--known-backends nil nil #'string=))
        (gptel-model agent-debug-backtrace-model)
        (gptel-include-reasoning nil)
        (gptel-use-tools nil))
    (gptel-request
     (format "Backtrace file: %s\n\nContents:\n%s" backtrace-file contents)
     :system "You are an Emacs expert. Given the backtrace, identify ALL Emacs packages that appear in the stack trace and could be the root cause of the error. Return ONLY a comma-separated list of package names, ordered from most likely root cause to least likely. For example: \"org-roam, org, emacsql\" or \"magit, transient, with-editor\"."
     :callback
     (lambda (response info)
       (if (not response)
           (message "gptel request failed: %s" (plist-get info :status))
         (when-let* ((text (agent--gptel-response-text response)))
           (let* ((candidates (mapcar #'string-trim
                                      (split-string text ",")))
                  (selected
                   (completing-read "Package to debug: " candidates nil
                                    nil nil nil (car candidates)))
                  (directory (or (agent--package-source-directory
                                  (intern selected))
                                 (user-error "Package `%s' not found"
                                             selected))))
             (funcall callback directory))))))))

(defconst agent--debug-backtrace-line-limit 400
  "Maximum characters kept per backtrace line sent to the model.")

(defconst agent--debug-backtrace-size-limit 100000
  "Maximum total characters of backtrace contents sent to the model.")

(defun agent--debug-backtrace-excerpt (contents)
  "Return backtrace CONTENTS truncated to fit within model request limits.
Backtraces can embed multi-megabyte printed objects in single frames,
which makes the identification request exceed API payload limits.  The
frame names at the start of each line are all the model needs, so long
lines are cut at `agent--debug-backtrace-line-limit' and the result is
capped at `agent--debug-backtrace-size-limit'."
  (let* ((lines (split-string contents "\n"))
         (trimmed (mapcar #'agent--debug-truncate-line lines))
         (joined (string-join trimmed "\n")))
    (if (> (length joined) agent--debug-backtrace-size-limit)
        (substring joined 0 agent--debug-backtrace-size-limit)
      joined)))

(defun agent--debug-truncate-line (line)
  "Return LINE cut at `agent--debug-backtrace-line-limit' characters."
  (if (> (length line) agent--debug-backtrace-line-limit)
      (concat (substring line 0 agent--debug-backtrace-line-limit)
              " [truncated]")
    line))

;;;###autoload
(defun agent-act-on-thing-at-point (&optional existing)
  "Route the thing at point to an AI session.
Start a new session for it, or with prefix argument EXISTING send it to
a running session chosen by completion.  A thing that already has a
session, as an org task that records one, has that session shown
instead, and resumed if need be, with nothing sent; a double prefix
argument starts a new session for it all the same.  The thing is the
first entry in `agent-at-point-things' whose predicate matches: a
backtrace, a Slack message naming a session to resume, a Slack message,
a Forge notification or topic, an email, a Telegram message, a Linear
issue mirrored by `org-linear', or an org TODO, the last two in an org
buffer or an agenda."
  (interactive "P")
  (agent--act-on-context
   (or (agent--extractor-at-point)
       (user-error "Nothing to act on at point; expected a backtrace, a Slack message, a Forge notification or topic, an email, a Telegram message, a Linear issue, or an org TODO"))
   existing))

(defconst agent-at-point-default-things
  '((agent--backtrace-at-point-p . agent--backtrace-context)
    (agent--slack-resume-at-point-p . agent-slack-resume-context)
    (agent--slack-message-at-point-p . agent-slack-context)
    (agent--forge-topic-at-point-p . agent-forge-context)
    (agent--mu4e-message-at-point-p . agent-mu4e-context)
    (agent--telega-message-at-point-p . agent-telega-context)
    (agent--org-linear-issue-at-point-p . agent-org-linear-context)
    (agent--org-todo-at-point-p . agent-todo-context))
  "The things this file declares for `agent-at-point-things', in order.")

(defvar agent--at-point-things-declared nil
  "The `agent-at-point-default-things' of the version of this file last loaded.
Nil before the file is first loaded, and in an Emacs whose last load of
it was of a version older than this variable.")

(defvar agent-at-point-things (copy-sequence agent-at-point-default-things)
  "Things `agent-act-on-thing-at-point' recognizes, in order.
Each entry is a cons of a predicate called with no arguments in the
current buffer and an extractor called with one continuation.  Every
predicate answers from the buffer alone, without loading the module
that owns its extractor.

The entries this file declares are `agent-at-point-default-things'.
Loading the file again, as when the package is updated in a running
Emacs, brings the list up to date with them and keeps what the user made
of it; see `agent--merge-default-things'.

An extractor calls its continuation with a context plist: `:directory'
when the thing carries a working directory, as an absolute path,
`:suggested-directory' when it worked one out and the user should still
be asked, `:text' when it carries only text for a project to be chosen
from, `:payload' for what to send, `:submit' for whether to submit it,
an optional `:after' thunk run once the payload is delivered, in the
buffer the command was invoked from, `:todo', a marker at the org
entry the thing is, when it is one, and `:instance', the instance name a
session started for the thing takes, made unique among the live sessions
in its directory; without it the session is named as any other started
there.  A context that names an existing
session instead carries `:resume-id', `:backend' and `:directory', and
that session is shown or resumed with no payload.  The continuation is
called rather than returned to because extraction can require network
round-trips, and it may therefore run in another buffer than the one
the thing was read from.  An extractor that has to work for its
directory leaves it out when `agent--context-wants-directory' says the
directory would be discarded.

An extractor whose symbol has an `agent-origin-function' property names
where its things come from: that function, called with no arguments in
the current buffer, returns the origin string matched against
`agent-account-origin-rules', which picks the account whose project
sources are offered.  One whose symbol has an `agent-backend-function'
property names the backend a session started for its things runs on:
that function, called the same way, returns a registered backend, and
no backend is then asked for, or nil for the usual choice.")

(defun agent--merge-default-things (things declared defaults)
  "Return THINGS brought up to date with DEFAULTS, the entries now declared.
DECLARED is the list of entries that were declared when THINGS was last
brought up to date.  An entry of DEFAULTS that is not in DECLARED is
new: it is put before the first of the defaults after it that THINGS
has, else at the end, unless THINGS already has an entry with its
predicate.  An entry of DECLARED that is no longer in DEFAULTS is
removed.  Every other entry of THINGS stays where it is, so the entries
the user added or changed are kept, and an entry the user removed stays
away."
  (let ((things (seq-remove (lambda (thing)
                              (and (member thing declared)
                                   (not (member thing defaults))))
                            things))
        (next nil))
    (dolist (default (reverse defaults))
      (cond ((assq (car default) things)
             (setq next (car default)))
            ((not (member default declared))
             (setq things (agent--insert-thing default things next)
                   next (car default)))))
    things))

(defun agent--insert-thing (thing things next)
  "Return THINGS with THING before the entry whose predicate is NEXT.
THING goes at the end when NEXT is nil."
  (let ((tail (and next (seq-drop-while (lambda (entry)
                                          (not (eq (car entry) next)))
                                        things))))
    (append (seq-take things (- (length things) (length tail)))
            (list thing)
            tail)))

;; `defvar' leaves the list alone once it has a value, so the entries
;; this version declares are merged into it each time the file is loaded.
(setq agent-at-point-things
      (agent--merge-default-things agent-at-point-things
                                   agent--at-point-things-declared
                                   agent-at-point-default-things)
      agent--at-point-things-declared agent-at-point-default-things)

(put 'agent-slack-resume-context 'agent-names-session t)
(put 'agent-slack-context 'agent-origin-function #'agent-slack-origin)
(put 'agent-mu4e-context 'agent-origin-function #'agent-mu4e-origin)
(put 'agent-org-linear-context 'agent-origin-function #'agent-org-linear-origin)
(put 'agent-todo-context 'agent-backend-function #'agent-todo-chosen-backend)
(put 'agent-org-linear-context 'agent-backend-function
     #'agent-todo-chosen-backend)

(defun agent--extractor-at-point ()
  "Return the extractor for the thing at point, or nil when there is none."
  (cdr (seq-find (lambda (thing) (funcall (car thing)))
                 agent-at-point-things)))

(defvar agent-show-session-elsewhere nil
  "Non-nil to show a session acted on in another window, keeping this one.
`agent-act-on-thing-at-point' reads it when called and keeps its value
for the session it shows later, once the thing's context is extracted:
the session is then shown in a window other than the selected one, and
the selected window stays selected.  Bind it around a call, as
`agent-act-on-tasks-other-window' does.")

(defun agent--act-on-context (extractor existing)
  "Extract a context with EXTRACTOR and deliver it to a session.
With EXISTING non-nil the context goes to a running session chosen by
completion; otherwise a new session is started for it, unless the thing
already has a session, which is then shown and nothing is extracted; see
`agent-recorded-session-functions'.  EXISTING is a raw prefix argument,
and a double one, (16), asks for a new session whatever the thing
already has.  Extraction can
be asynchronous, so the buffer the command was invoked from and the
backend and account resolved there are captured now and threaded through
delivery: by the time the continuation runs, the user may have moved or
selected another account.  A running session brings its own directory, so
extraction is told not to resolve one, and told which account to resolve
it for; see `agent--context-wants-directory' and
`agent--context-account'.  The backend is the one the thing's extractor
names, when it names one; see `agent--extractor-backend'.  The account
is the one the thing's origin names, when its extractor reports one, and
otherwise the persisted selection; see `agent--extractor-origin'.  An
extractor whose symbol has the `agent-names-session' property answers
with an existing session, so no backend or account is resolved for it
and nothing is prompted for."
  (let* ((fresh (equal existing '(16)))
         (existing (and existing (not fresh)))
         (elsewhere agent-show-session-elsewhere))
    (unless (and (not existing) (not fresh)
                 (agent--showing-session elsewhere
                                         #'agent--show-recorded-session))
      (let* ((origin (current-buffer))
             (names-session (and (symbolp extractor)
                                 (get extractor 'agent-names-session)))
             (target (unless (or existing names-session)
                       (agent--resolve-backend-account
                        (agent--extractor-origin extractor)
                        (agent--extractor-backend extractor))))
             (agent--context-wants-directory
              (not (or existing names-session)))
             (agent--context-account (cdr target)))
        (funcall extractor
                 (lambda (context)
                   (agent--showing-session
                    elsewhere
                    (lambda ()
                      (agent--deliver-context context existing origin
                                              target)))))))))

(defun agent--showing-session (elsewhere function)
  "Call FUNCTION, showing the session it shows elsewhere when ELSEWHERE.
With ELSEWHERE non-nil, the buffers FUNCTION displays go to a window
other than the selected one, also those it switches to, and the selected
window stays selected; see `agent-show-session-elsewhere'.  Return what
FUNCTION returns."
  (if elsewhere
      (let ((kept (selected-window)))
        (save-selected-window
          (let ((display-buffer-overriding-action
                 `((,(lambda (buffer alist)
                       (agent--display-beside kept buffer alist)))))
                (switch-to-buffer-obey-display-actions t))
            (funcall function))))
    (funcall function)))

(defun agent--display-beside (kept buffer alist)
  "Display BUFFER in a window other than KEPT, and return that window.
It is the window already showing BUFFER, else another window of KEPT's
frame, else a new one split from KEPT.  ALIST is the display action's
alist.  Measuring from KEPT rather than from the selected window keeps
BUFFER out of KEPT after a backend that shows its session has selected
it.  Nil when KEPT is no longer live, so that the next action is tried."
  (when (window-live-p kept)
    (with-selected-window kept
      (let ((alist (cons '(inhibit-same-window . t) alist)))
        (or (display-buffer-reuse-window buffer alist)
            (display-buffer-use-some-window buffer alist)
            (display-buffer-pop-up-window buffer alist))))))

(defun agent--show-recorded-session ()
  "Show the session the thing at point already has; return its buffer, or nil.
The session is the one `agent-recorded-session-functions' name.  Nil
when they name none, and when the one they name cannot be resumed and
the user agreed to a new one; see `agent--confirm-new-session'."
  (when-let* ((origin (current-buffer))
              (context (run-hook-with-args-until-success
                        'agent-recorded-session-functions))
              (buffer (agent--recorded-session-buffer context)))
    (when (buffer-live-p origin)
      (with-current-buffer origin
        (run-hook-with-args 'agent-delivery-functions context buffer)))
    buffer))

(defun agent--recorded-session-buffer (context)
  "Show the session CONTEXT names and return its buffer, or nil.
CONTEXT is as `agent-recorded-session-functions' return it.  Nil is
returned for a session that can be neither shown nor resumed, once the
user has agreed to a new one; see `agent--confirm-new-session'."
  (cond
   ((plist-get context :buffer)
    (pop-to-buffer (plist-get context :buffer)
                   '((display-buffer-reuse-window
                      display-buffer-same-window))))
   ((plist-get context :lost)
    (agent--confirm-new-session context))
   (t (condition-case err
          (let ((agent-inhibit-prompts t))
            (agent--resume-context-session context))
        (error
         (agent--confirm-new-session context (error-message-string err)))))))

(defun agent--confirm-new-session (context &optional detail)
  "Ask whether a new session may replace the one CONTEXT names; return nil.
That session can be neither shown nor resumed, and DETAIL, when non-nil,
says why.  A new session is given the thing again, as a task's brief,
so it is not started unasked.  Return nil when the user agrees, so that
the thing is routed as if it had no session.  Signal a `user-error'
when the user declines, and without asking when `agent-inhibit-prompts'
is non-nil."
  (let ((reason (format "%s cannot be resumed%s"
                        (if (plist-get context :todo)
                            "This task's session"
                          "The recorded session")
                        (if detail (format " (%s)" detail) ""))))
    (when (or agent-inhibit-prompts
              (not (y-or-n-p (format "%s. Start a new one? " reason))))
      (user-error "%s; no session started" reason))
    nil))

(defun agent--extractor-origin (extractor)
  "Return the origin of the thing EXTRACTOR reads at point, or nil.
The origin comes from the function in EXTRACTOR's `agent-origin-function'
property, called in the current buffer."
  (when-let* (((symbolp extractor))
              (function (get extractor 'agent-origin-function)))
    (funcall function)))

(defun agent--extractor-backend (extractor)
  "Return the backend a session started for EXTRACTOR's thing runs on, or nil.
The backend comes from the function in EXTRACTOR's
`agent-backend-function' property, called in the current buffer.  Nil
leaves the choice to `agent--resolve-backend'."
  (when-let* (((symbolp extractor))
              (function (get extractor 'agent-backend-function)))
    (funcall function)))

(defun agent--resolve-backend-account (&optional thing-origin backend)
  "Return the current context's backend and its account.
The backend is BACKEND when non-nil, and nothing is then asked;
otherwise the one `agent--resolve-backend' returns.  The account is the
selection `agent-account-origin-rules' gives THING-ORIGIN, the origin
string of the thing being routed, and otherwise the persisted
selection."
  (let ((backend (or backend (agent--resolve-backend))))
    (cons backend (or (agent-account-origin-selection backend thing-origin)
                      (agent-account-current backend)))))

(defun agent--deliver-context (context existing origin target)
  "Deliver CONTEXT to a session, choosing a running one when EXISTING.
A context naming a session to resume reopens that session whatever
EXISTING says.  ORIGIN is the buffer the command was invoked from.
TARGET is the cons of backend and account resolved there."
  (cond
   ((plist-get context :resume-id) (agent--resume-context-session context))
   (existing (agent--deliver-to context (agent--read-session-buffer) origin))
   (t (agent--deliver-to-new-session context origin target))))

(defun agent--resume-context-session (context)
  "Show the session CONTEXT names, resuming it when it has no buffer.
CONTEXT carries `:resume-id', `:backend' and `:directory', and may carry
`:account', the account to resume under when it is not the one the
directory gets, and `:instance', the instance name to resume under, as
the name the session had; a live session that holds that name makes it
NAME-N, and the resumed session's display name always shows it, as it
did; see `agent--start-named-session'.  Without `:instance' the name is
derived from the session id, as for a resumed branch.  Either way a
directory that already has a session never stops to ask for a name.  A
live session is shown in the window already showing it, else in the
selected window, as the session switcher does, never in a new split.
Return the session buffer."
  (let* ((session-id (plist-get context :resume-id))
         (backend (plist-get context :backend))
         (directory (file-name-as-directory
                     (expand-file-name (plist-get context :directory))))
         (name (plist-get context :instance))
         (session (agent-session-create
                   :backend backend
                   :account (plist-get context :account)
                   :directory directory
                   :instance (unless name
                               (agent--resume-instance-name session-id))))
         (buffer (or (agent--buffer-for-session-id session-id)
                     (progn
                       (agent--check-resumable session session-id)
                       (if name
                           (agent--start-named-session
                            session name :resume-id session-id)
                         (agent-start-session session
                                              :resume-id session-id))))))
    (pop-to-buffer buffer '((display-buffer-reuse-window
                             display-buffer-same-window)))
    buffer))

(defun agent--check-resumable (session session-id)
  "Signal an error unless SESSION-ID can be resumed as SESSION.
SESSION is the `agent-session' it would be resumed as.  The check is
the `:resumable-p' function of SESSION's backend, asked under SESSION's
account, or when it has none the account `agent-account-resolve' gives
its directory, as `agent-start-session' would.  A backend without the
function is not checked."
  (when-let* ((backend (agent-session-backend session))
              (check (agent-backend-resumable-p (agent-backend backend))))
    (let ((account (or (agent-session-account session)
                       (let ((agent-inhibit-prompts t))
                         (agent-account-resolve
                          backend nil (agent-session-directory session))))))
      (unless (funcall check session-id account)
        (error "Session %s has no conversation to resume; it was closed before its first message"
               session-id)))))

(defun agent--resume-instance-name (session-id)
  "Return an instance name derived from SESSION-ID to resume it under."
  (format "resume-%s" (substring session-id 0 (min 8 (length session-id)))))

(defun agent--deliver-to-new-session (context origin target)
  "Start a session for CONTEXT using TARGET and deliver it there.
An anchored context names its own directory; any other has its project
read from the captured account's sources, ranked by its text or led by
the directory it suggests.  ORIGIN is the buffer the command was invoked
from.  TARGET is a cons of backend and account."
  (let ((backend (car target))
        (account (cdr target)))
    (if-let* ((directory (plist-get context :directory)))
        (agent--start-and-deliver context backend directory origin)
      (agent-project-read
       account
       (plist-get context :text)
       "Project: "
       (lambda (directory)
         (agent--start-and-deliver context backend directory origin))
       (plist-get context :suggested-directory)))))

(defun agent--start-and-deliver (context backend directory origin)
  "Start a BACKEND session in DIRECTORY for CONTEXT and deliver it there.
A payload the context asks to submit is given to the new session as its
initial prompt, which the backend hands over at launch rather than
leaving to the terminal: on the CLI's command line where the backend can
do that, and otherwise sent by the backend once the session is up.
Typing it in instead would race the session's startup: nothing sequences
terminal input against a CLI that has only just been spawned, and a
directory the CLI has not seen before opens with a trust prompt that the
typed text would answer.  An unsubmitted payload is typed in, since it
is meant to sit in the prompt for the user to edit.  The session takes
the instance name the context carries as `:instance', when it carries
one.  ORIGIN is the buffer the command was invoked from.  Nothing is
started when a function of `agent-before-new-session-functions' refuses."
  (unless (run-hook-with-args-until-failure
           'agent-before-new-session-functions context directory)
    (user-error "No session was started in %s"
                (abbreviate-file-name directory)))
  (let* ((payload (plist-get context :payload))
         (submit (plist-get context :submit))
         (buffer (agent--start-session-in backend directory
                                          (and submit payload)
                                          (plist-get context :instance))))
    (unless submit
      (agent-send-string payload buffer))
    (agent--finish-delivery context buffer origin)))

(defun agent--start-session-in (backend directory
                                        &optional initial-prompt name)
  "Start a BACKEND session in DIRECTORY and return its buffer.
INITIAL-PROMPT, when non-nil, is submitted as the session's first user
message.  NAME, when non-nil, is the session's instance name, or NAME-N
when a live BACKEND session in DIRECTORY holds NAME, so nothing is asked,
and the session's display name always shows it.
Without NAME the first session in DIRECTORY is the default instance and
a later one has its name read."
  (let ((dir (file-name-as-directory (expand-file-name directory)))
        (label (when-let* ((struct (agent-backend backend)))
                 (agent-backend-label struct))))
    (message "Starting %s in %s..." label (abbreviate-file-name dir))
    (let ((session (agent-session-create :backend backend :directory dir)))
      (if name
          (agent--start-named-session session name
                                      :initial-prompt initial-prompt)
        (agent-start-session session :initial-prompt initial-prompt)))))

(defun agent--deliver-to (context buffer origin)
  "Deliver CONTEXT's payload to running session BUFFER and return it.
ORIGIN is the buffer the command was invoked from.  Nothing is sent, and
a `user-error' is signaled, when a function in
`agent-before-delivery-functions' returns nil."
  (agent--confirm-delivery context buffer origin)
  (if (plist-get context :submit)
      (agent--submit-for-command (plist-get context :payload) buffer)
    (agent-send-string (plist-get context :payload) buffer))
  (agent--finish-delivery context buffer origin))

(defun agent--confirm-delivery (context buffer origin)
  "Signal a `user-error' unless CONTEXT may be sent to running session BUFFER.
It may when every function in `agent-before-delivery-functions' returns
non-nil.  They run in ORIGIN, the buffer the command was invoked from,
when it is still live."
  (unless (with-current-buffer (if (buffer-live-p origin)
                                   origin
                                 (current-buffer))
            (run-hook-with-args-until-failure
             'agent-before-delivery-functions context buffer))
    (user-error "Nothing was sent to %s" (agent-display-name buffer))))

(defun agent--finish-delivery (context buffer origin)
  "Run CONTEXT's `:after' thunk, display session BUFFER and return it.
`agent-delivery-functions' run first, with CONTEXT and BUFFER.
The thunk acts on the thing at point, so it runs in ORIGIN, the buffer
the command was invoked from: starting a session pops to BUFFER and
makes it current, and an origin that died meanwhile has nothing left to
act on."
  (when (buffer-live-p origin)
    (with-current-buffer origin
      (run-hook-with-args 'agent-delivery-functions context buffer)
      (when-let* ((after (plist-get context :after)))
        (funcall after))))
  (display-buffer buffer)
  buffer)

(defun agent--backtrace-at-point-p ()
  "Return non-nil in a backtrace buffer."
  (string-match-p "\\*Backtrace\\*" (buffer-name)))

(defconst agent-resume-command-regexp
  (rx "claude" (+ space) "--resume" (+ space)
      (group (= 8 hex) "-" (= 4 hex) "-" (= 4 hex) "-" (= 4 hex) "-"
             (= 12 hex)))
  "Regexp matching a Claude Code resume command; group 1 is the session id.")

(defun agent--resume-session-id (text)
  "Return the session id of the first Claude Code resume command in TEXT."
  (when (and text (string-match agent-resume-command-regexp text))
    (match-string 1 text)))

(defun agent--slack-resume-at-point-p ()
  "Return non-nil when the Slack message at point has a resume command.
Reads only the buffer: the message is the run of text carrying the same
`ts' property as point, which is how `slack' marks a rendered message."
  (and (bound-and-true-p slack-current-buffer)
       (agent--resume-session-id (agent--slack-message-text-at-point))))

(defun agent--slack-message-text-at-point ()
  "Return the rendered text of the Slack message at point, or nil."
  (when-let* ((ts (or (get-text-property (point) 'ts)
                      (get-text-property (line-beginning-position) 'ts))))
    (let ((beg (point)) (end (point)))
      (while (and (> beg (point-min))
                  (equal (get-text-property (1- beg) 'ts) ts))
        (setq beg (1- beg)))
      (while (and (< end (point-max)) (equal (get-text-property end 'ts) ts))
        (setq end (1+ end)))
      (buffer-substring-no-properties beg end))))

(defun agent--slack-message-at-point-p ()
  "Return non-nil in a Slack message buffer.
Reads the buffer-local `slack-current-buffer', which `slack' sets on
every room buffer."
  (bound-and-true-p slack-current-buffer))

(defun agent--forge-topic-at-point-p ()
  "Return non-nil when a Forge notification or topic is at point.
Checks the major mode first, so a buffer that cannot hold a topic never
calls into `forge'.  A `magit-mode' buffer is current long before `forge'
is loaded, though, and forge's lookups carry no autoload cookie, so
their being defined is part of the question: a predicate answers from
the buffer, and neither loads a module nor raises."
  (and (derived-mode-p '(forge-notifications-mode forge-topic-mode magit-mode))
       (fboundp 'forge-notification-at-point)
       (fboundp 'forge-topic-at-point)
       (or (forge-notification-at-point) (forge-topic-at-point))))

(defun agent--slot-value (object slot)
  "Return OBJECT's dynamic EIEIO SLOT value.
The classes another package defines are not loaded when this file is
byte-compiled, so a literal `oref' would warn about every slot of theirs
being unknown."
  (eieio-oref object slot))

(defun agent--mu4e-message-at-point-p ()
  "Return non-nil when a mu4e message is at point.
Checks the major mode first, so a buffer that cannot hold a message
never calls into `mu4e'."
  (and (derived-mode-p '(mu4e-headers-mode mu4e-view-mode))
       (mu4e-message-at-point t)))

(defun agent--telega-message-at-point-p ()
  "Return non-nil when a telega message is at point.
Checks the major mode first, so a buffer that cannot hold a message
never calls into `telega'."
  (and (derived-mode-p '(telega-chat-mode telega-root-mode))
       (telega-msg-at (point))))

(defun agent--org-todo-at-point-p ()
  "Return non-nil when point is on an org TODO heading.
In an agenda the heading is the one the line at point shows."
  (agent--at-org-entry #'org-get-todo-state))

(defun agent--org-linear-issue-at-point-p ()
  "Return non-nil when point is on a Linear issue mirrored by `org-linear'.
Such an issue is an org heading carrying a `LINEAR_URL' property, read
in an org buffer or through the agenda line showing it, so no module of
`org-linear' has to be loaded to answer."
  (agent--at-org-entry (lambda () (org-entry-get nil "LINEAR_URL"))))

(defun agent--org-entry-marker ()
  "Return a marker at the org entry at point, or nil when there is none.
In an org buffer that is point itself, when it is under a heading.  In
an agenda it is the heading the line at point shows; the agenda resets
its own markers whenever it is rebuilt, so a copy is returned, which
keeps pointing at the heading after a sync redoes the agenda."
  (cond
   ((derived-mode-p 'org-agenda-mode)
    (when-let* ((marker (org-get-at-bol 'org-hd-marker))
                ((marker-buffer marker)))
      (copy-marker marker)))
   ((and (derived-mode-p 'org-mode) (not (org-before-first-heading-p)))
    (point-marker))))

(defun agent--at-org-entry (function)
  "Call FUNCTION with point at the org entry at point and return its value.
Return nil when there is no org entry at point; see
`agent--org-entry-marker'."
  (when-let* ((marker (agent--org-entry-marker)))
    (with-current-buffer (marker-buffer marker)
      (save-excursion
        (save-restriction
          (widen)
          (goto-char marker)
          (funcall function))))))

;;;###autoload
(defun agent-setup-kill-on-exit ()
  "Arrange for the buffer to be killed when the session process exits.
Consults the backend's `before-kill-check' slot, which may veto or
prompt before the buffer is killed.  A process that exits with a
non-zero code keeps its buffer, because the buffer holds the error that
explains the failure; a process ended by a signal is killed as usual."
  (interactive)
  (when-let* ((session (agent-session))
              (backend (agent-session-backend session))
              (process (get-buffer-process (current-buffer))))
    (agent--add-process-exit-hook
     (current-buffer)
     (lambda (buffer)
       (when (buffer-live-p buffer)
         (if (agent--failed-exit-p process)
             (message "%s exited with code %d; its buffer is kept to show why"
                      (buffer-name buffer) (process-exit-status process))
           (when (agent--before-kill-allowed-p backend buffer)
             (ignore-errors (kill-buffer buffer)))))))))

(defun agent--failed-exit-p (process)
  "Return non-nil when PROCESS exited on its own with a non-zero code."
  (and (processp process)
       (eq (process-status process) 'exit)
       (/= 0 (process-exit-status process))))

(defun agent--before-kill-allowed-p (backend buffer)
  "Return non-nil when killing session BUFFER is allowed by BACKEND.
The shared branch warning runs first, then the backend's own
`before-kill-check' slot, which may veto or prompt for its own
reasons."
  (let ((check (when-let* ((struct (agent-backend backend)))
                 (agent-backend-before-kill-check struct))))
    (and (with-current-buffer buffer
           (agent--confirm-kill-branches buffer backend))
         (or (null check)
             (with-current-buffer buffer
               (funcall check buffer))))))

(defun agent--add-process-exit-hook (buffer fn)
  "Call FN with BUFFER after the process in BUFFER exits.
Composes with any existing sentinel via `add-function', so
repeated calls and pre-existing sentinels all run."
  (when-let* ((proc (get-buffer-process buffer)))
    (unless (process-sentinel proc)
      (set-process-sentinel proc #'ignore))
    (add-function :after (process-sentinel proc)
                  (lambda (process _event)
                    (when (memq (process-status process) '(exit signal))
                      (funcall fn buffer))))))

;;;###autoload
(defun agent-exit ()
  "Exit the current AI session and kill its buffer.
Once any pending captured prompts are confirmed away, snoozes the
session and moves its buffer to the background, as
`agent--send-to-background' does, so that it stays out of the way while
the before-exit chain runs, then runs that chain and submits `/exit'.
Claude Code handles `/exit' natively; the codex backend intercepts it
and kills the session, since the Codex CLI has no `/exit'."
  (interactive)
  (let* ((session (or (agent-session)
                      (user-error "Not in an AI session buffer")))
         (backend (agent-session-backend session))
         (buffer (current-buffer)))
    (when (agent--confirm-no-captured-prompts backend buffer "Exit")
      (agent--exit-confirmed backend buffer))))

(defun agent--exit-confirmed (backend buffer)
  "Snooze BACKEND session BUFFER, run the before-exit chain, then exit it.
BUFFER goes to the background first; see `agent--send-to-background'."
  (unless (agent-session-snoozed-p buffer)
    (agent-toggle-snooze buffer))
  (agent--send-to-background buffer)
  (when (agent--run-before-exit-functions backend buffer)
    (agent--exit-session buffer)))

;;;###autoload
(defun agent-exit-without-skills ()
  "Exit the current AI session without running before-exit skills.
The steps of `agent-before-exit-step-functions' do not run either."
  (interactive)
  (let ((agent-before-exit-functions
         (remove #'agent-run-skill-before-exit agent-before-exit-functions)))
    (agent-exit)))

(defun agent-exit-buffer (buffer &optional without-skills)
  "Exit session BUFFER as `agent-exit' does, without prompting.
With WITHOUT-SKILLS, skip the before-exit skills, as
`agent-exit-without-skills' does.  Refuse when BUFFER has captured
prompts, which the exit would orphan.  When its process exits, kill
BUFFER without asking about the session's branches, since the caller
has already confirmed the exit."
  (let* ((session (or (agent-session buffer)
                      (user-error "Not an AI session buffer: %s" buffer)))
         (backend (agent-session-backend session))
         (agent-before-exit-functions
          (if without-skills
              (remove #'agent-run-skill-before-exit agent-before-exit-functions)
            agent-before-exit-functions)))
    (when (and (require 'agent-capture nil t)
               (> (agent-capture-pending-count backend buffer) 0))
      (user-error "%s has captured prompts; exit it from Emacs"
                  (agent-display-name buffer)))
    (with-current-buffer buffer
      (setq-local agent-warn-kill-with-branches nil))
    (agent--exit-confirmed backend buffer)))

(defun agent--send-to-background (buffer)
  "Take BUFFER off the screen and put it last among the buffers.
Every window showing BUFFER shows the buffer it showed before, as
`switch-to-prev-buffer' picks it, and stays: no window is deleted.
BUFFER is then buried, so that it is not the buffer offered next."
  (dolist (window (get-buffer-window-list buffer nil t))
    (switch-to-prev-buffer window 'bury))
  (bury-buffer buffer))

(defun agent--exit-session (buffer)
  "Exit session BUFFER without re-running before-exit hooks.
Submit `/exit', unless `agent--session-unstarted-p' holds: BUFFER may
be showing a picker that would take the text as a search, so kill its
process instead.  A function in `agent-exit-session-functions' that
ends the session itself, as Claude Code's does for a background
session, also skips `/exit'."
  (cond ((agent--session-unstarted-p buffer)
         (message "agent: %s has no conversation; killing it"
                  (buffer-name buffer))
         (agent--force-kill-buffer buffer))
        ((agent--backend-exit buffer))
        (t (agent-submit "/exit" buffer))))

(defvar agent-exit-session-functions nil
  "Functions that may end a session in place of `/exit'.
Each is called with the session buffer and returns non-nil when it
ended the session itself; the first to do so stops the rest.  When none
does, `agent--exit-session' submits `/exit'.")

(defun agent--backend-exit (buffer)
  "Let a function in `agent-exit-session-functions' end session BUFFER.
Return non-nil if one did."
  (run-hook-with-args-until-success 'agent-exit-session-functions buffer))

;;;###autoload
(defun agent-restart ()
  "Kill the current AI session and resume it in place.
Useful when a setting change requires relaunching the CLI.
Preserves the session's directory, instance name, and any
launch state the backend's `:restart-options' function captures; if
the active account differs from the session account, prompt for
which one to use.  Sessions in the selected account pool are routed
again according to current usage, without prompting.  Captured
prompts follow the session, also to a new account."
  (interactive)
  (let* ((session (or (agent-session)
                      (user-error "Not in an AI session buffer")))
         (backend (agent-session-backend session))
         (buffer (current-buffer)))
    (agent--restart-session
     buffer (lambda ()
              (agent-restart--account
               backend (agent-session-account session)
               (agent-session-directory session))))))

;;;###autoload
(defun agent-rename-session (buffer name)
  "Rename session BUFFER to NAME, the part of its name after the colon.
BUFFER defaults to the current session buffer, and is prompted for
when the current buffer is not a session or with a prefix argument.
The session keeps running: its CLI still names it by the name it was
started with, and `agent-session-buffer-for-name' routes that name to
the renamed buffer.  Captured prompts follow the session."
  (interactive
   (let ((buf (agent--resolve-session-buffer
               (and current-prefix-arg (agent--read-session-buffer)))))
     (list buf (agent--read-new-session-name buf))))
  (let ((session (or (agent-session buffer)
                     (user-error "Not an AI session buffer: %s" buffer))))
    (agent--check-instance-name
     (agent-session-backend session) (agent-session-directory session)
     name buffer)
    (when (equal name (agent-session-instance session))
      (user-error "%s is already named %s" (agent-display-name buffer) name))
    (agent--set-session-name buffer name t)))

(defun agent--set-session-name (buffer name named)
  "Give session BUFFER the instance name NAME, which must be free.
NAMED is the value the variable `agent--named' takes in BUFFER."
  (let ((session (agent-session buffer)))
    (with-current-buffer buffer
      (unless (equal name (agent-session-instance session))
        (unless agent--launch-name
          (setq agent--launch-name (buffer-name)))
        (agent--change-session-identity
         buffer (agent-session-account session) name)
        (rename-buffer (agent-session-buffer-name session)))
      (setq agent--named named))
    (agent--refresh-display-names)
    (agent--schedule-session-registry-save)))

(defun agent--read-new-session-name (buffer)
  "Read a new instance name for session BUFFER."
  (string-trim
   (read-string (format "Rename %s to: " (agent-display-name buffer))
                (agent-session-instance (agent-session buffer)))))

(defun agent-name-sessions ()
  "Name each live session that awaits a name after what it is about.
The names come from `agent-session-name-functions', and nothing is done
unless `agent-name-sessions-from-summary' is non-nil.  Being run when
new summaries arrive, this never signals for one session, so the others
are still named."
  (when (agent--names-from-summary-p)
    (dolist (buffer (agent-session-buffers))
      (with-demoted-errors "agent: a session could not be named: %S"
        (when (agent--awaits-name-p buffer)
          (when-let* ((name (run-hook-with-args-until-success
                             'agent-session-name-functions buffer)))
            (agent--name-session buffer name)))))))

(defconst agent--placeholder-instance-regexp
  (rx bos
      (or "new" "default" (seq (or "resume" "branch") "-" (>= 6 hex)))
      (* "-" (+ digit))
      eos)
  "Regexp matching the instance names a session gets when nobody names it.
Those are \"new-N\", \"default-N\" for a restored session whose name
was taken, and \"resume-ID\" and \"branch-ID\" for a resumed and a
branched one.")

(defun agent--awaits-name-p (buffer)
  "Return non-nil when session BUFFER may be named from its summary.
That takes a known conversation id, and a name that is a placeholder, is
that of the task BUFFER was started for, or was given by
`agent-name-sessions' for another conversation."
  (when-let* ((session (agent-session buffer))
              (id (agent-session-id session)))
    (let ((named (buffer-local-value 'agent--named buffer))
          (instance (agent-session-instance session)))
      (cond ((stringp named) (not (equal named id)))
            ((eq named 'task) t)
            (named nil)
            (t (or (null instance)
                   (string-match-p agent--placeholder-instance-regexp
                                   instance)))))))

(defun agent--name-session (buffer name)
  "Name session BUFFER NAME, or NAME-N when another session holds NAME.
Record that the name describes BUFFER's present conversation."
  (let* ((session (agent-session buffer))
         (backend (agent-session-backend session))
         (directory (agent-session-directory session))
         (holder (cdr (assoc name (agent--instance-holders backend directory))))
         (free (if (or (null holder) (eq holder buffer))
                   name
                 (agent--free-instance-name backend directory name))))
    (agent--set-session-name
     buffer
     (agent--check-instance-name backend directory free buffer)
     (agent-session-id session))
    (let ((inhibit-message t))
      (message "agent: a session is now named %s"
               (agent-display-name buffer)))))

(defun agent-restart-with-account (buffer selection &optional reviewed)
  "Restart session BUFFER under the account or pool SELECTION.
If REVIEWED is given, stop before restarting if routing changed.
Equivalent to selecting SELECTION with `agent-account-select' and then
choosing it when `agent-restart' asks which account to use, so the
selection also becomes the default for new sessions.  A pool is routed
to one of its members.  Never prompts; captured prompts follow the
session to its new account.  Return the new session buffer."
  (let* ((session (or (agent-session buffer)
                      (user-error "Not an AI session buffer: %s" buffer)))
         (backend (agent-session-backend session)))
    (unless (member selection (agent-account-selection-names backend))
      (user-error "No %s account or pool named `%s'" backend selection))
    (agent--restart-session
     buffer (lambda ()
              (let ((account (agent-restart--ensure-account
                              backend
                              (agent-account--route-selection
                               backend selection))))
                (when (and reviewed (not (equal account reviewed)))
                  (user-error "Account changed. Review the restart again"))
                (agent-check-session-start backend account)
                (agent-account-set backend selection)
                (agent-account-sync-selection backend selection)
                account)))))

(defun agent--restart-session (buffer account-fn &optional instance options)
  "Kill session BUFFER and resume it; return the new session buffer.
ACCOUNT-FN is called with no arguments once BUFFER is known to be
restartable, and returns the account to resume under.  INSTANCE, when
non-nil, is the instance name the resumed session takes instead of
BUFFER's.  The session's captured prompts follow it to its new account
and instance name, and the new buffer gets the variables in
`agent-session-inherited-variables'.  Pass OPTIONS to `agent-start-session'."
  (let* ((session (agent-session buffer))
         (backend (agent-session-backend session))
         (struct (agent-backend backend))
         (identity-fn (and struct (agent-backend-session-identity struct)))
         (session-id (or (and identity-fn (funcall identity-fn buffer))
                         (user-error "Current session has no session id")))
         (extra-options
          (when-let* ((fn (and struct (agent-backend-restart-options struct))))
            (funcall fn buffer)))
         (account (funcall account-fn))
         (state (agent--session-user-state buffer))
         (inherited (agent--session-inheritance buffer)))
    (agent-check-session-start backend account)
    (agent--change-session-identity buffer account instance)
    (let ((agent-session-being-replaced t))
      (agent--force-kill-buffer buffer))
    (let ((new (apply #'agent-start-session session
                      :resume-id session-id (append options extra-options))))
      (agent--restore-session-user-states (list (cons new state)))
      (agent--inherit-session-variables new inherited))))

(defun agent--change-session-identity (buffer account &optional instance)
  "Record ACCOUNT, and INSTANCE when non-nil, on session BUFFER.
The session's captured prompts are keyed by its identity, so they move
to the file the new identity names."
  (let* ((session (agent-session buffer))
         (backend (agent-session-backend session))
         (capture-file (agent--captured-prompts-file backend buffer)))
    (setf (agent-session-account session) account)
    (when instance
      (setf (agent-session-instance session) instance))
    (when capture-file
      (agent-capture-move-file capture-file
                               (agent-capture--file backend buffer)))))

(defun agent--captured-prompts-file (backend buffer)
  "Return the capture file of BACKEND session BUFFER, or nil.
Return nil when `agent-capture' is not installed."
  (and (require 'agent-capture nil t)
       (agent-capture--file backend buffer)))

(defun agent-restart--account (backend session-account &optional directory)
  "Return the account to restart a BACKEND session with.
SESSION-ACCOUNT is the account recorded on the session, and DIRECTORY
its directory.  The selected account is the one `agent-account-resolve'
picks for DIRECTORY, so a rule in `agent-account-directory-rules'
outranks the persisted selection.  Prompt for which account to use when
it differs from the selected account.  When the selection is a pool the
session's account belongs to, reroute within that pool without
prompting.

Return nil when neither is set, because the session ran under the
backend's ambient default home and the restart must reuse it.
Prompting here would instead force an account the session never had
and persist that choice globally, which also hides the session's own
transcript from account-scoped history browsers."
  (let ((selected (agent-account-resolve backend nil directory)))
    (agent-restart--ensure-account backend selected)
    (cond
     ((and session-account selected
           (not (agent-restart--session-in-selected-pool-p
                 backend session-account directory))
           (not (equal session-account selected)))
      (agent-restart--ensure-account
       backend
       (completing-read "Restart with account: "
                        (list selected session-account)
                        nil t nil nil selected)))
     (selected)
     (session-account
      (agent-restart--ensure-account backend session-account)))))

(defun agent-restart--session-in-selected-pool-p
    (backend session-account &optional directory)
  "Return non-nil when SESSION-ACCOUNT belongs to BACKEND's selected pool.
The selection is the one `agent-account-directory-rules' names for
DIRECTORY, else the persisted current selection."
  (when-let* ((selection (or (agent-account-directory-selection
                              backend directory)
                             (agent-account-current backend)))
              ((agent-account-pool-p backend selection)))
    (and session-account
         (member session-account
                 (agent-account-pool-members backend selection))
         t)))

(defun agent-restart--ensure-account (backend account)
  "Return ACCOUNT after checking it is configured for BACKEND."
  (when (and account (not (agent-account-home backend account)))
    (user-error "Account `%s' is not configured" account))
  account)

;;;; Session registry across Emacs restarts

(defcustom agent-session-registry-file
  (locate-user-emacs-file "agent-sessions.eld")
  "File recording the live sessions of every running Emacs.
Each Emacs rewrites its own record whenever a session starts, learns its
id, or ends, so the file stays current even when Emacs dies without
running its exit hooks.  `agent-restore-sessions' reads it to resume the
sessions of the last Emacs that died."
  :type 'file
  :group 'agent)

(defvar agent--session-registry-timer nil
  "Timer that saves the session registry after sessions change.")

;;;###autoload
(defconst agent--previous-emacs-choice "Previous Emacs"
  "Name under which the sessions of the Emacs that closed last are offered.")

(defun agent-restore-sessions (choice)
  "Resume the saved set of sessions CHOICE.
Offer the session groups saved with `agent-save-session-group' and the
sessions that were live when the previous Emacs closed, whether it quit,
crashed, was restarted, or went down with the machine.  Those are
offered only in the Emacs that follows it, until they are resumed, so
they do not pile up.
CHOICE is the name of a group, or the symbol `previous'.  Each session
is resumed with its backend, account, directory, instance, and session
id; sessions already live in this Emacs are skipped.  A group is kept,
so it can be restored again; a previous session that fails to resume
stays on offer, so the command can be run again."
  (interactive (list (agent--read-restore-choice)))
  (if (eq choice 'previous)
      (agent--restore-previous-sessions)
    (agent--restore-session-group choice)))

(defun agent--read-restore-choice ()
  "Read which saved set of sessions to resume.
Return the name of a session group, or the symbol `previous' for the
sessions of the Emacs that closed last.  Each candidate is annotated
with its session count and time."
  (let* ((previous (agent--previous-sessions))
         (choices (append
                   (when (plist-get previous :sessions)
                     (list (cons agent--previous-emacs-choice
                                 (append (list :previous t) previous))))
                   (agent--read-session-groups))))
    (unless choices
      (user-error "Nothing to restore: no saved session groups, and no sessions from the previous Emacs"))
    (let ((name (completing-read
                 "Restore sessions: "
                 (lambda (string predicate action)
                   (if (eq action 'metadata)
                       `(metadata
                         (annotation-function
                          . ,(lambda (name)
                               (agent--restore-choice-annotation
                                (cdr (assoc name choices))))))
                     (complete-with-action action choices string predicate)))
                 nil t)))
      (if (plist-get (cdr (assoc name choices)) :previous) 'previous name))))

(defun agent--restore-choice-annotation (set)
  "Return the annotation of the saved set of sessions SET in the restore prompt."
  (when set
    (format "  %d session%s, %s %s"
            (length (plist-get set :sessions))
            (if (cdr (plist-get set :sessions)) "s" "")
            (if (plist-get set :previous) "open when Emacs closed at" "saved")
            (format-time-string "%F %R" (plist-get set :saved)))))

(defun agent--previous-sessions ()
  "Return the previous Emacs's sessions that are not live, with their save time.
The result is a plist with `:saved' and `:sessions'."
  (let ((previous (plist-get (agent--save-session-registry) :previous)))
    (list :saved (plist-get previous :saved)
          :sessions (seq-remove (lambda (entry)
                                  (agent--buffer-for-session-id
                                   (plist-get entry :id)))
                                (plist-get previous :sessions)))))

(defun agent--restore-previous-sessions ()
  "Resume the sessions that were live when the previous Emacs closed.
Keep the ones that fail to resume on offer."
  (let* ((previous (agent--previous-sessions))
         (pending (plist-get previous :sessions)))
    (unless pending
      (user-error "No sessions from the previous Emacs to restore"))
    (let ((failed (agent--restore-session-entries pending)))
      (agent--write-session-registry
       (plist-put (agent--save-session-registry) :previous
                  (and failed (list :saved (plist-get previous :saved)
                                    :sessions (mapcar #'car failed)))))
      (if failed
          (message "Resumed %d of %d sessions; failed: %s"
                   (- (length pending) (length failed)) (length pending)
                   (mapconcat #'cdr failed "; "))
        (message "Resumed %d session%s" (length pending)
                 (if (cdr pending) "s" ""))))))

(defun agent--restore-session-entries (entries)
  "Resume each registry entry in ENTRIES.
An entry whose instance name another live session took in the meantime
resumes under the first free name derived from it.  Each resumed
session gets back the state recorded in the entry's `:state', as
`agent--restore-session-user-states' restores it.  Return a list of
\(ENTRY . ERROR-MESSAGE) for the entries that failed."
  (let (failed resumed)
    (dolist (entry entries)
      (condition-case err
          (push (cons (apply #'agent-start-session
                             (agent-session-create
                              :backend (plist-get entry :backend)
                              :account (plist-get entry :account)
                              :directory (plist-get entry :directory)
                              :instance (agent--free-entry-instance entry))
                             :resume-id (plist-get entry :id)
                             (plist-get entry :options))
                      (plist-get entry :state))
                resumed)
        (error
         (push (cons entry (format "%s: %s" (plist-get entry :directory)
                                   (error-message-string err)))
               failed))))
    (agent--restore-session-user-states (nreverse resumed))
    (nreverse failed)))

(defun agent--session-user-state (buffer)
  "Return the state the user set on session BUFFER, as a plist.
`:snoozed' is non-nil when BUFFER is snoozed, and `:snooze-until' is the
`float-time' at which a timed snooze ends.  `:wake-ups' is non-nil when
BUFFER accepts wake-ups, `:key' is its switcher key, and `:named' is
its value of the variable `agent--named'.  A resumed session gets
this state back from `agent--restore-session-user-states'."
  (let ((remaining (agent--snooze-remaining buffer)))
    (list :snoozed (agent-session-snoozed-p buffer)
          :snooze-until (and remaining (+ (float-time) remaining))
          :wake-ups (agent-session-accepts-wake-ups-p buffer)
          :key (gethash buffer agent--session-keys)
          :named (buffer-local-value 'agent--named buffer))))

(defun agent--restore-session-user-states (pairs)
  "Give resumed sessions back their recorded user state.
PAIRS is a list of (BUFFER . STATE), STATE being a plist that
`agent--session-user-state' returned for the session before it was
resumed, or nil when none was recorded.  A timed snooze resumes with
the time it had left, and one whose time ran out in the meantime is
not restored.  Every recorded key is released first and then reclaimed
by its buffer when no other session holds it, so resumed sessions can
trade keys among themselves; a buffer whose key is taken gets the first
free one."
  (dolist (pair pairs)
    (agent--apply-session-user-state (car pair) (cdr pair))
    (when (plist-get (cdr pair) :key)
      (remhash (car pair) agent--session-keys)))
  (agent--purge-dead-session-keys)
  (dolist (pair pairs)
    (when-let* ((key (plist-get (cdr pair) :key))
                ((not (member key (hash-table-values agent--session-keys)))))
      (agent--record-session-key (car pair) key)))
  (dolist (pair pairs)
    (with-current-buffer (car pair)
      (agent--assign-session-key))))

(defun agent--apply-session-user-state (buffer state)
  "Set session BUFFER's snooze and wake-ups as the plist STATE records.
STATE has the form `agent--session-user-state' returns."
  (let ((until (plist-get state :snooze-until)))
    (when (and (plist-get state :snoozed)
               (or (null until) (> until (float-time))))
      (agent--set-snoozed buffer t (and until (- until (float-time))))))
  (with-current-buffer buffer
    (setq agent--accepts-wake-ups (and (plist-get state :wake-ups) t))
    (when-let* ((named (plist-get state :named)))
      (setq agent--named named))
    (force-mode-line-update)))

(defun agent--free-entry-instance (entry)
  "Return the instance name to resume registry ENTRY under.
That is ENTRY's own instance unless a live session in its directory
holds it, and otherwise the first free name derived from it."
  (let* ((backend (plist-get entry :backend))
         (directory (plist-get entry :directory))
         (instance (or (plist-get entry :instance) "default")))
    (if (and directory
             (assoc instance (agent--instance-holders backend directory)))
        (agent--free-instance-name backend directory instance)
      (plist-get entry :instance))))

(defun agent--schedule-session-registry-save ()
  "Save the session registry shortly, coalescing bursts of changes.
Batch Emacs never records its sessions, so test and script runs cannot
displace the sessions of the Emacs that died last."
  (unless (or noninteractive agent--session-registry-timer)
    (setq agent--session-registry-timer
          (run-with-timer 1 nil #'agent--save-session-registry))))

(defun agent--save-session-registry ()
  "Record this Emacs's live sessions in `agent-session-registry-file'.
Return the registry written."
  (setq agent--session-registry-timer nil)
  (agent--write-session-registry
   (agent--session-registry-update (agent--read-session-registry)
                                   (agent--emacs-instance)
                                   (agent--session-registry-entries)
                                   (float-time))))

(defun agent--session-registry-update (registry self entries now)
  "Return REGISTRY with SELF's live sessions set to ENTRIES as of NOW.
SELF is a plist with the `:pid' and `:start' of this Emacs.  The
sessions of every other recorded Emacs that is no longer running become
the registry's `:previous' sessions, replacing the earlier ones even
when they had none, so only the Emacs that closed last is offered for
restoring."
  (let (live dead dead-sessions dead-saved)
    (dolist (instance (plist-get registry :instances))
      (cond
       ((agent--same-emacs-instance-p instance self))
       ((agent--emacs-instance-live-p instance) (push instance live))
       (t (setq dead t
                dead-sessions (append dead-sessions
                                      (plist-get instance :sessions))
                dead-saved (max (or dead-saved 0)
                                (plist-get instance :saved))))))
    (list :previous (cond (dead-sessions
                           (list :saved dead-saved :sessions dead-sessions))
                          (dead nil)
                          (t (plist-get registry :previous)))
          :instances (cons (append self (list :saved now :sessions entries))
                           (nreverse live)))))

(defun agent--emacs-instance ()
  "Return a plist identifying this Emacs by `:pid', `:start' and `:init'.
`:init' is when this Emacs started up.  It tells this Emacs from one
that `restart-emacs' replaced, which leaves the same process behind."
  (list :pid (emacs-pid)
        :start (alist-get 'start (process-attributes (emacs-pid)))
        :init (float-time before-init-time)))

(defun agent--same-emacs-instance-p (a b)
  "Return non-nil when instance plists A and B name the same Emacs.
An instance recorded without `:init' matches on its process alone."
  (and (equal (plist-get a :pid) (plist-get b :pid))
       (equal (plist-get a :start) (plist-get b :start))
       (or (null (plist-get a :init))
           (null (plist-get b :init))
           (equal (plist-get a :init) (plist-get b :init)))))

(defun agent--emacs-instance-live-p (instance)
  "Return non-nil when the Emacs INSTANCE describes is running.
Compare the process start time too, because a reboot reuses pids.  An
instance in this Emacs's process is live only if it is this Emacs, since
`restart-emacs' keeps the process of the Emacs it replaces."
  (if (eql (plist-get instance :pid) (emacs-pid))
      (agent--same-emacs-instance-p instance (agent--emacs-instance))
    (when-let* ((start (plist-get instance :start))
                (attributes (process-attributes (plist-get instance :pid)))
                (actual (alist-get 'start attributes)))
      (time-equal-p actual start))))

(defun agent--session-registry-entries ()
  "Return registry entries for this Emacs's resumable live sessions."
  (delq nil (mapcar #'agent--session-registry-entry
                    (agent-session-buffers))))

(defun agent--session-registry-entry (buffer)
  "Return the registry entry for session BUFFER, or nil.
A session is recorded only while it is live and its native id is known,
because only then can it be resumed.  The entry's `:state' records what
the user set on the session, as `agent--session-user-state' returns it."
  (when-let* (((not (buffer-local-value 'agent--teardown-done buffer)))
              (session (agent-session buffer))
              (id (agent-session-id session)))
    (list :backend (agent-session-backend session)
          :account (agent-session-account session)
          :directory (agent-session-directory session)
          :instance (agent-session-instance session)
          :id id
          :options (when-let* ((struct (agent-backend
                                        (agent-session-backend session)))
                               (fn (agent-backend-restart-options struct)))
                     (funcall fn buffer))
          :state (agent--session-user-state buffer))))

(defun agent--read-session-registry ()
  "Return the registry stored in `agent-session-registry-file', or nil."
  (agent--read-data-file agent-session-registry-file))

(defun agent--write-session-registry (registry)
  "Atomically write REGISTRY to `agent-session-registry-file'; return it."
  (agent--write-data-file agent-session-registry-file registry))

(defun agent--read-data-file (file)
  "Return the Lisp object stored in FILE, or nil when FILE does not exist."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (read (current-buffer)))))

(defun agent--write-data-file (file data)
  "Atomically write the Lisp object DATA to FILE; return DATA."
  (let ((temp (make-temp-file (expand-file-name
                               (concat (file-name-base file) "-")
                               (file-name-directory file)))))
    (with-temp-file temp
      (let ((print-length nil)
            (print-level nil))
        (prin1 data (current-buffer))))
    (rename-file temp file t))
  data)

;;;; Named session groups

(defcustom agent-session-groups-file
  (locate-user-emacs-file "agent-session-groups.eld")
  "File storing the session groups `agent-save-session-group' saves.
Each group maps a name to the resumable sessions that were live when it
was saved, recorded in the same form as `agent-session-registry-file'."
  :type 'file
  :group 'agent)

;;;###autoload
(defun agent-save-session-group (name)
  "Save every live resumable session as the session group NAME.
`agent-restore-sessions' resumes the group later.  Saving under an
existing NAME replaces that group after confirmation.  Afterwards, offer
to close the saved sessions as `agent-exit-without-skills' does."
  (interactive
   (list (completing-read "Save sessions as group: "
                          (mapcar #'car (agent--read-session-groups)))))
  (when (string-empty-p name)
    (user-error "Group name cannot be empty"))
  (let ((entries (agent--session-registry-entries))
        (groups (agent--read-session-groups)))
    (unless entries
      (user-error "No resumable sessions to save"))
    (when (and (assoc name groups)
               (not (y-or-n-p (format "Replace session group `%s'? " name))))
      (user-error "Session group `%s' not replaced" name))
    (agent--write-session-groups
     (cons (cons name (list :saved (float-time) :sessions entries))
           (assoc-delete-all name groups)))
    (message "Saved %d session%s as group `%s'" (length entries)
             (if (cdr entries) "s" "") name)
    (when (y-or-n-p (format "Close the %d saved session%s? " (length entries)
                            (if (cdr entries) "s" "")))
      (agent--exit-sessions-without-skills
       (delq nil (mapcar (lambda (entry)
                           (agent--buffer-for-session-id
                            (plist-get entry :id)))
                         entries))))))

(defun agent--exit-sessions-without-skills (buffers)
  "Exit each session in BUFFERS as `agent-exit-without-skills' does."
  (dolist (buffer buffers)
    (with-current-buffer buffer
      (agent-exit-without-skills))))

;;;###autoload
(defun agent-restore-session-group (name)
  "Resume every session saved in the session group NAME.
Use `agent-restore-sessions', which also offers the previous Emacs's
sessions."
  (interactive (list (agent--read-session-group-name "Restore session group: ")))
  (agent--restore-session-group name))

(make-obsolete 'agent-restore-session-group 'agent-restore-sessions "0.2")

(defun agent--restore-session-group (name)
  "Resume every session saved in the session group NAME.
Sessions already live in this Emacs are skipped.  The group is kept, so
it can be restored again; the sessions that fail to resume are reported."
  (let* ((group (or (cdr (assoc name (agent--read-session-groups)))
                    (user-error "No session group named `%s'" name)))
         (pending (seq-remove (lambda (entry)
                                (agent--buffer-for-session-id
                                 (plist-get entry :id)))
                              (plist-get group :sessions))))
    (unless pending
      (user-error "Every session in group `%s' is already live" name))
    (let ((failed (agent--restore-session-entries pending)))
      (if failed
          (message "Resumed %d of %d sessions; failed: %s"
                   (- (length pending) (length failed)) (length pending)
                   (mapconcat #'cdr failed "; "))
        (message "Resumed %d session%s from group `%s'" (length pending)
                 (if (cdr pending) "s" "") name)))))

;;;###autoload
(defun agent-delete-session-group (name)
  "Delete the session group NAME."
  (interactive (list (agent--read-session-group-name "Delete session group: ")))
  (agent--write-session-groups
   (assoc-delete-all name (agent--read-session-groups)))
  (message "Deleted session group `%s'" name))

(defun agent--read-session-group-name (prompt)
  "Read the name of a saved session group with PROMPT.
Each candidate is annotated with its session count and save time."
  (let ((groups (or (agent--read-session-groups)
                    (user-error "No saved session groups"))))
    (completing-read
     prompt
     (lambda (string predicate action)
       (if (eq action 'metadata)
           `(metadata
             (annotation-function
              . ,(lambda (name)
                   (when-let* ((group (cdr (assoc name groups))))
                     (format "  %d session%s, saved %s"
                             (length (plist-get group :sessions))
                             (if (cdr (plist-get group :sessions)) "s" "")
                             (format-time-string
                              "%F %R" (plist-get group :saved)))))))
         (complete-with-action action groups string predicate)))
     nil t)))

(defun agent--read-session-groups ()
  "Return the alist of session groups in `agent-session-groups-file'."
  (agent--read-data-file agent-session-groups-file))

(defun agent--write-session-groups (groups)
  "Atomically write GROUPS to `agent-session-groups-file'; return them."
  (agent--write-data-file agent-session-groups-file groups))

;;;; Transient boolean infix class

(eval-and-compile
  (defclass agent--boolean-variable (transient-lisp-variable)
    ()
    "A `transient-lisp-variable' that toggles a boolean on each press."))

(cl-defmethod transient-infix-read ((obj agent--boolean-variable))
  "Toggle the boolean value of OBJ."
  (not (oref obj value)))

;;;; Transient account infix class

(defun agent--account-summary ()
  "Return a one-line summary of every backend's current account."
  (mapconcat (lambda (entry)
               (format "%s: %s"
                       (car entry)
                       (or (agent-account-current (car entry)) "default")))
             (sort (copy-sequence agent-backends)
                   (lambda (a b) (string< (symbol-name (car a))
                                          (symbol-name (car b)))))
             "  "))

(eval-and-compile
  (defclass agent--account-variable (agent-account-variable)
    ((backend :initarg :backend :initform nil))
    "An infix showing every backend's account and setting one of them.
The backend acted on is resolved when the infix is invoked, so the
same entry works from a session buffer of either backend and prompts
only when the context does not name one."))

(cl-defmethod transient-init-value ((obj agent--account-variable))
  "Initialize OBJ's value from the accounts of every backend."
  (oset obj value (agent--account-summary)))

(cl-defmethod transient-infix-read ((obj agent--account-variable))
  "Prompt for OBJ's backend, then for one of its accounts."
  (let ((backend (agent-account--read-backend)))
    (oset obj backend backend)
    (agent-account--prompt backend)))

(cl-defmethod transient-infix-set ((obj agent--account-variable) value)
  "Persist VALUE as the account of OBJ's backend and re-render the summary."
  (when-let* ((value)
              (backend (oref obj backend)))
    (agent-account-set backend value)
    (agent-account-sync-selection backend value))
  (oset obj value (agent--account-summary)))

(cl-defmethod transient-format-value ((obj agent--account-variable))
  "Render OBJ's account summary as plain text.
The inherited method prints the value with `prin1-to-string', which
wraps this whole line in double quotes and makes the per-backend
accounts harder to read at a glance."
  (propertize (format "%s" (oref obj value)) 'face 'transient-value))

(transient-define-infix agent--infix-account ()
  "Select the account of the current or prompted backend."
  :class 'agent--account-variable
  :description "account")

;;;; Branch navigation

(defun agent--branch-root (session-id sessions)
  "Follow forkedFrom chain from SESSION-ID upward in SESSIONS hash table.
Return the root session ID."
  (let ((current session-id)
        (seen (make-hash-table :test 'equal)))
    (catch 'done
      (while t
        (puthash current t seen)
        (let* ((meta (gethash current sessions))
               (parent (when meta (plist-get meta :forked-from))))
          (if (and parent (gethash parent sessions) (not (gethash parent seen)))
              (setq current parent)
            (throw 'done current)))))))

(defun agent--branch-children-map (sessions)
  "Build hash table mapping parent session ID to sorted list of child IDs.
SESSIONS is a hash table of session ID to metadata.  A child is linked
under its recorded parent even when that parent has no entry of its
own in SESSIONS, since a bounded scan may return only the descendants
of a root the caller already knows by id.  Children are sorted by
timestamp."
  (let ((map (make-hash-table :test 'equal)))
    (maphash (lambda (_id meta)
               (let ((parent (plist-get meta :forked-from)))
                 (when parent
                   (push (plist-get meta :session-id)
                         (gethash parent map)))))
             sessions)
    (maphash (lambda (parent children)
               (puthash parent
                        (sort children
                              (lambda (a b)
                                (string< (or (plist-get (gethash a sessions) :timestamp) "")
                                         (or (plist-get (gethash b sessions) :timestamp) ""))))
                        map))
             map)
    map))

(defun agent--branch-tree-members (root-id children-map)
  "Return hash table of all session IDs reachable from ROOT-ID via CHILDREN-MAP."
  (let ((members (make-hash-table :test 'equal))
        (queue (list root-id)))
    (while queue
      (let ((id (pop queue)))
        (unless (gethash id members)
          (puthash id t members)
          (dolist (child (gethash id children-map))
            (push child queue)))))
    members))

(defun agent--confirm-kill-branches (buffer backend)
  "Return non-nil unless BUFFER's session has branches and the user declines.
Scan only for sessions that could descend from this one, which is what
keeps the check off the critical path when a backend stores every
session in one directory.  Any failure to scan allows the kill: a
session must never become unkillable because its transcripts moved."
  (if (not agent-warn-kill-with-branches)
      t
    (condition-case nil
        (let* ((struct (agent-backend backend))
               (scan (and struct (agent-backend-session-headers struct)))
               (session-id (and scan (agent--session-identity buffer backend))))
          (if (not session-id)
              t
            (let* ((headers (funcall scan buffer session-id))
                   (members (agent--branch-tree-members
                             session-id
                             (agent--branch-children-map headers)))
                   (count (1- (hash-table-count members))))
              (or (<= count 0)
                  (yes-or-no-p
                   (format "Session has %d %s — kill anyway? "
                           count
                           (if (= count 1) "branch" "branches")))))))
      (error t))))

(defun agent--branch-format-timestamp (iso-ts)
  "Format ISO-TS as \"Mon DD HH:MM\" for branch display."
  (when iso-ts
    (condition-case nil
        (format-time-string "%b %d %H:%M"
                            (encode-time (iso8601-parse iso-ts)))
      (error (substring iso-ts 0 (min 16 (length iso-ts)))))))

(defun agent--branch-format-tree (root-id sessions children-map current-id)
  "Format the branch tree rooted at ROOT-ID as an alist.
SESSIONS maps IDs to metadata, CHILDREN-MAP maps parent to child
IDs, CURRENT-ID is the active session.  Return an alist of
\(display-string . session-id)."
  (agent--branch-format-subtree
   root-id sessions children-map current-id "" ""))

(defun agent--branch-format-subtree
    (id sessions children-map current-id prefix child-prefix)
  "Format branch node ID and its children recursively.
SESSIONS maps IDs to metadata, CHILDREN-MAP maps parent to child
IDs, CURRENT-ID is the active session.  PREFIX is the tree connector
for this node, CHILD-PREFIX is the continuation for children.
Return a list of (display . session-id)."
  (let* ((meta (gethash id sessions))
         (prompt (or (plist-get meta :first-prompt) "(no prompt)"))
         (ts (agent--branch-format-timestamp
              (plist-get meta :timestamp)))
         (marker (if (string= id current-id) " *" ""))
         (display (format "%s%s  %s%s" prefix prompt (or ts "") marker))
         (children (gethash id children-map))
         (len (length children))
         (result (list (cons display id))))
    (cl-loop for child in children
             for i from 0
             for last-p = (= i (1- len))
             do (setq result
                      (nconc result
                             (agent--branch-format-subtree
                              child sessions children-map current-id
                              (concat child-prefix (if last-p "└─ " "├─ "))
                              (concat child-prefix (if last-p "   " "│  "))))))
    result))

(defun agent--branch-enrich-sessions (backend headers member-ids)
  "Enrich BACKEND's session HEADERS with prompt text for MEMBER-IDS.
HEADERS is a hash table of session id to header plist, MEMBER-IDS a hash
table of the session ids to keep.  Return a new hash table of enriched
plists, each still carrying `:session-id' and `:forked-from' so the tree
can be rebuilt from it."
  (let ((enrich (or (when-let* ((struct (agent-backend backend)))
                      (agent-backend-session-prompt struct))
                    #'identity))
        (table (make-hash-table :test #'equal)))
    (maphash (lambda (id header)
               (when (gethash id member-ids)
                 (puthash id (funcall enrich header) table)))
             headers)
    table))

(defun agent--session-identity (buffer &optional backend)
  "Return BUFFER's native session id, or nil when it is not known yet.
BACKEND defaults to BUFFER's detected backend."
  (when-let* ((backend (or backend (agent--detect-backend buffer)))
              (struct (agent-backend backend))
              (fn (agent-backend-session-identity struct)))
    (funcall fn buffer)))

(defun agent--buffer-for-session-id (session-id)
  "Return the live session buffer whose native id is SESSION-ID, or nil.
Try each buffer's cached `agent-session' id first, so the common case
does no backend work.  A buffer whose cached id does not match falls
back to asking its backend for the live identity via
`agent--session-identity' \(a freshly forked session has not submitted
anything yet, so nothing has cached its id), silently treating a
signal from that lookup as no match rather than aborting the search.
A live id found this way is cached with `agent--note-session-id' so
later lookups take the fast path."
  (cl-find-if
   (lambda (buffer)
     (or (when-let* ((session (agent-session buffer)))
           (equal (agent-session-id session) session-id))
         (when-let* ((backend (agent--detect-backend buffer))
                     (id (ignore-errors
                           (agent--session-identity buffer backend))))
           (agent--note-session-id buffer id)
           (equal id session-id))))
   (agent-session-buffers)))

(defun agent--branch-resume-session (backend session-id)
  "Resume BACKEND's SESSION-ID in a new session buffer.
The instance name is derived from the session id so resuming never
stops to ask for one."
  (agent-start-session
   (agent-session-create
    :backend backend
    :directory default-directory
    :instance (format "branch-%s" (substring session-id 0 8)))
   :resume-id session-id))

;;;###autoload
(defun agent-switch-branch ()
  "Navigate between branches of the current session.
Show every session that shares a fork ancestor with this one as a
tree, then switch to the selected session's live buffer, or resume it
in a new buffer when it has none.

A branch is an ordinary session: select an open one with
`agent-select-session' and resume a closed one with `agent-resume'."
  (interactive)
  (let* ((buffer (current-buffer))
         (backend (or (agent--detect-backend buffer)
                      (user-error "Not in an AI session buffer")))
         (scan (or (when-let* ((struct (agent-backend backend)))
                     (agent-backend-session-headers struct))
                   (user-error "Backend `%s' does not track branches"
                               backend)))
         (session-id (or (agent--session-identity buffer backend)
                         (user-error "Current session has no session id")))
         (headers (or (funcall scan buffer)
                      (user-error "No sessions found for this project")))
         (root (agent--branch-root
                session-id headers))
         (members (agent--branch-tree-members
                   root (agent--branch-children-map headers))))
    (when (<= (hash-table-count members) 1)
      (user-error "No branches for this session"))
    (let* ((sessions (agent--branch-enrich-sessions backend headers members))
           (tree (agent--branch-format-tree
                  root sessions (agent--branch-children-map sessions)
                  session-id))
           (selection (consult--read (mapcar #'car tree)
                                     :prompt "Branch: "
                                     :require-match t
                                     :sort nil))
           (selected (cdr (assoc selection tree))))
      (let ((selected-buffer (agent--buffer-for-session-id selected)))
        (cond
         ((equal selected session-id) (message "Already on this session"))
         (selected-buffer (switch-to-buffer selected-buffer))
         (t (agent--branch-resume-session backend selected)))))))

;;;###autoload
(defun agent-resume (arg)
  "Resume a past session of the current or prompted backend.
The backend is the current session's when called from a session
buffer, and prompted for otherwise.  ARG is passed to the backend's
own resume command, where it means \"the most recent session\"."
  (interactive "P")
  (let* ((backend (agent--resolve-backend))
         (resume (or (when-let* ((struct (agent-backend backend)))
                       (agent-backend-resume struct))
                     (user-error "Backend `%s' does not support resume"
                                 backend))))
    (funcall resume arg)))

;;;###autoload
(defun agent-create-branch (&optional isolated)
  "Create a branch of the current session and switch to it.
Fork the session in this buffer and open the fork in a separate
buffer.  By default the branch shares the parent's working tree,
matching the behavior of starting a second session in the same
project.

With prefix arg ISOLATED, also create a git worktree on a fresh
branch under `agent-branch-worktree-directory' and run the fork
inside it.  The worktree starts at the parent's HEAD, so uncommitted
parent changes are NOT carried over.  Use this when concurrent
destructive git operations across branches are a concern; otherwise
the default is what you want.  When the forked session fails to
start, the worktree and its branch are removed rather than left
behind, and the original error is re-signaled."
  (interactive "P")
  (let* ((buffer (current-buffer))
         (backend (or (agent--detect-backend buffer)
                      (user-error "Not in an AI session buffer")))
         (session-id (or (agent--session-identity buffer backend)
                         (user-error "Current session has no session id")))
         (parent-cwd default-directory)
         (branch-id (format-time-string "%H%M%S"))
         (toplevel (and isolated
                        (or (agent--git-toplevel)
                            (user-error "Not in a git repo; cannot isolate"))))
         (worktree (and isolated
                        (agent--make-branch-worktree toplevel branch-id))))
    (when worktree
      (agent--prepare-fork backend session-id parent-cwd (car worktree)))
    (condition-case err
        (agent-start-session
         (agent-session-create
          :backend backend
          :directory (or (car worktree) default-directory)
          :instance (format "branch-%s" branch-id))
         :resume-id session-id
         :fork t)
      (error
       (when worktree
         (agent--remove-branch-worktree toplevel worktree))
       (signal (car err) (cdr err))))
    (when worktree
      (message "Branched in worktree %s on branch %s"
               (car worktree) (cdr worktree)))))

(make-obsolete 'agent-switch-branch
               "select a branch with `agent-select-session', or resume it with `agent-resume'"
               "0.2")

(defun agent--prepare-fork (backend session-id from-dir to-dir)
  "Prepare BACKEND to fork SESSION-ID from FROM-DIR inside TO-DIR.
Backends that record sessions per project directory use this to make
the parent session visible from TO-DIR; backends that record them
globally register no `prepare-fork' slot and nothing happens."
  (when-let* ((struct (agent-backend backend))
              (fn (agent-backend-prepare-fork struct)))
    (funcall fn session-id from-dir to-dir)))

(defun agent--git-toplevel (&optional dir)
  "Return git toplevel for DIR (or `default-directory'), or nil if none."
  (let ((default-directory (or dir default-directory)))
    (with-temp-buffer
      (when (zerop (call-process "git" nil t nil
                                 "rev-parse" "--show-toplevel"))
        (file-name-as-directory (string-trim (buffer-string)))))))

(defun agent--make-branch-worktree (toplevel branch-id)
  "Create a git worktree of TOPLEVEL identified by BRANCH-ID.
It goes in `agent-branch-worktree-directory', under the repository's
name and then the branch's.  Returns a cons (PATH . BRANCH-NAME).
Signals an error on failure."
  (let* ((branch-name (format "agent-branch-%s" branch-id))
         (repo-directory (expand-file-name
                          (agent--git-repository-name toplevel)
                          agent-branch-worktree-directory))
         (worktree-path (file-name-as-directory
                         (expand-file-name branch-name repo-directory))))
    (make-directory repo-directory t)
    (agent--git-worktree-add toplevel branch-name worktree-path)
    (cons worktree-path branch-name)))

(defun agent--git-repository-name (toplevel)
  "Return the name of the repository checked out at TOPLEVEL.
It is the name of the directory that holds the repository's common git
directory, so a linked worktree gives the name of the repository it
belongs to, not its own.  A git directory not named \".git\", as made
with \"git init --separate-git-dir\", gives its own name less any
\".git\" suffix.  Signals an error when git cannot tell."
  (let ((default-directory toplevel))
    (with-temp-buffer
      (unless (zerop (call-process "git" nil t nil
                                   "rev-parse" "--git-common-dir"))
        (error "Cannot find the git directory of %s: %s"
               toplevel (string-trim (buffer-string))))
      (let ((common (directory-file-name
                     (expand-file-name (string-trim (buffer-string))
                                       toplevel))))
        (if (equal (file-name-nondirectory common) ".git")
            (file-name-nondirectory (directory-file-name
                                     (file-name-directory common)))
          (string-remove-suffix ".git" (file-name-nondirectory common)))))))

(defun agent--git-worktree-add (toplevel branch-name worktree-path)
  "Run `git worktree add' in TOPLEVEL for BRANCH-NAME at WORKTREE-PATH."
  (let ((default-directory toplevel))
    (with-temp-buffer
      (let ((exit (call-process "git" nil t nil
                                "worktree" "add" "-b" branch-name
                                (directory-file-name worktree-path))))
        (unless (zerop exit)
          (error "Git worktree add failed: %s"
                 (string-trim (buffer-string))))))))

(defun agent--remove-branch-worktree (toplevel worktree)
  "Remove WORKTREE and its branch, created under TOPLEVEL, best-effort.
WORKTREE is a (PATH . BRANCH-NAME) cons as returned by
`agent--make-branch-worktree'.  Called only after the session inside
WORKTREE failed to start, so nothing of value is expected to be in
it; still, never signal here, since the caller re-signals the
original start-session error and a cleanup failure must not replace
it."
  (let ((default-directory toplevel))
    (ignore-errors
      (call-process "git" nil nil nil "worktree" "remove" "--force"
                    (directory-file-name (car worktree))))
    (ignore-errors
      (call-process "git" nil nil nil "branch" "-D" (cdr worktree)))))

;;;; Transient menu

;;;###autoload
(defun agent-history ()
  "Browse and act on historical sessions with the optional Agent Log package.
Delegate to `agent-log-menu'.  Loading `agent' never requires
`agent-log'; this command loads it on demand and signals a clear error
when it is not installed."
  (interactive)
  (unless (require 'agent-log nil t)
    (user-error "Package `agent-log' is required for history browsing"))
  (call-interactively #'agent-log-menu))

;; A key here must not be a prefix of another, or the whole menu fails to
;; open with "Wrong type argument: command, (keymap ...)".  These keys are
;; prefixes, so none can be bound on its own: a b g m p t -.  Do not check
;; with `transient-get-suffix', which reports a prefix key as free.
;; `agent-test-menu-keys-are-not-prefixes-of-each-other' guards this.
;;;###autoload (autoload 'agent-menu "agent" nil t)
(transient-define-prefix agent-menu ()
  "Dispatch AI session commands."
  [["Sessions"
    ("n" "new" agent-new-session)
    ("s" "select" agent-select-session)
    ("o" "open" agent-resume)
    ("w" "waiting" agent-jump-to-waiting)
    ("d" "dashboard" agent-dashboard)
    ("l" "log" agent-history)
    ""
    "Session groups"
    ("g s" "save" agent-save-session-group)
    ("g r" "restore" agent-restore-sessions)
    ("g d" "delete" agent-delete-session-group)]
   ["Current session"
    ("b" "branch" agent-create-branch)
    ("z" agent-toggle-snooze :description agent--snooze-description)
    ("h" "handoff" agent-handoff)
    ("r" "restart" agent-restart)
    ("R" "rename" agent-rename-session)
    ("x" "exit" agent-exit)
    ("X" "exit immediately" agent-exit-without-skills)
    ;; Display-only lines stand in for the "" and heading strings,
    ;; which cannot take `:if'.
    (:info "" :format "%d" :if agent--monitor-menu-p)
    (:info "Monitor" :format "%d" :face transient-heading
     :if agent--monitor-menu-p)
    ("m m" "toggle monitor" agent-toggle-wake-ups :if agent--monitor-menu-p)
    ("m f" "open review file" agent-open-review-file :if agent--monitor-menu-p)
    ("m p" "process review file" agent-process-review-file
     :if agent--monitor-menu-p)]
   ["Tools"
    ("t r" "run skill" agent-run-skill)
    ("t ." "act on thing at point" agent-act-on-thing-at-point)
    ("t b" "report bug or idea" agent-report)
    ""
    "Prompts"
    ("p c" "capture prompt" agent-capture-prompt)
    ("p i" "insert prompt" agent-insert-captured-prompt)
    ("p a" "insert all" agent-insert-all-captured-prompts)]
   ["Options"
    ;; The account, then the options in the order a session meets them:
    ;; its name, its place in the list, its end, and what surrounds it.
    ("-c" agent--infix-account)
    ("-b" agent--infix-todo-backend)
    ("-n" agent--infix-name-sessions-from-summary)
    ("-z" agent--infix-hide-snoozed-sessions)
    ("-p" agent--infix-protect-buffers)
    ("-w" agent--infix-warn-kill-with-branches)
    ("-a" agent--infix-alert-on-ready)
    ("-t" agent--infix-sync-theme)
    ;; A blank line sets Account apart, and one more keeps it on the
    ;; menu's last lines when Monitor makes Current session as tall as
    ;; this column.
    ""
    (:info "" :format "%d" :if agent--monitor-menu-p)
    "Account"
    ("a l" "login" agent-account-login)
    ("a u" "usage" agent-usage-show)]])

(defvar transient--original-buffer)

(defun agent--snooze-description ()
  "Return what `z' in `agent-menu' does to the current session.
That is \"unsnooze\" when the buffer the menu was opened from is a
snoozed session, and \"snooze\" otherwise."
  (let ((buffer (or (bound-and-true-p transient--original-buffer)
                    (current-buffer))))
    (if (and (buffer-live-p buffer)
             (agent--detect-backend buffer)
             (agent-session-snoozed-p buffer))
        "unsnooze"
      "snooze")))

(defun agent--monitor-menu-p ()
  "Return non-nil when `agent-menu' should show its Monitor section.
The section serves a tool outside Emacs that acts on sessions, and
such a tool sets `agent-review-file-function', so without the option
the section's commands have nothing to work with."
  (and agent-review-file-function t))

(eval-and-compile
  (defclass agent--todo-backend-variable (transient-lisp-variable)
    ()
    "The backend for new task sessions, or the usual interactive choice."))

(cl-defmethod transient-init-value :before ((_obj agent--todo-backend-variable))
  "Load the task option before reading its value."
  (require 'agent-todo))

(cl-defmethod transient-infix-read ((_obj agent--todo-backend-variable))
  "Choose a registered backend or restore the usual choice for tasks."
  (let ((choices (cons '("Ask when needed")
                       (mapcar (lambda (entry)
                                 (cons (symbol-name (car entry)) (car entry)))
                               agent-backends))))
    (cdr (assoc (completing-read "Task backend: " choices nil t) choices))))

(cl-defmethod transient-format-value ((obj agent--todo-backend-variable))
  "Show the task backend or explain the nil value of OBJ."
  (if (oref obj value)
      (cl-call-next-method)
    (propertize "Ask when needed" 'face 'transient-value)))

(transient-define-infix agent--infix-todo-backend ()
  "Choose the backend for new task sessions."
  :class 'agent--todo-backend-variable
  :variable 'agent-todo-backend
  :description "task backend")

(transient-define-infix agent--infix-alert-on-ready ()
  "Toggle `agent-alert-on-ready'."
  :class 'agent--boolean-variable
  :variable 'agent-alert-on-ready
  :description "alert on ready")

(transient-define-infix agent--infix-hide-snoozed-sessions ()
  "Toggle `agent-hide-snoozed-sessions'."
  :class 'agent--boolean-variable
  :variable 'agent-hide-snoozed-sessions
  :description "hide snoozed sessions")

(transient-define-infix agent--infix-name-sessions-from-summary ()
  "Toggle `agent-name-sessions-from-summary'."
  :class 'agent--boolean-variable
  :variable 'agent-name-sessions-from-summary
  :description "name session from summary")

(transient-define-infix agent--infix-protect-buffers ()
  "Toggle `agent-protect-buffers'."
  :class 'agent--boolean-variable
  :variable 'agent-protect-buffers
  :description "protect buffers")

(eval-and-compile
  (defclass agent--sync-theme-variable (agent--boolean-variable)
    ()
    "A boolean infix that syncs themes when enabled."))

(cl-defmethod transient-infix-set :after
  ((obj agent--sync-theme-variable) _value)
  "Sync themes after OBJ enables `agent-sync-theme'."
  (when (symbol-value (oref obj variable))
    (agent-sync-theme-now)))

(transient-define-infix agent--infix-sync-theme ()
  "Toggle `agent-sync-theme'."
  :class 'agent--sync-theme-variable
  :variable 'agent-sync-theme
  :description "sync theme")

(transient-define-infix agent--infix-warn-kill-with-branches ()
  "Toggle `agent-warn-kill-with-branches'."
  :class 'agent--boolean-variable
  :variable 'agent-warn-kill-with-branches
  :description "warn kill with branches")

(add-hook 'enable-theme-functions #'agent-sync-theme)
(add-hook 'agent-before-exit-functions #'agent-run-skill-before-exit)

;; `doom-modeline' is optional: the session modeline is defined only for
;; those who load it.
(with-eval-after-load 'doom-modeline
  (require 'agent-doom-modeline))

;;;; Loading again

;; A mode's own function runs only when the mode is toggled.  Loading
;; this file again while a mode is on, as when the package is updated in
;; a running Emacs, therefore installs what this version needs of it.
(when agent-tab-bar-mode
  (agent--tab-bar-install))
(when agent-scroll-keys-global-mode
  (agent--scroll-command-advice-add))

;;;; Provide

(provide 'agent)
;;; agent.el ends here
