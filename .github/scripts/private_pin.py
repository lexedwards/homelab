"""Conditional image pin transaction for a trusted private policy caller."""

from dataclasses import dataclass
import json

from private_release import latest_release

from argo_cd_sample_promotion import (
    DIGEST, RELEASE, REPOSITORY, SHA, GitHub, command, pin_change, release_state,
    require, require_descendant, successful_build, validate,
)


IDENTITY = """
query($owner: String!, $name: String!, $oid: GitObjectID!) {
  repository(owner: $owner, name: $name) {
    object(oid: $oid) {
      ... on Commit {
        oid
        signature { isValid wasSignedByGitHub }
        author { user { databaseId } }
      }
    }
  }
}
"""


class DeliveryReader(GitHub):
    def writer_id(self, repo, sha):
        owner, name = repo.split("/")
        variables = {"owner": owner, "name": name, "oid": sha}
        reason = "Cannot confirm GitHub-signed release writer."
        response = json.loads(command(
            ["gh", "api", "--hostname", "github.com", "graphql", "--input", "-"],
            reason, token=self.token, input=json.dumps({"query": IDENTITY, "variables": variables}),
        ))
        require(not response.get("errors"), reason)
        commit = response["data"]["repository"]["object"]
        signature = commit["signature"] or {}
        require(commit["oid"] == sha and signature.get("isValid") is True
                and signature.get("wasSignedByGitHub") is True, reason)
        author = commit.get("author") or {}
        user = author.get("user") or {}
        writer = user.get("databaseId")
        require(type(writer) is int and writer > 0, reason)
        return writer


@dataclass(frozen=True)
class Destination:
    repo: str
    app: str
    main: str
    seed: str
    writer_user_id: int

    def __post_init__(self):
        validate(REPOSITORY, self.repo, "Invalid delivery repository.")
        validate(r"[a-z0-9][a-z0-9-]*", self.app, "Invalid application.")
        validate(SHA, self.main, "Invalid policy revision.")
        validate(SHA, self.seed, "Invalid reviewed seed.")
        require(type(self.writer_user_id) is int and self.writer_user_id > 0, "Invalid writer bot user ID.")

    @property
    def pin(self):
        return f"digests/{self.app}.digest"

    def inspect(self, reader, producer, head, expected_message=None):
        validate(SHA, head, "Invalid release revision.")
        require(reader.head(self.repo, RELEASE) == head, "Release tip changed.")
        return self.revision(reader, producer, head, expected_message)

    def revision(self, reader, producer, head, expected_message=None):
        validate(SHA, head, "Invalid release revision.")
        state = release_state(reader, self.repo, producer, head, pin=self.pin, expected_message=expected_message,
                              restore=f"Restore {self.app} image")
        parent = state.recovery_parent()
        if head == self.seed:
            require(parent is None, "Expected an independent seed.")
        else:
            require(parent is not None and reader.writer_id(self.repo, head) == self.writer_user_id,
                    "Unexpected release root or writer.")
            reason = "Release is not a descendant of the reviewed seed."
            ancestry = reader.get(f"repos/{self.repo}/compare/{self.seed}...{head}?per_page=1", reason)
            require(ancestry["status"] == "ahead", reason)
        return state


def promote(reader, source, mint_writer, target, producer, head, build, digest, authorize):
    """Require fresh caller approval of build evidence, rollout and migration compatibility."""
    require(target.repo.lower() != producer.repo.lower(), "Delivery must be separate from the producer.")
    validate(DIGEST, digest, "Invalid image digest.")
    current = target.inspect(reader, producer, head)
    require(current.digest != digest, "Image already pinned.")
    require_descendant(source, producer, current.source, build.sha)
    if current.rejected_source:
        require_descendant(source, producer, current.rejected_source, build.sha, rejected=True)
    change = pin_change(target.repo, head, producer, build, digest, f"Promote {target.app} image", pin=target.pin)
    require(authorize(current, build, digest) is True, "Missing current promotion approval.")
    require(successful_build(source, producer, build.sha) == build, "Producer attempt changed.")
    require(latest_release(source, producer) == build.sha, "Producer release changed.")
    return _submit(reader, mint_writer, target, producer, change, build, digest, None)


def correct(reader, source, mint_writer, target, producer, failed, prior, authorize):
    """The caller verifies both artifacts, rollout observations and schema before granting a writer."""
    require(target.repo.lower() != producer.repo.lower(), "Delivery must be separate from the producer.")
    current = target.inspect(reader, producer, failed.sha)
    require(current == failed and current.rejected_source is None and current.recovery_parent() == prior.sha,
            "Expected a failed promotion and its direct parent.")
    previous = target.revision(reader, producer, prior.sha)
    require(previous == prior and previous.digest != current.digest, "Unexpected predecessor.")
    require_descendant(source, producer, previous.source, current.source)
    if previous.rejected_source:
        require_descendant(source, producer, previous.rejected_source, current.source, rejected=True)
    change = pin_change(target.repo, current.sha, producer, previous.build, previous.digest,
                        f"Restore {target.app} image", (
                            f"Recovery-Failed-Release: {current.sha}",
                            f"Recovery-Rejected-Source: {current.source}",
                            f"Recovery-Restored-Release: {previous.sha}",
                        ), pin=target.pin)
    require(authorize(current, previous) is True, "Missing current correction approval.")
    for release in (previous, current):
        require(successful_build(source, producer, release.source) == release.build, "Producer attempt changed.")
    return _submit(reader, mint_writer, target, producer, change, previous.build, previous.digest, current.source)


def _submit(reader, mint_writer, target, producer, change, build, digest, rejected):
    head = change["expectedHeadOid"]
    message = change["message"]["headline"] + "\n\n" + change["message"]["body"]
    require(reader.head(target.repo, "main") == target.main, "Delivery policy changed.")
    require(reader.head(target.repo, RELEASE) == head, "Release changed.")
    child = mint_writer().conditional_commit(change)

    written = target.inspect(reader, producer, child, message)
    require(written.parents == [head] and written.build == build and written.digest == digest
            and written.rejected_source == rejected
            and reader.head(target.repo, RELEASE) == child, "Cannot confirm release; inspect before retrying.")
    return child
