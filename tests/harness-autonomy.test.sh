#!/usr/bin/env bash
# Autonomy removes the human, not the gates. Each gate gets a test, because the failure
# mode here is a merged mistake rather than an error message.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
load_runner

INST="$(make_instance)"
# The review bots' own gate is tested in harness-review.test.sh; here only CI decides.
python3 - "$INST/instance.config.json" <<'PY_CFG'
import json, sys
c = json.load(open(sys.argv[1])); c["reviewBots"] = []
json.dump(c, open(sys.argv[1], "w"), indent=2)
PY_CFG
make_repo demo-repo >/dev/null
resolve_instance "$INST"
TICK_DIR="$(mktemp -d)"

assert_eq "gated is the default" "$(autonomy_mode)" "gated"

# The switch must be unreachable from a box: it lives in the host state dir, which is
# never mounted into one.
printf 'full\n' > "$INSTANCE_STATE/autonomy"
assert_eq "the mode is read from host state" "$(autonomy_mode)" "full"
assert_contains "the switch is outside the panel" "$INSTANCE_STATE/autonomy" "$CLAUDE_BOX_STATE"
assert_fails "nothing in the panel can set it" test -e "$INST/autonomy"
printf 'nonsense\n' > "$INSTANCE_STATE/autonomy"
assert_eq "an unreadable mode falls back to gated" "$(autonomy_mode)" "gated"

# --- promotion ----------------------------------------------------------------
mk() {  # mk <id> <criteria> <questions>
  cat > "$INST/projects/demo/tasks/$1.md" <<EOF
---
type: Task
x-workflow: draft
target_repo: demo-repo
acceptance_criteria: $2
open_questions: $3
---
EOF
}
mk refined '[ "returns 200" ]' '[ ]'
mk nocriteria '[ ]' '[ ]'
mk blocked '[ "returns 200" ]' '[ "Q1: which region?" ]'

autonomy_promote gated >/dev/null 2>&1
assert_eq "gated promotes nothing" "$(task_status "$INST/projects/demo/tasks/refined.md")" "draft"

autonomy_promote promote >/dev/null 2>&1
assert_eq "a refined draft is promoted" "$(task_status "$INST/projects/demo/tasks/refined.md")" "ready"
assert_eq "a draft with no criteria is left alone" "$(task_status "$INST/projects/demo/tasks/nocriteria.md")" "draft"
assert_eq "a draft with an open question is left alone" "$(task_status "$INST/projects/demo/tasks/blocked.md")" "draft"
assert_contains "the promotion is recorded" "$(cat "$TICK_DIR/autonomy.tsv")" "promoted by host"

# Follow-ups a project-manager drafted are promoted too, but a few per run: a review can
# leave a dozen, each a full build, and most are "in a follow-up if you prefer".
for n in 1 2 3; do
  mk "fu$n" '[ "guarded" ]' '[ ]'
  sed -i.bak 's|^type: Task|type: Task\
follow_up_of: /projects/demo/tasks/refined.md|' "$INST/projects/demo/tasks/fu$n.md"
  rm -f "$INST/projects/demo/tasks/fu$n.md.bak"
done
mk plain '[ "returns 200" ]' '[ ]'
out="$(autonomy_promote promote 2>&1)"
fu="$(for n in 1 2 3; do task_status "$INST/projects/demo/tasks/fu$n.md"; done | sort | uniq -c | tr -s ' ' | paste -s -d, -)"
assert_eq "at most two follow-ups are promoted in a run" "$fu" " 1 draft, 2 ready"
assert_eq "an ordinary draft is not held back by them" "$(task_status "$INST/projects/demo/tasks/plain.md")" "ready"
assert_contains "the held follow-up is reported" "$out" "followUpsPerRun"
python3 - "$INST/instance.config.json" <<'PY_CFG'
import json, sys
c = json.load(open(sys.argv[1])); c["followUpsPerRun"] = 0
json.dump(c, open(sys.argv[1], "w"), indent=2)
PY_CFG
autonomy_promote promote >/dev/null 2>&1
assert_eq "followUpsPerRun 0 promotes none" "$(for n in 1 2 3; do task_status "$INST/projects/demo/tasks/fu$n.md"; done | grep -c draft)" "1"

# --- merge gates --------------------------------------------------------------
# A stub gh, so the gates are tested without touching a real repository.
FAKE_GH="$SANDBOX/gh"
# Checks are `STATE:bucket` pairs, the two fields gh reports for every check, so the stub
# answers whichever field the harness asks for.
cat > "$FAKE_GH" <<'GHEOF'
#!/usr/bin/env bash
fields=""; prev=""
for a in "$@"; do [ "$prev" = --json ] && fields="$a"; prev="$a"; done
case "$1 $2" in
  "pr view")   printf '%s\n' "${GH_STATE-OPEN MERGEABLE draft=false} head=${GH_HEAD-aaa}" ;;
  "pr checks")
    [ -n "${GH_CHECKS-SUCCESS:pass}" ] || exit 1
    out="" IFS=,
    for c in ${GH_CHECKS-SUCCESS:pass}; do
      case "$fields" in bucket) v="${c#*:}" ;; *) v="${c%%:*}" ;; esac
      out="${out:+$out,}$v"
    done
    printf '%s\n' "$out" ;;
  "pr merge")  printf '%s\n' "$3" >> "$SANDBOX/merged.log" ;;
  *) exit 0 ;;
esac
GHEOF
chmod +x "$FAKE_GH"
GH_BIN="$FAKE_GH"; export SANDBOX

review() {  # review <id> <qa> <status> <pr-number> — replaces every task, so each gate
            # is tested in isolation rather than against leftovers
  rm -f "$INST/projects/demo/tasks/"*.md
  cat > "$INST/projects/demo/tasks/$1.md" <<EOF
---
type: Task
x-workflow: $3
target_repo: demo-repo
pr: [ "https://github.com/o/demo-repo/pull/$4" ]
qa: $2
---
EOF
  approve_head "$INST/projects/demo/tasks/$1.md" "https://github.com/o/demo-repo/pull/$4" aaa
}

approve_head() {  # approve_head <doc> <pr> <sha> — what a qa-reviewer box run records
  printf '%s\t%s\n' "$2" "$3" > "$SANDBOX/heads"
  approval_settle "$1" "$SANDBOX/heads" 2>/dev/null
}

: > "$SANDBOX/merged.log"
review approved approved in-review 1
autonomy_merge promote >/dev/null 2>&1
assert_fails "promote mode never merges" grep -q . "$SANDBOX/merged.log"

autonomy_merge full >/dev/null 2>&1
assert_ok "approved + green + open merges" grep -q 'pull/1' "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
review notqa "changes-requested" in-review 2
autonomy_merge full >/dev/null 2>&1
assert_fails "changes-requested is never merged" grep -q . "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
review noqa "" in-review 3
autonomy_merge full >/dev/null 2>&1
assert_fails "a missing qa verdict is never merged" grep -q . "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
review nochecks approved in-review 4
GH_CHECKS="" autonomy_merge full >/dev/null 2>&1
assert_fails "no CI checks means no merge (absence of evidence)" grep -q . "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
GH_CHECKS="SUCCESS:pass,FAILURE:fail" autonomy_merge full >/dev/null 2>&1
assert_fails "a failing check blocks the merge" grep -q . "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
GH_CHECKS="SUCCESS:pass,PENDING:pending" autonomy_merge full >/dev/null 2>&1
assert_fails "a pending check blocks the merge" grep -q . "$SANDBOX/merged.log"

# Path filters skip most jobs in a monorepo. Skipped is not passed: a PR on which every
# check skipped has had nothing run against it at all.
: > "$SANDBOX/merged.log"
GH_CHECKS="SKIPPED:skipping,NEUTRAL:skipping" autonomy_merge full >/dev/null 2>&1
assert_fails "only skipped checks means no merge (nothing ran)" grep -q . "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
GH_CHECKS="SUCCESS:pass,SKIPPED:skipping" autonomy_merge full >/dev/null 2>&1
assert_ok "a pass alongside skipped checks merges" grep -q 'pull/4' "$SANDBOX/merged.log"

# A required check that has not reported yet is EXPECTED, a deployment gate is WAITING:
# neither is a pass, whatever the state string looks like.
review waiting approved in-review 5
: > "$SANDBOX/merged.log"
GH_CHECKS="SUCCESS:pass,EXPECTED:pending" autonomy_merge full >/dev/null 2>&1
assert_fails "a required check not yet reported blocks the merge" grep -q . "$SANDBOX/merged.log"
: > "$SANDBOX/merged.log"
GH_CHECKS="SUCCESS:pass,WAITING:pending" autonomy_merge full >/dev/null 2>&1
assert_fails "a check waiting on a gate blocks the merge" grep -q . "$SANDBOX/merged.log"

assert_eq "wait_for_ci calls skipped-only checks what they are" \
  "$(GH_CHECKS="SKIPPED:skipping" wait_for_ci https://github.com/o/demo-repo/pull/5)" "skipped"

# The verdict is read from the frontmatter: a "qa: approved" line in the body is prose.
rm -f "$INST/projects/demo/tasks/"*.md
cat > "$INST/projects/demo/tasks/body.md" <<'EOF'
---
type: Task
x-workflow: in-review
target_repo: demo-repo
pr: [ "https://github.com/o/demo-repo/pull/6" ]
---

# Result
qa: approved
EOF
approve_head "$INST/projects/demo/tasks/body.md" "https://github.com/o/demo-repo/pull/6" aaa
: > "$SANDBOX/merged.log"
autonomy_merge full >/dev/null 2>&1
assert_fails "a qa line in the body is not a verdict" grep -q . "$SANDBOX/merged.log"
review nochecks approved in-review 4

: > "$SANDBOX/merged.log"
GH_STATE="CLOSED UNKNOWN draft=false" autonomy_merge full >/dev/null 2>&1
assert_fails "a closed PR is not merged" grep -q . "$SANDBOX/merged.log"

# A draft is how a role hands over work it could not fully verify — it must never merge.
: > "$SANDBOX/merged.log"
GH_STATE="OPEN MERGEABLE draft=true" autonomy_merge full >/dev/null 2>&1
assert_fails "a draft PR is not merged" grep -q . "$SANDBOX/merged.log"

: > "$SANDBOX/merged.log"
for i in 1 2 3 4 5; do
  cat > "$INST/projects/demo/tasks/m$i.md" <<EOF
---
type: Task
x-workflow: in-review
target_repo: demo-repo
pr: [ "https://github.com/o/demo-repo/pull/$i" ]
qa: approved
---
EOF
  approve_head "$INST/projects/demo/tasks/m$i.md" "https://github.com/o/demo-repo/pull/$i" aaa
done
CLAUDE_BOX_MAX_MERGES_PER_TICK=2 autonomy_merge full >/dev/null 2>&1
assert_eq "the per-tick merge cap holds" "$(grep -c . "$SANDBOX/merged.log")" "2"

rm -rf "$TICK_DIR"
# Merge order is the host's: a task never merges before what it depends on, so a reviewer can
# approve the code without holding its verdict back for the order.
: > "$SANDBOX/merged.log"
review child approved in-review 8
sed -i.bak 's|^qa: approved$|qa: approved\
depends_on: [ /projects/demo/tasks/parent.md ]|' "$INST/projects/demo/tasks/child.md"
printf -- '---\ntype: Task\nx-workflow: in-review\ntarget_repo: demo-repo\nqa: approved\n---\n' > "$INST/projects/demo/tasks/parent.md"
out="$(autonomy_merge full 2>&1)"
assert_fails "a task whose dependency is not done is not merged" grep -q 'pull/8' "$SANDBOX/merged.log"
assert_contains "and the host says what it waits for" "$out" "parent.md"
sed -i.bak 's/^x-workflow: in-review$/x-workflow: done/' "$INST/projects/demo/tasks/parent.md"
autonomy_merge full >/dev/null 2>&1
assert_ok "once the dependency is done, it merges" grep -q 'pull/8' "$SANDBOX/merged.log"
rm -f "$INST/projects/demo/tasks/"*.bak

summary
