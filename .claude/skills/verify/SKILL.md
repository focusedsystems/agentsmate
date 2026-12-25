---
name: verify
description: Check a change to AgentsMate end to end before saying it works - build, the Swift suite, the workflow script tests and, for a visual change, a rendered picture. Use after any code change in this repo and before opening or updating a pull request.
---

# Verify a change in AgentsMate

A change is not done until it has been checked the way a user or an app that takes this package would meet it. Run what the change touches, read the result, and say plainly what was run and what was not.

## Always

Build both products the apps ship.

```
swift build -c release
```

```
swift build -c release --product agentsmate-status
```

Run the suite. Start with the tests for the code you changed, then run all of it before the pull request.

```
swift test --filter <SuiteName>
```

```
swift test
```

A changed workflow script has its own tests.

```
python3 -m unittest discover -s .github/scripts -p 'test_*.py' -v
```

## When the change is visual

Never check a visual change by opening the app on the machine a person is using: no test windows, no pointer or keyboard events, no screen capture. Render the view inside the test process to a PNG, on a build host, and read the picture. If the view has no render test yet, add one beside its other tests; that is part of the change.

## When the change is to the public API

The apps follow `main` through their own sync workflows. A changed or removed public symbol needs the matching change in each app, so build at least one app against the branch before merging.

## Report

Say which commands ran, how many tests passed, and what was not checked and why. A test that was skipped or timed out is reported as that, never as a pass.
