#!/usr/bin/env bash
# Review comments left on a pull request after qa approved it — by review bots or by people —
# are work, not decoration. The host asks the configured review bots once per head, waits for
# them in `harness do`, and sends every unanswered thread back to the implementer, who fixes
# it and replies on the thread. A tick does the same without waiting, and nothing merges over
# an unanswered thread.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
CB="$REPO_DIR/claude-box"

INST="$(make_instance)"
make_repo demo-repo >/dev/null

# A stub gh that answers from files: gh-head is the PR head, gql-<n>.json the GraphQL view of
# PR <n>, on-comment.json replaces gql-1.json when a comment is posted (a bot that answers).
cat > "$SANDBOX/gh" <<'GHEOF'
#!/usr/bin/env bash
head="$(cat "$SANDBOX/gh-head" 2>/dev/null || echo aaa)"
fields=""; prev=""; num=""
for a in "$@"; do
  [ "$prev" = --json ] && fields="$a"
  if [ "$prev" = -F ]; then case "$a" in number=*) num="${a#number=}" ;; esac; fi
  prev="$a"
done
draft="$(cat "$SANDBOX/draft" 2>/dev/null || echo "${GH_DRAFT:-false}")"
case "$1 $2" in
  "pr ready")    printf 'false\n' > "$SANDBOX/draft"; printf '%s\n' "$3" >> "$SANDBOX/ready.log" ;;
  "pr view")
    case "$fields" in
      headRefOid)                        printf '%s\n' "$head" ;;
      state)                             cat "$SANDBOX/pr-state" 2>/dev/null || printf 'OPEN\n' ;;
      state,isDraft)                     printf 'OPEN draft=%s\n' "$draft" ;;
      baseRefName)                       printf 'main\n' ;;
      mergeable,baseRefName)             printf 'MERGEABLE main\n' ;;
      state,isDraft,headRefOid)          printf 'OPEN %s %s\n' "$draft" "$head" ;;
      state,mergeable,isDraft,headRefOid) printf 'OPEN MERGEABLE draft=false head=%s\n' "$head" ;;
      title,baseRefName) printf '%s\t%s\n' "$(cat "$SANDBOX/pr-title" 2>/dev/null || echo 'Fix the thing')" \
                           "$(cat "$SANDBOX/pr-base" 2>/dev/null || echo main)" ;;
      *) exit 1 ;;
    esac ;;
  "pr comment")
    printf '%s|%s\n' "$3" "$5" >> "$SANDBOX/comments.log"
    [ -f "$SANDBOX/on-comment.json" ] && mv "$SANDBOX/on-comment.json" "$SANDBOX/gql-1.json"
    exit 0 ;;
  "api user")    printf 'me\n' ;;
  "api graphql")
    f="$SANDBOX/gql-$num.json"
    if [ -f "$f" ]; then sed -E "s/\"isDraft\": ?(true|false)/\"isDraft\": $draft/" "$f"
    else printf '{"data":{"repository":{"pullRequest":{"headRefOid":"%s","state":"OPEN","isDraft":false,"reviewThreads":{"nodes":[]},"reviews":{"nodes":[]}}}}}\n' "$head"; fi ;;
  "pr checks")   printf 'pass\n' ;;
  "pr list")     cat "$SANDBOX/base-pr" 2>/dev/null || true ;;
  "pr merge")    printf '%s\n' "$3" >> "$SANDBOX/merged.log" ;;
  "pr edit")     printf '%s\n' "${*:3}" >> "$SANDBOX/edits.log" ;;
  "label create") printf '%s %s\n' "$3" "$5" >> "$SANDBOX/labels.log" ;;
  *) exit 0 ;;
esac
GHEOF
chmod +x "$SANDBOX/gh"
export CLAUDE_BOX_GH="$SANDBOX/gh" SANDBOX

# The hook plays what a box writes: `<box-name glob>|<doc>|<key>|<value>`. Key __head moves the
# PR head; __copy copies <value> over <doc>.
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
    __state) printf '%s\n' "$value" > "$SANDBOX/pr-state"; continue ;;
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
export CLAUDE_BOX_ROLE_TIMEOUT=30 CLAUDE_BOX_REVIEW_TIMEOUT=3 CLAUDE_BOX_REVIEW_POLL=1 CLAUDE_BOX_REVIEW_ASKS=2

# gql <name> <head> [spec…] writes gql-<name>.json. Specs:
#   T:<id>:<resolved 0|1>:<outdated 0|1>:<first author>:<replies>:<path>:<line>:<body>
#     <replies>: "-" (or the first author again) for none, else comma-separated
#     <login>[+][=<text>]; a trailing + signs the reply as an agent's.
#   R:<author>:<state>:<commit>:<submitted, YYYY-MM-DDTHH:MM:SSZ>:<body>
#   C:<author>:<created, YYYY-MM-DDTHH:MM:SSZ>:<body>          (a PR comment)
# Reviews dated 2099 come after any ask; 2000, before it.
gql() {
  python3 - "$SANDBOX/gql-$1.json" "$2" "${@:3}" <<'PY'
import json, os, sys
out, head, specs = sys.argv[1], sys.argv[2], sys.argv[3:]
threads, reviews, comments = [], [], []
for s in specs:
    kind, rest = s.split(":", 1)
    if kind == "T":
        tid, res, old, first, replies, path, line, body = rest.split(":", 7)
        url = "https://github.com/o/demo-repo/pull/1#discussion_" + tid
        def node(who, text, n):
            signed = who.endswith("+")
            who = who.rstrip("+")
            kind = "Bot" if who == "coderabbitai" or who.endswith("[bot]") else "User"
            if signed:
                text += "\n\n— me-dev <!-- claude-box:agent -->"
            return {"author": {"login": who, "__typename": kind}, "body": text,
                    "url": url + ("" if n == 0 else "-r%d" % n),
                    "createdAt": "2026-01-01T00:%02d:00Z" % n}
        chain = [node(first, body, 0)]
        if replies not in ("-", first):
            for n, r in enumerate(replies.split(","), 1):
                who, _, text = r.partition("=")
                chain.append(node(who, text or "reply %d" % n, n))
        threads.append({"id": tid, "isResolved": res == "1", "isOutdated": old == "1",
                        "path": path, "line": int(line),
                        "first": {"nodes": chain[:1]}, "recent": {"nodes": chain}})
    elif kind == "C":
        author, rest = rest.split(":", 1)
        comments.append({"author": {"login": author}, "createdAt": rest[:20], "body": rest[21:]})
    else:
        author, state, commit, rest = rest.split(":", 3)
        submitted, body = rest[:20], rest[21:]
        kind = "Bot" if author == "coderabbitai" or author.endswith("[bot]") else "User"
        reviews.append({"author": {"login": author, "__typename": kind}, "state": state, "body": body,
                        "submittedAt": submitted,
                        "url": "https://github.com/o/demo-repo/pull/1#pullrequestreview-%d" % (len(reviews) + 1),
                        "commit": {"oid": commit}})
json.dump({"data": {"repository": {"pullRequest": {
    "headRefOid": head, "state": "OPEN", "isDraft": os.environ.get("GH_DRAFT") == "true",
    "reviewThreads": {"nodes": threads}, "reviews": {"nodes": reviews},
    "comments": {"nodes": comments}}}}},
    open(out, "w"))
PY
}
setcfg() {  # setcfg <python expression applied to c> — edits instance.config.json
  python3 - "$INST/instance.config.json" "$1" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(c, open(sys.argv[1], "w"), indent=2)
PY
}

T="$INST/projects/demo/tasks"
task() {  # task <id> <status> [qa]
  cat > "$T/$1.md" <<EOF
---
type: Task
x-workflow: $2
assignee: software-engineer
target_repo: demo-repo
acceptance_criteria: [ "it works" ]
open_questions: [ ]
pr: [ "https://github.com/o/demo-repo/pull/1" ]
qa: ${3:-}
---

# Context
Test task.

# Notes
EOF
}
writes() { printf '%s\n' "$@" > "$SANDBOX/hook-writes"; }
asks() { grep -c . "$SANDBOX/comments.log" 2>/dev/null || true; }
reset() {
  rm -f "$T"/*.md "$SANDBOX"/gh-head "$SANDBOX"/gql-*.json "$SANDBOX/on-comment.json" \
        "$SANDBOX/hook-writes" "$SANDBOX/merged.log" "$SANDBOX/comments.log" \
        "$SANDBOX/edits.log" "$SANDBOX/labels.log" "$SANDBOX/draft" "$SANDBOX/ready.log" \
        "$SANDBOX/pr-state"
  rm -rf "$CLAUDE_BOX_STATE/harness"/*/approvals "$CLAUDE_BOX_STATE/harness"/*/reviews \
         "$CLAUDE_BOX_STATE/harness"/*/review-limits "$CLAUDE_BOX_STATE/harness"/*/risk \
         "$CLAUDE_BOX_STATE/harness"/*/announced
  : > "$SANDBOX/comments.log"; : > "$SANDBOX/merged.log"; : > "$SANDBOX/claude-argv.log"
  : > "$SANDBOX/claude-prompts.log"
}

export CLAUDE_BOX_SOURCE_ONLY=1
load_runner
unset CLAUDE_BOX_SOURCE_ONLY
resolve_instance "$INST" >/dev/null 2>&1
TICK_DIR="$(mktemp -d)"
DOC="$T/t1.md"
PR="https://github.com/o/demo-repo/pull/1"

# --- asking the review bots ------------------------------------------------------
reset; task t1 in-review approved
review_request "$DOC" >/dev/null 2>&1
assert_eq "the configured bot is asked for a review" "$(cat "$SANDBOX/comments.log")" "$PR|@alteos-dave-ai review"
review_request "$DOC" >/dev/null 2>&1
assert_eq "it is asked once per head" "$(asks)" "1"
printf 'bbb\n' > "$SANDBOX/gh-head"
review_request "$DOC" >/dev/null 2>&1
assert_eq "a new head is asked again" "$(asks)" "2"
review_request "$DOC" force >/dev/null 2>&1
assert_eq "a forced request asks again on the same head" "$(asks)" "3"

reset; task t1 in-review approved
GH_DRAFT=true review_request "$DOC" >/dev/null 2>&1
assert_eq "a draft PR is not sent to the bots" "$(asks)" "0"

setcfg 'c["reviewBots"] = []'
review_request "$DOC" >/dev/null 2>&1
assert_eq "an empty reviewBots asks nobody" "$(asks)" "0"
setcfg 'c["reviewBots"] = ["other-bot", "bad name;rm"]'
review_request "$DOC" >/dev/null 2>&1
assert_eq "reviewBots names who is asked, and a malformed login is skipped" \
  "$(cat "$SANDBOX/comments.log")" "$PR|@other-bot review"
setcfg 'c.pop("reviewBots", None)'

# --- what counts as a finding ------------------------------------------------------
reset; task t1 in-review approved
gql 1 aaa "T:th1:0:0:coderabbitai:coderabbitai:src/a.ts:12:Guard the null" \
          "T:th2:1:0:coderabbitai:coderabbitai:src/b.ts:3:RESOLVED-ONE" \
          "T:th3:0:1:coderabbitai:coderabbitai:src/c.ts:4:OUTDATED-ONE" \
          "T:th4:0:0:coderabbitai:me+:src/d.ts:5:ANSWERED-BY-US"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
f="$(cat "$SANDBOX/f.txt")"
assert_eq "an unanswered thread is a finding" "$rc" "0"
assert_contains "it names the thread" "$f" "th1"
assert_contains "and where it is" "$f" "src/a.ts:12"
assert_contains "and what it says" "$f" "Guard the null"
for gone in RESOLVED-ONE OUTDATED-ONE ANSWERED-BY-US; do
  case "$f" in *"$gone"*) fail "not a finding: $gone" ;; *) ok "not a finding: $gone" ;; esac
done

# Our account is shared by the agents and the person who owns it: an agent signs its replies,
# so an unsigned one is the owner's. Once an agent answered a thread, a bot's follow-up (an
# acknowledgement, a learning) does not reopen it; a person's or the owner's does.
gql 1 aaa "T:th5:0:0:coderabbitai:me+,coderabbitai=Understood I will leave it:src/e.ts:6:ACKED-BY-BOT" \
          "T:th6:0:0:coderabbitai:me+,coderabbitai,me=validate the uuids like the create path:src/f.ts:7:OWNER-ASKED" \
          "T:th7:0:0:coderabbitai:me+,alice=still wrong after the fix:src/g.ts:8:PERSON-ASKED"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
f="$(cat "$SANDBOX/f.txt")"
case "$f" in *ACKED-BY-BOT*) fail "a bot's follow-up after a signed reply reopens the thread" ;;
             *) ok "a bot's follow-up after a signed reply does not reopen the thread" ;; esac
assert_contains "an unsigned reply from our account is the owner's and reopens it" "$f" "validate the uuids like the create path"
assert_contains "and it is named as the owner's" "$f" "account owner"
assert_contains "it points at the owner's comment" "$f" "discussion_th6-r3"
assert_contains "a person's reply after ours reopens it" "$f" "still wrong after the fix"

gql 1 aaa "T:th8:0:0:coderabbitai:me:src/h.ts:9:LEGACY-UNSIGNED"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "an unsigned reply is not an agent's answer" "$rc" "0"

gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2026-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 1 misaligned; 0 smells. - ANSWERED-BODY" \
          "C:me:2026-01-02T00:00:00Z:Re https://github.com/o/demo-repo/pull/1#pullrequestreview-1: kept on purpose. — me-dev <!-- claude-box:agent -->"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a review body answered by a later PR comment from our account is answered" "$rc" "1"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2026-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 1 misaligned; 0 smells. - ANSWERED-BODY" \
          "C:me:2026-01-02T00:00:00Z:@alteos-dave-ai review"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "asking the bot again is not an answer" "$rc" "0"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2026-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 1 misaligned; 0 smells. - ANSWERED-BODY" \
          "C:me:2026-01-02T00:00:00Z:**Verified**: all criteria met. — me-qa <!-- claude-box:agent -->"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a qa verdict after a review body does not answer it" "$rc" "0"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2026-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 1 misaligned; 0 smells. - ANSWERED-BODY" \
          "C:me:2026-01-02T00:00:00Z:Left as is, the owner decided."
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "the owner's unsigned comment after a review body answers it" "$rc" "1"

# A person's review counts when it asks for something: changes requested, or a list of points,
# even inside an approval and on an older commit. A plain approval stays silent.
IGOR="Approving. The move is verbatim.

Non-blocking:
- the version test checks the status but not the message
- the PR body still cites CI on the old head"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a person's approval with points, on an older commit, is a finding" "$rc" "0"
assert_contains "with its points" "$(cat "$SANDBOX/f.txt")" "checks the status but not the message"
gql 1 bbb "R:icostadev:APPROVED:bbb:2026-01-01T00:00:00Z:LGTM, approving."
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a person's approval with no points is not" "$rc" "1"
gql 1 bbb "R:someone:CHANGES_REQUESTED:aaa:2026-01-01T00:00:00Z:please rename it"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a person's changes-requested review of an older commit is a finding" "$rc" "0"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "C:me:2026-01-02T00:00:00Z:Re https://github.com/o/demo-repo/pull/1#pullrequestreview-1: fixed in bbb. — me-dev <!-- claude-box:agent -->"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "the implementer's reply after it, naming it, answers it" "$rc" "1"
# An agent answers the findings it was given: its comment about something else, posted after a
# review arrived mid-round, must not silence that review.
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "C:me:2026-01-02T00:00:00Z:Re dave-ai's body: fixed in bbb. — me-dev <!-- claude-box:agent -->"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "an agent's comment that does not name the review does not answer it" "$rc" "0"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "C:me:2026-01-02T00:00:00Z:**Verified** on bbb. — me-qa <!-- claude-box:agent -->"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a qa verdict after it does not" "$rc" "0"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "C:me:2026-01-02T00:00:00Z:I will do these in a follow-up."
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "the owner's own comment after it answers it" "$rc" "1"
gql 1 bbb "C:me:2025-12-31T00:00:00Z:Fixed in aaa: earlier. — me-dev <!-- claude-box:agent -->" \
          "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a reply from before the review does not answer it" "$rc" "0"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "C:me:2026-01-02T00:00:00Z:@alteos-dave-ai review"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "asking the bot again does not answer a person" "$rc" "0"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "C:me:2026-01-02T00:00:00Z:Re https://github.com/o/demo-repo/pull/1#pullrequestreview-1: fixed in bbb. — me-dev <!-- claude-box:agent -->" \
          "R:alice:COMMENTED:bbb:2026-01-03T00:00:00Z:- SECOND-ROUND still racy"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
f="$(cat "$SANDBOX/f.txt")"
assert_eq "a reply answers only the reviews before it" "$rc" "0"
assert_contains "the later one is the finding" "$f" "SECOND-ROUND"
case "$f" in *"checks the status"*) fail "an answered review is listed again" ;;
             *) ok "the answered one is not listed again" ;; esac
gql 1 bbb "R:icostadev:COMMENTED:bbb:2026-01-01T00:00:00Z:"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "the empty review that carries inline comments is not" "$rc" "1"
gql 1 bbb "R:icostadev:DISMISSED:aaa:2026-01-01T00:00:00Z:$IGOR"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a dismissed review is not" "$rc" "1"
gql 1 bbb "R:coderabbitai:COMMENTED:bbb:2026-01-01T00:00:00Z:Actionable comments posted: 1
- src/a.ts: guard the null"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a bot's review summary with a list is not" "$rc" "1"
for ask in "@coderabbitai full review" "@alteos-dave-ai review please"; do
  gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" "C:me:2026-01-02T00:00:00Z:$ask"
  review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
  assert_eq "an owner's bot command does not answer a person: $ask" "$rc" "0"
done
# A person's latest verdict is their word: approving after asking for changes settles the ask.
gql 1 bbb "R:someone:CHANGES_REQUESTED:aaa:2026-01-01T00:00:00Z:please rename it" \
          "R:someone:APPROVED:bbb:2026-01-02T00:00:00Z:LGTM now."
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a person's later approval settles their own change request" "$rc" "1"
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" \
          "R:icostadev:CHANGES_REQUESTED:bbb:2026-01-02T00:00:00Z:RENAME-IT after all"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
f="$(cat "$SANDBOX/f.txt")"
assert_contains "their later change request is the finding" "$f" "RENAME-IT"
case "$f" in *"checks the status"*) fail "a superseded review is listed" ;;
             *) ok "the review it supersedes is not" ;; esac
gql 1 bbb "R:icostadev:APPROVED:aaa:2026-01-01T00:00:00Z:$IGOR" "R:icostadev:COMMENTED:bbb:2026-01-02T00:00:00Z:"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a later inline-comment review does not supersede their points" "$rc" "0"

msg="$(review_message "$SANDBOX/f.txt")"
assert_contains "the implementer is told to sign every reply" "$msg" "<!-- claude-box:agent -->"
assert_contains "and that unsigned comments from our account are the owner's" "$msg" "without that signature"
case "$msg" in *"a human decides"*) fail "a declined finding is left for a human" ;;
               *) ok "a declined finding is settled by the agent, not left for a human" ;; esac
# The signature is <login>-<agent>, as other agents on these repos sign, so the owner can tell
# who answered.
assert_contains "the dev agent signs as the dev agent" "$(review_message "$SANDBOX/f.txt" lead-dev)" "— me-dev <!-- claude-box:agent -->"
assert_contains "a software-engineer is a dev agent too" "$(review_message "$SANDBOX/f.txt" software-engineer)" "— me-dev <!-- claude-box:agent -->"
assert_contains "every box is told its own signature: qa" "$(role_system_prompt qa-reviewer 2>/dev/null)" "— me-qa <!-- claude-box:agent -->"
assert_contains "every box is told its own signature: pm" "$(role_system_prompt project-manager 2>/dev/null)" "— me-pm <!-- claude-box:agent -->"

gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 1 bug; 0 misaligned; 0 smells. - **Bug**: BODY-ONLY"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a bot review of this head that reports a bug is a finding" "$rc" "0"
assert_contains "with its body" "$(cat "$SANDBOX/f.txt")" "BODY-ONLY"

gql 1 aaa "R:alteos-dave-ai:COMMENTED:old:2099-01-01T00:00:00Z:Reviewed at old: 2 bugs; 0 misaligned; 0 smells."
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a bot review of an older head is not" "$rc" "1"

gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 2 smells."
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "smells alone in a review body are not (they come as threads)" "$rc" "1"

gql 1 aaa "R:someone:CHANGES_REQUESTED:aaa:2099-01-01T00:00:00Z:please rename it"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "a person's changes-requested review of this head is a finding" "$rc" "0"
assert_contains "with its body" "$(cat "$SANDBOX/f.txt")" "please rename it"

gql 1 aaa "R:me:CHANGES_REQUESTED:aaa:2099-01-01T00:00:00Z:my own"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "our own review is not" "$rc" "1"

# --- approved work a box parked as blocked ----------------------------------------
# Approved with a PR open, nothing is left for a box to do: the review bots, a human and the
# merge gates take it from here. A box that parks it ("a human merges") stops the bot loop,
# so the host moves it back to review and keeps the box's reason as a note.
reset; task t1 blocked approved; task t2 blocked changes-requested
for d in "$T/t1.md" "$T/t2.md"; do
  sed -i.bak 's/^qa: \(.*\)$/qa: \1\
blocked_reason: "a human merges"/' "$d" && rm -f "$d.bak"
done
board_normalise projects >/dev/null 2>&1
assert_eq "an approved task with a PR is not blocked" "$(task_status "$T/t1.md")" "in-review"
assert_eq "its reason is cleared" "$(task_field "$T/t1.md" blocked_reason | tr -d '"')" ""
assert_contains "and kept as a note" "$(cat "$T/t1.md")" "a human merges"
assert_eq "a task waiting on changes stays blocked" "$(task_status "$T/t2.md")" "blocked"

# --- waiting for the bots -------------------------------------------------------
reset; task t1 in-review approved
review_request "$DOC" >/dev/null 2>&1
review_pending "$DOC"; rc=$?
assert_eq "a bot asked about this head that has not reviewed it is pending" "$rc" "0"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2000-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 1 smell."
review_pending "$DOC"; rc=$?
assert_eq "a review from before the ask does not answer it" "$rc" "0"
gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
review_pending "$DOC"; rc=$?
assert_eq "its review of this head settles it" "$rc" "1"

# --- has the bot approved this head? -------------------------------------------
reset; task t1 in-review approved
gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
review_approved "$DOC"; rc=$?
assert_eq "an APPROVED review of this head is an approval" "$rc" "0"
gql 1 aaa "R:alteos-dave-ai:APPROVED:old:2099-01-01T00:00:00Z:x"
review_approved "$DOC"; rc=$?
assert_eq "an approval of an older head is not" "$rc" "1"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2026-01-01T00:00:00Z:x" "R:alteos-dave-ai:APPROVED:aaa:2026-01-02T00:00:00Z:y"
review_approved "$DOC"; rc=$?
assert_eq "the latest review of this head decides (approved last)" "$rc" "0"
gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2026-01-01T00:00:00Z:x" "R:alteos-dave-ai:COMMENTED:aaa:2026-01-02T00:00:00Z:y"
review_approved "$DOC"; rc=$?
assert_eq "the latest review of this head decides (commented last)" "$rc" "1"
gql 1 aaa "R:alice:APPROVED:aaa:2026-01-01T00:00:00Z:lgtm"
review_approved "$DOC"; rc=$?
assert_eq "a human's approval of this head is an approval too" "$rc" "0"

# --- an unanswered ask goes stale -------------------------------------------------
reset; task t1 in-review approved
review_request "$DOC" >/dev/null 2>&1; : > "$SANDBOX/comments.log"
review_ask_again "$DOC" >/dev/null 2>&1; rc=$?
assert_eq "a fresh unanswered ask is not repeated" "$rc:$(asks)" "1:0"
sed -i.bak 's/\t[0-9TZ:-]*$/\t2000-01-01T00:00:00Z/' "$(review_record "$DOC")"
review_ask_again "$DOC" >/dev/null 2>&1; rc=$?
assert_eq "an ask unanswered for longer than the wait is repeated" "$rc:$(asks)" "0:1"

# --- the bot's usage limit --------------------------------------------------------
reset; task t1 in-review approved
review_request "$DOC" >/dev/null 2>&1; : > "$SANDBOX/comments.log"
gql 1 aaa "C:alteos-dave-ai:2099-01-01T14:39:12Z:**@alteos-dave-ai review** --- @me I could not finish the review because I hit the usage limit, which resets at 3:40 PM UTC."
review_pending "$DOC"; rc=$?
assert_eq "a usage-limit reply answers the ask" "$rc" "1"
assert_eq "the reset it names is remembered" "$(review_limited alteos-dave-ai)" "2099-01-01T15:40:00Z"
review_request "$DOC" force >/dev/null 2>&1
assert_eq "a bot at its limit is not asked, even when forced" "$(asks)" "0"
review_ask_again "$DOC" >/dev/null 2>&1; rc=$?
assert_eq "nor asked again before the reset" "$rc:$(asks)" "1:0"
assert_contains "the limit is reported with its reset" "$(review_limit_report)" "usage limit until 2099-01-01T15:40:00Z"
for spec in "2099-01-01T10:00:00Z|the usage limit was reached.|2099-01-01T15:00:00Z" \
            "2099-01-01T01:48:24Z|I reached my usage limit, which resets at 02:00 UTC.|2099-01-01T02:00:00Z" \
            "2099-01-01T16:39:31Z|I reached my usage limit, which resets at 5pm UTC.|2099-01-01T17:00:00Z" \
            "2099-01-01T23:10:00Z|I reached the usage limit until 1:05am UTC.|2099-01-02T01:05:00Z"; do
  IFS='|' read -r at why want <<< "$spec"
  rm -rf "$CLAUDE_BOX_STATE/harness"/*/review-limits
  gql 1 aaa "C:alteos-dave-ai:$at:@me I could not finish the review because $why"
  review_pending "$DOC" >/dev/null 2>&1
  assert_eq "reset of '$why'" "$(review_limited alteos-dave-ai)" "$want"
done
# The reset passed: the ask that met the limit is repeated, past the cap too.
rm -rf "$CLAUDE_BOX_STATE/harness"/*/review-limits
{ printf '%s\talteos-dave-ai\taaa\t2000-01-01T00:00:00Z\n' "$PR"; printf '%s\talteos-dave-ai\taaa\t2000-01-01T00:00:01Z\n' "$PR"; } > "$(review_record "$DOC")"
gql 1 aaa "C:alteos-dave-ai:2000-01-01T14:39:12Z:**@alteos-dave-ai review** --- @me I could not finish the review because I hit the usage limit, which resets at 3:40 PM UTC."
review_ask_again "$DOC" >/dev/null 2>&1; rc=$?
assert_eq "after the reset the bot is asked again, whatever the cap" "$rc:$(asks)" "0:1"

# --- autonomy: nothing merges over an unanswered thread --------------------------
reset; task t1 in-review approved
mkdir -p "$(dirname "$(approval_path "$DOC")")"; printf '%s\t%s\n' "$PR" aaa > "$(approval_path "$DOC")"
autonomy_merge full >/dev/null 2>&1
assert_fails "no approval from the review bot on this head blocks the merge" grep -q . "$SANDBOX/merged.log"
gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
autonomy_merge full >/dev/null 2>&1
assert_ok "with it, an approved, green PR with no findings merges" grep -q 'pull/1' "$SANDBOX/merged.log"
reset; task t1 in-review approved
mkdir -p "$(dirname "$(approval_path "$DOC")")"; printf '%s\t%s\n' "$PR" aaa > "$(approval_path "$DOC")"
gql 1 aaa "T:th1:0:0:coderabbitai:coderabbitai:src/a.ts:1:open thread" "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
out="$(autonomy_merge full 2>&1)"
assert_fails "an unanswered thread blocks the merge" grep -q . "$SANDBOX/merged.log"
assert_contains "and says why" "$out" "unanswered review"
rm -rf "$TICK_DIR"

# --- risk labels ------------------------------------------------------------------
reset; task t1 in-review
risk_label "$DOC" >/dev/null 2>&1
assert_fails "a task with no risk level labels nothing" test -s "$SANDBOX/edits.log"
set_task_field "$DOC" risk medium
risk_label "$DOC" >/dev/null 2>&1
assert_eq "its level goes on the PR, the other levels off" "$(cat "$SANDBOX/edits.log")" \
  "$PR --add-label risk:medium --remove-label risk:low --remove-label risk:high"
assert_eq "the labels are created in the PR's repo" "$(cat "$SANDBOX/labels.log")" \
  "$(printf 'risk:low o/demo-repo\nrisk:medium o/demo-repo\nrisk:high o/demo-repo')"
: > "$SANDBOX/edits.log"
risk_label "$DOC" >/dev/null 2>&1
assert_fails "a level is applied once, so a human's relabel stands" test -s "$SANDBOX/edits.log"
set_task_field "$DOC" risk High
risk_label "$DOC" >/dev/null 2>&1
assert_eq "a changed level relabels" "$(cat "$SANDBOX/edits.log")" \
  "$PR --add-label risk:high --remove-label risk:low --remove-label risk:medium"
: > "$SANDBOX/edits.log"; set_task_field "$DOC" risk 'severe"; rm -rf /'
risk_label "$DOC" >/dev/null 2>&1
assert_fails "anything but low, medium or high is ignored" test -s "$SANDBOX/edits.log"
reset; task t2 in-progress; set_task_field "$T/t2.md" risk low
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_contains "a tick labels the PRs of a task in progress" "$(cat "$SANDBOX/edits.log")" "--add-label risk:low"
rm -f "$T/t2.md"

# --- harness do -----------------------------------------------------------------
"$CB" harness autonomy promote -y --panel "$INST" >/dev/null 2>&1
export CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake-do"; mkdir -p "$CLAUDE_BOX_FAKE_STATE"
ARGV="$CLAUDE_BOX_FAKE_STATE/argv.log"
TASK=projects/demo/tasks/t1.md

# Threads already there when qa approves: back to the implementer at once, no bot asked for a
# head that is about to change. The fix is reviewed again, then the bot reviews the new head.
reset; task t1 in-review; : > "$ARGV"
gql 1 aaa "T:th1:0:0:coderabbitai:coderabbitai:src/a.ts:12:Guard the null"
gql fixed bbb "T:th1:1:0:coderabbitai:me+:src/a.ts:12:Guard the null"
gql on-comment bbb "R:alteos-dave-ai:APPROVED:bbb:2099-01-01T00:00:00Z:Reviewed at bbb: 0 bugs; 0 misaligned; 0 smells." \
                   "T:th1:1:0:coderabbitai:me+:src/a.ts:12:Guard the null"
mv "$SANDBOX/gql-on-comment.json" "$SANDBOX/on-comment.json"
writes "*-qa-reviewer-t1|$DOC|qa|approved" \
       "*-software-engineer-t1|-|__head|bbb" \
       "*-software-engineer-t1|$SANDBOX/gql-1.json|__copy|$SANDBOX/gql-fixed.json"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
assert_ok "the implementer is handed the unanswered thread" grep -q 'discussion_th1' "$ARGV"
assert_contains "and told to reply on it" "$(cat "$ARGV")" "Fixed in"
assert_eq "the fix is reviewed again and approved" "$(task_field "$DOC" qa)" "approved"
assert_eq "the bot is asked only about the new head" "$(cat "$SANDBOX/comments.log")" "$PR|@alteos-dave-ai review"

# A task left blocked still gets the threads open on its PR: the blocked brief adds to the
# implementer's instructions, it does not replace them.
reset; task t1 blocked; : > "$ARGV"
sed -i.bak 's/^qa: *$/qa:\
blocked_reason: "waits on a human decision"/' "$T/t1.md" && rm -f "$T/t1.md.bak"
gql 1 aaa "T:th1:0:0:coderabbitai:coderabbitai:src/a.ts:12:Guard the null"
"$CB" harness do "$INST" --task "$TASK" --max-rounds 1 >/dev/null 2>&1
assert_ok "a blocked task's implementer is told it was blocked" grep -q 'left BLOCKED' "$ARGV"
assert_ok "and still handed the unanswered thread" grep -q 'discussion_th1' "$ARGV"

# No threads yet: the bot is asked, the host waits for it, and what it finds goes back.
reset; task t1 in-review; : > "$ARGV"
gql on-comment aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 1 misaligned; 0 smells." \
                   "T:dv1:0:0:alteos-dave-ai:alteos-dave-ai:src/b.ts:7:Misaligned name"
mv "$SANDBOX/gql-on-comment.json" "$SANDBOX/on-comment.json"
writes "*-qa-reviewer-t1|$DOC|qa|approved"
out="$(CLAUDE_BOX_REVIEW_ROUNDS=2 "$CB" harness do "$INST" --task "$TASK" --max-rounds 1 2>&1)"
assert_eq "the bot is asked once qa approves" "$(asks)" "1"
assert_ok "and its finding reaches the implementer" grep -q 'discussion_dv1' "$ARGV"
assert_eq "review rounds do not spend the qa rounds: two send-backs under --max-rounds 1" \
  "$(grep -cE -- '^claude-box-.*-software-engineer-t1(-[0-9]+)?$' "$ARGV")" "2"
assert_contains "a spent review budget points at the dashboard's Review again" "$out" "Review again"

# The bot never answers: it is asked again after each wait, up to the cap per head; then the run
# stops, the approval stands, nothing is sent back.
reset; task t1 in-review; : > "$ARGV"
writes "*-qa-reviewer-t1|$DOC|qa|approved"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 2 2>&1)"
assert_eq "a silent bot is asked again after the wait, up to the cap" "$(asks)" "2"
assert_contains "then the run says so" "$out" "no review from alteos-dave-ai"
assert_eq "and the approval stands" "$(task_field "$DOC" qa)" "approved"
assert_fails "and the implementer is not sent anything" grep -q -- '-software-engineer-t1' "$ARGV"

# --review asks again about the same head; a plain resume does not.
gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
"$CB" harness do "$INST" --task "$TASK" --max-rounds 2 >/dev/null 2>&1
assert_eq "a resume does not ask about a head already asked about" "$(asks)" "2"
"$CB" harness do "$INST" --task "$TASK" --review --max-rounds 2 >/dev/null 2>&1
assert_eq "--review asks again" "$(asks)" "3"

# Approved in an earlier run while its PR was still a draft: marked ready, then the bot is asked.
reset; task t1 in-review approved; : > "$ARGV"; printf 'true\n' > "$SANDBOX/draft"
mkdir -p "$(dirname "$(approval_path "$DOC")")"; printf '%s\t%s\n' "$PR" aaa > "$(approval_path "$DOC")"
gql on-comment aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
mv "$SANDBOX/gql-on-comment.json" "$SANDBOX/on-comment.json"
"$CB" harness do "$INST" --task "$TASK" --max-rounds 2 >/dev/null 2>&1
assert_eq "an approved draft is marked ready for review" "$(cat "$SANDBOX/draft")" "false"
assert_eq "and the bot is asked about it" "$(asks)" "1"
reset; task t1 in-review approved; printf 'true\n' > "$SANDBOX/draft"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick marks an approved draft ready too" "$(cat "$SANDBOX/draft")" "false"

# Everything answered but no approval: the bot is asked again, until it approves.
reset; task t1 in-review; : > "$ARGV"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 1 smell." \
          "T:sm1:0:0:alteos-dave-ai:me+:src/a.ts:3:a smell we declined"
writes "*-qa-reviewer-t1|$DOC|qa|approved"
"$CB" harness do "$INST" --task "$TASK" --max-rounds 3 >/dev/null 2>&1  # asks once, then again
gql on-comment aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
mv "$SANDBOX/gql-on-comment.json" "$SANDBOX/on-comment.json"
rm -rf "$CLAUDE_BOX_STATE/harness"/*/reviews; : > "$SANDBOX/comments.log"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 1 smell." \
          "T:sm1:0:0:alteos-dave-ai:me+:src/a.ts:3:a smell we declined"
mv "$SANDBOX/on-comment.json" "$SANDBOX/on-comment.later"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
assert_eq "a bot that has not approved is asked again, up to the cap per head" "$(asks)" "2"
assert_contains "and the cap points at Review again" "$out" "Review again"
assert_fails "an answered thread is not sent back again" grep -q -- '-software-engineer-t1' "$ARGV"
rm -rf "$CLAUDE_BOX_STATE/harness"/*/reviews; : > "$SANDBOX/comments.log"
mv "$SANDBOX/on-comment.later" "$SANDBOX/on-comment.json"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2026-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 1 smell." \
          "T:sm1:0:0:alteos-dave-ai:me+:src/a.ts:3:a smell we declined"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
assert_eq "it stops asking once the bot approves" "$(asks)" "1"
case "$out" in *"has not approved"*) fail "an approval ends the asking" ;; *) ok "an approval ends the asking" ;; esac

# A thread left open blocks alteos-dave-ai: it approves nothing while one is unresolved. A thread
# an agent answered but left open counted as done, so the run asked the bot until the cap and
# said "every point raised on it is answered". Such a thread goes to the implementer once —
# resolve it if the reply settled it, leave it if it waits on the owner — and after that it is
# the owner's: the run names it and stops asking.
REFUSED="R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells.

Not approved: 1 review threads are still unresolved."
reset; task t1 in-review approved
gql 1 aaa "$REFUSED" "T:op1:0:0:coderabbitai:me+=Left as is because it is a human call:src/a.ts:5:OPEN-ONE"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
f="$(cat "$SANDBOX/f.txt")"
assert_eq "an answered thread the bot's refusal counts is a finding" "$rc" "0"
assert_contains "named as an open thread, by its id" "$f" "open thread op1"
assert_contains "with the reply it already has" "$f" "Left as is because it is a human call"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "it is handed over once" "$rc" "1"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 1 smell." \
          "T:op2:0:0:coderabbitai:me+:src/a.ts:5:NO-REFUSAL"
review_findings "$DOC" "$SANDBOX/f.txt" >/dev/null 2>&1; rc=$?
assert_eq "without the refusal an answered thread stays answered" "$rc" "1"

# In a run: the implementer gets the open thread once, qa's approval stands (resolving a thread
# changes no code), and a thread it leaves open is named as yours, with no ask spent on it.
reset; task t1 in-review; : > "$ARGV"
gql 1 aaa "$REFUSED" "T:op1:0:0:coderabbitai:me+=Left as is because it is a human call:src/a.ts:5:OPEN-ONE"
writes "*-qa-reviewer-t1|$DOC|qa|approved"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
assert_ok "the open thread goes to the implementer" grep -q 'open thread op1' "$ARGV"
assert_eq "once" "$(grep -cE -- '^claude-box-.*-software-engineer-t1(-[0-9]+)?$' "$ARGV")" "1"
assert_eq "qa is not asked again over a thread" "$(grep -cE -- '^claude-box-.*-qa-reviewer-t1(-[0-9]+)?$' "$ARGV")" "1"
assert_eq "and its approval stands" "$(task_field "$DOC" qa)" "approved"
assert_contains "the run names the thread left for you" "$out" "discussion_op1"
assert_eq "and asks the bot nothing while it is open" "$(asks)" "0"

# Resolved by the implementer after the asks at this head ran out: the bot's refusal is stale,
# so it is asked once more, past the cap.
reset; task t1 in-review; : > "$ARGV"
gql 1 aaa "$REFUSED" "T:op1:0:0:coderabbitai:me+=Fixed in abc:src/a.ts:5:OPEN-ONE"
gql resolved aaa "$REFUSED" "T:op1:1:0:coderabbitai:me+=Fixed in abc:src/a.ts:5:OPEN-ONE"
gql on-comment aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-02T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
mv "$SANDBOX/gql-on-comment.json" "$SANDBOX/on-comment.json"
mkdir -p "$(dirname "$(review_record "$DOC")")"
printf '%s\t%s\t%s\t%s\n' "$PR" alteos-dave-ai aaa 2026-01-01T00:00:00Z "$PR" alteos-dave-ai aaa 2026-01-01T00:01:00Z \
  > "$(review_record "$DOC")"
writes "*-qa-reviewer-t1|$DOC|qa|approved" \
       "*-software-engineer-t1|$SANDBOX/gql-1.json|__copy|$SANDBOX/gql-resolved.json"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
assert_eq "a refusal over threads now resolved is asked once more, past the cap" "$(asks)" "1"
case "$out" in *"has not approved"*) fail "and the bot's approval ends it" ;; *) ok "and the bot's approval ends it" ;; esac

# A bot at its usage limit: the run waits for the reset or a human approval, at most
# CLAUDE_BOX_REVIEW_LIMIT_WAIT, and does not ask again before the reset.
reset; task t1 in-review; : > "$ARGV"
gql on-comment aaa "C:alteos-dave-ai:2099-01-01T14:39:12Z:**@alteos-dave-ai review** --- @me I could not finish the review because I reached my usage limit, which resets at 3:40 PM UTC."
mv "$SANDBOX/gql-on-comment.json" "$SANDBOX/on-comment.json"
writes "*-qa-reviewer-t1|$DOC|qa|approved"
out="$(CLAUDE_BOX_REVIEW_LIMIT_WAIT=2 "$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
assert_eq "a limited bot is asked once" "$(asks)" "1"
assert_contains "the run waits for the reset or a human approval" "$out" "waiting for the reset or a human approval"
assert_contains "the run says why it stopped" "$out" "usage limit until 2099-01-01T15:40:00Z"
assert_contains "and that a human approval lets it through" "$out" "A human approval of the pull request"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick does not ask it before the reset" "$(asks)" "1"
gql 1 aaa "C:alteos-dave-ai:2099-01-01T14:39:12Z:**@alteos-dave-ai review** --- @me I could not finish the review because I reached my usage limit, which resets at 3:40 PM UTC." "R:alice:APPROVED:aaa:2099-01-01T15:00:00Z:lgtm"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 3 2>&1)"
case "$out" in *"usage limit"*|*"has not approved"*) fail "a human approval ends the wait" ;; *) ok "a human approval ends the wait" ;; esac
assert_eq "and nobody is asked again" "$(asks)" "1"

# A task sent back by a tick is resumed with its findings in hand.
reset; task t1 in-progress changes-requested; : > "$ARGV"
gql 1 aaa "T:th9:0:0:coderabbitai:coderabbitai:src/z.ts:9:Fix z"
"$CB" harness do "$INST" --task "$TASK" --max-rounds 1 >/dev/null 2>&1
assert_ok "an in-progress task's implementer gets the open threads" grep -q 'discussion_th9' "$ARGV"

# A pull request you merged is the task's end: resume records it done instead of reviewing a PR
# that is no longer open. Only when every PR on it merged; a closed one is not a merge.
reset; task t1 in-review approved; : > "$ARGV"; printf 'MERGED\n' > "$SANDBOX/pr-state"
out="$("$CB" harness do "$INST" --task "$TASK" --max-rounds 2 2>&1)"
assert_eq "a task whose PRs all merged is done on resume" "$(task_status "$DOC")" "done"
assert_contains "and says so in the task" "$(cat "$DOC")" "every pull request merged"
assert_eq "and no box ran for it" "$(grep -c -e '-qa-reviewer-t1$' -e '-software-engineer-t1$' "$ARGV")" "0"
assert_eq "nor was any bot asked" "$(asks)" "0"
reset; task t1 in-review approved; printf 'CLOSED\n' > "$SANDBOX/pr-state"
"$CB" harness do "$INST" --task "$TASK" --max-rounds 1 >/dev/null 2>&1
assert_eq "a closed, unmerged PR leaves the task where it was" "$(task_status "$DOC")" "in-review"

# Merged while the run works on it: the next round sees it and stops, no review of a merged PR.
reset; task t1 in-review; : > "$ARGV"
writes "*-qa-reviewer-t1|$DOC|qa|changes-requested" "*-software-engineer-t1|-|__state|MERGED"
"$CB" harness do "$INST" --task "$TASK" --max-rounds 3 >/dev/null 2>&1
assert_eq "a PR merged during the run ends the task done" "$(task_status "$DOC")" "done"
assert_eq "with no second review" "$(grep -c -e '-qa-reviewer-t1$' "$ARGV")" "1"
assert_ok "a task's box carries its project, since task ids repeat across projects" \
  grep -q -e "^claude-box-h-[^/]*-demo-qa-reviewer-t1$" "$ARGV"

# --- harness tick ---------------------------------------------------------------
reset; task t1 in-review approved
mkdir -p "$(dirname "$(approval_path "$DOC")")"; printf '%s\t%s\n' "$PR" aaa > "$(approval_path "$DOC")"
gql 1 aaa "T:th1:0:0:coderabbitai:coderabbitai:src/a.ts:1:open thread"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick sends an approved task with open threads back" "$(task_field "$DOC" qa)" "changes-requested"
assert_fails "and withdraws its approval" test -s "$(approval_path "$DOC")"
assert_contains "and says why in the task" "$(cat "$DOC")" "unanswered review"
assert_eq "without asking the bot about a head that will change" "$(asks)" "0"

reset; task t1 in-review approved
mkdir -p "$(dirname "$(approval_path "$DOC")")"; printf '%s\t%s\n' "$PR" aaa > "$(approval_path "$DOC")"
gql 1 aaa "R:icostadev:APPROVED:old:2026-01-01T00:00:00Z:Approving.
- assert the message too"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick sends an approved task with a person's unanswered points back" "$(task_field "$DOC" qa)" "changes-requested"

reset; task t1 in-review approved
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick asks the bot about an approved head with no findings" "$(asks)" "1"
assert_eq "and leaves the approval alone" "$(task_field "$DOC" qa)" "approved"
CLAUDE_BOX_REVIEW_TIMEOUT=600 "$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a second tick does not ask while the bot has not answered" "$(asks)" "1"
gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 1 smell." \
          "T:sm1:0:0:alteos-dave-ai:me+:src/a.ts:3:a smell we declined"
"$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick asks again when the bot answered without approving and nothing is open" "$(asks)" "2"


# --- announcing a reviewed PR in Slack ---------------------------------------------
# The host posts it with one headless `claude` call that may use nothing but the Slack send tool.
# A fake stands in for claude: it logs its argv and plays what the session would stream.
cat > "$SANDBOX/claude" <<'FAKE'
#!/usr/bin/env bash
printf '%q ' "$@" >> "$SANDBOX/claude-argv.log"; printf '\n' >> "$SANDBOX/claude-argv.log"
[ "$1" = -p ] && printf '%s\n' "$2" >> "$SANDBOX/claude-prompts.log"
mode="${FAKE_CLAUDE:-ok}"
case "$mode" in
  hang)     exec sleep 30 ;;
  stubborn) trap '' TERM; exec sleep 30 ;;
esac
exec python3 - "$mode" <<'PY'
import json, os, sys
mode = sys.argv[1]
text = open(os.environ["FAKE_TEXT_FILE"]).read() if os.environ.get("FAKE_TEXT_FILE") else ""
link = "https://alteos.slack.com/archives/CD2J5C2Q6/p1700000000000100"
def say(**e):
    print(json.dumps(e), flush=True)
def use(i, chan="CD2J5C2Q6", msg=None, **extra):
    say(type="assistant", message={"content": [{"type": "tool_use", "id": i,
        "name": "mcp__claude_ai_Slack__slack_send_message",
        "input": dict({"channel_id": chan, "message": text if msg is None else msg}, **extra)}]})
def res(i, body, error=False):
    c = {"type": "tool_result", "tool_use_id": i, "content": [{"type": "text", "text": body}]}
    if error:
        c["is_error"] = True
    say(type="user", message={"content": [c]})
def final(t):
    say(type="result", result=t)
if mode == "ok":
    use("tu1"); res("tu1", "Message sent: " + link); final(link)
elif mode == "error":
    use("tu1"); res("tu1", "channel_not_found", True); final("The message could not be sent.")
elif mode == "nosend":
    final("Slack is not authenticated")
elif mode == "sendhang":
    use("tu1"); os.execvp("sleep", ["sleep", "30"])
elif mode == "wrongchannel":
    use("tu1", "C0OTHER"); res("tu1", "Message sent: " + link); final(link)
elif mode == "timeouterr":
    use("tu1"); res("tu1", "MCP error -32001: Request timed out", True); final("timed out")
elif mode == "errthenok":
    use("tu1"); res("tu1", "channel_not_found", True)
    use("tu2", "#pull-request-review"); res("tu2", "Message sent: " + link); final(link)
elif mode == "okthenother":
    use("tu1"); res("tu1", "Message sent: " + link); use("tu2", "C0GENERAL"); res("tu2", "Message sent"); final(link)
elif mode == "othertext":
    use("tu1", msg="something else"); res("tu1", "Message sent: " + link); final(link)
elif mode == "thread":
    use("tu1", thread_ts="1700000000.000100"); res("tu1", "Message sent: " + link); final(link)
elif mode == "evillink":
    use("tu1"); res("tu1", "Message sent: https://evilslack.com/archives/C1/p1"); final("https://evilslack.com/archives/C1/p1")
PY
FAKE
chmod +x "$SANDBOX/claude"
export CLAUDE_BOX_HOST_CLAUDE="$SANDBOX/claude" CLAUDE_BOX_ANNOUNCE_TIMEOUT=2 FAKE_TEXT_FILE="$SANDBOX/ann-text"
calls() { grep -c . "$SANDBOX/claude-argv.log" 2>/dev/null || true; }
record() { head -n 1 "$(announce_record "$PR")" 2>/dev/null || true; }
ann() {  # ann <mode> <text> — one announce_post; its status in $ANN_RC, its words in $ANN_OUT
  printf '%s' "$2" > "$SANDBOX/ann-text"
  ANN_OUT="$(FAKE_CLAUDE="$1" announce_post CD2J5C2Q6 "$2" "$PR" 2>&1)"; ANN_RC=$?
}
LINE='Fix the thing — Make it work. [github.com/o/demo-repo/pull/1](https://github.com/o/demo-repo/pull/1)'

reset; ann ok "$LINE"
assert_eq "an announcement is sent" "$ANN_RC" "0"
assert_eq "by one call" "$(calls)" "1"
assert_contains "allowed only the Slack send tool" "$(cat "$SANDBOX/claude-argv.log")" \
  "--allowedTools mcp__claude_ai_Slack__slack_send_message mcp__plugin_slack_slack__slack_send_message"
assert_contains "on haiku" "$(cat "$SANDBOX/claude-argv.log")" "--model haiku"
assert_eq "and the message link is recorded" "$(record)" "https://alteos.slack.com/archives/CD2J5C2Q6/p1700000000000100"
ann ok "$LINE"
assert_eq "an announced PR is never announced again" "$ANN_RC/$(calls)" "1/1"

reset; ann error "$LINE"
assert_eq "a Slack error is not an announcement" "$ANN_RC/$(record)" "1/"
assert_contains "and says what Slack answered" "$ANN_OUT" "channel_not_found"

reset; ann nosend "$LINE"
assert_eq "a call that never tried to send leaves nothing recorded, so a later check tries again" "$ANN_RC/$(record)" "1/"

reset; t0=$(date +%s); ann hang "$LINE"
assert_ok "a call that hangs is stopped at the timeout" test "$(( $(date +%s) - t0 ))" -le 6
assert_eq "and, having sent nothing, is tried again later" "$ANN_RC/$(record)" "1/"

reset; ann sendhang "$LINE"
assert_contains "a send with no answer is recorded as unconfirmed" "$(record)" "unknown"
ann ok "$LINE"
assert_eq "and never repeated" "$ANN_RC/$(calls)" "1/1"

reset; ann wrongchannel "$LINE"
assert_contains "a send to another channel is not counted" "$ANN_OUT" "other than asked"
assert_contains "and is not repeated either" "$(record)" "unknown"

reset; EVIL='Fix $(touch '"$SANDBOX"'/pwned) and `touch '"$SANDBOX"'/pwned2` "quoted" it'"'"'s'
ann ok "$EVIL"
assert_eq "text with shell syntax is sent as it is" "$ANN_RC" "0"
assert_fails "and runs nothing" test -e "$SANDBOX/pwned"
assert_fails "not even in backticks" test -e "$SANDBOX/pwned2"

# Only a send Slack plainly refused is safe to try again: anything else may have posted.
reset; ann timeouterr "$LINE"
assert_contains "a send that errored without a clear refusal is unconfirmed" "$(record)" "unknown"
ann ok "$LINE"
assert_eq "and is never tried again" "$(calls)" "1"
reset; ann errthenok "$LINE"
assert_contains "a retry inside the call is seen: the PR is never posted again" "$(record)" "unknown"
assert_contains "and the run says how many sends there were" "$ANN_OUT" "2 sends"
reset; ann okthenother "$LINE"
assert_contains "a second send elsewhere is not taken for a clean post" "$(record)" "unknown"
reset; ann othertext "$LINE"
assert_contains "a send of other text is not counted" "$(record)" "unknown"
reset; ann thread "$LINE"
assert_contains "nor a reply in a thread" "$(record)" "unknown"
reset; t0=$(date +%s); ann stubborn "$LINE"
assert_ok "a call that ignores the stop is killed" test "$(( $(date +%s) - t0 ))" -le 12
reset; ann evillink "$LINE"
assert_eq "a link outside slack.com is not recorded" "$(record)" "posted"


# --- what is announced, and when ---------------------------------------------------
setcfg 'c["slack"] = {"channel": "CD2J5C2Q6"}'
S1="$T/s1.md"
stask() {  # an in-review task qa approved at aaa, whose PR the bot approved at aaa
  reset
  rm -f "$SANDBOX/pr-title" "$SANDBOX/pr-base" "$SANDBOX/base-pr"
  printf 'promote\n' > "$INSTANCE_STATE/autonomy"   # harness do stops at promotion when gated
  cat > "$S1" <<EOF
---
type: Task
x-workflow: in-review
assignee: software-engineer
target_repo: demo-repo
description: Make it work.
acceptance_criteria: [ "it works" ]
open_questions: [ ]
pr: [ "https://github.com/o/demo-repo/pull/1" ]
qa: approved
---

# Notes
EOF
  mkdir -p "$(dirname "$(approval_path "$S1")")"; printf '%s\t%s\n' "$PR" aaa > "$(approval_path "$S1")"
  gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
  printf '%s' "$LINE" > "$SANDBOX/ann-text"
}
limited() { mkdir -p "$INSTANCE_STATE/review-limits"; printf '2099-01-01T00:00:00Z\n' > "$INSTANCE_STATE/review-limits/alteos-dave-ai"; }
prompts() { cat "$SANDBOX/claude-prompts.log" 2>/dev/null || true; }
LIMITED="$LINE (alteos-dave-ai at its usage limit: qa agent review only)"

stask; announce_task "$S1" >/dev/null 2>&1
assert_eq "qa and the bot approved the head: the PR is announced" "$(calls)" "1"
assert_contains "with the line" "$(prompts)" "$LINE"
assert_contains "and the task says so" "$(cat "$S1")" "announced https://github.com/o/demo-repo/pull/1 in Slack"
announce_task "$S1" >/dev/null 2>&1
assert_eq "announced once" "$(calls)" "1"

stask; gql 1 aaa "R:alteos-dave-ai:COMMENTED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
announce_task "$S1" >/dev/null 2>&1
assert_eq "a bot that commented without approving holds it back" "$(calls)" "0"
limited; printf '%s' "$LIMITED" > "$SANDBOX/ann-text"
announce_task "$S1" >/dev/null 2>&1
assert_contains "a bot at its usage limit does not, and the line says so" "$(prompts)" "$LIMITED"

stask; printf 'bbb\n' > "$SANDBOX/gh-head"
gql 1 bbb "R:alteos-dave-ai:APPROVED:bbb:2099-01-01T00:00:00Z:Reviewed at bbb: 0 bugs; 0 misaligned; 0 smells."
announce_task "$S1" >/dev/null 2>&1
assert_eq "a head qa did not approve is not announced" "$(calls)" "0"

stask; GH_DRAFT=true announce_task "$S1" >/dev/null 2>&1
assert_eq "a draft is not announced" "$(calls)" "0"

stask; gql 1 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells." \
               "T:th1:0:0:coderabbitai:coderabbitai:src/a.ts:1:open thread"
announce_task "$S1" >/dev/null 2>&1
assert_eq "a PR with unanswered review comments is not announced" "$(calls)" "0"

stask; FAKE_CLAUDE=sendhang announce_task "$S1" >/dev/null 2>&1
assert_contains "an unconfirmed send is noted on the task" "$(cat "$S1")" "is unconfirmed"

stask
python3 - "$S1" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read().replace('pr: [ "https://github.com/o/demo-repo/pull/1" ]',
                           'pr: [ "https://github.com/o/demo-repo/pull/1", "https://github.com/o/demo-repo/pull/2" ]')
open(p, "w").write(t)
PY
printf '%s\t%s\n' "https://github.com/o/demo-repo/pull/2" aaa >> "$(approval_path "$S1")"
gql 2 aaa "R:alteos-dave-ai:APPROVED:aaa:2099-01-01T00:00:00Z:Reviewed at aaa: 0 bugs; 0 misaligned; 0 smells."
python3 - "$SANDBOX/gql-2.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["data"]["repository"]["pullRequest"]["state"] = "CLOSED"
json.dump(d, open(sys.argv[1], "w"))
PY
announce_task "$S1" >/dev/null 2>&1
assert_eq "a task with two PRs announces only the open one" "$(calls)" "1"
assert_fails "and not the closed one" grep -q "pull/2" "$SANDBOX/claude-prompts.log"

stask; printf 't0-branch' > "$SANDBOX/pr-base"; printf '6\n' > "$SANDBOX/base-pr"
printf '%s' "Fix the thing — Make it work (on top of #6). [github.com/o/demo-repo/pull/1](https://github.com/o/demo-repo/pull/1)" > "$SANDBOX/ann-text"
announce_task "$S1" >/dev/null 2>&1
assert_contains "a stacked PR says what it sits on" "$(prompts)" "Make it work (on top of #6). ["

stask; printf 'full\n' > "$INSTANCE_STATE/autonomy"
announce_task "$S1" >/dev/null 2>&1
assert_eq "full autonomy posts nothing: the host merges, nobody is asked to approve" "$(calls)" "0"
stask; setcfg 'c.pop("slack", None)'
announce_task "$S1" >/dev/null 2>&1
assert_eq "no channel, no post" "$(calls)" "0"
setcfg 'c["slack"] = {"channel": "CD2J5C2Q6"}'

# harness do waits out a usage limit for hours; the team hears about the PR before that wait.
stask; gql 1 aaa; limited; printf '%s' "$LIMITED" > "$SANDBOX/ann-text"
out="$(CLAUDE_BOX_REVIEW_LIMIT_WAIT=2 "$CB" harness do "$INST" --task projects/demo/tasks/s1.md --review 2>&1)"
assert_eq "harness do announces a PR whose bot is at its limit" "$(calls)" "1"
assert_contains "with the limit in the line" "$(prompts)" "$LIMITED"
assert_ok "before it waits" bash -c 'printf "%s\n" "$1" | awk "/announced .* in Slack/ && !a { a = NR } /waiting for the reset/ && !w { w = NR } END { exit !(a && w && a < w) }"' _ "$out"

stask; "$CB" harness tick "$INST" >/dev/null 2>&1
assert_eq "a tick announces a PR the reviewers are done with" "$(calls)" "1"

summary
