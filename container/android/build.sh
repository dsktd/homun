#!/usr/bin/env bash
# The Neomoon APK (net.dsktd.neomoon): GNU Emacs for Android, aarch64, with Neomoon's boot.
# Usage, from the repository root:
#   NEOMOON_KEYSTORE=/host/path/neomoon.keystore nix develop .#android -c container/android/build.sh
# The Emacs source is the pristine pinned fetch $EMACS_SRC (flake.nix, devShells.android); the
# build rebrands a throwaway copy of it. nm-boot.el comes from container/emacs-next/remote at
# build time, so the APK ships the tree's own copy.
# Out: $NEOMOON_APK_OUT (default container/android/out)/neomoon.apk and neomoon.apk.version, the
# two files the gateway serves at /client/apk/ (NEOMOON_APK).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
APP_ID=${APP_ID:-net.dsktd.neomoon}
APP_NAME=${APP_NAME:-Neomoon}
API=${API:-29} # minSdk
OUT=${NEOMOON_APK_OUT:-$here/out}
: "${ANDROID_HOME:?run inside nix develop .#android}"
: "${EMACS_SRC:?run inside nix develop .#android}"
NDK=$(find "$ANDROID_HOME/ndk" -mindepth 1 -maxdepth 1 | head -1)
BT=$(find "$ANDROID_HOME/build-tools" -mindepth 1 -maxdepth 1 | head -1)
JAR="$ANDROID_HOME/platforms/android-36/android.jar"
W=$(mktemp -d "${TMPDIR:-/tmp}/neomoon-apk.XXXXXX")
trap 'rm -rf "$W"' EXIT
start=$(date +%s)

# 1. A writable copy of the pinned source.
mkdir -p "$W/bin" "$OUT"
cp -r "$EMACS_SRC" "$W/src"
chmod -R u+w "$W/src"
cd "$W/src"

# 2. Rebrand. Java classes stay in org.gnu.emacs; only the application id changes.
sed -i "s|android:authorities=\"org.gnu.emacs\"|android:authorities=\"$APP_ID\"|;
        s|android:label=\"Emacs\"|android:label=\"$APP_NAME\"|" java/AndroidManifest.xml.in
# versionCode: yyDDDHH (UTC) of the last commit touching what the APK ships, so it rises with
# every packaging change and stays below Android's 2100000000 limit.
VERSION_CODE=${VERSION_CODE:-$(TZ=UTC git -C "$repo" log -1 --date=format-local:%y%j%H --format=%cd \
  -- container/android flake.nix flake.lock container/emacs-next/remote/nm-boot.el)}
sed -i "s|android:versionCode=\"30\"|android:versionCode=\"$VERSION_CODE\"|" java/AndroidManifest.xml.in
sed -i "s|(\"org.gnu.emacs\",|(\"$APP_ID\",|g" \
  java/org/gnu/emacs/EmacsDocumentsProvider.java \
  java/org/gnu/emacs/EmacsService.java \
  java/org/gnu/emacs/EmacsNoninteractive.java \
  java/org/gnu/emacs/EmacsDesktopNotification.java
sed -i "s|setPackage (\"org.gnu.emacs\")|setPackage (\"$APP_ID\")|" \
  java/org/gnu/emacs/EmacsDesktopNotification.java
# Pairing links: neomoon://pair?gw=..&code=..&pin=.. (the desktop's nm-pair QR code) open
# Neomoon, which hands the URI to Emacs like org-protocol links; default.el pairs from it.
sed -i 's|^\( *\)<data android:scheme="org-protocol"/>|&\n\1<data android:scheme="neomoon"/>|' \
  java/AndroidManifest.xml.in
sed -i 's|scheme.equals ("org-protocol"))|(scheme.equals ("org-protocol") \|\| scheme.equals ("neomoon")))|' \
  java/org/gnu/emacs/EmacsOpenActivity.java
grep -q 'android:scheme="neomoon"' java/AndroidManifest.xml.in
grep -q 'scheme.equals ("neomoon")' java/org/gnu/emacs/EmacsOpenActivity.java
# Push: NeomoonPush receives UnifiedPush messages and posts notifications while Emacs is
# closed; the app registers with the distributor at every start.
cp "$here/java/NeomoonPush.java" java/org/gnu/emacs/
sed -i 's|^\( *\)<receiver android:name=".EmacsDesktopNotification.CancellationReceiver"|\1<receiver android:name=".NeomoonPush" android:exported="true">\n\1  <intent-filter>\n\1    <action android:name="org.unifiedpush.android.connector.MESSAGE"/>\n\1    <action android:name="org.unifiedpush.android.connector.NEW_ENDPOINT"/>\n\1    <action android:name="org.unifiedpush.android.connector.REGISTRATION_FAILED"/>\n\1    <action android:name="org.unifiedpush.android.connector.UNREGISTERED"/>\n\1  </intent-filter>\n\1</receiver>\n\n&|' \
  java/AndroidManifest.xml.in
sed -i 's|^\( *\)super.onCreate ();|\1NeomoonPush.register (this);\n&|' \
  java/org/gnu/emacs/EmacsApplication.java
grep -q 'android:name=".NeomoonPush"' java/AndroidManifest.xml.in
grep -q 'NeomoonPush.register' java/org/gnu/emacs/EmacsApplication.java
# Neomoon's Lisp goes in assets/lisp/site-lisp, which update-subdirs puts on load-path and the
# lisp build byte-compiles: default.el, the tree's nm-boot.el and nm-apk.el, the version code
# nm-remote-update compares with the gateway's /client/apk/manifest.
mkdir -p lisp/site-lisp
cp "$here/site-lisp/default.el" "$repo/container/emacs-next/remote/nm-boot.el" lisp/site-lisp/
printf ';;; nm-apk.el --- The APK this Emacs runs in -*- lexical-binding: t -*-\n(defconst nm-apk-version-code %s)\n(provide (quote nm-apk))\n' \
  "$VERSION_CODE" >lisp/site-lisp/nm-apk.el
# The icon (res/icon.png, 192 px).
rm -f java/res/mipmap-v26/emacs_icon.xml
cp "$here/res/icon.png" java/res/mipmap/emacs_icon.png

# 3. aapt wrapper: rename the manifest package on "package" runs only, so R.java stays in
#    org.gnu.emacs.
cat >"$W/bin/aapt" <<EOF
#!/usr/bin/env bash
if [ "\$1" = p ] || [ "\$1" = package ]; then
  c=\$1; shift; exec "$BT/aapt" "\$c" --rename-manifest-package "$APP_ID" "\$@"
fi
exec "$BT/aapt" "\$@"
EOF
chmod +x "$W/bin/aapt"

# 4. Signing key: a keystore on the host, never in git, named by NEOMOON_KEYSTORE (alias
#    "Emacs keystore"). Runtime updates only install over an APK signed with the same key, so
#    keep it. A missing file gets a fresh key (password "android" unless NEOMOON_KS_PASS).
KS=${NEOMOON_KEYSTORE:?set NEOMOON_KEYSTORE to the signing keystore path on the host}
KS_PASS=${NEOMOON_KS_PASS:-android}
[ -f "$KS" ] || keytool -genkeypair -keystore "$KS" -alias "Emacs keystore" -keyalg RSA \
  -keysize 2048 -validity 10000 -storepass "$KS_PASS" -keypass "$KS_PASS" \
  -dname "CN=Neomoon" >/dev/null 2>&1

# 5. Configure and build (a host Emacs is built first to compile the Lisp).
./autogen.sh >/dev/null
./configure --with-android="$JAR" \
  ANDROID_CC="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android$API-clang" \
  SDK_BUILD_TOOLS="$BT" \
  --without-x --with-gnutls=ifavailable --without-native-compilation >"$OUT/configure.log" 2>&1
# configure resets AAPT, so the wrapper goes in on the make line.
make -j"$(nproc)" all AAPT="$W/bin/aapt" \
  SIGN_EMACS="-keystore $KS -storepass $KS_PASS" \
  SIGN_EMACS_V2="sign --v2-signing-enabled --ks $KS --ks-pass pass:$KS_PASS -debuggable-apk-permitted" \
  >"$OUT/make.log" 2>&1

cp java/emacs-*.apk "$OUT/neomoon.apk"
echo "$VERSION_CODE" >"$OUT/neomoon.apk.version"
echo "build_seconds=$(($(date +%s) - start))"
echo "apk=$OUT/neomoon.apk size=$(stat -c %s "$OUT/neomoon.apk")"
