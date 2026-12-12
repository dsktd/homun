# Write text to a file atomically: a temp file in the same directory, then rename, so a reader
# never sees half a file. `$value | to json | store $file`.
export def main [file: path]: string -> nothing {
    mkdir ($file | path dirname)
    let tmp = $"($file).tmp.(random uuid)"
    $in | save -f $tmp
    mv -f $tmp $file
}

# `$value | store json $file`: the value as one line of JSON, written atomically.
export def json [file: path]: any -> nothing { ($in | to json --raw) + "\n" | main $file }

# The JSON in `file`, or `default` when it is missing or not JSON.
export def "json load" [file: path, default: any = null]: nothing -> any {
    try { open --raw $file | from json } catch { $default }
}
