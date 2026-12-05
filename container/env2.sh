# Rename bridge: env2 NEW OLD [DEFAULT] prints the value of $NEW, else $OLD, else DEFAULT.
# Source it: . /opt/homun/env2.sh
env2() {
    eval "_v=\${$1:-\${$2:-}}"
    printf '%s' "${_v:-${3:-}}"
}
