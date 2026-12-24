;;; agent-auto.el --- Start sessions on tagged Org tasks -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; Author: Pablo Stafforini
;; URL: https://github.com/benthamite/agent
;; Version: 0.1
;; Package-Requires: ((emacs "30.0"))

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

;; `agent-auto-mode' starts a session, unattended, on every open Org
;; TODO that carries a tag marking it ready for an agent and has a
;; directory (`agent-todo-directory-property').  The task is the record:
;; it gets the session in a property, and when the session's turn ends
;; the tag is replaced by one saying how it ended, with a one-line
;; result.  A task is started once, and never again.  A task sent to a
;; session by hand is recorded, and hears back from its session, the
;; same way, whatever its tags.
;;
;; While a task's session is open, its heading and its agenda lines show
;; a mark that says whether the session is working or waiting.
;;
;; A session that is closed with `agent-exit' while its task is open is
;; first asked for a handover: a few lines on where the task stands,
;; which it writes to a file as JSON.  They become a dated note in the
;; task's log, its one-line result and its tag.  Each close has a
;; receipt on disk, kept until it is written on the task, so a handover
;; survives a task whose buffer has unsaved edits and a restart of Emacs.
;; A session that closes without a handover leaves no note: its task's
;; result says so, in one line.
;;
;; `agent-delegate-tasks' starts such a session at once on the task at
;; point, which it tags, for a task its user judges an agent can finish.
;;
;; A session started in either way is unattended: nobody is watching it.
;; It starts snoozed and unshown, and it is closed for the user, through the
;; exit chain and so with a handover, when its turn ends with a result,
;; unless background work of its is still running.  It is the user's
;; own, and is no longer closed for him, once he submits a prompt in it.
;;
;; A timer does the looking.  It searches the files with ripgrep and
;; visits only those that have a ready task, edits an Org file only in
;; the buffer visiting it and only when that buffer has no unsaved
;; edits, and does its work in short steps, one file or one start each.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'agent)
(require 'agent-todo)
(require 'agent-decision)
(require 'agent-util)

;;;; Customization

(defgroup agent-auto nil
  "Sessions started unattended on tagged Org tasks."
  :group 'agent)

(defcustom agent-auto-ready-tag "agent"
  "Org tag marking a task as ready for an agent.
`agent-auto-mode' starts a session on every open TODO that carries this
tag on its own heading; a tag inherited from a heading above does not
count."
  :type 'string
  :group 'agent-auto)

(defcustom agent-auto-review-tag "review"
  "Org tag given to a task whose session reported it done.
It replaces `agent-auto-ready-tag' when the session ends its turn with
\"Status: done\" or \"Status: done, pending verification\".  A task
sent to a session by hand gets it too, whatever its tags."
  :type 'string
  :group 'agent-auto)

(defcustom agent-auto-blocked-tag "blocked"
  "Org tag given to a task whose session waits on the user.
It replaces `agent-auto-ready-tag' when the session ends its turn with
\"Status: waiting on you\", shows a permission or input prompt or any
other dialog in place of its input box, or has its turn interrupted."
  :type 'string
  :group 'agent-auto)

(defcustom agent-auto-stuck-tag "stuck"
  "Org tag given to a task whose session ended with no result.
It replaces `agent-auto-ready-tag' when the session could not be
started, stopped without a status line, gave no sign of life for
`agent-auto-silence-timeout', or is no longer running.  Only a session
started unattended is stuck for stopping without a status line, and only
until the user submits a prompt in it: one started by hand, or resumed,
is the user's to drive."
  :type 'string
  :group 'agent-auto)

(defcustom agent-auto-files nil
  "Where `agent-auto-mode' looks for tasks.
Nil means the files of `org-agenda-files'.  Otherwise a list of Org
files and of directories, whose Org files are searched, or a function
called with no arguments that returns such a list.  The files are
searched on disk with ripgrep for the tags, and only a file that has
one is visited."
  :type '(choice (const :tag "The agenda files" nil)
                 (repeat :tag "Files and directories" file)
                 (function :tag "Function returning them"))
  :group 'agent-auto)

(defcustom agent-auto-failure-functions nil
  "Functions called when unattended work of `agent-auto-mode' fails.
Each is called with two arguments: a symbol naming the job, and the
error, as `condition-case' binds it, whose message says what failed and
on which task or session.  The job is `agent-auto' for an error caught
in the mode's timers, steps, sentinels and hooks, which recurs while its
cause lasts.  It is `agent-auto-item' for the failure of one item,
reported once: a session that could not start, an unattended session
that could not be closed, a decision that could not be put on its task,
and a handover receipt that cannot be read or whose task is gone.  A
deliberate skip, such as a task that is not eligible or awaits approval,
is not a failure.  An error in one of these functions is logged and does
not stop the others."
  :type 'hook
  :group 'agent-auto)

(defcustom agent-auto-interval 30
  "Seconds between two searches for ready tasks.
A change takes effect when `agent-auto-mode' is next turned on."
  :type 'number
  :group 'agent-auto)

(defcustom agent-auto-silence-timeout 30
  "Minutes without a sign of life after which a task is stuck.
A sign of life is an event of the task's session, or activity recorded
in its transcript.  A task whose recorded session is not running for
this long is stuck too."
  :type 'number
  :group 'agent-auto)

(defcustom agent-auto-eligible-functions nil
  "Abnormal hook deciding whether a ready task may be started.
Each function is called with no arguments, with point on the task's
heading in the buffer visiting its file, widened.  The task is started
only when every function returns non-nil, so any function can veto it,
and a function that signals an error vetoes it too.  The hook runs on
every search for as long as the task is ready and unstarted, so its
functions must be quick and must not change the buffer.

`agent-delegate-tasks' asks the same functions, with `agent-auto-by-hand'
non-nil, for a task the user delegates.  A function that refuses such a
task can say why by signaling a `user-error', whose message the command
shows.

While they run, `agent-auto-approval' says whether the user approved the
exact text the session is to be given."
  :type 'hook
  :group 'agent-auto)

(defcustom agent-auto-approval-functions nil
  "Abnormal hook telling whether a task holds text its user did not write.
Each function is called with no arguments, with point on the task's
heading in the buffer visiting its file, widened.  A non-nil value from
any of them, or an error, means the task's title or body was written by
someone else, as a task made from a message is: no unattended session is
then started or resumed on the task unless the user approved the exact
text it is given and the directory it runs in, shown to him in full.
The timer never starts such a task, `agent-delegate-tasks' shows its text
and asks, and so does `agent-decide' for an answer that goes to its
session.  With no function, the text of every task counts as the user's
own.  The functions must be quick and must not change the buffer."
  :type 'hook
  :group 'agent-auto)

(defvar agent-auto-approval nil
  "The user's approval of the text an unattended session is to be given, or nil.
It is bound while `agent-auto-eligible-functions' run: non-nil, a hash of
the exact text and the directory, only when the user approved that text
for that directory a moment before, as `agent-auto--approve' asks him.
The timer binds nil.  A function can so refuse a task whose text needs
approval, whatever told agent.el that it does.")

(defcustom agent-auto-instructions
  "You are working on this task unattended: nobody is watching this \
session.  Do what this project's own instructions allow an agent to do, and \
nothing beyond them.  Never send a message to a person, whether by email, \
chat, a comment or any other channel.  End your reply with exactly one \
status line: `Status: done: RESULT', with the result in one line; `Status: \
done, pending verification: WHAT at WHEN', when proof arrives later; \
`Status: waiting on you: QUESTION', when you need a decision or input; or \
`Status: in progress: WHAT next', only when a background task you started \
will resume you."
  "Standing instructions added to the brief of every unattended session.
The brief is the task's heading and body, then this paragraph.  Nil or
an empty string adds nothing."
  :type '(choice (const :tag "None" nil) string)
  :group 'agent-auto)

(defcustom agent-auto-backend nil
  "The backend unattended sessions are started with.
Nil means the one `agent-todo-backend' names, else the only registered
backend; with several registered, no session is started until one of
the two options names one of them, such as `claude-code'."
  :type '(choice (const :tag "As for a TODO started by hand" nil) symbol)
  :group 'agent-auto)

(defcustom agent-auto-handover-prompt
  "This session is being closed, and it is linked to the task \"%t\".  \
Before it closes, write a handover receipt for that task: one JSON object, \
written to the file %f and nowhere else.  Its fields, every value a string: \
`state`, which is `finished` when the task's work is done, `needs-user` when \
it cannot go on without a decision or input from the user, \
`waiting-on-someone` when it waits for another person's reply or action, \
`deferred` when nothing can be done on it until a date, such as a deadline or \
a scheduled run, and not on a person, and `interrupted` when the work stopped \
part-way for any other reason; `summary`, what was done, in a sentence or \
two; `next`, the next step; for `needs-user` also `question`, the question to \
answer; for `waiting-on-someone` also `who`, the person waited for, `what`, \
what is awaited from them, and `wait`, the id of the wait you registered for \
their reply, exactly as the tool printed it, or an empty string when you \
registered none; and for `deferred` also `date`, the day work on the task can \
go on, as YYYY-MM-DD.  For example: \
{\"state\": \"interrupted\", \"summary\": \"Read the parser and found the \
bug.\", \"next\": \"Write the fix.\"}  Say what happened in your own words: \
never quote or paste a message, an email or any other private material, and \
name no secret.  Apart from the receipt, and from registering a wait when \
these instructions say how, do nothing in this turn: do not go on with the \
task, and do not send a message to anyone."
  "The prompt asking a session that is being closed for its handover.
`agent-exit' submits it, as the first step of its before-exit chain, to
a session linked to an open task.  %f is replaced by the name of the
file the session is to write, %t by the task's heading, and %% by a
percent sign.  The file must hold one JSON object with the field
`state', one of `finished', `needs-user', `waiting-on-someone',
`deferred' and `interrupted', and may hold `summary', `next',
`question', `who', `what', `wait' and `date', which a `deferred' state
requires; the prompt has to say so, since nothing else tells the
session.  `agent-auto-wait-instructions', when not empty, follows it on
the same line."
  :type 'string
  :group 'agent-auto)

(defcustom agent-auto-decision-instructions
  "When you stop because you need a decision or input from the user, that \
is when your reply ends with `Status: waiting on you` or your handover's state \
is `needs-user`, first write what you need from him as a decision: one JSON \
object, written to the file %f and nowhere else, of the form {\"items\": \
[{\"question\": \"...\", \"options\": [{\"label\": \"...\", \"effect\": \
{\"kind\": \"session\", \"instruction\": \"...\"}}], \"recommended\": 0, \
\"why\": \"...\"}]}.  Make one item of each question you wait on, with the \
actions you propose as its options, each with the instruction you are to be \
given if the user chooses it; `recommended` is the index of the option you \
recommend, or null when you recommend none, and `why` your reason.  An option \
that sends a message you drafted has the effect {\"kind\": \"send\", \"to\": \
\"...\", \"to_label\": \"...\", \"instruction\": \"...\", \"text\": \"...\"}: \
`to` says where it goes, in a form you can act on, `to_label` names the person \
and the channel, and `text` is the exact text, which the user reads \
before he answers.  Write the questions and the reasons in your own words: \
never quote or paste a message, an email or any other private material."
  "How a session that needs the user writes the decision he is to answer.
It is added to the brief of every unattended session, after
`agent-auto-instructions', to the handover prompt, after
`agent-auto-wait-instructions', and to the answer a session is given
when the user answers its decision.  %f is replaced by the name of the
file the session is to write, and %% by a percent sign.  The file holds
the items of a decision, as `agent-decision-property' describes them;
the session's decision is written on its task, where `agent-decide'
answers it.  Nil or an empty string asks for no decision."
  :type '(choice (const :tag "None" nil) string)
  :group 'agent-auto)

(defcustom agent-auto-wait-instructions ""
  "How a session registers a wait for someone's reply, for its handover.
The text is added at the end of `agent-auto-handover-prompt', so that a
session that closes waiting on someone registers the wait first and
names it in the `wait' field of its handover.  Empty, the default, adds
nothing."
  :type 'string
  :group 'agent-auto)

(defcustom agent-auto-waiting-keyword "WAITING"
  "Org TODO keyword of a task whose session closed waiting on someone.
A handover whose state is `waiting-on-someone' moves its task to this
keyword, and records the keyword the task had, so that it can go back to
it; see `agent-auto-keyword-property'.  No other state changes a task's
keyword; a `deferred' handover schedules its task instead.  A task in
a file whose keywords do not include it keeps its keyword.  Nil leaves
the keyword of every task alone."
  :type '(choice (const :tag "Leave the keyword alone" nil)
                 (string :tag "Keyword"))
  :group 'agent-auto)

(defcustom agent-auto-wait-over-functions nil
  "Abnormal hook telling whether a wait a task records is over.
Each function is called with one argument, the wait a task records in
`agent-auto-wait-property': the string its session's handover gave as
`wait', which is whatever `agent-auto-wait-instructions' had the session
register.  A non-nil value means the wait is over, whichever session
heard of it, and the first function to return one decides: the task
then goes back to the keyword it had before it was moved to
`agent-auto-waiting-keyword', and a note is added to its log.  A string
is the text of that note, as \"Ann replied\" or \"No reply from Ann by
the deadline\"; any other non-nil value gives a note that says the wait
is over.  The hook is run on every search of `agent-auto-mode', for
each task that records a wait, so its functions must be quick and must
not wait for anything; one that signals an error counts as answering
nil.  With no function, tasks are not looked at."
  :type 'hook
  :group 'agent-auto)

(defcustom agent-auto-handover-directory
  (expand-file-name "agent/handovers/" user-emacs-directory)
  "Directory holding the handover receipts not yet written on their tasks.
Each close of a session linked to an open task leaves one file here,
which is deleted once it has been written on the task."
  :type 'directory
  :group 'agent-auto)

(defcustom agent-auto-working-mark "▶"
  "Mark shown on a task whose session is open and working.
It is shown after the TODO keyword of the task's heading, and before the
task's title on its lines in an Org agenda, for as long as the session
the task records has a live buffer.  A session whose state is not known
yet, as before its first event, shows this mark too.  Nil shows no mark
for such a session."
  :type '(choice (const :tag "No mark" nil) string)
  :group 'agent-auto)

(defcustom agent-auto-waiting-mark "⏸"
  "Mark shown on a task whose session is open and waiting for input.
It is shown where `agent-auto-working-mark' is.  Nil shows no mark for
such a session."
  :type '(choice (const :tag "No mark" nil) string)
  :group 'agent-auto)

(defconst agent-auto-session-property "AGENT_SESSION"
  "Org property recording a task's session.
Its value is the session's id, or the name of its buffer until the id
is known.  A task that has it is never started.")

(defconst agent-auto-backend-property "AGENT_BACKEND"
  "Org property recording the backend of a task's session.
A session can be resumed only by the backend that ran it.")

(defconst agent-auto-directory-property "AGENT_DIRECTORY"
  "Org property recording where a task's session runs.
It is recorded only for a session that does not run in the task's own
directory, as one given a worktree; a session is resumed where it ran.")

(defconst agent-auto-started-property "AGENT_STARTED"
  "Org property recording when a task's session was started.")

(defconst agent-auto-result-property "AGENT_RESULT"
  "Org property holding the one-line result of a task's session.")

(defconst agent-auto-handover-property "AGENT_HANDOVER"
  "Org property holding the id of the last handover written on a task.
A receipt whose id it holds has been written, and is not written again.")

(defconst agent-auto-keyword-property "AGENT_KEYWORD"
  "Org property recording the keyword a task had before it was set waiting.
A handover that moves a task to `agent-auto-waiting-keyword' records it,
and it goes when the task goes back to that keyword.")

(defconst agent-auto-wait-property "AGENT_WAIT"
  "Org property recording the wait a task's session registered.
It holds the `wait' field of the session's handover; see
`agent-auto-wait-over-functions'.")

;;;; State

(cl-defstruct (agent-auto-link (:constructor agent-auto-link-create)
                               (:copier nil))
  "The link from a session to the Org task it works on."
  (file nil :documentation "The Org file holding the task.")
  (recorded nil :documentation "The value of the task's
`agent-auto-session-property', by which its heading is found."))

(defvar-local agent-auto--link nil
  "The `agent-auto-link' of this session buffer, or nil.")

(defvar-local agent-auto--last-event nil
  "Float time of this session's last event, or nil before the first.")

(defvar-local agent-auto--unattended nil
  "Non-nil in a session started unattended, which nobody is watching.
The timer starts such a session, on a tagged task, and so does
`agent-delegate-tasks', on a task the user delegates.  It was told to end
its replies with a status line, so a reply without one leaves its task
stuck.  It is the user's own once he submits a prompt in it, and this is
nil from then on; see `agent-auto--attend'.  A session started by hand
or resumed is the user's to drive from the start, and its task is never
stuck for that.")

(defvar-local agent-auto--settled nil
  "Non-nil once this session's turn ended with a result written to its task.
A session that works again is unsettled.")

(defvar-local agent-auto--exiting nil
  "Non-nil while this session is being exited.")

(defvar-local agent-auto--handover-answer nil
  "The file this session was asked to write its handover to, or nil.")

(defvar-local agent-auto--handed-over nil
  "The state of the handover this session's close has left, or nil.
It is nil again once the session works on: a later close needs a
handover of its own.")

(defvar-local agent-auto--closing nil
  "What this session reported when it began to close itself, or nil.
A cons of the kind of the result, `review' or `blocked', and its text;
see `agent-auto--close-itself'.  The handover of that close keeps both,
whatever the session then says in it.  It is nil again once a turn of
the user's starts in the session.")

(defvar-local agent-auto--back nil
  "Non-nil once this session's task was told that the session works again.
A task that waits on someone goes back to its keyword when a turn starts
in its session; the task is looked at for the first such turn only.")

(defvar-local agent-auto--decision-file nil
  "The file this session was asked to write its decision to, or nil.
See `agent-auto-decision-instructions'.")

(defvar-local agent-auto--checked nil
  "The values of this session already searched for among the tasks.")

(defvar agent-auto--timer nil
  "Timer running `agent-auto--tick'.")

(defvar agent-auto--queue nil
  "Steps waiting to run, each a function of no arguments.")

(defvar agent-auto--queue-timer nil
  "Timer running the next step of `agent-auto--queue'.")

(defvar agent-auto--marks-timer nil
  "Timer running `agent-auto--refresh-marks', or nil when none is pending.")

(defvar-local agent-auto--marked-tick nil
  "The `buffer-chars-modified-tick' of this agenda when it was last marked.
More exactly, when its marks were last brought up to date or asked for.
Nil in an agenda that was never marked, or was built again since.")

(defvar agent-auto--processes nil
  "The subprocesses now running.")

(defvar agent-auto--starting nil
  "The starts in flight, each a cons of a link and the checkout it holds.")

(defvar agent-auto--pending nil
  "Results not yet written, each a list of a link, a kind, a text and a flag.
See `agent-auto--conclude'.")

(defvar agent-auto--handovers nil
  "The handover receipts not yet written on their tasks, the oldest first.
Each is a plist, as `agent-auto--record-handover' makes it, and has a
file of its own under `agent-auto-handover-directory'.")

(defvar agent-auto--returning nil
  "The links of the tasks to take out of waiting, their sessions working again.
See `agent-auto--return'.")

(defvar agent-auto--last-handover-id nil
  "The id of the receipt made last, so that the next one sorts after it.")

(defvar agent-auto--flush-timer nil
  "Timer running `agent-auto--run-flush', or nil when none is pending.")

(defvar agent-auto--approved nil
  "The link the user has just agreed to, though it replaces another, or nil.
It is a cons of the marker of the task and the session's buffer, set by
`agent-auto--confirm-delivery' and used up by
`agent-auto--record-delivery'.")

(defvar agent-auto--missing (make-hash-table :test #'equal)
  "Hash table from a recorded session that is not running to when that was seen.
The key is a cons of the task's file and the recorded value.")

(defvar agent-auto--turn-end-delay 2
  "Seconds after a session's turn ends before its last reply is read.
The transcript is written a moment after the event.")

(defvar agent-auto--turn-end-retries 5
  "Times a turn's end is looked at again while its reply cannot be read.
A turn that ends within seconds of the session's start can end before
the backend has reported the session's id, by which its transcript is
found.")

(defvar agent-auto--start-check-delay 10
  "Seconds after a session starts before it is checked for a dialog.
See `agent-auto--check-dialog'.")

(defmacro agent-auto--guard (what &rest body)
  "Evaluate BODY, reporting an error instead of signalling it.
WHAT says what was being done.  Code run from a timer, a sentinel or a
hook must not signal."
  (declare (indent 1) (debug (form body)))
  `(condition-case err
       (progn ,@body)
     (error (message "agent-auto: %s: %s" ,what (error-message-string err))
            (agent-auto--failed "%s: %s" ,what (error-message-string err))
            nil)))

(defun agent-auto--failed (format-string &rest arguments)
  "Run `agent-auto-failure-functions' on the failure FORMAT-STRING describes.
ARGUMENTS are formatted into FORMAT-STRING.  The failure is passed under
the job `agent-auto': it is an error of unattended work, which recurs on
every run while its cause lasts."
  (agent-auto--run-failure-functions
   'agent-auto (apply #'format format-string arguments)))

(defun agent-auto--item-failed (format-string &rest arguments)
  "Run `agent-auto-failure-functions' on one item's failure.
FORMAT-STRING and ARGUMENTS describe it, as for `agent-auto--failed'.  The
item is a task, session or receipt, and its failure is reported once, so
it is passed under the job `agent-auto-item'."
  (agent-auto--run-failure-functions
   'agent-auto-item (apply #'format format-string arguments)))

(defun agent-auto--run-failure-functions (job text)
  "Call each of `agent-auto-failure-functions' with JOB and an error of TEXT.
An error in one of the functions is logged, not signaled."
  (let ((err (list 'error text)))
    (run-hook-wrapped 'agent-auto-failure-functions
                      (lambda (function)
                        (with-demoted-errors "agent-auto: a failure function failed: %S"
                          (funcall function job err))
                        nil))))

;;;; The mode

;;;###autoload
(define-minor-mode agent-auto-mode
  "Start sessions, unattended, on Org tasks tagged for an agent.
Every `agent-auto-interval' seconds, look in `agent-auto-files' for open
TODOs that carry `agent-auto-ready-tag', have a directory that exists
\(`agent-todo-directory-property', their own or inherited), record no
session and are not vetoed by `agent-auto-eligible-functions', and start
a session on each: in that directory, or in a worktree when another
tracked session holds the checkout, with the task's heading and body as
its brief, followed by `agent-auto-instructions'.

The task records its session in `agent-auto-session-property', so it is
started once.  When the session's turn ends, the tag is replaced by
`agent-auto-review-tag', `agent-auto-blocked-tag' or
`agent-auto-stuck-tag', and the result is written in
`agent-auto-result-property'.  A task sent to a session by hand is
recorded the same way and gets its session's result the same way,
whatever its tags, but is never stuck for a reply without a status line.

While a task's session is open, its heading and its lines in an Org
agenda show `agent-auto-working-mark' or `agent-auto-waiting-mark'.

A session that `agent-exit' closes while its task is open is first asked
for a handover, with `agent-auto-handover-prompt', which becomes a dated
note in the task's log, its result and its tag.

`agent-delegate-tasks' starts such a session at once on the task at
point, which it tags.  A session started in either way is unattended.
It starts snoozed and unshown, and is closed, by itself and through the
same handover, when its turn ends with \"Status: done\", \"Status: done,
pending verification\" or \"Status: waiting on you\", unless its backend
reports background work still running.  Once the user submits a prompt
in it, it is his own and is no longer closed for him."
  :global t
  :group 'agent-auto
  (agent-auto--reset)
  (if agent-auto-mode
      (agent-auto--enable)
    (agent-auto--disable)))

(defun agent-auto--enable ()
  "Watch sessions and start the timer; refuse without ripgrep."
  (unless (executable-find "rg")
    (setq agent-auto-mode nil)
    (user-error "`agent-auto-mode' needs ripgrep (rg) to search for tasks"))
  (unless agent-todo-directory-property
    (message "agent-auto: no task has a directory while `agent-todo-directory-property' is nil"))
  (agent-auto--install))

(defconst agent-auto--hooks
  '((agent-session-event-functions . agent-auto--on-event)
    (agent-session-id-functions . agent-auto--on-id)
    (agent-start-dialog-owner-functions . agent-auto--looks-after-dialog-p)
    (agent-before-delivery-functions . agent-auto--confirm-delivery)
    (agent-delivery-functions . agent-auto--record-delivery)
    (agent-recorded-session-functions . agent-auto--recorded-session)
    (agent-session-state-change-functions . agent-auto--schedule-marks)
    (agent-session-id-functions . agent-auto--schedule-marks)
    (agent-before-exit-step-functions . agent-auto--handover-step)
    (agent-before-exit-stopped-functions . agent-auto--exit-stopped)
    (after-save-hook . agent-auto--after-save)
    (kill-buffer-hook . agent-auto--session-killed)
    (org-mode-hook . agent-auto--schedule-marks)
    (org-agenda-finalize-hook . agent-auto--mark-agenda)
    (org-agenda-mode-hook . agent-auto--schedule-marks)
    (post-command-hook . agent-auto--check-agenda))
  "The hooks of the mode, each a cons of a hook and the function it gets.
The functions go on the global value of each hook.  An agenda is marked
from three of them, since no one of them sees every change of its text:
see `agent-auto--mark-agenda' and `agent-auto--check-agenda'.")

(defconst agent-auto--inherited-variables
  '(agent-auto--link agent-auto--unattended)
  "The variables of a session that the session replacing it takes over.
See `agent-session-inherited-variables'.")

(defun agent-auto--install ()
  "Install everything the mode needs while it is on, each thing once.
That is its hooks, the variables its sessions pass on, the handover
receipts left on disk, which are then written from a timer of their own,
and its timer, which replaces any timer already running the search.
Calling this again changes nothing but the timers, so the end of this
file calls it when the file is loaded while the mode is on: an Emacs
that turned the mode on with an older version of the file then has what
this version installs, without the mode being toggled."
  (dolist (variable agent-auto--inherited-variables)
    (add-to-list 'agent-session-inherited-variables variable))
  (pcase-dolist (`(,hook . ,function) agent-auto--hooks)
    (add-hook hook function))
  ;; An older version showed decisions in the task's body before saving;
  ;; an Emacs that loaded it still has its hook.
  (remove-hook 'before-save-hook 'agent-auto--before-save)
  (agent-auto--schedule-marks)
  (agent-auto--guard "reading the handover receipts"
    (agent-auto--load-handovers))
  (cancel-function-timers #'agent-auto--run-flush)
  (when (or agent-auto--handovers agent-auto--pending agent-auto--returning)
    (agent-auto--schedule-flush))
  (cancel-function-timers #'agent-auto--tick)
  (setq agent-auto--timer
        (run-with-timer agent-auto-interval agent-auto-interval
                        #'agent-auto--tick)))

(defun agent-auto--disable ()
  "Stop watching sessions."
  (setq agent-session-inherited-variables
        (seq-difference agent-session-inherited-variables
                        agent-auto--inherited-variables))
  (pcase-dolist (`(,hook . ,function) agent-auto--hooks)
    (remove-hook hook function))
  (agent-auto--remove-marks))

(defun agent-auto--reset ()
  "Cancel the timers and subprocesses and forget the steps waiting.
Results and handovers not yet written are kept."
  (dolist (timer (list agent-auto--timer agent-auto--queue-timer
                       agent-auto--marks-timer agent-auto--flush-timer))
    (when (timerp timer)
      (cancel-timer timer)))
  (dolist (process agent-auto--processes)
    (when (process-live-p process)
      (set-process-sentinel process #'ignore)
      (delete-process process))
    (when (buffer-live-p (process-buffer process))
      (kill-buffer (process-buffer process))))
  (setq agent-auto--timer nil
        agent-auto--queue-timer nil
        agent-auto--marks-timer nil
        agent-auto--flush-timer nil
        agent-auto--queue nil
        agent-auto--processes nil
        agent-auto--starting nil))

;;;###autoload
(defun agent-auto-run-now ()
  "Look for ready tasks now instead of waiting for the timer."
  (interactive)
  (unless agent-auto-mode
    (user-error "Turn `agent-auto-mode' on first"))
  (agent-auto--tick))

(defun agent-auto--tick ()
  "Bring the tasks and their sessions up to date, then look for ready tasks."
  (agent-auto--guard "updating tasks"
    (mapc #'agent-auto--sync-session (agent-auto--linked-buffers))
    (mapc #'agent-auto--check-dialog (agent-auto--linked-buffers))
    (agent-auto--check-silence)
    (agent-auto--flush))
  (agent-auto--schedule-marks)
  (agent-auto--guard "searching for tasks"
    (agent-auto--scan)))

(defun agent-auto--log (format-string &rest arguments)
  "Log FORMAT-STRING with ARGUMENTS to *Messages* without echoing it."
  (let ((inhibit-message t))
    (apply #'message (concat "agent-auto: " format-string) arguments)))

;;;; Steps

(defun agent-auto--enqueue (function)
  "Run FUNCTION, of no arguments, as a step of its own.
Steps run one at a time, each from a timer, so that Emacs handles input
between them."
  (setq agent-auto--queue (nconc agent-auto--queue (list function)))
  (agent-auto--schedule-step))

(defun agent-auto--schedule-step ()
  "Arrange for the next step to run."
  (unless (timerp agent-auto--queue-timer)
    (setq agent-auto--queue-timer
          (run-with-timer 0 nil #'agent-auto--run-step))))

(defun agent-auto--run-step ()
  "Run the next step of `agent-auto--queue'."
  (setq agent-auto--queue-timer nil)
  (when-let* ((step (pop agent-auto--queue)))
    (agent-auto--guard "running a step"
      (funcall step)))
  (when agent-auto--queue
    (agent-auto--schedule-step)))

(defun agent-auto--call (program arguments directory callback)
  "Run PROGRAM with ARGUMENTS in DIRECTORY without waiting for it.
Call CALLBACK with its exit status and its output when it ends.  A nil
DIRECTORY is the home directory."
  (let* ((default-directory (or directory (expand-file-name "~/")))
         (output (generate-new-buffer " *agent-auto*" t))
         (process (make-process
                   :name "agent-auto"
                   :buffer output
                   :command (cons program arguments)
                   :noquery t
                   :connection-type 'pipe
                   :sentinel (lambda (process _event)
                               (unless (process-live-p process)
                                 (agent-auto--finish-call process callback))))))
    (push process agent-auto--processes)
    process))

(defun agent-auto--finish-call (process callback)
  "Call CALLBACK with the exit status and output of PROCESS, which ended."
  (setq agent-auto--processes (delq process agent-auto--processes))
  (let* ((buffer (process-buffer process))
         (output (with-current-buffer buffer (buffer-string))))
    (kill-buffer buffer)
    (agent-auto--guard "reading a subprocess"
      (funcall callback (process-exit-status process) output))))

;;;; Searching

(defun agent-auto--scan ()
  "Search the files for ready tasks, recorded sessions and recorded waits.
Waits are searched for only while `agent-auto-wait-over-functions' has a
function to ask.  Each file ripgrep finds is then visited in a step of
its own.  Nothing is searched while the steps of the search before are
still running."
  (unless (or agent-auto--queue agent-auto--processes)
    (when-let* ((files (agent-auto--files)))
      (agent-auto--call
       "rg"
       (append '("--files-with-matches" "--null" "--fixed-strings"
                 "--no-messages")
               (mapcan (lambda (pattern) (list "-e" pattern))
                       (append
                        (list (format ":%s:" agent-auto-ready-tag))
                        (and agent-auto-wait-over-functions
                             (list (format ":%s:" agent-auto-wait-property)))
                        (agent-auto--unchecked-values)))
               '("--")
               files)
       nil
       (lambda (_status output)
         (dolist (file (split-string output "\0" t))
           (agent-auto--enqueue (lambda () (agent-auto--visit-file file)))))))))

(defun agent-auto--files ()
  "Return the Org files to search, as absolute names of files that exist."
  (let ((entries (cond ((functionp agent-auto-files)
                        (funcall agent-auto-files))
                       (agent-auto-files)
                       (t (org-agenda-files t)))))
    (seq-filter #'file-regular-p
                (mapcan (lambda (entry)
                          (let ((name (expand-file-name entry)))
                            (if (file-directory-p name)
                                (directory-files name t "\\.org\\'")
                              (list name))))
                        entries))))

(defun agent-auto--unchecked-values ()
  "Return the values of the sessions not yet searched for among the tasks.
A session resumed or restarted is linked again to the task that records
it; each of its values, its id and its buffer's name, is searched for
once.  The values returned are marked as searched."
  (mapcan (lambda (buffer)
            (let* ((values (agent-auto--session-values buffer))
                   (new (seq-difference
                         values
                         (buffer-local-value 'agent-auto--checked buffer))))
              (with-current-buffer buffer
                (setq agent-auto--checked values))
              new))
          (agent-auto--unlinked-buffers)))

(defun agent-auto--visit-file (file)
  "Link the sessions FILE records and queue its ready tasks.
The tasks whose wait is over leave the waiting keyword.  A file whose
buffer has unsaved edits is left for a later search."
  (when-let* ((buffer (agent-auto--org-buffer file)))
    (with-current-buffer buffer
      (agent-auto--attach-recorded file))
    (when (eq (agent-auto--editable-buffer file) buffer)
      (with-current-buffer buffer
        (agent-auto--check-waits))
      (dolist (marker (with-current-buffer buffer
                        (agent-auto--ready-headings)))
        (agent-auto--enqueue
         (lambda () (agent-auto--consider file marker)))))))

(defun agent-auto--ready-headings ()
  "Return a marker at each heading of the buffer that shows the ready tag."
  (org-with-wide-buffer
   (goto-char (point-min))
   (let ((regexp (format "^\\*+[ \t]+.*:%s:" (regexp-quote agent-auto-ready-tag)))
         (case-fold-search nil)
         markers)
     (while (re-search-forward regexp nil t)
       (push (copy-marker (line-beginning-position)) markers))
     (nreverse markers))))

(defun agent-auto--consider (file marker)
  "Start the task at MARKER in FILE if it may be started.
A ready task that records a session is checked for that session
instead; see `agent-auto--check-missing'.  No task is started while the
anger lock is active; see `agent-auto--lock-allows-start-p'."
  (unwind-protect
      (when-let* ((buffer (marker-buffer marker))
                  ((eq (agent-auto--editable-buffer file) buffer)))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (goto-char marker)
           (when (agent-auto--ready-task-p)
             (if-let* ((recorded (org-entry-get
                                  nil agent-auto-session-property)))
                 (agent-auto--check-missing file recorded)
               (when-let* (((agent-auto--lock-allows-start-p))
                           (directory (agent-auto--eligible-directory)))
                 (agent-auto--start file directory)))))))
    (set-marker marker nil)))

(defun agent-auto--lock-allows-start-p ()
  "Return non-nil unless the anger lock would block a new session's brief.
A session started while that lock is active has its brief blocked by its
hook, and the task would record a session that was given nothing.  The
task stays ready instead and is considered again on a later search.
The reason is logged."
  (let ((reason (agent-anger-lock-refusal)))
    (when reason
      (agent-auto--log "No task is started: %s" reason))
    (not reason)))

(defun agent-auto--ready-task-p ()
  "Return non-nil when point is on an open TODO that carries the ready tag."
  (and (org-at-heading-p)
       (org-entry-is-todo-p)
       (member agent-auto-ready-tag (org-get-tags nil t))
       t))

(defun agent-auto--eligible-directory ()
  "Return the directory of the task at point if it may be started, or nil.
The directory is the one `agent-todo-directory-property' names, and must
exist.  A task whose text needs the user's approval is never started by
the timer; see `agent-auto-approval-functions'.  Any function in
`agent-auto-eligible-functions' can veto the task, asked with
`agent-auto-approval' nil."
  (when-let* ((agent-todo-directory-property)
              (directory (let ((inhibit-message t))
                           (agent-todo--property-directory)))
              ((not (agent-auto--approval-required-p)))
              ((let ((agent-auto-approval nil))
                 (save-excursion
                   (run-hook-with-args-until-failure
                    'agent-auto-eligible-functions)))))
    directory))

(defun agent-auto--check-missing (file recorded)
  "Mark the task in FILE stuck when its RECORDED session stays away.
A session can be away for a while, as after Emacs restarts and before it
is resumed, so the task is stuck only once the session has not been
running for `agent-auto-silence-timeout'."
  (let ((key (cons file recorded))
        (now (float-time)))
    (if (agent-auto--session-live-p recorded)
        (remhash key agent-auto--missing)
      (let ((since (or (gethash key agent-auto--missing)
                       (puthash key now agent-auto--missing))))
        (when (> (- now since) (* 60 agent-auto-silence-timeout))
          (remhash key agent-auto--missing)
          (agent-auto--conclude
           (agent-auto-link-create :file file :recorded recorded)
           'stuck "its session is not running" t))))))

(defun agent-auto--session-live-p (recorded)
  "Return non-nil when the session a task records as RECORDED is running.
A session being started counts."
  (or (seq-some (lambda (start)
                  (equal (agent-auto-link-recorded (car start)) recorded))
                agent-auto--starting)
      (agent-auto--session-buffer recorded)))

(defun agent-auto--session-buffer (recorded)
  "Return the live buffer of the session a task records as RECORDED, or nil."
  (seq-find (lambda (buffer)
              (or (member recorded (agent-auto--session-values buffer))
                  (when-let* ((link (buffer-local-value 'agent-auto--link
                                                        buffer)))
                    (equal (agent-auto-link-recorded link) recorded))))
            (agent-session-buffers)))

;;;; Starting

(defun agent-auto--delegation-text (edit approval)
  "Check EDIT against the current task and return the text for APPROVAL.
EDIT is nil or the original task text paired with an edited brief.
An edited brief always requires explicit approval."
  (let ((source (agent-auto--task-text)))
    (if (not edit) source
      (unless (and approval (equal source (car edit))
                   (stringp (cdr edit)) (not (string-blank-p (cdr edit))))
        (user-error "Review the saved task and delegation text again"))
      (cdr edit))))

(defun agent-auto--start (file directory &optional unsaved answer approval edit)
  "Start a session in DIRECTORY on the task at point, which is in FILE.
The task records the start before anything else happens, so that it is
never started twice, and its buffer is then saved.  With UNSAVED non-nil
the buffer is left unsaved: the user has edits of his own in it.  ANSWER,
when non-nil, is the user's answer to the task's decision, which ends
the brief.  APPROVAL is the user's approval of the task's text and
ANSWER for DIRECTORY, as `agent-auto--approve' returns it, or nil; a
task that needs one, and one given APPROVAL, is not started, with an
error, unless APPROVAL is of the text and directory as they are now; see
`agent-auto--unapproved'.  For an edited delegation, EDIT pairs the
original text with the approved replacement.  Return the session link."
  (when (and edit answer) (user-error "Review a decision separately"))
  (when-let* ((problem (agent-auto--unapproved
                        directory (if edit (agent-auto--delegation-text edit approval)
                                    (agent-auto--task-text answer))
                        approval)))
    (error "No session was started: %s" problem))
  (let* ((backend (agent-auto--backend))
         (entry (agent-todo--collect-at-point))
         (link (agent-auto-link-create :file file
                                       :recorded (agent-auto--placeholder)))
         (decision-file (agent-auto--new-decision-file)))
    (agent-auto--record (agent-auto-link-recorded link) backend)
    (unless unsaved
      (agent-todo--save))
    (agent-auto--launch link backend directory
                        (agent-todo--slug (plist-get entry :title))
                        (agent-auto--join
                         (agent-auto--brief entry (cdr edit))
                         (agent-auto--decision-instructions decision-file)
                         answer)
                        decision-file)
    link))

(defun agent-auto--backend ()
  "Return the backend to start sessions with, or signal an error.
It is the one `agent-auto-backend' names, else the one
`agent-todo-backend' names, else the only registered backend."
  (let ((option (cond (agent-auto-backend 'agent-auto-backend)
                      (agent-todo-backend 'agent-todo-backend))))
    (cond (option
           (if (agent-backend (symbol-value option))
               (symbol-value option)
             (error "`%s' names `%s', which is not registered"
                    option (symbol-value option))))
          ((= (length agent-backends) 1) (caar agent-backends))
          (t (error "Set `agent-auto-backend' or `agent-todo-backend': %s"
                    (if agent-backends
                        "several backends are registered"
                      "no backend is registered"))))))

(defun agent-auto--placeholder ()
  "Return a value recording a session that is being started."
  (format "starting-%s-%04x" (format-time-string "%Y%m%dT%H%M%S")
          (random #x10000)))

(defun agent-auto--record (value backend)
  "Record VALUE as the BACKEND session of the task at point, started now."
  (let ((inhibit-message t))
    (org-entry-put nil agent-auto-session-property value)
    (org-entry-put nil agent-auto-backend-property (symbol-name backend))
    (org-entry-put nil agent-auto-started-property
                   (format-time-string "[%Y-%m-%d %a %H:%M]"))))

(defun agent-auto--brief (entry &optional text)
  "Return the brief of a session on ENTRY, a plist of `:title' and `:body'.
Use the approved TEXT when supplied.  Append `agent-auto-instructions'."
  (let ((task (or text (agent-todo--format-prompt entry))))
    (if (member agent-auto-instructions '(nil ""))
        task
      (concat task "\n\n" agent-auto-instructions))))

(defun agent-auto--join (&rest texts)
  "Return the TEXTS that are not nil or empty, as paragraphs."
  (string-join (seq-remove (lambda (text) (member text '(nil ""))) texts)
               "\n\n"))

;;;; Approving the text an unattended session is given

(defun agent-auto--approval-required-p ()
  "Return non-nil when the text of the task at point needs the user's approval.
That is when a function of `agent-auto-approval-functions' returns
non-nil, or signals an error."
  (save-excursion
    (run-hook-wrapped 'agent-auto-approval-functions
                      (lambda (function)
                        (condition-case nil
                            (funcall function)
                          (error t))))))

(defun agent-auto--task-text (&optional answer)
  "Return the text of the task at point that a new session on it is given.
It is the task's heading and body, then ANSWER when non-nil: the parts
of the brief that come from the task and from an answer to its
decision, which an approval covers.  `agent-auto-instructions' and
`agent-auto-decision-instructions', the user's own configuration, are
added to them in the brief."
  (agent-auto--join (agent-todo--format-prompt (agent-todo--collect-at-point))
                    answer))

(defun agent-auto--approval-hash (directory text)
  "Return the approval of TEXT given to a session in DIRECTORY.
It is the SHA-256 of DIRECTORY, as an absolute directory name, and of
TEXT, so that a change to either of them gives another."
  (secure-hash 'sha256
               (concat (file-name-as-directory (expand-file-name directory))
                       "\0" text)))

(defun agent-auto--unapproved (directory text approval)
  "Return why TEXT may not go to an unattended session in DIRECTORY, or nil.
Point is on the task.  TEXT needs approval when the task's text does, as
`agent-auto--approval-required-p' says, and when APPROVAL is non-nil, the
caller having asked for it.  It may then go only when APPROVAL is the
hash of TEXT and DIRECTORY that `agent-auto--approval-hash' gives: a
change to the task's title or body, to an answer, or to the directory,
since the user approved them, voids the approval."
  (when (or approval (agent-auto--approval-required-p))
    (cond ((null approval) "its text has not been approved")
          ((not (equal approval (agent-auto--approval-hash directory text)))
           "its text or its directory changed after you approved them"))))

(defun agent-auto--approve (plans)
  "Show PLANS to the user and ask him to approve them; return their approvals.
Each plan is a plist of `:title', the task's title; `:how', which
session the text goes to; `:directory', where that session runs; and
`:text', the exact text it is given, as `agent-auto--unapproved' checks
it.  Every text is shown in full, in a buffer of its own, before the
question.  Return the approval of each plan, in order, when the user
approves them all; signal a `user-error' when he does not."
  (unless (agent-auto--ask-approval (agent-auto--approval-text plans)
                                    (length plans))
    (user-error "Nothing was done: you did not approve the text"))
  (mapcar (lambda (plan)
            (agent-auto--approval-hash (plist-get plan :directory)
                                       (plist-get plan :text)))
          plans))

(defun agent-auto--approve-some (plans)
  "Ask the user to approve those of PLANS that are not nil, all at once.
Return a list as long as PLANS: the approval of each plan, and nil in
place of nil.  Nothing is asked when every plan is nil.  See
`agent-auto--approve'."
  (let ((approvals (and (delq nil (copy-sequence plans))
                        (agent-auto--approve (delq nil (copy-sequence plans))))))
    (mapcar (lambda (plan) (and plan (pop approvals))) plans)))

(defun agent-auto--approval-text (plans)
  "Return what the user reads before approving PLANS.
See `agent-auto--approve'."
  (concat
   "Each session below is given exactly the text between the lines.\n"
   "A new session's brief also holds your `agent-auto-instructions'\n"
   "and `agent-auto-decision-instructions', unless it is given this\n"
   "text only.\n"
   "Approve only text you have read: any change voids the approval.\n"
   (mapconcat
    (lambda (plan)
      (format "\nTask: %s\nGoes to: %s, in %s\n-----\n%s\n-----\n"
              (plist-get plan :title) (plist-get plan :how)
              (abbreviate-file-name (plist-get plan :directory))
              (plist-get plan :text)))
    plans "")))

(defconst agent-auto--approval-buffer "*Agent approval*"
  "The name of the buffer that shows the text the user is asked to approve.")

(defun agent-auto--ask-approval (text count)
  "Show TEXT and ask the user whether COUNT sessions may be given it.
TEXT is shown in a buffer of its own, which is gone after the answer.
Return non-nil when the user says yes."
  (let ((buffer (get-buffer-create agent-auto--approval-buffer)))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer buffer
            (special-mode)
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert text))
            (goto-char (point-min)))
          (pop-to-buffer buffer)
          (y-or-n-p (format "Give %s exactly this text? "
                            (if (= count 1)
                                "this session"
                              (format "these %d sessions" count)))))
      (kill-buffer buffer))))

(defun agent-auto--launch (link backend directory slug brief
                                &optional decision-file)
  "Start a BACKEND session named after SLUG on LINK's task, with BRIEF.
It runs in DIRECTORY, or in a worktree of DIRECTORY's checkout when
another tracked session holds that checkout.  A failure marks the task
stuck.  DECISION-FILE is the file the brief asks the session to write
its decision to."
  (let* ((checkout (agent-auto--checkout directory))
         (start (cons link checkout)))
    (push start agent-auto--starting)
    (condition-case err
        (if (and checkout (agent-auto--checkout-held-p checkout start))
            (agent-auto--add-worktree
             checkout slug
             (lambda (worktree problem)
               (if problem
                   (agent-auto--start-failed start problem)
                 (setcdr start worktree)
                 (agent-auto--spawn
                  start backend
                  (agent-auto--worktree-directory directory checkout worktree)
                  directory slug brief decision-file))))
          (agent-auto--spawn start backend directory directory slug brief
                             decision-file))
      (error (agent-auto--start-failed start (error-message-string err))))))

(defun agent-auto--start-out-of-sight (session name &rest options)
  "Start SESSION named after NAME with OPTIONS, and return its buffer.
OPTIONS are as `agent--start-named-session' takes them.  Nothing is
asked, and the windows, the current buffer and its point are left as
they were; see `agent--call-out-of-sight'."
  (apply #'agent--call-out-of-sight #'agent--start-named-session
         session name options))

(defun agent-auto--spawn (start backend directory account-directory slug brief
                               &optional decision-file)
  "Start the BACKEND session of START in DIRECTORY with BRIEF.
START is an entry of `agent-auto--starting'.  The session is named
after SLUG and runs under the account ACCOUNT-DIRECTORY gets, which is
the task's own directory even when DIRECTORY is a worktree made for it.
Nothing is asked, and the windows are left as they are.  The session
starts snoozed, since nobody is watching it: it is listed with the
sessions set aside and fires no ready alert.  It is to write its
decision to DECISION-FILE."
  (condition-case err
      (let* ((directory (file-name-as-directory (expand-file-name directory)))
             (buffer
              (agent-auto--start-out-of-sight
               (agent-session-create
                :backend backend
                :account (agent-account-resolve backend nil
                                                account-directory)
                :directory directory)
               slug
               :initial-prompt brief)))
        (setq agent-auto--starting (delq start agent-auto--starting))
        (agent-auto--attach buffer (car start) t)
        (with-current-buffer buffer
          (setq agent-auto--decision-file decision-file))
        (agent--set-snoozed buffer t)
        (agent-auto--sync-session buffer)
        (run-with-timer agent-auto--start-check-delay nil
                        #'agent-auto--check-dialog buffer)
        (agent-auto--log "started %s in %s" (buffer-name buffer)
                         (abbreviate-file-name directory)))
    (error (agent-auto--start-failed start (error-message-string err)))))

(defun agent-auto--start-failed (start reason)
  "Mark the task of START stuck because its session did not start for REASON."
  (setq agent-auto--starting (delq start agent-auto--starting))
  (message "agent-auto: could not start a session: %s" reason)
  (agent-auto--item-failed "could not start a session for “%s”: %s"
                           (or (ignore-errors (agent-auto--link-title (car start)))
                               "a task")
                           reason)
  (agent-auto--conclude (car start) 'stuck (concat "start failed: " reason) t)
  (agent-auto--decision-not-started (car start) reason))

(defun agent-auto--attach (buffer link &optional unattended)
  "Record that session BUFFER works on the task of LINK.
UNATTENDED is non-nil for a session started unattended, by the timer or
by `agent-delegate-tasks'; see `agent-auto--unattended'."
  (with-current-buffer buffer
    (setq agent-auto--link link
          agent-auto--unattended unattended
          agent-auto--last-event (float-time)
          agent-auto--settled nil
          agent-auto--exiting nil
          agent-auto--handed-over nil
          agent-auto--closing nil
          agent-auto--back nil))
  (agent-auto--schedule-marks))

;;;; Where sessions run

(defun agent-auto--checkout (directory)
  "Return the root of the Git checkout holding DIRECTORY, or nil."
  (when-let* ((root (locate-dominating-file directory ".git")))
    (file-name-as-directory (file-truename root))))

(defun agent-auto--checkout-held-p (checkout &optional except)
  "Return non-nil when a tracked session runs, or is to run, in CHECKOUT.
A tracked session is one linked to a task.  EXCEPT is a start in flight
that does not count."
  (or (seq-some (lambda (start)
                  (and (not (eq start except))
                       (equal (cdr start) checkout)))
                agent-auto--starting)
      (seq-some (lambda (buffer)
                  (when-let* ((session (agent-session buffer))
                              (directory (agent-session-directory session)))
                    (equal (agent-auto--checkout directory) checkout)))
                (agent-auto--linked-buffers))))

(defun agent-auto--add-worktree (checkout slug callback)
  "Find or create a worktree of CHECKOUT named after SLUG.
Call CALLBACK with the worktree and nil, or with nil and why it could
not be created.  It goes in `agent-branch-worktree-directory', under the
repository's name, on the branch agent-auto/NAME.  Creating it can take
a while in a large repository, so it is not waited for."
  (let* ((path (agent-auto--free-worktree checkout slug))
         (name (file-name-nondirectory (directory-file-name path)))
         (branch (concat "agent-auto/" name)))
    (if (file-exists-p path)
        (funcall callback path nil)
      (make-directory (file-name-directory (directory-file-name path)) t)
      (agent-auto--git checkout "worktree" "prune")
      (agent-auto--call
       "git"
       (if (zerop (agent-auto--git checkout "rev-parse" "--verify" "--quiet"
                                   (concat "refs/heads/" branch)))
           (list "worktree" "add" (directory-file-name path) branch)
         (list "worktree" "add" "-b" branch (directory-file-name path)))
       checkout
       (lambda (status output)
         (if (zerop status)
             (funcall callback path nil)
           (funcall callback nil
                    (format "could not create the worktree %s: %s"
                            (abbreviate-file-name path)
                            (string-trim output)))))))))

(defun agent-auto--free-worktree (checkout slug)
  "Return a worktree path of CHECKOUT for SLUG that no tracked session holds.
A path that exists and is no worktree is passed over."
  (let ((base (expand-file-name (agent--git-repository-name checkout)
                                agent-branch-worktree-directory))
        (n 1)
        path)
    (while (progn
             (setq path (file-name-as-directory
                         (file-truename
                          (expand-file-name
                           (if (= n 1) slug (format "%s-%d" slug n))
                           base))))
             (or (agent-auto--checkout-held-p path)
                 (and (file-exists-p path)
                      (not (file-exists-p (expand-file-name ".git" path))))))
      (setq n (1+ n)))
    path))

(defun agent-auto--git (checkout &rest arguments)
  "Run git with ARGUMENTS in CHECKOUT and return its exit status."
  (let ((default-directory checkout))
    (apply #'call-process "git" nil nil nil arguments)))

(defun agent-auto--worktree-directory (directory checkout worktree)
  "Return the directory in WORKTREE that DIRECTORY is in CHECKOUT.
That is WORKTREE itself when it has no such directory."
  (let ((inside (file-name-as-directory
                 (expand-file-name
                  (file-relative-name (file-truename directory) checkout)
                  worktree))))
    (if (file-directory-p inside) inside worktree)))

;;;; Watching sessions

(defun agent-auto--linked-buffers ()
  "Return the live session buffers linked to a task."
  (seq-filter (lambda (buffer) (buffer-local-value 'agent-auto--link buffer))
              (agent-session-buffers)))

(defun agent-auto--unlinked-buffers ()
  "Return the live session buffers linked to no task."
  (seq-remove (lambda (buffer) (buffer-local-value 'agent-auto--link buffer))
              (agent-session-buffers)))

(defun agent-auto--session-values (buffer)
  "Return what a task can record session BUFFER as, the preferred value first.
That is its id, when known, and its buffer's name."
  (delq nil (list (when-let* ((session (agent-session buffer)))
                    (agent-session-id session))
                  (buffer-name buffer))))

(defun agent-auto--on-event (buffer event)
  "Follow EVENT of session BUFFER when it works on a task.
For `agent-session-event-functions'."
  (when (buffer-local-value 'agent-auto--link buffer)
    (agent-auto--guard "following a session"
      (with-current-buffer buffer
        (setq agent-auto--last-event (float-time))
        (pcase event
          ((or 'stop 'idle-prompt)
           (unless (agent-auto--chain-turn-p buffer)
             (run-with-timer agent-auto--turn-end-delay nil
                             #'agent-auto--turn-end buffer
                             agent-auto--turn-end-retries)))
          ('blocked
           (unless (agent-auto--chain-turn-p buffer)
             (agent-auto--settle
              buffer 'blocked
              "the session waits at a permission or input prompt, or was interrupted"))
           (agent-auto--unsnooze buffer))
          ('exit-request (setq agent-auto--exiting t))
          ('user-submit (setq agent-auto--exiting nil
                              agent-auto--settled nil)
                        (agent-auto--attend buffer)
                        (agent-auto--turn-started buffer)
                        (agent-auto--decision-worked-on buffer))
          ((or 'submit 'activity)
           (setq agent-auto--settled nil)
           (unless (agent-auto--chain-turn-p buffer)
             (agent-auto--turn-started buffer)
             (agent-auto--decision-worked-on buffer))))))))

(defun agent-auto--turn-started (buffer)
  "Note that a turn of the user's started in session BUFFER.
That is any turn but those of the session's exit; see
`agent-auto--chain-turn-p'.  A handover the session left when its exit
was asked for no longer closes it: the exit was abandoned, and a later
one asks for a handover again, which no longer keeps what the session
reported before a close of its own.  A task that waits on someone leaves the
waiting keyword, the work on it being resumed, and a receipt not yet
written on the task no longer sets it waiting."
  (with-current-buffer buffer
    (setq agent-auto--handed-over nil
          agent-auto--closing nil))
  (when-let* ((link (buffer-local-value 'agent-auto--link buffer)))
    (agent-auto--mark-resumed link)
    (unless (buffer-local-value 'agent-auto--back buffer)
      (with-current-buffer buffer
        (setq agent-auto--back t))
      (agent-auto--return link))))

(defun agent-auto--attend (buffer)
  "Make session BUFFER, started unattended, the user's own from now on.
The user steps into such a session by submitting a prompt in it, which
its backend reports as the event `user-submit'.  A prompt a program
submits, as a notice delivered to the session, and a turn its own
background work starts are no such thing, and leave it unattended.  The
session leaves the snooze it was started in, and a reply of its without
a status line no longer leaves its task stuck."
  (when (buffer-local-value 'agent-auto--unattended buffer)
    (agent-auto--unsnooze buffer)
    (with-current-buffer buffer
      (setq agent-auto--unattended nil
            agent-auto--closing nil))
    (agent-auto--log "%s is attended from now on" (buffer-name buffer))))

(defun agent-auto--unsnooze (buffer)
  "Take session BUFFER, started unattended, out of the snooze it started in.
This is for a session that needs the user at its terminal, as one that
is stuck or shows a dialog, so that it shows among the sessions that
wait, and for one he has made his own.  A session that is not unattended
is left as it is: its snooze is the user's own."
  (when (and (buffer-local-value 'agent-auto--unattended buffer)
             (agent-session-snoozed-p buffer))
    (agent--set-snoozed buffer nil)))

(defun agent-auto--chain-turn-p (buffer)
  "Return non-nil when the turn of session BUFFER belongs to its exit.
That is a turn the before-exit chain submitted, as one of its skills,
and any turn of a session whose exit has been requested.  Nothing of
such a turn is written on the task: not how it ends, and not a prompt
or a dialog it waits at.  The turn that was running when `agent-exit'
was called is the user's: the chain waits for it, and its end is the
task's result."
  (or (buffer-local-value 'agent-auto--exiting buffer)
      (memq (plist-get (buffer-local-value 'agent--before-exit buffer) :state)
            '(running closing))))

(defun agent-auto--on-id (buffer)
  "Record the new id of session BUFFER on its task.
For `agent-session-id-functions'."
  (when (buffer-local-value 'agent-auto--link buffer)
    (agent-auto--guard "recording a session id"
      (agent-auto--sync-session buffer))))

(defun agent-auto--turn-end (buffer &optional retries)
  "Write on its task how the turn of session BUFFER ended.
A session being exited is left alone: the turns of its exit are not the
task's result, and those its before-exit chain submits are not even
looked at; see `agent-auto--chain-turn-p'.  So is a session whose close
has left a handover, which replaces the result.  With RETRIES, a
positive number, a session whose reply cannot be read yet is looked at
again after `agent-auto--turn-end-delay', that many times at most,
before it counts as stopped without a status line, which leaves the task
stuck only when the timer started the session; see
`agent-auto--unattended'."
  (when (and (buffer-live-p buffer)
             (buffer-local-value 'agent-auto--link buffer)
             (not (buffer-local-value 'agent-auto--exiting buffer))
             (member (buffer-local-value 'agent-auto--handed-over buffer)
                     '(nil "none")))
    (agent-auto--guard "reading a session's reply"
      (let ((text (plist-get (agent-session-last-reply buffer) :text)))
        (if (and (null text) retries (> retries 0))
            (run-with-timer agent-auto--turn-end-delay nil
                            #'agent-auto--turn-end buffer (1- retries))
          (agent-auto--apply-reply-text
           buffer text (buffer-local-value 'agent-auto--unattended buffer)))))))

(defun agent-auto--apply-reply (buffer strict)
  "Write on its task what the last reply of session BUFFER reports.
STRICT is as for `agent-auto--apply-reply-text'."
  (agent-auto--apply-reply-text
   buffer (plist-get (agent-session-last-reply buffer) :text) strict))

(defun agent-auto--apply-reply-text (buffer text strict)
  "Write on its task what TEXT, the last reply of session BUFFER, reports.
TEXT is nil when the session has no reply that can be read.  Done and
done pending verification are a review, waiting is blocked, and in
progress changes nothing.  With STRICT non-nil, a reply without a status
line is stuck; otherwise it changes nothing either.  A reply that
reports a result closes an unattended session; see `agent-auto--report'.
One that leaves its task stuck takes the session out of its snooze.

A decision the turn was carrying out ends with the turn, and a session
that waits on the user has the decision it wrote put on its task; see
`agent-auto--decision-turn-ended' and `agent-auto--take-decision'."
  (let* ((status (and text (agent--reply-text-status text)))
         (detail (agent-auto--one-line (plist-get status :detail))))
    (agent-auto--decision-turn-ended buffer (plist-get status :status) detail)
    (when (eq (plist-get status :status) 'waiting)
      (agent-auto--take-decision buffer))
    (pcase (plist-get status :status)
      ('done
       (agent-auto--report
        buffer 'review
        (or detail (agent-auto--summary text (plist-get status :line)) "done")))
      ('pending-verification
       (agent-auto--report
        buffer 'review (concat "pending verification"
                               (and detail (concat ": " detail)))))
      ('waiting
       (agent-auto--report buffer 'blocked
                           (or detail "the session is waiting on you")))
      ('in-progress nil)
      (_ (when strict
           (agent-auto--settle
            buffer 'stuck "the session stopped without a status line")
           (agent-auto--unsnooze buffer))))))

;;;; Closing unattended sessions

(defun agent-auto--report (buffer kind text)
  "Write the result KIND with TEXT that the turn of session BUFFER reported.
KIND and TEXT are as for `agent-auto--conclude'.  An unattended session
has then done what it could, whether it finished or needs the user, and
is closed for him; see `agent-auto--close-itself'."
  (agent-auto--settle buffer kind text)
  (agent-auto--close-itself buffer kind text))

(defun agent-auto--close-itself (buffer kind text)
  "Close session BUFFER for the user as `agent-exit' would, if it is to close.
Whether it is, `agent-auto--closes-itself-p' tells.  KIND and TEXT are
the result its turn reported, which the handover of this close keeps;
see `agent-auto--closing'.  The session goes through the whole of its
before-exit chain: the handover on its task, the configured skills, then
the exit.  Nothing is asked, and nothing is said in the echo area.  A
session that cannot be exited, as one that holds captured prompts, is
left open and is the user's from then on; see `agent-auto--attend'."
  (when (agent-auto--closes-itself-p buffer)
    (with-current-buffer buffer
      (setq agent-auto--closing (cons kind text)))
    (agent-auto--log "closing %s, whose turn ended with a result"
                     (buffer-name buffer))
    (condition-case err
        (let ((agent-inhibit-prompts t)
              (inhibit-message t))
          (agent-exit-buffer buffer))
      (error
       (message "agent-auto: %s could not be closed: %s"
                (buffer-name buffer) (error-message-string err))
       (agent-auto--item-failed "%s could not be closed: %s"
                                (buffer-name buffer) (error-message-string err))
       (agent-auto--attend buffer)))))

(defun agent-auto--exit-stopped (buffer _reason)
  "Leave session BUFFER to the user, its exit chain having stopped.
For `agent-before-exit-stopped-functions': a skill of the chain held the
exit for the user, or failed, and said why.  The session stays open and
needs him at its terminal, so one that was unattended leaves its snooze
and is his from then on; see `agent-auto--attend'.  It is not closed for
him a second time, whatever it reports."
  (agent-auto--guard "leaving a session open"
    (agent-auto--attend buffer)))

(defun agent-auto--closes-itself-p (buffer)
  "Return non-nil when session BUFFER, whose turn gave a result, is to close.
It is when the session is unattended, see `agent-auto--unattended', and
nothing shows that it has more to do: no exit of it is under way; it
does not read busy, as it does once a turn has started in it since the
one that ended, whose own end will tell; and its backend reports no
background work, which closing would kill before it reported back; see
`agent-auto--background-work-p'.  The exit of a session that reads busy
would only be armed, to start at the end of a turn that may well leave
the session more to do."
  (and (buffer-live-p buffer)
       (buffer-local-value 'agent-auto--unattended buffer)
       (not (buffer-local-value 'agent--before-exit buffer))
       (not (agent-auto--chain-turn-p buffer))
       (not (eq (agent-session-display-state buffer) 'busy))
       (not (agent-auto--background-work-p buffer))))

(defun agent-auto--background-work-p (buffer)
  "Return non-nil when the backend of session BUFFER reports background work.
Both of its reports count: what the turn that just ended left running,
as a subagent or a background shell, and what the session shows while it
waits.  A backend that makes neither report answers nil."
  (let ((backend (agent--detect-backend buffer)))
    (or (agent--backend-turn-end-background-p backend buffer)
        (agent--backend-background-tasks-p buffer backend))))

(defun agent-auto--one-line (text)
  "Return TEXT on one line of at most 300 characters, or nil when empty."
  (when text
    (let ((line (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " text))))
      (unless (string-empty-p line)
        (truncate-string-to-width line 300 nil nil "…")))))

(defun agent-auto--summary (text line)
  "Return the last paragraph of reply TEXT before its status LINE, on one line.
A bare \"Status: done\" says nothing of the result, and the paragraph
above it is where a reply sums up what it did."
  (when-let* ((end (string-search line text))
              (paragraphs (split-string (substring text 0 end)
                                        "\n[ \t]*\n" t "[ \t\n]+")))
    (agent-auto--one-line (car (last paragraphs)))))

(defun agent-auto--settle (buffer kind text &optional only-ready)
  "Write the result KIND with TEXT on the task of session BUFFER.
KIND, TEXT and ONLY-READY are as for `agent-auto--conclude'."
  (with-current-buffer buffer
    (setq agent-auto--settled t))
  (agent-auto--conclude (buffer-local-value 'agent-auto--link buffer)
                        kind text only-ready))

(defun agent-auto--check-dialog (buffer)
  "Mark the task of session BUFFER blocked when the session shows a dialog.
A dialog a session opens before its first turn, as the question whether
to trust a directory it has not seen, comes with no event: the brief
waits behind it and nothing reports the wait.  The screen is therefore
looked at, once a moment after the session starts and then on every
search, for as long as the session has no result.  Answering the dialog
lets the turn run, and its end writes the result as usual.

An unattended session that shows a dialog leaves its snooze, since the
dialog needs the user at its terminal.  That holds during the turns of
its exit too, of which nothing is written on the task: the screen of a
session that is being closed while snoozed is looked at for as long as
it is snoozed, and a dialog it shows is said once."
  (when (and (buffer-live-p buffer)
             (buffer-local-value 'agent-auto--link buffer))
    (agent-auto--guard "looking at a session's screen"
      (cond
       ((agent-auto--chain-turn-p buffer)
        (when (and (buffer-local-value 'agent-auto--unattended buffer)
                   (agent-session-snoozed-p buffer)
                   (agent-session-dialog-p buffer))
          (agent-auto--say-dialog buffer)
          (agent-auto--unsnooze buffer)))
       ((buffer-local-value 'agent-auto--settled buffer))
       ((agent-session-dialog-p buffer)
        (agent-auto--say-dialog buffer)
        (agent-auto--settle
         buffer 'blocked
         "the session waits at a dialog that needs an answer, such as whether to trust its directory")
        (agent-auto--unsnooze buffer))))))

(defun agent-auto--say-dialog (buffer)
  "Say in the echo area that session BUFFER waits at a dialog.
Somebody has to answer it, so this is said even from a timer."
  (message "agent-auto: %s waits at a dialog that needs an answer"
           (buffer-name buffer)))

(defun agent-auto--looks-after-dialog-p (buffer)
  "Return non-nil when session BUFFER works on a task.
Its dialogs are then looked at by `agent-auto--check-dialog'.  For
`agent-start-dialog-owner-functions'."
  (and (buffer-local-value 'agent-auto--link buffer) t))

(defun agent-auto--check-silence ()
  "Mark stuck the tasks whose sessions gave no sign of life for too long.
An unattended session that is given up on leaves its snooze."
  (let ((limit (* 60 agent-auto-silence-timeout))
        (now (float-time)))
    (dolist (buffer (agent-auto--linked-buffers))
      (unless (buffer-local-value 'agent-auto--settled buffer)
        (when (> (- now (agent-auto--last-sign buffer)) limit)
          (agent-auto--settle
           buffer 'stuck
           (format "no sign of life from the session for %d minutes"
                   agent-auto-silence-timeout)
           t)
          (agent-auto--unsnooze buffer))))))

(defun agent-auto--last-sign (buffer)
  "Return the float time of the last sign of life of session BUFFER.
That is its last event, the latest activity derived from its transcript,
or the last status its agent published.  A session linked without an
event, as the successor of a handoff is, counts from now."
  (with-current-buffer buffer
    (max (or agent-auto--last-event
             (setq agent-auto--last-event (float-time)))
         (or (car-safe agent--session-derived-status) 0)
         (or agent--session-published-status-at 0))))

(defun agent-auto--sync-session (buffer)
  "Make the task of session BUFFER record the session as it is now.
A session is recorded by its id, and by its buffer's name until the id
is known; the session a handoff starts replaces the one it took over
from.  A session whose task is gone is unlinked.  The record is brought
up to date also in a buffer with unsaved edits, which is left unsaved:
it is there already, and an id that waited for the buffer to be saved
was lost when the session ended first, leaving a task whose session
nothing could resume."
  (let ((link (buffer-local-value 'agent-auto--link buffer))
        (value (car (agent-auto--session-values buffer))))
    (unless (equal value (agent-auto-link-recorded link))
      (pcase (agent-auto--edit-task
              link (lambda () (agent-auto--put-session buffer)) t)
        ('done (agent-auto--retarget-handovers
                (agent-auto-link-file link) (agent-auto-link-recorded link)
                value)
               (setf (agent-auto-link-recorded link) value))
        ('missing (with-current-buffer buffer
                    (setq agent-auto--link nil)))))))

(defun agent-auto--put-session (buffer)
  "Record on the task at point what session BUFFER is now.
That is its id, or its buffer's name until the id is known, its backend,
and its directory when that is not the task's own."
  (let* ((session (agent-session buffer))
         (directory (agent-session-directory session))
         (own (let ((inhibit-message t))
                (and agent-todo-directory-property
                     (agent-todo--property-directory)))))
    (org-entry-put nil agent-auto-session-property
                   (car (agent-auto--session-values buffer)))
    (org-entry-put nil agent-auto-backend-property
                   (symbol-name (agent-session-backend session)))
    (if (and directory
             (not (and own (agent-util-same-file-p directory own))))
        (org-entry-put nil agent-auto-directory-property
                       (abbreviate-file-name directory))
      (org-entry-delete nil agent-auto-directory-property))))

(defun agent-auto--attach-recorded (file)
  "Link each unlinked session that a task in the current buffer records.
The buffer visits FILE.  This is how a session resumed in a new buffer
finds its task again.  A session found waiting has its last reply read,
since its turn may have ended while nothing was watching."
  (dolist (buffer (agent-auto--unlinked-buffers))
    (when-let* ((value (seq-find #'agent-auto--recorded-p
                                 (agent-auto--session-values buffer))))
      (agent-auto--attach buffer (agent-auto-link-create :file file
                                                         :recorded value))
      (when (eq (agent-session-display-state buffer) 'waiting)
        (agent-auto--apply-reply buffer nil)))))

(defun agent-auto--recorded-p (value)
  "Return non-nil when a task in the current buffer records session VALUE."
  (org-with-wide-buffer (agent-auto--goto-recorded value)))

(defun agent-auto--record-delivery (context buffer)
  "Record session BUFFER on the Org task CONTEXT was made from.
For `agent-delivery-functions': a task sent to a session by hand is
recorded as one started by the timer is, so the timer starts no second
session on it, and the session's result is written on it.  The user is
at the task, so it is recorded at once, also in a buffer with unsaved
edits, which is then left unsaved.

One session works on one task.  A session linked to another task is
recorded here only when the user agreed to it, which
`agent-auto--confirm-delivery' asked before the task was sent; without
that, both tasks are left as they are.  A session the task recorded
before is replaced unasked: it was a new session that was asked for."
  (when-let* ((marker (plist-get context :todo))
              ((agent-auto--task-file marker)))
    (agent-auto--guard "recording a session on its task"
      (let ((approved (and (eq (car agent-auto--approved) marker)
                           (eq (cdr agent-auto--approved) buffer))))
        (setq agent-auto--approved nil)
        (when (or approved
                  (not (plist-get (agent-auto--link-conflicts marker buffer)
                                  :task)))
          (agent-auto--link-task marker buffer))))))

(defun agent-auto--confirm-delivery (context buffer)
  "Ask before the Org task CONTEXT was made from and session BUFFER are linked.
For `agent-before-delivery-functions'.  Nothing is asked unless the link
would replace another; see `agent-auto--confirm-link'.  Return nil when
the user declines, so that the task is not sent."
  (let ((marker (plist-get context :todo)))
    (or (not (and marker (agent-auto--task-file marker)))
        (not (agent-auto--link-conflicts marker buffer))
        (and (agent-auto--confirm-link marker buffer)
             (setq agent-auto--approved (cons marker buffer))))))

(defun agent-auto--recorded-session ()
  "Return a context naming the session the Org task at point records, or nil.
For `agent-recorded-session-functions': acting on a task that already
has a session shows that session instead of starting another.  The
context names the session's buffer when it is live, and otherwise the
session to resume, by its id, with the backend that ran it, where it
ran, on the account the task's directory gets, under the name a session
started on the task gets, which is made from its heading.  A task that
records a session by no id, since it never got one, records nothing that
can be resumed: the context says so with `:lost', and the user is asked
before a new session is started.  Nothing is asked or said here, so the
hook can be run to learn what a task records."
  (when-let* ((marker (agent--org-entry-marker))
              (task (agent--at-org-entry #'agent-auto--recorded-at-point)))
    (let ((recorded (plist-get task :session))
          (backend (plist-get task :backend))
          (directory (or (plist-get task :ran-in) (plist-get task :directory))))
      (cond
       ((when-let* ((buffer (agent-auto--session-buffer recorded)))
          (list :buffer buffer :todo marker)))
       ((and backend directory (agent-auto--session-id-p recorded))
        (list :resume-id recorded :backend backend :directory directory
              :account (let ((agent-inhibit-prompts t))
                         (agent-account-resolve
                          backend nil
                          (or (plist-get task :directory) directory)))
              :instance (plist-get task :instance)
              :todo marker))
       (t (list :lost recorded :todo marker))))))

(defun agent-auto--recorded-at-point ()
  "Return what the task at point records of its session, or nil.
The result is a plist of `:session', the recorded value; `:backend', a
registered backend, or nil; `:ran-in', the directory recorded for the
session when it exists, or nil; `:directory', the task's own; and
`:instance', the name a session started on the task gets."
  (when-let* ((recorded (org-entry-get nil agent-auto-session-property)))
    (let ((backend (org-entry-get nil agent-auto-backend-property))
          (ran-in (org-entry-get nil agent-auto-directory-property)))
      (list :session recorded
            :backend (and backend (agent-backend (intern backend))
                          (intern backend))
            :ran-in (and ran-in (file-directory-p ran-in)
                         (file-name-as-directory (expand-file-name ran-in)))
            :directory (let ((inhibit-message t))
                         (and agent-todo-directory-property
                              (agent-todo--property-directory)))
            :instance (agent-todo--slug
                       (plist-get (agent-todo--collect-at-point) :title))))))

(defun agent-auto--session-id-p (recorded)
  "Return non-nil when RECORDED, a task's recorded session, is a session id.
A start that never got a session leaves a placeholder, and a session
whose id the backend never reported leaves its buffer's name."
  (not (or (string-prefix-p "starting-" recorded)
           (string-prefix-p "*" recorded))))

;;;; One session, one task

(defun agent-auto--at-task (marker function)
  "Call FUNCTION with point on the heading of the task at MARKER.
MARKER is in an Org buffer, which can be an indirect one; the call is
made in the buffer that visits the file, widened, and its value is
returned."
  (let ((org (marker-buffer marker)))
    (with-current-buffer (or (buffer-base-buffer org) org)
      (org-with-wide-buffer
       (goto-char marker)
       (org-back-to-heading t)
       (funcall function)))))

(defun agent-auto--task-file (marker)
  "Return the file of the task at MARKER, or nil when it is in none."
  (when-let* ((org (marker-buffer marker)))
    (buffer-file-name (or (buffer-base-buffer org) org))))

(defun agent-auto--link-conflicts (marker buffer)
  "Return what linking session BUFFER to the task at MARKER would replace.
The result is a plist: `:session' is the session the task records, when
it records another than BUFFER's; `:task' is the title of the task
BUFFER is linked to, when that is another task and it is still there.
Nil when the link replaces nothing."
  (let* ((link (buffer-local-value 'agent-auto--link buffer))
         (recorded (agent-auto--at-task
                    marker
                    (lambda () (org-entry-get nil agent-auto-session-property))))
         (own (and link (agent-auto--link-of-task-p link marker))))
    (append
     (and recorded
          (not own)
          (not (member recorded (agent-auto--session-values buffer)))
          (list :session recorded))
     (when-let* (((and link (not own)))
                 (title (agent-auto--link-title link)))
       (list :task title)))))

(defun agent-auto--link-of-task-p (link marker)
  "Return non-nil when LINK is the link of the task at MARKER."
  (and (agent-auto--same-file-p (agent-auto-link-file link)
                                (agent-auto--task-file marker))
       (equal (agent-auto-link-recorded link)
              (agent-auto--at-task
               marker
               (lambda () (org-entry-get nil agent-auto-session-property))))))

(defun agent-auto--link-title (link)
  "Return the title of the task of LINK, or nil when the task is gone."
  (when-let* ((org (agent-auto--org-buffer (agent-auto-link-file link))))
    (with-current-buffer org
      (org-with-wide-buffer
       (and (agent-auto--goto-recorded (agent-auto-link-recorded link))
            (substring-no-properties (org-get-heading t t t t)))))))

(defun agent-auto-session-task-title (buffer)
  "Return the title of the Org task session BUFFER works on, or nil.
Nil when BUFFER is linked to no task, when its task is gone, and when
the file of the task is not open in Emacs: this is for a list of
sessions, which opens no file to draw itself."
  (when-let* ((link (buffer-local-value 'agent-auto--link buffer))
              ((find-buffer-visiting (agent-auto-link-file link))))
    (agent-auto--link-title link)))

(defun agent-auto--confirm-link (marker buffer)
  "Return non-nil when session BUFFER may be linked to the task at MARKER.
It may when the link replaces nothing.  When the task records another
session, or BUFFER is linked to another task, the user is asked about
each, and declining either leaves everything as it is.  Where nothing
may be asked, a link that would replace another is refused; see
`agent-inhibit-prompts'."
  (let* ((conflicts (agent-auto--link-conflicts marker buffer))
         (session (plist-get conflicts :session))
         (task (plist-get conflicts :task))
         (name (agent-display-name buffer)))
    (cond
     ((null conflicts) t)
     (agent-inhibit-prompts
      (message "agent-auto: linking %s would replace another link; not done"
               name)
      nil)
     (t (and (or (null session)
                 (y-or-n-p (format "This task records another session (%s).  Replace it with %s? "
                                   session name)))
             (or (null task)
                 (y-or-n-p (format "%s is linked to the task “%s”.  Link it to this task instead? "
                                   name task))))))))

(defun agent-auto--link-task (marker buffer)
  "Record session BUFFER on the task at MARKER and link the two.
The task records the session as one started from it does, and nothing
is sent to the session.  Whatever the link replaces goes first: the task
BUFFER was linked to stops recording it, and the session the task
recorded is no longer linked to it; see `agent-auto--release-task' and
`agent-auto--replace-recorded'.  The user is at the task, so all of it
is written at once, also in a buffer with unsaved edits, which is then
left unsaved."
  (let ((link (buffer-local-value 'agent-auto--link buffer))
        (file (agent-auto--task-file marker))
        (value (car (agent-auto--session-values buffer))))
    (when (and link (not (agent-auto--link-of-task-p link marker)))
      (agent-auto--release-task link buffer)
      (setq link nil))
    (agent-auto--at-task
     marker
     (lambda ()
       (let ((clean (not (buffer-modified-p)))
             (recorded (org-entry-get nil agent-auto-session-property))
             (inhibit-message t))
         (unless (equal recorded value)
           (when (and recorded
                      (not (member recorded
                                   (agent-auto--session-values buffer))))
             (agent-auto--replace-recorded file recorded value))
           (agent-auto--record
            value (agent-session-backend (agent-session buffer)))
           (agent-auto--put-session buffer))
         (when clean
           (agent-todo--save)))))
    (if link
        (setf (agent-auto-link-recorded link) value)
      (agent-auto--attach
       buffer (agent-auto-link-create :file file :recorded value)))))

(defun agent-auto--release-task (link buffer)
  "Make the task of LINK stop recording session BUFFER, which leaves it.
A note in the task's log names the session, so that it can still be
found.  The ready tag goes with the record: a task that carries it and
records no session would be started again.  BUFFER is linked to no task
afterwards."
  (agent-auto--edit-task
   link
   (lambda ()
     (agent-auto--add-note
      (list (format "Session %s is no longer linked to this task: it was linked to another."
                    (agent-auto--recorded-name
                     (agent-auto-link-recorded link)))))
     (dolist (property (list agent-auto-session-property
                             agent-auto-backend-property
                             agent-auto-directory-property))
       (org-entry-delete nil property))
     (let ((tags (org-get-tags nil t)))
       (when (member agent-auto-ready-tag tags)
         (agent-auto--set-tags (remove agent-auto-ready-tag tags)))))
   t)
  (with-current-buffer buffer
    (setq agent-auto--link nil)))

(defun agent-auto--replace-recorded (file recorded value)
  "Note on the task at point that it no longer records session RECORDED.
The task is in FILE and is about to record the session VALUE instead.  A
note in its log names the session it recorded, unless that was only the
placeholder of a start; a live session that was linked to the task is
linked to none; and the receipts waiting for the task find it as VALUE."
  (when (agent-auto--session-id-p recorded)
    (agent-auto--add-note
     (list (format "Session %s is no longer linked to this task: another took its place."
                   (agent-auto--recorded-name recorded)))))
  (dolist (buffer (agent-auto--linked-buffers))
    (let ((link (buffer-local-value 'agent-auto--link buffer)))
      (when (and (equal (agent-auto-link-recorded link) recorded)
                 (agent-auto--same-file-p (agent-auto-link-file link) file))
        (with-current-buffer buffer
          (setq agent-auto--link nil)))))
  (agent-auto--retarget-handovers file recorded value))

(defun agent-auto--recorded-name (recorded)
  "Return a name for the session the task at point records as RECORDED.
It is the recorded value, with the backend that ran the session and the
directory it ran in when the task records them, which is what resuming
the session takes."
  (let ((details (delq nil
                       (list (org-entry-get nil agent-auto-backend-property)
                             (org-entry-get nil
                                            agent-auto-directory-property)))))
    (if details
        (format "%s (%s)" recorded (string-join details ", "))
      recorded)))

;;;; Linking by hand

;;;###autoload
(defun agent-link-session (&optional send)
  "Link a running session and an Org task, sending the session nothing.
On an Org heading or on a line of an agenda, choose a running session
by completion, those in the task's directory first.  In a session's
buffer, choose a task by completion among the open TODOs of
`agent-auto-files', those whose directory is the session's first.

The task then records the session exactly as a task a session was
started from does: its heading shows the session's mark, acting on it
goes to the session, the session's results and its handover are written
on it, and the timer starts no session on it.  One session works on one
task, so a link that would replace another is asked about first, and
declining changes nothing; see `agent-auto--confirm-link'.

With prefix argument SEND, also send the session the task's text, as
`agent-send-todo-at-point' with a prefix argument does."
  (interactive "P")
  (unless agent-auto-mode
    (user-error "Turn `agent-auto-mode' on first"))
  (let* ((from-session (and (agent-session) (current-buffer)))
         (marker (if from-session
                     (agent-auto--read-task from-session)
                   (agent-auto--task-at-point)))
         (buffer (or from-session (agent-auto--read-session marker))))
    (cond
     (send (agent-auto--send-task marker buffer (and from-session t)))
     ((agent-auto--confirm-link marker buffer)
      (agent-auto--link-task marker buffer)
      (agent-auto--mark-linked marker)
      (message "Linked %s to the task “%s”"
               (agent-display-name buffer)
               (agent-auto--at-task
                marker (lambda () (org-get-heading t t t t)))))
     (t (message "Nothing was linked")))))

(defun agent-auto--mark-linked (marker)
  "Move the task at MARKER to the in-progress keyword, as starting on it does.
A session works on the task it is linked to as on one it was started
from, so the task gets `agent-todo-in-progress-keyword' the same way,
through `agent-todo--mark-in-progress'.  A task that has that keyword
already, and one that is closed, keep the keyword they have."
  (when (and agent-todo-in-progress-keyword
             (agent-auto--at-task
              marker
              (lambda ()
                (and (org-entry-is-todo-p)
                     (not (equal (org-get-todo-state)
                                 agent-todo-in-progress-keyword))))))
    (agent-todo--mark-in-progress marker)))

(defun agent-auto--task-at-point ()
  "Return a marker at the open Org task at point, or signal a `user-error'.
The task is the heading at point in an Org buffer, or the one the line
at point shows in an agenda.  It must be a TODO that is not closed, in a
buffer that visits a file."
  (let ((marker (or (agent--org-entry-marker)
                    (user-error "Call this on an Org task, on an agenda line or in a session"))))
    (unless (agent--at-org-entry #'org-get-todo-state)
      (user-error "Point is not on a TODO heading"))
    (when (agent--at-org-entry #'org-entry-is-done-p)
      (user-error "This task is closed"))
    (unless (agent-auto--task-file marker)
      (user-error "This task's buffer visits no file"))
    marker))

(defun agent-auto--read-session (marker)
  "Read a running session to link to the task at MARKER; return its buffer.
The sessions that run in the task's directory come first."
  (let* ((buffers (or (agent-session-buffers)
                      (user-error "No session is running")))
         (directory (agent-auto--at-task marker #'agent-auto--task-directory))
         (same-p (agent-auto--same-directory-p directory))
         (candidates
          (agent-auto--label
           (agent-auto--first
            (lambda (buffer)
              (when-let* ((session (agent-session buffer)))
                (funcall same-p (agent-session-directory session))))
            buffers)
           #'agent--session-candidate-label)))
    (agent-auto--choose "Link the session: " candidates)))

(defun agent-auto--read-task (buffer)
  "Read an open task to link session BUFFER to; return a marker at it.
The tasks are the open TODOs of `agent-auto-files', those whose
directory is the session's first."
  (let* ((same-p (agent-auto--same-directory-p
                  (agent-session-directory (agent-session buffer))))
         (tasks (or (agent-auto--open-tasks)
                    (user-error "No open task in `agent-auto-files'")))
         (candidates
          (agent-auto--label
           (agent-auto--first
            (lambda (task) (funcall same-p (plist-get task :directory)))
            tasks)
           (lambda (task)
             (format "%s  (%s)" (plist-get task :title)
                     (file-name-nondirectory (plist-get task :file))))))
         (task (agent-auto--choose
                (format "Link %s to the task: " (agent-display-name buffer))
                candidates)))
    (with-current-buffer (plist-get task :buffer)
      (copy-marker (plist-get task :position)))))

(defun agent-auto--open-tasks ()
  "Return the open TODOs of `agent-auto-files', in the order of the files.
Each is a plist of `:title', `:file', `:buffer', the buffer visiting the
file, `:position', where the heading starts, and `:directory', the
directory `agent-todo-directory-property' names for the task, or nil."
  (mapcan
   (lambda (file)
     (when-let* ((org (agent-auto--org-buffer file)))
       (with-current-buffer org
         (org-with-wide-buffer
          (goto-char (point-min))
          (let ((case-fold-search nil)
                tasks)
            (while (re-search-forward org-not-done-heading-regexp nil t)
              (save-excursion
                (goto-char (match-beginning 0))
                (push (list :title (substring-no-properties
                                    (org-get-heading t t t t))
                            :file file
                            :buffer org
                            :position (point)
                            :directory (agent-auto--task-directory))
                      tasks)))
            (nreverse tasks))))))
   (agent-auto--files)))

(defun agent-auto--task-directory ()
  "Return the directory the task at point names, or nil when it names none.
The directory is the one `agent-todo-directory-property' names, on the
task's own heading or inherited.  Nothing is said of a directory that
does not exist, since this is asked of many tasks to put them in order."
  (when-let* ((agent-todo-directory-property)
              (name (org-entry-get nil agent-todo-directory-property t))
              ((not (member name '("" "nil")))))
    (file-name-as-directory (expand-file-name name))))

(defun agent-auto--same-directory-p (directory)
  "Return a function telling whether a directory is DIRECTORY.
The function takes a directory's name, or nil, and compares the true
names, each of which it works out once, so that it can be asked of many
tasks.  With DIRECTORY nil it always answers nil."
  (let ((seen (make-hash-table :test #'equal))
        (true (and directory
                   (file-truename (file-name-as-directory
                                   (expand-file-name directory))))))
    (lambda (other)
      (and true other
           (equal true
                  (or (gethash other seen)
                      (puthash other
                               (file-truename (file-name-as-directory
                                               (expand-file-name other)))
                               seen)))))))

(defun agent-auto--first (predicate items)
  "Return ITEMS with those PREDICATE holds for first, each group in its order."
  (append (seq-filter predicate items) (seq-remove predicate items)))

(defun agent-auto--label (items function)
  "Return an alist from a label to each of ITEMS, in their order.
FUNCTION, called with an item, returns its label.  A label that two
items share gets a number, so that each can be chosen."
  (let ((seen (make-hash-table :test #'equal)))
    (mapcar (lambda (item)
              (let* ((label (funcall function item))
                     (count (puthash label (1+ (gethash label seen 0)) seen)))
                (cons (if (= count 1) label (format "%s <%d>" label count))
                      item)))
            items)))

(defun agent-auto--choose (prompt candidates)
  "Read one of CANDIDATES with PROMPT, and return what it stands for.
CANDIDATES is an alist from a label to an item.  They are offered in
their order, which a completion interface would otherwise sort away, and
the first is the default."
  (let* ((labels (mapcar #'car candidates))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      '(metadata (display-sort-function . identity)
                                 (cycle-sort-function . identity))
                    (complete-with-action action labels string predicate))))
         (choice (completing-read prompt table nil t nil nil (car labels))))
    (cdr (assoc choice candidates))))

(defun agent-auto--send-task (marker buffer from-session)
  "Send the task at MARKER to session BUFFER, as sending it by hand does.
The task is read by the extractor of the thing it is, so a Linear issue
is sent as one, and the link is asked about and recorded as for any task
sent to a running session; see `agent-auto--confirm-delivery'.  With
FROM-SESSION non-nil the command was called in the session and the task
is read in its own buffer; otherwise point is on the task already."
  (if from-session
      (with-current-buffer (marker-buffer marker)
        (save-excursion
          (save-restriction
            (widen)
            (goto-char marker)
            (agent-auto--send-thing-at-point buffer))))
    (agent-auto--send-thing-at-point buffer)))

(defun agent-auto--send-thing-at-point (buffer)
  "Send the thing at point to the running session BUFFER."
  (let ((origin (current-buffer))
        (agent--context-wants-directory nil))
    (funcall (or (agent--extractor-at-point)
                 (user-error "Nothing to send at point"))
             (lambda (context)
               (agent--deliver-to context buffer origin)))))

;;;; Acting on the tasks of a list

(defvar org-agenda-bulk-marked-entries)
(declare-function org-agenda-bulk-unmark-all "org-agenda" ())

;;;###autoload
(defun agent-act-on-tasks (&optional existing)
  "Act on the Org task at point, or start a session on each marked task.
The task at point is the one the line at point shows in an agenda, or
the heading at point in an Org buffer.  It gets what
`agent-act-on-thing-at-point' gives it: a session is started on it, or
the session it records is shown, and resumed if need be.  With prefix
argument EXISTING the task goes to a running session chosen by
completion, and with a double prefix argument a new session is started
whatever the task records.  A task that is done or cancelled is refused,
also when it records a session: the line of a task closed a moment ago
is still in its list, and a session started on it would open the task
again.

With lines marked in the agenda, as `org-agenda-bulk-mark' marks them,
one session is started for each marked task instead, in the order the
lines were marked, and EXISTING is ignored.  None of the sessions is
shown, the selected window stays selected, and the backend is asked for
at most once.  A marked task whose recorded session is running is left
alone.  The marks are then cleared, the agenda is built again if tasks
moved to `agent-todo-in-progress-keyword', and a message says how many
sessions were started, how many tasks had a running session already,
and why no session was started on each of the others.

A marked task whose text you did not write, as
`agent-auto-approval-functions' tell, gets a new session only with your
approval, since nobody sees the session it is given to: its text and the
directory its session runs in are shown in full first, as
`agent-delegate-tasks' shows them, and you are asked once for all such
tasks.  Nothing is started when you say no.  A task that changed after
you approved it, or that names no directory, so that none could be
approved with its text, is not started.  A task that records a session
that can be resumed needs no approval: nothing is sent to that session.

The prefix argument is out of sight while tasks are acted on.  An
agenda that is built again meanwhile, by whichever package, is then
built from its own search: with a prefix argument in sight, Org's
rebuild of an agenda that searches for tags asks for the search again."
  (interactive "P")
  (if (and (derived-mode-p 'org-agenda-mode) org-agenda-bulk-marked-entries)
      (agent-auto--start-marked)
    (agent-auto--act-on-task existing)))

;;;###autoload
(defun agent-act-on-tasks-other-window (&optional existing)
  "Act on the Org task at point as `agent-act-on-tasks' does, in another window.
The session started on the task, or the one it records, is shown in a
window other than the selected one, and the selected window stays
selected, so that you can go on moving through the list while the
session works.  EXISTING is the prefix argument, as for
`agent-act-on-tasks'.  With lines marked in the agenda, the command
starts a session on each marked task, as `agent-act-on-tasks' does, and
shows none of them."
  (interactive "P")
  (let ((agent-show-session-elsewhere t))
    (agent-act-on-tasks existing)))

(defun agent-auto--act-on-task (existing)
  "Act on the Org task at point, with EXISTING as the prefix argument.
A task that is closed is refused; see `agent-act-on-tasks'."
  (unless (agent--org-entry-marker)
    (user-error "Call this on an Org task or on an agenda line"))
  (when (agent--at-org-entry #'org-entry-is-done-p)
    (user-error "This task is closed"))
  (let ((current-prefix-arg nil))
    (agent-act-on-thing-at-point existing)))

(defun agent-auto--start-marked ()
  "Start a session on each task marked in the current agenda; clear the marks.
The text of the tasks that need the user's approval is shown first, and
approved, or refused, all at once; see `agent-auto--start-plan'.  No
session is shown and the selected window stays selected.  The agenda
then shows the tasks as they now are, and what came of it is said in the
echo area; see `agent-auto--show-started' and
`agent-auto--started-report'."
  (let* ((markers (agent-auto--marked-tasks))
         (outcomes
          (unwind-protect
              (let ((approvals (agent-auto--approve-some
                                (mapcar #'agent-auto--start-plan markers))))
                (agent-auto--start-unshown markers approvals))
            (dolist (marker markers)
              (when marker
                (set-marker marker nil))))))
    (let ((inhibit-message t))
      (org-agenda-bulk-unmark-all)
      (agent-auto--show-started outcomes))
    (message "%s" (agent-auto--started-report outcomes))))

(defun agent-auto--start-unshown (markers approvals)
  "Start a session on the task at each of MARKERS, showing none of them.
APPROVALS holds the user's approval of each task's text, or nil.  Return
what came of each, as `agent-auto--start-marked-task' says it.
The windows are put back as well as kept from showing a session, since
claude-code.el switches the selected one to the session it starts."
  (save-window-excursion
    (let ((display-buffer-overriding-action
           '(display-buffer-no-window (allow-no-window . t)))
          ;; The backend is then asked for once, not for each task.
          (agent-reuse-backend-choice t)
          (current-prefix-arg nil)
          (agent-before-new-session-functions
           (cons #'agent-auto--approved-start-p
                 agent-before-new-session-functions)))
      (cl-mapcar #'agent-auto--start-marked-task markers approvals))))

(defun agent-auto--marked-tasks ()
  "Return a marker at each task marked in the current agenda, first marked first.
Each is a copy of the marker Org keeps for a marked line.  Starting a
session can have the agenda built again, which resets the agenda's own
markers and forgets the marks: the copies still point at the headings of
the tasks then, though the lines that showed them are gone.  A marked
line whose marker points nowhere gives nil in its place.  The caller
releases the markers."
  (mapcar (lambda (marker)
            (and (markerp marker) (marker-buffer marker) (copy-marker marker)))
          (reverse org-agenda-bulk-marked-entries)))

(defun agent-auto--start-plan (marker)
  "Return what the user must approve to start a session on the task at MARKER.
That is a plan as `agent-auto--approve' takes it, or nil: for an open
task whose text needs approval and that records no session that can be
resumed or shown, of the context a new session on it is given, with the
directory that context names.  Nil too when the context names no
directory, or cannot be had at once; the task is then not started; see
`agent-auto--start-task-at-point'.  MARKER can be nil, as for
`agent-auto--start-marked-task'."
  (when (and marker (marker-buffer marker))
    (agent-auto--at-task
     marker
     (lambda ()
       (when-let* (((not (org-entry-is-done-p)))
                   ((not (agent-auto--recorded-session-p)))
                   ((agent-auto--approval-required-p))
                   (context (agent-auto--context-now))
                   (directory (plist-get context :directory)))
         (list :title (substring-no-properties (org-get-heading t t t t))
               :how "a new session, given this text only"
               :directory directory
               :text (or (plist-get context :payload) "")))))))

(defun agent-auto--context-now ()
  "Return the context a new session on the task at point would be given.
It is what the extractor of the thing at point gives, as
`agent-act-on-thing-at-point' would ask it, or nil when there is no
extractor, it signals an error, or it does not answer at once."
  (when-let* ((extractor (agent--extractor-at-point)))
    (let (context)
      (ignore-errors
        (funcall extractor (lambda (value) (setq context value))))
      context)))

(defvar agent-auto--start-approval nil
  "The user's approval of the text of the marked task being started, or nil.
`agent-auto--start-task-at-point' binds it for
`agent-auto--approved-start-p'.")

(defun agent-auto--approved-start-p (context directory)
  "Return t when a session in DIRECTORY may be given CONTEXT's payload.
For `agent-before-new-session-functions', while marked tasks are
started.  It may unless the payload of CONTEXT's task needs approval and
`agent-auto--start-approval' is not of that payload and DIRECTORY; see
`agent-auto--unapproved'.  Signal a `user-error' that says why it may
not, also when CONTEXT is of no task that can be reached."
  (let* ((marker (plist-get context :todo))
         (problem (if (and marker (marker-buffer marker))
                      (agent-auto--at-task
                       marker
                       (lambda ()
                         (agent-auto--unapproved
                          directory (or (plist-get context :payload) "")
                          agent-auto--start-approval)))
                    "it is of no task whose text can be checked")))
    (when problem
      (user-error "%s" problem))
    t))

(defun agent-auto--start-marked-task (marker &optional approval)
  "Start a session on the marked task at MARKER, and return what came of it.
MARKER is one of `agent-auto--marked-tasks', or nil for a marked line
whose marker pointed nowhere.  APPROVAL is the user's approval of the
text of the task, as `agent-auto--start-plan' had it shown, or nil.
Return `started', or `running' for a task
whose recorded session is running, or, when no session was started, a
string that says why: the task is no longer in its file, it is closed,
or acting on it signaled an error.  A task whose marker points nowhere
is not looked for elsewhere: the task of another line would be a guess."
  (if (and marker (marker-buffer marker))
      (condition-case err
          (agent-auto--at-task
           marker (lambda () (agent-auto--start-task-at-point approval)))
        (error (error-message-string err)))
    "a marked task is no longer in its file"))

(defun agent-auto--start-task-at-point (&optional approval)
  "Start a session on the task at point, one that was marked in an agenda.
The task is acted on at its own heading, as `agent-act-on-thing-at-point'
acts on it there, with APPROVAL, the user's approval of its text or nil,
as `agent-auto--start-approval'.  A task whose text needs approval, which
it lacks, is not acted on unless it records a session to go back to.
Return as `agent-auto--start-marked-task' does."
  (let ((title (org-get-heading t t t t)))
    (cond ((org-entry-is-done-p) (format "\"%s\" is closed" title))
          ((agent-auto--session-running-p) 'running)
          ((and (not approval)
                (not (agent-auto--recorded-session-p))
                (agent-auto--approval-required-p))
           (format "\"%s\": %s" title
                   (if (agent-auto--task-directory)
                       "its text could not be shown for your approval"
                     "its text needs your approval, and it names no directory to approve with it")))
          (t (condition-case err
                 (let ((agent-auto--start-approval approval))
                   (agent-act-on-thing-at-point)
                   'started)
               (error (format "\"%s\": %s" title
                              (error-message-string err))))))))

(defun agent-auto--recorded-session-p ()
  "Return non-nil if the task at point records a session to show or resume.
That is a session `agent-recorded-session-functions' name by its buffer
or by an id to resume it by: acting on the task then sends it nothing."
  (let ((context (run-hook-with-args-until-success
                  'agent-recorded-session-functions)))
    (or (plist-get context :buffer) (plist-get context :resume-id))))

(defun agent-auto--session-running-p ()
  "Return non-nil if the task at point records a session that is running.
`agent-recorded-session-functions' answer, as they do when the task is
acted on: the context of a running session names its buffer."
  (buffer-live-p
   (plist-get (run-hook-with-args-until-success
               'agent-recorded-session-functions)
              :buffer)))

(defun agent-auto--show-started (outcomes)
  "Build the current agenda again when OUTCOMES tell of a session started.
OUTCOMES are as for `agent-auto--started-report'.  A marked task moves
to `agent-todo-in-progress-keyword' at its own heading, which leaves the
line that shows it on the old keyword, where a task started from its
line has the agenda built again; see `agent-todo--redo-agenda'.  One
rebuild serves all the marked tasks.  Without that keyword no task
moved, and nothing is built again."
  (when (and agent-todo-in-progress-keyword (memq 'started outcomes))
    (agent-todo--redo-agenda)))

(defun agent-auto--started-report (outcomes)
  "Return what to say of the sessions started on the marked tasks.
OUTCOMES are what `agent-auto--start-marked-task' returned for them: how
many sessions were started, how many tasks had a running session
already, and the reason no session was started on each of the others."
  (let ((started (seq-count (lambda (outcome) (eq outcome 'started)) outcomes))
        (running (seq-count (lambda (outcome) (eq outcome 'running)) outcomes))
        (failures (seq-filter #'stringp outcomes)))
    (concat (if (and (zerop running) (null failures))
                (format "Started %d session%s" started
                        (if (= started 1) "" "s"))
              (format "%d started, %d already running" started running))
            (if failures
                (format ", %d failed: %s" (length failures)
                        (string-join failures "; "))
              ""))))

;;;; Delegating a task

(defvar agent-auto-by-hand nil
  "Non-nil while the eligibility functions run for a task the user delegated.
`agent-delegate-tasks' binds it to t around
`agent-auto-eligible-functions' for each task it is asked to start, and
the timer leaves it nil.  The user's own command stands for the mark the
timer needs, so a function can let through, while this is non-nil, what
it would refuse the timer.  A function that still refuses can say why by
signaling a `user-error', whose message the command shows as its reason.")

;;;###autoload
(defun agent-delegate-tasks ()
  "Start an unattended session on the Org task at point, at once.
The task at point is the one the line at point shows in an agenda, or
the heading at point in an Org buffer.  It gets `agent-auto-ready-tag',
and its session is started as the timer of `agent-auto-mode' starts one,
without waiting for the timer: in the task's directory, briefed with the
task and `agent-auto-instructions', snoozed and unshown, and closed for
you when its turn ends with a result.  This is for a task an agent can
finish without you: you hear of it again through the task.

With lines marked in the agenda, as `org-agenda-bulk-mark' marks them,
one session is started for each marked task instead, in the order the
lines were marked.  The marks are then cleared, and a message says how
many sessions were started and why none was started on each of the
other tasks.

A task whose text you did not write, as `agent-auto-approval-functions'
tell, is started only with your approval: its heading and body, and the
directory its session runs in, are shown in full first, and you are
asked whether the session may be given exactly that text.  With several
such tasks marked, you are asked once for all of them, and nothing is
started when you say no.  A task that changed after you approved it is
not started.

No session is started, and the task is left as it was, when it is closed
or is no TODO, names no directory that exists, already records a
session, which `agent-act-on-tasks' goes back to, or may not run
unattended, a function of `agent-auto-eligible-functions' having vetoed
it.  The command then says why.  Those functions are asked with
`agent-auto-by-hand' non-nil: your command stands for the mark they
would want before the timer may start the task.  `agent-auto-approval'
is then your approval, when the task's text needed one."
  (interactive)
  (unless agent-auto-mode
    (user-error "Turn `agent-auto-mode' on first"))
  (if (and (derived-mode-p 'org-agenda-mode) org-agenda-bulk-marked-entries)
      (agent-auto--delegate-marked)
    (agent-auto--delegate-at-point)))

(defun agent-auto--delegate-marked ()
  "Start an unattended session on each task marked in the current agenda.
The markers of the marked tasks are taken before the first session is
started, as for `agent-auto--start-marked': a start can have the agenda
built again, which forgets the marks.  The marks are then cleared, the
agenda shows the tasks as they now are, and what came of it is said in
the echo area; see `agent-auto--delegated-report'."
  (let* ((markers (agent-auto--marked-tasks))
         (outcomes (unwind-protect
                       (agent-auto--delegate markers)
                     (dolist (marker markers)
                       (when marker
                         (set-marker marker nil))))))
    (let ((inhibit-message t))
      (org-agenda-bulk-unmark-all)
      (agent-auto--show-delegated outcomes))
    (message "%s" (agent-auto--delegated-report outcomes))))

(defun agent-auto--delegate-at-point ()
  "Start an unattended session on the Org task at point, and say so.
Signal a `user-error' that says why when no session was started; see
`agent-auto--delegate-task'."
  (let* ((marker (or (agent--org-entry-marker)
                     (user-error "Call this on an Org task or on an agenda line")))
         (outcome (unwind-protect (car (agent-auto--delegate (list marker)))
                    (set-marker marker nil))))
    (unless (eq outcome 'started)
      (user-error "%s" outcome))
    (agent-auto--show-delegated (list outcome))
    (message "%s" (agent-auto--delegated-report (list outcome)))))

(defun agent-auto--delegate (markers)
  "Start an unattended session on the task at each of MARKERS; return what came.
The text of the tasks that need the user's approval is shown first, and
approved, or refused, all at once; see `agent-auto--delegate-plan'.
Return a list of what came of each task, as `agent-auto--delegate-task'
returns it."
  (cl-mapcar #'agent-auto--delegate-task
             markers
             (agent-auto--approve-some
              (mapcar #'agent-auto--delegate-plan markers))))

(defun agent-auto--delegate-plan (marker)
  "Return what the user must approve to delegate the task at MARKER, or nil.
That is a plan as `agent-auto--approve' takes it, for a task whose text
needs approval and that is not refused before that; see
`agent-auto--delegate-problem'.  MARKER can be nil, as for
`agent-auto--delegate-task'."
  (when (and marker (marker-buffer marker))
    (agent-auto--at-task
     marker
     (lambda ()
       (let ((title (substring-no-properties (org-get-heading t t t t))))
         (unless (or (agent-auto--delegate-problem title)
                     (not (agent-auto--approval-required-p)))
           (list :title title :how "a new unattended session"
                 :directory (agent-auto--task-directory)
                 :text (agent-auto--task-text))))))))

(defun agent-auto--delegate-task (marker &optional approval edit)
  "Start an unattended session on the task at MARKER; return what came of it.
MARKER is nil for a marked line whose marker pointed nowhere; see
`agent-auto--marked-tasks'.  APPROVAL covers the task's text or the
replacement in EDIT, as in `agent-auto--delegation-text'.  Return
`started', or a string that says why no
session was started: the task is no longer in its file,
`agent-auto--delegate-refusal' refused it, or starting it signaled an
error."
  (if (and marker (marker-buffer marker))
      (condition-case err
          (agent-auto--at-task
           marker (lambda () (agent-auto--delegate-task-at-point approval edit)))
        (error (error-message-string err)))
    "a marked task is no longer in its file"))

(defun agent-auto--delegate-task-at-point (&optional approval edit)
  "Start an unattended session on the task at point, which the user delegated.
Point is on the task's heading in the buffer that visits its file,
widened.  APPROVAL covers the text, including any EDIT as in
`agent-auto--delegation-text'.  The task gets the ready tag and its session is started as the timer
starts one; see `agent-auto--start'.  A buffer that had no unsaved edits
is saved, and one that had is left unsaved, since the user is at the
task.  Return as `agent-auto--delegate-task' does; a task that is
refused is left as it was."
  (let ((title (substring-no-properties (org-get-heading t t t t)))
        (clean (not (buffer-modified-p))))
    (or (agent-auto--delegate-refusal title approval edit)
        (let ((directory (agent-auto--task-directory)))
          (agent-auto--tag-ready)
          (if (agent-auto--session-live-p
               (agent-auto-link-recorded
                (agent-auto--start (buffer-file-name) directory (not clean)
                                   nil approval edit)))
              'started
            (format "\"%s\": its session could not be started" title))))))

(defun agent-auto--delegate-refusal (title &optional approval edit)
  "Return why the task at point, headed TITLE, cannot be delegated, or nil.
The reasons, in the order they are looked for, are those of
`agent-auto--delegate-problem'; then that its text needs approval and
APPROVAL is not of its text and directory as they are now, as
`agent-auto--unapproved' tells; and that it may not run unattended, as
`agent-auto--veto' tells, asked with APPROVAL.  Check any EDIT with
`agent-auto--delegation-text'."
  (or (agent-auto--delegate-problem title)
      (when-let* ((problem (agent-auto--unapproved
                            (agent-auto--task-directory)
                            (agent-auto--delegation-text edit approval) approval)))
        (format "\"%s\": %s" title problem))
      (agent-auto--veto title approval)))

(defun agent-auto--delegate-problem (title)
  "Return why the task at point, headed TITLE, cannot be delegated at all, or nil.
The reasons, in the order they are looked for: it is no TODO; it is
closed; its buffer visits no file; it already records a session, which
the key of `agent-act-on-tasks' goes back to; it names no directory, or
one that does not exist; and no backend can be chosen for its session."
  (let ((directory (agent-auto--task-directory)))
    (cond
     ((not (org-get-todo-state))
      (format "\"%s\" is not a TODO" title))
     ((org-entry-is-done-p)
      (format "\"%s\" is closed" title))
     ((not (buffer-file-name))
      (format "\"%s\" is in a buffer that visits no file" title))
     ((org-entry-get nil agent-auto-session-property)
      (format "\"%s\" already records a session; go back to it with %s"
              title
              (substring-no-properties
               (substitute-command-keys
                "\\<agent-task-keys-mode-map>\\[agent-act-on-tasks]"))))
     ((not directory)
      (format "\"%s\" names no directory" title))
     ((not (file-directory-p directory))
      (format "\"%s\" names a directory that does not exist" title))
     (t (condition-case err
            (ignore (agent-auto--backend))
          (error (format "\"%s\": %s" title (error-message-string err))))))))

(defun agent-auto--veto (title &optional approval)
  "Return why the task at point, headed TITLE, may not run unattended, or nil.
`agent-auto-eligible-functions' are asked as the timer asks them, but
with `agent-auto-by-hand' non-nil, the user having delegated the task,
and `agent-auto-approval' bound to APPROVAL, his approval of the text
the session is given, or nil.  A function that returns nil vetoes the
task, and so does one that signals an error.  The message of a
`user-error' is the reason the function gives, and is returned as it
stands after the title; that of any other error is added to a reason of
this function's own."
  (let ((agent-auto-by-hand t)
        (agent-auto-approval approval))
    (condition-case err
        (unless (save-excursion
                  (run-hook-with-args-until-failure
                   'agent-auto-eligible-functions))
          (format "\"%s\" may not run unattended" title))
      (user-error (format "\"%s\": %s" title (error-message-string err)))
      (error (format "\"%s\" may not run unattended: %s"
                     title (error-message-string err))))))

(defun agent-auto--set-tags (tags)
  "Make TAGS the tags of the task at point, wherever point is in it.
`org-set-tags' writes them on the line point is on, which must be the
heading's; point can be anywhere in the task, as `org-get-tags' allows."
  (save-excursion
    (org-back-to-heading t)
    (org-set-tags tags)))

(defun agent-auto--tag-ready ()
  "Give the task at point the ready tag, in place of any result tag it carries."
  (let* ((tags (org-get-tags nil t))
         (new (append (seq-difference tags (agent-auto--lifecycle-tags))
                      (list agent-auto-ready-tag)))
         (inhibit-message t))
    (unless (equal new tags)
      (agent-auto--set-tags new))))

(defun agent-auto--lifecycle-tags ()
  "Return the ready tag and the three result tags."
  (list agent-auto-ready-tag agent-auto-review-tag agent-auto-blocked-tag
        agent-auto-stuck-tag))

(defun agent-auto--show-delegated (outcomes)
  "Build the current agenda again when OUTCOMES tell of a session started.
OUTCOMES are as for `agent-auto--delegated-report'.  A delegated task
gets its tag at its own heading, which leaves the line that shows it as
it was; see `agent-todo--redo-agenda'."
  (when (and (memq 'started outcomes) (derived-mode-p 'org-agenda-mode))
    (let ((inhibit-message t))
      (agent-todo--redo-agenda))))

(defun agent-auto--delegated-report (outcomes)
  "Return what to say of the tasks the user delegated.
OUTCOMES are what `agent-auto--delegate-task' returned for them: how
many unattended sessions were started, and the reason none was started
on each of the others."
  (let ((started (seq-count (lambda (outcome) (eq outcome 'started)) outcomes))
        (refusals (seq-filter #'stringp outcomes)))
    (concat (format "Started %d unattended session%s" started
                    (if (= started 1) "" "s"))
            (if refusals
                (format "; %d not started: %s" (length refusals)
                        (string-join refusals "; "))
              ""))))

;;;; Decisions

;;;###autoload
(defun agent-decide ()
  "Answer the decision proposed on the Org task at point.
The task is the heading at point, the one the agenda line at point
shows, or the one a function of `agent-decision-task-functions' finds.
Its decision, which `agent-decision-property' records, is shown in a
menu at the bottom of the frame, one question at a time, until it is
answered; see `agent-decision-ask'.  A digit chooses the option shown
with it, \\`RET' the recommended one, \\`c' comments, \\`x' drops the
decision and \\`q' or \\`C-g' answers nothing.  Nothing is carried out
before the last question is answered.

The text a send would send is read when the menu opens, from
`agent-decision-draft-functions', and shown under the option: that text
is the one the answer keeps and the session is given.

The answer is then recorded on the task and carried out, once: a
command effect runs its command, which must be on
`agent-decision-commands', with point on the task; session and send
effects go, in one message, to the session the task records, resumed
if need be, or to a new session, unattended and snoozed, as
`agent-delegate-tasks' starts one, and asked of
`agent-auto-eligible-functions' with `agent-auto-by-hand' non-nil.

Before an answer goes to a session, the exact message it is given, and
for a new session the task's heading and body before it, are shown in
full with the directory the session runs in, and the user is asked to
approve them: the menu shows an option's label, not the instruction the
session gets.  This is asked for every chosen option that goes to a
session, and for a comment when the task's text is not the user's own;
see `agent-auto--answer-plan'.  Nothing is done when he declines, or when
the text or the decision changed meanwhile.

The command refuses a decision that is not open, as one answered
already or being carried out, one that is stale, as a function of
`agent-decision-stale-functions' or a later turn of the session that
proposed it says, and one that names a command not on
`agent-decision-commands'.  It and the menu's keys act only when called
from the keyboard: see `agent-decision-from-keyboard-p'.

With lines marked in an agenda, the options common to the decisions of
every marked task are offered, and the one chosen answers all of them."
  (interactive)
  (unless (agent-decision-from-keyboard-p 'agent-decide)
    (user-error "A decision is answered only from the keyboard"))
  (if (and (derived-mode-p 'org-agenda-mode) org-agenda-bulk-marked-entries)
      (agent-auto--decide-marked)
    (agent-auto--decide-at (agent-auto--decision-task))))

(defun agent-auto--decision-task ()
  "Return a marker at the task of the thing at point, or signal a `user-error'.
See `agent-decision-task-functions'."
  (or (run-hook-with-args-until-success 'agent-decision-task-functions)
      (agent--org-entry-marker)
      (user-error "Call this on an Org task or on an agenda line")))

(defun agent-auto--decision-subject (marker)
  "Return the identity and visible context of the task at MARKER.
Keep the full file and directory for comparison, even for a task
without an ID.  Reading the task for the menu must not give it one."
  (agent-auto--at-task
   marker
   (lambda ()
     (list :file (or buffer-file-name (buffer-name)) :line (line-number-at-pos)
           :id (org-entry-get nil "ID") :directory (agent-auto--task-directory)
           :outline (mapcar #'substring-no-properties (org-get-outline-path t))))))

(defun agent-auto--decision-label (subject)
  "Return a single line identifying SUBJECT for the decision menu."
  (let* ((directory (plist-get subject :directory))
         (project (and directory (file-name-nondirectory (directory-file-name directory))))
         (outline (plist-get subject :outline)))
    (format "%s  (%s:%d)"
            (string-join (if (or (not project) (equal project (car outline)))
                             outline
                           (cons project outline))
                         " › ")
            (file-name-nondirectory (plist-get subject :file))
            (plist-get subject :line))))

(defun agent-auto--decide-at (marker)
  "Ask the user's answer to the decision of the task at MARKER, to act on it.
The menu that asks it acts on the answer when it is complete; see
`agent-auto--answered'."
  (let* ((record (agent-auto--at-task-saving marker #'agent-auto--open-decision))
         (subject (agent-auto--decision-subject marker))
         (drafts (agent-auto--at-task
                  marker (lambda () (agent-decision-drafts record))))
         (comments (agent-auto--at-task
                    marker (lambda () (agent-auto--comments-p record)))))
    (agent-decision-ask record drafts comments
                        (lambda (reply)
                          (agent-auto--answered marker record drafts reply subject))
                        (list (agent-auto--decision-label subject)))))

(defun agent-auto--answered (marker record drafts reply subject)
  "Act on REPLY, the user's answer to RECORD, the decision of the task at MARKER.
DRAFTS is the text of each send, and SUBJECT the task the menu showed.
REPLY is what `agent-decision-ask' passes on."
  (unwind-protect
      (progn
        (agent-auto--still-open marker record subject)
        (pcase reply
          (`(answer . ,choices)
           (agent-auto--carry-approved
            marker record (agent-decision-answer record choices drafts) subject))
          (`(comment . ,text)
           (agent-auto--carry-approved
            marker record (agent-decision-comment record text) subject))
          (`(drop)
           (agent-auto--at-task-saving marker #'agent-decision-drop)
           (message "Dropped the decision"))))
    (set-marker marker nil)))

(defun agent-auto--carry-approved (marker record answered subject)
  "Carry out ANSWERED, RECORD answered, on the task at MARKER, once approved.
SUBJECT identifies the task the user saw.  When an answer needs approval,
show the text first and act only if the user approves it and RECORD is
still the task's open decision.  See `agent-auto--answer-plan'."
  (let ((approval (car (agent-auto--approve-some
                        (list (agent-auto--answer-plan marker answered))))))
    (agent-auto--still-open marker record subject)
    (agent-auto--carry-out marker answered approval)))

(defun agent-auto--answer-plan (marker record)
  "Return what the user must approve before RECORD, answered, is carried out.
MARKER is at the task.  That is a plan as `agent-auto--approve' takes it,
of the message that gives the answer to a session, or nil when nothing
needs approval: the answer goes to no session; or it holds only a
comment, the user's own words, on a task whose text is his own too.  A
chosen option that goes to a session, as `session' and `send' effects
do, always needs approval: its instruction was written by whoever
proposed the decision, and the menu shows only its label.  Nil too when
no session can take the answer, which carrying it out then says."
  (when (agent-auto--for-session-p record)
    (let* ((message (agent-auto--answer-message record marker))
           (plan (agent-auto--at-task
                  marker (lambda () (agent-auto--session-plan message)))))
      (and (consp plan)
           (or (agent-auto--chooses-session-p record)
               (agent-auto--at-task marker #'agent-auto--approval-required-p))
           plan))))

(defun agent-auto--for-session-p (record)
  "Return non-nil when the answer RECORD holds goes to a session.
That is a comment on a session's decision, or a chosen option that goes
to a session; see `agent-auto--chooses-session-p'."
  (or (and (agent-decision-get record 'comment)
           (equal (agent-decision-get record 'proposer) "session"))
      (agent-auto--chooses-session-p record)))

(defun agent-auto--chooses-session-p (record)
  "Return non-nil when the answer RECORD holds chose a session or a send."
  (seq-some (lambda (choice)
              (member (agent-auto--choice-kind choice) '("session" "send")))
            (agent-decision-chosen record)))

(defvar agent-auto--pending-commands nil
  "Pairs of markers and decisions waiting for command results.")

(defun agent-auto--async-command (record)
  "Return the asynchronous command chosen in RECORD, if any."
  (seq-some
   (lambda (choice)
     (when (equal (agent-auto--choice-kind choice) "command")
       (let* ((effect (agent-decision-effect (nth 1 choice)))
              (name (agent-decision-get effect 'command))
              (command (and (stringp name) (intern-soft name))))
         (and (memq command agent-decision-async-commands) command))))
   (and agent-decision-async-commands (agent-decision-chosen record))))

(defun agent-auto--command-pending-p (record)
  "Return non-nil if RECORD at point has a live command in this Emacs."
  (seq-some (pcase-lambda (`(,marker . ,pending))
              (and (eq (current-buffer) (marker-buffer marker))
                   (= (point) (marker-position marker))
                   (equal record pending)))
            agent-auto--pending-commands))

(defun agent-auto--open-decision ()
  "Return the decision of the task at point, which can be answered now.
Signal a `user-error' that says why it cannot: there is none, it cannot
be read, it is not open, it names a command not on
`agent-decision-commands', or it is stale."
  (let ((record (or (agent-decision-read)
                    (user-error "This task has no decision"))))
    (when-let* ((problem (agent-decision-problem record)))
      (user-error "This decision cannot be answered: %s" problem))
    (when (and (member (agent-decision-state record) '("answered" "carrying-out"))
               (agent-auto--async-command record)
               (not (agent-auto--command-pending-p record)))
      ;; After a restart no callback can settle this answer.  Never retry it.
      (setq record (agent-auto--command-result record 'uncertain "Command interrupted"))
      (agent-auto--at-task-saving (point-marker) (lambda () (agent-decision-write record))))
    (unless (equal (agent-decision-state record) "open")
      (user-error "This decision was answered already%s"
                  (pcase (agent-decision-state record)
                    ((or "answered" "carrying-out") ", and its answer is being carried out")
                    ("done" ", and its answer was carried out")
                    ("failed" ", and its answer failed")
                    ("uncertain" ", and whether its answer was carried out is uncertain")
                    (state (format " (%s)" state)))))
    (when-let* ((refused (agent-decision-refused-commands record)))
      (user-error "This decision names a command not on `agent-decision-commands': %s"
                  (string-join refused ", ")))
    (when-let* ((stale (or (agent-decision-get record 'stale)
                           (save-excursion
                             (run-hook-with-args-until-success
                              'agent-decision-stale-functions record)))))
      (user-error "This decision is out of date (%s); press the key again once the task shows the new one" stale))
    record))

(defun agent-auto--still-open (marker record subject)
  "Signal a `user-error' unless RECORD is still the open decision at MARKER.
The task must still match SUBJECT, the one shown in the menu.
Timers run while the menu waits, and one can answer, replace or mark
stale the decision being answered."
  (let ((now (and (marker-buffer marker)
                  (agent-auto--at-task marker #'agent-decision-read))))
    (unless (and now (equal now record)
                 (equal subject (agent-auto--decision-subject marker))
                 (equal (agent-decision-state now) "open")
                 (not (agent-decision-get now 'stale)))
      (user-error "The decision changed while you answered; nothing was done"))
    (agent-auto--at-task marker #'agent-auto--open-decision)))

(defun agent-auto--comments-p (record)
  "Return non-nil when the user may comment on RECORD, a decision.
A session's decision takes comments, which go to the session; another
takes them only when `agent-decision-comment-function' says it does.
Point is on the task's heading."
  (if (equal (agent-decision-get record 'proposer) "session")
      t
    (and agent-decision-comment-function
         (save-excursion (funcall agent-decision-comment-function record nil)))))

(defun agent-auto--at-task-saving (marker function)
  "Call FUNCTION at the task at MARKER, saving its buffer if it was clean.
Return what FUNCTION returns."
  (agent-auto--at-task
   marker
   (lambda ()
     (let ((clean (not (buffer-modified-p))))
       (prog1 (funcall function)
         (when clean
           (agent-todo--save)))))))

;;;;; Carrying an answer out

(defun agent-auto--carry-out (marker record &optional approval)
  "Record RECORD, an answered decision, on the task at MARKER, and carry it out.
The commands it chose run first, then what goes to a session, which
leaves the decision being carried out until the session's turn ends.  A
decision with nothing for a session is done once its commands have run.
An answer that cannot be carried out puts the decision back as open,
saying why, and so does a command that signals an error.  APPROVAL is
the user's approval of what goes to the session, or nil; see
`agent-auto--carry-to-session'.  An asynchronous command reports its
own outcome and cannot be combined with another effect."
  (if-let* ((command (agent-auto--async-command record)))
      (agent-auto--carry-command marker record command)
    (agent-auto--carry-now marker record approval)))

(defun agent-auto--command-result (record outcome reason)
  "Return RECORD after a command reported OUTCOME with REASON."
  (pcase outcome
    ('done (agent-decision-put record 'state "done"))
    ('refused (agent-decision-reopen record (or reason "Command refused")))
    (_ (thread-first record
         (agent-decision-put 'state (if (eq outcome 'superseded) "failed" "uncertain"))
         (agent-decision-put 'outcome (or reason "Command outcome unknown"))))))

(defun agent-auto--finish-command (pending outcome &optional reason)
  "Settle PENDING once with OUTCOME and REASON if its task still holds it."
  (when (memq pending agent-auto--pending-commands)
    (setq agent-auto--pending-commands (delq pending agent-auto--pending-commands))
    (let ((marker (car pending)) (record (cdr pending)))
      (unwind-protect
          (when (and (marker-buffer marker)
                     (equal record (agent-auto--at-task marker #'agent-decision-read)))
            (agent-auto--at-task-saving
             marker (lambda ()
                      (agent-decision-write
                       (agent-auto--command-result record outcome reason)))))
        (set-marker marker nil)))))

(defun agent-auto--carry-command (marker record command)
  "Run asynchronous COMMAND for RECORD at MARKER, keeping a separate marker.
The menu releases its marker when the command returns.  A late reply
must identify the exact answer, even if the decision was offered again."
  (unless (and (commandp command) (memq command agent-decision-commands))
    (user-error "The command is not allowed"))
  (unless (and (= 1 (length (agent-decision-chosen record)))
               (not (agent-decision-get record 'comment)))
    (user-error "An asynchronous command must be the only effect of the answer"))
  (let* ((answered (agent-decision-put record 'answered_at (format-time-string "%FT%T.%6N%z")))
         (carrying (agent-decision-put answered 'state "carrying-out"))
         (pending (cons (agent-auto--at-task marker #'point-marker) carrying))
         (finish (apply-partially #'agent-auto--finish-command pending)))
    (push pending agent-auto--pending-commands)
    (condition-case err
        (progn
          (agent-auto--at-task-saving
           marker (lambda ()
                    (agent-decision-write answered)
                    (unless (equal (agent-decision-read) answered)
                      (user-error "The decision changed before the command started"))
                    (agent-decision-write carrying)))
          (agent-auto--at-task
           marker (lambda ()
                    (unless (equal (agent-decision-read) carrying)
                      (user-error "The decision changed before the command started"))
                    (funcall command finish))))
      ((error quit)
       (funcall finish (if (eq (car err) 'user-error) 'refused 'uncertain)
                (error-message-string err))
       (signal (car err) (cdr err))))))

(defun agent-auto--carry-now (marker record approval)
  "Run the ordinary effects of RECORD at MARKER with APPROVAL."
  (let* ((id (agent-decision-get record 'id))
         (chosen (agent-decision-chosen record))
         (comment (agent-decision-get record 'comment))
         (commands (seq-filter (lambda (choice)
                                 (equal (agent-auto--choice-kind choice)
                                        "command"))
                               chosen))
         (for-session (agent-auto--for-session-p record)))
    (agent-auto--at-task-saving marker (lambda () (agent-decision-write record)))
    (agent-auto--decision-at
     marker id (lambda (now) (agent-decision-put now 'state "carrying-out")))
    (if-let* ((reason (agent-auto--carry-effects
                       marker record commands for-session comment approval)))
        (progn
          (agent-auto--decision-at
           marker id (lambda (now) (agent-decision-reopen now reason)))
          (user-error "The answer could not be carried out: %s; the decision is open again"
                      reason))
      (unless for-session
        (agent-auto--decision-at
         marker id (lambda (now) (agent-decision-put now 'state "done"))))
      (message "Answered%s%s"
               (if-let* ((labels (mapcar (lambda (choice)
                                           (agent-decision-get (nth 1 choice) 'label))
                                         chosen)))
                   (format " %s" (mapconcat (lambda (label) (format "“%s”" label))
                                            labels ", "))
                 (if comment " with a comment" ""))
               (if for-session
                   "; a session is carrying it out out of sight, and the task will show how it went"
                 "")))))

(defun agent-auto--carry-effects (marker record commands for-session comment
                                         &optional approval)
  "Carry out the answer RECORD holds on the task at MARKER; return nil, or why not.
COMMANDS are the chosen options whose effect is a command, which run
first.  FOR-SESSION is non-nil when the answer goes to a session, with
APPROVAL, and COMMENT is the user's comment, when he commented instead
of choosing; a comment that goes to no session goes to
`agent-decision-comment-function'."
  (condition-case err
      (progn
        (dolist (choice commands)
          (agent-auto--run-decision-command marker choice))
        (cond
         (for-session
          (agent-auto--carry-to-session
           marker (agent-auto--answer-message record marker) nil approval))
         (comment
          (ignore (agent-auto--at-task
                   marker (lambda ()
                            (funcall agent-decision-comment-function
                                     record comment)))))))
    (error (error-message-string err))))

(defun agent-auto--choice-kind (choice)
  "Return the kind of the effect of CHOICE, as `agent-decision-chosen' gives it."
  (agent-decision-kind (agent-decision-effect (nth 1 choice))))

(defun agent-auto--run-decision-command (marker choice)
  "Run the command CHOICE names, interactively, with point on the task at MARKER.
The command must be on `agent-decision-commands'."
  (let* ((name (agent-decision-get (agent-decision-effect (nth 1 choice))
                                   'command))
         (command (intern-soft name)))
    (unless (and command (memq command agent-decision-commands)
                 (commandp command))
      (error "`%s' is not on `agent-decision-commands'" name))
    (agent-auto--at-task marker (lambda () (call-interactively command)))))

(defun agent-auto--decision-at (marker id function)
  "Replace the decision with ID of the task at MARKER by what FUNCTION returns.
FUNCTION is called with the decision.  A task that is gone, or whose
decision is no longer the one with ID, is left as it is."
  (when (and (marker-buffer marker)
             (agent-auto--at-task
              marker (lambda ()
                       (equal (agent-decision-get (agent-decision-read) 'id)
                              id))))
    (agent-auto--at-task-saving
     marker (lambda () (agent-decision-update function)))))

(defvar agent-auto--delivery-scope nil
  "Additional reviewed delivery restrictions for the current answer.")

(defun agent-auto--answer-message (record marker)
  "Return the message that gives a session the answer RECORD holds.
MARKER is at the task.  The message says what the user chose, or his
comment, and authorizes exactly the chosen effects; the text approved
for a send is given verbatim, with the conversation it goes to."
  (let ((title (agent-auto--at-task
                marker (lambda () (substring-no-properties
                                   (org-get-heading t t t t)))))
        (comment (agent-decision-get record 'comment)))
    (if comment
        (format "The user did not choose an option of the decision proposed on the task \"%s\"; he commented on it instead, in Emacs:\n\n%s\n\nTake his comment into account, do nothing it does not ask for, and when you need him again, propose a new decision."
                title comment)
      (agent-auto--join
       (format "The user answered, in Emacs, the decision proposed on the task \"%s\".  His answer authorizes exactly the effects below, once, and nothing else: every other instruction you were given still holds."
               title)
       (mapconcat #'agent-auto--choice-message (agent-decision-chosen record)
                  "\n\n")
       agent-auto--delivery-scope
       "When you are done, end your reply with a status line, as before."))))

(defun agent-auto--choice-message (choice)
  "Return what the answer message says of CHOICE.
CHOICE is (ITEM OPTION TEXT), as `agent-decision-chosen' gives it."
  (pcase-let* ((`(,item ,option ,text) choice)
               (effect (agent-decision-effect option)))
    (concat
     (format "Question: %s\nThe user chose: %s"
             (agent-decision-get item 'question)
             (agent-decision-get option 'label))
     (pcase (agent-decision-kind effect)
       ("command" "\nThat was done in Emacs; there is nothing for you to do about it.")
       ("session" (format "\nInstruction: %s"
                          (agent-decision-get effect 'instruction)))
       ("send"
        (format "\nInstruction: %s\nThe user approved sending exactly the text between the two lines below to %s (%s).  Send it once, without changing it, and send nothing else.  If you cannot establish whether it was sent, do not send it again: end your reply with `Status: waiting on you: uncertain whether the message was sent', and propose as a decision whether to check and send it again.\n-----\n%s\n-----"
                (agent-decision-get effect 'instruction)
                (or (agent-decision-get effect 'to_label)
                    (agent-decision-get effect 'to))
                (agent-decision-get effect 'to)
                (or text "")))))))

(defun agent-auto--carry-to-session (marker message &optional resume-only
                                            approval)
  "Give MESSAGE to a session on the task at MARKER; return nil, or why not.
The session is the one `agent-auto--session-plan' finds: the one the
task records, when it is running; else that session resumed, unattended
and snoozed; else, unless RESUME-ONLY is non-nil, a new session, started
as `agent-delegate-tasks' starts one, whose brief MESSAGE ends.  Each is
told where to write a decision; see `agent-auto-decision-instructions'.
What the session is given must have been approved, with APPROVAL, when
it needs to be, as the plan's text and directory are now; see
`agent-auto--unapproved'.  The task must pass
`agent-auto-eligible-functions', asked with `agent-auto-by-hand' non-nil
and `agent-auto-approval' bound to APPROVAL.  MESSAGE reaches a running
session as a program's prompt, never as one the user typed, so that an
unattended session stays so."
  (agent-auto--at-task
   marker
   (lambda ()
     (let ((plan (agent-auto--session-plan message resume-only)))
       (if (stringp plan)
           plan
         (or (agent-auto--unapproved (plist-get plan :directory)
                                     (plist-get plan :text) approval)
             (agent-auto--veto (plist-get plan :title) approval)
             (pcase (plist-get plan :route)
               ('running (agent-auto--answer-running (plist-get plan :buffer)
                                                     message))
               ('resumed (agent-auto--answer-resumed (plist-get plan :task)
                                                     message))
               ('new (agent-auto--answer-new (plist-get plan :title) message
                                             approval)))))))))

(defun agent-auto--session-plan (message &optional resume-only)
  "Return where MESSAGE would go for the task at point, or why it would not.
The session is the one the task records, when it is running; else that
session, resumed; else, unless RESUME-ONLY is non-nil, a new session.
The value is a plan as `agent-auto--approve' takes it, with `:route',
one of `running', `resumed' and `new', and `:buffer' for a running
session or `:task', what the task records, for one to resume.  Its
`:text' is MESSAGE, and for a new session the task's text followed by
MESSAGE, as `agent-auto--start' gives it.  A string says why MESSAGE
cannot go anywhere."
  (let* ((title (substring-no-properties (org-get-heading t t t t)))
         (task (agent-auto--recorded-at-point))
         (recorded (plist-get task :session))
         (buffer (and recorded (agent-auto--session-buffer recorded)))
         (directory (agent-auto--task-directory)))
    (cond
     (buffer
      (list :route 'running :buffer buffer :title title
            :how "its running session"
            :directory (agent-auto--buffer-directory buffer) :text message))
     ((and recorded (plist-get task :backend)
           (or (plist-get task :ran-in) (plist-get task :directory))
           (agent-auto--session-id-p recorded))
      (list :route 'resumed :task task :title title
            :how "its session, resumed"
            :directory (agent-auto--resume-directory task) :text message))
     (resume-only "the task records no session that can be resumed")
     ((not (buffer-file-name))
      (format "\"%s\" is in a buffer that visits no file" title))
     ((not directory) (format "\"%s\" names no directory" title))
     ((not (file-directory-p directory))
      (format "\"%s\" names a directory that does not exist" title))
     (t (list :route 'new :title title :how "a new session"
              :directory directory :text (agent-auto--task-text message))))))

(defun agent-auto--buffer-directory (buffer)
  "Return the directory session BUFFER runs in."
  (file-name-as-directory
   (expand-file-name
    (or (when-let* ((session (buffer-local-value 'agent--session buffer)))
          (agent-session-directory session))
        (buffer-local-value 'default-directory buffer)))))

(defun agent-auto--resume-directory (task)
  "Return the directory the session TASK records is resumed in.
TASK is as `agent-auto--recorded-at-point' returns it: the directory the
session ran in, when it is recorded, else the task's own."
  (file-name-as-directory
   (expand-file-name (or (plist-get task :ran-in) (plist-get task :directory)))))

(defun agent-auto--answer-running (buffer message)
  "Submit MESSAGE to the running session BUFFER; return nil, or why not.
It is submitted as a program submits text, which is not the user's own
submission: see `agent-auto--attend'.  While the anger lock is active
MESSAGE is held back until it expires, as `agent-submit-when-unlocked'
describes, and nil is returned all the same.  A lock that would outlast
the wait is a reason, with nothing sent.  A held-back MESSAGE that is
not sent after all goes to `agent-auto--answer-not-sent'."
  (or (agent-send-refusal buffer)
      (agent-anger-lock-wait-refusal)
      (let ((file (agent-auto--new-decision-file)))
        (agent-auto--forget-decision-file buffer)
        (with-current-buffer buffer
          (setq agent-auto--decision-file file))
        (agent-submit-when-unlocked
         (agent-auto--join message (agent-auto--decision-instructions file))
         buffer
         (lambda (reason) (agent-auto--answer-not-sent buffer reason)))
        nil)))

(defun agent-auto--answer-not-sent (buffer reason)
  "Report that the message held back for session BUFFER was not sent.
REASON says why.  The decision being carried out on the session's task,
if there is one, is put back as open, and a warning names the session."
  (when-let* (((buffer-live-p buffer))
              (link (buffer-local-value 'agent-auto--link buffer)))
    (agent-auto--decision-put-back link "not sent: " reason))
  (display-warning
   'agent-auto
   (format "The message for %s was not sent: %s"
           (if (buffer-live-p buffer) (buffer-name buffer) "a closed session")
           reason)
   :warning))

(defun agent-auto--answer-resumed (task message)
  "Resume the session TASK records with MESSAGE; return nil, or why not.
TASK is as `agent-auto--recorded-at-point' returns it, with point on the
task.  The session is resumed unattended and snoozed, with MESSAGE as
its first prompt, without showing it or asking anything."
  (condition-case err
      (let* ((backend (plist-get task :backend))
             (own (plist-get task :directory))
             (directory (agent-auto--resume-directory task))
             (file (agent-auto--new-decision-file))
             (link (agent-auto-link-create :file (buffer-file-name)
                                           :recorded (plist-get task :session)))
             (buffer
              (agent-auto--start-out-of-sight
               (agent-session-create
                :backend backend
                :account (agent-account-resolve backend nil
                                                (or own directory))
                :directory directory)
               (plist-get task :instance)
               :resume-id (plist-get task :session)
               :initial-prompt (agent-auto--join
                                message
                                (agent-auto--decision-instructions file)))))
        (agent-auto--tag-ready)
        (agent-auto--attach buffer link t)
        (with-current-buffer buffer
          (setq agent-auto--decision-file file))
        (agent--set-snoozed buffer t)
        (agent-auto--log "resumed %s to carry out an answer" (buffer-name buffer))
        nil)
    (error (error-message-string err))))

(defun agent-auto--answer-new (title message &optional approval)
  "Start a session on the task at point, headed TITLE, with MESSAGE.
Return nil, or why it could not be started.  The session is started as
`agent-delegate-tasks' starts one, and its brief ends with MESSAGE.
APPROVAL is the user's approval of the task's text and MESSAGE, or nil;
see `agent-auto--start'."
  (let ((directory (agent-auto--task-directory))
        (clean (not (buffer-modified-p))))
    (cond
     ((not (buffer-file-name))
      (format "\"%s\" is in a buffer that visits no file" title))
     ((not directory) (format "\"%s\" names no directory" title))
     ((not (file-directory-p directory))
      (format "\"%s\" names a directory that does not exist" title))
     (t (or (condition-case err
                (ignore (agent-auto--backend))
              (error (error-message-string err)))
            (progn
              (agent-auto--tag-ready)
              (unless (agent-auto--session-live-p
                       (agent-auto-link-recorded
                        (agent-auto--start (buffer-file-name) directory
                                           (not clean) message approval)))
                "its session could not be started")))))))

;;;;; Asking a session for its decision

;;;###autoload
(defun agent-request-decision ()
  "Ask the session of the Org task at point for the decision it waits on.
This is for a task whose session closed needing the user before it was
asked to write a decision.  The session the task records is resumed,
unattended and snoozed, or given the request if it is running, with only
the request to write its decision file; it then closes, through its
handover, as an unattended session does, and its decision is written on
the task, where `agent-decide' answers it.  The request names the task by
its title, so for a task whose text is not the user's own it is shown
and approved first; see `agent-auto-approval-functions'."
  (interactive)
  (unless agent-auto-mode
    (user-error "Turn `agent-auto-mode' on first"))
  (let ((marker (agent-auto--decision-task)))
    (unwind-protect
        (let ((title (agent-auto--at-task
                      marker (lambda ()
                               (substring-no-properties
                                (org-get-heading t t t t))))))
          (when-let* ((message (format "The user asks for the decision you are waiting on, on the task \"%s\".  In this turn, do nothing else: do not go on with the task, and do not send a message to anyone.  Write the decision as the instructions below say, then end your reply with `Status: waiting on you: ' and the question."
                                       title))
                      (reason (agent-auto--carry-to-session
                               marker message t
                               (car (agent-auto--approve-some
                                     (list (agent-auto--request-plan
                                            marker message)))))))
            (user-error "No decision was asked for: %s" reason))
          (message "Asked the session of “%s” for its decision" title))
      (set-marker marker nil))))

(defun agent-auto--request-plan (marker message)
  "Return what the user must approve to give MESSAGE to the session at MARKER.
That is the plan of `agent-auto--session-plan' for the session the task
records, when the task's text needs approval, since MESSAGE names the
task by its title; otherwise nil."
  (agent-auto--at-task
   marker
   (lambda ()
     (when-let* (((agent-auto--approval-required-p))
                 (plan (agent-auto--session-plan message t))
                 ((consp plan)))
       plan))))

;;;;; Marked tasks

(defun agent-auto--decide-marked ()
  "Answer the decisions of the tasks marked in the current agenda, at once.
Every marked task must have an open decision of one item that can be
answered.  The options offered are those all of them have, the same
label with the same effect, and the one chosen answers each.  What the
answers give sessions is approved, when it needs to be, once for all of
them; see `agent-auto--answer-plan'.  A send gives each task's session
the draft of that task, read when the menu opens, as for one task; see
`agent-decision-drafts'.  The marks are then cleared."
  (let* ((markers (agent-auto--marked-tasks))
         (records (mapcar #'agent-auto--marked-decision markers))
         (subjects (mapcar #'agent-auto--decision-subject markers))
         (drafts (cl-mapcar #'agent-auto--marked-drafts markers records))
         (common (agent-auto--common-options records))
         (agenda (current-buffer)))
    (agent-auto--read-common
     records common subjects
     (lambda (choice)
       (unwind-protect
           (let* ((answers
                   (cl-mapcar (lambda (record texts)
                                (agent-decision-answer
                                 record (list (cons 0 (agent-auto--option-index
                                                       record choice)))
                                 texts))
                              records drafts))
                  (approvals (agent-auto--approve-some
                              (cl-mapcar #'agent-auto--answer-plan
                                         markers answers))))
             (cl-mapc #'agent-auto--still-open markers records subjects)
             (cl-mapc #'agent-auto--carry-out markers answers approvals)
             (when (buffer-live-p agenda)
               (with-current-buffer agenda
                 (let ((inhibit-message t))
                   (org-agenda-bulk-unmark-all))))
             (message (if (seq-some #'agent-auto--async-command answers)
                          "Submitted %d answers: %s"
                        "Answered %d decisions: %s")
                      (length records) (agent-decision-get choice 'label)))
         (dolist (marker markers)
           (when marker
             (set-marker marker nil))))))))

(defun agent-auto--marked-decision (marker)
  "Return the open decision of the marked task at MARKER.
Signal a `user-error' when there is none that can be answered, or when
it has more than one item."
  (unless (and marker (marker-buffer marker))
    (user-error "A marked task is no longer in its file"))
  (let ((record (agent-auto--at-task-saving marker #'agent-auto--open-decision)))
    (unless (= (length (agent-decision-items record)) 1)
      (user-error "“%s” has a decision of several questions: answer it on its own"
                  (agent-auto--at-task marker (lambda ()
                                                (org-get-heading t t t t)))))
    record))

(defun agent-auto--marked-drafts (marker record)
  "Return the text of each send of RECORD, from the marked task at MARKER.
See `agent-decision-drafts'."
  (agent-auto--at-task marker (lambda () (agent-decision-drafts record))))

(defun agent-auto--common-options (records)
  "Return the options the one item of each of RECORDS has, in the first's order.
Two options are the same when their labels and effects are.  Signal a
`user-error' when the decisions have no option in common."
  (or (seq-filter
       (lambda (option)
         (seq-every-p (lambda (record)
                        (agent-auto--option-index record option))
                      records))
       (agent-decision-options (car (agent-decision-items (car records)))))
      (user-error "The marked tasks' decisions have no option in common")))

(defun agent-auto--option-index (record option)
  "Return the index of OPTION in the one item of RECORD, or nil."
  (seq-position (agent-decision-options (car (agent-decision-items record)))
                option
                (lambda (one other)
                  (and (equal (agent-decision-get one 'label)
                              (agent-decision-get other 'label))
                       (equal (agent-decision-effect one)
                              (agent-decision-effect other))))))

(defun agent-auto--read-common (records common subjects callback)
  "Ask which of the options COMMON answers the decisions RECORDS.
Show the tasks in SUBJECTS above the question.
The option is recommended when every decision recommends it.  CALLBACK
is called with the option chosen."
  (let* ((recommended
          (seq-position common nil
                        (lambda (option _)
                          (seq-every-p
                           (lambda (record)
                             (eql (agent-auto--option-index record option)
                                  (agent-decision-recommended
                                   (car (agent-decision-items record)))))
                           records))))
         (questions (seq-uniq (mapcar (lambda (record)
                                        (agent-decision-get
                                         (car (agent-decision-items record))
                                         'question))
                                      records)))
         (item `((question . ,(if (cdr questions)
                                  (format "The decisions of %d marked tasks"
                                          (length records))
                                (car questions)))
                 (options . ,(vconcat common))
                 (recommended . ,(or recommended :null)))))
    (agent-decision-ask `((id . "marked") (items . ,(vector item))) nil nil
                        (lambda (reply)
                          (pcase reply
                            (`(answer (0 . ,index))
                             (funcall callback (nth index common)))
                            (_ (user-error "Drop the decisions of marked tasks one at a time"))))
                        (mapcar #'agent-auto--decision-label subjects))))

;;;;; A session's decision

(defun agent-auto--decision-instructions (file)
  "Return `agent-auto-decision-instructions' naming FILE, or nil."
  (unless (or (null file) (member agent-auto-decision-instructions '(nil "")))
    (format-spec agent-auto-decision-instructions `((?f . ,file)) 'ignore)))

(defun agent-auto--new-decision-file ()
  "Return a new file for a session to write its decision to.
It is in a private directory of its own, where temporary files go, as
the handover's file is; see `agent-auto--answer-file'."
  (let ((directory (make-temp-file "agent-decision-" t)))
    (set-file-modes directory #o700)
    (expand-file-name "decision.json" directory)))

(defun agent-auto--forget-decision-file (buffer)
  "Delete the file session BUFFER was asked to write its decision to."
  (when-let* ((file (buffer-local-value 'agent-auto--decision-file buffer))
              (directory (file-name-directory file)))
    (when (and (file-directory-p directory)
               (string-prefix-p "agent-decision-"
                                (file-name-nondirectory
                                 (directory-file-name directory))))
      (delete-directory directory t))
    (with-current-buffer buffer
      (setq agent-auto--decision-file nil))))

(defun agent-auto--take-decision (buffer)
  "Write on its task the decision session BUFFER wrote to its file, if any.
The decision is the session's: its proposer is \"session\", its source
the session's id and its basis the turn that wrote it.  It replaces the
task's decision.  One that cannot be read, or that names a command not on
`agent-decision-commands', is not written, and the echo area says why.
The task's buffer is edited also when it has unsaved edits, since the
file is deleted once read."
  (when-let* ((file (buffer-local-value 'agent-auto--decision-file buffer))
              ((file-exists-p file))
              (link (buffer-local-value 'agent-auto--link buffer)))
    (let ((record (agent-auto--session-decision buffer file)))
      (agent-auto--forget-decision-file buffer)
      (if (stringp record)
          (progn
            (message "agent-auto: the decision %s wrote was not put on its task: %s"
                     (buffer-name buffer) record)
            (agent-auto--item-failed "the decision %s wrote was not put on its task: %s"
                                     (buffer-name buffer) record))
        (agent-auto--edit-task link (lambda () (agent-decision-write record)) t)
        (agent-auto--log "%s proposed a decision" (buffer-name buffer))))))

(defun agent-auto--session-decision (buffer file)
  "Return the decision session BUFFER wrote to FILE, or why it cannot be taken."
  (let* ((data (condition-case nil
                   (with-temp-buffer
                     (let ((coding-system-for-read 'utf-8))
                       (insert-file-contents file))
                     (agent-decision-parse (buffer-string)))
                 (error nil)))
         (session (car (agent-auto--session-values buffer)))
         (record (and data
                      `((id . ,(format "session-%s-%04x"
                                       (format-time-string "%Y%m%dT%H%M%S%6N")
                                       (random #x10000)))
                        (proposer . "session")
                        (source . ,session)
                        (basis . ,(format "%s@%s" session
                                          (or (plist-get
                                               (agent-session-last-reply buffer)
                                               :timestamp)
                                              (agent-decision-time))))
                        (items . ,(or (agent-decision-get data 'items) []))
                        (state . "open")))))
    (cond
     ((null record) "it is not a JSON object")
     ((agent-decision-problem record))
     ((when-let* ((refused (agent-decision-refused-commands record)))
        (format "it names a command not on `agent-decision-commands': %s"
                (string-join refused ", "))))
     (t record))))

(defun agent-auto--decision-worked-on (buffer)
  "Mark stale the open decision session BUFFER proposed on its task.
This is for a turn of the session that is neither of its exit nor the
delivery of an answer: the decision rested on where the session stood
before it.  A decision being answered or carried out is no longer open,
so the turn that carries it out changes nothing."
  (when-let* ((link (buffer-local-value 'agent-auto--link buffer))
              (values (agent-auto--session-values buffer)))
    (agent-auto--edit-task
     link
     (lambda ()
       (when-let* ((record (agent-decision-read))
                   ((equal (agent-decision-state record) "open"))
                   ((equal (agent-decision-get record 'proposer) "session"))
                   ((member (agent-decision-get record 'source) values))
                   ((not (agent-decision-get record 'stale))))
         (agent-decision-write
          (agent-decision-put record 'stale
                              (format "the session worked on after proposing it, at %s"
                                      (format-time-string "%F %R"))))))
     t)))

(defun agent-auto--decision-turn-ended (buffer status detail)
  "End the decision session BUFFER was carrying out, its turn having ended.
STATUS is the status of the reply, as `agent--reply-text-status' gives
it, and DETAIL its one-line detail.  A reply that says the work is done
makes the decision done; one that waits on the user saying it is
uncertain whether a message was sent makes it uncertain, and nothing
resends it; one that waits on the user otherwise makes it done, the
answer having been taken.  A turn in progress, or without a status,
leaves the decision being carried out until the session closes; see
`agent-auto--decision-closed'."
  (when-let* ((link (buffer-local-value 'agent-auto--link buffer))
              (state (pcase status
                       ((or 'done 'pending-verification) "done")
                       ('waiting (if (and detail
                                          (string-match-p "\\`uncertain\\b"
                                                          detail))
                                     "uncertain"
                                   "done")))))
    (agent-auto--end-decision link state detail)))

(defun agent-auto--decision-closed (buffer handover)
  "End the decision session BUFFER was carrying out, the session closing.
HANDOVER is the state of its handover, or \"none\".  A finished session,
or one that needs the user, took the answer; any other close fails it."
  (when-let* ((link (buffer-local-value 'agent-auto--link buffer)))
    (if (member handover '("finished" "needs-user"))
        (agent-auto--end-decision link "done" nil)
      (agent-auto--end-decision link "failed"
                                (format "the session closed (%s)" handover)))))

(defun agent-auto--end-decision (link state outcome)
  "Give the decision being carried out on LINK's task STATE and OUTCOME.
Only a decision being carried out is changed."
  (agent-auto--edit-task
   link
   (lambda ()
     (when-let* ((record (agent-decision-read))
                 ((equal (agent-decision-state record) "carrying-out"))
                 ((not (agent-auto--async-command record))))
       (agent-decision-write
        (let ((new (agent-decision-put record 'state state)))
          (if outcome (agent-decision-put new 'outcome outcome) new)))))
   t))

(defun agent-auto--decision-not-started (link reason)
  "Put back as open the decision of LINK's task, its session not started.
REASON says why.  Only a decision being carried out is put back."
  (agent-auto--decision-put-back link "start failed: " reason))

(defun agent-auto--decision-put-back (link what reason)
  "Put back as open the decision being carried out on LINK's task.
WHAT says what went wrong, as \"start failed: \" does, and REASON says
why; together they are recorded on the decision.  A decision that is not
being carried out is left alone."
  (agent-auto--edit-task
   link
   (lambda ()
     (when-let* ((record (agent-decision-read))
                 ((equal (agent-decision-state record) "carrying-out"))
                 ((not (agent-auto--async-command record))))
       (agent-decision-write
        (agent-decision-reopen record (concat what reason)))
       (message "agent-auto: the answer was not carried out (%s); the decision is open again"
                reason)))
   t))

;;;; The keys of a list of tasks

(defvar-keymap agent-task-keys-mode-map
  :doc "Keymap of `agent-task-keys-mode'.
It holds the keys that act on the tasks of a buffer that lists tasks and
on their sessions: on the task at point, or on the marked tasks.")

;; The keys are set outside the `defvar-keymap', whose value form runs
;; only the first time: loading the package again in a running Emacs, as
;; an update does, would otherwise leave the keymap with the keys of the
;; old code.  Keys the user bound in the keymap stay.
(keymap-set agent-task-keys-mode-map "s" #'agent-act-on-tasks)
(keymap-set agent-task-keys-mode-map "o" #'agent-act-on-tasks-other-window)
(keymap-set agent-task-keys-mode-map "S" #'agent-link-session)
(keymap-set agent-task-keys-mode-map "D" #'agent-delegate-tasks)
(keymap-set agent-task-keys-mode-map "Y" #'agent-decide)

;;;###autoload
(define-minor-mode agent-task-keys-mode
  "Minor mode with keys for the tasks of a list and their sessions.
The keys act on the task at point, and those that start sessions on the
marked tasks when there are any.  The mode is for buffers that list
tasks, such as an Org agenda, and is turned on in the lists it should
work in from their hooks, as `org-agenda-mode-hook'.  Its keys take
precedence over those of the buffer's major mode.

\\{agent-task-keys-mode-map}"
  :keymap agent-task-keys-mode-map)

;;;; Marks

(defun agent-auto--schedule-marks (&rest _)
  "Arrange for the marks of open sessions to be brought up to date.
The work is done once, from a timer, however often it is asked for
before then.  The arguments a hook passes are ignored."
  (unless (timerp agent-auto--marks-timer)
    (setq agent-auto--marks-timer
          (run-with-timer 0 nil #'agent-auto--run-marks))))

(defun agent-auto--run-marks ()
  "Bring the marks up to date, from the timer `agent-auto--schedule-marks' set."
  (setq agent-auto--marks-timer nil)
  (agent-auto--guard "marking tasks with an open session"
    (agent-auto--refresh-marks)))

(defun agent-auto--session-killed ()
  "Follow the killing of the current buffer when it is a session.
For `kill-buffer-hook'.  The marks are brought up to date, and the task
of a session that closes without a handover says so in its result; see
`agent-auto--close-without-handover'."
  (when agent--session
    (agent-auto--guard "noting a session's close"
      (agent-auto--close-without-handover (current-buffer))
      (agent-auto--forget-decision-file (current-buffer)))
    (agent-auto--schedule-marks)))

(defun agent-auto--mark-agenda ()
  "Mark the lines of the agenda just built whose tasks have an open session.
For `org-agenda-finalize-hook', which marks an agenda before it is first
shown.  It is on the hook's global value, and an agenda command can bind
the hook to functions of its own for the build and for every redo, so
the marks are also asked for from `org-agenda-mode-hook', which every
build runs, and from `agent-auto--check-agenda'."
  (agent-auto--guard "marking an agenda"
    (agent-auto--refresh-marks)))

(defun agent-auto--check-agenda ()
  "Bring the marks up to date when the agenda at hand has lost some.
For `post-command-hook'.  The agenda at hand is the current buffer or
the one in the selected window.  A mark is an overlay that goes with its
text, so an agenda whose text changed since it was marked may have lost
marks, whatever changed it and whichever hooks that ran.  Comparing two
numbers is all this costs after a command that changed no agenda, and
the marks are asked for once for each change, also if bringing them up
to date fails."
  (agent-auto--guard "checking an agenda's marks"
    (dolist (buffer (list (current-buffer) (window-buffer)))
      (when (agent-auto--agenda-stale-p buffer)
        (with-current-buffer buffer
          (setq agent-auto--marked-tick (buffer-chars-modified-tick)))
        (agent-auto--schedule-marks)))))

(defun agent-auto--agenda-stale-p (buffer)
  "Return non-nil when the text of agenda BUFFER changed since it was marked.
Return nil for a buffer that is no agenda."
  (and (provided-mode-derived-p (buffer-local-value 'major-mode buffer)
                                'org-agenda-mode)
       (not (eql (buffer-local-value 'agent-auto--marked-tick buffer)
                 (buffer-chars-modified-tick buffer)))))

(defun agent-auto--refresh-marks ()
  "Show a mark on every task whose session is open, and on no other.
The marks are overlays on the headings of the live Org buffers and on
the lines of the live agenda buffers: no file is visited, no agenda is
rebuilt, and no text is changed.  An Org buffer is searched only when a
session is open."
  (let ((open (agent-auto--open-sessions))
        (tasks (make-hash-table :test #'equal))
        agendas)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (cond ((derived-mode-p 'org-mode)
               (agent-auto--mark-org-buffer open tasks))
              ((derived-mode-p 'org-agenda-mode)
               (push buffer agendas)))))
    (dolist (buffer agendas)
      (with-current-buffer buffer
        (agent-auto--mark-agenda-buffer tasks)))))

(defun agent-auto--open-sessions ()
  "Return a hash table from what a task can record to its open session's buffer.
A session is open while its buffer is live.  The keys are the values of
`agent-auto--session-values' and the value its task is known to record."
  (let ((open (make-hash-table :test #'equal)))
    (dolist (buffer (agent-session-buffers))
      (dolist (value (agent-auto--session-values buffer))
        (puthash value buffer open))
      (when-let* ((link (buffer-local-value 'agent-auto--link buffer)))
        (puthash (agent-auto-link-recorded link) buffer open)))
    open))

(defun agent-auto--mark-org-buffer (open tasks)
  "Mark the headings of the current Org buffer whose sessions are in OPEN.
OPEN is the table of `agent-auto--open-sessions'.  Record each such
heading in the hash table TASKS, under a cons of the buffer holding its
text and its position, with the mark it shows.  The headings are found
by searching for `agent-auto-session-property'."
  (org-with-wide-buffer
   (remove-overlays (point-min) (point-max) 'agent-auto-mark t)
   (unless (hash-table-empty-p open)
     (goto-char (point-min))
     (let ((regexp (format "^[ \t]*:%s:[ \t]+\\(.*?\\)[ \t]*$"
                           agent-auto-session-property))
           (base (or (buffer-base-buffer) (current-buffer)))
           (case-fold-search nil))
       (while (re-search-forward regexp nil t)
         (when-let* ((session (gethash (match-string-no-properties 1) open))
                     (mark (agent-auto--mark session))
                     ((save-match-data (ignore-errors (org-back-to-heading t)))))
           (puthash (cons base (point)) mark tasks)
           (agent-auto--mark-heading mark)
           (outline-next-heading)))))))

(defun agent-auto--mark (session)
  "Return the mark of the open session in buffer SESSION, or nil for none.
It is `agent-auto-waiting-mark' for a session waiting for input and
`agent-auto-working-mark' for any other, in the face of its state, with
a `help-echo' naming the session and the state."
  (let* ((state (agent-session-display-state session))
         (waiting (memq state '(waiting background-waiting)))
         (mark (if waiting agent-auto-waiting-mark agent-auto-working-mark)))
    (unless (member mark '(nil ""))
      (propertize
       mark
       'face (agent--session-state-face state)
       'help-echo (format "Session %s: %s" (buffer-name session)
                          (pcase state
                            ('waiting "waiting for input")
                            ('background-waiting
                             "waiting for input, with background work")
                            ('busy "working")
                            (_ "state not known yet")))))))

(defun agent-auto--mark-heading (mark)
  "Show MARK on the heading at point: after its TODO keyword, or before its text."
  (let ((case-fold-search nil))
    (when (looking-at org-complex-heading-regexp)
      (if (match-beginning 2)
          (agent-auto--put-mark (match-beginning 2) (match-end 2)
                                'after-string (concat " " mark))
        (let ((start (min (1+ (match-end 1)) (line-end-position))))
          (agent-auto--put-mark start (min (1+ start) (line-end-position))
                                'before-string (concat mark " ")))))))

(defun agent-auto--put-mark (start end property string)
  "Show STRING at the text from START to END, as the overlay PROPERTY.
PROPERTY is `before-string' or `after-string'.  The overlay goes when
its text does."
  (let ((overlay (make-overlay start end nil t)))
    (overlay-put overlay 'agent-auto-mark t)
    (overlay-put overlay property string)
    (overlay-put overlay 'evaporate t)))

(defun agent-auto--mark-agenda-buffer (tasks)
  "Mark the lines of the current agenda buffer whose tasks are in TASKS.
TASKS is the table `agent-auto--mark-org-buffer' fills.  The mark goes
just before the task's title.  The state of the buffer's text is
remembered, for `agent-auto--agenda-stale-p'."
  (setq agent-auto--marked-tick (buffer-chars-modified-tick))
  (save-excursion
    (save-restriction
      (widen)
      (remove-overlays (point-min) (point-max) 'agent-auto-mark t)
      (unless (hash-table-empty-p tasks)
        (goto-char (point-min))
        (while (not (eobp))
          (when-let* ((marker (get-text-property (point) 'org-hd-marker))
                      (buffer (marker-buffer marker))
                      (mark (gethash (cons buffer (marker-position marker))
                                     tasks))
                      (start (agent-auto--agenda-title-start marker))
                      ((< start (line-end-position))))
            (agent-auto--put-mark start (1+ start)
                                  'before-string (concat mark " ")))
          (forward-line 1))))))

(defun agent-auto--agenda-title-start (marker)
  "Return where the title of the task on the current agenda line starts.
MARKER is at the task's heading.  The title starts after the line's
prefix, the task's TODO keyword and its priority cookie.  The agenda
marks where the heading's text starts with the text property
`org-heading'.  The keyword is the one the line's `todo-state' property
names, or the one the heading has now: a line Org wrote again in place,
as when the task's state is changed from the agenda, shows the heading's
keyword and keeps the property of the line it replaced."
  (save-excursion
    (let ((end (line-end-position))
          (keywords (delq nil (list (get-text-property (point) 'todo-state)
                                    (agent-auto--heading-keyword marker))))
          (case-fold-search nil))
      (goto-char (or (text-property-any (point) end 'org-heading t)
                     (progn (back-to-indentation) (point))))
      (when (seq-some (lambda (keyword)
                        (looking-at (concat "\\.*" (regexp-quote keyword)
                                            "[ \t]+")))
                      keywords)
        (goto-char (match-end 0)))
      (when (looking-at "\\[#[A-Z0-9]+\\][ \t]+")
        (goto-char (match-end 0)))
      (min (point) end))))

(defun agent-auto--heading-keyword (marker)
  "Return the TODO keyword of the heading at MARKER, or nil when it has none."
  (with-current-buffer (marker-buffer marker)
    (org-with-wide-buffer
     (goto-char marker)
     (org-get-todo-state))))

(defun agent-auto--remove-marks ()
  "Remove every mark, from the Org buffers and the agenda buffers."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p '(org-mode org-agenda-mode))
        (save-restriction
          (widen)
          (remove-overlays (point-min) (point-max) 'agent-auto-mark t))))))

;;;; Results

;;;###autoload
(defun agent-auto-task-report ()
  "Return, as short plain text, what the task at point waits on, or nil.
That is what the task's session last reported, its result in
`agent-auto-result-property', on a line \"Session reported: RESULT\",
and the questions of a decision on the task that is still open, on a
line \"Decision awaiting you: QUESTION\", or under \"Decisions awaiting
you:\" one to a line when there are several.  Nil when the task has
neither.  Point is on the task's heading, in its buffer or an indirect
buffer of it, and nothing is changed.  This is for a program that shows
a task, as a function of its hook asking what to show above it."
  (let* ((result (org-entry-get nil agent-auto-result-property))
         (questions (agent-auto--open-questions (agent-decision-read)))
         (lines (append
                 (unless (or (null result) (string-blank-p result))
                   (list (concat "Session reported: " (string-trim result))))
                 (agent-auto--questions-lines questions))))
    (when lines
      (string-join lines "\n"))))

(defun agent-auto--open-questions (record)
  "Return the questions of decision RECORD while it is open, else nil."
  (when (and record (equal (agent-decision-state record) "open"))
    (delq nil (mapcar (lambda (item)
                        (let ((question (and (consp item)
                                             (agent-decision-get
                                              item 'question))))
                          (when (and (stringp question)
                                     (not (string-blank-p question)))
                            (agent-auto--one-line question))))
                      (agent-decision-items record)))))

(defun agent-auto--questions-lines (questions)
  "Return the lines showing QUESTIONS, a list of strings, as awaiting the user."
  (cond ((null questions) nil)
        ((null (cdr questions))
         (list (concat "Decision awaiting you: " (car questions))))
        (t (cons "Decisions awaiting you:"
                 (mapcar (lambda (question) (concat "- " question))
                         questions)))))

(defun agent-auto--conclude (link kind text &optional only-ready)
  "Write the result KIND with TEXT on the task of LINK.
KIND is `review', `blocked' or `stuck'.  With ONLY-READY non-nil the
result is written only on a task that still carries the ready tag;
otherwise on any task `agent-auto--write-result' does not leave alone.
A result that cannot be written yet, because the task's buffer has
unsaved edits, is kept and written once the buffer is saved; it replaces
an earlier one still waiting for the same task."
  (setq agent-auto--pending
        (append (seq-remove (lambda (entry) (eq (car entry) link))
                            agent-auto--pending)
                (list (list link kind text only-ready))))
  (agent-auto--flush-pending))

(defun agent-auto--flush-pending ()
  "Write the results that can now be written."
  (setq agent-auto--pending
        (seq-filter (pcase-lambda (`(,link ,kind ,text ,only-ready))
                      (eq (agent-auto--edit-task
                           link (lambda ()
                                  (agent-auto--write-result
                                   kind text only-ready)))
                          'deferred))
                    agent-auto--pending)))

(defun agent-auto--write-result (kind text only-ready)
  "Give the task at point the tag of result KIND and the result TEXT.
The task is the one that records the session, whether the timer started
it or the user did.  The tag replaces whichever of the ready and result
tags the task carries, and a task that carries none of them and has no
result yet, as one sent to a session by hand, gets it too.  A task that
has a result and none of the tags is left alone, so a tag the user
removed is never added back, and so is a task that is closed.  A result
that a close of the session left without a tag is no such case, and the
task gets the tag; see `agent-auto--untagged-result-p'.  With ONLY-READY
non-nil the task must carry the ready tag."
  (let ((tags (org-get-tags nil t))
        (result (org-entry-get nil agent-auto-result-property))
        (lifecycle (list agent-auto-ready-tag agent-auto-review-tag
                         agent-auto-blocked-tag agent-auto-stuck-tag)))
    (when (and (org-entry-is-todo-p)
               (if only-ready
                   (member agent-auto-ready-tag tags)
                 (or (seq-intersection tags lifecycle)
                     (not result)
                     (agent-auto--untagged-result-p result))))
      (let ((new (append (seq-difference tags lifecycle)
                         (list (agent-auto--tag kind)))))
        (unless (equal new tags)
          (agent-auto--set-tags new)))
      (unless (equal result text)
        (org-entry-put nil agent-auto-result-property text))
      (agent-auto--log "%s: %s" (agent-auto--tag kind) text))))

(defconst agent-auto--untagged-result-regexp
  (rx string-start
      (or (seq "Handover, " (or "interrupted" "waiting on " "deferred until "))
          "Closed without a handover"))
  "Regexp matching a result that a close left on a task without a tag.
Those are the results of `agent-auto--handover-result' for a session
that closed interrupted, waiting on someone or deferred, and of
`agent-auto--close-result'.")

(defun agent-auto--untagged-result-p (result)
  "Return non-nil when RESULT is one that a close left without a tag.
A task that has a result and no result tag is otherwise one whose tag
the user removed, which is left alone.  After such a close the task has
no tag because none was given, and it hears from its session again once
the session is resumed."
  (string-match-p agent-auto--untagged-result-regexp result))

(defun agent-auto--tag (kind)
  "Return the Org tag of result KIND."
  (pcase kind
    ('review agent-auto-review-tag)
    ('blocked agent-auto-blocked-tag)
    ('stuck agent-auto-stuck-tag)))

;;;; Handover

(defconst agent-auto--handover-states
  '("finished" "needs-user" "waiting-on-someone" "deferred" "interrupted")
  "The states a session can name in its handover.")

(defun agent-auto--handover-step (buffer)
  "Return the step that asks session BUFFER for its handover, or nil.
For `agent-before-exit-step-functions': a session linked to an open task
is asked, before the skills of its exit chain run, to write where the
task stands to a file.  A session linked to no task, or to one that is
closed or gone, is not asked."
  (when (buffer-local-value 'agent-auto--link buffer)
    (agent-auto--sync-session buffer)
    (when-let* ((link (buffer-local-value 'agent-auto--link buffer))
                (task (agent-auto--task-at-close link)))
      (let ((file (agent-auto--answer-file buffer))
            (decision-file (agent-auto--new-decision-file)))
        (agent-auto--forget-decision-file buffer)
        (with-current-buffer buffer
          (setq agent-auto--decision-file decision-file))
        (list :name "handover"
              :prompt (agent-auto--handover-prompt file
                                                   (plist-get task :title)
                                                   decision-file)
              :done-p (lambda (_buffer) (file-exists-p file))
              :finish #'agent-auto--handover-finish)))))

(defun agent-auto--handover-prompt (file title &optional decision-file)
  "Return the prompt asking a session to write its handover to FILE.
TITLE is the heading of the session's task.  The prompt is
`agent-auto-handover-prompt', then `agent-auto-wait-instructions', then
`agent-auto-decision-instructions' naming DECISION-FILE, when it is
given, on one line when none has a line break: a prompt of one line is
the one a terminal takes most reliably."
  (concat (format-spec agent-auto-handover-prompt
                       `((?f . ,file) (?t . ,title))
                       'ignore)
          (unless (member agent-auto-wait-instructions '(nil ""))
            (concat "  " agent-auto-wait-instructions))
          (when-let* ((instructions (agent-auto--decision-instructions
                                     decision-file)))
            (concat "  " instructions))))

(defun agent-auto--answer-file (buffer)
  "Return a new file for session BUFFER to write its handover to.
It is in a private directory of its own, where temporary files go: a
session can write there whatever its project, and what it writes is
copied into a receipt when its turn ends.  A file BUFFER was given
before, by an exit that was abandoned, is deleted."
  (agent-auto--forget-answer buffer)
  (let ((directory (make-temp-file "agent-handover-" t)))
    (set-file-modes directory #o700)
    (with-current-buffer buffer
      (setq agent-auto--handover-answer
            (expand-file-name "handover.json" directory)))))

(defun agent-auto--forget-answer (buffer)
  "Delete the file session BUFFER was asked to write its handover to."
  (when-let* ((file (buffer-local-value 'agent-auto--handover-answer buffer))
              (directory (file-name-directory file)))
    (when (file-directory-p directory)
      (delete-directory directory t))
    (with-current-buffer buffer
      (setq agent-auto--handover-answer nil))))

(defun agent-auto--handover-finish (buffer)
  "Keep what session BUFFER wrote as its handover, for its task.
This is the `:finish' function of the step `agent-auto--handover-step'
gives.  A session that wrote nothing, or nothing that can be read,
leaves a receipt saying so, which adds no note to the task and only
replaces its result, and its exit goes on.  A session that was asked for
no handover, or whose handover has been kept, leaves nothing."
  (when-let* ((file (buffer-local-value 'agent-auto--handover-answer buffer)))
    (let ((answer (agent-auto--read-answer file)))
      (agent-auto--forget-answer buffer)
      (agent-auto--record-handover buffer answer)
      (if (equal (plist-get answer :state) "needs-user")
          (agent-auto--take-decision buffer)
        (agent-auto--forget-decision-file buffer)))))

(defun agent-auto--close-without-handover (buffer)
  "Leave a receipt for session BUFFER, which is being killed, if it has none.
A session closed with `agent-exit' has left its handover by now.  One
that is killed in any other way, as by `agent-exit-without-skills' or
when its process ends, closes without one, and its task's result says
so; no note is added to the task's log, since that is a common way to
close a session and every note may be passed on to other people.  What
the session wrote before it was killed is kept all the same.  A session
linked to no task leaves nothing, and neither does one killed for
another to take its place; see `agent-session-being-replaced'."
  (let ((file (buffer-local-value 'agent-auto--handover-answer buffer)))
    (when (and (buffer-local-value 'agent-auto--link buffer)
               (not (buffer-local-value 'agent-auto--handed-over buffer))
               (not agent-session-being-replaced))
      (agent-auto--record-handover
       buffer (if (and file (file-exists-p file))
                  (agent-auto--read-answer file)
                (list :state "none" :reason "its buffer was killed"))))
    (agent-auto--forget-answer buffer)))

(defun agent-auto--read-answer (file)
  "Return the handover a session wrote to FILE, as a plist.
The plist has `:state', one of `agent-auto--handover-states', and those
of `:summary', `:next', `:question', `:who', `:what', `:wait' and
`:date' that the session gave, each a string on one line.  A FILE that
is missing, is no JSON object, names no such state, or names `deferred'
without a valid `date' gives the state \"none\", with `:reason' saying
which; nothing of what it held is repeated."
  (if (not (and file (file-readable-p file)))
      (list :state "none" :reason "it wrote no receipt")
    (let ((data (condition-case nil
                    (with-temp-buffer
                      (let ((coding-system-for-read 'utf-8))
                        (insert-file-contents file))
                      (json-parse-buffer :object-type 'plist
                                         :null-object nil
                                         :false-object nil))
                  (error 'invalid))))
      (cond
       ((eq data 'invalid)
        (list :state "none" :reason "its receipt is not valid JSON"))
       ((not (and (listp data)
                  (member (plist-get data :state) agent-auto--handover-states)))
        (list :state "none" :reason "its receipt names no known state"))
       ((and (equal (plist-get data :state) "deferred")
             (not (agent-auto--valid-date-p (plist-get data :date))))
        (list :state "none" :reason "its receipt names no valid date"))
       (t (agent-auto--answer-fields data))))))

(defun agent-auto--valid-date-p (date)
  "Return non-nil when DATE is a string naming a real day as YYYY-MM-DD."
  (and (stringp date)
       (string-match
        "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'" date)
       (let ((year (string-to-number (match-string 1 date)))
             (month (string-to-number (match-string 2 date)))
             (day (string-to-number (match-string 3 date))))
         (equal (format-time-string
                 "%F" (encode-time (list 0 0 12 day month year nil -1 nil)))
                date))))

(defun agent-auto--answer-fields (data)
  "Return the fields of a handover in DATA, a plist read from JSON."
  (let ((answer (list :state (plist-get data :state))))
    (dolist (field '(:summary :next :question :who :what :wait :date) answer)
      (when-let* ((text (agent-auto--field-text (plist-get data field))))
        (setq answer (plist-put answer field text))))))

(defun agent-auto--field-text (value)
  "Return VALUE, a field of a handover, as text on one line, or nil when empty."
  (when value
    (let ((text (string-trim
                 (replace-regexp-in-string
                  "[ \t\n\r]+" " "
                  (if (stringp value) value (format "%s" value))))))
      (unless (string-empty-p text)
        text))))

(defun agent-auto--record-handover (buffer answer)
  "Make ANSWER the receipt of this close of session BUFFER, and write it.
ANSWER is as `agent-auto--read-answer' returns it.  The receipt is a
plist that adds what finds the task and what tells whether it is still
as the session left it: `:id', the receipt's own; `:created', the time;
`:file', the task's file; `:session', the session the task records;
`:title', its heading; `:org-id', its Org ID, when it has one;
`:result', its result; and `:keyword', its TODO keyword.  The receipt of
a session that is closing itself also has what its last turn reported;
see `agent-auto--reported'.  It is written
to a file of its own and then on the task, as soon as the task's buffer
has no unsaved edits.  A session whose task is closed or gone leaves no
receipt.  A handover replaces the result of the session's last turn, so
one still waiting to be written is dropped.  A close without a handover
keeps that result, and takes what still waits to be written on the task
for the result the task had, since it will have been written by the time
the receipt is; see `agent-auto--waiting-result'."
  (with-current-buffer buffer
    (setq agent-auto--handed-over (plist-get answer :state)
          agent-auto--back nil))
  (agent-auto--decision-closed buffer (plist-get answer :state))
  (when-let* ((link (buffer-local-value 'agent-auto--link buffer))
              (task (agent-auto--task-at-close link)))
    (let ((receipt (append (list :id (agent-auto--handover-id)
                                 :created (float-time)
                                 :file (agent-auto-link-file link)
                                 :session (agent-auto-link-recorded link))
                           task answer (agent-auto--reported buffer))))
      (if (agent-auto--handover-p receipt)
          (agent-auto--drop-pending link)
        (when-let* ((waiting (agent-auto--waiting-result link)))
          (plist-put receipt :result waiting)))
      (agent-auto--save-handover receipt)
      (setq agent-auto--handovers
            (append agent-auto--handovers (list receipt)))
      (agent-auto--schedule-flush)
      receipt)))

(defun agent-auto--reported (buffer)
  "Return what session BUFFER reported when it began to close itself, or nil.
The result is a plist of `:reported-kind', \"review\" or \"blocked\",
and `:reported', the text of the result.  A session that is closing
itself was closed because its turn ended with that result, which is why
the user hears of it: its handover must not lose the question it asked,
or what is still to be verified and when.  Nil for a session the user is
closing."
  (when-let* ((closing (buffer-local-value 'agent-auto--closing buffer)))
    (list :reported-kind (symbol-name (car closing))
          :reported (cdr closing))))

(defun agent-auto--task-at-close (link)
  "Return what the open task of LINK is like now, or nil.
The result is a plist of `:title', the task's heading, `:keyword', its
TODO keyword, and of `:org-id' and `:result' when the task has them.
Nil when the task is closed or cannot be found.  The task is read, never
changed, so its buffer may have unsaved edits."
  (when-let* ((org (agent-auto--org-buffer (agent-auto-link-file link))))
    (with-current-buffer org
      (org-with-wide-buffer
       (when (and (agent-auto--goto-recorded (agent-auto-link-recorded link))
                  (org-entry-is-todo-p))
         (agent-auto--without-nil
          (list :title (substring-no-properties (org-get-heading t t t t))
                :keyword (substring-no-properties (org-get-todo-state))
                :org-id (org-entry-get nil "ID")
                :result (org-entry-get nil agent-auto-result-property))))))))

(defun agent-auto--without-nil (plist)
  "Return PLIST without the keys whose value is nil."
  (let (result)
    (while plist
      (when (cadr plist)
        (setq result (plist-put result (car plist) (cadr plist))))
      (setq plist (cddr plist)))
    result))

(defun agent-auto--handover-id ()
  "Return an id for a new receipt, which sorts after every one made before.
It is the time, to the microsecond, and four random digits."
  (let (id)
    (while (not (and id (or (null agent-auto--last-handover-id)
                            (string> id agent-auto--last-handover-id))))
      (setq id (format "%s-%04x" (format-time-string "%Y%m%dT%H%M%S%6N")
                       (random #x10000))))
    (setq agent-auto--last-handover-id id)))

(defun agent-auto--handover-p (receipt)
  "Return non-nil when RECEIPT carries a handover.
The receipt of a session that closed without one has the state \"none\"."
  (not (equal (plist-get receipt :state) "none")))

(defun agent-auto--drop-pending (link)
  "Forget the results still waiting to be written on the task of LINK."
  (setq agent-auto--pending
        (seq-remove (lambda (entry) (agent-auto--same-link-p (car entry) link))
                    agent-auto--pending)))

(defun agent-auto--waiting-result (link)
  "Return the result that still waits to be written on the task of LINK, or nil.
That is the result of the last handover whose receipt waits for the
task, else that of the session's last turn."
  (if-let* ((receipt (seq-find
                      (lambda (receipt)
                        (and (agent-auto--handover-p receipt)
                             (agent-auto--same-file-p
                              (plist-get receipt :file)
                              (agent-auto-link-file link))
                             (equal (agent-auto--handover-target receipt)
                                    (agent-auto-link-recorded link))))
                      (reverse agent-auto--handovers))))
      (agent-auto--handover-result receipt)
    (nth 2 (seq-find (lambda (entry)
                       (agent-auto--same-link-p (car entry) link))
                     agent-auto--pending))))

(defun agent-auto--same-link-p (link other)
  "Return non-nil when LINK and OTHER are links of the same task."
  (and (agent-auto--same-file-p (agent-auto-link-file link)
                                (agent-auto-link-file other))
       (equal (agent-auto-link-recorded link)
              (agent-auto-link-recorded other))))

;;;;; Receipts

(defun agent-auto--handover-file (receipt)
  "Return the file that holds RECEIPT."
  (expand-file-name (concat (plist-get receipt :id) ".json")
                    agent-auto-handover-directory))

(defun agent-auto--save-handover (receipt)
  "Write RECEIPT to its file, replacing what the file held."
  (let* ((file (agent-auto--handover-file receipt))
         (temporary (concat file ".tmp"))
         (coding-system-for-write 'binary))
    (make-directory (file-name-directory file) t)
    (write-region (json-serialize (agent-auto--without-nil receipt))
                  nil temporary nil 'silent)
    (rename-file temporary file t)))

(defun agent-auto--update-handover (receipt key value)
  "Set KEY to VALUE in RECEIPT, in memory and in its file."
  (plist-put receipt key value)
  (agent-auto--save-handover receipt))

(defun agent-auto--load-handovers ()
  "Read the receipts on disk into `agent-auto--handovers', the oldest first.
This is how a handover that Emacs quit before writing is written at its
next start.  A file that holds no receipt is reported and left alone."
  (setq agent-auto--handovers
        (and (file-directory-p agent-auto-handover-directory)
             (delq nil (mapcar #'agent-auto--read-handover
                               (directory-files agent-auto-handover-directory
                                                t "\\.json\\'"))))))

(defun agent-auto--read-handover (file)
  "Return the receipt FILE holds, or nil, with a message, when it holds none."
  (let ((receipt (condition-case nil
                     (with-temp-buffer
                       (let ((coding-system-for-read 'utf-8))
                         (insert-file-contents file))
                       (json-parse-buffer :object-type 'plist
                                          :null-object nil
                                          :false-object nil))
                   (error nil))))
    (if (and (listp receipt)
             (seq-every-p (lambda (key) (stringp (plist-get receipt key)))
                          '(:id :file :session :state)))
        receipt
      (message "agent-auto: %s holds no handover receipt"
               (abbreviate-file-name file))
      (agent-auto--item-failed "%s holds no handover receipt"
                               (abbreviate-file-name file))
      nil)))

(defun agent-auto--discard-handover (receipt)
  "Forget RECEIPT, which has been written on its task, and delete its file."
  (setq agent-auto--handovers (delq receipt agent-auto--handovers))
  (let ((file (agent-auto--handover-file receipt)))
    (when (file-exists-p file)
      (delete-file file))))

(defun agent-auto--handover-target (receipt)
  "Return the session the task of RECEIPT records now, as far as is known.
That is the session it recorded at the close, unless the task was since
given another; see `agent-auto--retarget-handovers'."
  (or (plist-get receipt :found-as) (plist-get receipt :session)))

(defun agent-auto--retarget-handovers (file old new)
  "Let the receipts of the task in FILE that recorded session OLD find it as NEW.
A task whose recorded session changes while a receipt waits for it would
otherwise be lost to that receipt, unless it has an Org ID."
  (dolist (receipt agent-auto--handovers)
    (when (and (agent-auto--same-file-p (plist-get receipt :file) file)
               (equal (agent-auto--handover-target receipt) old))
      (agent-auto--update-handover receipt :found-as new))))

;;;;; Writing a receipt on its task

(defun agent-auto--schedule-flush ()
  "Arrange for what waits to be written on tasks to be written.
The work is done once, from a timer, however often it is asked for
before then.  A timer that was cancelled is replaced."
  (unless (and (timerp agent-auto--flush-timer)
               (memq agent-auto--flush-timer timer-list))
    (setq agent-auto--flush-timer
          (run-with-timer 0 nil #'agent-auto--run-flush))))

(defun agent-auto--run-flush ()
  "Write what waits, from the timer `agent-auto--schedule-flush' set."
  (setq agent-auto--flush-timer nil)
  (agent-auto--guard "writing on tasks"
    (agent-auto--flush)))

(defun agent-auto--flush ()
  "Write on the tasks everything that waits and can now be written.
Results go first: a receipt takes a result written since its session
closed as a sign that the task has moved on."
  (agent-auto--flush-pending)
  (agent-auto--flush-handovers)
  (agent-auto--flush-returning))

(defun agent-auto--after-save ()
  "Write what waited for the current buffer to be saved.
For `after-save-hook'.  The writing saves the buffer again, so it is
done from a timer and not from inside this save."
  (when (and (or agent-auto--pending agent-auto--handovers
                 agent-auto--returning)
             (derived-mode-p 'org-mode))
    (agent-auto--schedule-flush)))

(defun agent-auto--flush-handovers ()
  "Write on their tasks the receipts that can now be written, the oldest first.
A receipt is deleted once it is written and its task's buffer is saved.
A handover whose task cannot be found is kept, and reported once; the
receipt of a close without a handover has nothing to keep, and goes."
  (dolist (receipt (copy-sequence agent-auto--handovers))
    (pcase (agent-auto--apply-handover receipt)
      ('done (agent-auto--discard-handover receipt))
      ('missing (if (agent-auto--handover-p receipt)
                    (agent-auto--report-lost-handover receipt)
                  (agent-auto--discard-handover receipt))))))

(defun agent-auto--apply-handover (receipt)
  "Write RECEIPT on its task; return `done', `deferred' or `missing'.
The values are those of `agent-auto--edit-task'.  A task whose buffer
could not be saved after the edit is `deferred': the receipt is kept
until the buffer is saved, and is then found written."
  (let* ((file (plist-get receipt :file))
         (result (agent-auto--edit-at
                  file
                  (lambda () (agent-auto--goto-handover-task receipt))
                  (lambda () (agent-auto--write-receipt receipt)))))
    (if (and (eq result 'done)
             (when-let* ((buffer (find-buffer-visiting file)))
               (buffer-modified-p buffer)))
        'deferred
      result)))

(defun agent-auto--goto-handover-task (receipt)
  "Move to the heading of the task of RECEIPT; return non-nil when found.
The task is the one that has the Org ID the receipt names, when it names
one, and otherwise the one that records the receipt's session."
  (if-let* ((id (plist-get receipt :org-id)))
      (agent-auto--goto-property "ID" id)
    (agent-auto--goto-recorded (agent-auto--handover-target receipt))))

(defun agent-auto--report-lost-handover (receipt)
  "Say, once, that the task of RECEIPT cannot be found; the receipt is kept."
  (unless (plist-get receipt :reported)
    (message "agent-auto: no task “%s” for a handover in %s; its receipt is kept in %s"
             (or (plist-get receipt :title) "")
             (abbreviate-file-name (plist-get receipt :file))
             (abbreviate-file-name (agent-auto--handover-file receipt)))
    (agent-auto--item-failed "no task “%s” for a handover in %s; its receipt is kept in %s"
                             (or (plist-get receipt :title) "")
                             (abbreviate-file-name (plist-get receipt :file))
                             (abbreviate-file-name (agent-auto--handover-file receipt)))
    (agent-auto--update-handover receipt :reported t)))

(defun agent-auto--write-receipt (receipt)
  "Write RECEIPT on the task at point.
A handover leaves a note, a result, a tag and, for one state, a keyword;
see `agent-auto--write-handover'.  A close without a handover leaves a
result and nothing else; see `agent-auto--write-close'."
  (if (agent-auto--handover-p receipt)
      (agent-auto--write-handover receipt)
    (agent-auto--write-close receipt)))

(defun agent-auto--write-handover (receipt)
  "Write the handover RECEIPT carries on the task at point, unless it is there.
The task records the id of the last handover written on it, in
`agent-auto-handover-property', so a receipt whose file outlived the
writing, as when Emacs was killed in between, is not written twice.
The dated note is history, and is always added.  The result, the tag
and the keyword say where the task stands now, and are written only
when `agent-auto--receipt-current-p' holds."
  (let ((id (plist-get receipt :id))
        (last (org-entry-get nil agent-auto-handover-property)))
    (unless (equal last id)
      (let ((current (agent-auto--receipt-current-p receipt last)))
        (agent-auto--add-note (agent-auto--handover-note receipt)
                              (plist-get receipt :created))
        (when current
          (agent-auto--write-handover-result receipt))
        (unless (and last (string> last id))
          (org-entry-put nil agent-auto-handover-property id))
        (agent-auto--log "handover %s: %s" id (plist-get receipt :state))))))

(defun agent-auto--write-close (receipt)
  "Say in the result of the task at point that its session left no handover.
RECEIPT is that of a session that closed without one.  The result is
replaced only when `agent-auto--receipt-current-p' holds, as that of a
handover is.  Nothing else is written: no note, since such a close is
common and a note may be passed on to other people, and no tag, keyword
or id.  A receipt written a second time finds the result changed, and
writes nothing."
  (when (agent-auto--receipt-current-p
         receipt (org-entry-get nil agent-auto-handover-property))
    (org-entry-put nil agent-auto-result-property
                   (agent-auto--close-result receipt))
    (agent-auto--log "closed without a handover: %s"
                     (plist-get receipt :reason))))

(defun agent-auto--close-result (receipt)
  "Return the one-line result of RECEIPT, a close without a handover.
It says that the session closed without one, and why, and keeps what the
task's result said before: \"Closed without a handover (REASON); before
that: RESULT\".  A result that already told of such a close is not
nested: what came before that close is what is kept."
  (let ((before (agent-auto--result-before-close (plist-get receipt :result))))
    (agent-auto--one-line
     (concat (format "Closed without a handover (%s)"
                     (or (plist-get receipt :reason) "it left none"))
             (and before (concat "; before that: " before))))))

(defun agent-auto--result-before-close (result)
  "Return what RESULT said before a close without a handover, or nil.
RESULT is a task's result, or nil.  One that `agent-auto--close-result'
made gives the result it kept, and any other is returned as it is."
  (cond ((null result) nil)
        ((string-match
          "\\`Closed without a handover[^;]*\\(?:; before that: \\(.*\\)\\)?\\'"
          result)
         (match-string 1 result))
        (t result)))

(defun agent-auto--receipt-current-p (receipt last)
  "Return non-nil when RECEIPT still says where the task at point stands.
A receipt written late must not undo what happened since its session
closed.  It is current when the task is open; it still records the
session it recorded then; no later handover has been written on it, LAST
being the id of the last one; no later receipt that replaces it waits to
be, as `agent-auto--superseded-p' tells; and the task's result is the
one it had then."
  (and (org-entry-is-todo-p)
       (equal (org-entry-get nil agent-auto-session-property)
              (plist-get receipt :session))
       (not (and last (string> last (plist-get receipt :id))))
       (not (agent-auto--superseded-p receipt))
       (equal (org-entry-get nil agent-auto-result-property)
              (plist-get receipt :result))))

(defun agent-auto--superseded-p (receipt)
  "Return non-nil when a later receipt waiting for the same task replaces RECEIPT.
A handover gives way to a later handover only: a later close without one
adds to what it says.  A close without a handover gives way to any later
receipt."
  (seq-some (lambda (other)
              (and (string> (plist-get other :id) (plist-get receipt :id))
                   (or (agent-auto--handover-p other)
                       (not (agent-auto--handover-p receipt)))
                   (agent-auto--same-file-p (plist-get other :file)
                                            (plist-get receipt :file))
                   (if (plist-get receipt :org-id)
                       (equal (plist-get other :org-id)
                              (plist-get receipt :org-id))
                     (equal (agent-auto--handover-target other)
                            (agent-auto--handover-target receipt)))))
            agent-auto--handovers))

(defun agent-auto--write-handover-result (receipt)
  "Give the task at point the result and the tag of RECEIPT.
The tag is the one `agent-auto--handover-tags' gives.  Whichever of the
ready and result tags the task carried goes.  A session that closed
waiting on someone also sets the task waiting, and one that closed
deferred schedules it; see `agent-auto--set-waiting' and
`agent-auto--set-scheduled'."
  (let* ((tags (org-get-tags nil t))
         (lifecycle (list agent-auto-ready-tag agent-auto-review-tag
                          agent-auto-blocked-tag agent-auto-stuck-tag))
         (new (append (seq-difference tags lifecycle)
                      (agent-auto--handover-tags receipt))))
    (unless (equal new tags)
      (agent-auto--set-tags new))
    (org-entry-put nil agent-auto-result-property
                   (agent-auto--handover-result receipt))
    (pcase (plist-get receipt :state)
      ("waiting-on-someone" (agent-auto--set-waiting receipt))
      ("deferred" (agent-auto--set-scheduled receipt)))))

(defun agent-auto--handover-tags (receipt)
  "Return the result tag RECEIPT gives its task, in a list, or nil for none.
A session that closed finished gives the review tag, and one that needs
the user the blocked tag; the other three states give none.  A session
that closed itself gives the tag of what its last turn reported instead,
whatever state its handover names: that result is why it was closed."
  (pcase (or (plist-get receipt :reported-kind) (plist-get receipt :state))
    ((or "review" "finished") (list agent-auto-review-tag))
    ((or "blocked" "needs-user") (list agent-auto-blocked-tag))))

(defun agent-auto--handover-title (receipt)
  "Return in a few words how the session of RECEIPT closed."
  (pcase (plist-get receipt :state)
    ("finished" "finished")
    ("needs-user" "needs a decision")
    ("waiting-on-someone"
     (format "waiting on %s" (or (plist-get receipt :who) "someone")))
    ("deferred" (format "deferred until %s" (plist-get receipt :date)))
    (_ "interrupted")))

(defun agent-auto--handover-result (receipt)
  "Return the one-line result RECEIPT gives its task.
It starts with \"Handover, \" and how the session closed, which tells
it from the result of a turn; see `agent-auto--untagged-result-p'.  The
question the session asks, what it did and the next step follow.  For a
session that closed itself, what its last turn reported comes first, so
that the question it asked, or what is still to be verified and when,
outlasts the handover; a question the handover asks after one the turn
asked is left to the note."
  (let* ((next (plist-get receipt :next))
         (reported (plist-get receipt :reported))
         (asked (and reported
                     (equal (plist-get receipt :reported-kind) "blocked")))
         (parts (delq nil
                      (list (agent-auto--sentence reported)
                            (and (not asked)
                                 (agent-auto--sentence
                                  (plist-get receipt :question)))
                            (agent-auto--sentence (plist-get receipt :summary))
                            (and next (concat "Next: " next))))))
    (agent-auto--one-line
     (concat "Handover, " (agent-auto--handover-title receipt)
             (and parts (concat ": " (string-join parts " ")))))))

(defun agent-auto--sentence (text)
  "Return TEXT ending as a sentence does, or nil when TEXT is nil."
  (and text
       (if (string-match-p "[.!?…]\\'" text) text (concat text "."))))

(defun agent-auto--handover-note (receipt)
  "Return the lines of the note the handover of RECEIPT leaves in a task's log.
They give how the session closed, what it did, the next step and every
other field the handover gave, each in full.  For a session that closed
itself, the second line gives what its last turn reported."
  (cons (format "Session closed: %s."
                (pcase (plist-get receipt :state)
                  ("waiting-on-someone" "waiting on someone")
                  (_ (agent-auto--handover-title receipt))))
        (delq nil
              (cons (agent-auto--reported-line receipt)
                    (mapcar (pcase-lambda (`(,label . ,field))
                              (when-let* ((text (plist-get receipt field)))
                                (format "%s: %s" label text)))
                            '(("Done" . :summary)
                              ("Next" . :next)
                              ("Question" . :question)
                              ("Waiting on" . :who)
                              ("Waiting for" . :what)))))))

(defun agent-auto--reported-line (receipt)
  "Return the line of a note that says what the session of RECEIPT reported.
Nil for a session the user closed, which keeps no such report."
  (when-let* ((reported (plist-get receipt :reported)))
    (format "Reported: %s%s"
            (if (equal (plist-get receipt :reported-kind) "blocked")
                "waiting on you: "
              "")
            reported)))

;;;;; Deferred to a date

(defun agent-auto--set-scheduled (receipt)
  "Schedule the task at point for the date RECEIPT names, keeping its keyword.
A task that cannot go on until a date, as against one that waits on a
person, keeps its TODO keyword and gets that date as its SCHEDULED
date.  A task whose keyword changed since the session closed, or whose
session has started a turn since, is left as it is: the work on it was
resumed.  Org logs nothing of the change and echoes nothing; the
handover's note says what happened."
  (when (and (equal (org-get-todo-state) (plist-get receipt :keyword))
             (not (plist-get receipt :resumed)))
    (let ((org-log-reschedule nil)
          (org-loop-over-headlines-in-active-region nil)
          (inhibit-message t))
      (org-schedule nil (plist-get receipt :date)))))

;;;;; Waiting on someone

(defun agent-auto--set-waiting (receipt)
  "Move the task at point to the waiting keyword, as RECEIPT asks.
The keyword is `agent-auto-waiting-keyword', when the buffer's keywords
include it.  The task records the keyword it had in
`agent-auto-keyword-property' and the wait the session registered in
`agent-auto-wait-property'.  A task whose keyword changed since the
session closed keeps the keyword it has, and so does one whose session
has started a turn since: the work on it was resumed."
  (let ((keyword agent-auto-waiting-keyword)
        (current (org-get-todo-state))
        (wait (plist-get receipt :wait)))
    (when (and keyword
               (member keyword org-todo-keywords-1)
               (equal current (plist-get receipt :keyword))
               (not (plist-get receipt :resumed)))
      (unless (equal current keyword)
        (agent-auto--set-keyword keyword)
        (when (equal (org-get-todo-state) keyword)
          (org-entry-put nil agent-auto-keyword-property
                         (substring-no-properties current))))
      (when (equal (org-get-todo-state) keyword)
        (if wait
            (org-entry-put nil agent-auto-wait-property wait)
          (org-entry-delete nil agent-auto-wait-property))))))

(defun agent-auto--set-keyword (keyword)
  "Give the task at point the TODO KEYWORD, and log nothing of it.
Org would otherwise ask for a note, or add a line to the log after the
command, where a keyword is set up to be logged; the notes this file
writes say what happened."
  (let ((org-inhibit-logging t))
    (org-todo keyword)))

(defun agent-auto--mark-resumed (link)
  "Note in the receipts waiting for the task of LINK that its session works on.
Such a receipt, written later, no longer sets the task waiting."
  (dolist (receipt agent-auto--handovers)
    (when (and (agent-auto--same-file-p (plist-get receipt :file)
                                        (agent-auto-link-file link))
               (equal (agent-auto--handover-target receipt)
                      (agent-auto-link-recorded link))
               (not (plist-get receipt :resumed)))
      (agent-auto--update-handover receipt :resumed t))))

(defun agent-auto--return (link)
  "Take the task of LINK out of waiting, its session working again.
A task whose buffer has unsaved edits leaves it once the buffer is
saved."
  (unless (member link agent-auto--returning)
    (setq agent-auto--returning (append agent-auto--returning (list link))))
  (agent-auto--schedule-flush))

(defun agent-auto--flush-returning ()
  "Take out of waiting the tasks of `agent-auto--returning' that can be edited."
  (setq agent-auto--returning
        (seq-filter (lambda (link)
                      (eq (agent-auto--edit-task link #'agent-auto--leave-waiting)
                          'deferred))
                    agent-auto--returning)))

(defun agent-auto--leave-waiting (&optional over)
  "Take the task at point out of the waiting a handover set it in.
The task goes back to the keyword `agent-auto-keyword-property' records,
and that property and `agent-auto-wait-property' go.  A task that is no
longer in `agent-auto-waiting-keyword', its keyword having been changed
by hand, keeps the keyword it has.  With OVER non-nil the wait itself is
over, and a note is added to the task's log: OVER when it is a string
that is not blank, and otherwise one that says the wait is over.  A task
that records neither property is left as it is."
  (let ((previous (org-entry-get nil agent-auto-keyword-property))
        (wait (org-entry-get nil agent-auto-wait-property))
        (back nil))
    (when (or previous wait)
      (when (and previous
                 agent-auto-waiting-keyword
                 (equal (org-get-todo-state) agent-auto-waiting-keyword)
                 (member previous org-todo-keywords-1))
        (agent-auto--set-keyword previous)
        (setq back (equal (org-get-todo-state) previous)))
      (org-entry-delete nil agent-auto-keyword-property)
      (org-entry-delete nil agent-auto-wait-property)
      (when over
        (agent-auto--add-note
         (cond ((and (stringp over) (not (string-blank-p over)))
                (split-string (string-trim over) "[ \t]*\n[ \t\n]*"))
               (back (list (format "The wait is over: the task is %s again."
                                   previous)))
               (t (list "The wait is over."))))))))

(defun agent-auto--check-waits ()
  "Take out of waiting the tasks of the current buffer whose wait is over.
A task's wait is over when a function in `agent-auto-wait-over-functions'
says so of the wait the task records, and what the function answered
decides the note the task gets; see `agent-auto--leave-waiting'.  The
tasks are found by searching for `agent-auto-wait-property', and nothing
is searched while the hook has no function.  The buffer is saved when it
was changed."
  (when agent-auto-wait-over-functions
    (let ((regexp (format "^[ \t]*:%s:[ \t]+\\(.*?\\)[ \t]*$"
                          agent-auto-wait-property))
          (case-fold-search nil)
          (inhibit-message t))
      (org-with-wide-buffer
       (goto-char (point-min))
       (while (re-search-forward regexp nil t)
         (when-let* ((over (agent-auto--wait-over-p
                            (match-string-no-properties 1)))
                     ((ignore-errors (org-back-to-heading t))))
           (agent-auto--leave-waiting over))))
      (agent-todo--save))))

(defun agent-auto--wait-over-p (wait)
  "Return what `agent-auto-wait-over-functions' answer for WAIT.
That is the first non-nil value a function returns, which says that the
wait is over, or nil.  A function that signals an error is reported in
*Messages* and counts as answering nil, and the functions after it are
still asked."
  (run-hook-wrapped
   'agent-auto-wait-over-functions
   (lambda (function)
     (condition-case err
         (funcall function wait)
       (error (agent-auto--log "%s could not say whether the wait %s is over: %s"
                               function wait (error-message-string err))
              nil)))))

;;;;; Notes

(defun agent-auto--add-note (lines &optional time)
  "Add a note of LINES, dated TIME, to the log of the task at point.
LINES is a list of strings, each a line of the note, and TIME defaults
to now.  The note is written as Org writes one taken with
`org-add-note', so that whatever reads a task's notes reads this one: a
list item headed as `org-log-note-headings' says, in the drawer
`org-log-into-drawer' names for the task, which is created if need be,
or else where Org puts a task's notes."
  (save-excursion
    (org-back-to-heading t)
    (goto-char (org-log-beginning t))
    (cond ((not (bolp)) (insert "\n"))
          ((looking-at "[ \t]*\\S-") (save-excursion (insert "\n"))))
    (if-let* ((item (org-in-item-p)))
        (indent-line-to
         (let ((struct (save-excursion (goto-char item) (org-list-struct))))
           (org-list-get-ind (org-list-get-top-point struct) struct)))
      (org-indent-line))
    (insert (org-list-bullet-string "-") (agent-auto--note-heading time)
            " \\\\")
    (let ((column (org-list-item-body-column (line-beginning-position))))
      (dolist (line lines)
        (insert "\n")
        (indent-line-to column)
        (insert line)))))

(defun agent-auto--note-heading (time)
  "Return the heading of a note taken at TIME, as Org writes it."
  (let ((heading (cdr (assq 'note org-log-note-headings))))
    (org-replace-escapes
     (if (org-string-nw-p heading) heading "Note taken on %t")
     `(("%u" . ,(user-login-name))
       ("%U" . ,user-full-name)
       ("%t" . ,(format-time-string (org-time-stamp-format 'long 'inactive)
                                    time))
       ("%T" . ,(format-time-string (org-time-stamp-format 'long nil) time))
       ("%d" . ,(format-time-string (org-time-stamp-format nil 'inactive)
                                    time))
       ("%D" . ,(format-time-string (org-time-stamp-format nil nil) time))
       ("%s" . "")
       ("%S" . "")))))

;;;; Editing tasks

(defun agent-auto--edit-task (link function &optional unsaved)
  "Call FUNCTION with point on the heading of the task of LINK.
Return `done' after the call, when the buffer is saved if FUNCTION
changed it; `deferred' when the task's buffer has unsaved edits, and is
therefore left alone; and `missing' when the file or the task is gone.
With UNSAVED non-nil a buffer with unsaved edits is edited too, and
left unsaved.  The edit is made in the buffer visiting the file,
widened, without moving point or touching a window."
  (agent-auto--edit-at
   (agent-auto-link-file link)
   (lambda () (agent-auto--goto-recorded (agent-auto-link-recorded link)))
   function unsaved))

(defun agent-auto--edit-at (file goto function &optional unsaved)
  "Call FUNCTION with point on the heading GOTO finds in FILE.
GOTO is called with no arguments in the buffer visiting FILE, widened,
and moves to a heading, returning non-nil, or returns nil when the
heading is gone.  The value, and UNSAVED, are as for
`agent-auto--edit-task'."
  (let ((buffer (agent-auto--editable-buffer file unsaved)))
    (cond
     ((eq buffer 'gone) 'missing)
     ((null buffer) 'deferred)
     (t (with-current-buffer buffer
          (org-with-wide-buffer
           (if (not (funcall goto))
               'missing
             (let ((clean (not (buffer-modified-p)))
                   (inhibit-message t))
               (funcall function)
               (when clean
                 (agent-todo--save)))
             'done)))))))

(defun agent-auto--goto-recorded (value)
  "Move to the heading of the task recording session VALUE.
Return non-nil when there is one in the current buffer."
  (goto-char (point-min))
  (let ((case-fold-search nil))
    (and (re-search-forward
          (format "^[ \t]*:%s:[ \t]+%s[ \t]*$"
                  agent-auto-session-property (regexp-quote value))
          nil t)
         (ignore-errors (org-back-to-heading t)))))

(defun agent-auto--same-file-p (file other)
  "Return non-nil when FILE and OTHER name the same file."
  (or (equal file other)
      (and file other (agent-util-same-file-p file other))))

(defun agent-auto--goto-property (property value)
  "Move to the heading of the task whose PROPERTY is VALUE.
Return non-nil when there is one in the current buffer."
  (goto-char (point-min))
  (let ((case-fold-search t))
    (and (re-search-forward
          (format "^[ \t]*:%s:[ \t]+%s[ \t]*$"
                  (regexp-quote property) (regexp-quote value))
          nil t)
         (ignore-errors (org-back-to-heading t)))))

(defun agent-auto--editable-buffer (file &optional unsaved)
  "Return the buffer visiting FILE when it may be edited.
Return nil when it has unsaved edits or is read-only, and the symbol
`gone' when FILE does not exist or is no Org file.  With UNSAVED non-nil
a buffer with unsaved edits may be edited too.  A buffer without them
whose file changed on disk is reverted first, since it has no edits to
lose."
  (let ((buffer (agent-auto--org-buffer file)))
    (cond
     ((null buffer) 'gone)
     ((buffer-local-value 'buffer-read-only buffer) nil)
     ((buffer-modified-p buffer) (and unsaved buffer))
     (t (unless (verify-visited-file-modtime buffer)
          (with-current-buffer buffer
            (let ((inhibit-message t))
              (revert-buffer t t t))))
        buffer))))

(defun agent-auto--org-buffer (file)
  "Return the Org buffer visiting FILE, visiting it if need be, or nil.
Nothing is asked: a file is visited without the warning for a large one,
and without the question about file-local variables."
  (when (file-regular-p file)
    (let ((buffer (or (find-buffer-visiting file)
                      (let ((large-file-warning-threshold nil)
                            (enable-local-variables
                             (if (eq enable-local-variables t)
                                 :safe
                               enable-local-variables))
                            (inhibit-message t))
                        (find-file-noselect file t)))))
      (and (with-current-buffer buffer (derived-mode-p 'org-mode))
           buffer))))

;;;; Loading again

;; The mode's own function runs only when the mode is toggled.  Loading
;; this file again while the mode is on, as when the package is updated
;; in a running Emacs, therefore installs what this version needs.
(when agent-auto-mode
  (agent-auto--install))

(provide 'agent-auto)
;;; agent-auto.el ends here
