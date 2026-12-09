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
assert_eq "only done tasks with a key and tries left are pending, a lowercase key read as its key" \
  "$(printf '%s\n' "$pending" | grep '^story')" "story${TAB}projects/demo/tasks/t1.md${TAB}DPT-1${TAB}DPT-10${TAB}0
story${TAB}projects/demo/tasks/t5.md${TAB}DPT-5${TAB}DPT-10${TAB}0"
assert_eq "a value that names no key is pending a note" "$(printf '%s\n' "$pending" | grep '^skip')" \
  "skip${TAB}projects/demo/tasks/t4.md${TAB}https://x/DPT-4"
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
assert_eq "a closed story is reported closed" "$(printf '%s\n' "$parsed" | grep '^issue.*t1.md')" \
  "issue${TAB}projects/demo/tasks/t1.md${TAB}DPT-1${TAB}closed${TAB}"
assert_eq "an unrequested key is ignored" "$(printf '%s\n' "$parsed" | grep -c 'DPT-99')" "0"
assert_eq "an open epic carries what is open" "$(printf '%s\n' "$parsed" | grep "^epic${TAB}DPT-10")" \
  "epic${TAB}DPT-10${TAB}open${TAB}DPT-3"
assert_eq "an epic left out of the report failed" "$(printf '%s\n' "$parsed" | grep "^epic${TAB}DPT-20")" \
  "epic${TAB}DPT-20${TAB}failed${TAB}"

parsed="$(report '{"issues": [{"key": "DPT-1", "result": "maybe"}], "epics": []}' | python3 "$J" parse "$SANDBOX/pending.tsv" 2>&1)"
assert_eq "a result outside the set is a failure" "$(printf '%s\n' "$parsed" | grep '^issue.*t1.md' | cut -f1-4)" \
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
    if [ -n "${FAKE_INIT_FAIL:-}" ]; then echo "Not logged in · Please run /login" >&2; exit 1; fi
    tools="$(cat "$SANDBOX/claude.tools" 2>/dev/null || { for t in getJiraIssue getTransitionsForJiraIssue transitionJiraIssue \
               searchJiraIssuesUsingJql getAccessibleAtlassianResources; do printf 'mcp__claude_ai_Atlassian_Rovo__%s ' "$t"; done
             echo mcp__datadog-mcp__search mcp__blender__render Bash; })"
    python3 -c 'import json, sys; print(json.dumps({"type": "system", "subtype": "init", "tools": sys.argv[1:]}))' $tools
    exit 0 ;;
esac
printf '[%s]\n' "$@" > "$SANDBOX/claude.argv"
cat > "$SANDBOX/claude.stdin"
[ -n "${FAKE_CLAUDE_RM:-}" ] && rm -f "$FAKE_CLAUDE_RM"
cat "$SANDBOX/claude.out" 2>/dev/null
exit "${FAKE_CLAUDE_EXIT:-0}"
FAKE
chmod +x "$SANDBOX/claude"
export SANDBOX CLAUDE_BOX_HOST_CLAUDE="$SANDBOX/claude"
canned() { report "$1" > "$SANDBOX/claude.out"; }
fresh() { rm -rf "$INST/projects" "$SANDBOX/claude.argv" "$SANDBOX/claude.stdin" "$INSTANCE_STATE/jira"; }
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

# --- final review fixes ------------------------------------------------------------------------
# The last story closes in the same run that checks the epic: the epic's "open" list is only
# what this run just closed (parallel calls, a lagging search index). Checked again next pass.
fresh
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo/tasks/t1.md "type: Task" "title: One" "x-workflow: done" "jira: DPT-1"
doc projects/demo/tasks/t2.md "type: Task" "title: Two" "x-workflow: done" "jira: DPT-2"
python3 "$J" pending "$INST" projects 3 > "$SANDBOX/pending.tsv"
parsed="$(report '{"issues": [{"key": "DPT-1", "result": "closed"}, {"key": "DPT-2", "result": "already"}], "epics": [{"key": "DPT-10", "result": "open", "open": ["DPT-1", "DPT-2"]}]}' | python3 "$J" parse "$SANDBOX/pending.tsv")"
assert_eq "an epic held open only by stories this run closed is checked again" \
  "$(printf '%s\n' "$parsed" | grep '^epic' | cut -f1-3)" "epic${TAB}DPT-10${TAB}failed"
parsed="$(report '{"issues": [{"key": "DPT-1", "result": "closed"}, {"key": "DPT-2", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "open", "open": ["DPT-1", "DPT-30"]}]}' | python3 "$J" parse "$SANDBOX/pending.tsv")"
assert_eq "an epic with other open issues stays open, without the ones just closed" \
  "$(printf '%s\n' "$parsed" | grep '^epic')" "epic${TAB}DPT-10${TAB}open${TAB}DPT-30"

# What the model reads back from Jira never reaches a task's notes raw.
parsed="$(report "{\"issues\": [{\"key\": \"DPT-1\", \"result\": \"failed\", \"reason\": \"\\u001b[31m$(printf 'x%.0s' $(seq 1 400))\"}], \"epics\": []}" | python3 "$J" parse "$SANDBOX/pending.tsv")"
reason="$(printf '%s\n' "$parsed" | grep "DPT-1${TAB}failed" | cut -f5)"
assert_eq "a reason carries no control characters and is capped" \
  "$(printf '%s' "$reason" | LC_ALL=C grep -c $'\x1b'):$([ "${#reason}" -le 200 ] && echo capped || echo "${#reason}")" "0:capped"

# One pass carries at most a batch of stories; the rest wait for the next one.
fresh
for i in 1 2 3 4 5 6 7 8 9 10; do doc "projects/demo/tasks/b$i.md" "type: Task" "title: B$i" "x-workflow: done" "jira: DPT-$((100 + i))"; done
assert_eq "a pass carries at most eight stories" "$(python3 "$J" pending "$INST" projects 3 | grep -c '^story')" "8"

# A project with no tasks yet is not finished because an epic it shares closed.
doc projects/fresh/project.md "type: Project" "title: Fresh" "x-workflow: active" "jira_epic: DPT-77"
assert_eq "a project with no tasks is not finished" "$(python3 "$J" projects "$INST" DPT-77 | cut -f2)" "0"

# The prompt picks the right Done and touches nothing it was not given.
prompt="$(printf 'story\tprojects/demo/tasks/t1.md\tDPT-1\tDPT-10\t0\n' | python3 "$J" prompt versicorp.atlassian.net)"
assert_contains "the prompt prefers a status named Done" "$prompt" 'named "Done"'
assert_contains "and never a won't-do" "$prompt" "Won't Do"
assert_contains "and transitions only the keys it lists" "$prompt" "only the keys listed"
assert_contains "and closes stories before it checks epics" "$prompt" "only after every story"

# The guard: a transition of a key outside the batch, or one that also writes fields, is refused
# by a hook, whatever the model was talked into.
printf 'story\tprojects/demo/tasks/t1.md\tDPT-1\tDPT-10\t0\n' > "$SANDBOX/pending.tsv"
guard() { printf '%s' "$1" | python3 "$J" guard "$SANDBOX/pending.tsv" >/dev/null 2>&1; echo $?; }
call() { printf '{"tool_name": "mcp__claude_ai_Atlassian_Rovo__transitionJiraIssue", "tool_input": %s}' "$1"; }
assert_eq "the guard lets a batch story through" "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "31"}}')")" "0"
assert_eq "and the batch's epic" "$(guard "$(call '{"issueIdOrKey": "DPT-10", "transition": {"id": "31"}}')")" "0"
assert_eq "the guard refuses a key outside the batch" "$(guard "$(call '{"issueIdOrKey": "DPT-3", "transition": {"id": "31"}}')")" "2"
assert_eq "and a transition that writes fields too" \
  "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "31"}, "update": {"comment": [{"add": {"body": "x"}}]}}')")" "2"
assert_eq "and anything it cannot read" "$(guard 'not json')" "2"
# A workflow whose Done-category transition needs a Resolution (DPT's "Closed") gets exactly
# Resolution Done, and no other field rides along.
assert_eq "the guard lets Resolution Done through" \
  "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "12"}, "fields": {"resolution": {"name": "Done"}}}')")" "0"
assert_eq "but not another resolution" \
  "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "12"}, "fields": {"resolution": {"name": "Won'"'"'t Do"}}}')")" "2"
assert_eq "nor a resolution by id" \
  "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "12"}, "fields": {"resolution": {"id": "10000"}}}')")" "2"
assert_eq "nor another field next to it" \
  "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "12"}, "fields": {"resolution": {"name": "Done"}, "assignee": {"id": "x"}}}')")" "2"
assert_eq "nor an update next to it" \
  "$(guard "$(call '{"issueIdOrKey": "DPT-1", "transition": {"id": "12"}, "fields": {"resolution": {"name": "Done"}}, "update": {"comment": [{"add": {"body": "x"}}]}}')")" "2"
assert_contains "the prompt says how to set a required Resolution" \
  "$(printf 'story\tprojects/demo/tasks/t1.md\tDPT-1\n' | python3 "$J" prompt https://example.atlassian.net)" '{"resolution": {"name": "Done"}}'

# The host side: the guard is wired in, the connector's other tools are left out, and a connector
# that only offers to sign in is no connector.
fresh
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10"
doc projects/demo/tasks/t1.md "type: Task" "title: One" "x-workflow: done" "jira: DPT-1"
JT="getJiraIssue getTransitionsForJiraIssue transitionJiraIssue searchJiraIssuesUsingJql getAccessibleAtlassianResources"
echo "$(for t in $JT createJiraIssue; do printf 'mcp__claude_ai_Atlassian_Rovo__%s ' "$t"; done) mcp__blender__render" > "$SANDBOX/claude.tools"
canned '{"issues": [{"key": "DPT-1", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "open", "open": ["DPT-30"]}]}'
jira_close_done projects 2>/dev/null
argv="$(cat "$SANDBOX/claude.argv" 2>/dev/null)"
assert_contains "the connector's other tools are left out of the run" "$argv" "mcp__claude_ai_Atlassian_Rovo__createJiraIssue"
assert_contains "the run carries the guard" "$argv" "[--settings]"
assert_contains "and a turn cap" "$argv" "[--max-turns]"
echo "mcp__claude_ai_Atlassian_Rovo__authenticate mcp__claude_ai_Atlassian_Rovo__complete_authentication" > "$SANDBOX/claude.tools"
doc projects/demo/tasks/t2.md "type: Task" "title: Two" "x-workflow: done" "jira: DPT-2"
rm -f "$SANDBOX/claude.argv"
jira_close_done projects 2>/dev/null
assert_eq "a connector that needs signing in starts no run and spends no try" \
  "$(test -e "$SANDBOX/claude.argv" && echo ran || echo none):$(task_field "$INST/projects/demo/tasks/t2.md" jira_close_tries)" "none:"
rm -f "$SANDBOX/claude.tools"

# Never stops the caller, under the runner's own set -euo pipefail.
out="$(bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set -euo pipefail; resolve_instance "$2" >/dev/null 2>&1
  CLAUDE_BOX_JIRA_MAX_TRIES=x jira_close_done projects 2>/dev/null; echo carried-on' _ "$REPO_DIR/claude-box" "$INST" 2>&1)"
assert_contains "a bad setting never stops the caller" "$out" "carried-on"
canned '{"issues": [{"key": "DPT-2", "result": "failed", "reason": "x"}], "epics": [{"key": "DPT-10", "result": "failed", "open": []}]}'
out="$(FAKE_CLAUDE_RM="$INST/projects/demo/tasks/t2.md" bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set -euo pipefail; resolve_instance "$2" >/dev/null 2>&1
  jira_close_done projects 2>/dev/null; echo carried-on' _ "$REPO_DIR/claude-box" "$INST" 2>&1)"
assert_contains "nor does a task moved away during the run" "$out" "carried-on"

# --- the rest of the review's list ------------------------------------------------------------
# A key written as a Jira link or in lowercase is still the key.
fresh
doc projects/demo/tasks/u1.md "type: Task" "title: U1" "x-workflow: done" "jira: https://versicorp.atlassian.net/browse/DPT-44"
assert_eq "a Jira link is read as its key" "$(python3 "$J" pending "$INST" projects 3 | grep '^story' | cut -f3)" "DPT-44"

# A jira: value that names no single key is said once, not skipped in silence forever.
fresh
doc projects/demo/tasks/u2.md "type: Task" "title: U2" "x-workflow: done" "jira: DPT-1, DPT-2"
jira_close_done projects 2>/dev/null
jira_close_done projects 2>/dev/null
assert_eq "a jira value with no single key is said once" \
  "$(grep -c 'not one Jira key' "$INST/projects/demo/tasks/u2.md"):$(test -e "$SANDBOX/claude.argv" && echo ran || echo none)" "1:none"

# An issue already Done is recorded the same as one this run closed.
fresh
doc projects/demo/tasks/u3.md "type: Task" "title: U3" "x-workflow: done" "jira: DPT-3"
canned '{"issues": [{"key": "DPT-3", "result": "already"}], "epics": []}'
jira_close_done projects 2>"$SANDBOX/jira.err"
assert_eq "an issue already Done is recorded closed" "$(task_field "$INST/projects/demo/tasks/u3.md" jira_closed)" "$TODAY"
assert_contains "and the run says so" "$(cat "$SANDBOX/jira.err")" "was already Done"

# An epic that runs out of tries asks a human, once, and stops counting.
fresh
doc projects/demo/project.md "type: Project" "title: Demo" "x-workflow: active" "jira_epic: DPT-10" 'jira_epic_tries: "2"'
doc projects/demo/tasks/u4.md "type: Task" "title: U4" "x-workflow: done" "jira: DPT-4"
doc projects/demo/tasks/u5.md "type: Task" "title: U5" "x-workflow: done" "jira: DPT-5"
canned '{"issues": [{"key": "DPT-4", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "failed", "open": []}]}'
CLAUDE_BOX_JIRA_BATCH=1 jira_close_done projects 2>/dev/null
canned '{"issues": [{"key": "DPT-5", "result": "closed"}], "epics": [{"key": "DPT-10", "result": "failed", "open": []}]}'
CLAUDE_BOX_JIRA_BATCH=1 jira_close_done projects 2>/dev/null
assert_eq "an epic out of tries asks a human once and stops counting" \
  "$(task_field "$INST/projects/demo/project.md" jira_epic_tries):$(grep -c 'close it by hand' "$INST/projects/demo/project.md")" "3:1"

# A CLI that stops before it starts says why, rather than "timed out".
fresh
doc projects/demo/tasks/u6.md "type: Task" "title: U6" "x-workflow: done" "jira: DPT-6"
FAKE_INIT_FAIL=1 jira_close_done projects 2>"$SANDBOX/jira.err"
err="$(cat "$SANDBOX/jira.err")"
assert_contains "a CLI that stops before it starts says why" "$err" "Not logged in"
case "$err" in *"timed out"*) fail "and not that it timed out" ;; *) ok "and not that it timed out" ;; esac

# The start-up look ends the CLI the way a terminal would: its own end-of-session hooks run, and
# nothing it started is left behind.
cat > "$SANDBOX/claude-term" <<'FAKE'
#!/usr/bin/env bash
sleep 30 & echo $! > "$SANDBOX/child.pid"
trap 'echo ended > "$SANDBOX/ended"; exit 0' TERM
python3 -c 'import json; print(json.dumps({"type": "system", "subtype": "init", "tools": ["mcp__p__a"]}), flush=True)'
while :; do sleep 1; done
FAKE
chmod +x "$SANDBOX/claude-term"; rm -f "$SANDBOX/ended" "$SANDBOX/child.pid"
python3 "$J" others p "a" 20 "$SANDBOX" -- "$SANDBOX/claude-term" >/dev/null 2>&1
sleep 1
assert_eq "the start-up look lets the CLI end its session" "$(cat "$SANDBOX/ended" 2>/dev/null)" "ended"
assert_eq "and leaves nothing it started running" \
  "$(kill -0 "$(cat "$SANDBOX/child.pid" 2>/dev/null || echo 999999)" 2>/dev/null && echo alive || echo gone)" "gone"

# One pass at a time per panel: a tick and harness do never run it together.
fresh
doc projects/demo/tasks/u7.md "type: Task" "title: U7" "x-workflow: done" "jira: DPT-7"
canned '{"issues": [{"key": "DPT-7", "result": "closed"}], "epics": []}'
sleep 30 & holder=$!
mkdir -p "$INSTANCE_STATE/jira/lock"; echo "$holder" > "$INSTANCE_STATE/jira/lock/pid"
rm -f "$SANDBOX/claude.init.argv"
jira_close_done projects 2>/dev/null
assert_eq "a pass waits out another one running" "$(test -e "$SANDBOX/claude.init.argv" && echo ran || echo none)" "none"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
jira_close_done projects 2>/dev/null
assert_eq "and takes over a lock its holder left behind" \
  "$(task_field "$INST/projects/demo/tasks/u7.md" jira_closed):$(test -e "$INSTANCE_STATE/jira/lock" && echo held || echo free)" "$TODAY:free"

# A run that keeps failing pauses for an hour after three in a row, instead of every pass.
fresh; rm -rf "$INSTANCE_STATE/jira"
doc projects/demo/tasks/u8.md "type: Task" "title: U8" "x-workflow: done" "jira: DPT-8"
for i in 1 2 3; do FAKE_CLAUDE_EXIT=1 jira_close_done projects 2>/dev/null; done
rm -f "$SANDBOX/claude.init.argv"
FAKE_CLAUDE_EXIT=1 jira_close_done projects 2>"$SANDBOX/jira.err"
assert_eq "three failed runs in a row pause the next" "$(test -e "$SANDBOX/claude.init.argv" && echo ran || echo none)" "none"
assert_contains "and say for how long" "$(cat "$SANDBOX/jira.err")" "paused"
printf '3 %s\n' "$(( $(date +%s) - 7200 ))" > "$INSTANCE_STATE/jira/run-failures"
canned '{"issues": [{"key": "DPT-8", "result": "closed"}], "epics": []}'
jira_close_done projects 2>/dev/null
assert_eq "an hour later it runs, and a good run clears the count" \
  "$(task_field "$INST/projects/demo/tasks/u8.md" jira_closed):$(test -e "$INSTANCE_STATE/jira/run-failures" && echo kept || echo cleared)" "$TODAY:cleared"

# The docs say who writes what.
assert_ok "the schema lists the host's Jira fields" bash -c 'grep -q "^jira_closed:" "$1" && grep -q "^jira_epic_closed:" "$1"' _ "$REPO_DIR/harness/template/SCHEMA.md"
assert_ok "the project-manager leaves Done to the host" grep -q "the host closes" "$REPO_DIR/harness/roles/project-manager.md"

# The first pass has no failure record yet, and says nothing about it.
fresh
doc projects/demo/tasks/u9.md "type: Task" "title: U9" "x-workflow: done" "jira: DPT-9"
canned '{"issues": [{"key": "DPT-9", "result": "closed"}], "epics": []}'
jira_close_done projects 2>"$SANDBOX/jira.err"
case "$(cat "$SANDBOX/jira.err")" in
  *"No such file"*) fail "a first pass prints no missing-file error" "$(cat "$SANDBOX/jira.err")" ;;
  *) ok "a first pass prints no missing-file error" ;;
esac

summary
