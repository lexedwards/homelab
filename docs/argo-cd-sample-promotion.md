# Argo CD sample promotion

Homelab verifies one producer build before it changes
`refs/heads/release-pins:digests/argo-cd-sample.digest`. The file contains one
lowercase `sha256:` digest and a newline. The reviewed OCI chart selects the
image repository; the release ref supplies only its digest. The workflow has
no cluster credentials and does not report deployment health or roll back.

## Before activation

Merging the [workflow][workflow] does not enable it. Keep the repository
variable `ARGO_CD_SAMPLE_PROMOTION_ENABLED` unset until an operator approves
activation and completes these checks:

1. Pin `PRODUCER_REPO`, `PRODUCER_WORKFLOW` (the filename under
   `.github/workflows/`), and `PRODUCER_IMAGE` as literals in a reviewed
   workflow change. The public producer repository and public GHCR image
   must be readable with the verifier's read-only permissions. Match the image
   repository exactly to the one in the reviewed OCI chart. Protect the
   producer's `main` from direct and forced writes, and require review of the
   publisher and its inputs.
2. Seed `release-pins` with a known, verified build of that image. Use a
   signed commit whose tree contains only `digests/argo-cd-sample.digest`
   (a regular, non-executable file). Add the metadata below as the final
   paragraph of its commit message. The digest, source and image must
   agree. The writer does not create the ref or repair an unexpected tree.
3. Verify effective GitHub rules. Homelab `main` must require reviewed PRs
   with no writer bypass. Protect `release-pins` against deletion and force
   pushes, require signed commits without a writer bypass for those
   requirements, and allow only the dedicated writer App to update that
   exact ref. Restrict App writes to other refs and tags separately:
   GitHub's Contents permission is repository-wide, not branch- or file-wide.
4. Install the dedicated GitHub App on Homelab only, with Contents write
   and no Checks write. Create the `argo-cd-sample-promotion` GitHub
   environment with a deployment branch rule for `main` only and no tag
   rule. Put `ARGO_CD_SAMPLE_WRITER_CLIENT_ID` in its variables and
   `ARGO_CD_SAMPLE_WRITER_PRIVATE_KEY` **only** in its environment secrets.
   The workflow mints a repository-scoped installation token after
   verification and exposes it only to the final writer step. Keep this App
   separate from the health reporter and do not grant it cluster access.

A promotion writes the following commit metadata. Use the verified seed
build's values when bootstrapping:

```text
Source-Repository: OWNER/REPO
Source-Ref: refs/heads/main
Source-SHA: FULL_SOURCE_COMMIT_SHA
Source-Run: https://github.com/OWNER/REPO/actions/runs/RUN_ID/attempts/ATTEMPT
Promoted-Image: ghcr.io/OWNER/IMAGE@sha256:DIGEST
```

## Producer contract

Use a GitHub-hosted runner in the selected workflow, triggered by `push` to
`main`. Build the triggering commit, push the image to GHCR at
`sha-<full-source-SHA>`, and capture the pushed manifest digest. Publish a
single `linux/amd64` manifest. An OCI index is unsuitable for this sample:
the reporter verifies the running manifest digest directly.

Publish GitHub artifact attestations from that workflow attempt: SLSA v1
provenance and an SPDX 2.3 SBOM (`https://spdx.dev/Document/v2.3`). Use the
exact `ghcr.io/OWNER/IMAGE` subject name and the pushed `sha256:` digest for
both. Build, push and attestations must all succeed
for the workflow run to succeed. Do not assign publisher credentials to
untrusted jobs or treat `continue-on-error` as a release gate.

The tag is only for discovery. The verifier uses the image by digest with
`gh attestation verify`. It checks the signer workflow on `main`, source
repository, ref and SHA, then checks the exact image name and digest in each
verified statement. The GitHub-issued certificate must also identify the
successful push run **and attempt**. An earlier attempt or a different
artifact cannot authorize a write.

## Run and diagnose

After separate activation approval, set `ARGO_CD_SAMPLE_PROMOTION_ENABLED`
to `true`. The verifier runs twice an hour. To run it sooner, dispatch
**Argo CD sample promotion** with `main` selected; there are no dispatch inputs.
GitHub may delay scheduled runs. Dispatching another branch or rerunning an
old Homelab revision cannot write.

An incomplete or absent build and an already pinned digest are no-ops. The
workflow fails without writing if the selected build failed, verification
failed, or the release state is unexpected. It will not replace a pin with
a different digest built from the same source SHA or from a source that does
not descend from the previous promoted source.

The writer rechecks the Homelab and producer revisions and the build attempt
before writing. GitHub rejects a changed release tip through
`expectedHeadOid`; the workflow does not retry on conflict. Producer `main`
and the source build are in a separate repository, so their checks cannot
be atomic with the Homelab write. A newer successful build can be picked up
on the next run. Check the Actions log for the exact verified release commit
or the reason for no write. For ambiguous API failures, read the authenticated
release head before rerunning.

To stop new promotions, unset the activation variable. Cancel any runs
already in progress. This does not change the current release pin.

## Local checks

```bash
python3 -B -m unittest discover -s .github/scripts -p test_argo_cd_sample_promotion.py -v
```

The tests simulate GitHub and GHCR boundaries. They check single-file writes,
attestation binding, failed builds, replay, stale concurrent writes and
unexpected release state without any credentials. They do not prove the
production App grants or producer access; verify those separately before
activation.

In an authorized disposable repository, use the same script from reviewed
`main`. Change the workflow's repository guard and `PROMOTION_REPOSITORY`
literal to the disposable repository. Set the three producer literals to the
signed fixture producer. Use only fixture-scoped App credentials and a
protected `release-pins` tree with the same one-file schema. The producer SHA
is read from its current `main`; do not supply it as a dispatch input.

[workflow]: ../.github/workflows/argo-cd-sample-promotion.yml
