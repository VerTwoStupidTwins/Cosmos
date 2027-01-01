"""Batch discovery and reversible, offline wiki integration."""
import contextlib
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import pymupdf

import editor
import ingest
import proposals
from topics import Catalog


class TopicTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.root = self.base / "wikis"
        self.root.mkdir()
        (self.root / "index.md").write_text("# Library\n")
        self.output = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.book = self.base / "03 - Process mining" / "A Book.PDF"
        self.book.parent.mkdir()
        with pymupdf.open() as doc:
            doc.new_page().insert_text((70, 80), "Event logs")
            doc.save(self.book)
        self.digest = hashlib.sha256(self.book.read_bytes()).hexdigest()
        self.proposal = dict(wiki="manufacturing", name=self.book.name, digest=self.digest,
                             category="Process mining", concepts=[
                                 dict(title="Replay", description="A comparison.", locator="PDF page 1",
                                      evidence="Check the logs.")])

        editor.materialize(self.root, dict(self.proposal, wiki="demo", digest="b" * 64))

    def test_batch(self):
        for number in (1, 2):
            source = self.base / f"Book{number}.pdf"
            source.write_text(str(number))
            digest = hashlib.sha256(source.read_bytes()).hexdigest()
            doc = dict(self.proposal, name=source.name, digest=digest, concepts=[dict(self.proposal["concepts"][0])])
            doc["concepts"][0]["related"] = ["demo.replay", "demo.missing"]
            if number == 1:
                doc["concepts"].append(dict(doc["concepts"][0], title="Held"))
            report = self.base / (digest + "-deep.md")
            report.write_text("# Draft · old · deep")
            doc["report"] = hashlib.sha256(report.read_bytes()).hexdigest()
            report.with_suffix(".json").write_text(json.dumps(doc))
        proposals.summarize(proposals.load(self.base), dict(indexed="now", wikis=["demo"],
                            pages={"demo.replay": dict(title="Replay", aliases=[])}))
        self.assertIn("Replay · 2 books", self.output.getvalue())
        self.assertIn("Absent from index demo.missing", self.output.getvalue())
        self.assertIn("legacy counters unavailable", self.output.getvalue())

        def run(apply=False, token=None):
            editor.review_batch(self.root, self.base, self.base, "manufacturing", ["held"],
                                apply, "manufacturing", token)
        before = editor.tree(self.root)
        run()
        self.assertEqual(before, editor.tree(self.root))
        token = self.output.getvalue().split("Batch preview fingerprint ")[1].split()[0]
        with self.assertRaisesRegex(ValueError, "Preview"):
            run(True, "wrong")
        run(True, token)
        catalog = Catalog(self.root)
        self.assertNotIn("manufacturing.held", catalog.pages)
        self.assertEqual(len(catalog.pages["manufacturing.replay"][1]["sources"]), 2)

    def test_plan(self):
        (self.base / "04").mkdir()
        (self.base / "04/copy.epub").write_bytes(self.book.read_bytes())
        (self.base / "link.pdf").symlink_to(self.book)
        (self.base / "catalog.md").write_text("- [A-Book](https://example.org/book.pdf)\n")
        with patch("sys.argv", ["ingest", str(self.base), "--recursive", "--plan", "--mode", "hybrid"]), \
                patch.dict("os.environ", KNOWLEDGE_ROOT=str(self.root)), patch("ingest.subprocess.run") as run:
            self.assertEqual(ingest.main(), 0)
            run.assert_not_called()
        result = self.output.getvalue()
        self.assertIn("1 distinct books", result)
        self.assertIn("https://example.org/book.pdf", result)
        self.assertIn("| manufacturing | Process mining | 1 | 1 | Approve wiki", result)
        (self.base / self.book.name).write_bytes(b"different")
        with patch("sys.argv", ["ingest", "-r", str(self.base)]), patch("ingest.upload") as upload:
            with self.assertRaisesRegex(ValueError, "Conflicting"):
                ingest.main()
            upload.assert_not_called()

    def test_offline_deep_plan(self):
        with patch("sys.argv", ["ingest", str(self.book), "--mode", "deep", "--plan"]), \
                patch.dict("os.environ", KNOWLEDGE_ROOT=str(self.root)), patch("ingest.subprocess.run") as run:
            self.assertEqual(ingest.main(), 0)
            run.assert_not_called()
        self.assertIn("3 Astra requests before checkpoint reuse", self.output.getvalue())

    def test_transfer(self):
        book = dict(path=self.book, digest=self.digest, folder=self.book.parent.name, url="")
        with patch("ingest.subprocess.run") as run:
            ingest.upload(book, None)
            run.assert_called_once()
            self.assertIn("--ignore-existing", run.call_args.args[0])
            self.assertIn(str(self.book), run.call_args.args[0])
            ingest.upload(book, "local")
            self.assertEqual(run.call_args.args[0][-1], "knowledge submit")
            mode, digest, name, hints = run.call_args.kwargs["input"].decode().split("\0")
            self.assertEqual((mode, digest, name), ("local", self.digest, self.book.name))
            self.assertEqual(json.loads(hints)["folder"], self.book.parent.name)
            ingest.upload(book, "deep", targeted=True)
            metadata = run.call_args.kwargs["input"].decode().split("\0")[-1]
            self.assertTrue(json.loads(metadata)["targeted"])

    def test_publication(self):
        import publication
        key = self.digest + "-local"
        report = self.base / (key + ".md")
        report.write_text("Evidence")
        self.proposal["report"] = hashlib.sha256(report.read_bytes()).hexdigest()
        self.proposal["concepts"].append(dict(self.proposal["concepts"][0], locator="Appendix"))
        (self.base / (key + ".json")).write_text(json.dumps(self.proposal))

        def run(action, scope=1, **args):
            publication.run(self.root, self.base, self.book.parent, self.base / "state", self.base,
                            dict(action=action, scope=scope, wiki="manufacturing", **args))

        before = editor.tree(self.root)
        run("preview", scope=["app", "fixture"], format="app")
        app = json.loads(self.output.getvalue().splitlines()[-1])
        self.assertTrue(app["books"] and app["diff"])
        self.assertRegex(app["code"], r"^[0-9a-f]{10}$")
        run("preview")
        code = self.output.getvalue().split("Approve manufacturing ")[1].split()[0]
        with self.assertRaises(FileNotFoundError):
            run("publish", scope=2, code=code)
        with self.assertRaises(ValueError):
            run("publish", code="invalid")
        original = self.book.read_bytes()
        self.book.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "book changed"):
            run("publish", code=code)
        self.book.write_bytes(original)
        self.assertEqual(before, editor.tree(self.root))
        run("publish", code=code)
        path, meta = Catalog(self.root).pages["manufacturing.replay"]
        self.assertEqual(len(meta["sources"]), 1)
        self.assertEqual((self.root / path).read_text().count("## Draft evidence"), 2)
        run("preview")
        self.assertIn("No unpublished books", self.output.getvalue())

    def test_approved_review(self):
        key = self.digest + "-local"
        report = self.base / (key + ".md")
        report.write_text("Example")
        self.proposal["report"] = hashlib.sha256(report.read_bytes()).hexdigest()
        (self.base / (key + ".json")).write_text(json.dumps(self.proposal))

        def review(apply=False, approval=None):
            editor.review(self.root, self.base, self.book.parent, key, apply, approval)

        before = editor.tree(self.root)
        review()
        self.assertIn("process-mining/replay.md", self.output.getvalue())
        with self.assertRaisesRegex(ValueError, "approve-wiki"):
            review(True, "wrong")
        self.assertEqual(before, editor.tree(self.root))
        review(True, "manufacturing")
        after = editor.tree(self.root)
        review(True)
        self.assertEqual(after, editor.tree(self.root))
        self.assertIn("manufacturing.replay", Catalog(self.root).pages)
        self.book.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "Original changed"):
            review(True)
        report.write_text("changed")
        with self.assertRaisesRegex(ValueError, "Stale"):
            review(True)

    def test_extend_and_crosslink(self):
        editor.integrate(self.root, self.proposal, True, "manufacturing")
        self.proposal.update(wiki="data-analysis", category="Data")
        self.proposal["concepts"][0]["related"] = ["manufacturing.replay"]
        editor.integrate(self.root, self.proposal, True, "data-analysis")
        self.proposal.update(digest="a"*64, name="example.pdf", category="Verification")
        editor.integrate(self.root, self.proposal, True)
        catalog = Catalog(self.root)
        path, meta = catalog.pages["data-analysis.replay"]
        self.assertEqual(path.parent.name, "data")
        self.assertEqual(meta["x-knowledge-crosslinks"], ["manufacturing.replay"])
        self.assertEqual(len(meta["sources"]), 2)
        self.proposal.update(wiki="../unsafe")
        with self.assertRaises(ValueError):
            editor.integrate(self.root, self.proposal, True, "../unsafe")
