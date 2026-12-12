;;; claude-transcript-diagram.el --- ```mermaid blocks drawn as images -*- lexical-binding: t -*-

;; A fenced block with language `mermaid' is drawn as an image on the block's label line,
;; with no action from the user.  By default (`claude-transcript-diagram-renderer' elisp)
;; neomoon-diagram.el draws flowcharts in Elisp from an idle timer, one diagram per timer, so
;; typing never waits for it.  Other diagram types go to mmdr (pure Rust, no browser, one
;; process each) when it is installed, else the plain code block stays under one dim
;; "not rendered: <kind>" line.  The source stays under the image, folded while the image
;; shows; TAB on the image toggles it.  Until the render ends a dim placeholder stands in and
;; the source is visible.  If a render fails the plain code block stays, with the error on one
;; dim line.  Without graphics or SVG support (tty, phone) the diagram is drawn in
;; box-drawing characters instead, the same way.  In Neomacs a flowchart is cards of real
;; text instead of an image (`neomoon-diagram-text' with CARDS), kept in memory for the
;; session; other diagram types stay images there.
;;
;; The SVG is themed from the default and shadow faces, and cached by the hash of source,
;; colours under `neomoon-root'/.homun/cache/diagrams/.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-diagram)

(declare-function claude-transcript--fmt-fence "claude-transcript")
(declare-function claude-transcript--fmt-code "claude-transcript")

(defcustom claude-transcript-diagram-renderer 'elisp
  "Which code draws the SVG.
`elisp' is neomoon-diagram.el (flowcharts; other types go to mmdr if installed),
`mmdr' the program, `mermaid-cli' needs a browser and 2 GiB."
  :type '(choice (const elisp) (const mmdr) (const mermaid-cli))
  :group 'claude-transcript)

(defcustom claude-transcript-diagram-command nil
  "Argv that renders a diagram, or nil for the one of the renderer.
%i is the source file, %o the SVG, %c the mermaid config and %p the
puppeteer config (headless Chromium without its sandbox)."
  :type '(choice (const nil) (repeat string))
  :group 'claude-transcript)

(defcustom claude-transcript-diagram-text-command
  '("sh" "-c" "exec mermaid-text --width \"$0\" \"$1\" > \"$2\"" "%w" "%i" "%o")
  "Argv that draws a diagram as text without graphics, or nil for the plain block.
%i is the source file, %o the text file and %w the width in columns."
  :type '(choice (const nil) (repeat string))
  :group 'claude-transcript)

(defconst claude-transcript-diagram--commands
  '((mmdr "mmdr" "-i" "%i" "-o" "%o" "-c" "%c")
    (mermaid-cli "nix" "shell" "nixpkgs#mermaid-cli" "-c" "mmdc"
                 "-i" "%i" "-o" "%o" "-c" "%c" "-p" "%p" "-b" "transparent"))
  "The argv of each renderer.")

(defun claude-transcript-diagram--argv ()
  "The argv that draws the SVG."
  (or claude-transcript-diagram-command
      (cdr (assq (if (eq claude-transcript-diagram-renderer 'elisp)
                     'mmdr
                   claude-transcript-diagram-renderer)
                 claude-transcript-diagram--commands))))

(defun claude-transcript-diagram--mode (code)
  "How CODE is drawn: `native', `external' (a program) or `none'."
  (cond (claude-transcript-diagram-command 'external)
        ((not (eq claude-transcript-diagram-renderer 'elisp)) 'external)
        ((neomoon-diagram-supported-p code) 'native)
        ((executable-find (car (claude-transcript-diagram--argv))) 'external)
        (t 'none)))

(defcustom claude-transcript-diagram-directory
  (neomoon-root-file ".homun/cache/diagrams/")
  "Where rendered diagrams are cached."
  :type 'directory
  :group 'claude-transcript)

(defcustom claude-transcript-diagram-timeout 120
  "Seconds a render may take before it is killed."
  :type 'natnum
  :group 'claude-transcript)

(defface claude-transcript-diagram-note '((t (:inherit shadow)))
  "The placeholder, the error and the note of a diagram block."
  :group 'claude-transcript)

(defvar claude-transcript-diagram--jobs (make-hash-table :test 'equal)
  "Hash of a diagram being rendered to its process.")

(defvar claude-transcript-diagram--failed (make-hash-table :test 'equal)
  "Hash of a diagram whose render failed to its one-line error.")

(defvar claude-transcript-diagram--cards (make-hash-table :test 'equal)
  "Hash of a diagram drawn as cards (Neomacs) to its string; kept for the session.")

(defvar-local claude-transcript-diagram--shown nil
  "Hashes whose source the user unfolded in this buffer.")

(defvar-keymap claude-transcript-diagram-map
  :doc "Keys on a diagram."
  "TAB" #'claude-transcript-diagram-toggle
  "<tab>" #'claude-transcript-diagram-toggle
  "<mouse-1>" #'mouse-set-point
  "<double-mouse-1>" #'claude-transcript-diagram-toggle)
(require 'widgetry-click)
(widgetry-click-bind claude-transcript-diagram-map)

(defun claude-transcript-diagram--images-p ()
  "Non-nil when this frame can show an SVG."
  (and (display-graphic-p) (image-type-available-p 'svg)))

(defun claude-transcript-diagram--colors ()
  "The (FOREGROUND BACKGROUND DIM) hex colours of the current theme."
  (list (neomoon-diagram--hex 'default :foreground "#d0d0d0")
        (neomoon-diagram--hex 'default :background "#202020")
        (neomoon-diagram--hex 'shadow :foreground "#808080")))

(defun claude-transcript-diagram--config (colors)
  "The mermaid config JSON for COLORS: no HTML labels, which SVG renderers drop."
  (pcase-let ((`(,fg ,bg ,dim) colors))
    (json-serialize
     `(:htmlLabels :false
       :theme "base"
       :flowchart (:htmlLabels :false)
       :themeVariables (:background ,bg :primaryColor ,bg :primaryTextColor ,fg
                        :primaryBorderColor ,dim :lineColor ,fg :textColor ,fg
                        :secondaryColor ,bg :tertiaryColor ,bg :noteBkgColor ,bg
                        :noteTextColor ,fg :mainBkg ,bg :edgeLabelBackground ,bg)))))

(defun claude-transcript-diagram--hash (code colors &optional tag)
  "Hash of CODE, COLORS and the TAG of whatever draws it."
  (substring (secure-hash 'sha256 (concat code "\0" (apply #'concat colors) "\0" tag))
             0 20))

(defun claude-transcript-diagram--svg (hash)
  "The cached drawing of diagram HASH: an SVG, or text when there are no images."
  (expand-file-name (concat hash (if (claude-transcript-diagram--images-p) ".svg" ".txt"))
                    claude-transcript-diagram-directory))

(defun claude-transcript-diagram--width ()
  "Columns a text diagram may use."
  (max 20 (- (frame-width) 4)))

(defun claude-transcript-diagram--symbol (hash)
  (intern (concat "claude-transcript-diagram-source:" hash)))

(defun claude-transcript-diagram--image (hash)
  (create-image (claude-transcript-diagram--svg hash) 'svg nil
                :max-width (max 200 (- (window-pixel-width) 40))
                :scale 1.0 :ascent 'center))

(defun claude-transcript-diagram--note (text hash &optional state)
  "A dim label line TEXT of diagram HASH, marked with its STATE."
  (propertize text 'face 'claude-transcript-diagram-note
              'claude-transcript-diagram hash
              'claude-transcript-diagram-state state))

(defun claude-transcript-diagram--spec (hash open)
  "Show the source of diagram HASH when OPEN, else fold it, in this buffer."
  (let ((symbol (claude-transcript-diagram--symbol hash)))
    (if open (remove-from-invisibility-spec symbol) (add-to-invisibility-spec symbol))))

(defun claude-transcript-diagram--label (hash state error)
  "The label line of diagram HASH in STATE (image, pending, failed or plain)."
  (pcase state
    ('cards (propertize (gethash hash claude-transcript-diagram--cards)
                        'claude-transcript-diagram hash 'claude-transcript-diagram-state 'cards
                        'keymap claude-transcript-diagram-map
                        'help-echo "TAB shows the source"))
    ('image (propertize " " 'display (claude-transcript-diagram--image hash)
                        'claude-transcript-diagram hash 'claude-transcript-diagram-state 'image
                        'keymap claude-transcript-diagram-map
                        'help-echo "TAB shows the source"
                        'pointer 'hand))
    ('text (propertize (string-trim-right
                        (with-temp-buffer
                          (insert-file-contents (claude-transcript-diagram--svg hash))
                          (buffer-string)))
                       'claude-transcript-diagram hash 'claude-transcript-diagram-state 'text
                       'keymap claude-transcript-diagram-map
                       'help-echo "TAB shows the source"))
    ('pending (claude-transcript-diagram--note "mermaid  rendering diagram..." hash 'pending))
    ('failed (claude-transcript-diagram--note
              (if (string-prefix-p "not rendered" error)
                  (concat "mermaid  " error)
                (format "mermaid  diagram failed: %s" error))
              hash 'failed))
    (_ (claude-transcript-diagram--note
        (or error "mermaid  no image support here, source shown") hash 'plain))))

(defun claude-transcript-diagram--drawn (&optional hash)
  "The state of finished diagram HASH here: cards (Neomacs), image, or text
without graphics."
  (cond ((and hash (gethash hash claude-transcript-diagram--cards)) 'cards)
        ((claude-transcript-diagram--images-p) 'image)
        (t 'text)))

(defun claude-transcript-diagram--cards-p (mode)
  "Non-nil when a diagram of MODE is drawn as cards of real text here."
  (and (eq mode 'native) (widgetry-scene-cards-p)))

(defun claude-transcript-diagram--oneline (text)
  (let ((line (or (car (last (split-string (string-trim (or text "")) "\n" t))) "renderer failed")))
    (truncate-string-to-width line 120 nil nil "...")))

(defun claude-transcript-diagram--stderr-process (process)
  "The pipe process of PROCESS's stderr: the other process on its buffer
\(`process-contact' does not name it)."
  (cl-find-if (lambda (p) (and (not (eq p process))
                               (eq (process-buffer p) (process-buffer process))))
              (process-list)))

(defun claude-transcript-diagram--spawn (hash code colors)
  "Start rendering CODE into the cache as diagram HASH."
  (let* ((dir claude-transcript-diagram-directory)
         (in (expand-file-name (concat hash ".mmd") dir))
         (out (claude-transcript-diagram--svg hash))
         (config (expand-file-name (concat hash ".json") dir))
         (puppeteer (expand-file-name "puppeteer.json" dir))
         (buffer (generate-new-buffer " *mermaid*" t)))
    (make-directory dir t)
    (write-region code nil in nil 'silent)
    (when (claude-transcript-diagram--images-p)
      (write-region (claude-transcript-diagram--config colors) nil config nil 'silent)
      (write-region "{\"args\":[\"--no-sandbox\",\"--disable-gpu\"]}" nil puppeteer nil 'silent))
    (let* ((argv (mapcar (lambda (arg)
                           (format-spec arg `((?i . ,in) (?o . ,out) (?c . ,config) (?p . ,puppeteer)
                                              (?w . ,(number-to-string (claude-transcript-diagram--width))))))
                         (if (claude-transcript-diagram--images-p)
                             (claude-transcript-diagram--argv)
                           claude-transcript-diagram-text-command)))
           (process (condition-case err
                        (make-process :name "mermaid" :buffer buffer :command argv
                                      :connection-type 'pipe :noquery t
                                      :sentinel (lambda (proc _event)
                                                  (claude-transcript-diagram--done proc hash))
                                      :stderr buffer)
                      (error (kill-buffer buffer)
                             (puthash hash (claude-transcript-diagram--oneline (error-message-string err))
                                      claude-transcript-diagram--failed)
                             nil))))
      (when process
        ;; Else its default sentinel adds "Process mermaid stderr finished" to the error text
        (when-let* ((err (claude-transcript-diagram--stderr-process process)))
          (set-process-sentinel err #'ignore))
        (puthash hash process claude-transcript-diagram--jobs)
        (run-at-time claude-transcript-diagram-timeout nil
                     (lambda () (when (process-live-p process) (kill-process process)))))
      process)))

(defun claude-transcript-diagram--native-spawn (hash code colors)
  "Draw CODE as diagram HASH from an idle slice, one diagram per slice."
  (let ((job (lambda () (claude-transcript-diagram--native-run hash code colors))))
    (puthash hash job claude-transcript-diagram--jobs)
    (neomoon-sched-defer job :name (cons 'diagram hash))))

(defun claude-transcript-diagram--native-run (hash code colors)
  "Draw CODE into the cache as HASH and update the buffers; with COLORS
\(\"cards\") into `claude-transcript-diagram--cards' instead, no file.
A diagram the subset cannot read goes to the external renderer if there is one."
  (let ((out (claude-transcript-diagram--svg hash)) (error nil))
    (condition-case err
        (let ((d (neomoon-diagram-parse code)))
          (if (equal colors '("cards"))
              (puthash hash (neomoon-diagram-text d t) claude-transcript-diagram--cards)
            (make-directory claude-transcript-diagram-directory t)
            (with-temp-file out
              (if (claude-transcript-diagram--images-p)
                  (svg-print (neomoon-diagram-svg d nil colors))
                (insert (neomoon-diagram-text d) "\n")))))
      (user-error (setq error (concat "not rendered: " (error-message-string err))))
      (error (setq error (claude-transcript-diagram--oneline (error-message-string err)))))
    (remhash hash claude-transcript-diagram--jobs)
    (if (and error (not (equal colors '("cards")))
             (executable-find (car (claude-transcript-diagram--argv)))
             (claude-transcript-diagram--spawn hash code colors))
        nil
      (when error
        (ignore-errors (delete-file out))
        (puthash hash error claude-transcript-diagram--failed))
      (dolist (buffer (buffer-list))
        (with-current-buffer buffer
          (claude-transcript-diagram--update hash (not error) error))))))

(defun claude-transcript-diagram--done (process hash)
  "Sentinel: PROCESS of diagram HASH ended; update every buffer showing it."
  (unless (process-live-p process)
    (remhash hash claude-transcript-diagram--jobs)
    ;; The stderr pipe is a process of its own: its last output may still be unread
    (let ((err (claude-transcript-diagram--stderr-process process)))
      (when err
        (let ((n 0))
          (while (and (process-live-p err) (< (setq n (1+ n)) 50))
            (accept-process-output err 0.1)))))
    (let* ((out (claude-transcript-diagram--svg hash))
           (ok (and (eq (process-status process) 'exit) (zerop (process-exit-status process))
                    (file-exists-p out)
                    (> (file-attribute-size (file-attributes out)) 0)))
           (error (unless ok
                    (claude-transcript-diagram--oneline
                     (with-current-buffer (process-buffer process) (buffer-string))))))
      (when (buffer-live-p (process-buffer process)) (kill-buffer (process-buffer process)))
      (unless ok
        (ignore-errors (delete-file out))
        (puthash hash error claude-transcript-diagram--failed))
      (dolist (buffer (buffer-list))
        (with-current-buffer buffer
          (claude-transcript-diagram--update hash ok error))))))

(defun claude-transcript-diagram--update (hash ok error)
  "Replace the pending label of diagram HASH here by the image or the ERROR."
  (let ((pos (point-min)) (inhibit-read-only t) (inhibit-modification-hooks t))
    (while (setq pos (text-property-any pos (point-max) 'claude-transcript-diagram hash))
      (let ((end (or (next-single-property-change pos 'claude-transcript-diagram-state)
                     (point-max))))
        (when (eq (get-text-property pos 'claude-transcript-diagram-state) 'pending)
          (save-excursion
            (goto-char pos)
            (delete-region pos end)
            (insert (claude-transcript-diagram--label hash (if ok (claude-transcript-diagram--drawn hash) 'failed) error)))
          (when ok
            (let ((from (text-property-any (point-min) (point-max)
                                           'claude-transcript-diagram-source hash)))
              (when from
                (put-text-property from (next-single-property-change
                                         from 'claude-transcript-diagram-source nil (point-max))
                                   'invisible (claude-transcript-diagram--symbol hash))))
            (claude-transcript-diagram--spec hash (member hash claude-transcript-diagram--shown))))
        (setq pos (max (1+ pos) end))))))

(defun claude-transcript-diagram-toggle ()
  "Show or fold the source of the diagram at point."
  (interactive)
  (when-let* ((hash (get-text-property (point) 'claude-transcript-diagram)))
    (if (member hash claude-transcript-diagram--shown)
        (setq claude-transcript-diagram--shown (delete hash claude-transcript-diagram--shown))
      (push hash claude-transcript-diagram--shown))
    (claude-transcript-diagram--spec hash (member hash claude-transcript-diagram--shown))))

(defun claude-transcript-diagram-format (fence code)
  "Return the text for a mermaid block with opening FENCE line and source CODE.
The closing fence is left to the caller."
  (let* ((images (claude-transcript-diagram--images-p))
         (mode (claude-transcript-diagram--mode code))
         (cards (claude-transcript-diagram--cards-p mode))
         (colors (cond (cards (list "cards"))
                       (images (claude-transcript-diagram--colors))
                       (t (list "text" (number-to-string (claude-transcript-diagram--width))))))
         (hash (claude-transcript-diagram--hash
                code colors (and (eq mode 'native)
                                 (format "elisp %s %s" (frame-char-width) (frame-char-height)))))
         (state (cond ((eq mode 'none) 'plain)
                      ((not (or images (eq mode 'native) claude-transcript-diagram-text-command))
                       'plain)
                      ((gethash hash claude-transcript-diagram--cards) 'cards)
                      ((and (not cards) (file-exists-p (claude-transcript-diagram--svg hash)))
                       (claude-transcript-diagram--drawn))
                      ((gethash hash claude-transcript-diagram--failed) 'failed)
                      (t 'pending)))
         (symbol (claude-transcript-diagram--symbol hash))
         (source (concat (claude-transcript--fmt-fence fence "mermaid")
                         (propertize (claude-transcript--fmt-code code "mermaid")
                                     'claude-transcript-code-block (string-remove-suffix "\n" code)))))
    (when (and (eq state 'pending) (not (gethash hash claude-transcript-diagram--jobs)))
      (if (eq mode 'native)
          (claude-transcript-diagram--native-spawn hash code colors)
        (claude-transcript-diagram--spawn hash code colors))
      (when (gethash hash claude-transcript-diagram--failed)
        (setq state 'failed)))
    ;; Only a drawing folds the source: the symbol is in the invisibility spec then
    (setq source (if (memq state '(image text cards))
                     (propertize source 'invisible symbol)
                   (propertize source 'claude-transcript-diagram-source hash)))
    (when (memq state '(image text cards))
      (claude-transcript-diagram--spec hash (member hash claude-transcript-diagram--shown)))
    (concat (claude-transcript-diagram--label
             hash state
             (if (eq mode 'none)
                 (format "mermaid  not rendered: %s" (neomoon-diagram-kind code))
               (gethash hash claude-transcript-diagram--failed)))
            "\n" source)))

(defun claude-transcript-diagram--fence (language fence code _raw closing)
  "The drawn mermaid block, its closing fence hidden (the point `md-fence'), else nil."
  (and (equal language "mermaid")
       (concat (claude-transcript-diagram-format fence code)
               (propertize closing 'invisible 'claude-transcript-markup))))

(provide 'claude-transcript-diagram)
;;; claude-transcript-diagram.el ends here
