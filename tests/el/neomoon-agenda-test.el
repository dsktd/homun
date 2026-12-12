;;; neomoon-agenda-test.el --- ERT for the Agenda page -*- lexical-binding: t -*-
(require 'ert)
(require 'org-super-agenda)             ; tests/el/run.sh provides it: the grouping is never skipped
(require 'neomoon-agenda)
(require 'neomoon-stage-store)

(defvar claude-todos-dir)

(defmacro neomoon-agenda-test--with (tracker todos &rest body)
  "Run BODY with the tracker file holding TRACKER and the session's todo file
TODOS (strings), no file watch, and every buffer the build made killed after."
  (declare (indent 2))
  `(let* ((dir (make-temp-file "agenda" t))
          (neomoon-work-tracker-file (expand-file-name "tracker.org" dir))
          (claude-todos-dir dir)
          (neomoon-agenda--watches nil) (neomoon-agenda--built nil)
          (before (buffer-list)))
     (unwind-protect
         (cl-letf (((symbol-function 'claude-main-session-id) (lambda () nil))
                   ((symbol-function 'neomoon-agenda--watch) #'ignore))
           (with-temp-file neomoon-work-tracker-file (insert ,tracker))
           (with-temp-file (expand-file-name "current.org" dir) (insert ,todos))
           ,@body)
       (dolist (b (buffer-list)) (unless (memq b before) (kill-buffer b)))
       (delete-directory dir t))))

(defun neomoon-agenda-test--groups ()
  "The page as the user reads it: ((HEADER (ITEM . SHOWN)...)...) in buffer order,
ITEM the trimmed line, SHOWN nil when it is folded away."
  (with-current-buffer neomoon-agenda-buffer
    (let (groups)
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (string-trim (buffer-substring-no-properties (pos-bol) (pos-eol)))))
            (cond ((get-text-property (point) 'org-super-agenda-header) (push (list line) groups))
                  ((get-text-property (point) 'org-marker)
                   (push (cons line (not (invisible-p (point)))) (cdar groups)))))
          (forward-line 1)))
      (mapcar (lambda (g) (cons (car g) (sort (cdr g) (lambda (a b) (string< (car a) (car b))))))
              (nreverse groups)))))

(defconst neomoon-agenda-test--tracker
  (concat "#+TODO: TODO NEXT DOING WAIT | DONE\n* Homun\n"
          "** WAIT ask him :x:\n** TODO a question for you\n"
          "** TODO [#A] fix it now\n** NEXT up next\n** TODO tagged :next:\n"
          "** DOING busy\n"
          "** TODO someday :later:\n** TODO " (make-string 300 ?y) "\n"
          "** DONE finished\n"))

(ert-deftest neomoon-agenda-draw-groups-and-folds ()
  "Each open item is under its group, the groups in reading order, the counts on
top, Later folded to its count, no category or tags, no line wider than the window."
  (neomoon-agenda-test--with neomoon-agenda-test--tracker "* TODO from the session\n* DONE old todo\n"
    (neomoon-agenda--draw)
    (let ((groups (neomoon-agenda-test--groups))
          (width (- (window-body-width) 4)))
      (should (equal (mapcar #'car groups) '("Waiting on you" "Now" "Doing" "Later")))
      (should (equal (alist-get "Waiting on you" groups nil nil #'equal)
                     '(("TODO a question for you" . t) ("WAIT ask him" . t))))
      (should (equal (alist-get "Now" groups nil nil #'equal)
                     '(("NEXT up next" . t) ("TODO [#A] fix it now" . t) ("TODO tagged" . t))))
      (should (equal (alist-get "Doing" groups nil nil #'equal) '(("DOING busy" . t))))
      ;; Later: the tagged one, the long one cut with an ellipsis, the session's todo; all folded
      (let ((later (alist-get "Later" groups nil nil #'equal)))
        (should (equal (mapcar #'cdr later) '(nil nil nil)))
        (should (equal (list (car (nth 0 later)) (car (nth 1 later))) '("TODO from the session" "TODO someday")))
        (should (string-match-p "\\`TODO y+…\\'" (car (nth 2 later))))
        (should (<= (string-width (car (nth 2 later))) width)))
      (with-current-buffer neomoon-agenda-buffer
        (let ((text (buffer-string)))
          (should (string-match-p "\\`Waiting on you 2  ·  Now 3  ·  Doing 1  ·  Later 3\n" text))
          (should-not (string-match-p "tracker:\\|current:\\|:x:\\|:next:\\|:later:\\|finished\\|old todo" text))
          ;; the Later heading itself stays readable
          (goto-char (point-min))
          (forward-line 1)
          (search-forward "Later")
          (should-not (invisible-p (1- (point)))))))))

(ert-deftest neomoon-agenda-empty-groups-are-left-out ()
  "A group without items has no heading and no count."
  (neomoon-agenda-test--with "* Homun\n** TODO only this\n" ""
    (neomoon-agenda--draw)
    (should (equal (neomoon-agenda-test--groups) '(("Later" ("TODO only this")))))
    (with-current-buffer neomoon-agenda-buffer
      (should (string-prefix-p "Later 1\n" (buffer-string))))))

(ert-deftest neomoon-agenda-refresh-rereads-and-keeps-the-line ()
  "g builds the page from the files as they are now, point staying on its line."
  (neomoon-agenda-test--with "#+TODO: TODO DOING | DONE\n* Homun\n** DOING first\n" ""
    (with-current-buffer (neomoon-agenda-page)
      (should (eq (lookup-key neomoon-agenda-mode-map "g") #'neomoon-agenda-refresh))
      (goto-char (point-min))
      (forward-line 2))
    (with-temp-file neomoon-work-tracker-file
      (insert "#+TODO: TODO DOING | DONE\n* Homun\n** DOING first\n** DOING second\n"))
    (with-current-buffer neomoon-agenda-buffer
      (neomoon-agenda-refresh))
    (with-current-buffer neomoon-agenda-buffer
      (should (= 3 (line-number-at-pos)))
      (should (equal (neomoon-agenda-test--groups) '(("Doing" ("DOING first" . t) ("DOING second" . t))))))))

(ert-deftest neomoon-agenda-page-builds-once-until-a-file-changes ()
  "Showing the tab again does not build again; after a change to a file it does."
  (neomoon-agenda-test--with "* Homun\n** TODO one\n" ""
    (let ((builds 0))
      (advice-add 'org-agenda :before (lambda (&rest _) (cl-incf builds)) '((name . neomoon-agenda-test)))
      (unwind-protect
          (progn
            (neomoon-agenda-page)
            (neomoon-agenda-page)
            (should (= builds 1))
            (neomoon-agenda--changed)     ; what the file watch calls
            (should (eq (neomoon-agenda-page) (get-buffer neomoon-agenda-buffer)))
            (should (= builds 2)))
        (advice-remove 'org-agenda 'neomoon-agenda-test)))))

(ert-deftest neomoon-agenda-names-the-user-as-set ()
  "The waiting group is named after `neomoon-agenda-user' and takes the items
naming them as a whole word."
  (let ((neomoon-agenda-user "Sam"))
    (neomoon-agenda-test--with "#+TODO: TODO WAIT | DONE\n* Homun\n** TODO ask Sam first\n** TODO a Samuel item\n" ""
      (neomoon-agenda--draw)
      (let ((groups (neomoon-agenda-test--groups)))
        (should (equal (alist-get "Waiting on Sam" groups nil nil #'equal) '(("TODO ask Sam first" . t))))
        (should (equal (mapcar #'car (alist-get "Later" groups nil nil #'equal)) '("TODO a Samuel item")))))))

(ert-deftest neomoon-agenda-without-files-says-so ()
  "With neither file readable the tab opens on one line saying why, and on the
agenda once a file is there.
This expected a user-error before: the tab press then opened nothing at all, so
the user was told nothing where they looked."
  (neomoon-agenda-test--with "" ""
    (delete-file neomoon-work-tracker-file)
    (delete-file (expand-file-name "current.org" claude-todos-dir))
    (with-current-buffer (neomoon-agenda-page)
      (should (equal (buffer-name) neomoon-agenda-buffer))
      (should (equal (buffer-string) "nothing here: no tracker or todo file to read\n"))
      (should (equal neomoon-stage-tab "agenda")))
    (with-temp-file neomoon-work-tracker-file (insert "* Homun\n** TODO back again\n"))
    (with-current-buffer (neomoon-agenda-page)
      (should (string-match-p "TODO back again" (buffer-string))))))
