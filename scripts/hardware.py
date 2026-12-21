"""Verify an owner directory against a reviewed hardware profile before installation."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import sys

PROFILES = json.loads(Path(__file__).with_name("hardware-v1.json").read_text())


def verify(root, identity):
    if identity not in PROFILES:
        raise ValueError("unsupported target/board/panel/radio")
    # Lexically, so a relative ../ path isn't mistaken for a link below.
    root = Path(os.path.abspath(root))
    for component in (*reversed(root.parents), root):
        if component.is_symlink() or not component.is_dir():
            raise ValueError("expected a real directory")
    files = {}
    for name, (size, digest) in PROFILES[identity].items():
        if Path(name).is_absolute() or ".." in Path(name).parts:
            raise ValueError("unsafe inventory path")
        path = root / name
        if path.resolve(strict=True) != path:
            raise ValueError("linked input")
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
            info = os.fstat(f.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size != size:
                raise ValueError(f"invalid file or size for {name}")
            data = f.read(size + 1)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"hash mismatch for {name}")
        files[name] = data
    return files


def export(files, destination):
    destination.mkdir(mode=0o700)
    for name, data in files.items():
        path = destination / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("identity", choices=PROFILES)
    parser.add_argument("directory", type=Path)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--export", type=Path)
    choice.add_argument("--skip-export", action="store_true")
    args = parser.parse_args()
    try:
        payload = verify(args.directory, args.identity)
        if args.export:
            export(payload, args.export)
            verify(args.export, args.identity)
        else:
            print("Warning: without a private copy, storage loss may prevent reinstall.",
                  file=sys.stderr)
    except (OSError, ValueError) as error:
        parser.error(str(error))
