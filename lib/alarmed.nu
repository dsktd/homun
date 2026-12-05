# Which staged image an alarm was already sent for, so a held-back sync that repeats every few
# minutes alarms once per image. The state file lives where the sessions' update state does.
export def file []: nothing -> path { $env.HOME | path join claude .services update alarmed-image }

# True once per image id (and records it); false when this id was the last one alarmed
export def fresh [image: string]: nothing -> bool {
    if $image == "" { return true }
    let last = try { open --raw (file) | str trim } catch { "" }
    if $last == $image { return false }
    mkdir (file | path dirname)
    $image | save -f (file)
    true
}
