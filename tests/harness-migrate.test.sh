#!/usr/bin/env bash
# `claude-box harness migrate-okf` converts an OKF 0.1 panel to v0.3 once: the board column moves
# to x-workflow with status derived from it, timestamp becomes generated, the root index declares
# 0.3, and nothing it does not own changes. It backs up first, can run twice, finishes an
# interrupted run, and refuses while a harness holds the panel.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
CB="$REPO_DIR/claude-box"
unset CLAUDE_BOX_SOURCE_ONLY

INST="$(make_instance)"
T="$INST/projects/demo/tasks"
old_panel() {
  rm -rf "$INST/projects/demo" "$INST/objectives" "$INST/knowledge/services" "$INST/knowledge/findings" "$INST/memory"
  mkdir -p "$T" "$INST/objectives" "$INST/knowledge/services" "$INST/knowledge/findings" "$INST/memory/repos/demo-repo"
  printf -- '---\nokf_version: "0.1"\n---\n\n# Control panel\n' > "$INST/index.md"
  cat > "$T/t1.md" <<'EOF'
---
type: Task
title: A task
status: in-review
target_repo: demo-repo
pr: [ "https://github.com/o/demo-repo/pull/1" ]
qa: approved
x-custom-thing: keep me
timestamp: 2026-08-31T00:00:00Z
---

# Context
body stays
EOF
  cat > "$INST/projects/demo/project.md" <<'EOF'
---
type: Project
title: Demo
status: active
timestamp: 2026-08-30T00:00:00Z
---
EOF
  printf -- '---\ntype: Objective\nstatus: abandoned\nprojects: [ "/projects/demo/index.md" ]\n---\n' > "$INST/objectives/o.md"
  printf -- '---\ntype: Service\ntitle: Policy\nstatus: stub\n---\n' > "$INST/knowledge/services/policy.md"
  printf -- '---\ntype: Finding\ntitle: Old\nstatus: superseded\n---\n' > "$INST/knowledge/findings/old.md"
  printf -- '---\nname: legacy\nmetadata:\n  type: finding\n  repo: r\n---\nlegacy body\n' > "$INST/knowledge/findings/legacy.md"
  printf -- '---\nname: m\ndescription: a: b\n---\nmemory body\n' > "$INST/memory/repos/demo-repo/m.md"
  printf -- '---\ntitle: log\n---\n# Activity log\n\n## 2026-12-01\n\n* old entry\n' > "$INST/log.md"
  printf '11. **Report in the task document**: set `status`, fill it.\n12. If stuck, set `status: blocked`.\nMy own note.\n' > "$INST/CLAUDE.md"
}
field() { python3 "$REPO_DIR/harness/okf.py" get "$1" "$2" 2>/dev/null; }

# --- a dry run changes nothing and lists what it would change ------------------------
old_panel
before="$(cat "$T/t1.md")"
out="$("$CB" harness migrate-okf "$INST" --dry-run --keep-roles 2>&1)"; rc=$?
assert_eq "a dry run succeeds" "$rc" "0"
assert_eq "and changes nothing" "$(cat "$T/t1.md")" "$before"
assert_contains "it lists the task it would change" "$out" "projects/demo/tasks/t1.md"

# --- the migration -------------------------------------------------------------------
out="$("$CB" harness migrate-okf "$INST" --keep-roles 2>&1)"; rc=$?
assert_eq "the migration succeeds" "$rc" "0"
assert_eq "the board column moves to x-workflow" "$(field "$T/t1.md" x-workflow)" "in-review"
assert_eq "and status is its lifecycle" "$(field "$T/t1.md" status)" "draft"
assert_eq "timestamp becomes generated, by the migration" "$(field "$T/t1.md" generated)" \
  '{ by: "process:claude-box-migrate", at: "2026-08-31T00:00:00Z" }'
assert_fails "and timestamp is gone" grep -q '^timestamp:' "$T/t1.md"
for kv in "title: A task" "target_repo: demo-repo" 'pr: [ "https://github.com/o/demo-repo/pull/1" ]' \
          "qa: approved" "x-custom-thing: keep me"; do
  assert_ok "a key it does not own is untouched: ${kv%%:*}" grep -qxF "$kv" "$T/t1.md"
done
assert_contains "the body is untouched" "$(cat "$T/t1.md")" "body stays"
assert_eq "a project's board column moves" "$(field "$INST/projects/demo/project.md" x-workflow)" "active"
assert_eq "and the project is stable" "$(field "$INST/projects/demo/project.md" status)" "stable"
assert_eq "an abandoned objective is deprecated" "$(field "$INST/objectives/o.md" status)" "deprecated"
assert_eq "a stub service is draft" "$(field "$INST/knowledge/services/policy.md" status)" "draft"
assert_eq "a superseded finding is deprecated" "$(field "$INST/knowledge/findings/old.md" status)" "deprecated"
assert_eq "an old-shape knowledge document gets its type from metadata" "$(field "$INST/knowledge/findings/legacy.md" type)" "finding"
assert_eq "and its repo" "$(field "$INST/knowledge/findings/legacy.md" repo)" "r"
assert_fails "and loses the metadata block" grep -q '^metadata:' "$INST/knowledge/findings/legacy.md"
assert_contains "and keeps its body" "$(cat "$INST/knowledge/findings/legacy.md")" "legacy body"
assert_eq "a memory note is a Learning" "$(field "$INST/memory/repos/demo-repo/m.md" type)" "Learning"
assert_contains "the memory value is quoted" "$(cat "$INST/memory/repos/demo-repo/m.md")" 'description: "a: b"'
assert_eq "and still reads as written" "$(field "$INST/memory/repos/demo-repo/m.md" description)" "a: b"
assert_eq "the root index declares 0.3" "$(field "$INST/index.md" okf_version)" "0.3"
assert_ok "with a title and description" test -n "$(field "$INST/index.md" title)" -a -n "$(field "$INST/index.md" description)"
assert_fails "log.md carries no frontmatter" grep -q '^title: log' "$INST/log.md"
assert_contains "its entries stay under their date" "$(cat "$INST/log.md")" "## 2026-12-01"
assert_contains "and the migration is logged" "$(cat "$INST/log.md")" "OKF v0.3"
assert_ok "a backup was written first" bash -c 'ls "$1"/harness/*/okf-migrate-backup-*.tgz >/dev/null 2>&1' _ "$CLAUDE_BOX_STATE"
assert_contains "the run ends with the bundle check" "$out" "check"
assert_contains "the panel's CLAUDE.md tells agents to set x-workflow" "$(cat "$INST/CLAUDE.md")" 'set `x-workflow`, fill'
assert_contains "including for a block" "$(cat "$INST/CLAUDE.md")" '`x-workflow: blocked`'
assert_contains "and keeps everything else" "$(cat "$INST/CLAUDE.md")" "My own note."

assert_contains "the way back is printed, paths quoted for a copy and paste" "$out" "to undo: tar xzf \"$CLAUDE_BOX_STATE/harness/"

# --- idempotent -------------------------------------------------------------------
snapshot="$(cd "$INST" && find . -name '*.md' -not -path './.harness/*' | sort | xargs cat)"
out="$("$CB" harness migrate-okf "$INST" --keep-roles 2>&1)"
assert_contains "a second run has nothing to do" "$out" "nothing to migrate"
assert_eq "and changes no file" "$(cd "$INST" && find . -name '*.md' -not -path './.harness/*' | sort | xargs cat)" "$snapshot"
# The backup is the only way back (a panel need not be a git repo): a run with nothing to do
# writes none, so it can never replace the one taken before the real migration.
backups="$(ls "$CLAUDE_BOX_STATE"/harness/*/okf-migrate-backup-*.tgz)"
assert_eq "a run with nothing to do writes no backup" "$(printf '%s\n' "$backups" | wc -l | tr -d ' ')" "1"
assert_contains "the backup holds the panel as it was" "$(tar xzf "$backups" -O ./projects/demo/tasks/t1.md)" "status: in-review"

# --- an interrupted run finishes ----------------------------------------------------
old_panel
python3 "$REPO_DIR/harness/okf.py" set-workflow "$T/t1.md" in-review   # half done by hand
"$CB" harness migrate-okf "$INST" --keep-roles >/dev/null 2>&1
assert_eq "an interrupted migration completes on re-run" "$(field "$INST/projects/demo/project.md" x-workflow)" "active"
assert_eq "and the half-done document is right" "$(field "$T/t1.md" status)" "draft"

# --- refused while a harness holds the panel ---------------------------------------
old_panel
slug="$(basename "$INST" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g')"
mkdir -p "$CLAUDE_BOX_STATE/harness"/*/lock 2>/dev/null
for d in "$CLAUDE_BOX_STATE"/harness/*/; do mkdir -p "$d/lock"; printf '%s %s\n' "$$" "$(date +%s)" > "$d/lock/owner"; done
before="$(cat "$T/t1.md")"
out="$("$CB" harness migrate-okf "$INST" --keep-roles 2>&1)"; rc=$?
assert_ok "with the lock held it refuses" test "$rc" -ne 0
assert_eq "and changes nothing" "$(cat "$T/t1.md")" "$before"
rm -rf "$CLAUDE_BOX_STATE"/harness/*/lock

# --- refused while a harness driver runs, even between boxes ------------------------
# `harness do` spends long stretches waiting on CI with no box running and no lock held.
old_panel
before="$(cat "$T/t1.md")"
bash -c 'exec -a "claude-box harness do --resume" sleep 30' &
driver=$!
sleep 0.3
out="$("$CB" harness migrate-okf "$INST" --keep-roles 2>&1)"; rc=$?
kill "$driver" 2>/dev/null; wait "$driver" 2>/dev/null
assert_ok "with a driver running it refuses" test "$rc" -ne 0
assert_contains "and says why" "$out" "harness do"
assert_eq "and changes nothing" "$(cat "$T/t1.md")" "$before"

# --- an unmigrated panel can still be inspected ---------------------------------------
out="$("$CB" harness status "$INST" 2>&1)"; rc=$?
assert_eq "harness status works on an unmigrated panel" "$rc" "0"

# --- a root index with no frontmatter is migrated --------------------------------------
old_panel
printf '# Control panel\n' > "$INST/index.md"
"$CB" harness migrate-okf "$INST" --keep-roles >/dev/null 2>&1
assert_eq "a root index without frontmatter declares 0.3 after migrating" "$(field "$INST/index.md" okf_version)" "0.3"

# --- roles are refreshed unless --keep-roles ----------------------------------------
old_panel
printf 'STALE ROLE\n' > "$INST/.claude/agents/qa-reviewer.md"
"$CB" harness migrate-okf "$INST" --keep-roles >/dev/null 2>&1
assert_eq "--keep-roles leaves the roles alone" "$(cat "$INST/.claude/agents/qa-reviewer.md")" "STALE ROLE"
old_panel
"$CB" harness migrate-okf "$INST" >/dev/null 2>&1
assert_fails "without it, the roles are refreshed" grep -qx 'STALE ROLE' "$INST/.claude/agents/qa-reviewer.md"

summary
