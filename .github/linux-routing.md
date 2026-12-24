# Linux runner proposal for zembed

All Linux jobs stay on GitHub-hosted runners. Self-hosted routing is disabled and has no
approved revisions. No workflow accepts a runner selector or an opt-in flag.

## Candidate

A separate self-hosted check could repeat the **Verify / verify** matrix for vetted commits.
Keep the hosted checks authoritative and keep self-hosted artifacts and caches out
of the release path. A failed or missing trust check skips only the self-hosted check.

## Admission before runner allocation

Use a trusted control path outside the revision under test. Require every
condition below before routing to dedicated self-hosted workers. Keep the smoke group excluded.

- Match the exact repository ID and wevm/zembed name, job, pinned workflow
  identity and approved workflow SHA. Restrict access independently of the
  workflow code. A runner label alone cannot enforce this.
- Accept only an ordinary push to the protected branch refs/heads/main.
  Verify enforced review rules and bypass restrictions. Reject forced or
  deleted refs and require the event SHA to match the push after SHA.
- Require independent approval for that source SHA, workflow SHA, dependency
  digests and run attempt. Check out that exact SHA without input overrides.
  Reject stale approvals, missing data and unreviewed reruns.

Keep PRs, forks, merge queues, tag pushes, schedules, manual dispatches and
workflow_run events hosted. A dispatch can select another ref. A release
can check out an input ref or an upstream SHA.

## Conditions before enabling self-hosted checks

1. Obtain separate approval for narrowly scoped repository and workflow
   access. The current group permits only pinned smoke workflows and excludes
   public repositories. Keep self-hosted routing disabled while that policy applies.
2. Review all executable inputs, including local actions, scripts, fixtures,
   tests and transitive dependencies. Pin actions to full reviewed SHAs,
   verify tool downloads and image digests, and replace privileged runtime
   installation with a vetted image.
3. Use fresh isolated capacity or independently verify full reprovisioning
   between jobs. Persistent workspace, credentials and cache state can cross
   trust boundaries. Exclude untrusted artifacts and caches, restrict network
   and host access, and verify Linux x64 tool and resource compatibility.
4. Use read-only permissions, disable persisted checkout credentials and
   withhold publishing rights, secrets and OIDC. Review any installer token use.
