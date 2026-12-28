#!/usr/bin/env bash
# Persistent poll loop for the fix-PR monitor (see
# .claude/skills/renovate-maintain/reference/fix-pr-conflict-monitoring.md).
# Usage: scripts/fix-pr-monitor.sh [ledger.tsv]   (default: records/ledger-<today>.tsv)
# Env:   FIX_PR_MONITOR_INTERVAL  poll seconds (default 300)
#        FIX_PR_MONITOR_FAST_INTERVAL  change-request check seconds (default 60)
#        FIX_PR_MONITOR_SELF  login whose reviews/comments are ignored (default: the gh user)
# Emits: CHANGES-REQUESTED <url> /  CONFLICT / TERMINAL / REVIEW-HUMAN / REVIEW-BOT / CI-FAILED lines, then `ALL FIX PRS TERMINAL (N)`.
#   REVIEW-HUMAN = non-bot author (act only after the author trust check in the reference doc); REVIEW-BOT = bot/Copilot (usually informational).
#   Empty-body COMMENTED reviews are skipped (their inline comments are emitted separately).
# Every emitted line is also appended, timestamped, to $D/events.log (durable cross-check; see events query in
#   fix-pr-conflict-monitoring.md). Run under Monitor directly with stderr discarded and NO pipe stages: `scripts/fix-pr-monitor.sh 2>/dev/null`.
# Event state lives in ${TMPDIR:-/tmp}/fix-pr-monitor-<date>/ so a re-armed monitor never re-emits old events.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
L=${1:-$ROOT/records/ledger-$(date +%F).tsv}
D=${TMPDIR:-/tmp}/fix-pr-monitor-$(date +%F)
mkdir -p "$D" && touch "$D/conf" "$D/term" "$D/rev" "$D/ci" "$D/cr" "$D/events.log"
self=${FIX_PR_MONITOR_SELF:-$(gh api user -q .login 2>/dev/null)}
emit() { echo "$*"; echo "$(date +%FT%T%z) $*" >> "$D/events.log"; }
# Cheap fast path: one search call covers every open PR, so a change request is seen within ~1 min
# instead of waiting for the full per-PR poll. Re-requests after a rework are caught by the full poll.
check_cr() {
  gh search prs --author=@me --state=open --review=changes_requested --json url -q '.[].url' 2>/dev/null | while read -r u; do
    grep -qF "$u"$'\t' "$L" || continue
    grep -qx "$u" "$D/cr" || { emit "CHANGES-REQUESTED $u"; echo "$u" >> "$D/cr"; }
  done
}
while true; do
  open=0; known=0
  while IFS=$'\t' read -r _ _ _ _ _ st url _; do
    [ "$st" = fixed ] && [[ "$url" == http* ]] || continue
    n=${url##*/}; r=$(echo "$url" | sed -E 's#https://github.com/([^/]+/[^/]+)/pull/.*#\1#'); k="$r#$n"
    known=$((known+1)); grep -qx "$k" "$D/term" && continue
    j=$(gh pr view "$n" -R "$r" --json state,mergeable,mergeStateStatus,reviews,comments,headRefOid,statusCheckRollup 2>/dev/null) || { open=$((open+1)); continue; }
    s=$(jq -r .state <<<"$j")
    if [ "$s" != OPEN ]; then emit "TERMINAL $k $s"; echo "$k" >> "$D/term"; continue; fi
    open=$((open+1))
    if [ "$(jq -r .mergeable <<<"$j")" = CONFLICTING ] || [ "$(jq -r .mergeStateStatus <<<"$j")" = DIRTY ]; then
      grep -qx "$k" "$D/conf" || { emit "CONFLICT $k"; echo "$k" >> "$D/conf"; }
    fi
    # Failing checks, once per head SHA.
    sha=$(jq -r .headRefOid <<<"$j")
    bad=$(jq -r '[.statusCheckRollup[]? | select(.conclusion=="FAILURE" or .conclusion=="TIMED_OUT" or .conclusion=="CANCELLED" or .state=="FAILURE" or .state=="ERROR") | (.name // .context)] | unique | join(",")' <<<"$j")
    if [ -n "$bad" ] && ! grep -qx "$k $sha" "$D/ci"; then emit "CI-FAILED $k $bad"; echo "$k $sha" >> "$D/ci"; fi
    # id kind author class; class = bot | human. `gh pr view` author.is_bot is null for GitHub Apps, so also use REST user.type=="Bot" (issue comments) and a login regex.
    bots=$(gh api "repos/$r/issues/$n/comments" -q '[.[]|select(.user.type=="Bot")|.user.login|sub("\\[bot\\]$";"")]|unique' 2>/dev/null); [ -n "$bots" ] || bots='[]'
    # shellcheck disable=SC2016 # $bots is a jq variable
    isbot='((.author.is_bot==true) or (.author.login|test("bot|github-actions|copilot|renovate|dependabot|cloudflare|pages|vercel|netlify|sonar|codecov";"i")) or ([.author.login]|inside($bots)))'
    { jq -r --argjson bots "$bots" ".reviews[]|select(.author.login!=\"$self\" and (.state!=\"COMMENTED\" or (.body|length)>0))|\"\(.id) review-\(.state) \(.author.login) \(if $isbot then \"bot\" else \"human\" end)\"" <<<"$j"
      jq -r --argjson bots "$bots" ".comments[]|select(.author.login!=\"$self\")|\"\(.id) comment \(.author.login) \(if $isbot then \"bot\" else \"human\" end)\"" <<<"$j"
      gh api "repos/$r/pulls/$n/comments" -q ".[]|select(.user.login!=\"$self\")|\"\(.id) inline-comment \(.user.login) \(if .user.type==\"Bot\" then \"bot\" else \"human\" end)\"" 2>/dev/null; } | while read -r id kind who cls; do
        grep -qx "$k $id" "$D/rev" || { emit "REVIEW-${cls^^} $k $kind $who"; echo "$k $id" >> "$D/rev"; }
      done
  done < "$L"
  [ "$known" -gt 0 ] && [ "$open" -eq 0 ] && { emit "ALL FIX PRS TERMINAL ($known)"; exit 0; }
  end=$((SECONDS+${FIX_PR_MONITOR_INTERVAL:-300}))
  while check_cr; [ "$SECONDS" -lt "$end" ]; do sleep "${FIX_PR_MONITOR_FAST_INTERVAL:-60}"; done
done
