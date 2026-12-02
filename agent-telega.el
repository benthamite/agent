;;; agent-telega.el --- Route Telegram messages to AI sessions -*- lexical-binding: t -*-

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

;; Routes the telega message at point to a session.  An agent has no
;; way to open a Telegram message by its link, so the payload is the
;; message itself: its chat, sender, date and text.

;;; Code:

(require 'agent)

;;;; Forward declarations

(declare-function telega-msg-at "telega-msg" (&optional pos msg-predicate))
(declare-function telega-msg-internal-p "telega-msg" (msg))
(declare-function telega-msg-chat "telega-msg" (msg &optional offline-p))
(declare-function telega-msg-sender "telega-msg" (tl-obj))
(declare-function telega-msg-content-text "telega-msg"
                  (msg &optional with-speech-recognition-p))
(declare-function telega-chat-title "telega-chat"
                  (chat &optional fmt-type no-badges))
(declare-function telega-user-p "telega-core" (obj))
(declare-function telega-user-title "telega-user"
                  (user fmt-type &optional no-badges))

;;;; Commands

;;;###autoload
(defun agent-act-on-telegram-message (&optional existing)
  "Route the Telegram message at point to an AI session.
With prefix argument EXISTING send it to a running session instead of
starting one in a project chosen from the message."
  (interactive "P")
  (agent--act-on-context #'agent-telega-context existing))

(defun agent-telega-context (callback)
  "Call CALLBACK with the context for the telega message at point.
The message is both the payload and the text a project is chosen from."
  (unless (require 'telega nil t)
    (user-error "Package `telega' is required"))
  (let ((message (agent-telega--message-string (agent-telega--message))))
    (funcall callback (list :text message
                            :payload message
                            :submit nil))))

(defun agent-telega--message ()
  "Return the telega message at point, or signal a user error."
  (let ((msg (telega-msg-at (point))))
    (unless (and msg (not (telega-msg-internal-p msg)))
      (user-error "No Telegram message at point"))
    msg))

(defun agent-telega--message-string (msg)
  "Return MSG as the chat, sender and date it came from, then its text.
A message without text, such as a photo without a caption, signals a
user error: an agent could not see what it holds."
  (let ((text (telega-msg-content-text msg t)))
    (unless (and text (not (string-empty-p (string-trim text))))
      (user-error "Telegram message at point has no text"))
    (format "Telegram message\nChat: %s\nFrom: %s\nDate: %s\n\n%s"
            (agent-telega--chat-title (telega-msg-chat msg))
            (agent-telega--sender-title (telega-msg-sender msg))
            (format-time-string "%F %R" (plist-get msg :date))
            (substring-no-properties text))))

(defun agent-telega--chat-title (chat)
  "Return the plain title of CHAT, or \"unknown\" when CHAT is nil."
  (if chat
      (substring-no-properties (telega-chat-title chat nil t))
    "unknown"))

(defun agent-telega--sender-title (sender)
  "Return the plain name of SENDER, a user or a chat."
  (cond ((null sender) "unknown")
        ((telega-user-p sender)
         (substring-no-properties (telega-user-title sender 'full-name t)))
        (t (agent-telega--chat-title sender))))

;;;; Provide

(provide 'agent-telega)
;;; agent-telega.el ends here
