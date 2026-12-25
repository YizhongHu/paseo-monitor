#!/bin/sh
. "$(dirname "$0")/common.sh"
setup
trap teardown EXIT

# 1. resolve-python3 discovers versioned python3.<minor> via marker-and-version check.
py_dir="$SANDBOX/py-resolve"
mkdir -p "$py_dir"
cat > "$py_dir/python3" <<'EOF'
#!/bin/sh
printf 'PASEO_MONITOR_PYTHON_TOO_OLD 3 6\n'
exit 0
EOF
cat > "$py_dir/python3.13" <<'EOF'
#!/bin/sh
printf 'xcrun: error: broken shim\n' >&2
exit 0
EOF
cat > "$py_dir/python3.12" <<'EOF'
#!/bin/sh
printf 'PASEO_MONITOR_PYTHON_OK 3 12\n'
exit 0
EOF
cat > "$py_dir/python3.9" <<'EOF'
#!/bin/sh
printf 'PASEO_MONITOR_PYTHON_OK 3 9\n'
exit 0
EOF
chmod +x "$py_dir/python3" "$py_dir/python3.13" "$py_dir/python3.12" "$py_dir/python3.9"

resolved="$( (unset PASEO_MONITOR_PYTHON; PASEO_MONITOR_SYSTEM_PYTHON="$py_dir/python3" PATH="$py_dir" /bin/sh "$PMT_REPO_ROOT/bin/resolve-python3") 2>"$SANDBOX/resolve.err")" || fail "resolve-python3 failed: $(cat "$SANDBOX/resolve.err")"
assert_eq "$resolved" "$py_dir/python3.12" "versioned python3.12 chosen over 3.9 and broken 3.13"

# 2. Linux install.sh works without launchctl, pins verified interpreter, and uninstalls cleanly.
real_py="$("$PMT_REPO_ROOT/bin/resolve-python3")" || fail "host has no Python 3.8+"
linux_bin="$SANDBOX/linux-bin"
linux_home="$SANDBOX/linux-home"
mkdir -p "$linux_bin" "$linux_home"
cat > "$linux_bin/python3" <<'EOF'
#!/bin/sh
printf 'PASEO_MONITOR_PYTHON_TOO_OLD 3 6\n'
exit 0
EOF
cat > "$linux_bin/python3.12" <<EOF
#!/bin/sh
exec '$real_py' "\$@"
EOF
chmod +x "$linux_bin/python3" "$linux_bin/python3.12"

install_out="$( (unset PASEO_MONITOR_PYTHON; \
    HOME="$linux_home" \
    PASEO_MONITOR_HOME="$linux_home/.paseo-monitor" \
    PASEO_MONITOR_OS=Linux \
    PASEO_MONITOR_SYSTEM_PYTHON="$linux_bin/python3" \
    PATH="$linux_bin:$PATH" \
    sh "$PMT_REPO_ROOT/install.sh") 2>"$SANDBOX/linux-install.err")" || fail "Linux install failed: $(cat "$SANDBOX/linux-install.err")"
printf '%s\n' "$install_out" > "$SANDBOX/linux-install.out"
assert_grep "$SANDBOX/linux-install.out" 'SUCCESS - installed' "Linux install success"
assert_grep "$SANDBOX/linux-install.out" 'sweep --loop 60' "Linux install sweeper guidance"
[ ! -d "$linux_home/Library/LaunchAgents" ] || fail "Linux install created LaunchAgents"
[ -x "$linux_home/.local/bin/paseo-monitor" ] || fail "Linux install missing entrypoint"
(unset PASEO_MONITOR_PYTHON; HOME="$linux_home" PATH="$linux_bin:$PATH" "$linux_home/.local/bin/paseo-monitor" --help) > "$SANDBOX/linux-help.out" || fail "pinned launcher --help failed with old python3 on PATH"
assert_grep "$SANDBOX/linux-help.out" 'sweep \[--loop <seconds>\]' "installed help lists sweep --loop"

mkdir -p "$linux_home/.paseo-monitor/watches/preserve"
printf 'active\n' > "$linux_home/.paseo-monitor/watches/preserve/state"
(unset PASEO_MONITOR_PYTHON; \
    HOME="$linux_home" \
    PASEO_MONITOR_HOME="$linux_home/.paseo-monitor" \
    PASEO_MONITOR_OS=Linux \
    PATH="$linux_bin:$PATH" \
    sh "$PMT_REPO_ROOT/install.sh" uninstall) > "$SANDBOX/linux-uninstall.out" || fail "Linux uninstall failed"
[ ! -e "$linux_home/.local/bin/paseo-monitor" ] || fail "Linux uninstall left symlink"
[ ! -e "$linux_home/.local/lib/paseo-monitor/paseo-monitor" ] || fail "Linux uninstall left wrapper"
[ -f "$linux_home/.paseo-monitor/watches/preserve/state" ] || fail "Linux uninstall deleted watch state"

# 3. sweep one-shot and sweep --loop <seconds> with clean SIGTERM shutdown.
"$PMT_BIN" sweep || fail "sweep one-shot failed"
[ -f "$PM_HOME/sweep.beacon" ] || fail "sweep did not write sweep.beacon"
if "$PMT_BIN" sweep --loop 0 2>/dev/null; then fail "sweep --loop 0 accepted"; fi
if "$PMT_BIN" sweep --loop bad 2>/dev/null; then fail "sweep --loop bad accepted"; fi

"$PMT_BIN" sweep --loop 1 >/dev/null 2>&1 &
loop_pid=$!
i=0
while [ "$i" -lt 20 ]; do
    [ -f "$PM_HOME/sweep.beacon" ] && [ "$i" -ge 3 ] && break
    sleep 1
    i=$((i + 1))
done
kill -TERM "$loop_pid" 2>/dev/null || :
wait "$loop_pid"
loop_rc=$?
assert_eq "$loop_rc" 0 "sweep --loop exited cleanly on SIGTERM"
[ ! -d "$PM_HOME/sweep.lock" ] || fail "sweep --loop left sweep.lock behind"

echo PASS: versioned Python resolver, Linux install/uninstall, and sweep --loop
