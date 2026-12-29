"""Exercise the same private snapshot used by backup, restore and preflight."""
import fcntl
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

scripts = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(scripts))
import gateway_fragments as parts

spec = importlib.util.spec_from_file_location("gate", scripts/"jumpgate-prepare.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class GatewaySources(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.config = self.root/"jumpgate/config"
        self.waf = self.config/"waf.d"
        self.waf.mkdir(parents=True)
        self.entry = self.config/parts.MAIN
        self.entry.write_text('# template\nincludes = ["waf.d/*.toml", "common/settings.toml"]\n[listener]\nbind="127.0.0.1:8000"\n')
        (self.config/"common").mkdir()
        (self.config/"common/settings.toml").write_text('[route_security.api]\n')
        (self.config/"common/unused.toml").write_text('unused')
        (self.config/parts.BASELINE).write_text("baseline")
        (self.waf/".draft.toml").write_text("hidden")
        self.rule = self.waf/"site.toml"
        self.rule.write_text('[[route_security.site.waf_rules]]\nid="rule"\n')

    def test_snapshot_preflight_and_restore(self):
        expected = parts.snapshot(self.config)
        self.assertEqual(set(expected), {parts.MAIN, parts.BASELINE, "waf.d/", "common/",
                                         "waf.d/site.toml", "common/settings.toml"})
        stage = self.root/"stage"
        stage.mkdir()
        parts.install(stage, expected, os.getuid(), os.getgid())
        self.assertEqual(parts.snapshot(stage), expected)
        backup = self.root/"snapshot"
        gate.backup_policy(self.root, backup)
        self.assertEqual(parts.snapshot(backup), expected)
        self.assertEqual((backup/"waf.d/site.toml").stat().st_mode & 0o777, 0o600)
        self.rule.write_text("changed")
        extra = self.waf/"extra.toml"
        extra.touch()
        with self.assertRaises(ValueError):
            gate.restore_policy(self.root, backup)
        self.assertEqual(self.rule.read_text(), "changed")
        extra.unlink()
        if os.getuid() == 0:
            gate.restore_policy(self.root, backup)
            self.assertEqual(self.rule.stat().st_uid, 65534)
        else:
            parts.install(self.config, parts.snapshot(backup), os.getuid(), os.getgid())
        self.assertEqual(parts.snapshot(self.config), expected)
        self.assertEqual((self.config/"common/unused.toml").read_text(), "unused")

    def test_rollback_checks_all_targets_before_replacing_any(self):
        saved = parts.snapshot(self.config)
        self.rule.write_text("live")
        (self.config/parts.BASELINE).write_text("live baseline")

        def restore():
            parts.install(self.config, saved, os.getuid(), os.getgid(), restore=True)

        pending = self.config/".gateway.toml.jumpgate-undo"
        pending.touch()
        with self.assertRaisesRegex(ValueError, "Pending"):
            restore()
        pending.unlink()
        # A late failure must also preserve the baseline and previous files.
        self.entry.unlink()
        self.entry.symlink_to(self.rule)
        with self.assertRaisesRegex(ValueError, "restore target"):
            restore()
        self.assertEqual(self.rule.read_text(), "live")
        self.assertEqual((self.config/parts.BASELINE).read_text(), "live baseline")
        self.assertFalse(list(self.config.rglob(".stage-*")))

    def test_empty_glob_legacy_python_and_busy_writer(self):
        self.rule.unlink()
        self.entry.write_text('includes = [ # [optional]\n "waf.d/*.toml", # optional\n]\n[listener]\n')
        with patch.object(parts, "tomllib", None):
            self.assertEqual(parts.patterns(b'includes = ["waf.d/site#1.toml"]'), ["waf.d/site#1.toml"])
            with self.assertRaises(ValueError):
                parts.patterns(b'includes = ["waf.d/site.toml",')
            saved = parts.snapshot(self.config)
            self.assertIn("waf.d/", saved)
            stage = self.root/"stage"
            stage.mkdir()
            parts.install(stage, saved, os.getuid(), os.getgid())
            self.assertTrue((stage/"waf.d").is_dir())
            self.assertEqual(parts.snapshot(stage), saved)
        with parts.directory_fd(self.config) as fd:
            fcntl.flock(fd, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError):
                parts.snapshot(self.config)

    def test_limits_and_invalid_patterns_prevent_partial_backup(self):
        backup = self.root/"snapshot"
        for pattern in ['"waf.d/*.toml", "waf.d/*.toml"', '"waf.d/s*.toml"',
                        '"waf.d/*.toml", "waf.d/site.toml"']:
            self.entry.write_text(f'includes = [{pattern}]\n')
            with self.assertRaises(ValueError):
                gate.backup_policy(self.root, backup)
            self.assertFalse(backup.exists())
        self.entry.write_text('includes = ["waf.d/site.toml"]\n')
        self.rule.write_bytes(b"x" * parts.LIMIT)
        with self.assertRaises(ValueError):
            gate.backup_policy(self.root, backup)
        self.rule.unlink()
        with self.assertRaises(FileNotFoundError):
            gate.backup_policy(self.root, backup)
        self.assertFalse(backup.exists())

    def test_unsafe_paths_and_interrupted_publication(self):
        pending = self.config/".gateway.toml.jumpgate-undo"
        pending.touch()
        with self.assertRaises(ValueError):
            parts.snapshot(self.config)
        pending.unlink()
        self.rule.unlink()
        self.rule.symlink_to(self.entry)
        with self.assertRaises(OSError):
            parts.snapshot(self.config)
        self.rule.unlink()
        self.waf.rename(self.config/"outside")
        self.waf.symlink_to(self.config/"outside")
        with self.assertRaises(OSError):
            parts.snapshot(self.config)
        for bad in ["../outside.toml", "x/y/z.toml", "/secret.toml", "x/.private.toml"]:
            self.entry.write_text('includes = ["' + bad + '"]\n')
            with self.assertRaises(ValueError):
                parts.snapshot(self.config)
        self.entry.write_text('[listener]\nbind="127.0.0.1:8000"\n')
        self.assertEqual(set(parts.snapshot(self.config)), {parts.MAIN, parts.BASELINE})


if __name__ == "__main__":
    unittest.main()
