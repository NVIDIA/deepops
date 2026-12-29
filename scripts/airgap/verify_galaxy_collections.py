#!/usr/bin/env python3
"""Check a local collection bundle against DeepOps pins and trusted SHA256SUMS."""

import argparse
import hashlib
from pathlib import Path
import re
import sys

import yaml

REQUIREMENTS = Path(__file__).resolve().parents[2] / "roles/requirements.yml"


def required_archives():
    requirements = yaml.safe_load(REQUIREMENTS.read_text(encoding="utf-8"))
    pins = requirements.get("collections") if isinstance(requirements, dict) else None
    if not isinstance(pins, list) or not pins:
        raise ValueError("missing collection pins in roles/requirements.yml")
    names = set()
    for pin in pins:
        if (
            not isinstance(pin, dict)
            or not isinstance(pin.get("name"), str)
            or not pin.get("version")
        ):
            raise ValueError("invalid collection pin in roles/requirements.yml")
        names.add(f"{pin['name'].replace('.', '-')}-{pin['version']}.tar.gz")
    return names


def read_checksums(path):
    checksums = {}
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](\w[\w.+-]*\.tar\.gz)", line)
        if not match:
            raise ValueError(
                f"{path}:{number}: expected a SHA-256 digest and archive basename"
            )
        digest, name = match.groups()
        if name in checksums:
            raise ValueError(f"duplicate checksum for {name}")
        checksums[name] = digest.lower()
    return checksums


def verify(directory, checksums):
    missing = required_archives() - checksums.keys()
    if missing:
        raise ValueError("missing pinned checksums for " + ", ".join(sorted(missing)))

    # The offline install uses *.tar.gz, including any bundled dependencies.
    for archive in directory.iterdir():
        if archive.name.endswith(".tar.gz") and archive.name not in checksums:
            raise ValueError(f"unlisted archive: {archive.name}")

    for name, expected in checksums.items():
        archive = directory / name
        if archive.is_symlink() or not archive.is_file():
            raise ValueError(f"expected a regular file: {archive}")
        digest = hashlib.sha256()
        with archive.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise ValueError(f"SHA-256 mismatch for {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="directory of collection archives")
    parser.add_argument("checksums", type=Path, help="independently trusted SHA256SUMS file")
    args = parser.parse_args()
    try:
        checksums = read_checksums(args.checksums)
        verify(args.directory, checksums)
    except (OSError, ValueError, yaml.YAMLError) as exc:
        print(f"Collection verification failed: {exc}", file=sys.stderr)
        return 1
    print(f"Verified {len(checksums)} collection archives against {args.checksums}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
