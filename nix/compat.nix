# Rename compat (step 10): every programs.homun.* option is an alias of its programs.neomoon.*
# option, with a deprecation warning, for downstream hosts not yet renamed. The old
# programs.homun.cockpit.* options (before step 6) go straight to the new names too.
# Exempt from bin/neomoon-rename-check; removed with the other aliases in step 13.
{ lib, ... }:
let
  renamed = from: to: lib.mkRenamedOptionModule ([ "programs" "homun" ] ++ from) ([ "programs" "neomoon" ] ++ to);
  same = path: renamed path path;
in
{
  imports = map same [
    [ "enable" ] [ "url" ] [ "dir" ] [ "user" ] [ "settop" ] [ "reportRepo" ] [ "cpuset" ] [ "gpu" ] [ "kvm" ]
    [ "roles" ] [ "roleSettings" ] [ "ports" ] [ "mounts" ] [ "units" ]
    [ "autoFollow" "enable" ] [ "autoFollow" "interval" ] [ "autoFollow" "dotfiles" ] [ "autoFollow" "branch" ] [ "autoFollow" "package" ]
  ] ++ [
    # each old path goes straight to the final one, so it warns once
    (renamed [ "neomoon" "config" ] [ "config" ])
    (renamed [ "neomoon" "neomacs" ] [ "neomacs" ])
    (renamed [ "cockpit" "config" ] [ "config" ])
    (renamed [ "cockpit" "neomacs" ] [ "neomacs" ])
    (lib.mkRenamedOptionModule [ "programs" "neomoon" "neomoon" "config" ] [ "programs" "neomoon" "config" ])
    (lib.mkRenamedOptionModule [ "programs" "neomoon" "neomoon" "neomacs" ] [ "programs" "neomoon" "neomacs" ])
  ];
}
