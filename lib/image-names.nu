# Rename compat for the published image: CI pushes it under both names for one release cycle, the
# host pulls the first that exists, and a signature from the workflow of either repo name counts.
# Drop the old name (and this file) once the cycle is over.

# Newest name first. Used by `just ci-image` and bin/claude-update.
export def registries []: nothing -> list<string> {
    ["ghcr.io/dsktd/neomoon" "ghcr.io/dsktd/homun"]
}

# The cosign --certificate-identity-regexp: the publish workflow on main, in the repo under either name
export def signer []: nothing -> string {
    '^https://github\.com/dsktd/(neomoon|homun)/\.github/workflows/publish\.yml@refs/heads/main$'
}

def main [] { registries | str join "\n" }
