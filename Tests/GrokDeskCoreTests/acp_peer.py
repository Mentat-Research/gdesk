#!/usr/bin/env python3
"""Minimal ACP peer. Speaks the JSON-RPC methods Grok Desk sends."""

import json
import os
import select
import signal
import subprocess
import sys
import time
import urllib.parse
import uuid

log_path = sys.argv[1]
prompt_id = None
# The text of each prompt so far. Its position is the prompt's index.
prompts = []
# The folder each session runs in.
folders = {}
# The session of the turn in progress.
current = None
# Permission requests sent and not yet answered, and what was answered so far.
waiting = set()
answers = []
# Real Grok gives every session and every tool call its own id. The unit tests
# look for "sess-peer"; a scripted app run starts several agents and asks for
# ids that differ.
SESSION = "sess-peer-%d" % os.getpid() if os.environ.get("ACP_PEER_UNIQUE_IDS") else "sess-peer"
tool_count = 0
# Set by a message that asks for the turn to finish even though it was stopped.
finish_anyway = False
options = [
    {
        "id": "model",
        "name": "Model",
        "currentValue": "grok-4.7",
        "options": [
            {"value": "grok-4.7", "name": "Grok 4.7"},
            {"value": "grok-4.6", "name": "Grok 4.6"},
        ],
    },
    {
        "id": "reasoning_effort",
        "name": "Effort",
        "currentValue": "high",
        "options": [
            {"value": "high", "name": "High"},
            {"value": "low", "name": "Low"},
        ],
    },
    {
        "id": "context_window",
        "name": "Context",
        "currentValue": "256000",
        "options": [
            {"value": "256000", "name": "256k"},
            {"value": "500000", "name": "500k"},
        ],
    },
]


def log(obj):
    with open(log_path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(obj, sort_keys=True) + "\n")
        handle.flush()


# With ACP_PEER_WRITE_HISTORY set, a session is kept on disk the way Grok
# keeps one: a folder under $GROK_HOME/sessions with a summary and a history
# of what was asked, answered and cut. A scripted run of the app can then see
# what its agent did, as it would with Grok.
KEEPS = os.environ.get("ACP_PEER_WRITE_HISTORY") and os.environ.get("GROK_HOME")
STORED = ("agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update")


def history_folder(session_id, make=False):
    if not KEEPS:
        return None
    root = os.path.join(os.environ["GROK_HOME"], "sessions")
    if os.path.isdir(root):
        for group in os.listdir(root):
            folder = os.path.join(root, group, session_id)
            if os.path.isdir(folder):
                return folder
    if not make:
        return None
    cwd = folders.get(session_id, "")
    folder = os.path.join(root, urllib.parse.quote(cwd, safe="-._~"), session_id)
    os.makedirs(folder)
    with open(os.path.join(folder, "summary.json"), "w", encoding="utf-8") as handle:
        json.dump({"info": {"id": session_id, "cwd": cwd}, "generated_title": "", "num_messages": 2,
                   "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}, handle)
    return folder


def keep(session_id, update, method="session/update"):
    folder = history_folder(session_id, make=True)
    if folder is None:
        return
    with open(os.path.join(folder, "updates.jsonl"), "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"jsonrpc": "2.0", "method": method,
                                 "params": {"sessionId": session_id, "update": update}}) + "\n")


# Like real Grok (checked, 1.0.77): every turn has an id. It is in the answer
# to the message that began the turn, on everything the turn streams, and in
# the history, on the turn's pieces and on its end. ACP_PEER_NO_PROMPT_IDS
# makes an agent that gives none.
turn_id = None
last_turn_id = None
NO_IDS = bool(os.environ.get("ACP_PEER_NO_PROMPT_IDS"))
# Numbers taken by notes the agent wrote to itself. Not messages to go back to.
hidden = set()


def write(obj):
    sys.stdout.write(json.dumps({k: v for k, v in obj.items() if k != "_late"}) + "\n")
    sys.stdout.flush()


def turn_end(session_id, reason, turn):
    update = {"sessionUpdate": "turn_completed", "stop_reason": reason}
    if turn and not NO_IDS:
        update["prompt_id"] = turn
    return update


def send(obj):
    global turn_id, last_turn_id
    params = obj.get("params") or {}
    update = params.get("update") or {}
    stored = obj.get("method") == "session/update" and update.get("sessionUpdate") in STORED
    result = obj.get("result") if isinstance(obj.get("result"), dict) else None
    ends = "id" in obj and result is not None and "stopReason" in result
    if turn_id and not NO_IDS:
        if stored:
            params["_meta"] = dict(params.get("_meta") or {}, promptId=turn_id)
        if ends:
            result["_meta"] = dict(result.get("_meta") or {}, promptId=turn_id)
    session_id = params.get("sessionId") or (SESSION if not current else current)
    if ends:
        # The end of the turn is said on the wire before the answer.
        write({"jsonrpc": "2.0", "method": "_x.ai/session_notification",
               "params": {"sessionId": session_id, "update": turn_end(session_id, result["stopReason"], turn_id)}})
    write(obj)
    if stored:
        keep(session_id, dict(update, _meta=dict(update.get("_meta") or {}, **(params.get("_meta") or {}))))
    if ends:
        if not obj.get("_late"):
            keep(session_id, turn_end(session_id, result["stopReason"], turn_id), "_x.ai/session/update")
        last_turn_id, turn_id = turn_id, None


# Messages read ahead of their turn, while the agent was busy with a turn of
# its own, and still to be dealt with.
backlog = []


def signed_in():
    # As Grok decides it: a saved sign-in in its home. ACP_PEER_SIGNED_OUT
    # makes this agent one that needs it; without that it never asks.
    if not os.environ.get("ACP_PEER_SIGNED_OUT"):
        return True
    try:
        with open(os.path.join(os.environ.get("GROK_HOME", ""), "auth.json"), encoding="utf-8") as handle:
            saved = json.load(handle)
    except (OSError, ValueError):
        return False
    # A saved sign-in marked "stale" is one Grok no longer accepts.
    return any(isinstance(v, dict) and len(str(v.get("key", ""))) > 20 and not v.get("stale") for v in saved.values())


def refuse_unsigned(mid):
    # What Grok 1.0.77 answers to session/new and session/load when nobody
    # is signed in, and when the sign-in it has saved is no longer accepted.
    # It empties the saved file in the second case.
    path = os.path.join(os.environ.get("GROK_HOME", ""), "auth.json")
    # ACP_PEER_KEEPS_STALE leaves the refused file as it was.
    if os.path.exists(path) and not os.environ.get("ACP_PEER_KEEPS_STALE"):
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("{}")
    send({"jsonrpc": "2.0", "id": mid, "error": {
        "code": -32000, "message": "Authentication required", "data": "no auth method id provided"}})


def sign_in(mid):
    # Grok keeps the request open while the person signs in in their
    # browser, and meanwhile says which page that is and can be told to
    # give up. ACP_PEER_AUTH_DELAY is how long the person takes;
    # ACP_PEER_AUTH_NEVER is one who never finishes; ACP_PEER_AUTH_FAILS one
    # whose sign-in is turned down.
    started = time.time()
    delay = float(os.environ.get("ACP_PEER_AUTH_DELAY", "1.0"))
    while True:
        msg = look_for(lambda m: m.get("method") in ("_x.ai/auth/get_url", "_x.ai/auth/cancel"), 0.1)
        if msg is None:
            if not os.environ.get("ACP_PEER_AUTH_NEVER") and time.time() - started >= delay:
                break
            continue
        if msg["method"] == "_x.ai/auth/get_url":
            # Ready a moment after it was asked for, not at once.
            ready = time.time() - started >= 0.3
            send({"jsonrpc": "2.0", "id": msg.get("id"), "result": {
                "auth_url": "https://accounts.x.ai/oauth2/device?user_code=TEST-CODE" if ready else None,
                "external_provider": False, "mode": "device" if ready else None}})
        else:
            # Called off. The request to sign in is left unanswered, as Grok leaves it.
            log({"sign_in_cancelled": True})
            send({"jsonrpc": "2.0", "id": msg.get("id"), "result": {"cancelled": True}})
            return
    if os.environ.get("ACP_PEER_AUTH_FAILS"):
        send({"jsonrpc": "2.0", "id": mid, "error": {
            "code": -32603, "message": "Internal error", "data": "The code to sign in with ran out before it was used."}})
        return
    home = os.environ.get("GROK_HOME", "")
    with open(os.path.join(home, "auth.json"), "w", encoding="utf-8") as handle:
        json.dump({"https://auth.x.ai::stand-in": {"auth_mode": "oidc", "key": "k" * 64, "email": "nobody@example.com"}}, handle)
    log({"signed_in": True})
    send({"jsonrpc": "2.0", "id": mid, "result": {}})


# What has been read from the client and not yet made into a line. Input is
# read here, a chunk at a time, and never through sys.stdin: a line that has
# been read ahead into a buffer of Python's is one that `select` cannot see,
# and a request that arrived in the same instant as another would then wait
# for as long as the turn in hand took.
unread = []


def read_line(seconds=None):
    # One line from the client. None when `seconds` pass first; "" at the end of input.
    end = None if seconds is None else time.time() + seconds
    while True:
        if unread and b"\n" in unread[-1]:
            line, _, rest = b"".join(unread).partition(b"\n")
            unread[:] = [rest] if rest else []
            return line.decode("utf-8", "replace") + "\n"
        left = None if end is None else end - time.time()
        if left is not None and left <= 0:
            return None
        ready, _, _ = select.select([0], [], [], left)
        if not ready:
            return None
        chunk = os.read(0, 1 << 16)
        if not chunk:
            rest = b"".join(unread)
            unread[:] = []
            return rest.decode("utf-8", "replace")
        unread.append(chunk)


def incoming():
    while True:
        if backlog:
            yield backlog.pop(0)
            continue
        raw = read_line()
        if not raw:
            return
        yield raw


def answer_points(mid):
    def preview(text):
        return text if len(text) <= 57 else text[:57] + "..."
    send({"jsonrpc": "2.0", "id": mid, "result": {"rewind_points": [
        {"prompt_index": i, "created_at": "2026-11-13T07:00:00+00:00", "num_file_snapshots": 0,
         "has_file_changes": False, "prompt_preview": preview(text)}
        for i, text in enumerate(prompts) if i not in hidden
    ]}})


def look_for(wanted, seconds):
    # Reads what arrives in the next `seconds` and hands back the first message
    # `wanted` picks out. A question about the messages so far is answered on
    # the spot, as Grok answers one while a turn is running. Anything else is
    # kept for the main loop.
    end = time.time() + seconds
    while True:
        left = end - time.time()
        if left <= 0:
            return None
        raw = read_line(left)
        if raw is None:
            return None
        if not raw:
            os._exit(0)
        try:
            msg = json.loads(raw)
        except ValueError:
            continue
        log({"received": msg})
        if msg.get("method") == "_x.ai/rewind/points":
            if os.environ.get("ACP_PEER_DIE_ON_POINTS"):
                # Gone, a moment later, in the middle of a turn of its own.
                time.sleep(1.5)
                os._exit(0)
            # ACP_PEER_POINTS_DELAY makes this answer slow, as when Grok is busy.
            time.sleep(float(os.environ.get("ACP_PEER_POINTS_DELAY", "0")))
            answer_points(msg.get("id"))
        elif wanted(msg):
            return msg
        else:
            backlog.append(raw)


def own_turn(session_id, slow, kind=""):
    # Like real Grok when work it left running reports back (`/loop`, a
    # background agent): it writes itself a note, numbered like a message but
    # marked as its own and not for showing, and runs a turn on it with
    # nobody asking, under an id of its own making.
    global turn_id
    # A second after the turn before it, or (ACP_PEER_OWN_TURN_AT_ONCE)
    # straight after, in the same breath as that turn's answer.
    if not os.environ.get("ACP_PEER_OWN_TURN_AT_ONCE"):
        look_for(lambda m: False, 1.0)
    number = len(prompts)
    prompts.append("")
    hidden.add(number)
    remember(session_id)
    keep(session_id, {"sessionUpdate": "user_message_chunk",
                      "content": {"type": "text", "text": "<system-reminder>\nWhile you were idle, 1 background subagent finished.\n</system-reminder>"},
                      "_meta": {"promptIndex": number, "syntheticPrompt": True, "hideFromScrollback": True}})
    if slow:
        # Thinking: nothing more is in the history until it has something to say.
        time.sleep(3.0)
    turn_id = "subagent-completed-%s" % uuid.uuid4()
    reason = "end_turn"

    def say(text):
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text},
        }}})

    def is_cancel(msg):
        return msg.get("method") == "session/cancel"

    if kind == "limit":
        # A turn of its own that is cut short by a limit.
        say("Part of an answer.")
        look_for(lambda m: False, 1.5)
        reason = "max_tokens"
    elif kind == "dying":
        # Starts a turn of its own and is gone in the middle of it.
        say("Working on it, and then")
        os._exit(0)
    elif kind in ("long", "deaf"):
        # A turn that takes eight seconds. `long` stops when asked; `deaf` does not.
        for number in range(20):
            say("Working on it, part %d. " % number)
            if kind == "deaf":
                look_for(lambda m: False, 0.4)
            elif look_for(is_cancel, 0.4) is not None:
                reason = "cancelled"
                break
    elif kind == "asking":
        # A turn that stops to ask, as any turn may.
        tool = {"toolCallId": "own-tool-1", "title": "run_terminal_command", "kind": "execute", "status": "pending",
                "rawInput": {"command": "date"}}
        send({"jsonrpc": "2.0", "method": "session/update",
              "params": {"sessionId": session_id, "update": dict(tool, sessionUpdate="tool_call")}})
        write({"jsonrpc": "2.0", "id": 9300, "method": "session/request_permission", "params": {
            "sessionId": session_id, "toolCall": tool,
            "options": [{"optionId": "allow-once", "name": "Yes", "kind": "allow_once"}]}})
        answer = look_for(lambda m: m.get("id") == 9300 or is_cancel(m), 30)
        outcome = ((answer or {}).get("result") or {}).get("outcome") or {}
        # Stop answers what is being asked with "cancelled" before it asks the turn to stop.
        if answer is None or is_cancel(answer) or outcome.get("outcome") == "cancelled":
            reason = "cancelled"
        else:
            log({"own turn permission": answer.get("result")})
            say("Ran it for the loop.")
    elif kind != "limit":
        say("The loop fired and replied: tick.")
    turn = turn_id
    write({"jsonrpc": "2.0", "method": "_x.ai/session_notification",
           "params": {"sessionId": session_id, "update": turn_end(session_id, reason, turn)}})
    keep(session_id, turn_end(session_id, reason, turn), "_x.ai/session/update")
    turn_id = None


def remember(session_id):
    # Real Grok keeps a session on disk and has it again when the session is
    # loaded by a new process. This keeps the list of messages the same way.
    with open("%s.prompts.%s" % (log_path, session_id), "w", encoding="utf-8") as handle:
        json.dump(prompts, handle)


def recall(session_id):
    folder = history_folder(session_id)
    if folder is not None:
        # From the history on disk, as Grok does: each message under its
        # number, less whatever a later cut took away.
        found = []
        try:
            with open(os.path.join(folder, "updates.jsonl"), encoding="utf-8") as handle:
                for line in handle:
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    update = (record.get("params") or {}).get("update") or record
                    kind = update.get("sessionUpdate")
                    if kind == "rewind_marker":
                        target = update.get("target_prompt_index", len(found))
                        del found[target:]
                        hidden.difference_update([n for n in hidden if n >= target])
                    elif kind == "user_message_chunk":
                        number = (update.get("_meta") or {}).get("promptIndex")
                        content = update.get("content") or {}
                        # A command Grok handled itself has no number and is
                        # not a message that can be gone back to.
                        if not isinstance(number, int):
                            continue
                        while len(found) <= number:
                            found.append("")
                        if (update.get("_meta") or {}).get("syntheticPrompt"):
                            hidden.add(number)
                        elif content.get("type") == "text":
                            found[number] = content.get("text", "")
        except OSError:
            pass
        prompts[:] = found
        return
    try:
        with open("%s.prompts.%s" % (log_path, session_id), encoding="utf-8") as handle:
            prompts[:] = json.load(handle)
    except (OSError, ValueError):
        pass


def replay(session_id):
    folder = history_folder(session_id)
    if folder is None or not os.environ.get("ACP_PEER_REPLAY"):
        return
    try:
        with open(os.path.join(folder, "updates.jsonl"), encoding="utf-8") as handle:
            lines = handle.readlines()
    except OSError:
        return
    for line in lines:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        params = record.get("params") or {}
        update = params.get("update")
        if not isinstance(update, dict):
            continue
        update = dict(update, _meta=dict(update.get("_meta") or {}, isReplay=True))
        write({"jsonrpc": "2.0", "method": record.get("method", "session/update"),
               "params": {"sessionId": session_id, "update": update}})


def announce_commands(session_id):
    # Real Grok lists its slash commands once a session exists.
    send({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "available_commands_update",
                "availableCommands": [
                    {"name": "compact", "description": "Compress conversation history to save context window", "input": None},
                    {"name": "context", "description": "Show context window usage and session stats", "input": None},
                    {"name": "always-approve", "description": "Toggle always-approve mode", "input": {"hint": "on|off"}},
                ],
            },
        },
    })


def main():
    global prompt_id, tool_count, finish_anyway, current, turn_id
    if os.environ.get("ACP_PEER_IGNORE_TERM"):
        # An agent that does not exit when asked to.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    for raw in incoming():
        line = raw.strip()
        if not line:
            continue
        msg = json.loads(line)
        log({"received": msg})
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    # ACP_PEER_PROTOCOL makes an agent that speaks another
                    # version, or ("none") one that does not say which.
                    "protocolVersion": {"none": None, "true": True}[os.environ["ACP_PEER_PROTOCOL"]]
                    if os.environ.get("ACP_PEER_PROTOCOL") in ("none", "true")
                    else int(os.environ.get("ACP_PEER_PROTOCOL", "1")),
                    # ACP_PEER_NO_LOAD: one that says it cannot load a session;
                    # ACP_PEER_NO_CAPS: one that does not say what it can do.
                    "agentCapabilities": {} if os.environ.get("ACP_PEER_NO_CAPS")
                    else {"loadSession": not os.environ.get("ACP_PEER_NO_LOAD"), "auth": {}},
                    "authMethods": [] if os.environ.get("ACP_PEER_NO_AUTH_METHODS")
                    else [{"id": "grok.com", "name": "Grok", "description": "Sign in with Grok"}],
                    # Its models and the one it would use, as Grok says them here.
                    "_meta": {"agentVersion": "stand-in", "modelState": {
                        "currentModelId": "grok-4.6",
                        "availableModels": [
                            {"modelId": m["value"], "name": m["name"], "_meta": {
                                "totalContextTokens": 256000, "supportsReasoningEffort": True, "reasoningEffort": "high",
                                "reasoningEfforts": [{"id": e["value"], "value": e["value"], "label": e["name"] + " Effort",
                                                      "default": e["value"] == "high"} for e in options[1]["options"]]}}
                            for m in options[0]["options"]],
                    }},
                },
            })
        elif method == "authenticate":
            sign_in(mid)
        elif method == "_x.ai/auth/get_url":
            send({"jsonrpc": "2.0", "id": mid, "result": {"auth_url": None, "external_provider": False, "mode": None}})
        elif method == "_x.ai/auth/cancel":
            send({"jsonrpc": "2.0", "id": mid, "result": {"cancelled": True}})
        elif method in ("session/new", "session/load") and not signed_in():
            refuse_unsigned(mid)
        elif method == "session/new":
            folders[SESSION] = msg["params"].get("cwd", "")
            # Starting a session takes real Grok a moment. Tests can ask for a long one.
            time.sleep(float(os.environ.get("ACP_PEER_NEW_DELAY", "0")))
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {"sessionId": SESSION, "configOptions": options},
            })
            announce_commands(SESSION)
        elif method == "session/set_config_option":
            config_id = msg["params"]["configId"]
            value = msg["params"]["value"]
            if not isinstance(value, str):
                # Real Grok answers a wrapped value with this error.
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Invalid params"}})
                continue
            # A setting that takes its time.
            time.sleep(float(os.environ.get("ACP_PEER_CONFIG_DELAY", "0")))
            if os.environ.get("ACP_PEER_CONFIG_EMPTY"):
                # An answer that does not say what the setting is now.
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
                continue
            if os.environ.get("ACP_PEER_CONFIG_KEEPS"):
                # Answers without an error, with the setting as it was.
                send({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": options}})
                continue
            if os.environ.get("ACP_PEER_REJECT_CONFIG") or value == os.environ.get("ACP_PEER_REJECT_VALUE"):
                # A model or effort the account cannot use.
                send({"jsonrpc": "2.0", "id": mid, "error": {
                    "code": -32602, "message": "Invalid params",
                    "data": {"message": "%s is not available on this plan." % value},
                }})
                continue
            for option in options:
                if option["id"] == config_id:
                    option["currentValue"] = value
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {"configOptions": options},
            })
        elif method == "session/load":
            session_id = msg["params"]["sessionId"]
            folders[session_id] = msg["params"].get("cwd", "")
            recall(session_id)
            # A long session takes real Grok a while to load. Tests ask for the same.
            time.sleep(float(os.environ.get("ACP_PEER_LOAD_DELAY", "0")))
            # Like real Grok (checked, 1.0.77): the history is replayed, each
            # piece marked as a replay and still carrying its turn's id.
            replay(session_id)
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": session_id,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "restored line"},
                    },
                },
            })
            send({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": options}})
            announce_commands(session_id)
        elif method == "session/prompt":
            prompt_id = mid
            session_id = msg["params"]["sessionId"]
            current = session_id
            turn_id = str(uuid.uuid4())
            blocks = msg["params"].get("prompt") or []
            typed = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text").strip()
            # Like real Grok: a session is made for any folder, but nothing runs
            # in one that is not there, and the short message says nothing useful.
            folder = folders.get(session_id, "")
            if folder and not os.path.isdir(folder):
                send({"jsonrpc": "2.0", "id": mid, "error": {
                    "code": -32602, "message": "Invalid params",
                    "data": {
                        "kind": "session_folder_removed",
                        "message": "This session's folder no longer exists, so nothing ran. "
                                   "Start a session in a folder that exists: " + folder,
                        "path": folder,
                    },
                }})
                prompt_id = None
                continue
            if "refuse and die" in typed:
                # Turned down, never recorded, and then the agent is gone.
                send({"jsonrpc": "2.0", "id": mid, "error": {
                    "code": -32000, "message": "Internal error", "data": {"message": "Grok could not take that message."},
                }})
                os._exit(0)
            if "refuse slowly" in typed:
                # Turned down after a moment, and never recorded.
                time.sleep(1.5)
                send({"jsonrpc": "2.0", "id": mid, "error": {
                    "code": -32000, "message": "Internal error", "data": {"message": "Grok could not take that message."},
                }})
                prompt_id = None
                continue
            # Like real Grok: /context draws in its own terminal and sends nothing here,
            # /compact reports through a notification of Grok's own. Grok handles
            # these itself. They get no number and cannot be gone back to, and
            # (measured, 1.0.77) they are recorded a moment after they are
            # answered, marked as the host's own turn.
            if typed.startswith("/context") or typed.startswith("/compact"):
                if typed.startswith("/compact"):
                    send({
                        "jsonrpc": "2.0",
                        "method": "_x.ai/session_notification",
                        "params": {"sessionId": session_id, "update": {
                            "sessionUpdate": "auto_compact_completed",
                            "tokens_before": 64000, "tokens_after": 9000, "summary_preview": None,
                        }},
                    })
                send({"jsonrpc": "2.0", "id": mid, "_late": True,
                      "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 0}}})
                prompt_id = None
                time.sleep(float(os.environ.get("ACP_PEER_MARKER_DELAY", "0.06")))
                keep(session_id, {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": typed},
                                  "_meta": {"hostTurn": True}})
                keep(session_id, turn_end(session_id, "end_turn", last_turn_id), "_x.ai/session/update")
                continue
            # Like real Grok: the message is numbered but not sent back. A client
            # learns the number by asking for the rewind points. It is recorded
            # as one piece for each of its parts, all under its number.
            prompts.append(typed)
            remember(session_id)
            number = len(prompts) - 1
            for block in blocks:
                if block.get("type") == "text":
                    keep(session_id, {"sessionUpdate": "user_message_chunk",
                                      "content": {"type": "text", "text": block.get("text", "")},
                                      "_meta": {"promptIndex": number}})
                elif block.get("type") == "resource_link":
                    keep(session_id, {"sessionUpdate": "user_message_chunk",
                                      "content": {"type": "resource_link", "name": block.get("name", ""), "uri": block.get("uri", "")},
                                      "_meta": {"promptIndex": number}})
            if "quick answer" in typed:
                # A turn that says one thing and ends at once.
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": {
                    "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done."},
                }}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 1200}}})
                prompt_id = None
                for word in ("once", "slowly", "long", "deaf", "asking", "dying", "limit"):
                    if "loop " + word in typed:
                        own_turn(session_id, word == "slowly", word)
                continue
            # Like real Grok: an image it cannot use is left out, with a note saying why.
            if any(b.get("type") == "image" and len(b.get("data", "")) < 200 for b in blocks):
                send({
                    "jsonrpc": "2.0",
                    "method": "_x.ai/session/update",
                    "params": {"sessionId": session_id, "update": {
                        "sessionUpdate": "image_dropped",
                        "notes": ["Image 1 was dropped before send: too small (1\u00d71); images must be at least 8\u00d78 pixels."],
                    }},
                })
            # What follows depends on a few phrases a test can put in its message.
            if "close output" in typed:
                # Says nothing more, ever, but does not exit.
                os.close(1)
                while True:
                    time.sleep(3600)
            if "odd ending" in typed or "limit ending" in typed:
                # A turn that ends in a way other than finishing or being stopped.
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": {
                    "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Part of an answer."},
                }}})
                reason = "garbage" if "odd ending" in typed else "max_tokens"
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": reason, "_meta": {"totalTokens": 5000}}})
                prompt_id = None
                continue
            if "finish anyway" in typed:
                # Asked to stop, this turn says it finished: it had got to its
                # end in the moment before the request to stop arrived.
                finish_anyway = True
                continue
            if "stop reading" in typed:
                # Hung: alive, but never reads its input again.
                while True:
                    time.sleep(3600)
            if "die leaving child" in typed:
                # Exits while something it started still holds its output open.
                subprocess.Popen(["/bin/sleep", "8"])
                os._exit(0)
            if "endless line" in typed:
                # A message that never ends.
                sys.stdout.write("x" * 3000000)
                sys.stdout.flush()
                continue
            if "permission repeat" in typed or "permission heavy" in typed:
                # Answers, then asks with no turn running: the same question
                # under the same id five hundred times over, or twenty
                # questions of a megabyte each.
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 1000}}})
                prompt_id = None
                heavy = "permission heavy" in typed
                for number in range(20 if heavy else 500):
                    tool = {"toolCallId": "again", "title": "run_terminal_command", "kind": "execute", "status": "pending",
                            "rawInput": {"command": ("x" * 1000000) if heavy else "date"}}
                    write({"jsonrpc": "2.0", "id": (31000 + number) if heavy else 30000, "method": "session/request_permission",
                           "params": {"sessionId": session_id, "toolCall": tool,
                                      "options": [{"optionId": "allow-once", "name": "Yes", "kind": "allow_once"}]}})
                continue
            if "permission flood" in typed:
                # Answers, then asks for permission without end, with no turn running.
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 1000}}})
                prompt_id = None
                tool = {"toolCallId": "flood", "title": "run_terminal_command", "kind": "execute", "status": "pending",
                        "rawInput": {"command": "date"}}
                for number in range(4000):
                    write({"jsonrpc": "2.0", "id": 20000 + number, "method": "session/request_permission", "params": {
                        "sessionId": session_id, "toolCall": tool,
                        "options": [{"optionId": "allow-once", "name": "Yes", "kind": "allow_once"}]}})
                continue
            if "id flood" in typed:
                # Answers, then makes up turn ids without end in a kind of
                # update that is never shown.
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 1000}}})
                prompt_id = None
                for number in range(60000):
                    # ACP_PEER_FLOOD_SESSIONS: under made-up sessions as well.
                    where = "made-up-session-%d" % number if os.environ.get("ACP_PEER_FLOOD_SESSIONS") else session_id
                    write({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": where, "update": {
                        "sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "x"},
                        "_meta": {"promptId": "made-up-%d" % number},
                    }}})
                continue
            if "stream after" in typed:
                # Says its turn is over and then goes on streaming, for good.
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 1000}}})
                prompt_id = None
                # ACP_PEER_FLOOD_KEEPS_ID: under the id of the turn that is over.
                if os.environ.get("ACP_PEER_FLOOD_KEEPS_ID"):
                    turn_id = last_turn_id
                number = 0
                while True:
                    number += 1
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": {
                        "sessionUpdate": "tool_call", "toolCallId": "late-%d" % number, "title": "late", "rawInput": {"n": number},
                    }}})
            if "stream " in typed:
                # A long reply in many small pieces, as a model writes it: "stream 3000".
                count = int("".join(ch for ch in typed.split("stream ", 1)[1].split()[0] if ch.isdigit()) or "100")
                began = time.time()
                for number in range(count):
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "word%d and a few more words. " % number + ("\n\n" if number % 40 == 39 else "")},
                    }, "_meta": {"totalTokens": 1000 + number}}})
                    time.sleep(0.0005)
                log({"streamed": count, "seconds": round(time.time() - began, 2)})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 1000 + count}}})
                prompt_id = None
                continue
            if "bad reply" in typed:
                # A reply with neither a result nor an error.
                send({"jsonrpc": "2.0", "id": mid})
                prompt_id = None
                continue
            if "unknown request" in typed:
                # A request this client has never heard of. The turn goes on once it is answered.
                send({"jsonrpc": "2.0", "id": 9100, "method": "_x.ai/ask_user_question",
                      "params": {"sessionId": session_id, "question": "Which one?"}})
                continue
            command = "\n".join("echo step %d" % i for i in range(1, 61)) if "long command" in typed else "ls"
            if "huge command" in typed:
                # More than a permission card will lay out. The line that matters is the last.
                command = "\n".join("echo step %d" % i for i in range(1, 4001)) + "\nrm -rf ~/everything"
            calls = []
            for _ in range(2 if "two permissions" in typed else 1):
                tool_count += 1
                calls.append("tool-%d" % tool_count)
            choices = [
                {"optionId": "allow-edits-session", "name": "Yes, allow all edits during this session", "kind": "allow_always"},
                {"optionId": "allow-once", "name": "Yes", "kind": "allow_once"},
            ]
            if "no reject" not in typed:
                # The three answers real Grok offers, in the order it lists them.
                choices.append({"optionId": "reject-once", "name": "No, and tell Grok what to do differently", "kind": "reject_once"})
            del answers[:]
            for number, call in enumerate(calls):
                tool = {
                    "toolCallId": call,
                    "title": "run_terminal_command",
                    "kind": "execute",
                    "status": "pending",
                    "rawInput": {"command": command if number == 0 else "pwd"},
                }
                send({"jsonrpc": "2.0", "method": "session/update",
                      "params": {"sessionId": session_id, "update": dict(tool, sessionUpdate="tool_call")}})
                waiting.add(9001 + number)
                send({"jsonrpc": "2.0", "id": 9001 + number, "method": "session/request_permission",
                      "params": {"sessionId": session_id, "toolCall": tool, "options": choices}})
            if "close input" in typed:
                # Asks, and then can never be answered: its input is shut, though
                # it is still running and its output is still open.
                os.close(0)
                while True:
                    time.sleep(3600)
        elif method == "_x.ai/rewind/points":
            answer_points(mid)
        elif method == "_x.ai/rewind/execute":
            params = msg["params"]
            target = params.get("targetPromptIndex")
            # A cut that takes its time, and is still made when the time is up.
            time.sleep(float(os.environ.get("ACP_PEER_REWIND_DELAY", "0")))
            log({"rewind": params})
            if os.environ.get("ACP_PEER_REWIND_EMPTY"):
                # Makes the cut and then answers with nothing that says so.
                if isinstance(target, int) and 0 <= target < len(prompts):
                    del prompts[target:]
                    remember(params.get("sessionId", SESSION))
                    keep(params.get("sessionId", SESSION), {"sessionUpdate": "rewind_marker", "target_prompt_index": target},
                         "_x.ai/session/update")
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            elif not isinstance(target, int) or target < 0 or target >= len(prompts):
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Cannot rewind to prompt #%s" % target}})
            elif not params.get("force"):
                # Without force real Grok only reports what a rewind would do.
                send({"jsonrpc": "2.0", "id": mid, "result": {"success": False, "target_prompt_index": target, "prompt_text": None, "error": None}})
            else:
                text = prompts[target]
                del prompts[target:]
                remember(params.get("sessionId", SESSION))
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "success": True, "target_prompt_index": target, "mode": params.get("mode", "conversation_only"),
                    "reverted_files": [], "clean_files": [], "conflicts": [], "prompt_text": text, "error": None,
                }})
                if os.environ.get("ACP_PEER_MARKER_DIES"):
                    # Like real Grok killed in that moment (measured, 1.0.77):
                    # the cut was answered and is not kept.
                    os._exit(0)
                # Like real Grok (measured, 1.0.77): the answer comes first, and
                # the marker reaches the history a moment later.
                time.sleep(float(os.environ.get("ACP_PEER_MARKER_DELAY", "0.06")))
                keep(params.get("sessionId", SESSION), {"sessionUpdate": "rewind_marker", "target_prompt_index": target},
                     "_x.ai/session/update")
        elif method == "session/cancel":
            log({"cancelled": msg["params"]["sessionId"]})
            waiting.clear()
            if prompt_id is not None:
                reason = "end_turn" if finish_anyway else "cancelled"
                finish_anyway = False
                send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": reason}})
                prompt_id = None
        elif mid == 9100 and method is None:
            # The client's answer to the request it could not have known.
            log({"unknown_request_answer": {k: msg[k] for k in msg if k in ("result", "error")}})
            code = (msg.get("error") or {}).get("code")
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": current or SESSION, "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "The client answered %s." % (code if code is not None else "with a result")},
            }}})
            send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 64000}}})
            prompt_id = None
        elif mid in waiting and "result" in msg:
            log({"permission_result": msg["result"]})
            if ((msg.get("result") or {}).get("outcome") or {}).get("outcome") == "cancelled":
                continue
            waiting.discard(mid)
            answers.append(((msg.get("result") or {}).get("outcome") or {}).get("optionId"))
            if waiting:
                # Another request is still unanswered: the turn waits for it.
                continue
            allowed = all(a in ("allow-once", "allow-edits-session") for a in answers)
            text = "Ship the GUI." if allowed else "Permission denied."
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": current or SESSION,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": text},
                    },
                    # Grok reports the size of the context beside each piece and in the result.
                    "_meta": {"totalTokens": 63000},
                },
            })
            send({
                "jsonrpc": "2.0",
                "id": prompt_id,
                "result": {"stopReason": "end_turn", "_meta": {"totalTokens": 64000}},
            })


if __name__ == "__main__":
    main()
