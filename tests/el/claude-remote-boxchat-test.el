;;; claude-remote-boxchat-test.el --- ERT for a box role's chat on the phone -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-remote-boxchat-test.el

(require 'ert)
(require 'cl-lib)
(require 'claude-remote-home)
(require 'neomoon-box-chat)

(defmacro claude-remote-boxchat-test--phone (&rest body)
  "BODY on the device `pad' of a gateway whose box role is `bot'."
  `(let* ((neomoon-root (make-temp-file "boxchat" t))
          (claude-remote--device '(:name "pad")) (claude-remote--boxes '("bot"))
          (claude-remote-home-role "bot") (claude-remote--seen nil) (claude-remote-unhandled nil))
     (unwind-protect (cl-letf (((symbol-function 'claude-role-name) #'identity)) ,@body)
       (when-let* ((b (get-buffer "*chat: bot*"))) (kill-buffer b))
       (delete-directory neomoon-root t))))

(defun claude-remote-boxchat-test--turn (source who text)
  (claude-remote--handle `(:kind "boxchat" :source ,source :data (:ts ,(format-time-string "%FT%T%z") :who ,who :text ,text))))

(ert-deftest claude-remote-boxchat-keeps-only-this-devices-turns ()
  (claude-remote-boxchat-test--phone
   (claude-remote-boxchat-test--turn "bot/pad" "user" "mine")
   (claude-remote-boxchat-test--turn "bot/other" "user" "theirs")
   (claude-remote-boxchat-test--turn "bot/pad" "error" "cannot reach the program")
   (with-temp-buffer
     (insert-file-contents (neomoon-box-chat-log "bot"))
     (should (string-match-p "mine" (buffer-string)))
     (should (string-match-p "cannot reach" (buffer-string)))
     (should-not (string-match-p "theirs" (buffer-string))))
   (should-not claude-remote-unhandled)))

(ert-deftest claude-remote-boxchat-talk-shows-the-chat-with-a-pending-marker ()
  (claude-remote-boxchat-test--phone
   (claude-remote-boxchat-test--turn "bot/pad" "user" "question")
   (cl-letf (((symbol-function 'claude-transcript-open-show) #'set-buffer))
     (claude-remote-home-transcript))
   (with-current-buffer "*chat: bot*"
     (should (string-match-p "question" (buffer-string)))
     (should (string-match-p "…" (buffer-string)))
     (claude-remote-boxchat-test--turn "bot/pad" "bot" "answer")
     (neomoon-store-poll (neomoon-box-chat--store "bot"))
     (neomoon-box-chat-redraw (current-buffer))
     (should (string-match-p "answer" (buffer-string)))
     (should-not (string-match-p "…" (buffer-string))))))

(provide 'claude-remote-boxchat-test)
;;; claude-remote-boxchat-test.el ends here
