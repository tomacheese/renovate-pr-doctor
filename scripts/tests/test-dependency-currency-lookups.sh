#!/usr/bin/env bash
# Lookup-function tests with curl/gh stubbed (no network): success paths and
# that every failure mode prints a distinguishable reason on stderr.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DIR/../check-dependency-currency.sh"
fail=0
check() { # desc expected actual
  if [[ "$2" == "$3" ]]; then echo "PASS: $1"; else echo "FAIL: $1"; echo "  expected: $2"; echo "  actual:   $3"; fail=1; fi
}

# curl stub: STUB_CODE/STUB_BODY, or STUB_CURL_RC!=0 to simulate a transport error.
# Records the last URL in STUB_URL_FILE.
curl() {
  local url="${*: -1}"
  echo "$url" >>"$STUB_URL_FILE"
  if [[ "${STUB_CURL_RC:-0}" != 0 ]]; then echo "curl: (6) Could not resolve host" >&2; return "$STUB_CURL_RC"; fi
  # shellcheck disable=SC2059
  printf '%s\n%s' "$(body_for "$url")" "${STUB_CODE:-200}"
}
body_for() {
  case "$1" in
    *registry.npmjs.org*) echo '{"dist-tags":{"latest":"9.9.9"}}' ;;
    *nodejs.org/dist*) echo '[{"version":"v27.0.0-alpha.1"},{"version":"v26.13.0"},{"version":"v24.1.0"}]' ;;
    *name=24.*) echo '{"results":[{"name":"24.22.2"},{"name":"24.22.2-alpine"},{"name":"24.9.0"}]}' ;;
    *name=25.*) echo '{"results":[{"name":"25.1.0"}]}' ;;
    *name=26.*) echo '{"results":[{"name":"26.13.0"},{"name":"26.13.0-alpine"},{"name":"v26.99.0"}]}' ;;
    *hub.docker.com*) echo '{"results":[]}' ;;
    *) echo "${STUB_BODY:-}" ;;
  esac
}
STUB_URL_FILE="$(mktemp)"

check "npm success" "9.9.9" "$(latest_npm eslint 2>&1)"
latest_npm @types/node >/dev/null 2>&1
check "npm scoped name is %2f-encoded" "1" "$(grep -c 'registry.npmjs.org/@types%2fnode' "$STUB_URL_FILE")"
check "node runtime: newest stable, v stripped" "26.13.0" "$(latest_node 2>&1)"
check "docker official image uses library/ and 3-component shape" "26.13.0" "$(latest_docker node 24.22.2 2>&1)"
check "docker keeps -alpine suffix shape" "26.13.0-alpine" "$(latest_docker node 24.22.2-alpine 2>&1)"
check "docker non-version tag is explained" "proposed docker tag 'latest' is not a version" "$(latest_docker node latest 2>&1)"
check "docker non-Hub registry is explained" "unsupported registry (Docker Hub only): ghcr.io/o/i" "$(latest_docker ghcr.io/o/i 1.0.0 2>&1)"

out="$(STUB_CODE=404 latest_npm nope 2>&1)"
check "npm 404 -> HTTP status reason" "HTTP 404 from https://registry.npmjs.org/nope" "$out"
out="$(STUB_CODE=429 latest_npm eslint 2>&1)"
check "rate limit -> HTTP 429 reason" "HTTP 429 from https://registry.npmjs.org/eslint" "$out"
out="$(STUB_CURL_RC=6 latest_npm eslint 2>&1)"
check "transport error -> curl reason" "1" "$([[ "$out" == "curl failed for https://registry.npmjs.org/eslint: curl: (6)"* ]] && echo 1 || echo 0)"
out="$(STUB_BODY='<html>' latest_pip foo 2>&1)"
check "non-JSON body -> parse error reason" "1" "$([[ "$out" == "parse error:"* ]] && echo 1 || echo 0)"
out="$(STUB_BODY='{}' latest_pip foo 2>&1)"
check "JSON without version -> explained" "1" "$([[ "$out" == "no version found in response"* ]] && echo 1 || echo 0)"
out="$(lookup_latest_version bogus x 2>&1)"
check "unsupported manager is explained" "unsupported manager: bogus" "$out"

# github-releases via gh stub; docker -> github fallback for owner/repo
# shellcheck disable=SC2329 # invoked indirectly
gh() {
  if [[ "$2" == "repos/yt-dlp/yt-dlp/releases/latest" ]]; then echo "2026.10.26"; return 0; fi
  echo "gh: Not Found (HTTP 404)" >&2; return 1
}
check "github-releases success" "2026.10.26" "$(lookup_latest_version github-releases yt-dlp/yt-dlp 2>&1)"
check "docker miss on owner/repo falls back to github releases" "2026.10.26" "$(STUB_CODE=404 lookup_latest_version docker yt-dlp/yt-dlp 2026.1.1 2>&1)"
out="$(lookup_latest_version github-releases a/b 2>&1)"
check "gh failure -> reason" "1" "$([[ "$out" == "gh api repos/a/b failed: gh: Not Found (HTTP 404)"* ]] && echo 1 || echo 0)"
out="$(lookup_latest_version github-releases notarepo 2>&1)"
check "non owner/repo github name explained" "not an owner/repo github name: notarepo" "$out"
unset -f gh

# main(): mixed ecosystems are lookup-failed; nested manifests still count
# shellcheck disable=SC2016,SC2329 # literal fixture text; invoked indirectly
gh() { # arg shapes: pr view N --repo R --json body -q .body | pr diff N --repo R --name-only | api ...
  if [[ "$1 $2" == "pr view" ]]; then printf '| Package | Change |\n|---|---|\n| [eslint](x) | `9.0.0` -> `9.1.0` |\n'
  elif [[ "$1 $2" == "pr diff" ]]; then printf 'package.json\nDockerfile\n'
  else return 1; fi
}
out="$(main o/r 1 2>/dev/null | jq -r '.[0] | [.manager,.latest_version,.classification] | join("|")')"
check "main: mixed files -> lookup-failed" "unknown||lookup-failed" "$out"
# shellcheck disable=SC2016,SC2329 # literal fixture text; invoked indirectly
gh() {
  if [[ "$1 $2" == "pr view" ]]; then printf '| Package | Change |\n|---|---|\n| [eslint](x) | `9.0.0` -> `9.1.0` |\n'
  elif [[ "$1 $2" == "pr diff" ]]; then printf 'app/package.json\n'
  else return 1; fi
}
out="$(STUB_CODE=500 main o/r 1 2>/dev/null | jq -r '.[0] | .manager + "|" + .classification + "|" + .error')"
check "main: nested manifest detected, failure reason in error" "1" "$([[ "$out" == "npm|lookup-failed|HTTP 500"* ]] && echo 1 || echo 0)"
unset -f gh

rm -f "$STUB_URL_FILE"
if [[ $fail -ne 0 ]]; then echo "--- FAILED ---"; exit 1; fi
echo "--- all tests passed ---"
