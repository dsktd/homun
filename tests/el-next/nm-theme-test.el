;;; nm-theme-test.el --- the faces of the new tree -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-theme)

(defconst nm-theme-test--facelift
  (expand-file-name "../../container/emacs/neomoon-facelift.el"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "The old tree's facelift: the desktop's look, which the new tree matches.")

(ert-deftest nm-theme-faces-exist-and-inherit ()
  (dolist (f '(nm-title nm-you nm-name nm-time nm-tool nm-error nm-pending nm-note
                        nm-code nm-heading nm-bold nm-italic nm-quote nm-link nm-rule nm-table
                        nm-button nm-button-primary nm-button-danger nm-button-on nm-button-off
                        nm-status-ok nm-status-run))
    (should (facep f))
    (should (stringp (face-documentation f)))))

(ert-deftest nm-theme-palette-names-a-colour-by-role ()
  (should (color-defined-p (nm-theme-color 'accent)))
  (should (equal (nm-theme-color 'accent) (nm-theme-color 'manager)))
  (should-not (nm-theme-color 'nope)))

(ert-deftest nm-theme-faces-use-the-palette ()
  (should (equal (face-attribute 'nm-you :foreground nil t) (nm-theme-color 'you)))
  (should (equal (face-attribute 'nm-name :foreground nil t) (nm-theme-color 'manager)))
  (should (equal (face-attribute 'nm-code :background nil t) (nm-theme-color 'surf))))

(ert-deftest nm-theme-matches-the-desktop-facelift ()
  "The palette and the base faces are the facelift's: the trees cannot drift."
  (let ((custom-enabled-themes custom-enabled-themes))
    (load nm-theme-test--facelift nil t)
    (should (equal nm-theme-palette (symbol-value 'neomoon-facelift-palette)))
    (dolist (f '(tab-bar tab-bar-tab tab-bar-tab-inactive))
      (should (assq f (nm-theme-desk-specs))))
    (let ((theirs (get 'neomoon-facelift 'theme-settings)))
      (pcase-dolist (`(,face ,spec) (nm-theme-desk-specs))
        (let ((old (cl-find-if (lambda (s) (and (eq (nth 0 s) 'theme-face) (eq (nth 1 s) face)))
                               theirs)))
          (should old)
          (should (equal (list face (nth 3 old)) (list face spec))))))))

(ert-deftest nm-theme-layout-is-the-facelifts ()
  "A 3 pixel bar and a 10 pixel indent on every line; a code card on the panel grey."
  (let* ((s (nm-theme-barred (concat "a\nb") "#123456")) (bar (get-text-property 2 'line-prefix s)))
    (should (equal bar (get-text-property 0 'wrap-prefix s)))
    (should (equal (get-text-property 0 'display bar) '(space :width (3))))
    (should (equal (get-text-property 0 'face bar) '(:background "#123456")))
    (should (equal (get-text-property 1 'display bar) '(space :width (10)))))
  (should (equal nm-theme-gap "\n"))
  (with-temp-buffer
    (setq-local line-spacing nil)
    (cl-letf (((symbol-function 'nm-theme--room) (lambda (&rest _) nm-theme-room))) (nm-theme-roomy))
    (should (equal line-spacing 0.2))
    (should (equal (list left-margin-width right-margin-width) '(2 2))))
  (let ((h (nm-theme-header "Talk" "#123456" "note")))
    (should (string-search "Talk  note" h))
    (should (equal (get-text-property 0 'face h) '(:background "#123456"))))
  (should (equal (plist-get (face-attribute 'nm-code-block :box nil t) :color) (nm-theme-color 'surf)))
  (should (equal (face-attribute 'nm-board-container :background nil t) (nm-theme-color 'surf))))

(ert-deftest nm-theme-room-is-the-desktops-on-a-wide-graphic-frame ()
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'frame-width) (lambda (&rest _) 200)))
    (should (eq (nm-theme--room) nm-theme-room-desk))
    (with-temp-buffer
      (nm-theme-roomy)
      (should (equal (list line-spacing left-margin-width left-fringe-width) '(0 0 nil))))
    (let ((system-type 'android)) (should (eq (nm-theme--room) nm-theme-room))))
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'frame-width) (lambda (&rest _) 80)))
    (should (eq (nm-theme--room) nm-theme-room))))

(ert-deftest nm-theme-oled-paints-the-ground-black ()
  "The phone's OLED ground, as `neomoon-facelift-oled' in the old tree."
  (let ((old (face-background 'default)))
    (unwind-protect
        (progn
          (set-face-background 'default "#14161a")
          (let ((nm-theme-oled nil)) (nm-theme-ground))
          (should (equal (face-background 'default) "#14161a"))
          (let ((nm-theme-oled t)) (nm-theme-ground))
          (should (equal (face-background 'default) "#000000")))
      (set-face-background 'default old))))

(provide 'nm-theme-test)
;;; nm-theme-test.el ends here
