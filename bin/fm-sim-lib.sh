#!/usr/bin/env bash
# fm-sim-lib.sh - the single owner of task-owned iOS Simulator records.
#
# Sourced, never executed. bin/fm-sim.sh is the command-line surface workers
# and firstmate call; bin/fm-teardown.sh sources this file directly.
#
# Ownership model: a worker that needs a Simulator creates its own device,
# named fm-<task-id>, instead of booting a shared default device; a task owns
# at most one, on an iOS runtime that is already installed. Its UDID is appended to state/<task-id>.simulators (one UDID per line)
# immediately after creation, before the device is booted, so a recorded device
# is the only kind a task's cleanup may shut down and delete. A device no live
# task records is unowned: it is reported with its size, never touched, because
# it may be the operator's own manual testing.
# Only one task on the machine runs its device at a time, through the
# Simulator lease bin/fm-resource-lease-lib.sh owns.
#
#   fm_sim_record_path <state> <id>
#       Prints the task's record path.
#   fm_sim_udid_valid <udid>
#       Succeeds for a canonical 8-4-4-4-12 hexadecimal UDID.
#   fm_sim_recorded_udids <state> <id>
#       Prints the task's recorded UDIDs. An absent record prints nothing.
#       Returns 1 when the record is not a regular file or holds a line that is
#       not a valid UDID, so a caller never acts on a record it cannot trust.
#   fm_sim_retire_devices <udid...>
#       Shuts down and deletes each named device, best effort. A device that is
#       already gone counts as retired. Returns 1 when any device survives.
#   fm_sim_owned_udids <state...>
#       Prints every UDID recorded by a task whose state/<id>.meta still exists
#       in the given state directories. Returns 1 when any record is unreadable.
#   fm_sim_unowned_json <state...>
#       Prints {checked,reason,unowned:[{udid,name,state,size_bytes}]}: every
#       existing device no live task in those state directories records, with
#       its simctl state and data-directory size (null when simctl omits it).
#       checked is false, with a reason, when the host has no Simulator tooling
#       or a read failed; the report never shuts down or deletes anything.

FM_SIM_UDID_PATTERN='^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$'

fm_sim_record_path() {  # <state> <id>
  printf '%s/%s.simulators\n' "$1" "$2"
}

fm_sim_udid_valid() {  # <udid>
  [[ ${1-} =~ $FM_SIM_UDID_PATTERN ]]
}

fm_sim_recorded_udids() {  # <state> <id>
  local record line
  record=$(fm_sim_record_path "$1" "$2")
  [ -e "$record" ] || [ -L "$record" ] || return 0
  [ -f "$record" ] && [ ! -L "$record" ] && [ -r "$record" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    fm_sim_udid_valid "$line" || return 1
    printf '%s\n' "$line"
  done < "$record"
}

# Succeeds unless the device list proves the UDID is gone, so a failed delete
# counts as retired only on positive evidence.
fm_sim_device_listed() {  # <udid>
  local devices rc=0
  devices=$(xcrun simctl list devices --json 2> /dev/null) || return 0
  printf '%s\n' "$devices" | jq -e --arg udid "$1" '
    if (.devices | type) == "object" then any(.devices[][]; .udid == $udid)
    else error("no device list") end
  ' > /dev/null 2>&1 || rc=$?
  [ "$rc" != 1 ]
}

fm_sim_retire_devices() {  # <udid...>
  local udid rc=0
  for udid in "$@"; do
    fm_sim_udid_valid "$udid" || { rc=1; continue; }
    xcrun simctl shutdown "$udid" > /dev/null 2>&1 || true
    xcrun simctl delete "$udid" > /dev/null 2>&1 && continue
    fm_sim_device_listed "$udid" || continue
    rc=1
  done
  return "$rc"
}

fm_sim_owned_udids() {  # <state...>
  local state record id
  for state in "$@"; do
    [ -d "$state" ] || continue
    for record in "$state"/*.simulators; do
      [ -e "$record" ] || [ -L "$record" ] || continue
      id=${record##*/}
      id=${id%.simulators}
      [ -f "$state/$id.meta" ] || continue
      fm_sim_recorded_udids "$state" "$id" || return 1
    done
  done
}

fm_sim_report_unchecked() {  # <reason>
  jq -cn --arg reason "$1" '{checked:false,reason:$reason,unowned:[]}'
}

fm_sim_unowned_json() {  # <state...>
  local devices owned
  command -v jq > /dev/null 2>&1 || { printf '%s\n' '{"checked":false,"reason":"jq is not installed","unowned":[]}'; return 0; }
  [ "$(uname -s)" = Darwin ] || { fm_sim_report_unchecked "not a macOS host"; return 0; }
  command -v xcrun > /dev/null 2>&1 || { fm_sim_report_unchecked "xcrun is not installed"; return 0; }
  owned=$(fm_sim_owned_udids "$@") || { fm_sim_report_unchecked "a task Simulator record is unreadable"; return 0; }
  devices=$(xcrun simctl list devices --json 2> /dev/null) \
    || { fm_sim_report_unchecked "simctl could not list devices"; return 0; }
  printf '%s\n' "$devices" | jq -c --arg owned "$owned" --arg pattern "$FM_SIM_UDID_PATTERN" '
    ($owned | split("\n") | map(select(. != "") | ascii_upcase)) as $owned
    | [.devices[][]
       | select((.udid | type) == "string" and (.udid | test($pattern)))
       | select((.udid | ascii_upcase) as $u | $owned | index($u) | not)
       | {udid, name: (.name // ""), state: (.state // "unknown"),
          size_bytes: (if (.dataPathSize | type) == "number" then .dataPathSize else null end)}]
    | {checked:true,reason:null,unowned:.}
  ' 2> /dev/null || fm_sim_report_unchecked "simctl returned unreadable device data"
}
