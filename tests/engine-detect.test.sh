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

# IP forwarding (Apple `container` egress). A run with no terminal — the dashboard, a detached
# harness — must never sit on a sudo password prompt: it tries `sudo -n`, then fails with the fix.
fwd="$SANDBOX/bin-fwd"
mkdir -p "$fwd"
calls="$SANDBOX/calls"
cat > "$fwd/sysctl" <<EOF
#!/bin/sh
[ "\$1" = "-n" ] && { echo "\$FWD"; exit 0; }
echo "sysctl \$*" >> "$calls"
EOF
cat > "$fwd/sudo" <<EOF
#!/bin/sh
echo "sudo \$*" >> "$calls"
[ "\$1" = "-n" ] && exit "\$SUDO_N_RC"
exit 0
EOF
chmod +x "$fwd/sysctl" "$fwd/sudo"

forwarding_with() {
  : > "$calls"
  ( PATH="$fwd:/usr/bin:/bin"; export FWD="$1" SUDO_N_RC="$2"; ensure_ip_forwarding ) </dev/null 2>&1
  echo "rc=$?"
}

out="$(forwarding_with 1 0)"
assert_contains "forwarding on: returns ok" "$out" "rc=0"
assert_eq "forwarding on: sudo is never called" "$(cat "$calls")" ""

out="$(forwarding_with 0 0)"
assert_contains "forwarding off, sudo -n allowed: returns ok" "$out" "rc=0"
assert_ok "forwarding off, sudo -n allowed: turned on without a prompt" \
  grep -qx 'sudo -n sysctl -w net.inet.ip.forwarding=1' "$calls"
assert_fails "forwarding off, sudo -n allowed: no prompting sudo" grep -q '^sudo sysctl' "$calls"

out="$(forwarding_with 0 1)"
assert_fails "no terminal: fails" grep -qx 'rc=0' <<< "$out"
assert_contains "no terminal: names the fix" "$out" "sudo sysctl -w net.inet.ip.forwarding=1"
assert_contains "no terminal: points at the sudoers rule" "$out" "README"
assert_fails "no terminal: never prompts for a password" grep -q '^sudo sysctl' "$calls"

summary
