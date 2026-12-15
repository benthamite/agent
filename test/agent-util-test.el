;;; agent-util-test.el --- Tests for agent-util -*- lexical-binding: t -*-

;;; Commentary:

;; Tests for the file helpers in agent-util.el.

;;; Code:

(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'cl-lib)
(require 'agent-util)

(defmacro agent-util-test--with-file (contents &rest body)
  "Bind `file' to a temporary file holding CONTENTS and run BODY."
  (declare (indent 1))
  `(let ((file (make-temp-file "agent-util-test" nil nil ,contents)))
     (unwind-protect (progn ,@body)
       (delete-file file))))

(ert-deftest agent-util-test-read-first-line-stops-at-newline ()
  "Return only the text before the first newline."
  (agent-util-test--with-file "one\ntwo\n"
    (should (equal (agent-util-read-first-line file) "one"))))

(ert-deftest agent-util-test-read-first-line-spans-chunks ()
  "Read a first line longer than one chunk whole.
The multibyte character straddles the chunk boundary, so decoding each
chunk separately would corrupt it."
  (let ((line (concat (make-string (1- agent-util--first-line-chunk-size) ?x)
                      "é" (make-string 10 ?y))))
    (agent-util-test--with-file (encode-coding-string
                                 (concat line "\nnext\n") 'utf-8)
      (should (equal (agent-util-read-first-line file) line)))))

(ert-deftest agent-util-test-jsonl-history-reports-when-the-file-changed ()
  "The history names the file's modification time, even when reading nothing."
  (agent-util-test--with-file "{\"a\":1}\n"
    (set-file-times file (seconds-to-time 1700000000))
    (let ((history (agent-util-jsonl-history file 0 nil nil
                                             (lambda (entry) (list entry)))))
      (should (= (plist-get history :modified) 1700000000))
      (should-not (plist-get history :messages))
      (should (= (plist-get history :size) 8)))))

(ert-deftest agent-util-test-read-first-line-without-newline ()
  "Return the whole file when it has no newline."
  (agent-util-test--with-file "only"
    (should (equal (agent-util-read-first-line file) "only"))))

(ert-deftest agent-util-test-read-first-line-empty ()
  "Return nil for an empty file or an empty first line."
  (agent-util-test--with-file ""
    (should-not (agent-util-read-first-line file)))
  (agent-util-test--with-file "\nsecond\n"
    (should-not (agent-util-read-first-line file))))

;;;; Same file

(defvar native-comp-enable-subr-trampolines)

(ert-deftest agent-util-test-same-file-ignores-access-time ()
  "Recognize a file whose access time changes between the two looks."
  (agent-util-test--with-file "x"
    (let ((native-comp-enable-subr-trampolines nil)
          (original (symbol-function 'file-attributes))
          (clock 0))
      (cl-letf (((symbol-function 'file-attributes)
                 (lambda (&rest args)
                   (let ((attributes (apply original args)))
                     (setcar (nthcdr 4 attributes) (cl-incf clock))
                     attributes))))
        (should-not (file-equal-p file file))
        (should (agent-util-same-file-p file file))))))

(ert-deftest agent-util-test-same-file-tells-files-apart ()
  "Follow links, and tell apart different and missing files."
  (let* ((dir (make-temp-file "agent-util-test" t))
         (file (expand-file-name "file" dir))
         (copy (expand-file-name "copy" dir))
         (link (expand-file-name "link" dir))
         (missing (expand-file-name "missing" dir)))
    (unwind-protect
        (progn
          (with-temp-file file (insert "x"))
          (copy-file file copy t t)
          (make-symbolic-link file link)
          (should (agent-util-same-file-p file link))
          (should (agent-util-same-file-p dir (file-name-as-directory dir)))
          (should-not (agent-util-same-file-p file copy))
          (should-not (agent-util-same-file-p file missing))
          (should-not (agent-util-same-file-p missing missing)))
      (delete-directory dir t))))

(provide 'agent-util-test)
;;; agent-util-test.el ends here
