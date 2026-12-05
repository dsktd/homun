# The user units' names before the rename (old-units.json, read by run.nu too), for Conflicts=:
# `old "neomoon-host.service"` is the list of names that unit must never run next to.
let
  names = builtins.fromJSON (builtins.readFile ./old-units.json);
in
{
  old = unit: [ names.${unit} ];
}
