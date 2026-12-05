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
doc "$T/t5.md" Task "x-workflow: in-progress" "status: blocked" "target_repo: demo-repo"
out="$(board_normalise projects 2>&1)"
assert_eq "a board value in status wins over an older x-workflow" "$(task_status "$T/t5.md")" "blocked"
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

# --- provenance: generated is stamped only where the author is known -----------------
make_repo demo-repo >/dev/null
cat > "$SANDBOX/hook.sh" <<'HOOK'
#!/usr/bin/env bash
[ -f "$SANDBOX/hook-writes" ] || exit 0
while IFS='|' read -r glob doc op value; do
  [ -n "$glob" ] || continue
  # shellcheck disable=SC2254
  case "$1" in $glob) ;; *) continue ;; esac
  case "$op" in
    __append) printf '%s\n' "$value" >> "$doc" ;;
    __copy)   cp "$value" "$doc" ;;
    __set)    python3 "$OKF_PY" set "$doc" "${value%%=*}" "${value#*=}" ;;
  esac
done < "$SANDBOX/hook-writes"
HOOK
chmod +x "$SANDBOX/hook.sh"
export CLAUDE_BOX_FAKE_HOOK="$SANDBOX/hook.sh" SANDBOX OKF_PY
doc "$T/p1.md" Task "x-workflow: ready" "target_repo: demo-repo"
printf '%s\n' "*-software-engineer-p1|$T/p1.md|__append|a line the box wrote" > "$SANDBOX/hook-writes"
run_role_sync software-engineer projects/demo/tasks/p1.md demo-repo "do it" >/dev/null 2>&1
assert_contains "a box that changes its task document is its author" "$(task_field "$T/p1.md" generated)" "by: software-engineer/sonnet"
doc "$T/p2.md" Task "x-workflow: ready" "target_repo: demo-repo"
: > "$SANDBOX/hook-writes"
run_role_sync software-engineer projects/demo/tasks/p2.md demo-repo "do it" >/dev/null 2>&1
assert_eq "a run that changes only bookkeeping stamps nothing" "$(task_field "$T/p2.md" generated)" ""
doc "$SANDBOX/new-task.md" Task "x-workflow: draft" "target_repo: demo-repo" "acceptance_criteria: [ \"x\" ]"
printf '%s\n' "*-pm-new*|$T/n1.md|__copy|$SANDBOX/new-task.md" > "$SANDBOX/hook-writes"
"$CB" harness new "$INST" "draft something" --repo demo-repo >/dev/null 2>&1
assert_contains "a document the drafting box creates is its own" "$(task_field "$T/n1.md" generated)" "by: project-manager/opus"
doc "$T/q1.md" Task "x-workflow: draft" 'open_questions: [ "Q1: which region?" ]'
mkdir -p "$INSTANCE_STATE"; printf 'octo\n' > "$INSTANCE_STATE/gh-login"
answer_write "$T/q1.md" 1 "eu-central-1" >/dev/null 2>&1
assert_contains "an answer you write is yours" "$(task_field "$T/q1.md" generated)" "by: \"human:octo\""
rm -f "$T"/p*.md "$T"/n1.md "$T"/q1.md
# --- a box that still writes the board column into status is heard -------------------
# lead-dev reports a block the old way and exits 0 with no PR. Read as in-progress, the host
# would return the task to ready and dispatch it again, round after round.
doc "$T/b1.md" Task "x-workflow: ready" "target_repo: demo-repo"
printf '%s\n' "*-software-engineer-b1|$T/b1.md|__set|status=blocked" > "$SANDBOX/hook-writes"
run_role_sync software-engineer projects/demo/tasks/b1.md demo-repo "do it" >/dev/null 2>&1
assert_eq "a block written into status after a run stands" "$(task_status "$T/b1.md")" "blocked"
assert_eq "and status is lifecycle again" "$(task_field "$T/b1.md" status)" "draft"

# In a tick the same move goes through the promotion guard: ready written by a box is reverted.
doc "$T/r1.md" Task "x-workflow: draft" "target_repo: demo-repo"
printf '%s\n' "*-pm*|$T/r1.md|__set|status=ready" > "$SANDBOX/hook-writes"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a promotion written into status by a box is reverted" "$(task_status "$T/r1.md")" "draft"
assert_eq "its status is lifecycle, not the board value" "$(task_field "$T/r1.md" status)" "draft"
assert_contains "and recorded" "$(cat "$INSTANCE_STATE"/ticks/*/violations.tsv 2>/dev/null)" "r1.md"
rm -f "$T"/b1.md "$T"/r1.md


summary
