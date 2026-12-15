;;; agent-capture.el --- Org prompt capture for AI sessions -*- lexical-binding: t -*-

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

;; Persisted Org prompt capture for AI coding sessions.  Prompts are
;; captured into per-session Org files so they survive Emacs restarts
;; and can later be inserted into the session's CLI input with
;; `agent-insert-captured-prompt'.  A file is named after its session's
;; backend, account, directory and instance, and records the id of the
;; conversation, so the prompts of a conversation closed and later
;; resumed under another name follow it; see
;; `agent-capture-follow-session'.

;;; Code:

(require 'agent)
(require 'agent-util)

;;;; Customization

(defcustom agent-prompt-capture-directory
  (expand-file-name "agent/prompts/" user-emacs-directory)
  "Directory where session-specific prompt capture files are stored."
  :type 'directory
  :group 'agent)

(defcustom agent-prompt-capture-auto-save-delay 1
  "Idle seconds before prompt capture buffers are saved.
Set to nil to disable automatic saving of capture buffers."
  :type '(choice (const :tag "Disabled" nil) number)
  :group 'agent)

;;;; State variables

(defvar-local agent-capture--save-timer nil
  "Idle timer used to save prompt capture buffers.")

(defconst agent-capture--preview-width 100
  "Maximum width for prompt body previews in completion candidates.")

;;;; Forward declarations

(declare-function org-back-to-heading "org" (&optional invisible-ok))
(declare-function org-entry-get "org" (pom property &optional inherit literal-nil))
(declare-function org-get-heading "org" (&optional no-tags no-todo no-priority no-comment))
(declare-function org-set-property "org" (property value))
(declare-function outline-next-heading "outline" ())

(defvar org-heading-regexp)

;;;; Prompt capture

;;;###autoload
(defun agent-capture-prompt (&optional buffer)
  "Open a persisted Org capture entry for an AI session BUFFER.
When BUFFER is nil, use the current AI session buffer or prompt
for a session.  The capture file is specific to the resolved
session identity, so prompts survive Emacs restarts and can later
be retrieved with `agent-insert-captured-prompt'."
  (interactive)
  (let* ((session-buffer (agent--resolve-session-buffer buffer))
         (backend (agent--detect-backend session-buffer))
         (file (agent-capture--file backend session-buffer)))
    (agent-capture--open-file file backend session-buffer)))

;;;###autoload
(defun agent-insert-captured-prompt (&optional buffer include-inserted)
  "Insert a captured prompt into an AI session BUFFER.
Prompts are loaded from the current session's persisted Org
capture file.  The selected prompt is inserted into the CLI input
field but is not submitted.  After successful insertion, the Org
entry is removed from the capture file.

With prefix argument INCLUDE-INSERTED, include prompts that have
already been inserted."
  (interactive (list nil current-prefix-arg))
  (let* ((session-buffer (agent--resolve-session-buffer buffer))
         (backend (agent--detect-backend session-buffer))
         (struct (and backend (agent-backend backend)))
         (prompts (agent-capture--prompts
                   backend session-buffer include-inserted)))
    (unless (and struct (agent-backend-send-string struct))
      (user-error "Backend `%s' does not support prompt insertion" backend))
    (unless prompts
      (user-error "No captured prompts for this session"))
    (let ((prompt (agent-capture--select-prompt prompts)))
      (agent-send-string (plist-get prompt :text) session-buffer)
      (agent-capture--delete-prompt prompt)
      (display-buffer session-buffer))))

;;;###autoload
(defun agent-insert-all-captured-prompts (&optional buffer)
  "Insert the session's pending captured prompts into it as one message.
The prompts go into session BUFFER's input field as a numbered list, not
submitted, so they can be reviewed first; their Org entries are then
removed from the capture file.  BUFFER defaults to the current session,
or is prompted for.  Called from a capture file with an active region,
insert only the prompts whose headings the region covers, into that
file's session, and switch to it."
  (interactive)
  (let* ((selected (agent-capture--selected-prompts))
         (session-buffer
          (if selected
              (agent-capture--file-session buffer-file-name)
            (agent--resolve-session-buffer buffer)))
         (backend (agent--detect-backend session-buffer))
         (struct (and backend (agent-backend backend)))
         (prompts (or selected
                      (agent-capture--prompts backend session-buffer))))
    (unless (and struct (agent-backend-send-string struct))
      (user-error "Backend `%s' does not support prompt insertion" backend))
    (unless prompts
      (user-error "No captured prompts for this session"))
    (when (and selected (buffer-modified-p))
      (save-buffer))
    (agent-send-string (agent-capture--combine-prompts prompts) session-buffer)
    (mapc #'agent-capture--delete-prompt prompts)
    (if (not selected)
        (display-buffer session-buffer)
      (deactivate-mark)
      (pop-to-buffer session-buffer))
    (message "Inserted %d captured prompt%s"
             (length prompts) (if (cdr prompts) "s" ""))))

(defun agent-capture--selected-prompts ()
  "Return the captured prompts whose headings the active region covers.
Return nil unless the current buffer is a prompt capture file with an
active region."
  (when (and (agent-capture--file-p buffer-file-name)
             (use-region-p))
    (let ((start (save-excursion (goto-char (region-beginning))
                                 (line-beginning-position)))
          (end (region-end))
          prompts)
      (save-excursion
        (goto-char start)
        (while (and (< (point) end)
                    (re-search-forward org-heading-regexp end t))
          (goto-char (match-beginning 0))
          (when-let* ((prompt (agent-capture--prompt-at-point
                               buffer-file-name nil)))
            (push prompt prompts))
          (or (outline-next-heading) (goto-char (point-max)))))
      (or (nreverse prompts)
          (user-error "The region covers no captured prompt")))))

(defun agent-capture--file-p (file)
  "Return non-nil when FILE is a prompt capture file.
Capture files are recognized by location, not by a buffer-local mode,
which reverting or re-running the major mode would turn off."
  (and file
       (string-suffix-p ".org" file)
       (file-in-directory-p file agent-prompt-capture-directory)))

(defun agent-capture--file-session (file)
  "Return the live session buffer whose prompt capture file is FILE."
  (or (seq-find (lambda (buffer)
                  (when-let* ((backend (agent--detect-backend buffer)))
                    (agent-util-same-file-p (agent-capture--file backend buffer) file)))
                (agent--find-all-buffers))
      (user-error "The session of this capture file is not open")))

(defun agent-capture--combine-prompts (prompts)
  "Return the texts of PROMPTS joined into one message.
A single prompt is returned as it is; several become a numbered list,
with each prompt's later lines indented under its number."
  (if (null (cdr prompts))
      (plist-get (car prompts) :text)
    (let ((n 0))
      (mapconcat (lambda (prompt)
                   (setq n (1+ n))
                   (let ((marker (format "%d. " n)))
                     (concat marker
                             (replace-regexp-in-string
                              "\n" (concat "\n" (make-string (length marker) ?\s))
                              (plist-get prompt :text)))))
                 prompts "\n\n"))))

(defun agent-capture-confirm-no-pending (backend buffer action)
  "Confirm ACTION for BACKEND session BUFFER when captures are pending.
Return non-nil when ACTION may proceed."
  (let ((count (agent-capture-pending-count backend buffer)))
    (or (zerop count)
        (yes-or-no-p
         (format "%s has %d captured prompt%s.  %s anyway? "
                 (agent-display-name buffer) count
                 (if (= count 1) "" "s") action)))))

(defun agent-capture-pending-count (backend buffer)
  "Return the number of prompts captured for BACKEND session BUFFER."
  (length (agent-capture--prompts backend buffer)))

(defun agent-capture--file (backend buffer)
  "Return the Org capture file for BACKEND session BUFFER."
  (expand-file-name
   (concat (agent-capture--session-slug backend buffer) ".org")
   agent-prompt-capture-directory))

(defun agent-capture-move-file (from to)
  "Move the prompts captured in file FROM to file TO.
A session's capture file is keyed by its identity, so a session whose
name or account changes calls this to keep its prompts.  When TO
already holds prompts, those in FROM are appended to them.  A buffer
visiting FROM is saved first, then made to visit TO, or killed when
the prompts were appended to an existing TO."
  (let ((from-buffer (find-buffer-visiting from)))
    (when (and from-buffer (buffer-modified-p from-buffer))
      (with-current-buffer from-buffer (save-buffer)))
    (when (and (file-exists-p from)
               (not (agent-util-same-file-p from to)))
      (if (file-exists-p to)
          (agent-capture--merge-file from-buffer from to)
        (make-directory (file-name-directory to) t)
        (rename-file from to)
        (when from-buffer
          (with-current-buffer from-buffer
            (set-visited-file-name to t t)))))))

(defun agent-capture--merge-file (from-buffer from to)
  "Append the entries of capture file FROM to capture file TO.
Delete FROM afterwards and kill FROM-BUFFER, its visiting buffer, if
non-nil."
  (agent-capture--append-file-entries from to)
  (delete-file from)
  (when from-buffer
    (with-current-buffer from-buffer
      (set-buffer-modified-p nil))
    (kill-buffer from-buffer)))

(defun agent-capture--append-file-entries (from to)
  "Append the entries of capture file FROM to the end of capture file TO.
The entries are everything from FROM's first heading on, so its file
header is dropped."
  (let ((entries (with-temp-buffer
                   (insert-file-contents from)
                   (goto-char (point-min))
                   (if (re-search-forward "^\\* " nil t)
                       (buffer-substring (line-beginning-position) (point-max))
                     "")))
        (to-buffer (find-buffer-visiting to)))
    (unless (string-empty-p entries)
      (if to-buffer
          (with-current-buffer to-buffer
            (save-excursion
              (agent-capture--insert-at-end entries))
            (save-buffer))
        (with-temp-buffer
          (insert-file-contents to)
          (agent-capture--insert-at-end entries)
          (write-region nil nil to nil 'silent))))))

;;;; Following a conversation

(defconst agent-capture--session-id-regexp "^#\\+agent_session_id: \\(.+\\)$"
  "Regexp matching the header line that records a capture file's session id.
Group 1 is the id.")

(defun agent-capture-follow-session (backend buffer &optional previous)
  "Bring to BACKEND session BUFFER the prompts captured for its conversation.
Call this when the native id of BUFFER's session is recorded or changes.
A capture file is named after its session's backend, account, directory
and instance, and records the id of the conversation its prompts were
captured in.  So a conversation closed with prompts pending and resumed
under another name or account gets them back here: every capture file
that records the session's id and belongs to no live session is moved
into BUFFER's own.  BUFFER's own file is first set aside when it
records another conversation, one that held BUFFER's name before and is
closed now, so that its prompts wait for that conversation and are not
offered in this one.  PREVIOUS, when non-nil, is the id BUFFER's session
had until now, as before `/clear': a file that records it stays, since
the prompts were captured in this buffer.  BUFFER's file then records
the session's id.  Do nothing while the session has no id."
  (when-let* ((session (agent-session buffer))
              (id (agent-session-id session)))
    (let ((file (agent-capture--file backend buffer)))
      (agent-capture--set-aside file backend (list id previous))
      (dolist (other (agent-capture--files-recording id file))
        (agent-capture-move-file other file))
      (when (file-exists-p file)
        (agent-capture--record-session-id file id)))))

(defun agent-capture--set-aside (file backend ids)
  "Move capture FILE away when it records a session id that is not in IDS.
It goes to the file `agent-capture--parked-file' names for BACKEND and
the recorded id, where `agent-capture-follow-session' finds it when that
conversation is resumed.  A FILE that records no id stays."
  (when-let* (((file-exists-p file))
              (recorded (agent-capture--recorded-session-id file))
              ((not (member recorded ids))))
    (agent-capture-move-file file (agent-capture--parked-file backend recorded))))

(defun agent-capture--parked-file (backend id)
  "Return the capture file that holds the prompts of a closed conversation.
BACKEND is the conversation's backend and ID its session id."
  (expand-file-name (format "%s-parked-%s.org" backend (secure-hash 'sha1 id))
                    agent-prompt-capture-directory))

(defun agent-capture--files-recording (id except)
  "Return the capture files that record session ID and have no live session.
EXCEPT is a capture file to leave out."
  (when (file-directory-p agent-prompt-capture-directory)
    (let ((taken (cons (expand-file-name except) (agent-capture--live-files))))
      (seq-filter (lambda (file)
                    (and (not (member file taken))
                         (equal (agent-capture--recorded-session-id file) id)))
                  (directory-files agent-prompt-capture-directory t
                                   "\\.org\\'")))))

(defun agent-capture--live-files ()
  "Return the capture file of every live session."
  (delq nil (mapcar (lambda (buffer)
                      (when-let* ((backend (agent--detect-backend buffer)))
                        (agent-capture--file backend buffer)))
                    (agent--find-all-buffers))))

(defun agent-capture--recorded-session-id (file)
  "Return the session id that capture FILE records in its header, or nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 2048)
    (agent-capture--header-session-id)))

(defun agent-capture--header-session-id ()
  "Return the session id the current buffer's header records, or nil."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward agent-capture--session-id-regexp
                             (agent-capture--header-end) t)
      (match-string-no-properties 1))))

(defun agent-capture--header-end ()
  "Return the position of the current buffer's first heading, or its end."
  (save-excursion
    (goto-char (point-min))
    (if (re-search-forward "^\\* " nil t)
        (line-beginning-position)
      (point-max))))

(defun agent-capture--record-session-id (file id)
  "Record session ID in the header of capture FILE, unless it is there.
A buffer visiting FILE is changed and saved; otherwise FILE is rewritten."
  (unless (equal (agent-capture--recorded-session-id file) id)
    (if-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer
          (agent-capture--set-header-session-id id)
          (let ((inhibit-message t))
            (save-buffer)))
      (with-temp-buffer
        (insert-file-contents file)
        (agent-capture--set-header-session-id id)
        (write-region nil nil file nil 'silent)))))

(defun agent-capture--set-header-session-id (id)
  "Make the current buffer's header record session ID.
The line replaces one already there, and otherwise follows the line that
names the session, or opens the buffer when there is none."
  (save-excursion
    (goto-char (point-min))
    (let ((end (agent-capture--header-end)))
      (if (re-search-forward agent-capture--session-id-regexp end t)
          (replace-match id t t nil 1)
        (unless (re-search-forward "^#\\+agent_session: .*\n" end t)
          (goto-char (point-min)))
        (insert "#+agent_session_id: " id "\n")))))

(defun agent-capture--insert-at-end (text)
  "Insert TEXT on a line of its own at the end of the current buffer."
  (goto-char (point-max))
  (unless (bolp) (insert "\n"))
  (insert text))

(defun agent-capture--session-slug (backend buffer)
  "Return a stable file slug for BACKEND session BUFFER."
  (format "%s-%s"
          backend
          (secure-hash 'sha1 (agent-capture--session-identity backend buffer))))

(defun agent-capture--session-identity (backend buffer)
  "Return the stable prompt capture identity for BACKEND session BUFFER."
  (let* ((directory (or (agent--buffer-directory backend buffer) ""))
         (session (agent-session buffer))
         (account (when session (agent-session-account session)))
         (instance (if session
                       (agent-session-instance session)
                     (agent--session-instance-from-buffer-name
                      (buffer-name buffer)))))
    (prin1-to-string (list backend account directory instance))))

(defun agent-capture--open-file (file backend buffer)
  "Open FILE and append a prompt entry for BACKEND session BUFFER.
Leave point below the new heading.  A window already showing FILE keeps
its own position, so point is moved in the window, not only the buffer."
  (require 'org)
  (make-directory (file-name-directory file) t)
  (let ((capture-buffer (find-file-noselect file))
        entry)
    (with-current-buffer capture-buffer
      (agent-capture--ensure-org-mode)
      (agent-prompt-capture-mode 1)
      (agent-capture--ensure-header backend buffer)
      (agent-capture--note-session-id buffer)
      (setq entry (agent-capture--append-entry))
      (save-buffer))
    (pop-to-buffer capture-buffer)
    (goto-char entry)))

(defun agent-capture--note-session-id (buffer)
  "Record the id of session BUFFER in the current capture buffer's header.
Do nothing while the session has no id, or when the header records it."
  (when-let* ((session (agent-session buffer))
              (id (agent-session-id session))
              ((not (equal (agent-capture--header-session-id) id))))
    (agent-capture--set-header-session-id id)))

(defun agent-capture--ensure-org-mode ()
  "Turn on Org mode in the current buffer unless it is already on.
Re-running the major mode would kill buffer-local state such as
`agent-prompt-capture-mode'."
  (unless (derived-mode-p 'org-mode)
    (org-mode)))

(defun agent-capture--ensure-header (backend buffer)
  "Insert the prompt capture file header for BACKEND session BUFFER."
  (when (zerop (buffer-size))
    (insert "#+title: Agent prompt captures\n")
    (insert "#+agent_backend: " (symbol-name backend) "\n")
    (insert "#+agent_session: " (agent-display-name buffer) "\n\n")))

(defun agent-capture--append-entry ()
  "Append a new prompt capture entry at the end of the current buffer."
  (goto-char (point-max))
  (unless (bolp) (insert "\n"))
  (insert "* Prompt " (format-time-string "%Y-%m-%d %H:%M") "\n")
  (insert ":PROPERTIES:\n")
  (insert ":CREATED: " (format-time-string "[%Y-%m-%d %a %H:%M]") "\n")
  (insert ":END:\n\n")
  (point))

(defconst agent-capture--hooks
  '((after-change-functions agent-capture--after-change nil t))
  "The hooks of `agent-prompt-capture-mode', each a list of arguments.
The arguments are those of `add-hook', so the functions go on the
buffer-local value of each hook.")

(define-minor-mode agent-prompt-capture-mode
  "Automatically save persisted Agent prompt capture buffers."
  :lighter " AgentCapture"
  (if agent-prompt-capture-mode
      (agent-capture--install)
    (pcase-dolist (`(,hook ,function . ,_) agent-capture--hooks)
      (remove-hook hook function t))
    (agent-capture--cancel-save)))

(defun agent-capture--install ()
  "Install the hooks of `agent-prompt-capture-mode' in the current buffer.
Each goes in once.  Calling this again changes nothing, so the end of
this file calls it in every buffer that has the mode on when the file is
loaded: a buffer that turned the mode on with an older version of the
file then has what this version installs, without the mode being
toggled."
  (dolist (arguments agent-capture--hooks)
    (apply #'add-hook arguments)))

(defun agent-capture--after-change (&rest _)
  "Schedule an automatic save for the current prompt capture buffer."
  (when agent-prompt-capture-auto-save-delay
    (agent-capture--cancel-save)
    (setq agent-capture--save-timer
          (run-with-idle-timer agent-prompt-capture-auto-save-delay
                               nil
                               #'agent-capture--save-buffer
                               (current-buffer)))))

(defun agent-capture--cancel-save ()
  "Cancel the pending prompt capture save timer, if any."
  (when (timerp agent-capture--save-timer)
    (cancel-timer agent-capture--save-timer))
  (setq agent-capture--save-timer nil))

(defun agent-capture--save-buffer (buffer)
  "Save prompt capture BUFFER when it is still live and modified."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq agent-capture--save-timer nil)
      (when (and buffer-file-name (buffer-modified-p))
        (save-buffer)))))

(defun agent-capture--prompts (backend buffer &optional include-inserted)
  "Return each nonempty captured prompt for BACKEND session BUFFER.
When INCLUDE-INSERTED is non-nil, include prompts already marked
as inserted."
  (let ((file (agent-capture--file backend buffer)))
    (when (file-exists-p file)
      (agent-capture--read-prompts file include-inserted))))

(defun agent-capture--read-prompts (file &optional include-inserted)
  "Read captured prompt entries from Org FILE.
When INCLUDE-INSERTED is non-nil, include prompts already marked
as inserted."
  (require 'org)
  (with-temp-buffer
    (insert-file-contents file)
    (org-mode)
    (let (prompts)
      (goto-char (point-min))
      (while (re-search-forward org-heading-regexp nil t)
        (goto-char (match-beginning 0))
        (when-let* ((prompt (agent-capture--prompt-at-point
                             file include-inserted)))
          (push prompt prompts))
        (or (outline-next-heading) (goto-char (point-max))))
      (nreverse prompts))))

(defun agent-capture--prompt-at-point (file include-inserted)
  "Return the captured prompt at point as a plist, or nil.
FILE is the Org file being parsed.  When INCLUDE-INSERTED is
non-nil, include prompts already marked as inserted."
  (org-back-to-heading t)
  (let* ((title (org-get-heading t t t t))
         (created (org-entry-get (point) "CREATED"))
         (inserted (org-entry-get (point) "INSERTED"))
         (body-start (agent-capture--prompt-body-start))
         (body-end (save-excursion
                     (or (outline-next-heading) (goto-char (point-max)))
                     (point)))
         (text (string-trim
                (buffer-substring-no-properties body-start body-end))))
    (when (and (not (string-empty-p text))
               (or include-inserted (not inserted)))
      (list :file file
            :title title
            :created created
            :inserted inserted
            :text text))))

(defun agent-capture--prompt-body-start ()
  "Return the content start for the Org heading at point."
  (save-excursion
    (forward-line 1)
    (when (looking-at-p "[ \t]*:PROPERTIES:[ \t]*$")
      (when (re-search-forward "^[ \t]*:END:[ \t]*$" nil t)
        (forward-line 1)))
    (point)))

(defun agent-capture--select-prompt (prompts)
  "Select one captured entry via completion and return its plist.
PROMPTS is the list of prompt plists offered as candidates."
  (let* ((candidates (mapcar #'agent-capture--prompt-candidate prompts))
         (choice (completing-read "Prompt: " candidates nil t)))
    (or (get-text-property 0 'agent-prompt choice)
        (get-text-property
         0 'agent-prompt
         (cl-find choice candidates :test #'string=)))))

(defun agent-capture--prompt-candidate (prompt)
  "Return a completion candidate for captured PROMPT."
  (let ((label (agent-capture--prompt-candidate-label prompt)))
    (propertize label 'agent-prompt prompt)))

(defun agent-capture--prompt-candidate-label (prompt)
  "Return the completion label for captured PROMPT."
  (let ((heading (if-let* ((created (plist-get prompt :created)))
                     (format "%s %s" created (plist-get prompt :title))
                   (plist-get prompt :title)))
        (preview (agent-capture--prompt-preview prompt)))
    (if (string-empty-p preview)
        heading
      (format "%s: %s" heading preview))))

(defun agent-capture--prompt-preview (prompt)
  "Return a single-line truncated preview for captured PROMPT."
  (truncate-string-to-width
   (replace-regexp-in-string
    "[[:space:]\n]+" " " (string-trim (or (plist-get prompt :text) "")))
   agent-capture--preview-width nil nil "..."))

(defun agent-capture--delete-prompt (prompt)
  "Remove PROMPT's Org entry from its capture file."
  (when-let* ((file (plist-get prompt :file)))
    (let ((buffer (find-file-noselect file)))
      (with-current-buffer buffer
        (agent-capture--ensure-org-mode)
        (when (agent-capture--find-prompt prompt)
          (delete-region
           (point)
           (save-excursion
             (or (outline-next-heading) (goto-char (point-max)))
             (point)))
          (save-buffer))))))

(defun agent-capture--find-prompt (prompt)
  "Move point to PROMPT's matching Org heading in the current buffer."
  (goto-char (point-min))
  (catch 'found
    (while (re-search-forward org-heading-regexp nil t)
      (goto-char (match-beginning 0))
      (when (agent-capture--prompt-match-p prompt)
        (throw 'found t))
      (or (outline-next-heading) (goto-char (point-max))))
    nil))

(defun agent-capture--prompt-match-p (prompt)
  "Return non-nil when the current Org heading matches PROMPT."
  (when-let* ((candidate (agent-capture--prompt-at-point
                          (plist-get prompt :file) t)))
    (and (equal (plist-get candidate :title)
                (plist-get prompt :title))
         (equal (plist-get candidate :created)
                (plist-get prompt :created))
         (equal (plist-get candidate :text)
                (plist-get prompt :text)))))

;;;; Loading again

;; The mode's own function runs only when the mode is toggled.  Loading
;; this file again, as when the package is updated in a running Emacs,
;; therefore installs what this version needs in each buffer that has
;; the mode on.
(dolist (buffer (buffer-list))
  (when (buffer-local-value 'agent-prompt-capture-mode buffer)
    (with-current-buffer buffer
      (agent-capture--install))))

;;;; Provide

(provide 'agent-capture)
;;; agent-capture.el ends here
