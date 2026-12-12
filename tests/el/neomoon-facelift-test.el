;;; neomoon-facelift-test.el --- ERT for the facelift setting -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-board)
(require 'neomoon-tools)
(require 'neomoon-facelift)

(defmacro neomoon-facelift-test--on (&rest body)
  "BODY; the facelift is the baseline, always on."
  `(progn ,@body))

(ert-deftest neomoon-facelift-is-baseline ()
  (should (memq 'neomoon-facelift custom-enabled-themes))
  (should-not (fboundp 'neomoon-facelift-mode))
  (should (advice-member-p #'neomoon-facelift--tool-row 'claude-transcript--fmt-tool)))

(ert-deftest neomoon-facelift-oled-black-ground ()
  (let ((grey (neomoon-facelift-colour 'bg)))
    (unwind-protect
        (progn (setq neomoon-facelift-oled t)
               (should (equal (face-background 'default) "#000000"))
               (setq neomoon-facelift-oled nil)
               (should (equal (face-background 'default) grey)))
      (setq neomoon-facelift-oled nil))))

(ert-deftest neomoon-facelift-manager-speaks-blue ()
  (let ((blue (neomoon-facelift-colour 'manager)))
    (should (equal (plist-get (neomoon-facelift--speaker '(:role "manager" :color "#123456")) :color) blue))
    (should (equal (plist-get (neomoon-facelift--speaker '(:role "mechanic" :color "#123456")) :color) "#123456"))))

(ert-deftest neomoon-facelift-board-session-in-role-colour ()
  (cl-letf (((symbol-function 'neomoon-tools-role-style)
             (lambda (key) (list :name key :color (if (equal key "mechanic") "#00ff00" "#ff0000"))))
            ((symbol-function 'claude-board--row) (lambda (_) nil)))
    (neomoon-facelift-test--on
     (let ((line (claude-board--section-line '(:kind main :role mechanic :desc "Bolt"))))
       (should (member '(:foreground "#00ff00") (ensure-list (get-text-property 0 'face line)))))
     (let ((line (claude-board--section-line '(:kind container :desc "box"))))
       (should-not (seq-some #'consp (ensure-list (get-text-property 0 'face line))))))))

(ert-deftest neomoon-facelift-bar-pairs-differ-only-in-colour ()
  (neomoon-facelift-test--on
   (dolist (pair '((mode-line mode-line-inactive)
                   (header-line-active header-line-inactive)))
     (dolist (attr '(:height :family))
       (should (equal (face-attribute (car pair) attr nil t)
                      (face-attribute (cadr pair) attr nil t))))
     (should (equal (plist-get (face-attribute (car pair) :box nil t) :line-width)
                    (plist-get (face-attribute (cadr pair) :box nil t) :line-width))))
   (should (equal (face-attribute 'mode-line :background nil t)
                  (face-attribute 'mode-line-inactive :background nil t)))))

(ert-deftest neomoon-facelift-mode-line-is-a-static-footer ()
  "Focus changes nothing: both mode lines carry the same attributes."
  (neomoon-facelift-test--on
   (dolist (attr '(:foreground :background :overline :box :height :family))
     (should (equal (face-attribute 'mode-line attr nil t)
                    (face-attribute 'mode-line-inactive attr nil t))))
   (should-not (face-attribute 'mode-line :overline nil t))))

(ert-deftest neomoon-facelift-reload-stacks-nothing ()
  "Loading the file again redraws nothing, keeps one theme entry and one advice each."
  (let ((redraws 0))
    (cl-letf (((symbol-function 'claude-transcript-view-refresh) (lambda (&rest _) (cl-incf redraws))))
      (dotimes (_ 2) (load (locate-library "neomoon-facelift") nil t)))
    (should (= 0 redraws))
    (should (= 1 (cl-count 'neomoon-facelift custom-enabled-themes)))
    (dolist (a neomoon-facelift--advice)
      (should (advice-member-p (nth 2 a) (nth 0 a))))))

(ert-deftest neomoon-facelift-survives-the-first-frame-theme-reload ()
  "The first-frame reload of init.el leaves the facelift on top."
  (let ((init (expand-file-name "container/emacs/init.el" (locate-dominating-file default-directory ".git")))
        (themes custom-enabled-themes) reload)
    (unwind-protect
        (progn
          (with-temp-buffer
            (insert-file-contents init)
            (search-forward "(dolist (theme (reverse custom-enabled-themes))")
            (goto-char (match-beginning 0))
            (setq reload (read (current-buffer))))
          (load-theme 'modus-vivendi t)
          (enable-theme 'neomoon-facelift)
          (eval reload t)
          (should (eq (car custom-enabled-themes) 'neomoon-facelift)))
      (mapc #'disable-theme custom-enabled-themes)
      (mapc #'enable-theme (reverse themes)))))

(ert-deftest neomoon-facelift-apply-recovers-from-a-later-theme ()
  "A theme loaded after the facelift does not lose it: its faces stay current."
  (let ((themes custom-enabled-themes))
    (unwind-protect
        (progn
          (load-theme 'modus-vivendi t)
          (neomoon-facelift-apply)
          (should (eq (car custom-enabled-themes) 'neomoon-facelift))
          (face-spec-reset-face 'default)
          (disable-theme 'neomoon-facelift)
          (load-theme 'modus-vivendi t)
          (should (eq (car custom-enabled-themes) 'neomoon-facelift))
          (should (equal (face-attribute 'default :background nil t)
                         (neomoon-facelift-colour 'bg))))
      (mapc #'disable-theme custom-enabled-themes)
      (mapc #'enable-theme (reverse themes)))))

(provide 'neomoon-facelift-test)
;;; neomoon-facelift-test.el ends here
