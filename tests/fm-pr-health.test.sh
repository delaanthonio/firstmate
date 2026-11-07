#!/usr/bin/env bash
# PR health monitor behavior through its registered check and the watcher.
#
# Cases drive the registered check against a fake forge, with ownership from
# real task records, task copies and durable contributions.
# A barrier at the forge boundary proves reads fan out across owned PRs.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-health)
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
BASE_1=1111111111111111111111111111111111111111
BASE_2=2222222222222222222222222222222222222222
BASE_3=3333333333333333333333333333333333333333

new_home() { # name -> home with the monitor flag on
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/fakebin" "$home/forge" "$home/root/bin"
  printf '# Backlog\n\n## Queued\n' > "$home/data/backlog.md"
  : > "$home/config/pr-health-monitor"
  printf '#!/bin/sh\nexit 0\n' > "$home/root/bin/fm-guard.sh"
  printf '#!/bin/sh\nexit 1\n' > "$home/fakebin/tmux"
  printf '#!/bin/sh\nexit 0\n' > "$home/fakebin/no-mistakes"
  # REST serves the PR state and mergeability, GraphQL the base branch
  # commit, review requests, reviews and the head's check rollup; both render
  # from one model file per PR. Every read is logged.
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FORGE/calls.log"
printf '%s\t%s\n' "${GH_HOST:-github.com}" "$*" >> "$FORGE/hosts.log"
if [ -e "$FORGE/require-github" ] && [ "${GH_HOST:-github.com}" != github.com ]; then exit 1; fi
model() {
  local n=$1 attempt
  if [ -f "$FORGE/barrier-count" ]; then
    : > "$FORGE/arrived-$n"
    for attempt in $(seq 1 100); do
      [ "$(find "$FORGE" -name 'arrived-*' | wc -l)" -ge "$(cat "$FORGE/barrier-count")" ] && break
      sleep 0.02
    done
    [ "$(find "$FORGE" -name 'arrived-*' | wc -l)" -ge "$(cat "$FORGE/barrier-count")" ] || exit 1
  fi
  cat "$FORGE/pr-$n.json"
}
case "$1 $2" in
  'pr list') exec "$FORGE/../fakebin/branch-list" "$@" ;;
  'api graphql')
    case "$*" in
      *reviewThreads*) printf '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}]\n'; exit 0 ;;
    esac
    n=
    for arg in "$@"; do case "$arg" in number=*) n=${arg#number=} ;; esac; done
    model "$n" | jq '[{data:{repository:{pullRequest:{
      headRefOid:(.graphql_head // .head),isDraft:.draft,baseRef:{target:{oid:.base}},
      reviewRequests:{nodes:[range(.requests) | {requestedReviewer:{__typename:"User"}}]},
      latestReviews:{nodes:[range(.reviews) | {author:{__typename:"User",login:"reviewer"}}]},
      statusCheckRollup:(if (.checks | length) == 0 then null else {
        contexts:{pageInfo:{hasNextPage:false},nodes:[.checks[] | {__typename:"CheckRun",name,
          status:(if .conclusion == null then "IN_PROGRESS" else "COMPLETED" end),
          conclusion,startedAt:(.at // "2026-10-21T00:00:00Z"),isRequired:.required}]}} end)}}}}]
      | if (.[0].data.repository.pullRequest.statusCheckRollup.contexts.nodes | length) > 100 then
          .[0] as $page | $page.data.repository.pullRequest.statusCheckRollup.contexts.nodes as $nodes
          | [$page | .data.repository.pullRequest.statusCheckRollup.contexts.nodes = $nodes[:100]
                   | .data.repository.pullRequest.statusCheckRollup.contexts.pageInfo = {hasNextPage:true,endCursor:"page2"},
             ($page | .data.repository.pullRequest.statusCheckRollup.contexts.nodes = $nodes[100:])]
        else . end' ;;
  'pr view')
    case "$*" in
      *url,state,headRefName,headRepository,headRepositoryOwner*)
        n=${3##*/}
        if [ -f "$FORGE/head-$n.json" ]; then cat "$FORGE/head-$n.json"; else
          branch=$(git symbolic-ref --short HEAD)
          jq -n --arg n "$n" --arg branch "$branch" \
            '{url:("https://github.com/o/r/pull/"+$n),state:"OPEN",headRefName:$branch,
              headRepository:{name:"r"},headRepositoryOwner:{login:"o"}}'
        fi ;;
      *headRefOid,reviewDecision*) model "${3##*/}" | jq '{headRefOid:.head,reviewDecision:""}' ;;
      *) printf 'https://github.com/o/r/pull/%s\n' "$3" ;;
    esac ;;
  'api repos/o/r') printf '{"permissions":{"push":false}}\n' ;;
  'api repos/o/r/pulls/'*)
    rest=${2#repos/o/r/pulls/}
    case "$rest" in
      *[!0-9]*) printf '[[]]\n' ;;
      *) model "$rest" | jq '{state:(if .state == "open" then "open" else "closed" end),
           merged_at:(if .state == "merged" then "2026-10-21T00:00:00Z" else null end),
           user:{login:"author"},draft,mergeable,head:{sha:.head},
           base:{sha:"0000000000000000000000000000000000000000"},requested_reviewers:[]}' ;;
    esac ;;
  'api repos/o/r/issues/'*) printf '[[]]\n' ;;
  'api repos/o/r/commits/'*)
    case "$2" in *check-runs*) printf '[{"check_runs":[]}]\n' ;; *) printf '[[]]\n' ;; esac ;;
  *) printf 'unexpected gh fixture call: %s\n' "$*" >&2; exit 1 ;;
esac
SH
  cat > "$home/fakebin/branch-list" <<'SH'
#!/usr/bin/env bash
branch=
while [ "$#" -gt 0 ]; do [ "$1" = --head ] && branch=$2; shift; done
if [ -f "$FORGE/branch-barrier-count" ]; then
  : > "$FORGE/branch-arrived-$(printf '%s' "$branch" | tr '/' '_')"
  for attempt in $(seq 1 100); do
    [ "$(find "$FORGE" -name 'branch-arrived-*' | wc -l)" -ge "$(cat "$FORGE/branch-barrier-count")" ] && break
    sleep 0.02
  done
  [ "$(find "$FORGE" -name 'branch-arrived-*' | wc -l)" -ge "$(cat "$FORGE/branch-barrier-count")" ] || exit 1
fi
file="$FORGE/branch-$(printf '%s' "$branch" | tr '/' '_')"
if [ -f "$file.json" ]; then
  cat "$file.json"
elif [ -f "$file" ]; then
  jq -n --argjson number "$(cat "$file")" --arg branch "$branch" \
    '[{number:$number,headRefName:$branch,headRepository:{name:"r"},headRepositoryOwner:{login:"o"}}]'
else
  printf '[]\n'
fi
SH
  printf '#!/bin/sh\nexit 1\n' > "$home/fakebin/gh-axi"
  chmod +x "$home/fakebin/"* "$home/root/bin/fm-guard.sh"
  : > "$home/forge/calls.log"
  printf '%s\n' "$home"
}

with_home() {
  local home=$1; shift
  PATH="$home/fakebin:$PATH" FORGE="$home/forge" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home/root" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$@"
}

pr() { # home number head base mergeable(true|false|null) draft(true|false)
  jq -n --arg head "$3" --arg base "$4" --argjson mergeable "$5" --argjson draft "$6" \
    '{state:"open",head:$head,base:$base,mergeable:$mergeable,draft:$draft,requests:1,reviews:0,checks:[]}' \
    > "$1/forge/pr-$2.json"
}

set_pr() { # home number jq-update
  jq "$3" "$1/forge/pr-$2.json" > "$1/forge/update.json" || fail 'fixture update failed'
  mv "$1/forge/update.json" "$1/forge/pr-$2.json"
}

task() { # home id [meta lines...]
  local home=$1 id=$2; shift 2
  { printf 'kind=ship\n'; printf '%s\n' "$@"; } > "$home/state/$id.meta"
  chmod 600 "$home/state/$id.meta"
}

arm() {
  with_home "$1" "$ROOT/bin/fm-pr-health.sh" arm >/dev/null || fail 'could not arm the PR health monitor'
}

pass_once() { # home -> the registered check's output
  with_home "$1" bash "$1/state/pr-health.check.sh" || fail 'the PR health check failed'
}

expect_silent() { # home why
  local out
  out=$(pass_once "$1") || fail 'could not capture the PR health check'
  [ -z "$out" ] || fail "$2: $out"
}

expect_one() { # home pattern why
  local out
  out=$(pass_once "$1") || fail 'could not capture the PR health check'
  if [ "$(printf '%s\n' "$out" | grep -c .)" != 1 ] || ! printf '%s\n' "$out" | grep -E "$2" >/dev/null; then
    fail "$3: $out"
  fi
}

test_failed_check_is_not_accepted_as_silent() {
  local home assertion
  home=$(new_home failed-check)
  arm "$home"
  printf '#!/bin/sh\nexit 23\n' > "$home/state/pr-health.check.sh"
  for assertion in expect_silent expect_one; do
    if ( "$assertion" "$home" unexpected 'the check should fail' ) > "$home/stdout" 2> "$home/stderr"; then
      fail "$assertion accepted a failed check with empty stdout"
    fi
    assert_grep 'could not capture the PR health check' "$home/stderr" "$assertion did not propagate the check failure"
  done
  pass 'failed checks with empty stdout fail both output assertions'
}

test_reads_are_bound_to_github_com() {
  local home wt
  home=$(new_home host-routing)
  wt="$home/copy"
  git init -q -b feature-x "$wt"
  git -C "$wt" remote add origin git@github.com:o/r.git
  task "$home" recorded pr=https://github.com/o/r/pull/8
  task "$home" discovered "worktree=$wt"
  printf '8\n' > "$home/forge/branch-feature-x"
  pr "$home" 8 "$HEAD_A" "$BASE_1" false false
  : > "$home/forge/require-github"
  arm "$home"
  GH_HOST=enterprise.invalid expect_one "$home" 'pull/8 conflicts' 'github.com reads must ignore an ambient enterprise host'
  set_pr "$home" 8 '.head = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'
  GH_HOST=enterprise.invalid expect_one "$home" 'at latest commit bbbbbbb' 'cached PR reads must stay on github.com'
  assert_grep $'github.com\tapi repos/o/r/pulls/8' "$home/forge/hosts.log" 'REST was not routed to github.com'
  assert_grep $'github.com\tapi graphql ' "$home/forge/hosts.log" 'GraphQL was not routed to github.com'
  assert_grep $'github.com\tpr list ' "$home/forge/hosts.log" 'branch discovery was not routed to github.com'
  assert_grep $'github.com\tpr view ' "$home/forge/hosts.log" 'PR lookup was not routed to github.com'
  if grep '^enterprise.invalid[[:space:]]' "$home/forge/hosts.log" >/dev/null; then fail 'a forge read inherited the ambient enterprise host'; fi
  pass 'REST, GraphQL, fresh discovery, and cached PR reads are bound to github.com'
}

test_unknown_then_dirty_wakes_once() {
  local home
  home=$(new_home unknown-dirty)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" null false
  arm "$home"
  expect_silent "$home" 'UNKNOWN mergeability must not read as a conflict'
  set_pr "$home" 8 '.mergeable = false'
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/8 conflicts with its base at latest commit aaaaaaa .*ship1' \
    'UNKNOWN then DIRTY must wake once'
  pass 'UNKNOWN then DIRTY wakes once'
}

test_dirty_again_at_same_commits_is_silent() {
  local home
  home=$(new_home dirty-again)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" false false
  arm "$home"
  expect_one "$home" 'conflicts with its base' 'a first DIRTY read must wake'
  expect_silent "$home" 'DIRTY again at the same commits must not wake'
  set_pr "$home" 8 '.mergeable = null'
  expect_silent "$home" 'UNKNOWN after DIRTY must not clear or wake'
  set_pr "$home" 8 '.mergeable = false'
  expect_silent "$home" 'DIRTY after UNKNOWN at the same commits must not wake'
  pass 'DIRTY seen again at the same commits wakes nothing'
}

test_conflict_once_per_latest_commit() {
  local home
  home=$(new_home conflict-returns)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" false false
  arm "$home"
  expect_one "$home" 'conflicts with its base' 'the first conflict must wake'
  set_pr "$home" 8 ".mergeable = true | .base = \"$BASE_2\""
  expect_silent "$home" 'a cleared conflict must not wake'
  set_pr "$home" 8 ".mergeable = false | .base = \"$BASE_3\""
  expect_silent "$home" 'a returning conflict at the same latest commit must not repeat'
  set_pr "$home" 8 ".base = \"$BASE_1\""
  expect_silent "$home" 'a base move must not repeat a conflict at the same latest commit'
  set_pr "$home" 8 ".head = \"$HEAD_B\""
  expect_one "$home" 'conflicts with its base at latest commit bbbbbbb' 'a new latest commit must notify again'
  set_pr "$home" 8 ".head = \"$HEAD_A\""
  expect_silent "$home" 'returning to an already notified latest commit must not repeat'
  pass 'a conflict notifies once per latest commit despite recovery or base movement'
}

test_adopted_draft_red_required_check_after_pause_wakes_once() {
  local home wt
  home=$(new_home adopted-draft)
  wt="$home/copy"
  git init -q -b ART-9999-infer-tree-diameter "$wt"
  git -C "$wt" remote add origin git@github.com:o/r.git
  # The recorded branch does not match the adopted branch the PR uses.
  task "$home" slot9999 "worktree=$wt" branch=fm/artemis-slot-art-9999
  printf '5\n' > "$home/forge/branch-ART-9999-infer-tree-diameter"
  pr "$home" 5 "$HEAD_A" "$BASE_1" true true
  set_pr "$home" 5 '.checks = [{name:"CI Status",conclusion:null,required:true},
    {name:"Backend",conclusion:null,required:true},{name:"E2E Tests (independent)",conclusion:null,required:false}]'
  arm "$home"
  printf 'paused [at=1792500000]: Checks are still running on the draft.\n' > "$home/state/slot9999.status"
  expect_silent "$home" 'running checks on a draft must not wake'
  set_pr "$home" 5 '.checks[2].conclusion = "FAILURE" | .checks[1].conclusion = "FAILURE"'
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/5 has failing required checks at latest commit aaaaaaa: Backend \(task slot9999\)$' \
    'a failing required check on an adopted draft must wake once'
  expect_silent "$home" 'the same failing required check at the same commit must not wake again'
  # The worker reruns Backend, it passes, and the slow required check then fails at the same commit.
  set_pr "$home" 5 '.checks[1].conclusion = "SUCCESS" | .checks[0].conclusion = "FAILURE"'
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/5 has failing required checks at latest commit aaaaaaa: CI Status \(task slot9999\)$' \
    'a required check that newly fails at an already reported commit must wake once'
  set_pr "$home" 5 '.checks[1].conclusion = "FAILURE"'
  expect_silent "$home" 'a check already reported at this commit must not repeat when it fails again'
  pass 'each required check that fails on an adopted draft wakes once per latest commit'
}

test_reported_failure_does_not_hide_a_later_required_failure() {
  local home
  home=$(new_home optional-then-required)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 8 '.checks = [{name:"E2E Tests (independent)",conclusion:"FAILURE",required:false}]'
  arm "$home"
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/8 has failing checks at latest commit aaaaaaa: E2E Tests \(independent\) \(task ship1\)$' \
    'a reported failure must wake when no check is required'
  expect_silent "$home" 'the reported failure must not repeat at the same commit'
  set_pr "$home" 8 '.checks += [{name:"Backend",conclusion:"FAILURE",required:true}]'
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/8 has failing required checks at latest commit aaaaaaa: Backend \(task ship1\)$' \
    'a required check that appears and fails at the same commit must wake'
  expect_silent "$home" 'the reported required failure must not repeat'
  set_pr "$home" 8 '.checks += [{name:"optional-later",conclusion:"FAILURE",required:false}]'
  expect_silent "$home" 'a newly failing optional check must not wake once a required check has reported'
  pass 'a fallback notification does not hide a later required failure at the same commit'
}

test_replaced_cancelled_run_is_not_failing() {
  local home
  home=$(new_home rerun)
  task "$home" ship1 pr=https://github.com/o/r/pull/9
  pr "$home" 9 "$HEAD_A" "$BASE_1" true false
  # GitHub keeps the run a base move cancelled beside the rerun that passed.
  set_pr "$home" 9 '.checks = [{name:"CI Status",conclusion:"CANCELLED",required:true,at:"2026-10-21T01:00:00Z"},
    {name:"CI Status",conclusion:"SUCCESS",required:true,at:"2026-10-21T01:05:00Z"}]'
  arm "$home"
  expect_silent "$home" 'a cancelled run that a passing rerun replaced must not read as failing'
  set_pr "$home" 9 '.checks += [{name:"CI Status",conclusion:"FAILURE",required:true,at:"2026-10-21T01:10:00Z"}]'
  expect_one "$home" 'pull/9 has failing required checks at latest commit aaaaaaa: CI Status' \
    'a newer failing run of the same check must wake'
  pass 'each check is judged by its newest run'
}

test_latest_commit_moving_between_reads_waits() {
  local home
  home=$(new_home moving-head)
  task "$home" ship1 pr=https://github.com/o/r/pull/7
  pr "$home" 7 "$HEAD_A" "$BASE_1" false false
  set_pr "$home" 7 ".graphql_head = \"$HEAD_B\""
  arm "$home"
  expect_silent "$home" 'reads that disagree on the latest commit must not wake'
  set_pr "$home" 7 'del(.graphql_head)'
  expect_one "$home" 'pull/7 conflicts with its base at latest commit aaaaaaa' 'reads that agree again must wake'
  pass 'a latest commit that moves between the two reads waits for the next pass'
}

test_other_homes_red_check_is_silent() {
  local home other out
  home=$(new_home this-home)
  other=$(new_home other-home)
  task "$other" theirs pr=https://github.com/o/r/pull/20
  pr "$other" 20 "$HEAD_A" "$BASE_1" true false
  set_pr "$other" 20 '.checks = [{name:"CI Status",conclusion:"FAILURE",required:true}]'
  cp "$other/forge/pr-20.json" "$home/forge/pr-20.json"
  task "$home" mine pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" true false
  # This home's worker mentions the other home's PR in a status line.
  printf 'working [at=1792500000]: Reviewed https://github.com/o/r/pull/20 for a teammate.\n' > "$home/state/mine.status"
  # A secondmate's copy sits on a branch whose PR belongs to the secondmate's own home.
  git init -q -b mate-branch "$home/mate-copy"
  git -C "$home/mate-copy" remote add origin git@github.com:o/r.git
  printf 'kind=secondmate\nworktree=%s\n' "$home/mate-copy" > "$home/state/mate.meta"
  printf '20\n' > "$home/forge/branch-mate-branch"
  arm "$home"
  arm "$other"
  out=$(pass_once "$other") || fail 'could not capture the PR health check'
  printf '%s\n' "$out" | grep -F 'https://github.com/o/r/pull/20 has failing required checks' >/dev/null \
    || fail "the owning home must wake for its own red PR: $out"
  expect_silent "$home" "another home's red PR must wake nothing in this home"
  if grep -E 'pulls/20$|number=20( |$)|--head mate-branch' "$home/forge/calls.log" >/dev/null; then
    fail "this home read another home's PR: $(cat "$home/forge/calls.log")"
  fi
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" owned) || fail 'owned PRs could not be listed'
  printf '%s\n' "$out" | jq -e 'any(.[]; .url == "https://github.com/o/r/pull/20") | not' >/dev/null \
    || fail "a PR named only in a status line became owned: $out"
  pass "a red check on another home's PR wakes nothing in this home"
}

test_enrolled_before_ready_and_after_cleanup_still_wake() {
  local home wt
  home=$(new_home enrolled-early)
  wt="$home/copy"
  git init -q -b feature-12 "$wt"
  git -C "$wt" remote add origin git@github.com:o/r.git
  # The task opened its PR but has recorded no pr= yet.
  task "$home" early "worktree=$wt"
  printf '12\n' > "$home/forge/branch-feature-12"
  pr "$home" 12 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 12 '.checks = [{name:"CI Status",conclusion:null,required:true}]'
  arm "$home"
  expect_silent "$home" 'running checks must not wake'
  set_pr "$home" 12 '.checks[0].conclusion = "FAILURE"'
  expect_one "$home" 'pull/12 has failing required checks' 'a PR enrolled before its ready report must wake'
  # Worker cleanup removes the task record and its copy.
  rm -f "$home/state/early.meta"
  rm -rf "$wt"
  set_pr "$home" 12 ".head = \"$HEAD_B\" | .mergeable = false | .checks[0].conclusion = null"
  expect_one "$home" 'pull/12 conflicts with its base at latest commit bbbbbbb' 'a PR kept after cleanup must wake'
  pass 'a PR enrolled before any ready report, and one kept after cleanup, both still wake'
}

test_open_pr_replacing_a_closed_one_on_the_same_branch_is_discovered() {
  local home wt
  home=$(new_home replaced-pr)
  wt="$home/copy"
  git init -q -b feature-12 "$wt"
  git -C "$wt" remote add origin git@github.com:o/r.git
  task "$home" early "worktree=$wt"
  printf '12\n' > "$home/forge/branch-feature-12"
  pr "$home" 12 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 12 '.checks = [{name:"CI Status",conclusion:null,required:true}]'
  arm "$home"
  expect_silent "$home" 'running checks must not wake'
  # Still before any ready report, the worker closes PR 12 and opens PR 13 from the unchanged branch.
  set_pr "$home" 12 '.state = "closed"'
  printf '13\n' > "$home/forge/branch-feature-12"
  pr "$home" 13 "$HEAD_B" "$BASE_1" true false
  set_pr "$home" 13 '.checks = [{name:"CI Status",conclusion:"FAILURE",required:true}]'
  expect_silent "$home" 'closing the cached PR must not wake'
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/13 has failing required checks at latest commit bbbbbbb: CI Status \(task early\)$' \
    'the open PR on the unchanged branch must replace the closed one'
  expect_silent "$home" 'the replacement PR must dedupe like any other'
  pass 'an open PR that replaces a closed one on the same task branch is discovered'
}

test_green_without_reviewer_is_silent() {
  local home
  home=$(new_home no-reviewer)
  task "$home" hotfix pr=https://github.com/o/r/pull/40
  pr "$home" 40 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 40 '.requests = 0 | .checks = [{name:"CI Status",conclusion:null,required:true}]'
  arm "$home"
  expect_silent "$home" 'a PR whose required check is still running is not green yet'
  set_pr "$home" 40 '.checks[0].conclusion = "SUCCESS"'
  expect_silent "$home" 'a green PR without a reviewer is outside the notification scope'
  expect_silent "$home" 'the same green PR must not wake twice at one latest commit'
  set_pr "$home" 40 ".base = \"$BASE_2\""
  expect_silent "$home" 'a base move alone must not repeat the missing-reviewer wake'
  set_pr "$home" 40 ".head = \"$HEAD_B\""
  expect_silent "$home" 'a new green latest commit without a reviewer must stay silent'
  set_pr "$home" 40 ".head = \"$HEAD_A\" | .base = \"$BASE_3\" | .requests = 1"
  expect_silent "$home" 'a PR with a requested reviewer must not wake'
  set_pr "$home" 40 '.requests = 0 | .reviews = 1'
  expect_silent "$home" 'a PR a reviewer already reviewed must not wake'
  set_pr "$home" 40 '.reviews = 0 | .draft = true'
  expect_silent "$home" 'a green draft must not ask for a reviewer'
  pass 'a green PR without a reviewer never notifies'
}

test_base_without_required_checks_counts_any_failing_check() {
  local home
  home=$(new_home no-required)
  task "$home" a pr=https://github.com/o/r/pull/30
  task "$home" b pr=https://github.com/o/r/pull/31
  pr "$home" 30 "$HEAD_A" "$BASE_1" true false
  pr "$home" 31 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 30 '.checks = [{name:"lint",conclusion:"SUCCESS",required:false},{name:"test",conclusion:"FAILURE",required:false}]'
  set_pr "$home" 31 '.checks = [{name:"CI Status",conclusion:"SUCCESS",required:true},{name:"test",conclusion:"FAILURE",required:false}]'
  arm "$home"
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/30 has failing checks at latest commit aaaaaaa: test \(task a\)$' \
    'only the base with no required checks must notify for its reported failure'
  [ "$(grep -c 'pulls/3[01]$' "$home/forge/calls.log")" = 2 ] || fail "both owned PRs must still be read: $(cat "$home/forge/calls.log")"
  expect_silent "$home" 'the fallback must retain once-per-check deduplication'
  pass 'a base with no required checks counts a failing reported check'
}

test_retired_contribution_is_not_reclaimed_from_the_cached_branch() {
  local home wt before
  home=$(new_home retired-cached)
  wt="$home/copy"
  git init -q -b feature-12 "$wt"
  git -C "$wt" remote add origin git@github.com:o/r.git
  task "$home" early "worktree=$wt"
  printf '12\n' > "$home/forge/branch-feature-12"
  pr "$home" 12 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 12 '.checks = [{name:"CI Status",conclusion:null,required:true}]'
  arm "$home"
  expect_silent "$home" 'running checks must not wake'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" retire early https://github.com/o/r/pull/12 captain 'handed to another home' >/dev/null \
    || fail 'could not retire the discovered contribution'
  set_pr "$home" 12 '.checks[0].conclusion = "FAILURE" | .mergeable = false'
  before=$(grep -c 'pulls/12$' "$home/forge/calls.log")
  expect_silent "$home" 'a retired PR must not wake while its branch is still cached'
  expect_silent "$home" 'a retired PR must stay silent on later passes'
  [ "$(grep -c 'pulls/12$' "$home/forge/calls.log")" = "$before" ] || fail "a retired PR was read again: $(cat "$home/forge/calls.log")"
  pass 'a retired contribution is not reclaimed through the cached branch lookup'
}

test_retired_contribution_is_not_reclaimed_by_a_fresh_branch_lookup() {
  local home wt out
  home=$(new_home retired-fresh)
  wt="$home/copy"
  git init -q -b feature-12 "$wt"
  git -C "$wt" remote add origin git@github.com:o/r.git
  task "$home" early "worktree=$wt"
  printf '12\n' > "$home/forge/branch-feature-12"
  pr "$home" 12 "$HEAD_A" "$BASE_1" false false
  set_pr "$home" 12 '.checks = [{name:"CI Status",conclusion:"FAILURE",required:true}]'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" enroll early https://github.com/o/r/pull/12 >/dev/null || fail 'could not enroll the PR'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" retire early https://github.com/o/r/pull/12 captain 'handed to another home' >/dev/null \
    || fail 'could not retire the contribution'
  arm "$home"
  expect_silent "$home" 'a retired PR found afresh on the task branch must not wake'
  if grep -E 'pulls/12$|number=12( |$)' "$home/forge/calls.log" >/dev/null; then
    fail "a retired PR was read: $(cat "$home/forge/calls.log")"
  fi
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" owned) || fail 'owned PRs could not be listed'
  printf '%s\n' "$out" | jq -e 'any(.[]; .url == "https://github.com/o/r/pull/12") | not' >/dev/null \
    || fail "a retired PR became owned again: $out"
  pass 'a retired contribution is not reclaimed by a fresh branch lookup'
}

test_unreadable_contribution_record_pauses_the_monitor_once() {
  local home before
  home=$(new_home unreadable-record)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" false false
  arm "$home"
  expect_one "$home" 'conflicts with its base' 'the first conflict must wake'
  rm -f "$home/state/ship1.meta"
  expect_silent "$home" 'the durable record must keep the PR owned after cleanup'
  cp "$home/data/ship1/contributions.json" "$home/contributions.saved"
  printf 'not a record\n' > "$home/data/ship1/contributions.json"
  before=$(grep -c 'pulls/8$' "$home/forge/calls.log")
  expect_one "$home" '^pr-health: owned PRs could not be read: ' 'an unreadable durable record must be reported once'
  expect_silent "$home" 'the same unreadable record must not be reported again'
  [ "$(grep -c 'pulls/8$' "$home/forge/calls.log")" = "$before" ] || fail 'a PR was read while ownership was unverified'
  mv "$home/contributions.saved" "$home/data/ship1/contributions.json"
  expect_silent "$home" 'a conflict already reported must not repeat once the record is readable again'
  set_pr "$home" 8 ".head = \"$HEAD_B\""
  expect_one "$home" 'conflicts with its base at latest commit bbbbbbb' 'the PR must be watched again once the record is readable'
  pass 'an unreadable durable record pauses the monitor once and keeps its fingerprints'
}

test_nothing_prints_while_nothing_changed() {
  local home n
  home=$(new_home quiet)
  task "$home" a pr=https://github.com/o/r/pull/50
  task "$home" b pr=https://github.com/o/r/pull/51
  pr "$home" 50 "$HEAD_A" "$BASE_1" null false
  pr "$home" 51 "$HEAD_A" "$BASE_1" true true
  set_pr "$home" 50 '.checks = [{name:"CI Status",conclusion:null,required:true}]'
  set_pr "$home" 51 '.checks = [{name:"CI Status",conclusion:"SUCCESS",required:true}]'
  arm "$home"
  for n in 1 2 3; do
    expect_silent "$home" "pass $n printed with nothing actionable"
  done
  [ -s "$home/forge/calls.log" ] || fail 'the quiet passes never read the forge'
  pass 'nothing prints while nothing changed'
}

test_merged_pr_is_not_read_again() {
  local home before
  home=$(new_home merged)
  task "$home" done1 pr=https://github.com/o/r/pull/60
  pr "$home" 60 "$HEAD_A" "$BASE_1" false false
  set_pr "$home" 60 '.state = "merged"'
  arm "$home"
  expect_silent "$home" 'a merged PR must not wake'
  before=$(grep -c 'pulls/60$' "$home/forge/calls.log")
  expect_silent "$home" 'a merged PR must stay silent'
  [ "$(grep -c 'pulls/60$' "$home/forge/calls.log")" = "$before" ] || fail 'a merged PR was read again'
  pass 'a merged PR leaves the monitor'
}

test_absent_flag_changes_nothing() {
  local home out before
  home=$(new_home flag-off)
  rm -f "$home/config/pr-health-monitor"
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" false false
  before=$(ls -A "$home/state" "$home/data")
  out=$(with_home "$home" "$ROOT/bin/fm-pr-health.sh" poll 2>&1) || fail "poll failed with the flag absent: $out"
  [ -z "$out" ] || fail "poll printed with the flag absent: $out"
  if with_home "$home" "$ROOT/bin/fm-pr-health.sh" arm >/dev/null 2>&1; then
    fail 'arm succeeded with the flag absent'
  fi
  [ "$(ls -A "$home/state" "$home/data")" = "$before" ] \
    || fail "the flag-off monitor wrote records: $(ls -A "$home/state" "$home/data")"
  [ ! -s "$home/forge/calls.log" ] || fail "the flag-off monitor read the forge: $(cat "$home/forge/calls.log")"
  pass 'an absent flag leaves the home untouched'
}

test_watcher_surfaces_one_wake() {
  local home rc rows
  home=$(new_home watcher)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" false false
  arm "$home"
  [ -f "$home/state/contributions.check.sh" ] || fail 'arm did not arm the contribution observer for enrolled PRs'
  rc=0
  with_home "$home" env FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 15 > "$home/watcher.out" 2> "$home/watcher.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "the watcher did not surface the conflict: $(cat "$home/watcher.err")"
  rows=$(awk -F '\t' -v key="$home/state/pr-health.check.sh" '$3 == "check" && $4 == key && $5 ~ /pull\/8 conflicts with its base/ { n++ } END { print n + 0 }' \
    "$home/state/.wake-queue")
  [ "$rows" = 1 ] || fail "one conflict queued $rows wakes: $(cat "$home/state/.wake-queue")"
  rc=0
  with_home "$home" env FM_WATCH_HANDLING_SUCCESSOR=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 3 > "$home/watcher-repeat.out" 2> "$home/watcher-repeat.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "an unchanged conflict woke the watcher again: $(cat "$home/watcher-repeat.out")"
  pass 'the watcher turns one conflict into one durable wake'
}

test_failure_once_per_latest_commit_after_cleanup() {
  local home
  home=$(new_home durable-dedupe)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 8 '.checks = [{name:"test",conclusion:"FAILURE",required:true}]'
  arm "$home"
  expect_one "$home" 'has failing required checks' 'the first failure must notify'
  rm -f "$home/state/ship1.meta" "$home/state/ship1.status"
  expect_silent "$home" 'worker cleanup must not erase dedupe'
  set_pr "$home" 8 '.checks[0].conclusion = "SUCCESS"'
  expect_silent "$home" 'recovery must not notify'
  set_pr "$home" 8 ".checks[0].conclusion = \"FAILURE\" | .base = \"$BASE_2\""
  expect_silent "$home" 'a failure returning at the same latest commit must not repeat'
  set_pr "$home" 8 ".head = \"$HEAD_B\""
  expect_one "$home" 'has failing required checks at latest commit bbbbbbb' 'a later latest commit must notify'
  pass 'check notifications survive cleanup and repeat only at a new latest commit'
}

test_unsupported_provider_has_no_github_reads() {
  local home
  home=$(new_home unsupported)
  git init -q -b feature "$home/copy"
  git -C "$home/copy" remote add origin git@gitlab.com:o/r.git
  task "$home" ship1 "worktree=$home/copy" pr=https://gitlab.com/o/r/-/merge_requests/8
  arm "$home"
  expect_silent "$home" 'an unsupported provider must not notify'
  [ ! -s "$home/forge/calls.log" ] || fail 'an unsupported provider triggered a GitHub read'
  pass 'GitLab ownership and branch discovery make no GitHub reads'
}

test_branch_discovery_checks_exact_publishing_head() {
  local scenario home wt out records expected
  for scenario in exact foreign-owner foreign-repo wrong-branch ambiguous mixed full push-url branch-push; do
    home=$(new_home "identity-$scenario")
    wt="$home/copy"
    git init -q -b feature-x "$wt"
    git -C "$wt" remote add origin git@github.com:o/r.git
    git -C "$wt" remote add publication git@github.com:mine/source.git
    case "$scenario" in
      push-url) git -C "$wt" remote set-url --push origin https://github.com/mine/source.git ;;
      branch-push) git -C "$wt" config branch.feature-x.pushRemote publication ;;
      *) git -C "$wt" config remote.pushDefault publication ;;
    esac
    task "$home" early "worktree=$wt"
    records='[{"number":12,"headRefName":"feature-x","headRepository":{"name":"source"},"headRepositoryOwner":{"login":"mine"}}]'
    expected=yes
    case "$scenario" in
      foreign-owner) records=$(printf '%s' "$records" | jq '.[0].headRepositoryOwner.login="someone-else"'); expected=no ;;
      foreign-repo) records=$(printf '%s' "$records" | jq '.[0].headRepository.name="another-repo"'); expected=no ;;
      wrong-branch) records=$(printf '%s' "$records" | jq '.[0].headRefName="feature-xy"'); expected=no ;;
      ambiguous) records=$(printf '%s' "$records" | jq '. + [.[0] | .number=13]'); expected=no ;;
      mixed) records=$(printf '%s' "$records" | jq '[.[0] | .number=11 | .headRepositoryOwner.login="foreign"] + .') ;;
      full) records=$(printf '%s' "$records" | jq '[range(100) as $n | .[0] | .number=($n+1)]'); expected=no ;;
    esac
    printf '%s\n' "$records" > "$home/forge/branch-feature-x.json"
    pr "$home" 12 "$HEAD_A" "$BASE_1" false false
    arm "$home"
    out=$(pass_once "$home") || fail 'could not capture the PR health check'
    if [ "$expected" = yes ]; then
      assert_contains "$out" 'https://github.com/o/r/pull/12 conflicts' "the exact publishing head was not enrolled ($scenario)"
      jq -e '.branches.early.url == "https://github.com/o/r/pull/12"' "$home/state/pr-health.json" >/dev/null \
        || fail "the validated PR was not cached ($scenario)"
    else
      [ -z "$out" ] || fail "foreign or ambiguous discovery notified ($scenario): $out"
      jq -e '.branches.early == null and (.prs | length) == 0' "$home/state/pr-health.json" >/dev/null \
        || fail "foreign or ambiguous discovery was cached ($scenario)"
      assert_absent "$home/data/early/contributions.json" "foreign or ambiguous discovery was enrolled ($scenario)"
    fi
    if grep -q 'pulls/11$' "$home/forge/calls.log"; then fail "a foreign PR was polled ($scenario)"; fi
  done
  pass 'branch discovery validates the publishing repository and exact branch and rejects ambiguous heads'
}

test_cached_branch_revalidates_publishing_identity() {
  local scenario home wt record out
  for scenario in exact foreign-owner foreign-repo wrong-branch closed wrong-url; do
    home=$(new_home "cached-identity-$scenario")
    wt="$home/copy"
    git init -q -b feature-x "$wt"
    git -C "$wt" remote add origin git@github.com:mine/source.git
    task "$home" early "worktree=$wt"
    pr "$home" 12 "$HEAD_A" "$BASE_1" false false
    printf '%s\n' '{"schema":"fm-pr-health.v1","prs":{},"branches":{"early":{"branch":"feature-x","url":"https://github.com/o/r/pull/12"}}}' > "$home/state/pr-health.json"
    record='{"url":"https://github.com/o/r/pull/12","state":"OPEN","headRefName":"feature-x","headRepository":{"name":"source"},"headRepositoryOwner":{"login":"mine"}}'
    case "$scenario" in
      foreign-owner) record=$(printf '%s' "$record" | jq '.headRepositoryOwner.login="foreign"') ;;
      foreign-repo) record=$(printf '%s' "$record" | jq '.headRepository.name="another-repo"') ;;
      wrong-branch) record=$(printf '%s' "$record" | jq '.headRefName="other-branch"') ;;
      closed) record=$(printf '%s' "$record" | jq '.state="CLOSED"') ;;
      wrong-url) record=$(printf '%s' "$record" | jq '.url="https://github.com/o/r/pull/13"') ;;
    esac
    printf '%s\n' "$record" > "$home/forge/head-12.json"
    arm "$home"
    out=$(pass_once "$home") || fail 'could not capture the PR health check'
    if [ "$scenario" = exact ]; then
      assert_contains "$out" 'pull/12 conflicts' 'a validated cached head was not enrolled'
    else
      [ -z "$out" ] || fail "a mismatched cached head notified ($scenario): $out"
      assert_absent "$home/data/early/contributions.json" "a mismatched cached head was enrolled ($scenario)"
      if grep -q 'pulls/12$' "$home/forge/calls.log"; then fail "a mismatched cached head was polled ($scenario)"; fi
    fi
  done
  pass 'cached branch ownership is validated before enrollment or polling'
}

test_checks_on_later_pages() {
  local home
  home=$(new_home paged)
  task "$home" ship1 pr=https://github.com/o/r/pull/8
  pr "$home" 8 "$HEAD_A" "$BASE_1" true false
  set_pr "$home" 8 '.checks = ([range(100) | {name:("optional-" + tostring),conclusion:"FAILURE",required:false}]
    + [{name:"required-later",conclusion:"SUCCESS",required:true}])'
  arm "$home"
  expect_silent "$home" 'optional failures must not notify while the required check on a later page passes'
  set_pr "$home" 8 '.checks[100].conclusion = "FAILURE"'
  expect_one "$home" 'has failing required checks.*required-later' 'a required failure after page one must notify'
  pass 'all check pages contribute to required-check classification'
}

test_all_owned_pr_reads_start_in_one_wave() {
  local home n out
  home=$(new_home concurrent)
  for n in $(seq 1 8); do
    if [ "$n" -le 4 ]; then
      task "$home" "ship$n" "pr=https://github.com/o/r/pull/$n"
    else
      git init -q -b "feature$n" "$home/copy$n"
      git -C "$home/copy$n" remote add origin git@github.com:o/r.git
      task "$home" "ship$n" "worktree=$home/copy$n"
      printf '%s\n' "$n" > "$home/forge/branch-feature$n"
    fi
    pr "$home" "$n" "$HEAD_A" "$BASE_1" false false
  done
  printf '4\n' > "$home/forge/branch-barrier-count"
  printf '8\n' > "$home/forge/barrier-count"
  arm "$home"
  out=$(pass_once "$home") || fail 'could not capture the PR health check'
  [ "$(printf '%s\n' "$out" | grep -c 'conflicts with its base')" = 8 ] \
    || fail "every owned PR must start before a slow read completes: $out"
  pass 'all owned PR reads start in one wave without rotating a backlog'
}

test_final_contributions_are_not_enrolled_again() {
  local home n copy
  home=$(new_home final-enroll)
  for n in 1 2 3; do
    task "$home" "done$n" "pr=https://github.com/o/r/pull/$n"
    pr "$home" "$n" "$HEAD_A" "$BASE_1" false false
    set_pr "$home" "$n" '.state = "merged"'
  done
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll || fail "could not make the PRs final"
  copy="$home/bincopy"
  cp -R "$ROOT/bin" "$copy"
  mv "$copy/fm-contributions.sh" "$copy/fm-contributions.real.sh"
  cat > "$copy/fm-contributions.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FORGE/contributions.log"
exec "$(dirname "${BASH_SOURCE[0]}")/fm-contributions.real.sh" "$@"
SH
  chmod +x "$copy/fm-contributions.sh"
  with_home "$home" "$copy/fm-pr-health.sh" arm >/dev/null || fail 'could not arm the PR health monitor'
  pass_once "$home" >/dev/null
  pass_once "$home" >/dev/null
  ! grep -q '^enroll' "$home/forge/contributions.log" 2>/dev/null \
    || fail "final PRs were enrolled again: $(grep '^enroll' "$home/forge/contributions.log")"
  pass 'final contributions are not enrolled on a poll'
}

merge_landed_rows() { # home task url -> matching durable wake rows
  [ -f "$1/state/.wake-queue" ] || { printf '0\n'; return 0; }
  awk -F '\t' -v key="merged-$2-$3" '$3 == "check" && $4 == key { n++ } END { print n + 0 }' "$1/state/.wake-queue" 2>/dev/null
}

test_external_merge_wakes_through_the_canonical_outcome() {
  local home
  home=$(new_home external-merge)
  # No per-task merge poll exists: the captain merged before any ready report.
  task "$home" early pr=https://github.com/o/r/pull/12
  pr "$home" 12 "$HEAD_A" "$BASE_1" false false
  set_pr "$home" 12 '.state = "merged"'
  arm "$home"
  expect_silent "$home" 'a merge reported by the outcome wake must not print a second note'
  [ "$(merge_landed_rows "$home" early https://github.com/o/r/pull/12)" = 1 ] \
    || fail "the canonical merge outcome must queue exactly one wake: $(cat "$home/state/.wake-queue" 2>/dev/null)"
  grep -q 'merge landed: early https://github.com/o/r/pull/12 external$' "$home/state/.wake-queue" \
    || fail "the outcome must name the task and the external label: $(cat "$home/state/.wake-queue" 2>/dev/null)"
  [ -f "$home/state/early.pr-poll-merge-notified" ] || fail 'the outcome was not deduplicated for later passes'
  expect_silent "$home" 'a second pass must not repeat the outcome'
  [ "$(merge_landed_rows "$home" early https://github.com/o/r/pull/12)" = 1 ] \
    || fail 'a second pass queued the outcome again'
  pass 'a merge detected without a per-task poll queues the canonical cleanup wake once'
}

test_external_merge_consumes_a_matching_merge_word_record() {
  local home
  home=$(new_home merge-word)
  task "$home" ready1 pr=https://github.com/o/r/pull/60
  pr "$home" 60 "$HEAD_A" "$BASE_1" false false
  set_pr "$home" 60 '.state = "merged"'
  { printf '%s\n' fm-merge-authority-v1 github github.com o/r 60 attended; } > "$home/state/ready1.merge-authority"
  chmod 600 "$home/state/ready1.merge-authority"
  # A record for another PR must never be consumed by this merge.
  { printf '%s\n' fm-merge-authority-v1 github github.com o/r 61 attended; } > "$home/state/other.merge-authority"
  chmod 600 "$home/state/other.merge-authority"
  arm "$home"
  expect_silent "$home" 'the outcome wake carries the note'
  [ ! -e "$home/state/ready1.merge-authority" ] || fail 'a matching merge-word record survived the detection'
  [ -f "$home/state/other.merge-authority" ] || fail 'a merge-word record for another PR was consumed'
  grep -Eq 'merge landed: ready1 https://github.com/o/r/pull/60$' "$home/state/.wake-queue" \
    || fail "the outcome must keep the recorded authority (attended stays untagged): $(cat "$home/state/.wake-queue" 2>/dev/null)"
  pass 'the pass that detects an external merge retires only the matching merge-word record'
}

test_unresolved_merge_marker_defers_to_reconciliation() {
  local home
  home=$(new_home unresolved)
  task "$home" stack1 pr=https://github.com/o/r/pull/60
  pr "$home" 60 "$HEAD_A" "$BASE_1" false false
  set_pr "$home" 60 '.state = "merged"'
  { printf '%s\n' accepted-uncertain github github.com o/r 60; } > "$home/state/stack1.merge-unresolved"
  chmod 600 "$home/state/stack1.merge-unresolved"
  arm "$home"
  expect_silent "$home" 'an unresolved marker must stay silent here'
  [ "$(merge_landed_rows "$home" stack1 https://github.com/o/r/pull/60)" = 0 ] \
    || fail 'an uncertain merge was published as landed'
  [ -f "$home/state/stack1.merge-unresolved" ] || fail 'the unresolved marker was consumed by the health pass'
  pass 'a matching unresolved-merge marker leaves the outcome to firstmate reconciliation'
}

test_closed_ready_pr_wakes_once() {
  local home
  home=$(new_home closed-ready)
  task "$home" ready1 pr=https://github.com/o/r/pull/60
  pr "$home" 60 "$HEAD_A" "$BASE_1" true false
  arm "$home"
  expect_silent "$home" 'the open PR is quiet'
  set_pr "$home" 60 '.state = "closed"'
  expect_one "$home" '^pr-health: https://github.com/o/r/pull/60 was closed without merging \(task ready1\)$' \
    'a ready PR closed elsewhere must wake once'
  [ "$(merge_landed_rows "$home" ready1 https://github.com/o/r/pull/60)" = 0 ] \
    || fail 'a closed PR was recorded as a landed merge'
  expect_silent "$home" 'a closed PR is final and must not wake again'
  pass 'a ready PR closed without merging wakes once and then goes final'
}

failures=0
for test_name in test_failed_check_is_not_accepted_as_silent test_reads_are_bound_to_github_com \
  test_unknown_then_dirty_wakes_once test_dirty_again_at_same_commits_is_silent \
  test_conflict_once_per_latest_commit test_adopted_draft_red_required_check_after_pause_wakes_once \
  test_reported_failure_does_not_hide_a_later_required_failure \
  test_replaced_cancelled_run_is_not_failing test_latest_commit_moving_between_reads_waits \
  test_other_homes_red_check_is_silent test_enrolled_before_ready_and_after_cleanup_still_wake \
  test_open_pr_replacing_a_closed_one_on_the_same_branch_is_discovered \
  test_green_without_reviewer_is_silent test_base_without_required_checks_counts_any_failing_check \
  test_retired_contribution_is_not_reclaimed_from_the_cached_branch \
  test_retired_contribution_is_not_reclaimed_by_a_fresh_branch_lookup \
  test_unreadable_contribution_record_pauses_the_monitor_once \
  test_nothing_prints_while_nothing_changed test_merged_pr_is_not_read_again test_absent_flag_changes_nothing \
  test_watcher_surfaces_one_wake test_failure_once_per_latest_commit_after_cleanup \
  test_all_owned_pr_reads_start_in_one_wave test_checks_on_later_pages \
  test_unsupported_provider_has_no_github_reads test_final_contributions_are_not_enrolled_again \
  test_branch_discovery_checks_exact_publishing_head test_cached_branch_revalidates_publishing_identity \
  test_external_merge_wakes_through_the_canonical_outcome \
  test_external_merge_consumes_a_matching_merge_word_record \
  test_unresolved_merge_marker_defers_to_reconciliation \
  test_closed_ready_pr_wakes_once; do
  ( "$test_name" ) || failures=$((failures + 1))
done
[ "$failures" -eq 0 ] || fail "$failures PR health regressions"
