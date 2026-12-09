#!/usr/bin/env bash
# The dashboard's markup and its render code are edited separately, and a stale
# getElementById returns null rather than failing loudly — one missing id blanked every
# section below the first. This checks they agree, and that the JS parses.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
PAGE="$REPO_DIR/harness/ui/index.html"

missing="$(python3 - "$PAGE" <<'PY'
import re, sys
page = open(sys.argv[1]).read()
ids = set(re.findall(r'id="([A-Za-z0-9_-]+)"', page))
used = set(re.findall(r'getElementById\("([A-Za-z0-9_-]+)"\)', page))
print("\n".join(sorted(used - ids)))
PY
)"
if [ -z "$missing" ]; then ok "every element the render touches exists in the markup"
else fail "every element the render touches exists in the markup" "missing: $(printf '%s' "$missing" | tr '\n' ' ')"; fi

if command -v node >/dev/null 2>&1; then
  python3 - "$PAGE" > "$TMPDIR/page.js" <<'PY'
import sys
s = open(sys.argv[1]).read()
print(s[s.index('<script>') + 8:s.rindex('</script>')])
PY
  if node --check "$TMPDIR/page.js" 2>/dev/null; then ok "the page script parses"
  else fail "the page script parses" "$(node --check "$TMPDIR/page.js" 2>&1 | head -3)"; fi
  rm -f "$TMPDIR/page.js"
else
  ok "the page script parses (skipped — no node)"
fi

# The API version the page expects must match what the server sends, or the page tells the
# user to restart for no reason — or worse, trusts fields that are not there.
page_v="$(sed -n 's/.*API_EXPECTED = \([0-9]*\).*/\1/p' "$PAGE" | head -1)"
srv_v="$(sed -n 's/^API_VERSION = \([0-9]*\).*/\1/p' "$REPO_DIR/harness/ui/server.py" | head -1)"
assert_eq "the page and server agree on the API version" "$page_v" "$srv_v"

# --- the markdown renderer must not become an injection path -------------------
# Task documents are written by AGENTS and the page carries an action token, so a document
# containing HTML must render as TEXT. The checks live in tests/md-check.js.
if command -v node >/dev/null 2>&1; then
  python3 - "$PAGE" > "$TMPDIR/md-src.js" <<'PY'
import sys
s = open(sys.argv[1]).read()
js = s[s.index('<script>') + 8:s.rindex('</script>')]
# Two disjoint pieces: the escaper and the renderer. Nothing else.
esc_start = js.index('const esc =')
esc_end = js.index(';', js.index('}[c]))', esc_start)) + 1
md_start = js.index('function md(src)')
md_end = js.index('let rawTask = null;')
print(js[esc_start:esc_end])
print(js[md_start:md_end])
PY
  out="$(node "$REPO_DIR/tests/md-check.js" "$TMPDIR/md-src.js" 2>&1)"
  if [ "$out" = "OK" ]; then ok "markdown renders structure but never live HTML from a document"
  else fail "markdown renders structure but never live HTML from a document" "$(printf '%s' "$out" | head -4)"; fi
  rm -f "$TMPDIR/md-src.js"
else
  ok "markdown renderer checks (skipped — no node)"
fi

# --- stalled must be distinguishable from working ------------------------------
# `in-progress` with a box running and `in-progress` with nothing running look identical on a
# board, and the second is the state that quietly wastes a day: a review round ended with
# changes requested, the run moved on, and the task just sits there.
if command -v node >/dev/null 2>&1; then
  python3 - "$PAGE" > "$TMPDIR/board.js" <<'PY'
import sys
s = open(sys.argv[1]).read()
js = s[s.index('<script>') + 8:s.rindex('</script>')]
# From the top of the script: the render depends on constants defined above esc().
print(js[:js.index('async function poll()')])
PY
  cat >> "$TMPDIR/board.js" <<'JS'
const els = {};
// Any id, created on demand: enumerating them here duplicated the markup-consistency check
// above and broke every time a section was added.
const makeEl = () => ({ textContent: "", innerHTML: "", hidden: false, dataset: {},
                        classList: { add() {}, remove() {}, contains: () => false } });
global.document = { getElementById: id => (els[id] = els[id] || makeEl()), querySelector: () => null,
                    querySelectorAll: () => [], addEventListener(){} };
global.window = {}; global.setInterval = () => 0;
const base = { api: 11, instance: "/p", lock:{}, cap:{}, spend:{}, boxes:[], projects:[], logs:[],
               ticks:[], runs:[], timeline:[], role_stats:[], roles:[], pending:[], rejected:[],
               memory:{global:[],repo:[],kb:{index:"",docs:[]}}, jira:{}, errors:[] };
const stalled = { ...base, tasks:[{ path:"projects/p/tasks/t1.md", id:"t1", title:"T", status:"in-progress",
  project:"p", repo:"r", prs:[], pr_status:[], criteria:[], questions:[], unanswered:[], depends_on:[],
  qa:"changes-requested", working:false, stalled:true, next_action:"needs another round",
  next_command:"claude-box harness do --task /projects/p/tasks/t1.md" }],
  attention:[{ kind:"stalled", task:"projects/p/tasks/t1.md", title:"T", detail:"needs another round",
               action:"claude-box harness do --task /projects/p/tasks/t1.md", open:"task" }] };
render(stalled);
const board = els.board.innerHTML, att = els.attention.innerHTML;
const bad = [];
if (!board.includes("stalled")) bad.push("board does not mark a stalled task");
if (!board.includes("needs another round")) bad.push("board does not say what is needed");
if (!att.includes("harness do --task")) bad.push("needs-you row does not give the command");
const working = { ...stalled, tasks:[{ ...stalled.tasks[0], working:true, stalled:false, next_action:"" }], attention:[] };
render(working);
if (!els.board.innerHTML.includes("working")) bad.push("board does not mark a working task");
if (els.board.innerHTML.includes(">stalled<")) bad.push("a working task is marked stalled");
if (bad.length) { console.log("FAIL\n" + bad.join("\n")); process.exit(1); }
console.log("OK");
JS
  out="$(node "$TMPDIR/board.js" 2>&1)"
  if [ "$out" = "OK" ]; then ok "the board distinguishes stalled from working and states the next step"
  else fail "the board distinguishes stalled from working and states the next step" "$(printf '%s' "$out" | head -4)"; fi
  rm -f "$TMPDIR/board.js"
else
  ok "board rendering checks (skipped — no node)"
fi

# --- the PR being worked stands out, and one project filter narrows every list --------------
# Which PR the harness was on took reading every row; with several projects open the list was
# long. The worked row is marked and says what is happening; a project filter, remembered
# across reloads, narrows the board, the PR list and the merged list alike.
if command -v node >/dev/null 2>&1; then
  python3 - "$PAGE" > "$TMPDIR/filter.js" <<'PY'
import sys
s = open(sys.argv[1]).read()
js = s[s.index('<script>') + 8:s.rindex('</script>')]
print(js[:js.index('async function poll()')])
PY
  cat >> "$TMPDIR/filter.js" <<'JS'
const els = {};
const makeEl = () => ({ textContent: "", innerHTML: "", hidden: false, dataset: {},
                        classList: { add() {}, remove() {}, contains: () => false, toggle() {} } });
global.document = { getElementById: id => (els[id] = els[id] || makeEl()), querySelector: () => null,
                    querySelectorAll: () => [], addEventListener(){} };
global.window = {}; global.setInterval = () => 0;
const saved = {};
global.localStorage = { getItem: k => (k in saved ? saved[k] : null), setItem: (k, v) => { saved[k] = String(v); } };
const base = { api: 22, instance: "/p", lock:{}, cap:{}, spend:{}, boxes:[], logs:[],
               ticks:[], runs:[], timeline:[], role_stats:[], roles:[], pending:[], rejected:[],
               memory:{global:[],repo:[],kb:{index:"",docs:[]}}, jira:{}, errors:[], attention:[] };
const task = (project, id, status, working) => ({ path:`projects/${project}/tasks/${id}.md`, id, title:`${project} ${id}`,
  status, project, repo:"o/r", prs:[], pr_status:[], criteria:[], questions:[], unanswered:[], depends_on:[],
  working, doing: working ? "harness run between boxes: waiting on CI or the review bots" : "", doing_since: 1700000000 });
const pr = (project, id, number, working, finished) => ({ task:`projects/${project}/tasks/${id}.md`, id, title:`${project} ${id}`,
  project, repo:"o/r", number, url:`https://github.com/o/r/pull/${number}`, state: finished ? "MERGED" : "OPEN",
  finished, working, doing: working ? "harness run between boxes: waiting on CI or the review bots" : "",
  doing_since: 1700000000 });
const s = { ...base,
  projects:[{ slug:"alpha", title:"A", repo:"o/r", tasks:2, counts:{}, waiting:0 },
            { slug:"beta", title:"B", repo:"o/r", tasks:1, counts:{}, waiting:0 }],
  tasks:[task("alpha", "t1", "in-review", true), task("alpha", "t2", "done", false), task("beta", "t1", "in-review", false)],
  prs:[pr("alpha", "t1", 11, true, false), pr("beta", "t1", 12, false, false), pr("alpha", "t2", 13, false, true)] };
const bad = [];
render(s);
const prs = els.prs.innerHTML;
const now = prs.match(/<tr[^>]*class="[^"]*\bnow(?![\w-])[^"]*"[^>]*>[\s\S]*?<\/tr>/);
if (!now) bad.push("the worked PR's row is not marked");
else {
  if (!now[0].includes("#11")) bad.push("the marked row is not the worked PR");
  if (!now[0].includes("waiting on CI or the review bots")) bad.push("the marked row does not say what is happening");
}
if ((prs.match(/<tr[^>]*\bclass="[^"]*\bnow(?![\w-])/g) || []).length !== 1) bad.push("a PR nobody works is marked");
const bar = els.projfilter.innerHTML;
for (const p of ["alpha", "beta"]) if (!bar.includes(p)) bad.push(`the filter has no ${p}`);
if (!/>all\b/.test(bar)) bad.push("the filter has no way back to all projects");
if (!prs.includes("#12")) bad.push("with no filter, the PR list hides a project");
setProject("beta");
if (saved.project !== "beta") bad.push("the chosen project is not remembered");
if (els.prs.innerHTML.includes("#11") || !els.prs.innerHTML.includes("#12")) bad.push("the PR list ignores the filter");
if (els.board.innerHTML.includes("alpha t1") || !els.board.innerHTML.includes("beta t1")) bad.push("the board ignores the filter");
if (els.merged.innerHTML.includes("#13")) bad.push("the merged list ignores the filter");
setProject("");
if (!els.prs.innerHTML.includes("#11") || !els.board.innerHTML.includes("alpha t1")) bad.push("all does not bring every project back");
saved.project = "gone";
render(s);
if (!els.prs.innerHTML.includes("#11")) bad.push("a remembered project that no longer exists hides everything");
if (bad.length) { console.log("FAIL\n" + bad.join("\n")); process.exit(1); }
console.log("OK");
JS
  out="$(node "$TMPDIR/filter.js" 2>&1)"
  if [ "$out" = "OK" ]; then ok "the worked PR is marked, and one remembered project filter narrows every list"
  else fail "the worked PR is marked, and one remembered project filter narrows every list" "$(printf '%s' "$out" | head -6)"; fi
  rm -f "$TMPDIR/filter.js"
else
  ok "project filter checks (skipped — no node)"
fi

# --- every list must be bounded ------------------------------------------------
# Sections grow with the work: eight ready tasks, forty logs, sixty activity rows. Unbounded
# containers turn the page into a scroll-hunt, so each list scrolls inside itself.
python3 - "$PAGE" > "$TMPDIR/css-check.txt" <<'PY'
import re, sys
page = open(sys.argv[1]).read()
css = page[page.index('<style>'):page.index('</style>')]
problems = []

# Containers that hold a growing list, and the rule each one needs.
def rule(selector):
    # ALL declarations for a selector, not the first block: properties are often split, and
    # checking only the first block reports a bounded container as unbounded.
    return " ".join(m.group(1) for m in
                    re.finditer(r'(?:^|\})\s*' + re.escape(selector) + r'\s*\{([^}]*)\}',
                                css, re.M | re.S))

for selector in (".scroll", ".grid.bounded", ".col"):
    body = rule(selector)
    if "max-height" not in body:
        problems.append(f"{selector} has no max-height — it will grow without limit")
    if "overflow" not in body:
        problems.append(f"{selector} does not scroll")

# A bounded table without a sticky header scrolls the column names away.
if "position: sticky" not in rule(".scroll thead th"):
    problems.append(".scroll thead th is not sticky")

# Every list container in the markup must use one of the bounded classes.
ids = re.findall(r'<div class="([^"]*)" id="(projects|board|logs|ticks|timeline|rolestats|memory|attention|rejected|boxes|pending)"', page)
for classes, ident in ids:
    if not any(c in classes for c in ("scroll", "bounded", "board")):
        problems.append(f'#{ident} uses class "{classes}" — not a bounded container')

print("\n".join(problems) if problems else "OK")
PY
out="$(cat "$TMPDIR/css-check.txt")"
if [ "$out" = "OK" ]; then ok "every list is bounded, scrolls internally, and keeps its header"
else fail "every list is bounded, scrolls internally, and keeps its header" "$(printf '%s' "$out" | head -4)"; fi
rm -f "$TMPDIR/css-check.txt"

# --- a collapsed section must look like a section ------------------------------
# As bare uppercase labels in whitespace, collapsed <details> read as stray text rather than
# something clickable.
css_sec="$(python3 - "$PAGE" <<'PY'
import re, sys
page = open(sys.argv[1]).read()
css = page[page.index('<style>'):page.index('</style>')]
def rule(sel):
    return " ".join(m.group(1) for m in re.finditer(
        r'(?:^|\})\s*' + re.escape(sel) + r'\s*\{([^}]*)\}', css, re.M | re.S))
problems = []
box = rule('details.sec')
if 'border' not in box or 'background' not in box:
    problems.append('a collapsed section has no card border/background')
head = rule('details.sec > summary')
if 'cursor: pointer' not in head or 'padding' not in head:
    problems.append('the section header is not an obviously clickable bar')
if 'rotate' not in rule('details.sec[open] > summary::before'):
    problems.append('there is no open/closed indicator')
if 'background' not in rule('details.sec > summary:hover'):
    problems.append('the header has no hover affordance')
print("; ".join(problems) if problems else "OK")
PY
)"
assert_eq "a collapsed section reads as a clickable panel" "$css_sec" "OK"

# Global styles that leaked: links were the browser's dark blue on a dark panel, the uppercase
# section-title rule hit every <h2> in rendered markdown, and keyboard focus was invisible.
css_glob="$(python3 - "$PAGE" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
css = s[s.index('<style>'):s.index('</style>')]
def rule(sel):
    return " ".join(m.group(1) for m in re.finditer(
        r'(?:^|\})\s*' + re.escape(sel) + r'\s*\{([^}]*)\}', css, re.M | re.S))
problems = []
if 'color: var(--accent)' not in rule('a'):
    problems.append('links do not use the accent color')
if re.search(r'(?:^|\})\s*h2\s*\{', css, re.M):
    problems.append('a bare h2 rule styles every heading')
if 'text-transform' in rule('.md h2'):
    problems.append('markdown h2 is transformed')
if 'outline' not in rule(':focus-visible'):
    problems.append('no visible focus style')
print("; ".join(problems) if problems else "OK")
PY
)"
assert_eq "links, headings and focus are styled globally and correctly" "$css_glob" "OK"

# The header is one row of three groups; the panel path is shortened with the full path on hover.
hdr="$(python3 - "$PAGE" <<'PY'
import sys
s = open(sys.argv[1]).read()
h = s[s.index('<header>'):s.index('</header>')]
pos = [h.find('class="%s"' % c) for c in ("brand", "status", "actions")]
print("OK" if all(p >= 0 for p in pos) and pos == sorted(pos) else "groups missing or out of order: %s" % pos)
PY
)"
assert_eq "the header has brand, status and actions groups in order" "$hdr" "OK"
assert_contains "the panel path carries its full value on hover" "$(cat "$PAGE")" "slug.title = s.instance"

# --- no use-before-definition in render() --------------------------------------
# `const` is hoisted into a temporal dead zone, so calling a helper defined further down
# throws "Cannot access 'n' before initialization" — at runtime, in the browser, with the
# whole page blank below the first section. Nothing else catches that.
order="$(python3 - "$PAGE" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
js = s[s.index('<script>') + 8:s.rindex('</script>')]
body = js[js.index('function render(s) {'):js.index('async function poll()')]
defs = {}
for m in re.finditer(r'^\s*(?:const|let)\s+([A-Za-z_$][\w$]*)', body, re.M):
    defs.setdefault(m.group(1), m.start())
problems = []
for name, pos in defs.items():
    for use in re.finditer(r'(?<![\w$.])' + re.escape(name) + r'\s*\(', body):
        if use.start() < pos:
            problems.append("%s used before it is defined" % name)
            break
print("; ".join(problems) if problems else "OK")
PY
)"
assert_eq "render() never calls a helper before defining it" "$order" "OK"


# A poll must not scroll you away from what you are reading: innerHTML resets scrollTop, so
# render is wrapped and every scroll container needs a stable id to be restored by.
html="$(cat "$PAGE")"
assert_contains "the poll preserves scroll position" "$html" "keepScroll(() => render(body))"
assert_contains "board columns carry a stable id" "$html" 'id="col-${esc('
assert_ok "every .scroll container has an id" bash -c '
  html="$1"
  # class="scroll" with no id= on the same tag is an unrestorable container.
  bad="$(printf "%s" "$html" | grep -o "<div class=\"scroll\"[^>]*>" | grep -v "id=" || true)"
  [ -z "$bad" ] || { printf "%s\n" "$bad"; exit 1; }' _ "$PAGE"


# The top row answers "what needs me" and "what is running": needs you, then in flight, side by
# side, both above the board.
order_boxes="$(printf "%s" "$html" | grep -n 'id="sec-boxes"' | cut -d: -f1)"
order_att="$(printf "%s" "$html" | grep -n 'id="sec-attention"' | cut -d: -f1)"
order_board="$(printf "%s" "$html" | grep -n 'id="sec-board"' | cut -d: -f1)"
assert_ok "needs you comes before in flight in the top row" bash -c '[ "$1" -lt "$2" ]' _ "$order_att" "$order_boxes"
assert_ok "needs you is above the board" bash -c '[ "$1" -lt "$2" ]' _ "$order_att" "$order_board"
assert_ok "in flight is above the board" bash -c '[ "$1" -lt "$2" ]' _ "$order_boxes" "$order_board"
assert_contains "the two share a top row" "$html" '<div class="top">'
case "$html" in *"attSection.hidden"*) fail "needs you is hidden when empty" ;; *) ok "needs you is never hidden" ;; esac
assert_contains "needs you has an empty state" "$html" "Nothing needs you"

# Every top region collapses, and the choice survives a reload.
for sid in sec-boxes sec-attention sec-board; do
  assert_contains "$sid is collapsible" "$html" "<details class=\"sec\" id=\"$sid\""
done
assert_contains "collapse state is remembered" "$html" 'store.set(key, d.open ? "1" : "0")'

# The secondary panels are tabs under the board: one tab each, the choice remembered, and the
# tab bar is static markup that a poll never rewrites.
for key in prs activity runs objectives projects pending knowledge memory roles logs refused; do
  assert_contains "the $key panel has a tab" "$html" "data-tab=\"$key\""
done
assert_contains "the selected tab is remembered" "$html" 'store.set("tab", key)'
tabs_chk="$(python3 - "$PAGE" <<'PY'
import sys
s = open(sys.argv[1]).read()
body = s[s.index('function render(s) {'):s.index('async function poll()')]
print("rewritten" if 'setHTML("tabs"' in body or 'tabs").innerHTML' in body else "OK")
PY
)"
assert_eq "render never rewrites the tab bar" "$tabs_chk" "OK"
assert_contains "pending memory is highlighted when it has items" "$html" 'classList.toggle("has-items"'
assert_contains "the attention list is bounded tighter than the rest" "$html" 'class="scroll tight" id="attention"'


# Re-rendering identical markup still tears the DOM down and rebuilds it, which on a 3s poll
# reads as cards blinking while you scroll. Every list goes through the compare-first helper.
assert_contains "the DOM is only touched when markup changed" "$html" "el.__html === html"
assert_ok "no list assigns innerHTML directly in render" bash -c '
  bad="$(printf "%s" "$1" | grep -n "getElementById(\"[a-z]*\")\.innerHTML" | grep -v logname || true)"
  [ -z "$bad" ] || { printf "%s\n" "$bad"; exit 1; }' _ "$html"
# Repo-scoped memory belongs to the panel, so accepting one never writes into a checkout.
assert_contains "the dashboard reads panel-owned repo memory" \
  "$(cat "$REPO_DIR/harness/ui/server.py")" 'INSTANCE / "memory" / "repos"'


# A card you cannot name is a card you have to open a file to identify.
assert_contains "board cards print the task id" "$html" 'class="tid">${esc(t.id'

# The board keeps every field a card showed (the user reads the cards to know what is going on),
# grouped, with the actions in one footer; empty columns fold away until clicked.
board_chk="$(python3 - "$PAGE" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
b = s[s.index('// board'):s.index('// activity')]
problems = []
for expr in ("t.description", "t.blocked_reason", "t.next_action", "t.project", "t.repo",
             "t.assignee", "t.working", "t.stalled", "t.criteria.length", "t.unanswered.length",
             "t.jira", "t.qa", "t.pr_status"):
    if expr not in b:
        problems.append("card lost " + expr)
foot = b.find('class="task-actions"')
if foot < 0:
    problems.append("no task-actions footer")
else:
    for act in ("'promote'", "'review-again'", "'done'", "'delete-task'"):
        if b.find(act, foot) < 0:
            problems.append(act + " not in the footer")
if 'expandedCols' not in s or 'class="col${' not in b:
    problems.append("empty columns do not fold")
css = s[s.index('<style>'):s.index('</style>')]
task_rule = " ".join(m.group(1) for m in re.finditer(r'(?:^|\})\s*\.task\s*\{([^}]*)\}', css, re.M))
if 'overflow-wrap: anywhere' not in task_rule:
    problems.append("long strings do not wrap in cards")
print("; ".join(problems) if problems else "OK")
PY
)"
assert_eq "board cards keep every field, group actions, fold empty columns, wrap long text" "$board_chk" "OK"

# Findings of the final review, each pinned.
review_chk="$(python3 - "$PAGE" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
css = s[s.index('<style>'):s.index('</style>')]
b = s[s.index('// board'):s.index('// activity')]
def rule(sel):
    return " ".join(m.group(1) for m in re.finditer(
        r'(?:^|\})\s*' + re.escape(sel) + r'\s*\{([^}]*)\}', css, re.M | re.S))
problems = []
# A folded column header must not carry a second toggle: the click bubbled to the column and
# undid itself, so clicking READY did nothing.
if '<h3${!items.length && !folded' not in b:
    problems.append("a folded column header toggles twice")
# The status pills never clip: they always have their own header row.
if 'flex-basis: 100%' not in rule('.status') or '1560px' in css:
    problems.append("status pills share a row and clip")
# A long status message shortens with an ellipsis instead of widening the page.
if 'text-overflow: ellipsis' not in rule('#refreshed') or 'function setLive(' not in s:
    problems.append("the live pill can widen the page")
# Long unbroken strings wrap in box cards and needs-you cells too.
if 'overflow-wrap: anywhere' not in rule('.card') or 'overflow-wrap: anywhere' not in rule('#attention td'):
    problems.append("long strings overflow cards or the needs-you table")
# Hidden tabs are signalled and the selected one is scrolled into view.
if 'mask-image' not in rule('.tabs') or 'bar.scrollLeft =' not in s:
    problems.append("tabs past the edge are invisible")
# Only https links become clickable PR chips: the page carries the action token.
if '/^https:\\/\\//.test(p.url)' not in b:
    problems.append("PR chip href is unchecked")
# Six columns fit a 1440 px window.
if 'min-width: 200px' not in rule('.col'):
    problems.append("columns too wide for six at 1440 px")
print("; ".join(problems) if problems else "OK")
PY
)"
assert_eq "the final review's findings stay fixed" "$review_chk" "OK"
assert_contains "a card with invalid frontmatter says so, with the line" "$html" "invalid frontmatter, line"
assert_contains "and needs-you rows do too" "$html" 'class="tid">${esc(a.id)}'
assert_contains "the id tag is styled" "$html" ".tid {"


# The why behind each project had no writer and no reader: an empty directory nobody asked about.
assert_contains "objectives have their own section" "$html" 'id="sec-objectives"'
assert_contains "objectives render without their frontmatter" "$html" "md(stripFrontmatter(o.body"
if command -v node >/dev/null 2>&1; then
  sf="$(python3 - "$PAGE" <<'PY'
import sys
s = open(sys.argv[1]).read()
i = s.find("function stripFrontmatter(")
if i < 0:
    print("console.log('no stripFrontmatter')"); raise SystemExit
depth, j = 0, s.index("{", i)
for k in range(j, len(s)):
    depth += {"{": 1, "}": -1}.get(s[k], 0)
    if depth == 0:
        break
print(s[i:k + 1])
print(r"""
const cases = [
  ["type: Objective\nstatus: active\n\n# T\n\nWhy now.", "T", "Why now."],
  ["---\ntype: Objective\n---\n# T\nbody", "T", "body"],
  ["Plain text only.", "T", "Plain text only."],
];
const bad = cases.filter(([src, title, want]) => stripFrontmatter(src, title).trim() !== want);
console.log(bad.length ? "FAIL " + JSON.stringify(bad.map(c => stripFrontmatter(c[0], c[1]))) : "OK");
""")
PY
)"
  assert_eq "stripFrontmatter drops frontmatter and the repeated title" "$(node -e "$sf" 2>&1)" "OK"
fi
assert_contains "and an empty state that says who writes them" "$html" "project-manager writes"
assert_contains "the knowledge row counts documents by kind" "$html" "s.knowledge && s.knowledge.kinds"


# Inline handlers take agent-written ids and titles as JS string literals. esc() is not enough
# there: the entities decode before the JS parses, so a quote in an id closed the string on a
# page that carries the action token. Every handler argument goes through jsq() instead.
assert_contains "handler arguments are JSON-quoted" "$html" "const jsq = (s) => esc(JSON.stringify("
assert_eq "no inline handler quotes an esc() value" "$(grep -c "'\${esc(" "$PAGE")" "0"
# jiraUrl was local to render() but the task drawer renders outside it: ReferenceError on any
# task with a jira key.
assert_contains "jiraUrl is defined at top level" "$html" "const jiraUrl = (key) => (state && state.jira"
# localStorage throws with site data blocked; a preference must never blank the page.
assert_eq "no bare localStorage call outside the guarded helper" \
  "$(grep 'localStorage\.' "$PAGE" | grep -vc 'try {')" "0"


# The knowledge base was one row inside the collapsed Memory panel, which is not a section.
assert_contains "knowledge has its own section" "$html" 'id="sec-knowledge"'
assert_contains "its documents open in the drawer" "$html" "function showKnowledge(path)"
assert_contains "and the empty state names who fills it" "$html" "cataloguer</code> box"


# A merged PR, or one on a task you closed out, is history: it leaves the open list for its own
# table, so the open list is what still needs a decision. A merged PR the board has not caught
# up with (the task still in review) is history too.
finished="$(python3 - "$REPO_DIR/harness/ui" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import server
def task(tid, status, state):
    return {"path": "projects/p/tasks/%s.md" % tid, "id": tid, "title": tid, "project": "p",
            "status": status, "pr_status": [{"number": 1, "url": "u", "state": state}]}
rows = server.pull_requests([task("open", "in-review", "OPEN"), task("merged", "done", "MERGED"),
                             task("closedout", "done", "OPEN"), task("dropped", "cancelled", "CLOSED"),
                             task("behind", "in-review", "MERGED"), task("unknown", "in-review", "")])
print(" ".join("%s=%s" % (r["id"], r["finished"]) for r in sorted(rows, key=lambda r: r["id"])))
PY
)"
assert_eq "merged, closed and closed-out PRs are finished; open ones are not" "$finished" \
  "behind=True closedout=True dropped=True merged=True open=False unknown=False"
assert_contains "finished PRs have their own tab" "$html" 'data-tab="merged">Merged &amp; closed'
assert_contains "which lists them" "$html" 'setHTML("merged", finished.length ? prTable(finished)'
assert_contains "and counts only the open ones on the tab" "$html" 'n("prscount", open.length)'

# Task ids repeat across projects. Two t4s ran as lead-dev-t4 and lead-dev-t4-2, and the page
# guessed the task from the name: both t4s read "working", and the -2 box belonged to nothing.
# The host's own records say which task a box is on: inflight/<task key> for every dispatch,
# and the task's box field for a box harness do runs.
working="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import hashlib, pathlib, sys, tempfile
sys.path.insert(0, sys.argv[1])
import server
inst = pathlib.Path(tempfile.mkdtemp())
server.INSTANCE, server.HARNESS_STATE, server.SLUG = inst, inst / "state", "x"
(inst / "state" / "inflight").mkdir(parents=True)
def key(path):  # task_key in harness.sh: slug of the stem, then 8 hex of sha1(path)
    return "t4-" + hashlib.sha1(path.encode()).hexdigest()[:8]
(inst / "state" / "inflight" / key("projects/p1/tasks/t4.md")).write_text("claude-box-h-x-lead-dev-t4-2\n")
(inst / "state" / "inflight" / key("projects/p2/tasks/t4.md")).write_text("claude-box-h-x-p2-lead-dev-t4\n")
server.running_boxes = lambda: ["claude-box-h-x-lead-dev-t4-2", "claude-box-h-x-p3-qa-reviewer-t4"]
tasks = [{"path": "projects/%s/tasks/t4.md" % p, "id": "t4", "status": "in-review", "unanswered": [],
          "box": box} for p, box in (("p1", ""), ("p2", ""), ("p3", "claude-box-h-x-p3-qa-reviewer-t4"))]
server.annotate_next_action(tasks)
print(" ".join("%s=%s" % (t["path"].split("/")[1], t["working"]) for t in tasks))
print(server.box_info("claude-box-h-x-p3-qa-reviewer-t4")["role"], server.box_info("claude-box-h-x-lead-dev-t4-2")["role"])
PY2
)"
assert_eq "a box is the working one only for the task the host recorded it on" \
  "$(printf '%s' "$working" | head -1)" "p1=True p2=False p3=True"
assert_eq "and a box name with its project still names its role" \
  "$(printf '%s' "$working" | sed -n 2p)" "qa-reviewer lead-dev"

# Most of a task's drive has no box up: `harness do` waits on CI and the review bots from the
# host. The page saw nobody then, so which PR was being worked was guesswork. The run's claim
# (driving/<task key>) counts too, the row says what is happening, and it comes first.
driven="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import hashlib, pathlib, subprocess, sys, tempfile, time
sys.path.insert(0, sys.argv[1])
import server
inst = pathlib.Path(tempfile.mkdtemp())
server.INSTANCE, server.HARNESS_STATE, server.SLUG = inst, inst / "state", "x"
(inst / "state" / "inflight").mkdir(parents=True)
(inst / "state" / "driving").mkdir(parents=True)
def key(path):
    stem = path.rsplit("/", 1)[-1][:-3]
    return "%s-%s" % (stem, hashlib.sha1(path.encode()).hexdigest()[:8])
def task(project, tid, number):
    return {"path": "projects/%s/tasks/%s.md" % (project, tid), "id": tid, "title": tid,
            "project": project, "status": "in-review", "unanswered": [], "box": "", "qa": "approved",
            "pr_status": [{"number": number, "url": "https://github.com/o/r/pull/%d" % number,
                           "state": "OPEN", "ci": "passing"}]}
quiet, driven_t, boxed, dead = task("p1", "t1", 1), task("p2", "t5", 2), task("p3", "t2", 3), task("p4", "t3", 4)
driver = subprocess.Popen(["bash", "-c", 'exec -a "claude-box harness do --resume" sleep 30'])
time.sleep(0.2)
(inst / "state" / "driving" / key(driven_t["path"])).write_text("%d 1700000000\n" % driver.pid)
(inst / "state" / "driving" / key(dead["path"])).write_text("999999 1700000000\n")
box = "claude-box-h-x-p3-qa-reviewer-t2"
(inst / "state" / "inflight" / key(boxed["path"])).write_text(box + "\n")
server.running_boxes = lambda: [box]
tasks = [quiet, driven_t, boxed, dead]
server.annotate_next_action(tasks)
driver.kill(); driver.wait()
print(" ".join("%s=%s" % (t["id"], t["working"]) for t in tasks))
print(driven_t["doing"], "|", driven_t["doing_since"])
print(boxed["doing"], "|", quiet["doing"], "|", dead["doing"])
print(" ".join("#%s" % r["number"] for r in server.pull_requests(tasks)))
row = [r for r in server.pull_requests(tasks) if r["number"] == 2][0]
print(row["working"], row["doing"], row["doing_since"])
PY2
)"
assert_eq "a task a live harness run drives is being worked, box or not; a dead claim is not" \
  "$(printf '%s' "$driven" | sed -n 1p)" "t1=False t5=True t2=True t3=False"
assert_eq "and says the run is waiting between boxes, since the run took the task" \
  "$(printf '%s' "$driven" | sed -n 2p)" "harness run between boxes: waiting on CI or the review bots | 1700000000"
assert_eq "a box says which role runs; a task nobody works says nothing" \
  "$(printf '%s' "$driven" | sed -n 3p)" "qa-reviewer box running |  | "
assert_eq "PRs being worked come first in the list" "$(printf '%s' "$driven" | sed -n 4p)" "#2 #3 #1 #4"
assert_eq "and their row carries what is happening" "$(printf '%s' "$driven" | sed -n 5p)" \
  "True harness run between boxes: waiting on CI or the review bots 1700000000"

# "Review again" on a task a terminal `harness do` was driving started a second loop: that run
# was waiting on the review bots, so no box was up and the page saw nobody. It now says who
# works the task, and starts nothing.
again="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import hashlib, pathlib, subprocess, sys, tempfile, time, types
sys.path.insert(0, sys.argv[1])
import server
inst = pathlib.Path(tempfile.mkdtemp())
server.INSTANCE, server.HARNESS_STATE, server.STATE, server.SLUG = inst, inst / "state", inst / "cb", "x"
path = "projects/p1/tasks/t5.md"
key = "t5-" + hashlib.sha1(path.encode()).hexdigest()[:8]
(inst / "state" / "driving").mkdir(parents=True)
(inst / "state" / "inflight").mkdir(parents=True)
server.task_by_key = lambda p: {"path": path, "id": "t5", "status": "in-review", "unanswered": [],
                                "box": "", "prs": [{"url": "https://github.com/o/r/pull/1"}]}
server.running_boxes = lambda: []
driver = subprocess.Popen(["bash", "-c", 'exec -a "claude-box harness do --resume --project p1" sleep 30'])
time.sleep(0.2)
(inst / "state" / "driving" / key).write_text("%d %d\n" % (driver.pid, time.time()))
started = []
class Shim:
    def __getattr__(self, name):
        return getattr(subprocess, name)
    @staticmethod
    def Popen(*a, **k):
        started.append(a)
        return types.SimpleNamespace(poll=lambda: None)
server.subprocess = Shim()
held = server.review_again(path)
driver.kill(); driver.wait()
box = "claude-box-h-x-p1-qa-reviewer-t5"
(inst / "state" / "inflight" / key).write_text(box + "\n")
server.running_boxes = lambda: [box]
boxed = server.review_again(path)
server.running_boxes = lambda: []
free = server.review_again(path)
print(held["ok"], "pid %d" % driver.pid in held["output"], "harness do --resume --project p1" in held["output"])
print(boxed["ok"], box in boxed["output"])
print(free["ok"], len(started))
PY2
)"
assert_eq "review again says which harness run already drives the task, and starts nothing" \
  "$(printf '%s' "$again" | sed -n 1p)" "False True True"
assert_eq "and which box already works it" "$(printf '%s' "$again" | sed -n 2p)" "False True"
assert_eq "once nobody works it, it starts one run" "$(printf '%s' "$again" | sed -n 3p)" "True 1"


# A PR the host announced in Slack says so on its row, with the message link when it has one.
announced="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import pathlib, sys, tempfile
sys.path.insert(0, sys.argv[1])
import server
inst = pathlib.Path(tempfile.mkdtemp())
server.HARNESS_STATE = inst / "state"
folder = inst / "state" / "announced"
folder.mkdir(parents=True)
(folder / "o-r-1").write_text("https://alteos.slack.com/archives/CD2J5C2Q6/p1\n")
(folder / "o-r-2").write_text("posted\n")
(folder / "o-r-4").write_text("pending 123 1700000000\n")
(folder / "o-r-5").write_text("unknown no answer from Slack\n")
print("|".join(server.announcement(u) for u in (
    "https://github.com/o/r/pull/1", "https://github.com/o/r/pull/2", "https://github.com/o/r/pull/3",
    "https://github.com/o/r/pull/4", "https://github.com/o/r/pull/5", "not-a-url")))
task = {"path": "projects/p/tasks/t1.md", "id": "t1", "title": "T", "project": "p", "status": "in-review",
        "pr_status": [{"url": "https://github.com/o/r/pull/1", "number": 1, "state": "OPEN"}]}
print(server.pull_requests([task])[0]["announced"])
PY2
)"
assert_eq "an announced PR's record is read by its URL" "$(printf '%s' "$announced" | sed -n 1p)" \
  "https://alteos.slack.com/archives/CD2J5C2Q6/p1|posted||pending 123 1700000000|unknown no answer from Slack|"
assert_eq "and carried on its PR row" "$(printf '%s' "$announced" | sed -n 2p)" \
  "https://alteos.slack.com/archives/CD2J5C2Q6/p1"
assert_contains "the row shows it" "$html" "p.announced"
assert_contains "as announcing while the send runs" "$html" ">announcing<"
assert_contains "and asks you to check Slack when its send is unconfirmed" "$html" ">check Slack<"
assert_contains "the page expects the payload that carries it" "$html" "const API_EXPECTED = 22;"

# --- the page must not spend the GitHub API budget --------------------------------------
# GraphQL is 5000 points an hour per user, shared with the harness and every box. The page
# asked twice a minute about every PR on the panel, merged ones included, from a tab nobody
# was looking at, and the panel ran out.
budget="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import subprocess, sys, time, types
sys.path.insert(0, sys.argv[1])
import server
clock = [1000.0]
class Clock:
    def __getattr__(self, name):
        return getattr(time, name)
    @staticmethod
    def time():
        return clock[0]
server.time = Clock()
calls = []
def run(argv, **k):
    calls.append(argv)
    url = argv[3]
    if "pull/9" in url:
        return types.SimpleNamespace(returncode=1, stdout="",
                                     stderr="GraphQL: API rate limit already exceeded for user ID 1.")
    if argv[1:3] == ["pr", "view"]:
        state = "MERGED" if url.endswith("/1") else "OPEN"
        return types.SimpleNamespace(returncode=0, stdout='{"number": 1, "state": "%s"}' % state, stderr="")
    return types.SimpleNamespace(returncode=0, stdout="[]", stderr="")
class Shim:
    def __getattr__(self, name):
        return getattr(subprocess, name)
    run = staticmethod(run)
server.subprocess = Shim()
merged, live = "https://github.com/o/r/pull/1", "https://github.com/o/r/pull/2"
server.pr_status(merged); server.pr_status(live)
clock[0] += 3600
server.pr_status(merged); server.pr_status(live)
print(sum(merged in c for c in calls), sum(live in c for c in calls))
calls.clear()
limited, other = "https://github.com/o/r/pull/9", "https://github.com/o/r/pull/3"
server.pr_status(limited)
first = len(calls)
paused = server.pr_status(other)
during = len(calls) - first
clock[0] += 301
server.pr_status(other)
print(first, during, len(calls) - first - during, "rate limit" in (paused.get("error") or ""))
PY2
)"
assert_eq "a merged PR is asked about once; an open one again after its minute" \
  "$(printf '%s' "$budget" | sed -n 1p)" "2 4"
assert_eq "a rate-limited answer stops every PR fetch for five minutes, and says so" \
  "$(printf '%s' "$budget" | sed -n 2p)" "1 0 2 True"
assert_contains "a hidden tab does not poll" "$html" "if (document.hidden) return;"
assert_contains "and polls at once when it shows again" "$html" 'document.addEventListener("visibilitychange"'

# --- a merged PR closes its task --------------------------------------------------------
# Nothing marked a task done until the next harness run, so a merged PR sat under "in review"
# on the board. The page already holds each PR's state: it records the merge itself, with no
# extra call to GitHub — and only when actions are on, since a read-only page writes nothing.
merged="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import pathlib, sys, tempfile
sys.path.insert(0, sys.argv[1])
import server
inst = pathlib.Path(tempfile.mkdtemp())
server.INSTANCE = inst
tasks = inst / "projects" / "p" / "tasks"
tasks.mkdir(parents=True)
def doc(name, prs):
    (tasks / name).write_text("---\ntype: Task\ntitle: %s\nx-workflow: in-review\nstatus: active\npr: [ %s ]\n---\n\n# Context\n\nx\n"
                              % (name, ", ".join('"https://github.com/o/r/pull/%d"' % n for n in prs)))
doc("t1.md", [1]); doc("t2.md", [1, 2]); doc("t3.md", [])
state = {1: "MERGED", 2: "OPEN"}
server.pr_status = lambda u: {"url": u, "state": state[int(u.rsplit("/", 1)[1])]}
server.ACTIONS_ENABLED = False
before = {t["id"]: t["status"] for t in server.tasks()}
server.ACTIONS_ENABLED = True
after = {t["id"]: t["status"] for t in server.tasks()}
print(before["t1"], after["t1"], after["t2"], after["t3"])
text = (tasks / "t1.md").read_text()
print("x-workflow: done" in text, "every pull request merged (https://github.com/o/r/pull/1)" in text)
PY2
)"
assert_eq "a task whose PRs all merged is done; a read-only page leaves it" \
  "$(printf '%s' "$merged" | sed -n 1p)" "in-review done in-review in-review"
assert_eq "and the document says so, with the PRs" "$(printf '%s' "$merged" | sed -n 2p)" "True True"

# --- work on it ----------------------------------------------------------------------------
# A blocked task waited hours for someone to type `harness do --retry`. The page starts that
# run for one task, detached, unless another run or box already works it; a task that is done,
# in review or a draft is not the button's.
work="$(python3 - "$REPO_DIR/harness/ui" <<'PY2'
import pathlib, subprocess, sys, tempfile, types
sys.path.insert(0, sys.argv[1])
import server
inst = pathlib.Path(tempfile.mkdtemp())
server.INSTANCE, server.HARNESS_STATE, server.STATE, server.SLUG = inst, inst / "state", inst / "cb", "x"
(inst / "state" / "driving").mkdir(parents=True)
(inst / "state" / "inflight").mkdir(parents=True)
path = "projects/p1/tasks/t6.md"
state = {"status": "blocked"}
server.task_by_key = lambda p: {"path": path, "id": "t6", "status": state["status"], "box": "", "prs": []}
server.running_boxes = lambda: []
started = []
class Shim:
    def __getattr__(self, name):
        return getattr(subprocess, name)
    @staticmethod
    def Popen(*a, **k):
        started.append(a[0])
        return types.SimpleNamespace(poll=lambda: None)
server.subprocess = Shim()
first = server.work_on(path)
again = server.work_on(path)
server.REVIEW_RUNS.clear()
state["status"] = "done"
finished = server.work_on(path)
print(first["ok"], "--retry" in started[0] and "--task" in started[0] and path in started[0])
print(again["ok"], len(started))
print(finished["ok"])
PY2
)"
assert_eq "work on it starts one run of the task with --retry" "$(printf '%s' "$work" | sed -n 1p)" "True True"
assert_eq "and not a second while the first runs" "$(printf '%s' "$work" | sed -n 2p)" "False 1"
assert_eq "a done task is not the button's" "$(printf '%s' "$work" | sed -n 3p)" "False"
assert_contains "the card offers it" "$html" ">work on it<"

# A page action runs the runner with no terminal of its own. If it inherited the terminal the
# dashboard was started from, a sudo password prompt (host IP forwarding on Apple container)
# would land there and hang the request. Its own session = no controlling terminal.
session="$(python3 - "$REPO_DIR/harness/ui" <<'PY3'
import os, sys, tempfile
sys.path.insert(0, sys.argv[1])
import server
stub = os.path.join(tempfile.mkdtemp(), "session-runner")
with open(stub, "w") as f:
    f.write("#!/bin/sh\necho $$ $(ps -o pgid= -p $$)\n")
os.chmod(stub, 0o755)
server.RUNNER, server.ACTIONS_ENABLED = stub, True
pid, pgid = server.do_action("tick", "")["output"].split()
print("own-session" if pid == pgid else "shares the dashboard's session")
PY3
)"
assert_eq "a page action runs in its own session, away from the dashboard's terminal" "$session" "own-session"

summary
