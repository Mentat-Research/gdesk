import json, os, sys, urllib.parse, shutil
root = sys.argv[1]; mode = sys.argv[2] if len(sys.argv) > 2 else "dark"
# A scenario may have left a folder that cannot be entered.
for folder, inside, _ in os.walk(root):
    for name in inside:
        try: os.chmod(os.path.join(folder, name), 0o755)
        except OSError: pass
shutil.rmtree(root, ignore_errors=True); os.makedirs(root + "/grok-desk")
def session(cwd, sid, title, updated, updates=None, **extra):
    d = f"{root}/sessions/{urllib.parse.quote(cwd, safe='-._~')}/{sid}"; os.makedirs(d)
    summary = {"info": {"id": sid, "cwd": cwd}, "generated_title": title, "updated_at": updated, "num_messages": 6, "num_chat_messages": 6, "current_model_id": "grok-4.7", "reasoning_effort": "xhigh"}
    summary.update(extra)
    json.dump(summary, open(d + "/summary.json", "w"))
    with open(d + "/updates.jsonl", "w") as f:
        for u in updates or []: f.write(json.dumps(u) + "\n")
def text(kind, t): return {"sessionUpdate": kind, "content": {"type": "text", "text": t}}
DEMO = os.path.join(os.path.dirname(os.path.abspath(root)), "demo")
A = DEMO + "/Projects/atlas-api"
def tool(i, title, raw, status=None, content=None):
    b = {"sessionUpdate": "tool_call_update", "toolCallId": f"t{i}", "kind": "edit"}
    if status: b["status"] = status
    if content: b["content"] = [{"type": "content", "content": {"type": "text", "text": content}}]
    return [{"sessionUpdate": "tool_call", "toolCallId": f"t{i}", "title": title, "rawInput": raw}, b]
M = DEMO + "/Projects/atlas-api/gateway/middleware.py"
steps = tool(1, "search_replace", {"file_path": M, "old_string": "class AuthMiddleware:\n    pass", "new_string": "class RateLimiter:\n    limit = 100\n\nclass AuthMiddleware:\n    pass"}, "completed") \
      + tool(2, "write", {"file_path": DEMO + "/Projects/atlas-api/tests/test_limit.py", "content": "def test_limit():\n    assert True\n"}, "failed", "User rejected the execution for tool `write`") \
      + tool(3, "write", {"file_path": DEMO + "/Projects/atlas-api/NOTES.md", "content": "later\n"})
rich = [text("user_message_chunk", "Add rate limiting to the gateway.")] + steps + [text("agent_message_chunk", "## Rate limiting is in\n\nThe gateway now enforces **100 requests per minute** per API key.\n\n- `gateway/middleware.py` gains a `RateLimiter`.\n- Tests cover the limit.")]
session(A, "s-rich", "Add rate limiting to the gateway", "2026-11-12T10:00:00Z", rich)
session(A, "s-2", "Fix the flaky checkout test", "2026-11-11T10:00:00Z", current_model_id="grok-4.6", reasoning_effort="low")
session(A, "s-3", "Upgrade the service to Swift 6", "2026-11-10T10:00:00Z")
# What Grok writes for its own helpers, and a session that never got a message
for i in range(5): session(A, f"h-{i}", "Adversarial verifier refute objective", f"2026-11-12T11:0{i}:00Z", session_kind="subagent", agent_name="general-purpose")
session(A, "h-r1", "Adversarial verifier refute objective", "2026-11-12T11:10:00Z", session_kind="subagent_resume", parent_session_id="h-0")
session(A, "h-r2", "Adversarial verifier refute objective", "2026-11-12T11:11:00Z", session_kind="subagent_resume", parent_session_id="h-r1")
session(A, "h-f", "Goal plan writer contract", "2026-11-12T11:12:00Z", session_kind="subagent_fork", parent_session_id="s-rich")
session(A, "empty-1", "", "2026-11-12T11:13:00Z", num_messages=0, num_chat_messages=0)
session(DEMO + "/.grok/worktrees/atlas-api/2026-10-29-0c4d7e1f", "s-wt", "Try the Redis limiter in a worktree", "2026-11-09T10:00:00Z", session_kind="worktree", source_workspace_dir=A)
session(DEMO + "/Projects/landing-site", "s-4", "Redesign the pricing page", "2026-11-09T10:00:00Z")
session(DEMO + "/Projects/landing-site", "s-5", "Lighthouse audit and image compression", "2026-11-08T10:00:00Z")
json.dump({"openSessionIDs": ["s-rich"], "pinnedDirectories": [], "sessionOrder": {}}, open(root + "/grok-desk/open-set.json", "w"))
json.dump({"collapsedProjects": [], "colorMode": mode, "fontSize": 15, "sidebarHidden": False, "sidebarWidth": 264}, open(root + "/grok-desk/preferences.json", "w"))

for d in (A, DEMO + "/.grok/worktrees/atlas-api/2026-10-29-0c4d7e1f", DEMO + "/Projects/landing-site"): os.makedirs(d, exist_ok=True)
session(DEMO + "/Projects/old-prototype", "s-old", "Sketch the onboarding flow", "2026-11-01T10:00:00Z", [text("user_message_chunk", "Sketch the onboarding flow."), text("agent_message_chunk", "Here is a first sketch.")])

long = []
for i in range(1, 41):
    long.append(dict(text("user_message_chunk", "Question %d about the release plan, with enough words to fill a line or two of the window." % i), _meta={"promptIndex": i - 1}))
    long.append({"sessionUpdate": "turn_completed"} if False else text("agent_message_chunk", "Answer %d. " % i + "The plan holds. " * 12))
    long.append({"sessionUpdate": "turn_completed"})
session(DEMO + "/Projects/landing-site", "s-long", "A long talk about the release plan", "2026-11-07T10:00:00Z", long)

huge = []
for i in range(1, 601):
    huge.append(dict(text("user_message_chunk", "Question %d about the migration, with a sentence or two of detail to make it a real message." % i), _meta={"promptIndex": i - 1}))
    huge.append(text("agent_message_chunk", "Answer %d.\n\n" % i + "- one point about it\n- another point with `code`\n\n" + "A paragraph of explanation that goes on for a while. " * 6))
    huge.append({"sessionUpdate": "turn_completed"})
session(DEMO + "/Projects/landing-site", "s-huge", "A very long migration session", "2026-11-06T10:00:00Z", huge)

# A few files in a project, for "@" mentions.
for name in ("README.md", "release-notes.md", "pricing.html"):
    open(DEMO + "/Projects/landing-site/" + name, "w").write("demo\n")
