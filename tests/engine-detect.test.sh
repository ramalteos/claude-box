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

# IP forwarding (Apple `container` egress). Only a run in the foreground of a terminal may ask
# for a password; anything else (the dashboard, a detached harness, a background job) tries
# `sudo -n`, then fails with the fix. stdin says nothing about that: claude-graph runs the runner
# with stdin closed from a terminal, and the dashboard's actions inherit its terminal.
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
cat > "$fwd/ps" <<'EOF'
#!/bin/sh
echo "100 $TPGID"
EOF
chmod +x "$fwd/sysctl" "$fwd/sudo" "$fwd/ps"

forwarding_with() {
  : > "$calls"
  ( PATH="$fwd:/usr/bin:/bin"; export FWD="$1" SUDO_N_RC="$2" TPGID="${3:-0}"; ensure_ip_forwarding ) </dev/null 2>&1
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

out="$(forwarding_with 0 1 100)"
assert_contains "foreground of a terminal, stdin closed: returns ok" "$out" "rc=0"
assert_ok "foreground of a terminal, stdin closed: asks for the password" \
  grep -qx 'sudo sysctl -w net.inet.ip.forwarding=1' "$calls"

out="$(forwarding_with 0 1 200)"
assert_fails "background job: fails" grep -qx 'rc=0' <<< "$out"
assert_fails "background job: never prompts" grep -q '^sudo sysctl' "$calls"

# `harness loop` runs for hours; a VPN that connects mid-run turns forwarding off. Each tick
# checks the engine again, and a failed check skips that tick instead of ending the loop.
ticked=0
tick_body() { ticked=$((ticked + 1)); }
saved_path="$PATH" saved_engine="$ENGINE"
printf '#!/bin/sh\nexit 0\n' > "$fwd/container"; chmod +x "$fwd/container"
PATH="$fwd:/usr/bin:/bin" ENGINE=container
export FWD=0 SUDO_N_RC=1 TPGID=0
out="$(loop_tick 0 2>&1; echo "ticked=$ticked")"
loop_tick 0 </dev/null >/dev/null 2>&1
export FWD=1
loop_tick 0 </dev/null >/dev/null 2>&1
PATH="$saved_path" ENGINE="$saved_engine"
assert_contains "loop, forwarding broken: the tick is skipped with a note" "$out" "skipping this tick"
assert_contains "loop, forwarding broken: no box work runs" "$out" "ticked=0"
assert_eq "loop: the loop survives a failed check and ticks once forwarding is back" "$ticked" "1"

summary
