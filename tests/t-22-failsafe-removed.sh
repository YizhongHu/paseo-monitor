#!/bin/sh
# The failsafe schedule surface is removed: its options are rejected and
# registration never asks Paseo to create or delete a schedule.
. "$(dirname "$0")/common.sh"
setup
trap teardown EXIT

cat > "$SANDBOX/probe" <<'PROBE'
#!/bin/sh
printf 'RUNNING observed\n'
PROBE
chmod +x "$SANDBOX/probe"

for option in --failsafe '--provider claude' '--max-runs 1' '--expires-in 5m'; do
    set +e
    # shellcheck disable=SC2086
    $PMT_BIN watch --script "$SANDBOX/probe" --reason 'removed option' --terminal DONE --no-start-report $option --deadline +300 >"$SANDBOX/out" 2>"$SANDBOX/err"
    rc=$?
    set -e
    assert_eq "$rc" 2 "removed option $option exit status"
    assert_grep "$SANDBOX/err" "${option%% *} was removed" "removed option $option message"
done
[ -z "$(ls "$PM_HOME/watches" 2>/dev/null)" ] || fail "rejected registration created a watch"

registration="$($PMT_BIN watch --script "$SANDBOX/probe" --reason 'plain watch' --terminal DONE --no-start-report --deadline +300)" || fail "plain registration failed"
id=$(printf '%s\n' "$registration" | sed -n 's/^watch \([^ ]*\) registered.*/\1/p')
[ -n "$id" ] || fail "plain registration id missing"
if printf '%s\n' "$registration" | grep -q 'schedule'; then fail "registration printed a schedule command"; fi
[ ! -f "$PM_HOME/watches/$id/failsafe" ] || fail "registration wrote a failsafe marker"
printf 'DONE finished\n' > "$SANDBOX/mode"
$PMT_BIN rm "$id" >/dev/null 2>&1 || fail "rm failed"
if [ -f "$MOCK_DIR/calls.log" ] && grep -q '^paseo schedule' "$MOCK_DIR/calls.log"; then
    fail "paseo schedule was invoked"
fi
echo PASS: failsafe options rejected and no Paseo schedule calls
