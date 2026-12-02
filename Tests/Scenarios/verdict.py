# Says whether one scripted run passed. Called by run.sh.
import json, os, sys
log, name, script, code, killed, left = sys.argv[1:7]
rows = [json.loads(l) for l in open(log)] if os.path.exists(log) else []
steps = [l.strip() for l in open(script) if l.strip() and not l.strip().startswith("#")]
# Every step leaves a line in the log, the last one, which quits, included.
due = len(steps)
if not steps or steps[-1] != "quit":
    print("       %s does not end with quit" % name)
WORDS = ("NOT FOUND", "TIMEOUT", "unknown", "FAILED", "NO TEXT", "cannot edit", "no such", "no session", "no history file")
bad = ["%s: %s" % (r["step"][:44], str(r.get("note"))[:170]) for r in rows
       if any(w in str(r.get("note", "")) for w in WORDS)]
if killed == "1":
    bad.append("still running at its time limit")
elif code != "0":
    bad.append("the app ended with status %s" % code)
if len(rows) != due:
    bad.append("ran %d of %d steps" % (len(rows), due))
if left != "0":
    bad.append("%s agent(s) left running after the app had gone" % left)
last = rows[-1] if rows else {}
print("%-4s %-4s %2d steps | end: busy=%s status=%r prompts=%r held=%r box=%r agents=%s replaced=%s doubted=%s" % (
    "ok" if not bad else "FAIL", name, len(rows), last.get("busy"), str(last.get("status"))[:44], str(last.get("prompts"))[-16:],
    last.get("held"), str(last.get("box"))[:24], last.get("agents"), last.get("replaced"), last.get("doubted")))
for b in bad:
    print("       " + b)
sys.exit(1 if bad else 0)
