# GDesk

A native Mac client for the [Grok Build](https://docs.grok.com/build/overview) command-line coding agent.

> **Archived.** GDesk is finished and is no longer developed. It was built for the original Grok Build CLI (the 1.x `grok`) and has not been tried with the unified 2.x CLI that replaced it when Cursor became Grok Build in November 2026. Grok Build now has an official desktop app of its own. The code is kept here as a reference: a SwiftUI app that drives a coding agent over the Agent Client Protocol.

![GDesk showing a session, with the projects and their sessions in the sidebar](screenshots/main-window.png)

GDesk does not run a model and does not replace Grok Build. It starts the `grok` you already have, talks to it over the [Agent Client Protocol](https://agentclientprotocol.com), and shows the sessions Grok keeps on your Mac, grouped by project, so that you can read them, carry them on and start new ones in a window. A session begun in the terminal can be continued here, and the other way round: it is the same session.

GDesk is not made by, affiliated with or endorsed by xAI. "Grok" is a trademark of xAI.

## What it does

- **Sessions by project.** Every session Grok has stored is listed under the folder it ran in. Pin, rename, archive, or move one to the Trash; jump to any of them with ⌘K.
- **Conversations that read well.** Replies stream in as Markdown; Grok's tool calls fold into a line you can open; its plan stays in view above the message box. Find in a conversation with ⌘F, export one as Markdown.
- **Permission requests as cards**, with every answer Grok offers and the whole command or edit to read first. Each session has its own permission mode.
- **Type while Grok works.** Messages wait their turn and go one after each turn that finishes. If a turn is stopped or fails they are kept, not sent and not lost.
- **Edit and send again.** Take a session back to one of your earlier messages and change it.
- **Slash commands, `@` file mentions and attachments** (the + button, drag and drop, paste). Pictures go as pictures; other files as references Grok reads itself.
- **Model and effort per session**, from the lists Grok reports.
- **Several sessions at once**, each with its own Grok process. A notification when one finishes or asks for an answer while you are elsewhere.
- **Turns Grok begins itself** (`/loop`, background agents) are shown as work in progress and can be stopped like any other.
- **A first run that explains itself.** If Grok Build is not installed, GDesk shows how to install it and notices when it is there. If nobody is signed in, it signs you in through Grok's own browser sign-in.

| | |
|---|---|
| ![A permission request, with two messages queued behind the turn](screenshots/permission-and-queue.png) | ![The first run on a Mac with no Grok Build](screenshots/first-run.png) |

## Requirements

- A Mac with Apple silicon, macOS 14 or later.
- Grok Build and an xAI account. GDesk tells you how to get both if you have neither.

GDesk has been run against Grok Build 1.0.77 to 1.0.92, and not against any 2.x version. Grok Build updates itself often, and some of what GDesk relies on (going back to an earlier message, signing in, the turns Grok starts itself) uses extensions of Grok's that xAI documents only in part. `ARCHITECTURE.md` records what was observed, and when.

## Install

There are no prebuilt copies. Build it yourself:

```bash
scripts/build-app.sh          # needs Swift 6 (Xcode 16 or later); writes build/GDesk.app
open build/GDesk.app
```

A build you make this way is signed ad hoc, which is fine on the Mac that built it.

## What it touches

- It reads Grok's session store under `~/.grok/sessions`, and keeps its own state (pins, names you gave, which sessions were open, settings) in `~/.grok/grok-desk/`. `GROK_HOME` moves both, as it does for Grok.
- The only thing it ever removes from Grok's folder is a session you move to the Trash, and that goes to the Trash.
- It starts `grok agent stdio`, one process for each session you talk to, and ends them when you quit. What you send goes to Grok exactly as it would from Grok's own terminal.
- It makes one kind of network request of its own: it reads the sign-in Grok has saved (`~/.grok/auth.json`) and asks xAI's billing endpoint for your plan's usage, which is the figure shown under the message box. Nothing else leaves your Mac through GDesk: no telemetry, no analytics, no update check.

## Testing

```bash
swift test                    # 202 unit tests of the store, the protocol client and the text logic
Tests/Scenarios/run.sh        # 80 scripted runs of the app itself; about forty minutes, a window per run
scripts/test-signer.sh        # the rule about whose name a signed copy may carry
scripts/first-run.sh          # try the first run by hand, on a pretend empty home
```

The scripted runs drive a debug build against the stand-in agent on a scratch home; they never touch `~/.grok` and never call Grok. [`Tests/Scenarios/README.md`](Tests/Scenarios/README.md) says what each is for.

## Limits

- It is a client for Grok Build only, although the protocol it speaks is an open one.
- Apple silicon only. The Intel half builds and has never been run.
- It cannot be in the Mac App Store: an app there runs in a sandbox, where it could neither start a `grok` that lives outside its bundle nor read `~/.grok`. `ARCHITECTURE.md` says more under "Publishing".
- It has not been walked through with VoiceOver or with Full Keyboard Access switched on, though every control's name and value were checked through the accessibility tree.

## Reading the code

[`ARCHITECTURE.md`](ARCHITECTURE.md) explains how the app is put together and why, and [`CONTRIBUTING.md`](CONTRIBUTING.md) has notes for anyone who forks it. This repository takes no issues or pull requests.

## License

MIT. Copyright © 2026 Mentat Research LLC. See [`LICENSE`](LICENSE).
