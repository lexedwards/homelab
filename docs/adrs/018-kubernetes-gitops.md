---
name: Reconcile application releases with Argo CD
status: accepted
---

# Reconcile application releases with Argo CD

## Context

The homelab needs a private view of application health, diffs and sync status.
Maintainers need to trace each running release to a reviewed Git change without
giving CI cluster credentials.

## Decision

Use Argo CD to reconcile enrolled applications from the homelab repository.
OpenTofu retains ownership of the platform installation. Choose Argo CD over
Flux for the operator's familiar health, diff and sync views.

## Consequences

- Argo CD [renders Helm charts][helm]. It owns the resulting application
  resources without creating a Helm release for each application. Flux's Helm
  controller can remediate a failed Helm release; that mechanism does not
  apply to Argo CD.
- Correct an unsuccessful deployment by changing the desired release in Git.
  With [automated sync][sync], a cluster-side rollback would diverge from
  Git and does not change the release the controller is meant to deploy.
- Enrolment requires an explicit destination and resource grant. Installing
  the controller does not hand over existing workloads.

[helm]: https://argo-cd.readthedocs.io/en/stable/user-guide/helm/
[sync]: https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/
