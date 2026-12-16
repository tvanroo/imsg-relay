"""Offline smoke and failure tests. Run python3 -B scripts/test_release_site.py."""
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import release_site as site
else:
    import release_site as site


OLD, NEW = "8.9.3", "8.10.0"
BUILD = 4100
PAYLOAD = b"synthetic installer data"
HASH = hashlib.sha256(PAYLOAD).hexdigest()
PRIOR_HASH = "c" * 64
FILES = (site.DATA, site.FEED, site.CASK)


def feed(version=NEW, build=BUILD, length=len(PAYLOAD)):
    return f"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><link>{site.WEB}/appcast.xml</link><item>
<sparkle:shortVersionString>{version}</sparkle:shortVersionString>
<sparkle:version>{build}</sparkle:version>
<enclosure url="{site.download(version)}" length="{length}" sparkle:edSignature="fixture"/>
</item></channel></rss><!-- sparkle-signatures: synthetic -->""".encode()


class ReleaseSiteTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / "platform"
        self.dmg = self.root.parent / Path(site.download(NEW)).name
        self.dmg.write_bytes(PAYLOAD)
        self.sources = {
            site.DATA: (
                f"export const DOWNLOAD_DMG_URL =\n  '{site.download(OLD)}';\n"
                f"export const RELEASE_TAG = 'mac-relay-v{OLD}';\n"
                "export const DMG_SHA256_STATUS = {\n"
                f"  version: '{OLD}',\n  digest: '{PRIOR_HASH}',\n}};\n"
            ).encode(),
            site.FEED: feed(OLD, BUILD - 1),
            site.CASK: f'  version "{OLD}"\n  sha256 "{PRIOR_HASH}"\n'.encode(),
            "site/scripts/guide-release.mjs": b"fixture",
            "site/scripts/guide-validation.mjs": b"fixture",
            "site/docs/guide-release.md": b"fixture",
        }
        self.exports = {}
        guides = []
        for i in range(19):
            slug = f"example-{i}"
            path = f"/guides/{slug}/"
            guides.append({"slug": slug, "path": path})
            self.exports[site.WEB + path + "index.md"] = f"# {slug}\n".encode()
            self.sources["site/dist" + path + "index.md"] = f"# {slug}\n".encode()
        self.sources[site.BASELINE] = json.dumps({"guides": guides}).encode()
        for name, data in self.sources.items():
            path = self.root / name
            path.parent.mkdir(exist_ok=True, parents=True)
            path.write_bytes(data)
        self.fetches = {site.download(NEW): PAYLOAD}
        self.commands = []
        self.generated = feed()
        self.origin = site.PLATFORM
        self.head = self.remote = "a" * 40
        self.status = ""
        self.on_sign = lambda: None
        self.stub(patch.dict(os.environ, {"PLATFORM_DIR": str(self.root)}, clear=True))
        self.stub(patch.object(site, "git", side_effect=self.git))
        self.fetch = self.stub(patch.object(site, "fetch", side_effect=self.fetches.__getitem__))
        self.stub(patch.object(subprocess, "Popen", side_effect=AssertionError("unexpected process")))
        self.stub(patch.object(subprocess, "run", side_effect=self.command))

    def stub(self, mock):
        obj = mock.start()
        self.addCleanup(mock.stop)
        return obj

    def git(self, root, *args):
        self.assertEqual(root, self.root)
        if args[:2] == ("ls-files", "--error-unmatch"):
            self.assertIn(args[2], self.sources)
            return args[2]
        return {
            ("rev-parse", "--show-toplevel"): str(self.root),
            ("remote", "get-url", "origin"): self.origin,
            ("rev-parse", "HEAD"): self.head,
            ("status", "--porcelain", "--untracked-files=all"): self.status,
            ("ls-remote", "--exit-code", site.PLATFORM, "refs/heads/main"): self.remote + "\trefs/heads/main",
        }[args]

    def command(self, cmd, *, check):
        self.assertTrue(check)
        self.assertEqual(cmd[0].parent, site.SCRIPTS)
        self.commands.append(cmd[0].name)
        self.assertEqual(cmd[cmd.index("--dmg") + 1], self.dmg)
        self.assertEqual(cmd[cmd.index("--version") + 1], NEW)
        self.assertEqual(cmd[cmd.index("--build-number") + 1], str(BUILD))
        if cmd[0].name == "publish-release.sh":
            self.assertEqual(cmd[cmd.index("--mode") + 1], "verify-only")
            self.assertEqual(cmd[cmd.index("--repo") + 1], "tvanroo/imsg-relay")
        else:
            self.assertEqual(cmd[0].name, "generate-appcast.sh")
            self.assertEqual(cmd[cmd.index("--env") + 1], "prod")
            self.on_sign()
            Path(cmd[cmd.index("--out") + 1]).write_bytes(self.generated)

    def invoke(self, *flags, version=NEW):
        argv = ["release_site.py", version, str(BUILD), str(self.dmg), *flags]
        with patch.object(sys, "argv", argv), redirect_stdout(io.StringIO()):
            site.main()

    def snapshot(self):
        return {str(p.relative_to(self.root)): p.read_bytes()
                for p in self.root.rglob("*") if p.is_file()}

    def test_only_three_metadata_files_change_without_deploy(self):
        self.invoke()
        files = self.snapshot()
        self.assertEqual(set(files), set(self.sources))
        self.assertEqual({k for k in files if files[k] != self.sources[k]}, set(FILES))
        for name in (site.CASK, site.DATA):
            expected = self.sources[name].replace(OLD.encode(), NEW.encode()).replace(
                PRIOR_HASH.encode(), HASH.encode())
            self.assertEqual(files[name], expected)
        self.assertEqual(files[site.FEED], feed())
        self.assertEqual(self.commands, ["publish-release.sh", "generate-appcast.sh"])

    def test_rejects_duplicate_downgrade_and_reused_build(self):
        for version, build in [(OLD, BUILD), ("8.9.2", BUILD), (NEW, BUILD - 1), (NEW, BUILD - 2)]:
            with self.subTest(version=version, build=build), self.assertRaises(ValueError):
                site.updated_metadata(self.sources, version, build, HASH)

    def test_rejects_wrong_installer_name_or_unpublished_bytes(self):
        with self.assertRaises(ValueError):
            self.invoke(version="8.10.1")
        self.fetches[site.download(NEW)] = b"wrong"
        with self.assertRaises(ValueError):
            self.invoke()
        self.assertFalse(self.commands)
        self.assertEqual(self.snapshot(), self.sources)

    def test_rejects_dirty_platform_wrong_origin_and_stale_main(self):
        for key, value in [("status", "?? draft"), ("origin", "wrong"), ("remote", "b" * 40)]:
            with self.subTest(key=key), patch.object(self, key, value), self.assertRaises(ValueError):
                self.invoke()
        self.assertFalse(self.commands)
        self.assertEqual(self.snapshot(), self.sources)

    def test_rejects_inconsistent_prior_digest(self):
        (self.root / site.CASK).write_bytes(self.sources[site.CASK].replace(PRIOR_HASH.encode(), b"d" * 64))
        before = self.snapshot()
        with self.assertRaises(ValueError):
            self.invoke()
        self.assertFalse(self.commands)
        self.assertEqual(self.snapshot(), before)

    def test_rejects_invalid_generated_feed(self):
        for data in [feed("8.10.1"), feed(build=BUILD + 1), feed(length=1),
                     feed().split(b"<!--")[0], feed().replace(b"mac-relay.com", b"example.org")]:
            self.generated = data
            with self.subTest(feed=data), self.assertRaises(ValueError):
                self.invoke()
            self.assertEqual(self.snapshot(), self.sources)

    def test_changed_tip_even_if_both_local_and_remote_advance(self):
        def advance():
            self.remote = self.head = "b" * 40
        self.on_sign = advance
        with self.assertRaises(ValueError):
            self.invoke()
        self.assertEqual(self.snapshot(), self.sources)

    def test_installer_changed_during_signing(self):
        self.on_sign = lambda: self.dmg.write_bytes(b"x" * len(PAYLOAD))
        with self.assertRaises(ValueError):
            self.invoke()
        self.assertEqual(self.snapshot(), self.sources)

    def test_signing_failure_preserves_every_file(self):
        def fail():
            raise subprocess.CalledProcessError(1, "synthetic-sign")
        self.on_sign = fail
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke()
        self.assertEqual(self.snapshot(), self.sources)

    def test_failed_replacement_rolls_back_previous_writes(self):
        original_replace = Path.replace

        def fail_on_cask(staged, destination):
            if destination == self.root / site.CASK:
                raise OSError("synthetic write failure")
            return original_replace(staged, destination)

        with patch.object(Path, "replace", fail_on_cask), self.assertRaisesRegex(OSError, "synthetic"):
            self.invoke()
        self.assertEqual(self.snapshot(), self.sources)

    def test_rejects_missing_protected_mapping_before_signing(self):
        baseline = self.root / site.BASELINE
        guides = json.loads(baseline.read_bytes())["guides"]
        baseline.write_text(json.dumps({"guides": guides[:17]}))
        before = self.snapshot()
        with self.assertRaises(ValueError):
            self.invoke()
        self.assertFalse(self.commands)
        self.assertEqual(self.snapshot(), before)

    def test_rejects_unexpected_metadata_symlink(self):
        target = self.root.parent / "other-file"
        path = self.root / site.DATA
        path.rename(target)
        path.symlink_to(target)
        with self.assertRaises(ValueError):
            self.invoke()
        self.assertFalse(self.commands)
        self.assertTrue(path.is_symlink())
        self.assertEqual(target.read_bytes(), self.sources[site.DATA])

    def prepare_verification(self):
        self.invoke()
        self.commands.clear()
        self.fetches.update(self.exports)
        self.fetches[site.WEB + "/appcast.xml"] = feed()
        self.fetches[site.WEB + "/download/"] = f"{HASH} {site.download(NEW)}".encode()
        return self.snapshot()

    def test_live_verification_rejects_stale_feed_or_wrong_download(self):
        before = self.prepare_verification()
        for path, value in [("/appcast.xml", feed(OLD)), ("/download/", b"wrong")]:
            with self.subTest(path=path), patch.dict(self.fetches, {site.WEB + path: value}):
                with self.assertRaises(ValueError):
                    self.invoke("--verify-live")
        self.assertFalse(self.commands)
        self.assertEqual(self.snapshot(), before)

    def test_live_verification_is_read_only_and_rejects_stale_markdown(self):
        before = self.prepare_verification()
        self.invoke("--verify-live")
        self.assertTrue(set(self.exports).issubset({c.args[0] for c in self.fetch.call_args_list}))
        self.fetches[site.WEB + "/guides/example-18/index.md"] = b"stale"
        with self.assertRaisesRegex(ValueError, "example-18"):
            self.invoke("--verify-live")
        self.assertFalse(self.commands)
        self.assertEqual(self.snapshot(), before)


if __name__ == "__main__":
    unittest.main()
