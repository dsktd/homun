"""Tests of bin/claude-roles and that manager/ROLES.md is its generated output."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tomllib
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "bin/claude-roles"
FIELDS = {
    "name",
    "status",
    "emoji",
    "colour",
    "job",
    "trigger",
    "model",
    "may",
    "never",
    "reports",
}


def run(*args):
    return subprocess.run(
        [str(TOOL), *args],
        check=False,
        capture_output=True,
        text=True,
        env={
            **os.environ,
            "IDENTITIES_DIR": "/nonexistent",
            # no host-local roles (/run/homun-roles in a container)
            "NEOMOON_ROLES_DIR": "/nonexistent",
            # the checked-in registry, never the live merged one
            "ROLES_FILE": str(ROOT / "container/roles.json"),
        },
    )


class RolesTest(unittest.TestCase):
    def test_roles_md_matches_registry(self):
        self.assertEqual((ROOT / "manager/ROLES.md").read_text(), run("doc").stdout)

    def test_registry_is_built_from_the_manifests(self):
        self.assertEqual(run("build", "check").returncode, 0)
        keys = set(tomllib.loads((ROOT / "roles/roles.toml").read_text()))
        self.assertEqual(
            keys, set(json.loads((ROOT / "container/roles.json").read_text()))
        )

    def test_build_drops_a_retired_role_from_the_systems_registry(self):
        with tempfile.TemporaryDirectory() as d:
            reg = Path(d, "registry")
            (reg / "role/gone").mkdir(parents=True)
            (reg / "role/auditor").mkdir(parents=True)
            subprocess.run(
                [str(TOOL), "build"],
                check=True,
                env={
                    **os.environ,
                    "ROLES_FILE": str(Path(d, "roles.json")),
                    "REGISTRY_DIR": str(reg),
                },
            )
            self.assertEqual([p.name for p in (reg / "role").iterdir()], ["auditor"])

    def test_registry_is_complete_and_distinct(self):
        roles = json.loads((ROOT / "container/roles.json").read_text())
        for role in roles.values():
            # what a list shows, plus how the launcher starts the role where it says so
            self.assertEqual(
                set(role) - {"seat", "session", "access", "wake", "primary"}, FIELDS
            )
            self.assertEqual(len(role["colour"]), 3)
        for field in ("emoji", "name"):
            values = [r[field] for r in roles.values()]
            self.assertEqual(len(values), len(set(values)))
        colours = [tuple(r["colour"]) for r in roles.values()]
        self.assertEqual(len(colours), len(set(colours)))

    def test_mechanic_notifies_instead_of_restarting(self):
        mechanic = json.loads((ROOT / "container/roles.json").read_text())["mechanic"]
        self.assertIn("restart or ask to restart the Manager", mechanic["never"])
        self.assertIn("notify-send", mechanic["may"])
        self.assertNotIn("request", mechanic["may"])
        guide = (ROOT / "container/mechanic/CLAUDE.md").read_text()
        self.assertIn("notify-send -a Mechanic", guide)
        self.assertNotIn("claude-mechanic-request restart manager", guide)

    def test_show_and_unknown(self):
        self.assertIn("🛠️ Mechanic", run("show", "mechanic").stdout)
        bad = run("show", "nope")
        self.assertEqual(bad.returncode, 1)
        self.assertIn("unknown role", bad.stderr)

    def test_new_local_role_in_a_merged_registry_stays_new(self):
        # inside a container ROLES_FILE is the entrypoint's merge, which already holds new roles
        with tempfile.TemporaryDirectory() as d:
            reg = json.loads((ROOT / "container/roles.json").read_text())
            reg["scout"] = {"name": "scout", "status": "active", "emoji": ""}
            Path(d, "roles.json").write_text(json.dumps(reg))
            Path(d, "local").mkdir()
            Path(d, "local/scout.json").write_text('{"job": "looks"}')
            Path(d, "local/mechanic.json").write_text('{"model": "x"}')
            out = subprocess.run(
                [str(TOOL), "list"],
                check=False,
                capture_output=True,
                text=True,
                env={
                    **os.environ,
                    "IDENTITIES_DIR": "/nonexistent",
                    "ROLES_FILE": str(Path(d, "roles.json")),
                    "HOMUN_ROLES_DIR": str(Path(d, "local")),
                },
            ).stdout
        rows = {line.split()[0]: line for line in out.splitlines() if line.strip()}
        self.assertIn("(new)", rows["scout"])
        self.assertIn("(override)", rows["mechanic"])

    def test_build_needs_exactly_one_primary(self):
        source = (ROOT / "roles/roles.toml").read_text()
        for name, text in {
            "none": source.replace("primary = true\n", ""),
            "two": source.replace('order = 20\n', 'order = 20\nprimary = true\n', 1),
        }.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as d:
                Path(d, "roles.toml").write_text(text)
                out = subprocess.run(
                    [str(TOOL), "build"],
                    check=False,
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        "ROLES_TOML": str(Path(d, "roles.toml")),
                        "ROLES_FILE": str(Path(d, "roles.json")),
                        "REGISTRY_DIR": d,
                    },
                )
                self.assertEqual(out.returncode, 1)
                self.assertIn("exactly one role must have `primary = true`", out.stderr)
                self.assertFalse(Path(d, "roles.json").exists())

    def test_local_file_cannot_add_a_second_primary(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "scout.json").write_text('{"primary": true}')
            out = subprocess.run(
                [str(TOOL), "list"],
                check=False,
                capture_output=True,
                text=True,
                env={
                    **os.environ,
                    "IDENTITIES_DIR": "/nonexistent",
                    "ROLES_FILE": str(ROOT / "container/roles.json"),
                    "HOMUN_ROLES_DIR": d,
                },
            )
        self.assertEqual(out.returncode, 1)
        self.assertIn("scout.json: refused", out.stderr)
        self.assertIn("'manager'", out.stderr)


if __name__ == "__main__":
    unittest.main()
