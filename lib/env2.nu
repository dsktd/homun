# Rename bridge: read the new environment variable name, else the old one.
# env2 NEOMOON_X HOMUN_X [default]
export def main [new: string, old: string, default?: any] {
    $env | get -o $new | default ($env | get -o $old) | default $default
}

# Rename bridge for state paths: <base>/neomoon/<rel> when it exists, else <base>/homun/<rel> when
# that exists, else the new one. base is the parent of the product's directory (~/.config,
# ~/.local/share, ~/.cache, ~/claude/.services); `neom migrate` (lib/migrate.nu) moves the old one.
export def state-path [base: path, ...rel: string]: nothing -> path {
    let new = $base | path join neomoon ...$rel
    let old = $base | path join homun ...$rel
    if ($new | path exists) or not ($old | path exists) { $new } else { $old }
}
