;;; neomoon-fixture.el --- A backend with no bus, for tests -*- lexical-binding: t -*-

;; Not a test file: `require' it.  The backend answers from slots, so a view that goes
;; through the protocol runs without a bus, a role directory or homund.

(require 'cl-lib)
(require 'neomoon-backend)

(cl-defstruct (neomoon-fixture (:include neomoon-backend))
  sessions tasks caps sent approved ops)

(cl-defmethod neomoon-backend-sessions ((b neomoon-fixture)) (neomoon-fixture-sessions b))
(cl-defmethod neomoon-backend-board ((b neomoon-fixture)) (neomoon-fixture-tasks b))
(cl-defmethod neomoon-backend-transcript-source ((b neomoon-fixture) session)
  (plist-get (seq-find (lambda (s) (equal (plist-get s :role) session)) (neomoon-fixture-sessions b))
             :transcript))
(cl-defmethod neomoon-backend-send ((b neomoon-fixture) to alarm msg)
  (push (list to alarm msg) (neomoon-fixture-sent b)) "id-1")
(cl-defmethod neomoon-backend-approve ((b neomoon-fixture) id verdict)
  (push (cons id verdict) (neomoon-fixture-approved b)))
(cl-defmethod neomoon-backend-agent-op ((b neomoon-fixture) op agent &optional text)
  (push (list op agent text) (neomoon-fixture-ops b)))
(cl-defmethod neomoon-backend-capable-p ((b neomoon-fixture) capability)
  (and (memq capability (neomoon-fixture-caps b)) t))
(cl-defmethod neomoon-backend-subscribe ((_b neomoon-fixture) _topic _handler) nil)

(provide 'neomoon-fixture)
;;; neomoon-fixture.el ends here
