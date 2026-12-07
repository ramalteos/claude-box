#!/usr/bin/env python3
"""The one reader and writer of panel frontmatter, OKF v0.3.

Panels used to be read by three hand-written parsers (awk in the harness, a regex parser in the
dashboard server, ad hoc Python) that disagreed: a YAML block list the harness read was invisible
to the dashboard. Everything now goes through this module. Standard library only, so claude-box
keeps having no dependencies.

It reads the YAML 1.2 subset panels use: a top-level block mapping; plain, single- and
double-quoted scalars; flow sequences (also across lines); block sequences; flow mappings, as
values and as list items; one level of nested block mapping; `#` comments. A value outside the
subset is a Finding naming the file, line and key, and its best-effort raw text is still
returned: never a silent empty value.

Writes replace only the lines of the key being changed (OKF §4: do not re-serialize values you
did not change). CLI: get | list | set | set-workflow | fix | check, see main().
"""

from __future__ import annotations

import os
import re
import shutil
import sys
from dataclasses import dataclass, field

BUNDLE_EXCLUDE = ("_wt", "CLAUDE.md", "SCHEMA.md", "DASHBOARD.md")
RESERVED = ("index.md", "log.md")

_KEY = re.compile(r"^([A-Za-z_][A-Za-z0-9_.-]*):(?:[ \t]+(.*)|[ \t]*)$")
_NESTED_KEY = re.compile(r"^([ \t]+)([A-Za-z_][A-Za-z0-9_.-]*):(?:[ \t]+(.*)|[ \t]*)$")
_ITEM = re.compile(r"^([ \t]*)-(?:[ \t]+(.*)|[ \t]*)$")
# A plain scalar may not start with a YAML indicator, nor contain ": " or " #".
_BAD_START = tuple("[]{},#&*!|>'\"%@`")
_NEEDS_QUOTE = re.compile(r"(^[\s\-?:,\[\]{}#&*!|>'\"%@`])|(: )|( #)|(\s$)|^$")
_NUMBERISH = re.compile(r"^(?:[-+]?\d[\d_.eE+-]*|true|false|yes|no|on|off|null|~)$", re.IGNORECASE)


@dataclass
class Finding:
    path: str
    line: int
    key: str
    message: str

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: {self.key}: {self.message}"


@dataclass
class Doc:
    fields: dict = field(default_factory=dict)
    body: str = ""
    findings: list = field(default_factory=list)
    has_frontmatter: bool = False
    # Line spans of each top-level key inside the file, 0-based [start, end), for writes.
    spans: dict = field(default_factory=dict)
    close_line: int = -1  # index of the closing "---" line, -1 without frontmatter
    # Lines whose value is a fixable plain scalar: line index -> (key, raw value, prefix).
    fixable: dict = field(default_factory=dict)


# --- scalars -----------------------------------------------------------------------------


def states(text: str, flow: bool = False) -> tuple[list, str | None]:
    """Per character of `text`: "o" outside quotes, "q" inside a quoted scalar (its quotes
    included), "c" inside a comment; and the quote still open at the end, or None. A quote opens
    only where a scalar starts: at the start, or in a flow collection after `[`, `{`, `,` or `: `.
    So the apostrophe in `doesn't` is text, not a quote that swallows every key after it.
    `\\x` inside "..." and `''` inside '...' are escapes. A comment is `#` at the start or after
    whitespace, outside quotes, to the end of the line."""
    out = []
    quote, start, i, n = None, True, 0, len(text)
    while i < n:
        ch = text[i]
        if quote:
            out.append("q")
            if quote == '"' and ch == "\\" and i + 1 < n:
                out.append("q")
                i += 2
                continue
            if ch == quote:
                if quote == "'" and i + 1 < n and text[i + 1] == "'":
                    out.append("q")
                    i += 2
                    continue
                quote = None
            i += 1
            continue
        if ch == "#" and (i == 0 or text[i - 1] in " \t\n"):
            while i < n and text[i] != "\n":
                out.append("c")
                i += 1
            continue
        out.append("o")
        if ch in " \t\n":
            pass
        elif start and ch in "\"'":
            quote, start = ch, False
            out[-1] = "q"
        else:
            start = flow and (ch in "[{," or (ch == ":" and (i + 1 == n or text[i + 1] in " \t\n")))
        i += 1
    return out, quote


def _scan(text: str, flow: bool = False) -> tuple[str, list, str | None]:
    """(the text with comments removed, an "outside quotes" flag per character of it, the quote
    still open at the end or None). See states()."""
    marks, quote = states(text, flow)
    clean = "".join(ch for ch, st in zip(text, marks) if st != "c")
    return clean, [st == "o" for st in marks if st != "c"], quote


def _strip_comment(text: str) -> str:
    """Drop a trailing ` # comment` that sits outside quotes."""
    return _scan(text)[0].rstrip()


# ` #` followed by text, as in "stacked on PR #3085": YAML reads it as a comment and silently cuts
# the value there. Panels never mean that, so the whole value is kept and reported for quoting.
_HASH_REF = re.compile(r"[ \t]#\S")
_BLOCK = re.compile(r"^[|>][0-9]?[+-]?[0-9]?$")


def _comment_of(raw: str) -> str:
    """The trailing comment of a plain scalar (kept when fix() quotes the value), or ''."""
    text = raw.strip()
    if text[:1] in "\"'" or _HASH_REF.search(text):
        return ""
    return text[len(_strip_comment(text)):].strip()


def _unquote(text: str) -> str | None:
    """The value of a quoted scalar, or None when `text` is not one complete quoted scalar."""
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        inner, out, i = text[1:-1], [], 0
        while i < len(inner):
            ch = inner[i]
            if ch == "\\" and i + 1 < len(inner):
                nxt = inner[i + 1]
                out.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\", "/": "/"}.get(nxt, "\\" + nxt))
                i += 2
                continue
            if ch == '"':
                return None  # an unescaped quote inside: not one scalar
            out.append(ch)
            i += 1
        return "".join(out)
    if len(text) >= 2 and text[0] == "'" and text[-1] == "'":
        inner = text[1:-1]
        if re.search(r"(?<!')'(?!')", inner.replace("''", "")):
            return None
        return inner.replace("''", "'")
    return None


def _scalar(raw: str) -> tuple[str, str | None]:
    """(value, problem). Problem is None for a valid scalar of the subset."""
    whole = raw.strip()
    if whole[:1] not in "\"'" and _HASH_REF.search(whole):
        return whole, "' #' would start a YAML comment and cut the value; quote it"
    text = _strip_comment(whole)
    if not text:
        return "", None
    if text[0] in "\"'":
        value = _unquote(text)
        if value is None:
            return text, "unbalanced quotes"
        return value, None
    if _BLOCK.match(text):
        return text, "a block scalar here is outside the subset"
    if text.startswith(_BAD_START):
        return text, "a plain value may not start with " + repr(text[0]) + "; quote it"
    if ": " in text or text.endswith(":"):
        return text, "a plain value may not contain ': '; quote it"
    return text, None


def _split_flow(inner: str) -> list[str]:
    """Split flow-collection content on commas outside quotes and nested brackets."""
    clean, mask, _ = _scan(inner, flow=True)
    parts, cur, depth = [], [], 0
    for ch, outside in zip(clean, mask):
        if outside:
            if ch in "[{":
                depth += 1
            elif ch in "]}":
                depth -= 1
            elif ch == "," and depth == 0:
                parts.append("".join(cur))
                cur = []
                continue
        cur.append(ch)
    parts.append("".join(cur))
    return [p.strip() for p in parts if p.strip()]


def _flow_map(text: str) -> tuple[dict, str | None]:
    inner = text.strip()[1:-1]
    out, problem = {}, None
    for part in _split_flow(inner):
        k, sep, v = part.partition(":")
        if not sep:
            problem = problem or f"flow mapping entry without ':': {part!r}"
            continue
        value, p = _flow_scalar(v)
        out[k.strip()] = value
        problem = problem or p
    return out, problem


def _flow_scalar(raw: str) -> tuple[str, str | None]:
    """A scalar inside a flow collection: plain values may contain ':' but not ': ' or ','."""
    text = raw.strip()
    if not text:
        return "", None
    if text[0] in "\"'":
        value = _unquote(text)
        return (text, "unbalanced quotes") if value is None else (value, None)
    return text, None


def _flow_value(text: str):
    """Parse a complete flow sequence or mapping. Returns (value, problem)."""
    text = text.strip()
    if text.startswith("{"):
        return _flow_map(text)
    inner = text[1:-1]
    items, problem = [], None
    for part in _split_flow(inner):
        if part.startswith("{"):
            value, p = _flow_map(part)
        else:
            value, p = _flow_scalar(part)
        items.append(value)
        problem = problem or p
    return items, problem


def _balanced(text: str) -> bool:
    clean, mask, quote = _scan(text, flow=True)
    depth = 0
    for ch, outside in zip(clean, mask):
        if outside and ch in "[{":
            depth += 1
        elif outside and ch in "]}":
            depth -= 1
    return depth <= 0 and quote is None


# --- parsing ----------------------------------------------------------------------------


def parse(text: str, path: str = "") -> Doc:
    doc = Doc()
    lines = text.split("\n")
    if not lines or lines[0].rstrip() != "---":
        doc.body = text
        return doc
    close = next((i for i in range(1, len(lines)) if lines[i].rstrip() == "---"), -1)
    if close < 0:
        doc.findings.append(Finding(path, 1, "", "frontmatter has no closing '---' line"))
        doc.body = text
        return doc
    doc.has_frontmatter = True
    doc.close_line = close
    doc.body = "\n".join(lines[close + 1:])

    def find(i: int, key: str, message: str) -> None:
        doc.findings.append(Finding(path, i + 1, key, message))

    i = 1
    while i < close:
        line = lines[i]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        m = _KEY.match(line)
        if not m:
            find(i, "", "not a 'key: value' line")
            i += 1
            continue
        key, rest = m.group(1), (m.group(2) or "")
        start = i
        if key in doc.fields:
            find(i, key, "duplicate key")
        value_text = _strip_comment(rest)
        if value_text.startswith("[") or value_text.startswith("{"):
            buf, j = rest, i
            while not _balanced(buf) and j + 1 < close:
                j += 1
                buf += "\n" + lines[j]
            if not _balanced(buf):
                find(i, key, "unclosed flow collection")
            value, problem = _flow_value(_scan(buf, flow=True)[0].replace("\n", " ").strip())
            if problem:
                find(i, key, problem)
            doc.fields[key] = value
            i = j + 1
        elif _BLOCK.match(value_text):
            doc.fields[key], i = _block_scalar(lines, i, close, value_text)
        elif value_text:
            value, problem = _scalar(rest)
            if problem:
                find(i, key, problem)
                if problem.endswith("quote it"):
                    doc.fixable[i] = (key, value, line[: line.index(":") + 1] + " ", _comment_of(rest))
            doc.fields[key] = value
            i += 1
        else:
            # A block sequence or a nested mapping in the indented lines below, or empty.
            j = i + 1
            items, nested, kind = [], {}, None
            while j < close:
                nxt = lines[j]
                if not nxt.strip() or nxt.strip().startswith("#"):
                    j += 1
                    continue
                im = _ITEM.match(nxt)
                nm = _NESTED_KEY.match(nxt)
                if im and (kind in (None, "seq")) and (im.group(1) or kind == "seq" or True):
                    if not im.group(1) and _KEY.match(nxt):
                        break
                    kind = "seq"
                    item = im.group(2) or ""
                    if item.startswith("{"):
                        value, problem = _flow_map(_strip_comment(item))
                    elif re.match(r"^[A-Za-z_][\w.-]*:\s", item):
                        value, problem = item, "a block mapping inside a list item is outside the subset"
                    else:
                        value, problem = _scalar(item)
                        if problem and problem.endswith("quote it"):
                            doc.fixable[j] = (key, value, nxt[: len(nxt) - len(nxt.lstrip())] + "- ",
                                              _comment_of(item))
                    if problem:
                        find(j, key, problem)
                    items.append(value)
                    j += 1
                elif nm and kind in (None, "map"):
                    kind = "map"
                    sub, raw = nm.group(2), nm.group(3) or ""
                    if raw.strip().startswith(("[", "{")):
                        value, problem = _flow_value(_strip_comment(raw))
                    elif not raw.strip():
                        value, problem = "", "a nested mapping deeper than one level is outside the subset"
                    else:
                        value, problem = _scalar(raw)
                    if problem:
                        find(j, f"{key}.{sub}", problem)
                    nested[sub] = value
                    j += 1
                elif nxt[:1] in " \t":
                    find(j, key, "indented line outside the subset")
                    j += 1
                else:
                    break
            doc.fields[key] = items if kind == "seq" else nested if kind == "map" else None
            i = j
        doc.spans[key] = (start, i)
    return doc


def _block_scalar(lines: list, i: int, close: int, indicator: str) -> tuple[str, int]:
    """A `|` (literal) or `>` (folded) block scalar starting at line i: (value, next line)."""
    j, body = i + 1, []
    while j < close and (not lines[j].strip() or lines[j][:1] in " \t"):
        body.append(lines[j])
        j += 1
    trailing = 0
    while body and not body[-1].strip():
        body.pop()
        trailing += 1
    digits = [c for c in indicator if c.isdigit()]
    first = next((b for b in body if b.strip()), "")
    indent = int(digits[0]) if digits else len(first) - len(first.lstrip())
    rows = [b[indent:] if b[:indent].strip() == "" else b.lstrip() for b in body]
    if indicator[0] == "|":
        value = "\n".join(rows)
    else:
        value = re.sub(r"(?<!\n)\n(?!\n)", " ", "\n".join(r if r.strip() else "" for r in rows))
    if "+" in indicator:
        value += "\n" * (1 + trailing)
    elif "-" not in indicator and value:
        value += "\n"
    return value, j


def read(path: str) -> Doc:
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError:
        return Doc()
    return parse(text, path)


def get(path: str, key: str):
    return read(path).fields.get(key)


# --- writing ----------------------------------------------------------------------------


def _quote(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def _serialize(value) -> str:
    if value is None:
        return ""
    if isinstance(value, dict):
        return "{ " + ", ".join(f"{k}: {_flow_item(v)}" for k, v in value.items()) + " }"
    if isinstance(value, (list, tuple)):
        return "[ " + ", ".join(_flow_item(v) if isinstance(v, dict) else _quote(str(v)) for v in value) + " ]" if value else "[ ]"
    value = str(value)
    if _NEEDS_QUOTE.search(value) or _NUMBERISH.match(value):
        return _quote(value)
    return value


def _flow_item(value) -> str:
    if isinstance(value, dict):
        return _serialize(value)
    value = str(value)
    if re.search(r"[,\[\]{}:#'\"]|^\s|\s$", value) or _NUMBERISH.match(value) or not value:
        return _quote(value)
    return value


def render_frontmatter(fields: dict) -> str:
    """A frontmatter block for a new document: one `key: value` line per item, in dict order."""
    return "---\n" + "".join(f"{k}: {_serialize(v)}".rstrip() + "\n" for k, v in fields.items()) + "---\n"


def _write(path: str, lines: list[str]) -> None:
    """Atomic: a unique temp file beside the document, swapped in. Two writers never share a temp
    name, and the document keeps its permissions."""
    import tempfile
    folder, name = os.path.split(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=folder, prefix="." + name + ".", suffix=".okf-tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines))
        try:
            os.chmod(tmp, os.stat(path).st_mode & 0o7777)
        except OSError:
            os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.remove(tmp)
        raise


def set_key(path: str, key: str, value) -> None:
    """Set one key, rewriting only its own lines. A file without frontmatter is left alone."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    doc = parse(text, path)
    if not doc.has_frontmatter:
        return
    lines = text.split("\n")
    if isinstance(value, str) and value.strip()[:1] in ("[", "{"):
        rendered = value.strip()
    elif isinstance(value, str) and value.strip()[:1] in "\"'" and _unquote(value.strip()) is not None:
        rendered = value.strip()  # already a quoted YAML scalar: written as given
    else:
        rendered = _serialize(value)
    new = f"{key}: {rendered}" if rendered else f"{key}:"
    if key in doc.spans:
        start, end = doc.spans[key]
        lines[start:end] = [new]
    else:
        lines.insert(doc.close_line, new)
    _write(path, lines)


def delete_key(path: str, key: str) -> None:
    with open(path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    doc = parse(text, path)
    if key not in doc.spans:
        return
    lines = text.split("\n")
    start, end = doc.spans[key]
    del lines[start:end]
    _write(path, lines)


def add_log_entry(path: str, entry: str, date: str) -> None:
    """Add one bullet under `## <date>`, newest date first (OKF §9). The heading is created above
    the first existing date heading when absent; a log.md that does not exist is created."""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.read().split("\n")
    except OSError:
        lines = ["# Activity log", ""]
    heading = f"## {date}"
    bullet = f"* {entry}"
    if heading in lines:
        i = lines.index(heading) + 1
        while i < len(lines) and not lines[i].strip():
            i += 1
        lines[i:i] = [bullet]
    else:
        first = next((i for i, line in enumerate(lines) if re.match(r"^## \d{4}-\d{2}-\d{2}", line)), len(lines))
        block = [heading, "", bullet, ""]
        if first > 0 and lines[first - 1].strip():
            block.insert(0, "")
        lines[first:first] = block
    _write(path, lines)


def fix(path: str) -> list:
    """Quote plain values that break the subset when the repair is unambiguous. Returns the
    findings it could not repair."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    doc = parse(text, path)
    if doc.fixable:
        lines = text.split("\n")
        for idx, (_key, raw, prefix, comment) in doc.fixable.items():
            lines[idx] = prefix + _quote(raw) + ("  " + comment if comment else "")
        _write(path, lines)
        doc = read(path)
    return doc.findings


# --- bundle -----------------------------------------------------------------------------


def _bundle_files(root: str):
    root = os.path.abspath(root)
    for dirpath, dirnames, filenames in os.walk(root):
        rel = os.path.relpath(dirpath, root)
        top = rel.split(os.sep)[0] if rel != "." else ""
        dirnames[:] = sorted(d for d in dirnames if not d.startswith(".") and not (rel == "." and d in BUNDLE_EXCLUDE))
        if top.startswith(".") or top in BUNDLE_EXCLUDE:
            continue
        for name in sorted(filenames):
            if not name.endswith(".md") or name.startswith("."):
                continue
            if rel == "." and name in BUNDLE_EXCLUDE:
                continue
            yield os.path.join(dirpath, name), rel == "."


def check(root: str) -> list:
    """Findings that make the bundle non-conformant, plus warnings (message starts 'warning:')."""
    found = []
    for path, at_root in _bundle_files(root):
        doc = read(path)
        name = os.path.basename(path)
        if name in RESERVED:
            if doc.has_frontmatter and not (name == "index.md" and at_root):
                found.append(Finding(path, 1, "", f"{name} carries no frontmatter here (OKF §8, §9)"))
            found.extend(doc.findings)
            continue
        found.extend(doc.findings)
        if doc.has_frontmatter and not doc.fields.get("type"):
            found.append(Finding(path, 1, "type", "warning: frontmatter without 'type' is not a concept (OKF §3.2)"))
        status = doc.fields.get("status")
        if isinstance(status, str) and status and status not in LIFECYCLE:
            line = doc.spans.get("status", (0, 0))[0] + 1
            found.append(Finding(path, line, "status",
                                 f"warning: {status!r} is not OKF lifecycle (draft, stable, deprecated)"))
    return found


# --- lifecycle --------------------------------------------------------------------------


def derive_status(doc_type: str, workflow: str) -> str:
    """OKF lifecycle from a document's board column (or a knowledge document's old status)."""
    workflow = (workflow or "").strip().lower()
    if doc_type == "Task":
        return {"done": "stable", "cancelled": "deprecated"}.get(workflow, "draft")
    if doc_type == "Project":
        return "stable"
    if doc_type == "Objective":
        return "deprecated" if workflow == "abandoned" else "stable"
    return {"stub": "draft", "documented": "stable", "current": "stable",
            "superseded": "deprecated", "draft": "draft", "stable": "stable",
            "deprecated": "deprecated"}.get(workflow, "draft")


WORKFLOW_TYPES = ("Task", "Project", "Objective")
LIFECYCLE = ("draft", "stable", "deprecated")
BOARD = {
    "Task": ("draft", "ready", "in-progress", "in-review", "blocked", "done", "cancelled"),
    "Project": ("active", "paused", "done"),
    "Objective": ("active", "met", "abandoned"),
}
# A knowledge document's old status values and their lifecycle. Anything else is left alone.
KNOWLEDGE_STATUS = {"stub": "draft", "documented": "stable", "current": "stable", "superseded": "deprecated"}


def normalise(path: str) -> tuple:
    """Repair what fix() can, then keep the board column and lifecycle straight. A board value
    found in `status` is an agent's old habit and the newest word on the board, so it moves to
    `x-workflow` even when that key exists (`draft` is ambiguous for a Task and counts only while
    the board has no column). `status` is then derived from `x-workflow`. A value that is neither
    lifecycle nor a board column is left as written and reported. Returns (the board value moved,
    or None; the findings left)."""
    left = fix(path)
    doc = read(path)
    if not doc.has_frontmatter:
        return None, left
    doc_type = str(doc.fields.get("type") or "")
    moved = None
    if doc_type in WORKFLOW_TYPES:
        workflow = doc.fields.get("x-workflow")
        status = doc.fields.get("status")
        if isinstance(status, str) and status and status not in LIFECYCLE:
            if status in BOARD[doc_type] or not workflow:
                moved = status
            else:
                line = doc.spans.get("status", (0, 0))[0] + 1
                left = left + [Finding(path, line, "status",
                                       f"{status!r} is neither OKF lifecycle nor a board column; set x-workflow")]
                return None, left
        elif status == "draft" and doc_type == "Task" and not workflow:
            moved = status
        if moved == workflow:
            moved = None  # both keys already agree: only status needs deriving
        elif moved:
            set_key(path, "x-workflow", moved)
            workflow = moved
        if isinstance(workflow, str) and workflow:
            want = derive_status(doc_type, workflow)
            if status != want:
                set_key(path, "status", want)
    return moved, left


# Host bookkeeping, not content: a change to these alone does not move `generated.at` (OKF §5.2).
BOOKKEEPING = ("box", "started_at", "generated", "attempts", "status", "review_round")


def content_hash(path: str) -> str:
    """A fingerprint of a document's meaningful content: its body and every non-bookkeeping key."""
    import hashlib
    import json
    doc = read(path)
    keep = {k: v for k, v in doc.fields.items() if k not in BOOKKEEPING}
    return hashlib.sha256((json.dumps(keep, sort_keys=True) + "\n" + doc.body).encode()).hexdigest()


def stamp(path: str, actor: str, at: str = "") -> None:
    """Record who made the current content and when (OKF §5.2)."""
    import datetime
    at = at or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    set_key(path, "generated", {"by": actor, "at": at})


MIGRATED_BY = "process:claude-box-migrate"
ROOT_FRONTMATTER = ('---\nokf_version: "0.3"\ntitle: Control panel\n'
                    "description: Projects, tasks, objectives and knowledge that the claude-box harness works from.\n"
                    "---\n")


def _text(path: str) -> str:
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def _lift_metadata(path: str) -> bool:
    """An older knowledge document keeps its type, repo and timestamp under `metadata:`. OKF reads
    `type` at the top, so the block's keys move up in its place, `timestamp` becoming `generated`.
    A key the document already has at the top stays under `metadata`. Returns True on a change."""
    text = _text(path)
    doc = parse(text, path)
    meta = doc.fields.get("metadata")
    if doc.fields.get("type") or not isinstance(meta, dict) or not meta.get("type"):
        return False
    lifted, kept = [], {}
    for key, value in meta.items():
        if key == "timestamp" and "generated" not in doc.fields:
            lifted.append("generated: " + _serialize({"by": MIGRATED_BY, "at": str(value)}))
        elif key in doc.fields:
            kept[key] = value
        else:
            lifted.append(f"{key}: {_serialize(value)}")
    if kept:
        lifted.append("metadata:")
        lifted.extend(f"  {k}: {_serialize(v)}" for k, v in kept.items())
    lines = text.split("\n")
    start, end = doc.spans["metadata"]
    lines[start:end] = lifted
    _write(path, lines)
    return True


def _migrate_one(path: str, at_root: bool, root: str = "") -> list:
    """Convert one file to v0.3 on a temp copy; returns notes (empty when nothing changes) and
    leaves the converted text in `path + .okf-migrate`."""
    name = os.path.basename(path)
    tmp = path + ".okf-migrate"
    shutil.copyfile(path, tmp)
    notes = []
    doc = read(tmp)
    if name == "log.md":
        if doc.has_frontmatter:
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(doc.body.lstrip("\n"))
            notes.append("frontmatter removed (log.md carries none)")
        return notes
    if name == "index.md":
        if at_root and not doc.has_frontmatter and not _text(tmp).startswith("---"):
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(ROOT_FRONTMATTER + _text(path))
            notes.append('frontmatter added, okf_version "0.3"')
        elif at_root:
            if doc.fields.get("okf_version") != "0.3":
                set_key(tmp, "okf_version", "0.3")
                notes.append('okf_version "0.3"')
            if not doc.fields.get("title"):
                set_key(tmp, "title", "Control panel")
            if not doc.fields.get("description"):
                set_key(tmp, "description", "Projects, tasks, objectives and knowledge that the claude-box harness works from.")
        return notes
    if not doc.has_frontmatter:
        return notes
    before = _text(path)
    fix(tmp)
    if _text(tmp) != before:
        notes.append("values quoted to parse as YAML")
    if _lift_metadata(tmp):
        notes.append("metadata lifted: type at the top, timestamp -> generated")
    # A memory note (an accepted learning) has no type of its own; OKF counts it as a concept once
    # it says what it is. The type goes first, where a reader looks for it.
    rel = os.path.relpath(path, root) if root else ""
    if rel.split(os.sep)[0] == "memory" and not read(tmp).fields.get("type"):
        lines = _text(tmp).split("\n")
        lines.insert(1, "type: Learning")
        _write(tmp, lines)
        notes.append("type: Learning")
    doc = read(tmp)
    doc_type = str(doc.fields.get("type") or "")
    status = doc.fields.get("status")
    if doc_type in WORKFLOW_TYPES:
        moved, _ = normalise(tmp)
        if moved:
            notes.append(f"status {moved!r} -> x-workflow, status {derive_status(doc_type, moved)!r}")
    elif doc_type and isinstance(status, str) and status in KNOWLEDGE_STATUS:
        set_key(tmp, "status", KNOWLEDGE_STATUS[status])
        notes.append(f"status {status!r} -> {KNOWLEDGE_STATUS[status]!r}")
    doc = read(tmp)
    if doc_type and "timestamp" in doc.fields:
        if not doc.fields.get("generated"):
            set_key(tmp, "generated", {"by": MIGRATED_BY, "at": str(doc.fields["timestamp"])})
        delete_key(tmp, "timestamp")
        notes.append("timestamp -> generated")
    return notes


def migrate(root: str, dry_run: bool, date: str) -> list:
    """Convert a panel to v0.3. Returns [(relative path, [notes])] for the files that change."""
    root = os.path.abspath(root)
    changed = []
    index = os.path.join(root, "index.md")
    if not os.path.exists(index):
        changed.append(("index.md", ['created, okf_version "0.3"']))
        if not dry_run:
            with open(index, "w", encoding="utf-8") as fh:
                fh.write(ROOT_FRONTMATTER + "\n# Control panel\n")
    for path, at_root in _bundle_files(root):
        tmp = path + ".okf-migrate"
        try:
            notes = _migrate_one(path, at_root, root)
            if _text(path) != _text(tmp):
                changed.append((os.path.relpath(path, root), notes or ["reformatted"]))
                if not dry_run:
                    os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                os.remove(tmp)
    # The panel's own CLAUDE.md is not a bundle document, but agents read it: its two
    # references to the board column move with everything else. Nothing else in it changes.
    claude = os.path.join(root, "CLAUDE.md")
    if os.path.isfile(claude):
        text = _text(claude)
        new = (text.replace("set `status`, fill", "set `x-workflow`, fill")
                   .replace("`status: blocked`", "`x-workflow: blocked`"))
        if new != text:
            changed.append(("CLAUDE.md", ["board column references now say x-workflow"]))
            if not dry_run:
                with open(claude, "w", encoding="utf-8") as fh:
                    fh.write(new)
    if changed and not dry_run:
        add_log_entry(os.path.join(root, "log.md"),
                      f"**Update**: Migrated the panel to OKF v0.3 ({len(changed)} files): the board "
                      "column is x-workflow, status is OKF lifecycle, timestamp became generated.", date)
    return changed


# --- CLI --------------------------------------------------------------------------------


def _print_value(value) -> None:
    if value is None or value == "":
        return
    if isinstance(value, list):
        for item in value:
            print(_serialize(item) if isinstance(item, dict) else item)
    elif isinstance(value, dict):
        print(_serialize(value))
    else:
        print(value)


def _flat(text) -> str:
    return str(text).replace("\t", " ").replace("\n", "\\n")


def dump(path: str) -> list[str]:
    """Every field as tab-separated records, for the harness's shell-side cache:
    S key value (scalar) · R key flow-text + L key item… (list) · M key flow-text (mapping)."""
    doc = read(path)
    for f in doc.findings:
        print(f"okf: {f}", file=sys.stderr)
    out = []
    for key, value in doc.fields.items():
        if isinstance(value, list):
            out.append(f"R\t{key}\t{_flat(_serialize(value))}")
            out.extend(f"L\t{key}\t{_flat(_serialize(v) if isinstance(v, dict) else v)}" for v in value)
        elif isinstance(value, dict):
            out.append(f"M\t{key}\t{_flat(_serialize(value))}")
        else:
            out.append(f"S\t{key}\t{_flat('' if value is None else value)}")
    return out


def main(argv: list[str]) -> int:
    if len(argv) < 2 and argv[:1] != ["normalise"]:
        print("usage: okf.py get|list <file> <key> | set <file> <key> <value> | "
              "set-workflow <file> <value> | fix <file> | check <bundle>", file=sys.stderr)
        return 2
    cmd = argv[0]
    if cmd == "normalise":
        for path in argv[1:]:
            moved, left = normalise(path)
            if moved:
                print(f"{path}\tmoved\t{moved}")
            for f in left:
                print(f"{path}\tinvalid\t{f.line}\t{f.key}\t{f.message}")
        return 0
    if cmd in ("get", "list") and len(argv) == 3:
        doc = read(argv[1])
        for f in doc.findings:
            if f.key in ("", argv[2]) or f.key.startswith(argv[2] + "."):
                print(f"okf: {f}", file=sys.stderr)
        _print_value(doc.fields.get(argv[2]))
        return 0
    if cmd == "migrate" and len(argv) >= 2:
        dry = "--dry-run" in argv[2:]
        import datetime
        today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
        changed = migrate(argv[1], dry, today)
        for rel, notes in changed:
            print(f"  {rel}: {'; '.join(notes)}")
        if not changed:
            print("nothing to migrate: the panel is already OKF v0.3")
        else:
            print(f"{'would migrate' if dry else 'migrated'} {len(changed)} file(s)")
        return 0
    if cmd == "content-hash" and len(argv) == 2:
        print(content_hash(argv[1]))
        return 0
    if cmd == "stamp" and len(argv) == 3:
        stamp(argv[1], argv[2])
        return 0
    if cmd == "dump" and len(argv) == 2:
        for line in dump(argv[1]):
            print(line)
        return 0
    if cmd == "dump" and len(argv) == 3:
        # The harness's cache: valid while newer than the document. It carries the time BEFORE the
        # read, so a write that lands while this runs leaves the document newer and the cache stale.
        import tempfile
        import time
        before = time.time()
        lines = dump(argv[1])
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(argv[2])), suffix=".tmp")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("".join(line + "\n" for line in lines))
        os.utime(tmp, (before, before))
        os.replace(tmp, argv[2])
        return 0
    if cmd == "set" and len(argv) == 4:
        set_key(argv[1], argv[2], argv[3])
        return 0
    if cmd == "set-workflow" and len(argv) == 3:
        doc_type = str(get(argv[1], "type") or "")
        set_key(argv[1], "x-workflow", argv[2])
        set_key(argv[1], "status", derive_status(doc_type, argv[2]))
        return 0
    if cmd == "fix" and len(argv) == 2:
        left = fix(argv[1])
        for f in left:
            print(f"okf: {f}", file=sys.stderr)
        return 1 if left else 0
    if cmd == "check" and len(argv) == 2:
        found = check(argv[1])
        for f in found:
            print(f"okf: {f}")
        return 1 if any(not f.message.startswith("warning:") for f in found) else 0
    print(f"okf.py: bad arguments: {' '.join(argv)}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
