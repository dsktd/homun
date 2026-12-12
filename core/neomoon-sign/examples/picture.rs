//! Paints the popup for a sample ask into a PPM file, to look at it without a compositor:
//! `cargo run --example picture -- <font.ttf> <out.ppm> [scale] [progress]`.

use std::io::Write;

use neomoon_core::ask::Ask;
use neomoon_sign::draw::Frame;
use neomoon_sign::draw::Layout;
use neomoon_sign::draw::Painter;
use neomoon_sign::sign::View;
use serde_json::json;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [font, out, rest @ ..] = args.as_slice() else {
        eprintln!("usage: picture <font.ttf> <out.ppm> [scale] [progress]");
        std::process::exit(2);
    };
    let scale: u32 = rest.first().and_then(|s| s.parse().ok()).unwrap_or(1);
    let progress: f32 = rest.get(1).and_then(|s| s.parse().ok()).unwrap_or(0.0);
    let mut painter = Painter::new(&std::fs::read(font).expect("font")).expect("font");
    let input = json!({
        "command": format!("git push --force origin main &&\n  echo done{}; rm -rf \u{202E}~/x # pаss", " ".repeat(40)),
        "description": "Push the branch",
        "timeout": 60000,
    });
    let origin = json!({"session": "manager", "agent": "implementer"});
    let ask = Ask::permission("ask-01".into(), "ab".repeat(16), "Bash", &input, origin, 0);
    let view = View::new(ask, &|c| painter.has_glyph(c));
    let layout = Layout::new(&view);
    let (w, h) = (layout.w * scale, layout.h * scale);
    let mut buf = vec![0u8; (w * h * 4) as usize];
    painter.paint(&mut buf, &view, &layout, &Frame { left: 431, armed: true, progress }, scale);
    let mut file = std::fs::File::create(out).expect("out");
    writeln!(file, "P6 {w} {h} 255").expect("write");
    let rgb: Vec<u8> = buf.chunks(4).flat_map(|p| [p[2], p[1], p[0]]).collect();
    file.write_all(&rgb).expect("write");
}
