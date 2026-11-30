#!/usr/bin/env python3
"""Print the one tmux version the app is validated against (AttachOnly.testedTmuxVersions), or fail clearly.

The CI job installs exactly this version. If the code ever lists more than one version, or the declaration changes shape, this stops
the job with a message instead of guessing which one to install.
"""
import re
import sys

DECLARATION = re.compile(r"testedTmuxVersions\s*:\s*\[String\]\s*=\s*\[([^\]]*)\]")


def validated_version(source_text):
    """The single version string, or raise ValueError saying what is wrong."""
    match = DECLARATION.search(source_text)
    if not match:
        raise ValueError("testedTmuxVersions was not found as `[String] = [...]`; the declaration changed, so update this script and the workflow")
    versions = re.findall(r'"([^"]*)"', match.group(1))
    if len(versions) != 1:
        raise ValueError(f"testedTmuxVersions lists {len(versions)} versions ({', '.join(versions) or 'none'}); the workflow installs exactly one, so decide which and update it")
    if not re.fullmatch(r"\d+(\.\d+)*[a-z]?", versions[0]):
        raise ValueError(f"'{versions[0]}' is not a tmux version number")
    return versions[0]


if __name__ == "__main__":
    try:
        print(validated_version(open(sys.argv[1]).read()))
    except (ValueError, OSError, IndexError) as error:
        print(f"::error::{error}")
        sys.exit(1)
