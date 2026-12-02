# Notes for a fork

This repository is archived and takes no changes. If you fork it, here are a few things about the project that are not obvious from the code.

## Building and running

```bash
swift build                   # the debug build, with the scripted driver in it
swift test                    # unit tests (GrokDeskCore only)
scripts/build-app.sh          # the release app, in build/
```

`GROK_HOME` points the app at another Grok home, and `GROK_DESK_GROK` at another program to run in place of `grok`. Use both when you try things: the app writes its state into the Grok home it is given, and you do not want that to be your own.

## Ask Grok before you assume

The app sits on top of a tool it does not control, and several times the code, the tests and the stand-in agent all agreed with each other and were all wrong about what Grok does. Before you build on something Grok does (what it records, when, under which id, what it answers when it refuses), ask the real Grok with a few lines that speak the protocol to `grok agent stdio` in a scratch folder, and write down what you saw, with the version, under "What Grok accepts" in `ARCHITECTURE.md`. Then make the stand-in (`Tests/GrokDeskCoreTests/acp_peer.py`) behave the same way.

## Tests that drive the app

`AppModel`, where most of the difficult behaviour lives, is not reached by the unit tests. It is tested by scripted runs of the app: `Tests/Scenarios/run.sh`, described in `Tests/Scenarios/README.md`. A change to how the app behaves needs a scenario that would have failed before it, or a changed expectation in an existing one with a word about why.

A scenario that fails once should be run again several times, some of them while the Mac is busy, before it is put down to chance. One such failure turned out to be a real ordering bug.

## What a change should come with

- The reason for it, in the commit message.
- A unit test or a scenario, as above.
- `ARCHITECTURE.md` kept true. It says why things are the way they are, and is the first thing a reviewer reads.
- No test hooks in the release build: everything in `DebugDriver.swift` and every `DebugFlags` use is inside `#if DEBUG`, and `scripts/build-app.sh` is expected to produce a binary with none of it.

## Things that are deliberate

- The app never deletes anything of Grok's except a session the person moves to the Trash, and never writes into Grok's own files.
- A message that did not reach Grok goes back to the message box. Nothing typed is ever replaced or dropped without saying so.
- Copies given to other people are signed under the publisher's name only (`scripts/signer.sh`). If you publish your own builds, put your own name there.

## When something stops working

Grok Build updates itself, and a new version is the likeliest cause. Check `grok --version` against the versions in the README before looking anywhere else.
