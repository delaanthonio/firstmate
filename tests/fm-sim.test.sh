#!/usr/bin/env bash
# Behavioral coverage for bin/fm-sim.sh with a fake xcrun: create records the
# task's one device before booting it and names it for the task, refuses a
# second device, a runtime that is not installed, or an unsupported device type,
# refuses without a live task or explicit home, and the unowned report lists
# every device no live task records with its size, without ever shutting one
# down or deleting it, including in the fleet view.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-sim)
SIM="$ROOT/bin/fm-sim.sh"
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
  'simctl boot '*)
    grep -qx "${3:-}" "$FM_SIM_TEST_DIR/home/state/task-a.simulators" || exit 9
    exit "${FM_SIM_TEST_BOOT_RC:-0}" ;;
  'simctl list devices --json')
    printf '%s\n' "${FM_SIM_TEST_DEVICES:?}" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/uname" "$fakebin/xcrun"
  printf '%s\n' "$dir"
}

run_sim() {  # <case-dir> <args...>
  local dir=$1
  shift
  FM_SIM_TEST_DIR="$dir" FM_HOME="$dir/home" PATH="$dir/fakebin:$PATH" "$SIM" "$@"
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
  pass "fm-sim: a device that fails to boot stays recorded for cleanup"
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

test_create_records_task_named_device_before_boot
test_create_allows_one_device_on_an_installed_runtime
test_create_failed_boot_keeps_the_record
test_create_refuses_without_live_task_or_home
test_unowned_report_lists_without_touching
test_unowned_report_states_why_it_is_unchecked
test_fleet_view_surfaces_unowned_devices
