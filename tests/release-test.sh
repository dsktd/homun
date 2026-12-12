#!/bin/sh
# bin/homun-release dry-run: it prints the plan and pushes nothing.
# Run alone: sh tests/release-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d --suffix -homun-release-test); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git init -q -b main --bare "$tmp/origin.git"
for r in homun dotfiles; do
	git clone -q "$tmp/origin.git" "$tmp/$r" 2>/dev/null
	echo $r > "$tmp/$r/f"; git -C "$tmp/$r" add f; git -C "$tmp/$r" commit -q -m $r
done
git -C "$tmp/homun" push -q origin main
before=$(git -C "$tmp/origin.git" rev-parse main)
out=$(HOME="$tmp" HOMUN_RELEASE_REPO="$tmp/homun" HOMUN_RELEASE_DOTFILES="$tmp/dotfiles" nu "$here/bin/homun-release" dry-run 2>&1) || fail "dry-run: $out"
for w in publish bump 'gh run watch' publish-close; do echo "$out" | grep -q "$w" || fail "the plan lacks '$w': $out"; done
[ "$(git -C "$tmp/origin.git" rev-parse main)" = "$before" ] || fail "dry-run pushed"
echo "ok   homun-release dry-run: the plan, no push"

# Resume: a step already done is shown as skipped, a step still to do is not
step_line() { echo "$out" | grep -E "^$1\." || true; }
step_line 1 | grep -q 'skip' || fail "step 1 should skip: origin main has main's tree: $out"
echo "ok   homun-release dry-run: published Homun is skipped"
echo changed > "$tmp/homun/f"; git -C "$tmp/homun" commit -q -am changed
out=$(HOME="$tmp" HOMUN_RELEASE_REPO="$tmp/homun" HOMUN_RELEASE_DOTFILES="$tmp/dotfiles" nu "$here/bin/homun-release" dry-run 2>&1) || fail "dry-run 2: $out"
step_line 1 | grep -q 'skip' && fail "step 1 must run when main's tree is not on origin: $out"
step_line 2 | grep -q 'skip' && fail "step 2 must run without a matching pin: $out"
echo "ok   homun-release dry-run: unpublished Homun is not skipped"
# The org token file is picked up by default, and only its path is shown
mkdir -p "$tmp/.config/gh"; echo secret-token-value > "$tmp/.config/gh/dsktd.token"
out=$(HOME="$tmp" HOMUN_RELEASE_REPO="$tmp/homun" HOMUN_RELEASE_DOTFILES="$tmp/dotfiles" nu "$here/bin/homun-release" dry-run 2>&1) || fail "dry-run 3: $out"
echo "$out" | grep -q 'dsktd.token' || fail "the default org token file is not named: $out"
echo "$out" | grep -q 'secret-token-value' && fail "the token was printed"
echo "$out" | grep -q 'publish workflow' || fail "the plan lacks the publish workflow check: $out"
echo "ok   homun-release dry-run: default org token, publish workflow step"

# The guard: a remote tree this history never had is refused, naming the differing paths
g=$tmp/g; mkdir -p "$g"
git init -q -b main --bare "$g/hremote.git"; git init -q -b main --bare "$g/dremote.git"
git clone -q "$g/hremote.git" "$g/homun" 2>/dev/null; git clone -q "$g/dremote.git" "$g/dots" 2>/dev/null
echo one > "$g/homun/f"; git -C "$g/homun" add f; git -C "$g/homun" commit -q -m one
git -C "$g/homun" push -q origin main
echo one > "$g/dots/f"; git -C "$g/dots" add f; git -C "$g/dots" commit -q -m one
git -C "$g/dots" branch nixnixnix-history; git -C "$g/dots" remote add desocketed "$g/dremote.git"
git -C "$g/dots" push -q desocketed HEAD:refs/heads/nixnixnix
gcheck() { HOME="$tmp" HOMUN_RELEASE_REPO="$g/homun" HOMUN_RELEASE_DOTFILES="$g/dots" nu "$here/bin/homun-release" guard 2>&1; }
out=$(gcheck) || fail "guard refused a remote the history has: $out"
echo "ok   homun-release guard: a published tree this history has passes"
# somebody published work the history never had
git clone -q -b nixnixnix "$g/dremote.git" "$g/other" 2>/dev/null; echo extra > "$g/other/newfile"
git -C "$g/other" add newfile; git -C "$g/other" commit -q -m extra; git -C "$g/other" push -q origin nixnixnix
if out=$(gcheck); then fail "guard let a dotfiles remote through that history never had: $out"; fi
echo "$out" | grep -q 'newfile' || fail "the refusal does not name the differing path: $out"
echo "ok   homun-release guard: a dotfiles remote with unknown work is refused, paths named"
# history takes the remote's work in: passes again
git -C "$g/dots" fetch -q desocketed nixnixnix; git -C "$g/dots" branch -f nixnixnix-history FETCH_HEAD
out=$(gcheck) || fail "guard refused after history took the remote's work: $out"
git clone -q "$g/hremote.git" "$g/hother" 2>/dev/null; echo more > "$g/hother/morefile"
git -C "$g/hother" add morefile; git -C "$g/hother" commit -q -m more; git -C "$g/hother" push -q origin main
if out=$(gcheck); then fail "guard let a Homun origin through that main never had: $out"; fi
echo "$out" | grep -q 'morefile' || fail "the Homun refusal does not name the path: $out"
echo "ok   homun-release guard: Homun origin with unknown work is refused"
out=$(HOME="$tmp" HOMUN_RELEASE_REPO="$g/homun" HOMUN_RELEASE_DOTFILES="$g/dots" nu "$here/bin/homun-release" dry-run 2>&1) || fail "dry-run: $out"
echo "$out" | grep -q 'guard' || fail "dry-run shows no guard verdict: $out"
echo "ok   homun-release dry-run: shows the guard verdict"

# Leak: a tracked file that .gitignore lists refuses the release (guard exits nonzero), nothing pushed
echo local.nix > "$tmp/dotfiles/.gitignore"; echo secret > "$tmp/dotfiles/local.nix"
git -C "$tmp/dotfiles" add .gitignore; git -C "$tmp/dotfiles" add -f local.nix; git -C "$tmp/dotfiles" commit -q -m leak
git -C "$tmp/dotfiles" branch -f nixnixnix-history HEAD
out=$(HOME="$tmp" NEOMOON_RELEASE_REPO="$tmp/homun" NEOMOON_RELEASE_DOTFILES="$tmp/dotfiles" nu "$here/bin/homun-release" guard 2>&1) && fail "guard passed with an ignored file: $out"
echo "$out" | grep -q 'REFUSED, nixnixnix-history contains ignored local files: local.nix' || fail "no leak verdict: $out"
echo "ok   homun-release guard: an ignored file in the tree refuses"
