"""Automated tests for agent-sandbox-mac (sandbox.sh)."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SANDBOX_SH = REPO_ROOT / "sandbox.sh"

FAKE_CONTAINER = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

state_file = Path(os.environ["FAKE_CONTAINER_STATE"])
log_file = Path(os.environ["FAKE_CONTAINER_LOG"])

def load_state():
    if state_file.exists():
        return json.loads(state_file.read_text())
    return {"containers": {}, "images": ["agent-sandbox", "agent-sandbox-bionic"]}

def save_state(st):
    state_file.write_text(json.dumps(st))

args = sys.argv[1:]
with log_file.open("a") as f:
    f.write(json.dumps(args) + "\\n")

if not args:
    sys.exit(1)

cmd = args[0]
st = load_state()

if cmd == "system":
    sys.exit(0)
if cmd == "image":
    if len(args) >= 3 and args[1] == "inspect" and args[2] in st["images"]:
        print("[]")
        sys.exit(0)
    sys.exit(1)
if cmd == "list":
    include_all = "-a" in args
    for name, info in st["containers"].items():
        if include_all or info.get("running", True):
            print(name)
    sys.exit(0)
if cmd == "run":
    name = None
    labels = {}
    mounts = []
    i = 1
    while i < len(args):
        a = args[i]
        if a == "--name":
            name = args[i + 1]; i += 2
        elif a == "-l":
            k, v = args[i + 1].split("=", 1)
            labels[k] = v; i += 2
        elif a == "-v":
            parts = args[i + 1].split(":")
            src, dst = parts[0], parts[1]
            opts = [parts[2]] if len(parts) > 2 else []
            mounts.append({"source": src.rstrip("/") + "/", "destination": dst, "options": opts})
            i += 2
        elif a == "--mount":
            kv = dict(item.split("=", 1) if "=" in item else (item, "1") for item in args[i + 1].split(","))
            opts = ["ro"] if "readonly" in kv else []
            mounts.append({"source": kv["source"].rstrip("/") + "/", "destination": kv["target"], "options": opts})
            i += 2
        elif a in ("--cpus", "--memory", "-u", "-w"):
            i += 2
        else:
            i += 1
    st["containers"][name] = {"running": True, "configuration": {"labels": labels, "mounts": mounts}}
    save_state(st)
    print(name)
    sys.exit(0)
if cmd == "inspect":
    name = args[1]
    if name in st["containers"]:
        print(json.dumps([st["containers"][name]]))
        sys.exit(0)
    sys.exit(1)
if cmd == "start":
    name = args[1]
    if name in st["containers"]:
        st["containers"][name]["running"] = True
        save_state(st)
        sys.exit(0)
    sys.exit(1)
if cmd == "exec":
    sys.exit(0)
sys.exit(1)
"""


class SandboxScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name).resolve()
        self.home = self.tmp / "home"
        self.home.mkdir()
        for sub in ("Downloads", "Desktop", "Documents", ".ssh", ".aws", ".config", "Library/Caches"):
            (self.home / sub).mkdir(parents=True, exist_ok=True)
        for skill_dir in (
            ".lmstudio/skills/web-search-router",
            ".agents/skills/uv",
            ".claude/skills/foo",
            ".gemini/config/skills/bar",
        ):
            (self.home / skill_dir).mkdir(parents=True, exist_ok=True)

        self.project = self.tmp / "work" / "demo-project"
        self.project.mkdir(parents=True)
        self.extra_ro_1 = self.home / "Downloads" / "dataset-a"
        self.extra_ro_1.mkdir(parents=True)
        self.extra_ro_2 = self.tmp / "other" / "dataset-a"
        self.extra_ro_2.mkdir(parents=True)

        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        fake = self.bin_dir / "container"
        fake.write_text(FAKE_CONTAINER, encoding="utf-8")
        fake.chmod(0o755)

        self.state_file = self.tmp / "fake_state.json"
        self.log_file = self.tmp / "fake_log.jsonl"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_sandbox(
        self,
        args: list[str],
        *,
        cwd: Path | None = None,
        extra_env: dict[str, str | None] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env: dict[str, str] = {
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "FAKE_CONTAINER_STATE": str(self.state_file),
            "FAKE_CONTAINER_LOG": str(self.log_file),
        }
        if extra_env:
            for k, v in extra_env.items():
                if v is None:
                    env.pop(k, None)
                else:
                    env[k] = v
        return subprocess.run(
            ["/bin/bash", str(SANDBOX_SH), *args],
            cwd=str(cwd or self.home),
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )

    def inspect_container(self, name: str) -> dict:
        data = json.loads(self.state_file.read_text())
        return data["containers"][name]["configuration"]

    def read_logs(self) -> list[list[str]]:
        if not self.log_file.exists():
            return []
        return [json.loads(line) for line in self.log_file.read_text().splitlines()]

    def test_help_works_even_with_unset_home(self) -> None:
        res = self.run_sandbox(["--help"], extra_env={"HOME": None})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("Usage: sandbox.sh", res.stdout)

        res_missing_home = self.run_sandbox(["bionic", "--dir", str(self.project)], extra_env={"HOME": None})
        self.assertNotEqual(res_missing_home.returncode, 0)
        self.assertNotIn("unbound variable", res_missing_home.stderr)
        self.assertIn("HOME is unset", res_missing_home.stderr)

    def test_bionic_dir_flag_mounts_workspace_and_skills_without_downloads(self) -> None:
        res = self.run_sandbox(["bionic", "--dir", str(self.project)])
        self.assertEqual(res.returncode, 0, res.stderr)

        cfg = self.inspect_container("agent-sandbox-bionic")
        mounts = {m["destination"]: m for m in cfg["mounts"]}
        self.assertIn("/workspace", mounts)
        self.assertEqual(mounts["/workspace"]["source"].rstrip("/"), str(self.project))
        self.assertEqual(mounts["/workspace"]["options"], [])

        self.assertIn("/home/agent/.lmstudio/skills", mounts)
        self.assertEqual(mounts["/home/agent/.lmstudio/skills"]["options"], ["ro"])

        for dst, m in mounts.items():
            self.assertNotIn("Downloads", dst)
            self.assertNotEqual(m["source"].rstrip("/"), str(self.home / "Downloads"))

    def test_dir_flag_before_agent_and_ro_mounts_with_basename_collision(self) -> None:
        res = self.run_sandbox([
            "--dir", str(self.project),
            "bionic",
            "--ro", str(self.extra_ro_1),
            "--ro", str(self.extra_ro_2),
        ])
        self.assertEqual(res.returncode, 0, res.stderr)

        cfg = self.inspect_container("agent-sandbox-bionic")
        mounts = {m["destination"]: m for m in cfg["mounts"]}
        self.assertIn("/home/agent/mounts/dataset-a", mounts)
        self.assertIn("/home/agent/mounts/dataset-a-2", mounts)
        self.assertEqual(mounts["/home/agent/mounts/dataset-a"]["options"], ["ro"])
        self.assertEqual(mounts["/home/agent/mounts/dataset-a-2"]["options"], ["ro"])

    def test_no_skills_flag_skips_skills_and_detects_conflict_on_reuse(self) -> None:
        res = self.run_sandbox(["bionic", "--dir", str(self.project), "--no-skills"])
        self.assertEqual(res.returncode, 0, res.stderr)

        cfg = self.inspect_container("agent-sandbox-bionic")
        mounts = {m["destination"]: m for m in cfg["mounts"]}
        self.assertNotIn("/home/agent/.lmstudio/skills", mounts)

        res2 = self.run_sandbox(["bionic", "--dir", str(self.project)])
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn("missing expected skills mount", res2.stderr)

    def test_workspace_safety_guard_blocks_sensitive_case_variants_private_and_ancestors(self) -> None:
        symlink_to_home = self.tmp / "sneaky-home"
        symlink_to_home.symlink_to(self.home)
        symlink_to_ssh = self.tmp / "sneaky-ssh"
        symlink_to_ssh.symlink_to(self.home / ".ssh")

        blocked_paths = [
            Path("/"),
            Path("/private"),
            Path("/private/etc"),
            Path("/usr"),
            self.home,
            self.home / "Downloads",
            self.home / "downloads",  # macOS case-insensitive APFS variant
            self.home / "DESKTOP",
            self.home / "documents",
            self.home / ".ssh",
            self.home / ".SSH",
            self.home / ".aws",
            self.home / ".CONFIG",
            self.home / "Library" / "Caches",
            self.home / "library" / "caches",
            symlink_to_home,
            symlink_to_ssh,
        ]
        for bad in blocked_paths:
            res = self.run_sandbox(["bionic", "--dir", str(bad)])
            self.assertNotEqual(res.returncode, 0, f"Should have rejected workspace {bad}")
            self.assertIn("refusing to mount", res.stderr)

        # Workspace that is a parent of SANDBOX_STATE_DIR must be rejected
        res_ancestor = self.run_sandbox(
            ["bionic", "--dir", str(self.project)],
            extra_env={"SANDBOX_STATE_DIR": str(self.project / ".agent-state")},
        )
        self.assertNotEqual(res_ancestor.returncode, 0)
        self.assertIn("refusing to mount", res_ancestor.stderr)

        # Also rejected via cwd when no --dir is given
        res_cwd = self.run_sandbox(["bionic"], cwd=self.home)
        self.assertNotEqual(res_cwd.returncode, 0)
        self.assertIn("refusing to mount", res_cwd.stderr)

    def test_ro_safety_guard_blocks_sensitive_dirs_and_case_variants(self) -> None:
        for bad in (
            Path("/private"),
            self.home,
            self.home / ".SSH",
            self.home / ".aws",
            self.home / "library" / "caches",
        ):
            res = self.run_sandbox(["bionic", "--dir", str(self.project), "--ro", str(bad)])
            self.assertNotEqual(res.returncode, 0, f"Should have rejected --ro {bad}")
            self.assertIn("refusing to mount", res.stderr)

    def test_reuse_rejects_mismatched_workspace_omitted_ro_and_legacy_downloads(self) -> None:
        res = self.run_sandbox(["bionic", "--dir", str(self.project), "--ro", str(self.extra_ro_1)])
        self.assertEqual(res.returncode, 0, res.stderr)

        # Mismatched workspace
        other_proj = self.tmp / "work" / "other-project"
        other_proj.mkdir(parents=True)
        res_diff_ws = self.run_sandbox(["bionic", "--dir", str(other_proj)])
        self.assertNotEqual(res_diff_ws.returncode, 0)
        self.assertIn("is mounted to", res_diff_ws.stderr)

        # Adding a new --ro mount
        res_new_ro = self.run_sandbox([
            "bionic", "--dir", str(self.project),
            "--ro", str(self.extra_ro_1),
            "--ro", str(self.extra_ro_2),
        ])
        self.assertNotEqual(res_new_ro.returncode, 0)
        self.assertIn("does not have --ro mount", res_new_ro.stderr)

        # Omitting an existing --ro mount must fail closed (prevent silent exposure)
        res_omitted_ro = self.run_sandbox(["bionic", "--dir", str(self.project)])
        self.assertNotEqual(res_omitted_ro.returncode, 0)
        self.assertIn("still has --ro mount", res_omitted_ro.stderr)

        # Re-running with matching --dir and --ro succeeds and starts stopped container
        st = json.loads(self.state_file.read_text())
        st["containers"]["agent-sandbox-bionic"]["running"] = False
        self.state_file.write_text(json.dumps(st))

        res_same = self.run_sandbox([
            "bionic", "--dir", str(self.project), "--ro", str(self.extra_ro_1), "link", "status"
        ])
        self.assertEqual(res_same.returncode, 0, res_same.stderr)
        self.assertIn(["start", "agent-sandbox-bionic"], self.read_logs())

        # Legacy container with /home/agent/Downloads mounted must fail closed
        st = json.loads(self.state_file.read_text())
        st["containers"]["agent-sandbox-bionic"]["configuration"]["mounts"].append({
            "source": str(self.home / "Downloads") + "/",
            "destination": "/home/agent/Downloads",
            "options": ["ro"],
        })
        self.state_file.write_text(json.dumps(st))
        res_legacy = self.run_sandbox([
            "bionic", "--dir", str(self.project), "--ro", str(self.extra_ro_1), "link", "status"
        ])
        self.assertNotEqual(res_legacy.returncode, 0)
        self.assertIn("legacy /home/agent/Downloads", res_legacy.stderr)

    def test_cdpath_and_dash_prefixed_dir_and_option_errors(self) -> None:
        dash_dir = self.tmp / "work" / "-dash-project"
        dash_dir.mkdir(parents=True)
        res = self.run_sandbox(
            ["bionic", "--dir", "-dash-project"],
            cwd=self.tmp / "work",
            extra_env={"CDPATH": f".:{self.tmp}"},
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        cfg = self.inspect_container("agent-sandbox-bionic")
        mounts = {m["destination"]: m for m in cfg["mounts"]}
        self.assertEqual(mounts["/workspace"]["source"].rstrip("/"), str(dash_dir))

        # Duplicate --dir and missing option values fail cleanly
        self.assertNotEqual(self.run_sandbox(["bionic", "--dir", str(self.project), "--dir", str(dash_dir)]).returncode, 0)
        self.assertNotEqual(self.run_sandbox(["bionic", "--dir"]).returncode, 0)
        self.assertNotEqual(self.run_sandbox(["bionic", "--ro"]).returncode, 0)

    def test_claude_codex_antigravity_skills_explicit_paths_and_passthrough(self) -> None:
        res_claude = self.run_sandbox(["claude", "--dir", str(self.project), "--", "-d"])
        self.assertEqual(res_claude.returncode, 0, res_claude.stderr)
        cfg_claude = self.inspect_container("agent-sandbox-claude")
        mounts_claude = {m["destination"]: m for m in cfg_claude["mounts"]}
        self.assertEqual(mounts_claude["/home/agent/.claude/skills"]["options"], ["ro"])
        self.assertEqual(mounts_claude["/home/agent/.agents/skills"]["options"], ["ro"])
        exec_claude = [c for c in self.read_logs() if c and c[0] == "exec"][-1]
        self.assertIn("/home/agent/.local/bin/claude", exec_claude)
        self.assertIn("--dangerously-skip-permissions", exec_claude)
        self.assertIn("-d", exec_claude)

        res_codex = self.run_sandbox(["codex", "--dir", str(self.project)])
        self.assertEqual(res_codex.returncode, 0, res_codex.stderr)
        mounts_codex = {m["destination"]: m for m in self.inspect_container("agent-sandbox-codex")["mounts"]}
        self.assertEqual(mounts_codex["/home/agent/.agents/skills"]["options"], ["ro"])
        self.assertNotIn("/home/agent/.codex/skills", mounts_codex)

        res_agy = self.run_sandbox(["agy", "--dir", str(self.project)])
        self.assertEqual(res_agy.returncode, 0, res_agy.stderr)
        mounts_agy = {m["destination"]: m for m in self.inspect_container("agent-sandbox-antigravity")["mounts"]}
        self.assertEqual(mounts_agy["/home/agent/.gemini/config/skills"]["options"], ["ro"])
        self.assertEqual(mounts_agy["/home/agent/.agents/skills"]["options"], ["ro"])

    def test_paths_with_spaces_and_ro_dir_named_skills_with_no_skills(self) -> None:
        spaced_ws = self.tmp / "work" / "my cool project"
        spaced_ws.mkdir(parents=True)
        ro_skills_named = self.tmp / "data" / "skills"
        ro_skills_named.mkdir(parents=True)

        res = self.run_sandbox(["bionic", "--dir", str(spaced_ws), "--no-skills", "--ro", str(ro_skills_named)])
        self.assertEqual(res.returncode, 0, res.stderr)

        res2 = self.run_sandbox(["bionic", "--dir", str(spaced_ws), "--no-skills", "--ro", str(ro_skills_named)])
        self.assertEqual(res2.returncode, 0, res2.stderr)

        cfg = self.inspect_container("agent-sandbox-bionic")
        mounts = {m["destination"]: m for m in cfg["mounts"]}
        self.assertEqual(mounts["/workspace"]["source"].rstrip("/"), str(spaced_ws))
        self.assertEqual(mounts["/home/agent/mounts/skills"]["source"].rstrip("/"), str(ro_skills_named))


if __name__ == "__main__":
    unittest.main()
