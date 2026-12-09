#!/usr/bin/env bash
# fm-resource-lease-lib.sh - the single owner of machine-wide resource leases
# that a task holds through the lease CLI (github.com/delaanthonio/lease).
#
# Sourced, never executed. bin/fm-sim.sh acquires and releases the Simulator
# lease for a task, bin/fm-resource-lease.sh is the with-lease wrapper workers
# run heavy commands through, and bin/fm-teardown.sh releases whatever a task
# still holds when it is cleaned up. These are machine locks shared by every
# home and every worker on this host; they are unrelated to the per-task
# supervision lease in bin/fm-lease-lib.sh.
#
# Model: the iOS Simulator is one machine-wide resource with a single slot,
# named by FM_RESOURCE_LEASE_SIMULATOR. A task holds it from the moment its
# Simulator boots until that device is shut down or the task is cleaned up, and
# the same slot covers heavy local builds (Xcode), so two tasks never run a
# Simulator or an Xcode build at once. A task-long hold is a `lease acquire`
# keeper owned by pid 1, so it outlives the command that took it, with its
# release token recorded in state/<task-id>.leases ("<name><TAB><token>" lines);
# FM_RESOURCE_LEASE_TTL bounds a hold whose task is never cleaned up. Holders
# are named by FM_TASK_ID, so lease's busy message names the task holding the
# slot. A busy slot is refused rather than waited on unless the caller passes a
# wait, so a worker never stalls inside one command; the refusal exits 75.
# When lease is not installed every call warns once and succeeds without a
# lock: the one-at-a-time rule then rests on worker instructions alone.
#
#   fm_resource_lease_available
#       Succeeds when the lease CLI is on PATH.
#   fm_resource_lease_record_path <state> <id>
#       Prints the task's record path.
#   fm_resource_lease_held_by_task <id> <name>
#       Succeeds when lease reports <name> held by task <id>.
#   fm_resource_lease_task_holds <state> <id> <name>
#       Succeeds when the task recorded a hold on <name> that lease still
#       reports as the task's.
#   fm_resource_lease_task_acquire <state> <id> <name> [<wait-duration>]
#       Takes and records a task-long hold. Idempotent for a task that already
#       holds <name>. Returns 75 when the slot is busy (lease's message on
#       stderr names the holder), 1 on any other failure, and 0 with a warning
#       when lease is not installed.
#   fm_resource_lease_task_release <state> <id> [<name>]
#       Releases the task's recorded holds (only <name> when given) and drops
#       their record lines. A hold lease no longer reports as the task's counts
#       as released. Returns 1, keeping the line, when a hold survives.

FM_RESOURCE_LEASE_SIMULATOR=ios-simulator
FM_RESOURCE_LEASE_TTL=12h
FM_RESOURCE_LEASE_BUSY=75

fm_resource_lease_available() {
  command -v lease > /dev/null 2>&1
}

fm_resource_lease_warn_absent() {  # <name>
  echo "warning: lease is not installed, so the machine-wide '$1' slot is not locked; only one task may use it at a time by instruction (install: go install github.com/delaanthonio/lease/cmd/lease@latest)" >&2
}

fm_resource_lease_record_path() {  # <state> <id>
  printf '%s/%s.leases\n' "$1" "$2"
}

fm_resource_lease_recorded_token() {  # <state> <id> <name>
  local record
  record=$(fm_resource_lease_record_path "$1" "$2")
  [ -f "$record" ] || return 0
  awk -F '\t' -v name="$3" '$1 == name { token = $2 } END { if (token != "") print token }' "$record"
}

fm_resource_lease_held_by_task() {  # <id> <name>
  lease status "$2" --json 2> /dev/null | jq -e --arg holder "task:$1" '
    any(.[]?.holders[]?; (.holder // "") | split(" ")[0] == $holder)
  ' > /dev/null 2>&1
}

fm_resource_lease_task_holds() {  # <state> <id> <name>
  fm_resource_lease_available || return 1
  [ -n "$(fm_resource_lease_recorded_token "$1" "$2" "$3")" ] || return 1
  fm_resource_lease_held_by_task "$2" "$3"
}

# Rewrites the record without <name> (every line when <name> is empty), and
# removes it once no line is left.
fm_resource_lease_forget() {  # <state> <id> <name-or-empty>
  local record tmp
  record=$(fm_resource_lease_record_path "$1" "$2")
  [ -f "$record" ] || return 0
  tmp="$record.tmp.$$"
  awk -F '\t' -v name="$3" 'name != "" && $1 != name' "$record" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  if [ -s "$tmp" ]; then
    mv -f -- "$tmp" "$record"
  else
    rm -f -- "$tmp" "$record"
  fi
}

fm_resource_lease_task_acquire() {  # <state> <id> <name> [<wait-duration>]
  local state=$1 id=$2 name=$3 wait=${4-} token rc=0 record
  local -a wait_args=(--no-wait)
  if ! fm_resource_lease_available; then
    fm_resource_lease_warn_absent "$name"
    return 0
  fi
  fm_resource_lease_task_holds "$state" "$id" "$name" && return 0
  # A recorded hold lease no longer reports (its TTL elapsed) is stale.
  fm_resource_lease_forget "$state" "$id" "$name" || return 1
  [ -z "$wait" ] || wait_args=(--wait "$wait")
  token=$(FM_TASK_ID=$id lease acquire "$name" --owner-pid 1 --ttl "$FM_RESOURCE_LEASE_TTL" "${wait_args[@]}") || rc=$?
  [ "$rc" = 0 ] || { [ "$rc" = "$FM_RESOURCE_LEASE_BUSY" ] && return "$rc"; return 1; }
  record=$(fm_resource_lease_record_path "$state" "$id")
  if [ -z "$token" ] || ! printf '%s\t%s\n' "$name" "$token" >> "$record"; then
    [ -z "$token" ] || lease release "$token" > /dev/null 2>&1 || true
    echo "error: could not record the '$name' lease in $record; it was released" >&2
    return 1
  fi
}

fm_resource_lease_task_release() {  # <state> <id> [<name>]
  local state=$1 id=$2 only=${3-} record name token rc=0
  record=$(fm_resource_lease_record_path "$state" "$id")
  [ -f "$record" ] || return 0
  if ! fm_resource_lease_available; then
    echo "warning: lease is not installed, so $id's recorded holds in $record were not released" >&2
    return 1
  fi
  while IFS=$'\t' read -r name token; do
    [ -n "$name" ] || continue
    [ -z "$only" ] || [ "$name" = "$only" ] || continue
    lease release "$token" > /dev/null 2>&1 || true
    if fm_resource_lease_held_by_task "$id" "$name"; then
      echo "warning: $id still holds the machine-wide '$name' lease; release it with: lease release $token" >&2
      rc=1
      continue
    fi
    fm_resource_lease_forget "$state" "$id" "$name" || rc=1
  done < <(cat -- "$record")
  return "$rc"
}
