#!/usr/bin/env python3
"""Single authoritative version & monotonic build-number generator for ARMux.

Mapping contract:
- Raw version examples: "1.7.4-beta1", "1.7.4-rc1", "1.7.4", "voice-v1.7.4"
- marketing_version (Apple CFBundleShortVersionString): strict 3-segment "MAJOR.MINOR.PATCH" (e.g. "1.7.4")
- display_version (UI / Android versionName / tags): full stripped version (e.g. "1.7.4" or "1.7.4-beta1")
- build_number (Apple CFBundleVersion & Android versionCode):
    MAJOR * 100000 + MINOR * 1000 + PATCH * 10 + STAGE
    where STAGE is:
      -betaN -> clamp(N, 1..4)
      -rcN   -> 4 + clamp(N, 1..4)  (5..8)
      stable -> 9
  Examples:
    1.7.3 (legacy) -> 173
    1.7.4-beta1    -> 107041
    1.7.4-rc1      -> 107045
    1.7.4          -> 107049
    1.7.10         -> 107109
    1.8.0-beta1    -> 108001
    1.8.0          -> 108009
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

VERSION_RE = re.compile(
    r"^(?:voice-v|v)?(\d+)\.(\d+)\.(\d+)(?:-(beta|rc)\.?(\d+))?$",
    re.IGNORECASE,
)


def parse_version(raw: str) -> dict:
    cleaned = raw.strip()
    m = VERSION_RE.match(cleaned)
    if not m:
        raise ValueError(f"Invalid ARMux version string: {raw!r}")
    major = int(m.group(1))
    minor = int(m.group(2))
    patch = int(m.group(3))
    stage_kind = (m.group(4) or "").lower()
    stage_num = int(m.group(5)) if m.group(5) else 0

    if major < 0 or major > 999 or minor < 0 or minor > 99 or patch < 0 or patch > 99:
        raise ValueError(f"Version component out of range in {raw!r}")

    marketing = f"{major}.{minor}.{patch}"
    if stage_kind == "beta":
        stage_val = max(1, min(4, stage_num or 1))
        prerelease = f"beta{stage_num or 1}"
        display = f"{marketing}-{prerelease}"
        is_prerelease = True
    elif stage_kind == "rc":
        stage_val = 4 + max(1, min(4, stage_num or 1))
        prerelease = f"rc{stage_num or 1}"
        display = f"{marketing}-{prerelease}"
        is_prerelease = True
    else:
        stage_val = 9
        prerelease = ""
        display = marketing
        is_prerelease = False

    build_number = major * 100000 + minor * 1000 + patch * 10 + stage_val
    return {
        "display_version": display,
        "marketing_version": marketing,
        "prerelease": prerelease,
        "is_prerelease": is_prerelease,
        "build_number": build_number,
        "voice_tag": f"voice-v{display}",
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("version", nargs="?", default="")
    ap.add_argument("--field", choices=[
        "json",
        "display_version",
        "marketing_version",
        "prerelease",
        "is_prerelease",
        "build_number",
        "voice_tag",
    ], default="json")
    args = ap.parse_args()

    raw = args.version.strip()
    if not raw:
        vfile = pathlib.Path(__file__).resolve().parent.parent / "VERSION"
        raw = vfile.read_text(encoding="utf-8").strip()

    info = parse_version(raw)
    if args.field == "json":
        print(json.dumps(info, ensure_ascii=False))
    elif args.field == "is_prerelease":
        print("true" if info["is_prerelease"] else "false")
    else:
        print(info[args.field])
    return 0


if __name__ == "__main__":
    sys.exit(main())
