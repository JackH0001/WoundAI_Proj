"""Validate the tracked store resource offline. No fallback to a build setting."""
from pathlib import Path
import plistlib
import re
import sys
from xml.parsers.expat import ExpatError

# Compare against both the reviewed constants and Xcode's resolved settings.
EXCLUDED = {
    "https://woundai-lite-native-sandbox-421209514056.asia-east1.run.app",
    "https://woundai-lite-candidate-421209514056.asia-east1.run.app",
}


def check(path, sandbox, research):
    with path.open("rb") as stream:
        data = plistlib.load(stream)
    if not isinstance(data, dict) or set(data) != {"ProductionOrigin"}:
        raise ValueError("expected a single ProductionOrigin")
    value = data["ProductionOrigin"]
    if not isinstance(value, str) or not value.startswith("https://"):
        raise ValueError("set a reviewed HTTPS ProductionOrigin before archiving")
    host = value[8:]
    if (value in EXCLUDED or value in {sandbox, research} or host.endswith((".invalid", ".localhost", ".local",
                                                      ".example", ".test"))
            or len(host) > 253 or "." not in host or host.split(".")[-1].isdigit()
            or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                       for label in host.split("."))):
        raise ValueError("expected a dedicated production HTTPS host, distinct from Sandbox and research")


if __name__ == "__main__":
    try:
        check(Path(sys.argv[1]), *sys.argv[2:])
    except (OSError, ValueError, plistlib.InvalidFileException, TypeError, IndexError, ExpatError) as exc:
        sys.exit(f"error: WoundLite store archive blocked. Check PersonalService.plist. {exc}")
