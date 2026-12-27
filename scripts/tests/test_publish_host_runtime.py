import json
import os
import runpy
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
TARGETS = ("darwin-arm64", "darwin-x86_64", "linux-arm64", "linux-x86_64")


class PublishHostRuntimeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.checkout = Path(temporary.name) / "checkout"
        self.public = Path(temporary.name) / "public"
        scripts = self.checkout / "scripts"
        scripts.mkdir(parents=True)
        for name in ("publish-host-runtime-artifacts", "tmux-runtime-config.sh"):
            shutil.copy2(ROOT / "scripts" / name, scripts / name)
        for name in ("LICENSE", "THIRD-PARTY-NOTICES.txt"):
            (self.checkout / name).write_text(name)

        artifacts = self.checkout / ".local/host-runtime"
        for tool in ("agentty-notify", "agentty-host-connector"):
            self.write_executable(scripts / f"{tool}-source-hash", f"#!/bin/sh\necho {tool}-hash\n")
            stamp = artifacts / f".{tool}-source.sha256"
            stamp.parent.mkdir(parents=True, exist_ok=True)
            stamp.write_text(f"{tool}-hash\n")
        for target in TARGETS:
            for name in ("tmux", "agentty-notify", "agentty-host-connector"):
                self.write_executable(artifacts / target / name, f"{target} {name}")
            for name in ("xterm-256color", "tmux-256color"):
                entry = artifacts / target / "terminfo" / name[0] / name
                entry.parent.mkdir(parents=True, exist_ok=True)
                entry.write_text(name)
        self.tmux = artifacts / "linux-x86_64/tmux"

    def write_executable(self, path, content):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        path.chmod(0o755)

    def publish(self):
        return subprocess.run(
            [self.checkout / "scripts/publish-host-runtime-artifacts", "--latest"],
            env={
                **os.environ,
                "AGENTTY_HOST_RUNTIME_PUBLIC_ROOT": str(self.public),
                "AGENTTY_SKIP_HOST_CONNECTOR_SMOKE": "1",
            },
            capture_output=True,
            text=True,
        )

    def latest_release(self):
        manifest = json.loads((self.public / "latest.json").read_text())
        return self.public / "releases" / manifest["runtime_version"]

    def test_retry_reuses_only_a_matching_published_manifest(self):
        publish = runpy.run_path(str(ROOT / "scripts/publish-host-runtime-r2"))["publish_release"]
        version = "latest-012345abcdef"
        release = self.public / "releases" / version
        release.mkdir(parents=True)
        candidate = release / "manifest.json"
        expected = {"runtime_version": version, "generated_at": "2026-01-02T00:00:00Z", "targets": {"test": "a"}}
        existing = {**expected, "generated_at": "2026-01-01T00:00:00Z"}
        published = self.public / "remote-manifest"
        published.write_text(json.dumps(existing) + "\n")

        def transfer(operation, *args, **kwargs):
            if operation == "lsjson":
                return '{"IsDir":false}'
            if operation == "copyto":
                shutil.copyfile(published, args[-1])
            else:
                self.assertEqual("check", operation)
                self.assertEqual(published.read_bytes(), candidate.read_bytes())

        with patch.dict(publish.__globals__, rclone=transfer, REMOTE="example:bucket"):
            candidate.write_text(json.dumps(expected))
            publish(version, self.public)
            self.assertEqual(published.read_bytes(), candidate.read_bytes())
            candidate.write_text(json.dumps({**expected, "targets": {"test": "b"}}))
            with self.assertRaisesRegex(ValueError, "manifest differs"):
                publish(version, self.public)

    def test_published_runtimes_are_immutable(self):
        first = self.publish()
        self.assertEqual(0, first.returncode, first.stderr)
        first_release = self.latest_release()

        unchanged = self.publish()
        self.assertEqual(0, unchanged.returncode, unchanged.stderr)
        self.assertEqual(first_release, self.latest_release())

        self.tmux.write_text("changed tmux")
        changed = self.publish()
        self.assertEqual(0, changed.returncode, changed.stderr)
        release = self.latest_release()
        self.assertNotEqual(first_release, release)
        self.assertEqual("changed tmux", (release / "linux-x86_64/tmux").read_text())
        self.assertEqual("linux-x86_64 tmux", (first_release / "linux-x86_64/tmux").read_text())
        self.assertTrue((release / "manifest.json").is_file())
        self.assertEqual({first_release, release}, set((self.public / "releases").iterdir()))

        published = release / "linux-x86_64/tmux"
        published.write_text("other bytes")

        refused = self.publish()
        self.assertEqual(1, refused.returncode)
        self.assertIn("overwrite", refused.stderr)
        self.assertEqual("other bytes", published.read_text())


if __name__ == "__main__":
    unittest.main()
