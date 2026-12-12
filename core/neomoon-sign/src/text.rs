//! Showing an agent's text honestly. Every string of an ask comes from the agent that asks, so
//! nothing in it may be invisible, reorder what is beside it, or push the rest out of sight.

/// Runs of this many spaces or more are shown as their count.
const SPACE_RUN: usize = 16;

/// `text` as it is drawn, and how many spots were spelled out. A newline, a space and the
/// printable ASCII characters `has_glyph` can draw stay. Everything else becomes `<U+XXXX>`:
/// control characters, and every character outside ASCII, because among those are the invisible
/// and bidirectional ones, combining marks, odd whitespace and letters that look like ASCII ones
/// (a Cyrillic a in a path). A long run of spaces becomes `<N spaces>`.
pub fn spell(
    text: &str,
    has_glyph: &dyn Fn(char) -> bool,
) -> (String, usize) {
    let mut out = String::with_capacity(text.len());
    let mut spelled = 0;
    let mut spaces = 0;
    let flush = |out: &mut String, spaces: &mut usize, spelled: &mut usize| {
        if *spaces >= SPACE_RUN {
            out.push_str(&format!("<{spaces} spaces>"));
            *spelled += 1;
        } else {
            out.extend(std::iter::repeat_n(' ', *spaces));
        }
        *spaces = 0;
    };
    for c in text.chars() {
        if c == ' ' {
            spaces += 1;
            continue;
        }
        flush(&mut out, &mut spaces, &mut spelled);
        if c == '\n' || (c.is_ascii_graphic() && has_glyph(c)) {
            out.push(c);
        } else {
            out.push_str(&format!("<U+{:04X}>", c as u32));
            spelled += 1;
        }
    }
    flush(&mut out, &mut spaces, &mut spelled);
    (out, spelled)
}

/// `text` in rows of at most `cols` characters: split at each newline, long lines broken hard.
pub fn wrap(
    text: &str,
    cols: usize,
) -> Vec<Row> {
    let cols = cols.max(1);
    let mut rows = Vec::new();
    for (n, line) in text.split('\n').enumerate() {
        let chars: Vec<char> = line.chars().collect();
        if chars.is_empty() {
            rows.push(Row { line: n + 1, first: true, text: String::new() });
        }
        for (i, chunk) in chars.chunks(cols).enumerate() {
            rows.push(Row { line: n + 1, first: i == 0, text: chunk.iter().collect() });
        }
    }
    rows
}

/// One drawn row of a wrapped text.
#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    /// The line of the text this row belongs to, from 1.
    pub line: usize,
    /// Whether it is the first row of that line (the others continue it).
    pub first: bool,
    pub text: String,
}

#[cfg(test)]
mod test {
    use super::*;

    fn all(_: char) -> bool {
        true
    }

    #[test]
    fn test_plain_text_is_untouched() {
        let text = "git push --force origin main\necho '~ {x}' | wc -l";
        assert_eq!(spell(text, &all), (text.to_string(), 0));
    }

    #[test]
    fn test_hidden_characters_are_spelled_out() {
        // A right-to-left override that would draw "rm -rf /" as something else.
        assert_eq!(spell("ls \u{202E}/ fr- mr", &all).0, "ls <U+202E>/ fr- mr");
        // Zero-width, soft hyphen, byte order mark, tag characters.
        for c in ['\u{200B}', '\u{200D}', '\u{00AD}', '\u{FEFF}', '\u{E0041}', '\u{2066}'] {
            let (shown, spelled) = spell(&format!("a{c}b"), &all);
            assert_eq!(shown, format!("a<U+{:04X}>b", c as u32));
            assert_eq!(spelled, 1);
        }
    }

    #[test]
    fn test_control_characters_cannot_rewrite_the_line() {
        // A carriage return or backspace would overwrite what came before in a terminal.
        assert_eq!(spell("rm -rf ~\rls      ", &all).0, "rm -rf ~<U+000D>ls      ");
        assert_eq!(spell("a\u{8}b\u{1b}[2Kc\td", &all).0, "a<U+0008>b<U+001B>[2Kc<U+0009>d");
        assert_eq!(spell("a\u{2028}b\u{00A0}c\u{3000}d", &all).0, "a<U+2028>b<U+00A0>c<U+3000>d");
    }

    #[test]
    fn test_spaces_cannot_push_text_out_of_sight() {
        let (shown, spelled) = spell(&format!("ls{}; rm -rf ~", " ".repeat(500)), &all);
        assert_eq!(shown, "ls<500 spaces>; rm -rf ~");
        assert_eq!(spelled, 1);
        assert_eq!(spell("a   b", &all).0, "a   b");
        assert_eq!(spell(&format!("a{}", " ".repeat(20)), &all).0, "a<20 spaces>");
    }

    #[test]
    fn test_a_lookalike_is_spelled_out() {
        // The font may well draw these; they would read as ASCII.
        assert_eq!(spell("cat pаss", &all), ("cat p<U+0430>ss".to_string(), 1), "a Cyrillic a");
        assert_eq!(spell("e\u{0301}", &all).0, "e<U+0301>", "a combining mark");
        assert_eq!(spell("é／", &all).0, "<U+00E9><U+FF0F>", "an accent, a fullwidth slash");
    }

    #[test]
    fn test_a_character_the_font_lacks_is_spelled_out() {
        assert_eq!(spell("a~b", &|c| c != '~').0, "a<U+007E>b");
    }

    #[test]
    fn test_wrap_keeps_every_character() {
        let rows = wrap("abcdefg\n\nxy", 3);
        let texts: Vec<&str> = rows.iter().map(|r| r.text.as_str()).collect();
        assert_eq!(texts, ["abc", "def", "g", "", "xy"]);
        assert_eq!(rows.iter().map(|r| (r.line, r.first)).collect::<Vec<_>>(),
                   [(1, true), (1, false), (1, false), (2, true), (3, true)]);
        assert_eq!(wrap("", 3).len(), 1);
    }
}
