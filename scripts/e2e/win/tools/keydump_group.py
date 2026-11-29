#!/usr/bin/env python3
"""Decode keydump hex output and group key bytes using F5 as a delimiter."""
import argparse
import re
from pathlib import Path


def read_raw(path: Path) -> bytes:
    text = path.read_text(encoding="ascii", errors="ignore")
    hex_text = "".join(re.findall(r"(?m)^([0-9a-f ]+)$", text))
    return bytes.fromhex(hex_text)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("capture", "group"))
    parser.add_argument("dump")
    parser.add_argument("output")
    parser.add_argument("--delimiter")
    parser.add_argument("--labels")
    args = parser.parse_args()

    raw = read_raw(Path(args.dump))
    if args.mode == "capture":
        if not raw:
            raise SystemExit("delimiter capture is empty")
        Path(args.output).write_text(raw.hex(), encoding="ascii")
        return 0

    delimiter = bytes.fromhex(Path(args.delimiter).read_text(encoding="ascii").strip())
    labels = Path(args.labels).read_text(encoding="utf-8").splitlines()
    if not raw.startswith(delimiter):
        raise SystemExit("raw stream does not start with delimiter")
    pos = len(delimiter)
    lines = []
    for label in labels:
        end = raw.find(delimiter, pos)
        if end < 0:
            raise SystemExit(f"delimiter after {label} not found")
        key = raw[pos:end]
        pos = end
        if raw[pos : pos + len(delimiter)] != delimiter:
            raise SystemExit(f"separator after {label} not found")
        pos += len(delimiter)
        rendered = " ".join(f"{byte:02x}" for byte in key) if key else "<无字节>"
        lines.append(f"{label:<10} {rendered}")
    if pos != len(raw):
        raise SystemExit(f"unexpected trailing bytes: {len(raw) - pos}")
    Path(args.output).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
