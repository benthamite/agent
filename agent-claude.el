;;; agent-claude.el --- Extensions for claude-code -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; Author: Pablo Stafforini
;; URL: https://github.com/benthamite/agent
;; Version: 0.1
;; Package-Requires: ((claude-code "0.1") (consult "1.0"))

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

;; Extensions for `claude-code'.

;;; Code:

(require 'claude-code)
(eval-and-compile (require 'agent))
(require 'agent-account)
(require 'agent-usage)
(require 'agent-claude-cli)
(require 'agent-util)
(require 'consult)
(require 'filenotify)
(require 'subr-x)
(require 'transient)

;;;; Variables

(defgroup agent-claude ()
  "Extensions for `claude-code'."
  :group 'claude-code)

(defcustom agent-claude-programmatic-skill-directories
  (list (expand-file-name "~/.claude/programmatic-skills"))
  "Directories to scan for skills run only by `agent-run-skill'.
These directories are not loaded by ordinary Claude Code sessions."
  :type '(repeat directory)
  :group 'agent-claude)

(define-obsolete-variable-alias 'agent-claude-fork-worktree-directory
  'agent-branch-worktree-directory "0.3")

(define-obsolete-variable-alias 'agent-claude-warn-kill-with-branches
  'agent-warn-kill-with-branches "0.3")

(define-obsolete-variable-alias 'agent-claude-org-todo-in-progress-keyword
  'agent-todo-in-progress-keyword "0.3")

(define-obsolete-function-alias 'agent-claude-send-todo-at-point
  #'agent-send-todo-at-point "0.3")

(defcustom agent-claude-status-interval 5
  "Interval in seconds between status file polls."
  :type 'integer
  :group 'agent-claude)

(define-obsolete-variable-alias 'agent-claude-usage-interval
  'agent-usage-interval "0.2")
(define-obsolete-variable-alias 'agent-claude-usage-max-interval
  'agent-usage-max-interval "0.2")

(defcustom agent-claude-accounts nil
  "Alist of account names to `CLAUDE_CONFIG_DIR' paths.
Each entry is (NAME . CONFIG-DIR), or (NAME :home CONFIG-DIR :pool POOL)
to let the accounts of a pool stand in for each other.  When non-nil,
`agent-claude-start-or-switch' uses the persisted account
selection and sets `CLAUDE_CONFIG_DIR' accordingly so each account
maintains its own OAuth credentials.

Use `agent-claude-select-account' to change the active account.
The selection persists in `agent-claude-account-file'.

Example:
  \\='((\"personal\" . \"~/.claude-personal\")
    (\"work\"     . \"~/.claude-work\"))"
  :type agent-account-list-type
  :group 'agent-claude)

(defcustom agent-claude-account-file
  (expand-file-name ".claude-current-account" "~")
  "File storing the name of the currently active Claude account.
The file contains a single account or pool name from
`agent-claude-accounts'.
Written by `agent-claude-select-account', read at session start."
  :type 'file
  :group 'agent-claude)

(defface agent-claude-waiting
  '((t :inherit warning))
  "Face for sessions waiting for user input in the session switcher."
  :group 'agent-claude)

(defcustom agent-claude-settings-file
  (expand-file-name "settings.json" "~/.claude/")
  "Claude Code settings file updated by setup commands."
  :type 'file
  :group 'agent-claude)

(defcustom agent-claude-use-session-settings t
  "When non-nil, pass agent's status line and hooks to each Claude session.
They go in a file named by a `--settings' switch added to every session
started through `claude-code', so Claude Code sessions started outside
Emacs, and the user's own settings files, are left alone."
  :type 'boolean
  :group 'agent-claude)

(defcustom agent-claude-session-settings-directory
  (expand-file-name "agent/" user-emacs-directory)
  "Directory holding the settings files passed to Claude sessions."
  :type 'directory
  :group 'agent-claude)

(defun agent-claude--source-directory (file)
  "Return the directory of the source checkout that FILE was built from.
FILE is a loaded Lisp file, compiled or not.  The directory is resolved
through FILE's `.el' sibling, because a package manager such as Elpaca
loads byte-compiled files from a build directory that holds only
symlinks to the Lisp sources; the bundled `etc/' and `hooks/'
directories exist only in the checkout."
  (file-name-directory
   (file-truename (concat (file-name-sans-extension file) ".el"))))

(defcustom agent-claude-hook-wrapper
  (when-let* ((library (locate-library "claude-code")))
    (expand-file-name "bin/claude-code-hook-wrapper"
                      (agent-claude--source-directory library)))
  "Absolute path to the claude-code hook wrapper script.
The default is resolved in the `claude-code' source checkout, since a
build directory such as Elpaca's holds only its Lisp files."
  :type '(choice (const :tag "Unavailable" nil) file)
  :group 'agent-claude)

(make-obsolete-variable 'agent-claude-hook-wrapper
                        "the Stop hook no longer calls it." "0.2")

(defconst agent-claude--package-directory
  (agent-claude--source-directory (or load-file-name buffer-file-name))
  "Absolute path to the source checkout holding this library.")

(defconst agent-claude--hooks-directory
  (expand-file-name "hooks/" agent-claude--package-directory)
  "Absolute path to the bundled Claude hook helper directory.")

(defcustom agent-claude-status-directory
  (expand-file-name "claude-code-status/" temporary-file-directory)
  "Directory where the statusline script writes JSON status files."
  :type 'directory
  :group 'agent-claude)

(defcustom agent-claude-settings-package-directory nil
  "Agent checkout directory written into Claude Code settings, or nil.
Nil writes the loaded checkout, `agent-claude--package-directory'.  Set
it to a path through a symlink that follows the active configuration, so
the hook and statusline commands in settings keep working after the
loaded checkout changes."
  :type '(choice (const :tag "Loaded checkout" nil) directory)
  :group 'agent-claude)

(defcustom agent-claude-statusline-script
  (expand-file-name "etc/claude-code-statusline.sh"
                    agent-claude--package-directory)
  "Absolute path to the bundled Claude Code statusline script."
  :type 'file
  :group 'agent-claude)

(defvar-local agent-claude--status-data nil
  "Parsed status plist for the current Claude buffer.")

(defvar-local agent-claude--original-session-id nil
  "Session ID when this buffer was first created.
Used to detect when `/branch' creates a new session.")

(defvar-local agent-claude--status-polled-at nil
  "Value of `float-time' at the previous successful status poll.
Used to tell a turn that began since the last poll from one that also
ended in that window.")

(defvar-local agent-claude--status-timer nil
  "Timer for periodic status polling in the current Claude buffer.")

(define-obsolete-variable-alias 'agent-claude--usage-timer
  'agent-usage--timer "0.2")

(defvar agent-codex-mode)
(defvar eat-terminal)
(defvar url-http-end-of-headers)
(declare-function agent-screen-tail "agent" (buffer lines))
(declare-function agent-svg-icon "agent" (svg-data &optional face))
(declare-function agent-act-on-slack-message "agent-slack"
                  (&optional existing))
(declare-function agent-send-todo-at-point "agent-todo"
                  (&optional existing))
(declare-function claude-code--get-or-prompt-for-buffer "claude-code" ())
(declare-function claude-code--term-send-string "claude-code" (backend string))
(declare-function claude-code--directory "claude-code" ())
(declare-function claude-code-send-escape "claude-code" ())
(declare-function claude-code--prompt-for-instance-name
                  "claude-code" (dir existing-instance-names &optional force-prompt))
(declare-function eat-self-input "eat" (n &optional e))
(declare-function eat-term-display-cursor "eat" (terminal))
(declare-function eat-term-send-string "eat" (terminal string))

;;;; Backend registration

(defconst agent-claude-icon-svg
  "<svg fill=\"none\" viewBox=\"0 0 24 24\" xmlns=\"http://www.w3.org/2000/svg\"><path clip-rule=\"evenodd\" d=\"M20.998 10.949H24v3.102h-3v3.028h-1.487V20H18v-2.921h-1.487V20H15v-2.921H9V20H7.488v-2.921H6V20H4.487v-2.921H3V14.05H0V10.95h3V5h17.998v5.949zM6 10.949h1.488V8.102H6v2.847zm10.51 0H18V8.102h-1.49v2.847z\" fill=\"#D97757\" fill-rule=\"evenodd\"/></svg>"
  "SVG path data for the Claude Code mascot (Clawd pixel art).
Source: lobehub/lobe-icons (MIT).")

(agent-register-backend 'claude-code
  :buffer-p #'claude-code--buffer-p
  :ambient-directory #'claude-code--directory
  :find-all-buffers #'claude-code--find-all-claude-buffers
  :find-buffers-for-dir #'claude-code--find-claude-buffers-for-directory
  :send-string #'agent-claude-send-command
  :submit #'agent-claude-submit-command
  :program "claude"
  :send-return #'agent-claude-send-return
  :icon (lambda (&optional face)
          (let ((svg (agent-svg-icon agent-claude-icon-svg face)))
            (if (string-empty-p svg) "CC" svg)))
  :icon-svg agent-claude-icon-svg
  :account-env-var "CLAUDE_CONFIG_DIR"
  :accounts 'agent-claude-accounts
  :account-file 'agent-claude-account-file
  :shared-config-items 'agent-claude--shared-config-items
  :canonical-home "~/.claude/"
  :account-init #'agent-claude--account-init
  :usage-fetch #'agent-claude--usage-fetch
  :waiting-p #'agent-claude--reported-waiting-p
  :background-tasks-p #'agent-claude--reported-background-p
  :turn-end-background-p #'agent-claude--has-background-tasks-p
  :status-unknown-p #'agent-claude--status-unknown-p
  :idle-p #'agent-claude--terminal-waiting-p
  :reported-idle-p #'agent-claude--reported-idle-p
  :display-name-suffix #'agent-claude--branch-suffix
  :label "Claude Code"
  :run-prompt #'agent-claude-run-prompt
  :notify #'agent-claude-notify
  :skill-roots #'agent-claude-skill-roots
  :skill-command-prefix "/"
  :start-session #'agent-claude--start-session
  :session-identity #'agent-claude--session-identity
  :sync-theme #'agent-claude--sync-theme
  :session-headers #'agent-claude--session-headers
  :session-prompt #'agent-claude--session-prompt
  :session-history #'agent-claude--session-history
  :screen-state #'agent-claude-cli-screen-state
  :interrupt #'agent-claude--interrupt
  :step-effort #'agent-claude--step-effort
  :models #'agent-claude--models
  :efforts #'agent-claude--efforts
  :start-defaults #'agent-claude--start-defaults
  :prepare-fork #'agent-claude--prepare-fork
  :resumable-p #'agent-claude--resumable-p
  :resume #'claude-code-resume)

;;;; Functions

;;;;; Exit

(defcustom agent-claude-submit-delay 0.2
  "Seconds to wait between inserting a command and sending Return."
  :type 'number
  :group 'agent-claude)

(defcustom agent-claude-submit-retries 3
  "Times to re-send Return when a submitted command stays in the prompt."
  :type 'integer
  :group 'agent-claude)

(defun agent-claude-send-command (cmd &optional buffer)
  "Insert CMD into BUFFER's Claude Code prompt without submitting it."
  (when-let* ((claude-buffer (agent-claude--target-buffer buffer)))
    (with-current-buffer claude-buffer
      (claude-code--term-send-string claude-code-terminal-backend cmd))
    claude-buffer))

(defun agent-claude-send-return (&optional buffer)
  "Submit the active prompt in BUFFER's Claude Code session.
Wait with `sleep-for' rather than `sit-for' so pending keyboard input
cannot cut the delay short and fold the Return into the inserted
text."
  (when-let* ((claude-buffer (agent-claude--target-buffer buffer)))
    (with-current-buffer claude-buffer
      (sleep-for agent-claude-submit-delay)
      (claude-code--term-send-string claude-code-terminal-backend (kbd "RET")))
    claude-buffer))

(defun agent-claude-submit-command (cmd &optional buffer)
  "Insert CMD into BUFFER's Claude Code prompt and submit it atomically.
Re-send Return up to `agent-claude-submit-retries' times while CMD
remains visible in the prompt, since Claude Code occasionally absorbs
the first Return into the inserted text.  A draft that
`agent-claude--set-draft-aside' set aside is back in the prompt by then,
and is not taken for CMD."
  (when-let* ((claude-buffer (agent-claude-send-command cmd buffer)))
    (agent-claude-send-return claude-buffer)
    (run-at-time 0.7 nil #'agent-claude--retry-submit
                 claude-buffer cmd agent-claude-submit-retries
                 (agent-claude--take-draft-aside claude-buffer))
    claude-buffer))

(defun agent-claude--prompt-pending-p (cmd buffer &optional draft)
  "Return non-nil when BUFFER's Claude prompt still shows CMD unsubmitted.
The prompt must hold CMD and nothing else: Claude Code puts a stashed
draft back in the prompt once CMD is submitted, and the draft may
contain CMD.  Line breaks are ignored, since the terminal wraps CMD, and
a long stretch of CMD counts as CMD, since the prompt may not show all
of it.  DRAFT, when non-nil, is text that was set aside to submit CMD: a
prompt that holds it again has submitted CMD, even when they are equal."
  (when-let* (((buffer-live-p buffer))
              (input (plist-get (agent-claude--input-state buffer) :input))
              ((not (equal input draft))))
    (let ((shown (agent-claude--without-space input))
          (sent (agent-claude--without-space cmd)))
      (or (equal shown sent)
          (and (>= (length shown) 40) (string-search shown sent) t)))))

(defun agent-claude--without-space (text)
  "Return TEXT without its white space, no-break spaces included."
  (replace-regexp-in-string "[[:space:]\u00a0]+" "" text))

(defun agent-claude--retry-submit (buffer cmd remaining &optional draft)
  "Send Return to BUFFER again while CMD sits unsubmitted, REMAINING times.
DRAFT is as in `agent-claude--prompt-pending-p'."
  (when (and (> remaining 0)
             (agent-claude--prompt-pending-p cmd buffer draft))
    (with-current-buffer buffer
      (claude-code--term-send-string claude-code-terminal-backend (kbd "RET")))
    (run-at-time 0.7 nil #'agent-claude--retry-submit
                 buffer cmd (1- remaining) draft)))

(defun agent-claude--target-buffer (buffer)
  "Return the Claude Code target BUFFER, current buffer, or prompted buffer."
  (cond
   ((and (buffer-live-p buffer)
         (claude-code--buffer-p buffer))
    buffer)
   ((claude-code--buffer-p (current-buffer))
    (current-buffer))
   (t
    (claude-code--get-or-prompt-for-buffer))))

(define-obsolete-function-alias 'agent-claude-exit #'agent-exit "0.2")

;;;;; C-g fix

(defun agent-claude--send-escape-in-current-buffer (orig-fn)
  "When already in a Claude buffer, send escape directly without prompting.
ORIG-FN is `claude-code-send-escape'.  The upstream implementation uses
`claude-code--with-buffer', which re-resolves the target buffer via
`claude-code--get-or-prompt-for-buffer'.  When multiple sessions share
the same project directory, that triggers a selection prompt--defeating
the purpose of \\`ESC\\' as a quick interrupt.  This advice short-circuits
the lookup: if the current buffer is already a Claude buffer, send the
escape sequence directly to it, then schedule
`agent-claude--check-interrupt'."
  (if (claude-code--buffer-p (current-buffer))
      (progn
        (claude-code--term-send-string claude-code-terminal-backend (kbd "ESC"))
        (agent-claude--schedule-interrupt-check (current-buffer)))
    (funcall orig-fn)))

(defcustom agent-claude-interrupt-check-delay 1.5
  "Seconds after an escape before checking whether it interrupted the turn.
The delay gives Claude Code time to redraw its input prompt."
  :type 'number
  :group 'agent-claude)

(defun agent-claude--schedule-interrupt-check (buffer)
  "Arrange to check whether the escape just sent to BUFFER ended its turn.
Only a `busy' session is checked, since an escape cannot interrupt a
turn that is not running."
  (when (eq (buffer-local-value 'agent--session-state buffer) 'busy)
    (run-at-time agent-claude-interrupt-check-delay nil
                 #'agent-claude--check-interrupt buffer (float-time))))

(defun agent-claude--check-interrupt (buffer escaped-at)
  "Mark BUFFER waiting when the escape sent at ESCAPED-AT interrupted its turn.
Claude Code fires no hook when the user interrupts a turn, so without
this check the session stays `busy' until some later turn ends.  An
escape does not always interrupt, as when it only dismisses a menu, so
the terminal must confirm the idle prompt.  A state change after
ESCAPED-AT, such as a new submission, supersedes the check.  The event
is `blocked' because the user, who just interrupted, needs no ready
alert."
  (when (and (buffer-live-p buffer)
             (eq (buffer-local-value 'agent--session-state buffer) 'busy)
             (< (buffer-local-value 'agent--session-state-changed-at buffer)
                escaped-at)
             (agent-claude--terminal-waiting-p buffer))
    (agent-session-event buffer 'blocked)))

;;;;; Buffer protection

(define-obsolete-function-alias 'agent-claude-setup-kill-on-exit
  #'agent-setup-kill-on-exit "0.2")

;;;;; Smart start

(defconst agent-claude--account-auth-shadow-env
  '("ANTHROPIC_API_KEY" "ANTHROPIC_AUTH_TOKEN" "CLAUDE_CODE")
  "Environment variable names removed from account Claude Code sessions.
Each is a bare variable name without a trailing \"=\", so the variable is
unset for the launched process and every subprocess it spawns, rather than
set to the empty string.  An empty ANTHROPIC_AUTH_TOKEN is inherited by
subprocesses and makes the Anthropic SDK build an illegal empty
\"Authorization: Bearer\" header, surfacing as a misleading connection
error; see `process-environment'.  This mirrors the shell `claude' shim,
which clears the same variables with `unset'.")

(defconst agent-claude--parent-session-env
  '("CLAUDECODE" "CLAUDE_PID" "CLAUDE_CODE_ENTRYPOINT"
    "CLAUDE_CODE_CHILD_SESSION" "CLAUDE_CODE_SESSION_ID"
    "CLAUDE_CODE_SESSION_ATTENDED" "CLAUDE_CODE_EXECPATH"
    "CLAUDE_CODE_SSE_PORT" "CLAUDE_CODE_MESSAGING_SOCKET"
    "CLAUDE_CODE_MESSAGING_TOKEN" "CLAUDE_CODE_BRIDGE_SESSION_ID")
  "Variables a Claude Code session sets for the processes it spawns.
An Emacs started from inside a Claude Code session inherits them, and
a session started from that Emacs would then present itself as part of
the outer one: `CLAUDE_CODE_CHILD_SESSION', for one, turns off
transcript saving.  Like `agent-claude--account-auth-shadow-env', each
is a bare name, so it is unset rather than set to the empty string.
Configuration variables such as `CLAUDE_CODE_USE_BEDROCK' are kept.")

(defun agent-claude--parent-session-env (_buffer-name _dir)
  "Return `agent-claude--parent-session-env' to unset it for a new session."
  agent-claude--parent-session-env)

(defun agent-claude-account-env (_buffer-name dir)
  "Return `CLAUDE_CONFIG_DIR' for the Claude session being started in DIR.
Resolves the account via `agent-account-resolve' (the in-flight
start binding first, then the rule for DIR in
`agent-account-directory-rules', then the persisted selection) and
never prompts or touches the filesystem."
  (when-let* ((account (agent-account-resolve 'claude-code nil dir)))
    (append (agent-account-env 'claude-code account)
            agent-claude--account-auth-shadow-env)))

(defconst agent-claude--shared-config-items
  '("settings.local.json"
    "skills" "plugins" "projects" "memory" "history.jsonl")
  "Files and directories symlinked from `~/.claude/' into each account config dir.
These items are shared across all accounts so that skills, plugins,
project trust, memory, session history and local permissions are
available regardless of which account is active.  `settings.json' is
not linked but rebuilt per account from the canonical one, so that the
keys in `agent-claude-account-local-settings' stay per account; see
`agent-claude--reconcile-settings'.")

(defun agent-claude--sync-account-json (account)
  "Sync shared `.claude.json' state into ACCOUNT's config directory.
Deep-merges `mcpServers' per-server from canonical, preserving
per-account `env' entries (e.g. account-specific API keys).
Copies theme and chrome settings verbatim.  Merges the `projects'
key from all account configs so folder trust decisions are
available everywhere.  Directory creation and shared symlinks are
handled by `agent-account-sync', which calls this function as the
backend's account-init step.

Only writes `.claude.json' when actual changes are detected, to
avoid triggering file-change detection in running Claude Code
sessions."
  (when-let* ((config-dir (agent-account-home 'claude-code account))
              (target-path (expand-file-name ".claude.json" config-dir)))
    (condition-case err
        (let* ((target (agent-claude-cli-read-claude-json target-path))
               (canonical (agent-claude-cli-read-claude-json
                           (expand-file-name ".claude.json" "~")))
               (merged-projects (agent-claude--collect-all-projects))
               (changed nil))
          (when target
            ;; Sync shared keys from canonical config.
            (when canonical
              (dolist (key agent-claude-cli-shared-claude-json-keys)
                (let ((val (gethash key canonical)))
                  (when (and val
                             (not (equal (json-serialize
                                         (gethash key target))
                                        (json-serialize val))))
                    (puthash key val target)
                    (setq changed t))))
              ;; Deep-merge mcpServers per-server, preserving per-account env.
              (when-let* ((canonical-servers (gethash "mcpServers" canonical)))
                (let ((merged (agent-claude-cli-merge-mcp-servers
                               canonical-servers
                               (gethash "mcpServers" target))))
                  (unless (equal (json-serialize (gethash "mcpServers" target))
                                 (json-serialize merged))
                    (puthash "mcpServers" merged target)
                    (setq changed t)))))
            ;; Merge projects from all accounts.
            (when (> (hash-table-count merged-projects) 0)
              (unless (equal (json-serialize (gethash "projects" target))
                             (json-serialize merged-projects))
                (puthash "projects" merged-projects target)
                (setq changed t)))
            (when changed
              (agent-claude-cli-write-claude-json target-path target))))
      (error
       (message "agent-claude: failed to sync account config: %S" err)))))

(defun agent-claude--collect-all-projects ()
  "Collect and merge `projects' from all `.claude.json' sources.
Reads the canonical `~/.claude.json' first, then each account
config.  For duplicate keys, prefers entries where
`hasTrustDialogAccepted' is true."
  (let ((merged (make-hash-table :test #'equal))
        (paths (agent-claude--all-claude-json-paths)))
    (dolist (path paths)
      (when-let* ((data (agent-claude-cli-read-claude-json path))
                  (projects (gethash "projects" data)))
        (when (hash-table-p projects)
          (maphash (lambda (key val)
                     (agent-claude-cli-merge-project merged key val))
                   projects))))
    merged))

(defun agent-claude--all-claude-json-paths ()
  "Return paths to the canonical and all account `.claude.json' files."
  (cons (expand-file-name ".claude.json" "~")
        (mapcar (lambda (home) (expand-file-name ".claude.json" home))
                (agent-claude--account-homes))))

(defun agent-claude--account-homes ()
  "Return the expanded config homes of every configured Claude account."
  (mapcar (lambda (entry) (agent-account-home 'claude-code (car entry)))
          agent-claude-accounts))

;;;;; Account settings

(defcustom agent-claude-account-local-settings
  '("model" "effortLevel" "modelSettings")
  "Top-level `settings.json' keys each Claude account keeps for itself.
Every account home has its own `settings.json', rebuilt from the
canonical `~/.claude/settings.json' except for these keys, which keep
the account's values.  `/model' and `/effort' write the model and the
effort levels, so with the default a choice made in one account
becomes that account's default and leaves the others alone.  Accounts
in one pool share their values.  A change an account session makes to
any other key is copied to the canonical file and from there to every
account."
  :type '(repeat string)
  :group 'agent-claude)

(defcustom agent-claude-settings-sync-delay 1.0
  "Seconds after a `settings.json' change before accounts are reconciled.
Changes in quick succession, including the writes reconciling itself
makes, add up to one pass."
  :type 'number
  :group 'agent-claude)

(defvar agent-claude--settings-watches nil
  "File-notify descriptors of the directories holding `settings.json'.")

(defvar agent-claude--settings-timer nil
  "Timer that reconciles account settings after a change, or nil.")

(defun agent-claude--account-init (account)
  "Prepare Claude ACCOUNT's config home, as the backend's account-init.
Sync its `.claude.json', reconcile the `settings.json' of its group, and
watch the settings files for later changes."
  (agent-claude--sync-account-json account)
  (agent-claude--reconcile-account-settings account)
  (agent-claude--watch-account-settings))

(defun agent-claude--reconcile-account-settings (account)
  "Reconcile the `settings.json' files of Claude ACCOUNT's group.
The group is ACCOUNT's pool, or ACCOUNT alone.  See
`agent-claude--reconcile-settings'."
  (agent-claude--reconcile-settings
   (agent-account--canonical-home 'claude-code)
   (mapcar (lambda (member) (agent-account-home 'claude-code member))
           (agent-claude--settings-group account))))

(defun agent-claude--settings-group (account)
  "Return the Claude accounts sharing settings with ACCOUNT, itself included."
  (if-let* ((pool (agent-account-pool 'claude-code account)))
      (agent-account-pool-members 'claude-code pool)
    (list account)))

(defun agent-claude--reconcile-settings (canonical homes)
  "Reconcile the `settings.json' files of the account HOMES with CANONICAL.
CANONICAL is the canonical config home and HOMES the homes of one
group of accounts.  Each home keeps, beside its `settings.json', the
settings last written there.  What a home's file changed since then is
taken up first, oldest file first: changes to keys in
`agent-claude-account-local-settings' become the group's values, and
changes to any other key go to the canonical file.  Each home's file
is then rewritten as the canonical settings with the group's values in
place of the local keys.  A file is written only when its contents
change, since running sessions reload the file when it changes."
  (let* ((canonical-file (expand-file-name "settings.json" canonical))
         (shared (or (agent-claude-cli-read-claude-json canonical-file)
                     (error "Cannot read %s" canonical-file)))
         (homes (seq-remove (lambda (home) (agent-util-same-file-p home canonical))
                            homes))
         (local (or (agent-claude--harvest-settings
                     shared (agent-claude--settings-by-age homes))
                    (agent-claude--seed-local-settings shared homes))))
    (when (plist-get local :shared-changed)
      (agent-claude-cli-write-claude-json canonical-file shared))
    (dolist (home homes)
      (agent-claude--write-account-settings
       home (agent-claude--account-settings
             shared (plist-get local :values))))))

(defun agent-claude--settings-by-age (homes)
  "Return HOMES ordered by their `settings.json' change time, oldest first."
  (sort (copy-sequence homes)
        :key (lambda (home)
               (let ((file (expand-file-name "settings.json" home)))
                 (if (file-exists-p file)
                     (float-time (file-attribute-modification-time
                                  (file-attributes file)))
                   0)))))

(defun agent-claude--harvest-settings (shared homes)
  "Take up what the `settings.json' files of HOMES changed.
SHARED, the canonical settings, receives changes to shared keys.
Return nil when no home has settings written by reconciling yet,
else a plist whose `:values' holds the group's local values and whose
`:shared-changed' says whether SHARED changed."
  (let (values shared-changed)
    (dolist (home homes)
      (when-let* ((base (agent-claude--read-settings-base home)))
        (unless values
          (setq values (agent-claude--local-settings base)))
        (when-let* ((current (agent-claude--read-account-settings home)))
          (when (agent-claude--apply-settings-changes
                 base current values shared)
            (setq shared-changed t)))))
    (and values
         (list :values values :shared-changed shared-changed))))

(defun agent-claude--apply-settings-changes (base current values shared)
  "Apply the keys CURRENT changed since BASE to VALUES or SHARED.
Local keys go to VALUES and every other key to SHARED; a key CURRENT
dropped is removed.  Return non-nil when SHARED changed."
  (let (shared-changed)
    (dolist (key (agent-claude--settings-keys base current))
      (let ((old (gethash key base 'agent-claude--absent))
            (new (gethash key current 'agent-claude--absent)))
        (unless (agent-claude--json-equal old new)
          (let ((table (if (agent-claude--local-setting-p key) values shared)))
            (unless (eq table values)
              (setq shared-changed t))
            (if (eq new 'agent-claude--absent)
                (remhash key table)
              (puthash key new table))))))
    shared-changed))

(defun agent-claude--settings-keys (&rest tables)
  "Return the distinct keys of the hash TABLES, in order of appearance."
  (let (keys)
    (dolist (table tables)
      (maphash (lambda (key _) (unless (member key keys) (push key keys)))
               table))
    (nreverse keys)))

(defun agent-claude--local-setting-p (key)
  "Return non-nil when settings KEY is kept per account."
  (member key agent-claude-account-local-settings))

(defun agent-claude--local-settings (settings)
  "Return a new hash table of the local keys of SETTINGS."
  (let ((values (make-hash-table :test #'equal)))
    (maphash (lambda (key value)
               (when (agent-claude--local-setting-p key)
                 (puthash key value values)))
             settings)
    values))

(defun agent-claude--seed-local-settings (shared homes)
  "Return the local values of a group whose HOMES were never reconciled.
Take them from the first home whose `settings.json' is a file of its
own, else from SHARED, the canonical settings, which a home whose file
is still a link to the canonical one has been using."
  (let ((own (seq-some (lambda (home)
                         (let ((file (expand-file-name "settings.json" home)))
                           (and (file-regular-p file)
                                (not (file-symlink-p file))
                                (agent-claude--read-account-settings home))))
                       homes)))
    (list :values (agent-claude--local-settings (or own shared)))))

(defun agent-claude--account-settings (shared values)
  "Return SHARED with the local keys' values replaced by VALUES.
Keys keep SHARED's order; local keys SHARED lacks come last."
  (let ((settings (make-hash-table :test #'equal)))
    (maphash (lambda (key value)
               (cond ((not (agent-claude--local-setting-p key))
                      (puthash key value settings))
                     ((gethash key values)
                      (puthash key (gethash key values) settings))))
             shared)
    (maphash (lambda (key value)
               (unless (gethash key settings)
                 (puthash key value settings)))
             values)
    settings))

(defun agent-claude--write-account-settings (home settings)
  "Make SETTINGS the `settings.json' of account HOME, and record it.
A `settings.json' that is a link, as homes had before settings were
kept per account, is replaced by a file of its own."
  (let ((file (expand-file-name "settings.json" home))
        (base (agent-claude--settings-base-file home)))
    (make-directory home t)
    (unless (and (not (file-symlink-p file))
                 (agent-claude--json-equal
                  (agent-claude--read-account-settings home) settings))
      (when (file-symlink-p file)
        (delete-file file))
      (agent-claude-cli-write-claude-json file settings))
    (unless (agent-claude--json-equal
             (agent-claude--read-settings-base home) settings)
      (agent-claude-cli-write-claude-json base settings))))

(defun agent-claude--read-account-settings (home)
  "Return the settings in account HOME's `settings.json', or nil if missing.
Signal an error when the file exists but cannot be read, so that a
reconciling pass does not overwrite settings it could not take up."
  (let ((file (expand-file-name "settings.json" home)))
    (when (file-exists-p file)
      (or (agent-claude-cli-read-claude-json file)
          (error "Cannot read %s" file)))))

(defun agent-claude--read-settings-base (home)
  "Return the settings reconciling last wrote in account HOME, or nil."
  (agent-claude-cli-read-claude-json
   (agent-claude--settings-base-file home)))

(defun agent-claude--settings-base-file (home)
  "Return the file recording the settings last written in account HOME."
  (expand-file-name ".agent-settings-base.json" home))

(defun agent-claude--json-equal (a b)
  "Return non-nil when the parsed JSON values A and B are equal.
Objects are compared regardless of key order."
  (cond ((and (hash-table-p a) (hash-table-p b))
         (and (= (hash-table-count a) (hash-table-count b))
              (catch 'differ
                (maphash (lambda (key value)
                           (unless (agent-claude--json-equal
                                    value (gethash key b 'agent-claude--absent))
                             (throw 'differ nil)))
                         a)
                t)))
        ((and (vectorp a) (vectorp b))
         (and (= (length a) (length b))
              (seq-every-p #'identity
                           (seq-mapn #'agent-claude--json-equal a b))))
        (t (equal a b))))

(defun agent-claude--watch-account-settings ()
  "Reconcile account settings whenever a `settings.json' changes.
Watch the canonical home and every account home, once per Emacs
session.  Without file notification, settings are reconciled only when
an account is synced, as at the start of each session."
  (unless agent-claude--settings-watches
    (if (not file-notify--library)
        (message "agent-claude: no file notification; account settings sync only at session start")
      (dolist (dir (cons (agent-account--canonical-home 'claude-code)
                         (agent-claude--account-homes)))
        (when (file-directory-p dir)
          (push (file-notify-add-watch dir '(change)
                                       #'agent-claude--settings-event)
                agent-claude--settings-watches))))))

(defun agent-claude--unwatch-account-settings ()
  "Stop watching the `settings.json' files."
  (mapc #'file-notify-rm-watch agent-claude--settings-watches)
  (setq agent-claude--settings-watches nil)
  (when (timerp agent-claude--settings-timer)
    (cancel-timer agent-claude--settings-timer)
    (setq agent-claude--settings-timer nil)))

(defun agent-claude--settings-event (event)
  "Schedule reconciling account settings when EVENT touches `settings.json'."
  (when (seq-some (lambda (file)
                    (and (stringp file)
                         (equal (file-name-nondirectory file) "settings.json")))
                  (nthcdr 2 event))
    (when (timerp agent-claude--settings-timer)
      (cancel-timer agent-claude--settings-timer))
    (setq agent-claude--settings-timer
          (run-at-time agent-claude-settings-sync-delay nil
                       #'agent-claude--reconcile-all-settings))))

(defun agent-claude--reconcile-all-settings ()
  "Reconcile the settings of every group of Claude accounts.
Report a group that fails in the echo area and go on with the rest."
  (setq agent-claude--settings-timer nil)
  (let (done)
    (dolist (entry agent-claude-accounts)
      (let ((group (agent-claude--settings-group (car entry))))
        (unless (member group done)
          (push group done)
          (condition-case err
              (agent-claude--reconcile-account-settings (car entry))
            (error
             (message "agent-claude: could not sync settings of %s: %s"
                      (string-join group ", ")
                      (error-message-string err)))))))))

;;;###autoload
(defun agent-claude-select-account ()
  "Switch the active Claude account.
Prompts for an account from `agent-claude-accounts', persists the
selection, and syncs the account's config directory.  New sessions
will use this account."
  (interactive)
  (agent-account-select 'claude-code))

;;;###autoload
(defun agent-claude-init-account (account)
  "Initialize ACCOUNT's config directory without switching to it.
Creates the config directory and all shared symlinks pointing at
`~/.claude/', then merges shared `.claude.json' state.  Safe to
call on an already-initialized account.  Does not change the
persisted active account."
  (interactive
   (list (completing-read "Initialize account: "
                          (mapcar #'car agent-claude-accounts)
                          nil t)))
  (agent-account-init 'claude-code account))

(defun agent-claude--start-new ()
  "Start a new Claude session in the current buffer's project."
  (interactive)
  (agent--start-new-session-for-backend 'claude-code))

;;;###autoload
(defun agent-claude-start-or-switch ()
  "Start a new Claude session or switch to an existing one.
If no sessions are active, start a new one.  If sessions exist,
show the unified session switcher."
  (interactive)
  (if (null (claude-code--find-all-claude-buffers))
      (agent-claude--start-new)
    (agent--ensure-all-session-keys)
    (transient-setup 'agent--session-switcher)))

(defun agent-claude--branch-suffix (buffer)
  "Return a short branch ID for BUFFER, or nil if not branched."
  (with-current-buffer buffer
    (let ((original agent-claude--original-session-id)
          (current (when agent-claude--status-data
                     (plist-get agent-claude--status-data :session_id))))
      (when (and original current (not (string= original current)))
        (substring current 0 8)))))

;;;;; Status polling

(defun agent-claude-start-status-polling ()
  "Start polling the status file for the current Claude buffer."
  (interactive)
  (when (claude-code--buffer-p (current-buffer))
    (when agent-claude--status-timer
      (cancel-timer agent-claude--status-timer))
    (let* ((buf (current-buffer))
           (timer-cell (cons nil nil))
           (timer (run-with-timer
                   agent-claude-status-interval
                   agent-claude-status-interval
                   #'agent-claude--read-status
                   timer-cell buf)))
      (setcar timer-cell timer)
      (setq agent-claude--status-timer timer))))

(defvar monet--sessions)
(declare-function monet--session-server "monet")
(declare-function monet--session-port "monet")
(declare-function monet--session-directory "monet")
(declare-function monet--remove-lockfile "monet")
(declare-function websocket-server-close "websocket")

(defvar agent-claude--pending-monet-key nil
  "Monet session key for the Claude process currently being started.")

(defvar agent-claude--pending-monet-server nil
  "Monet websocket server for the Claude process currently being started.")

(defvar-local agent-claude--monet-key nil
  "Monet session key owned by this Claude buffer.")

(defvar-local agent-claude--monet-server nil
  "Monet websocket server process owned by this Claude buffer.")

(defun agent-claude--monet-stop-session (key)
  "Fully stop the monet session for KEY.
Closes the websocket server, removes the lockfile, and removes
the session from `monet--sessions'."
  (when-let ((session (and key (gethash key monet--sessions))))
    (ignore-errors
      (monet--remove-lockfile (monet--session-port session)))
    (when-let ((server (monet--session-server session)))
      (agent-claude--monet-close-server server))
    (remhash key monet--sessions)))

(defun agent-claude--monet-close-server (server)
  "Close the listening websocket SERVER process, forcing it if needed."
  (when (process-live-p server)
    (ignore-errors (websocket-server-close server))
    (when (process-live-p server)
      (delete-process server))))

(defun agent-claude--monet-close-server-on-disconnect (session &rest _)
  "Close SESSION's websocket server when its Claude client disconnects.
`monet--on-close-server' drops the session from `monet--sessions'
but leaves the listening server process alive, so it escapes
session teardown.  Closing it here reaps the server at the source
of the disconnect instead of waiting for the GC safety net."
  (when-let* ((server (monet--session-server session)))
    (agent-claude--monet-close-server server)))

(defun agent-claude--cleanup-monet-session ()
  "Clean up the monet websocket session for the current Claude buffer."
  (when (or (claude-code--buffer-p (current-buffer))
            agent-claude--monet-key
            agent-claude--monet-server)
    (when (boundp 'monet--sessions)
      (agent-claude--monet-stop-session
       (or agent-claude--monet-key (buffer-name))))
    (when agent-claude--monet-server
      (agent-claude--monet-close-server agent-claude--monet-server))
    (setq agent-claude--monet-key nil)
    (setq agent-claude--monet-server nil)))

(defun agent-claude--monet-cleanup-before-start (orig-fn key directory)
  "Clean up old monet session for KEY before starting a new one.
ORIG-FN is called with KEY and DIRECTORY after cleanup."
  (when (agent-claude--monet-claude-key-p key)
    (setq agent-claude--pending-monet-key nil)
    (setq agent-claude--pending-monet-server nil))
  (when (and (boundp 'monet--sessions)
             (gethash key monet--sessions))
    (agent-claude--monet-stop-session key))
  (let* ((result (funcall orig-fn key directory))
         (server (and result
                      (fboundp 'monet--session-server)
                      (monet--session-server result))))
    (agent-claude--monet-register-server server)
    (when (agent-claude--monet-claude-key-p key)
      (setq agent-claude--pending-monet-key key)
      (setq agent-claude--pending-monet-server server))
    result))

(defun agent-claude--monet-claude-key-p (key)
  "Return non-nil when KEY names a Claude Code session buffer."
  (and (stringp key)
       (string-prefix-p "*claude:" key)))

(defun agent-claude--capture-monet-key ()
  "Store pending or existing Monet session data for this Claude buffer."
  (when (claude-code--buffer-p (current-buffer))
    (if agent-claude--pending-monet-key
        (progn
          (setq agent-claude--monet-key agent-claude--pending-monet-key)
          (setq agent-claude--monet-server agent-claude--pending-monet-server)
          (setq agent-claude--pending-monet-key nil)
          (setq agent-claude--pending-monet-server nil))
      (agent-claude--adopt-existing-monet-session))))

(defun agent-claude--adopt-existing-monet-session ()
  "Record the current buffer's already-running Monet session."
  (when (boundp 'monet--sessions)
    (let* ((key (or agent-claude--monet-key (buffer-name)))
           (session (and key (gethash key monet--sessions))))
      (when session
        (setq agent-claude--monet-key key)
        (setq agent-claude--monet-server
              (and (fboundp 'monet--session-server)
                   (monet--session-server session)))
        (agent-claude--monet-register-server agent-claude--monet-server)))))

(defvar agent-claude--monet-owned-servers nil
  "Websocket server processes created or adopted through monet.
The leak GC sweep inspects only the processes in this list, so websocket
servers owned by other packages (such as atomic-chrome or org-roam-ui)
can never be mistaken for leaked monet servers.")

(defun agent-claude--monet-register-server (server)
  "Record SERVER as a monet-owned websocket server process."
  (when (and (processp server)
             (not (memq server agent-claude--monet-owned-servers)))
    (push server agent-claude--monet-owned-servers)))

(defun agent-claude--monet-gc-orphaned-servers ()
  "Delete monet-owned server processes not tracked by any monet session.
Runs periodically as a safety net to catch servers leaked through any
monet code path.  Only servers registered in
`agent-claude--monet-owned-servers' are considered, so the sweep never
touches websocket servers created by other packages."
  (setq agent-claude--monet-owned-servers
        (seq-filter #'process-live-p agent-claude--monet-owned-servers))
  (when (boundp 'monet--sessions)
    (let ((active-servers (agent-claude--monet-active-servers)))
      (dolist (p agent-claude--monet-owned-servers)
        (when (and (eq (process-status p) 'listen)
                   (not (memq p active-servers)))
          (agent--report-leak "monet server" "%s escaped session teardown"
                              (process-name p))
          (delete-process p)
          (setq agent-claude--monet-owned-servers
                (delq p agent-claude--monet-owned-servers)))))))

(defun agent-claude--monet-active-servers ()
  "Return the server processes tracked by `monet--sessions'."
  (let (servers)
    (maphash (lambda (_k session)
               (when-let* ((server (monet--session-server session)))
                 (push server servers)))
             monet--sessions)
    servers))

(defun agent-claude--diff-file-in-session-p (diff-buffer session)
  "Return non-nil if DIFF-BUFFER's file is inside SESSION's directory."
  (when-let ((session-dir (and session (monet--session-directory session)))
             (file-dir (buffer-local-value 'default-directory diff-buffer)))
    (file-in-directory-p (expand-file-name file-dir)
                         (file-name-as-directory
                          (expand-file-name session-dir)))))

(defun agent-claude--display-diff-buffer (diff-buffer &optional session)
  "Display DIFF-BUFFER in a bottom side window without switching tabs.
Override for `monet--display-diff-buffer' that avoids the tab-switching
side effects of `display-buffer-in-tab', which can corrupt the window
layout when called from an async websocket callback.
When SESSION is provided and the file is outside the session directory,
the diff is suppressed entirely; the terminal approval prompt suffices."
  (if (and session (not (agent-claude--diff-file-in-session-p diff-buffer session)))
      nil
    (display-buffer diff-buffer
                    '((display-buffer-in-side-window)
                      (side . bottom)
                      (slot . 0)
                      (window-height . 0.3)
                      (preserve-size . (nil . t))))))

(defvar agent-claude--monet-gc-timer nil
  "Repeating timer that reports and reaps leaked monet servers.
Owned by `agent-claude-mode': started on enable, cancelled on
disable.")

(defconst agent-claude--monet-advice
  '((monet-start-server-in-directory
     :around agent-claude--monet-cleanup-before-start)
    (monet--on-close-server
     :after agent-claude--monet-close-server-on-disconnect)
    (monet--display-diff-buffer :override agent-claude--display-diff-buffer))
  "The advice `agent-claude-mode' gives monet, each a list of arguments.
The arguments are those of `advice-add'.")

(defun agent-claude--monet-install ()
  "Install monet advice and the leak-reporting GC timer, each once.
The timer replaces any timer already running the sweep, so installing
again is safe: after the mode is enabled again, once monet is loaded,
and when this file is loaded again while the mode is on."
  (dolist (arguments agent-claude--monet-advice)
    (apply #'advice-add arguments))
  (cancel-function-timers #'agent-claude--monet-gc-orphaned-servers)
  (setq agent-claude--monet-gc-timer
        (run-with-timer 60 60 #'agent-claude--monet-gc-orphaned-servers)))

(defun agent-claude--monet-remove ()
  "Remove monet advice and cancel the GC timer."
  (pcase-dolist (`(,symbol ,_how ,function) agent-claude--monet-advice)
    (advice-remove symbol function))
  (when agent-claude--monet-gc-timer
    (cancel-timer agent-claude--monet-gc-timer)
    (setq agent-claude--monet-gc-timer nil)))

(defun agent-claude-stop-status-polling ()
  "Stop status polling and clean up the status file."
  (interactive)
  (when (and (claude-code--buffer-p (current-buffer))
             agent-claude--status-timer)
    (cancel-timer agent-claude--status-timer)
    (agent-claude--cleanup-status-file)))

(defun agent-claude--read-status (timer-cell buffer)
  "Read and parse the status file for BUFFER.
TIMER-CELL is a cons whose car is the timer that triggered this
call; it is canceled automatically when BUFFER is no longer live.
Each poll also records the reported native session id through
`agent--note-session-id', so the session struct tracks branch
switches as soon as the status line reports them."
  (if (not (buffer-live-p buffer))
      (progn
        (agent--report-leak "status timer" "poll timer outlived %s" buffer)
        (cancel-timer (car timer-cell)))
    (with-current-buffer buffer
      (when-let* ((data (agent-claude--parse-status-file)))
        (agent-claude--detect-branch data)
        (agent--note-session-id buffer (plist-get data :session_id))
        (agent-claude--record-session-id buffer (plist-get data :session_id))
        (agent-claude--detect-turn-start data buffer)
        (setq agent-claude--status-data data)
        (setq agent-claude--status-polled-at (float-time))))))

(defun agent-claude--detect-turn-start (new-data buffer)
  "Mark BUFFER busy when NEW-DATA reports a turn that has not been seen.
NEW-DATA is the freshly parsed status plist.

The prompt and tool hooks forwarded by `notify-emacs-state.sh' report
most turn starts at once, but a turn Claude starts without a user
prompt and runs without tools fires none of them.  The statusline
reports a fresh `prompt_id' for every turn whatever its origin, so a
changed value means a new turn began.

A turn shorter than the poll interval both starts and ends between two
polls.  Its `stop' event has already landed by the time the change is
noticed, so treating it as a start would strand the session as busy.
`agent-claude--turn-ended-since-last-poll-p' detects that case, and the
new identifier is recorded without marking the session busy."
  (let ((new-id (plist-get new-data :prompt_id))
        (old-id (plist-get agent-claude--status-data :prompt_id)))
    (when (and new-id old-id
               (not (string= new-id old-id))
               (not (agent-claude--turn-ended-since-last-poll-p buffer)))
      (agent-session-event buffer 'activity))))

(defun agent-claude--turn-ended-since-last-poll-p (buffer)
  "Return non-nil when BUFFER stopped responding since the previous poll."
  (let ((changed (buffer-local-value 'agent--session-last-waiting-event-at buffer))
        (polled agent-claude--status-polled-at))
    (and changed polled (> changed polled)
         (eq (buffer-local-value 'agent--session-state buffer)
             'awaiting-input))))

(defun agent-claude--detect-branch (new-data)
  "Detect a session ID change, indicating a branch.
NEW-DATA is the freshly parsed status plist.  On the first poll,
records the session ID as the original.  On subsequent polls, if
the ID differs from the previous one, refreshes display names so
the modeline reflects the new branch."
  (let ((new-id (plist-get new-data :session_id)))
    (when new-id
      (if (not agent-claude--original-session-id)
          (setq agent-claude--original-session-id new-id)
        (let ((old-id (plist-get agent-claude--status-data :session_id)))
          (when (and old-id (not (string= new-id old-id)))
            (agent--refresh-display-names)))))))

(defun agent-claude--parse-status-file ()
  "Parse the status JSON file for the current buffer.
Returns a plist, or nil if the file is missing or malformed."
  (let ((file (agent-claude--status-file)))
    (when (file-exists-p file)
      (condition-case nil
          (json-parse-string
           (with-temp-buffer
             (insert-file-contents file)
             (buffer-string))
           :object-type 'plist)
        (json-error nil)))))

(defvar agent-claude--pending-status-uuids (make-hash-table :test #'equal)
  "Status UUIDs of Claude processes being started, by buffer name.
`agent-claude--status-uuid-env' adds one on the environment hook and
`agent-claude--capture-status-uuid' takes it on the start hook.  Keying
by buffer name, which both hooks know, keeps a start that runs between
another's two hooks from taking that other's UUID, which would leave
the other session without one: no status line, no session id, and no
transcript on the phone.")

(defvar-local agent-claude--status-uuid nil
  "Per-process UUID keying this session's statusline file.
Restarted sessions reuse buffer names, so files keyed by buffer
name would be inherited from dead processes; the UUID is unique
per CLI process.")

(defun agent-claude--publisher-token (buffer)
  "Return the Claude publisher process token for session BUFFER."
  (when-let* ((session (agent-session buffer))
              ((eq (agent-session-backend session) 'claude-code)))
    (buffer-local-value 'agent-claude--status-uuid buffer)))

(add-hook 'agent-session-status-token-functions #'agent-claude--publisher-token)

(defun agent-claude--status-uuid-env (buffer-name _dir)
  "Return the AGENT_SESSION_UUID environment entry for session BUFFER-NAME."
  (let ((uuid (agent-claude--generate-uuid)))
    (puthash buffer-name uuid agent-claude--pending-status-uuids)
    (list (format "AGENT_SESSION_UUID=%s" uuid))))

(defvar server-process)
(defvar server-name)
(defvar server-use-tcp)
(defvar server-auth-dir)
(defvar server-socket-dir)

(defun agent-claude--server-env (_buffer-name _dir)
  "Return the environment entry naming this Emacs's server, or nil.
The bundled hooks call emacsclient without naming a server, so on their
own they reach whichever Emacs owns the default socket.  Naming this
Emacs's server keeps their events in the Emacs that started the session
when several Emacs instances run servers."
  (when (bound-and-true-p server-process)
    (if server-use-tcp
        (list (concat "EMACS_SERVER_FILE="
                      (expand-file-name server-name server-auth-dir)))
      (list (concat "EMACS_SOCKET_NAME="
                    (expand-file-name server-name server-socket-dir))))))

(defun agent-claude--capture-status-uuid ()
  "Store the status UUID this buffer's process was started with.
A buffer with no UUID waiting for it keeps the one it has."
  (when-let* (((claude-code--buffer-p (current-buffer)))
              (uuid (gethash (buffer-name) agent-claude--pending-status-uuids)))
    (remhash (buffer-name) agent-claude--pending-status-uuids)
    (setq agent-claude--status-uuid uuid)))

(defun agent-claude--generate-uuid ()
  "Return a random UUID-shaped string for status-file identity."
  (format "%08x-%04x-%04x-%04x-%012x"
          (random (expt 2 32)) (random (expt 2 16)) (random (expt 2 16))
          (random (expt 2 16)) (random (expt 2 48))))

(defun agent-claude--status-file ()
  "Return the status file path for the current buffer.
Keyed by the per-process UUID when available; falls back to the
buffer name for sessions started before the UUID existed."
  (expand-file-name
   (concat (secure-hash 'sha256 (or agent-claude--status-uuid (buffer-name)))
           ".json")
   agent-claude-status-directory))

(defvar-local agent-claude--recorded-session-id nil
  "Session id last written to this session's session-id and owner files.")

(defun agent-claude--cleanup-status-file ()
  "Delete this buffer's status, state, tasks, agents, session-id and owner files."
  (agent-claude--delete-owner (current-buffer)
                              agent-claude--recorded-session-id)
  (dolist (file (list (agent-claude--status-file)
                      (agent-claude--state-file (current-buffer))
                      (agent-claude--tasks-file (current-buffer))
                      (agent-claude--session-id-file (current-buffer))))
    (when (and file (file-exists-p file))
      (delete-file file)))
  (dolist (dir (list (agent-claude--agents-file (current-buffer))
                     (agent-claude--activity-directory (current-buffer))))
    (when (and dir (file-directory-p dir))
      (delete-directory dir t))))

(defun agent-claude--state-file (buffer)
  "Return the file mirroring BUFFER's lifecycle state for its hooks, or nil.
The file is keyed like the status file, by the per-process UUID, so a
restarted session never reads a dead process's state.  Sessions without
the UUID have no state file."
  (when-let* ((uuid (buffer-local-value 'agent-claude--status-uuid buffer)))
    (expand-file-name (concat (secure-hash 'sha256 uuid) ".state")
                      agent-claude-status-directory)))

(defun agent-claude--session-id-file (buffer)
  "Return the file naming the Claude session id BUFFER runs, or nil.
Keyed like the state file.  The hook scripts drop a payload naming
another session: a `claude -p' run from the session's shell inherits
its environment, so its hooks would otherwise report as the session."
  (when-let* ((uuid (buffer-local-value 'agent-claude--status-uuid buffer)))
    (expand-file-name (concat (secure-hash 'sha256 uuid) ".sid")
                      agent-claude-status-directory)))

(defun agent-claude--record-session-id (buffer session-id)
  "Write SESSION-ID, which BUFFER runs, to its session-id and owner files.
SESSION-ID is the id BUFFER's status line reports, or the id BUFFER
resumed or attached to.  Write only when it changed, as
after `/clear', and then delete the owner file of the id BUFFER ran
before.  If the write fails, delete the session-id file so the hooks
accept every payload, as before the file existed."
  (when-let* (((stringp session-id))
              (previous (list (buffer-local-value
                               'agent-claude--recorded-session-id buffer)))
              ((not (equal session-id (car previous))))
              (file (agent-claude--session-id-file buffer)))
    (condition-case err
        (progn
          (make-directory (file-name-directory file) t)
          (write-region session-id nil file nil 'silent)
          (agent-claude--write-owner buffer session-id)
          (agent-claude--delete-owner buffer (car previous))
          (with-current-buffer buffer
            (setq agent-claude--recorded-session-id session-id)))
      (error
       (ignore-errors (delete-file file))
       (message "agent-claude: cannot record session id: %s"
                (error-message-string err))))))

(defun agent-claude--owner-file (session-id)
  "Return the file naming the session buffer that runs Claude SESSION-ID.
The hook and status line scripts take a session's identity from this
file, by the session id in what Claude Code hands them.  Their
environment names only the session that started their process: a
session Claude Code runs in its background service gets the environment
of whichever session started that service."
  (expand-file-name (concat (secure-hash 'sha256 session-id) ".owner")
                    agent-claude-status-directory))

(defun agent-claude--write-owner (buffer session-id)
  "Record in SESSION-ID's owner file that session BUFFER runs it.
The file holds BUFFER's status UUID and the name its CLI was started
under, one per line: what the environment of a session's own process
gives its hooks."
  (with-current-buffer buffer
    (write-region (format "%s\n%s\n" agent-claude--status-uuid
                          (or agent--launch-name (buffer-name)))
                  nil (agent-claude--owner-file session-id) nil 'silent)))

(defun agent-claude--delete-owner (buffer session-id)
  "Delete SESSION-ID's owner file unless another session has taken it.
BUFFER is the session that ran SESSION-ID.  A nil SESSION-ID has none."
  (when-let* ((session-id)
              (file (agent-claude--owner-file session-id))
              ((file-exists-p file))
              (uuid (buffer-local-value 'agent-claude--status-uuid buffer)))
    (when (equal (with-temp-buffer
                   (insert-file-contents file)
                   (buffer-substring (point-min) (line-end-position)))
                 uuid)
      (delete-file file))))

(defun agent-claude--record-state (buffer state)
  "Mirror STATE of Claude session BUFFER to its state file.
`notify-emacs-state.sh' reads the file and skips an `activity' event
for a session already marked busy, which Emacs would ignore anyway.
If the write fails, delete the file so the hook falls back to sending."
  (when-let* (((agent-claude--publisher-token buffer))
              (file (agent-claude--state-file buffer)))
    (condition-case err
        (progn
          (make-directory (file-name-directory file) t)
          (write-region (if (eq state 'busy) "busy" "waiting")
                        nil file nil 'silent))
      (error
       (ignore-errors (delete-file file))
       (message "agent-claude: cannot record session state: %s"
                (error-message-string err))))))

(add-hook 'agent-session-state-change-functions #'agent-claude--record-state)

(defconst agent-claude--status-file-max-age (* 7 24 60 60)
  "Seconds after which an unclaimed status file is considered stale.")

(defun agent-claude--sweep-stale-status-files ()
  "Delete status files older than `agent-claude--status-file-max-age'."
  (when (file-directory-p agent-claude-status-directory)
    (dolist (file (directory-files agent-claude-status-directory t
                                   "\\.\\(?:json\\|state\\|sid\\)\\'"))
      (when-let* ((mtime (file-attribute-modification-time
                          (file-attributes file))))
        (when (> (float-time (time-subtract (current-time) mtime))
                 agent-claude--status-file-max-age)
          (delete-file file))))))

;;;;; Usage polling

(defun agent-claude--usage-fetch (account callback)
  "Fetch usage for ACCOUNT and call CALLBACK with a normalized plist.
Reads the OAuth token from the macOS Keychain and queries the
undocumented `api/oauth/usage' endpoint.  CALLBACK receives a failure
from `agent-usage-failure' when the account has no OAuth token or the
request fails.  This is the Claude backend's `:usage-fetch' slot."
  (if-let* ((token (agent-claude-cli-oauth-token
                    (agent-claude--account-config-dir account))))
      (condition-case nil
          (agent-usage-http-get agent-claude-cli-usage-endpoint
                                (agent-claude-cli-usage-headers token)
                                #'agent-claude--handle-usage-response
                                (list account callback))
        (error (funcall callback (agent-usage-network-failure))))
    (funcall callback (agent-usage-failure "no OAuth token in the Keychain"))))

(defun agent-claude--fetch-usage-for-account (account)
  "Fetch usage for ACCOUNT into the shared usage store."
  (agent-usage-fetch 'claude-code account))

(defun agent-claude--account-config-dir (account)
  "Return the expanded `CLAUDE_CONFIG_DIR' for ACCOUNT, or nil.
Nil means ACCOUNT uses the default `~/.claude' configuration,
either because ACCOUNT is nil or because it has no entry in
`agent-claude-accounts'."
  (agent-account-home 'claude-code account))

(defun agent-claude--handle-usage-response (status _account callback)
  "Handle the async usage API response and report to CALLBACK.
STATUS is the plist passed by `agent-usage-http-get'.  CALLBACK receives the
normalized usage plist, or a failure from `agent-usage-failure'."
  (unwind-protect
      (funcall callback
               (agent-usage-response-result
                status #'agent-claude--normalize-usage
                #'agent-claude--explain-usage-status))
    (kill-buffer)))

(defun agent-claude--explain-usage-status (code)
  "Return a reason for usage HTTP status CODE that needs action, or nil."
  (when (eql code 401)
    "token rejected: start Claude Code as this account"))

(defun agent-claude--normalize-usage (data)
  "Return the normalized usage plist for the endpoint response DATA.
DATA holds `:five_hour' and `:seven_day' windows with `:utilization'
percentages and `:resets_at' ISO timestamps."
  (let ((five (agent-claude--usage-window (plist-get data :five_hour)))
        (seven (agent-claude--usage-window (plist-get data :seven_day))))
    (list :session-pct (car five)
          :session-reset (cdr five)
          :weekly-pct (car seven)
          :weekly-reset (cdr seven)
          :limited (or (>= (or (car five) 0) 100)
                       (>= (or (car seven) 0) 100))
          :fetched-at (float-time))))

(defun agent-claude--usage-window (window)
  "Return (PCT . RESET) for the endpoint WINDOW plist, or nil."
  (agent-usage-window (plist-get window :utilization)
                      (plist-get window :resets_at)))

(defun agent-claude--session-account (&optional buffer)
  "Return the account recorded for BUFFER's Claude session, or nil."
  (when-let* ((session (agent-session buffer)))
    (agent-session-account session)))

(defun agent-claude-start-usage-polling ()
  "Start the shared usage poller; see `agent-usage-start-polling'."
  (interactive)
  (agent-usage-start-polling))

(defun agent-claude-stop-usage-polling ()
  "Stop the shared usage poller; see `agent-usage-stop-polling'."
  (interactive)
  (agent-usage-stop-polling))

(defvar-local agent-claude--session-teardown-registered nil
  "Non-nil when this Claude buffer has registered session teardown.")

(defun agent-claude--register-session-teardown ()
  "Register per-session cleanup for the current Claude session.
Idempotently pushes one closure that cancels the status timer,
deletes the status file, stops the monet session, and stops usage
polling when this was the last live Claude session.  Also ensures
the account-wide usage poller is running."
  (when (claude-code--buffer-p (current-buffer))
    (agent-claude--adopt-existing-monet-session)
    (if (agent-claude--session-teardown-registered-p)
        (setq agent-claude--session-teardown-registered t)
      (setq agent-claude--session-teardown-registered t)
      (agent--install-session-teardown)
      (let ((buffer (current-buffer)))
        (push (lambda ()
                (when agent-claude--status-timer
                  (cancel-timer agent-claude--status-timer)
                  (setq agent-claude--status-timer nil))
                (agent-claude--cleanup-status-file)
                (agent-claude--cleanup-monet-session)
                (agent-claude--maybe-stop-usage-polling buffer))
              agent--teardown-functions)))
    (agent-claude-start-usage-polling)))

(defun agent-claude--session-teardown-registered-p ()
  "Return non-nil when current Claude buffer already has teardown."
  (or agent-claude--session-teardown-registered
      (and agent--teardown-functions
           (memq #'agent--session-teardown-current kill-buffer-hook))))

(defun agent-claude--maybe-stop-usage-polling (buffer)
  "Stop usage polling when BUFFER was the last live session of any backend."
  (agent-usage-maybe-stop-polling buffer))

;;;;; Status accessors

(defun agent-claude-status-model ()
  "Return the model display name from the status data."
  (when-let* ((model (plist-get agent-claude--status-data :model)))
    (plist-get model :display_name)))

(defun agent-claude-status-effort ()
  "Return the reasoning effort level from the status data."
  (when-let* ((effort (plist-get agent-claude--status-data :effort)))
    (plist-get effort :level)))

(defconst agent-claude-effort-levels '("low" "medium" "high" "xhigh" "max")
  "Claude Code's effort levels, lowest first, as `/effort' takes them.")

(defcustom agent-claude-models '("fable" "opus" "sonnet" "haiku")
  "The models offered for a new Claude Code session.
Each is a name the CLI's `--model' takes: an alias, which stands for the
latest model of its kind, or a model's full name.  The CLI has no
command that lists them, so the list is kept here; a name outside it can
still be typed where the models are offered."
  :type '(repeat string)
  :group 'agent-claude)

(defun agent-claude--models ()
  "Return the models offered for a new session, as `:models'."
  agent-claude-models)

(defun agent-claude--efforts (_model)
  "Return Claude Code's effort levels, lowest first, as `:efforts'.
They are the levels the CLI's `--effort' takes, whatever the model."
  agent-claude-effort-levels)

(defun agent-claude--start-defaults (account directory model)
  "Return the model and effort a session starts with, as `:start-defaults'.
The session runs under ACCOUNT in DIRECTORY and is given MODEL, or nil
for none.  The CLI takes them from the environment, else from the
settings files of `agent-claude--settings-in-force'.  An effort is saved
for each model; the `effortLevel' of the user's own settings is left out,
since the CLI ignores it for its current models."
  (let* ((files (agent-claude--settings-in-force account directory))
         (model (or model
                    (getenv "ANTHROPIC_MODEL")
                    (seq-some (lambda (settings) (gethash "model" settings))
                              files))))
    (list :model model
          :effort (or (getenv "CLAUDE_CODE_EFFORT_LEVEL")
                      (agent-claude--saved-effort files model)))))

(defun agent-claude--settings-in-force (account directory)
  "Return the settings a session of ACCOUNT in DIRECTORY reads.
A list of hash tables, the one that takes precedence first: the
project's local settings, its shared ones and the account's, without
those that do not exist.  Each has the key `:user' set when it is the
account's."
  (let ((home (or (agent-claude--account-config-dir account) "~/.claude/")))
    (delq nil
          (mapcar
           (pcase-lambda (`(,file . ,user))
             (when-let* ((settings (agent-claude-cli-read-claude-json file)))
               (puthash :user user settings)
               settings))
           `((,(expand-file-name ".claude/settings.local.json" directory))
             (,(expand-file-name ".claude/settings.json" directory))
             (,(expand-file-name "settings.json" home) . t))))))

(defun agent-claude--saved-effort (files model)
  "Return the effort the settings FILES give MODEL, or nil.
FILES is as `agent-claude--settings-in-force' returns it.  The first file
decides that has an effort for MODEL or, in a project, for any model."
  (seq-some
   (lambda (settings)
     (or (and model (agent-claude--model-effort settings model))
         (and (not (gethash :user settings))
              (gethash "effortLevel" settings))))
   files))

(defun agent-claude--model-effort (settings model)
  "Return the effort SETTINGS save for MODEL, or nil.
SETTINGS keep efforts under models' canonical names, such as
\"claude-opus-5-5\".  MODEL is such a name, perhaps with a date or a
context-window suffix, or an alias such as \"opus\", which stands for the
latest model of its kind among those saved."
  (when-let* ((saved (gethash "modelSettings" settings))
              (name (replace-regexp-in-string
                     "\\(?:-[0-9]\\{8\\}\\)?\\(?:\\[.*\\]\\)?\\'" "" model))
              (key (if (gethash name saved)
                       name
                     (car (sort (seq-filter
                                 (lambda (key)
                                   (string-match-p
                                    (format "\\`claude-%s-[0-9]"
                                            (regexp-quote name))
                                    key))
                                 (hash-table-keys saved))
                                (lambda (a b) (string-version-lessp b a)))))))
    (gethash "effortLevel" (gethash key saved))))

(defvar-local agent-claude--requested-effort nil
  "The last effort level stepped to, or nil.
A cons (LEVEL . REPORTED): LEVEL was requested while the status line
reported REPORTED.  The status line lags `/effort', so until it reports
something other than REPORTED, LEVEL is the session's effort.")

(defun agent-claude--current-effort ()
  "Return the current Claude session's effort level, or nil.
Prefer a level just requested that the status line has not yet caught
up with, so that steps in quick succession add up."
  (let ((reported (agent-claude-status-effort)))
    (if (and agent-claude--requested-effort
             (equal (cdr agent-claude--requested-effort) reported))
        (car agent-claude--requested-effort)
      reported)))

(defcustom agent-claude-effort-delay 0.4
  "Seconds after the last effort step before `/effort' is submitted.
Steps in quick succession add up to one command."
  :type 'number
  :group 'agent-claude)

(defvar-local agent-claude--pending-effort nil
  "Effort level steps have reached but not yet submitted, or nil.")

(defvar-local agent-claude--effort-timer nil
  "Timer that submits `agent-claude--pending-effort'.")

(defun agent-claude--step-effort (buffer delta)
  "Move Claude session BUFFER's effort DELTA levels, as `:step-effort'.
Steps from the level reached so far and submit `/effort LEVEL' once no
step has come for `agent-claude-effort-delay' seconds.  Claude Code runs
the command at once even mid-turn, and saves the level as the default
for new sessions with this model, as its `/effort' picker does."
  (with-current-buffer buffer
    (let* ((current (or agent-claude--pending-effort
                        (agent-claude--current-effort)))
           (index (or (seq-position agent-claude-effort-levels current)
                      (user-error "Unknown current effort %S" current)))
           (target (nth (max 0 (min (1- (length agent-claude-effort-levels))
                                    (+ index delta)))
                        agent-claude-effort-levels)))
      (setq agent-claude--pending-effort target)
      (when (timerp agent-claude--effort-timer)
        (cancel-timer agent-claude--effort-timer))
      (setq agent-claude--effort-timer
            (run-at-time agent-claude-effort-delay nil
                         #'agent-claude--submit-pending-effort buffer 10))
      (message "Effort: %s" target))))

(defun agent-claude--submit-pending-effort (buffer tries)
  "Submit BUFFER's pending effort level with `/effort'.
Submit nothing when the level is already the session's.  Refuse when
the screen shows a dialog or text in the input box, which the command
would be typed into, except that the previous `/effort' still showing
there is waited for, up to TRIES more times."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((target agent-claude--pending-effort)
             (current (agent-claude--current-effort))
             (screen (agent-claude-cli-screen-state
                      (agent-screen-tail buffer 300)))
             (input (plist-get screen :input)))
        (setq agent-claude--effort-timer nil)
        (cond
         ((null target))
         ((equal target current)
          (setq agent-claude--pending-effort nil))
         ((and input (> tries 0)
               (equal input (concat "/effort " current)))
          (setq agent-claude--effort-timer
                (run-at-time 0.3 nil #'agent-claude--submit-pending-effort
                             buffer (1- tries))))
         ((or input (plist-get screen :dialog))
          (setq agent-claude--pending-effort nil)
          (message "Effort left at %s: the session shows %s" current
                   (if input "text in its input box" "a dialog")))
         (t
          (setq agent-claude--pending-effort nil)
          (agent-claude-submit-command (concat "/effort " target) buffer)
          (setq agent-claude--requested-effort
                (cons target (agent-claude-status-effort)))))))))

(cl-defmethod agent--prepare-exit-settings ((_backend (eql 'claude-code))
                                             buffer hold done)
  "Prepare Claude BUFFER for cleanup while HOLD is valid, then call DONE.
Claude's interactive commands save preferences.  Resume the conversation
with process-local overrides when its current settings differ."
  (with-current-buffer buffer
    (when (and (get-buffer-process buffer)
               (not (agent-claude--cleanup-settings-p)))
      (run-at-time 0.2 nil #'agent-claude--prepare-cleanup buffer hold done nil)
      t)))

(defun agent-claude--cleanup-settings-p ()
  "Return non-nil if Claude reports medium effort and standard speed."
  (and (equal (agent-claude-status-effort) "medium")
       (eq (plist-get agent-claude--status-data :fast_mode) :false)
       (not agent-claude--pending-effort)))

(defun agent-claude--prepare-cleanup (buffer hold done resumed-id)
  "Wait for a safe prompt in BUFFER while HOLD remains current.
With RESUMED-ID, check the resumed conversation before calling DONE.
Otherwise resume it with settings limited to the cleanup process."
  (when (agent--before-exit-hold-p buffer hold)
    (with-current-buffer buffer
      (condition-case err
          (cond
           ((or (not (agent-claude--terminal-waiting-p buffer))
                (agent-send-refusal buffer)
                (agent-claude--has-background-tasks-p buffer)
                (not agent-claude--status-data))
            (run-at-time 0.5 nil #'agent-claude--prepare-cleanup
                         buffer hold done resumed-id))
           ((and resumed-id
                 (not (equal resumed-id (plist-get agent-claude--status-data
                                                   :session_id))))
            (funcall done "Claude resumed a different conversation" buffer))
           ((agent-claude--cleanup-settings-p) (funcall done nil buffer))
           (resumed-id
            (funcall done "Claude did not confirm medium effort and fast mode off"
                     buffer))
           (t (agent-claude--resume-for-cleanup buffer hold done)))
        (error
         (if (buffer-live-p buffer)
             (funcall done (error-message-string err) buffer)
           (display-warning 'agent (format "Claude cleanup failed: %s"
                                           (error-message-string err)))))))))

(defun agent-claude--resume-for-cleanup (buffer hold done)
  "Resume BUFFER with cleanup settings, keeping HOLD until DONE can run."
  (let* ((session (agent-session buffer))
         (account (agent-session-account session))
         (id (agent-claude--current-session-id))
         (model (plist-get (plist-get agent-claude--status-data :model) :id))
         (chain (copy-sequence agent--before-exit))
         (agent-inhibit-prompts t))
    (unless (and agent-claude-use-session-settings
                 (agent-claude--resumable-p id account))
      (user-error "Claude cleanup needs a resumable conversation and session settings"))
    (when (agent--before-exit-hold-p buffer hold)
      (let ((new (save-window-excursion
                   (agent--restart-session
                    buffer (lambda () account) nil
                    (list :model model :effort "medium"
                          :cleanup-settings (agent-claude--cleanup-settings-file))))))
        (agent--send-to-background new)
        (agent--before-exit-resumed new chain)
        (run-at-time 0.5 nil #'agent-claude--prepare-cleanup new hold done id)))))

(cl-defmethod agent-backend-session-settings ((_backend (eql 'claude-code)) buffer)
  "Return what Claude session BUFFER's settings can be changed to.
The plist is as the generic function describes it."
  (list :models (mapcar (lambda (model) (cons model (capitalize model)))
                        agent-claude-models)
        :model (agent-claude--offered-model buffer)
        :efforts agent-claude-effort-levels
        :note "The model, and any effort but max, also becomes the default \
for new sessions."
        :fast-note "On a subscription, fast mode is paid from usage credits. \
Turning it on mid-conversation bills the conversation so far again, at fast \
rates. On a model without it, it switches to Opus."))

(defun agent-claude--offered-model (buffer)
  "Return the one of `agent-claude-models' session BUFFER runs, or nil.
The status line reports a full name, such as \"claude-opus-5-5\", for a
model offered by its alias, \"opus\"."
  (when-let* ((id (with-current-buffer buffer
                    (plist-get (plist-get agent-claude--status-data :model)
                               :id))))
    (or (car (member id agent-claude-models))
        (seq-find (lambda (model)
                    (string-match-p (format "\\`claude-%s\\(?:-\\|\\'\\)"
                                            (regexp-quote model))
                                    id))
                  agent-claude-models))))

(cl-defmethod agent-backend-change-setting ((_backend (eql 'claude-code))
                                            buffer setting value)
  "Change SETTING of Claude session BUFFER to VALUE.
Submit the CLI's own command, which it runs at once, and refuse while
the screen shows a dialog or the input box holds text, which the command
would be typed into."
  (when-let* ((refusal (agent-send-refusal buffer)))
    (user-error "Not changed: %s" refusal))
  (agent-claude-submit-command
   (pcase setting
     ('model (concat "/model " value))
     ('effort (concat "/effort " value))
     ('fast (if value "/fast on" "/fast off")))
   buffer)
  (when (eq setting 'effort)
    (with-current-buffer buffer
      (setq agent-claude--pending-effort nil
            agent-claude--requested-effort
            (cons value (agent-claude-status-effort))))))

(defun agent-claude-status-cost ()
  "Return the total session cost in USD from the status data."
  (when-let* ((cost (plist-get agent-claude--status-data :cost)))
    (plist-get cost :total_cost_usd)))

(defun agent-claude-status-context-percent ()
  "Return the context window usage percentage from the status data."
  (when-let* ((ctx (plist-get agent-claude--status-data :context_window)))
    (plist-get ctx :used_percentage)))

(defun agent-claude-status-token-count ()
  "Return the total input token count from the status data."
  (when-let* ((ctx (plist-get agent-claude--status-data :context_window)))
    (plist-get ctx :total_input_tokens)))

(defun agent-claude-status-lines-added ()
  "Return the total lines added from the status data."
  (when-let* ((cost (plist-get agent-claude--status-data :cost)))
    (plist-get cost :total_lines_added)))

(defun agent-claude-status-lines-removed ()
  "Return the total lines removed from the status data."
  (when-let* ((cost (plist-get agent-claude--status-data :cost)))
    (plist-get cost :total_lines_removed)))

(defun agent-claude-status-duration-ms ()
  "Return the total session duration in milliseconds from the status data."
  (when-let* ((cost (plist-get agent-claude--status-data :cost)))
    (plist-get cost :total_duration_ms)))

(defun agent-claude-status-cache-read-tokens ()
  "Return the cache read input token count from the status data."
  (when-let* ((ctx (plist-get agent-claude--status-data :context_window))
              (usage (plist-get ctx :current_usage)))
    (plist-get usage :cache_read_input_tokens)))

(defun agent-claude-status-cache-total-tokens ()
  "Return the total input tokens for the current turn from the status data.
This is the sum of INPUT_TOKENS, CACHE_CREATION_INPUT_TOKENS, and
CACHE_READ_INPUT_TOKENS."
  (when-let* ((ctx (plist-get agent-claude--status-data :context_window))
              (usage (plist-get ctx :current_usage)))
    (let ((input (or (plist-get usage :input_tokens) 0))
          (creation (or (plist-get usage :cache_creation_input_tokens) 0))
          (read (or (plist-get usage :cache_read_input_tokens) 0)))
      (+ input creation read))))

;;;;; Usage accessors

(defun agent-claude--usage-for-buffer ()
  "Return the usage plist for the current buffer's account."
  (agent-usage-get 'claude-code (agent-claude--session-account)))

(defun agent-claude-status-session-usage ()
  "Return the 5-hour session utilization percentage."
  (plist-get (agent-claude--usage-for-buffer) :session-pct))

(defun agent-claude-status-weekly-usage ()
  "Return the 7-day weekly utilization percentage."
  (plist-get (agent-claude--usage-for-buffer) :weekly-pct))

(defun agent-claude-status-session-reset ()
  "Return the 5-hour session reset time as an ISO string."
  (agent-usage-iso-time
   (plist-get (agent-claude--usage-for-buffer) :session-reset)))

(defun agent-claude-status-weekly-reset ()
  "Return the 7-day weekly reset time as an ISO string."
  (agent-usage-iso-time
   (plist-get (agent-claude--usage-for-buffer) :weekly-reset)))

;;;;; Alert

(defun agent-claude-notify (title message &optional blocking buffer)
  "Notification function combining modeline pulse with optional alert.
TITLE is the notification title.  MESSAGE is the notification
body.  When `agent-alert-on-ready' is non-nil, dispatch to
the style configured in `agent-alert-style'.  BLOCKING and BUFFER,
the session buffer the notification concerns, are passed to
`agent-notify'."
  (agent-notify title message #'claude-code--pulse-modeline blocking buffer))

(defun agent-claude--payload-agent-id (json-str)
  "Return the `agent_id' in hook payload JSON-STR, or nil.
Claude Code adds the field only to hooks that fire inside a subagent."
  (when json-str
    (condition-case nil
        (let ((id (alist-get 'agent_id
                             (json-parse-string json-str :object-type 'alist))))
          (and (stringp id) (not (string-empty-p id)) id))
      (error nil))))

(defun agent-claude--notification-type (json-str)
  "Extract the notification type from JSON-STR.
Return a string like \"idle_prompt\" or \"permission_prompt\", or
nil if the type cannot be determined."
  (when json-str
    (condition-case nil
        (let ((parsed (json-parse-string json-str :object-type 'alist)))
          (or (alist-get 'notification_type parsed)
              (alist-get 'type parsed)))
      (error nil))))

(defun agent-claude--note-user-submission (&rest _)
  "Emit a `user-submit' session event for the current Claude buffer.
Installed as advice on claude-code.el's Return-key paths, which only
the user reaches; programmatic submissions go through
`claude-code--term-send-string' directly."
  (when (claude-code--buffer-p (current-buffer))
    (agent-session-event (current-buffer) 'user-submit)))

(defun agent-claude--note-submission (&rest _)
  "Emit a `submit' session event for the current Claude buffer.
Installed as advice on claude-code.el's send paths because that
package is third-party and exposes no submission hook.  Phase 7
moves the installation into a minor mode."
  (when (claude-code--buffer-p (current-buffer))
    (agent-session-event (current-buffer) 'submit)))

(defun agent-claude--handle-notification (message)
  "Handle a notification event from the Claude Code CLI.
MESSAGE is a plist with :type, :buffer-name, :json-data, and
:args.  Translates idle_prompt into a session event and fires OS
alerts for permission_prompt and elicitation_dialog notifications.

Permission and elicitation dialogs also mark the session as blocked on
the user.  Claude reaches them from inside a turn, with a tool call
still in flight, so nothing else reports them as waiting even though
they proceed only once the user answers.  Who raised the dialog, the
main thread or a subagent, is recorded in `agent-claude--blocking-agent'
so that only that thread's next tool hook ends the wait."
  (when (eq (plist-get message :type) 'notification)
    (when-let* ((buf (get-buffer (plist-get message :buffer-name)))
                ((not (agent-claude--other-process-hook-p
                       buf (car (plist-get message :args)))))
                ((not (agent-claude--foreign-hook-p
                       buf (plist-get message :json-data)))))
      (let ((name (agent--buffer-session-name buf))
            (label (agent-backend-label (agent-backend 'claude-code)))
            (ntype (agent-claude--notification-type
                    (plist-get message :json-data))))
        (pcase ntype
          ("idle_prompt"
           (agent-session-event buf 'idle-prompt))
          ("permission_prompt"
           (agent-claude--block-on-dialog buf (plist-get message :json-data))
           (agent-claude-notify
            (format "%s needs approval" label)
            (format "%s: permission request pending" name)
            'blocking buf))
          ("elicitation_dialog"
           (agent-claude--block-on-dialog buf (plist-get message :json-data))
           (agent-claude-notify
            (format "%s needs input" label)
            (format "%s: waiting for your input" name)
            'blocking buf))
          (_
           (agent-claude-notify
            label
            (format "%s: needs your attention" name)
            nil buf))))))
  nil)

(defconst agent-claude--turn-in-progress-regexp
  (concat "\\(?:^[^[:space:]] [[:alpha:]]+… (\\|esc to interrupt"
          "\\|esc to give additional instructions\\)")
  "Regexp matching what Claude Code renders while a turn is running.
The spinner line reads e.g. \"✢ Billowing… (4m 35s · ↓ 6.7k tokens)\":
a glyph, a verb ending in an ellipsis, and a parenthesised elapsed
time.  Once the turn ends it is rewritten to \"✻ Baked for 59s\", with
no ellipsis.  Older releases printed \"(esc to interrupt)\" instead, and
a session blocked on a background task shows \"(esc to give additional
instructions)\"; both also count as running.")

(defconst agent-claude--idle-prompt-regexp "^[❯>][ \u00a0]"
  "Regexp matching the start of Claude Code's input prompt line.
The prompt character is followed by a space that eat renders as a
no-break space.")

(defcustom agent-claude-terminal-idle-grace 2
  "Seconds a `busy' state must be old before the terminal can override it.
Right after a submission the CLI has not yet drawn its spinner, so
the screen briefly looks idle; the state machine wins during that
window."
  :type 'number
  :group 'agent-claude)

(defun agent-claude--terminal-waiting-p (&optional buffer)
  "Return non-nil when the terminal of Claude session BUFFER shows an idle prompt.
Registered as the backend's `:idle-p' and consulted only when the
before-exit chain arms or its watchdog fires, and by
`agent-claude--check-interrupt' after the user sends an escape.  The
screen redraw lags the Stop hook, so this probe must not gate ordinary
chain steps, and screen scraping is not reliable enough to drive the
switcher's display state on its own.
Claude Code publishes no idle signal that survives every failure: a
turn it accepts and then drops, for instance at the context limit,
fires no Stop hook, so `agent--session-state' stays `busy' forever.
The rendered screen is the one source that cannot go stale, so the
session is waiting when the tail shows the input prompt and no
running-turn spinner line.  A `busy' state younger than
`agent-claude-terminal-idle-grace' is trusted over the screen, since
the spinner takes a moment to appear after a submission."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (and (get-buffer-process buf)
             (not (and (eq agent--session-state 'busy)
                       agent--session-state-changed-at
                       (< (- (float-time) agent--session-state-changed-at)
                          agent-claude-terminal-idle-grace)))
             (save-excursion
               (goto-char (point-max))
               (let ((limit (max (point-min) (- (point-max) 4000))))
                 (and (re-search-backward agent-claude--idle-prompt-regexp
                                          limit t)
                      (not (re-search-backward
                            agent-claude--turn-in-progress-regexp
                            limit t))))))))))

(defconst agent-claude--remote-control-active-regexp
  "Remote Control active"
  "Regexp matching Claude's active Remote Control task UI.")

(defun agent-claude--has-background-tasks-p (&optional buffer)
  "Return non-nil when Claude session BUFFER has active background tasks.
Background work is a task Claude Code last reported running, read by
`agent-claude--background-tasks', or an active Remote Control task UI
on the screen, which Claude Code does not report.  The footer's task
counts are not consulted: its \"← N agents\" indicator counts agents
across every session on the machine."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (or (agent-claude--background-tasks buf)
          (with-current-buffer buf
            (save-excursion
              (goto-char (point-max))
              (re-search-backward
               agent-claude--remote-control-active-regexp
               (max (point-min) (- (point-max) 800)) t)))))))

;;;;; Session status reported by Claude Code

;; `claude agents --json' is Claude Code's supported way to read session
;; state from outside a session.  For each config directory it lists the
;; live interactive sessions with a `status' of busy, waiting or idle,
;; and busy includes background work left running after a turn ends.
;; That status decides how Claude sessions display: idle or waiting
;; shows the session waiting, and busy after the turn has ended shows
;; background work.  Hooks still mark when a turn starts and ends.
;;
;; Claude Code takes a moment to register a change: a query started the
;; instant a prompt is sent still reads idle.  So a session event, which
;; marks a turn boundary such as a prompt sent from Emacs or a stop,
;; makes every earlier result stale for that session and schedules a
;; query `agent-claude-status-settle-time' seconds later.  A result
;; counts as current for a session only when its query began at least
;; that long after the session's latest session event; until then the
;; session-event state machine decides.
;;
;; Other hook traffic, such as a subagent's tool calls, marks no turn
;; boundary.  It refreshes the result, no more often than
;; `agent-claude-agents-status-min-interval', without making it stale:
;; a teammate working under an idle lead would otherwise keep every
;; result stale for as long as it worked.  A display also queries again
;; when the result is older than `agent-claude-agents-status-max-age'.
;;
;; A session is shown as unknown, never guessed, while no result exists
;; for its config directory, when the latest query failed, or when a
;; current result does not list it.  Each result is compared with what
;; the hooks alone would show, and differences are logged.
;;
;; Collecting a result depends on a sentinel and a timer that each run
;; once, and either can be lost: on 2026-12-06 another package's nested
;; sentinels used up `max-lisp-eval-depth' just as two queries ended.
;; So an unfinished query blocks another for no longer than
;; `agent-claude-agents-query-timeout'; after that it is discarded and
;; replaced.  Sessions show as unknown once a requested result is that
;; late, however it was lost.

(defcustom agent-claude-agents-command '("claude" "agents" "--json")
  "Command that prints Claude Code's live sessions as JSON.
It runs once per config directory, with `CLAUDE_CONFIG_DIR' set."
  :type '(repeat string)
  :group 'agent)

(defcustom agent-claude-agents-status-max-age 30
  "Seconds after which displaying a session queries its status again."
  :type 'number
  :group 'agent)

(defcustom agent-claude-status-settle-time 2
  "Seconds Claude Code is given to register a session event.
A status read sooner after a session's latest event is not trusted."
  :type 'number
  :group 'agent)

(defcustom agent-claude-agents-status-min-interval 5
  "Least seconds between status queries that hook traffic starts."
  :type 'number
  :group 'agent)

(defcustom agent-claude-agents-query-timeout 30
  "Seconds a status query may take before it is discarded and replaced.
A session is also shown as unknown once a result has been awaited this
long.  Keep it well above the time `agent-claude-agents-command' takes."
  :type 'number
  :group 'agent)

(defvar agent-claude--agents-timers (make-hash-table :test #'equal)
  "Timer of the query scheduled for each config directory.")

(defvar agent-claude--agents-status (make-hash-table :test #'equal)
  "Latest `claude agents' result for each Claude config directory.
Each value is a plist: `:started' is the `float-time' at which the query
began, and either `:sessions' is a hash table from session id to a plist
with `:status' and `:waiting-for', or `:error' describes the failure.")

(defvar agent-claude--agents-queries (make-hash-table :test #'equal)
  "Unfinished `claude agents' process for each config directory.
A process stays here after it exits, until its result is collected or it
is discarded as overdue.")

(defvar agent-claude--agents-rerun (make-hash-table :test #'equal)
  "Config directories that need another query once theirs finishes.")

(defvar agent-claude--agents-awaited (make-hash-table :test #'equal)
  "When each config directory's unanswered status request was made.
The `float-time' of the first query asked for since the last result was
stored.  A discarded query leaves it in place, since it answered nothing.")

(defvar-local agent-claude--status-event-at 0
  "The `float-time' of this session's latest session event.")

(defvar-local agent-claude--status-disagreement nil
  "The latest logged difference between reported and inferred state.
A cons of the reported and the inferred display state, or nil.")

(defun agent-claude--reported-waiting-p (buffer)
  "Return non-nil when Claude Code reports session BUFFER idle or waiting.
Only a result current for BUFFER counts, so a turn that has just started
is not shown waiting on the strength of an earlier reading."
  (when-let* ((reported (agent-claude--reported-status buffer)))
    (and (plist-get reported :current)
         (member (plist-get reported :status) '("idle" "waiting")))))

(defun agent-claude--reported-idle-p (buffer)
  "Return non-nil when Claude Code reports session BUFFER idle.
Registered as the backend's `:reported-idle-p'.  Unlike
`agent-claude--reported-waiting-p', a session reported waiting does not
count: it is blocked on the user mid-turn, as at a permission dialog,
so its skill has not finished.  Only a result current for BUFFER counts."
  (when-let* ((reported (agent-claude--reported-status buffer)))
    (and (plist-get reported :current)
         (equal (plist-get reported :status) "idle"))))

(defun agent-claude--reported-background-p (buffer)
  "Return non-nil when Claude Code reports session BUFFER busy.
Asked only once BUFFER's turn has ended, so busy means background work
is still running.  Only a result current for BUFFER counts."
  (when-let* ((reported (agent-claude--reported-status buffer)))
    (and (plist-get reported :current)
         (equal (plist-get reported :status) "busy"))))

(defun agent-claude--status-unknown-p (buffer)
  "Return non-nil when Claude Code's status of BUFFER cannot be read.
That is when no result exists yet for BUFFER's config directory, when
the latest query failed, when a requested result is overdue, or when a
result current for BUFFER does not list its session."
  (when-let* ((entry (agent-claude--agents-entry buffer)))
    (or (eq entry 'none)
        (plist-get entry :error)
        (agent-claude--agents-result-overdue-p
         (agent-claude--session-config-dir buffer))
        (let ((reported (agent-claude--reported-status buffer)))
          (and (null reported)
               (agent-claude--current-for-p entry buffer))))))

(defun agent-claude--reported-status (buffer)
  "Return Claude Code's reported status of session BUFFER, or nil.
The result is a plist with `:status', such as \"busy\", and
`:current', non-nil when the query began after BUFFER's latest hook
event.  Nil means no result lists BUFFER's session."
  (let ((entry (agent-claude--agents-entry buffer))
        (id (agent-claude--session-id buffer)))
    (when-let* (((consp entry))
                (sessions (plist-get entry :sessions))
                (session (gethash id sessions)))
      (list :status (plist-get session :status)
            :current (agent-claude--current-for-p entry buffer)))))

(defun agent-claude--current-for-p (entry buffer)
  "Return non-nil when result ENTRY is current for session BUFFER.
Its query must have begun `agent-claude-status-settle-time' seconds or
more after BUFFER's latest session event."
  (>= (plist-get entry :started)
      (+ (buffer-local-value 'agent-claude--status-event-at buffer)
         agent-claude-status-settle-time)))

(defun agent-claude--agents-entry (buffer)
  "Return the latest `claude agents' result for session BUFFER.
Return `none' when there is none yet, and nil when BUFFER has no session
id to look up.  Start a query when the result is missing or older than
`agent-claude-agents-status-max-age' and none is pending."
  (when-let* (((agent-claude--session-id buffer))
              (dir (agent-claude--session-config-dir buffer)))
    (let ((entry (gethash dir agent-claude--agents-status)))
      (when (and (or (null entry)
                     (> (- (float-time) (plist-get entry :started))
                        agent-claude-agents-status-max-age))
                 (not (agent-claude--agents-query-pending-p dir)))
        (agent-claude--query-agents-status dir))
      (or entry 'none))))

(defun agent-claude--session-id (buffer)
  "Return the Claude session id of BUFFER, or nil when not yet known."
  (when-let* ((session (agent-session buffer)))
    (agent-session-id session)))

(defvar-local agent-claude--searched-transcript nil
  "Cons of a session id and the transcript file a search found for it.")

(defun agent-claude--interrupt (buffer)
  "Interrupt the running turn of Claude session BUFFER, as escape would."
  (with-current-buffer buffer
    (claude-code-send-escape)))

(defconst agent-claude--input-screen-lines 300
  "Lines of a Claude session's screen read to find its input box.")

(defun agent-claude--input-state (buffer)
  "Return what text sent to Claude session BUFFER now would reach, or nil.
Nil when BUFFER is not a Claude session.  Otherwise the plist that
`agent-session-input-state-functions' documents, read from the last
`agent-claude--input-screen-lines' lines of its screen by
`agent-claude-cli-screen-state'."
  (when (eq (agent--detect-backend buffer) 'claude-code)
    (let ((state (agent-claude-cli-screen-state
                  (agent-screen-tail buffer agent-claude--input-screen-lines))))
      (list :box (plist-get state :box)
            :input (plist-get state :input)
            :dialog (plist-get state :dialog)))))

(add-hook 'agent-session-input-state-functions #'agent-claude--input-state)

(defconst agent-claude--stash-wait 2
  "Seconds to wait for Claude Code to empty its input box when stashing.")

(defvar-local agent-claude--draft-aside nil
  "Text last set aside from this session's input box, until a submit takes it.")

(defun agent-claude--set-draft-aside (buffer)
  "Stash the text in Claude session BUFFER's input box.
Return nil when BUFFER is not a Claude session, t once the box is empty,
or why it could not be emptied.  Claude Code's stash key, C-s, keeps the
draft whole, pasted text and images included, and Claude Code puts it
back in the box as soon as the next prompt is submitted.  The stash
holds one draft, and a second would replace it, so refuse while the
screen says one is there."
  (when (eq (agent--detect-backend buffer) 'claude-code)
    (if (agent-claude--draft-stashed-p buffer)
        "input box holds unsent text, and another draft is already stashed"
      (let ((draft (plist-get (agent-claude--input-state buffer) :input)))
        (with-current-buffer buffer
          (claude-code--term-send-string claude-code-terminal-backend "\C-s"))
        (if (not (agent-claude--wait-for-empty-box buffer))
            "the unsent text in the input box could not be set aside"
          (with-current-buffer buffer
            (setq agent-claude--draft-aside draft))
          t)))))

(defun agent-claude--draft-stashed-p (buffer)
  "Return non-nil when Claude session BUFFER's screen says a draft is stashed.
The notice is in the line just above the input box, which is
right-aligned and may hold other hints, separated by dots."
  (agent-claude-cli-screen-draft-stashed-p
   (agent-screen-tail buffer agent-claude--input-screen-lines)))

(defun agent-claude--wait-for-empty-box (buffer)
  "Wait until Claude session BUFFER's input box is empty.
Return non-nil when it is within `agent-claude--stash-wait' seconds."
  (let ((deadline (+ (float-time) agent-claude--stash-wait))
        empty)
    (while (and (not (setq empty (agent-claude--box-empty-p buffer)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    empty))

(defun agent-claude--box-empty-p (buffer)
  "Return non-nil when Claude session BUFFER shows an input box with no text."
  (let ((state (agent-claude--input-state buffer)))
    (and (plist-get state :box) (not (plist-get state :input)))))

(defun agent-claude--take-draft-aside (buffer)
  "Return the text set aside from BUFFER's input box, and forget it."
  (with-current-buffer buffer
    (prog1 agent-claude--draft-aside
      (setq agent-claude--draft-aside nil))))

(add-hook 'agent-session-draft-aside-functions #'agent-claude--set-draft-aside)

(defun agent-claude--session-history (buffer bytes &optional before after)
  "Return past conversation of Claude session BUFFER, or nil if it has none.
BYTES, BEFORE and AFTER are as in `agent-claude-cli-transcript-history',
and the plist returned has `:session' as well, the session id, so a
reader can tell when the session moved to another transcript.  A running
session that lost its status link, so that its id and transcript cannot
be known, gets a plist with only `:lost', the reason."
  (if-let* ((file (agent-claude--session-transcript buffer)))
      (append (list :session (file-name-base file))
              (agent-claude-cli-transcript-history file bytes before after))
    (when (agent-claude--status-link-lost-p buffer)
      (list :lost (concat "Emacs lost this session's link to its status line, "
                          "so its conversation cannot be found.  Resume the "
                          "conversation in a new session to see it here.")))))

(defun agent-claude--status-link-lost-p (buffer)
  "Return non-nil when running Claude session BUFFER has no status link.
Such a session has neither a session id nor the UUID that keys its
status line, so nothing will ever tell Emacs its id.  A session that has
the UUID is only waiting for its first status poll."
  (and (not (agent-claude--session-id buffer))
       (not (buffer-local-value 'agent-claude--status-uuid buffer))
       (process-live-p (get-buffer-process buffer))))

(defun agent-claude--session-transcript (buffer)
  "Return the transcript file of Claude session BUFFER, or nil.
The file is derived only from the session's own id, directory and
account.  An id that could not name a file is refused, so nothing a
session id holds can lead outside the account's projects directory."
  (when-let* ((session (agent-session buffer))
              (id (agent-session-id session))
              ((string-match-p "\\`[A-Za-z0-9_-]+\\'" id)))
    (let* ((projects (expand-file-name
                      "projects/" (agent-claude--session-config-dir buffer)))
           (directory (agent-session-directory session))
           (expected (and (stringp directory)
                          (expand-file-name
                           (concat (agent-claude-cli-encode-project-cwd directory)
                                   "/" id ".jsonl")
                           projects))))
      (if (and expected (file-exists-p expected))
          expected
        (agent-claude--searched-transcript buffer id projects)))))

(defun agent-claude--resumable-p (session-id account)
  "Return non-nil when SESSION-ID has a transcript under ACCOUNT.
ACCOUNT is the account the session would be resumed under, or nil for
the default configuration.  The CLI writes a transcript only once a
session gets its first message, and resuming an id without one fails."
  (agent-claude-cli--session-file
   session-id
   (expand-file-name "projects/"
                     (or (agent-claude--account-config-dir account)
                         (expand-file-name "~/.claude/")))))

(defun agent-claude--searched-transcript (buffer id projects)
  "Return the transcript of session ID found by searching PROJECTS, or nil.
The search lists every project, and the phone page asks on every poll,
so BUFFER remembers what it found."
  (with-current-buffer buffer
    (let ((known agent-claude--searched-transcript))
      (if (and (equal (car known) id) (file-exists-p (cdr known)))
          (cdr known)
        (when-let* ((file (agent-claude-cli--session-file id projects)))
          (setq agent-claude--searched-transcript (cons id file))
          file)))))

(defun agent-claude--session-config-dir (buffer)
  "Return the Claude config directory session BUFFER runs under."
  (file-name-as-directory
   (or (when-let* ((session (agent-session buffer)))
         (agent-claude--account-config-dir (agent-session-account session)))
       (expand-file-name "~/.claude/"))))

(defun agent-claude--query-agents-status (dir)
  "Start a background `claude agents' query for config directory DIR.
When one is pending, run another as soon as it finishes.  Discard one
that is overdue.  When the query cannot start, store the failure as its
result."
  (unless (agent-claude--agents-query-pending-p dir)
    (agent-claude--discard-agents-query dir))
  (unless (gethash dir agent-claude--agents-awaited)
    (puthash dir (float-time) agent-claude--agents-awaited))
  (if (gethash dir agent-claude--agents-queries)
      (puthash dir t agent-claude--agents-rerun)
    (let* ((started (float-time))
           (default-directory (expand-file-name "~/"))
           (process-environment
            (cons (concat "CLAUDE_CONFIG_DIR=" (directory-file-name dir))
                  process-environment))
           (stdout (generate-new-buffer " *claude-agents*" t))
           (stderr (generate-new-buffer " *claude-agents-stderr*" t)))
      (condition-case err
          (let ((process (agent-claude--start-agents-query
                          dir started stdout stderr)))
            (process-put process :stderr stderr)
            (process-put process :started started)
            (puthash dir process agent-claude--agents-queries))
        (error
         (mapc #'kill-buffer (list stdout stderr))
         (agent-claude--store-agents-result
          dir (list :started started :error (error-message-string err))))))))

(defun agent-claude--agents-query-pending-p (dir)
  "Return non-nil while config DIR has an unfinished query that is not overdue.
A query without a recorded start counts as overdue."
  (when-let* ((process (gethash dir agent-claude--agents-queries)))
    (< (- (float-time) (or (process-get process :started) 0))
       agent-claude-agents-query-timeout)))

(defun agent-claude--agents-result-overdue-p (dir)
  "Return non-nil when a status result requested for config DIR is overdue."
  (when-let* ((since (gethash dir agent-claude--agents-awaited)))
    (> (- (float-time) since) agent-claude-agents-query-timeout)))

(defun agent-claude--discard-agents-query (dir)
  "Forget the unfinished query of config directory DIR, if there is one.
Its buffers are released from a timer: killing them runs other
processes' sentinels, and a display may be what asked for the query."
  (when-let* ((process (gethash dir agent-claude--agents-queries)))
    (remhash dir agent-claude--agents-queries)
    (remhash dir agent-claude--agents-rerun)
    (run-at-time 0 nil #'agent-claude--release-agents-query process)
    (let ((inhibit-message t))
      (message "agent: discarded a status query for %s that %s" dir
               (if (process-live-p process)
                   "did not finish in time"
                 "exited without its result being collected")))))

(defun agent-claude--release-agents-query (process)
  "Kill the buffers of the status query PROCESS, and PROCESS with them."
  (let ((kill-buffer-query-functions nil))
    (dolist (buffer (list (process-buffer process)
                          (process-get process :stderr)))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun agent-claude--start-agents-query (dir started stdout stderr)
  "Start and return the `claude agents' process for config directory DIR.
STARTED is when the query began.  The process writes to buffers STDOUT
and STDERR.  Its sentinel only schedules the result's handling: handling
kills buffers, which runs other processes' sentinels, and inside a
sentinel those would nest without bound."
  (make-process
   :name "claude-agents"
   :buffer stdout
   :command agent-claude-agents-command
   :connection-type 'pipe
   :noquery t
   :stderr stderr
   :sentinel (lambda (process _event)
               (unless (process-live-p process)
                 (run-at-time 0 nil #'agent-claude--finish-agents-query
                              process dir started)))))

(defun agent-claude--finish-agents-query (process dir started)
  "Store the result of the finished `claude agents' PROCESS for config DIR.
STARTED is when the query began.  Release the query's buffers and run a
queued query.  Do nothing for a query already discarded, whose place
another may have taken."
  (when (eq process (gethash dir agent-claude--agents-queries))
    (remhash dir agent-claude--agents-queries)
    (unwind-protect
        (agent-claude--store-agents-result
         dir (agent-claude--agents-query-result process started))
      (agent-claude--release-agents-query process))
    (when (gethash dir agent-claude--agents-rerun)
      (remhash dir agent-claude--agents-rerun)
      (agent-claude--query-agents-status dir))))

(defun agent-claude--store-agents-result (dir result)
  "Store RESULT as the latest `claude agents' result for config DIR.
Warn when it is a new error, and log disagreements with the hooks."
  (let ((previous (gethash dir agent-claude--agents-status)))
    (puthash dir result agent-claude--agents-status)
    (remhash dir agent-claude--agents-awaited)
    (when (and (plist-get result :error)
               (not (equal (plist-get result :error)
                           (plist-get previous :error))))
      (display-warning
       'agent-claude
       (format "Cannot read Claude Code's session status for %s: %s"
               dir (plist-get result :error))))
    (agent-claude--log-status-disagreements dir)
    (force-mode-line-update t)))

(defun agent-claude--agents-query-result (process started)
  "Return the result plist of the finished `claude agents' PROCESS.
STARTED is when the query began."
  (condition-case err
      (if (and (eq (process-status process) 'exit)
               (zerop (process-exit-status process)))
          (list :started started
                :sessions (agent-claude--parse-agents-json
                           (with-current-buffer (process-buffer process)
                             (buffer-string))))
        (list :started started
              :error (format "%s exited with status %s"
                             (string-join agent-claude-agents-command " ")
                             (process-exit-status process))))
    (error (list :started started :error (error-message-string err)))))

(defun agent-claude--parse-agents-json (json)
  "Return a table from session id to status parsed from JSON.
JSON is the output of `claude agents --json'.  Only interactive sessions
are kept, each as a plist with `:status' and `:waiting-for'."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (session (json-parse-string json :object-type 'plist
                                        :array-type 'list
                                        :null-object nil
                                        :false-object nil))
      (when (and (equal (plist-get session :kind) "interactive")
                 (stringp (plist-get session :sessionId)))
        (puthash (plist-get session :sessionId)
                 (list :status (plist-get session :status)
                       :waiting-for (plist-get session :waitingFor))
                 table)))
    table))

(defun agent-claude--refresh-status-on-event (message)
  "Refresh Claude Code's status for the session that sent hook MESSAGE.
Hook traffic marks no turn boundary, so it leaves the current result
current and only asks for a newer one, unless a query is scheduled or
pending or the last began under
`agent-claude-agents-status-min-interval' seconds ago.  Return nil so
the remaining `claude-code-event-hook' functions run."
  (when-let* ((buffer (get-buffer (plist-get message :buffer-name)))
              (dir (agent-claude--session-config-dir buffer)))
    (let ((entry (gethash dir agent-claude--agents-status)))
      (unless (or (memq (gethash dir agent-claude--agents-timers) timer-list)
                  (agent-claude--agents-query-pending-p dir)
                  (and entry
                       (< (- (float-time) (plist-get entry :started))
                          agent-claude-agents-status-min-interval)))
        (agent-claude--query-agents-status dir))))
  nil)

(defun agent-claude--refresh-status-on-session-event (buffer _event)
  "Make Claude BUFFER's status stale and schedule a query after a session event.
A session event marks a turn boundary.  One of them, a prompt sent from
Emacs, reaches Emacs through no hook: the state hook drops activity
events while the state file already reads busy.  Without this, the idle
reading from the previous turn would show a working session as waiting."
  (when (claude-code--buffer-p buffer)
    (with-current-buffer buffer
      (setq agent-claude--status-event-at (float-time)))
    (agent-claude--schedule-agents-query
     (agent-claude--session-config-dir buffer))))

(add-hook 'agent-session-event-functions
          #'agent-claude--refresh-status-on-session-event)

(defun agent-claude--schedule-agents-query (dir)
  "Query config directory DIR once Claude Code has registered an event.
The query starts just after `agent-claude-status-settle-time' seconds,
so its result is current for the session whose event scheduled it.  A
query already scheduled for DIR is replaced, since it would start too
soon after this event."
  (when-let* ((timer (gethash dir agent-claude--agents-timers)))
    (cancel-timer timer))
  (puthash dir
           (run-at-time (+ agent-claude-status-settle-time 0.1) nil
                        #'agent-claude--run-scheduled-agents-query dir)
           agent-claude--agents-timers))

(defun agent-claude--run-scheduled-agents-query (dir)
  "Start the query scheduled for config directory DIR."
  (remhash dir agent-claude--agents-timers)
  (agent-claude--query-agents-status dir))

(defun agent-claude--log-status-disagreements (dir)
  "Log each session of config DIR shown differently than hooks would show it.
A message names the session, the state shown from Claude Code's report
and the state the hooks alone would give.  It is logged once each time
the difference changes, to the *Messages* buffer only: it is a
diagnostic, not something the user acts on."
  (dolist (buffer (claude-code--find-all-claude-buffers))
    (when (equal (agent-claude--session-config-dir buffer) dir)
      (let* ((shown (agent-session-display-state buffer 'claude-code))
             (inferred (agent-claude--inferred-display-state buffer))
             (difference (unless (eq shown inferred) (cons shown inferred))))
        (unless (equal difference
                       (buffer-local-value 'agent-claude--status-disagreement
                                           buffer))
          (with-current-buffer buffer
            (setq agent-claude--status-disagreement difference))
          (when difference
            (let ((inhibit-message t))
              (message "agent: %s: Claude Code reports %s, hooks alone say %s"
                       (buffer-name buffer) shown inferred))))))))

(defun agent-claude--inferred-display-state (buffer)
  "Return the display state the hooks alone would give session BUFFER."
  (pcase (buffer-local-value 'agent--session-state buffer)
    ('awaiting-input (if (agent-claude--has-background-tasks-p buffer)
                         'background-waiting
                       'waiting))
    ('unknown 'unknown)
    (_ 'busy)))

;;;;; Background tasks from hooks

;; Claude Code's Stop and SubagentStop hook payloads carry a
;; `background_tasks' list: every shell, Monitor, background agent, and
;; agent-team teammate of the session, including those started by
;; subagents, with its `type' and `status'.  A payload without the field
;; is reported as a warning rather than read as no tasks.
;; `record-background-tasks.sh' writes each payload to the session's
;; tasks file.  A task that ends while the session waits wakes Claude
;; with a task notification, so the turn that follows ends with a fresh
;; list.
;;
;; A teammate is the exception: the list reports it running until it is
;; shut down, including while it sits idle waiting for a message.  The
;; script therefore also keeps one file per working subagent or teammate
;; in the session's agents directory, from SubagentStart, which fires
;; each time a teammate takes a message, to SubagentStop or
;; TeammateIdle.  Teammate tasks count only while one is there.  The
;; list does not say which teammate a task is, so while any one works,
;; every teammate task counts.

(defvar-local agent-claude--background-tasks-cache nil
  "Running tasks last read from this session's tasks file.
A cons of the file's modification time and the list of tasks, each a
cons of its id and type, or nil when the file has not been read.")

(defun agent-claude--background-tasks (buffer)
  "Return the ids of the background tasks running in Claude session BUFFER.
Read them from the tasks file `record-background-tasks.sh' writes,
re-parsing it only when it has changed since the previous read.
Teammate tasks are left out unless a subagent or teammate is working,
since an idle teammate is reported running too."
  (when-let* ((file (agent-claude--tasks-file buffer))
              (mtime (file-attribute-modification-time
                      (file-attributes file))))
    (let ((tasks (with-current-buffer buffer
                   (unless (equal (car agent-claude--background-tasks-cache)
                                  mtime)
                     (setq agent-claude--background-tasks-cache
                           (cons mtime (agent-claude--read-tasks-file file))))
                   (cdr agent-claude--background-tasks-cache)))
          (agents-working (agent-claude--agents-working-p buffer)))
      (delq nil (mapcar (lambda (task)
                          (and (or agents-working
                                   (not (equal (cdr task) "teammate")))
                               (car task)))
                        tasks)))))

(defun agent-claude--agents-file (buffer)
  "Return the directory listing BUFFER's working agents, or nil.
`record-background-tasks.sh' keeps one file in it per subagent or
teammate that has started and not yet stopped or gone idle.  Keyed
like `agent-claude--tasks-file'."
  (when-let* ((uuid (buffer-local-value 'agent-claude--status-uuid buffer)))
    (expand-file-name (concat (secure-hash 'sha256 uuid) ".agents")
                      agent-claude-status-directory)))

(defun agent-claude--agents-working-p (buffer)
  "Return non-nil when a subagent or teammate of BUFFER is working."
  (when-let* ((dir (agent-claude--agents-file buffer)))
    (and (file-directory-p dir)
         (directory-files dir nil directory-files-no-dot-files-regexp t 1))))

(defun agent-claude--tasks-file (buffer)
  "Return the file holding BUFFER's last reported background tasks, or nil.
The file is keyed like the status file, by the per-process UUID, so a
restarted session never reads a dead process's tasks.  Sessions without
the UUID have no tasks file."
  (when-let* ((uuid (buffer-local-value 'agent-claude--status-uuid buffer)))
    (expand-file-name (concat (secure-hash 'sha256 uuid) ".tasks.json")
                      agent-claude-status-directory)))

(defun agent-claude--activity-directory (buffer)
  "Return the directory where `record-activity.sh' records BUFFER's activity.
The directory is keyed like the status file, by the per-process UUID.
Sessions without the UUID have none."
  (when-let* ((uuid (buffer-local-value 'agent-claude--status-uuid buffer)))
    (expand-file-name (concat (secure-hash 'sha256 uuid) ".activity")
                      agent-claude-status-directory)))

(defun agent-claude--derived-status (buffer)
  "Return what Claude session BUFFER is doing, as a cons of time and text.
Read the activity `record-activity.sh' recorded, keeping only the newest
file of each kind.  The to-do item in progress wins when it belongs to
the present busy spell; otherwise the latest tool call.  Return nil for
other buffers and when nothing is recorded."
  (when-let* (((claude-code--buffer-p buffer))
              (dir (agent-claude--activity-directory buffer))
              ((file-directory-p dir)))
    (let* ((latest (agent-claude--latest-activity dir))
           (todo (alist-get "todo" latest nil nil #'equal))
           (action (alist-get "action" latest nil nil #'equal))
           (since (buffer-local-value 'agent--session-state-changed-at buffer)))
      (if (and todo
               (not (string-empty-p (cdr todo)))
               (or (null since) (>= (car todo) since)))
          todo
        action))))

(defun agent-claude--latest-activity (dir)
  "Return the newest activity of each kind in DIR, deleting older files.
The result is an alist from kind, \"todo\" or \"action\", to a cons of
the activity's time and its text.  Interrupted writes left behind for
over a minute are deleted too."
  (let (latest)
    (dolist (file (directory-files dir t "\\`[0-9.]+\\.\\(?:todo\\|action\\)\\'"))
      (let* ((name (file-name-nondirectory file))
             (kind (file-name-extension name))
             (time (string-to-number (file-name-sans-extension name)))
             (best (assoc kind latest)))
        (if (and best (>= (cadr best) time))
            (agent-claude--delete-activity-file file)
          (when best (agent-claude--delete-activity-file (cddr best)))
          (setq latest (cons (cons kind (cons time file))
                             (assoc-delete-all kind latest))))))
    (dolist (file (directory-files dir t "\\`\\.write\\."))
      (when (> (float-time (time-since (file-attribute-modification-time
                                        (file-attributes file))))
               60)
        (agent-claude--delete-activity-file file)))
    (mapcar (lambda (entry)
              (cons (car entry)
                    (cons (cadr entry)
                          (agent-claude--read-activity-text (cddr entry)))))
            latest)))

(defun agent-claude--read-activity-text (file)
  "Return the text recorded in activity FILE, or an empty string."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        (string-trim (buffer-string)))
    (file-missing "")))

(defun agent-claude--delete-activity-file (file)
  "Delete activity FILE, ignoring one another process already removed."
  (condition-case nil
      (delete-file file)
    (file-missing nil)))

(defun agent-claude--read-tasks-file (file)
  "Return the running tasks in the hook payload stored in FILE.
See `agent-claude--running-tasks'.  Warn and return nil when FILE
cannot be parsed or lacks the `background_tasks' field."
  (condition-case err
      (agent-claude--running-tasks
       (json-parse-string (with-temp-buffer
                            (insert-file-contents file)
                            (buffer-string))
                          :object-type 'plist :array-type 'list
                          :null-object nil :false-object nil))
    (error
     (display-warning
      'agent-claude
      (format "Cannot read Claude background tasks from %s: %s"
              file (error-message-string err)))
     nil)))

(defun agent-claude--running-tasks (payload)
  "Return the background tasks hook PAYLOAD reports running.
Each is a cons of the task's id and type.  A SubagentStop payload
lists the stopping subagent itself as running, so it is left out, as
is a passive watch (see `agent-claude--passive-watch-p').  Signal an
error when PAYLOAD lacks the `background_tasks' field."
  (unless (plist-member payload :background_tasks)
    (error "Hook payload has no background_tasks field"))
  (let ((self (and (equal (plist-get payload :hook_event_name) "SubagentStop")
                   (plist-get payload :agent_id))))
    (delq nil
          (mapcar (lambda (task)
                    (let ((id (plist-get task :id)))
                      (and (equal (plist-get task :status) "running")
                           (not (equal id self))
                           (not (agent-claude--passive-watch-p task))
                           (cons id (plist-get task :type)))))
                  (plist-get payload :background_tasks)))))

(defconst agent-claude--passive-watch-regexp
  "\\`live updates for artifact .*(auto-armed on publish)\\'"
  "Regexp matching the description of a Monitor Claude Code arms itself.
Publishing an artifact makes Claude Code start a Monitor that watches
the artifact for comments for as long as the session lasts.")

(defun agent-claude--passive-watch-p (task)
  "Return non-nil when TASK is a watch Claude Code armed by itself.
TASK is one entry of a hook payload's `background_tasks'.  Such a watch
is not work the session is waiting on: it runs until the session ends,
so counting it would show a finished session as busy."
  (and (equal (plist-get task :type) "monitor")
       (not (plist-get task :command))
       (stringp (plist-get task :description))
       (string-match-p agent-claude--passive-watch-regexp
                       (plist-get task :description))))

(defvar-local agent-claude--blocking-agent nil
  "Who raised the dialog this session is blocked on, or nil.
The `agent_id' of the subagent whose permission or input dialog is
pending, or `main' for the main thread.  Cleared whenever the session
state changes, since the dialog has then been answered or abandoned.")

(defun agent-claude--block-on-dialog (buffer json-data)
  "Mark BUFFER blocked on the dialog whose Notification payload is JSON-DATA.
Record which thread raised it in `agent-claude--blocking-agent'."
  (agent-session-event buffer 'blocked)
  (with-current-buffer buffer
    (setq agent-claude--blocking-agent
          (or (agent-claude--payload-agent-id json-data) 'main))))

(defun agent-claude--clear-blocking-agent (buffer _state)
  "Forget BUFFER's pending dialog when its session state changes."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq agent-claude--blocking-agent nil))))

(add-hook 'agent-session-state-change-functions
          #'agent-claude--clear-blocking-agent)

(defun agent-claude--handle-session-state (message)
  "Handle a turn-state event from the Claude Code CLI.
MESSAGE is a plist with :type, :buffer-name, :json-data, and :args.

The `notify-emacs-state.sh' hook wrapper forwards Claude Code's
prompt, tool, and subagent hooks as `activity', which marks the session
busy whoever started the turn: the user, remote control, or a resumed
background task.  Tool hooks also return a session to busy once the
user answers a permission dialog.  An event sent before the session
last started waiting is stale and ignored; see
`agent-claude--stale-hook-event-p'.  So is a subagent's event while the
session waits for anything but that subagent's dialog; see
`agent-claude--subagent-hook-event-p'."
  (when-let* ((event (memq (plist-get message :type) '(activity blocked)))
              (buf (get-buffer (plist-get message :buffer-name)))
              ((not (agent-claude--other-process-hook-p
                     buf (nth 2 (plist-get message :args)))))
              ((not (agent-claude--stale-hook-event-p buf message)))
              ((not (agent-claude--subagent-hook-event-p buf message))))
    (let ((was-busy (eq (buffer-local-value 'agent--session-state buf) 'busy)))
      (agent-session-event buf (car event))
      (unless was-busy
        (agent-claude--record-busy-sent-at buf message))))
  nil)

(defvar-local agent-claude--busy-sent-at nil
  "Send time of the hook event that began the current busy period.
A cons of the `agent--session-state-changed-at' value of that period
and the event's send time, so a value left from an earlier period is
recognizably stale.  Nil when no hook event began a busy period.")

(defun agent-claude--record-busy-sent-at (buffer message)
  "Record the send time of MESSAGE, which has just made BUFFER busy."
  (with-current-buffer buffer
    (when-let* (((eq agent--session-state 'busy))
                (sent (car (plist-get message :args)))
                ((stringp sent)))
      (setq agent-claude--busy-sent-at
            (cons agent--session-state-changed-at
                  (string-to-number sent))))))

(defun agent-claude--subagent-hook-event-p (buffer message)
  "Return non-nil when hook MESSAGE is a subagent's and cannot end BUFFER's wait.
The second of MESSAGE's :args, when non-empty, is the `agent_id' of the
subagent the hook fired in.  A background subagent keeps calling tools
after the main turn ends or while the main thread waits at a dialog, so
its hooks say nothing about whether the session needs the user.  Only
the subagent whose dialog the session is blocked on resumes it."
  (when-let* ((agent (cadr (plist-get message :args)))
              ((not (string-empty-p agent))))
    (and (eq (buffer-local-value 'agent--session-state buffer) 'awaiting-input)
         (not (equal agent (buffer-local-value 'agent-claude--blocking-agent
                                               buffer))))))

(defun agent-claude--stale-hook-event-p (buffer message)
  "Return non-nil when hook MESSAGE was sent before BUFFER last began waiting.
The first of MESSAGE's :args, when present, is the send time as a
`float-time' string.  Hook wrappers deliver events in the background,
so the tool hook that closes a turn can reach Emacs after the turn's
stop event; applying it then would strand the session as busy."
  (when-let* ((sent (car (plist-get message :args)))
              ((stringp sent))
              (waiting (buffer-local-value
                        'agent--session-last-waiting-event-at buffer)))
    (< (string-to-number sent) waiting)))

(defun agent-claude--handle-stop (message)
  "Handle a stop event from the Claude Code CLI.
MESSAGE is a plist with :type, :buffer-name, :json-data, and
:args.  Translates the event into a `stop' session event."
  (when (eq (plist-get message :type) 'stop)
    (when-let* ((buf (get-buffer (plist-get message :buffer-name)))
                ((not (agent-claude--other-process-hook-p
                       buf (nth 2 (plist-get message :args)))))
                ((not (agent-claude--foreign-hook-p
                       buf (plist-get message :json-data))))
                ((not (agent-claude--stale-stop-p buf message))))
      (agent-session-event buf 'stop)))
  nil)

(defun agent-claude--other-process-hook-p (buffer uuid)
  "Return non-nil when a hook event reporting as UUID is not from BUFFER's process.
UUID is the status UUID the hook script reported as, or nil or empty
when it had none.  The script names BUFFER by the name its process was
started under, and a session that replaces another takes its buffer
name, so an event from a process outliving the replaced session, as one
running in Claude Code's background service does, would otherwise reach
the new session.  A BUFFER without a status UUID accepts every event."
  (when-let* (((stringp uuid))
              ((not (string-empty-p uuid)))
              (own (buffer-local-value 'agent-claude--status-uuid buffer)))
    (not (equal uuid own))))

(defun agent-claude--stale-stop-p (buffer message)
  "Return non-nil when stop MESSAGE was sent before BUFFER's turn began.
The first of MESSAGE's :args, when present, is the send time as a
`float-time' string.  The Stop hook delivers its event in the
background, so when Emacs is stalled a turn's stop can arrive after
the next turn has started; applying it then would mark a working
session as waiting.  The turn began when the event that made BUFFER
busy was sent, or, for one without a send time such as a prompt sent
from Emacs, when Emacs applied it."
  (when-let* (((eq (buffer-local-value 'agent--session-state buffer) 'busy))
              (sent (car (plist-get message :args)))
              ((stringp sent)))
    (< (string-to-number sent) (agent-claude--busy-since buffer))))

(defun agent-claude--busy-since (buffer)
  "Return the time BUFFER's current busy period began, as a float."
  (let ((changed (buffer-local-value 'agent--session-state-changed-at buffer))
        (record (buffer-local-value 'agent-claude--busy-sent-at buffer)))
    (if (and record (equal (car record) changed))
        (cdr record)
      changed)))

(defun agent-claude--foreign-hook-p (buffer json-data)
  "Return non-nil when hook payload JSON-DATA belongs to another session.
A `claude -p' run from BUFFER's shell inherits its environment, so its
hooks name BUFFER; its payload's `session_id' differs from the one
BUFFER's status line reports.  A payload without a session id, or a
session whose id is not yet known, is not foreign."
  (when-let* ((expected (buffer-local-value
                         'agent-claude--recorded-session-id buffer))
              ((stringp json-data))
              (payload (ignore-errors
                         (json-parse-string json-data :object-type 'plist)))
              (actual (plist-get payload :session_id)))
    (not (equal actual expected))))

;;;;; Modeline

(declare-function doom-modeline-set-modeline "doom-modeline-core")

(defun agent-claude-set-modeline ()
  "Set the doom-modeline to the `ai-session' modeline for this buffer.
Also starts status and usage polling if not already active."
  (when (claude-code--buffer-p (current-buffer))
    (unless agent-claude--status-timer
      (agent-claude-start-status-polling))
    (agent-claude-start-usage-polling)
    (when (require 'doom-modeline-core nil t)
      (doom-modeline-set-modeline 'ai-session))))

(defun agent-claude--reapply-modelines ()
  "Set the `ai-session' modeline again in every Claude session buffer.
Turning `doom-modeline-mode' on sets the `main' modeline in every
buffer, and a theme load turns it on again once it has been toggled
interactively."
  (when (bound-and-true-p doom-modeline-mode)
    (dolist (buf (claude-code--find-all-claude-buffers))
      (with-current-buffer buf
        (doom-modeline-set-modeline 'ai-session)))))

;;;;; Parameterized session start

(cl-defun agent-claude--start-session (session &key initial-prompt resume-id
                                               fork model effort fast cleanup-settings)
  "Start the Claude Code session described by SESSION; return its buffer.
SESSION is an `agent-session'.  INITIAL-PROMPT is passed to the Claude
CLI as the opening user message, as text whatever it begins with; see
`agent-claude--prompt-arguments'.  RESUME-ID resumes that session id.
FORK non-nil adds `--fork-session' to a resume.  MODEL and EFFORT are
the model and the effort level the session runs from its first turn,
each a string the CLI's `--model' and `--effort' take, or nil for the
ones the CLI is set up to use.  FAST is `on' or `off', the fast mode it
starts with, or nil likewise.  CLEANUP-SETTINGS names a settings file
with fast mode off for this launch alone.  The session account
is bound as `agent-account--starting' by `agent-start-session' so
environment hooks see it at spawn time.

A resume without FORK of a session that is still running in the
background attaches to it instead, since the CLI refuses to resume a
live session; INITIAL-PROMPT is then not sent.  With CLEANUP-SETTINGS,
stop the background process first so the same conversation can resume
with its cleanup overrides.  Otherwise, a RESUME-ID
whose transcript records no messages resumes the session it continued,
which holds the conversation.  SESSION then carries that id.

A resume without FORK keeps its session id, so the buffer is recorded
as that id's owner at once: an owner file left by an Emacs that has
since exited would otherwise send the session's status elsewhere."
  (setf (agent-session-directory session)
        (agent--session-source-directory
         (or (agent-session-directory session) (claude-code--directory))))
  (let* ((attach-id (and resume-id (not fork)
                         (agent-claude--background-attach-id
                          resume-id (agent-session-directory session))))
         (attach-id (if (and attach-id cleanup-settings)
                        (unless (agent-claude--stop-background
                                 attach-id (agent-session-directory session))
                          (user-error "Could not stop background Claude for cleanup"))
                      attach-id))
         (resume-id (if attach-id
                        resume-id
                      (agent-claude--conversation-resume-id session resume-id
                                                            fork)))
         (switches (if attach-id
                       (list "attach" attach-id)
                     (append (when resume-id (list "--resume" resume-id))
                             (when fork (list "--fork-session"))
                             (when-let* ((settings
                                          (or cleanup-settings
                                              (and fast (agent-claude--fast-settings-file
                                                         (eq fast 'on))))))
                               (list "--settings" settings))
                             (agent-claude--setting-arguments model effort)
                             (agent-claude--prompt-arguments initial-prompt))))
         (buffer (let ((claude-code-program-switches
                        (unless attach-id claude-code-program-switches)))
                   (agent-claude--start-with-overrides
                    (agent-session-directory session)
                    (agent-session-instance session)
                    switches))))
    (when (and attach-id initial-prompt)
      (message "Attached to running session %s; prompt not sent" attach-id))
    (when (and resume-id (not fork))
      (agent-claude--record-session-id buffer resume-id))
    (agent--set-session buffer session)
    buffer))

(defun agent-claude--cleanup-settings-file ()
  "Return a private settings override with fast mode off for cleanup."
  (agent-claude--fast-settings-file nil))

(defun agent-claude--fast-settings-file (enabled)
  "Return a private settings override that turns fast mode on if ENABLED.
It turns fast mode off otherwise."
  (let* ((value (agent-claude--settings-switch-value claude-code-program-switches))
         (settings (if value (agent-claude--read-settings-value value)
                     (make-hash-table :test #'equal))))
    (puthash "fastMode" (if enabled t :false) settings)
    (agent-claude--session-settings-file settings)))

(defun agent-claude--setting-arguments (model effort)
  "Return the CLI arguments that start a session on MODEL at EFFORT.
Each is a string or nil, and a nil one adds nothing.  With the vterm
terminal the values are quoted for the shell, as a first prompt is: a
model's full name may hold characters the shell reads, such as the
brackets of a context-window suffix."
  (append (when model
            (list "--model" (agent-claude--terminal-argument model)))
          (when effort
            (list "--effort" (agent-claude--terminal-argument effort)))))

(defun agent-claude--terminal-argument (value)
  "Return VALUE as the terminal in use must be given it.
With the vterm terminal that is VALUE quoted for the shell, because
claude-code.el joins the arguments of a vterm session into one shell
command without quoting them.  The eat terminal passes each argument to
the program as it is."
  (if (eq claude-code-terminal-backend 'vterm)
      (shell-quote-argument value)
    value))

(defun agent-claude--prompt-arguments (prompt)
  "Return the CLI arguments that make PROMPT the session's first message.
They are \"--\" and PROMPT, or nil when PROMPT is nil.  After \"--\" the
CLI takes every argument as text, so a PROMPT that begins with a dash is
not read as an option, which the CLI would refuse to start with.  They
go last: a switch added later belongs before the \"--\", where
`agent-claude--split-prompt' lets its callers put it.

With the vterm terminal PROMPT is quoted for the shell; see
`agent-claude--terminal-argument'."
  (when prompt
    (list "--" (agent-claude--terminal-argument prompt))))

(defun agent-claude--conversation-resume-id (session resume-id fork)
  "Return the id to resume for RESUME-ID, recording it in SESSION.
That is the session holding the conversation of RESUME-ID.  FORK non-nil
means SESSION does not take the id.  Say so when it differs from RESUME-ID."
  (when resume-id
    (let ((id (agent-claude-cli-conversation-session resume-id)))
      (unless (equal id resume-id)
        (message "Session %s has no conversation; resuming %s, which it continued"
                 resume-id id)
        (unless fork
          (setf (agent-session-id session) id)))
      id)))

(defun agent-claude--background-attach-id (session-id dir)
  "Return the attach id of SESSION-ID if it runs in the background, or nil.
Query the CLI under the account of the session starting in DIR.  A
failed query returns nil, so the caller resumes as before."
  (let ((process-environment
         (append (agent-claude-account-env nil dir) process-environment)))
    (with-temp-buffer
      (when (eql 0 (apply #'call-process claude-code-program nil
                          '(t nil) nil agent-claude-cli-list-sessions-args))
        (agent-claude-cli-background-attach-id (buffer-string) session-id)))))

(defun agent-claude--exit-background (buffer)
  "Stop session BUFFER with `claude stop' if it runs in the background.
In a terminal attached to a background session, `/exit' only detaches:
the CLI shows its agent view and the session keeps running.  So stop
the session and kill BUFFER, returning non-nil.  Return nil when BUFFER
is not a background session, so the caller submits `/exit'.  When
`claude stop' fails, say so and return nil."
  (when-let* (((eq (agent--detect-backend buffer) 'claude-code))
              (session-id (ignore-errors (agent-claude--session-identity buffer)))
              (dir (buffer-local-value 'default-directory buffer))
              (attach-id (agent-claude--background-attach-id session-id dir)))
    (if (agent-claude--stop-background attach-id dir)
        (progn
          (let ((inhibit-message t))
            (message "agent: stopped background session %s" attach-id))
          (agent--force-kill-buffer buffer)
          t)
      (message "agent: `claude stop %s' failed; submitting /exit, which only detaches"
               attach-id)
      nil)))

(add-hook 'agent-exit-session-functions #'agent-claude--exit-background)

(defun agent-claude--stop-background (attach-id dir)
  "Run `claude stop ATTACH-ID' under the account of session directory DIR.
Return non-nil when the command succeeds."
  (let ((process-environment
         (append (agent-claude-account-env nil dir) process-environment)))
    (eql 0 (call-process claude-code-program nil nil nil "stop" attach-id))))

(defun agent-claude--start-with-overrides (dir instance switches)
  "Run `claude-code--start' with DIR and INSTANCE injected.
SWITCHES are extra CLI switches.  A nil DIR or INSTANCE keeps the
upstream ambient behavior for that value.  This is the ONLY place that
rebinds the private `claude-code--directory' and
`claude-code--prompt-for-instance-name'; never add new `cl-letf' calls
against claude-code.el elsewhere.

When SWITCHES end in a first prompt, claude-code.el's auto mode switch,
which it adds after SWITCHES, is added here before the prompt instead:
after the prompt's \"--\" the CLI would take it as text."
  (let* ((orig-directory (symbol-function 'claude-code--directory))
         (orig-prompt (symbol-function 'claude-code--prompt-for-instance-name))
         (parts (agent-claude--split-prompt switches))
         (auto (and (cdr parts) claude-code--auto-mode-enabled))
         (claude-code--auto-mode-enabled
          (and (not (cdr parts)) claude-code--auto-mode-enabled)))
    (cl-letf (((symbol-function 'claude-code--directory)
               (lambda () (or dir (funcall orig-directory))))
              ((symbol-function 'claude-code--prompt-for-instance-name)
               (lambda (prompt-dir existing &optional force-prompt)
                 (or instance
                     (funcall orig-prompt prompt-dir existing force-prompt)))))
      (claude-code--start nil
                          (if auto
                              (append (car parts) '("--enable-auto-mode")
                                      (cdr parts))
                            switches)
                          nil t))))

(defun agent-claude--split-prompt (switches)
  "Return SWITCHES as a cons of the switches and the first prompt's arguments.
The cdr is the \"--\" that `agent-claude--prompt-arguments' adds and what
follows it, or nil when SWITCHES has none."
  (let ((prompt (member "--" switches)))
    (cons (take (- (length switches) (length prompt)) switches) prompt)))

(defun agent-claude--session-identity (buffer)
  "Return the session id of the Claude session in BUFFER.
Signal a `user-error' when the status file is missing or names no
session id, so callers refuse to act before losing the session."
  (with-current-buffer buffer
    (agent-claude--current-session-id)))

;;;;; Non-interactive execution

(defcustom agent-claude-batch-allowed-tools nil
  "Tools to auto-allow via `--allowedTools' for non-interactive execution.
When nil (the default), no `--allowedTools' flag is passed and tool
access is governed by `agent-claude-batch-permission-mode'
and the user's settings.json."
  :type '(choice (const :tag "None (use permission-mode)" nil)
                 (repeat string))
  :group 'agent-claude)

(defcustom agent-claude-batch-permission-mode "auto"
  "Permission mode passed via `--permission-mode' for non-interactive execution.
The default \"auto\" uses a background classifier to allow most
actions while blocking risky ones (force pushes, mass deletion,
sending secrets to external endpoints, etc.)."
  :type '(choice (const :tag "Auto" "auto")
                 (const :tag "Bypass all" "bypassPermissions")
                 (const :tag "Default" "default")
                 (const :tag "Accept edits" "acceptEdits")
                 (const :tag "Don't ask" "dontAsk")
                 (const :tag "None" nil))
  :group 'agent-claude)

(defcustom agent-claude-batch-max-turns 30
  "Maximum agentic turns per entry in non-interactive execution."
  :type 'integer
  :group 'agent-claude)

(defcustom agent-claude-batch-system-prompt nil
  "Optional system prompt appended via `--append-system-prompt'.
When non-nil, passed to each `claude -p' invocation."
  :type '(choice (const :tag "None" nil) string)
  :group 'agent-claude)

(defcustom agent-claude-batch-model nil
  "Optional model override via `--model' for non-interactive execution.
When non-nil, passed to each `claude -p' invocation."
  :type '(choice (const :tag "Default" nil) string)
  :group 'agent-claude)

(defcustom agent-claude-run-skill-model "opus"
  "Model to use for `agent-claude-run-skill'.
Skills are complex agentic tasks that benefit from the most
capable model.  Supports aliases like \"opus\", \"sonnet\",
\"haiku\" as well as full model IDs.  Set to nil to use
`agent-claude-batch-model' or Claude's default."
  :type '(choice (const :tag "Opus (latest)" "opus")
                 (const :tag "Sonnet (latest)" "sonnet")
                 (const :tag "Haiku (latest)" "haiku")
                 (const :tag "Use batch default" nil)
                 string)
  :group 'agent-claude)

(defun agent-claude--parse-stream-json (raw)
  "Parse stream-json output RAW into a plist.
Returns (:text ASSISTANT-TEXT :cost COST :session-id ID
         :num-turns N :subtype TYPE)."
  (let (texts cost session-id num-turns subtype)
    (dolist (line (split-string raw "\n" t))
      (condition-case nil
          (let ((obj (json-parse-string line :object-type 'plist)))
            (pcase (plist-get obj :type)
              ("assistant"
               (let ((content (plist-get (plist-get obj :message) :content)))
                 (when (vectorp content)
                   (seq-doseq (block content)
                     (when (equal (plist-get block :type) "text")
                       (push (plist-get block :text) texts))))))
              ("result"
               (setq cost (or (plist-get obj :total_cost_usd)
                              (plist-get obj :cost_usd) 0)
                     session-id (plist-get obj :session_id)
                     num-turns (plist-get obj :num_turns)
                     subtype (plist-get obj :subtype)))))
        (error nil)))
    (list :text (if texts
                    (string-join (nreverse texts) "\n\n")
                  (format (concat "No assistant text captured.\n"
                                  "Session: %s | Turns: %s | Reason: %s\n"
                                  "Resume with: claude --resume %s")
                          (or session-id "?") (or num-turns "?")
                          (or subtype "unknown") (or session-id "?")))
          :cost (or cost 0)
          :session-id session-id)))

(defun agent-claude--build-cli-args (prompt &rest kwargs)
  "Build the argument list for `claude -p' with PROMPT.
KWARGS are keyword arguments:
  :allowed-tools   list of tool name strings
  :permission-mode permission mode string
  :system-prompt   string appended via --append-system-prompt
  :model           model name string
  :max-turns       integer, maximum agentic turns
Each defaults to the corresponding `agent-claude-batch-*'
customization variable when not supplied."
  (let ((allowed-tools (or (plist-get kwargs :allowed-tools)
                           agent-claude-batch-allowed-tools))
        (permission-mode (or (plist-get kwargs :permission-mode)
                             agent-claude-batch-permission-mode))
        (system-prompt (or (plist-get kwargs :system-prompt)
                           agent-claude-batch-system-prompt))
        (model (or (plist-get kwargs :model)
                   agent-claude-batch-model))
        (max-turns (or (plist-get kwargs :max-turns)
                       agent-claude-batch-max-turns))
        (args (list claude-code-program
                    "-p" prompt
                    "--output-format" "stream-json"
                    "--verbose")))
    (setq args (append args (list "--max-turns"
                                  (number-to-string max-turns))))
    (when permission-mode
      (setq args (append args (list "--permission-mode" permission-mode))))
    (when allowed-tools
      (setq args (append args (list "--allowedTools"
                                    (string-join allowed-tools ",")))))
    (when system-prompt
      (setq args (append args (list "--append-system-prompt"
                                    system-prompt))))
    (when model
      (setq args (append args (list "--model" model))))
    args))

(defun agent-claude--run-prompt (prompt &rest kwargs)
  "Run PROMPT non-interactively via `claude -p' and call back with results.
KWARGS are keyword arguments:
  :dir             working directory (default `default-directory')
  :callback        function called with a result plist (required)
  :allowed-tools   passed to `agent-claude--build-cli-args'
  :system-prompt   passed to `agent-claude--build-cli-args'
  :model           passed to `agent-claude--build-cli-args'
  :max-turns       passed to `agent-claude--build-cli-args'

The CALLBACK receives a plist with keys:
  :exit-code  process exit code
  :duration   elapsed seconds (float)
  :cost       USD cost (float)
  :text       parsed assistant text
  :session-id session ID string
  :raw        raw stream-json output

Returns the process object."
  (let* ((dir (or (plist-get kwargs :dir) default-directory))
         (callback (or (plist-get kwargs :callback)
                       (error "agent-claude--run-prompt: :callback required")))
         (args (apply #'agent-claude--build-cli-args prompt
                      (cl-loop for key in '(:allowed-tools :system-prompt
                                            :model :max-turns)
                               for val = (plist-get kwargs key)
                               when val append (list key val))))
         (env (agent-claude--exec-process-environment dir))
         (start-time (current-time))
         (output-buf (generate-new-buffer " *claude-run-output*")))
    (let ((process-environment env)
          (default-directory dir))
      (make-process
       :name "claude-run"
       :buffer output-buf
       :command args
       :sentinel
       (lambda (proc _event)
         (when (memq (process-status proc) '(exit signal))
           (let (result)
             (condition-case err
                 (let* ((exit-code (process-exit-status proc))
                        (raw (with-current-buffer (process-buffer proc)
                               (buffer-string)))
                        (duration (float-time
                                   (time-subtract (current-time) start-time)))
                        (parsed (agent-claude--parse-stream-json raw)))
                   (setq result (list :exit-code exit-code
                                      :duration duration
                                      :cost (or (plist-get parsed :cost) 0)
                                      :text (plist-get parsed :text)
                                      :session-id (plist-get parsed :session-id)
                                      :raw raw)))
               (error
                (setq result (list :exit-code -1
                                   :duration (float-time
                                              (time-subtract (current-time)
                                                             start-time))
                                   :cost 0
                                   :text (format "Sentinel error: %S" err)
                                   :session-id nil
                                   :raw ""))))
             (ignore-errors (kill-buffer (process-buffer proc)))
             (funcall callback result))))))))

(cl-defun agent-claude-run-prompt (prompt &key directory callback)
  "Run PROMPT through `claude -p' with the normalized agent signature.
DIRECTORY is the working directory; it defaults to
`default-directory'.  CALLBACK is called as (TEXT &key ERROR),
where ERROR is nil on success or a short failure description.
This is the `run-prompt' backend slot implementation."
  (agent-claude--run-prompt
   prompt
   :dir (or directory default-directory)
   :callback
   (lambda (result)
     (let ((code (plist-get result :exit-code)))
       (funcall callback (plist-get result :text)
                :error (unless (eq code 0)
                         (format "claude exited with exit code %s" code)))))))

(defun agent-claude--exec-process-environment (dir)
  "Return the process environment for a non-interactive Claude run in DIR."
  (append
   agent-claude--parent-session-env
   (if-let* ((account (agent-account-resolve 'claude-code nil dir))
             (env (agent-account-env 'claude-code account)))
       (append env
               (cl-remove-if
                (lambda (s)
                  (or (string-prefix-p "CLAUDE_CODE" s)
                      (string-prefix-p "ANTHROPIC_API_KEY=" s)
                      (string-prefix-p "ANTHROPIC_AUTH_TOKEN=" s)))
                process-environment))
     process-environment)))

;;;;; Skill runner

(defun agent-claude-skill-roots ()
  "Return Claude skill roots as (DIRECTORY . STYLE) conses.
Global and project skills run via native slash expansion;
programmatic directories are pointed at by file."
  (let* ((project-root (or (when-let* ((proj (project-current)))
                             (project-root proj))
                           (locate-dominating-file default-directory ".claude")
                           (locate-dominating-file default-directory ".git"))))
    (append
     (list (cons (expand-file-name "~/.claude/skills") 'slash))
     (when project-root
       (list (cons (expand-file-name ".claude/skills" project-root) 'slash)
             (cons (expand-file-name ".claude/programmatic-skills"
                                     project-root)
                   'file)))
     (mapcar (lambda (dir) (cons dir 'file))
             agent-claude-programmatic-skill-directories))))

(define-obsolete-function-alias 'agent-claude-run-skill #'agent-run-skill "0.2")
(make-obsolete-variable 'agent-claude-run-skill-model
                        'agent-claude-batch-model "0.2")

;;;;; Theme sync

(defun agent-claude--sync-theme (theme)
  "Update Claude Code persistent theme settings to THEME.
THEME is either \"light\" or \"dark\".  Return the number of files
changed."
  (let ((changed 0))
    (dolist (path (agent-claude--theme-config-files))
      (when (agent-claude--write-claude-json-key path "theme" theme)
        (setq changed (1+ changed))))
    changed))

(defun agent-claude--theme-config-files ()
  "Return Claude Code JSON files that should receive theme sync."
  (agent-claude--dedupe-existing-files
   (append
    (agent-claude--primary-or-existing-files
     (agent-claude--all-claude-settings-paths))
    (agent-claude--primary-or-existing-files
     (agent-claude--all-claude-json-paths)))))

(defun agent-claude--all-claude-settings-paths ()
  "Return paths to canonical and account `settings.json' files."
  (cons (expand-file-name "settings.json" "~/.claude/")
        (mapcar (lambda (home) (expand-file-name "settings.json" home))
                (agent-claude--account-homes))))

(defun agent-claude--primary-or-existing-files (paths)
  "Return the first file from PATHS, plus any other existing files."
  (let ((primary t)
        result)
    (dolist (path paths (nreverse result))
      (when (or primary (file-exists-p path))
        (push path result))
      (setq primary nil))))

(defun agent-claude--dedupe-existing-files (paths)
  "Return PATHS de-duplicated by true name when possible."
  (let (seen result)
    (dolist (path paths (nreverse result))
      (let ((key (if (file-exists-p path)
                     (file-truename path)
                   (expand-file-name path))))
        (unless (member key seen)
          (push key seen)
          (push path result))))))

(defun agent-claude--write-claude-json-key (path key value)
  "Write KEY to VALUE in Claude JSON file PATH if it changed.
Return non-nil when PATH was written."
  (let ((data (if (file-exists-p path)
                  (or (agent-claude-cli-read-claude-json path)
                      (error "Invalid JSON in %s" path))
                (make-hash-table :test #'equal))))
    (unless (equal (gethash key data) value)
      (puthash key value data)
      (make-directory (file-name-directory path) t)
      (agent-claude-cli-write-claude-json path data)
      t)))

(defun agent-claude--sync-theme-before-start (&rest _)
  "Persist the shared AI theme before starting a Claude Code process."
  (agent-sync-theme-now)
  nil)

;;;;; Session settings

(defun agent-claude--start-with-session-settings (start arg extra-switches &rest rest)
  "Call START with ARG, EXTRA-SWITCHES and REST, adding agent's settings.
START is `claude-code--start'.  Agent's status line and hooks reach the
session through a single `--settings' switch.  Claude Code honors only
the last `--settings', so one the user already passes, in
`claude-code-program-switches' or EXTRA-SWITCHES, is removed and its
settings are merged into the file passed instead.

A first prompt at the end of EXTRA-SWITCHES stays last and is never read
for a switch: the `--settings' switch goes before its \"--\", after which
the CLI takes everything as text."
  (if (not agent-claude-use-session-settings)
      (apply start arg extra-switches rest)
    (let* ((parts (agent-claude--split-prompt extra-switches))
           (user-value (or (agent-claude--settings-switch-value (car parts))
                           (agent-claude--settings-switch-value
                            claude-code-program-switches)))
           (file (agent-claude--session-settings-file
                  (and user-value
                       (agent-claude--read-settings-value user-value))))
           (claude-code-program-switches
            (agent-claude--remove-settings-switch claude-code-program-switches)))
      (apply start arg
             (append (agent-claude--remove-settings-switch (car parts))
                     (list "--settings" file)
                     (cdr parts))
             rest))))

(defun agent-claude--settings-switch-value (switches)
  "Return the value of the last `--settings' switch in SWITCHES, or nil."
  (let (value)
    (while switches
      (let ((switch (pop switches)))
        (cond ((equal switch "--settings") (setq value (pop switches)))
              ((string-prefix-p "--settings=" switch)
               (setq value (substring switch (length "--settings=")))))))
    value))

(defun agent-claude--remove-settings-switch (switches)
  "Return SWITCHES without any `--settings' switch and its value."
  (let (kept)
    (while switches
      (let ((switch (pop switches)))
        (cond ((equal switch "--settings") (pop switches))
              ((string-prefix-p "--settings=" switch))
              (t (push switch kept)))))
    (nreverse kept)))

(defun agent-claude--read-settings-value (value)
  "Return the settings object a `--settings' VALUE names.
VALUE is inline JSON when it starts with `{', else a file name."
  (if (string-prefix-p "{" (string-trim-left value))
      (let ((data (json-parse-string value)))
        (unless (hash-table-p data)
          (user-error "The --settings value is not a JSON object"))
        data)
    (let ((file (expand-file-name value)))
      (unless (file-readable-p file)
        (user-error "Settings file passed with --settings not found: %s" file))
      (agent-claude--read-json-object file))))

(defun agent-claude--session-settings-file (&optional base)
  "Return a file holding agent's session settings merged into BASE.
BASE is a settings object, or nil for none.  The file is named after a
hash of its contents and never rewritten, so Emacs instances that share
`agent-claude-session-settings-directory' but load different checkouts
each pass their own."
  (let* ((json (json-serialize (agent-claude--session-settings base)))
         (file (expand-file-name
                (format "claude-session-settings-%s.json"
                        (substring (secure-hash 'sha1 json) 0 12))
                agent-claude-session-settings-directory)))
    (unless (file-exists-p file)
      (agent-claude--write-private-file file json))
    file))

(defun agent-claude--session-settings (&optional base)
  "Return BASE with agent's status line and hooks added.
BASE is a settings object, copied rather than modified; nil starts from
an empty one.  Commands always name the checkout loaded in this Emacs:
`agent-claude-settings-package-directory' applies only to settings
written by `agent-claude-setup-config'.  A status line BASE already
sets is kept unless agent owns it."
  (let ((settings (if base
                      (json-parse-string (json-serialize base))
                    (make-hash-table :test #'equal)))
        (agent-claude-settings-package-directory nil))
    (agent-claude--ensure-statusline settings)
    (agent-claude--ensure-stop-hook settings)
    (agent-claude--ensure-notification-hook settings)
    (agent-claude--ensure-state-hooks settings)
    (agent-claude--ensure-background-hooks settings)
    (agent-claude--ensure-activity-hooks settings)
    settings))

(defun agent-claude--write-private-file (file contents)
  "Write CONTENTS to FILE readable only by the user, replacing it atomically.
CONTENTS is a unibyte string, such as `json-serialize' returns, and its
bytes are written as they are."
  (make-directory (file-name-directory file) t)
  (let ((temporary (make-temp-file (expand-file-name ".tmp-" (file-name-directory file))))
        (coding-system-for-write 'binary))
    (with-file-modes #o600
      (write-region contents nil temporary nil 'silent))
    (set-file-modes temporary #o600)
    (rename-file temporary file t)))

(defun agent-claude--delete-stale-session-settings ()
  "Delete session settings files unused for a week.
A file another running Emacs still passes to new sessions is rewritten
by that Emacs when it next needs it, since files are only ever created."
  (when (file-directory-p agent-claude-session-settings-directory)
    (dolist (file (directory-files agent-claude-session-settings-directory t
                                   "\\`claude-session-settings-[0-9a-f]+\\.json\\'"))
      (when (time-less-p (file-attribute-modification-time (file-attributes file))
                         (time-subtract nil (days-to-time 7)))
        (delete-file file)))))

;;;;; Global settings

(defun agent-claude-remove-global-config (&optional file)
  "Remove agent's status line and hooks from Claude Code settings FILE.
FILE defaults to `agent-claude-settings-file'.  Agent now passes them
to each session it starts, so copies left in FILE by earlier versions
or by `agent-claude-setup-config' make every event arrive twice.  Only
entries agent wrote are removed; see `agent-claude--agent-command-p'.
Return the number of entries removed."
  (interactive)
  (let* ((file (or file agent-claude-settings-file))
         (count (length (agent-claude-global-config-entries file))))
    (when (> count 0)
      (agent-claude--update-settings file #'agent-claude--remove-agent-entries))
    (when (called-interactively-p 'interactive)
      (message "agent-claude: removed %d entries from %s" count file))
    count))

(defun agent-claude-global-config-entries (&optional file)
  "Return descriptions of the agent-owned entries in settings FILE.
FILE defaults to `agent-claude-settings-file'.  Each description is a
string naming the setting and its command."
  (let* ((settings (agent-claude--read-json-object
                    (or file agent-claude-settings-file)))
         (statusline (gethash "statusLine" settings))
         (hooks (gethash "hooks" settings))
         entries)
    (when (agent-claude--agent-statusline-p statusline)
      (push (format "statusLine: %s" (gethash "command" statusline)) entries))
    (when (hash-table-p hooks)
      (maphash
       (lambda (name groups)
         (dolist (group (agent-claude--json-list groups))
           (dolist (command (agent-claude--agent-group-commands group))
             (push (format "%s: %s" name command) entries))))
       hooks))
    (nreverse entries)))

(defun agent-claude--remove-agent-entries (settings)
  "Remove agent-owned status line and hook commands from SETTINGS."
  (when (agent-claude--agent-statusline-p (gethash "statusLine" settings))
    (remhash "statusLine" settings))
  (let ((hooks (gethash "hooks" settings)))
    (when (hash-table-p hooks)
      (let (names)
        (maphash (lambda (name _) (push name names)) hooks)
        (dolist (name names)
          (let ((kept (delq nil (mapcar #'agent-claude--without-agent-commands
                                        (agent-claude--json-list
                                         (gethash name hooks))))))
            (if kept
                (puthash name (vconcat kept) hooks)
              (remhash name hooks))))))))

(defun agent-claude--without-agent-commands (group)
  "Return hook GROUP without agent-owned commands, or nil if none remain."
  (let ((owned (agent-claude--agent-group-commands group)))
    (if (null owned)
        group
      (agent-claude--prune-hook-entry
       group (lambda (command) (member command owned))))))

(defun agent-claude--agent-group-commands (group)
  "Return the commands in hook GROUP that agent wrote.
A bundled helper of an agent checkout identifies agent's commands.  The
`claude-code-hook-wrapper' Stop command earlier versions wrote is
generic, so it counts only in the exact form they wrote, alone in its
group."
  (let ((commands (and (hash-table-p group)
                       (seq-filter #'stringp
                                   (mapcar (lambda (hook)
                                             (and (hash-table-p hook)
                                                  (gethash "command" hook)))
                                           (agent-claude--json-list
                                            (gethash "hooks" group)))))))
    (seq-filter (lambda (command)
                  (or (agent-claude--agent-command-p command)
                      (and (= (length commands) 1)
                           (agent-claude--agent-stop-wrapper-command-p command))))
                commands)))

(defun agent-claude--agent-command-p (command)
  "Return non-nil when hook COMMAND runs a helper bundled with agent."
  (string-match-p
   (concat "/agent[^/]*/hooks/"
           "\\(?:fire-and-forget\\|notify-emacs-state\\|notify-emacs-notification"
           "\\|record-background-tasks\\|record-activity\\)\\.sh\\b")
   command))

(defun agent-claude--agent-stop-wrapper-command-p (command)
  "Return non-nil when COMMAND is the Stop hook earlier versions wrote."
  (string-match-p
   "\\`\\(?:[^ \\]\\|\\\\.\\)*/bin/claude-code-hook-wrapper stop\\'"
   command))

;;;;; Setup

;;;###autoload
(defun agent-claude-setup-config ()
  "Ensure Claude Code settings contain agent statusline and hooks.
Agent passes these to every session it starts, so this is needed only
to have them in Claude Code sessions started outside Emacs."
  (interactive)
  (agent-claude-ensure-statusline-config)
  (agent-claude-ensure-stop-hook-config)
  (agent-claude-ensure-notification-hook-config)
  (agent-claude-ensure-state-hook-config)
  (agent-claude-ensure-background-hook-config)
  (agent-claude-ensure-activity-hook-config)
  (message "agent-claude: updated %s" agent-claude-settings-file))

(defun agent-claude-ensure-statusline-config (&optional file)
  "Ensure FILE has a `statusLine' entry.
FILE defaults to `agent-claude-settings-file'."
  (interactive)
  (agent-claude--update-settings
   (or file agent-claude-settings-file)
   #'agent-claude--ensure-statusline))

(defun agent-claude-ensure-stop-hook-config (&optional file)
  "Ensure FILE has a Claude Code `Stop' hook.
FILE defaults to `agent-claude-settings-file'."
  (interactive)
  (agent-claude--update-settings
   (or file agent-claude-settings-file)
   #'agent-claude--ensure-stop-hook))

(defun agent-claude-ensure-notification-hook-config (&optional file)
  "Ensure FILE has a Claude Code `Notification' hook.
FILE defaults to `agent-claude-settings-file'."
  (interactive)
  (agent-claude--update-settings
   (or file agent-claude-settings-file)
   #'agent-claude--ensure-notification-hook))

(defun agent-claude-ensure-state-hook-config (&optional file)
  "Ensure FILE has the Claude Code turn-lifecycle hooks.
FILE defaults to `agent-claude-settings-file'.  See
`agent-claude--state-hook-events'."
  (interactive)
  (agent-claude--update-settings
   (or file agent-claude-settings-file)
   #'agent-claude--ensure-state-hooks))

(defun agent-claude-ensure-background-hook-config (&optional file)
  "Ensure FILE has the hooks that record Claude Code's background tasks.
FILE defaults to `agent-claude-settings-file'.  See
`agent-claude--background-hook-events'."
  (interactive)
  (agent-claude--update-settings
   (or file agent-claude-settings-file)
   #'agent-claude--ensure-background-hooks))

(defun agent-claude-ensure-activity-hook-config (&optional file)
  "Ensure FILE has the Claude Code hook that records the session's activity.
FILE defaults to `agent-claude-settings-file'.  See
`agent-claude--activity-hook-events'."
  (interactive)
  (agent-claude--update-settings
   (or file agent-claude-settings-file)
   #'agent-claude--ensure-activity-hooks))

(defun agent-claude--update-settings (file updater)
  "Read JSON settings FILE, apply UPDATER, and write when changed."
  (let* ((settings (agent-claude--read-json-object file))
         (before (json-serialize settings)))
    (funcall updater settings)
    (unless (equal before (json-serialize settings))
      (make-directory (file-name-directory file) t)
      (agent-claude-cli-write-claude-json file settings)
      t)))

(defun agent-claude--read-json-object (file)
  "Read FILE as a JSON object, or return an empty object if missing."
  (if (not (file-exists-p file))
      (make-hash-table :test #'equal)
    (let ((data (with-temp-buffer
                  (let ((coding-system-for-read 'utf-8))
                    (insert-file-contents file))
                  (json-parse-buffer))))
      (unless (hash-table-p data)
        (error "Expected JSON object in %s" file))
      data)))

(defun agent-claude--ensure-statusline (settings)
  "Ensure SETTINGS has an agent statusline command."
  (when (agent-claude--replace-statusline-p settings)
    (puthash "statusLine" (agent-claude--statusline-entry) settings)))

(defun agent-claude--replace-statusline-p (settings)
  "Return non-nil when SETTINGS needs this package's statusline."
  (let ((statusline (gethash "statusLine" settings)))
    (or (not statusline)
        (agent-claude--agent-statusline-p statusline))))

(defun agent-claude--agent-statusline-p (statusline)
  "Return non-nil when STATUSLINE is an agent-owned statusline."
  (and (hash-table-p statusline)
       (let ((command (gethash "command" statusline)))
         (and (stringp command)
              (string-match-p
               "\\(?:^\\|/\\)claude-code-statusline\\.sh\\(?:\\'\\|[[:space:]]\\)"
               command)))))

(defun agent-claude--statusline-entry ()
  "Return the JSON object for the Claude Code statusline command."
  (agent-claude--require-executable
   (agent-claude--settings-path agent-claude-statusline-script))
  (let ((entry (make-hash-table :test #'equal)))
    (puthash "type" "command" entry)
    (puthash "command" (agent-claude--statusline-command) entry)
    (puthash "padding" 0 entry)
    entry))

(defun agent-claude--statusline-command ()
  "Return the shell command for the bundled statusline script."
  (format "AGENT_CLAUDE_STATUS_DIR=%s %s"
          (shell-quote-argument
           (directory-file-name
            (expand-file-name agent-claude-status-directory)))
          (shell-quote-argument
           (agent-claude--settings-path agent-claude-statusline-script))))

(defun agent-claude--settings-path (file)
  "Return FILE as written into Claude Code settings.
A FILE inside the loaded checkout is re-rooted under
`agent-claude-settings-package-directory' when that is set."
  (let ((directory agent-claude-settings-package-directory))
    (if (and directory
             (file-in-directory-p file agent-claude--package-directory))
        (expand-file-name
         (file-relative-name file agent-claude--package-directory)
         directory)
      file)))

(defun agent-claude--ensure-stop-hook (settings)
  "Ensure SETTINGS has the agent Stop hook.
Remove any other `notify-emacs-state.sh' command under the hook first,
such as one pointing at a previously loaded checkout, so the hook
forwards its event exactly once."
  (let ((command (agent-claude--stop-hook-command)))
    (agent-claude--remove-hook-commands
     settings "Stop"
     (lambda (candidate)
       (and (not (equal candidate command))
            (string-match-p "/notify-emacs-state\\.sh " candidate))))
    (agent-claude--ensure-hook settings "Stop" command 5)))

(defun agent-claude--ensure-notification-hook (settings)
  "Ensure SETTINGS has the agent Notification hook."
  (agent-claude--ensure-hook
   settings "Notification" (agent-claude--notification-hook-command) 5))

(defconst agent-claude--state-hook-events
  '(("UserPromptSubmit" . "activity")
    ("PreToolUse" . "activity")
    ("PostToolUse" . "activity")
    ("PostToolUseFailure" . "activity")
    ("SubagentStart" . "activity")
    ("StopFailure" . "stop"))
  "Claude Code hooks forwarded to Emacs, with the event each one sends.
`activity' marks the session busy and `stop' marks it waiting.
`StopFailure' ends a turn on an API error, which fires no Stop hook.")

(defun agent-claude--ensure-state-hooks (settings)
  "Ensure SETTINGS has every hook in `agent-claude--state-hook-events'.
Remove any other `notify-emacs-state.sh' command under the same hook
first, such as one pointing at a previously loaded checkout, so each
hook forwards its event exactly once."
  (pcase-dolist (`(,name . ,type) agent-claude--state-hook-events)
    (let ((command (agent-claude--state-hook-command type)))
      (agent-claude--remove-hook-commands
       settings name
       (lambda (candidate)
         (and (not (equal candidate command))
              (string-match-p "/notify-emacs-state\\.sh " candidate))))
      (agent-claude--ensure-hook settings name command 5))))

(defconst agent-claude--background-hook-events
  '("Stop" "SubagentStop" "SubagentStart" "TeammateIdle")
  "Claude Code hooks that report the session's background work.
Stop and SubagentStop payloads list the background tasks;
SubagentStart, SubagentStop, and TeammateIdle mark when a subagent or
teammate starts and stops working.")

(defun agent-claude--ensure-background-hooks (settings)
  "Ensure SETTINGS has every hook in `agent-claude--background-hook-events'.
Remove any other `record-background-tasks.sh' command under the same
hook first, such as one pointing at a previously loaded checkout."
  (let ((command (agent-claude--background-hook-command)))
    (dolist (name agent-claude--background-hook-events)
      (agent-claude--remove-hook-commands
       settings name
       (lambda (candidate)
         (and (not (equal candidate command))
              (string-match-p "/record-background-tasks\\.sh" candidate))))
      (agent-claude--ensure-hook settings name command 5))))

(defconst agent-claude--activity-hook-events '("PreToolUse")
  "Claude Code hooks whose payloads say what the session is doing.
`record-activity.sh' turns each into the session's derived status.")

(defun agent-claude--ensure-activity-hooks (settings)
  "Ensure SETTINGS has every hook in `agent-claude--activity-hook-events'.
Remove any other `record-activity.sh' command under the same hook
first, such as one pointing at a previously loaded checkout."
  (let ((command (agent-claude--activity-hook-command)))
    (dolist (name agent-claude--activity-hook-events)
      (agent-claude--remove-hook-commands
       settings name
       (lambda (candidate)
         (and (not (equal candidate command))
              (string-match-p "/record-activity\\.sh" candidate))))
      (agent-claude--ensure-hook settings name command 5))))

(defun agent-claude--remove-hook-commands (settings name predicate)
  "Remove from SETTINGS hook NAME every command satisfying PREDICATE.
Drop an entry left with no commands."
  (let* ((hooks (agent-claude--ensure-hooks settings))
         (entries (agent-claude--json-list (gethash name hooks)))
         (kept (delq nil (mapcar (lambda (entry)
                                   (agent-claude--prune-hook-entry
                                    entry predicate))
                                 entries))))
    (unless (and (= (length kept) (length entries))
                 (cl-every #'eq kept entries))
      (puthash name (vconcat kept) hooks))))

(defun agent-claude--prune-hook-entry (entry predicate)
  "Return ENTRY without commands satisfying PREDICATE, or nil if none remain.
Return ENTRY itself when nothing is removed."
  (if (not (hash-table-p entry))
      entry
    (let* ((commands (agent-claude--json-list (gethash "hooks" entry)))
           (kept (cl-remove-if
                  (lambda (hook)
                    (and (hash-table-p hook)
                         (stringp (gethash "command" hook))
                         (funcall predicate (gethash "command" hook))))
                  commands)))
      (cond ((= (length kept) (length commands)) entry)
            ((null kept) nil)
            (t (let ((copy (copy-hash-table entry)))
                 (puthash "hooks" (vconcat kept) copy)
                 copy))))))

(defun agent-claude--ensure-hook (settings name command timeout)
  "Ensure SETTINGS hook NAME includes COMMAND with optional TIMEOUT."
  (let* ((hooks (agent-claude--ensure-hooks settings))
         (entries (agent-claude--json-list (gethash name hooks))))
    (unless (agent-claude--hook-command-present-p entries command)
      (puthash name
               (vconcat entries
                        (vector (agent-claude--hook-entry command timeout)))
               hooks))))

(defun agent-claude--ensure-hooks (settings)
  "Return SETTINGS' `hooks' object, creating it when needed."
  (let ((hooks (gethash "hooks" settings)))
    (unless (hash-table-p hooks)
      (setq hooks (make-hash-table :test #'equal))
      (puthash "hooks" hooks settings))
    hooks))

(defun agent-claude--json-list (value)
  "Return JSON array VALUE as a list."
  (cond
   ((vectorp value) (append value nil))
   ((listp value) value)
   (t nil)))

(defun agent-claude--hook-command-present-p (entries command)
  "Return non-nil if ENTRIES already contain hook COMMAND."
  (cl-some
   (lambda (entry)
     (cl-some
      (lambda (hook)
        (and (hash-table-p hook)
             (equal (gethash "command" hook) command)))
      (agent-claude--json-list (and (hash-table-p entry)
                                       (gethash "hooks" entry)))))
   entries))

(defun agent-claude--hook-entry (command &optional timeout)
  "Return a Claude Code hook entry object for COMMAND.
TIMEOUT, when non-nil, is written as the hook command timeout."
  (let ((entry (make-hash-table :test #'equal)))
    (puthash "matcher" "" entry)
    (puthash "hooks" (vector (agent-claude--hook-command command timeout))
             entry)
    entry))

(defun agent-claude--hook-command (command &optional timeout)
  "Return a Claude Code command hook object for COMMAND.
TIMEOUT, when non-nil, is written as the hook command timeout."
  (let ((hook (make-hash-table :test #'equal)))
    (puthash "type" "command" hook)
    (puthash "command" command hook)
    (when timeout
      (puthash "timeout" timeout hook))
    hook))

(defun agent-claude--stop-hook-command ()
  "Return the command string for the Stop hook.
The hook sends its event in the background, like the turn-lifecycle
hooks, so a stalled Emacs server never holds up the end of a turn."
  (agent-claude--state-hook-command "stop"))

(defun agent-claude--notification-hook-command ()
  "Return the command string for the Notification hook in settings.json."
  (let ((fire-and-forget
         (expand-file-name "fire-and-forget.sh"
                           agent-claude--hooks-directory))
        (notification
         (expand-file-name "notify-emacs-notification.sh"
                           agent-claude--hooks-directory)))
    (agent-claude--require-executable fire-and-forget)
    (agent-claude--require-executable notification)
    (format "%s %s"
            (shell-quote-argument fire-and-forget)
            (shell-quote-argument notification))))

(defun agent-claude--state-hook-command (type)
  "Return the command string for a hook that sends session event TYPE.
The command names the status directory, where the hook reads the state
file that `agent-claude--record-state' writes."
  (let ((fire-and-forget
         (agent-claude--settings-path
          (expand-file-name "fire-and-forget.sh"
                            agent-claude--hooks-directory)))
        (state
         (agent-claude--settings-path
          (expand-file-name "notify-emacs-state.sh"
                            agent-claude--hooks-directory))))
    (agent-claude--require-executable fire-and-forget)
    (agent-claude--require-executable state)
    (format "AGENT_CLAUDE_STATUS_DIR=%s %s %s %s"
            (shell-quote-argument
             (directory-file-name
              (expand-file-name agent-claude-status-directory)))
            (shell-quote-argument fire-and-forget)
            (shell-quote-argument state)
            type)))

(defun agent-claude--background-hook-command ()
  "Return the command string for the hooks that record background tasks.
The command runs synchronously, since it only writes a file, and names
the status directory where `agent-claude--tasks-file' looks."
  (let ((script (agent-claude--settings-path
                 (expand-file-name "record-background-tasks.sh"
                                   agent-claude--hooks-directory))))
    (agent-claude--require-executable script)
    (format "AGENT_CLAUDE_STATUS_DIR=%s %s"
            (shell-quote-argument
             (directory-file-name
              (expand-file-name agent-claude-status-directory)))
            (shell-quote-argument script))))

(defun agent-claude--activity-hook-command ()
  "Return the command string for the hook that records the session's activity.
The script answers at once and writes in the background, so a tool call
never waits on it.  The command names the status directory, where
`agent-claude--activity-directory' looks."
  (let ((script (agent-claude--settings-path
                 (expand-file-name "record-activity.sh"
                                   agent-claude--hooks-directory))))
    (agent-claude--require-executable script)
    (format "AGENT_CLAUDE_STATUS_DIR=%s %s"
            (shell-quote-argument
             (directory-file-name
              (expand-file-name agent-claude-status-directory)))
            (shell-quote-argument script))))

(defun agent-claude--require-executable (file)
  "Return FILE or signal an error if it is not executable."
  (unless (and file (file-executable-p file))
    (error "Executable not found: %s" file))
  file)

(defun agent-claude--has-statusline-key-p ()
  "Return non-nil if the current buffer has a `statusLine' JSON key."
  (when-let* ((settings (agent-claude--parse-current-json-object)))
    (gethash "statusLine" settings)))

(defun agent-claude--has-stop-hook-p ()
  "Return non-nil if the current buffer has a `Stop' hook."
  (when-let* ((settings (agent-claude--parse-current-json-object))
              (hooks (gethash "hooks" settings)))
    (and (hash-table-p hooks) (gethash "Stop" hooks))))

(defun agent-claude--has-notification-hook-p ()
  "Return non-nil if the current buffer has a configured Notification hook."
  (when-let* ((settings (agent-claude--parse-current-json-object))
              (hooks (gethash "hooks" settings))
              ((hash-table-p hooks))
              (entries (agent-claude--json-list
                        (gethash "Notification" hooks))))
    (cl-some
     (lambda (entry)
       (cl-some
        (lambda (hook)
          (and (hash-table-p hook)
               (string-match-p
                "notify-emacs-notification"
                (or (gethash "command" hook) ""))))
        (agent-claude--json-list (gethash "hooks" entry))))
     entries)))

(defun agent-claude--parse-current-json-object ()
  "Parse the current buffer as a JSON object, returning nil on failure."
  (save-excursion
    (goto-char (point-min))
    (condition-case nil
        (let ((data (json-parse-buffer)))
          (and (hash-table-p data) data))
      (error nil))))

;; Work around upstream bug: `claude-code--adjust-window-size-advice' crashes
;; when `claude-code--window-widths' is nil or void during redisplay.
(defvar claude-code--window-widths nil)
(unless (hash-table-p claude-code--window-widths)
  (setq claude-code--window-widths
        (make-hash-table :test 'eq :weakness 'key)))

;; Fix upstream scroll function.  Two problems:
;;
;; 1. `eat--synchronize-scroll-windows' only includes windows whose
;;    `window-point' equals the terminal cursor.  When eat modifies the
;;    buffer during a terminal redraw, Emacs can reset window-point to 1
;;    for non-selected windows.  Once that happens the equality check
;;    fails and the window is permanently excluded from sync.
;;
;; 2. The upstream conditional recenter (checking `pos-visible-in-window-p')
;;    can miss recenters when display state is stale.
;;
;; We fix both by re-including any desynchronized windows and always
;; recentering with `(recenter -1)'.  The override advice is installed
;; by `agent-claude-mode'.
(defun agent-claude--eat-synchronize-scroll (windows)
  "Keep the terminal cursor at the bottom of WINDOWS.
Re-include any windows showing this buffer that were excluded from
WINDOWS because their point drifted from the cursor, then
unconditionally recenter with `(recenter -1)'."
  (when (not buffer-read-only)
    (let ((cursor-pos (eat-term-display-cursor eat-terminal)))
      ;; Re-include windows that fell out of sync (point != cursor).
      (dolist (w (get-buffer-window-list nil nil t))
        (unless (memq w windows)
          (push w windows)))
      (dolist (window windows)
        (if (eq window 'buffer)
            (goto-char cursor-pos)
          (set-window-point window cursor-pos)
          (with-selected-window window
            (goto-char cursor-pos)
            (recenter -1)))))))

;;;;; Debug backtrace

(define-obsolete-function-alias 'agent-claude-debug-backtrace
  #'agent-debug-backtrace "0.2")

;;;;; Slack message routing

(define-obsolete-function-alias
  'agent-claude-act-on-slack-message #'agent-act-on-slack-message "0.2")
(define-obsolete-function-alias
  'agent-claude-debug-slack-message #'agent-act-on-slack-message "0.2")

;;;;; Handoff

(define-obsolete-function-alias 'agent-claude-handoff #'agent-handoff "0.2")
(define-obsolete-function-alias 'agent-claude-handoff-from-emacsclient
  #'agent-handoff-from-emacsclient "0.2")
(make-obsolete-variable 'agent-claude-handoff-file 'agent-handoff-files "0.2")

;;;;; Restart

(define-obsolete-function-alias 'agent-claude-restart #'agent-restart "0.2")

;;;;; Branch navigation

(defun agent-claude--session-headers (buffer &optional _descendants-of)
  "Return session headers for BUFFER's Claude project directory.
Return nil when the status file is unavailable, since the project
directory is only known from its transcript path.  DESCENDANTS-OF is
accepted for the `session-headers' slot contract and ignored: the scan
is already limited to one project directory and reads only each file's
first line."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((status (agent-claude--parse-status-file))
                  (transcript (plist-get status :transcript_path)))
        (agent-claude-cli-scan-session-headers
         (file-name-directory transcript))))))

(defun agent-claude--session-prompt (header)
  "Return HEADER enriched with its first prompt and timestamp."
  (agent-claude-cli-read-session-prompt header))

(defun agent-claude--prepare-fork (session-id from-dir to-dir)
  "Link SESSION-ID, recorded under FROM-DIR, into TO-DIR's Claude project.
Claude Code stores transcripts per project directory, so a fork that
runs in a different directory cannot see its parent session until the
transcript is linked into the new project."
  (agent-claude-cli-link-session-into-project session-id from-dir to-dir))

(define-obsolete-function-alias 'agent-claude-switch-branch
  #'agent-switch-branch "0.3")

(define-obsolete-function-alias 'agent-claude-create-branch
  #'agent-create-branch "0.3")

(defun agent-claude--current-session-id ()
  "Return the session ID of the current Claude buffer.
Signals an error if the status file is missing or incomplete."
  (let ((status (agent-claude--parse-status-file)))
    (unless status
      (user-error "No status file; is status polling enabled?"))
    (or (plist-get status :session_id)
        (user-error "Status file missing session_id"))))

;;;; Minor mode

(defvar agent-claude--saved-notification-function nil
  "Value of `claude-code-notification-function' before enabling the mode.")

(defconst agent-claude--start-hook-functions
  '(agent-setup-kill-on-exit
    agent-claude--capture-status-uuid
    agent-claude--capture-monet-key
    agent-claude-start-status-polling
    agent-claude-set-modeline
    agent--refresh-display-names
    agent-disable-scrollback-truncation
    agent-setup-scroll-keys
    agent-setup-snippet-keys
    agent-setup-session-keys
    agent--assign-session-key
    agent-claude--register-session-teardown)
  "Functions `agent-claude-mode' adds to `claude-code-start-hook'.")

(defconst agent-claude--event-hook-functions
  '(agent-claude--handle-notification
    agent-claude--handle-stop
    agent-claude--handle-session-state
    agent-claude--refresh-status-on-event)
  "Functions `agent-claude-mode' adds to `claude-code-event-hook'.
Each returns nil, so none of them hides an event from the others.")

(defconst agent-claude--event-hook-depth -90
  "Depth at which `agent-claude-mode' adds its `claude-code-event-hook' functions.
Claude Code runs that hook until a function returns non-nil, so a
function from another package that returns a value would hide every
later event.  Running first keeps the session state from depending on
that.  The 2026-11-07 case: agent-log's scrubber returned its timer on
every stop event, so sessions never learned that a turn had ended.")

;;;###autoload
;;;; Workaround for Claude clipping columns after long links (#37808)

(defvar-local agent-claude--table-overlays nil)
(defvar-local agent-claude--table-timer nil)
(defvar-local agent-claude--table-cache nil)

(defun agent-claude--table-update ()
  "Coalesce repaints while a clipped table is on screen."
  (when (and (claude-code--buffer-p (current-buffer))
             (not agent-claude--table-timer)
             (or agent-claude--table-overlays
                 (save-excursion
                   (goto-char (point-max))
                   (re-search-backward "^ *[┌├][─┬┼]+… *$"
                                       (max (point-min) (- (point-max) 65536)) t))))
    (setq agent-claude--table-timer
          (run-at-time 0.15 nil #'agent-claude--table-refresh (current-buffer)))))

(defun agent-claude--table-clear ()
  "Remove table displays and cancel pending work in this buffer."
  (when agent-claude--table-timer
    (cancel-timer agent-claude--table-timer)
    (setq agent-claude--table-timer nil))
  (mapc #'delete-overlay agent-claude--table-overlays)
  (setq agent-claude--table-overlays nil))

(defun agent-claude--table-refresh (buffer)
  "Display matching tables in BUFFER without editing terminal text."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (agent-claude--table-clear)
      (save-excursion
        (save-match-data
          (goto-char (max (point-min) (- (point-max) 65536)))
          (while (re-search-forward
                  "^ *[┌├][─┬┼]+… *\n\\(?: *[│├].*… *\n\\)+ *└[─┴]+… *$" nil t)
            (let* ((beg (match-beginning 0))
                   (end (match-end 0))
                   (box (match-string-no-properties 0))
                   (width (string-width (car (split-string box "\n")))))
              (when-let* ((rows (agent-claude--table-match box))
                          (text (agent-claude--table-render rows width)))
                (let ((ov (make-overlay beg end)))
                  (overlay-put ov 'evaporate t)
                  (overlay-put ov 'display text)
                  (push ov agent-claude--table-overlays))))))))))

(defun agent-claude--table-match (box)
  "Find a recent assistant table matching the header and row labels of BOX."
  (let* ((groups (split-string box "\n *├[─┼]+… *\n"))
         (full (string-match-p "^ *┌" box))
         (header (if full
                     (string-trim (or (cadr (split-string (pop groups) "│")) "")
                                  "[ \n]+" "[ …\n]+")
                   (when (string-match "\n *│ +\\([^│…(]+\\)" (car groups))
                     (string-trim (match-string 1 (car groups))))))
         (file (agent-claude--session-transcript (current-buffer)))
         (size (and file (file-attribute-size (file-attributes file))))
         (key (list file size box)))
    (when (and size header groups (or full (cdr groups)) (not (string-empty-p header)))
      (unless (equal key (car agent-claude--table-cache))
        (setq agent-claude--table-cache
              (cons key (agent-claude--table-search file header groups size (not full)))))
      (cdr agent-claude--table-cache))))

(defun agent-claude--table-search (file header groups size &optional tail)
  "Search FILE of SIZE bytes for a reply matching HEADER and GROUPS.
For TAIL, search by the first visible row label instead of the header."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file nil (max 0 (- size 8388608)) size)
    (goto-char (point-max))
    (let ((needle (encode-coding-string header 'utf-8))
          (case-fold-search nil))
      (catch 'found
        (while (search-backward needle nil t)
          (beginning-of-line)
          (let ((entry (agent-transcript-parse-line
                        (decode-coding-string
                         (buffer-substring (point) (line-end-position)) 'utf-8))))
            (when (equal (plist-get entry :type) "assistant")
              (dolist (part (agent-transcript-parts 'claude-code entry))
                (when (and (eq (plist-get part :kind) 'reply)
                           (not (plist-get part :sidechain)))
                  (when-let* ((rows (agent-claude--table-parse
                                     (plist-get part :text) (unless tail header) groups)))
                    (throw 'found rows)))))))
        nil))))

(defun agent-claude--table-parse (text header groups)
  "Match a Markdown table in TEXT against HEADER and visible row GROUPS."
  (let ((lines (split-string text "\n")) fence)
    (catch 'table
      (while lines
        (let ((line (string-trim (pop lines))))
          (cond
           ((string-match-p "^\\(?:\x60\x60\x60\\|~~~\\)" line)
            (setq fence (not fence)))
           ((and (not fence) (string-match-p "^|.*|$" line)
                 (string-match-p "^ *|[-: |]+| *$" (or (car lines) "")))
            (pop lines)
            (let ((rows (list (agent-claude--table-cells line))))
              (while (and lines (string-match-p "^ *|.*| *$" (car lines)))
                (push (agent-claude--table-cells (string-trim (pop lines))) rows))
              (setq rows (nreverse rows))
              (unless header
                (setq rows (cons (car rows) (last (cdr rows) (length groups)))))
              (when (and (or (null header) (equal header (caar rows)))
                         (= (length groups) (1- (length rows)))
                         (cl-every (lambda (row) (= (length row) (length (car rows))))
                                   rows)
                         (cl-every (lambda (row group)
                                     (and (not (string-empty-p (car row)))
                                          (string-match-p
                                           (concat "│ +" (regexp-quote (car row))
                                                   "\\(?: +\\|│\\|…\\)") group)))
                                   (cdr rows) groups))
                (throw 'table rows)))))))
      nil)))

(defun agent-claude--table-cells (line)
  "Return cells of LINE with HTTP links displayed by label."
  (mapcar
   (lambda (cell)
     (replace-regexp-in-string
      "\\[\\([^]\n]+\\)\\](\\(https?://[^ )\n]+\\))"
      (lambda (link)
        (let ((url (match-string 2 link)))
          (propertize (match-string 1 link) 'face 'link 'mouse-face 'highlight
                      'help-echo url 'agent-url url
                      'keymap (define-keymap "<mouse-1>" #'agent-claude--table-link))))
      (string-trim cell) t t))
   (split-string (substring line 1 -1) "|")))

(defun agent-claude--table-link (event)
  "Follow the displayed HTTP link clicked in EVENT."
  (interactive "e")
  (when-let* ((hit (posn-string (event-end event)))
              (url (get-text-property (cdr hit) 'agent-url (car hit))))
    (browse-url url)))

(defun agent-claude--table-wrap (cell width)
  "Wrap CELL to WIDTH columns, retaining link properties."
  (let (lines)
    (while (> (string-width cell) width)
      (let* ((limit (max 1 (length (truncate-string-to-width cell width))))
             (cut (or (cl-position ?\s cell :end limit :from-end t) limit)))
        (push (substring cell 0 cut) lines)
        (setq cell (string-trim-left (substring cell cut)))))
    (nreverse (cons cell lines))))

(defun agent-claude--table-render (rows width)
  "Fit ROWS into WIDTH columns by sharing space among the widest cells."
  (let* ((n (length (car rows)))
         (space (- width (* 3 n) 1))
         (sizes (apply #'cl-mapcar (lambda (&rest cells)
                                     (apply #'max 4 (mapcar #'string-width cells)))
                       rows)))
    (when (>= space (* n 4))
      (let ((cap 4))
        (while (and (< cap (apply #'max sizes))
                    (<= (cl-loop for size in sizes sum (min size (1+ cap))) space))
          (cl-incf cap))
        (setq sizes (mapcar (lambda (size) (min size cap)) sizes)))
      (let ((rule (mapconcat (lambda (size) (make-string (+ size 2) ?─)) sizes "┼"))
            output)
        (dolist (row rows)
          (when output (push (concat "├" rule "┤") output))
          (let ((columns (cl-mapcar #'agent-claude--table-wrap row sizes)))
            (while (seq-some #'identity columns)
              (push (concat "│ " (mapconcat
                                  #'identity
                                  (cl-mapcar
                                   (lambda (column size)
                                     (let ((s (or (car column) "")))
                                       (concat s (make-string (- size (string-width s)) ?\s))))
                                   columns sizes) " │ ") " │") output)
              (setq columns (mapcar #'cdr columns)))))
        (string-join (nreverse output) "\n")))))

(define-minor-mode agent-claude-mode
  "Global minor mode wiring `claude-code' sessions into agent.
Owns every hook, advice, and timer the Claude backend installs;
nothing is installed when the file is loaded while the mode is off.
Loading it again while the mode is on installs them again, each once.
Disabling removes them symmetrically and restores
`claude-code-notification-function'."
  :global t
  :group 'agent-claude
  (if agent-claude-mode
      (agent-claude--mode-enable)
    (agent-claude--mode-disable)))

(defun agent-claude--mode-enable ()
  "Turn the Claude backend on.
Do what must happen once each time the mode is turned on: delete stale
files, save `claude-code-notification-function' before replacing it,
turn `agent-scroll-keys-global-mode' on and bring the sessions already
running under the mode.  Everything that can be installed any number of
times is left to `agent-claude--install'."
  (agent-claude--sweep-stale-status-files)
  (agent-claude--delete-stale-session-settings)
  (setq agent-claude--saved-notification-function
        claude-code-notification-function)
  (setq claude-code-notification-function #'claude-code-default-notification)
  (agent-claude--install)
  (agent-scroll-keys-global-mode 1)
  (agent-setup-scroll-keys-in-existing-buffers)
  (agent-setup-session-keys-in-existing-buffers)
  (agent-claude--register-existing-session-teardowns))

(defconst agent-claude--hooks
  (append
   (mapcar (lambda (function)
             (list 'claude-code-event-hook function
                   agent-claude--event-hook-depth))
           agent-claude--event-hook-functions)
   (mapcar (lambda (function) (list 'claude-code-start-hook function))
           agent-claude--start-hook-functions)
   '((eat-update-hook agent-claude--table-update)
     (doom-modeline-mode-hook agent-claude--reapply-modelines)
     (agent-session-derived-status-functions agent-claude--derived-status)
     (claude-code-process-environment-functions agent-claude-account-env)
     (claude-code-process-environment-functions agent-claude--status-uuid-env)
     (claude-code-process-environment-functions agent-claude--server-env)
     (claude-code-process-environment-functions
      agent-claude--sync-theme-before-start)
     ;; Last, so an entry another function sets, such as monet's
     ;; CLAUDE_CODE_SSE_PORT, precedes the bare name and wins.
     (claude-code-process-environment-functions
      agent-claude--parent-session-env 90)))
  "The hooks of `agent-claude-mode', each a list (HOOK FUNCTION [DEPTH]).
These are the arguments of `add-hook', so the functions go on the global
value of each hook, in this order.")

(defconst agent-claude--shared-hooks
  '((kill-buffer-query-functions agent-protect-buffer))
  "The hooks `agent-claude-mode' shares with `agent-codex-mode'.
Each is a list as in `agent-claude--hooks'.  Turning the mode off
removes them only while that mode is off too.")

(defconst agent-claude--advice
  '((claude-code--start :around agent-claude--start-with-session-settings)
    (claude-code-handle-hook
     :filter-args agent-claude--route-hook-to-current-name)
    (claude-code--eat-send-return :before agent-claude--note-user-submission)
    (claude-code--vterm-send-return :before agent-claude--note-user-submission)
    (claude-code--do-send-command :before agent-claude--note-submission)
    (claude-code-send-escape
     :around agent-claude--send-escape-in-current-buffer)
    (claude-code--eat-synchronize-scroll
     :override agent-claude--eat-synchronize-scroll))
  "The advice of `agent-claude-mode', each a list of arguments.
The arguments are those of `advice-add'.")

(defun agent-claude--install ()
  "Install everything the mode needs while it is on, each thing once.
That is its hooks, its advice and, once monet is loaded, what
`agent-claude--monet-install' installs.  Calling this again changes
nothing but the timer of monet's part, so the end of this file calls it
when the file is loaded while the mode is on: an Emacs that turned the
mode on with an older version of the file then has what this version
installs, without the mode being toggled.  What must happen once each
time the mode is turned on is in `agent-claude--mode-enable' and is
never done by loading the file."
  (dolist (arguments (append agent-claude--hooks agent-claude--shared-hooks))
    (apply #'add-hook arguments))
  (dolist (arguments agent-claude--advice)
    (apply #'advice-add arguments))
  (if (featurep 'monet)
      (agent-claude--monet-install)
    (with-eval-after-load 'monet
      (when agent-claude-mode (agent-claude--monet-install)))))

(defun agent-claude--route-hook-to-current-name (args)
  "Return hook ARGS naming the session buffer by its current name.
ARGS are those of `claude-code-handle-hook', whose second is the buffer
name the CLI was started under.  A session renamed since then answers
to its new name."
  (append (list (car args) (agent-session-current-name (cadr args)))
          (cddr args)))

(defun agent-claude--register-existing-session-teardowns ()
  "Register teardown for Claude buffers that predate mode enablement."
  (dolist (buf (claude-code--find-all-claude-buffers))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (agent-claude--register-session-teardown)))))

(defun agent-claude--mode-disable ()
  "Remove Claude backend hooks, advice, and timers."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer (agent-claude--table-clear)))
  (setq claude-code-notification-function
        agent-claude--saved-notification-function)
  (pcase-dolist (`(,hook ,function . ,_) agent-claude--hooks)
    (remove-hook hook function))
  (unless (bound-and-true-p agent-codex-mode)
    (pcase-dolist (`(,hook ,function . ,_) agent-claude--shared-hooks)
      (remove-hook hook function))
    (agent-scroll-keys-global-mode -1))
  (pcase-dolist (`(,symbol ,_how ,function) agent-claude--advice)
    (advice-remove symbol function))
  (agent-claude--monet-remove)
  (agent-claude-stop-usage-polling))

;;;; Loading again

;; The mode's own function runs only when the mode is toggled.  Loading
;; this file again while the mode is on, as when the package is updated
;; in a running Emacs, therefore installs what this version needs.
(when agent-claude-mode
  (agent-claude--install))

(provide 'agent-claude)
;;; agent-claude.el ends here
