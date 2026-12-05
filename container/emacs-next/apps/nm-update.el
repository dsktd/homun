;;; nm-update.el --- How far an update is: the build, the roll, each role's image -*- lexical-binding: t -*-

;; New launcher code comes with a switch on the host; the host service
;; builds the image and rolls the containers onto it.  This app only shows
;; how far that is.  Its source reads the host's own records in
;; .services/update into the document "update" when one of them changes
;; (one watch, no poll: P9): stage-state (`building <start> <n>/<m>',
;; `ready <end> <image>', `failed <end>'), staged.json (an image built and
;; not yet running), state (the last roll, with the role it stopped at)
;; and images.json (each role's image and since when).  The view `update'
;; (`nm-update' shows it in the stage region) draws them with the times
;; they carry, not ages, so it has no clock (P9), and a failed build or
;; roll is the line in the error face with where its log is (P4).
;;
;; The old Recreate button is not ported: the request it writes is taken
;; only from a spool directory that still carries the product's old name,
;; which the rename ratchet keeps out of new code.  The view says how to
;; recreate from the host instead.

;;; Code:

(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-source)
(require 'nm-region)
(require 'nm-apps)

(defun nm-update--words (file)
  "The words of the one-line state FILE, or nil when it is missing."
  (and (file-readable-p file) (split-string (string-trim (nm-source-text file)) " " t)))

(defun nm-update--json (file)
  "The JSON FILE, or nil when it is missing or does not parse."
  (and (file-readable-p file) (condition-case nil (nm-source--json file) (error nil))))

(defun nm-update--read (dir)
  "The document \"update\" of the directory DIR."
  (let ((stage (nm-update--words (expand-file-name "stage-state" dir)))
        (roll (nm-update--words (expand-file-name "state" dir)))
        (staged (nm-update--json (expand-file-name "staged.json" dir)))
        (images (nm-update--json (expand-file-name "images.json" dir))))
    `(,@(and stage `((stage (word . ,(nth 0 stage)) (at . ,(string-to-number (or (nth 1 stage) "0")))
                            (detail . ,(nth 2 stage)))))
      ,@(and roll `((roll (word . ,(nth 0 roll)) (at . ,(string-to-number (or (nth 1 roll) "0")))
                          (role . ,(nth 2 roll)) (outcome . ,(nth 3 roll)))))
      ,@(and staged `((staged (rev . ,(alist-get 'rev staged)) (built . ,(alist-get 'built staged)))))
      (roles . ,(mapcar (lambda (r) (let ((now (alist-get 'current (cdr r))))
                                      `((role . ,(symbol-name (car r))) (rev . ,(alist-get 'rev now))
                                        (time . ,(alist-get 'time now)))))
                        images)))))

(defvar nm-update-zone nil "The time zone the times are shown in; nil is local.")

(defun nm-update--time (epoch)
  "EPOCH as month-day hour:minute, or a dash."
  (if (and (numberp epoch) (> epoch 0)) (format-time-string "%m-%d %H:%M" epoch nm-update-zone) "–"))

(defun nm-update--short (rev)
  "The first seven characters of REV, or a dash."
  (if (and (stringp rev) (not (string-empty-p rev))) (substring rev 0 (min 7 (length rev))) "–"))

(defun nm-update--stage-line (doc)
  "The build of DOC as (TEXT . FACE)."
  (let* ((stage (alist-get 'stage doc)) (staged (alist-get 'staged doc))
         (at (nm-update--time (alist-get 'at stage))) (detail (alist-get 'detail stage)))
    (pcase (alist-get 'word stage)
      ("building" (cons (format "Building the image%s · since %s"
                                (if (and detail (not (equal detail "0/0"))) (format " · step %s" detail) "")
                                at)
                        'nm-pending))
      ("failed" (cons (format "The build failed %s: see update/stage.log" at) 'nm-error))
      ((guard staged)
       (cons (format "An image is staged · built %s · rev %s · the next recreate takes it"
                     (nm-update--time (alist-get 'built staged)) (nm-update--short (alist-get 'rev staged)))
             'nm-pending))
      ("ready" (cons (format "The image is built · %s" at) nil))
      (_ (cons "No build is recorded" 'nm-time)))))

(defun nm-update--roll-line (doc)
  "The last roll of DOC as (TEXT . FACE)."
  (let* ((roll (alist-get 'roll doc)) (at (nm-update--time (alist-get 'at roll)))
         (role (alist-get 'role roll))
         (note (pcase (alist-get 'outcome roll)
                 ("rolled-back" (format " · %s went back to its previous image" role))
                 ("stopped" (format " · stopped at %s, a repair is asked for" role))
                 ("gave-up" (format " · %s is down, the automatic repair gave up" role))
                 ((or 'nil "untouched") "")
                 (_ (format " · %s failed its health gate: see update/failed-%s.log" role role)))))
    (pcase (alist-get 'word roll)
      ("running" (cons (format "The containers are being recreated · since %s" at) 'nm-pending))
      ("failed" (cons (format "The last recreate failed %s%s" at note) 'nm-error))
      ("done" (cons (format "Last recreated %s%s" at note) (and (not (string-empty-p note)) 'nm-error)))
      (_ (cons "No recreate is recorded" 'nm-time)))))

(defun nm-update--nodes (_arg)
  "The lines of the view: the build, the roll, the roles, how to recreate."
  (let ((doc (nm-get "update")))
    `(("stage" . ,(nm-update--stage-line doc))
      ("roll" . ,(nm-update--roll-line doc))
      ,@(mapcar (lambda (r) (cons (concat "role/" (alist-get 'role r))
                                  (cons (format "  %-10s rev %s · since %s" (alist-get 'role r)
                                                (nm-update--short (alist-get 'rev r))
                                                (nm-update--time (alist-get 'time r)))
                                        nil)))
                (alist-get 'roles doc))
      ("how" . ("Recreate on the current image: on the host, neom container restart" . nm-time)))))

(defun nm-update--draw (data _arg)
  "The line DATA, (TEXT . FACE)."
  (concat (propertize (car data) 'face (cdr data)) "\n"))

(nm-defview update
  :reads '(("update"))
  :nodes #'nm-update--nodes
  :draw #'nm-update--draw
  :keys (define-keymap "g" #'nm-update-refresh))

(defun nm-update-refresh ()
  "Read the update records again and draw the view."
  (interactive)
  (nm-source-watch "update")
  (when (derived-mode-p 'nm-view-mode) (nm-view-render)))

(defun nm-update ()
  "Show how far the update is, in the stage region."
  (interactive)
  (nm-region-pin 'stage 'update))

(defun nm-update-start ()
  "Read the update records and follow them."
  (nm-source-watch "update"))

(nm-app nm-update
  :commands ((nm-update "u" "tools" stage))
  :sources (("update" (lambda () (nm-service-file "update")) nm-update--read))
  :points ((nm-start-hook . nm-update-start)))

(provide 'nm-update)
;;; nm-update.el ends here
