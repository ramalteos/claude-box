#!/usr/bin/env bash
# A done task's Jira story is closed by the host, and its epic once every issue under it is
# Done in Jira. No real Claude runs here: the host Claude is a fake that prints a canned report.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT

INST="$(make_instance)"
J="$REPO_DIR/harness/jira_close.py"
TAB=$'\t'

doc() {  # doc <path under the panel> <front-matter line>...
  local path="$INST/$1"; shift
  mkdir -p "$(dirname "$path")"
  { printf -- '---\n'; printf '%s\n' "$@"; printf -- '---\n\nBody.\n'; } > "$path"
}

# --- what is pending ------------------------------------------------------------------------
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo/tasks/t1.md "type: Task" "title: One" "x-workflow: done" "jira: DPT-1"
doc projects/demo/tasks/t2.md "type: Task" "title: Two" "x-workflow: done" "jira: DPT-2" 'jira_closed: "2026-12-01"'
doc projects/demo/tasks/t3.md "type: Task" "title: Three" "x-workflow: in-review" "jira: DPT-3"
doc projects/demo/tasks/t4.md "type: Task" "title: Four" "x-workflow: done" "jira: https://x/DPT-4"
doc projects/demo/tasks/t5.md "type: Task" "title: Five" "x-workflow: done" "jira: dpt-5"
doc projects/demo/tasks/t6.md "type: Task" "title: Six" "x-workflow: done"
doc projects/demo/tasks/t7.md "type: Task" "title: Seven" "x-workflow: done" "jira: DPT-7" 'jira_close_tries: "3"'
doc projects/other/project.md "type: Project" "title: Other" "x-workflow: active" "jira_epic: DPT-20" 'jira_epic_tries: "1"'

pending="$(python3 "$J" pending "$INST" projects 3 2>&1)"
assert_eq "only done tasks with one bare key and tries left are pending" \
  "$(printf '%s\n' "$pending" | grep '^story')" "story${TAB}projects/demo/tasks/t1.md${TAB}DPT-1${TAB}DPT-10${TAB}0"
assert_eq "an epic whose last check failed is pending again" \
  "$(printf '%s\n' "$pending" | grep '^epic')" "epic${TAB}DPT-20${TAB}1"
assert_eq "a task path scopes it to that task" "$(python3 "$J" pending "$INST" projects/demo/tasks/t3.md 3 2>&1)" ""

printf '%s\n' "$pending" > "$SANDBOX/pending.tsv"
prompt="$(python3 "$J" prompt versicorp.atlassian.net < "$SANDBOX/pending.tsv" 2>&1)"
for want in versicorp.atlassian.net DPT-1 DPT-10 DPT-20; do
  assert_contains "the prompt names $want" "$prompt" "$want"
done
assert_contains "and forbids anything but a transition" "$prompt" "never create"

# --- reading the report back ----------------------------------------------------------------
report() {  # report <json report> — as `claude -p --output-format json` prints it
  python3 -c 'import json, sys; print(json.dumps({"type": "result", "result": "Done.\n```json\n" + sys.argv[1] + "\n```"}))' "$1"
}
parsed="$(report '{"issues": [{"key": "DPT-1", "result": "closed"}, {"key": "DPT-99", "result": "closed"}],
                   "epics": [{"key": "DPT-10", "result": "open", "open": ["DPT-3"]}]}' \
          | python3 "$J" parse "$SANDBOX/pending.tsv" 2>&1)"
assert_eq "a closed story is reported closed" "$(printf '%s\n' "$parsed" | grep '^issue')" \
  "issue${TAB}projects/demo/tasks/t1.md${TAB}DPT-1${TAB}closed${TAB}"
assert_eq "an unrequested key is ignored" "$(printf '%s\n' "$parsed" | grep -c 'DPT-99')" "0"
assert_eq "an open epic carries what is open" "$(printf '%s\n' "$parsed" | grep "^epic${TAB}DPT-10")" \
  "epic${TAB}DPT-10${TAB}open${TAB}DPT-3"
assert_eq "an epic left out of the report failed" "$(printf '%s\n' "$parsed" | grep "^epic${TAB}DPT-20")" \
  "epic${TAB}DPT-20${TAB}failed${TAB}"

parsed="$(report '{"issues": [{"key": "DPT-1", "result": "maybe"}], "epics": []}' | python3 "$J" parse "$SANDBOX/pending.tsv" 2>&1)"
assert_eq "a result outside the set is a failure" "$(printf '%s\n' "$parsed" | grep '^issue' | cut -f1-4)" \
  "issue${TAB}projects/demo/tasks/t1.md${TAB}DPT-1${TAB}failed"

parsed="$(printf 'not json\n' | python3 "$J" parse "$SANDBOX/pending.tsv" 2>&1)"
assert_eq "no report is a run failure, not a per-key one" \
  "$(printf '%s\n' "$parsed" | wc -l | tr -d ' '):$(printf '%s\n' "$parsed" | cut -f1)" "1:run-failed"

# --- running the host Claude ----------------------------------------------------------------
start=$SECONDS
python3 "$J" exec 1 "$SANDBOX" -- sleep 5 </dev/null >/dev/null 2>&1
rc=$?
assert_eq "exec gives up after its timeout" "$rc:$(( SECONDS - start < 3 ))" "124:1"
python3 "$J" exec 5 "$SANDBOX" -- "$SANDBOX/no-such-claude" </dev/null >/dev/null 2>&1
assert_eq "exec reports a missing binary" "$?" "127"
assert_eq "exec passes stdin through" "$(printf 'hello\n' | python3 "$J" exec 5 "$SANDBOX" -- cat)" "hello"

# --- the projects on an epic ----------------------------------------------------------------
doc projects/demo2/project.md "type: Project" "title: Demo 2" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo2/tasks/a1.md "type: Task" "title: A" "x-workflow: draft"
assert_eq "projects lists every project on an epic" "$(python3 "$J" projects "$INST" DPT-10 2>&1)" \
  "projects/demo/project.md${TAB}0${TAB}0
projects/demo2/project.md${TAB}0${TAB}0"

# --- the host side: run it, apply it ---------------------------------------------------------
CLAUDE_BOX_SOURCE_ONLY=1 . "$REPO_DIR/claude-box"; set +e
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1
TODAY="$(date -u +%Y-%m-%d)"
jira_cfg() {  # jira_cfg <enabled true|false>
  python3 - "$INST/instance.config.json" "$1" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["jira"] = {"enabled": sys.argv[2] == "true", "site": "versicorp.atlassian.net", "project": "DPT"}
json.dump(c, open(sys.argv[1], "w"), indent=2)
PY
}
jira_cfg true
# The fake answers the start-up look (stream-json: one init line naming the tools it loaded)
# and the real run (the canned report) apart, as the CLI would.
cat > "$SANDBOX/claude" <<'FAKE'
#!/usr/bin/env bash
case " $* " in
  *" stream-json "*)
    printf '[%s]\n' "$@" > "$SANDBOX/claude.init.argv"
    tools="$(cat "$SANDBOX/claude.tools" 2>/dev/null || echo mcp__claude_ai_Atlassian_Rovo__getJiraIssue mcp__datadog-mcp__search mcp__blender__render Bash)"
    python3 -c 'import json, sys; print(json.dumps({"type": "system", "subtype": "init", "tools": sys.argv[1:]}))' $tools
    exit 0 ;;
esac
printf '[%s]\n' "$@" > "$SANDBOX/claude.argv"
cat > "$SANDBOX/claude.stdin"
cat "$SANDBOX/claude.out" 2>/dev/null
exit "${FAKE_CLAUDE_EXIT:-0}"
FAKE
chmod +x "$SANDBOX/claude"
export SANDBOX CLAUDE_BOX_HOST_CLAUDE="$SANDBOX/claude"
canned() { report "$1" > "$SANDBOX/claude.out"; }
fresh() { rm -rf "$INST/projects" "$SANDBOX/claude.argv" "$SANDBOX/claude.stdin"; }
notes() { cat "$INST/$1"; }

fresh
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo/tasks/t1.md "type: Task" "title: One" "x-workflow: done" "jira: DPT-1"
canned '{"issues": [{"key": "DPT-1", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "open", "open": ["DPT-3"]}]}'
jira_close_done projects 2>/dev/null
assert_eq "a closed story is recorded on its task" "$(task_field "$INST/projects/demo/tasks/t1.md" jira_closed)" "$TODAY"
assert_contains "and the run was asked about it" "$(cat "$SANDBOX/claude.stdin" 2>/dev/null)" "DPT-1"
argv="$(cat "$SANDBOX/claude.argv" 2>/dev/null)"
assert_contains "the run has no built-in tools" "$argv" $'[--tools]\n[]'
assert_contains "and only the Jira tools" "$argv" "mcp__claude_ai_Atlassian_Rovo__transitionJiraIssue"
assert_contains "on Haiku" "$argv" $'[--model]\n[haiku]'
case "$argv" in *bypassPermissions*) fail "and never bypasses permissions" ;; *) ok "and never bypasses permissions" ;; esac
assert_contains "every other MCP server is left out of the run" "$argv" $'[--disallowedTools]\n[mcp__blender,mcp__datadog-mcp]'
case "$argv" in *--setting-sources*) fail "and your settings load, which is where the connector comes from" ;;
  *) ok "and your settings load, which is where the connector comes from" ;; esac
assert_eq "an open epic changes nothing" "$(task_field "$INST/projects/demo/project.md" jira_epic_closed)" ""

rm -f "$SANDBOX/claude.argv"
jira_close_done projects 2>/dev/null
assert_eq "nothing pending starts nothing" "$(test -e "$SANDBOX/claude.argv" && echo ran || echo none)" "none"

jira_cfg false
doc projects/demo/tasks/t2.md "type: Task" "title: Two" "x-workflow: done" "jira: DPT-2"
jira_close_done projects 2>/dev/null
assert_eq "jira off starts nothing" "$(test -e "$SANDBOX/claude.argv" && echo ran || echo none)" "none"
jira_cfg true

canned '{"issues": [{"key": "DPT-2", "result": "failed", "reason": "no Done transition"}], "epics": [{"key": "DPT-10", "result": "open", "open": ["DPT-2"]}]}'
jira_close_done projects 2>/dev/null
assert_eq "a failed story spends one try" "$(task_field "$INST/projects/demo/tasks/t2.md" jira_close_tries)" "1"
assert_contains "and says why" "$(notes projects/demo/tasks/t2.md)" "no Done transition"
set_task_field "$INST/projects/demo/tasks/t2.md" jira_close_tries 2
jira_close_done projects 2>/dev/null
assert_eq "the last try is counted" "$(task_field "$INST/projects/demo/tasks/t2.md" jira_close_tries)" "3"
assert_contains "and asks a human" "$(notes projects/demo/tasks/t2.md)" "close it by hand"

doc projects/demo/tasks/t3.md "type: Task" "title: Three" "x-workflow: done" "jira: DPT-3"
FAKE_CLAUDE_EXIT=1 jira_close_done projects 2>/dev/null
rc=$?
assert_eq "a failed run spends no try" "$rc:$(task_field "$INST/projects/demo/tasks/t3.md" jira_close_tries)" "0:"
CLAUDE_BOX_HOST_CLAUDE=/nonexistent/claude jira_close_done projects 2>/dev/null
rc=$?
assert_eq "nor does a missing Claude" "$rc:$(task_field "$INST/projects/demo/tasks/t3.md" jira_close_tries)" "0:"

# No Atlassian connector in the host's Claude: nothing is asked of a model and no try is spent.
echo "mcp__datadog-mcp__search Bash" > "$SANDBOX/claude.tools"; rm -f "$SANDBOX/claude.argv"
jira_close_done projects 2>"$SANDBOX/jira.err"
rc=$?
assert_eq "no connector starts no run and spends no try" \
  "$rc:$(test -e "$SANDBOX/claude.argv" && echo ran || echo none):$(task_field "$INST/projects/demo/tasks/t3.md" jira_close_tries)" "0:none:"
assert_contains "and says the connector is missing" "$(cat "$SANDBOX/jira.err")" "connector"
rm -f "$SANDBOX/claude.tools"

# A closed epic finishes every project on it whose tasks are all done or cancelled.
fresh
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo/tasks/t1.md "type: Task" "title: One" "x-workflow: done" "jira: DPT-1"
doc projects/demo/tasks/t9.md "type: Task" "title: Nine" "x-workflow: cancelled"
doc projects/demo2/project.md "type: Project" "title: Demo 2" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo2/tasks/a1.md "type: Task" "title: A" "x-workflow: draft"
canned '{"issues": [{"key": "DPT-1", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "closed", "open": []}]}'
jira_close_done projects 2>/dev/null
assert_eq "a closed epic is recorded on every project carrying it" \
  "$(task_field "$INST/projects/demo/project.md" jira_epic_closed):$(task_field "$INST/projects/demo2/project.md" jira_epic_closed)" "$TODAY:$TODAY"
assert_eq "a finished project on it is done" "$(task_field "$INST/projects/demo/project.md" x-workflow)" "done"
assert_contains "and says why" "$(notes projects/demo/project.md)" "epic DPT-10 is Done in Jira"
assert_eq "an unfinished one keeps its place" "$(task_field "$INST/projects/demo2/project.md" x-workflow)" "active"

# An epic check that failed is retried on the next pass, with no story left to close.
fresh
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo/tasks/t1.md "type: Task" "title: One" "x-workflow: done" "jira: DPT-1"
canned '{"issues": [{"key": "DPT-1", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "failed", "open": []}]}'
jira_close_done projects 2>/dev/null
assert_eq "a failed epic check spends one try" "$(task_field "$INST/projects/demo/project.md" jira_epic_tries)" "1"
rm -f "$SANDBOX/claude.stdin"
canned '{"issues": [], "epics": [{"key": "DPT-10", "result": "closed", "open": []}]}'
jira_close_done projects 2>/dev/null
assert_contains "and the next pass asks again" "$(cat "$SANDBOX/claude.stdin" 2>/dev/null)" "DPT-10"
assert_eq "and records it closed" "$(task_field "$INST/projects/demo/project.md" jira_epic_closed)" "$TODAY"

# Where it runs: every way a task becomes done reaches it.
H="$REPO_DIR/harness/harness.sh"
assert_ok "the do loop closes the story when the PR merges" grep -q 'reflect_merged "\$doc"; then jira_close_done' "$H"
assert_ok "resume closes what is pending" bash -c 'sed -n "/^board_normalise()/,/^}/p" "$1" | grep -q jira_close_done' _ "$H"
assert_ok "a tick closes what the project-manager finished" bash -c 'sed -n "/^tick_body()/,/^}/p" "$1" | grep -q "jira_close_done projects"' _ "$H"

summary
