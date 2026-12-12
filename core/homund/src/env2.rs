//! Rename bridge: read the new environment variable name, else the old one.

use std::env;
use std::path::Path;

/// The value of `new`, else of `old`, else `None`; an empty value counts as unset.
pub fn env2(new: &str, old: &str) -> Option<String> {
    [new, old].iter().filter_map(|n| env::var(n).ok()).find(|v| !v.is_empty())
}

/// Rename bridge for state paths, as `env2 state-path` in lib/env2.nu: `<base>/neomoon/<rel>` when
/// it exists, else `<base>/homun/<rel>` when that exists, else the new one. `base` is the parent of
/// the product's directory (~/.config, ~/.local/share, ~/.local/state, ~/.cache); the launcher moves the old one (lib/migrate.nu).
pub fn state_path(base: &str, rel: &str) -> String {
    let base = base.trim_end_matches('/');
    let new = format!("{base}/neomoon/{rel}");
    let old = format!("{base}/homun/{rel}");
    if Path::new(&new).exists() || !Path::new(&old).exists() {
        new
    } else {
        old
    }
}
