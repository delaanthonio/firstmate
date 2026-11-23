#!/usr/bin/env bash
# fm-sim.sh - create, list, and report task-owned iOS Simulators.
#
# Usage:
#   FM_HOME=<home> fm-sim.sh create <task-id> [<device-type> [<runtime>]]
#   FM_HOME=<home> fm-sim.sh list <task-id>
#   FM_HOME=<home> fm-sim.sh unowned [--json]
#
# create makes the task's one device, named fm-<task-id>, records its UDID for
# the live task before booting it, boots it, and prints the UDID. A task owns
# at most one device: create refuses while one is recorded and names it, so the
# worker reuses that device. The device must use an iOS runtime that is already
# installed and available: without a runtime create uses the newest one, a
# named runtime (identifier, name such as "iOS 26.5", or version) must match an
# installed one, and create refuses otherwise rather than download anything.
# Without a device type it uses the first iPhone type the runtime lists; a named
# device type (identifier or name) must be one the runtime supports.
# Workers never install Simulator runtimes or platforms - no
# `xcodebuild -downloadPlatform` or `-downloadAllPlatforms`, no
# `xcrun simctl runtime add`, no Xcode component downloads; a missing runtime
# is a blocker for firstmate.
# A worker targets the printed UDID instead of booting a shared default device.
# bin/fm-teardown.sh shuts down and deletes the recorded device when the task is
# cleaned up; a device that was recorded but failed to boot is still the task's
# to delete.
# list prints the task's recorded UDID.
# unowned reports every existing device, booted or not, that no live task in
# any local Firstmate home records (bin/fm-wake-lib.sh's
# fm_local_firstmate_state_dirs), with its state and on-disk data size:
# one "<udid><TAB><state><TAB><size-bytes><TAB><name>" line each, or the full
# report object with --json. It never shuts down or deletes a device; the
# operator decides.
# bin/fm-sim-lib.sh owns the record format and ownership model.
# FM_HOME must be explicit, so a worker can never record a device in another
# home. Exit 0 on success, 1 on a failed operation, 2 on invalid usage.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
if [ -z "${FM_HOME:-}" ]; then
  echo "error: FM_HOME is not set; fm-sim refuses to record Simulators without an explicit firstmate home" >&2
  exit 2
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
[ -d "$STATE" ] || { echo "error: state dir '$STATE' is missing for FM_HOME '$FM_HOME'" >&2; exit 1; }

# shellcheck source=bin/fm-sim-lib.sh
. "$SCRIPT_DIR/fm-sim-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

require_task() {  # <task-id>
  fm_task_id_path_safe "${1-}" || { echo "error: invalid task id" >&2; exit 2; }
  [ -f "$STATE/$1.meta" ] && [ ! -L "$STATE/$1.meta" ] \
    || { echo "error: no live task record for $1 in $STATE" >&2; exit 1; }
}

require_tools() {
  command -v xcrun > /dev/null 2>&1 || { echo "error: xcrun is not installed" >&2; exit 1; }
  command -v jq > /dev/null 2>&1 || { echo "error: jq is not installed" >&2; exit 1; }
}

# Prints "<runtime-id> <device-type-id>" for an installed, available iOS
# runtime and a device type it supports, or fails. Empty arguments select the
# newest runtime and its first listed iPhone type.
resolve_device() {  # <device-type-or-empty> <runtime-or-empty>
  xcrun simctl list runtimes --json 2> /dev/null | jq -er --arg dt "$1" --arg rt "$2" '
    [.runtimes[] | select(.platform == "iOS" and .isAvailable == true)
     | select($rt == "" or .identifier == $rt or .name == $rt or .version == $rt)]
    | sort_by(.version | split(".") | map(tonumber? // 0)) | last // empty
    | . as $runtime
    | [.supportedDeviceTypes[]?
       | select(if $dt == "" then .productFamily == "iPhone"
                else .identifier == $dt or .name == $dt end)
       | .identifier] | first // empty
    | "\($runtime.identifier) \(.)"
  ' 2> /dev/null
}

cmd_create() {
  local id=${1-} type=${2-} runtime=${3-} record udids name udid resolved
  [ "$#" -ge 1 ] && [ "$#" -le 3 ] || { usage >&2; exit 2; }
  require_task "$id"
  require_tools
  record=$(fm_sim_record_path "$STATE" "$id")
  udids=$(fm_sim_recorded_udids "$STATE" "$id") \
    || { echo "error: $record is not a readable Simulator record; nothing was created" >&2; exit 1; }
  if [ -n "$udids" ]; then
    echo "error: $id already owns Simulator $(printf '%s\n' "$udids" | paste -sd ' ' -); reuse it rather than creating another" >&2
    exit 1
  fi
  resolved=$(resolve_device "$type" "$runtime") || {
    echo "error: no installed, available iOS runtime${runtime:+ matching $runtime} supports ${type:-an iPhone device type}; nothing was created, and workers never install runtimes" >&2
    exit 1
  }
  runtime=${resolved%% *}
  type=${resolved#* }
  name="fm-$id"
  udid=$(xcrun simctl create "$name" "$type" "$runtime") \
    || { echo "error: simctl could not create $name ($type on $runtime)" >&2; exit 1; }
  fm_sim_udid_valid "$udid" || { echo "error: simctl create returned an invalid UDID for $name" >&2; exit 1; }
  if ! printf '%s\n' "$udid" >> "$record"; then
    xcrun simctl delete "$udid" > /dev/null 2>&1 || true
    echo "error: could not record $udid in $record; the device was deleted" >&2
    exit 1
  fi
  xcrun simctl boot "$udid" > /dev/null \
    || { echo "error: $name ($udid) is recorded for $id but did not boot" >&2; exit 1; }
  printf '%s\n' "$udid"
}

cmd_list() {
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  require_task "$1"
  fm_sim_recorded_udids "$STATE" "$1" \
    || { echo "error: $(fm_sim_record_path "$STATE" "$1") is not a readable Simulator record" >&2; exit 1; }
}

cmd_unowned() {
  local report states
  case "$#:${1-}" in
    0:|1:--json) ;;
    *) usage >&2; exit 2 ;;
  esac
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  if fm_local_firstmate_state_dirs "$STATE"; then
    states=("${FM_LOCAL_FIRSTMATE_STATES[@]}")
    report=$(fm_sim_unowned_json "${states[@]}")
  else
    report=$(jq -cn --arg reason "$FM_LOCAL_FIRSTMATE_ERROR" '{checked:false,reason:$reason,unowned:[]}')
  fi
  if [ "${1-}" = --json ]; then
    printf '%s\n' "$report"
    return 0
  fi
  printf '%s\n' "$report" | jq -r '
    if .checked then .unowned[] | "\(.udid)\t\(.state)\t\(.size_bytes // "unknown")\t\(.name)"
    else "unchecked: \(.reason)" end
  '
}

sub=${1:-}
[ "$#" -gt 0 ] && shift
case "$sub" in
  create) cmd_create "$@" ;;
  list) cmd_list "$@" ;;
  unowned) cmd_unowned "$@" ;;
  *) usage >&2; exit 2 ;;
esac
