"""End-to-end queue and extraction with synthetic books and offline model doubles."""
from pathlib import Path
import hashlib
import io
import tempfile
import threading
import unittest
import zipfile
from unittest.mock import patch

import pymupdf
import reader
import intake
import proposals
import json
import socket
from datetime import datetime, timezone


class BookTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        for key in ("QUEUE", "REPORTS", "INBOX", "WIKIS"):
            path = base / key
            path.mkdir()
            self.enterContext(patch.object(reader, key, path))
        self.state = base
        self.file = reader.INBOX / "Example book.pdf"
        with pymupdf.open() as doc:
            for n in range(4):
                page = doc.new_page()
                page.insert_text((50, 80), f"Chapter-{n}")
                if n == 2:
                    page.draw_rect((55, 105, 200, 125))
            doc.set_toc([[1, str(n), n + 1] for n in range(4)])
            doc.save(self.file)
        self.cloud = self.enterContext(patch.object(reader, "astra", return_value="Astra analysis"))
        def model(prompt, images, schema=None):
            if schema:
                return reader.json.dumps(dict(wiki="example", category="Testing", concepts=[
                    dict(title="Example", description="Example concept", evidence="A test claim.",
                         section=1, related=["made.up"]), dict(title="Invalid", section=999)]))
            return "Difficulty: 9" if "Chapter-2" in prompt else "Difficulty: 2"

        self.local = self.enterContext(patch.object(reader, "nabu", side_effect=model))
        self.enterContext(patch("sys.stdout", new=io.StringIO()))

    def submit(self, mode):
        digest = hashlib.sha256(self.file.read_bytes()).hexdigest()
        reader.submit(f"{mode}\0{digest}\0{self.file.name}".encode())
        return reader.json.loads((reader.QUEUE / f"{digest}-{mode}.json").read_text())

    def run_job(self, request):
        reader.process(request, self.state)
        return (reader.REPORTS / (reader.job_id(request["name"], request["digest"], request["mode"]) + ".md")).read_text()

    def test_read_only_inbox(self):
        (reader.WIKIS / "index.md").write_text("# Library")
        batch = reader.INBOX / "Sources" / "05 - Quality"
        batch.mkdir(parents=True)
        (batch / "copy.pdf").write_bytes(self.file.read_bytes())
        (batch / "Manual.EPUB").write_bytes(b"manual")
        (batch / ".hidden.pdf").write_bytes(b"hidden")
        (batch / "notes.md").write_text("notes")
        (batch / "link.pdf").symlink_to(self.file)
        (batch / "loop").symlink_to(reader.INBOX)
        with patch.object(intake, "authorize") as authorize, patch.object(reader, "submit") as submit:
            client, server = socket.socketpair()
            with client, server:
                client.sendall(b'{"view":"inbox","folder":"","page":1}\n')
                intake.serve(server)
                listing = json.loads(client.recv(8192))
            self.assertIn("2 distinct books · 2 unsubmitted", listing)
            self.assertIn("1 extra", listing)
            self.assertNotIn("copy.pdf", listing)
            self.assertNotIn("copy.pdf", intake.inventory("."))
            detail = intake.inventory("05")
            self.assertIn("Manual.EPUB", detail)
            self.assertIn("copy.pdf", detail)
            self.assertNotIn("hidden", detail)
            self.assertNotIn("link.pdf", detail)
            self.assertNotIn("notes.md", detail)
            self.assertIn("No visible", intake.inventory("../../etc"))
            authorize.assert_not_called()
            submit.assert_not_called()
            self.local.assert_not_called()
            self.cloud.assert_not_called()
        request = self.submit("deep")
        self.assertIn("1 queued", intake.inventory(""))
        self.run_job(request)
        self.assertIn("1 awaiting review", intake.inventory(""))
        next(reader.REPORTS.glob("*.json")).unlink()
        self.assertIn("missing or stale proposal", intake.inventory(""))
        wiki = reader.WIKIS / "example"
        wiki.mkdir()
        (wiki / "book.md").write_text("---\nx-knowledge-id: example.book\nx-knowledge-sha256: "
                                      + request["digest"] + "\n---\n")
        self.assertIn("1 published, 1 unsubmitted", intake.inventory(""))

    def test_authenticated_pickup(self):
        entry = {"id": 4, "time": datetime.now(timezone.utc).isoformat(),
                 "text": 'ingest "~/Downloads/ingest/example.pdf" --deep'}
        request = dict(session="fixture", conversation=1, number=4)

        def call(packet):
            client, server = socket.socketpair()
            with client, server:
                client.sendall(json.dumps(packet).encode() + b"\n")
                intake.serve(server)
                return json.loads(client.recv(8192))

        with patch.object(intake, "PENDING", self.state), patch("intake.subprocess.check_output",
                return_value=json.dumps(dict(turns=[dict(input=entry)]))):
            self.assertIn("refused", call(dict(request, number=3)))
            self.assertIn("refused", call(dict(request, path="/wrong")))
            result = call(request)
            self.assertIn("waiting for Odin", result)
            self.assertEqual(call(request), result)
            self.assertEqual(len(list(intake.receipts())), 1)
            self.assertFalse(list(reader.QUEUE.iterdir()))

    def test_ingestion_command(self):
        for invalid in ["ingest /etc/passwd", "ingest inbox:/../../a.pdf", "ingest inbox: --hybrid --deep",
                        "ingest inbox: --targeted", "ingest inbox: --deep extra", "ingest inbox: --deep\nother"]:
            with self.assertRaises(ValueError):
                intake.parse(invalid)
        cmd = intake.parse('ingest files at "~/Downloads/ingest/Example book.pdf" --deep --targeted')
        self.assertTrue(cmd["targeted"] and cmd["desktop"])
        with patch("ingest.upload", return_value=True) as upload:
            intake.process(reader.INBOX, cmd)
            upload.assert_called_once()
        self.assertFalse(list(reader.QUEUE.iterdir()))

    def test_inbox_preview_and_queue(self):
        directory = reader.INBOX / "Books"
        directory.mkdir()
        self.file = self.file.rename(directory / self.file.name)
        cmd = intake.parse("ingest /srv/knowledge/inbox/Books --recursive")
        self.assertEqual(cmd["mode"], "local")
        self.assertIn("1 distinct", intake.process(reader.INBOX, dict(cmd, plan=True)))
        self.assertFalse(list(reader.QUEUE.iterdir()))
        self.assertIn("1 submitted", intake.process(reader.INBOX, cmd))
        self.assertIn("1 already requested", intake.process(reader.INBOX, cmd))
        reader.work(self.state)
        self.assertEqual(len(list(reader.REPORTS.glob("*.md"))), 1)
        proposal = list(proposals.load(reader.REPORTS))[0][2]
        self.assertEqual(reader.editor.original(reader.INBOX, proposal), self.file)
        self.cloud.assert_not_called()
        (reader.INBOX / "link").symlink_to(directory)
        with self.assertRaises(ValueError):
            intake.process(reader.INBOX, dict(cmd, relative="link"))

    def test_public_review(self):
        for mode in ("local", "hybrid", "deep"):
            self.run_job(self.submit(mode))
        data = list(proposals.load(reader.REPORTS))
        mock = self.cloud
        mock.reset_mock()
        proposals.public_review(data, mock)
        mock.assert_called_once()
        self.assertEqual(mock.call_args.args[0].count("Example book.pdf"), 1)
        with self.assertRaises(ValueError):
            proposals.public_review([r for r in data if not r[0].endswith("-deep")], mock)
        mock.assert_called_once()

    def test_local(self):
        result = self.run_job(self.submit("local"))
        self.assertIn("PDF page 4", result)
        self.cloud.assert_not_called()

    def test_discovery(self):
        digest = hashlib.sha256(self.file.read_bytes()).hexdigest()
        header = f"local\0{digest}\0{self.file.name}\0"
        hints = dict(folder="03 - Process mining", url="https://example.org/book.pdf")
        reader.submit((header + reader.json.dumps(hints)).encode())
        request = reader.json.loads((reader.QUEUE / f"{digest}-local.json").read_text())
        self.assertIn("manufacturing / Process mining", self.run_job(request))
        proposal = reader.json.loads((reader.REPORTS / f"{digest}-local.json").read_text())
        self.assertEqual(proposal["url"], hints["url"])
        self.assertEqual(len(proposal["concepts"]), 1)
        self.assertEqual(proposal["concepts"][0]["locator"], "PDF page 1")
        self.assertEqual(proposal["concepts"][0]["related"], [])
        for bad in [dict(folder="../bad"), dict(url="file:///dev/null"), dict(mode="deep")]:
            with self.assertRaises(reader.Problem):
                reader.submit((header + reader.json.dumps(bad)).encode())
        self.cloud.assert_not_called()

    def test_hybrid(self):
        result = self.run_job(self.submit("hybrid"))
        self.assertIn(reader.ASTRA, result)
        self.assertEqual(self.cloud.call_count, 2)
        for prompt, images in (call.args for call in self.cloud.call_args_list):
            self.assertIn("Chapter-2", prompt)
            self.assertNotIn("Chapter-0", prompt)
            self.assertEqual(images[0]["label"], "PDF page 3")

    def test_resume(self):
        self.cloud.side_effect = ["Astra analysis", reader.Problem("stop")]
        request = self.submit("deep")
        self.assertIn("Failed", self.run_job(request))
        self.cloud.side_effect = None
        self.run_job(request)
        self.assertEqual(self.cloud.call_count, 2)
        result = self.run_job(self.submit("deep"))
        self.assertIn("Draft", result)
        # One packed section, one verification and synthesis, plus the failed review.
        self.assertEqual(self.cloud.call_count, 4)
        self.assertIn("2 Astra requests · 1 cached", result)
        self.assertIn("0 Astra requests · 3 cached", self.run_job(self.submit("deep")))
        self.assertEqual(self.cloud.call_count, 4)

    def test_recover_missing_proposal(self):
        request = self.submit("deep")
        error = reader.urllib.error.HTTPError("http://local", 502, "Bad gateway", {}, None)
        with patch.object(reader, "discover", side_effect=error):
            original = self.run_job(request)
        self.assertIn("Topic discovery unavailable (HTTP 502)", original)
        report = next(reader.REPORTS.glob("*.md"))
        report.write_text(original.replace("HTTP 502", "HTTPError"))
        with patch("sys.stdout", new=io.StringIO()) as out:
            proposals.warn_missing(reader.REPORTS)
            self.assertIn(self.file.name, out.getvalue())
        repaired = self.run_job(request)
        self.assertEqual(original.splitlines()[0], repaired.splitlines()[0])
        self.assertEqual(original.split("## Synthesis")[1], repaired.split("## Synthesis")[1])
        self.assertNotIn("unavailable", repaired)
        self.assertIn("at most three concise", self.local.call_args.args[0])
        self.assertEqual(len(list(proposals.load(reader.REPORTS))), 1)
        self.run_job(request)
        self.assertEqual(self.cloud.call_count, 3)
        self.assertEqual(self.local.call_count, 1)

    def test_discovery_retry_stops(self):
        request = self.submit("deep")
        with patch.object(reader, "discover", side_effect=TimeoutError) as discover:
            original = self.run_job(request)
            for _ in range(3):
                self.assertEqual(original, self.run_job(request))
            self.assertEqual(discover.call_count, 2)
        self.assertEqual(self.cloud.call_count, 3)

    def test_missing_checkpoint_preserves_draft(self):
        request = self.submit("deep")
        with patch.object(reader, "discover", side_effect=TimeoutError):
            original = self.run_job(request)
        cache = self.state / (request["digest"] + "-deep")
        for path in cache.iterdir():
            if len(path.name) == 64:
                path.unlink()
        self.assertEqual(original, self.run_job(request))
        self.assertEqual(self.cloud.call_count, 3)
        self.local.assert_not_called()

    def test_deep(self):
        request = self.submit("deep")
        result = self.run_job(request)
        self.assertIn("full verification · verified 1 · 3 Astra requests", result)
        self.assertEqual(self.local.call_count, 1)
        self.assertIn("Propose up to five", self.local.call_args.args[0])
        for call in self.cloud.call_args_list[:2]:
            prompt, images = call.args
            for n in range(4):
                self.assertIn(f"[PDF page {n+1}] Chapter-{n}", prompt)
            self.assertEqual([i["label"] for i in images], [f"PDF page {n+1}" for n in range(4)])
        self.assertEqual(self.run_job(request), result)
        self.assertEqual(self.cloud.call_count, 3)

    def test_targeted(self):
        self.file = reader.INBOX / "Prose.pdf"
        with pymupdf.open() as doc:
            page = doc.new_page()
            page.insert_textbox((50, 80, 500, 600), "Plain introduction to a concept. " * 20)
            doc.save(self.file)
        digest = hashlib.sha256(self.file.read_bytes()).hexdigest()
        for mode in ("local", "hybrid"):
            with self.assertRaises(reader.Problem):
                reader.submit(f'{mode}\0{digest}\0Prose.pdf\0{{"targeted":true}}'.encode())
        reader.submit(f'deep\0{digest}\0Prose.pdf\0{{"targeted":true}}'.encode())
        request = reader.json.loads((reader.QUEUE / f"{digest}-deep.json").read_text())
        self.cloud.side_effect = ["ROUTINE\nSimple prose.", "Synthesis"]
        result = self.run_job(request)
        self.assertIn("targeted verification · verified 0 · 2 Astra requests", result)
        self.assertIn("Simple prose.", result)
        # A subsequent full request must still perform verification.
        self.cloud.side_effect = ["Draft", "Corrected", "Synthesis"]
        self.assertIn("Corrected", self.run_job(self.submit("deep")))

    def test_overlap(self):
        self.submit("deep")
        self.file = reader.INBOX / "Second.pdf"
        with pymupdf.open() as doc:
            doc.new_page().insert_text((50, 80), "Second book")
            doc.save(self.file)
        self.submit("deep")
        next_started = threading.Event()
        discovery = threading.Event()

        def discover(*args, **kwargs):
            discovery.set()
            if not next_started.wait(5):
                raise AssertionError("The next book never started")
            return dict(concepts=[], secondary=[], wiki="demo", category="Testing")

        def cloud(prompt, images):
            if "Second book" in prompt:
                if not discovery.wait(5):
                    raise AssertionError("No background topic discovery")
                next_started.set()
            return "Analysis"

        self.cloud.side_effect = cloud
        with patch.object(reader, "discover", side_effect=discover), patch.dict("os.environ", KNOWLEDGE_OVERLAP="1"):
            reader.work(self.state)
        self.assertTrue(next_started.is_set())
        self.assertEqual(len(list(reader.REPORTS.glob("*.json"))), 2)
        self.assertTrue(all("# Draft" in p.read_text() for p in reader.REPORTS.glob("*.md")))

    def test_mismatch(self):
        request = self.submit("deep")
        self.file.write_bytes(b"wrong")
        self.assertIn("checksum", self.run_job(request))
        self.cloud.assert_not_called()
        self.local.assert_not_called()
        for name in ["../a.pdf", "a.txt", "/a.epub", "a\nb.pdf"]:
            with self.assertRaises(reader.Problem):
                reader.job_id(name, "a"*64, "deep")

    def test_epub(self):
        self.file = reader.INBOX / "example.epub"
        with zipfile.ZipFile(self.file, "w") as out:
            out.writestr("mimetype", "application/epub+zip")
            out.writestr("META-INF/container.xml", '<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>')
            out.writestr("book.opf", '<package><manifest><item id="one" href="one.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="one"/></spine></package>')
            out.writestr("one.xhtml", "<html><body><p>Example text</p></body></html>")
        self.assertIn("EPUB chapter 1", self.run_job(self.submit("local")))
        self.cloud.assert_not_called()


if __name__ == "__main__":
    unittest.main()
