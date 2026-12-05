;;; neomoon-app-blocks.el --- Apps that draw fenced blocks and images in the transcript -*- lexical-binding: t -*-

;; stage (```stage blocks and scene links), more (```more folds), diagram (```mermaid) and image
;; (Markdown images).  Core's Markdown draws them through the points `md-fence', `md-fence-detail',
;; `md-inline' and `scene-embed', and the node signature through `live-texts'.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-embed :feature 'claude-transcript-stage :eager t
                    :hooks '((md-fence . claude-transcript-stage--fence)
                             (scene-embed . claude-transcript-stage-embed)
                             (live-texts . claude-transcript-stage-live-texts)))

(neomoon-app-define 'more :feature 'claude-transcript-more
                    :hooks '((md-fence-detail . claude-transcript-more--fence)))

(neomoon-app-define 'diagram :feature 'claude-transcript-diagram
                    :hooks '((md-fence . claude-transcript-diagram--fence)))

(neomoon-app-define 'image :feature 'claude-transcript-image
                    :hooks '((md-inline . claude-transcript-image-format)))

(neomoon-app-define 'code-format :feature 'claude-transcript-format
                    :hooks '((md-fence-code . claude-transcript-format-code)))

(neomoon-app-define 'code-buttons :feature 'claude-transcript-eval
                    :hooks '((md-fence-close . claude-transcript-eval--fence-close)))

(provide 'neomoon-app-blocks)
;;; neomoon-app-blocks.el ends here
