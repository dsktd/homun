;;; neomoon-apps-test.el --- ERT for the apps loader -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-apps-test.el
(require 'ert)
(require 'neomoon-apps)

(defmacro neomoon-apps-test--with (&rest body)
  `(let ((neomoon-apps--table nil) (neomoon-apps-disabled nil)) ,@body))

(ert-deftest neomoon-apps-absent-answers-nil ()
  (neomoon-apps-test--with
   (should-not (neomoon-apps-fns 'work-nodes))
   (should-not (neomoon-apps-collect 'work-nodes))
   (should-not (neomoon-apps-data 'menu))
   (should-not (neomoon-apps-run 'start))))

(ert-deftest neomoon-apps-hooks-and-data ()
  (neomoon-apps-test--with
   (defun neomoon-apps-test--node (x) (list 'node x))
   (neomoon-app-define 'one :feature 'neomoon-apps-test-none
                       :hooks '((nodes . neomoon-apps-test--node))
                       :data '((menu . (("a" "A" ignore)))))
   (neomoon-app-define 'two :feature 'neomoon-apps-test-none
                       :hooks '((nodes . ignore))
                       :data '((menu . (("b" "B" ignore)))))
   (should (equal (neomoon-apps-collect 'nodes 1) '((node 1))))
   (should (equal (neomoon-apps-first 'nodes 2) '(node 2)))
   (should (equal (neomoon-apps-data 'menu) '(("a" "A" ignore) ("b" "B" ignore))))
   (should (equal (neomoon-apps-names) '(one two)))))

(ert-deftest neomoon-apps-disabled-app-plugs-nothing ()
  (neomoon-apps-test--with
   (let ((neomoon-apps-disabled '(one)))
     (neomoon-app-define 'one :feature 'neomoon-apps-test-none
                         :hooks '((nodes . neomoon-apps-test--never))
                         :data '((menu . (("a" "A" ignore)))))
     (should-not (neomoon-app-enabled-p 'one))
     (should-not (fboundp 'neomoon-apps-test--never))
     (should-not (neomoon-apps-fns 'nodes))
     (should-not (neomoon-apps-data 'menu))
     (should (equal (neomoon-apps-names) '(one))))))

(ert-deftest neomoon-apps-hooked-function-autoloads-its-feature ()
  (neomoon-apps-test--with
   (neomoon-app-define 'one :feature 'neomoon-apps-test-lazy
                       :hooks '((nodes . neomoon-apps-test-lazy-fn)) :commands '(neomoon-apps-test-lazy-cmd))
   (should (autoloadp (symbol-function 'neomoon-apps-test-lazy-fn)))
   (should (commandp 'neomoon-apps-test-lazy-cmd))))

(ert-deftest neomoon-apps-manifest-define-twice-replaces ()
  (neomoon-apps-test--with
   (neomoon-app-define 'one :feature 'x :data '((menu . (1))))
   (neomoon-app-define 'one :feature 'x :data '((menu . (2))))
   (should (equal (neomoon-apps-data 'menu) '(2)))))

(ert-deftest neomoon-apps-core-runs-with-every-app-absent ()
  "Core's own pages and the glance work when no manifest is loaded."
  (neomoon-apps-test--with
   (dolist (feature '(neomoon-work claude-board claude-glance neomoon-foot
                      claude-transcript-blocks neomoon-stage-store neomoon-leader neomoon-menu))
     (require feature))
   (should (listp (claude-glance-data)))
   (should (stringp (neomoon-foot-text)))
   (should (neomoon-stage-tool-specs))
   (should-not (assq 'tree (neomoon-stage-tool-specs)))))

(ert-deftest neomoon-apps-org-apps-fill-the-tools-menu ()
  "The Org apps' manifests give the tools menu its question, todo, tracker and agenda keys."
  (neomoon-apps-test--with
   (dolist (m '(dashboard questions todos tracker agenda)) (load (format "neomoon-app-%s" m) nil t))
   (let ((keys (mapcar #'car (append (neomoon-apps-data 'tools-now) (neomoon-apps-data 'tools-ask)
                                     (neomoon-apps-data 'tools-work) (neomoon-apps-data 'tools-ops)))))
     (dolist (k '("d" "q" "k" "m" "y" "x" "n" "t" "T" "a")) (should (member k keys))))))

(ert-deftest neomoon-apps-focus-falls-back-without-the-dashboard ()
  "A new frame's start page is a buffer with the dashboard app absent."
  (neomoon-apps-test--with
   (require 'claude-focus)
   (should (buffer-live-p (claude-focus--dashboard)))))

(ert-deftest neomoon-apps-transcript-draws-with-every-extra-absent ()
  "The transcript's Markdown, tool rows, key hint and node text need none of its extras."
  (neomoon-apps-test--with
   (dolist (feature '(claude-transcript claude-transcript-view claude-transcript-tools
                      claude-transcript-toolrows neomoon-iface neomoon-layout neomoon-menu))
     (require feature))
   (let ((text (claude-transcript--fmt-markdown
                (concat "Done:\n- fixed\n  ```more\n  detail\n  ```\n"
                        "```stage\nabc\n```\n```mermaid\ngraph TD\nA-->B\n```\n"
                        "![alt](http://example.invalid/a.png)\n```elisp\n(+ 1 2)\n```\n"))))
     (should (stringp text))
     (should (string-match-p "detail" text))
     (should (string-match-p "mermaid" text)))
   (should (equal (claude-transcript-tail-strip "text") "text"))
   (should (stringp (claude-transcript--fmt-tool-other
                     "Edit" '((file_path . "/tmp/a.el") (old_string . "a") (new_string . "b")))))
   (should (stringp (claude-transcript--hint)))
   (should-not (string-match-p "search" (claude-transcript--hint)))
   (should-not (neomoon-apps-first 'fold-at-point))
   (should-not (neomoon-apps-first 'source-uuid))
   (should (fboundp 'claude-transcript-focus-compose))))

(ert-deftest neomoon-apps-eager-app-defined-after-start-starts-at-once ()
  (neomoon-apps-test--with
   (let ((neomoon-apps--started nil) (started nil))
     (cl-letf (((symbol-function 'neomoon-apps--start-one) (lambda (n _f) (push n started))))
       (neomoon-app-define 'early :feature 'neomoon-apps-test-none :eager t)
       (should-not started)             ; before start: left to `neomoon-apps-start'
       (setq neomoon-apps--started t)
       (neomoon-app-define 'late :feature 'neomoon-apps-test-none :eager t)
       (neomoon-app-define 'lazy :feature 'neomoon-apps-test-none)
       (should (equal started '(late)))))))

(provide 'neomoon-apps-test)
