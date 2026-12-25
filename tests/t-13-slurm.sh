#!/bin/sh
. "$(dirname "$0")/common.sh"
setup
trap teardown EXIT
PASEO_MONITOR_LOG_MAX_BYTES=100000
export PASEO_MONITOR_LOG_MAX_BYTES
tab="$(printf '\t')"

# Accounting lag is a healthy observation and maps to PENDING.
mock_ssh_script "0${tab}"
lag_reg="$($PMT_BIN watch --kind slurm --host cannon --job lag-1 --no-start-report --deadline +300)" || fail "accounting lag registration failed"
lag_id=$(printf '%s\n' "$lag_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
lag_dir="$PM_HOME/watches/$lag_id"
assert_eq "$(cat "$lag_dir/last")" PENDING "empty sacct output maps to PENDING"
assert_grep "$MOCK_DIR/calls.log" 'ssh -o BatchMode=yes -o ConnectTimeout=15 cannon sacct -X -j lag-1' "Slurm SSH flags"
printf '%s\n' 9999999999 > "$lag_dir/nextDue"

# sacct's first word is authoritative, including CANCELLED and TIMEOUT.
mock_ssh_script "0${tab}RUNNING"
term_reg="$($PMT_BIN watch --kind slurm --host cannon --job term-1 --no-start-report --deadline +300)" || fail "terminal registration failed"
term_id=$(printf '%s\n' "$term_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
term_dir="$PM_HOME/watches/$term_id"
mock_ssh_script "0${tab}CANCELLED by 12345"
printf '%s\n' 0 > "$term_dir/nextDue"
$PMT_BIN _sweep || fail "cancelled sweep failed"
assert_eq "$(cat "$term_dir/last")" CANCELLED "cancelled first-word extraction"
assert_grep "$term_dir/log" 'new=CANCELLED' "cancelled terminal report"

mock_ssh_script "0${tab}RUNNING"
time_reg="$($PMT_BIN watch --kind slurm --host cannon --job timeout-1 --no-start-report --deadline +300)" || fail "timeout registration failed"
time_id=$(printf '%s\n' "$time_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
time_dir="$PM_HOME/watches/$time_id"
mock_ssh_script "0${tab}TIMEOUT"
printf '%s\n' 0 > "$time_dir/nextDue"
$PMT_BIN _sweep || fail "timeout sweep failed"
assert_eq "$(cat "$time_dir/last")" TIMEOUT "TIMEOUT terminal token"
assert_eq "$(cat "$time_dir/state")" terminal "TIMEOUT terminal state"

# UNKNOWN is reportable once, not silently retried as a health failure.
mock_ssh_script "0${tab}RUNNING"
unknown_reg="$($PMT_BIN watch --kind slurm --host cannon --job unknown-1 --no-start-report --deadline +300)" || fail "unknown registration failed"
unknown_id=$(printf '%s\n' "$unknown_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
unknown_dir="$PM_HOME/watches/$unknown_id"
mock_ssh_script "0${tab}UNKNOWN"
printf '%s\n' 0 > "$unknown_dir/nextDue"
$PMT_BIN _sweep || fail "unknown sweep failed"
mock_ssh_script "0${tab}UNKNOWN"
printf '%s\n' 0 > "$unknown_dir/nextDue"
$PMT_BIN _sweep || fail "repeated unknown sweep failed"
assert_eq "$(grep -c ' REPORT ' "$unknown_dir/log")" 1 "UNKNOWN reported once"
assert_eq "$(cat "$unknown_dir/health")" '0 healthy' "UNKNOWN is not probe failure"

printf '%s\n' 9999999999 > "$unknown_dir/nextDue"
# Reason mode executes sacct and squeue together and makes a compound token.
: > "$MOCK_DIR/calls.log"
reason_tab="$(printf '\t')"
mock_ssh_script "0${reason_tab}PENDING\\nPASEO_MONITOR_SQUEUE\\nPENDING|Priority"
reason_reg="$($PMT_BIN watch --kind slurm --host cannon --job reason-1 --report-on PENDING:Priority,PENDING:Resources --no-start-report --deadline +300)" || fail "reason registration failed"
reason_id=$(printf '%s\n' "$reason_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
reason_dir="$PM_HOME/watches/$reason_id"
assert_eq "$(grep '^interval=' "$reason_dir/spec" | cut -d= -f2)" 300 "transition-reporting Slurm default interval"
assert_eq "$(cat "$reason_dir/last")" PENDING:Priority "reason compound token"
assert_grep "$MOCK_DIR/calls.log" 'sacct -X -j' "reason sacct invocation"
assert_grep "$MOCK_DIR/calls.log" 'squeue -h -j' "reason squeue invocation"
assert_eq "$(grep -c '^ssh ' "$MOCK_DIR/calls.log")" 1 "reason one SSH round trip"
mock_ssh_script "0${reason_tab}PENDING\\nPASEO_MONITOR_SQUEUE\\nPENDING|Resources"
printf '%s\n' 0 > "$reason_dir/nextDue"
$PMT_BIN _sweep || fail "reason transition sweep failed"
assert_eq "$(cat "$reason_dir/last")" PENDING:Resources "reason transition token"
assert_grep "$reason_dir/log" 'class=transition' "reason transition report"
printf '%s\n' 9999999999 > "$reason_dir/nextDue"

# Without reason reporting, squeue is not fetched; an empty sacct observation
# after RUNNING is not enough evidence for VANISHED.
mock_ssh_script "0${tab}RUNNING"
: > "$MOCK_DIR/calls.log"
off_reg="$($PMT_BIN watch --kind slurm --host cannon --job reason-off --no-start-report --deadline +300)" || fail "reason-off registration failed"
off_id=$(printf '%s\n' "$off_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
off_dir="$PM_HOME/watches/$off_id"
mock_ssh_script "0${tab}"
printf '%s\n' 0 > "$off_dir/nextDue"
$PMT_BIN _sweep || fail "reason-off sweep failed"
assert_eq "$(cat "$off_dir/last")" PENDING "reason-off stable token"
assert_eq "$(grep '^interval=' "$off_dir/spec" | cut -d= -f2)" 600 "terminal-only Slurm default interval"
if grep -q 'squeue' "$MOCK_DIR/calls.log"; then fail "reason-off path touched squeue"; fi
if grep -q ' REPORT ' "$off_dir/log"; then fail "reason-off path emitted spurious edge"; fi
printf '%s\n' 9999999999 > "$off_dir/nextDue"

# Both accounting and queue disappearance after an observed running job is VANISHED.
mock_ssh_script "0${reason_tab}RUNNING\\nPASEO_MONITOR_SQUEUE\\nRUNNING|None"
vanish_reg="$($PMT_BIN watch --kind slurm --host cannon --job vanish-1 --with-reason --no-start-report --deadline +300)" || fail "vanished registration failed"
vanish_id=$(printf '%s\n' "$vanish_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
vanish_dir="$PM_HOME/watches/$vanish_id"
mock_ssh_script "0${reason_tab}\\nPASEO_MONITOR_SQUEUE\\n"
printf '%s\n' 0 > "$vanish_dir/nextDue"
$PMT_BIN _sweep || fail "vanished sweep failed"
assert_eq "$(cat "$vanish_dir/last")" VANISHED "vanished token"
assert_grep "$vanish_dir/log" 'new=VANISHED' "vanished report"
# Concurrent consumers must each receive one scripted response.
mock_ssh_script "0${tab}LOCK-A" "0${tab}LOCK-B" "0${tab}LOCK-C" "0${tab}LOCK-D"
ssh cannon lock-a > "$SANDBOX/ssh-a" &
ssh cannon lock-b > "$SANDBOX/ssh-b" &
ssh cannon lock-c > "$SANDBOX/ssh-c" &
ssh cannon lock-d > "$SANDBOX/ssh-d" &
wait
cat "$SANDBOX"/ssh-? | sort > "$SANDBOX/ssh-all"
assert_eq "$(cat "$SANDBOX/ssh-all" | sort)" "LOCK-A
LOCK-B
LOCK-C
LOCK-D" "concurrent scripted SSH responses"
assert_eq "$(wc -l < "$MOCK_DIR/ssh.script" | tr -d ' ')" 0 "concurrent script fully consumed"

# Real remote-command execution with mock ssh/sacct/squeue:
# a job that finishes between sweeps has squeue exit 1 ("Invalid job id") while
# sacct returns COMPLETED; it must report terminal rather than network failure.
cat > "$SANDBOX/bin/ssh" <<'EOF'
#!/bin/sh
printf 'ssh %s\n' "$*" >> "$MOCK_DIR/calls.log"
shift 5
sh -c "$1"
EOF
chmod +x "$SANDBOX/bin/ssh"

cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'RUNNING\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'RUNNING|None\n'
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"

fin_reg="$($PMT_BIN watch --kind slurm --host cannon --job finished-between-1 --with-reason --no-start-report --deadline +300)" || fail "finished-between registration failed"
fin_id=$(printf '%s\n' "$fin_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
fin_dir="$PM_HOME/watches/$fin_id"
assert_eq "$(cat "$fin_dir/last")" RUNNING "finished-between initial state"

cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'COMPLETED\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'slurm_load_jobs error: Invalid job id specified\n' >&2
exit 1
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"

printf '%s\n' 0 > "$fin_dir/nextDue"
$PMT_BIN _sweep || fail "finished-between sweep failed"
assert_eq "$(cat "$fin_dir/last")" COMPLETED "finished-between terminal token"
assert_eq "$(cat "$fin_dir/state")" terminal "finished-between terminal state"
assert_eq "$(cat "$fin_dir/health")" '0 healthy' "finished-between healthy"
assert_grep "$fin_dir/log" 'class=terminal.*new=COMPLETED' "finished-between terminal report"
if grep -q 'PROBE-FAIL' "$fin_dir/log"; then fail "finished-between logged PROBE-FAIL"; fi

# VANISHED still works when sacct is empty and squeue misses with Invalid job id.
cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'RUNNING\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'RUNNING|None\n'
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"
vanish_real_reg="$($PMT_BIN watch --kind slurm --host cannon --job vanish-real-1 --with-reason --no-start-report --deadline +300)" || fail "vanish-real registration failed"
vanish_real_id=$(printf '%s\n' "$vanish_real_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
vanish_real_dir="$PM_HOME/watches/$vanish_real_id"
cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'slurm_load_jobs error: Invalid job id specified\n' >&2
exit 1
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"
printf '%s\n' 0 > "$vanish_real_dir/nextDue"
$PMT_BIN _sweep || fail "vanish-real sweep failed"
assert_eq "$(cat "$vanish_real_dir/last")" VANISHED "vanish-real token"

# Real ssh failure (rc 255) is still classed as network.
cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'RUNNING\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'RUNNING|None\n'
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"
net_reg="$($PMT_BIN watch --kind slurm --host cannon --job ssh-fail-1 --with-reason --no-start-report --deadline +300)" || fail "ssh-fail registration failed"
net_id=$(printf '%s\n' "$net_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
net_dir="$PM_HOME/watches/$net_id"
cat > "$SANDBOX/bin/ssh" <<'EOF'
#!/bin/sh
printf 'ssh: connect to host cannon port 22: Connection timed out\n' >&2
exit 255
EOF
chmod +x "$SANDBOX/bin/ssh"
printf '%s\n' 0 > "$net_dir/nextDue"
$PMT_BIN _sweep || fail "ssh-fail sweep failed"
assert_eq "$(cat "$net_dir/health")" '1 network' "ssh rc 255 network health"
assert_grep "$net_dir/log" 'PROBE-FAIL class=network count=1 rc=255' "ssh rc 255 PROBE-FAIL"

# Local Slurm mode (no --host or --host local) runs sacct/squeue directly
# without invoking ssh, including --with-reason Invalid job id handling.
for prior_watch in "$PM_HOME"/watches/*; do
    [ -d "$prior_watch" ] && printf '%s\n' 9999999999 > "$prior_watch/nextDue"
done
cat > "$SANDBOX/bin/ssh" <<'EOF'
#!/bin/sh
printf 'UNEXPECTED SSH: %s\n' "$*" >> "$MOCK_DIR/local-ssh.log"
exit 99
EOF
chmod +x "$SANDBOX/bin/ssh"
cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'RUNNING\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'RUNNING|None\n'
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"

local_reg="$($PMT_BIN watch --kind slurm --job local-1 --no-start-report --deadline +300)" || fail "local slurm (no host) registration failed"
local_id=$(printf '%s\n' "$local_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
local_dir="$PM_HOME/watches/$local_id"
assert_eq "$(cat "$local_dir/last")" RUNNING "local slurm initial state"
$PMT_BIN status "$local_id" > "$SANDBOX/local-status.out"
assert_grep "$SANDBOX/local-status.out" 'target=local:local-1' "local slurm target format"
cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'COMPLETED\n'
EOF
chmod +x "$SANDBOX/bin/sacct"
printf '%s\n' 0 > "$local_dir/nextDue"
$PMT_BIN _sweep || fail "local slurm sweep failed"
assert_eq "$(cat "$local_dir/last")" COMPLETED "local slurm terminal token"
assert_eq "$(cat "$local_dir/state")" terminal "local slurm terminal state"

cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'PENDING\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'PENDING|Priority\n'
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"
local_reason_reg="$($PMT_BIN watch --kind slurm --host local --job local-2 --with-reason --no-start-report --deadline +300)" || fail "local slurm (--host local) registration failed"
local_reason_id=$(printf '%s\n' "$local_reason_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
local_reason_dir="$PM_HOME/watches/$local_reason_id"
assert_eq "$(cat "$local_reason_dir/last")" PENDING:Priority "local slurm with_reason token"
cat > "$SANDBOX/bin/sacct" <<'EOF'
#!/bin/sh
printf 'COMPLETED\n'
EOF
cat > "$SANDBOX/bin/squeue" <<'EOF'
#!/bin/sh
printf 'slurm_load_jobs error: Invalid job id specified\n' >&2
exit 1
EOF
chmod +x "$SANDBOX/bin/sacct" "$SANDBOX/bin/squeue"
printf '%s\n' 0 > "$local_reason_dir/nextDue"
$PMT_BIN _sweep || fail "local slurm with_reason sweep failed"
assert_eq "$(cat "$local_reason_dir/last")" COMPLETED "local slurm with_reason completed"
assert_eq "$(cat "$local_reason_dir/state")" terminal "local slurm with_reason terminal"
assert_eq "$(cat "$local_reason_dir/health")" '0 healthy' "local slurm with_reason healthy"
[ ! -f "$MOCK_DIR/local-ssh.log" ] || fail "local slurm invoked ssh"

echo PASS: Slurm accounting, terminal, anomaly, reason, local, and SSH-round-trip behavior
