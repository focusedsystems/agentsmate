#!/usr/bin/env python3
"""Check the log of `swift test` for the real tmux tests, by full name.

The tests listed in required-tmux-tests.txt run a real tmux on private sockets; they show an automatic attach never touches the
wrong session. A run where one was skipped (tmux missing), filtered out, renamed, run twice, failed, left unfinished by a crash, or
where the run did not reach its end is not a pass, whatever the exit status of `swift test` says, so this reads the log itself:

  - every required test starts exactly once, and its last result is "passed";
  - no test of those classes is skipped, failed or left unfinished, listed or not;
  - every test bundle that started also ended, and passed, and at least --bundles of them ran;
  - the run reached its final summary, and no crash or fatal error is in the log;
  - the log is not empty, and the real exit status of `swift test` (read from a file) exists, is a number and is 0.

Usage: check_attach_tests.py LOG --required FILE --exit-file FILE [--bundles N]
Exit status 0 only when every check holds.
"""
import argparse
import os
import re
import sys

FINAL = re.compile(r"Test Suite '(All tests|Selected tests)' (passed|failed) at ")
BUNDLE_START = re.compile(r"Test Suite '([^']+\.xctest)' started at ")
BUNDLE_END = re.compile(r"Test Suite '([^']+\.xctest)' (passed|failed) at ")
SIGNALS = re.compile(r"exited with signal|Fatal error|Segmentation fault|Illegal instruction|Bus error|Trace/BPT trap|Abort trap")
PROCESS_ID = re.compile(r"PROCESS-ID label=(\w+) pid=(\d+) start=(-?\d+)")
FACTS_LINE = re.compile(r"^.*?(FACTS runner:.*)$", re.M)
FACTS_KEYS = ("os=", "arch=", "pid=", "TERM=", "isatty0=", "isatty1=", "isatty2=", "devtty_opens=", "tmux_path=", "tmux_file=",
              "tmux_version=", "tmux_sha256=", "script_pty=[", "client_TERM=", "server_version=", "server_file=", "server_sha256=",
              "client_file=", "client_sha256=")
FACTS_LIMIT = 4000
HOME_PATH = re.compile(r"/Users/[^\s/]+|/home/[^\s/]+|[A-Za-z]:\\Users\\")
EVENT = re.compile(r"Test Case '-\[AgentsMateTests\.(\w+) (\w+)\]' (started|passed|failed|skipped)")


def parse_required(text):
    pairs = []
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            klass, name = line.split()
            pairs.append((klass, name))
    return pairs


def read_exit_status(text):
    """The integer in the exit file, or None when there is not exactly one."""
    text = (text or "").strip()
    return int(text) if re.fullmatch(r"-?\d+", text) else None


def check(log_text, required, exit_text, bundles=1, minimum=12, labels=("AttachOnlyTmuxTests", "TmuxHubProbeTests", "RunnerFactsTests"), facts=True, forbid=()):
    """Return a list of problems; an empty list means every required test ran and passed and the run finished."""
    problems = []
    status = read_exit_status(exit_text)
    if status is None:
        problems.append("the exit status of swift test is missing or not a number")
    elif status != 0:
        problems.append(f"swift test exited with status {status}")
    if not log_text.strip():
        problems.append("the log is empty")
    if len(required) < minimum:
        problems.append(f"only {len(required)} required tests are listed; there must be at least {minimum}")
    events = {}
    for klass, name, event in EVENT.findall(log_text):
        events.setdefault((klass, name), []).append(event)
    required_set = set(required)
    classes = {k for k, _ in required}
    for key in required:
        seen = events.get(key, [])
        label = f"{key[0]}.{key[1]}"
        if "started" not in seen:
            problems.append(f"{label}: never started (missing, renamed or filtered out)")
        elif seen.count("started") != 1:
            problems.append(f"{label}: started {seen.count('started')} times")
        elif seen[-1] == "skipped" or "skipped" in seen:
            problems.append(f"{label}: skipped")
        elif seen[-1] == "failed" or "failed" in seen:
            problems.append(f"{label}: failed")
        elif seen[-1] != "passed":
            problems.append(f"{label}: started but never finished")
    for (klass, name), seen in events.items():
        if klass in classes and (klass, name) not in required_set and any(e in ("skipped", "failed") for e in seen):
            problems.append(f"{klass}.{name}: {'skipped' if 'skipped' in seen else 'failed'} (not in the required list)")
        if klass in classes and (klass, name) not in required_set and seen[-1] == "started":
            problems.append(f"{klass}.{name}: started but never finished (not in the required list)")
    started = set(BUNDLE_START.findall(log_text))
    ended = {}
    for name, result in BUNDLE_END.findall(log_text):
        ended[name] = result
    for bundle in sorted(started):
        if bundle not in ended:
            problems.append(f"test bundle {bundle} started and never ended")
        elif ended[bundle] != "passed":
            problems.append(f"test bundle {bundle} did not pass")
    if len(started) < bundles:
        problems.append(f"only {len(started)} test bundle(s) started, fewer than the {bundles} expected")
    if SIGNALS.search(log_text):
        problems.append("the log shows a crash or a fatal error")
    final = FINAL.findall(log_text)
    if not final:
        problems.append("the run never reached its final summary line")
    elif final[-1][1] != "passed":
        problems.append("the final summary says the run failed")
    problems += check_process(log_text, labels)
    if facts:
        problems += check_facts(log_text, forbid)
    return problems


def check_process(log_text, labels):
    """The facts and the real tmux tests must come from one process: every PROCESS-ID line carries the same pid and start time."""
    found = {}
    for label, pid, start in PROCESS_ID.findall(log_text):
        found.setdefault(label, set()).add((pid, start))
    problems = []
    for label in labels:
        if label not in found:
            problems.append(f"no PROCESS-ID line from {label}, so its process cannot be matched to the others")
    every = set().union(*found.values()) if found else set()
    if len(every) > 1:
        problems.append(f"the tests did not all run in one process: {len(every)} different pid/start pairs were printed")
    if any(start == "-1" for _, start in every):
        problems.append("a process start time could not be read")
    return problems


def check_facts(log_text, forbid=()):
    """Exactly one complete FACTS line, of bounded size, with no home path in it. Never changes the test step's own result."""
    lines = FACTS_LINE.findall(log_text)
    if not lines:
        return ["the FACTS line is missing"]
    problems = []
    if len(lines) > 1:
        problems.append(f"the FACTS line is printed {len(lines)} times")
    line = lines[0]
    if len(line) > FACTS_LIMIT:
        problems.append(f"the FACTS line is {len(line)} characters, over the limit of {FACTS_LIMIT}")
    missing = [key for key in FACTS_KEYS if key not in line]
    if missing:
        problems.append("the FACTS line is partial; missing " + ", ".join(missing))
    if HOME_PATH.search(line):
        problems.append("the FACTS line contains a home path")
    for word in forbid:
        if word and word in line:
            problems.append("the FACTS line contains a forbidden word")
    return problems


def check_fresh(paths, marker):
    """Every result file must exist and have been written after the marker made at the start of this run."""
    try:
        started = os.stat(marker).st_mtime
    except OSError:
        return ["the marker made at the start of this run is missing, so no result file can be trusted"]
    problems = []
    for path in paths:
        try:
            modified = os.stat(path).st_mtime
        except OSError:
            problems.append(f"result file {os.path.basename(path)} does not exist")
            continue
        if modified < started:
            problems.append(f"result file {os.path.basename(path)} is older than this run")
    return problems


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("log")
    parser.add_argument("--required", required=True)
    parser.add_argument("--exit-file", required=True)
    parser.add_argument("--bundles", type=int, default=1)
    parser.add_argument("--minimum", type=int, default=12)
    parser.add_argument("--labels", default="AttachOnlyTmuxTests,TmuxHubProbeTests,RunnerFactsTests")
    parser.add_argument("--no-facts", action="store_true")
    parser.add_argument("--after", default=None)
    parser.add_argument("--forbid", action="append", default=[])
    args = parser.parse_args(argv)
    try:
        required = parse_required(open(args.required).read())
    except OSError as error:
        print(f"cannot read the required list: {error}")
        return 1
    try:
        log = open(args.log, errors="replace").read()
    except OSError:
        log = ""
    try:
        exit_text = open(args.exit_file).read()
    except OSError:
        exit_text = ""
    problems = check_fresh([args.log, args.exit_file], args.after) if args.after else []
    problems += check(log, required, exit_text, args.bundles, args.minimum, tuple(args.labels.split(",")), not args.no_facts, tuple(args.forbid))
    if problems:
        print(f"The real tmux tests did not all run and pass ({len(problems)} problem(s)):")
        for problem in problems:
            print(f"  - {problem}")
        return 1
    print(f"All {len(required)} required tmux tests started once and passed, every test bundle ended, and the run reached its final summary.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
