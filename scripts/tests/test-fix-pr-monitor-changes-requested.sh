#!/usr/bin/env bash
# The fast path reports a change request on a ledger PR once, and ignores PRs outside the ledger.
set -eu
unset BASH_ENV  # it may prepend real tool dirs to PATH, shadowing the stub
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
cat > "$tmp/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "search prs") printf '%s\n' https://github.com/o/r/pull/1 https://github.com/o/r/pull/10 ;;
  "pr view") echo '{"state":"OPEN","reviews":[],"comments":[],"headRefOid":"x","statusCheckRollup":[]}' ;;
  *) echo '[]' | jq -r "${@: -1}" ;;
esac
STUB
chmod +x "$tmp/gh"
printf 'd\to/r\t2\tu\ts\tfixed\thttps://github.com/o/r/pull/1\t\n' > "$tmp/l.tsv"
out=$(PATH="$tmp:$PATH" TMPDIR="$tmp" FIX_PR_MONITOR_FAST_INTERVAL=1 timeout 4 "$root/scripts/fix-pr-monitor.sh" "$tmp/l.tsv" 2>/dev/null || true)
[ "$out" = "CHANGES-REQUESTED https://github.com/o/r/pull/1" ] || { echo "FAIL: $out"; exit 1; }
echo ok
