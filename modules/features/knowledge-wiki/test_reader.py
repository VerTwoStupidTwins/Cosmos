"""End-to-end queue and extraction with synthetic books and offline model doubles."""
from pathlib import Path
import hashlib
import io
import tempfile
import unittest
import zipfile
from unittest.mock import patch

import pymupdf
import reader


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
        # Four reads, four reviews and synthesis, plus the one failed review.
        self.assertEqual(self.cloud.call_count, 10)
        self.assertEqual(self.run_job(self.submit("deep")), result)
        self.assertEqual(self.cloud.call_count, 10)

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
