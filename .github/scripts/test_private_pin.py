import base64
import json
import unittest
from unittest.mock import Mock, patch

from argo_cd_sample_promotion import Build, Producer, Rejected
from private_pin import DeliveryReader, Destination, promote


PRODUCER = Producer("example/app", "build.yml", "ghcr.io/example/app")
TARGET = Destination("example/delivery", "app", "a" * 40, "b" * 40, 123)
BUILD = Build("c" * 40, 42, 2)
OLD = "sha256:" + "1" * 64
NEW = "sha256:" + "2" * 64
CHILD = "d" * 40


class Delivery(DeliveryReader):
    def __init__(self):
        super().__init__("fixture")
        self.tip = TARGET.seed
        self.parents = []
        self.message = (
            "Seed\n\nSource-Repository: example/app\nSource-Ref: refs/heads/main\n"
            f"Source-SHA: {'e' * 40}\nSource-Run: https://github.com/example/app/actions/runs/41/attempts/1\n"
            f"Promoted-Image: ghcr.io/example/app@{OLD}"
        )
        self.blob = base64.b64encode(f"{OLD}\n".encode()).decode()
        self.extra = []
        self.signed = True
        self.identity = {
            "oid": CHILD,
            "signature": {"isValid": True, "wasSignedByGitHub": True},
            "author": {"user": {"databaseId": 123}},
        }
        self.errors = []
        self.ancestry = "ahead"
        self.main = TARGET.main
        self.writes = []

    def head(self, repo, branch):
        return {"main": self.main, "release-pins": self.tip}[branch]

    def get(self, route, reason):
        if route == f"repos/example/delivery/compare/{TARGET.seed}...{self.tip}?per_page=1":
            return {"status": self.ancestry}
        tree, blob = "f" * 40, "0" * 40
        return {
            f"commits/{self.tip}": dict(sha=self.tip, tree={"sha": tree}, message=self.message,
                parents=self.parents, verification=dict(verified=self.signed, reason="valid")),
            f"trees/{tree}?recursive=1": dict(sha=tree, truncated=False, tree=[
                dict(path="digests", mode="040000", type="tree"),
                dict(path="digests/app.digest", mode="100644", type="blob", sha=blob),
                *self.extra,
            ]),
            f"blobs/{blob}": dict(sha=blob, encoding="base64", content=self.blob),
        }[route.removeprefix("repos/example/delivery/git/")]

    def conditional_commit(self, change):
        self.writes.append(change)
        if change["expectedHeadOid"] != self.tip:
            raise Rejected("stale")
        self.parents = [{"sha": self.tip}]
        self.tip = CHILD
        self.message = change["message"]["headline"] + "\n\n" + change["message"]["body"]
        self.blob = change["fileChanges"]["additions"][0]["contents"]
        return CHILD


class Transaction(unittest.TestCase):
    def setUp(self):
        self.delivery = Delivery()
        self.enterContext(patch("private_pin.command", side_effect=self.graphql))
        self.source = Mock()
        self.source.head.return_value = BUILD.sha
        self.run = dict(id=42, run_attempt=2, head_sha=BUILD.sha, head_branch="main", event="push",
                        repository={"full_name": PRODUCER.repo}, head_repository={"full_name": PRODUCER.repo},
                        path=PRODUCER.workflow_path, status="completed", conclusion="success")
        self.compare = {"status": "ahead"}
        self.source.get.side_effect = lambda route, reason: (
            self.compare if "/compare/" in route else {"total_count": 1, "workflow_runs": [self.run]}
        )
        self.authorize = Mock(return_value=True)
        self.mint = Mock(return_value=self.delivery)

    def graphql(self, args, reason, *, token, input):
        self.assertEqual(json.loads(input)["variables"], {"owner": "example", "name": "delivery", "oid": CHILD})
        return json.dumps({"data": {"repository": {"object": self.delivery.identity}}, "errors": self.delivery.errors})

    def promote(self):
        return promote(self.delivery, self.source, self.mint, TARGET, PRODUCER,
                       TARGET.seed, BUILD, NEW, self.authorize)

    def test_only_one_digest_on_expected_parent(self):
        self.assertEqual(self.promote(), CHILD)
        change, = self.delivery.writes
        self.assertEqual(change["branch"], {"repositoryNameWithOwner": "example/delivery", "branchName": "release-pins"})
        self.assertEqual(change["expectedHeadOid"], TARGET.seed)
        self.assertEqual(change["fileChanges"], {"additions": [{
            "path": "digests/app.digest", "contents": base64.b64encode(f"{NEW}\n".encode()).decode(),
        }]})
        self.assertEqual(self.authorize.call_args.args[0].digest, OLD)
        self.assertEqual(self.authorize.call_args.args[1:], (BUILD, NEW))
        with self.assertRaises(Rejected):
            self.promote()
        self.mint.assert_called_once()

    def test_reject_before_mint(self):
        for obj, field, value in [
            (self.delivery, "signed", False),
            (self.delivery, "extra", [dict(mode="100644", type="blob", path="extra")]),
            (self.delivery, "parents", [{"sha": CHILD}]),
            (self.delivery, "main", CHILD),
            (self, "compare", {"status": "diverged"}),
            (self, "run", self.run | {"run_attempt": 3}),
            (self.source.head, "return_value", "1" * 40),
            (self.authorize, "return_value", None),
        ]:
            with self.subTest(field=field):
                old = getattr(obj, field)
                setattr(obj, field, value)
                with self.assertRaises(Rejected):
                    self.promote()
                self.mint.assert_not_called()
                setattr(obj, field, old)

    def test_race_at_submission(self):
        def concurrent():
            self.delivery.tip = "9" * 40
            return self.delivery

        self.mint.side_effect = concurrent
        with self.assertRaises(Rejected):
            self.promote()
        self.assertEqual(self.delivery.tip, "9" * 40)
        self.assertEqual(len(self.delivery.writes), 1)

    def test_lost_response_never_retries(self):
        def lost(change):
            self.delivery.conditional_commit(change)
            raise Rejected("timeout")

        self.mint.return_value = Mock(conditional_commit=lost)
        with self.assertRaises(Rejected):
            self.promote()
        self.assertEqual(self.delivery.tip, CHILD)
        self.assertEqual(len(self.delivery.writes), 1)

    def test_invalid_readback_never_reports_success(self):
        for field, value in [
            ("signed", False), ("errors", [{"message": "partial"}]), ("parents", []),
            ("tip", TARGET.seed), ("ancestry", "diverged"),
            ("blob", self.delivery.blob), ("message", self.delivery.message),
        ]:
            with self.subTest(field=field):
                self.delivery = Delivery()

                def substitute(change):
                    result = self.delivery.conditional_commit(change)
                    setattr(self.delivery, field, value)
                    return result

                self.mint.return_value = Mock(conditional_commit=substitute)
                with self.assertRaises(Rejected):
                    self.promote()
                self.assertEqual(len(self.delivery.writes), 1)

    def test_reject_unconfirmed_github_writer_after_submission(self):
        for field, value in [
            ("oid", TARGET.seed),
            ("signature", {"isValid": True, "wasSignedByGitHub": False}),
            ("signature", {"isValid": False, "wasSignedByGitHub": True}),
            ("author", {"user": {"databaseId": 456}}),
            ("author", {"user": None}),
            ("author", {"user": {"databaseId": 123.0}}),
        ]:
            with self.subTest(field=field, value=value):
                self.delivery = Delivery()
                self.delivery.identity[field] = value
                self.mint.return_value = self.delivery
                with self.assertRaises(Rejected):
                    self.promote()
                self.assertEqual(len(self.delivery.writes), 1)
