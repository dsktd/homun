//! Shows the popup for a sample ask of a throwaway store and prints how it ended, to try it on
//! a compositor without askd (and, unlike the binary, in a container):
//! `cargo run --example popup -- <font.ttf> [command]`.

use neomoon_core::ask::Store;
use neomoon_core::clock;
use neomoon_sign::draw::Painter;
use neomoon_sign::sign::View;
use neomoon_sign::sign::answer;
use neomoon_sign::ui::Outcome;
use neomoon_sign::ui::popup;
use serde_json::json;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some(font) = args.first() else {
        eprintln!("usage: popup <font.ttf> [command]");
        std::process::exit(2);
    };
    let command = args.get(1).map_or("git push --force origin main", String::as_str);
    let mut painter = Painter::new(&std::fs::read(font).expect("font")).expect("font");
    let store = Store::new(std::env::temp_dir().join(format!("neomoon-sign-example-{}", std::process::id())));
    let ask = store
        .create("Bash", &json!({"command": command}), json!({"session": "example"}), clock::secs())
        .expect("store");
    let view = View::new(ask, &|c| painter.has_glyph(c));
    let outcome = popup(&store, &view, &mut painter, &clock::secs).expect("popup");
    println!("{outcome:?}");
    if let Outcome::Chose(choice) = outcome {
        println!("{:?}", answer(&store, &view, choice, clock::secs()));
    }
    let _ = std::fs::remove_dir_all(&store.dir);
}
