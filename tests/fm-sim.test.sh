#!/usr/bin/env bash
# Behavioral coverage for bin/fm-sim.sh with a fake xcrun and a fake lease:
# create records the task's one device before booting it and names it for the
# task, refuses a second device, a runtime that is not installed, or an
# unsupported device type, refuses without a live task or explicit home, holds
# the machine's one Simulator lease from create or boot until shutdown so a
# second task is refused naming the holder, runs unlocked with a warning when
# lease is absent, and the unowned report lists every device no live task
# records with its size, without ever shutting one down or deleting it,
# including in the fleet view. bin/fm-resource-lease.sh with-lease runs a heavy
# command holding the same lease, releasing it on exit even on failure, refuses
# a busy slot with exit 75 naming the holder, runs under the task's own existing
# hold, and runs unlocked after a warning when lease is absent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-sim)
SIM="$ROOT/bin/fm-sim.sh"
WRAPPER="$ROOT/bin/fm-resource-lease.sh"
OWNED=11111111-1111-1111-1111-111111111111
RETIRED=22222222-2222-2222-2222-222222222222
OPERATOR=33333333-3333-3333-3333-333333333333

make_sim_case() {  # <name>
  local dir="$TMP_ROOT/$1" fakebin
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config"
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/uname" << 'SH'
#!/usr/bin/env bash
[ "${1:-}" != -s ] || { echo Darwin; exit 0; }
exec /usr/bin/uname "$@"
SH
  cat > "$fakebin/xcrun" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_SIM_TEST_DIR:?}/simctl.log"
case "$*" in
  'simctl list runtimes --json')
    printf '%s\n' '{"runtimes":[
      {"identifier":"rt.iOS-26-5","platform":"iOS","isAvailable":true,"version":"26.5",
       "supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"dt.iPhone-17-Pro"}]},
      {"identifier":"rt.iOS-9-0","platform":"iOS","isAvailable":true,"version":"9.0",
       "supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"dt.iPhone-6","name":"iPhone 6"}]},
      {"identifier":"rt.iOS-27-0","platform":"iOS","isAvailable":false,"version":"27.0",
       "supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"dt.iPhone-18"}]},
      {"identifier":"rt.watchOS-11-5","platform":"watchOS","isAvailable":true,"version":"11.5",
       "supportedDeviceTypes":[]}]}' ;;
  'simctl create '*)
    n=$(grep -c '^simctl create ' "$FM_SIM_TEST_DIR/simctl.log")
    # The record must exist before boot, so only creation precedes it here.
    printf 'AAAAAAAA-0000-0000-0000-00000000000%s\n' "$n" ;;
  'simctl boot '*|'simctl bootstatus '*)
    cat "$FM_SIM_TEST_DIR"/home/state/*.simulators 2> /dev/null | grep -qx "${3:-}" || exit 9
    exit "${FM_SIM_TEST_BOOT_RC:-0}" ;;
  'simctl shutdown '*) exit 0 ;;
  'simctl list devices --json')
    printf '%s\n' "${FM_SIM_TEST_DEVICES:?}" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/uname" "$fakebin/xcrun"
  fm_fake_lease "$fakebin"
  printf '%s\n' "$dir"
}

run_sim() {  # <case-dir> <args...>
  local dir=$1
  shift
  FM_SIM_TEST_DIR="$dir" FM_HOME="$dir/home" PATH="$dir/fakebin:${FM_SIM_TEST_PATH:-$PATH}" "$SIM" "$@"
}

test_create_records_task_named_device_before_boot() {
  local dir udid
  dir=$(make_sim_case create)
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  udid=$(run_sim "$dir" create task-a 2> "$dir/err") || fail "create failed: $(cat "$dir/err")"
  assert_equals AAAAAAAA-0000-0000-0000-000000000001 "$udid" "create must print the new UDID"
  grep -qx 'simctl create fm-task-a dt.iPhone-17-Pro rt.iOS-26-5' "$dir/simctl.log" \
    || fail "default device must use the newest installed iOS runtime's first iPhone type: $(cat "$dir/simctl.log")"
  assert_grep "simctl boot $udid" "$dir/simctl.log" "create must boot the recorded device"
  run_sim "$dir" list task-a > "$dir/listed" || fail "list failed"
  assert_equals "$udid" "$(cat "$dir/listed")" "list must print the recorded UDID"
  pass "fm-sim: create names the device for the task, records it before boot, and lists it"
}

test_create_allows_one_device_on_an_installed_runtime() {
  local dir udid
  dir=$(make_sim_case one-device)
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  udid=$(run_sim "$dir" create task-a 'iPhone 6' 9.0 2> "$dir/err") \
    || fail "create on a named installed runtime failed: $(cat "$dir/err")"
  grep -qx 'simctl create fm-task-a dt.iPhone-6 rt.iOS-9-0' "$dir/simctl.log" \
    || fail "a named type and runtime must resolve to installed identifiers: $(cat "$dir/simctl.log")"
  run_sim "$dir" create task-a > /dev/null 2> "$dir/err" && fail "a second device was created"
  assert_grep "already owns Simulator $udid" "$dir/err" "a second create must name the device to reuse"
  assert_equals 1 "$(grep -c '^simctl create ' "$dir/simctl.log")" "a refused second create must not call simctl create"
  assert_equals "$udid" "$(cat "$dir/home/state/task-a.simulators")" "a refused second create must not change the record"

  dir=$(make_sim_case not-installed)
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  for args in 'dt.iPhone-18 rt.iOS-27-0' 'dt.iPhone-17-Pro 18.5' 'dt.iPhone-6 rt.iOS-26-5'; do
    # shellcheck disable=SC2086 # Each case is a type and a runtime word.
    run_sim "$dir" create task-a $args > /dev/null 2> "$dir/err" && fail "create succeeded for '$args'"
    assert_grep 'workers never install runtimes' "$dir/err" "refusal for '$args' must say runtimes are never installed"
  done
  ! grep -q '^simctl create\|runtime add\|download' "$dir/simctl.log" \
    || fail "a refused runtime must not create or install anything: $(cat "$dir/simctl.log")"
  assert_absent "$dir/home/state/task-a.simulators" "a refused runtime must not record a device"
  pass "fm-sim: one device per task, only on an installed runtime the type supports"
}

test_create_failed_boot_keeps_the_record() {
  local dir
  dir=$(make_sim_case boot-fails)
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  if FM_SIM_TEST_BOOT_RC=1 run_sim "$dir" create task-a > /dev/null 2> "$dir/err"; then
    fail "create reported success after a failed boot"
  fi
  assert_grep 'did not boot' "$dir/err" "failed boot must be reported"
  assert_grep AAAAAAAA-0000-0000-0000-000000000001 "$dir/home/state/task-a.simulators" \
    "a device that failed to boot is still the task's to delete"
  assert_absent "$dir/lease-state/held/ios-simulator" "a device that failed to boot must not keep the Simulator slot"
  assert_absent "$dir/home/state/task-a.leases" "a device that failed to boot must not keep a lease record"
  pass "fm-sim: a device that fails to boot stays recorded for cleanup and frees the Simulator slot"
}

test_simulator_lease_held_from_create_until_shutdown() {
  local dir udid_a udid_b rc acquires
  dir=$(make_sim_case lease)
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  fm_write_meta "$dir/home/state/task-b.meta" "kind=ship"
  udid_a=$(run_sim "$dir" create task-a 2> "$dir/err") || fail "create failed: $(cat "$dir/err")"
  assert_grep 'task:task-a' "$dir/lease-state/held/ios-simulator" "create must hold the Simulator lease as the task"
  assert_grep "$(printf 'ios-simulator\tl-')" "$dir/home/state/task-a.leases" "create must record the task's hold"

  rc=0
  run_sim "$dir" create task-b > /dev/null 2> "$dir/err" || rc=$?
  assert_equals 75 "$rc" "a second task's create must be refused as busy"
  assert_grep 'held by task:task-a' "$dir/err" "the busy refusal must name the holding task"
  assert_grep 'nothing was created' "$dir/err" "the busy refusal must say nothing was created"
  ! grep -q '^simctl create fm-task-b' "$dir/simctl.log" || fail "a refused task must not create a device"
  assert_absent "$dir/home/state/task-b.simulators" "a refused task must not record a device"

  run_sim "$dir" shutdown task-a 2> "$dir/err" || fail "shutdown failed: $(cat "$dir/err")"
  assert_grep "simctl shutdown $udid_a" "$dir/simctl.log" "shutdown must shut down the task's device"
  assert_absent "$dir/lease-state/held/ios-simulator" "shutdown must release the Simulator lease"
  assert_absent "$dir/home/state/task-a.leases" "shutdown must drop the task's lease record"
  assert_equals "$udid_a" "$(run_sim "$dir" list task-a)" "shutdown must keep the device recorded for cleanup"

  udid_b=$(run_sim "$dir" create task-b 2> "$dir/err") || fail "create after release failed: $(cat "$dir/err")"
  run_sim "$dir" create task-b > /dev/null 2>&1 && fail "the holder's own second device was created"
  acquires=$(grep -c '^acquire' "$dir/lease-state/calls")
  run_sim "$dir" boot task-b > /dev/null 2> "$dir/err" || fail "the holder's own boot was refused: $(cat "$dir/err")"
  assert_equals "$acquires" "$(grep -c '^acquire' "$dir/lease-state/calls")" \
    "re-booting while holding the slot must not take a second hold"
  rc=0
  run_sim "$dir" boot task-a > /dev/null 2> "$dir/err" || rc=$?
  assert_equals 75 "$rc" "booting again while another task holds the slot must be refused"
  ! grep -q "simctl bootstatus $udid_a" "$dir/simctl.log" || fail "a refused boot must not boot the device"
  run_sim "$dir" shutdown task-b 2> "$dir/err" || fail "shutdown failed: $(cat "$dir/err")"
  run_sim "$dir" boot task-a > "$dir/booted" 2> "$dir/err" || fail "boot after release failed: $(cat "$dir/err")"
  assert_equals "$udid_a" "$(cat "$dir/booted")" "boot must print the task's device"
  assert_grep 'task:task-a' "$dir/lease-state/held/ios-simulator" "boot must take the Simulator lease for the task"
  [ "$udid_a" != "$udid_b" ] || fail "each task must own its own device"
  pass "fm-sim: one task holds the Simulator lease from create or boot until shutdown, and others are refused naming it"
}

test_absent_lease_falls_back_to_instructions() {
  local dir udid
  dir=$(make_sim_case no-lease)
  rm -f "$dir/fakebin/lease"
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  fm_write_meta "$dir/home/state/task-b.meta" "kind=ship"
  export FM_SIM_TEST_PATH
  FM_SIM_TEST_PATH=$(fm_test_base_path_sans "$PATH" lease)
  udid=$(run_sim "$dir" create task-a 2> "$dir/err") || fail "create without lease failed: $(cat "$dir/err")"
  assert_grep 'lease is not installed' "$dir/err" "create without lease must warn that the slot is unlocked"
  run_sim "$dir" create task-b > /dev/null 2> "$dir/err" || fail "a second task without lease was blocked: $(cat "$dir/err")"
  assert_absent "$dir/home/state/task-a.leases" "create without lease must not record a hold"
  run_sim "$dir" shutdown task-a 2> "$dir/err" || fail "shutdown without lease failed: $(cat "$dir/err")"
  assert_grep "simctl shutdown $udid" "$dir/simctl.log" "shutdown without lease must still shut the device down"
  unset FM_SIM_TEST_PATH
  pass "fm-sim: without lease, Simulator use proceeds unlocked with a warning"
}

test_create_refuses_without_live_task_or_home() {
  local dir rc
  dir=$(make_sim_case refuse)
  run_sim "$dir" create task-a > /dev/null 2> "$dir/err" && fail "create without a task record succeeded"
  assert_absent "$dir/simctl.log" "create without a task record must not call simctl"
  assert_absent "$dir/home/state/task-a.simulators" "create without a task record must not record"
  fm_write_meta "$dir/home/state/task-a.meta" "kind=ship"
  rc=0
  env -u FM_HOME FM_SIM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" "$SIM" create task-a \
    > /dev/null 2> "$dir/err" || rc=$?
  assert_equals 2 "$rc" "create without an explicit home must be a usage refusal"
  rc=0
  run_sim "$dir" create ../task-a > /dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "an unsafe task id must be refused"
  assert_absent "$dir/simctl.log" "refused creates must not call simctl"
  pass "fm-sim: create refuses without a live task record, an explicit home, or a safe id"
}

test_unowned_report_lists_without_touching() {
  local dir devices report
  dir=$(make_sim_case unowned)
  fm_write_meta "$dir/home/state/live.meta" "kind=ship"
  printf '%s\n' "$OWNED" > "$dir/home/state/live.simulators"
  # A record whose task is gone no longer owns its device.
  printf '%s\n' "$RETIRED" > "$dir/home/state/gone.simulators"
  devices=$(printf '{"devices":{"iOS":[%s,%s,%s]}}' \
    "{\"state\":\"Booted\",\"udid\":\"$OWNED\",\"name\":\"fm-live\",\"dataPathSize\":100}" \
    "{\"state\":\"Booted\",\"udid\":\"$RETIRED\",\"name\":\"fm-gone\",\"dataPathSize\":2500000000}" \
    "{\"state\":\"Shutdown\",\"udid\":\"$OPERATOR\",\"name\":\"iPhone 17 Pro\"}")
  report=$(FM_SIM_TEST_DEVICES="$devices" run_sim "$dir" unowned) || fail "unowned report failed"
  printf '%s\t%s\t%s\t%s\n' "$RETIRED" Booted 2500000000 fm-gone "$OPERATOR" Shutdown unknown 'iPhone 17 Pro' \
    > "$dir/expected"
  [ "$report" = "$(cat "$dir/expected")" ] || fail "unowned report mismatch: $report"
  FM_SIM_TEST_DEVICES="$devices" run_sim "$dir" unowned --json > "$dir/report.json" \
    || fail "unowned --json failed"
  jq -e '.checked == true and (.unowned | map([.udid, .size_bytes])) == [["'"$RETIRED"'",2500000000],["'"$OPERATOR"'",null]]' \
    "$dir/report.json" > /dev/null || fail "unowned --json mismatch: $(cat "$dir/report.json")"
  ! grep -Eq 'shutdown|delete|erase' "$dir/simctl.log" || fail "the unowned report must never touch a device"
  pass "fm-sim: unowned devices are reported with their sizes and never shut down or deleted"
}

test_unowned_report_states_why_it_is_unchecked() {
  local dir report
  dir=$(make_sim_case unchecked)
  ln -s "$dir/missing" "$dir/home/state/live.simulators"
  fm_write_meta "$dir/home/state/live.meta" "kind=ship"
  report=$(FM_SIM_TEST_DEVICES='{"devices":{}}' run_sim "$dir" unowned --json) || fail "unchecked report failed"
  printf '%s\n' "$report" | jq -e '.checked == false and (.reason | test("unreadable"))' > /dev/null \
    || fail "an unsafe record must leave the report unchecked: $report"
  assert_absent "$dir/simctl.log" "an unchecked report must not call simctl"
  pass "fm-sim: an untrustworthy record leaves the report unchecked rather than guessing"
}

test_fleet_view_surfaces_unowned_devices() {
  local dir devices
  dir=$(make_sim_case view)
  devices="{\"devices\":{\"iOS\":[{\"state\":\"Shutdown\",\"udid\":\"$OPERATOR\",\"name\":\"iPhone 17 Pro\",\"dataPathSize\":9238163456}]}}"
  FM_SIM_TEST_DIR="$dir" FM_SIM_TEST_DEVICES="$devices" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-fleet-view.sh" > "$dir/view" 2> "$dir/err" \
    || fail "fleet view failed: $(cat "$dir/err")"
  assert_grep "| $OPERATOR | iPhone 17 Pro | Shutdown | 9.2 GB |" "$dir/view" \
    "fleet view must list the unowned device with its size"
  ! grep -Eq 'shutdown|delete' "$dir/simctl.log" || fail "fleet view must never touch a device"
  pass "fm-sim: the fleet view surfaces unowned devices and their sizes for firstmate"
}

make_lease_case() {  # <name>
  local dir="$TMP_ROOT/$1" fakebin
  mkdir -p "$dir/home/state"
  fakebin=$(fm_fakebin "$dir")
  fm_fake_lease "$fakebin"
  printf '%s\n' "$dir"
}

run_wrapper() {  # <case-dir> <args...>
  local dir=$1
  shift
  FM_HOME="$dir/home" PATH="$dir/fakebin:${FM_LEASE_TEST_PATH:-$PATH}" "$WRAPPER" "$@"
}

test_command_holds_the_lease_while_it_runs() {
  local dir rc
  dir=$(make_lease_case holds)
  FM_TASK_ID=task-a run_wrapper "$dir" with-lease ios-simulator -- \
    cp "$dir/lease-state/held/ios-simulator" "$dir/seen" \
    || fail "with-lease failed"
  assert_grep 'task:task-a' "$dir/seen" "the command must run while the task holds the lease"
  assert_absent "$dir/lease-state/held/ios-simulator" "the lease must be released when the command exits"
  rc=0
  run_wrapper "$dir" with-lease ios-simulator -- sh -c 'exit 7' || rc=$?
  assert_equals 7 "$rc" "with-lease must exit with the command's own status"
  assert_absent "$dir/lease-state/held/ios-simulator" "a failed command must release the lease"
  pass "fm-resource-lease: a command holds the lease while it runs and releases it on exit, even on failure"
}

test_busy_lease_refuses_naming_the_holder() {
  local dir rc
  dir=$(make_lease_case busy)
  FM_TASK_ID=task-a PATH="$dir/fakebin:$PATH" lease acquire ios-simulator > /dev/null
  rc=0
  FM_TASK_ID=task-b run_wrapper "$dir" with-lease ios-simulator -- touch "$dir/ran" 2> "$dir/err" || rc=$?
  assert_equals 75 "$rc" "a busy lease must be refused with exit 75"
  assert_grep 'held by task:task-a' "$dir/err" "the refusal must name the holder"
  assert_absent "$dir/ran" "a refused command must not run"
  assert_grep 'run ios-simulator --no-wait --' "$dir/lease-state/calls" "with-lease must refuse rather than wait by default"
  FM_TASK_ID=task-b run_wrapper "$dir" with-lease ios-simulator --wait 10m -- true 2> /dev/null || true
  assert_grep 'run ios-simulator --wait 10m --' "$dir/lease-state/calls" "--wait must reach lease"
  pass "fm-resource-lease: a busy lease is refused with exit 75 naming the holder, unless the caller waits"
}

test_task_hold_covers_its_own_commands() {
  local dir token
  dir=$(make_lease_case own-hold)
  token=$(FM_TASK_ID=task-a PATH="$dir/fakebin:$PATH" lease acquire ios-simulator)
  printf 'ios-simulator\t%s\n' "$token" > "$dir/home/state/task-a.leases"
  FM_TASK_ID=task-a run_wrapper "$dir" with-lease ios-simulator -- touch "$dir/ran" \
    || fail "the holder's own command was refused"
  assert_present "$dir/ran" "the holder's own command must run"
  assert_no_grep 'run ' "$dir/lease-state/calls" "the holder's command must run under its existing hold"
  assert_grep 'task:task-a' "$dir/lease-state/held/ios-simulator" "running under the hold must not release it"
  pass "fm-resource-lease: a task holding the lease through its Simulator runs its commands under that hold"
}

test_absent_lease_runs_unlocked() {
  local dir
  dir=$(make_lease_case absent)
  rm -f "$dir/fakebin/lease"
  FM_LEASE_TEST_PATH=$(fm_test_base_path_sans "$PATH" lease) \
    run_wrapper "$dir" with-lease ios-simulator -- touch "$dir/ran" 2> "$dir/err" \
    || fail "with-lease without lease failed"
  assert_present "$dir/ran" "without lease the command must still run"
  assert_grep 'lease is not installed' "$dir/err" "without lease the command must run after a warning"
  pass "fm-resource-lease: without lease the command runs unlocked after a warning"
}

test_usage_errors() {
  local dir args rc
  dir=$(make_lease_case usage)
  for args in '' 'with-lease' 'with-lease ios-simulator' 'with-lease ios-simulator --' \
    'with-lease ios-simulator --wait -- true' 'with-lease ios-simulator true'; do
    rc=0
    # shellcheck disable=SC2086 # Each case is a word list.
    run_wrapper "$dir" $args > /dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "'$args' must be a usage error"
  done
  assert_absent "$dir/lease-state/calls" "a usage error must not reach lease"
  pass "fm-resource-lease: malformed invocations are usage errors that never reach lease"
}

test_create_records_task_named_device_before_boot
test_create_allows_one_device_on_an_installed_runtime
test_create_failed_boot_keeps_the_record
test_simulator_lease_held_from_create_until_shutdown
test_absent_lease_falls_back_to_instructions
test_create_refuses_without_live_task_or_home
test_unowned_report_lists_without_touching
test_unowned_report_states_why_it_is_unchecked
test_fleet_view_surfaces_unowned_devices
test_command_holds_the_lease_while_it_runs
test_busy_lease_refuses_naming_the_holder
test_task_hold_covers_its_own_commands
test_absent_lease_runs_unlocked
test_usage_errors
