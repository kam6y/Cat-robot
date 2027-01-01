import hashlib
import tempfile
import unittest
from pathlib import Path

from setup_assets import reuse


class ReuseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.source, self.target = root / "old", root / "new"
        (self.source / "onnx").mkdir(parents=True)
        (self.source / "onnx/model").write_bytes(b"data")
        (self.source / "key").write_text("private")
        self.files = [{"path": "onnx/model", "size": 4, "sha256": hashlib.sha256(b"data").hexdigest()}]

    def test_only_pinned_files_are_copied(self):
        reuse(self.source, self.target, self.files)
        self.assertEqual((self.target / "onnx/model").read_bytes(), b"data")
        self.assertFalse((self.target / "key").exists())

    def test_invalid_cache_leaves_no_partial_install(self):
        self.files[0]["sha256"] = "0" * 64
        reuse(self.source, self.target, self.files)
        self.assertFalse(self.target.exists())

    def test_existing_target_is_untouched(self):
        self.target.mkdir()
        reuse(self.source, self.target, self.files)
        self.assertEqual(list(self.target.iterdir()), [])

    def test_unsafe_path_is_rejected(self):
        self.files[0]["path"] = "../key"
        with self.assertRaises(ValueError):
            reuse(self.source, self.target, self.files)
        self.assertFalse(self.target.exists())
