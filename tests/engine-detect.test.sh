#!/usr/bin/env bash
# Which engine `auto` picks. Apple `container` comes first so the harness and the dashboard
# land on it even while Docker Desktop is installed and running.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
setup_sandbox
trap teardown_sandbox EXIT
load_runner

# Stand-in CLIs that fail every call, so a detection that probed the daemon would show.
stub_bin() {
  local dir="$1" name
  shift
  mkdir -p "$dir"
  for name in "$@"; do
    printf '#!/bin/sh\nexit 1\n' > "$dir/$name"
    chmod +x "$dir/$name"
  done
}

detect_with() {
  ( PATH="$1"; CLAUDE_BOX_ENGINE="${2:-auto}"; detect_engine; printf '%s' "$ENGINE" ) 2>&1
}

both="$SANDBOX/bin-both";               stub_bin "$both" docker container
dockeronly="$SANDBOX/bin-docker";       stub_bin "$dockeronly" docker
containeronly="$SANDBOX/bin-container"; stub_bin "$containeronly" container
none="$SANDBOX/bin-none";               mkdir -p "$none"

assert_eq "auto picks container when both are installed" \
  "$(detect_with "$both:/usr/bin:/bin")" container
assert_eq "auto falls back to docker without container" \
  "$(detect_with "$dockeronly:/usr/bin:/bin")" docker
assert_eq "auto picks container when only container is installed" \
  "$(detect_with "$containeronly:/usr/bin:/bin")" container
assert_eq "CLAUDE_BOX_ENGINE=docker still forces docker" \
  "$(detect_with "$both:/usr/bin:/bin" docker)" docker
out="$(detect_with "$none:/usr/bin:/bin")"
assert_contains "no engine: names the Apple container CLI" "$out" "Apple 'container' CLI"
assert_contains "no engine: names Docker" "$out" "Docker"

summary
