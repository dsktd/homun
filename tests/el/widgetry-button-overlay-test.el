;;; widgetry-button-overlay-test.el --- button.el overlays among widgets  -*- lexical-binding: t; -*-
(require 'ert)
(require 'button)
(require 'widgetry-core)
(require 'widgetry-buttons)

(ert-deftest widgetry-button-overlay-not-a-widget ()
  "A button.el button keeps an overlay in `button'; scans must skip it."
  (with-temp-buffer
    (insert-text-button "GNU Emacs")
    (overlay-put (make-overlay 1 3) 'button (make-overlay 1 2))
    (set-window-buffer (selected-window) (current-buffer))
    (should (null (plist-get (widgetry-buttons-measure (selected-window)) :drawn)))
    (widgetry-reflow (current-buffer))))
