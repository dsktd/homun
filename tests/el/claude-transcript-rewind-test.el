;;; claude-transcript-rewind-test.el --- ERT: rewind cut and request -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-rewind-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-model)
(require 'claude-transcript-rewind)

(defconst claude-transcript-rewind-tests--here (file-name-directory (or load-file-name ""))
  "This file's directory.")

(defconst claude-transcript-rewind-tests--lines
  '("{\"type\":\"queue-operation\",\"sessionId\":\"old\"}"
    "{\"type\":\"user\",\"uuid\":\"u1\",\"parentUuid\":null,\"sessionId\":\"old\",\"message\":{\"role\":\"user\",\"content\":\"first\"}}"
    "{\"type\":\"assistant\",\"uuid\":\"a1\",\"parentUuid\":\"u1\",\"sessionId\":\"old\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}"
    "{\"type\":\"last-prompt\",\"leafUuid\":\"a1\",\"sessionId\":\"old\"}"
    "{\"type\":\"file-history-snapshot\",\"messageId\":\"u2\"}"
    "{\"type\":\"queue-operation\",\"sessionId\":\"old\"}"
    "{\"type\":\"user\",\"uuid\":\"u2\",\"parentUuid\":\"a1\",\"sessionId\":\"old\",\"message\":{\"role\":\"user\",\"content\":\"<channel source=\\\"cal\\\">second</channel>\"}}"
    "{\"type\":\"assistant\",\"uuid\":\"a2\",\"parentUuid\":\"u2\",\"sessionId\":\"old\"}")
  "A transcript: two turns, metadata pointing past the second message.")

(defun claude-transcript-rewind-tests--fork (dir uuid)
  "Cut the fixture in DIR before UUID; return (EXIT ID LINES ORIGINAL)."
  (let ((file (expand-file-name "old.jsonl" dir))
        (script (expand-file-name "../../container/session-fork" claude-transcript-rewind-tests--here)))
    (with-temp-file file (insert (string-join claude-transcript-rewind-tests--lines "\n") "\n"))
    (with-temp-buffer
      (let* ((exit (call-process "python3" nil '(t nil) nil "-I" script "cut" file uuid))
             (id (string-trim (buffer-string)))
             (fork (expand-file-name (concat id ".jsonl") dir)))
        (list exit id
              (and (zerop exit)
                   (mapcar (lambda (l) (json-parse-string l :object-type 'alist))
                           (with-temp-buffer (insert-file-contents fork)
                                             (split-string (buffer-string) "\n" t))))
              (with-temp-buffer (insert-file-contents file) (buffer-string)))))))

(ert-deftest claude-transcript-rewind-cut ()
  "The fork keeps what came before the message, retargets sessionId, drops what
points past the cut, and leaves the original alone."
  (let ((dir (make-temp-file "rewind" t)))
    (pcase-let ((`(,exit ,id ,lines ,original) (claude-transcript-rewind-tests--fork dir "u2")))
      (should (zerop exit))
      (should (equal (mapcar (lambda (e) (alist-get 'type e)) lines)
                     '("queue-operation" "user" "assistant" "last-prompt")))
      (should (seq-every-p (lambda (e) (equal (alist-get 'sessionId e) id)) lines))
      (should (equal original (concat (string-join claude-transcript-rewind-tests--lines "\n") "\n"))))))

(ert-deftest claude-transcript-rewind-cut-refuses ()
  "No fork before the first message, nor at an unknown or assistant uuid."
  (let ((dir (make-temp-file "rewind" t)))
    (dolist (uuid '("u1" "a1" "nope"))
      (should (= 1 (car (claude-transcript-rewind-tests--fork dir uuid)))))
    (should (= 1 (length (directory-files dir nil "\\.jsonl\\'"))))))

(ert-deftest claude-transcript-rewind-request-and-text ()
  "The request file names the message; the compose text is its words, unwrapped."
  (let* ((claude-transcript-rewind-services (file-name-as-directory (make-temp-file "svc" t)))
         (file (make-temp-file "t" nil ".jsonl"
                               (concat (string-join claude-transcript-rewind-tests--lines "\n") "\n")))
         (entry (claude-transcript-rewind--entry file "u2")))
    (make-directory (expand-file-name "manager" claude-transcript-rewind-services))
    (claude-transcript-rewind--request "manager" "u2")
    (should (equal (json-parse-string
                    (with-temp-buffer
                      (insert-file-contents (expand-file-name "manager/rewind" claude-transcript-rewind-services))
                      (buffer-string))
                    :object-type 'alist)
                   '((uuid . "u2"))))
    (should (equal (claude-transcript-rewind--text entry) "second"))))

(require 'claude-compose)

(defmacro claude-transcript-rewind-tests--at (uuid route &rest body)
  "Run BODY in a transcript of the fixture with point in the turn UUID, the file's
compose route ROUTE; `request' is the rewind request file, `draft' what was put
in the compose box, `confirm' what the question answers."
  (declare (indent 2))
  `(let* ((claude-transcript-rewind-services (file-name-as-directory (make-temp-file "svc" t)))
          (request (expand-file-name "manager/rewind" claude-transcript-rewind-services))
          (file (make-temp-file "t" nil ".jsonl"
                                (concat (string-join claude-transcript-rewind-tests--lines "\n") "\n")))
          (confirm t) (asked 0) (draft nil)
          (node (claude-transcript-node--make :key (list 'prompt ,uuid) :kind 'prompt)))
     (ignore request asked node)
     (unwind-protect
         (cl-letf (((symbol-function 'claude-compose--route-for-file) (lambda (_) ,route))
                   ((symbol-function 'claude-confirm) (lambda (&rest _) (cl-incf asked) confirm))
                   ((symbol-function 'claude-compose--show) #'ignore)
                   ((symbol-function 'claude-compose--set-input) (lambda (text) (setq draft text))))
           (make-directory (file-name-directory request) t)
           (with-temp-buffer
             (setq-local claude-transcript--file file)
             ,@body))
       (delete-file file)
       (delete-directory claude-transcript-rewind-services t))))

(ert-deftest claude-transcript-rewind-command-asks-then-requests-and-refills-the-box ()
  "R on one of your messages: after a yes the role is asked to rewind to before it and
its words are back in the compose box; a no changes nothing."
  (claude-transcript-rewind-tests--at "u2" (claude-compose-route--make :role 'manager)
    (setq confirm nil)
    (claude-transcript-rewind node)
    (should (= asked 1))
    (should-not (file-exists-p request))
    (should-not draft)
    (setq confirm t)
    (claude-transcript-rewind node)
    (should (equal (json-parse-string (with-temp-buffer (insert-file-contents request) (buffer-string))
                                      :object-type 'alist)
                   '((uuid . "u2"))))
    (should (equal draft "second"))))

(ert-deftest claude-transcript-rewind-command-refuses-without-asking ()
  "An answer of the agent, a message the file does not hold, and a transcript that is
no role's main session: refused before any question, nothing written."
  (dolist (uuid '("a1" "nope"))
    (claude-transcript-rewind-tests--at uuid (claude-compose-route--make :role 'manager)
      (should-error (claude-transcript-rewind node) :type 'user-error)
      (should (= asked 0))
      (should-not (file-exists-p request))))
  (claude-transcript-rewind-tests--at "u2" nil
    (should-error (claude-transcript-rewind node) :type 'user-error)
    (should (= asked 0))
    (should-not (file-exists-p request))
    (should-not draft)))

;;; claude-transcript-rewind-test.el ends here
