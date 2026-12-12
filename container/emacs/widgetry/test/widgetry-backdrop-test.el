;;; widgetry-backdrop-test.el --- Tests for widgetry-backdrop -*- lexical-binding: t; -*-

(require 'ert)
(require 'widgetry-backdrop)

;; `features' cannot be let-bound for `featurep', so the feature is provided and removed.
(defmacro widgetry-backdrop-test--with-feature (&rest body)
  "Run BODY with `neomacs-backdrop' provided."
  `(unwind-protect (progn (provide 'neomacs-backdrop) ,@body)
     (setq features (delq 'neomacs-backdrop features))))

(ert-deftest widgetry-backdrop-inert-without-the-feature ()
  (progn
    (should-not (widgetry-backdrop-available-p))
    (dolist (n widgetry-backdrop-names)
      (should-not (widgetry-backdrop-spec n "#ff8800" 'g)))))

(ert-deftest widgetry-backdrop-spec-with-the-feature ()
  (widgetry-backdrop-test--with-feature
    (dolist (n widgetry-backdrop-names)
      (let ((spec (widgetry-backdrop-spec n "#ff8800")))
        (should (string-match-p "fn mainImage" (plist-get spec :shader)))
        (should (eq 'span (plist-get spec :extent)))
        (should-not (plist-member spec :group))
        (should (eq spec (widgetry-backdrop-spec n "#ff8800")))))
    (should (equal 'card1 (plist-get (widgetry-backdrop-spec 'calm "#00ff00" 'card1) :group)))
    (should-not (widgetry-backdrop-spec 'nope "#00ff00"))))

(ert-deftest widgetry-backdrop-every-state-has-an-entry ()
  (dolist (s '(nil doing done ok attention warn error bad idle dim other))
    (should (memq (widgetry-backdrop-for-state s) widgetry-backdrop-names))))

(provide 'widgetry-backdrop-test)
;;; widgetry-backdrop-test.el ends here
