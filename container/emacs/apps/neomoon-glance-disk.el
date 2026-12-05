;;; neomoon-glance-disk.el --- The glance's disk field, for the phone's status card -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Code:

(require 'neomoon-paths)

(defun neomoon-glance-disk ()
  "The glance field `:disk': (:free_gb N :used_pct P) of the workspace's disk."
  (list :disk
        (if-let* ((info (ignore-errors (file-system-info neomoon-root)))
                  ((> (nth 0 info) 0)))
            (list :free_gb (round (/ (nth 2 info) 1073741824.0))
                  :used_pct (round (* 100.0 (- 1 (/ (float (nth 2 info))
                                                    (nth 0 info))))))
          :null)))

(provide 'neomoon-glance-disk)
;;; neomoon-glance-disk.el ends here
