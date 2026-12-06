#!/usr/bin/env python3
"""Print the faulting thread's top frames from macOS .ips crash reports.

Usage: crash_frames.py [--frames N] REPORT.ips ...

An .ips file is one JSON header line followed by a JSON body. A file that
cannot be read is reported and skipped, so one bad report never hides the rest.
"""
import json
import sys


def describe(path, limit):
    with open(path, encoding="utf-8", errors="replace") as handle:
        header_line, _, body_text = handle.read().partition("\n")
    header = json.loads(header_line) if header_line.strip().startswith("{") else {}
    body = json.loads(body_text)
    lines = [f"== {path}"]
    exception = body.get("exception", {})
    lines.append(f"{header.get('app_name', body.get('procName', '?'))}: "
                 f"{exception.get('type', '?')} {exception.get('signal', '')}")
    for key, notes in (body.get("asi") or {}).items():
        lines.append(f"asi {key}: {'; '.join(notes) if isinstance(notes, list) else notes}")
    images = body.get("usedImages", [])
    thread = body["threads"][body["faultingThread"]]
    lines.append(f"faulting thread {body['faultingThread']} {thread.get('queue', '')}".rstrip())
    for frame in thread.get("frames", [])[:limit]:
        index = frame.get("imageIndex")
        image = images[index].get("name", "?") if isinstance(index, int) and index < len(images) else "?"
        symbol = frame.get("symbol", "?")
        where = f" ({frame['sourceFile']}:{frame.get('sourceLine', '?')})" if frame.get("sourceFile") else ""
        lines.append(f"  {image}  {symbol}{where}")
    return "\n".join(lines)


def main(argv):
    limit = 20
    if argv[:1] == ["--frames"]:
        limit, argv = int(argv[1]), argv[2:]
    for path in argv:
        try:
            print(describe(path, limit))
        except Exception as error:  # noqa: BLE001 - report and keep going
            print(f"== {path}\n  could not read: {error}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
