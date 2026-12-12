//! The popup's picture: where things are (`Layout`, in logical pixels) and how they are painted
//! into an ARGB8888 buffer (`Painter`). Nothing here talks to the compositor.

use std::collections::HashMap;

use crate::sign::COLS;
use crate::sign::View;

/// One character cell and one row of text, in logical pixels.
const CELL: u32 = 8;
const LINE: u32 = 18;
const PAD: u32 = 16;
/// Cells left of the text for the line numbers.
const GUTTER: u32 = 4;
const BUTTON_H: u32 = 36;

const BG: u32 = 0x1e1e2e;
const BOX: u32 = 0x11111b;
const BORDER: u32 = 0x585b70;
const TEXT: u32 = 0xcdd6f4;
const DIM: u32 = 0x9399b2;
const WARN: u32 = 0xf9e2af;
const BUTTON: u32 = 0x45475a;
const ALLOW: u32 = 0xa6e3a1;
const DENY: u32 = 0xf38ba8;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
}

impl Rect {
    pub fn holds(
        &self,
        x: f64,
        y: f64,
    ) -> bool {
        x >= self.x as f64 && x < (self.x + self.w) as f64 && y >= self.y as f64 && y < (self.y + self.h) as f64
    }
}

/// Where the parts of the popup for one view are.
#[derive(Clone, Debug)]
pub struct Layout {
    pub w: u32,
    pub h: u32,
    title_y: u32,
    origin_y: Option<u32>,
    warn_y: Option<u32>,
    text: Rect,
    note_y: Option<u32>,
    pub later: Rect,
    pub deny: Rect,
    /// The Allow button; None when the view is not complete.
    pub allow: Option<Rect>,
}

impl Layout {
    pub fn new(view: &View) -> Self {
        let w = PAD * 2 + (GUTTER + COLS as u32) * CELL + 16;
        let mut y = PAD;
        let mut row = |on: bool| {
            let at = y;
            if on {
                y += LINE + 4;
            }
            on.then_some(at)
        };
        let title_y = row(true).unwrap_or(PAD);
        let origin_y = row(!view.origin.is_empty());
        let warn_y = row(view.spelled > 0);
        let text = Rect { x: PAD, y: y + 4, w: w - PAD * 2, h: view.rows.len().max(3) as u32 * LINE + 16 };
        y = text.y + text.h + 8;
        let note_y = (!view.complete).then_some(y);
        if note_y.is_some() {
            y += (LINE + 2) * 2;
        }
        y += 8;
        let button = |x, w| Rect { x, y, w, h: BUTTON_H };
        // Allow sits apart from the other two, so a slip from one does not reach it.
        let allow = view.complete.then(|| button(w - PAD - 220, 220));
        Self {
            w,
            h: y + BUTTON_H + PAD,
            title_y,
            origin_y,
            warn_y,
            text,
            note_y,
            later: button(PAD, 110),
            deny: button(PAD + 122, 110),
            allow,
        }
    }
}

/// What changes while a popup is up.
pub struct Frame {
    /// Seconds until the ask expires.
    pub left: i64,
    /// Whether presses count yet (`hold::ARM_MS`).
    pub armed: bool,
    /// The hold on Allow, 0 to 1.
    pub progress: f32,
}

/// Rasterizes one monospace font, at any scale, onto the popup's character grid.
pub struct Painter {
    font: fontdue::Font,
    /// The font's advance for a size of one pixel: the size that fills a cell follows from it.
    advance: f32,
    glyphs: HashMap<(char, u32), (fontdue::Metrics, Vec<u8>)>,
}

impl Painter {
    pub fn new(ttf: &[u8]) -> Result<Self, String> {
        let font = fontdue::Font::from_bytes(ttf, fontdue::FontSettings::default())?;
        let advance = font.metrics('M', 100.0).advance_width / 100.0;
        if advance <= 0.0 {
            return Err("the font has no M".into());
        }
        Ok(Self { font, advance, glyphs: HashMap::new() })
    }

    /// Whether the font can draw `c`: what it cannot is spelled out, never left blank.
    pub fn has_glyph(
        &self,
        c: char,
    ) -> bool {
        c == ' ' || self.font.lookup_glyph_index(c) != 0
    }

    /// Paints the popup into `buf` (`layout.w * scale` by `layout.h * scale`, ARGB8888).
    pub fn paint(
        &mut self,
        buf: &mut [u8],
        view: &View,
        layout: &Layout,
        frame: &Frame,
        scale: u32,
    ) {
        let mut c = Canvas { buf, w: layout.w * scale, h: layout.h * scale, scale, painter: self };
        let full = Rect { x: 0, y: 0, w: layout.w, h: layout.h };
        c.fill(full, BORDER);
        c.fill(Rect { x: 1, y: 1, w: layout.w - 2, h: layout.h - 2 }, BG);
        c.text(PAD, layout.title_y, &format!("Allow {}?", view.tool), TEXT);
        let left = format!("expires in {}:{:02}", frame.left.max(0) / 60, frame.left.max(0) % 60);
        c.text(layout.w - PAD - left.chars().count() as u32 * CELL, layout.title_y, &left, DIM);
        if let Some(y) = layout.origin_y {
            let head = "asked by, in its own words: ";
            let room = ((layout.w - PAD * 2) / CELL) as usize - head.len();
            c.text(PAD, y, &format!("{head}{}", view.origin.chars().take(room).collect::<String>()), DIM);
        }
        if let Some(y) = layout.warn_y {
            c.text(PAD, y, &format!("{} hidden or unusual spots are spelled out, as <U+XXXX> or <N spaces>", view.spelled), WARN);
        }
        c.fill(layout.text, BOX);
        for (i, row) in view.rows.iter().enumerate() {
            let y = layout.text.y + 8 + i as u32 * LINE;
            let mark = if row.first { format!("{:>3}", row.line) } else { "  +".into() };
            c.text(layout.text.x + 4, y, &mark, DIM);
            c.text(layout.text.x + 4 + GUTTER * CELL, y, &row.text, TEXT);
        }
        if let Some(y) = layout.note_y {
            c.text(PAD, y, "Not all of this request fits here, so it cannot be allowed here.", WARN);
            c.text(PAD, y + LINE + 2, "Deny it, or choose Later and answer in the terminal.", WARN);
        }
        let label = if frame.armed { TEXT } else { DIM };
        c.button(layout.later, BUTTON, 0.0, "Later", label);
        c.button(layout.deny, BUTTON, 0.0, "Deny", if frame.armed { DENY } else { DIM });
        if let Some(allow) = layout.allow {
            let text = if frame.progress > 0.0 { "Keep holding" } else { "Hold to allow" };
            c.button(allow, BUTTON, frame.progress, text, if frame.armed { ALLOW } else { DIM });
        }
    }

    fn glyph(
        &mut self,
        c: char,
        scale: u32,
    ) -> &(fontdue::Metrics, Vec<u8>) {
        let px = (CELL * scale) as f32 / self.advance;
        let font = &self.font;
        self.glyphs.entry((c, scale)).or_insert_with(|| font.rasterize(c, px))
    }
}

struct Canvas<'a> {
    buf: &'a mut [u8],
    w: u32,
    h: u32,
    scale: u32,
    painter: &'a mut Painter,
}

impl Canvas<'_> {
    /// Blends `rgb` over the buffer pixel (`x`, `y`) with coverage `a` (0 to 255).
    fn blend(
        &mut self,
        x: i64,
        y: i64,
        rgb: u32,
        a: u32,
    ) {
        if x < 0 || y < 0 || x >= self.w as i64 || y >= self.h as i64 {
            return;
        }
        let at = (y as usize * self.w as usize + x as usize) * 4;
        let Some(px) = self.buf.get_mut(at..at + 4) else { return };
        for (i, shift) in [0u32, 8, 16].into_iter().enumerate() {
            let over = (rgb >> shift) & 0xff;
            px[i] = ((over * a + px[i] as u32 * (255 - a)) / 255) as u8;
        }
        px[3] = 0xff;
    }

    fn fill(
        &mut self,
        r: Rect,
        rgb: u32,
    ) {
        let s = self.scale;
        for y in r.y * s..(r.y + r.h) * s {
            for x in r.x * s..(r.x + r.w) * s {
                self.blend(x as i64, y as i64, rgb, 255);
            }
        }
    }

    /// Draws `text` on the character grid, its row starting at logical (`x`, `y`).
    fn text(
        &mut self,
        x: u32,
        y: u32,
        text: &str,
        rgb: u32,
    ) {
        let s = self.scale;
        let baseline = ((y + LINE * 3 / 4) * s) as i64;
        for (i, c) in text.chars().enumerate() {
            let (m, bitmap) = self.painter.glyph(c, s).clone();
            let left = ((x + i as u32 * CELL) * s) as i64 + m.xmin as i64;
            let top = baseline - m.ymin as i64 - m.height as i64;
            for (j, a) in bitmap.iter().enumerate() {
                if *a > 0 {
                    self.blend(left + (j % m.width) as i64, top + (j / m.width) as i64, rgb, *a as u32);
                }
            }
        }
    }

    /// A button with its label centred; `done` (0 to 1) of it is filled with the label's colour.
    fn button(
        &mut self,
        r: Rect,
        rgb: u32,
        done: f32,
        label: &str,
        ink: u32,
    ) {
        self.fill(r, rgb);
        let filled = (r.w as f32 * done.clamp(0.0, 1.0)) as u32;
        self.fill(Rect { w: filled, ..r }, ink);
        let x = r.x + r.w.saturating_sub(label.chars().count() as u32 * CELL) / 2;
        self.text(x, r.y + (r.h - LINE) / 2, label, if done > 0.5 { BOX } else if done > 0.0 { TEXT } else { ink });
    }
}

#[cfg(test)]
mod test {
    use neomoon_core::ask::Ask;
    use serde_json::Value;
    use serde_json::json;

    use super::*;

    fn view(input: Value) -> View {
        View::new(Ask::permission("ask-01".into(), "ab".repeat(16), "Bash", &input, Value::Null, 0), &|_| true)
    }

    #[test]
    fn test_the_buttons_do_not_touch() {
        let l = Layout::new(&view(json!({"command": "ls"})));
        let allow = l.allow.expect("a complete view has Allow");
        assert!(l.later.x + l.later.w < l.deny.x);
        assert!(l.deny.x + l.deny.w + 100 < allow.x, "Allow is far from Deny");
        assert!(allow.x + allow.w <= l.w && allow.y + allow.h <= l.h);
        assert!(allow.holds(allow.x as f64, allow.y as f64));
        assert!(!allow.holds((allow.x + allow.w) as f64, allow.y as f64));
        assert!(!allow.holds(allow.x as f64 - 0.5, allow.y as f64));
    }

    #[test]
    fn threat_a_view_that_is_not_complete_has_no_allow_button() {
        let l = Layout::new(&view(json!({"command": "x\n".repeat(100)})));
        assert_eq!(l.allow, None);
        assert!(l.note_y.is_some());
    }
}
