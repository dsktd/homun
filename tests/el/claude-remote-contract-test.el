;;; claude-remote-contract-test.el --- What the gateway sends the phone, read by the phone's Elisp -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-remote-contract-test.el
;; The fixtures in tests/contract/*.json are recorded by the gateway's Go test
;; (container/neomoon-gateway/contract_test.go); this file feeds them to the phone's code, so a change
;; on either side fails here or there.  A deliberate change: re-record there (CONTRACT_UPDATE=1).

(require 'ert)
(require 'cl-lib)
(require 'claude-remote)
(require 'claude-remote-home)
(require 'claude-remote-update)
(require 'neomoon-agent-steps)
(require 'claude-task-detail)

(defconst contract-test--root
  (locate-dominating-file (or load-file-name buffer-file-name default-directory) "container"))

(defun contract-test--fixture (name)
  "The recorded fixture NAME as a plist."
  (with-temp-buffer
    (insert-file-contents (expand-file-name (format "tests/contract/%s.json" name) contract-test--root))
    (json-parse-string (buffer-string) :object-type 'plist :array-type 'list :null-object nil)))

(defun contract-test--body (entry)
  "The body of a recorded reply ENTRY (a plist of :status :type :body), parsed as the phone
parses a JSON reply."
  (claude-remote--json (plist-get entry :body)))

;; The phone's updater is the init.el block: evaluate every form but its start call.
(with-temp-buffer
  (insert-file-contents (expand-file-name "container/emacs/homun-init.el" contract-test--root))
  (goto-char (point-min))
  (condition-case nil
      (while t (let ((form (read (current-buffer)))) (unless (equal form '(homun-start)) (eval form t))))
    (end-of-file nil)))

(defun contract-test--events ()
  (car (claude-remote--parse-events (plist-get (contract-test--fixture "stream") :sse))))

;;; The event stream

(ert-deftest contract-stream-events-parse ()
  "The stream parses into one event per record, each with an id, and the data of a record
carries its kind, source and data."
  (let ((events (contract-test--events)) kinds)
    (should (= (length events) (plist-get (contract-test--fixture "stream") :events)))
    (dolist (e events)
      (should (string-match-p "\\`[0-9]+-[0-9]+\\'" (alist-get 'id e)))
      (let ((rec (claude-remote--json (alist-get 'data e))))
        (should (equal (plist-get rec :kind) (alist-get 'event e)))
        (should (stringp (plist-get rec :source)))
        (should (plist-member rec :data))
        (push (plist-get rec :kind) kinds)))
    (should (equal (sort (copy-sequence kinds) #'string<)
                   '("bus" "closed" "glance" "live" "reload" "scene" "transcript" "widget")))))

(ert-deftest contract-stream-every-kind-has-a-handler ()
  "A record kind the gateway sends is handled by the phone, never counted as unhandled."
  (dolist (e (contract-test--events))
    (should (alist-get (alist-get 'event e) claude-remote--handlers nil nil #'equal))))

(ert-deftest contract-stream-reset-event ()
  (let ((e (car (car (claude-remote--parse-events (plist-get (contract-test--fixture "stream") :reset))))))
    (should (equal (alist-get 'event e) "reset"))
    (should (alist-get 'id e))))

(ert-deftest contract-stream-records-reach-their-handlers ()
  "Each record, handled as the phone handles a live one, reaches its handler with the data
the phone reads, and no handler signals."
  (let ((claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote-unhandled nil)
        (claude-phone-glance nil) (claude-phone-glance-time nil)
        (claude-remote--tails nil) got)
    (push (cons (expand-file-name (claude-bus-path "user" "inbox.jsonl")) (lambda (d) (push (list 'bus d) got)))
          claude-remote--tails)
    (cl-letf (((symbol-function 'claude-remote--approve-scene)
               (lambda (scene data) (push (list 'scene scene (alist-get 'root data) (alist-get 'owner_role data)) got)))
              ((symbol-function 'claude-remote--approve-closed) (lambda (scene) (push (list 'closed scene) got)))
              ((symbol-function 'claude-remote--widget) (lambda (data) (push (list 'widget data) got)))
              ((symbol-function 'claude-remote--transcript) (lambda (session data) (push (list 'transcript session data) got)))
              ((symbol-function 'claude-transcript-stream-set) (lambda (data) (push (list 'live data) got)))
              ((symbol-function 'claude-remote-home-soon) #'ignore))
      (require 'claude-transcript-stream nil t)
      (cl-letf (((symbol-function 'claude-transcript-stream-set) (lambda (data) (push (list 'live data) got))))
        (dolist (e (contract-test--events))
          (claude-remote--event e))))
    (let ((by (lambda (k) (cdr (assq k got)))))
      (should (equal (plist-get (car (funcall by 'bus)) :msg) "one"))
      (should (equal (nth 0 (funcall by 'scene)) "note"))
      (should (equal (nth 2 (funcall by 'scene)) "cal"))
      (should (equal (car (funcall by 'closed)) "note"))
      (should (equal (plist-get (car (funcall by 'widget)) :text) "[clicked ok on uuid1]"))
      (should (equal (car (funcall by 'transcript)) "sess"))
      (should (equal (plist-get (cadr (funcall by 'transcript)) :uuid) "u1"))
      (should (equal (plist-get (car (funcall by 'live)) :text) "typing")))
    (should (equal (plist-get (seq-first (plist-get claude-phone-glance :tasks)) :desc) "Fix it"))
    (should claude-phone-glance-time)
    (should-not claude-remote-unhandled)))

(ert-deftest contract-scene-parses-as-a-stage-scene ()
  "A scene record's data is what `neomoon-stage-parse' reads once the phone serializes it again."
  (let* ((rec (claude-remote--json (alist-get 'data (nth 1 (contract-test--events)))))
         (scene (neomoon-stage-parse (json-serialize (plist-get rec :data)))))
    (should (alist-get 'root scene))
    (should (equal (alist-get 'owner_role scene) "cal"))))

;;; /snapshot

(ert-deftest contract-snapshot-draws ()
  "The snapshot fills the cursor, device, roles, names, the assistant's name and the history."
  (let* ((snap (contract-test--body (contract-test--fixture-entry "snapshot")))
         (claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote--device nil)
         (claude-remote--roles nil) (claude-role-names nil) (claude-agent-name "Fallback")
         (claude-remote-state-file nil) (claude-remote--process nil) (claude-phone-glance nil)
         widgets (handled 0))
    (cl-letf (((symbol-function 'claude-remote--try)
               (lambda (_failed _method _path _body callback) (funcall callback (cons 200 snap))))
              ((symbol-function 'claude-remote--connect) #'ignore)
              ((symbol-function 'claude-remote--widget) (lambda (data) (push data widgets)))
              ((symbol-function 'claude-remote--dispatch) (lambda (&rest _) (cl-incf handled))))
      (claude-remote--snapshot nil))
    (should (equal claude-remote--cursor "42-8"))
    (should (equal (plist-get claude-remote--device :name) "neomoon-phone"))
    (should (equal claude-remote--roles '("user")))
    (should (equal (alist-get "manager" claude-role-names nil nil #'equal) "Placeholder"))
    (should (equal claude-agent-name "Placeholder"))
    (should (= handled 8))
    (should (equal (plist-get (car widgets) :id) "ok"))))

(defun contract-test--fixture-entry (name &optional key)
  "The reply entry KEY of fixture NAME; the fixture itself when KEY is nil."
  (let ((f (contract-test--fixture name)))
    (if key (plist-get f key) f)))

;;; /client, /client/manifest, /client/changes

(ert-deftest contract-client-manifest-and-frames ()
  "The updater reads the manifest and the framed files, each checked against its hash."
  (let* ((c (contract-test--fixture "client"))
         (entries (neomoon--manifest (plist-get (plist-get c :manifest) :body)))
         (frames (neomoon--frames (plist-get (plist-get c :client) :body)))
         (one (neomoon--frames (plist-get (plist-get c :files) :body))))
    (should (equal (mapcar #'cadr entries) '("claude-a.el" "claude-b.el")))
    (should (equal (mapcar #'car entries) (mapcar #'car frames)))
    (should (equal (mapcar #'cadr one) '("claude-b.el")))
    (should (equal (nth 2 (car one)) "(provide 'claude-b)\n"))
    (should (= (nth 2 (car entries)) (length (nth 2 (car frames)))))
    (should (equal (plist-get (plist-get c :manifest) :status) 200))))

(ert-deftest contract-client-changes-subjects ()
  "The commit subjects of /client/changes reach the update dialog's lines."
  (let* ((body (contract-test--body (plist-get (contract-test--fixture "client") :changes)))
         (subjects (append (plist-get body :subjects) nil)))
    (should (equal subjects '("01-02 first change")))
    (should (member "- 01-02 first change"
                    (claude-remote-update-info (list :changed 1 :subjects subjects :gateway "abc") "old")))))

;;; /agent and the api entries

(ert-deftest contract-agent-summary ()
  "The phone's agent detail reads the summary and the answer that nothing changed."
  (let* ((f (contract-test--fixture "agent-api"))
         (sum (neomoon-agent-steps-parse (plist-get (plist-get f :agent) :body)))
         (same (neomoon-agent-steps-parse (plist-get (plist-get f :agent_same) :body))))
    (should (equal (plist-get sum :title) "Fix it"))
    (should (equal (plist-get sum :type) "implementer"))
    (should (stringp (plist-get sum :rev)))
    (should (neomoon-agent-steps-done-p sum))
    (should-not (neomoon-agent-steps-same-p sum))
    (should (neomoon-agent-steps-same-p same))
    (should (equal (plist-get sum :report) "All done."))
    (should (consp (plist-get sum :steps)))
    (should (stringp (neomoon-agent-steps-step-line (car (plist-get sum :steps)))))
    (should (consp (neomoon-agent-steps-header sum (plist-get sum :last))))
    (should (= (plist-get (plist-get f :agent_unknown) :status) 404))))

(ert-deftest contract-api-replies ()
  "The api entries answer a Lisp string the phone unpacks: a body, or an error it signals."
  (let* ((f (contract-test--fixture "agent-api"))
         (ok (contract-test--body (plist-get f :api_ok)))
         (err (contract-test--body (plist-get f :api_err)))
         (denied (contract-test--body (plist-get f :api_denied)))
         (run (claude-task-detail-run-plist (claude-remote-home-api-body (plist-get ok :reply)))))
    (should (plist-get ok :ok))
    (should (equal (plist-get run :status) "running"))
    (should (equal (plist-get run :agent) "a2a9621589fa78630"))
    (should (plist-get run :known))
    (should (plist-get err :ok)) ; the gateway ran it; the error is in the reply
    (should-error (claude-remote-home-api-body (plist-get err :reply)))
    (should-not (plist-get denied :ok))
    (should (stringp (plist-get denied :error)))))

(ert-deftest contract-act-results ()
  "A taken action answers :ok, a repeated one :again."
  (let* ((f (contract-test--fixture "agent-api"))
         (first (contract-test--body (plist-get f :compose)))
         (again (contract-test--body (plist-get f :compose_again))))
    (should (plist-get first :ok))
    (should-not (plist-get first :again))
    (should (plist-get again :again))))

;;; claude-remote-contract-test.el ends here
