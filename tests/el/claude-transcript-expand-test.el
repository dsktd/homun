;;; claude-transcript-expand-test.el --- ERT for expand on demand -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)
(require 'claude-transcript-expand)

(defvar claude-transcript-expand-test--reply
  "Plan:\n- first point\n  more of it\n- second point\n\n```sh\n- not an item\n```\n1. third\n")

(defun claude-transcript-expand-test--entry (uuid text)
  `((uuid . ,uuid) (timestamp . "2026-11-29T10:00:00Z")
    (message (role . "assistant") (content . [((type . "text") (text . ,text))]))))

(defun claude-transcript-expand-test--write (file &rest entries)
  "Append the assistant ENTRIES, built by `claude-transcript-expand-test--entry', to FILE."
  (with-temp-buffer
    (dolist (e entries) (insert (json-encode (append '((type . "assistant")) e)) "\n"))
    (write-region (point-min) (point-max) file t 'silent)))

(defun claude-transcript-expand-test--append (uuid text)
  "Add the assistant message UUID saying TEXT to the session and draw it."
  (claude-transcript-expand-test--write claude-transcript--file
                                        (claude-transcript-expand-test--entry uuid text))
  (claude-transcript--update (current-buffer)))

(defmacro claude-transcript-expand-test--with (&rest body)
  "Run BODY in a transcript buffer holding message u1."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "transcript-test-" t))
          (file (expand-file-name "s.jsonl" dir))
          (claude-transcript-channel-log "/nonexistent")
          (claude-transcript-projects-directory dir)
          (claude-transcript--widget-states (make-hash-table :test #'equal)))
     (unwind-protect
         (progn
           (with-temp-file file
             (insert (json-encode '((type . "user") (uuid . "p0") (message (role . "user") (content . "go"))))
                     "\n"))
           (claude-transcript-expand-test--write
            file (claude-transcript-expand-test--entry "u1" claude-transcript-expand-test--reply))
           (with-temp-buffer
             (claude-transcript-mode)
             (setq claude-transcript--file file)
             (claude-transcript--render claude-transcript-tail-turns t)
             ,@body))
       (delete-directory dir t))))

(ert-deftest claude-transcript-expand-items-numbered ()
  (claude-transcript-expand-test--with
    (should (= 3 (hash-table-count claude-transcript-expand--items)))
    (should (equal "first point\n  more of it"
                   (plist-get (gethash "u1#1" claude-transcript-expand--items) :text)))
    (should (equal "second point" (plist-get (gethash "u1#2" claude-transcript-expand--items) :text)))
    (should (equal "third" (plist-get (gethash "u1#3" claude-transcript-expand--items) :text)))
    (should-not (string-search "⊕" (buffer-string)))))

(ert-deftest claude-transcript-expand-marker-parse ()
  (should (equal "u1#2" (claude-transcript-expand-marker "<!-- expands u1#2 -->\nbody")))
  (should-not (claude-transcript-expand-marker "text <!-- expands u1#2 -->"))
  (should (equal "body" (claude-transcript-expand-strip "<!-- expands u1#2 -->\nbody")))
  (should (claude-transcript-expand-request-p "[expand u1#2] second point"))
  (should-not (claude-transcript-expand-request-p "please [expand u1#2]")))

(ert-deftest claude-transcript-expand-attaches-under-item ()
  (claude-transcript-expand-test--with
    (claude-transcript-expand-test--append "u2" "<!-- expands u1#2 -->\nDetail one.\nDetail two.")
    (let ((text (buffer-string)))
      ;; Drawn after the second item, before the code block, no marker shown
      (should (< (string-search "second point" text) (string-search "Detail one." text)
                 (string-search "not an item" text)))
      (should-not (string-search "expands" text))
      (should (string-search "⌄ Detail one." text)))
    ;; Folding hides the rest and flips the glyph
    (claude-transcript-expand-toggle "u1#2")
    (should (memq (intern "claude-transcript-expand-u1#2") buffer-invisibility-spec))
    (should (string-search "› Detail one." (buffer-string)))
    (claude-transcript-expand-toggle "u1#2")
    (should (string-search "⌄ Detail one." (buffer-string)))))

(ert-deftest claude-transcript-expand-lands-under-its-own-item ()
  "The expand of item 1 sits between items 1 and 2, never after later bullets."
  (claude-transcript-expand-test--with
    (claude-transcript-expand-test--append "u2" "<!-- expands u1#1 -->\nDetail one.")
    (let ((text (buffer-string)))
      (should (< (string-search "first point" text) (string-search "Detail one." text)
                 (string-search "second point" text))))))

(ert-deftest claude-transcript-expand-unknown-target-is-a-message ()
  (claude-transcript-expand-test--with
    (claude-transcript-expand-test--append "u3" "<!-- expands gone#1 -->\nOrphan text.")
    (let ((text (buffer-string)))
      (should (string-search "Orphan text." text))
      (should-not (string-search "expands" text))
      (should-not (string-search "⌄" text)))))

(ert-deftest claude-transcript-expand-request-draws-nothing ()
  (claude-transcript-expand-test--with
    (let ((before (buffer-string)) (file claude-transcript--file))
      (with-temp-buffer
        (insert (json-encode '((type . "user") (uuid . "p1")
                               (message (role . "user") (content . "[expand u1#2] second point"))))
                "\n")
        (write-region (point-min) (point-max) file t 'silent))
      (claude-transcript--update (current-buffer))
      (should (equal before (buffer-string))))))

(ert-deftest claude-transcript-expand-reattaches-on-full-render ()
  (let* ((dir (make-temp-file "transcript-test-" t))
         (file (expand-file-name "s.jsonl" dir))
         (claude-transcript-channel-log "/nonexistent")
         (claude-transcript-projects-directory dir))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (e (list `((type . "user") (uuid . "p0") (message (role . "user") (content . "go")))
                             (append '((type . "assistant"))
                                     (claude-transcript-expand-test--entry "u1" claude-transcript-expand-test--reply))
                             (append '((type . "assistant"))
                                     (claude-transcript-expand-test--entry "u2" "<!-- expands u1#1 -->\nMore."))))
              (insert (json-encode e) "\n")))
          (with-temp-buffer
            (claude-transcript-mode)
            (setq claude-transcript--file file)
            (dotimes (_ 2)
              (claude-transcript--render claude-transcript-tail-turns t)
              (let ((text (buffer-string)))
                (should (= 1 (how-many "More\\." (point-min) (point-max))))
                (should (< (string-search "first point" text) (string-search "More." text)
                           (string-search "second point" text)))))))
      (delete-directory dir t))))

;;; claude-transcript-expand-test.el ends here

(ert-deftest claude-transcript-expand-skips-more-fold ()
  (let ((claude-transcript-expand-test--reply
         "Plan:\n- first point\n\n```more\ndetail\n```\n- second point\n"))
    (claude-transcript-expand-test--with
      (should (string-search "›" (buffer-string)))
      (should (= 1 (hash-table-count claude-transcript-expand--items)))
      (should (equal "second point"
                     (plist-get (gethash "u1#1" claude-transcript-expand--items) :text))))))

(ert-deftest claude-transcript-expand-glyph-line-aligns-bullets ()
  (claude-transcript-expand-test--with
    (claude-transcript-expand-attach "<!-- expands u1#1 -->\n- **a:** x `b`\n- **c:** y\n")
    (goto-char (point-min))
    (search-forward "⌄")
    (let ((glyph (get-text-property (1- (point)) 'line-prefix))
          (next (progn (forward-line 1)
                       (get-text-property (point) 'line-prefix))))
      (should (= (string-width next) (+ 2 (string-width glyph)))))))

(ert-deftest claude-transcript-expand-keeps-markup-and-text-after ()
  (claude-transcript-expand-test--with
    (claude-transcript-expand-attach "<!-- expands u1#1 -->\n- **a:** x\n- **c:** y `z`\n")
    (goto-char (point-min))
    (search-forward "**c:**")
    ;; the bold markers of a later line of the answer stay hidden
    (let ((inv (ensure-list (get-text-property (match-beginning 0) 'invisible))))
      (should (memq 'claude-transcript-markup inv))
      (should (memq 'claude-transcript-expand-u1\#1 inv)))
    ;; the bullets of the message after the target are not in the fold
    (search-forward "second point")
    (should-not (get-text-property (match-beginning 0) 'invisible))
    (should-not (get-text-property (match-beginning 0) 'claude-transcript-expand-block))))
