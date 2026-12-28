# Fork-PR Approval Gate

Fix PRs are pushed from the workflow's own fork account (the default `gh` login). Some target repos hold CI at the GitHub Actions environment `fork-pr-build` whose reviewer is a separate approver account. The default `gh` login cannot approve it (`current_user_can_approve=false`). If the user has authorized it, approve with that account's credential, stored as a separate gh config directory named by `$RENOVATE_APPROVER_GH_CONFIG_DIR`. There is no default: if the variable is unset or empty, or the user has not authorized it, do not approve; it is a human action. Never guess or search for a directory.

## Rules

0. **HARD RULE (user)**: the approver credential may be used ONLY to approve the `fork-pr-build` `pending_deployments`, plus the read-only calls strictly needed to find the waiting run/environment id (e.g. listing waiting runs by head SHA). Never for anything else: no merging, no review/approval of PRs, no comments, no pushes, no PR edits/ready/draft changes, no issues, no settings, no reading other data, and never by sub-agents. The orchestrator itself must not use it outside this gate.

1. Set `GH_CONFIG_DIR="${RENOVATE_APPROVER_GH_CONFIG_DIR:?}"` only as a per-command prefix. Never export it, never edit the user's env/config, never print tokens, never look for credentials anywhere except that directory.
2. Approve ONLY runs whose `head_sha` is a commit of one of our own fix PRs (authored by the workflow's own fork account, produced by this workflow; commits from `gh api repos/<o>/<r>/pulls/<n>/commits`, including the current `headRefOid`). Never approve other people's PRs.
3. Approve only after the diff passed the usual gates (no `skipLibCheck`, cooldown/72h rule, durable fixes, pre-PR review gate), because approval executes the PR's code.
4. The PR is marked ready before the gate is approved (CI state is not a ready condition). After approving, re-check `gh pr checks`; if CI fails, `gh pr ready --undo` and rework.
5. A new push (rework, conflict-fixer rebase) creates a new run that needs a new approval: re-run the procedure.
6. Mention every approval in the final report.

## Stale waiting runs block the current head

After a new push, the new head's run (e.g. Docker) can sit in status `pending` (not `waiting`) with no pending deployment, because an OLDER waiting run of the same PR (earlier head SHA, still awaiting `fork-pr-build` approval) occupies the workflow's concurrency group; the bot's "Waiting for environment approval" comment links to that older run (seen on twitter-accounts-classifier#425, discord-agent-pilot#88, random-photo-server#103). So list waiting runs for EVERY commit SHA of the PR, approve those (same credential, same approval-only restriction), then re-check for the newly promoted run for the current head and approve it too.

## Procedure

```bash
for sha in $(gh api repos/<o>/<r>/pulls/<n>/commits --paginate -q '.[].sha'); do   # every commit of the PR, not only the head
GH_CONFIG_DIR="${RENOVATE_APPROVER_GH_CONFIG_DIR:?}" gh api "repos/<o>/<r>/actions/runs?status=waiting&head_sha=$sha" -q '.workflow_runs[].id'
done   # then repeat once more for the newly promoted run of the current head
# per run id:
GH_CONFIG_DIR="${RENOVATE_APPROVER_GH_CONFIG_DIR:?}" gh api repos/<o>/<r>/actions/runs/<id>/pending_deployments
# approve only environments named fork-pr-build:
GH_CONFIG_DIR="${RENOVATE_APPROVER_GH_CONFIG_DIR:?}" gh api -X POST repos/<o>/<r>/actions/runs/<id>/pending_deployments -F "environment_ids[]=<env id>" -f state=approved -f comment="approved by renovate-maintain orchestrator"
```
