# The remote client of the new tree (steps 9b to 9d)

## Install on a phone: install the APK, scan the QR

1. Install the Neomoon APK (`net.dsktd.neomoon`) on the phone: the gateway serves it at
   `client/apk/neomoon.apk`, or copy `neomoon.apk` over and open it (allow installs from that
   source).
2. On the desktop, `M-x nm-pair`. Scan its QR code with the phone's camera: the link
   `neomoon://pair?...` opens Neomoon, which pairs and starts. Nothing to type.

A phone the old client already paired needs neither step: Neomoon takes the address, key and
certificate the old client holds (`nm-boot-adopt-paired`) and starts. The gateway still checks that
key at every request, so only a device it already trusts gets in; a link that waits for a pairing
code is not adopted.

An unpaired Neomoon starts in "Pair this device", with a Pair button that asks for the URL, code
and pin `nm-pair` shows, for a phone without a camera app that opens links.

**Building the APK** (on an x86_64 host with Nix, from the repository root):

```sh
NEOMOON_KEYSTORE=/path/on/host/neomoon.keystore nix develop .#android -c container/android/build.sh
```

The output is `container/android/out/neomoon.apk` and `neomoon.apk.version` (`NEOMOON_APK_OUT`
moves it); put both where the gateway's `NEOMOON_APK` points (default `apk/neomoon.apk` in its
directory) to offer them as a runtime update. The Emacs source is a pristine pinned fetch
(`flake.nix`, `devShells.android`); the build rebrands a throwaway copy and ships the tree's
`remote/nm-boot.el` as it is at build time. The keystore stays on the host and out of git: every
later APK must be signed with the same key, or Android refuses it as an update. A missing file
is created (password `android` unless `NEOMOON_KS_PASS`).

The rest of this file is how the client works, and the fallback paths for a device that runs
stock Emacs (the old client, a laptop).

The remote client is the desktop's editor, not a second one: `nm-remote` (`remote/nm-remote.el`)
sets the transport of `nm-shim` to the gateway (`nm-remote-link`: `GET /state/<doc>` long polls and
`POST /op`), names the documents that are relayed instead of read from files (`tasks`, `inbox`),
points `nm-root` at the device's own directory and calls `nm-start`. Everything on screen is the
shared code of `container/emacs-next/`:

- **The shape** comes from the frame's size (`nm-region`). A phone gets the narrow shape: one
  window that shows one region at a time under a tab line (Talk, Work, Inbox, Settings), over the
  compose box. A laptop gets the tall or the wide shape, the same four regions as the desktop.
  A narrow frame on the desktop has the same tabs.
- **Talk** is the main region: the transcript, or the detail of the row the board's focus names
  (Back, and Stop with two presses for a running agent, which needs the Approve right).
- **Work** is the board: sessions, running subagents, task records, "N done" folds and the trains;
  in the narrow shape a row is two lines. A tap on a row opens it in Talk.
- **Inbox** is `nm-inbox`: Allow (two presses) and Deny on a permission of the session, the
  decisions of a review (a press sends `[decided ENTRY/DECISION=OPTION]`; the manager records it),
  and a permission request of a session in a terminal without buttons.
- **Settings** is the settings page of the `nm` group (the device key is not a setting and is
  never shown). On a device it starts with the update: the version that runs, what the gateway
  has, a failure that is not over, and the buttons Update and, beside the old client, Use the old
  client (two presses).
- **The strip**, beside the tabs (in the mode line in the other shapes): a link that is not live
  with its reason and Retry now, "N new" (the catch-up reader: the unread replies one a screen,
  Prev, Next, Done; the marker is the document `ui/read`) and "N for you".

What is the device's own: the transport, `nm-remote`, the boot (`nm-boot`) and three apps it names
in `nm-apps`: `nm-remote-telemetry` (new error signatures of `nm-heal` go to the gateway as
telemetry), `nm-remote-update` (the update, below) and, on Android, `phone/nm-phone-touch` (the compose
box grows while it is selected, with the keyboard). Nothing goes through the desktop's editor. A
document whose owner is down is named on the strip; `tasks` and `inbox` need the `docs` service
(see `docs/session-shim.md`). The doctor's summary and the tracker queue are not relayed
yet, so they have no row. Files live under `~/.emacs.d/nm-remote/`, never in the old client's
directory: `nm-boot.el`, `ca.pem`, `versions/<version>/` (the code), the pointers `current`,
`good` and `failed`, and under `.services/emacs/next/` the pending messages, drafts, settings and
the read marker.

## The boot

A device's `init.el` holds one small block (between `;; nm-boot begin` and `;; nm-boot end`): its
link (`nm-boot-conf`: the gateway's address, the device key, the pin of the proxy's certificate,
the device's name) and the two calls that load `~/.emacs.d/nm-remote/nm-boot.el` and run
`(nm-boot)`. `nm-boot.el` needs Emacs only.

- **The bundle.** The gateway serves the client as one version: `GET /client/bundle/manifest` is
  `neomoon-bundle 1 <version>` and a `<sha256> <name> <length>` line per file, in load order, and
  `GET /client/bundle[?files=a.el,b.el]` is the files, framed. The version is the first 12 hex
  digits of the SHA-256 of the file lines. The load order is `remote/bundle.order`, written by
  `bin/neomoon-next-bundle` with the dependency sort of the desktop's live reload
  (`nm-reload-order`); the gate fails when it is stale, and the gateway serves nothing when it and
  the files disagree.
- **A start** loads the current version, every file in manifest order, and starts `nm-remote`.
  With no version yet it fetches one first. When the load or the start fails it loads the good
  version (the last one that started cleanly) the same way.
- **An update** (`nm-remote-update`: once at each start, and the Update button) asks for the
  manifest, fetches only the files whose hash differs from the ones held, builds the new version's
  directory from those and the files it has, checks every file against the manifest, then loads
  the whole set in manifest order, never the changed files alone. A load that fails loads the good
  version whole again, so what runs is never a mix of two.
- **A failure is said**: in the file `failed` (the settings page shows it until a later version
  loads), in `*Messages*`, and as a telemetry entry of type `error` at the gateway (the device's
  log). The version that failed is not installed by itself
  again; the Update button tries it.
- **A runtime update** (the Neomoon APK only, which ships its version code as `nm-apk`): the
  same check asks `client/apk/manifest` (version code, sha256, URL of the APK the host built;
  `NEOMOON_APK` names the file, default `apk/neomoon.apk` in the gateway's directory, its version
  code in `<apk>.version` beside it). A higher code shows "runtime update available" beside the
  version; Install runtime fetches the APK, checks its hash and opens Android's installer on it.
  The installer only takes an APK signed with the same key, which stays on the host.
- **The link** is HTTPS with the device key and the pinned CA (a phone, a laptop on the VPN), or
  plain HTTP to the local end of the iroh tunnel with no key (`docs/iroh-tunnel.md`): the block's
  address says which. A fetch of the files may take ten minutes, any other request one.

## Fallback: putting it on a device without the APK

**A device that runs the old client** (the switch; it is the user's to make). The old client
stays in `init.el` and on the device, untouched. One expression, evaluated in the old client,
fetches `nm-boot.el` with the old client's request function, takes over its link (address, key,
device name, the certificate it trusts), writes the block before the old client's and starts:

```elisp
(claude-remote--http
 "GET" "client/boot.el" nil nil
 (lambda (reply)
   (if (not (eql (car reply) 200))
       (message "nm-boot: no boot file: %S" reply)
     (let ((file (locate-user-emacs-file "nm-remote/nm-boot.el"))
           (coding-system-for-write 'binary))
       (make-directory (file-name-directory file) t)
       (write-region (cdr reply) nil file nil 'silent)
       (load file nil t)
       (nm-boot-adopt claude-remote-url claude-remote-key
                      claude-remote-device claude-remote-ca-file)
       (nm-boot)))))
```

From then on Emacs starts the new client, and the old client's start in `init.el` does nothing
while the new one runs. When the new client cannot start at all (no version loads), the old
client starts as before and the failure is reported. In the session where the expression ran,
both are loaded and the new one has the frame (`nm-remote` takes it over and `nm-stop` gives it
back). It is safe to run twice.

**Back to the old client**: the button Use the old client on the settings page, or

```elisp
(if (fboundp 'nm-boot-leave)
    (nm-boot-leave)
  (message "nm-boot is not loaded: the old client is the one that runs"))
```

It takes the block out of `init.el`, stops the new client and gives the frame back to the old
one, or starts the old one where it was not running. The files under `~/.emacs.d/nm-remote/`
stay; the switch expression brings the new client back.

**A new device, by pairing.** On the desktop `M-x nm-pair` (the `nm-pair` app; `nm-pair-device`
names the device, `neomoon-phone` unless set) writes a one-time code (ten minutes) and shows the
QR code of the link `neomoon://pair?gw=..&code=..&pin=..`: the Neomoon app opens it and pairs
with no typing. Any other device opens the pairing page at the address shown below the code. The
page's one button copies a line; pasted into the
device's `*scratch*` and evaluated from the menu, it writes `nm-boot.el`, puts the block with the
code into `init.el` and starts: the boot trades the code for the device key, once, and writes the
key into the block. Nothing is typed into a minibuffer on either side.

**A laptop on the iroh tunnel.** With the tunnel up (`docs/iroh-tunnel.md`), `GET /client/boot`
on the tunnel's local port answers the block, configured for that address and the device's name,
with no key. Put it in `init.el`: the first start fetches `nm-boot.el` (`GET /client/boot.el`),
then the bundle.

The session must have a shim socket and take input: see `docs/session-shim.md`. A role
without one shows "link down: the owner does not answer" on the strip; a role with input off shows
a refused message (`input disabled`) with Retry and Discard.
