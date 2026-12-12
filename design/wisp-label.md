# Wisp label: a shader-drawn voice

Serves MISSION principles 7 (agents present), 8 (GPU first), 9 (light at rest), 12 (calm).

## Done

- Hover outlines the wisp in the frame shader (`layer_wisp`); no Elisp, no timer, no popup.
- Right-click shows a label (route B: a 5x7 pixel font as WGSL constants, the string packed into
  uniforms). `apps/neomoon-wisp-label.el`, app `wisp-label`.

## How the label works

- The `label` layer of `neomoon-gpu-fx` (ordered after the wisp). The wisp brings it along with the
  region layer only when Neomacs accepted more than the wisp layer's 8 vec4 slots
  (`neomoon-gpu-fx--no-regions` nil); otherwise there is no label layer and a right-click talks at once.
- Uniforms: `label0` = slot (-1 off), start, end (iTime), longest line; `label1`, `label2` = two lines
  of 16 characters, 4 characters per float (6-bit codes, 24 bits, exact in an f32). Codes: 0 space,
  A-Z, 0-9, a few punctuation marks; lower case is upcased, unknown characters are `?`.
- The shader places the label beside the wisp's slot (flipping to the left at the frame edge), so it
  follows the wisp; dots are 2 px at 1x and 3 px at 2x, each a soft round dot with a glow and a faint
  dark pool under it; fade in 0.3 s, hold, fade out 0.7 s; 4 s in all.
- Elisp writes three uniforms when the label starts and one when it ends early. No timer: a label
  that runs out is simply past its end time on the shader's clock.

## Click rule

Right-click on a wisp runs `neomoon-wisp-click-functions`. `neomoon-wisp-label-click`: if that wisp's
label is not showing, show it and do not talk; if it is showing (4 s window), end it and let talk
open. So label first, a second right-click talks; with no label layer, the first click talks.
