#!/usr/bin/env bash
# Runs every test file and exits non-zero if any fails or times out.
# BASH_ENV is cleared so shell activation hooks (e.g. mise) cannot reorder
# PATH ahead of the stubs; each file is bounded by TEST_TIMEOUT seconds.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_TIMEOUT="${TEST_TIMEOUT:-60}"

failed=()
for t in "$DIR"/tests/test-*.sh "$DIR"/test-*.sh; do
  name="${t#"$DIR"/}"
  echo "=== $name"
  timeout "$TEST_TIMEOUT" env -u BASH_ENV bash "$t"
  rc=$?
  if [[ $rc -eq 124 ]]; then
    echo "TIMEOUT: $name exceeded ${TEST_TIMEOUT}s" >&2
    failed+=("$name")
  elif [[ $rc -ne 0 ]]; then
    echo "FAILED: $name (exit $rc)" >&2
    failed+=("$name")
  fi
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "--- ${#failed[@]} test file(s) failed: ${failed[*]} ---" >&2
  exit 1
fi
echo "--- all test files passed ---"
