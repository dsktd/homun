use env2.nu
use store.nu

# homun.toml: the host's own state that `homun` writes and homund reads, ~/.config/neomoon/homun.toml
# (the old directory while it has the file; $NEOMOON_TOML overrides): `[[mount]]` (path, mode), `[[port]]` (host, container, proto, from,
# scope), `gpu` and `kvm` (bools). Values the host config declares (config.json) are separate.

export def file []: nothing -> path {
    env2 NEOMOON_TOML HOMUN_TOML (env2 state-path ($env.HOME | path join .config) homun.toml)
}

# The document, empty while the file is missing
export def load []: nothing -> record {
    if (file | path exists) { open (file) } else { {} }
}

export def read [key: string, fallback: any]: nothing -> any {
    load | get -o $key | default $fallback
}

export def write [key: string, value: any] {
    # Through a variable: piped straight from `open`, an empty list would vanish from the output
    let doc = load
    $doc | upsert $key $value | to toml | store (file)
}
