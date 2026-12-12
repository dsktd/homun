;;; nm-shim-test.el --- nm-shim against a stub of the shim socket -*- lexical-binding: t -*-

;; The stub is a Unix socket server in this Emacs.  It replays the session
;; daemon's golden states (tests/fixtures/session/*.state.json of its crate,
;; the fold of the streams) as a snapshot and deltas, and the replica must
;; equal an oracle at every cut point.  The oracle is a second, independent
;; apply on the wire form (hash tables and vectors), so the two
;; implementations check each other; the last cut is compared with the
;; daemon's own state file.

(require 'ert)
(require 'cl-lib)
(require 'nm-shim)
(require 'nm-test-stub)

(defconst nm-shim-test--fixtures
  (car (file-expand-wildcards
        (expand-file-name "../../core/*/tests/fixtures/session/"
                          (file-name-directory (or load-file-name buffer-file-name)))))
  "The directory of the golden session states.")

;;; The oracle

(defun nm-shim-test--at (node k)
  (if (hash-table-p node) (gethash k node) (aref node (string-to-number k))))

(defun nm-shim-test--put (node k v)
  (if (hash-table-p node)
      (let ((c (copy-hash-table node))) (puthash k v c) c)
    (let ((c (copy-sequence node))) (aset c (string-to-number k) v) c)))

(defun nm-shim-test--edit (node segs op value)
  "NODE with the delta applied, on the wire form."
  (let ((k (car segs)))
    (cond ((cdr segs)
           (nm-shim-test--put node k (nm-shim-test--edit (nm-shim-test--at node k)
                                                         (cdr segs) op value)))
          ((equal op "set") (nm-shim-test--put node k value))
          ((equal op "add")
           (nm-shim-test--put node k (vconcat (nm-shim-test--at node k) (vector value))))
          ((equal op "append")
           (nm-shim-test--put node k (concat (nm-shim-test--at node k) value))))))

(defun nm-shim-test--canon (x)
  "X with the keys of every decoded object in order, to compare."
  (cond ((nm-state--obj-p x)
         (sort (mapcar (lambda (c) (cons (car c) (nm-shim-test--canon (cdr c)))) x)
               (lambda (a b) (string< (car a) (car b)))))
        ((consp x) (mapcar #'nm-shim-test--canon x))
        (t x)))

(defun nm-shim-test--decoded (wire)
  (nm-shim-test--canon (nm-shim--decode (json-serialize wire))))

(defun nm-shim-test--deltas (final)
  "The deltas (OP PATH VALUE) that build the wire state FINAL from empty lists."
  (let (out (i 0))
    (cl-flet ((emit (op path v) (push (list op path v) out)))
      (seq-doseq (turn (gethash "turns" final)) (emit "add" "/turns" turn))
      (seq-doseq (b (gethash "blocks" final))
        (let ((open (copy-hash-table b)) (text (gethash "text" b)))
          (puthash "state" "open" open)
          (when (stringp text) (puthash "text" "" open))
          (emit "add" "/blocks" open)
          (when (and (stringp text) (not (string-empty-p text)))
            (let ((cut (/ (length text) 2)))
              (emit "append" (format "/blocks/%d/text" i) (substring text 0 cut))
              (emit "append" (format "/blocks/%d/text" i) (substring text cut))))
          (emit "set" (format "/blocks/%d/state" i) (gethash "state" b))
          (cl-incf i)))
      (dolist (list '("permissions" "todos" "agents"))
        (seq-doseq (x (gethash list final)) (emit "add" (concat "/" list) x)))
      (dolist (part '("usage" "stream" "session"))
        (emit "set" (concat "/" part) (gethash part final))))
    (nreverse out)))

(defun nm-shim-test--start-of (final)
  "FINAL with its lists emptied: the snapshot a replay starts from."
  (let ((s (copy-hash-table final)))
    (dolist (k '("turns" "blocks" "permissions" "todos" "agents")) (puthash k [] s))
    s))

(ert-deftest nm-shim-replica-equals-the-oracle-at-every-cut ()
  (dolist (name '("plain" "tools" "subagent" "permission" "interrupt"
                  "compaction" "restart"))
    (let* ((file (expand-file-name (concat name ".state.json") nm-shim-test--fixtures))
           (raw (with-temp-buffer (insert-file-contents file) (buffer-string)))
           (final (nm-stub-wire raw)))
      (nm-stub-with
        (let ((oracle (nm-shim-test--start-of final)) (seq 0)
              (epoch (gethash "epoch" (gethash "session" final))))
          (nm-shim-connect "r" sock)
          (nm-stub-wait (lambda () (and nm-stub-client nm-stub-got)))
          (nm-stub-say (nm-stub-snap oracle 0 epoch))
          (nm-stub-wait (lambda () (nm-get "session/r")))
          (should (equal (nm-shim-test--canon (nm-get "session/r"))
                         (nm-shim-test--decoded oracle)))
          (dolist (d (nm-shim-test--deltas final))
            (cl-incf seq)
            (setq oracle (nm-shim-test--edit oracle (cdr (split-string (nth 1 d) "/"))
                                             (nth 0 d) (nth 2 d)))
            (nm-stub-say (apply #'nm-stub-delta seq d))
            (nm-stub-wait (lambda () (= (nm-stub-seq) seq)))
            (should (equal (nm-shim-test--canon (nm-get "session/r"))
                           (nm-shim-test--decoded oracle))))
          (should (> seq 0))
          ;; the last cut is the daemon's own folded state
          (should (equal (nm-shim-test--canon (nm-get "session/r"))
                         (nm-shim-test--canon (nm-shim--decode raw))))
          (should (= (alist-get 'resyncs (nm-get "ui/shim/r")) 0)))))))

(ert-deftest nm-shim-hello-names-our-version ()
  (nm-stub-with
    (nm-shim-connect "r" sock)
    (nm-stub-wait (lambda () nm-stub-got))
    (let ((hello (car (last nm-stub-got))))
      (should (equal (alist-get 'op hello) "hello"))
      (should (equal (alist-get 'v hello) '(1)))
      (should-not (alist-get 'since hello))
      ;; and what it handles, exactly as recorded for the owner's tests
      (let ((recorded (nm-shim-test--contract "shim-client-hello")))
        (should (equal (alist-get 'kinds hello) (alist-get 'kinds recorded)))
        (should (equal (alist-get 'schema hello) (alist-get 'schema recorded)))))))

;;; The kinds contract (tracker 322)

(defconst nm-shim-test--contracts
  (expand-file-name "../contract/" (file-name-directory (or load-file-name buffer-file-name)))
  "The directory of the recorded contracts, tests/contract.")

(defun nm-shim-test--contract (name)
  "The decoded tests/contract/NAME.json."
  (with-temp-buffer
    (insert-file-contents (expand-file-name (concat name ".json") nm-shim-test--contracts))
    (nm-shim--decode (buffer-string))))

(ert-deftest nm-shim-every-kind-of-the-schema-has-a-handler-or-is-optional ()
  (let ((schema (nm-shim-test--contract "shim-kinds")) (ours (nm-shim-kinds)))
    (should (= (alist-get 'schema schema) nm-shim-schema))
    (dolist (k (alist-get 'kinds schema))
      (should (or (member (alist-get 'kind k) ours)
                  (equal (alist-get 'level k) "optional"))))
    ;; and nothing is claimed that the owner does not know
    (let ((known (mapcar (lambda (k) (alist-get 'kind k)) (alist-get 'kinds schema))))
      (dolist (kind ours) (should (member kind known))))))

(ert-deftest nm-shim-a-claimed-kind-is-a-handler-that-runs ()
  "The list is made from the tables, so a kind without a handler cannot be in it."
  (dolist (h nm-shim-handlers) (should (fboundp (cdr h))))
  (dolist (op nm-state-ops) (should (functionp (cdr op))))
  (let ((nm-shim-handlers (remq (assoc "ack" nm-shim-handlers) nm-shim-handlers))
        (nm-state-ops (remq (assq 'add nm-state-ops) nm-state-ops)))
    (should-not (member "ack" (nm-shim-kinds)))
    (should-not (member "delta.add" (nm-shim-kinds)))
    ;; and the dispatch agrees with the claim: such a delta does not fit
    (nm-state-load "k" '((blocks . nil)))
    (should-error (nm-state-apply "k" 'add '("blocks") "x") :type 'nm-state-bad)
    (nm-state-drop "k"))
  (should (equal (length (nm-shim-kinds)) (length (delete-dups (nm-shim-kinds))))))

(ert-deftest nm-shim-a-notice-or-an-error-of-the-owner-shows-on-the-link ()
  (nm-stub-with
    (nm-stub-join sock)
    (nm-stub-say "{\"type\":\"notice\",\"kind\":\"delta.add\",\"schema\":2,\"text\":\"unsupported: please update\"}")
    (nm-stub-wait (lambda () (string-match-p "please update" (nm-get "ui/shim/r" 'text))))
    (should (equal (nm-get "ui/shim/r" 'text) "the owner: delta.add unsupported: please update"))
    (should (eq (nm-get "ui/shim/r" 'state) 'live))
    (nm-stub-say "{\"type\":\"error\",\"error\":\"not json\"}")
    (nm-stub-wait (lambda () (equal (nm-get "ui/shim/r" 'text) "the owner: not json")))
    (should (= (alist-get 'resyncs (nm-get "ui/shim/r")) 0))))

(ert-deftest nm-shim-seen-delta-is-dropped ()
  (nm-stub-with
    (nm-stub-join sock)
    (let ((line (nm-stub-delta 1"append" "/blocks/0/text" "c")))
      (nm-stub-say line)
      (nm-stub-wait (lambda () (= (nm-stub-seq) 1)))
      (nm-stub-say line)
      (nm-stub-say (nm-stub-delta 2"append" "/blocks/0/text" "d"))
      (nm-stub-wait (lambda () (= (nm-stub-seq) 2)))
      (should (equal (nm-get "session/r" 'blocks 0 'text) "abcd")))))

(ert-deftest nm-shim-gap-asks-for-a-snapshot ()
  (nm-stub-with
    (nm-stub-join sock)
    (setq nm-stub-got nil)
    (nm-stub-say (nm-stub-delta 2"append" "/blocks/0/text" "x"))
    (nm-stub-wait (lambda () nm-stub-got))
    (should (equal (alist-get 'op (car nm-stub-got)) "snapshot"))
    (should (equal (nm-get "ui/shim/r" 'state) 'syncing))
    (should (string-match-p "gap" (nm-get "ui/shim/r" 'text)))
    ;; deltas that arrive before the snapshot are not applied
    (nm-stub-say (nm-stub-delta 3"append" "/blocks/0/text" "y"))
    (nm-stub-say (nm-stub-snap
                        (nm-stub-wire "{\"session\":{\"v\":1},\"blocks\":[{\"text\":\"fresh\"}]}")
                        3))
    (nm-stub-wait (lambda () (= (nm-stub-seq) 3)))
    (should (equal (nm-get "session/r" 'blocks 0 'text) "fresh"))
    (should (equal (nm-get "ui/shim/r" 'state) 'live))
    (should (= (nm-get "ui/shim/r" 'resyncs) 1))))

(ert-deftest nm-shim-delta-of-another-epoch-resyncs ()
  "After a restart seq starts again: the next seq of the old epoch is not one."
  (nm-stub-with
    (nm-stub-join sock)
    (setq nm-stub-got nil)
    (nm-stub-say (nm-stub-delta 1 "append" "/blocks/0/text" "x" "e2"))
    (nm-stub-wait (lambda () nm-stub-got))
    (should (equal (alist-get 'op (car nm-stub-got)) "snapshot"))
    (should (string-match-p "epoch" (nm-get "ui/shim/r" 'text)))
    (should (equal (nm-get "session/r" 'blocks 0 'text) "ab"))
    (should (= (nm-get "ui/shim/r" 'resyncs) 1))))

(ert-deftest nm-shim-delta-of-this-epoch-applies ()
  (nm-stub-with
    (nm-stub-join sock)
    (nm-stub-say (nm-stub-delta 1 "append" "/blocks/0/text" "x" "e1"))
    (nm-stub-wait (lambda () (= (nm-stub-seq) 1)))
    (should (equal (nm-get "session/r" 'blocks 0 'text) "abx"))))

(ert-deftest nm-shim-bad-delta-or-line-resyncs ()
  (nm-stub-with
    (nm-stub-join sock)
    (setq nm-stub-got nil)
    (nm-stub-say (nm-stub-delta 1"append" "/blocks/0/nope" "x"))
    (nm-stub-wait (lambda () nm-stub-got))
    (should (string-match-p "does not fit" (nm-get "ui/shim/r" 'text)))
    (should (equal (nm-get "session/r" 'blocks 0 'text) "ab"))
    (nm-stub-say (nm-stub-snap (nm-stub-wire "{\"session\":{\"v\":1}}") 1))
    (nm-stub-wait (lambda () (eq (nm-get "ui/shim/r" 'state) 'live)))
    (setq nm-stub-got nil)
    (nm-stub-say "this is not json")
    (nm-stub-wait (lambda () nm-stub-got))
    (should (string-match-p "not JSON" (nm-get "ui/shim/r" 'text)))
    (should (= (nm-get "ui/shim/r" 'resyncs) 2))))

(ert-deftest nm-shim-higher-version-is-refused-and-visible ()
  (nm-stub-with
    (nm-shim-connect "r" sock)
    (nm-stub-wait (lambda () (and nm-stub-client nm-stub-got)))
    (nm-stub-say (nm-stub-snap (nm-stub-wire "{\"session\":{\"v\":2}}")
                                           0 "e1" 0 2))
    (nm-stub-wait (lambda () (eq (nm-get "ui/shim/r" 'state) 'refused)))
    (should (string-match-p "refused: state v2" (nm-get "ui/shim/r" 'text)))
    (should-not (nm-get "session/r"))
    ;; and it does not reconnect
    (setq nm-stub-client nil)
    (accept-process-output nil 1.3)
    (should-not nm-stub-client)))

(ert-deftest nm-shim-new-epoch-replaces-the-document ()
  (nm-stub-with
    (nm-stub-join sock)
    (nm-stub-say (nm-stub-snap
                        (nm-stub-wire "{\"session\":{\"v\":1},\"blocks\":[]}") 0 "e2"))
    (nm-stub-wait (lambda () (null (nm-get "session/r" 'blocks))))
    (should (equal (plist-get (nm-state-meta "session/r") :epoch) "e2"))
    (should (string-match-p "new epoch" (nm-get "ui/shim/r" 'text)))
    (should (= (nm-get "ui/shim/r" 'resyncs) 1))))

(ert-deftest nm-shim-blocks-base-shifts-the-index ()
  (nm-stub-with
    (nm-shim-connect "r" sock)
    (nm-stub-wait (lambda () (and nm-stub-client nm-stub-got)))
    (nm-stub-say (nm-stub-snap
                        (nm-stub-wire "{\"session\":{\"v\":1},\"blocks\":[{\"text\":\"five\"},{\"text\":\"six\"}]}")
                        0 "e1" 5))
    (nm-stub-wait (lambda () (nm-get "session/r")))
    (nm-stub-say (nm-stub-delta 1"append" "/blocks/6/text" "!"))
    (nm-stub-say (nm-stub-delta 2"append" "/blocks/3/text" "old"))
    (nm-stub-wait (lambda () (= (nm-stub-seq) 2)))
    (should (equal (nm-get "session/r" 'blocks 1 'text) "six!"))
    (should (equal (nm-get "session/r" 'blocks 0 'text) "five"))
    (should (= (nm-get "ui/shim/r" 'resyncs) 0))))

(ert-deftest nm-shim-lines-split-across-chunks ()
  (nm-stub-with
    (nm-stub-join sock)
    (let ((line (nm-stub-delta 1"append" "/blocks/0/text" "zz")))
      (process-send-string nm-stub-client (substring line 0 20))
      (accept-process-output nil 0.1)
      (should (= (nm-stub-seq) 0))
      (process-send-string nm-stub-client (concat (substring line 20) "\n"))
      (nm-stub-wait (lambda () (= (nm-stub-seq) 1)))
      (should (equal (nm-get "session/r" 'blocks 0 'text) "abzz")))))

(ert-deftest nm-shim-reconnects-with-the-cursor ()
  (nm-stub-with
    (nm-stub-join sock)
    (nm-stub-say (nm-stub-delta 1"append" "/blocks/0/text" "c"))
    (nm-stub-wait (lambda () (= (nm-stub-seq) 1)))
    (setq nm-stub-got nil)
    (delete-process nm-stub-client)
    (nm-stub-wait (lambda () (eq (nm-get "ui/shim/r" 'state) 'down)))
    (should (equal (nm-get "session/r" 'blocks 0 'text) "abc")) ; still shown
    (nm-stub-wait (lambda () nm-stub-got)) ; after one second
    (should (equal (alist-get 'since (car (last nm-stub-got))) "e1-1"))))

(ert-deftest nm-shim-ops-carry-an-id-and-wait-for-the-ack ()
  (nm-stub-with
    (nm-stub-join sock)
    (setq nm-stub-got nil)
    (let (answers)
      (let ((id (nm-shim-send "r" '((op . "say") (text . "hi"))
                              (lambda (ok err) (push (list ok err) answers)))))
        (nm-stub-wait (lambda () nm-stub-got))
        (should (equal (alist-get 'id (car nm-stub-got)) id))
        (should (equal (alist-get 'text (car nm-stub-got)) "hi"))
        (should-not answers)
        (nm-stub-say (json-serialize `((type . "ack") (id . ,id) (ok . t))))
        (nm-stub-wait (lambda () answers))
        (should (equal answers '((t nil)))))
      (let ((id (nm-shim-send "r" '((op . "interrupt"))
                              (lambda (ok err) (push (list ok err) answers)))))
        (nm-stub-say (json-serialize `((type . "ack") (id . ,id) (ok . :false)
                                             (error . "not yet"))))
        (nm-stub-wait (lambda () (= (length answers) 2)))
        (should (equal (car answers) '(nil "not yet"))))
      ;; an op in flight when the socket drops fails visibly
      (nm-shim-send "r" '((op . "say") (text . "x")) (lambda (ok err) (push (list ok err) answers)))
      (delete-process nm-stub-client)
      (nm-stub-wait (lambda () (= (length answers) 3)))
      (should (equal (car answers) '(nil "disconnected")))
      (nm-shim-disconnect "r")
      (nm-shim-send "r" '((op . "say")) (lambda (ok err) (push (list ok err) answers)))
      (should (equal (car answers) '(nil "not connected"))))))

(ert-deftest nm-shim-an-op-keeps-the-id-it-comes-with ()
  (nm-stub-with
    (nm-stub-join sock)
    (setq nm-stub-got nil)
    (should (equal (nm-shim-send "r" '((op . "say") (id . "mine-1") (text . "hi")) #'ignore)
                   "mine-1"))
    (nm-stub-wait (lambda () nm-stub-got))
    (should (equal (alist-get 'id (car nm-stub-got)) "mine-1"))))

(ert-deftest nm-shim-missing-socket-is-shown-and-retried ()
  (nm-stub-with
    (nm-shim-connect "r" (expand-file-name "absent" dir))
    (should (equal (nm-get "ui/shim/r" 'state) 'down))
    (should (nm-get "ui/shim/r" 'text))
    (nm-shim-disconnect "r")))

(ert-deftest nm-shim-a-connection-of-an-older-definition-still-works ()
  "A client that updates in place holds records made with the slots in this order:
role socket transport proc parts backoff awaiting off resyncs why acks n doc.
Its scheduled jobs (reopen, retry) must not trip over a changed layout."
  (let* ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-shim--conns (make-hash-table :test #'equal))
         (conn (record 'nm-shim--conn "doctor" nil (nm-transport-impl) nil nil 1 nil nil 0 nil nil 0 "doctor")))
    (puthash "doctor" conn nm-shim--conns)
    (cl-letf (((symbol-function 'nm-defer) #'ignore))
      (nm-shim--lost conn "gone")
      (should (= (nm-shim--conn-backoff conn) 2))
      (should (equal (nm-get "ui/shim/doctor" 'state) 'down))
      (should (equal (nm-shim--key conn) "doctor")))))

(provide 'nm-shim-test)
;;; nm-shim-test.el ends here
