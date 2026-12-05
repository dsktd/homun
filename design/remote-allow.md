# Remote Allow: what it would need

Today a permission prompt can be denied from the phone or a push, never allowed. Any process in
any container can write `approve/answers/<id>`, so a file there proves nothing about who asked.
The ntfy service therefore offers Deny and Open only and ignores an `allow` reply.

## The verifier

An allow is honoured only when something outside the containers checks that the user asked for
it. Design:

1. The host service (not a container) owns a per-device signing key, made at pairing and kept
   in a host-only directory no container mounts. The device keeps the public side's partner
   secret in Android's keystore, not in the Emacs cache.
2. A prompt gets a challenge: `{id, nonce, tool, input digest, expiry}`, written by the host
   service from the permission request it reads (not from `approve/requests`, which a container
   can forge). The phone shows the card and signs `challenge` with the key after a deliberate
   gesture (hold, as the desktop does for risky tools; optionally the phone's biometric).
3. The signed reply goes to the host service over the gateway. The service checks the signature,
   the nonce (single use), the digest (it still names the same command), the expiry and the
   device's Approve right, then writes the answer into a directory that only the host service can
   write and that the session broker reads instead of `approve/answers/`.
4. The broker honours an allow only from that directory. `answers/` stays deny-only.
5. Everything is journalled host side; a `remote-allow` alarm goes to the user, not to a role.

## Open work

- The broker must read the host-owned answers directory (daemon change).
- The gateway runs in a container, so it forwards the signed reply untouched; it never signs.
- A phone-side signer (an APK or Android Keystore access); Emacs cannot hold a hardware-backed key.
- An ntfy Allow button would not do: a notification action is an unsigned POST anyone with the
  topic token can send.
