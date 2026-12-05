;;; neomoon-backend-test.el --- ERT: the backend seam -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-backend)
(require 'neomoon-fixture)
(require 'neomoon-host)
(require 'neomoon-work)
(require 'neomoon-tree)

(defmacro neomoon-backend-test--with (backend &rest body)
  `(let ((neomoon-backend ,backend)) ,@body))

(defun neomoon-backend-test--fixture ()
  (make-neomoon-fixture
   :sessions (list (list :kind 'main :role 'manager :desc "Manager" :running t :transcript "/x/m.jsonl"))
   :tasks (list (list :kind 'job :id "j1" :running t :desc "build"))
   :caps '(ntfy)))

(ert-deftest neomoon-backend-default-is-homun ()
  (let ((neomoon-backend nil))
    (should (neomoon-homun-p (neomoon-current-backend)))))

(ert-deftest neomoon-backend-protocol-answers-from-the-fixture ()
  (neomoon-backend-test--with (neomoon-backend-test--fixture)
    (should (equal "build" (plist-get (car (neomoon-board)) :desc)))
    (should (equal '(manager) (mapcar (lambda (s) (plist-get s :role)) (neomoon-sessions))))
    (should (equal "/x/m.jsonl" (neomoon-transcript-source 'manager)))
    (should (equal "id-1" (neomoon-send "manager" "tasks-stop" "x")))
    (neomoon-approve "1-2" "allow")
    (neomoon-agent-op 'stop "a1")
    (should (equal '(("1-2" . "allow")) (neomoon-fixture-approved neomoon-backend)))
    (should (equal '((stop "a1" nil)) (neomoon-fixture-ops neomoon-backend)))))

(ert-deftest neomoon-backend-homun-has-is-the-capability-alias ()
  (neomoon-backend-test--with (neomoon-backend-test--fixture)
    (should (neomoon-has 'ntfy))
    (should-not (neomoon-has 'phone))
    (should (neomoon-capable-p 'ntfy))))

(ert-deftest neomoon-backend-board-lists-run-without-a-bus ()
  "The Work page's agents and the tree's owners read the backend, not the bus."
  (require 'claude-board)
  (neomoon-backend-test--with (neomoon-backend-test--fixture)
    (cl-letf (((symbol-function 'claude-board--read-requests) #'ignore)
              ((symbol-function 'claude-board--background-status) #'ignore)
              ((symbol-function 'claude-board--attention) #'ignore)
              ((symbol-function 'claude-board--tasks) (lambda () (error "bus read")))
              ((symbol-function 'claude-board--mains) (lambda () (error "bus read"))))
      (should (equal '("Manager" "build")
                     (mapcar (lambda (a) (plist-get a :title)) (neomoon-work-agents))))
      (should (gethash "j1" (neomoon-tree--owners))))))

(ert-deftest neomoon-backend-homun-sends-through-the-bus ()
  (let ((neomoon-backend nil) sent)
    (cl-letf (((symbol-function 'claude-bus-send) (lambda (&rest a) (setq sent a) "id")))
      (should (equal "id" (neomoon-send 'manager "tasks-stop" "m")))
      (should (equal '(manager "tasks-stop" "m") sent)))))
;;; neomoon-backend-test.el ends here
