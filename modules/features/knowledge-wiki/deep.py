"""Deterministic deep reading plan shared by the offline preview and Lugh."""
import re
import time

# Keep requests small enough for detailed page citations and bounded image payloads.
PAGES = 16
CHARS = 48000
IMAGES = 8
FAN_IN = 10
MATH = re.compile(r"[\ufffd∑∫√±≈≤≥∞∂∏]|[^\s=]\s*=\s*[^\s=]")
CAPTION = re.compile(r"^\s*(?:fig(?:ure)?\.?|table|eq(?:uation)?\.?)\s*\d", re.I | re.M)


def needs_image(page, text):
    # Scans, broken text layers and equations can lose essential information.
    if len(text) < 180 or MATH.search(text) or CAPTION.search(text):
        return True
    # Ignore page furniture such as the thin rules around running headers.
    width, height = page.cropbox.width, page.cropbox.height
    for image in page.get_image_info():
        x0, y0, x1, y1 = image["bbox"]
        if (x1 - x0) * (y1 - y0) >= width * height * 0.003 or (
                height * .09 < (y0 + y1) / 2 < height * .91 and max(x1 - x0, y1 - y0) >= 25):
            return True
    strokes = 0
    for path in page.get_cdrawings():
        x0, y0, x1, y1 = path["rect"]
        if x1 - x0 > 12 and y1 - y0 > 12:
            return True
        if height * .08 < (y0 + y1) / 2 < height * .92:
            strokes += len(path["items"])
            if strokes >= 3:
                return True
    return False


class OversizedPage(ValueError):
    pass


def page_text(page):
    # Sorted text from slide decks can contain hundreds of thousands of
    # alignment spaces. Keep line breaks and always show the original layout.
    raw = page.get_text(sort=True).strip()
    text = re.sub(r"[ \t]{8,}", "  ", raw)
    if len(text) > 60000:
        raise OversizedPage(f"Page {page.number + 1} exceeds the text limit. Split the source before retrying.")
    return text, len(raw) > CHARS


def sections(doc, epub):
    # A manual can put a bookmark on almost every page. Prefer chapter breaks
    # when packing pages, keeping small neighboring headings together.
    starts = {p - 1 for level, _, p, *_ in doc.get_toc() if level == 1 and p > 0}
    group = []
    chars = images = 0
    for i, page in enumerate(doc):
        if epub:
            chapter, offset = doc.location_from_page_number(i)
            label = f"EPUB chapter {chapter+1}, screen {offset+1}"
            boundary = offset == 0
        else:
            label = f"PDF page {i+1}"
            boundary = i in starts and len(group) >= PAGES // 2
        text, large = page_text(page)
        visual = large or needs_image(page, text)
        if group and (boundary or len(group) == PAGES or chars + len(text) > CHARS
                      or (visual and images >= IMAGES)):
            yield group
            group = []
            chars = images = 0
        group.append((i, label, text, visual))
        chars += len(text)
        images += visual
    if group:
        yield group


def calls(count):
    # A short book needs one synthesis. Longer books reduce groups recursively.
    summaries = 0
    n = count
    while n:
        n = (n + FAN_IN - 1) // FAN_IN
        summaries += n
        if n == 1:
            break
    return count + summaries, 2 * count + summaries


def estimate(doc, epub):
    count = images = required = 0
    for part in sections(doc, epub):
        count += 1
        visuals = sum(page[3] for page in part)
        images += visuals
        required += bool(visuals)
    low, high = calls(count)
    return dict(sections=count, images=images, minimum=low + required, maximum=high)


def duration(seconds):
    minutes, seconds = divmod(int(seconds), 60)
    return f"{minutes}m{seconds:02d}s"


class Progress:
    """Estimate time from this book's completed work, excluding cached calls."""

    def __init__(self, report, count, targeted):
        self.report = report
        self.start = time.monotonic()
        self.total = calls(count)[1]
        self.sent = self.cached = self.reviewed = 0
        self.policy = "targeted" if targeted else "full"

    def update(self, stage):
        elapsed = time.monotonic() - self.start
        done = self.sent + self.cached
        # The final local topic pass is one extra step with no subscription use.
        percent = int(100 * done / (self.total + 1))
        eta = ""
        if self.sent >= 2 and self.total > done:
            eta = f" · ~{duration(elapsed * (self.total - done) / self.sent)} left"
        self.report(f"{stage} · {percent}% · {duration(elapsed)} elapsed{eta}")

    def stats(self):
        return (f"{self.policy} verification · verified {self.reviewed} · "
                f"{self.sent} Astra requests · {self.cached} cached · "
                f"{duration(time.monotonic() - self.start)} elapsed")


def read(doc, parts, ask, render, progress, targeted):
    task = ("Analyze each part of this technical section in page order. Preserve distinct claims, "
            "assumptions, equations, worked examples, contradictions, figure evidence and limits. "
            "Explain mechanisms. Cite precise page or chapter locators for every point. "
            "Flag uncertain readings. Use up to 1200 words.")
    if targeted:
        task += (" Start with a single line REVIEW for complex reasoning, calculations, ambiguous "
                 "evidence or any uncertainty. Only for straightforward prose start with ROUTINE.")
    notes = []
    for i, part in enumerate(parts, 1):
        progress.update(f"Astra section {i}/{len(parts)}")
        evidence = "\n".join(f"[{label}] {text}" for _, label, text, _ in part)
        images = render(doc, part)
        draft = ask(True, task, evidence, images)
        flag, _, body = draft.partition("\n")
        # An absent or malformed classification must never suppress verification.
        if targeted and flag == "ROUTINE" and body.strip() and not images:
            progress.total -= 1
            notes.append(body.strip())
            continue
        progress.update(f"Verifying section {i}/{len(parts)}")
        notes.append(ask(True, "Independently verify against the original pages. Return corrected notes "
                         "covering methods, calculations, examples, limits and uncertainties. Preserve "
                         "specific locators for each point. Use up to 1200 words.",
                         "Proposed analysis:\n" + draft + "\nOriginal:\n" + evidence, images))
        progress.reviewed += 1
    return notes
