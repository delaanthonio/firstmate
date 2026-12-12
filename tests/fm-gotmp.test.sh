#!/usr/bin/env bash
# Behavior tests for per-task GOTMPDIR support (fm-gotmp).
#
# fm-spawn gives each task a home-scoped temp root with Go's build temp nested at
# gotmp/, exports GOTMPDIR into the crewmate pane, and records tasktmp= in the
# task's meta. fm-teardown validates tasktmp= and removes the whole root.
#
# These tests exercise fm-teardown directly as a subprocess against a fake FM_HOME/FM_ROOT
# built so the real script resolves into it, with stub helper scripts.
# The isolated fm-spawn subprocess in fm-kimi-harness.test.sh covers temp-root creation,
# metadata publication, and the pane environment export.
set -u

# This suite does not source tests/lib.sh, so exempt its teardown subprocess from
# the gate-lifecycle refusal (bin/fm-gate-refuse-lib.sh) the way lib.sh does for
# the rest of the suite: the no-mistakes gate runs this suite from a gate worktree,
# which the guard would otherwise refuse.
export FM_GATE_REFUSE_BYPASS=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEARDOWN="$ROOT/bin/fm-teardown.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

TMP_ROOT=
TASK_TMP_PARENTS=

cleanup() {
  local parent
  for parent in $TASK_TMP_PARENTS; do
    rmdir "$parent" 2>/dev/null || true
  done
  if [ -n "${TMP_ROOT:-}" ]; then
    rm -rf "$TMP_ROOT"
  fi
}
trap cleanup EXIT

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-gotmp-tests.XXXXXX")

task_tmp_for_home() {
  local home=$1 id=$2 tag
  tag=$(FM_HOME="$home" FM_ROOT="$home" bash -c '. "$1"; fm_backend_hometag' _ "$ROOT/bin/fm-backend-hometag-lib.sh")
  printf '/tmp/fm-%s/%s' "$tag" "$id"
}

remember_task_tmp_parent() {
  TASK_TMP_PARENTS="$TASK_TMP_PARENTS ${1%/*}"
}

# Build a fake FM_HOME/FM_ROOT so the real fm-teardown.sh (symlinked in) resolves
# state and helper scripts inside it. Stub the helper scripts fm-teardown calls so no
# live tmux/treehouse/fleet state is touched. A nonexistent worktree path makes both
# `if [ -d "$WT" ]` guards skip, so teardown runs straight to the cleanup + state rm.
make_fake_root() {
  local id=$1 tasktmp=$2
  local fake="$TMP_ROOT/$id"
  mkdir -p "$fake/bin/backends" "$fake/fakebin" "$fake/state" "$fake/data"
  cat > "$fake/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/fakebin/tmux"
  # Symlink the REAL teardown so the test exercises actual code, not a copy.
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  # fm-backend.sh is real, while its adapter is stubbed so this temp-cleanup
  # test cannot depend on or mutate a host tmux server. Teardown still refuses
  # unless every sibling the real tmux adapter sources is present.
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  ln -s "$ROOT/bin/fm-backend-hometag-lib.sh" "$fake/bin/fm-backend-hometag-lib.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-hermes-process-lib.sh" "$fake/bin/fm-hermes-process-lib.sh"
  ln -s "$ROOT/bin/fm-session-lock-lib.sh" "$fake/bin/fm-session-lock-lib.sh"
  ln -s "$ROOT/bin/fm-omp-process-lib.sh" "$fake/bin/fm-omp-process-lib.sh"
  ln -s "$ROOT/bin/fm-agy-process-lib.sh" "$fake/bin/fm-agy-process-lib.sh"
  ln -s "$ROOT/bin/fm-agent-process-lib.sh" "$fake/bin/fm-agent-process-lib.sh"
  ln -s "$ROOT/bin/fm-gemini-lib.sh" "$fake/bin/fm-gemini-lib.sh"
  ln -s "$ROOT/bin/fm-cursor-lib.sh" "$fake/bin/fm-cursor-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  # fm-lock-lib.sh: teardown sources it for the shared lock-staleness proof.
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # fm-lease-lib.sh: teardown sources it for the supervision lease guard.
  ln -s "$ROOT/bin/fm-lease-lib.sh" "$fake/bin/fm-lease-lib.sh"
  ln -s "$ROOT/bin/fm-supervision-engine-lib.sh" "$fake/bin/fm-supervision-engine-lib.sh"
  # Lifecycle serialization, status presentation retirement, and shared adapter
  # ownership are sourced by teardown.
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  ln -s "$ROOT/bin/fm-timeout-lib.sh" "$fake/bin/fm-timeout-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-path-lib.sh" "$fake/bin/fm-path-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  # fm-dod-lib.sh (and the fm-brief-heading-lib.sh and fm-external-review-lib.sh
  # it sources from its own directory): teardown sources it for the shared
  # bounded remote-ref refresh before its landed-work check.
  ln -s "$ROOT/bin/fm-dod-lib.sh" "$fake/bin/fm-dod-lib.sh"
  ln -s "$ROOT/bin/fm-brief-heading-lib.sh" "$fake/bin/fm-brief-heading-lib.sh"
  ln -s "$ROOT/bin/fm-external-review-lib.sh" "$fake/bin/fm-external-review-lib.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh and fm-env-lib.sh it
  # sources): teardown sources it for the relay-activation gate on the
  # promised-public-reply check. None does anything in this fixture, which has
  # no .env, but all three are real siblings teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-env-lib.sh" "$fake/bin/fm-env-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  # Receiver-wake retirement sources the pending-reply library, which in turn
  # requires the marker helper even for this ordinary-task teardown fixture.
  ln -s "$ROOT/bin/fm-pending-reply-lib.sh" "$fake/bin/fm-pending-reply-lib.sh"
  ln -s "$ROOT/bin/fm-marker-lib.sh" "$fake/bin/fm-marker-lib.sh"
  ln -s "$ROOT/bin/fm-operational-input.sh" "$fake/bin/fm-operational-input.sh"
  # Ordinary teardown reports any final ledger outcome before removing records.
  ln -s "$ROOT/bin/fm-inactive-reconcile.sh" "$fake/bin/fm-inactive-reconcile.sh"
  ln -s "$ROOT/bin/fm-parent-channel-lib.sh" "$fake/bin/fm-parent-channel-lib.sh"
  # fm-guard.sh: stub (teardown calls it with `|| true`).
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  # fm-fleet-sync.sh: stub (called for non-scout/non-local-only teardowns).
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  cat > "$fake/bin/fm-remote-job-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-remote-job-reap-orphans.sh"
  # fm-tasks-axi-lib.sh: stub (teardown sources it). Report no backend so the
  # fused backlog close is skipped and the follow-up echo takes the plain-message
  # path; there is no tasks-axi and no backlog in this fixture.
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.6
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  ln -s "$ROOT/bin/fm-backlog-transition-lib.sh" "$fake/bin/fm-backlog-transition-lib.sh"
  if [ "$tasktmp" = __AUTO__ ]; then
    tasktmp=$(task_tmp_for_home "$fake" "$id")
  fi
  # Meta with a nonexistent worktree so the dirty/treehouse blocks skip.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-worktree-$id
project=$TMP_ROOT/nonexistent-project-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$tasktmp
META
  printf '%s' "$fake"
}

# --- fm-teardown side (real subprocess) ---

test_teardown_removes_tasktmp_dir() {
  local id=td-rm-z2
  local fake task_tmp
  fake=$(make_fake_root "$id" __AUTO__)
  task_tmp=$(grep '^tasktmp=' "$fake/state/$id.meta" | cut -d= -f2-)
  remember_task_tmp_parent "$task_tmp"
  mkdir -p "$task_tmp/gotmp"
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  # Sanity: dir + contents exist before teardown.
  [ -d "$task_tmp/gotmp" ] || fail "precondition: gotmp missing before teardown"
  # Run the REAL teardown against the fake root.
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero with a valid tasktmp"
  [ ! -e "$task_tmp" ] \
    || fail "teardown did not remove the tasktmp dir ($task_tmp still exists)"
  pass "fm-teardown removes the dir pointed to by tasktmp= in meta"
}

test_tasktmp_path_is_home_scoped() {
  local id=same-id-z1 home_a="$TMP_ROOT/home-a" home_b="$TMP_ROOT/home-b" tmp_a tmp_b
  mkdir -p "$home_a" "$home_b"
  tmp_a=$(task_tmp_for_home "$home_a" "$id")
  tmp_b=$(task_tmp_for_home "$home_b" "$id")
  [ "$tmp_a" != "$tmp_b" ] || fail "same task id in different homes produced the same task temp root"
  pass "task temp root is home-scoped"
}

test_teardown_uses_state_override_home_for_tasktmp() {
  local id=td-state-home-z2 fake home task_tmp
  home="$TMP_ROOT/$id-home"
  mkdir -p "$home/state" "$home/data" "$home/config"
  task_tmp=$(task_tmp_for_home "$home" "$id")
  fake=$(make_fake_root "$id" "$task_tmp")
  mv "$fake/state/$id.meta" "$home/state/$id.meta"
  remember_task_tmp_parent "$task_tmp"
  mkdir -p "$task_tmp/gotmp"
  PATH="$fake/fakebin:$PATH" FM_HOME='' FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown did not treat empty FM_HOME as unset for the FM_STATE_OVERRIDE home"
  [ ! -e "$task_tmp" ] || fail "teardown with empty FM_HOME did not remove the override-home tasktmp dir"
  pass "fm-teardown treats empty FM_HOME as unset for state-override temp isolation"
}

test_teardown_skips_gracefully_without_tasktmp() {
  # Backward compat: a meta from a pre-fix task has no tasktmp= line. Teardown must
  # not error and must not remove anything.
  local id=td-absent-z3
  local fake="$TMP_ROOT/$id-root"
  mkdir -p "$fake/bin/backends" "$fake/fakebin" "$fake/state" "$fake/data"
  cat > "$fake/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/fakebin/tmux"
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  ln -s "$ROOT/bin/fm-backend-hometag-lib.sh" "$fake/bin/fm-backend-hometag-lib.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-hermes-process-lib.sh" "$fake/bin/fm-hermes-process-lib.sh"
  ln -s "$ROOT/bin/fm-session-lock-lib.sh" "$fake/bin/fm-session-lock-lib.sh"
  ln -s "$ROOT/bin/fm-omp-process-lib.sh" "$fake/bin/fm-omp-process-lib.sh"
  ln -s "$ROOT/bin/fm-agy-process-lib.sh" "$fake/bin/fm-agy-process-lib.sh"
  ln -s "$ROOT/bin/fm-agent-process-lib.sh" "$fake/bin/fm-agent-process-lib.sh"
  ln -s "$ROOT/bin/fm-gemini-lib.sh" "$fake/bin/fm-gemini-lib.sh"
  ln -s "$ROOT/bin/fm-cursor-lib.sh" "$fake/bin/fm-cursor-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # fm-lease-lib.sh: teardown sources it for the supervision lease guard.
  ln -s "$ROOT/bin/fm-lease-lib.sh" "$fake/bin/fm-lease-lib.sh"
  ln -s "$ROOT/bin/fm-supervision-engine-lib.sh" "$fake/bin/fm-supervision-engine-lib.sh"
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  ln -s "$ROOT/bin/fm-timeout-lib.sh" "$fake/bin/fm-timeout-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-path-lib.sh" "$fake/bin/fm-path-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  # fm-dod-lib.sh (and the fm-brief-heading-lib.sh and fm-external-review-lib.sh
  # it sources from its own directory): teardown sources it for the shared
  # bounded remote-ref refresh before its landed-work check.
  ln -s "$ROOT/bin/fm-dod-lib.sh" "$fake/bin/fm-dod-lib.sh"
  ln -s "$ROOT/bin/fm-brief-heading-lib.sh" "$fake/bin/fm-brief-heading-lib.sh"
  ln -s "$ROOT/bin/fm-external-review-lib.sh" "$fake/bin/fm-external-review-lib.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh and fm-env-lib.sh it
  # sources): teardown sources it for the relay-activation gate on the
  # promised-public-reply check. None does anything in this fixture, which has
  # no .env, but all three are real siblings teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-env-lib.sh" "$fake/bin/fm-env-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  ln -s "$ROOT/bin/fm-pending-reply-lib.sh" "$fake/bin/fm-pending-reply-lib.sh"
  ln -s "$ROOT/bin/fm-marker-lib.sh" "$fake/bin/fm-marker-lib.sh"
  ln -s "$ROOT/bin/fm-operational-input.sh" "$fake/bin/fm-operational-input.sh"
  ln -s "$ROOT/bin/fm-inactive-reconcile.sh" "$fake/bin/fm-inactive-reconcile.sh"
  ln -s "$ROOT/bin/fm-parent-channel-lib.sh" "$fake/bin/fm-parent-channel-lib.sh"
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  cat > "$fake/bin/fm-remote-job-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-remote-job-reap-orphans.sh"
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.6
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  ln -s "$ROOT/bin/fm-backlog-transition-lib.sh" "$fake/bin/fm-backlog-transition-lib.sh"
  # No tasktmp= line at all.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-wt-$id
project=$TMP_ROOT/nonexistent-proj-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
META
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp= was absent"
  pass "fm-teardown skips gracefully when tasktmp= is absent (backward compat)"
}

test_teardown_skips_gracefully_when_dir_missing() {
  # tasktmp= points to a path that does not exist. Teardown must not error.
  local id=td-missing-z4
  local fake task_tmp
  fake=$(make_fake_root "$id" __AUTO__)
  task_tmp=$(grep '^tasktmp=' "$fake/state/$id.meta" | cut -d= -f2-)
  remember_task_tmp_parent "$task_tmp"
  [ ! -e "$task_tmp" ] || fail "precondition: task_tmp should not exist yet"
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp dir was missing"
  [ ! -e "$task_tmp" ] || fail "teardown created/left the tasktmp dir unexpectedly"
  pass "fm-teardown skips gracefully when tasktmp= points to a nonexistent dir"
}

test_teardown_refuses_unexpected_tasktmp_dir() {
  local id=td-unsafe-z5 task_tmp fake
  task_tmp="$TMP_ROOT/unsafe-fm-$id"
  mkdir -p "$task_tmp/gotmp"
  fake=$(make_fake_root "$id" "$task_tmp")
  if PATH="$fake/fakebin:$PATH" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1; then
    fail "teardown succeeded with an unexpected tasktmp path"
  fi
  [ -d "$task_tmp/gotmp" ] || fail "teardown removed an unexpected tasktmp path"
  [ -f "$fake/state/$id.meta" ] || fail "teardown mutated state before refusing unsafe tasktmp"
  pass "fm-teardown refuses unexpected tasktmp paths before cleanup"
}

test_teardown_preserves_legacy_tasktmp_and_retires_task() {
  local id=td-legacy-z6 task_tmp fake lsof_log
  task_tmp="/tmp/fm-$id"
  rm -rf "$task_tmp"
  mkdir -p "$task_tmp/gotmp"
  printf 'legacy\n' > "$task_tmp/gotmp/build-artifact"
  fake=$(make_fake_root "$id" "$task_tmp")
  lsof_log="$fake/lsof.log"
  cat > "$fake/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
printf 'called\n' >> "$FM_LSOF_LOG"
SH
  chmod +x "$fake/fakebin/lsof"
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" FM_LSOF_LOG="$lsof_log" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown rejected a legacy tasktmp path"
  [ -f "$task_tmp/gotmp/build-artifact" ] || fail "teardown removed the unverifiable legacy tasktmp root"
  [ ! -e "$lsof_log" ] || fail "teardown scanned the shared legacy tasktmp root for live processes"
  [ ! -e "$fake/state/$id.meta" ] || fail "teardown retained task metadata for a legacy tasktmp path"
  rm -rf "$task_tmp"
  pass "fm-teardown preserves legacy task temp roots while retiring their tasks"
}

test_teardown_accepts_recorded_legacy_tag_when_missing() {
  local id=td-old-tag-missing-z7 fake task_tmp
  task_tmp=$(task_tmp_for_home "$TMP_ROOT/$id-old-home" "$id")
  fake=$(make_fake_root "$id" "$task_tmp")
  [ ! -e "$task_tmp" ] || fail "precondition: old-tag temp root should be absent"
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" \
    > "$fake/stdout" 2> "$fake/stderr" \
    || fail "teardown rejected a missing temp root recorded under an older home tag: $(cat "$fake/stderr")"
  [ ! -e "$fake/state/$id.meta" ] || fail "teardown retained metadata for a missing old-tag temp root"
  pass "fm-teardown accepts the task's recorded old home tag when its temp root is already absent"
}

test_teardown_removes_recorded_temp_root_after_home_move() {
  local id=td-moved-home-z8 fake task_tmp
  fake=$(make_fake_root "$id" __AUTO__)
  task_tmp=$(task_tmp_for_home "$fake" "$id")
  remember_task_tmp_parent "$task_tmp"
  (umask 077; mkdir -p "$task_tmp/gotmp")
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  mv "$fake" "$fake-moved"
  fake="$fake-moved"
  [ "$task_tmp" != "$(task_tmp_for_home "$fake" "$id")" ] \
    || fail "precondition: moving the home did not change its tag"
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" \
    > "$fake/stdout" 2> "$fake/stderr" \
    || fail "teardown rejected the recorded temp root after a home move: $(cat "$fake/stderr")"
  [ ! -e "$task_tmp" ] || fail "teardown left the old-tag temp root after a home move"
  [ ! -e "$fake/state/$id.meta" ] || fail "teardown retained metadata after a home move"
  pass "fm-teardown removes the exact recorded task temp root after the home path changes"
}

assert_recorded_tasktmp_refused() {  # <id> <tasktmp>
  local id=$1 task_tmp=$2 fake case_root
  case_root=$(mktemp -d "$TMP_ROOT/refused.XXXXXX")
  fake=$(TMP_ROOT="$case_root" make_fake_root "$id" "$task_tmp")
  cp "$fake/state/$id.meta" "$fake/meta-before"
  if PATH="$fake/fakebin:$PATH" FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" --force \
    > "$fake/stdout" 2> "$fake/stderr"; then
    fail "teardown accepted unsafe recorded task temp root $task_tmp"
  fi
  grep -q 'REFUSED: unsafe .*task temp root' "$fake/stderr" \
    || fail "teardown refused for the wrong reason: $(cat "$fake/stderr")"
  cmp -s "$fake/state/$id.meta" "$fake/meta-before" \
    || fail "teardown changed task metadata before refusing $task_tmp"
}

test_teardown_refuses_unsafe_recorded_temp_paths() {
  local id=td-unsafe-tag-z9 tag base task_tmp
  tag=$(task_tmp_for_home "$TMP_ROOT/old-home" "$id")
  base=${tag%/*}
  for task_tmp in "$base/other-task" "$base" /tmp / \
    "$base/../$id" "$base/nested/$id" \
    "/tmp/fm-2ndmate-another-home-12345678/$id" \
    "/tmp/fm-firstmate-invalid/$id" "$TMP_ROOT/fm-firstmate-12345678/$id"; do
    assert_recorded_tasktmp_refused "$id" "$task_tmp"
  done
  pass "fm-teardown refuses other task ids, foreign secondmate tags, malformed namespaces, parents, traversal, and paths outside /tmp even when recorded"
}

test_teardown_refuses_recorded_temp_symlinks_and_writable_roots() {
  local id=td-unsafe-link-z10 task_tmp base outside
  outside="$TMP_ROOT/temp-escape"
  mkdir -p "$outside"
  printf 'keep\n' > "$outside/sentinel"
  task_tmp=$(task_tmp_for_home "$TMP_ROOT/old-link-home" "$id")
  base=${task_tmp%/*}
  remember_task_tmp_parent "$task_tmp"
  (umask 077; mkdir "$base")
  ln -s "$outside" "$task_tmp"
  assert_recorded_tasktmp_refused "$id" "$task_tmp"
  [ -L "$task_tmp" ] && [ -f "$outside/sentinel" ] || fail "teardown changed the symlink escape"
  rm "$task_tmp"
  ln -s "$outside/missing" "$base/$id-dangling"
  assert_recorded_tasktmp_refused "$id-dangling" "$base/$id-dangling"
  rm "$base/$id-dangling"
  rmdir "$base"
  ln -s "$outside" "$base"
  assert_recorded_tasktmp_refused "$id" "$task_tmp"
  [ -L "$base" ] && [ -f "$outside/sentinel" ] || fail "teardown changed the namespace escape"
  rm "$base"
  (umask 077; mkdir -p "$task_tmp")
  chmod 777 "$base"
  assert_recorded_tasktmp_refused "$id" "$task_tmp"
  chmod 700 "$base"
  chmod 777 "$task_tmp"
  assert_recorded_tasktmp_refused "$id" "$task_tmp"
  chmod 700 "$task_tmp"
  rm -r "$task_tmp"
  pass "fm-teardown refuses recorded symlink escapes, dangling symlinks, and non-private old-tag temp roots"
}

test_tasktmp_path_is_home_scoped
test_teardown_removes_tasktmp_dir
test_teardown_uses_state_override_home_for_tasktmp
test_teardown_skips_gracefully_without_tasktmp
test_teardown_skips_gracefully_when_dir_missing
test_teardown_refuses_unexpected_tasktmp_dir
test_teardown_preserves_legacy_tasktmp_and_retires_task
test_teardown_accepts_recorded_legacy_tag_when_missing
test_teardown_removes_recorded_temp_root_after_home_move
test_teardown_refuses_unsafe_recorded_temp_paths
test_teardown_refuses_recorded_temp_symlinks_and_writable_roots
