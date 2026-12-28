---
name: Keep private application releases in a private delivery repository
status: accepted
---

# Keep private application releases in a private delivery repository

## Context

A branch in a public repository exposes its commits, rollout checks and
workflow logs. A branch in the application repository would give the release
writer access to source and put deployment credentials in the build system.
[Argo CD recommends separating source and configuration][argo].

## Decision

For private applications such as Talos Sentinel, use a private delivery
repository for release pins, privileged workflows and rollout checks.
This changes the repository boundary in [ADR 018][platform] and the
protected-ref assumption in [ADR 019][authority] for private releases only.
Keep platform configuration and reusable automation here, and pin that
automation to a reviewed commit in the private workflow.

## Consequences

- The existing sample keeps its own branch, writer and protection requirements.
  The private writer has no write grant here or in the application repository.
- The private workflow verifies signed build evidence before conditionally
  advancing one image digest. Chart selection still requires separate review.
  Argo CD reads the pin; a separate in-cluster identity reports health on the
  exact release commit. Only a confirmed failure with a compatible healthy
  predecessor can trigger a Git correction.
- [Contents permission][permissions] covers the repository. A conditional
  write protects against a stale tip, but another writer could bypass the
  workflow. Argo CD follows the branch without rechecking build evidence.
  Trust is therefore limited by who can change the private repository and
  its workflows. Review that boundary before adding another application.

[argo]: https://argo-cd.readthedocs.io/en/stable/user-guide/best_practices/
[platform]: 018-kubernetes-gitops.md
[authority]: 019-gitops-release-authority.md
[permissions]: https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app
