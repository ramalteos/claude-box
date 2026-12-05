#!/usr/bin/env bash
# A container's argv is world-readable on the host (`ps`), so a secret never goes there: the
# runner passes `-e NAME` and the engine reads the value from its own environment.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
load_runner

unset GH_TOKEN
export GITHUB_TOKEN=secret-gh
GITHUB_REGISTRY_ACCESS_TOKEN=secret-reg        # a shell variable, not exported yet
ANTHROPIC_API_KEY=secret-key
export -n GITHUB_REGISTRY_ACCESS_TOKEN ANTHROPIC_API_KEY
build_run_args claude-box-argv-test isolated >/dev/null 2>&1
args="$(printf '%s\n' "${RUN_ARGS[@]}")"
case "$args" in
  *secret-*) fail "a secret value is in the engine's argv" ;;
  *) ok "no secret value is in the engine's argv" ;;
esac
for name in GH_TOKEN GITHUB_REGISTRY_ACCESS_TOKEN ANTHROPIC_API_KEY; do
  assert_ok "$name is passed by name" grep -qx "$name" <<< "$args"
done
assert_eq "the engine process inherits the values" \
  "$(bash -c 'printf "%s %s %s" "$GH_TOKEN" "$GITHUB_REGISTRY_ACCESS_TOKEN" "$ANTHROPIC_API_KEY"')" \
  "secret-gh secret-reg secret-key"

unset GH_TOKEN GITHUB_TOKEN GITHUB_REGISTRY_ACCESS_TOKEN ANTHROPIC_API_KEY
PATH="$SANDBOX/nogh:/usr/bin:/bin" build_run_args claude-box-argv-test isolated >/dev/null 2>&1
args="$(printf '%s\n' "${RUN_ARGS[@]}")"
for name in GITHUB_REGISTRY_ACCESS_TOKEN ANTHROPIC_API_KEY; do
  case "$args" in *"$name"*) fail "an unset $name is still passed" ;; *) ok "an unset $name is not passed" ;; esac
done
summary
