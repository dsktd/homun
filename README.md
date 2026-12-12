# Neomoon

Long-lived Claude Code sessions in rootless Podman containers, with an Emacs front end.

Needs Linux, a normal user, rootless Podman and Nix with flakes. Then:

```nu
nix run github:dsktd/homun -- session attach
```

That builds the image, starts the containers with one primary agent and attaches this terminal to
it. `nix run github:dsktd/homun -- emacs` opens Neomoon. Setup, operation and troubleshooting:
[`AGENTS.md`](AGENTS.md), the index of the docs under `docs/`.
