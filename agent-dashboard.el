;;; agent-dashboard.el --- Open sessions in one list, to act on -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; Author: Pablo Stafforini
;; URL: https://github.com/benthamite/agent
;; Version: 0.1
;; Package-Requires: ((emacs "30.0") (agent "0.1"))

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

;; `agent-dashboard' lists every open session on a line of its own: its
;; state and for how long, its name and account, and what it waits for
;; or is doing.  The session at point is acted on from the list, without
;; going to it: a reply is written and sent, a dialog on its screen is
;; answered with one key, and the session is snoozed or exited.  A
;; preview below the list shows in full what the session last wrote, so
;; that what it asks can be read before it is answered.
;;
;; The list reads what `agent.el' knows of each session and sets none of
;; it.  What a session waits for is, first, a dialog its backend reads
;; off its screen; else, while it works, the status it published or the
;; one derived from its activity; else what the status line of its last
;; reply says, a status it published that is still current, or the last
;; line of that reply.
;;
;; Two guards keep a key pressed in the list from answering what was
;; never read.  A reply is sent only while its session is where it was
;; when the reply was begun, and a dialog is answered only while it
;; reads as the preview shows it and has been there for a moment.
;;
;; A session that has been dealt with leaves the place of those that
;; need the user, and point stays on its line, where the next one comes.

;;; Code:

(require 'cl-lib)
(require 'iso8601)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'agent)

(declare-function agent-auto-session-task-title "agent-auto" (buffer))
(declare-function gfm-view-mode "markdown-mode" ())
(declare-function hl-line-highlight "hl-line" ())

;;;; Options and faces

(defgroup agent-dashboard nil
  "A list of the open AI sessions, to act on them from one place."
  :group 'agent)

(defcustom agent-dashboard-preview t
  "Non-nil means `agent-dashboard' opens the preview along with the list.
The preview shows, below the list, what the session at point last wrote,
in full.  With nil it opens once a key that scrolls it is pressed in the
list."
  :type 'boolean
  :group 'agent-dashboard)

(defface agent-dashboard-dialog
  '((t :inherit warning))
  "Face for the word that marks a session whose screen shows a dialog."
  :group 'agent-dashboard)

;;;; Variables

(defconst agent-dashboard--buffer-name "*agent-dashboard*"
  "Name of the buffer that lists the open sessions.")

(defconst agent-dashboard--preview-buffer-name "*agent-dashboard-preview*"
  "Name of the buffer that shows what the session at point last wrote.")

(defconst agent-dashboard--refresh-interval 2
  "Seconds between looks at the sessions while the dashboard is in sight.")

(defconst agent-dashboard--redraw-interval 15
  "Seconds after which the dashboard is drawn again whatever has changed.
The time a session has been in its state advances by itself, and a reply
can be written with no event to tell of it.")

(defconst agent-dashboard--soon 0.7
  "Seconds before the dashboard is drawn again after a key went to a session.
The session's screen shows what the key did only once its program has
read it.")

(defconst agent-dashboard--follow-delay 0.1
  "Seconds of idleness after which the preview follows point.")

(defconst agent-dashboard--read-seconds 0.75
  "Seconds a dialog must have been in the preview before a key answers it.
The time runs from when the preview began to show the dialog, and again
from each key refused for it, so that a key pressed twice, or held down,
never answers a dialog that has only just come into sight.")

(defconst agent-dashboard--release-seconds 10
  "Seconds for which point does not follow a session just dealt with.
See `agent-dashboard--release'.  A session takes a moment to show what a
key sent to it did, so the time covers that moment and little more.")

(defconst agent-dashboard--prompt-lines 12
  "Lines of a session's last prompt that the preview shows at most.")

(defconst agent-dashboard--orders
  '((attention . "attention") (changed . "latest change")
    (started . "latest start"))
  "The orders the dashboard lists sessions in, each with the name it shows.
`attention' puts first what needs the user soonest: a session whose
screen shows a dialog, then one that waits, one that waits while
background work runs, one whose state is not known and one that works,
with the snoozed ones after all the others; among equals, the one that
changed state last comes first.  `changed' lists the session that
changed state last first, and `started' the one that was started last.")

(defvar-local agent-dashboard--order 'attention
  "The order the dashboard lists sessions in, from `agent-dashboard--orders'.")

(defvar-local agent-dashboard--drawn-rows nil
  "The rows the dashboard last drew, as `agent-dashboard--read-rows' made them.")

(defvar-local agent-dashboard--signature nil
  "What `agent-dashboard--signature' made of the rows last drawn.")

(defvar-local agent-dashboard--drawn-at nil
  "When the dashboard was last drawn, as a float time, or nil.")

(defvar-local agent-dashboard--failure nil
  "Why the dashboard could not be refreshed the last time, or nil.")

(defvar-local agent-dashboard--timer nil
  "The timer that keeps this dashboard buffer current.")

(defvar-local agent-dashboard--follow-timer nil
  "The timer that has the preview follow point in this dashboard buffer.")

(defvar-local agent-dashboard--released nil
  "The session just dealt with from this dashboard buffer, and when.
A cons of the session buffer and a float time, or nil.  See
`agent-dashboard--release'.")

(defvar-local agent-dashboard--fitted-rows nil
  "How many sessions the list had when its window was last given its size.")

(defvar agent-dashboard--transcripts (make-hash-table :test #'eq :weakness 'key)
  "What was last read of each session's transcript, by session buffer.
Each value is as `agent-dashboard--transcript' returns it.")

(defvar-local agent-dashboard--preview-session nil
  "The session buffer whose preview this buffer shows, or nil.")

(defvar-local agent-dashboard--preview-dialog nil
  "The text of the dialog this preview buffer shows, or nil.")

(defvar-local agent-dashboard--preview-dialog-since nil
  "When this preview buffer began to show its dialog, as a float time.
A key refused for the dialog starts the time again.  Nil when the buffer
shows no dialog.  See `agent-dashboard--read-seconds'.")

(defvar-local agent-dashboard--preview-turn nil
  "The turn this preview buffer shows, or nil.
As `agent-dashboard--preview-content' returns it.")

(defvar-local agent-dashboard--preview-shown nil
  "The text this preview buffer was last given.")

(defvar-local agent-dashboard--reply-session nil
  "The session buffer that the reply written in this buffer goes to.")

(defvar-local agent-dashboard--reply-basis nil
  "Where its session stood when the reply written in this buffer was begun.
As `agent-dashboard--reply-basis' returns it.  The reply is sent only
while the session still stands there.")

;;;; Mode and command

(defvar-keymap agent-dashboard-mode-map
  :doc "Keymap for `agent-dashboard-mode'."
  :parent tabulated-list-mode-map)

;; The keys are set outside the `defvar-keymap', whose value form runs
;; only the first time: loading the package again in a running Emacs, as
;; an update does, would otherwise leave the keymap with the keys of the
;; old code.  Keys the user bound in the keymap stay.
(keymap-set agent-dashboard-mode-map "RET" #'agent-dashboard-visit)
(keymap-set agent-dashboard-mode-map "SPC" #'agent-dashboard-scroll-preview)
(keymap-set agent-dashboard-mode-map "DEL"
            #'agent-dashboard-scroll-preview-back)
(keymap-set agent-dashboard-mode-map "S-SPC"
            #'agent-dashboard-scroll-preview-back)
(keymap-set agent-dashboard-mode-map "r" #'agent-dashboard-reply)
(dolist (digit '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9"))
  (keymap-set agent-dashboard-mode-map digit #'agent-dashboard-answer))
(keymap-set agent-dashboard-mode-map "y" #'agent-dashboard-answer-yes)
(keymap-set agent-dashboard-mode-map "n" #'agent-dashboard-answer-no)
(keymap-set agent-dashboard-mode-map "z" #'agent-dashboard-toggle-snooze)
(keymap-set agent-dashboard-mode-map "x" #'agent-dashboard-exit)
(keymap-set agent-dashboard-mode-map "X" #'agent-dashboard-exit-without-skills)
(keymap-set agent-dashboard-mode-map "c" #'agent-new-session)
(keymap-set agent-dashboard-mode-map "o" #'agent-dashboard-next-order)
(keymap-set agent-dashboard-mode-map "g" #'agent-dashboard-refresh)
(keymap-set agent-dashboard-mode-map "q" #'agent-dashboard-quit)

(define-derived-mode agent-dashboard-mode tabulated-list-mode "Agent-Dashboard"
  "Mode of the buffer in which `agent-dashboard' lists the open sessions.
Each line is a session, and these keys act on the one at point:

\\<agent-dashboard-mode-map>\\[agent-dashboard-visit] goes to it, in this window.
\\[agent-dashboard-reply] opens a buffer to write it a reply.
A digit answers the dialog on its screen with that option, and
\\[agent-dashboard-answer-yes] and \\[agent-dashboard-answer-no] with the option that says Yes or No.
\\[agent-dashboard-toggle-snooze] snoozes or unsnoozes it.
\\[agent-dashboard-exit] exits it, and \\[agent-dashboard-exit-without-skills] exits it without its before-exit skills.
\\[agent-new-session] writes the first prompt of a new session like it.
\\[agent-dashboard-scroll-preview] and \\[agent-dashboard-scroll-preview-back] scroll its preview, or open it.

\\[agent-dashboard-next-order] lists the sessions in the next order, \\[agent-dashboard-refresh] draws the
list again and \\[agent-dashboard-quit] leaves it.

Once a session is replied to, answered, snoozed or exited, point stays
on its line, where the next session comes.

\\{agent-dashboard-mode-map}"
  (setq tabulated-list-padding 1
        tabulated-list-sort-key nil
        mode-line-process '(:eval (agent-dashboard--mode-line)))
  (hl-line-mode 1)
  (agent-dashboard--setup))

(defun agent-dashboard--setup ()
  "Give the current buffer what a dashboard buffer needs besides its mode.
That is its local settings, its hooks and its timer.  A compose buffer
opened from it goes below the preview, and a new session written from it
is like the one at point, whether `agent-new-session' is called by its
key here or from the menu.  This runs when the mode is turned on, and
again in an open dashboard when this library is loaded again, as an
update does: each setting is then made once more and the timer replaced."
  (setq-local revert-buffer-function #'agent-dashboard--revert
              agent--compose-display-action-function
              #'agent-dashboard--compose-action
              agent--new-session-context-function
              #'agent-dashboard--new-session-context)
  (add-hook 'post-command-hook #'agent-dashboard--follow-point nil t)
  (add-hook 'kill-buffer-hook #'agent-dashboard--teardown nil t)
  (add-hook 'change-major-mode-hook #'agent-dashboard--cancel-timer nil t)
  (agent-dashboard--install-timer))

;;;###autoload
(defun agent-dashboard ()
  "List the open sessions with what each waits for, to act on them from here.
Each session has a line: its state and for how long, its name, its
account and what it waits for or is doing.  The sessions that need you
come first, and \\<agent-dashboard-mode-map>\\[agent-dashboard-next-order] lists them by their latest change or their
latest start instead.  A preview below the list shows what the session
at point last wrote, unless `agent-dashboard-preview' is nil.

The keys of `agent-dashboard-mode' act on the session at point without
going to it: \\[agent-dashboard-reply] replies, a digit answers a dialog, \\[agent-dashboard-toggle-snooze] snoozes and
\\[agent-dashboard-exit] exits.  The list keeps itself current while it is in sight."
  (interactive)
  (pop-to-buffer (get-buffer-create agent-dashboard--buffer-name)
                 '((display-buffer-reuse-window display-buffer-same-window)))
  (unless (derived-mode-p 'agent-dashboard-mode)
    (agent-dashboard-mode))
  (agent-dashboard--draw)
  (when agent-dashboard-preview
    (agent-dashboard--show-preview)))

(defun agent-dashboard--mode-line ()
  "Return what the mode line says of the current dashboard buffer.
That is the order of its list, and why the list could not be refreshed
when the last try failed."
  (concat
   (format " by %s"
           (if tabulated-list-sort-key
               (format "column %s" (car tabulated-list-sort-key))
             (alist-get agent-dashboard--order agent-dashboard--orders)))
   (if agent-dashboard--failure
       (propertize (format " [not refreshed: %s]" agent-dashboard--failure)
                   'face 'error)
     "")))

(defun agent-dashboard--revert (&rest _)
  "Draw the current dashboard buffer again, for `revert-buffer'."
  (agent-dashboard--draw))

(defun agent-dashboard--teardown ()
  "Stop the timers of the dashboard buffer being killed and drop its preview."
  (agent-dashboard--cancel-timer)
  (when (timerp agent-dashboard--follow-timer)
    (cancel-timer agent-dashboard--follow-timer))
  (agent-dashboard--close-preview)
  (when-let* ((preview (get-buffer agent-dashboard--preview-buffer-name)))
    (kill-buffer preview)))

;;;; What the list shows

(defun agent-dashboard--read-rows ()
  "Return what the dashboard shows of each open session, as a list of rows.
A row is the plist `agent-dashboard--row' returns."
  (mapcar #'agent-dashboard--row
          (seq-uniq (seq-filter #'buffer-live-p (agent--find-all-buffers)))))

(defun agent-dashboard--row (buffer)
  "Return what the dashboard shows of session BUFFER, as a plist.
`:buffer' is BUFFER and `:name' the name it goes by.  `:state' is its
display state, as `agent-session-display-state' returns it, `:snoozed'
whether it is snoozed, and `:changed-at', `:waiting-at' and
`:started-at' the times its state last changed, it last began to wait
and it started.  `:dialog' is the text of a dialog its screen shows in
place of the input box, with `:options' the digits that choose among its
options and `:labels' an alist of each digit to its option's label.
`:status' is one line saying what it waits for or does, and `:task' the
title of the Org task it works on.  Each is nil when there is none."
  (let* ((screen (agent-dashboard--screen buffer))
         (state (agent-session-display-state buffer))
         (dialog (agent-dashboard--dialog-card screen)))
    (list :buffer buffer
          :name (agent-display-name buffer)
          :state state
          :snoozed (and (agent-session-snoozed-p buffer) t)
          :changed-at (buffer-local-value 'agent--session-state-changed-at
                                          buffer)
          :waiting-at (buffer-local-value
                       'agent--session-last-waiting-event-at buffer)
          :started-at (buffer-local-value 'agent--session-started-at buffer)
          :dialog dialog
          :options (and dialog (plist-get screen :options))
          :labels (and dialog (plist-get screen :labels))
          :status (agent-dashboard--status buffer state screen)
          :task (agent-dashboard--task buffer))))

(defun agent-dashboard--screen (buffer)
  "Return what the screen of session BUFFER shows, as its backend reads it.
See `agent-session-screen-state'.  When the screen cannot be read the
plist holds only `:error', the reason, which the list then shows."
  (condition-case err
      (agent-session-screen-state buffer)
    (error (list :error (error-message-string err)))))

(defun agent-dashboard--dialog-card (screen)
  "Return the text of the dialog that SCREEN shows, or nil when it shows none.
SCREEN is as `agent-session-screen-state' returns it.  A dialog with no
text cannot be shown, so it cannot be answered from the list either, and
counts as none."
  (when-let* (((plist-get screen :dialog))
              (card (plist-get screen :card))
              ((not (string-blank-p card))))
    card))

(defun agent-dashboard--status (buffer state screen)
  "Return one line saying what session BUFFER waits for or does.
STATE is its display state and SCREEN what `agent-dashboard--screen'
returned for it.  A dialog on its screen comes first, whatever STATE is.
A working session does what `agent-session-state-summary' says, and any
other waits for what `agent-dashboard--waiting-status' finds.  When its
screen or its transcript cannot be read, the line says why."
  (condition-case err
      (let ((dialog (agent-dashboard--dialog-card screen)))
        (cond ((plist-get screen :error)
               (agent-dashboard--unread (plist-get screen :error)))
              (dialog (agent-dashboard--dialog-status dialog))
              ((eq state 'busy) (or (agent-session-state-summary buffer) ""))
              (t (agent-dashboard--waiting-status buffer))))
    (error (agent-dashboard--unread (error-message-string err)))))

(defun agent-dashboard--unread (reason)
  "Return the status line of a session that could not be read for REASON."
  (propertize (format "Not read: %s" (agent-dashboard--one-line reason))
              'face 'error))

(defun agent-dashboard--dialog-status (card)
  "Return the status line of a session whose screen shows the dialog CARD.
It gives the first two lines of the dialog that say something."
  (let ((label (propertize "Dialog:" 'face 'agent-dashboard-dialog))
        (lines (seq-take (agent-dashboard--card-lines card) 2)))
    (if lines
        (concat label " " (string-join lines " · "))
      label)))

(defun agent-dashboard--card-lines (card)
  "Return the lines of dialog text CARD that say what it asks, each on one line.
A blank line says nothing, and neither does one with no letter or digit,
such as a rule.  The numbered options are left out, since the preview
shows them, unless the dialog has no other line."
  (let ((lines (seq-filter (lambda (line) (string-match-p "[[:alnum:]]" line))
                           (mapcar #'agent-dashboard--one-line
                                   (split-string card "\n")))))
    (or (seq-remove #'agent-dashboard--option-line-p lines)
        lines)))

(defun agent-dashboard--option-line-p (line)
  "Return non-nil when LINE of a dialog is one of its numbered options."
  (string-match-p "\\`[^[:alnum:]]*[0-9]+\\.[ \t]" line))

(defun agent-dashboard--one-line (text)
  "Return TEXT on one line, each run of whitespace in it made one space."
  (string-trim (replace-regexp-in-string "[ \t\n\r\f\v]+" " " text)))

(defun agent-dashboard--waiting-status (buffer)
  "Return what session BUFFER, which is not working, waits for.
That is what the status line of its last reply says; else a status its
agent published that is still current; else the last line of that reply;
else nothing."
  (let ((reply (plist-get (plist-get (agent-dashboard--transcript buffer)
                                     :reply)
                          :text)))
    (or (and reply (agent-dashboard--status-line-text
                    (agent--reply-text-status reply)))
        (agent-dashboard--published-status buffer)
        (and reply (agent-dashboard--last-line reply))
        "")))

(defun agent-dashboard--status-line-text (status)
  "Return how the dashboard words STATUS, a reply's status line, or nil.
STATUS is as `agent-session-reply-status' returns it, or nil."
  (when status
    (let ((detail (agent-dashboard--one-line (plist-get status :detail))))
      (pcase (plist-get status :status)
        ('waiting (if (string-empty-p detail) "Waiting on you" detail))
        ('done (agent-dashboard--labelled "Done" detail))
        ('pending-verification (agent-dashboard--labelled "Verify" detail))
        ('in-progress (agent-dashboard--labelled "In progress" detail))))))

(defun agent-dashboard--labelled (label detail)
  "Return LABEL, followed by a colon and DETAIL unless DETAIL is empty."
  (if (string-empty-p detail)
      label
    (concat label ": " detail)))

(defun agent-dashboard--published-status (buffer)
  "Return the status the agent of session BUFFER published, while current.
It is current until the next prompt, as `agent--session-status' has it.
Nil when there is none."
  (when-let* ((status (buffer-local-value 'agent--session-published-status
                                          buffer))
              ((not (buffer-local-value
                     'agent--session-published-status-stale buffer)))
              (line (agent-dashboard--one-line status))
              ((not (string-empty-p line))))
    line))

(defun agent-dashboard--last-line (text)
  "Return the last line of TEXT that is not blank, trimmed, or nil."
  (seq-find (lambda (line) (not (string-empty-p line)))
            (nreverse (mapcar #'string-trim (split-string text "\n")))))

(defun agent-dashboard--task (buffer)
  "Return the title of the Org task session BUFFER works on, or nil.
`agent-auto' links sessions to tasks, so there is none while it is not
loaded."
  (and (fboundp 'agent-auto-session-task-title)
       (agent-auto-session-task-title buffer)))

(defun agent-dashboard--signature (rows)
  "Return what of ROWS calls for drawing the list again once it changes."
  (mapcar (lambda (row)
            (mapcar (lambda (key) (plist-get row key))
                    '(:buffer :name :state :snoozed :changed-at :waiting-at
                      :dialog :status :task)))
          rows))

;;;; What a session last wrote

(defun agent-dashboard--transcript (buffer)
  "Return what the dashboard shows of the transcript of session BUFFER.
A plist.  `:reply' is the last prose its agent wrote and `:prompt' the
last prompt it was given, each a plist of `:text' and `:timestamp', or
nil.  `:unanswered' is non-nil when that prompt came after that reply.
`:last' is a cons of the role and the time of the last message either of
the two wrote.  `:lost' is why the conversation cannot be found, when
the backend says that it cannot.  `:key' identifies what was read: the
conversation, the size of its transcript and when that last changed.

Nil when the backend of BUFFER reads no transcripts or BUFFER has none
yet.  The transcript is read again only once its key has changed, and
then from its end, as `agent-session-last-reply' reads it."
  (when-let* ((reader (agent--session-history-reader buffer))
              (probe (funcall reader buffer 0)))
    (let ((key (list (plist-get probe :session) (plist-get probe :size)
                     (plist-get probe :modified) (plist-get probe :lost)))
          (known (gethash buffer agent-dashboard--transcripts)))
      (if (equal key (plist-get known :key))
          known
        (puthash buffer (agent-dashboard--read-transcript buffer reader key)
                 agent-dashboard--transcripts)))))

(defun agent-dashboard--read-transcript (buffer reader key)
  "Return what the end of session BUFFER's transcript holds, read with READER.
READER is the `:session-history' function of the session's backend and
KEY what identifies the transcript now.  The value is as
`agent-dashboard--transcript' documents."
  (if-let* ((lost (nth 3 key)))
      (list :key key :lost lost)
    (let ((messages (agent-dashboard--recent-messages buffer reader)))
      (list :key key
            :reply (agent--last-message messages "assistant")
            :prompt (agent--last-message messages "user")
            :unanswered (agent-dashboard--unanswered-p messages)
            :last (agent-dashboard--last-turn messages)))))

(defun agent-dashboard--recent-messages (buffer reader)
  "Return the messages at the end of session BUFFER's transcript, oldest first.
READER reads them, `agent--reply-chunk-bytes' at a time going back,
until they hold a prompt and a reply or `agent--reply-max-bytes' bytes
were read."
  (let ((before nil) (spent 0) (messages nil) (done nil))
    (while (not done)
      (let ((history (funcall reader buffer agent--reply-chunk-bytes before)))
        (setq messages (append (plist-get history :messages) messages)
              before (plist-get history :before)
              spent (+ spent agent--reply-chunk-bytes)
              done (or (null before) (zerop before)
                       (>= spent agent--reply-max-bytes)
                       (and (agent-dashboard--last-position messages "user")
                            (agent-dashboard--last-position messages
                                                            "assistant"))))))
    messages))

(defun agent-dashboard--last-position (messages role)
  "Return the position in MESSAGES of the last message of ROLE, or nil."
  (cl-position role messages :from-end t :test #'equal
               :key (lambda (message) (plist-get message :role))))

(defun agent-dashboard--unanswered-p (messages)
  "Return non-nil when the last prompt in MESSAGES came after the last reply."
  (when-let* ((prompt (agent-dashboard--last-position messages "user")))
    (let ((reply (agent-dashboard--last-position messages "assistant")))
      (or (null reply) (> prompt reply)))))

(defun agent-dashboard--last-turn (messages)
  "Return the role and the time of the last prompt or reply in MESSAGES.
The value is a cons of the two, or nil when MESSAGES hold neither."
  (when-let* ((message (seq-find
                        (lambda (message)
                          (member (plist-get message :role)
                                  '("user" "assistant")))
                        (reverse messages))))
    (cons (plist-get message :role) (plist-get message :time))))

;;;; Drawing the list

(defun agent-dashboard--draw (&optional rows)
  "Draw the list in the current buffer, which is the dashboard's.
ROWS are what to draw, as `agent-dashboard--read-rows' returns them, and
are read now when nil.  Point stays on its session, in the buffer and in
each window that shows it, and the preview is brought up to date."
  (let* ((rows (or rows (agent-dashboard--read-rows)))
         (tasks (seq-some (lambda (row) (plist-get row :task)) rows)))
    (setq agent-dashboard--drawn-rows rows
          agent-dashboard--signature (agent-dashboard--signature rows)
          agent-dashboard--drawn-at (float-time)
          agent-dashboard--failure nil
          tabulated-list-format (agent-dashboard--format rows tasks)
          tabulated-list-entries (mapcar (lambda (row)
                                           (agent-dashboard--entry row tasks))
                                         (agent-dashboard--sorted rows)))
    (agent-dashboard--drop-lost-sort-key)
    (tabulated-list-init-header)
    (agent-dashboard--print)
    (agent-dashboard--fit-list)
    (agent-dashboard--update-preview)))

(defun agent-dashboard--format (rows tasks)
  "Return the `tabulated-list-format' whose columns fit ROWS.
TASKS non-nil adds the column of the tasks that sessions work on."
  (vconcat
   (list (list "State" 14 #'agent-dashboard--state-before-p)
         (list "For" 5 #'agent-dashboard--age-before-p :right-align t)
         (list "Session"
               (agent-dashboard--width rows #'agent-dashboard--session-cell
                                       12 44)
               t)
         (list "Account"
               (agent-dashboard--width rows #'agent-dashboard--account-cell
                                       7 16)
               t))
   (when tasks
     (list (list "Task"
                 (agent-dashboard--width rows #'agent-dashboard--task-cell
                                         4 30)
                 t)))
   (list (list "Status" 0 nil))))

(defun agent-dashboard--width (rows cell least most)
  "Return the width of a column that holds what CELL returns for each of ROWS.
CELL is called with a row and returns the text shown for it.  The width
is that of the widest text, and no less than LEAST nor more than MOST."
  (min most
       (max least
            (apply #'max 0 (mapcar (lambda (row)
                                     (string-width (funcall cell row)))
                                   rows)))))

(defun agent-dashboard--session-cell (row)
  "Return the text that names the session of ROW: its icon and its name."
  (agent--session-label-base (plist-get row :buffer)))

(defun agent-dashboard--account-cell (row)
  "Return the name of the account the session of ROW runs under, or \"\"."
  (agent--session-account-name (plist-get row :buffer)))

(defun agent-dashboard--task-cell (row)
  "Return the title of the task the session of ROW works on, or \"\"."
  (or (plist-get row :task) ""))

(defun agent-dashboard--entry (row tasks)
  "Return the element of `tabulated-list-entries' that shows ROW.
TASKS non-nil means the list has the column of tasks.  The cells of a
snoozed session are dimmed."
  (let ((cells (append (list (agent-dashboard--state-cell row)
                             (or (agent--session-state-age
                                  (plist-get row :buffer))
                                 "")
                             (agent-dashboard--session-cell row)
                             (agent-dashboard--account-cell row))
                       (and tasks (list (agent-dashboard--task-cell row)))
                       (list (plist-get row :status)))))
    (list (plist-get row :buffer)
          (vconcat (if (plist-get row :snoozed)
                       (cons (car cells)
                             (mapcar #'agent-dashboard--dimmed (cdr cells)))
                     cells)))))

(defun agent-dashboard--state-cell (row)
  "Return the text of the state of ROW, in the face the switcher gives it."
  (propertize (concat (pcase (plist-get row :state)
                        ('waiting "waiting")
                        ('background-waiting "waiting+bg")
                        ('busy "working")
                        (_ "unknown"))
                      (if (plist-get row :snoozed) " (z)" ""))
              'face (agent--session-face (plist-get row :buffer)
                                         (plist-get row :state))))

(defun agent-dashboard--dimmed (text)
  "Return a copy of TEXT in the face `shadow', behind the faces it has."
  (let ((copy (copy-sequence text)))
    (add-face-text-property 0 (length copy) 'shadow t copy)
    copy))

(defun agent-dashboard--drop-lost-sort-key ()
  "Stop sorting by a column that the list no longer has.
The column of tasks comes and goes with the sessions that work on one."
  (when (and tabulated-list-sort-key
             (not (seq-some (lambda (column)
                              (equal (car column)
                                     (car tabulated-list-sort-key)))
                            tabulated-list-format)))
    (setq tabulated-list-sort-key nil)))

(defun agent-dashboard--print ()
  "Print the list, leaving the buffer and each window that shows it as it was.
Point stays on its session, in the buffer and in each window, and each
window starts at the line it started at.  A session that is gone leaves
point on the line it was on.  The line that `hl-line-mode' marks is
marked again, since printing from a timer runs no command that would."
  (let ((place (agent-dashboard--place (point)))
        (views (mapcar #'agent-dashboard--view
                       (get-buffer-window-list nil nil t))))
    (tabulated-list-print)
    (goto-char (agent-dashboard--place-position place))
    (mapc #'agent-dashboard--restore-view views)
    (agent-dashboard--forget-release)
    (when (bound-and-true-p hl-line-mode)
      (save-excursion
        (goto-char (agent-dashboard--point))
        (hl-line-highlight)))))

(defun agent-dashboard--view (window)
  "Return what WINDOW shows of the list in the current buffer.
A list of WINDOW, the place of its point, as `agent-dashboard--place'
returns it, and the number of lines above the one it starts at."
  (list window
        (agent-dashboard--place (window-point window))
        (count-lines (point-min) (window-start window))))

(defun agent-dashboard--restore-view (view)
  "Give its window what VIEW says it showed of the list, now printed again.
VIEW is as `agent-dashboard--view' returns it.  The window starts at the
line it started at unless that would leave its point out of sight."
  (pcase-let ((`(,window ,place ,above) view))
    (set-window-start window
                      (save-excursion
                        (goto-char (point-min))
                        (forward-line above)
                        (point))
                      t)
    (set-window-point window (agent-dashboard--place-position place))))

(defun agent-dashboard--place (position)
  "Return where POSITION is in the list: its session, its line and its column.
The session is nil for one just dealt with, which point does not follow;
see `agent-dashboard--release'."
  (save-excursion
    (goto-char position)
    (let ((session (tabulated-list-get-id)))
      (list (unless (agent-dashboard--released-p session) session)
            (line-number-at-pos)
            (current-column)))))

(defun agent-dashboard--release (session)
  "Note that SESSION was dealt with from the dashboard, when that is open.
A session replied to, answered, snoozed or exited leaves the place of
those that need the user.  So point does not follow SESSION the next
time the list moves it: point stays on its line, where the next session
comes.  That holds for `agent-dashboard--release-seconds', in case
SESSION does not move at all."
  (when-let* ((buffer (get-buffer agent-dashboard--buffer-name)))
    (with-current-buffer buffer
      (setq agent-dashboard--released (cons session (float-time))))))

(defun agent-dashboard--released-p (session)
  "Return non-nil while point is not to follow SESSION, just dealt with."
  (and session
       (eq session (car agent-dashboard--released))
       (< (- (float-time) (cdr agent-dashboard--released))
          agent-dashboard--release-seconds)))

(defun agent-dashboard--forget-release ()
  "Forget the session just dealt with once point is no longer on it.
Point then follows it again like any other."
  (unless (eq (tabulated-list-get-id (agent-dashboard--point))
              (car agent-dashboard--released))
    (setq agent-dashboard--released nil)))

(defun agent-dashboard--place-position (place)
  "Return the position that PLACE has in the list as it is now.
PLACE is as `agent-dashboard--place' returns it.  The position is on the
line of its session or, when the session is gone, on the line with the
same number or the last."
  (pcase-let ((`(,session ,line ,column) place))
    (save-excursion
      (unless (agent-dashboard--goto-session session)
        (goto-char (point-min))
        (forward-line (1- line))
        (when (and (eobp) (not (bobp)))
          (forward-line -1)))
      (move-to-column column)
      (point))))

(defun agent-dashboard--goto-session (session)
  "Move to the line of SESSION and return non-nil, or stay and return nil."
  (when-let* ((position (and session
                             (text-property-any (point-min) (point-max)
                                                'tabulated-list-id session))))
    (goto-char position)))

(defun agent-dashboard--row-of (session)
  "Return the row last drawn for SESSION, a session buffer, or nil."
  (seq-find (lambda (row) (eq (plist-get row :buffer) session))
            agent-dashboard--drawn-rows))

;;;; Order

(defun agent-dashboard--sorted (rows)
  "Return ROWS in the order the current dashboard buffer lists sessions in."
  (sort (copy-sequence rows) #'agent-dashboard--before-p))

(defun agent-dashboard--before-p (a b)
  "Return non-nil when row A is listed before row B in the current order.
The orders are those of `agent-dashboard--orders'."
  (pcase agent-dashboard--order
    ('changed (agent-dashboard--later-p a b :changed-at))
    ('started (agent-dashboard--later-p a b :started-at))
    (_ (let ((rank-a (agent-dashboard--rank a))
             (rank-b (agent-dashboard--rank b)))
         (if (= rank-a rank-b)
             (agent-dashboard--later-p a b :changed-at)
           (< rank-a rank-b))))))

(defun agent-dashboard--later-p (a b key)
  "Return non-nil when the time under KEY is later in row A than in row B.
A row with no such time counts as the earliest."
  (> (or (plist-get a key) 0) (or (plist-get b key) 0)))

(defun agent-dashboard--rank (row)
  "Return how soon the session of ROW needs the user, the soonest lowest."
  (+ (if (plist-get row :snoozed) 10 0)
     (cond ((plist-get row :dialog) 0)
           ((eq (plist-get row :state) 'waiting) 1)
           ((eq (plist-get row :state) 'background-waiting) 2)
           ((eq (plist-get row :state) 'busy) 4)
           (t 3))))

(defun agent-dashboard--state-before-p (a b)
  "Return non-nil when the session of entry A needs the user before B's.
For sorting the list by its column of states."
  (< (agent-dashboard--rank (agent-dashboard--row-of (car a)))
     (agent-dashboard--rank (agent-dashboard--row-of (car b)))))

(defun agent-dashboard--age-before-p (a b)
  "Return non-nil when the session of entry A changed state after B's did.
For sorting the list by its column of times."
  (agent-dashboard--later-p (agent-dashboard--row-of (car a))
                            (agent-dashboard--row-of (car b))
                            :changed-at))

(defun agent-dashboard-next-order ()
  "List the sessions in the next order, and say which it is.
The orders are by attention, by latest change and by latest start; see
`agent-dashboard--orders'.  When the list is sorted by a column, go back
to the order it had instead."
  (interactive)
  (if tabulated-list-sort-key
      (setq tabulated-list-sort-key nil)
    (setq agent-dashboard--order
          (agent-dashboard--order-after agent-dashboard--order)))
  (agent-dashboard--draw)
  (message "Sessions by %s"
           (alist-get agent-dashboard--order agent-dashboard--orders)))

(defun agent-dashboard--order-after (order)
  "Return the order that follows ORDER, which after the last is the first.
The orders are those of `agent-dashboard--orders'."
  (let ((orders (mapcar #'car agent-dashboard--orders)))
    (or (cadr (memq order orders))
        (car orders))))

;;;; Keeping the list current

(defun agent-dashboard--install-timer ()
  "Start the timer that keeps the current dashboard buffer current.
It takes the place of any timer the buffer has."
  (agent-dashboard--cancel-timer)
  (setq agent-dashboard--timer
        (run-with-timer agent-dashboard--refresh-interval
                        agent-dashboard--refresh-interval
                        #'agent-dashboard--tick (current-buffer))))

(defun agent-dashboard--cancel-timer ()
  "Stop the timer that keeps the current dashboard buffer current."
  (when (timerp agent-dashboard--timer)
    (cancel-timer agent-dashboard--timer))
  (setq agent-dashboard--timer nil))

(defun agent-dashboard--tick (buffer &optional force)
  "Bring dashboard BUFFER up to date when it is in sight and stale.
With FORCE non-nil, draw it again whether it is stale or not.  Nothing
is done while BUFFER shows in no window, or while a search is under way
in it, which drawing would upset.  A failure shows in the mode line of
BUFFER until a refresh succeeds, and the first time in `*Messages*'."
  (when (and (buffer-live-p buffer)
             (get-buffer-window buffer 'visible)
             (not (agent-dashboard--searching-p buffer)))
    (with-current-buffer buffer
      (condition-case err
          (if force
              (agent-dashboard--draw)
            (agent-dashboard--draw-when-stale))
        (error (agent-dashboard--note-failure (error-message-string err)))))))

(defun agent-dashboard--searching-p (buffer)
  "Return non-nil while an incremental search is under way in BUFFER."
  (and (bound-and-true-p isearch-mode)
       (eq (window-buffer) buffer)))

(defun agent-dashboard--draw-when-stale ()
  "Draw the current dashboard buffer again when what it shows has changed.
It is drawn again anyway once `agent-dashboard--redraw-interval' seconds
have passed since the last time."
  (let ((rows (agent-dashboard--read-rows)))
    (when (or (not (equal (agent-dashboard--signature rows)
                          agent-dashboard--signature))
              (>= (- (float-time) (or agent-dashboard--drawn-at 0))
                  agent-dashboard--redraw-interval))
      (agent-dashboard--draw rows))))

(defun agent-dashboard--note-failure (reason)
  "Record that the current dashboard buffer could not be refreshed for REASON.
The mode line says so until a refresh succeeds, and `*Messages*' the
first time REASON is met."
  (unless (equal reason agent-dashboard--failure)
    (let ((inhibit-message t))
      (message "agent-dashboard: could not refresh: %s" reason)))
  (setq agent-dashboard--failure reason)
  (force-mode-line-update))

(defun agent-dashboard--redraw (&optional soon)
  "Draw the dashboard again now, when it is open.
With SOON non-nil, draw it once more a moment later, for a change that a
session takes a moment to show."
  (when-let* ((buffer (get-buffer agent-dashboard--buffer-name)))
    (with-current-buffer buffer
      (when (derived-mode-p 'agent-dashboard-mode)
        (agent-dashboard--draw)
        (when soon
          (run-with-timer agent-dashboard--soon nil
                          #'agent-dashboard--tick buffer t))))))

(defun agent-dashboard-refresh ()
  "Draw the list of sessions again from what they show now."
  (interactive)
  (agent-dashboard--draw)
  (message "Sessions listed again"))

;;;; The preview

(defvar-keymap agent-dashboard-preview-mode-map
  :doc "Keymap for `agent-dashboard-preview-mode'.")

;; Set outside the `defvar-keymap' for the reason given at
;; `agent-dashboard-mode-map'.
(keymap-set agent-dashboard-preview-mode-map "q"
            #'agent-dashboard-preview-quit)

(define-minor-mode agent-dashboard-preview-mode
  "Minor mode of the buffer that previews the session at point in the dashboard.
\\<agent-dashboard-preview-mode-map>\\[agent-dashboard-preview-quit] closes the preview."
  :lighter nil)

(defun agent-dashboard-preview-quit ()
  "Close the preview and go back to the list of sessions."
  (interactive)
  (agent-dashboard--close-preview)
  (when-let* ((buffer (get-buffer agent-dashboard--buffer-name))
              (window (get-buffer-window buffer)))
    (select-window window)))

(defun agent-dashboard--preview-window ()
  "Return a window that shows the preview on a visible frame, or nil."
  (when-let* ((buffer (get-buffer agent-dashboard--preview-buffer-name)))
    (get-buffer-window buffer 'visible)))

(defun agent-dashboard--show-preview ()
  "Show the preview of the session at point below the list.
The selected window is the one that shows the list.  Return the window
of the preview.  A dialog in a preview that was out of sight is in the
preview from now, whatever it showed before."
  (let* ((buffer (agent-dashboard--preview-buffer))
         (shown (get-buffer-window buffer 'visible)))
    (unless shown
      (display-buffer buffer (agent-dashboard--preview-action))
      (setq agent-dashboard--fitted-rows (length agent-dashboard--drawn-rows))
      (agent-dashboard--keep-list-height))
    (agent-dashboard--update-preview)
    (unless shown
      (agent-dashboard--preview-read-again))
    (get-buffer-window buffer 'visible)))

(defun agent-dashboard--preview-action ()
  "Return how the preview is shown: below the selected window, the list's.
The list keeps the lines `agent-dashboard--list-lines' gives it of the
window; the preview takes the rest."
  (let ((total (window-total-height)))
    `((display-buffer-reuse-window display-buffer-below-selected)
      (window-height . ,(max 4 (- total (agent-dashboard--list-lines total))))
      (inhibit-same-window . t))))

(defun agent-dashboard--list-lines (total)
  "Return how many of TOTAL lines the list's window takes beside the preview.
Those its sessions take, with its header, its mode line and a line to
spare; no fewer than 6 and no more than 45 percent of TOTAL."
  (max 6 (min (+ 3 (length agent-dashboard--drawn-rows))
              (floor (* total 0.45)))))

(defun agent-dashboard--fit-list ()
  "Give the list's window the lines its sessions take, when their number changed.
Only while the preview is the window right below the list's, as the
dashboard lays the two out: they then share the lines they have between
them as they did when the preview was opened.  Windows laid out
otherwise are left as they are, and so is a size given by hand, until a
session comes or goes."
  (let ((rows (length agent-dashboard--drawn-rows)))
    (unless (eql rows agent-dashboard--fitted-rows)
      (setq agent-dashboard--fitted-rows rows)
      (when-let* ((window (agent-dashboard--list-window)))
        (window-preserve-size window nil nil)
        (adjust-window-trailing-edge
         window
         (- (agent-dashboard--list-lines
             (+ (window-total-height window)
                (window-total-height (window-next-sibling window))))
            (window-total-height window)))
        (agent-dashboard--keep-list-height)))))

(defun agent-dashboard--list-window ()
  "Return the list's window when the preview is the window right below it.
That is how the dashboard lays the two out.  Nil when they are laid out
otherwise, or when either is out of sight."
  (when-let* ((window (get-buffer-window (current-buffer) 'visible))
              (below (window-next-sibling window))
              ((window-combined-p window))
              ((eq (window-buffer below)
                   (get-buffer agent-dashboard--preview-buffer-name))))
    window))

(defun agent-dashboard--keep-list-height ()
  "Have the list's window keep its height while the preview is below it.
A window that opens under the two, as the menu's does, then takes its
lines from the preview and leaves every session in sight, and closing it
gives the list back no fewer lines than it had.  Emacs keeps the height
only as long as the window shows the list at that height."
  (when-let* ((window (agent-dashboard--list-window)))
    (window-preserve-size window nil t)))

(defun agent-dashboard--preview-buffer ()
  "Return the preview buffer, making it when there is none."
  (or (get-buffer agent-dashboard--preview-buffer-name)
      (with-current-buffer
          (get-buffer-create agent-dashboard--preview-buffer-name)
        (agent-dashboard--preview-setup)
        (current-buffer))))

(defun agent-dashboard--preview-setup ()
  "Make the current buffer show Markdown read-only, for the preview.
`gfm-view-mode' renders it where `markdown-mode' is installed; it is
shown as plain text otherwise."
  (if (fboundp 'gfm-view-mode)
      (gfm-view-mode)
    (special-mode))
  (visual-line-mode 1)
  (agent-dashboard-preview-mode 1)
  (setq header-line-format (agent-dashboard--preview-header)))

(defun agent-dashboard--preview-header ()
  "Return the header line of the preview, which names the keys of the list.
Percent signs are doubled, since a header line reads them as constructs."
  (string-replace
   "%" "%%"
   (substitute-command-keys
    (concat "\\<agent-dashboard-mode-map>In the list: "
            "\\[agent-dashboard-visit] visit, "
            "\\[agent-dashboard-reply] reply, "
            "0-9 \\[agent-dashboard-answer-yes] \\[agent-dashboard-answer-no]"
            " answer a dialog, "
            "\\[agent-dashboard-toggle-snooze] snooze, "
            "\\[agent-dashboard-exit] exit, "
            "\\[agent-new-session] new, "
            "\\[agent-dashboard-next-order] order, "
            "\\[agent-dashboard-scroll-preview] scroll this"))))

(defun agent-dashboard--close-preview ()
  "Take the preview off every window that shows it."
  (when-let* ((buffer (get-buffer agent-dashboard--preview-buffer-name)))
    (dolist (window (get-buffer-window-list buffer nil t))
      (quit-restore-window window 'bury))))

(defun agent-dashboard--update-preview ()
  "Have the preview, when it is in sight, show the session at point.
Point is that of the window showing the current dashboard buffer."
  (when-let* ((window (agent-dashboard--preview-window)))
    (let* ((session (tabulated-list-get-id (agent-dashboard--point)))
           (row (and session (agent-dashboard--row-of session)))
           (content (agent-dashboard--preview-content row)))
      (with-current-buffer (window-buffer window)
        (agent-dashboard--preview-write window row
                                        (car content) (cdr content))))))

(defun agent-dashboard--point ()
  "Return point in the window showing the current buffer, else in the buffer."
  (if-let* ((window (get-buffer-window (current-buffer) 'visible)))
      (window-point window)
    (point)))

(defun agent-dashboard--preview-write (window row text turn)
  "Show TEXT in the preview buffer, which is current and shown in WINDOW.
TEXT is the preview of ROW, or of no session when ROW is nil, and TURN
the turn it shows, both as `agent-dashboard--preview-content' returns
them.  While TURN is the one the buffer showed, only the part of its
text that differs is changed, so that WINDOW stays where it was scrolled
to and point and mark stay where they were.  Otherwise TEXT takes the
place of the whole and WINDOW shows it from the top.  Nothing is written
when TEXT is what the buffer has."
  (unless (equal text agent-dashboard--preview-shown)
    (let ((inhibit-read-only t))
      (if (and turn (equal turn agent-dashboard--preview-turn))
          (agent-dashboard--replace-text text)
        (erase-buffer)
        (insert text)
        (set-window-start window (point-min))
        (set-window-point window (point-min)))))
  (agent-dashboard--preview-note-dialog (plist-get row :buffer)
                                        (plist-get row :dialog))
  (setq agent-dashboard--preview-turn turn
        agent-dashboard--preview-shown text))

(defun agent-dashboard--preview-note-dialog (session dialog)
  "Record that the current preview buffer shows DIALOG of SESSION.
DIALOG is the text of the dialog on the screen of SESSION, or nil.  A
dialog the buffer did not show until now is in the preview from now."
  (unless (and (eq session agent-dashboard--preview-session)
               (equal dialog agent-dashboard--preview-dialog))
    (setq agent-dashboard--preview-dialog-since (and dialog (float-time))))
  (setq agent-dashboard--preview-session session
        agent-dashboard--preview-dialog dialog))

(defun agent-dashboard--replace-text (text)
  "Make TEXT the text of the current buffer by changing only what differs.
What the buffer and TEXT begin with in common and end with in common is
left as it is, with the markers in it."
  (let* ((old (buffer-substring-no-properties (point-min) (point-max)))
         (start (agent-dashboard--common-start old text))
         (end (min (agent-dashboard--common-start (reverse old) (reverse text))
                   (- (min (length old) (length text)) start))))
    (save-excursion
      (goto-char (+ (point-min) start))
      (delete-region (point) (- (point-max) end))
      (insert (substring text start (- (length text) end))))))

(defun agent-dashboard--common-start (a b)
  "Return how many characters strings A and B begin with in common."
  (let ((difference (compare-strings a nil nil b nil nil)))
    (if (eq difference t)
        (length a)
      (1- (abs difference)))))

(defun agent-dashboard--preview-read-p (session dialog)
  "Return non-nil when the preview has shown DIALOG of SESSION long enough.
DIALOG is the text of a dialog and SESSION a session buffer.  Long
enough to have been read is `agent-dashboard--read-seconds', with the
preview in sight."
  (when-let* ((window (agent-dashboard--preview-window)))
    (with-current-buffer (window-buffer window)
      (and (eq agent-dashboard--preview-session session)
           (equal agent-dashboard--preview-dialog dialog)
           agent-dashboard--preview-dialog-since
           (>= (- (float-time) agent-dashboard--preview-dialog-since)
               agent-dashboard--read-seconds)))))

(defun agent-dashboard--preview-read-again ()
  "Count the time the preview has shown its dialog from now.
For a key that was refused: the next is taken only after the same time."
  (when-let* ((buffer (get-buffer agent-dashboard--preview-buffer-name)))
    (with-current-buffer buffer
      (when agent-dashboard--preview-dialog
        (setq agent-dashboard--preview-dialog-since (float-time))))))

(defun agent-dashboard--preview-content (row)
  "Return what the preview shows for ROW, or for no session when ROW is nil.
The value is a cons of the text and the turn it shows: a list of the
session, the last turn of its transcript and the dialog on its screen,
or nil.  The preview keeps its place while the turn stays the same, and
shows a dialog that has come or changed from the top, where it is.  When
the session cannot be read, the text says why and there is no turn."
  (if (null row)
      (list "No session on this line.")
    (condition-case err
        (let ((transcript (agent-dashboard--transcript
                           (plist-get row :buffer))))
          (cons (agent-dashboard--preview-text row transcript)
                (list (plist-get row :buffer) (plist-get transcript :last)
                      (plist-get row :dialog))))
      (error (list (format "# %s\n\nThis session could not be read: %s"
                           (plist-get row :name)
                           (error-message-string err)))))))

(defun agent-dashboard--preview-text (row transcript)
  "Return what the preview shows of the session of ROW, as Markdown.
TRANSCRIPT is what `agent-dashboard--transcript' returned for it.  The
text gives where the session stands, the dialog on its screen when there
is one, and the last prompt and the last reply of its conversation."
  (string-join
   (delq nil
         (list (agent-dashboard--preview-heading row)
               (agent-dashboard--preview-dialog-text row)
               (agent-dashboard--preview-conversation transcript)))
   "\n\n"))

(defun agent-dashboard--preview-heading (row)
  "Return the lines that head the preview of ROW: its name and where it stands."
  (let* ((buffer (plist-get row :buffer))
         (account (agent--session-account-name buffer))
         (about (agent--session-annotation buffer))
         (status (substring-no-properties (plist-get row :status))))
    (string-join
     (delq nil
           (list (format "# %s\n" (plist-get row :name))
                 (format "- State: %s" (agent-dashboard--state-text row))
                 (unless (string-empty-p account)
                   (format "- Account: %s" account))
                 (and about (format "- About: %s" about))
                 (and (plist-get row :task)
                      (format "- Task: %s" (plist-get row :task)))
                 (unless (string-empty-p status)
                   (format "- Status: %s" status))))
     "\n")))

(defun agent-dashboard--state-text (row)
  "Return the state of ROW in words, with how long it has lasted."
  (let ((age (agent--session-state-age (plist-get row :buffer))))
    (concat (pcase (plist-get row :state)
              ('waiting "waiting for you")
              ('background-waiting
               "waiting for you, with background work running")
              ('busy "working")
              (_ "not known"))
            (if age (format ", for %s" age) "")
            (if (plist-get row :snoozed) ", snoozed" ""))))

(defun agent-dashboard--preview-dialog-text (row)
  "Return the part of the preview that shows the dialog of ROW, or nil.
The dialog is given whole and as it is, with how to answer it."
  (when-let* ((dialog (plist-get row :dialog)))
    (format "## Dialog on its screen\n\n~~~~\n%s\n~~~~\n\n%s"
            dialog
            (if-let* ((options (plist-get row :options)))
                (format "Press %s in the list to answer it."
                        (string-join options ", "))
              "It has no numbered options: go to the session to answer it."))))

(defun agent-dashboard--preview-conversation (transcript)
  "Return the part of the preview that shows the end of a conversation.
TRANSCRIPT is as `agent-dashboard--transcript' returns it.  The last
prompt comes before the last reply, or after it when the reply does not
answer it yet."
  (cond
   ((null transcript) "No conversation to show yet.")
   ((plist-get transcript :lost)
    (format "Its conversation cannot be shown: %s" (plist-get transcript :lost)))
   (t (let* ((unanswered (plist-get transcript :unanswered))
             (prompt (agent-dashboard--preview-prompt
                      (plist-get transcript :prompt) unanswered))
             (reply (agent-dashboard--preview-reply
                     (plist-get transcript :reply)))
             (parts (delq nil (if unanswered
                                  (list reply prompt)
                                (list prompt reply)))))
        (if parts
            (string-join parts "\n\n")
          "Nothing was written in its conversation yet.")))))

(defun agent-dashboard--preview-prompt (prompt unanswered)
  "Return the part of the preview that shows PROMPT, or nil when it is nil.
PROMPT is a plist of `:text' and `:timestamp'.  UNANSWERED non-nil means
no reply came after it.  Only its first lines are shown, as many as
`agent-dashboard--prompt-lines'."
  (when prompt
    (format "## %s%s\n\n%s"
            (if unanswered
                "Your prompt since, not answered yet"
              "Your last prompt")
            (agent-dashboard--time-suffix (plist-get prompt :timestamp))
            (agent-dashboard--head (plist-get prompt :text)
                                   agent-dashboard--prompt-lines))))

(defun agent-dashboard--preview-reply (reply)
  "Return the part of the preview that shows REPLY, or nil when it is nil.
REPLY is a plist of `:text' and `:timestamp', and is shown whole."
  (when reply
    (format "## Its last reply%s\n\n%s"
            (agent-dashboard--time-suffix (plist-get reply :timestamp))
            (plist-get reply :text))))

(defun agent-dashboard--head (text lines)
  "Return the first LINES lines of TEXT, saying how many more there are."
  (let* ((all (split-string (string-trim text) "\n"))
         (more (- (length all) lines)))
    (if (> more 0)
        (format "%s\n\n[… %d more line%s]"
                (string-join (seq-take all lines) "\n")
                more (if (= more 1) "" "s"))
      (string-join all "\n"))))

(defun agent-dashboard--time-suffix (timestamp)
  "Return TIMESTAMP as local time in parentheses, after a space.
TIMESTAMP is an ISO 8601 time, as a transcript records it.  The date is
given too unless it is today's.  The result is empty when TIMESTAMP is
nil or is not such a time: the preview then gives no time."
  (if-let* ((time (agent-dashboard--time timestamp)))
      (format " (%s)"
              (format-time-string
               (if (equal (format-time-string "%F" time)
                          (format-time-string "%F"))
                   "%H:%M"
                 "%-d %b %H:%M")
               time))
    ""))

(defun agent-dashboard--time (timestamp)
  "Return TIMESTAMP as a Lisp time, or nil when it is no full time.
A full time is an ISO 8601 string that gives a date and a time of day."
  (when-let* (((stringp timestamp))
              ((iso8601-valid-p timestamp))
              (decoded (iso8601-parse timestamp))
              ((seq-every-p #'integerp (seq-take decoded 6))))
    (encode-time decoded)))

(defun agent-dashboard-scroll-preview (&optional back)
  "Scroll the preview of the session at point, or open it when it is closed.
BACK non-nil scrolls it back.  At an end of the preview, say that it is
one."
  (interactive)
  (if-let* ((window (agent-dashboard--preview-window)))
      (with-selected-window window
        (unless (agent-dashboard--scroll back)
          (message (if back
                       "This is where its preview begins"
                     "This is where its preview ends"))))
    (agent-dashboard--show-preview)))

(defun agent-dashboard--scroll (back)
  "Scroll the selected window by a screen, back when BACK is non-nil.
Return non-nil when the window then starts elsewhere.  It does not at an
end of its buffer, where Emacs signals an error or, in a terminal whose
buffer begins with hidden text, as rendered Markdown does, does nothing."
  (let ((start (window-start)))
    (condition-case nil
        (if back
            (scroll-down-command)
          (scroll-up-command))
      ((beginning-of-buffer end-of-buffer) nil))
    (/= (window-start) start)))

(defun agent-dashboard-scroll-preview-back ()
  "Scroll the preview of the session at point back, or open it when closed."
  (interactive)
  (agent-dashboard-scroll-preview t))

(defun agent-dashboard--follow-point ()
  "Have the preview show the session at point once Emacs is idle.
For `post-command-hook' in the dashboard buffer."
  (when (timerp agent-dashboard--follow-timer)
    (cancel-timer agent-dashboard--follow-timer))
  (setq agent-dashboard--follow-timer
        (run-with-idle-timer agent-dashboard--follow-delay nil
                             #'agent-dashboard--follow (current-buffer))))

(defun agent-dashboard--follow (buffer)
  "Bring the preview of dashboard BUFFER up to date, for its idle timer.
A failure shows in the preview itself, which says why a session could
not be read."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (agent-dashboard--update-preview))))

;;;; Acting on the session at point

(defun agent-dashboard--session-at-point (&optional noerror)
  "Return the session buffer of the line at point.
Signal a `user-error' when the line has no session, or return nil then
with NOERROR non-nil.  A session that has ended since the list was drawn
is no session: the list is drawn again first."
  (let ((buffer (tabulated-list-get-id)))
    (cond ((buffer-live-p buffer) buffer)
          (buffer (agent-dashboard--draw)
                  (unless noerror
                    (user-error "That session has ended")))
          (noerror nil)
          (t (user-error "No session on this line")))))

(defun agent-dashboard-visit ()
  "Go to the session at point, in this window.
The preview closes, so that the session has the room the list had."
  (interactive)
  (let ((session (agent-dashboard--session-at-point)))
    (agent-dashboard--close-preview)
    (switch-to-buffer session)))

(defun agent-dashboard-quit ()
  "Leave the dashboard: close its preview and bury its buffer."
  (interactive)
  (agent-dashboard--close-preview)
  (quit-window))

(defun agent-dashboard-toggle-snooze ()
  "Snooze the session at point, or unsnooze it when it is snoozed.
A snooze is for the hours you give, or with none until you end it, as
with `agent-toggle-snooze'.  Point stays on the line of a session it
snoozes, where the next one comes, and goes with one it unsnoozes."
  (interactive)
  (let* ((session (agent-dashboard--session-at-point))
         (snoozed (agent-session-snoozed-p session)))
    (agent-toggle-snooze session (unless snoozed (agent--read-snooze-hours)))
    (unless snoozed
      (agent-dashboard--release session))
    (agent-dashboard--draw)))

(defun agent-dashboard-exit (&optional without-skills)
  "Exit the session at point, as `agent-exit' does in it, once you confirm.
With WITHOUT-SKILLS non-nil, exit it as `agent-exit-without-skills'
does, running none of its before-exit skills."
  (interactive)
  (let ((session (agent-dashboard--session-at-point)))
    (when (y-or-n-p (format "Exit %s%s? " (agent-display-name session)
                            (if without-skills
                                " without its before-exit skills"
                              "")))
      (with-current-buffer session
        (if without-skills
            (agent-exit-without-skills)
          (agent-exit)))
      (agent-dashboard--release session)
      (agent-dashboard--redraw t))))

(defun agent-dashboard-exit-without-skills ()
  "Exit the session at point without its before-exit skills, once you confirm."
  (interactive)
  (agent-dashboard-exit t))

(defun agent-dashboard--new-session-context ()
  "Return where a session like the one at point would run, or nil.
For `agent--new-session-context-function', which makes `agent-new-session'
in the dashboard write the first prompt of a session with the backend
and the directory of the one at point.  Nil, on a line with no session,
leaves both to that command."
  (when-let* ((session (agent-dashboard--session-at-point t)))
    (with-current-buffer session
      (agent--new-session-default-context))))

(defun agent-dashboard--compose-action ()
  "Return how a buffer to write in is shown from the dashboard, or nil.
For `agent--compose-display-action-function' too.  The buffer goes below
the preview when that is in sight, so that the list and what is being
answered stay where they are.  Nil leaves it to `agent--compose-show'."
  (when-let* ((window (agent-dashboard--preview-window)))
    `((display-buffer-reuse-window display-buffer-in-direction)
      (window . ,window)
      (direction . below)
      (window-height . 0.3))))

;;;; Replying

(define-derived-mode agent-dashboard-reply-mode agent-compose-mode "Agent-Reply"
  "Mode for writing a reply to a session listed in the dashboard.
See `agent-dashboard-reply', which opens the buffer."
  (setq agent--compose-send-function #'agent-dashboard--reply-send))

(defun agent-dashboard-reply ()
  "Write a reply to the session at point, in a buffer that opens for it.
There \\<agent-compose-mode-map>\\[agent-compose-send] sends the reply and \\[agent-compose-cancel] gives it up.  The reply is
sent as a prompt of your own, and only while the session is where it was
when you began: if it has written since, or taken another prompt, the
preview shows what is new and the reply stays in its buffer for you to
send again once you have read it.  A reply to a session that is working
joins the turn it is in.  Text begun for the session earlier is still in
the buffer."
  (interactive)
  (let ((session (agent-dashboard--session-at-point)))
    (agent-dashboard--draw)
    (agent--compose-show (agent-dashboard--reply-buffer session))))

(defun agent-dashboard--reply-buffer (session)
  "Return the buffer in which a reply to SESSION is written.
A buffer that holds text begun for SESSION is returned as it is.  An
empty one, old or new, is bound to where SESSION stands now, which is
read before a buffer is made, so that a session that cannot be read
leaves none behind."
  (let ((draft (agent-dashboard--reply-draft session)))
    (if (and draft
             (not (string-blank-p (with-current-buffer draft
                                    (buffer-string)))))
        draft
      (let ((basis (agent-dashboard--reply-basis session)))
        (with-current-buffer
            (or draft (generate-new-buffer
                       (format "*agent-reply: %s*"
                               (agent-display-name session))))
          (agent-dashboard-reply-mode)
          (setq agent-dashboard--reply-session session
                agent-dashboard--reply-basis basis
                header-line-format (agent-dashboard--reply-header session))
          (current-buffer))))))

(defun agent-dashboard--reply-draft (session)
  "Return the buffer in which a reply to SESSION is being written, or nil."
  (seq-find (lambda (buffer)
              (eq (buffer-local-value 'agent-dashboard--reply-session buffer)
                  session))
            (buffer-list)))

(defun agent-dashboard--reply-header (session)
  "Return the header line of the buffer in which a reply to SESSION is written.
Percent signs are doubled, since a header line reads them as constructs."
  (string-replace
   "%" "%%"
   (concat (format "Reply to %s.  " (agent-display-name session))
           (substitute-command-keys
            (concat "\\<agent-compose-mode-map>\\[agent-compose-send] send, "
                    "\\[agent-compose-cancel] cancel")))))

(defun agent-dashboard--reply-basis (session)
  "Return where SESSION stands, which a reply to it is written in answer to.
A list of its conversation id, whether it is working, when its state
last changed and, unless it is working, the role and the time of the
last message of its transcript.  A working session writes on, and a
reply to it joins the turn it is in, so what it writes meanwhile changes
nothing.  Background work that ends while a session waits changes
nothing either: it wrote nothing to read."
  (let ((working (eq (agent-session-display-state session) 'busy)))
    (list (when-let* ((identity (agent-session session)))
            (agent-session-id identity))
          working
          (buffer-local-value 'agent--session-state-changed-at session)
          (and (not working)
               (plist-get (agent-dashboard--transcript session) :last)))))

(defun agent-dashboard--reply-send (text _arg)
  "Send TEXT, written in the current buffer, to the session it replies to.
For `agent--compose-send-function'.  Nothing is sent, and the buffer
stays as it is, when the session has ended, TEXT is empty, the session
no longer stands where it did when the reply was begun, or `agent-reply'
refuses it.  The first of those times that the session has moved on, the
reply is bound to where it stands now, so that sending again sends it."
  (let ((session agent-dashboard--reply-session))
    (unless (buffer-live-p session)
      (user-error "Its session has ended; the text stays in this buffer"))
    (when (string-empty-p text)
      (user-error "Nothing to send"))
    (agent-dashboard--reply-check-basis session)
    (when-let* ((refusal (agent-reply-as-user text session)))
      (user-error "Not sent to %s: %s" (agent-display-name session) refusal))
    (agent--compose-done (current-buffer))
    (agent-dashboard--release session)
    (agent-dashboard--redraw t)
    (message "Sent to %s" (agent-display-name session))))

(defun agent-dashboard--reply-check-basis (session)
  "Signal a `user-error' when SESSION has moved on since the reply was begun.
The reply written in the current buffer is then bound to where SESSION
stands now, and the dashboard is drawn again so that its preview shows
what is new."
  (let ((basis (agent-dashboard--reply-basis session)))
    (unless (equal basis agent-dashboard--reply-basis)
      (setq agent-dashboard--reply-basis basis)
      (agent-dashboard--redraw)
      (user-error "%s has moved on since you began; read it, then send again"
                  (agent-display-name session)))))

;;;; Answering a dialog

(defun agent-dashboard-answer (key)
  "Answer the dialog on the screen of the session at point with option KEY.
KEY is the digit of the option, as a string; interactively, the key
pressed.  The key is sent only when the dialog reads now as the preview
shows it, and has been in the preview for a moment.  Otherwise the
preview is opened, or brought up to date, and the key is to be pressed
again once the dialog has been read; a key pressed twice, or held down,
therefore answers one dialog and no more.  Point stays on the line of
the session answered, where the next one comes."
  (interactive (list (string (event-basic-type last-command-event))))
  (let* ((session (agent-dashboard--session-at-point))
         (dialog (agent-dashboard--dialog-now session)))
    (unless (member key (plist-get dialog :options))
      (user-error "The dialog of %s has no option %s"
                  (agent-display-name session) key))
    (if (agent-dashboard--preview-read-p
         session (agent-dashboard--dialog-card dialog))
        (agent-dashboard--send-answer session key)
      (agent-dashboard--draw)
      (agent-dashboard--show-preview)
      (agent-dashboard--preview-read-again)
      (message "Read the dialog of %s in the preview, then press %s again"
               (agent-display-name session) key))))

(defun agent-dashboard--dialog-now (session)
  "Return what the screen of SESSION shows now, when that is a dialog.
The value is as `agent-session-screen-state' returns it.  Signal a
`user-error' when the screen shows no dialog, having drawn the list
again so that it no longer says there is one."
  (let ((screen (agent-session-screen-state session)))
    (unless (agent-dashboard--dialog-card screen)
      (agent-dashboard--draw)
      (user-error "%s shows no dialog" (agent-display-name session)))
    screen))

(defun agent-dashboard--send-answer (session key)
  "Send KEY, the digit of an option, to the dialog of SESSION and say so."
  (agent-session-send-key session key)
  (agent-dashboard--release session)
  (agent-dashboard--redraw t)
  (message "Answered %s with %s" (agent-display-name session) key))

(defun agent-dashboard-answer-yes ()
  "Answer the dialog of the session at point with its option that says Yes.
That is the option labelled Yes and no more, else the only option whose
label begins with it.  With several that begin with it and none that
says no more, press the digit of the one you mean."
  (interactive)
  (agent-dashboard--answer-labelled "Yes"))

(defun agent-dashboard-answer-no ()
  "Answer the dialog of the session at point with its option that says No.
That is the option labelled No and no more, else the only option whose
label begins with it.  With several that begin with it and none that
says no more, press the digit of the one you mean."
  (interactive)
  (agent-dashboard--answer-labelled "No"))

(defun agent-dashboard--answer-labelled (word)
  "Answer the dialog of the session at point with its option labelled WORD.
The option is the one `agent-dashboard--option-labelled' finds, and it
is sent as `agent-dashboard-answer' sends a digit."
  (let* ((session (agent-dashboard--session-at-point))
         (dialog (agent-dashboard--dialog-now session))
         (key (agent-dashboard--option-labelled (plist-get dialog :labels)
                                                word)))
    (unless key
      (user-error "No one option of that dialog says %s; press its digit"
                  word))
    (agent-dashboard-answer key)))

(defun agent-dashboard--option-labelled (labels word)
  "Return the digit of the option in LABELS that says WORD, or nil.
LABELS is an alist of each option's digit to its label.  The option
labelled WORD and no more is the one; without it, the only option whose
label begins with WORD as a word.  Nil when several begin with it, so
that a key never chooses among them.  Case is ignored."
  (let* ((case-fold-search t)
         (word (regexp-quote word))
         (alone (agent-dashboard--options-matching
                 labels (format "\\`%s[.!]?\\'" word)))
         (begins (agent-dashboard--options-matching
                  labels (format "\\`%s\\b" word))))
    (car (cond ((= (length alone) 1) (car alone))
               ((= (length begins) 1) (car begins))))))

(defun agent-dashboard--options-matching (labels regexp)
  "Return the entries of LABELS whose label matches REGEXP.
LABELS is an alist of each option's digit to its label."
  (seq-filter (lambda (entry) (string-match-p regexp (cdr entry))) labels))

;; A dashboard that is open while the package is loaded again, as an
;; update does, is set up by the code just loaded.
(when-let* ((buffer (get-buffer agent-dashboard--buffer-name)))
  (with-current-buffer buffer
    (when (derived-mode-p 'agent-dashboard-mode)
      (agent-dashboard--setup))))

(provide 'agent-dashboard)
;;; agent-dashboard.el ends here
