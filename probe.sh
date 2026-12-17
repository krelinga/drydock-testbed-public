#!/usr/bin/env bash
# Does a repository's interaction limit refuse Drydock's App bot, or
# github-actions[bot]? See README.md. Run inside a Drydock workspace of this
# repository, from the clone, as the workspace's user: ./probe.sh
#
#   ./probe.sh              the whole probe (baseline, pause, limited, cleanup)
#   ./probe.sh cleanup ID   close and delete what an interrupted run left
set -uo pipefail

repo=krelinga/drydock-testbed-public
mark=PROBE

die() { echo "probe: $*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }

declare -A result     # "<actor> <action> <phase>" -> "allowed|refused: text"
created_issues=()
created_prs=()

# attempt NAME PHASE CMD... runs CMD as the App bot and records the outcome.
attempt() {
  local name=$1 phase=$2 out
  shift 2
  if out=$("$@" 2>&1); then
    result["bot $name $phase"]="allowed"
    printf '    %-14s allowed  %s\n' "$name" "$(printf '%s' "$out" | tail -n 1)"
    REPLY=$out
    return 0
  fi
  out=$(printf '%s' "$out" | grep -v '^\s*$' | tail -n 4 | tr '\n' ' ')
  result["bot $name $phase"]="refused: $out"
  printf '    %-14s REFUSED  %s\n' "$name" "$out"
  REPLY=
  return 1
}

limit_state() {
  # The bot's token is not meant to read this (the broker asks for no
  # administration permission); say so rather than guess.
  local out
  if out=$(gh api "repos/$repo/interaction-limits" 2>&1); then
    echo "    the bot can read the limit: ${out:-{\}}"
  else
    echo "    the bot cannot read the limit ($(printf '%s' "$out" | tail -n 1)); Claude checks it instead"
  fi
}

# bot_phase PHASE [ISSUE PR] runs every action as the App bot. With no
# ISSUE/PR (the baseline) it comments on what it just created; the limited
# phase comments on the baseline's issue and PR.
bot_phase() {
  local phase=$1 issue=${2:-} pr=${3:-} n
  # Under drydock/: the Feature's pre-push hook refuses any other branch.
  local branch="drydock/probe-$nonce-$phase"
  say "App bot, $phase"

  if attempt issue.create "$phase" gh api "repos/$repo/issues" \
      -f title="[probe $nonce] $phase: issue by the App bot" \
      -f body="Opened by the interaction-limits probe. Safe to close." \
      --jq '"#\(.number) by \(.user.login)"'; then
    n=${REPLY#\#}; n=${n%% *}
    created_issues+=("$n")
    [[ -z $issue ]] && issue=$n
  fi

  if [[ -n $issue ]]; then
    attempt issue.comment "$phase" gh api "repos/$repo/issues/$issue/comments" \
      -f body="[probe $nonce] $phase: comment by the App bot" \
      --jq '"comment by \(.user.login)"'
  else
    result["bot issue.comment $phase"]="skipped: no issue to comment on"
  fi

  git switch -q -c "$branch" origin/main || die "cannot create branch $branch"
  git commit -q --allow-empty -m "probe $nonce $phase" || die "cannot commit on $branch"
  attempt branch.push "$phase" git push -q origin "$branch"
  local pushed=$?
  git switch -q - || true

  if (( pushed == 0 )) && attempt pr.create "$phase" gh api "repos/$repo/pulls" \
      -f title="[probe $nonce] $phase: PR by the App bot" \
      -f head="$branch" -f base=main -F draft=true \
      -f body="Opened by the interaction-limits probe. Safe to close." \
      --jq '"#\(.number) by \(.user.login)"'; then
    n=${REPLY#\#}; n=${n%% *}
    created_prs+=("$n")
    [[ -z $pr ]] && pr=$n
  elif (( pushed != 0 )); then
    result["bot pr.create $phase"]="skipped: the branch did not push"
  fi

  if [[ -n $pr ]]; then
    attempt pr.comment "$phase" gh api "repos/$repo/issues/$pr/comments" \
      -f body="[probe $nonce] $phase: PR comment by the App bot" \
      --jq '"comment by \(.user.login)"'
  else
    result["bot pr.comment $phase"]="skipped: no PR to comment on"
  fi

  baseline_issue=${baseline_issue:-$issue}
  baseline_pr=${baseline_pr:-$pr}
}

# actions_phase PHASE dispatches probe.yml and reads its PROBE lines back.
actions_phase() {
  local phase=$1 id="" line name verdict text
  say "github-actions[bot], $phase"
  if [[ -z ${baseline_issue:-} || -z ${baseline_pr:-} ]]; then
    for name in issue.create issue.comment pr.comment; do
      result["actions $name $phase"]="skipped: no baseline issue or PR"
    done
    echo "    skipped: no baseline issue or PR"
    return
  fi
  gh workflow run probe.yml -R "$repo" --ref main \
    -f nonce="$nonce" -f phase="$phase" -f issue="$baseline_issue" -f pr="$baseline_pr" \
    || die "cannot dispatch probe.yml (is it on main?)"
  for _ in $(seq 30); do
    sleep 4
    id=$(gh run list -R "$repo" --workflow probe.yml --limit 20 \
      --json databaseId,displayTitle \
      --jq ".[] | select(.displayTitle == \"probe $nonce $phase\") | .databaseId" | head -n 1)
    [[ -n $id ]] && break
  done
  [[ -n $id ]] || die "the dispatched run never appeared"
  echo "    run https://github.com/$repo/actions/runs/$id"
  gh run watch "$id" -R "$repo" --interval 5 >/dev/null 2>&1 || true
  while IFS= read -r line; do
    line=${line#*"$mark|"}
    IFS='|' read -r name verdict text <<<"$line"
    if [[ $verdict == allowed ]]; then
      result["actions $name $phase"]="allowed"
      printf '    %-14s allowed  %s\n' "$name" "$text"
      [[ $name == issue.create && $text =~ ^\#([0-9]+) ]] && created_issues+=("${BASH_REMATCH[1]}")
    else
      result["actions $name $phase"]="refused: $text"
      printf '    %-14s REFUSED  %s\n' "$name" "$text"
    fi
  done < <(gh run view "$id" -R "$repo" --log 2>/dev/null | grep -F "$mark|")
}

pause_for() {
  local want=$1 what=$2 got
  say "PAUSE: $what"
  echo "    Then ask Claude to confirm the setting through the API."
  echo "    Type '$want' once Claude has confirmed it (anything else stops here)."
  read -r -p "    > " got
  [[ $got == "$want" ]] || die "stopped at your request; clean up with: ./probe.sh cleanup $nonce"
}

table() {
  local actor action who off on
  say "Results (limit off -> limit on)"
  printf '    %-20s %-14s %-10s %s\n' actor action "limit off" "limit on"
  for actor in bot actions; do
    who='App bot'
    [[ $actor == actions ]] && who='github-actions[bot]'
    for action in issue.create issue.comment branch.push pr.create pr.comment; do
      [[ $actor == actions && ( $action == branch.push || $action == pr.create ) ]] && continue
      off=${result["$actor $action baseline"]:-not run}
      on=${result["$actor $action limited"]:-not run}
      printf '    %-20s %-14s %-10s %s\n' "$who" "$action" "${off%%:*}" "$on"
    done
  done
}

cleanup() {
  local n b
  say "Cleanup of probe $nonce"
  for n in $(gh pr list -R "$repo" --state open --search "\"[probe $nonce]\" in:title" --json number --jq '.[].number'); do
    gh pr close "$n" -R "$repo" >/dev/null && echo "    closed PR #$n"
  done
  for n in $(gh issue list -R "$repo" --state open --search "\"[probe $nonce]\" in:title" --json number --jq '.[].number'); do
    gh issue close "$n" -R "$repo" >/dev/null && echo "    closed issue #$n"
  done
  for b in baseline limited; do
    git push -q origin --delete "drydock/probe-$nonce-$b" 2>/dev/null && echo "    deleted branch drydock/probe-$nonce-$b"
    git branch -q -D "drydock/probe-$nonce-$b" "probe/$nonce-$b" 2>/dev/null
  done
  echo "    (search can lag a few seconds; re-run './probe.sh cleanup $nonce' if anything is left open)"
}

if [[ ${1:-} == cleanup ]]; then
  [[ ${2:-} =~ ^[a-z0-9]+$ ]] || die "usage: ./probe.sh cleanup ID"
  nonce=$2
  cleanup
  exit 0
fi

say "Preflight"
command -v gh >/dev/null || die "gh is not on PATH (run this inside a Drydock workspace)"
command -v git >/dev/null || die "git is not on PATH"
[[ $(git remote get-url origin 2>/dev/null) == *"$repo"* ]] || die "run this from a clone of $repo"
{ git diff --quiet && git diff --cached --quiet; } || die "the clone has uncommitted changes; commit or stash them first"
read_check=$(gh api "repos/$repo/issues?per_page=1" --jq 'length' 2>&1) || die "gh cannot read $repo: $read_check"
git fetch -q origin main || die "cannot fetch origin/main"
git cat-file -e origin/main:.github/workflows/probe.yml 2>/dev/null || die "probe.yml is not on main yet: merge the probe's PR first"
nonce=$(date +%H%M%S)$((RANDOM % 900 + 100))
echo "    probe id: $nonce"
limit_state

pause_for off "make sure the interaction limit is OFF (Settings -> Moderation options -> Interaction limits)."

bot_phase baseline
actions_phase baseline
# In the order they ran, so the first failure is named rather than what it caused.
for k in "bot issue.create" "bot issue.comment" "bot branch.push" "bot pr.create" "bot pr.comment" \
    "actions issue.create" "actions issue.comment" "actions pr.comment"; do
  [[ ${result["$k baseline"]:-not run} != allowed ]] \
    && die "the baseline (limit off) failed: '$k' -> ${result["$k baseline"]:-not run}. Nothing below would mean anything. Clean up with: ./probe.sh cleanup $nonce"
done
echo
echo "    Baseline passed: every action is allowed with the limit off."

pause_for on "turn the limit ON: Settings -> Moderation options -> Interaction limits -> 'Limit to repository collaborators'."
limit_state
bot_phase limited "$baseline_issue" "$baseline_pr"
actions_phase limited

table

pause_for off "turn the limit OFF again (Settings -> Moderation options -> Interaction limits -> Disable)."
cleanup
say "Done. Paste the results table to Claude."
