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

summary
