"""Guard page coverage, visual selection, request estimates and progress offline."""
import unittest
from unittest.mock import Mock, patch

import pymupdf

import deep


class DeepTest(unittest.TestCase):
    def test_page_coverage(self):
        with pymupdf.open() as doc:
            for i in range(35):
                doc.new_page().insert_textbox((50, 80, 500, 600), f"Ordinary prose on page {i}. " * 20)
            doc.set_toc([[1 if i % 10 == 0 else 2, str(i), i+1] for i in range(35)])
            parts = list(deep.sections(doc, False))
            self.assertEqual([len(group) for group in parts], [10, 10, 10, 5])
            self.assertEqual([p[0] for part in parts for p in part], list(range(35)))
            self.assertIn("page 34", parts[-1][-1][2])
            self.assertEqual(deep.estimate(doc, False),
                             dict(sections=4, images=0, minimum=5, maximum=9))
        self.assertEqual(deep.calls(11), (14, 25))

    def test_visuals(self):
        with pymupdf.open() as doc:
            page = doc.new_page()
            text = "Ordinary body text. " * 20
            page.draw_line((45, 50), (500, 50))
            page.draw_line((45, 800), (500, 800))
            self.assertFalse(deep.needs_image(page, text))
            for sample in ["", text + "y = 2", text + "\nFigure 3", text + "\nTable 4"]:
                self.assertTrue(deep.needs_image(page, sample))
            page.draw_rect((50, 120, 380, 430))
            self.assertTrue(deep.needs_image(page, text))
            for _ in range(9):
                doc.new_page()
            self.assertEqual(deep.estimate(doc, False),
                             dict(sections=2, images=10, minimum=5, maximum=5))

    def test_padding(self):
        page = Mock(number=0)
        page.get_text.return_value = "left" + " " * 120000 + "right\nsecond row"
        self.assertEqual(deep.page_text(page), ("left  right\nsecond row", True))
        page.get_text.return_value = "a" * 60001
        with self.assertRaises(deep.OversizedPage):
            deep.page_text(page)

    def test_epub_boundaries(self):
        class Book(list):
            def get_toc(self):
                return []

            def location_from_page_number(self, number):
                return divmod(number, 3)

        book = Book([Mock() for _ in range(7)])
        for page in book:
            page.get_text.return_value = "Lines"
        parts = list(deep.sections(book, True))
        self.assertEqual([len(p) for p in parts], [3, 3, 1])
        self.assertEqual(parts[-1][0][1], "EPUB chapter 3, screen 1")

    def test_targeted_fails_closed(self):
        for draft, images in [("ROUTINE\nNote", [1]), ("REVIEW\nNote", []), ("ROUTINE", []), ("Note", [])]:
            ask = Mock(side_effect=[draft, "Checked"])
            meter = deep.Progress(Mock(), 1, True)
            result = deep.read(None, [[(0, "PDF page 1", "Evidence", False)]], ask,
                               Mock(return_value=images), meter, True)
            self.assertEqual(result, ["Checked"])
            self.assertEqual(meter.reviewed, 1)

    def test_progress(self):
        report = Mock()
        with patch("deep.time.monotonic", side_effect=[100, 160]):
            meter = deep.Progress(report, 2, False)
            meter.sent = 2
            meter.cached = 1
            meter.update("Verifying")
        report.assert_called_once_with("Verifying · 50% · 1m00s elapsed · ~1m00s left")
