# Linux runner routing

**No existing Linux job migrates.** Every conditional runner choice starts
with a literal false, and the reusable workflow skips its approval step.
Repository variables and approvals cannot activate the proposal. Existing
hosted triggers, including previews and publishing, still apply.

## Proposed policy

Each workflow adds a hosted route job. The original jobs keep their hosted
fallback and their original dependencies. The route job can add latency.
Failure or missing approval selects the hosted runner. An infrastructure
failure can still affect the overall workflow result. An unavailable runner
after assignment would queue the job without automatic hosted failover.

Keep PRs, forks, arbitrary dispatches, tag resumes, reruns and unverifiable
revisions hosted. Only consider reviewed first attempts on protected main.
Require the exact repository, caller, event and workflow SHA. Approve schedules
and input-free manual runs separately. For releases, require a matching
successful Verify push or an explicit dry run at that exact SHA. Unexpected
resumes must stop before an isolated checkout of the tag. Preserve the
original hosted release path and all Mac and Windows runner choices.

## Before any activation

- Obtain independent approval for narrowly scoped group access to the pinned
  callers. Keep the current smoke-only and public repository restrictions.
  A label or an editable workflow cannot secure a runner.
- Independently verify the source, toolchain, action pins, dependencies,
  image and artifact producers. The review digest only passes a format check.
  A fleet variable cannot attest the worker. Bind review to a single run,
  enforce expiry and revocation, and prevent replay.
- Use disposable isolated workers or verify full reprovisioning between jobs.
  Separate build, container, release and write access. Isolate caches, network,
  workspaces, credentials and OIDC. Cache prefixes do not authenticate inputs.
- Verify runner architecture, installed tools, disk, privilege assumptions,
  matrix capacity and timeouts. Test failure, cancellation, artifact integrity
  and release behavior under native Actions before any source change to enable
  routing. Local expression models cannot establish those guarantees.
