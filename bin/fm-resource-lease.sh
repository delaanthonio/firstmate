#!/usr/bin/env bash
# fm-resource-lease.sh - run a command while holding a machine-wide resource lease.
#
# Usage:
#   [FM_HOME=<home> FM_TASK_ID=<task-id>] fm-resource-lease.sh with-lease <name> [--wait <duration>] -- <command> [<arg>...]
#
# with-lease holds the named lease (lease run) for exactly the life of the
# command and releases it when the command exits, including on failure or a
# signal, then exits with the command's own status. A busy slot is refused at
# once with exit 75 and lease's message naming the holder, unless --wait gives
# a duration to wait for it (for example 10m). When FM_HOME and FM_TASK_ID name
# a task that already holds the lease - its Simulator is booted through
# bin/fm-sim.sh - the command runs directly under that hold instead of queueing
# behind itself. When lease is not installed the command runs unlocked after a
# warning, so work is never blocked on the tool.
# Workers wrap every heavy local build (xcodebuild, Xcode or Expo native
# builds) in the Simulator lease, named ios-simulator.
# bin/fm-resource-lease-lib.sh owns the lease model.
# Exit 2 on invalid usage.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

# shellcheck source=bin/fm-resource-lease-lib.sh
. "$SCRIPT_DIR/fm-resource-lease-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

cmd_with_lease() {
  local name=${1-} wait= state id=${FM_TASK_ID-}
  local -a wait_args=(--no-wait)
  [ "$#" -ge 1 ] && [ -n "$name" ] && [ "$name" != -- ] || { usage >&2; exit 2; }
  shift
  if [ "${1-}" = --wait ]; then
    [ -n "${2-}" ] || { usage >&2; exit 2; }
    wait=$2
    shift 2
  fi
  [ "${1-}" = -- ] && [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift
  if ! fm_resource_lease_available; then
    fm_resource_lease_warn_absent "$name"
    exec "$@"
  fi
  if [ -n "${FM_HOME:-}" ] && [ -n "$id" ] && fm_task_id_path_safe "$id"; then
    state="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
    fm_resource_lease_task_holds "$state" "$id" "$name" && exec "$@"
  fi
  [ -z "$wait" ] || wait_args=(--wait "$wait")
  exec lease run "$name" "${wait_args[@]}" -- "$@"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  with-lease) shift; cmd_with_lease "$@" ;;
  *) usage >&2; exit 2 ;;
esac
