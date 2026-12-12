;;; neomoon-clipboard-test.el --- ERT for the clipboard choice -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-clipboard-test.el

(require 'ert)
(require 'cl-lib)
(require 'neomoon-clipboard)

(defconst neomoon-clipboard-test--filtered
  "[1.2] wl_registry@2.global(1, \"wl_compositor\", 6)\n[1.3] wl_registry@2.global(2, \"wl_data_device_manager\", 3)\n")

(defconst neomoon-clipboard-test--open
  (concat neomoon-clipboard-test--filtered
          "[1.4] wl_registry@2.global(3, \"zwlr_data_control_manager_v1\", 2)\n"))

(ert-deftest neomoon-clipboard-reads-the-globals ()
  "Only a data-control manager in the trace counts, ext or wlr."
  (should-not (neomoon-clipboard--offers-data-control-p neomoon-clipboard-test--filtered))
  (should-not (neomoon-clipboard--offers-data-control-p nil))
  (should (neomoon-clipboard--offers-data-control-p neomoon-clipboard-test--open))
  (should (neomoon-clipboard--offers-data-control-p
           "wl_registry@2.global(4, \"ext_data_control_manager_v1\", 1)")))

(defmacro neomoon-clipboard-test--with (state &rest body)
  (declare (indent 1))
  `(let ((neomoon-clipboard--data-control ,state) (calls nil))
     (cl-letf (((symbol-function 'neomoon-clipboard--probe) (lambda () (push 'probe calls)))
               ((symbol-function 'neomoon-clipboard-wl-copy) (lambda (_) (push 'wl-copy calls)))
               ((symbol-function 'neomoon-clipboard-wl-paste) (lambda () (push 'wl-paste calls) "wl"))
               ((symbol-function 'gui-select-text) (lambda (_) (push 'pgtk-copy calls)))
               ((symbol-function 'gui-selection-value) (lambda () (push 'pgtk-paste calls) "pgtk")))
       ,@body)))

(ert-deftest neomoon-clipboard-uses-wl-with-data-control ()
  (neomoon-clipboard-test--with t
    (neomoon-clipboard-cut "x")
    (should (equal (neomoon-clipboard-paste) "wl"))
    (should (equal calls '(wl-paste wl-copy)))))

(ert-deftest neomoon-clipboard-uses-pgtk-on-a-filtered-socket ()
  (neomoon-clipboard-test--with nil
    (neomoon-clipboard-cut "x")
    (should (equal (neomoon-clipboard-paste) "pgtk"))
    (should (equal calls '(pgtk-paste pgtk-copy)))))

(ert-deftest neomoon-clipboard-unknown-probes-once-and-uses-pgtk ()
  "Before the probe answers pgtk serves, and a known answer is never asked again."
  (neomoon-clipboard-test--with 'unknown
    (should (equal (neomoon-clipboard-paste) "pgtk"))
    (should (equal calls '(pgtk-paste probe))))
  (neomoon-clipboard-test--with 'probing
    (neomoon-clipboard-cut "x")
    (should (equal calls '(pgtk-copy))))
  (neomoon-clipboard-test--with t
    (neomoon-clipboard-cut "x")
    (should-not (memq 'probe calls))))

(ert-deftest neomoon-clipboard-functions-installed ()
  (should (eq interprogram-cut-function #'neomoon-clipboard-cut))
  (should (eq interprogram-paste-function #'neomoon-clipboard-paste)))

(ert-deftest neomoon-clipboard-probe-without-display-is-no ()
  "No Wayland display: the probe answers nil at once, nothing is started."
  (let ((neomoon-clipboard--data-control 'unknown) (process-environment '("A=b")))
    (neomoon-clipboard--probe)
    (should (null neomoon-clipboard--data-control))))
