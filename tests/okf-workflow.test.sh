#!/usr/bin/env bash
# OKF v0.3 gives `status` one meaning, lifecycle (draft | stable | deprecated); the board column
# lives in `x-workflow`. The host writes the board column and derives `status` from it, so an
# agent never computes lifecycle by hand, and a board value it still writes into `status` out of
# habit is moved, never lost.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
CB="$REPO_DIR/claude-box"
load_runner

INST="$(make_instance)"
resolve_instance "$INST" >/dev/null 2>&1
T="$INST/projects/demo/tasks"
TICK_DIR="$(mktemp -d)"

doc() {  # doc <file> <type> <frontmatter lines…>
  local f="$1" type="$2"; shift 2
  { printf -- '---\ntype: %s\n' "$type"; printf '%s\n' "$@"; printf -- '---\nbody\n'; } > "$f"
}

# --- the host writes the board column and derives lifecycle --------------------------
for pair in "draft draft" "ready draft" "in-progress draft" "in-review draft" "blocked draft" \
            "done stable" "cancelled deprecated"; do
  set -- $pair
  doc "$T/w.md" Task "x-workflow: draft"
  set_workflow "$T/w.md" "$1"
  assert_eq "a task set to $1 reads $1 on the board" "$(task_status "$T/w.md")" "$1"
  assert_eq "and its status is $2" "$(task_field "$T/w.md" status)" "$2"
done
doc "$T/../project.md" Project "x-workflow: active"
set_workflow "$T/../project.md" done
assert_eq "a done project is stable" "$(task_field "$T/../project.md" status)" "stable"
mkdir -p "$INST/objectives"
doc "$INST/objectives/o.md" Objective "x-workflow: active"
set_workflow "$INST/objectives/o.md" abandoned
assert_eq "an abandoned objective is deprecated" "$(task_field "$INST/objectives/o.md" status)" "deprecated"
rm -f "$T/w.md" "$T/../project.md"

# --- normalise: a board value in status is moved, never overwritten ----------------
doc "$T/t1.md" Task "status: in-review" "target_repo: demo-repo"
doc "$T/t2.md" Task "x-workflow: done" "status: draft" "target_repo: demo-repo"
out="$(board_normalise projects 2>&1)"
assert_eq "a board value left in status moves to x-workflow" "$(task_status "$T/t1.md")" "in-review"
assert_eq "and status becomes its lifecycle" "$(task_field "$T/t1.md" status)" "draft"
assert_eq "a drifted lifecycle is derived again" "$(task_field "$T/t2.md" status)" "stable"
assert_contains "the move is said out loud" "$out" "t1.md"

# --- normalise repairs what it can and reports what it cannot ----------------------
doc "$T/t3.md" Task "x-workflow: ready" "title: a: b" "target_repo: demo-repo"
doc "$T/t4.md" Task "x-workflow: ready" "target_repo: demo-repo" "  stray indented line"
out="$(board_normalise projects 2>&1)"
assert_contains "an unquoted ': ' is quoted" "$(cat "$T/t3.md")" 'title: "a: b"'
assert_eq "and the task still reads" "$(task_status "$T/t3.md")" "ready"
assert_contains "what cannot be repaired is reported with its line" "$out" "invalid frontmatter in projects/demo/tasks/t4.md:5"
assert_contains "and recorded for the dashboard" "$(cat "$INSTANCE_STATE/okf-findings.tsv")" "projects/demo/tasks/t4.md"
rm -f "$T"/t*.md

# --- a panel that does not declare 0.3 is refused ---------------------------------
printf -- '---\nokf_version: "0.1"\n---\n# Panel\n' > "$INST/index.md"
out="$("$CB" harness do "$INST" "anything" 2>&1)"; rc=$?
assert_ok "an unmigrated panel is refused" test "$rc" -ne 0
assert_contains "with the command that fixes it" "$out" "claude-box harness migrate-okf"
printf -- '---\nokf_version: "0.3"\n---\n# Panel\n' > "$INST/index.md"

summary
