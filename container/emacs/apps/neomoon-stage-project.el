;;; neomoon-stage-project.el --- Project scenes of the stage: panels -*- lexical-binding: t -*-

;; Scenes composed from the stage scene kit (`neomoon-stage-kit', `neomoon-stage-kit-parts').
;; `M-x neomoon-stage-project-show' picks one.

;;; Code:

(require 'homun-obsolete)

(require 'neomoon-paths)

(require 'cl-lib)
(require 'neomoon-stage-store)
(require 'neomoon-stage-kit)

(defvar neomoon-stage-project-root (neomoon-root-dir) "The workspace root the scenes read.")

(defun neomoon-stage-project--p (rel) (expand-file-name rel neomoon-stage-project-root))

(defun neomoon-stage-project--panels ()
  (let ((dir (neomoon-stage-project--p "gpui-panels/panels")) (bl (neomoon-stage-project--p ".services/buildlog/panels")))
    `((type . "col")
      (children
       ((type . "text") (text . "panels") (face . "title"))
       ((type . "text") (text . "layout of the join test fixture") (face . "dim"))
       ((type . "layout") (id . "layout") (width . 48) (rows . 7)
        (open . ,(concat dir "/src/layout.rs")) (line . 536)
        (ron . "Split(axis:Horizontal,ratio:0.5,first:Split(axis:Vertical,ratio:0.5,first:Area(1),second:Area(3)),second:Split(axis:Vertical,ratio:0.5,first:Area(2),second:Area(4)))"))
       ((type . "buildstat") (id . "build") (latest . ,bl) (width . 72))
       ((type . "tests") (id . "tests") (latest . ,bl))
       ((type . "checklist") (id . "milestones") (label . "milestones") (width . 48)
        (file . ,(concat dir "/MILESTONES.md")))
       ((type . "commits") (id . "commits") (dir . ,dir) (base . "HEAD~8") (width . 72))))))

(defconst neomoon-stage-project-scenes
  '(("panels" "panels" neomoon-stage-project--panels))
  "Scene id, title and the function that builds its spec.")

(defun neomoon-stage-project-spec (id)
  (funcall (nth 2 (assoc id neomoon-stage-project-scenes))))

;;;###autoload
(defun neomoon-stage-project-show (id)
  "Show the project scene ID (panels)."
  (interactive (list (completing-read "Project scene: " (mapcar #'car neomoon-stage-project-scenes) nil t)))
  (neomoon-stage-show "manager" id (nth 1 (assoc id neomoon-stage-project-scenes))
                    (neomoon-stage-project-spec id) "pinned")
  (unless noninteractive (neomoon-stage-display id)))

(provide 'neomoon-stage-project)
;;; neomoon-stage-project.el ends here
