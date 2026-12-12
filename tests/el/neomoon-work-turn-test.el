;;; neomoon-work-turn-test.el --- ERT for the manager's live turn card -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-work-turn)
(require 'neomoon-work)

(defun neomoon-work-turn-test-line (obj)
  (concat (json-serialize obj) "\n"))

(ert-deftest neomoon-work-turn-reads-the-turn ()
  (let ((file (make-temp-file "turn" nil ".jsonl"))
        (neomoon-work-turn--file nil) (neomoon-work-turn--state nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (neomoon-work-turn-test-line '(:type "user" :timestamp "2026-11-29T10:00:00Z" :message (:content "old")))
                    (neomoon-work-turn-test-line '(:type "user" :timestamp "2026-11-29T10:01:00Z" :message (:content "brief")))
                    (neomoon-work-turn-test-line
                     '(:type "assistant" :timestamp "2026-11-29T10:01:05Z"
                       :message (:stop_reason "tool_use"
                                 :content [(:type "text" :text "```progress\nbriefs 1/4\n```")
                                           (:type "tool_use" :name "Agent" :input (:description "Fix A" :prompt "x"))
                                           (:type "tool_use" :name "Bash" :input (:command "ls\nmore"))])))
                    (neomoon-work-turn-test-line '(:type "user" :message (:content [(:type "tool_result")])))))
          (should (neomoon-work-turn-update file))
          (let ((s (neomoon-work-turn-state)))
            (should (plist-get s :running))
            (should (= (plist-get s :tools) 2))
            (should (equal (plist-get s :agents) '("Fix A")))
            (should (equal (plist-get s :last) '("Bash" . "ls")))
            (should (equal (plist-get s :progress) '(("briefs" 1 4 doing)))))
          (should-not (neomoon-work-turn-update file))
          (with-temp-buffer
            (insert (neomoon-work-turn-test-line
                     '(:type "assistant" :timestamp "2026-11-29T10:02:05Z"
                       :message (:stop_reason "end_turn" :content [(:type "text" :text "done")]))))
            (append-to-file (point-min) (point-max) file))
          (should (neomoon-work-turn-update file))
          (should-not (plist-get (neomoon-work-turn-state) :running))
          (should (equal (neomoon-work-turn--elapsed (neomoon-work-turn-state) 0) "1m 05s")))
      (delete-file file))))

(ert-deftest neomoon-work-turn-real-record-shapes ()
  "As the manager's transcript writes them: one content item per assistant record,
a thinking record carrying the tool_use stop reason, a turn opened by a meta
agent message, a meta reminder inside the turn, and results in records of their own."
  (let ((file (make-temp-file "turn" nil ".jsonl"))
        (neomoon-work-turn--file nil) (neomoon-work-turn--state nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (r '((:type "assistant" :isSidechain :false :timestamp "2026-11-29T10:00:00Z"
                          :message (:stop_reason "end_turn" :content [(:type "text" :text "earlier")]))
                         (:type "user" :isMeta t :isSidechain :false :timestamp "2026-11-29T10:01:00Z"
                          :message (:role "user" :content "Another Claude session sent a message: x"))
                         (:type "assistant" :isSidechain :false :timestamp "2026-11-29T10:01:01Z"
                          :message (:stop_reason "tool_use" :content [(:type "thinking" :thinking "")]))
                         (:type "assistant" :isSidechain :false :timestamp "2026-11-29T10:01:02Z"
                          :message (:stop_reason "tool_use"
                                    :content [(:type "tool_use" :id "t1" :name "Bash" :input (:command "ls" :description "List"))]))
                         (:type "assistant" :isSidechain :false :timestamp "2026-11-29T10:01:02Z"
                          :message (:stop_reason "tool_use"
                                    :content [(:type "tool_use" :id "t2" :name "SendMessage" :input (:to "a1" :message "go"))]))
                         (:type "user" :isSidechain :false :timestamp "2026-11-29T10:01:03Z"
                          :message (:role "user" :content [(:type "tool_result" :tool_use_id "t1" :content "ok")]))
                         (:type "user" :isMeta t :isSidechain :false :timestamp "2026-11-29T10:01:03Z"
                          :message (:role "user" :content "<system-reminder>x</system-reminder>"))
                         (:type "user" :isSidechain :false :timestamp "2026-11-29T10:01:04Z"
                          :message (:role "user" :content [(:type "tool_result" :tool_use_id "t2" :content "ok")]))
                         (:type "assistant" :isSidechain :false :timestamp "2026-11-29T10:01:05Z"
                          :message (:stop_reason "tool_use"
                                    :content [(:type "tool_use" :id "t3" :name "Agent" :input (:description "Fix B" :prompt "p"))]))))
              (insert (neomoon-work-turn-test-line r))))
          (neomoon-work-turn-update file)
          (let ((s (neomoon-work-turn-state)))
            (should (plist-get s :running))
            (should (= (plist-get s :tools) 3))
            (should (equal (plist-get s :agents) '("Fix B")))
            (should (equal (neomoon-work-turn--elapsed s 0) "<1m"))
            (should (equal (neomoon-work-turn--elapsed (plist-put (copy-sequence s) :end (+ (plist-get s :start) 5)) 0) "5s"))
            (should (equal (neomoon-work-turn--elapsed (plist-put (copy-sequence s) :end (+ (plist-get s :start) 7300)) 0)
                           "2h 01m"))))
      (delete-file file))))
