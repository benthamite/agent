;;; agent-telega-test.el --- Tests for agent-telega -*- lexical-binding: t -*-

;; Tests for routing the Telegram message at point.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'cl-lib)
(require 'agent-telega)

;;;; Helpers

(defmacro agent-telega-test--with-message (msg sender &rest body)
  "Evaluate BODY with MSG at point, sent by SENDER in a chat titled \"Ops\".
SENDER is a user plist when it carries `:first_name', else a chat.
telega is reported as loaded, so the `require' in `agent-telega-context'
is a no-op that cannot replace the stand-ins installed here, and these
tests run whether or not telega is installed."
  (declare (indent 2) (debug (form form body)))
  `(cl-letf (((symbol-value 'features) (cons 'telega features))
             ((symbol-function 'telega-msg-at) (lambda (&rest _) ,msg))
             ((symbol-function 'telega-msg-internal-p)
              (lambda (m) (eq -1 (plist-get m :id))))
             ((symbol-function 'telega-msg-chat) (lambda (&rest _) '(:title "Ops")))
             ((symbol-function 'telega-msg-sender) (lambda (_) ,sender))
             ((symbol-function 'telega-msg-content-text)
              (lambda (m &rest _) (plist-get m :text)))
             ((symbol-function 'telega-chat-title)
              (lambda (chat &rest _) (plist-get chat :title)))
             ((symbol-function 'telega-user-p)
              (lambda (s) (plist-member s :first_name)))
             ((symbol-function 'telega-user-title)
              (lambda (user &rest _) (plist-get user :first_name))))
     ,@body))

;;;; Context

(ert-deftest agent-telega-test-context-carries-the-message-unsubmitted ()
  "Describe a message by its chat, sender and text, unsubmitted and unanchored."
  (let ((context nil))
    (agent-telega-test--with-message
        '(:id 7 :date 0 :text "The deploy failed again")
        '(:first_name "Ada")
      (agent-telega-context (lambda (c) (setq context c))))
    (should-not (plist-get context :submit))
    (should-not (plist-get context :directory))
    (should (equal (plist-get context :payload) (plist-get context :text)))
    (should (string-match-p "^Chat: Ops$" (plist-get context :payload)))
    (should (string-match-p "^From: Ada$" (plist-get context :payload)))
    (should (string-match-p "\n\nThe deploy failed again\\'"
                            (plist-get context :payload)))))

(ert-deftest agent-telega-test-context-names-a-chat-sender ()
  "Name a sender that is a chat, as a channel post has, by its title."
  (let ((context nil))
    (agent-telega-test--with-message '(:id 7 :date 0 :text "Hi")
        '(:title "Announcements")
      (agent-telega-context (lambda (c) (setq context c))))
    (should (string-match-p "^From: Announcements$"
                            (plist-get context :payload)))))

(ert-deftest agent-telega-test-context-without-a-message-signals ()
  "Signal a user error when no message is at point."
  (agent-telega-test--with-message nil nil
    (should (string-match-p
             "No Telegram message at point"
             (error-message-string
              (should-error (agent-telega-context #'ignore) :type 'user-error))))))

(ert-deftest agent-telega-test-context-on-an-internal-message-signals ()
  "Signal a user error on a message telega made up for its own display."
  (agent-telega-test--with-message '(:id -1 :date 0 :text "internal") nil
    (should-error (agent-telega-context #'ignore) :type 'user-error)))

(ert-deftest agent-telega-test-context-without-text-signals ()
  "Signal a user error on a message with no text, such as a bare photo."
  (agent-telega-test--with-message '(:id 7 :date 0) '(:first_name "Ada")
    (should (string-match-p
             "has no text"
             (error-message-string
              (should-error (agent-telega-context #'ignore) :type 'user-error))))))

(ert-deftest agent-telega-test-context-without-telega-signals ()
  "Name the missing package when telega cannot be loaded."
  (cl-letf (((symbol-function 'require) (lambda (&rest _) nil)))
    (should (string-match-p
             "Package .telega. is required"
             (error-message-string
              (should-error (agent-telega-context #'ignore) :type 'user-error))))))

(provide 'agent-telega-test)
;;; agent-telega-test.el ends here
