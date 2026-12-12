;;; claude-reload-redraw-test.el --- a reload's transcript redraw reads only the new  -*- lexical-binding: t; -*-

(require 'ert)
(require 'claude-transcript)
(require 'claude-reload)

(defun claude-reload-redraw-test--file (dir turns)
  "A session file in DIR with TURNS prompt and reply pairs."
  (let ((file (expand-file-name "s.jsonl" dir)))
    (with-temp-file file
      (dotimes (i turns)
        (insert (json-encode `((type . "user") (uuid . ,(format "p%d" i))
                               (message (role . "user") (content . ,(format "question %d" i)))))
                "\n"
                (json-encode `((type . "assistant") (uuid . ,(format "a%d" i))
                               (message (content . [((type . "text")
                                                     (text . ,(format "answer %d with **bold** and `code`" i)))]))))
                "\n")))
    file))

(ert-deftest claude-reload-redraw-keeps-turns ()
  "After \"more\", a reload's redraw keeps the turns shown and draws nothing again;
it costs a small part of a full render measured in the same run."
  (let* ((dir (make-temp-file "reload-redraw" t))
         (file (claude-reload-redraw-test--file dir 60))
         (claude-transcript-channel-log "/nonexistent")
         (claude-transcript-projects-directory dir)
         (claude-transcript-tail-turns 20)
         (renders 0)
         (count (lambda (&rest _) (cl-incf renders))))
    (unwind-protect
        (with-temp-buffer
          (claude-transcript-mode)
          (setq claude-transcript--file file)
          (claude-transcript-refresh 40 t)
          (let ((full (car (benchmark-call (lambda () (claude-transcript-refresh 40 t)) 3))))
            (advice-add 'claude-transcript-view--render-all :before count)
            (unwind-protect
                (let ((redraw (car (benchmark-call
                                    (lambda () (claude-reload--redraw-kind-now 'claude-transcript-mode)) 3))))
                  (should (= renders 0))
                  (should (= claude-transcript--turns 40))
                  (should (< redraw (* 0.5 full))))
              (advice-remove 'claude-transcript-view--render-all count))))
      (delete-directory dir t))))

(ert-deftest claude-reload-redraw-skips-killed-buffer ()
  "A redraw that kills a buffer still in the list does not select the dead one."
  (require 'claude-board)
  (let ((a (generate-new-buffer " rd-a")) (b (generate-new-buffer " rd-b")))
    (unwind-protect
        (progn
          (dolist (x (list a b)) (with-current-buffer x (delay-mode-hooks (claude-board-mode))))
          (cl-letf (((symbol-function 'claude-board--draw)
                     (lambda () (dolist (x (list a b))
                                  (unless (eq x (current-buffer)) (kill-buffer x))))))
            (claude-reload--redraw-kind-now 'claude-board-mode))
          (should (= 1 (length (seq-filter #'buffer-live-p (list a b))))))
      (mapc #'kill-buffer (seq-filter #'buffer-live-p (list a b))))))

;;; claude-reload-redraw-test.el ends here
