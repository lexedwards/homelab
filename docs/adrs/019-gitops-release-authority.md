---
name: Separate release writes from reviewed configuration
status: accepted
---

# Separate release writes from reviewed configuration

## Context

An approved application build should advance its release pin without a second
review. A GitHub App's Contents permission applies to the repository, so the
permission alone cannot confine an automated write to a pin file on `main`.
Argo CD cannot use two revisions of one Git repository for a Helm chart and its
external values.

## Decision

Keep deployment configuration and chart source on reviewed `main`. Publish
the reviewed Helm chart to GHCR and select it by OCI digest. Give a dedicated
writer permission to update a separate protected release ref, with no bypass
on `main`. Use the release ref only as the source of the chart's image digest.
Report the observed rollout to GitHub with a separate Checks-write identity.

## Consequences

- A release write is a conditional change to one pin. The branch rules
  protect reviewed configuration independently of the writer's code. The
  writer is still trusted to restrict its changes within the release ref;
  GitHub does not enforce the file contract.
- Changing a chart takes a reviewed configuration change and a new immutable
  chart package. A review can trace a running image back to both the chart
  digest and the release commit.
- GitHub CI can verify artifacts and publish pins without cluster credentials.
  The in-cluster reporter uses a different key and cannot publish release pins.
  Sync and health evidence must refer to the same two source revisions and
  match the observed workload before it can inform a correction.
- Enabling the writer requires explicit repository rules and credential
  provisioning. Installing the Kubernetes runtime does not grant either.
