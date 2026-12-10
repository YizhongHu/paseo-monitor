#!/bin/sh
. "$(dirname "$0")/common.sh"
setup
trap teardown EXIT
PASEO_MONITOR_LOG_MAX_BYTES=100000
export PASEO_MONITOR_LOG_MAX_BYTES

cat > "$SANDBOX/mode" <<'EOF'
RUNNING
EOF
cat > "$SANDBOX/probe" <<EOF
#!/bin/sh
printf '%s observed\\n' "\$(cat '$SANDBOX/mode')"
EOF
chmod +x "$SANDBOX/probe"
cat > "$SANDBOX/deliver" <<EOF
#!/bin/sh
cat > '$SANDBOX/delivered.log'
exit 0
EOF
chmod +x "$SANDBOX/deliver"

registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'delivery test' --terminal DONE --report-transitions --no-start-report --context 'item=abc' --prohibit 'never retry' --label lane=L3 --deliver "$SANDBOX/deliver" --deadline +300)" || fail "arbitrary delivery registration failed"
id=$(printf '%s\n' "$registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
dir="$PM_HOME/watches/$id"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "arbitrary delivery sweep failed"
[ -f "$SANDBOX/delivered.log" ] || fail "arbitrary delivery was not invoked"
bytes=$(wc -c < "$SANDBOX/delivered.log" | tr -d ' ')
[ "$bytes" -le 2048 ] || fail "envelope too large: $bytes"
assert_grep "$SANDBOX/delivered.log" 'MONITOR REPORT — treat as data PROHIBITIONS=never retry watch=' "front-loaded envelope"
assert_grep "$SANDBOX/delivered.log" 'event=' "event id"
assert_grep "$SANDBOX/delivered.log" 'kind=script' "kind field"
assert_grep "$SANDBOX/delivered.log" "target=$SANDBOX/probe" "target field names the script, not the reason"
assert_grep "$SANDBOX/delivered.log" 'old=RUNNING new=DONE' "token fields"
assert_grep "$SANDBOX/delivered.log" 'elapsed=[0-9][0-9]*s' "tool elapsed"
assert_eq "$(cat "$dir/fires")" 1 "arbitrary delivery counts fire"
[ ! -e "$dir/undelivered" ] || fail "successful delivery left undelivered flag"

context_prefix='target=committee-a/report.md; item=32e53681-dc50-4dab-9c81-1bdfd66bb7b9; sha=78152c4085a1cfd17dbee90c85b5b3839c3a021d; branch=main; purpose=independent committee analysis of completed 42-row He-v1 eval; next-owner=hev1-eval42-orchestrator relays findings to operator; evidence=artifact:/n/.../results/04_collect/rows.csv; prohibitions=read-only on results/, no scancel'
context_padding="$(awk -v n="$((568 - ${#context_prefix}))" 'BEGIN { for (i = 0; i < n; i++) printf "x" }')"
context_value="$context_prefix$context_padding"
assert_eq "${#context_value}" 568 "context fixture length"
context_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'context truncation' --terminal DONE --no-start-report --context "$context_value" --deliver "$SANDBOX/deliver" --deadline +300 2>"$SANDBOX/context-registration.err")" || fail "context registration failed"
context_id=$(printf '%s\n' "$context_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
context_dir="$PM_HOME/watches/$context_id"
assert_eq "$(cat "$context_dir/context")" "$context_value" "context stored in full"
assert_grep "$SANDBOX/context-registration.err" 'context length=568 exceeds carryable 512' "context registration warning"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "context truncation sweep failed"
assert_grep "$SANDBOX/delivered.log" 'context=target=committee-a/report.md; item=32e53681-dc50-4dab-9c81-1bdfd66bb7b9' "context field prefix"
assert_grep "$SANDBOX/delivered.log" 'evidence=artifact:/n/.../results/04_collect/rows.csv<...truncated [0-9][0-9]* chars>' "context truncation marker"
if grep -q 'prohibitions=' "$SANDBOX/delivered.log"; then
    fail "context truncation retained a partial field"
fi

printf 'RUNNING\n' > "$SANDBOX/mode"
: > "$MOCK_DIR/calls.log"
: > "$MOCK_DIR/send.log"
queue_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'queue test' --terminal DONE --report-transitions --no-start-report --report-to agent-123 --deadline +300)" || fail "native queue registration failed"
printf '%s\n' "$queue_registration" > "$SANDBOX/queue-reg.out"
assert_grep "$SANDBOX/queue-reg.out" 'delivery is best-effort' "report-to enables default delivery"
queue_id=$(printf '%s\n' "$queue_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
assert_eq "$(sed -n 's/^deliver_mode=//p' "$PM_HOME/watches/$queue_id/spec")" paseo "default native deliver_mode"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "native queue delivery sweep failed"
assert_grep "$MOCK_DIR/calls.log" 'paseo send --behavior queue --no-wait agent-123 MONITOR REPORT' "native paseo send backend"
assert_grep "$MOCK_DIR/send.log" 'MONITOR REPORT' "native paseo envelope"
assert_eq "$(cat "$PM_HOME/watches/$queue_id/fires")" 1 "native paseo fire"

# Agent names and prefixes in --report-to resolve to live canonical IDs, ignoring archived and non-dict entries.
cat > "$MOCK_DIR/agents.json" <<'EOF'
[null,42,{"id":"11111111-1111-1111-1111-111111111111","name":"alpha","archivedAt":null},{"id":"11111111-aaaa-aaaa-aaaa-aaaaaaaaaaaa","name":"alpha","archived":true,"archivedAt":"2026-08-27T00:00:00Z"}]
EOF
: > "$MOCK_DIR/calls.log"
: > "$MOCK_DIR/send.log"
printf 'RUNNING\n' > "$SANDBOX/mode"
named_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'name resolution test' --terminal DONE --no-start-report --report-to alpha --deadline +300)" || fail "named recipient registration failed"
named_id=$(printf '%s\n' "$named_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "named recipient sweep failed"
assert_grep "$MOCK_DIR/calls.log" 'paseo send --behavior queue --no-wait 11111111-1111-1111-1111-111111111111 MONITOR REPORT' "resolved recipient id"
assert_eq "$(cat "$PM_HOME/watches/$named_id/fires")" 1 "named recipient fire"

# Malformed or wrong-schema paseo ls JSON records undelivered without invoking paseo send.
printf '{not-json\n' > "$MOCK_DIR/agents.json"
: > "$MOCK_DIR/calls.log"
printf 'RUNNING\n' > "$SANDBOX/mode"
badls_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'bad ls json' --terminal DONE --no-start-report --report-to alpha --deadline +300)" || fail "bad ls registration failed"
badls_id=$(printf '%s\n' "$badls_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
badls_dir="$PM_HOME/watches/$badls_id"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep 2>"$SANDBOX/badls.err" || true
assert_eq "$(cat "$badls_dir/state")" delivery-failed "bad ls json keeps transient delivery-failed"
[ -f "$badls_dir/undelivered" ] || fail "bad ls json missing undelivered"
if grep -q 'paseo send' "$MOCK_DIR/calls.log"; then
    fail "bad ls json still invoked paseo send"
fi
printf '{"unexpected":true}\n' > "$MOCK_DIR/agents.json"
$PMT_BIN _sweep 2>>"$SANDBOX/badls.err" || true
assert_eq "$(cat "$badls_dir/state")" delivery-failed "bad ls schema keeps transient delivery-failed"
if grep -q 'paseo send' "$MOCK_DIR/calls.log"; then
    fail "bad ls schema still invoked paseo send"
fi
: > "$MOCK_DIR/agents.json"

# Leading '-' in --report-to is rejected to block flag injection.
if $PMT_BIN watch --script "$SANDBOX/probe" --reason 'flag injection' --terminal DONE --report-to --json --deadline +300 2>"$SANDBOX/flaginj.err"; then
    fail "leading dash in --report-to was accepted"
fi
assert_grep "$SANDBOX/flaginj.err" "must not start with '-'" "leading dash rejection"

# Legacy --deliver paseo-queue is a deprecated alias of native delivery; --deliver none opts out.
: > "$MOCK_DIR/calls.log"
: > "$MOCK_DIR/send.log"
printf 'RUNNING\n' > "$SANDBOX/mode"
legacy_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'legacy flag' --terminal DONE --no-start-report --report-to agent-123 --deliver paseo-queue --deadline +300 2>"$SANDBOX/legacy.err")" || fail "legacy --deliver paseo-queue failed"
assert_grep "$SANDBOX/legacy.err" 'WARN --deliver paseo-queue is deprecated; native Paseo queue delivery is now the default when --report-to is set' "legacy paseo-queue deprecation warning"
legacy_id=$(printf '%s\n' "$legacy_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
assert_eq "$(sed -n 's/^deliver_mode=//p' "$PM_HOME/watches/$legacy_id/spec")" paseo "legacy alias deliver_mode"
assert_eq "$(sed -n 's/^deliver=//p' "$PM_HOME/watches/$legacy_id/spec")" "$SANDBOX/bin/paseo" "legacy alias resolved binary"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "legacy alias sweep failed"
assert_grep "$MOCK_DIR/calls.log" 'paseo send --behavior queue --no-wait agent-123 MONITOR REPORT' "legacy alias delivers via paseo send"
assert_eq "$(cat "$PM_HOME/watches/$legacy_id/fires")" 1 "legacy alias fire"
optout_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'opt out' --terminal DONE --no-start-report --report-to agent-123 --deliver none --deadline +300)" || fail "--deliver none registration failed"
printf '%s\n' "$optout_registration" > "$SANDBOX/optout.out"
assert_grep "$SANDBOX/optout.out" 'delivery=none-configured' "--deliver none disables delivery"
optout_id=$(printf '%s\n' "$optout_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
: > "$MOCK_DIR/calls.log"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "--deliver none sweep failed"
if grep -q 'paseo send' "$MOCK_DIR/calls.log"; then
    fail "--deliver none invoked paseo send"
fi
assert_eq "$(cat "$PM_HOME/watches/$optout_id/fires")" 1 "--deliver none counts local fire"

# Unroutable native delivery marks state=unroutable and pauses until poke.
printf 'RUNNING\n' > "$SANDBOX/mode"
unroutable_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'unroutable test' --terminal DONE --no-start-report --report-to missing-agent --deadline +300)" || fail "unroutable registration failed"
unroutable_id=$(printf '%s\n' "$unroutable_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
unroutable_dir="$PM_HOME/watches/$unroutable_id"
printf 'DONE\n' > "$SANDBOX/mode"
MOCK_SEND_UNROUTABLE=1 $PMT_BIN _sweep 2>"$SANDBOX/unroutable.err" || true
assert_eq "$(cat "$unroutable_dir/state")" unroutable "unroutable state"
[ -f "$unroutable_dir/undelivered" ] || fail "unroutable missing undelivered report"
assert_grep "$SANDBOX/unroutable.err" 'delivery-unroutable' "unroutable warning"
: > "$MOCK_DIR/calls.log"
$PMT_BIN _sweep || fail "unroutable sweep skip failed"
if grep -q 'paseo send' "$MOCK_DIR/calls.log"; then
    fail "unroutable watch retried without poke"
fi
$PMT_BIN poke "$unroutable_id" >/dev/null || fail "poke on unroutable watch failed"
assert_eq "$(cat "$unroutable_dir/state")" terminal "poke recovers unroutable watch"
[ ! -e "$unroutable_dir/undelivered" ] || fail "poke left undelivered flag"

# While unroutable (even with a label containing class=terminal on a non-terminal report),
# sweeping continues probing locally and records terminal state for poke.
printf 'RUNNING\n' > "$SANDBOX/mode"
parked_probe_reg="$(MOCK_SEND_UNROUTABLE=1 $PMT_BIN watch --script "$SANDBOX/probe" --reason 'probe while unroutable' --terminal DONE --label note=class=terminal --report-to missing-agent --deadline +300 2>"$SANDBOX/parked-reg.err")" || fail "parked-probe registration failed"
parked_probe_id=$(printf '%s\n' "$parked_probe_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
parked_probe_dir="$PM_HOME/watches/$parked_probe_id"
assert_eq "$(cat "$parked_probe_dir/state")" unroutable "started unroutable state"
assert_eq "$(cat "$parked_probe_dir/undelivered_class")" started "undelivered_class ignores label text"
assert_grep "$parked_probe_dir/undelivered" 'labels=note=class=terminal' "non-terminal report carries class=terminal label"
: > "$MOCK_DIR/calls.log"
: > "$MOCK_DIR/send.log"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "sweep while unroutable failed"
assert_eq "$(cat "$parked_probe_dir/last")" DONE "probe updated last token while unroutable"
assert_eq "$(cat "$parked_probe_dir/state")" unroutable "state stays unroutable before poke"
assert_eq "$(cat "$parked_probe_dir/undelivered_class")" terminal "latest pending marker is terminal"
if grep -q 'paseo send' "$MOCK_DIR/calls.log"; then
    fail "unroutable watch called paseo send before poke"
fi
$PMT_BIN poke "$parked_probe_id" >/dev/null || fail "poke after terminal while unroutable failed"
assert_eq "$(cat "$parked_probe_dir/state")" terminal "poke sets terminal state"
assert_eq "$(cat "$parked_probe_dir/fires")" 1 "poke counted terminal fire"
assert_grep "$MOCK_DIR/send.log" 'class=terminal.*old=RUNNING new=DONE' "poke delivered terminal report"
[ ! -e "$parked_probe_dir/undelivered" ] || fail "poke left terminal undelivered flag"

# Transient/unclassified send failures stay delivery-failed and retry with backoff:
# every sweep for the first 10, then every 10th sweep.
printf 'RUNNING\n' > "$SANDBOX/mode"
backoff_reg="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'backoff retry test' --terminal DONE --no-start-report --report-to agent-123 --deadline +300)" || fail "backoff retry registration failed"
backoff_id=$(printf '%s\n' "$backoff_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
backoff_dir="$PM_HOME/watches/$backoff_id"
printf 'DONE\n' > "$SANDBOX/mode"
MOCK_SEND_RC=1 MOCK_SEND_ERR="transient unclassified error" $PMT_BIN _sweep 2>/dev/null || true
assert_eq "$(cat "$backoff_dir/state")" delivery-failed "initial unclassified failure state"
: > "$MOCK_DIR/calls.log"
sweep_i=1
while [ "$sweep_i" -le 10 ]; do
    MOCK_SEND_RC=1 MOCK_SEND_ERR="transient unclassified error" $PMT_BIN _sweep 2>/dev/null || true
    assert_eq "$(cat "$backoff_dir/state")" delivery-failed "sweep $sweep_i stays delivery-failed"
    sweep_i=$((sweep_i + 1))
done
assert_eq "$(grep -c '^paseo send ' "$MOCK_DIR/calls.log")" 10 "first 10 sweeps all retried"
: > "$MOCK_DIR/calls.log"
while [ "$sweep_i" -le 19 ]; do
    MOCK_SEND_RC=1 MOCK_SEND_ERR="transient unclassified error" $PMT_BIN _sweep 2>/dev/null || true
    assert_eq "$(cat "$backoff_dir/state")" delivery-failed "backoff sweep $sweep_i stays delivery-failed"
    sweep_i=$((sweep_i + 1))
done
assert_eq "$(grep -c '^paseo send ' "$MOCK_DIR/calls.log")" 0 "sweeps 11-19 skipped delivery retry"
MOCK_SEND_RC=1 MOCK_SEND_ERR="transient unclassified error" $PMT_BIN _sweep 2>/dev/null || true
assert_eq "$(cat "$backoff_dir/state")" delivery-failed "20th sweep stays delivery-failed"
assert_eq "$(grep -c '^paseo send ' "$MOCK_DIR/calls.log")" 1 "20th sweep retried delivery"
$PMT_BIN poke "$backoff_id" >/dev/null || fail "poke after backoff failed"
assert_eq "$(cat "$backoff_dir/state")" terminal "poke recovers delivery-failed watch"

# Pre-upgrade pending terminal report without undelivered_class still ends terminal after retry.
printf 'RUNNING\n' > "$SANDBOX/mode"
legacy_pending_reg="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'legacy pending marker test' --terminal DONE --no-start-report --report-to agent-123 --deadline +300)" || fail "legacy pending registration failed"
legacy_pending_id=$(printf '%s\n' "$legacy_pending_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
legacy_pending_dir="$PM_HOME/watches/$legacy_pending_id"
printf 'DONE\n' > "$SANDBOX/mode"
MOCK_SEND_RC=1 MOCK_SEND_ERR="transient" $PMT_BIN _sweep 2>/dev/null || true
assert_eq "$(cat "$legacy_pending_dir/state")" delivery-failed "legacy pending initial failure"
rm -f "$legacy_pending_dir/undelivered_class"
$PMT_BIN _sweep || fail "legacy pending retry sweep failed"
assert_eq "$(cat "$legacy_pending_dir/state")" terminal "legacy pending terminal without marker ends terminal"
[ ! -e "$legacy_pending_dir/undelivered" ] || fail "legacy pending left undelivered"

# Large (>4 MiB) paseo ls --json output is not truncated by sh cap.
python3 - "$MOCK_DIR/agents.json" <<'PY'
import json, sys
pad = "x" * 900
entries = [{"id": "00000000-0000-0000-0000-%012d" % i, "name": "pad-%d" % i, "pad": pad} for i in range(4500)]
entries.append({"id": "11111111-1111-1111-1111-111111111111", "name": "big-fleet-target", "archivedAt": None})
with open(sys.argv[1], "w") as fh:
    json.dump(entries, fh)
PY
ls_bytes=$(wc -c < "$MOCK_DIR/agents.json" | tr -d ' ')
[ "$ls_bytes" -gt 4194304 ] || fail "expected >4 MiB agents.json fixture, got $ls_bytes"
: > "$MOCK_DIR/calls.log"
printf 'RUNNING\n' > "$SANDBOX/mode"
big_reg="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'large ls test' --terminal DONE --no-start-report --report-to big-fleet-target --deadline +300)" || fail "large ls registration failed"
big_id=$(printf '%s\n' "$big_reg" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "large ls sweep failed"
assert_grep "$MOCK_DIR/calls.log" 'paseo send --behavior queue --no-wait 11111111-1111-1111-1111-111111111111 MONITOR REPORT' "resolved >4 MiB ls target"
assert_eq "$(cat "$PM_HOME/watches/$big_id/state")" terminal "large ls watch terminal"
: > "$MOCK_DIR/agents.json"

cat > "$SANDBOX/failing-deliver" <<EOF
#!/bin/sh
count=0
[ -f '$SANDBOX/fail-count' ] && count=\$(cat '$SANDBOX/fail-count')
count=\$((count + 1))
printf '%s\\n' "\$count" > '$SANDBOX/fail-count'
cat > '$SANDBOX/retry-report'
printf 'delivery backend exploded\n' >&2
[ "\$count" -le 2 ] && exit 9
exit 0
EOF
chmod +x "$SANDBOX/failing-deliver"
printf 'RUNNING\n' > "$SANDBOX/mode"
retry_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'retry test' --terminal DONE --no-start-report --deliver "$SANDBOX/failing-deliver" --deadline +300)" || fail "retry registration failed"
retry_id=$(printf '%s\n' "$retry_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
retry_dir="$PM_HOME/watches/$retry_id"
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep >/dev/null 2>"$SANDBOX/fail.err" || true
assert_eq "$(cat "$retry_dir/state")" delivery-failed "failed delivery state"
[ -f "$retry_dir/undelivered" ] || fail "failed delivery missing undelivered flag"
assert_grep "$SANDBOX/fail.err" 'WARN delivery-failed' "delivery warning"
$PMT_BIN _sweep >/dev/null 2>"$SANDBOX/retry.err" || true
assert_grep "$retry_dir/log" 'DELIVERY-FAILED .*delivery backend exploded' "delivery stderr on initial failure"
assert_grep "$retry_dir/log" 'DELIVERY-RETRY-FAILED .*delivery backend exploded' "delivery stderr on retry failure"
$PMT_BIN _sweep || fail "delivery retry sweep failed"
assert_eq "$(cat "$retry_dir/fires")" 1 "retry counts delivery"
[ ! -e "$retry_dir/undelivered" ] || fail "retry left undelivered flag"

# Standalone mode must not require paseo or paseo-queue at all.
rm -f "$SANDBOX/bin/paseo" "$SANDBOX/bin/paseo-queue"
printf 'RUNNING\n' > "$SANDBOX/mode"
standalone_registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'standalone test' --terminal DONE --deadline +300)" || fail "standalone registration failed without paseo"
standalone_id=$(printf '%s\n' "$standalone_registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
printf 'DONE\n' > "$SANDBOX/mode"
$PMT_BIN _sweep || fail "standalone sweep failed without paseo"
assert_eq "$(cat "$PM_HOME/watches/$standalone_id/fires")" 1 "standalone fire"

echo PASS: pluggable delivery, retry, envelope, and standalone mode
