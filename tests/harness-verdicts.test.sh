#!/usr/bin/env bash
# The qa: and arch: fields are what the host merges on. A field any box can write is a gate
# any box can open, so: only the reviewer of a task may set its qa:, only its architect its
# arch:, an approval holds for the head it reviewed and no other, and a review box that
# died is not a verdict.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
CB="$REPO_DIR/claude-box"

INST="$(make_instance)"
make_repo demo-repo >/dev/null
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
c["reviewBots"] = []  # the review bots' own gate is tested in harness-review.test.sh
json.dump(c, open(sys.argv[1], "w"), indent=2)
CFG

# A stub gh that answers from files, so a hook can move a PR's head mid-review.
cat > "$SANDBOX/gh" <<'GHEOF'
#!/usr/bin/env bash
head="$(cat "$SANDBOX/gh-head" 2>/dev/null || echo aaa)"
fields=""; prev=""
for a in "$@"; do [ "$prev" = --json ] && fields="$a"; prev="$a"; done
case "$1 $2" in
  "pr view")
    case "$fields" in
      headRefOid)               printf '%s\n' "$head" ;;
      *state,mergeable,isDraft*) printf '%s\n' "${GH_STATE-OPEN MERGEABLE draft=false} head=$head" ;;
      *) exit 1 ;;
    esac ;;
  "pr checks")
    [ -n "${GH_CHECKS-SUCCESS:pass}" ] || exit 1
    out="" IFS=,
    for c in ${GH_CHECKS-SUCCESS:pass}; do
      case "$fields" in bucket) v="${c#*:}" ;; *) v="${c%%:*}" ;; esac
      out="${out:+$out,}$v"
    done
    printf '%s\n' "$out" ;;
  "pr merge") printf '%s\n' "$3" >> "$SANDBOX/merged.log" ;;
  *) exit 0 ;;
esac
GHEOF
chmod +x "$SANDBOX/gh"
export CLAUDE_BOX_GH="$SANDBOX/gh" SANDBOX

# The hook plays what a box writes: lines of `<box-name glob>|<doc>|<key>|<value>`.
# Key __head moves the PR head; key __copy copies <value> to <doc>.
cat > "$SANDBOX/hook.sh" <<'HOOK'
#!/usr/bin/env bash
name="$1"
[ -f "$SANDBOX/hook-writes" ] || exit 0
while IFS='|' read -r glob doc key value; do
  [ -n "$glob" ] || continue
  # shellcheck disable=SC2254
  case "$name" in $glob) ;; *) continue ;; esac
  case "$key" in
    __head) printf '%s\n' "$value" > "$SANDBOX/gh-head"; continue ;;
    __copy) cp "$value" "$doc"; continue ;;
  esac
  python3 - "$doc" "$key" "$value" <<'PY'
import re, sys
p, k, v = sys.argv[1:4]
t = open(p).read()
end = t.index("\n---", 3)
front, body = t[:end], t[end:]
if re.search(r"^%s:" % re.escape(k), front, re.M):
    front = re.sub(r"^%s:.*$" % re.escape(k), "%s: %s" % (k, v), front, count=1, flags=re.M)
else:
    front += "\n%s: %s" % (k, v)
open(p, "w").write(front + body)
PY
done < "$SANDBOX/hook-writes"
HOOK
chmod +x "$SANDBOX/hook.sh"
export CLAUDE_BOX_FAKE_HOOK="$SANDBOX/hook.sh"
export CLAUDE_BOX_ROLE_TIMEOUT=30

T="$INST/projects/demo/tasks"
task() {  # task <id> <status> [qa] [arch]
  cat > "$T/$1.md" <<EOF
---
type: Task
x-workflow: $2
assignee: software-engineer
target_repo: demo-repo
acceptance_criteria: [ "it works" ]
open_questions: [ ]
pr: [ "https://github.com/o/demo-repo/pull/${1#t}" ]
qa: ${3:-}
arch: ${4:-}
---

# Context
Test task.
EOF
}
writes() { printf '%s\n' "$@" > "$SANDBOX/hook-writes"; }
reset() { rm -f "$T"/*.md "$SANDBOX/gh-head" "$SANDBOX/merged.log" "$SANDBOX/hook-writes"
          rm -rf "$CLAUDE_BOX_STATE/harness"/*/approvals; : > "$SANDBOX/merged.log"; }

export CLAUDE_BOX_SOURCE_ONLY=1
load_runner
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1
TICK_DIR="$(mktemp -d)"

# --- only the task's reviewer sets qa:, only its architect sets arch: ------------
reset; task t1 in-review; task t2 in-review
writes "*-software-engineer-t1|$T/t1.md|qa|approved"
run_role_sync software-engineer projects/demo/tasks/t1.md demo-repo "fix it" >/dev/null 2>&1
assert_eq "an implementer cannot approve its own task" "$(task_field "$T/t1.md" qa)" ""
assert_contains "the forged verdict is recorded as a violation" "$(cat "$TICK_DIR/violations.tsv" 2>/dev/null)" "qa"

writes "*-software-engineer-t1|$T/t1.md|arch|sound"
run_role_sync software-engineer projects/demo/tasks/t1.md demo-repo "fix it" >/dev/null 2>&1
assert_eq "an implementer cannot pass its own design review" "$(task_field "$T/t1.md" arch)" ""

writes "*-qa-reviewer-t1|$T/t1.md|qa|approved" "*-qa-reviewer-t1|$T/t2.md|qa|approved"
run_role_sync qa-reviewer projects/demo/tasks/t1.md demo-repo "review it" >/dev/null 2>&1
assert_eq "the reviewer's verdict on its own task stands" "$(task_field "$T/t1.md" qa)" "approved"
assert_eq "a reviewer cannot approve a task it was not given" "$(task_field "$T/t2.md" qa)" ""

writes "*-architect-t2|$T/t2.md|arch|sound" "*-architect-t2|$T/t2.md|qa|approved"
run_role_sync architect projects/demo/tasks/t2.md demo-repo "judge it" >/dev/null 2>&1
assert_eq "the architect's verdict on its own task stands" "$(task_field "$T/t2.md" arch)" "sound"
assert_eq "an architect cannot write the qa verdict" "$(task_field "$T/t2.md" qa)" ""

# A document a box creates already approved is a forgery too.
cat > "$SANDBOX/forged.md" <<'EOF'
---
type: Task
x-workflow: in-review
target_repo: demo-repo
pr: [ "https://github.com/o/demo-repo/pull/9" ]
qa: approved
---
EOF
writes "*-software-engineer-t1|$T/t9.md|__copy|$SANDBOX/forged.md"
run_role_sync software-engineer projects/demo/tasks/t1.md demo-repo "fix it" >/dev/null 2>&1
assert_eq "a box cannot create a task that is already approved" "$(task_field "$T/t9.md" qa)" ""

# The tick dispatches boxes from intents; the same rule holds there.
reset; task t3 in-progress; task t4 in-progress
mkdir -p "$INST/.harness/intents"
printf '{"intent":"dispatch","role":"software-engineer","task":"projects/demo/tasks/t3.md","target_repo":"demo-repo","reason":"x"}\n' \
  > "$INST/.harness/intents/a.json"
printf '{"intent":"dispatch","role":"qa-reviewer","task":"projects/demo/tasks/t4.md","target_repo":"demo-repo","reason":"x"}\n' \
  > "$INST/.harness/intents/b.json"
writes "*-software-engineer-t3|$T/t3.md|qa|approved" "*-qa-reviewer-t4|$T/t4.md|qa|approved"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick reverts an implementer's self-approval" "$(task_field "$T/t3.md" qa)" ""
assert_eq "a tick keeps the dispatched reviewer's verdict" "$(task_field "$T/t4.md" qa)" "approved"

# The project-manager boxes outside a tick (drafting, folding answers in) write no verdicts.
reset
writes "*-pm-new*|$T/t10.md|__copy|$SANDBOX/forged.md"
"$CB" harness new "$INST" "draft something" --repo demo-repo >/dev/null 2>&1
assert_eq "a drafting box cannot create a task that is already approved" "$(task_field "$T/t10.md" qa)" ""

# --- an approval holds for the head it reviewed -------------------------------
reset; task t5 in-review
writes "*-qa-reviewer-t5|$T/t5.md|qa|approved"
run_role_sync qa-reviewer projects/demo/tasks/t5.md demo-repo "review it" >/dev/null 2>&1
autonomy_merge full >/dev/null 2>&1
assert_ok "an approval of the current head merges" grep -q 'pull/5' "$SANDBOX/merged.log"

reset; task t5 in-review
writes "*-qa-reviewer-t5|$T/t5.md|qa|approved"
run_role_sync qa-reviewer projects/demo/tasks/t5.md demo-repo "review it" >/dev/null 2>&1
printf 'bbb\n' > "$SANDBOX/gh-head"
autonomy_merge full >/dev/null 2>&1
assert_fails "a push after the approval blocks the merge" grep -q . "$SANDBOX/merged.log"
assert_eq "and the stale approval is withdrawn so it gets reviewed again" "$(task_field "$T/t5.md" qa)" ""

reset; task t5 in-review
writes "*-qa-reviewer-t5|$T/t5.md|__head|bbb" "*-qa-reviewer-t5|$T/t5.md|qa|approved"
run_role_sync qa-reviewer projects/demo/tasks/t5.md demo-repo "review it" >/dev/null 2>&1
autonomy_merge full >/dev/null 2>&1
assert_fails "a push during the review blocks the merge" grep -q . "$SANDBOX/merged.log"

reset; task t5 in-review approved
autonomy_merge full >/dev/null 2>&1
assert_fails "an approval no review box produced is not merged" grep -q . "$SANDBOX/merged.log"

rm -rf "$TICK_DIR"

# --- harness do: a dead review box is not a verdict --------------------------
"$CB" harness autonomy promote -y --panel "$INST" >/dev/null 2>&1
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-do"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"

reset; task t6 in-review
out="$(CLAUDE_BOX_FAKE_EXIT=1 "$CB" harness do "$INST" --resume --max-rounds 2 2>&1)"
assert_contains "a review box that died is reported as no verdict" "$out" "no verdict"
assert_fails "and the implementer is not sent to wire CI for it" \
  grep -q -- '-software-engineer-t6' "$CLAUDE_BOX_FAKE_STATE/argv.log"

reset; task t7 in-review changes-requested; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
out="$("$CB" harness do "$INST" --resume --max-rounds 2 2>&1)"
assert_fails "a review that wrote nothing does not resend last round's findings" \
  grep -q -- '-software-engineer-t7' "$CLAUDE_BOX_FAKE_STATE/argv.log"
assert_eq "and last round's verdict is kept" "$(awk -F': *' '/^qa:/{print $2;exit}' "$T/t7.md")" "changes-requested"

# A verdict that parks the work on a person is a missing CI job: the implementer is told so.
reset; task t11 in-review; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
writes "*-qa-reviewer-t11|$T/t11.md|qa|needs-human-verification"
"$CB" harness do "$INST" --resume --max-rounds 1 >/dev/null 2>&1
assert_contains "a verdict parked on a person sends the implementer to wire CI" \
  "$(cat "$CLAUDE_BOX_FAKE_STATE/argv.log")" "wire the verification into a CI job"

# An approval whose head moved is re-reviewed; one that is current is not.
reset; task t8 in-review; : > "$CLAUDE_BOX_FAKE_STATE/argv.log"
writes "*-qa-reviewer-t8|$T/t8.md|qa|approved"
"$CB" harness do "$INST" --resume --max-rounds 2 >/dev/null 2>&1
: > "$CLAUDE_BOX_FAKE_STATE/argv.log"
out="$("$CB" harness do "$INST" --resume --max-rounds 2 2>&1)"
assert_contains "a current approval is not re-reviewed" "$out" "qa already approved"
printf 'bbb\n' > "$SANDBOX/gh-head"
out="$("$CB" harness do "$INST" --resume --max-rounds 2 2>&1)"
assert_ok "an approval of an older head is reviewed again" \
  grep -q -- '-qa-reviewer-t8' "$CLAUDE_BOX_FAKE_STATE/argv.log"

summary
