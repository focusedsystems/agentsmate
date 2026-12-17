#!/usr/bin/env python3
"""Check the installed tmux against the versions the app is validated against (AttachOnly.testedTmuxVersions), or fail clearly.

    validated_tmux_version.py AttachOnly.swift              prints the validated versions, one per line
    validated_tmux_version.py AttachOnly.swift 3.8a         prints 3.8a if it is one of them, and fails otherwise

The list comes from the app's own source, so the workflow cannot drift from it. A declaration that changed shape, an empty list,
a repeated or odd version, or an installed version that is not in the list stops the job with a message instead of guessing.
"""
import re
import sys

DECLARATION = re.compile(r"testedTmuxVersions\s*:\s*\[String\]\s*=\s*\[([^\]]*)\]")
VERSION = re.compile(r"\d+(\.\d+)*[a-z]?")


def validated_versions(source_text):
    """The validated versions in the order the source lists them, or raise ValueError saying what is wrong."""
    match = DECLARATION.search(source_text)
    if not match:
        raise ValueError("testedTmuxVersions was not found as `[String] = [...]`; the declaration changed, so update this script and the workflow")
    versions = re.findall(r'"([^"]*)"', match.group(1))
    if not versions:
        raise ValueError("testedTmuxVersions lists 0 versions; the app would attach automatically with none, so the job cannot check one")
    for version in versions:
        if not VERSION.fullmatch(version):
            raise ValueError(f"'{version}' is not a tmux version number")
    if len(set(versions)) != len(versions):
        raise ValueError(f"testedTmuxVersions repeats a version ({', '.join(versions)})")
    return versions


def check_installed(source_text, installed):
    """The installed version if the app is validated against it, or raise ValueError saying it is not."""
    versions = validated_versions(source_text)
    if installed not in versions:
        raise ValueError(f"tmux {installed or '(no version)'} is installed, but the app is validated only against {', '.join(versions)}. "
                         "Test the app with it before adding it to AttachOnly.testedTmuxVersions")
    return installed


if __name__ == "__main__":
    try:
        source = open(sys.argv[1]).read()
        if len(sys.argv) > 2:
            print(check_installed(source, sys.argv[2]))
        else:
            print("\n".join(validated_versions(source)))
    except (ValueError, OSError, IndexError) as error:
        print(f"::error::{error}")
        sys.exit(1)
