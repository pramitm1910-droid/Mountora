import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

module = runpy.run_path("scripts/sync-public-downloads.py")
WEB, API, FILES = (module[k] for k in ("WEB", "API", "FILES"))


class DownloadLinks(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.readme = self.root / "README.md"
        block = "<!-- mountora-beta:start -->\n%s\n<!-- mountora-beta:end -->"
        self.readme.write_text(block % "<!-- mountora-managed-tag:v0.1.0-beta.3 -->\nold link\n")
        (self.root / "guide.html").write_text(block % "old installer")
        (self.root / "index.html").write_text('data-release-beta="v0.1.0-beta.3"\n' + block % "old installer")

    def event(self, tag, action, *, draft=False, prerelease=True, names=FILES):
        assets = [dict(name=n, state="uploaded", browser_download_url=f"{WEB}/releases/download/{tag}/{n}")
                  for n in names]
        path = self.root / "event.json"
        path.write_text(json.dumps(dict(action=action, release=dict(tag_name=tag, draft=draft, prerelease=prerelease,
                            id=42, url=API + "42", assets=assets))))
        with patch.object(sys, "argv", ["sync", str(path), str(self.readme), str(self.root)]):
            with patch.dict(module["main"].__globals__, {"authenticate": lambda *args: ("0.2.6", "9", "a" * 64)}):
                module["main"]()

    def test_later_public_prerelease(self):
        self.event("v0.1.0-beta.4", "published")
        self.assertIn("build 9", self.readme.read_text())
        self.assertIn("Mountora-source.zip", (self.root / "index.html").read_text())

    def test_older_withdrawal_and_draft_leave_current_links(self):
        self.event("v0.1.0-beta.2", "unpublished")
        self.event("v0.1.0-beta.4", "published", draft=True)
        self.event("v0.2.0", "published", prerelease=False)
        self.assertIn("old link", self.readme.read_text())

    def test_current_release_withdrawal_disables_download(self):
        self.event("v0.1.0-beta.3", "unpublished")
        self.assertIn("downloads are paused", self.readme.read_text())
        self.assertIn('data-release-beta=""', (self.root / "index.html").read_text())

    def test_removing_current_installer_disables_download(self):
        self.event("v0.1.0-beta.3", "edited", names=FILES[1:])
        self.assertIn("downloads are paused", self.readme.read_text())


if __name__ == "__main__":
    unittest.main()
