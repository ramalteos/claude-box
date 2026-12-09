#!/usr/bin/env bash
# `claude-box build` installs the newest gitleaks: a repo's own pre-commit hook can need a newer
# one than an old pin (8.25.0+ while the image had 8.21.2), and the Dockerfile layer is cached,
# so the version is looked up on the host and passed in. No network here: curl is a fake.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT

mkdir -p "$SANDBOX/bin"
cat > "$SANDBOX/bin/curl" <<'FAKE'
#!/usr/bin/env bash
[ "${FAKE_CURL_EXIT:-0}" = 0 ] || exit "$FAKE_CURL_EXIT"
printf '%s' "${FAKE_CURL_URL:-https://github.com/gitleaks/gitleaks/releases/tag/v8.30.1}"
FAKE
chmod +x "$SANDBOX/bin/curl"
export PATH="$SANDBOX/bin:$PATH" CLAUDE_BOX_ENGINE=fake CLAUDE_BOX_FAKE_STATE="$SANDBOX/fake"
unset CLAUDE_BOX_GITLEAKS_VERSION
build_args() { rm -rf "$SANDBOX/fake"; "$REPO_DIR/claude-box" build >/dev/null 2>&1; grep -A1 -- '--build-arg' "$SANDBOX/fake/argv.log" 2>/dev/null | grep GITLEAKS; }

assert_eq "a build installs the newest gitleaks" "$(build_args)" "GITLEAKS_VERSION=8.30.1"
assert_eq "offline, the Dockerfile's default stands" "$(FAKE_CURL_EXIT=6 build_args)" ""
assert_eq "an answer that is not a release tag is ignored" \
  "$(FAKE_CURL_URL=https://github.com/gitleaks/gitleaks/releases build_args)" ""
assert_eq "a pinned version wins" "$(CLAUDE_BOX_GITLEAKS_VERSION=8.25.0 build_args)" "GITLEAKS_VERSION=8.25.0"
default="$(sed -n 's/^ARG GITLEAKS_VERSION=\([0-9]*\)\.\([0-9]*\).*/\1 \2/p' "$REPO_DIR/Dockerfile")"
assert_eq "the Dockerfile's default meets repos' hooks (8.25.0+)" \
  "$(set -- $default; [ "$1" -gt 8 ] || { [ "$1" -eq 8 ] && [ "$2" -ge 25 ]; } && echo yes || echo no)" "yes"

summary
