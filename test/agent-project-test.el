;;; agent-project-test.el --- Tests for agent-project -*- lexical-binding: t -*-

;; Tests for project source enumeration.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'agent-test-helper
         (expand-file-name "agent-test-helper"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'project)
(require 'agent-project)

(defmacro agent-project-test--with-tree (var specs &rest body)
  "Run BODY with VAR bound to a temporary directory built from SPECS.
The directory and everything under it are deleted when BODY finishes."
  (declare (indent 2))
  `(let ((,var (agent-project-test--make-tree ,specs)))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,var t))))

(defun agent-project-test--make-tree (specs)
  "Return a temporary directory populated from SPECS.
Each spec is a cons of a relative directory name and a flag saying
whether that directory is a git repository."
  (let ((root (make-temp-file "agent-project-test" t)))
    (dolist (spec specs root)
      (let ((dir (expand-file-name (car spec) root)))
        (make-directory dir t)
        (when (cdr spec)
          (make-directory (expand-file-name ".git" dir) t))))))

(ert-deftest agent-project-test-wildcard-keeps-only-repositories ()
  "Expand a wildcard one level and drop directories without git."
  (agent-project-test--with-tree root '(("alpha" . t) ("beta" . t)
                                        ("container" . nil))
    (let ((labels (mapcar (lambda (c) (plist-get c :label))
                          (agent-project--candidates-from-pattern
                           (expand-file-name "*" root)))))
      (should (equal (sort labels #'string<) '("alpha" "beta"))))))

(ert-deftest agent-project-test-wildcard-does-not-recurse ()
  "Match one level only, leaving nested repositories out."
  (agent-project-test--with-tree root '(("outer" . t) ("outer/inner" . t))
    (let ((labels (mapcar (lambda (c) (plist-get c :label))
                          (agent-project--candidates-from-pattern
                           (expand-file-name "*" root)))))
      (should (equal labels '("outer"))))))

(ert-deftest agent-project-test-plain-path-needs-no-repository ()
  "Keep a wildcard-free path whether or not it is a repository."
  (agent-project-test--with-tree root '(("notes" . nil))
    (let* ((dir (expand-file-name "notes" root))
           (candidates (agent-project--candidates-from-pattern dir)))
      (should (= (length candidates) 1))
      (should (equal (plist-get (car candidates) :label) "notes"))
      (should (equal (plist-get (car candidates) :directory)
                     (file-name-as-directory dir))))))

(ert-deftest agent-project-test-plain-path-that-is-missing-is-dropped ()
  "Contribute nothing for a path that does not exist."
  (should-not (agent-project--candidates-from-pattern "/nonexistent/xyzzy")))

(ert-deftest agent-project-test-character-class-counts-as-a-wildcard ()
  "Expand a `[...]' class rather than reading it as a literal name."
  (agent-project-test--with-tree root '(("alpha" . t) ("beta" . t))
    (let ((labels (mapcar (lambda (c) (plist-get c :label))
                          (agent-project--candidates-from-pattern
                           (expand-file-name "[ab]lpha" root)))))
      (should (equal labels '("alpha"))))))

(ert-deftest agent-project-test-known-projects-source ()
  "Offer the existing local projects Emacs remembers."
  (agent-project-test--with-tree root '(("alpha" . t) ("beta" . nil))
    (let ((agent-project-sources '(("" . (project-known)))))
      (cl-letf (((symbol-function 'project-known-project-roots)
                 (lambda ()
                   (list (expand-file-name "alpha/" root)
                         (expand-file-name "beta/" root)
                         (expand-file-name "gone/" root)
                         "/ssh:host:/srv/remote/"))))
        (should (equal (mapcar (lambda (c) (plist-get c :label))
                               (agent-project-candidates nil))
                       '("alpha" "beta")))))))

(ert-deftest agent-project-test-function-source ()
  "Offer the directories a function source returns, repositories or not."
  (agent-project-test--with-tree root '(("alpha" . t) ("beta" . nil))
    (cl-letf (((symbol-function 'agent-project-test--dirs)
               (lambda ()
                 (list (expand-file-name "alpha" root)
                       (expand-file-name "beta" root)))))
      (let ((agent-project-sources '(("" . (agent-project-test--dirs)))))
        (should (equal (mapcar (lambda (c) (plist-get c :label))
                               (agent-project-candidates nil))
                       '("alpha" "beta")))))))

(ert-deftest agent-project-test-malformed-pattern-spares-the-others ()
  "Drop a pattern that will not compile, keeping the other sources."
  (agent-project-test--with-tree root '(("alpha" . t))
    (let ((agent-project-sources
           (list (cons "" (list (expand-file-name "[unbalanced" root)
                                (expand-file-name "*" root))))))
      (should (equal (mapcar (lambda (c) (plist-get c :label))
                             (agent-project-candidates nil))
                     '("alpha"))))))

(ert-deftest agent-project-test-repository-directory-finds-the-clone ()
  "Answer with the clone of the repository the account's sources name."
  (agent-project-test--with-tree root '(("alpha" . t) ("beta" . t))
    (let ((agent-project-sources
           (list (cons "epoch" (list (expand-file-name "*" root))))))
      (should (equal (agent-project-repository-directory "beta" "epoch")
                     (file-name-as-directory (expand-file-name "beta" root))))
      (should-not (agent-project-repository-directory "gamma" "epoch")))))

(ert-deftest agent-project-test-repository-directory-skips-a-non-repository ()
  "Pass over a project directory that holds no clone of its own."
  (agent-project-test--with-tree root '(("notes" . nil))
    (let ((agent-project-sources
           (list (cons "" (list (expand-file-name "notes" root))))))
      (should-not (agent-project-repository-directory "notes" nil)))))

(ert-deftest agent-project-test-account-lookup-takes-the-first-match ()
  "Return the sources of the first regexp that matches the account."
  (let ((agent-project-sources '(("epoch" . ("/a")) ("" . ("/b")))))
    (should (equal (agent-project--sources-for-account "epoch") '("/a")))
    (should (equal (agent-project--sources-for-account "personal") '("/b")))
    (should (equal (agent-project--sources-for-account nil) '("/b")))))

(ert-deftest agent-project-test-candidates-are-deduplicated ()
  "Keep one candidate per true directory across sources."
  (agent-project-test--with-tree root '(("alpha" . t))
    (let* ((dir (expand-file-name "alpha" root))
           (link (expand-file-name "link" root))
           (agent-project-sources
            (list (cons "" (list dir link (expand-file-name "*" root))))))
      (make-symbolic-link dir link)
      (should (= (length (agent-project-candidates nil)) 1)))))

(ert-deftest agent-project-test-repeated-labels-become-directories ()
  "Replace a label shared by two candidates with its directory."
  (agent-project-test--with-tree one '(("notes" . t))
    (agent-project-test--with-tree two '(("notes" . t))
      (let* ((agent-project-sources
              (list (cons "" (list (expand-file-name "*" one)
                                   (expand-file-name "*" two)))))
             (labels (mapcar (lambda (c) (plist-get c :label))
                             (agent-project-candidates nil))))
        (should-not (member "notes" labels))
        (should (= (length labels) 2))))))

(defconst agent-project-test--registry-json
  "{\"projects\": [
     {\"id\": \"alpha\", \"title\": \"Alpha\", \"summary\": \"First project\",
      \"project_doc_paths\": [\"alpha/alpha.org\"],
      \"repo_paths\": [\"~/repos/epoch/alpha\"],
      \"browser_keywords\": [\"alpha.example\"],
      \"slack_channels\": [\"#alpha\"], \"aliases\": []},
     {\"id\": \"beta\", \"title\": \"Beta\", \"project_doc_paths\": [],
      \"repo_paths\": [\"~/repos/epoch/beta\"], \"slack_channels\": [],
      \"browser_keywords\": [\"epoch-research/beta\"], \"aliases\": [\"b\"]}]}"
  "Registry JSON exercising both directory sources and both summaries.
Alpha records a doc path and a repository, so it also exercises which of
the two wins.  Beta records keywords and no summary, which is the shape
the live registry takes.")

(defconst agent-project-test--null-summary-json
  "{\"projects\": [
     {\"id\": \"gamma\", \"title\": \"Gamma\", \"summary\": null,
      \"project_doc_paths\": [\"gamma/gamma.org\"], \"repo_paths\": null,
      \"slack_channels\": null, \"aliases\": [\"g\"]}]}"
  "Registry JSON whose only entry records an explicit null summary.")

(defconst agent-project-test--bare-entry-json
  "{\"projects\": [
     {\"id\": \"delta\", \"title\": null, \"project_doc_paths\": [],
      \"repo_paths\": []}]}"
  "Registry JSON whose only entry records no title, paths or text.")

(defmacro agent-project-test--with-registry (var json &rest body)
  "Run BODY with VAR bound to a temporary registry file holding JSON.
The file is deleted when BODY finishes."
  (declare (indent 2))
  `(let ((,var (agent-project-test--registry-file ,json)))
     (unwind-protect
         (progn ,@body)
       (delete-file ,var))))

(defun agent-project-test--registry-file (&optional json)
  "Return a temporary registry file holding JSON.
JSON defaults to `agent-project-test--registry-json'."
  (let ((file (make-temp-file "agent-project-registry" nil ".json")))
    (with-temp-file file
      (insert (or json agent-project-test--registry-json)))
    file))

(ert-deftest agent-project-test-registry-prefers-the-doc-directory ()
  "Resolve a project to its doc folder even when it records a repository."
  (agent-project-test--with-registry file nil
    (let* ((agent-project-registry-root "/tmp/projects/")
           (alpha (car (agent-project--candidates-from-registry file))))
      (should (equal (plist-get alpha :directory) "/tmp/projects/alpha/")))))

(ert-deftest agent-project-test-registry-falls-back-to-the-repository ()
  "Resolve a project to its repository when it records no doc path."
  (agent-project-test--with-registry file nil
    (let* ((agent-project-registry-root "/tmp/projects/")
           (beta (nth 1 (agent-project--candidates-from-registry file))))
      (should (equal (plist-get beta :directory)
                     (file-name-as-directory
                      (expand-file-name "~/repos/epoch/beta")))))))

(ert-deftest agent-project-test-registry-labels-and-descriptions ()
  "Label a registry project by id and title, and describe it for ranking.
The description carries the entry's keywords as well as its summary or
aliases, since the keywords are where a registry records the repository
slugs and domain names a routed message tends to name."
  (agent-project-test--with-registry file nil
    (let* ((agent-project-registry-root "/tmp/projects/")
           (alpha "First project; keywords: alpha.example; channels: #alpha")
           (candidates (agent-project--candidates-from-registry file)))
      (should (equal (plist-get (car candidates) :label) "alpha - Alpha"))
      (should (equal (plist-get (car candidates) :description) alpha))
      (should (equal (plist-get (nth 1 candidates) :description)
                     "aliases: b; keywords: epoch-research/beta")))))

(ert-deftest agent-project-test-registry-tolerates-a-null-summary ()
  "Fall back to the aliases when an entry records an explicit null summary."
  (agent-project-test--with-registry file agent-project-test--null-summary-json
    (let* ((agent-project-registry-root "/tmp/projects/")
           (gamma (car (agent-project--candidates-from-registry file))))
      (should (equal (plist-get gamma :description) "aliases: g")))))

(ert-deftest agent-project-test-registry-entry-without-paths-uses-the-root ()
  "Resolve an entry recording no paths to the registry root itself.
The root is normalized like every other candidate directory."
  (agent-project-test--with-registry file agent-project-test--bare-entry-json
    (let* ((agent-project-registry-root "~/projects")
           (delta (car (agent-project--candidates-from-registry file))))
      (should (equal (plist-get delta :directory)
                     (file-name-as-directory (expand-file-name "~/projects")))))))

(ert-deftest agent-project-test-registry-entry-without-a-title-drops-it ()
  "Label an entry by its id alone when it records no title."
  (agent-project-test--with-registry file agent-project-test--bare-entry-json
    (let* ((agent-project-registry-root "~/projects")
           (delta (car (agent-project--candidates-from-registry file))))
      (should (equal (plist-get delta :label) "delta")))))

(ert-deftest agent-project-test-registry-entry-without-text-has-no-description ()
  "Describe an entry with nil, not an empty string, when it records no text."
  (agent-project-test--with-registry file agent-project-test--bare-entry-json
    (let* ((agent-project-registry-root "~/projects")
           (delta (car (agent-project--candidates-from-registry file))))
      (should-not (plist-get delta :description)))))

(ert-deftest agent-project-test-json-source-is-read-as-a-registry ()
  "Route a source ending in .json through the registry reader."
  (agent-project-test--with-registry file nil
    (let* ((agent-project-registry-root "/tmp/projects/")
           (agent-project-sources (list (cons "" (list file))))
           (alpha "First project; keywords: alpha.example; channels: #alpha")
           (candidates (agent-project-candidates nil)))
      (should (= (length candidates) 2))
      (should (equal (plist-get (car candidates) :description) alpha)))))

(ert-deftest agent-project-test-missing-registry-signals ()
  "Signal a user error when a registry source does not exist."
  (let ((agent-project-sources '(("" . ("/nonexistent/registry.json")))))
    (should-error (agent-project-candidates nil) :type 'user-error)))

(defconst agent-project-test--relative-entry-json
  "{\"projects\": [{\"id\": \"%s\", \"project_doc_paths\": [\"%s/%s.org\"]}]}"
  "Format for a registry JSON with one entry recording a relative doc path.
It takes the entry's id three times.")

(defun agent-project-test--write-registry (file id)
  "Write to FILE a registry whose one entry ID records a relative path."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (insert (format agent-project-test--relative-entry-json id id id))))

(defun agent-project-test--conventional-registry (base id)
  "Write under BASE a conventionally placed registry for ID and return it.
The registry sits at BASE/projects/shared/project-registry.json."
  (let ((file (expand-file-name "projects/shared/project-registry.json" base)))
    (agent-project-test--write-registry file id)
    file))

(defun agent-project-test--directory-of (label candidates)
  "Return the directory of the candidate labelled LABEL in CANDIDATES."
  (plist-get (seq-find (lambda (candidate)
                         (equal (plist-get candidate :label) label))
                       candidates)
             :directory))

(ert-deftest agent-project-test-single-registry-keeps-the-global-root ()
  "Resolve a plain registry outside the conventional layout as before.
Such a registry has no root of its own, so `agent-project-registry-root'
still supplies it."
  (agent-project-test--with-tree root '()
    (let* ((file (expand-file-name "elsewhere/registry.json" root))
           (agent-project-registry-root "/tmp/projects/")
           (agent-project-sources (list (cons "" (list file)))))
      (agent-project-test--write-registry file "alpha")
      (should (equal (agent-project-test--directory-of
                      "alpha" (agent-project-candidates nil))
                     "/tmp/projects/alpha/")))))

(ert-deftest agent-project-test-single-conventional-registry-is-unchanged ()
  "Resolve a conventionally placed registry to the root it already had.
A configuration naming PROJECTS/shared/project-registry.json and setting
the global root to PROJECTS gets the same directories as before."
  (agent-project-test--with-tree root '()
    (let* ((file (agent-project-test--conventional-registry root "alpha"))
           (projects (file-name-as-directory (expand-file-name "projects" root)))
           (agent-project-registry-root projects)
           (agent-project-sources (list (cons "" (list file)))))
      (should (equal (agent-project-test--directory-of
                      "alpha" (agent-project-candidates nil))
                     (expand-file-name "alpha/" projects))))))

(ert-deftest agent-project-test-registries-resolve-against-their-own-roots ()
  "Resolve each registry against its own root, not the global one.
One registry is conventionally placed and derives its root; the other
names it explicitly as (FILE . ROOT).  The global root names neither."
  (agent-project-test--with-tree root '()
    (let* ((workspace (agent-project-test--conventional-registry
                       (expand-file-name "workspace" root) "alpha"))
           (personal (expand-file-name "personal/registry.json" root))
           (personal-root (expand-file-name "personal/notes/" root))
           (agent-project-registry-root "/elsewhere/")
           (agent-project-sources
            (list (cons "" (list workspace (cons personal personal-root)))))
           (candidates (progn
                         (agent-project-test--write-registry personal "beta")
                         (agent-project-candidates nil))))
      (should (equal (agent-project-test--directory-of "alpha" candidates)
                     (expand-file-name "workspace/projects/alpha/" root)))
      (should (equal (agent-project-test--directory-of "beta" candidates)
                     (expand-file-name "beta/" personal-root))))))

(ert-deftest agent-project-test-registry-without-a-root-signals ()
  "Signal when a registry recording relative paths has no root at all."
  (agent-project-test--with-tree root '()
    (let* ((file (expand-file-name "elsewhere/registry.json" root))
           (agent-project-registry-root nil)
           (agent-project-sources (list (cons "" (list file)))))
      (agent-project-test--write-registry file "alpha")
      (should-error (agent-project-candidates nil) :type 'user-error))))

(ert-deftest agent-project-test-registries-dedupe-by-true-path ()
  "Keep one candidate when two registries resolve to the same true path.
The second registry reaches the first one's projects directory through a
symbolic link, so the two directories differ as strings."
  (agent-project-test--with-tree root '()
    (let* ((first (agent-project-test--conventional-registry
                   (expand-file-name "a" root) "alpha"))
           (projects (expand-file-name "a/projects" root))
           (link (expand-file-name "link" root))
           (second (expand-file-name "b/registry.json" root))
           (agent-project-registry-root nil)
           (agent-project-sources
            (list (cons "" (list first (cons second link))))))
      (make-directory (expand-file-name "alpha" projects) t)
      (make-symbolic-link projects link)
      (agent-project-test--write-registry second "alpha")
      (should (= (length (agent-project-candidates nil)) 1)))))

(ert-deftest agent-project-test-read-ranks-without-descriptions ()
  "Rank candidates by their labels when none carries a description."
  (agent-project-test--with-tree root '(("alpha" . t) ("beta" . t))
    (let ((agent-project-sources
           (list (cons "" (list (expand-file-name "*" root)))))
          (ranked nil))
      (cl-letf (((symbol-function 'agent-project--rank)
                 (lambda (candidates _text callback)
                   (setq ranked t)
                   (funcall callback candidates)))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "alpha")))
        (agent-project-read nil "some text" "Project: " #'ignore))
      (should ranked))))

(ert-deftest agent-project-test-read-skips-ranking-a-single-candidate ()
  "Complete directly when there is only one candidate to offer."
  (agent-project-test--with-tree root '(("alpha" . t))
    (let ((agent-project-sources
           (list (cons "" (list (expand-file-name "*" root)))))
          (ranked nil)
          (chosen nil))
      (cl-letf (((symbol-function 'agent-project--rank)
                 (lambda (&rest _) (setq ranked t)))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "alpha")))
        (agent-project-read nil "some text" "Project: "
                            (lambda (dir) (setq chosen dir))))
      (should-not ranked)
      (should (equal chosen (file-name-as-directory
                             (expand-file-name "alpha" root)))))))

(ert-deftest agent-project-test-ranking-line-without-description ()
  "Describe a candidate without a description by its label alone."
  (should (equal (agent-project--ranking-line '(:label "white-glove"))
                 "white-glove"))
  (should (equal (agent-project--ranking-line
                  '(:label "alpha" :description "Alpha"))
                 "alpha: Alpha")))

(ert-deftest agent-project-test-read-offers-the-suggestion-first ()
  "Offer a suggested directory as the default, and rank nothing.
The caller worked the project out already, so the reader asks with that
answer selected instead of paying a model to guess at it."
  (agent-project-test--with-registry file nil
    (let ((agent-project-registry-root "/tmp/projects/")
          (agent-project-sources (list (cons "" (list file))))
          (ranked nil)
          (offered nil)
          (chosen nil))
      (cl-letf (((symbol-function 'agent-project--rank)
                 (lambda (&rest _) (setq ranked t)))
                ((symbol-function 'completing-read)
                 (lambda (_prompt labels &rest _)
                   (setq offered labels)
                   (car labels))))
        (agent-project-read nil "some text" "Project: "
                            (lambda (dir) (setq chosen dir))
                            "/tmp/projects/alpha/"))
      (should-not ranked)
      (should (equal chosen "/tmp/projects/alpha/"))
      (should (equal (car offered) "alpha - Alpha"))
      (should (> (length offered) 1)))))

(ert-deftest agent-project-test-read-offers-an-unknown-suggestion ()
  "Offer a suggested directory the sources do not hold, labelled by its name."
  (agent-project-test--with-tree root '(("alpha" . t))
    (let* ((elsewhere (expand-file-name "beta" root))
           (agent-project-sources
            (list (cons "" (list (expand-file-name "alpha" root)))))
           (offered nil)
           (chosen nil))
      (make-directory elsewhere t)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt labels &rest _)
                   (setq offered labels)
                   (car labels))))
        (agent-project-read nil nil "Project: "
                            (lambda (dir) (setq chosen dir))
                            elsewhere))
      (should (equal (car offered) "beta"))
      (should (member "alpha" offered))
      (should (equal chosen (file-name-as-directory elsewhere))))))

(ert-deftest agent-project-test-read-ranks-when-descriptions-exist ()
  "Rank candidates when a registry contributed them."
  (agent-project-test--with-registry file nil
    (let ((agent-project-registry-root "/tmp/projects/")
          (agent-project-sources (list (cons "" (list file))))
          (ranked nil))
      (cl-letf (((symbol-function 'agent-project--rank)
                 (lambda (candidates _text callback)
                   (setq ranked t)
                   (funcall callback candidates)))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "alpha - Alpha")))
        (agent-project-read nil "some text" "Project: " #'ignore))
      (should ranked))))

(ert-deftest agent-project-test-rank-completion-with-or-without-text ()
  "Prompt once even if gptel finishes without a text callback."
  (skip-unless (require 'gptel nil t))
  (dolist (reply '(empty reasoning "beta" nil abort))
    (let ((candidates '((:label "alpha") (:label "beta")))
          answers)
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (_prompt &rest args)
                   (let ((callback (plist-get args :callback))
                         (fsm (plist-get args :fsm)))
                     (when (eq reply 'reasoning)
                       (funcall callback '(reasoning . "thinking") nil))
                     (when (or (stringp reply) (null reply))
                       (funcall callback reply '(:status "error")))
                     (gptel--fsm-transition
                      fsm (pcase reply ('abort 'ABRT) ('nil 'ERRS) (_ 'DONE)))))))
        (agent-project--rank candidates "some text"
                             (lambda (ordered) (push ordered answers))))
      (should (equal answers (cond ((eq reply 'abort) nil)
                                   ((stringp reply) (list (reverse candidates)))
                                   (t (list candidates))))))))

(ert-deftest agent-project-test-rank-ignores-a-deleted-default-directory ()
  "Send the ranking request from a directory that exists.
A Slack callback runs in whatever buffer is current, and that buffer's
directory may have been deleted, which makes spawning curl fail."
  (skip-unless (require 'gptel nil t))
  (let ((default-directory "/nonexistent/agent-project-test/")
        (sent-from nil))
    (cl-letf (((symbol-function 'gptel-request)
               (lambda (&rest _) (setq sent-from default-directory))))
      (agent-project--rank '((:label "alpha" :description "Alpha"))
                           "some text" #'ignore))
    (should (equal sent-from temporary-file-directory))))

(ert-deftest agent-project-test-read-without-text-does-not-rank ()
  "Skip ranking when the thing carries no text to rank on."
  (agent-project-test--with-registry file nil
    (let ((agent-project-registry-root "/tmp/projects/")
          (agent-project-sources (list (cons "" (list file))))
          (ranked nil))
      (cl-letf (((symbol-function 'agent-project--rank)
                 (lambda (&rest _) (setq ranked t)))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "alpha - Alpha")))
        (agent-project-read nil nil "Project: " #'ignore))
      (should-not ranked))))

(ert-deftest agent-project-test-read-with-blank-text-does-not-rank ()
  "Skip ranking when the thing's text is blank."
  (agent-project-test--with-registry file nil
    (let ((agent-project-registry-root "/tmp/projects/")
          (agent-project-sources (list (cons "" (list file))))
          (ranked nil))
      (cl-letf (((symbol-function 'agent-project--rank)
                 (lambda (&rest _) (setq ranked t)))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "alpha - Alpha")))
        (agent-project-read nil "  \n" "Project: " #'ignore))
      (should-not ranked))))

(ert-deftest agent-project-test-read-without-sources-signals ()
  "Signal a user error when the account has no configured sources."
  (let ((agent-project-sources nil))
    (should-error (agent-project-read nil nil "Project: " #'ignore)
                  :type 'user-error)))

(ert-deftest agent-project-test-ranking-failure-keeps-the-order ()
  "Report a failed ranking request and answer it with the same candidates."
  (let ((candidates (list (list :label "alpha - Alpha")
                          (list :label "beta - Beta")))
        (reported nil))
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (setq reported (apply #'format format args)))))
      (should (eq (agent-project--ranked candidates nil '(:status "error"))
                  candidates)))
    (should (equal reported "Project ranking failed: error"))))

(ert-deftest agent-project-test-ranking-response-orders-the-candidates ()
  "Answer a ranking response with the candidates it names first."
  (let ((candidates (list (list :label "alpha - Alpha")
                          (list :label "beta - Beta"))))
    (should (equal (mapcar (lambda (c) (plist-get c :label))
                           (agent-project--ranked candidates "beta - Beta" nil))
                   '("beta - Beta" "alpha - Alpha")))))

(ert-deftest agent-project-test-ordering-follows-the-response ()
  "Order candidates by the labels the model returned, keeping the rest."
  (let ((candidates (list (list :label "alpha - Alpha")
                          (list :label "beta - Beta")
                          (list :label "gamma - Gamma"))))
    (should (equal (mapcar (lambda (c) (plist-get c :label))
                           (agent-project--ordered candidates "gamma, alpha"))
                   '("gamma - Gamma" "alpha - Alpha" "beta - Beta")))))

(ert-deftest agent-project-test-ordering-ignores-repeats-and-blanks ()
  "Offer each candidate once and ignore an empty name in the response."
  (let ((candidates (list (list :label "alpha - Alpha")
                          (list :label "beta - Beta"))))
    (should (equal (mapcar (lambda (c) (plist-get c :label))
                           (agent-project--ordered candidates "beta, beta, "))
                   '("beta - Beta" "alpha - Alpha")))))

(ert-deftest agent-project-test-ordering-keeps-colliding-labels-apart ()
  "Keep the model's order when one label is the start of another."
  (let ((candidates (list (list :label "agent-project")
                          (list :label "agent"))))
    (should (equal (mapcar (lambda (c) (plist-get c :label))
                           (agent-project--ordered candidates
                                                   "agent, agent-project"))
                   '("agent" "agent-project")))))

(ert-deftest agent-project-test-ordering-takes-the-shortest-prefix-match ()
  "Resolve a truncated name to the shortest label it starts."
  (let ((candidates (list (list :label "ml-safety-review")
                          (list :label "ml-safety"))))
    (should (equal (mapcar (lambda (c) (plist-get c :label))
                           (agent-project--ordered candidates "ml-saf"))
                   '("ml-safety" "ml-safety-review")))))

(ert-deftest agent-project-test-ordering-ignores-an-invented-label ()
  "Leave the order alone when the response names no candidate at all."
  (let ((candidates (list (list :label "alpha - Alpha")
                          (list :label "beta - Beta"))))
    (should (equal (mapcar (lambda (c) (plist-get c :label))
                           (agent-project--ordered candidates "zeta"))
                   '("alpha - Alpha" "beta - Beta")))))

;;;; Obsolete names

(defconst agent-project-test--source-directory
  (file-name-directory
   (directory-file-name
    (file-name-directory (or load-file-name buffer-file-name))))
  "Directory holding the sources under test.")

(defconst agent-project-test--preload-form
  '(progn
     (setq agent-epoch-projects-root "/set/before/load/")
     (setq agent-claude-act-on-slack-message-model 'chained)
     (let ((custom--inhibit-theme-enable nil))
       (deftheme use-package)
       (enable-theme 'use-package)
       (custom-theme-set-variables
        'use-package
        '(agent-act-on-slack-message-backend "Themed" nil nil "use-package")))
     (require 'agent-project)
     (prin1 (list agent-project-registry-root
                  agent-project-ranking-model
                  agent-project-ranking-backend)))
  "Form a child Emacs evaluates to set obsolete names before loading.
The third setting is written the way `use-package' writes a `:custom'
entry, which is a theme setting made at startup rather than when the
package loads.")

(ert-deftest agent-project-test-obsolete-names-carry-a-value-set-before-loading ()
  "Carry settings made on obsolete names before this file is loaded.
A user sets an option before the package that owns it loads, so the
renamings are declared above the options they rename; declared below
them, `defvaralias' would find the new name bound and drop the value."
  (with-temp-buffer
    (should (zerop (call-process
                    (expand-file-name invocation-name invocation-directory)
                    nil t nil "--batch" "-Q"
                    "-L" agent-project-test--source-directory
                    "--eval" (format "%S" agent-project-test--preload-form))))
    (should (equal (read (buffer-string))
                   '("/set/before/load/" chained "Themed")))))

(defun agent-project-test--load-warnings (form)
  "Return what a child Emacs warns about while evaluating FORM.
The child loads the sources under test with nothing else in its
configuration, so the only warnings it can report are this package's."
  (let ((stderr (make-temp-file "agent-project-test-warnings"))
        (emacs (expand-file-name invocation-name invocation-directory))
        (source agent-project-test--source-directory))
    (unwind-protect
        (progn
          (should (zerop (call-process emacs nil (list nil stderr) nil
                                       "--batch" "-Q" "-L" source
                                       "--eval" (format "%S" form))))
          (with-temp-buffer
            (insert-file-contents stderr)
            (buffer-string)))
      (delete-file stderr))))

(ert-deftest agent-project-test-a-set-registry-file-warns-when-loading ()
  "Warn on load when the retired registry option still holds a value.
Nothing reads the option, and its obsolescence marker warns only code
that mentions it, so a configuration merely setting it would otherwise
lose its registry from routing without a message."
  (should (string-match-p
           "is obsolete and ignored"
           (agent-project-test--load-warnings
            '(progn
               (setq agent-epoch-project-registry-file "/registry.json")
               (require 'agent-project))))))

(ert-deftest agent-project-test-an-unset-registry-file-warns-about-nothing ()
  "Say nothing on load when the retired registry option is unset."
  (should-not (string-match-p
               "is obsolete and ignored"
               (agent-project-test--load-warnings '(require 'agent-project)))))

(ert-deftest agent-project-test-named-directory-ignores-case-and-separators ()
  "Find the project directory a name spells with other case and spacing.
A directory that is gone is passed over."
  (let ((root (make-temp-file "agent-project-test-named" t)))
    (unwind-protect
        (let ((present (file-name-as-directory (expand-file-name "white-glove" root)))
              (gone (file-name-as-directory (expand-file-name "White_Glove" root))))
          (make-directory present)
          (cl-letf (((symbol-function 'agent-project-candidates)
                     (lambda (_account)
                       (list (list :label "gone" :directory gone)
                             (list :label "present" :directory present)))))
            (should (equal (agent-project-named-directory "White glove") present))
            (should-not (agent-project-named-directory "White"))))
      (delete-directory root t))))

(provide 'agent-project-test)
;;; agent-project-test.el ends here
