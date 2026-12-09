#!/usr/bin/env python3
"""Close a done task's Jira story, and its epic once every issue under it is Done.

The host's half of it: what is pending, the prompt, running the host Claude with a timeout, and
reading its report back. The shell (`jira_close_done` in harness.sh) applies the result to the
panel. Documents are read only through okf.py.

  pending  <instance> <scope> <max_tries> [<batch>]
                                            story/epic records, TSV; at most <batch> stories
  prompt   <site>                           the prompt, from pending records on stdin
  exec     <secs> <cwd> -- <argv...>        stdin in, stdout out; 124 on timeout, 127 not found
  parse    <pending-file>                   issue/epic records (or one run-failed), from the
                                            host Claude's --output-format json stdout on stdin
  projects <instance> <epic>                <project.md>, all-terminal 0|1, epic tries
  others   <prefix> <tools> <secs> <cwd> -- <argv>
                                            every MCP server, and every connector tool but
                                            <tools>, to leave out of the run, read from the
                                            CLI's start-up (init) line; 3 when the connector
                                            does not offer all of <tools> (missing, or only
                                            offering to sign in)
  settings <prefix> <pending-file>          the run's --settings: a PreToolUse hook running
                                            `guard` on every transition
  guard    <pending-file>                   PreToolUse hook: exit 2 (refused) for a transition
                                            of a key outside the batch, or one that writes any
                                            field but Resolution Done; 0 otherwise
"""

import json
import os
import re
import shlex
import signal
import subprocess
import tempfile
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import okf  # noqa: E402

KEY = re.compile(r"^[A-Z][A-Z0-9]+-[0-9]+$")
ISSUE_RESULTS = ("closed", "already", "failed")
EPIC_RESULTS = ("closed", "already", "open", "failed")


def _key(value) -> str:
    return value.strip() if isinstance(value, str) and KEY.match(value.strip()) else ""


BROWSE = re.compile(r"/browse/([A-Za-z][A-Za-z0-9]+-[0-9]+)(?:[/?#]|$)")


def _task_key(value) -> str:
    """A task's `jira:` as one key: a bare key in any case, or a Jira /browse/ link."""
    text = value.strip() if isinstance(value, str) else ""
    if KEY.match(text.upper()):
        return text.upper()
    found = BROWSE.findall(text)
    return found[0].upper() if len(found) == 1 else ""


def _tries(value) -> int:
    try:
        return int(str(value).strip())
    except (TypeError, ValueError):
        return 0


def _clean(text) -> str:
    """Model text bound for a task's notes, which role boxes read: no control characters, short."""
    return re.sub(r"[\x00-\x1f\x7f]+", " ", str(text or "")).strip()[:200]


def _docs(root: str):
    """Every markdown document under root (a file or a directory), sorted."""
    if os.path.isfile(root):
        yield root
        return
    found = []
    for base, _, files in os.walk(root):
        found += [os.path.join(base, f) for f in files if f.endswith(".md")]
    yield from sorted(found)


def _project_of(task: str) -> str:
    """project.md beside the `tasks/` directory holding the task, or ''."""
    tasks = os.path.dirname(task)
    if os.path.basename(tasks) != "tasks":
        return ""
    project = os.path.join(os.path.dirname(tasks), "project.md")
    return project if os.path.isfile(project) else ""


def _projects(instance: str):
    yield from (p for p in _docs(os.path.join(instance, "projects")) if os.path.basename(p) == "project.md")


def pending(instance: str, scope: str, max_tries: int, batch: int = 8) -> list[str]:
    """At most `batch` stories a pass: a run that times out loses its whole report."""
    out, skips = [], []
    for path in _docs(os.path.join(instance, scope)):
        fields = okf.read(path).fields
        if fields.get("type") != "Task" or fields.get("x-workflow") != "done":
            continue
        key = _task_key(fields.get("jira"))
        tries = _tries(fields.get("jira_close_tries"))
        raw = _clean(fields.get("jira"))
        if not key and raw and str(fields.get("jira_close_skipped") or "") != raw:
            # Said once, in the task's notes; said again only if the value changes.
            skips.append(f"skip\t{os.path.relpath(path, instance)}\t{raw}")
        if not key or fields.get("jira_closed") or tries >= max_tries:
            continue
        project = _project_of(path)
        epic = _key(okf.get(project, "jira_epic")) if project else ""
        out.append("\t".join(["story", os.path.relpath(path, instance), key, epic, str(tries)]))
        if len(out) >= batch:
            break
    root = os.path.join(instance, scope)
    in_scope = [_project_of(root)] if os.path.isfile(root) else \
        [p for p in _docs(root) if os.path.basename(p) == "project.md"]
    epics = {}
    for project in filter(None, in_scope):
        fields = okf.read(project).fields
        epic, tries = _key(fields.get("jira_epic")), _tries(fields.get("jira_epic_tries"))
        if epic and not fields.get("jira_epic_closed") and 0 < tries < max_tries:
            epics[epic] = max(tries, epics.get(epic, 0))
    out += [f"epic\t{epic}\t{tries}" for epic, tries in sorted(epics.items())]
    return out + skips


def _read_pending(lines) -> tuple[list, list]:
    stories, epics = [], []
    for line in lines:
        parts = line.rstrip("\n").split("\t")
        if parts[0] == "story" and len(parts) == 5:
            stories.append(parts)
            if parts[3] and parts[3] not in epics:
                epics.append(parts[3])
        elif parts[0] == "epic" and len(parts) == 3 and parts[1] not in epics:
            epics.append(parts[1])
    return stories, epics


def prompt(site: str, lines) -> str:
    stories, epics = _read_pending(lines)
    story_list = "\n".join(f"- {s[2]}" for s in stories) or "- (none)"
    epic_list = "\n".join(f"- {e}" for e in epics) or "- (none)"
    return f"""You close finished work in Jira, on the site {site} (use it as the cloudId).

Stories whose work is finished — move each to Done:
{story_list}

Epics to check:
{epic_list}

Rules:
- Act only on the keys listed above: transition only the keys listed, never any other issue,
  not even one you find under an epic.
- Stories first. For each story: read its transitions first. Take the transition to a status
  named "Done". If there is none, take a transition into the Done category only when there is
  exactly one, and never one that means the work was dropped: Won't Do, Rejected, Cancelled,
  Duplicate, Invalid, Declined. Otherwise the story is "failed", and the reason lists the
  transitions you saw. A story already in the Done category is "already".
- Epics only after every story is finished. For each epic: search with JQL for issues under it
  (`parent = <epic>`) whose status category is not Done, asking only for the status field. If
  there are none, close the epic the same way as a story. If there are some, do not touch it:
  it is "open", and list those keys.
- Only transitions. Never pass update with a transition. Pass fields only when the transition
  requires a Resolution, and then exactly {{"resolution": {{"name": "Done"}}}}.
  You must never create, edit, comment on, assign or delete anything.
- Do not ask questions; nobody will answer.

End your answer with one fenced json block, exactly this shape:

```json
{{"issues": [{{"key": "DPT-1", "result": "closed|already|failed", "reason": ""}}],
 "epics": [{{"key": "DPT-10", "result": "closed|already|open|failed", "open": []}}]}}
```
"""


def run(secs: int, cwd: str, argv: list[str]) -> int:
    try:
        proc = subprocess.run(argv, cwd=cwd, stdin=sys.stdin, capture_output=True, timeout=secs)
    except FileNotFoundError:
        return 127
    except subprocess.TimeoutExpired:
        return 124
    sys.stdout.buffer.write(proc.stdout)
    return proc.returncode


def others(prefix: str, required: list[str], secs: int, cwd: str, argv: list[str]) -> tuple[int, str]:
    """Every MCP server but the connector, from the CLI's init line. Haiku cannot defer tool
    schemas, so each server left in costs its whole tool list on every turn: with all of yours
    loaded a run cost $0.31, with only the connector $0.003. The CLI is stopped at its init line,
    before it asks a model anything."""
    err = tempfile.TemporaryFile(mode="w+")
    try:
        # Its own process group, so what the CLI starts (stdio MCP servers) ends with it.
        proc = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=err, text=True, start_new_session=True)
    except FileNotFoundError:
        return 127, ""
    timed_out = []
    timer = threading.Timer(secs, lambda: (timed_out.append(True), _stop(proc, 0)))
    timer.start()
    tools = None
    try:
        proc.stdin.write("Reply with ok.\n")
        proc.stdin.close()
        for line in proc.stdout:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict) and event.get("type") == "system" and event.get("subtype") == "init":
                tools = [t for t in event.get("tools") or [] if isinstance(t, str)]
                break
    except OSError:
        pass
    finally:
        timer.cancel()
        # Ended the way a terminal ends it: SIGTERM first, so its end-of-session hooks run.
        _stop(proc, 3)
    if tools is None:
        if not timed_out:
            err.seek(0)
            last = [line for line in err.read().splitlines() if line.strip()]
            sys.stderr.write(_clean(last[-1] if last else f"exit {proc.returncode}") + "\n")
            return 125, ""  # it stopped before it started: not logged in, a bad flag
        return 124, ""
    mcp = [t for t in tools if t.startswith("mcp__") and t.count("__") >= 2]
    own = {t.split("__", 2)[2] for t in mcp if t.split("__")[1] == prefix}
    if not set(required) <= own:
        return 3, ""  # no connector, or one that only offers to sign in again
    servers = sorted({t.split("__")[1] for t in mcp} - {prefix})
    # Denied outright, not just left unallowed: a deny rule holds even if your settings ever
    # allow a connector write.
    unused = sorted(own - set(required))
    return 0, ",".join([f"mcp__{s}" for s in servers] + [f"mcp__{prefix}__{t}" for t in unused])


def _stop(proc, grace: float) -> None:
    """SIGTERM to the CLI's whole group, SIGKILL whatever is left after `grace` seconds."""
    for sig, wait in ((signal.SIGTERM, grace), (signal.SIGKILL, None)):
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            proc.wait(timeout=wait)
            if sig == signal.SIGTERM:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)  # what it started and left behind
                except (ProcessLookupError, PermissionError):
                    pass
            return
        except subprocess.TimeoutExpired:
            continue


def _batch_keys(pending_lines) -> set:
    stories, epics = _read_pending(pending_lines)
    return {s[2] for s in stories} | set(epics)


# A Done-category transition can require a Resolution (DPT's "Closed" does): that one value is
# the only field a transition here may carry.
RESOLUTION_DONE = {"resolution": {"name": "Done"}}


def guard(pending_lines, event: str) -> tuple[int, str]:
    """The PreToolUse hook on transitions: prompt wording is not enforcement."""
    try:
        tool_input = json.loads(event)["tool_input"]
        key = tool_input.get("issueIdOrKey")
    except (ValueError, KeyError, TypeError, AttributeError):
        return 2, "refused: the hook could not read this call"
    if key not in _batch_keys(pending_lines):
        return 2, f"refused: {key!r} is not one of the issues this run was given"
    fields = tool_input.get("fields")
    if tool_input.get("update") or (fields and fields != RESOLUTION_DONE):
        return 2, "refused: a transition here moves the status only; the one field it may set is Resolution Done"
    return 0, ""


def settings(prefix: str, pending_file: str) -> str:
    command = " ".join(shlex.quote(a) for a in ("python3", os.path.abspath(__file__), "guard", pending_file))
    hook = {"matcher": f"mcp__{prefix}__transitionJiraIssue", "hooks": [{"type": "command", "command": command}]}
    return json.dumps({"hooks": {"PreToolUse": [hook]}})


def _report(stdout: str):
    try:
        result = json.loads(stdout).get("result")
    except (ValueError, AttributeError):
        return None, "the host Claude did not print JSON"
    blocks = re.findall(r"```json\s*\n(.*?)```", result or "", re.S)
    if not blocks:
        return None, "no json block in the host Claude's answer"
    try:
        report = json.loads(blocks[-1])
    except ValueError:
        return None, "the json block does not parse"
    if not isinstance(report, dict):
        return None, "the json block is not an object"
    return report, ""


def _by_key(entries) -> dict:
    return {e["key"]: e for e in entries if isinstance(e, dict) and isinstance(e.get("key"), str)} \
        if isinstance(entries, list) else {}


def parse(pending_lines, stdout: str) -> list[str]:
    stories, epics = _read_pending(pending_lines)
    report, why = _report(stdout)
    if report is None:
        return [f"run-failed\t{why}"]
    issues, epic_entries = _by_key(report.get("issues")), _by_key(report.get("epics"))
    out = []
    for _, doc, key, _, _ in stories:
        entry = issues.get(key)
        if entry is None:
            out.append(f"issue\t{doc}\t{key}\tfailed\tnot in the report")
            continue
        result = entry.get("result")
        if result not in ISSUE_RESULTS:
            out.append(f"issue\t{doc}\t{key}\tfailed\tunknown result {_clean(result)!r}")
            continue
        out.append(f"issue\t{doc}\t{key}\t{result}\t{_clean(entry.get('reason')) if result == 'failed' else ''}")
    # A story closed in this run can still show as open under its epic (parallel calls, a search
    # index that lags the transition): an epic held open by nothing else is checked next pass.
    just_closed = {k for k, e in issues.items() if e.get("result") in ("closed", "already")}
    for epic in epics:
        entry = epic_entries.get(epic)
        result = entry.get("result") if entry else "failed"
        if result not in EPIC_RESULTS:
            result = "failed"
        still_open = entry.get("open") if entry and result == "open" else []
        keys = [k for k in still_open if _key(k)] if isinstance(still_open, list) else []
        if result == "open":
            keys = [k for k in keys if k not in just_closed]
            if not keys:
                result = "failed"
        out.append(f"epic\t{epic}\t{result}\t{','.join(keys)}")
    return out


def projects(instance: str, epic: str) -> list[str]:
    out = []
    for project in _projects(instance):
        fields = okf.read(project).fields
        if _key(fields.get("jira_epic")) != epic:
            continue
        tasks = os.path.join(os.path.dirname(project), "tasks")
        states = [okf.get(t, "x-workflow") for t in _docs(tasks)] if os.path.isdir(tasks) else []
        terminal = bool(states) and all(s in ("done", "cancelled") for s in states)
        out.append(f"{os.path.relpath(project, instance)}\t{int(terminal)}\t{_tries(fields.get('jira_epic_tries'))}")
    return out


def main(argv: list[str]) -> int:
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "pending" and len(argv) in (5, 6):
        lines = pending(argv[2], argv[3], int(argv[4]), int(argv[5]) if len(argv) == 6 else 8)
    elif cmd == "prompt" and len(argv) == 3:
        sys.stdout.write(prompt(argv[2], sys.stdin))
        return 0
    elif cmd == "exec" and len(argv) > 5 and argv[4] == "--":
        return run(int(argv[2]), argv[3], argv[5:])
    elif cmd == "parse" and len(argv) == 3:
        with open(argv[2], encoding="utf-8") as fh:
            lines = parse(fh.readlines(), sys.stdin.read())
    elif cmd == "others" and len(argv) > 7 and argv[6] == "--":
        code, servers = others(argv[2], argv[3].split(), int(argv[4]), argv[5], argv[7:])
        if servers:
            print(servers)
        return code
    elif cmd == "settings" and len(argv) == 4:
        print(settings(argv[2], argv[3]))
        return 0
    elif cmd == "guard" and len(argv) == 3:
        with open(argv[2], encoding="utf-8") as fh:
            code, why = guard(fh.readlines(), sys.stdin.read())
        if why:
            sys.stderr.write(why + "\n")
        return code
    elif cmd == "projects" and len(argv) == 4:
        lines = projects(argv[2], argv[3])
    else:
        sys.stderr.write(__doc__)
        return 2
    for line in lines:
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
