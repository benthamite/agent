;;; agent-util.el --- File helpers shared by agent backends -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; Author: Pablo Stafforini
;; URL: https://github.com/benthamite/agent
;; Version: 0.1
;; Package-Requires: ((emacs "30.0") (agent-transcript "0.1.0"))

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; File helpers that more than one backend needs.  This file depends
;; on nothing else in the package, so any module can require it.

;;; Code:

(require 'agent-transcript)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defun agent-util-same-file-p (file other)
  "Return non-nil when FILE and OTHER are one existing file or directory.
Symbolic links are followed.  Use this instead of `file-equal-p', which
also compares the times the file was last read: when those change between
its two looks at the file, it reports the file as different from itself."
  (when-let* ((attributes (file-attributes (file-truename file)))
              (other-attributes (file-attributes (file-truename other))))
    (equal (file-attribute-file-identifier attributes)
           (file-attribute-file-identifier other-attributes))))

(defconst agent-util--first-line-chunk-size 65536
  "Bytes read at a time when fetching a file's first line.
A first line longer than one chunk costs another read rather than
being truncated.")

(defun agent-util-read-first-line (file)
  "Return the first line of FILE as a string, or nil when it is empty.
The file is read a chunk at a time and stops at the first newline,
because session transcripts run to megabytes but only their opening
record is needed to identify the session.  That record has no length
bound: a Claude transcript's first line can embed a whole queued
prompt.  Chunks are read as bytes and decoded once, so a chunk
boundary cannot split a character."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((start 0)
          (line nil)
          (exhausted nil))
      (while (and (null line) (not exhausted))
        (goto-char (point-max))
        (let* ((end (+ start agent-util--first-line-chunk-size))
               (bytes (cadr (insert-file-contents-literally
                             file nil start end))))
          (setq start end
                exhausted (< bytes agent-util--first-line-chunk-size))
          (goto-char (point-min))
          (cond ((search-forward "\n" nil t)
                 (setq line (buffer-substring-no-properties
                             (point-min) (1- (point)))))
                (exhausted
                 (setq line (buffer-substring-no-properties
                             (point-min) (point-max)))))))
      (unless (or (null line) (string-empty-p line))
        (decode-coding-string line 'utf-8)))))

;;;; JSONL transcripts

(defun agent-util-transcript-history (backend file bytes &optional before after)
  "Return the conversation in at most BYTES bytes of BACKEND's transcript FILE.
BEFORE, AFTER and the plist returned are as in `agent-util-jsonl-history'."
  (agent-util-jsonl-history file bytes before after
                            (lambda (entry)
                              (agent-util-entry-messages backend entry))))

(defun agent-util-jsonl-history (file bytes before after entry-messages)
  "Return the conversation in at most BYTES bytes of JSONL transcript FILE.
BEFORE and AFTER bound the stretch read as in `agent-transcript-read',
which never reads FILE whole, however long it is.  ENTRY-MESSAGES is
called with each record and returns the messages it holds, each a plist
of `:role' (\"user\", \"assistant\" or \"tool\"), `:text' and `:time'.

Return the plist of `agent-transcript-read', which documents `:before',
`:after', `:size', `:modified' and `:gap', with `:messages' added: the
conversation oldest first, each run of tool messages merged into one."
  (let ((read (agent-transcript-read file entry-messages :bytes bytes
                                     :before before :after after)))
    (append (list :messages (agent-util--merge-tool-messages
                             (plist-get read :items)))
            read)))

(defun agent-util-entry-messages (backend entry)
  "Return the messages that transcript record ENTRY of BACKEND holds.
Those are what a person submitted, what the model wrote and the names of
the tools it called.  Text the CLI inserted, messages from other sessions
and a subagent's own conversation are left out."
  (cl-loop for part in (agent-transcript-parts backend entry)
           for message = (and (not (plist-get part :sidechain))
                              (agent-util--part-message part))
           when message collect message))

(defun agent-util--part-message (part)
  "Return the message for PART of a transcript record, or nil for none."
  (when-let* ((shown (pcase (plist-get part :kind)
                       ((or 'prompt 'command) '("user" :text))
                       ('reply '("assistant" :text))
                       ('tool-call '("tool" :name)))))
    (list :role (car shown)
          :text (plist-get part (cadr shown))
          :time (plist-get part :time))))

(defun agent-util--merge-tool-messages (messages)
  "Return MESSAGES with each run of tool calls merged into one line."
  (let (merged run)
    (dolist (message messages)
      (if (equal (plist-get message :role) "tool")
          (push message run)
        (when run
          (push (agent-util--tool-run-message (nreverse run)) merged)
          (setq run nil))
        (push message merged)))
    (when run
      (push (agent-util--tool-run-message (nreverse run)) merged))
    (nreverse merged)))

(defun agent-util--tool-run-message (run)
  "Return one tool message summing up RUN, a list of tool messages.
Its text names each tool once, in order of first use, with a count when
it was called more than once."
  (let* ((names (mapcar (lambda (message) (plist-get message :text)) run))
         (summary (mapcar (lambda (name)
                            (let ((count (seq-count (lambda (other)
                                                      (equal other name))
                                                    names)))
                              (if (> count 1)
                                  (format "%s ×%d" name count)
                                name)))
                          (seq-uniq names))))
    (list :role "tool"
          :text (string-join summary ", ")
          :time (plist-get (car run) :time))))

(provide 'agent-util)
;;; agent-util.el ends here
