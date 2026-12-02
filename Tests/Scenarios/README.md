# Scenarios

Scripted runs of the app itself, for what unit tests cannot reach: what happens
on the main actor when Stop, a cut, a queued message, a change of model and a
session changed elsewhere meet each other. `swift test` covers `GrokDeskCore`
only; these cover `AppModel` and the views.

    swift build
    Tests/Scenarios/run.sh                  # all of them, about forty minutes, a window per run
    Tests/Scenarios/run.sh a1 "b1 90 ACP_PEER_IGNORE_TERM=1 ACP_PEER_REWIND_DELAY=3"

Each run gets a fresh scratch Grok home made by `make_fixture.py` and talks to
the stand-in agent (`Tests/GrokDeskCoreTests/acp_peer.py`), never to Grok and
never to `~/.grok`. `SCRATCH` chooses where the scratch files go (default: a
folder under the temporary directory). The runner prints one line per scenario,
`ok` or `FAIL` with the reasons, and the state the app ended in; it exits 1 if
any failed. The full state after every step is in `$SCRATCH/logs/<name>.jsonl`.

A scenario passes when the app ran every step and quit by itself, no step
timed out or failed to find what it was to press, every `expect:` step held,
and no agent was left running once the app had gone. An `expect:` step names a
field of the log and what it has to be: `expect:agents=0`,
`expect:status~somewhere else` (contains), `expect:replaced>0`. Every scenario
ends with a set of them. When a change is meant to alter where a scenario
ends, change its expectations with it and say why.

A scenario that needs the fixture altered before the app starts has a
`<name>.setup` beside its steps (see `a8`). What a scenario names in its
environment wins over what the runner gives every scenario, so one about
the first run can take the stand-in, the home or the sign-in away (see
the `g` entries in `run.sh`).

Do not close a scenario with Settings open: macOS does not let an app quit
from under a sheet, and the run is then ended by the runner as a failure.

The runs do not need the screen unlocked or the app in front. The driver finds
what it is to press among the app's own accessibility objects, and hands
command keys to the menu bar itself when the app is not active. One thing
cannot be driven that way: a panel that holds the app until it is answered
(the Export panel) never lets the script's next step run on a locked screen,
so no scenario opens one; `export:` writes the file directly.

The steps a script may use, the environment switches and the phrases the
stand-in acts on are listed under Testing in `ARCHITECTURE.md`.

What each group is for:

- `a1`-`a9`: the second review. Stop before a new session has started, Stop
  racing a turn that finishes, a turn that ends oddly, a cut that times out,
  Trash and Stop during a cut, a session changed elsewhere, a refused model, a
  message that never left, an agent that goes silent, a permission request too
  long for its card, saved state that cannot be read, Quit with a stubborn agent.
- `b1`-`b8`: the third review. Stop during a cut with an agent that will not
  exit (the app waits for it, then shows what it really did), Quit right after
  a forced stop, a message waiting for two settings, Stop while a setting is on
  its way, a permission opened in one session not unlocking another, writes
  from elsewhere while a turn runs here, a history file that cannot be read.
- `c1`-`c10`: the fourth review. Two copies of a session whose id changes
  hands (with a history still being read for the first), Trash while the list
  is being read, a question asked elsewhere while a message of this app's is
  turned down unrecorded, a slash command followed by a message (Grok records
  such a command late and without a number), an effort chosen while an earlier
  choice is on its way and is then refused, a setting answered with nothing or
  with the old value, an agent that streams on after its turn has ended, the
  helper-sessions setting changed while the first list is read, Stop while a
  cut's marker is awaited, an agent that dies after answering a cut.
- `c3b`, `c11`-`c15`: the fifth review. The same words asked elsewhere while
  a message of this app's is turned down, a project added while the app is
  still starting, a session missing from one reading of the list, a history
  that vanishes while a cut is being made, a turn Grok starts on its own (as
  `/loop` makes it do) finished and still running, and an agent that gives
  its turns no ids.
- `c1c`, `c1d`, `c12b`, `c14c`, `c14d`, `c16`-`c16m`, `c17`-`c21`, `c7b`: the
  sixth to ninth reviews. Turns Grok begins itself as work: Stop on one that
  stops and on one that does not, a message that waits for one, one that asks
  for permission, one that is cut short, one whose process dies, one that
  begins in the same breath as the answer before it, and one somebody else's
  Grok has begun. Also: a late attachment and two drafts when a session's copy
  changes, a session whose folder goes away and comes back as another, a
  folder that cannot be looked at, turn ids made up without end, a history
  replayed on loading, output and permission requests that go on after a turn
  is over, a setting still on its way when the permission mode changes, and a
  picture too big to send as one.
- `g1`-`g5`: the tenth review and the first run. A Mac with no Grok on it:
  the message is kept, Grok is installed while the app is open and noticed
  on coming back to it, signing in from the app, and the kept message then
  sent (`g1`). A saved sign-in that Grok no longer accepts, found out by
  sending: the message is kept, the notice appears, and a sign-in begun is
  called off (`g2`) or turned down (`g3`). A message sent while a file given
  to it is still being read waits for the file (`g4`), and so does one sent
  in the moment after a drop, before the files have said where they are;
  a read that is given up on attaches nothing (`g4b`). One message carries
  40 MB of pictures as pictures: more go as references to their files
  (`g4c`), a pasted one is not attached, and a kept message that would take
  the box over the limit stays kept (`g4d`). Pointing the app at
  a `grok` that is not where it is looked for, at something that is not a
  program, and at a program that is not Grok Build (`g5`).
- the rest: the features (queue and held messages, edit and resend, find,
  mentions, slash commands, notices, missing folders, loading and streaming
  long sessions).
