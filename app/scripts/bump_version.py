#!/usr/bin/env python3
"""Advance the Flutter version used by an automated release.

The project keeps at most ten patch slots for each minor version.  Patch
versions therefore run from 0 through 9.  Advancing 9 rolls the minor version
forward and resets the patch to 0.  The Flutter build number is incremented on
every release as well.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path


VERSION_RE = re.compile(
    r"^(version:[ \t]*)(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?([ \t]*\r?)$",
    re.MULTILINE,
)

DEFAULT_VERSION_RE = re.compile(
    r"(const String kDefaultAppVersion = ')(\d+\.\d+\.\d+)(';)"
)


def locate_version(contents: str) -> re.Match[str]:
    match = VERSION_RE.search(contents)
    if match is None:
        raise ValueError("pubspec.yaml must contain version: major.minor.patch[+build]")
    return match


def next_version(major: int, minor: int, patch: int, build: int) -> tuple[int, int, int, int]:
    if patch > 9:
        raise ValueError("the current patch version must be between 0 and 9")
    if patch >= 9:
        minor += 1
        patch = 0
    else:
        patch += 1
    return major, minor, patch, build + 1


def format_version(parts: tuple[int, int, int, int]) -> str:
    major, minor, patch, build = parts
    return f"{major}.{minor}.{patch}+{build}"


def write_version(pubspec: Path, parts: tuple[int, int, int, int]) -> None:
    with pubspec.open("r", encoding="utf-8", newline="") as stream:
        contents = stream.read()
    match = locate_version(contents)
    replacement = f"{match.group(1)}{format_version(parts)}{match.group(6)}"
    updated = contents[: match.start()] + replacement + contents[match.end() :]
    with pubspec.open("w", encoding="utf-8", newline="") as stream:
        stream.write(updated)


def sync_default_app_version(app_dir: Path, version: str) -> None:
    """Keep the in-app fallback version in sync with pubspec so packaged builds
    never report an older version than the one they ship."""
    service = app_dir / "lib" / "utils" / "app_update_service.dart"
    if not service.exists():
        return
    with service.open("r", encoding="utf-8", newline="") as stream:
        contents = stream.read()
    match = DEFAULT_VERSION_RE.search(contents)
    if match is None or match.group(2) == version:
        return
    updated = (
        contents[: match.start(2)] + version + contents[match.end(2) :]
    )
    with service.open("w", encoding="utf-8", newline="") as stream:
        stream.write(updated)


def emit_outputs(parts: tuple[int, int, int, int], output_path: str | None) -> None:
    major, minor, patch, build = parts
    values = {
        "major": str(major),
        "minor": str(minor),
        "patch": str(patch),
        "version": f"{major}.{minor}.{patch}",
        "version_with_build": format_version(parts),
        "build_number": str(build),
        "tag": f"v{major}.{minor}.{patch}",
    }
    destination = sys.stdout if output_path is None else open(output_path, "a", encoding="utf-8")
    try:
        for key, value in values.items():
            print(f"{key}={value}", file=destination)
    finally:
        if destination is not sys.stdout:
            destination.close()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pubspec", type=Path, default=Path("app/pubspec.yaml"))
    parser.add_argument("--current", action="store_true", help="emit the current version without advancing it")
    parser.add_argument("--apply", action="store_true", help="write the next version into pubspec.yaml")
    parser.add_argument("--github-output", help="append release outputs to this GitHub Actions file")
    args = parser.parse_args()

    try:
        with args.pubspec.open("r", encoding="utf-8", newline="") as stream:
            contents = stream.read()
        match = locate_version(contents)
        current = (
            int(match.group(2)),
            int(match.group(3)),
            int(match.group(4)),
            int(match.group(5) or "0"),
        )
        selected = current if args.current else next_version(*current)
        if args.apply and not args.current:
            write_version(args.pubspec, selected)
            sync_default_app_version(
                args.pubspec.resolve().parent, f"{selected[0]}.{selected[1]}.{selected[2]}"
            )
        emit_outputs(selected, args.github_output)
    except (OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
