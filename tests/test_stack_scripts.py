from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


class StackScriptsTest(unittest.TestCase):
    def test_brewfile_contains_dual_blackhole_and_core_stack(self) -> None:
        brewfile = (REPO_ROOT / "Brewfile").read_text(encoding="utf-8")
        for token in (
            'tap "lizardbyte/homebrew"',
            'cask "tailscale-app"',
            'brew "lizardbyte/homebrew/sunshine"',
            'cask "sonobus"',
            'cask "blackhole-2ch"',
            'cask "blackhole-16ch"',
            'cask "betterdisplay"',
        ):
            self.assertIn(token, brewfile)

    def test_upstreams_manifest_is_valid_json(self) -> None:
        manifest = json.loads((REPO_ROOT / "upstreams.json").read_text(encoding="utf-8"))
        ids = {item["id"] for item in manifest["upstreams"]}
        self.assertEqual(
            ids,
            {
                "sunshine",
                "moonlight-android",
                "sonobus",
                "blackhole",
                "tailscale",
                "easytier",
                "open-skydive",
            },
        )

    def test_shell_scripts_syntax_and_dry_run(self) -> None:
        scripts = [
            "scripts/setup-mac.sh",
            "scripts/restore-mac.sh",
            "scripts/start-mac-hud.sh",
            "scripts/doctor-mac.sh",
            "scripts/fetch-android-apks.sh",
            "scripts/sync-upstreams.sh",
            "scripts/start-companion.sh",
        ]
        for rel in scripts:
            path = REPO_ROOT / rel
            self.assertTrue(path.exists(), f"Missing script: {rel}")
            res = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Syntax error in {rel}: {res.stderr}")

        for dry_script in (
            "scripts/setup-mac.sh",
            "scripts/start-mac-hud.sh",
            "scripts/doctor-mac.sh",
            "scripts/fetch-android-apks.sh",
        ):
            res = subprocess.run(
                ["bash", str(REPO_ROOT / dry_script), "--dry-run"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"Dry-run failed for {dry_script}: {res.stderr}")


if __name__ == "__main__":
    unittest.main()
