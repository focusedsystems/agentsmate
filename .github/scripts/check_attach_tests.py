#!/usr/bin/env python3
"""Check the log of `swift test` for the real tmux attach tests, by name.

The nine AttachOnlyTmuxTests show that an automatic attach never touches the wrong session. A run where they were skipped
(tmux missing), filtered out, renamed away, crashed before finishing or failed is not a pass, whatever the exit status of
`swift test` said, so this reads the log itself:

  - every test function in the source file must have started and passed, exactly once;
  - none may be skipped or failed, and at least MINIMUM must exist, so deleting tests does not pass;
  - the run must have reached its final summary line (a crash in one test can hide the tests after it);
  - the exit status of `swift test` is checked too, and a nonzero one fails.

Usage: check_attach_tests.py LOG --source FILE [--exit-status N]
Exit status 0 only when every check holds.
"""
import argparse
import re
import sys

CLASS = "AttachOnlyTmuxTests"
MINIMUM = 9
FINAL = re.compile(r"Test Suite '(All tests|Selected tests)' (passed|failed) at ")
SIGNALS = re.compile(r"exited with signal|Fatal error|Segmentation fault|Illegal instruction|Bus error|Trace/BPT trap|Abort trap")


def expected_names(source_text):
    return sorted(set(re.findall(r"func (test\w+)\(", source_text)))


def check(log_text, names, exit_status=0):
    """Return a list of problems; an empty list means the nine ran and passed."""
    problems = []
    if exit_status != 0:
        problems.append(f"swift test exited with status {exit_status}")
    if len(names) < MINIMUM:
        problems.append(f"the source has {len(names)} {CLASS} tests, fewer than the {MINIMUM} that must exist")
    events = {}
    for name, event in re.findall(r"Test Case '-\[AgentsMateTests\." + CLASS + r" (\w+)\]' (started|passed|failed|skipped)", log_text):
        events.setdefault(name, []).append(event)
    if not events:
        problems.append(f"no {CLASS} test started at all: the class is missing, renamed or filtered out")
    for name in names:
        seen = events.get(name, [])
        if "started" not in seen:
            problems.append(f"{name}: never started")
        elif "skipped" in seen:
            problems.append(f"{name}: skipped")
        elif "failed" in seen:
            problems.append(f"{name}: failed")
        elif "passed" not in seen:
            problems.append(f"{name}: started but never finished")
        elif seen.count("started") != 1 or seen.count("passed") != 1:
            problems.append(f"{name}: ran {seen.count('started')} times and passed {seen.count('passed')}")
    for name in events:
        if "skipped" in events[name] and name not in names:
            problems.append(f"{name}: skipped")
    if SIGNALS.search(log_text):
        problems.append("the log shows a crash or a fatal error")
    final = FINAL.findall(log_text)
    if not final:
        problems.append("the run never reached its final summary line")
    elif final[-1][1] != "passed":
        problems.append("the final summary says the run failed")
    return problems


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("log")
    parser.add_argument("--source", required=True)
    parser.add_argument("--exit-status", type=int, default=0)
    args = parser.parse_args(argv)
    try:
        log = open(args.log, errors="replace").read()
        names = expected_names(open(args.source).read())
    except OSError as error:
        print(f"cannot read an input: {error}")
        return 1
    problems = check(log, names, args.exit_status)
    if problems:
        print(f"The real tmux attach tests did not all run and pass ({len(problems)} problem(s)):")
        for problem in problems:
            print(f"  - {problem}")
        return 1
    print(f"All {len(names)} {CLASS} tests started and passed, and the run reached its final summary.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
