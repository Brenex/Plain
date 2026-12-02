#!/usr/bin/env python3
"""Generate local test logs and exercise a viewer against a live writer."""

import argparse
import hashlib
import os
from pathlib import Path
import sys
import time

MIB = 1 << 20
GIB = 1 << 30


def steady_block():
    """One deterministic MiB of 256-byte records."""
    rows = []
    levels = ("DEBUG", "INFO", "NOTICE", "WARN", "ERROR")
    events = ("request", "response", "backoff", "connect", "heartbeat", "flush")
    for index in range(4096):
        digest = hashlib.sha256(index.to_bytes(4, "big")).hexdigest()
        row = (
            f"2026-01-01T12:{index // 60 % 60:02d}:{index % 60:02d}.001Z "
            f"{levels[index % len(levels)]:<6} event={events[index % len(events)]} "
            f"status={200 + index % 5} bytes={128 + index * 7} "
            f"trace={digest[:32]} node=worker-{index % 12:02d} endpoint=/v1/status "
            f"message=café retry={index % 4} payload={digest}"
        ).encode()
        rows.append(row.ljust(255, b" ") + b"\n")
    block = b"".join(rows)
    assert len(block) == MIB
    return block


def write_fixture(path, blocks, expected_bytes):
    if path.exists():
        raise FileExistsError(f"{path} already exists")
    temporary = path.with_name(f".{path.name}.{os.getpid()}.part")
    try:
        with temporary.open("xb") as output:
            for block in blocks:
                output.write(block)
            output.flush()
            os.fsync(output.fileno())
        status = temporary.stat()
        allocated = status.st_blocks * 512
        if status.st_size != expected_bytes or allocated < expected_bytes:
            raise OSError(
                f"{path.name}: expected {expected_bytes} allocated bytes, "
                f"got size={status.st_size} allocated={allocated}"
            )
        temporary.rename(path)
    finally:
        temporary.unlink(missing_ok=True)
    print(f"{path}: {status.st_size} bytes, {allocated} allocated", flush=True)


def adversarial_fixtures(directory):
    directory.mkdir(parents=True, exist_ok=True)
    small = {
        "empty.txt": b"",
        "utf8-bom-crlf.log": b"\xef\xbb\xbfINFO start\r\nWARN caf\xc3\xa9\r\ntrailing",
        "malformed-utf8.log": b"one\xc0\xaf\ntwo\xff\ntruncated\xf0\x9f",
        "windows-1252.txt": "Café costs €15 — ‘example’\r\n".encode("cp1252"),
        "iso-8859-1.txt": "café déjà vu\n".encode("latin1"),
        "utf16le.txt": b"\xff\xfe" + "Not a supported encoding\n".encode("utf-16le"),
        "extensionless": "2026-01-01 line one\nDEBUG café\nfinal line".encode(),
        "extensionless-binary": bytes(range(256)) * 16,
        "unsupported.json": b'{"event":"unsupported suffix for import"}\n',
        "regex-adversarial.log": (b"a" * 50_000 + b"!\n") * 12,
        "boundary.log": b"A" * (64 * 1024 - 1) + "🚀 needle".encode() + b"\n" + b"tail\n" * 80_000,
        "live.log": b"2026-01-01T00:00:00Z INFO event=initial\n",
    }
    for name, data in small.items():
        write_fixture(directory / name, [data], len(data))
    write_fixture(directory / "giant-line.log", (b"A" * MIB for _ in range(64)), 64 * MIB)
    write_fixture(directory / "newline-dense.log", (b"\n" * MIB for _ in range(8)), 8 * MIB)


def generate(args):
    args.directory.mkdir(parents=True, exist_ok=True)
    block = steady_block()
    small_size = 128 * 1024
    write_fixture(args.directory / "small-128k.log", [block[:small_size]], small_size)
    if not args.adversarial_only:
        for size in args.sizes:
            path = args.directory / f"steady-{size}gib.log"
            write_fixture(path, (block for _ in range(size * 1024)), size * GIB)
    adversarial_fixtures(args.directory / "adversarial")


def live_record(action, index):
    return f"2026-01-01T00:00:{index % 60:02d}Z INFO event={action} sequence={index}\n".encode()


def mutate(args):
    if not args.path.is_file() or args.path.is_symlink():
        raise FileNotFoundError(f"Create the target fixture before mutating it: {args.path}")
    for index in range(args.count):
        record = live_record(args.action, index)
        if args.action == "append":
            with args.path.open("ab") as output:
                output.write(record)
        elif args.action == "truncate":
            args.path.write_bytes(record)
        elif args.action == "rotate":
            temporary = args.path.with_name(f".{args.path.name}.{os.getpid()}.replace")
            try:
                with temporary.open("xb") as output:
                    output.write(record)
                previous = args.path.with_name(f"{args.path.name}.{index:04d}.rotated")
                os.link(args.path, previous)
                temporary.replace(args.path)
            finally:
                temporary.unlink(missing_ok=True)
        else:
            # Modify early bytes within the same inode and size.
            with args.path.open("rb+") as output:
                if os.fstat(output.fileno()).st_size < 2:
                    raise ValueError("The rewrite fixture must have at least two bytes")
                output.seek(1)
                output.write(b"X" if index % 2 == 0 else b"Y")
        print(f"{index}: {args.action} {args.path}", flush=True)
        if index + 1 < args.count:
            time.sleep(args.interval)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    setup = commands.add_parser("generate", help="Create physical logs and adversarial inputs")
    setup.add_argument("directory", type=Path)
    setup.add_argument("--sizes", type=int, nargs="+", choices=(1, 2, 3, 4), default=(1, 4))
    setup.add_argument("--adversarial-only", action="store_true")
    setup.set_defaults(command=generate)
    writer = commands.add_parser("mutate", help="Modify an existing disposable fixture while it is open")
    writer.add_argument("path", type=Path)
    writer.add_argument("action", choices=("append", "truncate", "rotate", "rewrite"))
    writer.add_argument("--count", type=int, default=20)
    writer.add_argument("--interval", type=float, default=0.25)
    writer.set_defaults(command=mutate)
    args = parser.parse_args()
    if getattr(args, "count", 1) < 1 or getattr(args, "interval", 0) < 0:
        parser.error("count must be positive and interval must be nonnegative")
    try:
        args.command(args)
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
