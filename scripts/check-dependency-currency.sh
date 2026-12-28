#!/usr/bin/env bash
# Dependency currency check for one Renovate PR: is it proposing a stale
# (non-latest) version of the dependency it bumps? See
# .claude/skills/renovate-maintain/reference/dependency-currency.md
set -euo pipefail

# ---- Pure parsing functions (no network; unit-tested via fixtures) ----

# extract_packages_from_body: reads a Renovate PR body on stdin. Emits one
# TSV row per package: package<TAB>from_version<TAB>to_version.
#
# Renovate's dependency table's column layout is not stable across versions
# or PR types -- observed real-world layouts include the older
# "Package | Type | Update | Change" (version diff in column 4) and the
# current default "Package | Change | Age | Confidence" (version diff in
# column 2), plus a lockFileMaintenance-only variant ("Update | Change")
# that has no version-diff pattern at all. Rather than hardcode a column
# index, take the package name from column 1 and scan the *whole row* for
# the backtick-arrow pattern ("`from` -> `to`") -- this is the one
# structurally consistent signal across every observed layout. A row with
# no such pattern (e.g. a lockFileMaintenance row) is silently skipped:
# there is genuinely no version bump to check currency for.
#
# The arrow itself is rendered inconsistently too: Renovate emits the
# Unicode arrow U+2192 ("→") in live PR bodies, not the ASCII "->" that
# older fixtures/docs show -- both must be accepted.
extract_packages_from_body() {
  local in_table=0
  local line
  local arrow=$'\xe2\x86\x92' # U+2192 RIGHTWARDS ARROW, as Renovate emits it
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ $in_table -eq 0 && $line =~ ^\|[[:space:]]*Package ]]; then
      in_table=1
      continue
    fi
    if [[ $in_table -eq 1 ]]; then
      if [[ $line =~ ^\|[-:\ \|]+\|$ ]]; then
        continue # header separator row, e.g. |---|---|---|---|
      fi
      if [[ $line =~ ^\| ]]; then
        local col1 pkg rest from to
        IFS='|' read -r _ col1 rest <<<"$line"
        pkg="$(sed -E 's/^ +| +$//g' <<<"$col1")"
        if [[ $pkg =~ ^\[([^]]+)\] ]]; then
          pkg="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ \`([^\`]+)\`[[:space:]]*(-\>|$arrow)[[:space:]]*\`([^\`]+)\` ]]; then
          from="${BASH_REMATCH[1]}"
          to="${BASH_REMATCH[3]}"
          printf '%s\t%s\t%s\n' "$pkg" "$from" "$to"
        fi
      else
        in_table=0
      fi
    fi
  done
}

# infer_managers_from_files: reads a newline-separated list of changed file
# paths on stdin. Emits one line per ecosystem whose manifest files were
# touched (npm/maven/pip/docker/github-actions/node/cargo). Matching is on
# the file's *basename* (or the .github/workflows/ path component) so
# manifests in subdirectories/monorepo workspaces (e.g.
# "example-app/package.json") count -- matching only root-level names
# was the root cause of the near-universal `lookup-failed`.
infer_managers_from_files() {
  local npm=0 maven=0 pip=0 docker=0 actions=0 node=0 cargo=0
  local f base
  while IFS= read -r f || [[ -n "$f" ]]; do
    base="${f##*/}"
    case "$f" in
      .github/workflows/*.yml|.github/workflows/*.yaml) actions=1; continue ;;
    esac
    case "$base" in
      package.json|package-lock.json|pnpm-lock.yaml|yarn.lock) npm=1 ;;
      pom.xml) maven=1 ;;
      requirements*.txt|pyproject.toml|poetry.lock|Pipfile|Pipfile.lock) pip=1 ;;
      Dockerfile|Dockerfile.*|docker-compose.yml|docker-compose.yaml|compose.yml|compose.yaml) docker=1 ;;
      .node-version|.nvmrc) node=1 ;;
      Cargo.toml|Cargo.lock) cargo=1 ;;
    esac
  done
  [[ $npm -eq 1 ]] && echo npm
  [[ $maven -eq 1 ]] && echo maven
  [[ $pip -eq 1 ]] && echo pip
  [[ $docker -eq 1 ]] && echo docker
  [[ $actions -eq 1 ]] && echo github-actions
  [[ $node -eq 1 ]] && echo node
  [[ $cargo -eq 1 ]] && echo cargo
  return 0
}

# infer_manager_from_files: one manager name for the whole PR, or "unknown"
# if zero or more than one ecosystem's manifest files were touched.
infer_manager_from_files() {
  local m
  m="$(infer_managers_from_files)"
  if [[ -n "$m" && "$m" != *$'\n'* ]]; then echo "$m"; else echo unknown; fi
}

# _strip_v_prefix <version>: strips a single leading "v"/"V". Shared by
# semver_major and semver_classify so the two never diverge on what counts
# as "the same version" (e.g. "v4" vs "4" for github-actions tags).
_strip_v_prefix() {
  local v="$1"
  v="${v#v}"
  v="${v#V}"
  echo "$v"
}

# semver_major <version>: prints the numeric major component, stripping a
# leading "v", and any pre-release/build metadata suffix.
semver_major() {
  local v
  v="$(_strip_v_prefix "$1")"
  v="${v%%[-+]*}"
  echo "${v%%.*}"
}

# Compare valid SemVer versions, returning -1, 0, or 1.
_semver_compare() {
  local left="${1%%+*}" right="${2%%+*}" left_core right_core left_pre right_pre
  local a b i LC_ALL=C
  left_core="${left%%-*}"; right_core="${right%%-*}"
  local -a left_parts right_parts
  IFS=. read -r -a left_parts <<<"$left_core"
  IFS=. read -r -a right_parts <<<"$right_core"
  for i in 0 1 2; do
    a="${left_parts[$i]}"; b="${right_parts[$i]}"
    if (( ${#a} < ${#b} )) || { (( ${#a} == ${#b} )) && [[ "$a" < "$b" ]]; }; then echo -1; return; fi
    if (( ${#a} > ${#b} )) || { (( ${#a} == ${#b} )) && [[ "$a" > "$b" ]]; }; then echo 1; return; fi
  done
  if [[ "$left" != *-* && "$right" != *-* ]]; then echo 0; return; fi
  if [[ "$left" != *-* ]]; then echo 1; return; fi
  if [[ "$right" != *-* ]]; then echo -1; return; fi
  left_pre="${left#*-}"; right_pre="${right#*-}"
  IFS=. read -r -a left_parts <<<"$left_pre"
  IFS=. read -r -a right_parts <<<"$right_pre"
  for ((i = 0; i < ${#left_parts[@]} && i < ${#right_parts[@]}; i++)); do
    a="${left_parts[$i]}"; b="${right_parts[$i]}"
    [[ "$a" == "$b" ]] && continue
    if [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]]; then
      if (( ${#a} < ${#b} )) || { (( ${#a} == ${#b} )) && [[ "$a" < "$b" ]]; }; then echo -1; else echo 1; fi
    elif [[ "$a" =~ ^[0-9]+$ ]]; then echo -1
    elif [[ "$b" =~ ^[0-9]+$ ]]; then echo 1
    elif [[ "$a" < "$b" ]]; then echo -1
    else echo 1
    fi
    return
  done
  if (( ${#left_parts[@]} < ${#right_parts[@]} )); then echo -1
  elif (( ${#left_parts[@]} > ${#right_parts[@]} )); then echo 1
  else echo 0
  fi
}

# semver_classify <proposed> <latest>: current | stale-minor | stale-major | lookup-failed
semver_classify() {
  local proposed="$1" latest="$2"
  if [[ -z "$latest" ]]; then
    echo "lookup-failed"
    return
  fi
  local proposed_norm latest_norm newer semver_pattern
  proposed_norm="$(_strip_v_prefix "$proposed")"
  latest_norm="$(_strip_v_prefix "$latest")"
  semver_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-([0-9A-Za-z-]+\.)*[0-9A-Za-z-]+)?(\+([0-9A-Za-z-]+\.)*[0-9A-Za-z-]+)?$'
  if [[ "$proposed_norm" =~ $semver_pattern && "$latest_norm" =~ $semver_pattern ]]; then
    if [[ "$(_semver_compare "$proposed_norm" "$latest_norm")" != -1 ]]; then
      echo "current"
      return
    fi
  else
    newer="$(printf '%s\n%s\n' "$proposed_norm" "$latest_norm" | sort -V | tail -1)"
    if [[ "$newer" == "$proposed_norm" ]]; then
      echo "current"
      return
    fi
  fi
  if [[ "$(semver_major "$proposed")" != "$(semver_major "$latest")" ]]; then
    echo "stale-major"
  else
    echo "stale-minor"
  fi
}

# ---- Network lookups (one per ecosystem manager). Each prints the latest
# published version on stdout, or an empty string if the lookup fails. The
# REASON for a failure is printed on stderr (HTTP status / tool missing /
# parse error / unsupported) so callers can tell failures apart -- main
# captures it into the result's `error` field. Failures never abort the
# script under `set -e`: every function returns 0.

# Allow 5 seconds to connect and 30 seconds for the complete registry request.
curl_timeout_args=(--connect-timeout 5 --max-time 30)

# _http_get <url>: prints the body on a 2xx; otherwise a reason on stderr, rc 1.
_http_get() {
  command -v curl >/dev/null 2>&1 || { echo "curl not installed" >&2; return 1; }
  local out code
  out="$(curl -sS "${curl_timeout_args[@]}" -A renovate-pr-doctor -w $'\n%{http_code}' "$1" 2>&1)" \
    || { echo "curl failed for $1: ${out%%$'\n'*}" >&2; return 1; }
  code="${out##*$'\n'}"
  if [[ "$code" != 2* ]]; then
    echo "HTTP ${code} from $1" >&2
    return 1
  fi
  printf '%s' "${out%$'\n'*}"
}

# _fetch_jq <url> <jq-filter> [jq args...]: GET + jq; reason on stderr if the
# fetch fails, the body is not JSON, or the filter yields nothing.
_fetch_jq() {
  local url="$1" filter="$2" body res
  shift 2
  command -v jq >/dev/null 2>&1 || { echo "jq not installed" >&2; return 0; }
  body="$(_http_get "$url")" || return 0
  res="$(jq -r "$@" "$filter" <<<"$body" 2>/dev/null)" \
    || { echo "parse error: response from $url is not the expected JSON" >&2; return 0; }
  [[ -n "$res" ]] || echo "no version found in response from $url" >&2
  printf '%s' "$res"
}

latest_npm() {
  local encoded="${1//\//%2f}"
  _fetch_jq "https://registry.npmjs.org/${encoded}" '."dist-tags".latest // empty'
}

latest_pip() {
  _fetch_jq "https://pypi.org/pypi/${1}/json" '.info.version // empty'
}

latest_cargo() {
  _fetch_jq "https://crates.io/api/v1/crates/${1}" '.crate.max_stable_version // .crate.max_version // empty'
}

# Node.js runtime (.node-version/.nvmrc): newest release listed by nodejs.org.
latest_node() {
  local v
  v="$(_fetch_jq "https://nodejs.org/dist/index.json" '.[].version' | grep -vE -- '-' | sort -V | tail -1 || true)"
  echo "${v#v}"
}

latest_maven() {
  # pkg is "groupId:artifactId". Filter out pre-release versions (anything
  # with a hyphen) before taking the max -- GNU sort -V ranks a hyphen-suffixed
  # pre-release above its own stable release.
  local g="${1%%:*}" a="${1##*:}" body
  command -v jq >/dev/null 2>&1 || { echo "jq not installed" >&2; return 0; }
  body="$(_http_get "https://search.maven.org/solrsearch/select?q=g:%22${g}%22+AND+a:%22${a}%22&core=gav&rows=200&wt=json")" || return 0
  jq -r '.response.docs[].v // empty' <<<"$body" 2>/dev/null | grep -vE -- '-' | sort -V | tail -1 || true
}

# github-releases / github-actions: pkg is "owner/repo".
latest_github_actions() {
  local result err
  if ! command -v gh >/dev/null 2>&1; then echo "gh not installed" >&2; return 0; fi
  [[ "$1" == */* ]] || { echo "not an owner/repo github name: $1" >&2; return 0; }
  err="$(mktemp)"
  result="$(gh api "repos/${1}/releases/latest" -q '.tag_name' 2>"$err" \
    || gh api "repos/${1}/tags" -q '.[0].name' 2>>"$err" \
    || echo "")"
  # jq renders a missing tag as the literal string "null"
  [[ "$result" == "null" ]] && result=""
  [[ -z "$result" ]] && echo "gh api repos/${1} failed: $(tr '\n' ' ' <"$err")" >&2
  rm -f "$err"
  echo "$result"
}

latest_docker() {
  # $1 = image (official images have no namespace: "node" -> library/node),
  # $2 = proposed tag, used to pick the same tag "shape" (number of dot
  # components + suffix like -alpine) -- tags like "26"/"latest"/"lts" would
  # otherwise win on last_updated. Docker Hub only.
  local pkg="$1" proposed="${2:-}" ns repo
  if [[ "$pkg" == */* ]]; then ns="${pkg%%/*}"; repo="${pkg#*/}"; else ns=library; repo="$pkg"; fi
  if [[ "$ns" == *.* || "$ns" == *:* ]]; then
    echo "unsupported registry (Docker Hub only): $pkg" >&2
    return 0
  fi
  local re major="" base="https://hub.docker.com/v2/repositories/${ns}/${repo}/tags/?page_size=100"
  # Without a proposed tag there is no shape to match: newest non-"latest" tag.
  if [[ -z "$proposed" ]]; then
    _fetch_jq "${base}&ordering=-last_updated" '[.results[].name | select(. != "latest")][0] // empty'
    return 0
  fi
  if [[ "$proposed" =~ ^v?([0-9]+)(\.[0-9]+)*(.*)$ ]]; then
    local nums="${proposed#v}" suffix dots
    major="${BASH_REMATCH[1]}"
    suffix="${BASH_REMATCH[3]}"
    nums="${nums%"$suffix"}"
    dots="${nums//[^.]/}"
    suffix="${suffix//./\\.}"
    re="^$([[ "$proposed" == v* ]] && echo v)[0-9]+(\\.[0-9]+){${#dots}}${suffix}\$"
  fi
  [[ -n "$major" ]] || { echo "proposed docker tag '${proposed}' is not a version" >&2; return 0; }
  # last_updated ordering is useless for old images (maintainers re-push old
  # tags), so query by major prefix: the proposed major and the next two.
  local urls=() m
  for m in "$major" $((major + 1)) $((major + 2)); do
    urls+=("${base}&name=${m}$([[ "$proposed" == *.* ]] && echo .)")
  done
  local u all=""
  for u in "${urls[@]}"; do
    # shellcheck disable=SC2016 # $re is a jq variable
    all+="$(_fetch_jq "$u" '.results[].name | select(test($re))' --arg re "$re" 2>/dev/null)"$'\n'
  done
  all="$(sort -V <<<"$all" | grep -v '^$' | tail -1 || true)"
  if [[ -z "$all" ]]; then
    _http_get "${urls[0]}" >/dev/null || return 0 # surfaces the HTTP/curl reason
    echo "no docker tag matching the shape of '${proposed}' found for ${ns}/${repo}" >&2
  fi
  echo "$all"
}

# lookup_latest_version <manager> <package> [proposed-version]
lookup_latest_version() {
  local manager="$1" pkg="$2" proposed="${3:-}"
  case "$manager" in
    npm) latest_npm "$pkg" ;;
    pip) latest_pip "$pkg" ;;
    cargo) latest_cargo "$pkg" ;;
    maven) latest_maven "$pkg" ;;
    github-actions|github-releases) latest_github_actions "$pkg" ;;
    node)
      if [[ "$pkg" == node || "$pkg" == node.js ]]; then latest_node
      else echo "package $pkg is not the node runtime (manager=node)" >&2; fi ;;
    docker)
      local v
      v="$(latest_docker "$pkg" "$proposed" 2>&1)"
      # not on Docker Hub as an image, but looks like owner/repo: github-releases dep
      if [[ "$v" != [0-9v]* && "$pkg" =~ ^[^/.]+/[^/]+$ ]]; then
        local g
        g="$(latest_github_actions "$pkg" 2>&1)"
        [[ "$g" == [0-9v]* ]] && v="$g"
      fi
      if [[ "$v" == [0-9v]* ]]; then echo "$v"; else echo "$v" >&2; fi ;;
    *) echo "unsupported manager: ${manager}" >&2 ;;
  esac
}

# _matching_package_rule <content> <pkg>: given a renovate config's raw JSON
# text, prints the JSON text of the one packageRules entry that specifically
# targets pkg (via matchPackageNames/packageNames/matchPackagePatterns/
# packagePatterns), or nothing if none match / content isn't valid JSON.
# Scoping to the specific rule -- rather than the whole file -- avoids
# false-positiving on configs that merely mention the package somewhere and
# separately contain an unrelated packageRule's keyword (e.g. groupName for
# a different dependency).
_matching_package_rule() {
  local content="$1" pkg="$2"
  jq -r --arg pkg "$pkg" '
    (.packageRules // [])[]
    | select(
        ((.matchPackageNames // []) + (.packageNames // [])
          | any(ascii_downcase == ($pkg | ascii_downcase)))
        or
        ((.matchPackagePatterns // []) + (.packagePatterns // [])
          | any(. as $pat | ($pkg | ascii_downcase) | test($pat; "i")))
      )
    | tostring
  ' <<<"$content" 2>/dev/null || true
}

# _is_json_parseable <content>: true if content parses as JSON at all (JSON5
# comments/trailing commas make jq fail). Used to distinguish "valid JSON,
# genuinely no matching packageRule" (safe default: not explained) from
# "couldn't parse structured config" (fall back to the loose, lower-
# confidence file-wide heuristic).
_is_json_parseable() {
  jq -e . <<<"$1" >/dev/null 2>&1
}

# check_explained_gap <owner/repo> <package>: prints a short explanation if
# the version gap looks intentional per the repo's Renovate config or its
# open Dependency Dashboard issue; prints nothing if no explanation is found
# (best-effort text matching — false negatives fall through to
# stale-unexplained-*, which is the safe default per the design).
check_explained_gap() {
  local repo="$1" pkg="$2" path content

  for path in renovate.json renovate.json5 .github/renovate.json .github/renovate.json5; do
    content="$(gh api "repos/${repo}/contents/${path}" -q '.content' 2>/dev/null | base64 -d 2>/dev/null || true)"
    [[ -z "$content" ]] && continue

    local rule
    rule="$(_matching_package_rule "$content" "$pkg")"
    if [[ -n "$rule" ]]; then
      if grep -qiE 'ignoreDeps|allowedVersions|matchUpdateTypes|schedule|minimumReleaseAge|groupName' <<<"$rule"; then
        echo "renovate config (${path}) has a packageRule mentioning ${pkg}"
        return
      fi
      continue
    fi

    if _is_json_parseable "$content"; then
      # Valid JSON, genuinely no packageRule targets pkg -- do not fall back
      # to the loose heuristic here; that would re-introduce the whole-file
      # false positive this scoping is meant to prevent. Fall through to
      # stale-unexplained-*, the safe default.
      continue
    fi

    # Content isn't valid JSON (e.g. JSON5 with comments/trailing commas, which
    # jq can't parse). Fall back to the old file-wide heuristic as a
    # best-effort, lower-confidence degradation.
    if grep -qiF "$pkg" <<<"$content" \
      && grep -qiE 'ignoreDeps|allowedVersions|matchUpdateTypes|schedule|minimumReleaseAge|groupName' <<<"$content"; then
      echo "renovate config (${path}) loosely mentions ${pkg} and a packageRule keyword (could not parse structured packageRules -- may be a false positive)"
      return
    fi
  done

  # Renovate config can also live embedded in package.json's "renovate" key
  # instead of a standalone file — check that too (per the design spec).
  content="$(gh api "repos/${repo}/contents/package.json" -q '.content' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -n "$content" ]]; then
    local renovate_block rule
    # renovate_block, when non-empty, was already extracted via jq above --
    # it is always valid JSON (package.json itself has no JSON5 variant), so
    # unlike the standalone-file loop there is no "unparseable" case to fall
    # back for here; rely solely on the scoped packageRule match.
    renovate_block="$(jq -c '.renovate // empty' <<<"$content" 2>/dev/null || true)"
    if [[ -n "$renovate_block" ]]; then
      rule="$(_matching_package_rule "$renovate_block" "$pkg")"
      if [[ -n "$rule" ]] && grep -qiE 'ignoreDeps|allowedVersions|matchUpdateTypes|schedule|minimumReleaseAge|groupName' <<<"$rule"; then
        echo "package.json#renovate has a packageRule mentioning ${pkg}"
        return
      fi
    fi
  fi

  local dashboard_body dash_line
  dashboard_body="$(gh issue list --repo "$repo" --search "Dependency Dashboard" --state open \
    --json body -q '.[0].body' 2>/dev/null || true)"
  if [[ -n "$dashboard_body" ]] && grep -qiF "$pkg" <<<"$dashboard_body"; then
    dash_line="$(grep -iF "$pkg" <<<"$dashboard_body" | head -1)"
    if grep -qiE 'pending approval|rate-limited|errored|awaiting schedule' <<<"$dash_line"; then
      echo "Dependency Dashboard: ${dash_line}"
      return
    fi
  fi

  echo ""
}

# main <owner/repo> <pr-number>: prints the final JSON array described in
# this file's header comment.
main() {
  local repo="$1" pr="$2" body files manager results pkg from to
  local latest classification explanation

  body="$(gh pr view "$pr" --repo "$repo" --json body -q .body)"
  files="$(gh pr diff "$pr" --repo "$repo" --name-only)"
  manager="$(infer_manager_from_files <<<"$files")"
  # Mixed ecosystems: no single manager, so try each detected one per package.
  local candidates
  candidates="$(infer_managers_from_files <<<"$files")"

  results="[]"
  while IFS=$'\t' read -r pkg from to; do
    [[ -z "$pkg" ]] && continue
    local errf pm m lerr=""
    latest=""
    errf="$(mktemp)"
    pm="$manager"
    if [[ "$manager" == unknown && -n "$candidates" ]]; then
      for m in $candidates; do
        latest="$(lookup_latest_version "$m" "$pkg" "$to" 2>"$errf")"
        if [[ -n "$latest" ]]; then pm="$m"; break; fi
        lerr+="[$m] $(tr '\n' ' ' <"$errf")"
      done
      [[ -n "${latest:-}" ]] || lerr="${lerr:-no manager detected from changed files}"
    else
      latest="$(lookup_latest_version "$manager" "$pkg" "$to" 2>"$errf")"
      if [[ -z "$latest" ]]; then
        lerr="$(tr '\n' ' ' <"$errf")"
        [[ "$manager" == unknown ]] && lerr="manager unknown: no manifest file recognised in changed files; ${lerr}"
      fi
    fi
    rm -f "$errf"
    [[ -n "$latest" ]] && lerr=""
    classification="$(semver_classify "$to" "$latest")"
    explanation=""
    if [[ "$classification" == stale-* ]]; then
      explanation="$(check_explained_gap "$repo" "$pkg")"
      if [[ -n "$explanation" ]]; then
        classification="stale-explained"
      else
        classification="stale-unexplained-${classification#stale-}"
      fi
    fi
    results="$(jq -c --arg pkg "$pkg" --arg manager "$pm" --arg proposed "$to" \
      --arg latest "$latest" --arg classification "$classification" --arg explanation "$explanation" --arg error "$lerr" \
      '. + [{package: $pkg, manager: $manager, proposed_version: $proposed, latest_version: $latest, classification: $classification, explanation: $explanation, error: $error}]' \
      <<<"$results")"
  done < <(extract_packages_from_body <<<"$body")

  echo "$results" | jq .
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
