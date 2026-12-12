# The host config: one JSON file for the values that are specific to this machine.
use env2.nu

# $NEOMOON_CONFIG, else ~/.config/claude/config.json; every key is optional and the
# marker files next to it still work. Keys: user, settop, tracker_file,
# treebundel_repo, cpuset, gpu, kvm, wayland_unfiltered (true: the containers get the compositor's own Wayland socket instead of a filtered one, lib/wayland.nu), allow (true: permission requests are meant to be allowed in the host's popup, docs/ask-sign.md; read by the doctor row neomoon.allow, which reads off without it), roles (list of role keys), ports (list of {host container proto from scope}), mounts (list of {path mode}; permanent, `mount del` refuses them), local_model ({endpoint, port, model, key_file}: the local model backend, read by container/cmd/neomoon-ask-local; the module also adds its port to `ports` as a relay from the host),
# neomoon ({config: <directory of the user's own Emacs configuration, loaded over Neomoon's plain one; a Doom directory makes it a Doom build>, neomacs: <true runs Neomoon in Neomacs too (the shipped claude-neomacs service)>}); the old key `cockpit` with the same fields is still read), edge ({domain: <public domain of the edge service, which serves file.share.<domain>, page.share.<domain> and test.<domain>; unset turns the edge off>}.
# Mounted read-only at /run/claude-config.json so container tools read the same file.

export def file []: nothing -> path {
    env2 NEOMOON_CONFIG HOMUN_CONFIG ($env.HOME | path join .config claude config.json)
}

# Whether this runs inside a container (Podman's marker file; NEOMOON_CONTAINERENV overrides its path)
export def in-container []: nothing -> bool {
    env2 NEOMOON_CONTAINERENV HOMUN_CONTAINERENV /run/.containerenv | path exists
}

export def load []: nothing -> record {
    let f = file
    if ($f | path exists) { open $f } else { {} }
}

export def value [key: string, fallback: any]: nothing -> any {
    load | get --optional $key | default $fallback
}
