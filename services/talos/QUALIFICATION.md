# Qualify private Talos intake

Use this procedure during an approved maintenance window, before real
deliveries start. Keep the evidence in the private deployment record.
Use a trusted operator context and a separately approved private sender.
The sender needs the reviewed Talos `scripts/send-webhook`, its example
payloads, Bash, Python 3, curl and a temporary signing secret. Give it no
database credentials or access to the receiver's OpenBao record.

## Check the release

1. Confirm the cluster and namespace with the operator. Review each
   [saved plan][runtime] privately and obtain approval before applying
   it. Stop on unexpected replacements, wider access or a changed plan.
   Keep the release writer paused. Check the sample before and after
   changing the shared [Argo CD registration][argo].
2. Follow the private release procedure. Verify the reviewed source,
   successful build attempt, signed evidence, image manifest digest and
   separately approved chart digest. Check the starting database schema
   and migration path before the first sync. Confirm uncached pulls,
   eligible workers, CSI isolation, verified TLS and [network policy][access].
3. Inspect the paused Application diff. Expect only the Talos Deployment
   and ClusterIP Service. Confirm both source revisions, the release file
   and rendered image. Under rollout approval, sync and wait for
   `Synced` and `Healthy`. Check the [reporter evidence][reporter] on the
   exact release commit. Stop if the App identity, image, chart, release
   SHA or running pod differs. Save the Check ID, `observed_at`,
   conclusion and pod UID now and after restart. The reporter can update
   the same Check in place.
4. After the first migration, verify the [observer grants][observer].
   Confirm a signed exchange on the current policy revision before
   enabling writes. Keep automatic correction off until its exercise.

Use these read-only checks in the approved context:

```bash
kubectl -n argocd get application talos \
  -o jsonpath='{.status.sync.status}{" "}{.status.health.status}{" "}{.status.sync.revisions}{"\n"}'
kubectl -n talos get service talos -o jsonpath='{.spec.type}{"\n"}'
kubectl -n talos get pods -l app.kubernetes.io/instance=talos \
  -o custom-columns='POD:.metadata.name,UID:.metadata.uid,READY:.status.containerStatuses[0].ready,IMAGE:.status.containerStatuses[0].imageID'
```

## Replay one revision

Use a new synthetic repository ID, pull request number and 40-character
lowercase hexadecimal head SHA. Use an approved installation ID. In a
private scratch directory on the sender, adapt the opened example as
`opened.json`. Make `closed.json` from it with action `closed` and a
different head SHA. Make `invalid.json` from the opened example with a
third head SHA. Distinct heads make accidental acceptance visible.

On the operator host, set `POD` to the single ready pod name. Record the
baseline privately. Confirm none of the test revisions already exists.

```bash
kubectl -n talos exec "$POD" -c talos -- /usr/local/bin/talos reviews
```

On the sender, set `SECRET_FILE` to the approved signing file and
`WRONG_FILE` to a separate file of unrelated random bytes. Disable shell
tracing. Run each command separately and check its reply before continuing.

```bash
url=http://talos.talos.svc:8080/webhooks/github
scripts/send-webhook --url "$url" --secret-file "$SECRET_FILE" opened.json
scripts/send-webhook --url "$url" --secret-file "$SECRET_FILE" opened.json
scripts/send-webhook --url "$url" --secret-file "$SECRET_FILE" closed.json
scripts/send-webhook --url "$url" --secret-file "$WRONG_FILE" invalid.json
```

| Request | Expected response | Change to pending reviews |
| --- | --- | --- |
| Opened | `202 accepted` | One new review |
| Same revision, new delivery UUID | `200 duplicate` | Same review, two deliveries |
| Closed | `200 ignored` | None |
| Wrong signature | `401 invalid_signature` and nonzero sender exit | None |

Run `talos reviews` again. Match the review ID, repository, PR, head
and delivery count. Check stderr in the log store and search Tempo for
service `talos` and `talos.webhook.outcome` in the test interval. Record
trace IDs for each outcome. Use timestamps for unauthenticated requests.
Stop if logs or traces contain payloads, credentials or signatures.

## Prove durability

Pause the sender. Confirm the approved restart window allows a brief
interruption with one replica. Have the operator replace only the recorded
pod after checking its UID and controller. Wait for the replacement to
be ready. Repeat the release checks with a **new pod UID** and unchanged
release, chart and image. Require a fresh successful Check for that pod.

Repeat all four requests unchanged. Both opened requests must now return
`200 duplicate`. Expect the original review ID, four distinct deliveries
and no other new reviews. Check logs and traces again.

## Exercise recovery and close

Use the separately approved recovery scenario. Verify the writer stops
on inconclusive evidence and record the unchanged tip. For a live
correction, require two fresh matching terminal failures, a verified
healthy parent and a new signed schema proof. Verify one signed child
of the failed release, only the previous digest restored, no replay and
fresh health on that child. Never reverse database migrations. If a
safe live correction is unavailable, link the isolated failure rehearsal
and record exactly which live steps remain unproved.

On any mismatch, pause the sender and writer, inspect outstanding jobs
and compare the branch with the running release before retrying. Pause
automatic sync if necessary. Preserve the database and release history.
Escalate incompatible schema changes to the database operator.

Remove temporary sender access, files and credentials. Coordinate secret
rotation and pod replacement before admitting real traffic. Retain the
synthetic record for audit unless the database operator approves cleanup.
Record redacted revisions, digests, build attempt, Argo state, Check IDs,
pod UIDs, HTTP outcomes, review counts, trace IDs, recovery result and
outstanding gates. Exclude raw plans, payloads and unrelated review rows.

[runtime]: README.md#enroll-after-authorization
[access]: README.md#qualify-private-access
[argo]: ../kubernetes/ARGO-CD.md#allow-the-talos-destination
[reporter]: ../kubernetes/ARGO-CD.md#verify-talos-rollout-evidence
[observer]: ../postgresql/README.md#enroll-the-talos-schema-observer
