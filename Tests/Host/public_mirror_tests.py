#!/usr/bin/env python3
"""Public snapshots cannot publish private history, unreviewed files or stale source."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
BASH = (Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Git/bin/bash.exe"
        if os.name == "nt" else shutil.which("bash"))


class PublicSnapshotTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.repo = Path(self.scratch.name) / "source"
        self.repo.mkdir()
        self.git("init", "-q")
        self.git("config", "user.name", "Synthetic owner")
        self.git("config", "user.email", "synthetic@example.invalid")
        for folder in (".github", "App", "Extractor", "Packages", "Tests", "scripts", "WindowsRecovery", "audit", "docs", ".claude", "App/docs", "App/.claude"):
            (self.repo / folder).mkdir(parents=True, exist_ok=True)
            (self.repo / folder / "fixture.txt").write_text(folder, encoding="utf-8")
        (self.repo / ".gitignore").write_text("build/\n", encoding="utf-8")
        (self.repo / ".gitattributes").write_text("* text=auto\n", encoding="utf-8")
        (self.repo / "project.yml").write_text("name: Synthetic\n", encoding="utf-8")
        (self.repo / "README.md").write_text("private project notes", encoding="utf-8")
        (self.repo / "App" / "secret.MD").write_text("private notes nested", encoding="utf-8")
        (self.repo / "private.txt").write_text("not public source", encoding="utf-8")
        for script in ("public-snapshot.sh", "sync-commit.sh", "sync-mirror.sh", "public_fixture_policy.py"):
            shutil.copyfile(ROOT / "scripts" / script, self.repo / "scripts" / script)
        self.git("add", "-A")
        self.git("commit", "-qm", "private ancestor")
        (self.repo / "App" / "fixture.txt").write_text("reviewed app source", encoding="utf-8")
        self.git("add", "App/fixture.txt")
        self.git("commit", "-qm", "reviewed source")
        (self.repo / "App" / "fixture.txt").write_text("new staged but not committed", encoding="utf-8")
        self.git("add", "App/fixture.txt")
        (self.repo / "App" / "untracked.txt").write_text("unreviewed", encoding="utf-8")
        self.sibling = self.repo.parent / "filemanager-ipad-polish"
        self.sibling.mkdir()
        (self.sibling / "owner-file.txt").write_text("leave untouched", encoding="utf-8")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, text=True).strip()

    def snapshot(self, revision="HEAD"):
        return subprocess.run([str(BASH), "scripts/public-snapshot.sh", revision, "synthetic source"],
                              cwd=self.repo, env=dict(os.environ, TASK="demo\ncore"), capture_output=True, text=True)

    def test_only_committed_allowlisted_source_no_private_parent_or_worktree_writes(self):
        before = self.git("status", "--porcelain", "--untracked-files=all")
        index = self.git("ls-files", "--stage")
        head = self.git("rev-parse", "HEAD")
        result = self.snapshot()
        self.assertEqual(result.returncode, 0, result.stderr)
        revision = result.stdout.strip()
        self.assertEqual(self.git("rev-list", "--parents", "-n", "1", revision), revision)
        files = self.git("ls-tree", "-r", "--name-only", revision).splitlines()
        self.assertIn("App/fixture.txt", files)
        self.assertIn("bench-task.txt", files)
        for forbidden in ("private.txt", "README.md", "App/secret.MD", "App/untracked.txt", "App/docs/fixture.txt", "App/.claude/fixture.txt", ".claude/fixture.txt", "audit/fixture.txt", "docs/fixture.txt"):
            self.assertNotIn(forbidden, files)
        self.assertEqual(self.git("show", revision + ":App/fixture.txt"), "reviewed app source")
        self.assertIn(head, self.git("log", "-1", "--format=%B", revision))
        self.assertEqual(self.git("status", "--porcelain", "--untracked-files=all"), before)
        self.assertEqual(self.git("ls-files", "--stage"), index)
        self.assertEqual(self.git("rev-parse", "HEAD"), head)
        self.assertEqual((self.sibling / "owner-file.txt").read_text(), "leave untouched")

    def test_committed_unreviewed_media_still_cannot_be_exported(self):
        (self.repo / "App" / "unreviewed.mp4").write_bytes(b"synthetic unreviewed stand-in")
        self.git("add", "App/unreviewed.mp4")
        self.git("commit", "-qm", "unreviewed blob included by mistake")
        result = self.snapshot()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("public fixture manifest missing", result.stderr)

    def test_invalid_commit_does_not_create_snapshot(self):
        result = self.snapshot("nonexistent-private-revision")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_projection_failure_never_reaches_public_push(self):
        (self.repo / "scripts/public-snapshot.sh").write_text("#!/bin/bash\nexit 4\n", encoding="utf-8", newline="\n")
        command = r"""
        git() { if [ "$1" = push ]; then printf 'MOCK PUSH'; return 0; fi; command git "$@"; }
        export -f git
        bash scripts/sync-commit.sh 'synthetic' bench/slot2/start
        """
        result = subprocess.run([str(BASH), "-c", command], cwd=self.repo, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MOCK PUSH", result.stdout)
        self.assertEqual((self.sibling / "owner-file.txt").read_text(), "leave untouched")


if __name__ == "__main__":
    unittest.main()
