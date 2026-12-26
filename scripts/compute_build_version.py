#!/usr/bin/env python3
"""Single authoritative version & collision-free monotonic build-number generator for ARMux.

Mapping contract:
- Raw version examples: "1.7.4-alpha1", "1.7.4-beta1", "1.7.4-rc1", "1.7.4", "voice-v1.7.4"
- marketing_version (Apple CFBundleShortVersionString): strict 3-segment "MAJOR.MINOR.PATCH" (e.g. "1.7.4")
- display_version / version (UI / Android versionName / tags): stripped version (e.g. "1.7.4" or "1.7.4-beta4")
- build_number (Apple CFBundleVersion & Android versionCode):
    base = MAJOR * 10_000_000 + MINOR * 100_000 + PATCH * 1_000
    (strictly validated: 0 <= MINOR <= 99, 0 <= PATCH <= 99, 1 <= build_number <= 2_100_000_000;
     out-of-range components raise ValueError — NEVER clamped!)
    stage (0..999):
      -alpha<N> (1 <= N <= 99)  -> N              (1..99)
      -beta<N>  (1 <= N <= 399) -> 100 + N - 1    (100..498)
      -rc<N>    (1 <= N <= 399) -> 500 + N - 1    (500..898)
      final     (0 <= R <= 99)  -> 900 + R        (900..999)
  Examples:
    1.7.3 (legacy shipped)     -> 173
    1.7.4 (Candidate #1)       -> 107049
    1.7.4-alpha1               -> 10704001
    1.7.4-beta1                -> 10704100
    1.7.4-beta4                -> 10704103
    1.7.4-beta5                -> 10704104
    1.7.4-rc1                  -> 10704500
    1.7.4-rc4                  -> 10704503
    1.7.4-rc5                  -> 10704504
    1.7.4 (r0)                 -> 10704900
    1.7.4 (Candidate #2 / r2)  -> 10704902
    1.7.4 (Candidate #3 / r3)  -> 10704903
    1.7.4 (Candidate #4 / r4)  -> 10704904
    1.7.4 (Candidate #5 / r5)  -> 10704905
    1.7.4 (Candidate #6 / r6)  -> 10704906
    1.7.4 (Candidate #7 / r7)  -> 10704907
    1.7.5-beta1                -> 10705100
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import sys

MAX_BUILD_NUMBER = 2_100_000_000

# Final-release candidate revision floor when prior candidate build numbers were already consumed.
# 1.7.4 Candidate #1..#6 consumed 107049, 10704902..10704906; Candidate #7 uses revision 7 -> 10704907.
# 1.8.0 Candidate #1..#2 consumed 10800900, 10800902; Candidate #3 uses revision 3 -> 10800903.
PINNED_FINAL_REVISIONS: dict[str, int] = {
    "1.7.4": 7,
    "1.8.0": 3,
}

VERSION_RE = re.compile(
    r"^(?:voice-v|v)?(\d+)\.(\d+)\.(\d+)(?:-(alpha|beta|rc)\.?(\d+))?$",
    re.IGNORECASE,
)


def parse_version(raw: str, revision: int | None = None) -> dict:
    cleaned = raw.strip() if raw is not None else ""
    m = VERSION_RE.match(cleaned)
    if not m:
        raise ValueError(f"Invalid ARMux version string: {raw!r}")

    major = int(m.group(1))
    minor = int(m.group(2))
    patch = int(m.group(3))
    stage_kind = (m.group(4) or "").lower()
    stage_num_str = m.group(5)

    if major < 0 or minor < 0 or minor > 99 or patch < 0 or patch > 99:
        raise ValueError(f"Version component out of range in {raw!r}")

    marketing = f"{major}.{minor}.{patch}"

    if stage_kind:
        if revision is not None and int(revision) != 0:
            raise ValueError(
                f"Non-zero final revision ({revision}) cannot be combined with prerelease {raw!r}"
            )
        stage_num = int(stage_num_str)
        if stage_kind == "alpha":
            if stage_num < 1 or stage_num > 99:
                raise ValueError(f"alpha stage number out of range 1..99 in {raw!r}")
            stage_val = stage_num
        elif stage_kind == "beta":
            if stage_num < 1 or stage_num > 399:
                raise ValueError(f"beta stage number out of range 1..399 in {raw!r}")
            stage_val = 100 + stage_num - 1
        elif stage_kind == "rc":
            if stage_num < 1 or stage_num > 399:
                raise ValueError(f"rc stage number out of range 1..399 in {raw!r}")
            stage_val = 500 + stage_num - 1
        else:
            raise ValueError(f"Unsupported prerelease stage {stage_kind!r} in {raw!r}")

        prerelease = f"{stage_kind}{stage_num}"
        display = f"{marketing}-{prerelease}"
        is_prerelease = True
        effective_revision = 0
    else:
        if revision is not None:
            effective_revision = int(revision)
        else:
            env_rev = os.environ.get("ARMUX_BUILD_REVISION", "").strip()
            if env_rev:
                try:
                    effective_revision = int(env_rev)
                except ValueError as exc:
                    raise ValueError(f"Invalid ARMUX_BUILD_REVISION={env_rev!r}") from exc
            else:
                effective_revision = PINNED_FINAL_REVISIONS.get(marketing, 0)

        if effective_revision < 0 or effective_revision > 99:
            raise ValueError(
                f"Final build revision out of range 0..99 for {raw!r}: {effective_revision}"
            )

        stage_val = 900 + effective_revision
        prerelease = ""
        display = marketing
        is_prerelease = False

    base = major * 10_000_000 + minor * 100_000 + patch * 1_000
    build_number = base + stage_val
    if build_number < 1 or build_number > MAX_BUILD_NUMBER:
        raise ValueError(
            f"Computed build_number {build_number} out of range 1..{MAX_BUILD_NUMBER} for {raw!r}"
        )

    return {
        "version": display,
        "display_version": display,
        "marketing_version": marketing,
        "prerelease": prerelease,
        "is_prerelease": is_prerelease,
        "revision": effective_revision,
        "build_number": build_number,
        "voice_tag": f"voice-v{display}",
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("pos_version", metavar="version", nargs="?", default="")
    ap.add_argument("--version", dest="opt_version", default="")
    ap.add_argument("--revision", type=int, default=None)
    ap.add_argument(
        "--field",
        choices=[
            "json",
            "version",
            "display_version",
            "marketing_version",
            "prerelease",
            "is_prerelease",
            "revision",
            "build_number",
            "voice_tag",
        ],
        default="json",
    )
    args = ap.parse_args(argv)

    pos_v = args.pos_version.strip()
    opt_v = args.opt_version.strip()
    if pos_v and opt_v and pos_v != opt_v:
        raise ValueError(f"Conflicting version arguments: {pos_v!r} vs --version {opt_v!r}")

    raw = opt_v or pos_v
    if not raw:
        vfile = pathlib.Path(__file__).resolve().parent.parent / "VERSION"
        raw = vfile.read_text(encoding="utf-8").strip()

    info = parse_version(raw, revision=args.revision)
    if args.field == "json":
        print(json.dumps(info, ensure_ascii=False))
    elif args.field == "is_prerelease":
        print("true" if info["is_prerelease"] else "false")
    else:
        print(info[args.field])
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(2)
