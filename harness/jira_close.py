#!/usr/bin/env python3
"""Close a done task's Jira story, and its epic once every issue under it is Done.

The host's half of it: what is pending, the prompt, running the host Claude with a timeout, and
reading its report back. The shell (`jira_close_done` in harness.sh) applies the result to the
panel. Documents are read only through okf.py.

  pending  <instance> <scope> <max_tries>   story/epic records, TSV
  prompt   <site>                           the prompt, from pending records on stdin
  exec     <secs> <cwd> -- <argv...>        stdin in, stdout out; 124 on timeout, 127 not found
  parse    <pending-file>                   issue/epic records (or one run-failed), from the
                                            host Claude's --output-format json stdout on stdin
  projects <instance> <epic>                <project.md>, all-terminal 0|1, epic tries
  others   <prefix> <secs> <cwd> -- <argv>  the MCP servers to leave out of the run, read from
                                            the CLI's start-up (init) line before any model
                                            call; 3 when the connector <prefix> is not there
"""

import json
import os
import re
import subprocess
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import okf  # noqa: E402

KEY = re.compile(r"^[A-Z][A-Z0-9]+-[0-9]+$")
ISSUE_RESULTS = ("closed", "already", "failed")
EPIC_RESULTS = ("closed", "already", "open", "failed")


def _key(value) -> str:
    return value.strip() if isinstance(value, str) and KEY.match(value.strip()) else ""


def _tries(value) -> int:
    try:
        return int(str(value).strip())
    except (TypeError, ValueError):
        return 0


def _clean(text) -> str:
    return re.sub(r"[\t\r\n]+", " ", str(text or "")).strip()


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


def pending(instance: str, scope: str, max_tries: int) -> list[str]:
    out = []
    for path in _docs(os.path.join(instance, scope)):
        fields = okf.read(path).fields
        if fields.get("type") != "Task" or fields.get("x-workflow") != "done":
            continue
        key = _key(fields.get("jira"))
        tries = _tries(fields.get("jira_close_tries"))
        if not key or fields.get("jira_closed") or tries >= max_tries:
            continue
        project = _project_of(path)
        epic = _key(okf.get(project, "jira_epic")) if project else ""
        out.append("\t".join(["story", os.path.relpath(path, instance), key, epic, str(tries)]))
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
    return out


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
- For each story: read its transitions first, and take the one whose target status category is
  Done. A story already in the Done category is "already". If there is no such transition, it
  is "failed", with the reason.
- For each epic: search with JQL for issues under it (`parent = <epic>`) whose status category
  is not Done. If there are none, close the epic the same way as a story. If there are some, do
  not touch it: it is "open", and list those keys.
- Only transitions. You must never create, edit, comment on, assign or delete anything.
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


def others(prefix: str, secs: int, cwd: str, argv: list[str]) -> tuple[int, str]:
    """Every MCP server but the connector, from the CLI's init line. Haiku cannot defer tool
    schemas, so each server left in costs its whole tool list on every turn: with all of yours
    loaded a run cost $0.31, with only the connector $0.003. The CLI is stopped at its init line,
    before it asks a model anything."""
    try:
        proc = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
    except FileNotFoundError:
        return 127, ""
    timer = threading.Timer(secs, proc.kill)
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
        proc.kill()
        proc.wait()
    if tools is None:
        return 124, ""
    servers = sorted({t.split("__")[1] for t in tools if t.startswith("mcp__") and t.count("__") >= 2})
    if prefix not in servers:
        return 3, ""
    return 0, ",".join(f"mcp__{s}" for s in servers if s != prefix)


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
    for epic in epics:
        entry = epic_entries.get(epic)
        result = entry.get("result") if entry else "failed"
        if result not in EPIC_RESULTS:
            result = "failed"
        still_open = entry.get("open") if entry and result == "open" else []
        keys = [k for k in still_open if _key(k)] if isinstance(still_open, list) else []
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
        terminal = all(s in ("done", "cancelled") for s in states)
        out.append(f"{os.path.relpath(project, instance)}\t{int(terminal)}\t{_tries(fields.get('jira_epic_tries'))}")
    return out


def main(argv: list[str]) -> int:
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "pending" and len(argv) == 5:
        lines = pending(argv[2], argv[3], int(argv[4]))
    elif cmd == "prompt" and len(argv) == 3:
        sys.stdout.write(prompt(argv[2], sys.stdin))
        return 0
    elif cmd == "exec" and len(argv) > 5 and argv[4] == "--":
        return run(int(argv[2]), argv[3], argv[5:])
    elif cmd == "parse" and len(argv) == 3:
        with open(argv[2], encoding="utf-8") as fh:
            lines = parse(fh.readlines(), sys.stdin.read())
    elif cmd == "others" and len(argv) > 6 and argv[5] == "--":
        code, servers = others(argv[2], int(argv[3]), argv[4], argv[6:])
        if servers:
            print(servers)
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
