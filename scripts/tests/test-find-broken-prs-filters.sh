#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
chmod +x "$DIR/stubs/gh"

args_file=$(mktemp)
trap 'rm -f "$args_file"' EXIT

# Prints the argv that find-broken-prs.sh passed to `gh search prs`.
# BASH_ENV and the RENOVATE_MAINTAIN_* overrides are cleared so neither the
# developer's shell setup nor local config can change the stub or the defaults.
search_args() {
  : >"$args_file"
  env -u BASH_ENV -u RENOVATE_MAINTAIN_ORGS -u RENOVATE_MAINTAIN_DEFAULT_ASSIGNEE \
    PATH="$DIR/stubs:$PATH" GH_STUB_SEARCH_ARGS_FILE="$args_file" \
    bash "$DIR/../find-broken-prs.sh" "$@" >/dev/null
  if [[ ! -s "$args_file" ]]; then
    echo "FAIL: stub gh was not called (the real gh may have been used)" >&2
    exit 1
  fi
  cat "$args_file"
}

# --repo/--assignee are passed through, and --repo suppresses --owner.
actual_args=$(search_args --assignee book000 --repo book000/EventFinder)
if [[ "$actual_args" == *"--repo book000/EventFinder"* && "$actual_args" == *"--assignee book000"* \
      && "$actual_args" != *"--owner"* ]]; then
  echo "PASS: find-broken-prs.sh passes --repo/--assignee through to gh search prs and skips --owner"
else
  echo "FAIL: find-broken-prs.sh did not pass --repo/--assignee correctly"
  echo "  actual gh search prs args: $actual_args"
  exit 1
fi

# Without --repo, every default org is searched; omitting --assignee defaults to book000.
actual_args=$(search_args)
if [[ "$actual_args" == *"--owner book000 --owner tomacheese --owner jaoafa"* \
      && "$actual_args" == *"--assignee book000"* ]]; then
  echo "PASS: find-broken-prs.sh searches the default orgs and defaults --assignee to book000"
else
  echo "FAIL: find-broken-prs.sh did not apply the default orgs/assignee"
  echo "  actual gh search prs args: $actual_args"
  exit 1
fi

# --assignee "" explicitly disables the assignee filter.
actual_args=$(search_args --assignee "")
if [[ "$actual_args" != *"--assignee"* ]]; then
  echo "PASS: find-broken-prs.sh --assignee \"\" disables the assignee filter"
else
  echo "FAIL: find-broken-prs.sh --assignee \"\" still applied a filter"
  echo "  actual gh search prs args: $actual_args"
  exit 1
fi
