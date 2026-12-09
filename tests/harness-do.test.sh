#!/usr/bin/env bash
# `harness do` drives one request to completion. What is tested here is the CONTROL FLOW
# — which box runs next, and when it stops — using a hook that simulates what each role
# writes. Whether a real agent writes good code is not something a test can assert.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
CB="$REPO_DIR/claude-box"
unset CLAUDE_BOX_SOURCE_ONLY

INST="$(make_instance)"
make_repo demo-repo >/dev/null
# our own roles, since the pipeline routes to lead-dev
for r in lead-dev; do
  cat > "$INST/.claude/agents/$r.md" <<EOF
---
name: $r
description: fixture
---
PERSONA-MARKER-$r
EOF
done
python3 - "$INST/instance.config.json" <<'CFG'
import json, sys
c = json.load(open(sys.argv[1]))
c["roles"] = ["project-manager", "lead-dev", "qa-reviewer"]
c["roleTiers"]["lead-dev"] = "standard"
c["roleEffort"]["lead-dev"] = "high"
json.dump(c, open(sys.argv[1], "w"), indent=2)
CFG

TASK_DIR="$INST/projects/auto/tasks"
mkdir -p "$TASK_DIR"

# The hook plays every role in sequence, driven by the box name.
cat > "$SANDBOX/hook.sh" <<'HOOKEOF'
#!/usr/bin/env bash
name="$1"; T="$TASK_DIR/t1.md"
[ -f "$SANDBOX/qa-asked" ] && OPEN_Q='[ "Q1 (qa): criteria 6-7 contradict criterion 1; accept or reword them?" ]'
write() { rr="$(awk -F': *' '/^review_round:/{print $2;exit}' "$T" 2>/dev/null)"
cat > "$T" <<EOF
---
type: Task
review_round: ${rr:-0}
x-workflow: $1
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "it works" ]
open_questions: $OPEN_Q
pr: [ $2 ]
qa: $3
---
EOF
}
case "$name" in
  *-pm-fold*)     # plays the project-manager folding answers in: the answered entries go away
                  for f in "$TASK_DIR"/*.md; do
                    grep -q ' --- ' "$f" && python3 "$OKF" set "$f" open_questions '[ ]'
                  done ;;
  *-pm-new*)      write draft "" "" ;;
  *lead-dev*)     if [ -f "$SANDBOX/second-round" ]; then write in-review '"https://github.com/o/demo-repo/pull/7"' ""
                  else write in-review '"https://github.com/o/demo-repo/pull/7"' ""; fi ;;
  *qa-reviewer*)  if [ -f "$SANDBOX/qa-asks" ]; then
                    : > "$SANDBOX/qa-asked"
                    OPEN_Q='[ "Q1 (qa): criteria 6-7 contradict criterion 1; accept or reword them?" ]'
                    write in-review '"https://github.com/o/demo-repo/pull/7"' changes-requested
                  elif [ -f "$SANDBOX/reject-once" ] && [ ! -f "$SANDBOX/second-round" ]; then
                    : > "$SANDBOX/second-round"
                    write in-progress '"https://github.com/o/demo-repo/pull/7"' changes-requested
                  else
                    write in-review '"https://github.com/o/demo-repo/pull/7"' approved
                  fi ;;
esac
HOOKEOF
chmod +x "$SANDBOX/hook.sh"
export CLAUDE_BOX_FAKE_HOOK="$SANDBOX/hook.sh" TASK_DIR SANDBOX OPEN_Q="" OKF="$REPO_DIR/harness/okf.py"

# --- gated: stops at promotion, and says what to do ---------------------------
out="$("$CB" harness do "$INST" "make it work" --repo demo-repo 2>&1)"; code=$?
assert_contains "gated stops before implementing" "$out" "promotion is yours"
assert_eq "gated exits 3 so a script can tell" "$code" "3"
assert_fails "gated never launched an implementer" grep -q 'lead-dev' "$CLAUDE_BOX_FAKE_STATE/argv.log"

# --- promote: draft -> implement -> review -> stop at merge -------------------
rm -f "$TASK_DIR"/*.md "$SANDBOX/second-round"; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
"$CB" harness autonomy promote -y --panel "$INST" >/dev/null 2>&1
out="$("$CB" harness do "$INST" "make it work" --repo demo-repo 2>&1)"
argv="$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")"
assert_contains "it drafts first"        "$argv" "-pm-new"
assert_contains "then implements"        "$argv" "-lead-dev-t1"
assert_contains "then reviews"           "$argv" "-qa-reviewer-t1"
assert_contains "and stops at the merge" "$out"  "merging is still yours"
assert_eq "the task ends in-review" "$(awk -F': *' '/^x-workflow:/{print $2;exit}' "$TASK_DIR/t1.md")" "in-review"

# --- a rejected review sends it back, bounded by --max-rounds ------------------
rm -f "$TASK_DIR"/*.md "$SANDBOX/second-round"; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
: > "$SANDBOX/reject-once"
out="$("$CB" harness do "$INST" "make it work" --repo demo-repo --max-rounds 2 2>&1)"
devs="$(grep -c -- '-lead-dev-t1' "$CLAUDE_BOX_FAKE_STATE/argv.log" || true)"
if [ "$devs" -ge 2 ]; then ok "changes-requested sends it back to the implementer"; else fail "changes-requested sends it back to the implementer" "implementer ran $devs time(s)"; fi
assert_contains "the rejection is reported" "$out" "sending it back"
rm -f "$SANDBOX/reject-once" "$SANDBOX/second-round"

# --- a question qa puts to you ends the review rounds until you answer ----------
# qa's only blocker was a question for the human; lead-dev had nothing to change, and the same
# head was reviewed and commented on nine times. One send-back still lets lead-dev fix whatever
# else qa found; after that nothing is reviewed again until the question is answered.
boxes() { grep -cE -- "^claude-box-h-[^/]*-$1-t1(-[0-9]+)?\$" "$CLAUDE_BOX_FAKE_STATE/argv.log" || true; }
rm -f "$TASK_DIR"/*.md "$SANDBOX/second-round" "$SANDBOX/qa-asked"; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
: > "$SANDBOX/qa-asks"
out="$("$CB" harness do "$INST" "make it work" --repo demo-repo --max-rounds 5 2>&1)"
reviews="$(boxes qa-reviewer)"
devs="$(boxes lead-dev)"
assert_eq "a question from qa is reviewed once, not once per round" "$reviews" "1"
assert_eq "and lead-dev gets one send-back for the rest of the findings" "$devs" "2"
assert_contains "the run says it waits on your answer" "$out" "waiting on your answer"
assert_contains "and how to give it" "$out" "harness answer"
assert_eq "the task keeps its own review round" "$(python3 "$REPO_DIR/harness/okf.py" get "$TASK_DIR/t1.md" review_round)" "1"
assert_contains "and qa is told which round it is" "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "(round 1)"
out="$("$CB" harness do "$INST" --resume --max-rounds 5 2>&1)"
reviews="$(boxes qa-reviewer)"
assert_eq "a resume with the question still open does not review again" "$reviews" "1"
rm -f "$SANDBOX/qa-asks" "$SANDBOX/qa-asked"

# --- an open question stops the pipeline: nothing downstream can answer it -----
rm -f "$TASK_DIR"/*.md; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
OPEN_Q='[ "Q1: which region?" ]' out="$("$CB" harness do "$INST" "make it work" --repo demo-repo 2>&1)"; code=$?
assert_contains "an open question halts it" "$out" "waiting on you"
assert_contains "it points at the answering command" "$out" "harness answer"
assert_contains "it prints a path you can actually open" "$out" "$INST/projects/"
assert_eq "and exits 2" "$code" "2"
assert_fails "no implementer ran" grep -q 'lead-dev' "$CLAUDE_BOX_FAKE_STATE/argv.log"

# --- answers must be folded in before anything is promoted --------------------
# An answered question still occupies its entry, and the host refuses to promote while any
# entry remains. A resume that skipped the project-manager would stall forever — and an
# answer that says "skip this" must be able to cancel the task, not become built work.
rm -f "$TASK_DIR"/*.md
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-fold"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
cat > "$TASK_DIR/t7.md" <<'EOF'
---
type: Task
x-workflow: draft
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "it works" ]
open_questions: [
  "Q1: which region? --- eu-central-1"
]
pr: [ ]
---
EOF
out="$("$CB" harness do "$INST" --resume 2>&1)"
assert_contains "resume folds answers in first" "$out" "folding in your answers"
assert_ok "the fold-in runs a project-manager box" \
  wait_for_text "$CLAUDE_BOX_FAKE_STATE/argv.log" "-pm-fold"
assert_contains "the fold-in instruction says to clear the entry" \
  "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "DELETE that entry from open_questions"
assert_contains "and to cancel work the human declined" \
  "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "Do not implement work the human declined"
assert_contains "and never to promote" \
  "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "Do NOT set any task to ready"

# --- a task blocked on your question moves again once you answer it -------------
# t2, t4 and t5 sat blocked with every question answered: resume skipped blocked tasks whose
# reason a role gave, so the fold never ran, and a folded task stayed blocked anyway.
rm -f "$TASK_DIR"/*.md
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-unblock"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
cat > "$TASK_DIR/t8.md" <<'EOF'
---
type: Task
x-workflow: blocked
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "it works" ]
open_questions: [ "Q1 (qa): accept criterion 6 as reworded? --- accept" ]
pr: [ "https://github.com/o/demo-repo/pull/8" ]
blocked_reason: "Q1: the human must accept or reword criterion 6"
---
EOF
out="$("$CB" harness do "$INST" --resume 2>&1)"
assert_contains "a blocked task with your answers is folded in" "$out" "folding in your answers"
assert_eq "and moves again: back in review, since its PR is open" \
  "$(python3 "$REPO_DIR/harness/okf.py" get "$TASK_DIR/t8.md" x-workflow)" "in-review"
assert_eq "its block is cleared" "$(python3 "$REPO_DIR/harness/okf.py" get "$TASK_DIR/t8.md" blocked_reason)" ""
assert_contains "and the run says so" "$out" "unblocked"
rm -f "$TASK_DIR"/t8.md

# --- the host creates the worktree, in the right place -------------------------
# A role that made its own worktree put it at <repo>/_wt/... — inside the monorepo — which
# turned six thousand files into untracked changes on the human's main branch. The path,
# the base and the branch name are facts the host knows; it issues the command now.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-wt"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
# NOTE: a prefix assignment on the `.` builtin persists in this shell, so unset it after —
# otherwise every later `claude-box` child sees it. The runner now also requires being
# genuinely sourced, but the test should not rely on that.
CLAUDE_BOX_SOURCE_ONLY=1 . "$CB"; set +e
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1

b="$(branch_for_task projects/auto/tasks/t1.md)"
assert_contains "the branch is named for the project and task" "$b" "auto/t1"
assert_fails "the branch does not carry a role name" \
  bash -c 'case "$1" in *lead-dev*) exit 0 ;; *) exit 1 ;; esac' _ "$b"
assert_eq "the worktree name is project-scoped" "$(worktree_name projects/auto/tasks/t1.md)" "auto-t1"

# The path handed to a role must sit under the repos root, never inside a repo.
mkdir -p "$CLAUDE_BOX_ROOT/_wt/auto-t1"
ensure_task_worktree projects/auto/tasks/t1.md demo-repo >/dev/null 2>&1
assert_contains "the worktree path is under the repos root" "$TASK_WORKTREE" "/_wt/auto-t1"
assert_fails "the worktree path is not inside the repo" \
  bash -c 'case "$1" in */demo-repo/_wt/*) exit 0 ;; *) exit 1 ;; esac' _ "$TASK_WORKTREE"

# A stray worktree inside the repo is removed rather than left to pollute git status.
mkdir -p "$CLAUDE_BOX_ROOT/demo-repo/_wt/auto-t1"
ensure_task_worktree projects/auto/tasks/t1.md demo-repo >/dev/null 2>&1
assert_fails "a worktree found inside the repo is removed" test -d "$CLAUDE_BOX_ROOT/demo-repo/_wt"

# --- the design gate ----------------------------------------------------------
# `design_review: required` means the architect judges the approach BEFORE anything is
# built. A gate that lets implementation start anyway would be decoration.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-arch"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
cat > "$INST/.claude/agents/architect.md" <<'EOF'
---
name: architect
description: fixture
---
PERSONA-MARKER-architect
EOF
python3 - "$INST/instance.config.json" <<'CFG'
import json, sys
c = json.load(open(sys.argv[1]))
c["roles"].append("architect")
c["roleTiers"]["architect"] = "deep"
json.dump(c, open(sys.argv[1], "w"), indent=2)
CFG
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/t8.md" <<'EOF'
---
type: Task
x-workflow: ready
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "it works" ]
open_questions: [ ]
design_review: required
arch:
pr: [ ]
---
EOF
# The fake box writes no verdict, which must stop the task rather than let it build.
CLAUDE_BOX_FAKE_HOOK="" out="$("$CB" harness do "$INST" --resume 2>&1)"
assert_contains "a task needing design review gets the architect first" "$out" "design review of t8.md"
assert_ok "the architect box actually ran" \
  wait_for_text "$CLAUDE_BOX_FAKE_STATE/argv.log" "-architect-t8"
assert_contains "no verdict stops the task" "$out" "not implementing this until the design is settled"
assert_fails "the implementer never ran" grep -q -- '-lead-dev-t8' "$CLAUDE_BOX_FAKE_STATE/argv.log"

# With a sound verdict, implementation proceeds.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-arch2"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
cat > "$SANDBOX/arch-hook.sh" <<'HOOK'
#!/usr/bin/env bash
case "$1" in
  *-architect-*) python3 - "$TASK_DIR/t8.md" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
open(p, "w").write(re.sub(r"^arch:.*$", "arch: sound", s, count=1, flags=re.M))
PY
  ;;
esac
HOOK
chmod +x "$SANDBOX/arch-hook.sh"
CLAUDE_BOX_FAKE_HOOK="$SANDBOX/arch-hook.sh" out="$("$CB" harness do "$INST" --resume 2>&1)"
assert_contains "a sound verdict lets it proceed" "$out" "arch: sound — proceeding"
assert_ok "and the implementer runs" \
  wait_for_text "$CLAUDE_BOX_FAKE_STATE/argv.log" "-lead-dev-t8"

# --- the host must not rewrite the routing -------------------------------------
# Recording who is working must not clobber `assignee`: doing so meant that after a design
# review the pipeline re-dispatched `architect` instead of the implementer.
cat > "$TASK_DIR/t6.md" <<'EOF'
---
type: Task
x-workflow: ready
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ ]
---
EOF
CLAUDE_BOX_SOURCE_ONLY=1 . "$CB"; set +e
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1
task_mark_working "$TASK_DIR/t6.md" architect claude-box-h-x-architect-t6
assert_eq "assignee survives another role working the task" \
  "$(task_field "$TASK_DIR/t6.md" assignee)" "lead-dev"
assert_eq "the working box is recorded separately" \
  "$(task_field "$TASK_DIR/t6.md" box)" "claude-box-h-x-architect-t6"
assert_eq "and the status moved to in-progress" \
  "$(task_status "$TASK_DIR/t6.md")" "in-progress"

# A box that ends with no PR must not leave the task stuck at in-progress.
task_reconcile "$TASK_DIR/t6.md" 0
assert_eq "a clean box with no PR returns the task to ready" \
  "$(task_status "$TASK_DIR/t6.md")" "ready"
task_mark_working "$TASK_DIR/t6.md" lead-dev box2
task_reconcile "$TASK_DIR/t6.md" 1
assert_eq "a failed box with no PR marks it blocked" \
  "$(task_status "$TASK_DIR/t6.md")" "blocked"
assert_contains "and records why" "$(task_field "$TASK_DIR/t6.md" blocked_reason)" "without opening a pull request"

# --- stacking across tasks -----------------------------------------------------
# `depends_on` is the plan saying "this cannot exist without that". Basing every task on the
# default branch anyway yields sibling branches that each re-contain their dependency's work,
# and PRs that all target main — a pile, not a stack.
REPO="$CLAUDE_BOX_ROOT/demo-repo"
git -C "$REPO" checkout -q -B main 2>/dev/null
printf 'a\n' > "$REPO/a.txt"; git -C "$REPO" add -A
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm base
git -C "$REPO" update-ref refs/remotes/origin/main HEAD
git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

mkdir -p "$INST/projects/chain/tasks"
for id in c1 c2 c3; do
  deps=""
  [ "$id" = c2 ] && deps='[ /projects/chain/tasks/c1.md ]'
  [ "$id" = c3 ] && deps='[ /projects/chain/tasks/c1.md, /projects/chain/tasks/c2.md ]'
  cat > "$INST/projects/chain/tasks/$id.md" <<EOF
---
type: Task
title: slice $id
x-workflow: ready
target_repo: demo-repo
acceptance_criteria: [ "x" ]
depends_on: ${deps:-[ ]}
pr: [ ]
---
EOF
done
CLAUDE_BOX_SOURCE_ONLY=1 . "$CB"; set +e
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1

assert_eq "a task with no dependency starts from the default branch" \
  "$(task_base_branch projects/chain/tasks/c1.md "$REPO" main)" "origin/main"

# c1's branch exists and is unmerged, so c2 must stack on it.
git -C "$REPO" branch "$(branch_for_task projects/chain/tasks/c1.md)" HEAD >/dev/null 2>&1
printf 'b\n' > "$REPO/b.txt"
git -C "$REPO" add -A
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm slice1 >/dev/null
git -C "$REPO" branch -f "$(branch_for_task projects/chain/tasks/c1.md)" HEAD >/dev/null 2>&1
git -C "$REPO" checkout -q main
assert_eq "a dependent task stacks on its dependency" \
  "$(task_base_branch projects/chain/tasks/c2.md "$REPO" main)" "$(branch_for_task projects/chain/tasks/c1.md)"

# With c1 and c2 both present, c3 must pick the TIP of the chain, not the first entry.
git -C "$REPO" branch "$(branch_for_task projects/chain/tasks/c2.md)" \
  "$(branch_for_task projects/chain/tasks/c1.md)" >/dev/null 2>&1
git -C "$REPO" checkout -q "$(branch_for_task projects/chain/tasks/c2.md)"
printf 'c\n' > "$REPO/c.txt"; git -C "$REPO" add -A
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm slice2 >/dev/null
git -C "$REPO" checkout -q main
assert_eq "the deepest dependency wins, not the first listed" \
  "$(task_base_branch projects/chain/tasks/c3.md "$REPO" main)" "$(branch_for_task projects/chain/tasks/c2.md)"

# A merged dependency is already in main; stacking on it would be noise.
git -C "$REPO" merge -q --no-edit "$(branch_for_task projects/chain/tasks/c1.md)" >/dev/null 2>&1
git -C "$REPO" update-ref refs/remotes/origin/main HEAD
assert_eq "a merged dependency is not stacked on" \
  "$(task_base_branch projects/chain/tasks/c2.md "$REPO" main)" "origin/main"

# --- work that comes back must be picked up in the same run --------------------
# A review that requests changes puts a task back BEHIND the cursor. With a single forward
# pass it sat there until a human noticed and re-ran the command.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-pass"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/p1.md" <<'EOF'
---
type: Task
x-workflow: ready
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ ]
---
EOF
# The hook plays a QA reviewer that rejects once, then approves — so the task returns to
# in-progress after the first review and must be picked up again without a second command.
cat > "$SANDBOX/pass-hook.sh" <<'HOOK'
#!/usr/bin/env bash
T="$TASK_DIR/p1.md"
set_status() { python3 - "$T" "$1" "$2" <<PY
import re, sys
p, st, qa = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
s = re.sub(r"^x-workflow:.*$", "x-workflow: " + st, s, count=1, flags=re.M)
if re.search(r"^qa:", s, re.M): s = re.sub(r"^qa:.*$", "qa: " + qa, s, count=1, flags=re.M)
else: s = s.replace("pr: [", "qa: %s\npr: [" % qa, 1)
if "pull/9" not in s: s = s.replace("pr: [ ]", 'pr: [ "https://github.com/o/demo-repo/pull/9" ]', 1)
open(p, "w").write(s)
PY
}
case "$1" in
  *lead-dev*)    set_status in-review "" ;;
  *qa-reviewer*) if [ -f "$SANDBOX/rejected-once" ]; then set_status in-review approved
                 else : > "$SANDBOX/rejected-once"; set_status in-progress changes-requested; fi ;;
esac
HOOK
chmod +x "$SANDBOX/pass-hook.sh"
rm -f "$SANDBOX/rejected-once"
CLAUDE_BOX_FAKE_HOOK="$SANDBOX/pass-hook.sh" TASK_DIR="$TASK_DIR" SANDBOX="$SANDBOX" \
  out="$(CLAUDE_BOX_ROLE_TIMEOUT=25 "$CB" harness do "$INST" --resume --max-rounds 1 --passes 3 2>&1)"
assert_contains "the run makes another pass when work comes back" "$out" "another pass"
devs="$(grep -c -- '-lead-dev-p1' "$CLAUDE_BOX_FAKE_STATE/argv.log" || true)"
if [ "$devs" -ge 2 ]; then ok "the implementer runs again in the same command"
else fail "the implementer runs again in the same command" "it ran $devs time(s)"; fi

# The bound must hold: with one pass allowed, it does not loop.
rm -f "$SANDBOX/rejected-once"; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
cat > "$TASK_DIR/p1.md" <<'EOF'
---
type: Task
x-workflow: ready
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ ]
---
EOF
CLAUDE_BOX_FAKE_HOOK="$SANDBOX/pass-hook.sh" TASK_DIR="$TASK_DIR" SANDBOX="$SANDBOX" \
  out="$(CLAUDE_BOX_ROLE_TIMEOUT=25 "$CB" harness do "$INST" --resume --max-rounds 1 --passes 1 2>&1)"
assert_fails "--passes 1 makes exactly one pass" \
  bash -c 'case "$1" in *"another pass"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"

# --- a reviewer that blocks the task is not sent back -----------------------------------
# qa found the failure in another task's code and blocked this one on it. The loop read only
# `qa: changes-requested`, sent it to lead-dev anyway, and launching lead-dev cleared the block:
# t6 went round seven times with nothing to change.
rm -f "$TASK_DIR"/*.md; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
cat > "$TASK_DIR/q1.md" <<'EOF'
---
type: Task
x-workflow: ready
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ ]
---
EOF
cat > "$SANDBOX/block-hook.sh" <<'HOOK'
#!/usr/bin/env bash
T="$TASK_DIR/q1.md"
python3 - "$T" "$1" <<'PY'
import re, sys
p, box = sys.argv[1], sys.argv[2]
s = open(p).read()
def put(key, value):
    global s
    if re.search(r"^%s:" % key, s, re.M): s = re.sub(r"^%s:.*$" % key, "%s: %s" % (key, value), s, count=1, flags=re.M)
    else: s = s.replace("pr: [", "%s: %s\npr: [" % (key, value), 1)
if "lead-dev" in box:
    put("x-workflow", "in-review")
    s = s.replace("pr: [ ]", 'pr: [ "https://github.com/o/demo-repo/pull/9" ]', 1)
elif "qa-reviewer" in box:
    put("x-workflow", "blocked"); put("qa", "changes-requested")
    put("blocked_reason", '"the failing spec is t3\'s; t3 must create its topics"')
open(p, "w").write(s)
PY
HOOK
chmod +x "$SANDBOX/block-hook.sh"
CLAUDE_BOX_FAKE_HOOK="$SANDBOX/block-hook.sh" TASK_DIR="$TASK_DIR" \
  out="$(CLAUDE_BOX_ROLE_TIMEOUT=25 "$CB" harness do "$INST" --resume --max-rounds 3 --passes 1 2>&1)"
devs="$(grep -cE -- '^claude-box-h-[^/]*-lead-dev-q1(-[0-9]+)?$' "$CLAUDE_BOX_FAKE_STATE/argv.log" || true)"
assert_eq "a task qa blocked goes to no implementer" "$devs" "1"
assert_contains "the run says why it stopped" "$out" "t3 must create its topics"
assert_contains "the block stands" "$(grep -E '^x-workflow:' "$TASK_DIR/q1.md")" "blocked"
assert_contains "with qa's reason" "$(grep -E '^blocked_reason:' "$TASK_DIR/q1.md")" "t3 must create its topics"

# --- follow-ups become work -----------------------------------------------------------
# A follow-up an agent suggested ("take this as a follow-up ticket") lived in a PR comment and
# a task's notes, and nothing ever read it again. Roles list them in follow_ups; a run that
# leaves one untaken ends with one project-manager box that drafts it, adds it to a task, or
# skips it, and marks the entry. What it drafts stays a draft: promotion is yours.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-follow"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/f1.md" <<'EOF'
---
type: Task
x-workflow: in-review
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
follow_ups: [ "Guard the retry sweep (sync.ts:12): it can overwrite a newer update" ]
qa: approved
pr: [ ]
---
EOF
cat > "$SANDBOX/follow-hook.sh" <<'HOOK'
#!/usr/bin/env bash
case "$1" in
  *-pm-follow-ups*)
    cat > "$TASK_DIR/f9.md" <<'EOF'
---
type: Task
x-workflow: ready
target_repo: demo-repo
acceptance_criteria: [ "the sweep never overwrites a newer update" ]
open_questions: [ ]
---
EOF
    python3 - "$TASK_DIR/f1.md" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
open(p, "w").write(s.replace('newer update" ]', 'newer update --- drafted /projects/auto/tasks/f9.md" ]'))
PY
    ;;
esac
HOOK
chmod +x "$SANDBOX/follow-hook.sh"
out="$(CLAUDE_BOX_FAKE_HOOK="$SANDBOX/follow-hook.sh" TASK_DIR="$TASK_DIR" "$CB" harness do "$INST" --resume 2>&1)"
assert_eq "a run that leaves a follow-up untaken ends with one project-manager box" \
  "$(grep -cE -- '^claude-box-h-.*-pm-follow-ups(-[0-9]+)?$' "$CLAUDE_BOX_FAKE_STATE/argv.log")" "1"
assert_contains "which is given the entry" "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "Guard the retry sweep"
assert_contains "and the entry is marked" "$(grep -E '^follow_ups:' "$TASK_DIR/f1.md")" " --- drafted"
assert_contains "a task it drafts stays a draft" "$(grep -E '^x-workflow:' "$TASK_DIR/f9.md")" "draft"
assert_contains "and the host marks it a follow-up of its source" \
  "$(grep -E '^follow_up_of:' "$TASK_DIR/f9.md")" "/projects/auto/tasks/f1.md"
: > "$CLAUDE_BOX_FAKE_STATE/argv.log"
CLAUDE_BOX_FAKE_HOOK="$SANDBOX/follow-hook.sh" TASK_DIR="$TASK_DIR" "$CB" harness do "$INST" --resume >/dev/null 2>&1
assert_fails "with every follow-up taken, no box is spent on them" \
  grep -qE -- '-pm-follow-ups(-[0-9]+)?$' "$CLAUDE_BOX_FAKE_STATE/argv.log"

# --- a task blocked on its dependencies is retried once they move on ---------------------
# qa blocked t6 on a failure in t3's code. t3 was fixed and approved, and t6 still waited seven
# hours for someone to type --retry. A blocked task whose every dependency is approved or done
# since it last ran gets one more try; one that ran after that does not.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-deps"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/d1.md" <<'EOF'
---
type: Task
x-workflow: in-review
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
qa: approved
pr: [ ]
---
EOF
blocked_on_d1() {  # <started_at>
cat > "$TASK_DIR/b1.md" <<EOF
---
type: Task
x-workflow: blocked
blocked_reason: "d1 must create its topics first"
depends_on: [ /projects/auto/tasks/d1.md ]
started_at: $1
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ ]
---
EOF
}
( CLAUDE_BOX_SOURCE_ONLY=1 . "$CB"; set +e; resolve_instance "$INST" >/dev/null 2>&1
  f="$(approval_path "$TASK_DIR/d1.md")"; mkdir -p "$(dirname "$f")"; printf 'none\taaa\n' > "$f" )
cat > "$SANDBOX/deps-hook.sh" <<'HOOK'
#!/usr/bin/env bash
case "$1" in *lead-dev-b1*) sed -i.bak 's/^x-workflow: .*/x-workflow: in-review/' "$TASK_DIR/b1.md"; rm -f "$TASK_DIR/b1.md.bak" ;; esac
HOOK
chmod +x "$SANDBOX/deps-hook.sh"
blocked_on_d1 2026-01-01T00:00:00Z
out="$(CLAUDE_BOX_FAKE_HOOK="$SANDBOX/deps-hook.sh" TASK_DIR="$TASK_DIR" "$CB" harness do "$INST" --resume --max-rounds 1 --passes 1 2>&1)"
assert_eq "a task blocked on dependencies that moved on is worked again" \
  "$(grep -cE -- '^claude-box-h-.*-lead-dev-b1(-[0-9]+)?$' "$CLAUDE_BOX_FAKE_STATE/argv.log")" "1"
assert_contains "and the run says why" "$out" "every task it depends on"
: > "$CLAUDE_BOX_FAKE_STATE/argv.log"
blocked_on_d1 2099-01-01T00:00:00Z
CLAUDE_BOX_FAKE_HOOK="$SANDBOX/deps-hook.sh" TASK_DIR="$TASK_DIR" "$CB" harness do "$INST" --resume --max-rounds 1 --passes 1 >/dev/null 2>&1
assert_fails "one that ran after they moved stays blocked" \
  grep -qE -- '-lead-dev-b1(-[0-9]+)?$' "$CLAUDE_BOX_FAKE_STATE/argv.log"

# --- a blocked task must not kill the run --------------------------------------
# `[ test ] && printf` as the last command in a loop leaves the loop's exit status at 1, which
# fails the enclosing command substitution and — under set -e — exits the whole script with no
# message. A panel containing blocked tasks turned --resume into a silent no-op.
# The block carries a reason: a block WITHOUT one is not a verdict, and resume retries it
# (blocked_retryable) — that is the --retry case below, not this one.
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/b1.md" <<'EOF'
---
type: Task
x-workflow: blocked
blocked_reason: "needs a secret nobody has granted"
target_repo: demo-repo
acceptance_criteria: [ "x" ]
pr: [ ]
---
EOF
out="$("$CB" harness do "$INST" --resume --project auto 2>&1)"; code=$?
assert_contains "a panel of blocked tasks reports instead of vanishing" "$out" "nothing to resume"
assert_eq "and exits cleanly" "$code" "0"

# With --retry the same board is workable.
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-retry"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
out="$(CLAUDE_BOX_ROLE_TIMEOUT=20 "$CB" harness do "$INST" --retry --project auto 2>&1)"
assert_contains "--retry picks the blocked task up" "$out" "b1.md"
assert_fails "and does not report nothing to resume" \
  bash -c 'case "$1" in *"nothing to resume"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"

# A timeout is a clock, not a verdict: the task stays workable and resume continues it.
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/to1.md" <<'EOF'
---
type: Task
x-workflow: in-progress
target_repo: demo-repo
acceptance_criteria: [ "x" ]
pr: [ ]
---
EOF
bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e; resolve_instance "$2" >/dev/null 2>&1
  task_reconcile "$2/projects/auto/tasks/to1.md" timeout >/dev/null 2>&1' _ "$CB" "$INST"
assert_contains "a timed-out task stays in-progress"   "$(grep '^x-workflow:' "$TASK_DIR/to1.md")" "in-progress"
assert_ok "and records the attempt" grep -Eq '^attempts: "?1"?$' "$TASK_DIR/to1.md"
out="$("$CB" harness do "$INST" --resume --project auto --dry-run 2>&1)"
assert_contains "so resume still lists it" "$out" "to1.md"

# After the attempt cap it becomes a block worth a human's attention.
bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e; resolve_instance "$2" >/dev/null 2>&1
  set_task_field "$2/projects/auto/tasks/to1.md" attempts 2
  task_reconcile "$2/projects/auto/tasks/to1.md" timeout >/dev/null 2>&1' _ "$CB" "$INST"
assert_contains "the third timeout blocks it" "$(grep '^x-workflow:' "$TASK_DIR/to1.md")" "blocked"

# Blocked with an open PR and no reason is a review nobody moved, not a block.
cat > "$TASK_DIR/n1.md" <<'EOF'
---
type: Task
x-workflow: blocked
target_repo: demo-repo
acceptance_criteria: [ "x" ]
pr: [ "https://github.com/o/r/pull/1" ]
blocked_reason: ""
---
EOF
"$CB" harness do "$INST" --resume --project auto >/dev/null 2>&1 || true
assert_contains "normalising moves it to in-review" "$(grep '^x-workflow:' "$TASK_DIR/n1.md")" "in-review"

# No comment inside a command substitution may contain a backtick: bash reads it as a nested
# substitution and swallows the rest of the file.
assert_ok "the harness parses" bash -n "$REPO_DIR/harness/harness.sh"


# A box that stops writing to its log is stuck, not working: the watchdog stops it and the
# task stays resumable rather than burning the whole budget.
out="$(bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e
  CLAUDE_BOX_STALL_TIMEOUT=1 CLAUDE_BOX_ROLE_TIMEOUT=60
  box_is_running() { return 0; }
  engine_stop_box() { echo "stopped $1"; }
  log="$2/quiet.log"; : > "$log"
  wait_for_box quiet-box "$2/never-exits" "$log"' _ "$CB" "$SANDBOX" 2>&1)"
assert_contains "silence stops the box" "$out" "wrote nothing for 1s"
assert_eq "and is recorded as stalled" "$(cat "$SANDBOX/never-exits")" "stalled"

# No subagents in a role box: their output is a file the parent then waits on.
out="$("$CB" harness do "$INST" --task "projects/auto/tasks/to1.md" --dry-run 2>&1 || true)"
assert_ok "the Task tool is denied to role boxes" bash -c '
  grep -q "disallowed-tools Task" "$1/harness/harness.sh"' _ "$REPO_DIR"

# "a human should run this" is a missing CI job, not a verdict that ends the round.
assert_ok "the host rewrites blocked-on-human-verification into a CI instruction" bash -c '
  grep -q "wire the verification into a CI job" "$1/harness/harness.sh"' _ "$REPO_DIR"


# A box working a blocked task means the task is in progress: leaving it blocked made the
# board claim nothing was happening while lead-dev was building.
cat > "$TASK_DIR/w1.md" <<'EOF'
---
type: Task
x-workflow: blocked
target_repo: demo-repo
acceptance_criteria: [ "x" ]
pr: [ ]
blocked_reason: "an old attempt ran out of time"
---
EOF
bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e; resolve_instance "$2" >/dev/null 2>&1
  task_mark_working "$2/projects/auto/tasks/w1.md" lead-dev some-box' _ "$CB" "$INST"
assert_contains "an implementer moves a blocked task to in-progress" \
  "$(grep '^x-workflow:' "$TASK_DIR/w1.md")" "in-progress"
assert_ok "and the stale reason is cleared" bash -c '
  grep -q '"'"'^blocked_reason: *""*$'"'"' "$1" || ! grep -q "an old attempt" "$1"' _ "$TASK_DIR/w1.md"

# A reviewer reads; it must not claim the work is being built.
bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e; resolve_instance "$2" >/dev/null 2>&1
  set_task_field "$2/projects/auto/tasks/w1.md" x-workflow in-review
  task_mark_working "$2/projects/auto/tasks/w1.md" qa-reviewer some-box' _ "$CB" "$INST"
assert_contains "qa-reviewer leaves the status alone" \
  "$(grep '^x-workflow:' "$TASK_DIR/w1.md")" "in-review"


# --- an expired session stops the run, it does not blame the tasks -----------------
# One dead credential killed twelve boxes in ~80ms each, and every empty exit was read as
# "no PR — task blocked": nine documents rewritten for a reason that had nothing to do with
# them. The first auth failure must abort and leave the document as it was.
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/a1.md" <<'EOF'
---
type: Task
x-workflow: ready
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ ]
---
EOF
cat > "$SANDBOX/auth-hook.sh" <<'HOOK'
#!/usr/bin/env bash
printf '%s\n' '{"error":"authentication_failed","result":"Failed to authenticate: OAuth session expired and could not be refreshed"}' \
  >> "$LOGDIR/$1.log"
HOOK
chmod +x "$SANDBOX/auth-hook.sh"
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-auth"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
out="$(CLAUDE_BOX_FAKE_HOOK="$SANDBOX/auth-hook.sh" LOGDIR="$CLAUDE_BOX_STATE/logs" \
       CLAUDE_BOX_ROLE_TIMEOUT=25 "$CB" harness do "$INST" --resume --project auto 2>&1)"; code=$?
assert_contains "an auth failure stops the run" "$out" "could not authenticate"
assert_ok "and it exits non-zero" bash -c '[ "$1" != 0 ]' _ "$code"
assert_contains "and the task keeps the status it had" "$(grep '^x-workflow:' "$TASK_DIR/a1.md")" "ready"

# --- an approved verdict is a decision, not a cache to refill ---------------------
cat > "$TASK_DIR/a2.md" <<'EOF'
---
type: Task
x-workflow: in-review
assignee: lead-dev
target_repo: demo-repo
qa: approved
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ "https://github.com/o/r/pull/9" ]
---
EOF
rm -f "$TASK_DIR/a1.md"
: > "$CLAUDE_BOX_FAKE_STATE/argv.log"
out="$(CLAUDE_BOX_ROLE_TIMEOUT=25 "$CB" harness do "$INST" --resume --project auto --max-rounds 2 2>&1)"
assert_contains "an approved task is not re-reviewed" "$out" "qa already approved"
assert_fails "and no qa box is spent on it" \
  grep -q -- '-qa-reviewer-a2' "$CLAUDE_BOX_FAKE_STATE/argv.log"

# --- one driver per task -----------------------------------------------------------
# The dashboard's "review again" started a second `harness do` on a task the terminal run was
# already driving. That run was waiting on the review bots with no box up, so nothing looked
# busy: two qa boxes reviewed one head, and two lead-devs would have shared one worktree.
# A run says who already works a task and leaves it alone.
rm -f "$TASK_DIR"/*.md
cat > "$TASK_DIR/d1.md" <<'EOF'
---
type: Task
x-workflow: in-review
assignee: lead-dev
target_repo: demo-repo
acceptance_criteria: [ "x" ]
open_questions: [ ]
pr: [ "https://github.com/o/demo-repo/pull/7" ]
---
EOF
ISTATE="$(bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e; resolve_instance "$2" >/dev/null 2>&1
  printf "%s" "$INSTANCE_STATE"' _ "$CB" "$INST")"
DKEY="$(bash -c 'CLAUDE_BOX_SOURCE_ONLY=1 . "$1"; set +e; task_key projects/auto/tasks/d1.md' _ "$CB")"
mkdir -p "$ISTATE/driving" "$ISTATE/inflight"
do_d1() { : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
  CLAUDE_BOX_ROLE_TIMEOUT=25 "$CB" harness do "$INST" --task projects/auto/tasks/d1.md --review 2>&1; }

bash -c 'exec -a "claude-box harness do --resume --project auto" sleep 60' & other=$!
sleep 0.2
printf '%s %s\n' "$other" "$(date +%s)" > "$ISTATE/driving/$DKEY"
out="$(do_d1)"
assert_contains "a run says another harness do already drives the task" "$out" "pid $other"
assert_contains "and which run that is" "$out" "harness do --resume --project auto"
assert_fails "and starts no box on it" grep -q -- '-d1' "$CLAUDE_BOX_FAKE_STATE/argv.log"
assert_eq "the other run keeps its claim" "$(awk '{print $1}' "$ISTATE/driving/$DKEY")" "$other"
kill "$other"; wait "$other" 2>/dev/null

# A box some other driver started (a tick's dispatch) is someone working it too.
printf '%s\n' claude-box-h-other-qa-reviewer-d1 > "$ISTATE/inflight/$DKEY"
cp "$CLAUDE_BOX_FAKE_STATE/running" "$SANDBOX/running.before" 2>/dev/null || : > "$SANDBOX/running.before"
printf '%s\n' claude-box-h-other-qa-reviewer-d1 >> "$CLAUDE_BOX_FAKE_STATE/running"
out="$(do_d1)"
assert_contains "a run says which box already works the task" "$out" "claude-box-h-other-qa-reviewer-d1"
assert_fails "and starts no second box" grep -q -- '-qa-reviewer-d1' "$CLAUDE_BOX_FAKE_STATE/argv.log"
mv "$SANDBOX/running.before" "$CLAUDE_BOX_FAKE_STATE/running"
rm -f "$ISTATE/inflight/$DKEY"

# A claim whose run is gone is taken over, and given back when the run ends.
out="$(do_d1)"
assert_contains "a claim left by a run that is gone is taken over" \
  "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "-qa-reviewer-d1"
assert_fails "and the claim is given back when the run ends" test -e "$ISTATE/driving/$DKEY"

# So is one whose pid now belongs to something that is not a harness at all.
sleep 60 & plain=$!
printf '%s %s\n' "$plain" "$(date +%s)" > "$ISTATE/driving/$DKEY"
out="$(do_d1)"
assert_contains "a claim whose pid is no harness is taken over" \
  "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "-qa-reviewer-d1"
kill "$plain"; wait "$plain" 2>/dev/null

# --- rebase only: the host takes merge commits off a task branch ---------------------------
# A box that brought its base in with a merge commit left it on the PR (services-monorepo
# #3589 carried seven). Branches take their base by rebasing only, so after a box the host
# rebases any merge commit away and pushes with a lease, whatever CLAUDE_BOX_AUTOREBASE says.
CLAUDE_BOX_SOURCE_ONLY=1 . "$CB"; set +e
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1
lg() { git -C "$1" -c user.name=t -c user.email=t@t "${@:2}"; }
LREPO="$CLAUDE_BOX_ROOT/lin-repo" LORIGIN="$SANDBOX/lin-origin.git"
git init -q --bare "$LORIGIN"
git init -q -b main "$LREPO"
printf 'a\n' > "$LREPO/a.txt"; lg "$LREPO" add -A; lg "$LREPO" commit -qm base
lg "$LREPO" remote add origin "$LORIGIN"
lg "$LREPO" push -q origin main 2>/dev/null
lg "$LREPO" fetch -q origin
lg "$LREPO" remote set-head origin main >/dev/null 2>&1
mkdir -p "$INST/projects/lin/tasks"
lin_task() {  # <id> — a task document and its worktree with one commit of work, pushed
  cat > "$INST/projects/lin/tasks/$1.md" <<EOF
---
type: Task
title: Linear $1
x-workflow: in-progress
status: active
target_repo: lin-repo
depends_on: [ ]
pr: [ ]
---
EOF
  local wt="$ROOT/_wt/$(worktree_name "projects/lin/tasks/$1.md")" br
  br="$(branch_for_task "projects/lin/tasks/$1.md")"
  lg "$LREPO" worktree add -q -b "$br" "$wt" origin/main
  printf '%s\n' "$1" > "$wt/$1.txt"; lg "$wt" add -A; lg "$wt" commit -qm "work $1"
  lg "$wt" push -q -u origin "$br" 2>/dev/null
  printf '%s\n' "$wt"
}
base_moves() {  # [<path> <text>] — a commit on main, pushed
  local f="${1:-b.txt}" t="${2:-b}" tmp="$SANDBOX/lin-main"
  rm -rf "$tmp"; git clone -q "$LORIGIN" "$tmp"
  printf '%s\n' "$t" > "$tmp/$f"; lg "$tmp" add -A; lg "$tmp" commit -qm "base moved"; lg "$tmp" push -q origin main
}

WT1="$(lin_task l1)"; base_moves
lg "$WT1" fetch -q origin; lg "$WT1" merge -q --no-ff --no-edit origin/main; lg "$WT1" push -q origin HEAD 2>/dev/null
CLAUDE_BOX_AUTOREBASE=0 task_linearize projects/lin/tasks/l1.md lin-repo >/dev/null 2>&1
assert_eq "merge commits on a task branch are rebased away" "$?:$(lg "$WT1" rev-list --merges origin/main..HEAD)" "0:"
L1BR="$(branch_for_task projects/lin/tasks/l1.md)"
assert_eq "and the rebased branch is pushed" "$(git -C "$LORIGIN" rev-parse "refs/heads/$L1BR")" "$(lg "$WT1" rev-parse HEAD)"
assert_ok "keeping the task's own work and the base's" test -f "$WT1/l1.txt" -a -f "$WT1/b.txt"

WT2="$(lin_task l2)"; before="$(lg "$WT2" rev-parse HEAD)"
task_linearize projects/lin/tasks/l2.md lin-repo >/dev/null 2>&1
assert_eq "a linear branch is left alone" "$?:$(lg "$WT2" rev-parse HEAD)" "0:$before"

WT3="$(lin_task l3)"; base_moves l3.txt base-side
lg "$WT3" fetch -q origin; lg "$WT3" merge -q --no-ff origin/main >/dev/null 2>&1
printf 'resolved\n' > "$WT3/l3.txt"; lg "$WT3" add -A; lg "$WT3" commit -q --no-edit
before="$(lg "$WT3" rev-parse HEAD)"
task_linearize projects/lin/tasks/l3.md lin-repo >/dev/null 2>&1
assert_eq "a merge that will not rebase is left for the box" "$?:$(lg "$WT3" rev-parse HEAD)" "1:$before"
assert_ok "with no rebase left half done" bash -c '! test -d "$(git -C "$1" rev-parse --absolute-git-dir)/rebase-merge"' _ "$WT3"
assert_ok "and the merge still visible to the next box" test -n "$(task_merge_commits projects/lin/tasks/l3.md lin-repo)"

WT4="$(lin_task l4)"; base_moves c.txt c
lg "$WT4" fetch -q origin; lg "$WT4" merge -q --no-ff --no-edit origin/main
printf 'wip\n' > "$WT4/wip.txt"; before="$(lg "$WT4" rev-parse HEAD)"
task_linearize projects/lin/tasks/l4.md lin-repo >/dev/null 2>&1
assert_eq "a worktree with uncommitted changes is not rebased" "$?:$(lg "$WT4" rev-parse HEAD)" "1:$before"
assert_ok "and its changes stay" test -f "$WT4/wip.txt"

# A fix staged while merging lives only in the merge commit: a plain rebase drops it and exits
# 0. The rebased tree has to hold what merging gave, or the branch goes back as it was.
WT5="$(lin_task l5)"; base_moves b5.txt b5
lg "$WT5" fetch -q origin; lg "$WT5" merge -q --no-ff --no-commit origin/main
printf 'fixed during the merge\n' > "$WT5/l5.txt"; lg "$WT5" add -A; lg "$WT5" commit -q --no-edit
before="$(lg "$WT5" rev-parse HEAD)"
task_linearize projects/lin/tasks/l5.md lin-repo >/dev/null 2>&1
assert_eq "a change made inside a merge commit is never rebased away" "$?:$(lg "$WT5" rev-parse HEAD)" "1:$before"
assert_eq "and the work stays" "$(cat "$WT5/l5.txt")" "fixed during the merge"

# Someone else pushed to the task branch and a fetch brought it into origin/<branch>: the lease
# alone matched it and overwrote it. Refused, the branch goes back to its merge commits, and
# the next box is told about them.
WT6="$(lin_task l6)"; L6BR="$(branch_for_task projects/lin/tasks/l6.md)"
rm -rf "$SANDBOX/lin-other"; git clone -q -b "$L6BR" "$LORIGIN" "$SANDBOX/lin-other"
lg "$SANDBOX/lin-other" commit -q --allow-empty -m "someone else's"; lg "$SANDBOX/lin-other" push -q origin "$L6BR"
theirs="$(lg "$SANDBOX/lin-other" rev-parse HEAD)"
base_moves b6.txt b6
lg "$WT6" fetch -q origin; lg "$WT6" merge -q --no-ff --no-edit origin/main
before="$(lg "$WT6" rev-parse HEAD)"
task_linearize projects/lin/tasks/l6.md lin-repo >/dev/null 2>&1
assert_eq "a commit someone else pushed is never overwritten" "$?:$(git -C "$LORIGIN" rev-parse "refs/heads/$L6BR")" "1:$theirs"
assert_eq "and the branch keeps its merge commits for the next box to see" \
  "$(lg "$WT6" rev-parse HEAD):$(task_merge_commits projects/lin/tasks/l6.md lin-repo | wc -l | tr -d ' ')" "$before:1"

# The worktree is the box's, and so is a repo's own hooks path inside it (husky's .husky/_):
# the host's rebase runs none of it.
WT7="$(lin_task l7)"; base_moves b7.txt b7
mkdir -p "$SANDBOX/lin-hooks"
for h in post-rewrite post-checkout; do
  printf '#!/bin/sh\ntouch "%s"\n' "$SANDBOX/lin-hook-ran" > "$SANDBOX/lin-hooks/$h"; chmod +x "$SANDBOX/lin-hooks/$h"
done
lg "$WT7" fetch -q origin; lg "$WT7" merge -q --no-ff --no-edit origin/main
git -C "$LREPO" config core.hooksPath "$SANDBOX/lin-hooks"
task_linearize projects/lin/tasks/l7.md lin-repo >/dev/null 2>&1
rc=$?
git -C "$LREPO" config --unset core.hooksPath
assert_eq "the host rebases with no repo hook" "$rc:$(test -e "$SANDBOX/lin-hook-ran" && echo ran || echo none)" "0:none"

# The next box hears about a merge commit the host could not rebase away: the implementer is
# told to rebase it off, qa to request changes for it. Every prompt says rebase, never merge.
lead="$(merge_commits_section lead-dev projects/lin/tasks/l3.md lin-repo main)"
assert_contains "a lead-dev on a branch with merge commits is told to rebase them away" "$lead" "## Your branch has merge commits"
assert_contains "with the commands" "$lead" "git rebase origin/main"
qa="$(merge_commits_section qa-reviewer projects/lin/tasks/l3.md lin-repo main)"
assert_contains "qa on such a branch is told to request changes" "$qa" "request changes"
assert_eq "a linear branch adds nothing to the prompt" \
  "$(merge_commits_section lead-dev projects/lin/tasks/l2.md lin-repo main)" ""
for f in "$REPO_DIR/harness/roles/lead-dev.md" "$REPO_DIR/harness/harness.sh"; do
  case "$(cat "$f")" in
    *"Merge the base in instead"*|*"merge it in instead"*) fail "$(basename "$f") still allows merging the base in" ;;
    *) ok "$(basename "$f") no longer allows merging the base in" ;;
  esac
done
assert_contains "lead-dev is told never to make a merge commit" \
  "$(cat "$REPO_DIR/harness/roles/lead-dev.md")" 'never `git merge`'
assert_contains "the image rebases on pull" "$(cat "$REPO_DIR/Dockerfile")" "git config --global pull.rebase true"
assert_contains "and merges only fast-forward" "$(cat "$REPO_DIR/Dockerfile")" "git config --global merge.ff only"
assert_contains "and boxes may not update a PR branch on GitHub" "$(cat "$REPO_DIR/settings.json")" '"Bash(gh pr update-branch:*)"'

summary
