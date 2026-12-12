# CLAUDE.md

Start with AGENTS.md, the index for every agent (what Neomoon is, the rules inside the containers, the routines, and which doc under `docs/` covers setup, operation, state, troubleshooting and the rest):

@AGENTS.md

Specific to Claude Code:

- Sessions inside a Neomoon container load the `homun` skill from the plugin in `container/channels/homun/` (`skills/homun/SKILL.md`, an index, and the topic files of its `reference/` directory). Change it with every user-facing change; `bin/neom-land` bumps `version` in that plugin's `.claude-plugin/plugin.json` once per landing so running sessions reinstall it (do not bump it on the branch).
- Hooks, permissions and the channel allowlist of the containers' Claude Code are in `managed-settings.json`; the hook scripts are in `container/`.
- The development reference (every command and component in detail) is in `docs/development.md`.
