#!/usr/bin/env bash
# Fixture-based tests for the pure (non-network) functions in
# check-dependency-currency.sh. Run: bash scripts/test-check-dependency-currency.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=check-dependency-currency.sh
source "$DIR/check-dependency-currency.sh"

fail=0

stub_dir="$(mktemp -d)"
trap 'rm -rf "$stub_dir"' EXIT
cat >"$stub_dir/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$CURL_ARGS_FILE"
printf '%s\n' '{"dist-tags":{"latest":"1.2.3"},"info":{"version":"1.2.3"},"response":{"docs":[{"v":"1.2.3"}]},"results":[{"name":"1.2.3"}]}'
echo 200 # status line appended by curl -w
EOF
chmod +x "$stub_dir/curl"
export PATH="$stub_dir:$PATH" CURL_ARGS_FILE="$stub_dir/curl-args"

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "PASS: $desc"
  else
    echo "FAIL: $desc"
    echo "  expected: $(printf '%q' "$expected")"
    echo "  actual:   $(printf '%q' "$actual")"
    fail=1
  fi
}

for lookup in 'npm package' 'pip package' 'maven group:artifact' 'docker namespace/repository'; do
  read -r manager package <<<"$lookup"
  actual="$(lookup_latest_version "$manager" "$package")"
  assert_eq "$manager lookup returns version" "1.2.3" "$actual"
  actual="$(cat "$CURL_ARGS_FILE")"
  assert_eq "$manager curl timeout arguments" $'-sS\n--connect-timeout\n5\n--max-time\n30' "$(head -n 5 <<<"$actual")"
done

# --- extract_packages_from_body: single package ---
# shellcheck disable=SC2016 # literal fixture text, no expansion intended
single_pkg_body='This PR contains the following updates:

| Package | Type | Update | Change |
|---|---|---|---|
| [@book000/eslint-config](https://togithub.com/book000/eslint-config) | devDependencies | minor | `1.15.4` -> `1.15.44` |

Some trailing prose.'
actual="$(extract_packages_from_body <<<"$single_pkg_body")"
assert_eq "single-package table row" \
  "$(printf '@book000/eslint-config\t1.15.4\t1.15.44')" "$actual"

# --- extract_packages_from_body: grouped/multi-package ---
# shellcheck disable=SC2016 # literal fixture text, no expansion intended
multi_pkg_body='This PR contains the following updates:

| Package | Type | Update | Change |
|---|---|---|---|
| [prettier](https://togithub.com/prettier/prettier) | devDependencies | minor | `3.8.3` -> `3.9.4` |
| [typescript](https://togithub.com/microsoft/TypeScript) | devDependencies | major | `6.0.3` -> `7.0.2` |

Some trailing prose.'
actual="$(extract_packages_from_body <<<"$multi_pkg_body")"
expected="$(printf 'prettier\t3.8.3\t3.9.4\ntypescript\t6.0.3\t7.0.2')"
assert_eq "grouped-package table rows" "$expected" "$actual"

# --- extract_packages_from_body: current-default 4-column layout (Package | Change | Age | Confidence) ---
# shellcheck disable=SC2016 # literal fixture text, no expansion intended
current_default_layout_body='This PR contains the following updates:

| Package | Change | [Age](https://docs.renovatebot.com/merge-confidence/) | [Confidence](https://docs.renovatebot.com/merge-confidence/) |
|---|---|---|---|
| [typescript](https://www.typescriptlang.org/) ([source](https://redirect.github.com/microsoft/TypeScript)) | [`6.0.3` → `7.0.2`](https://renovatebot.com/diffs/npm/typescript/6.0.3/7.0.2) | ![age](https://developer.mend.io/api/mc/badges/age/npm/typescript/7.0.2?slim=true) | ![confidence](https://developer.mend.io/api/mc/badges/confidence/npm/typescript/6.0.3/7.0.2?slim=true) |'
actual="$(extract_packages_from_body <<<"$current_default_layout_body")"
assert_eq "current-default 4-column layout (Package|Change|Age|Confidence), real Unicode arrow" \
  "$(printf 'typescript\t6.0.3\t7.0.2')" "$actual"

# --- extract_packages_from_body: ASCII "->" arrow (older fixtures/docs) must also still work ---
# shellcheck disable=SC2016 # literal fixture text, no expansion intended
ascii_arrow_body='This PR contains the following updates:

| Package | Change | Age | Confidence |
|---|---|---|---|
| [typescript](https://www.typescriptlang.org/) | `6.0.3` -> `7.0.2` | age | confidence |'
actual="$(extract_packages_from_body <<<"$ascii_arrow_body")"
assert_eq "current-default 4-column layout, ASCII arrow still supported" \
  "$(printf 'typescript\t6.0.3\t7.0.2')" "$actual"

# --- extract_packages_from_body: lockFileMaintenance 2-column layout yields zero packages ---
lockfile_maintenance_body='This PR contains the following updates:

| Update | Change |
|---|---|
| lockFileMaintenance | All locks refreshed |'
actual="$(extract_packages_from_body <<<"$lockfile_maintenance_body")"
assert_eq "lockFileMaintenance 2-column layout -> zero packages" "" "$actual"

# --- infer_manager_from_files ---
actual="$(printf 'package.json\npnpm-lock.yaml\n' | infer_manager_from_files)"
assert_eq "npm manifest files" "npm" "$actual"

actual="$(printf 'pom.xml\n' | infer_manager_from_files)"
assert_eq "maven manifest file" "maven" "$actual"

for manifest in viewer/package.json a/b/package-lock.json a/pnpm-lock.yaml a/yarn.lock; do
  assert_eq "nested npm manifest: $manifest" "npm" "$(infer_manager_from_files <<<"$manifest")"
done
assert_eq "nested maven manifest" "maven" "$(infer_manager_from_files <<<'service/pom.xml')"
for manifest in requirements-dev.txt pyproject.toml poetry.lock Pipfile Pipfile.lock; do
  assert_eq "nested pip manifest: $manifest" "pip" "$(infer_manager_from_files <<<"service/$manifest")"
done
for manifest in Dockerfile Dockerfile.prod docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
  assert_eq "root docker manifest: $manifest" "docker" "$(infer_manager_from_files <<<"$manifest")"
  assert_eq "nested docker manifest: $manifest" "docker" "$(infer_manager_from_files <<<"service/$manifest")"
done
assert_eq "nested mixed ecosystems -> unknown" "unknown" \
  "$(printf 'viewer/package.json\nservice/pom.xml\n' | infer_manager_from_files)"
assert_eq "nested workflow is not a root workflow" "unknown" \
  "$(infer_manager_from_files <<<'service/.github/workflows/ci.yml')"

actual="$(printf '.github/workflows/ci.yml\n' | infer_manager_from_files)"
assert_eq "github-actions workflow file" "github-actions" "$actual"
assert_eq "workflow with compose filename" "github-actions" \
  "$(infer_manager_from_files <<<'.github/workflows/compose.yml')"

actual="$(printf 'package.json\npom.xml\n' | infer_manager_from_files)"
assert_eq "mixed ecosystems -> unknown" "unknown" "$actual"

actual="$(printf 'README.md\n' | infer_manager_from_files)"
assert_eq "no manifest files -> unknown" "unknown" "$actual"

# --- infer_manager_from_files: subdirectory manifests (regression: root-only match made nearly every PR "unknown") ---
actual="$(printf 'example-app/package.json\nexample-app/yarn.lock\n' | infer_manager_from_files)"
assert_eq "monorepo subdir npm manifest" "npm" "$actual"
actual="$(printf 'example-app/.node-version\n' | infer_manager_from_files)"
assert_eq ".node-version -> node" "node" "$actual"
actual="$(printf 'svc/Dockerfile\n' | infer_manager_from_files)"
assert_eq "subdir Dockerfile -> docker" "docker" "$actual"
actual="$(printf 'a/Cargo.toml\na/Cargo.lock\n' | infer_manager_from_files)"
assert_eq "Cargo -> cargo" "cargo" "$actual"
actual="$(printf 'package.json\nDockerfile\n' | infer_managers_from_files | tr '\n' ' ')"
assert_eq "mixed -> candidate list" "npm docker " "$actual"

# --- semver_classify ---
assert_eq "minor gap" "stale-minor" "$(semver_classify 1.15.4 1.15.44)"
assert_eq "major gap" "stale-major" "$(semver_classify 6.0.3 7.0.2)"
assert_eq "already current (equal)" "current" "$(semver_classify 1.2.0 1.2.0)"
assert_eq "already current (proposed newer than lookup result)" "current" "$(semver_classify 2.0.0 1.9.0)"
assert_eq "lookup failed (empty latest)" "lookup-failed" "$(semver_classify 1.2.0 "")"

assert_eq "prerelease before release" "stale-minor" "$(semver_classify 1.2.3-rc.1 1.2.3)"
assert_eq "release after prerelease" "current" "$(semver_classify 1.2.3 1.2.3-rc.1)"
assert_eq "prerelease with metadata before release" "stale-minor" "$(semver_classify v1.2.3-rc.1+build 1.2.3+other)"
assert_eq "build metadata does not affect precedence" "current" "$(semver_classify 1.2.3+aaa 1.2.3+zzz)"
assert_eq "numeric prerelease identifiers" "stale-minor" "$(semver_classify 1.2.3-rc.2 1.2.3-rc.11)"
assert_eq "numeric identifier precedes alphanumeric" "stale-minor" "$(semver_classify 1.2.3-1 1.2.3-alpha)"
assert_eq "longer prerelease wins" "stale-minor" "$(semver_classify 1.2.3-alpha 1.2.3-alpha.1)"
assert_eq "core version dominates prerelease" "current" "$(semver_classify 2.0.0-rc.1 1.9.9)"
assert_eq "major prerelease gap" "stale-major" "$(semver_classify 1.9.9 2.0.0-rc.1)"
# shellcheck disable=SC2329 # Called by latest_docker through the sourced script.
curl() {
  printf '%s\n200' "$DOCKER_RESPONSE"
  printf '%s\n' "${!#}" > "$DOCKER_URL_FILE"
}
DOCKER_URL_FILE="$(mktemp)"
DOCKER_RESPONSE='{"results":[{"name":"latest"},{"name":"3.15.2"},{"name":"3.14.0"}]}'
actual="$(latest_docker library/python)"
assert_eq "docker ignores latest and selects a version" "3.15.2" "$actual"
assert_eq "docker version classification at latest boundary" "current" "$(semver_classify 3.15.2 "$actual")"
assert_eq "docker newer version remains detectable" "stale-minor" "$(semver_classify 3.15.1 "$actual")"
assert_eq "docker named namespace path" "https://hub.docker.com/v2/repositories/library/python/tags/?page_size=100&ordering=-last_updated" "$(cat "$DOCKER_URL_FILE")"
actual="$(latest_docker node)"
assert_eq "docker official image path" "https://hub.docker.com/v2/repositories/library/node/tags/?page_size=100&ordering=-last_updated" "$(cat "$DOCKER_URL_FILE")"
DOCKER_RESPONSE='{"results":[{"name":"3.15.2"},{"name":"latest"}]}'
assert_eq "docker version before latest is retained" "3.15.2" "$(latest_docker node)"
DOCKER_RESPONSE='{"results":[{"name":"latest"}]}'
assert_eq "docker latest alone cannot establish a version" "" "$(latest_docker node)"
assert_eq "docker latest alone produces lookup failure" "lookup-failed" "$(semver_classify 3.15.2 "$(latest_docker node)")"
rm -f "$DOCKER_URL_FILE"
unset -f curl

# --- latest_maven: pre-release must not win over stable, whatever the order ---
# shellcheck disable=SC2329 # Called by latest_maven through the sourced script.
curl() { printf '%s\n200' "$MAVEN_RESPONSE"; }
MAVEN_RESPONSE='{"response":{"docs":[{"v":"4.12.0"},{"v":"4.12.0-rc1"}]}}'
assert_eq "latest_maven: stable beats pre-release" "4.12.0" "$(latest_maven group:artifact)"
MAVEN_RESPONSE='{"response":{"docs":[{"v":"4.12.0-rc1"},{"v":"4.12.0"}]}}'
assert_eq "latest_maven: stable beats pre-release (reversed order)" "4.12.0" "$(latest_maven group:artifact)"
unset -f curl

# --- semver_classify: v-prefix normalization (github-actions tags) ---
assert_eq "v-prefixed proposed vs unprefixed newer latest -> stale-minor, not current" \
  "stale-minor" "$(semver_classify "v1.2.3" "1.2.4")"
assert_eq "same version, both v-prefixed -> current" \
  "current" "$(semver_classify "v1.2.3" "v1.2.3")"
assert_eq "same version, one v-prefixed -> current" \
  "current" "$(semver_classify "1.2.3" "v1.2.3")"

# --- _matching_package_rule: scoping the keyword match to the specific
# packageRule that targets the package, not the whole file ---
unrelated_rule_config='{
  "packageRules": [
    {
      "matchPackageNames": ["some-other-pkg"],
      "groupName": "unrelated group",
      "schedule": ["before 5am"]
    }
  ],
  "comment": "we also use typescript here, unrelated to the rule above"
}'
actual="$(_matching_package_rule "$unrelated_rule_config" "typescript")"
assert_eq "unrelated packageRule + incidental package mention -> no matching rule" "" "$actual"

matching_rule_config='{
  "packageRules": [
    {
      "matchPackageNames": ["typescript"],
      "matchUpdateTypes": ["major"]
    }
  ]
}'
actual="$(_matching_package_rule "$matching_rule_config" "typescript")"
assert_eq "packageRule with matchPackageNames targeting the package -> matching rule found" \
  "1" "$([[ -n "$actual" ]] && echo 1 || echo 0)"

# --- _matching_package_rule: matchPackagePatterns/packagePatterns must test
# the package name against each actual pattern, not degenerate into an
# always-true "pkg matches pkg" check regardless of pattern content ---
non_matching_pattern_config='{
  "packageRules": [
    {
      "matchPackagePatterns": ["^eslint"],
      "groupName": "eslint group"
    }
  ]
}'
actual="$(_matching_package_rule "$non_matching_pattern_config" "typescript")"
assert_eq "packageRule with matchPackagePatterns not matching the package -> no matching rule" "" "$actual"

matching_pattern_config='{
  "packageRules": [
    {
      "matchPackagePatterns": ["^type"],
      "groupName": "type group"
    }
  ]
}'
actual="$(_matching_package_rule "$matching_pattern_config" "typescript")"
assert_eq "packageRule with matchPackagePatterns matching the package -> matching rule found" \
  "1" "$([[ -n "$actual" ]] && echo 1 || echo 0)"

# --- check_explained_gap: end-to-end, gh stubbed ---
# Stubs `gh api repos/.../contents/renovate.json -q .content` to return the
# fixture config above (base64-encoded), and everything else (renovate.json5,
# .github/renovate.json(5), package.json, issue list) as a miss -- mirroring
# how a real 404 degrades under `2>/dev/null || true` in check_explained_gap.
# shellcheck disable=SC2329 # invoked indirectly by the code under test
gh() {
  if [[ "$1" == "api" && "$2" == *"contents/renovate.json" ]]; then
    base64 <<<"$STUB_RENOVATE_JSON_CONTENT"
    return 0
  fi
  return 1
}

STUB_RENOVATE_JSON_CONTENT="$unrelated_rule_config"
actual="$(check_explained_gap owner/repo typescript)"
assert_eq "check_explained_gap: unrelated packageRule + incidental mention -> not explained" "" "$actual"

STUB_RENOVATE_JSON_CONTENT="$matching_rule_config"
actual="$(check_explained_gap owner/repo typescript)"
assert_eq "check_explained_gap: packageRule scoped to the package + keyword -> explained" "1" \
  "$([[ -n "$actual" ]] && echo 1 || echo 0)"

unset -f gh

# --- latest_github_actions: literal "null" from jq becomes empty ---
# shellcheck disable=SC2329 # invoked indirectly by the code under test
gh() { printf '%s\n' "$GH_ACTIONS_RESPONSE"; }
GH_ACTIONS_RESPONSE="null"
assert_eq "latest_github_actions: literal 'null' becomes empty" "" "$(latest_github_actions owner/repo)"
GH_ACTIONS_RESPONSE="v4.2.1"
assert_eq "latest_github_actions: normal tag passes through" "v4.2.1" "$(latest_github_actions owner/repo)"
unset -f gh

if [[ $fail -eq 1 ]]; then
  echo "--- one or more tests FAILED ---"
  exit 1
fi
echo "--- all tests passed ---"
