"""Only archive byte-for-byte copies of the separately reviewed store notice."""
import hashlib
from html import unescape
from pathlib import Path
import re
import sys

LIMIT = 1024 * 1024  # Same limit as tools/verify_lite_release_privacy.py.


def read(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected regular privacy files")
    if not 0 < path.stat().st_size <= LIMIT:
        raise ValueError("empty or oversized privacy file (maximum 1 MiB)")
    return path.read_bytes()


def check(source, bundled, approval):
    # The digest is reviewed in source control, never derived by the build.
    expected = read(approval)
    if not re.fullmatch(rb"[0-9a-f]{64}\n?", expected):
        raise ValueError("the store privacy notice still needs independent approval")
    payload = read(source)
    if read(bundled) != payload:
        raise ValueError("bundled notice differs from the publication source")
    if hashlib.sha256(payload).hexdigest() != expected.decode("ascii").strip():
        raise ValueError("notice differs from the approved store version")
    check_layout(payload, allow_draft=False)


def check_layout(payload, *, allow_draft=False):
    # This check can inspect draft markup in CI. It never authorizes a build.
    notice = payload.decode("utf-8")
    folded = notice.casefold()
    if any(marker in folded for marker in ("testflight", "this beta", "紙上標靶", "paper targets", "外測", "內測")):
        raise ValueError("test-only disclosures cannot be used for store distribution")
    draft_markers = ("woundailite-status", "商店版草案", "尚未生效", "待核實",
                     "draft for review", "not in effect", "under review ·", "noindex")
    if not allow_draft and any(marker in folded for marker in draft_markers):
        raise ValueError("an unpublished privacy draft cannot be used for store distribution")
    # LitePrivacyView switches languages by replacing these exact input endings.
    notice = re.sub(r"<!--.*?-->", "", notice, flags=re.S)
    required = ('<meta name="woundailite-audience" content="app-store">',
                '<input type="radio" name="policy-language" id="read-zh" checked>',
                '<input type="radio" name="policy-language" id="read-en">')
    if any(notice.count(marker) != 1 for marker in required):
        raise ValueError("expected the App Store marker and both language controls")
    for lang in ("zh-Hant", "en"):
        start = f'<section lang="{lang}">'
        body, end, _ = notice.partition(start)[2].partition("</section>")
        if (notice.count(start) != 1 or not end or "<section" in body
                or not unescape(re.sub(r"<[^>]*>", "", body)).strip()):
            raise ValueError(f"expected one nonempty, complete {lang} section")


if __name__ == "__main__":
    try:
        check(*(Path(arg) for arg in sys.argv[1:]))
    except (OSError, TypeError, ValueError) as exc:
        sys.exit(f"error: WoundLite store archive blocked. Check PrivacyApproval.sha256 and woundlite.html. {exc}")
