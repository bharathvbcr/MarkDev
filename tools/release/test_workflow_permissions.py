"""Contract: no reusable-workflow call asks for more than its caller grants.

GitHub compares the two before it starts a run and refuses the whole run when a
called job asks for more, even a job whose `if:` would have skipped it. The
v0.0.5 tag push ended that way, with `startup_failure` and no job. actionlint
1.7.12 does not check this.

The rules follow GitHub's own validator, actions/runner
`src/Sdk/WorkflowParser/Conversion/{WorkflowTemplateConverter,PermissionsHelper}.cs`.
"""

import json
from pathlib import Path
import shutil
import subprocess
import unittest

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"
LOCAL_PREFIX = "./.github/workflows/"

LEVELS = ("none", "read", "write")
SCOPES = (
    "actions", "artifact-metadata", "attestations", "checks", "contents", "deployments",
    "discussions", "id-token", "issues", "models", "packages", "pages", "pull-requests",
    "repository-projects", "security-events", "statuses", "vulnerability-alerts",
)
READ_AT_MOST = ("models", "vulnerability-alerts")

# What a job holds when no file in the chain says. It depends on a repository
# setting this test cannot see, so it assumes the restricted one.
RESTRICTED_DEFAULT = {"contents": "read", "packages": "read"}


def parse_workflow(source):
    # Python carries no YAML parser; Ruby's Psych does. Without it nothing here
    # was checked, so a missing Ruby is a failure and not a skip.
    ruby = shutil.which("ruby")
    if ruby is None:
        raise AssertionError("ruby is not installed, so workflow permissions could not be checked")
    result = subprocess.run(
        [ruby, "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load($stdin.read, aliases: true))"],
        input=source, capture_output=True, text=True, timeout=60,
    )
    if result.returncode != 0:
        raise AssertionError(f"not valid YAML: {result.stderr.strip()}")
    return json.loads(result.stdout)


def load_workflows():
    paths = sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])
    return {path.name: parse_workflow(path.read_text(encoding="utf-8")) for path in paths}


def declared(node):
    """The scopes a workflow or job declares, or None when it declares nothing."""
    if "permissions" not in node:
        return None
    value = node["permissions"]
    if value in ("read-all", "write-all"):
        value = {scope: value.removesuffix("-all") for scope in SCOPES}
    if not isinstance(value, dict):
        raise ValueError(f"unknown permissions: {value!r}")
    for scope, level in value.items():
        if scope not in SCOPES or level not in LEVELS:
            raise ValueError(f"unknown permission: {scope}: {level}")
    return {
        scope: "read" if scope in READ_AT_MOST and level == "write" else level
        for scope, level in value.items()
    }


def first_declared(*candidates):
    return next((candidate for candidate in candidates if candidate is not None), None)


def local_target(job):
    uses = job.get("uses", "")
    return uses.removeprefix(LOCAL_PREFIX) if uses.startswith(LOCAL_PREFIX) else None


def triggers(workflow):
    # YAML 1.1 reads a bare `on` key as true.
    on = workflow["true"]
    return {on} if isinstance(on, str) else set(on)


def excess(requested, granted):
    """Every scope `requested` holds above `granted`; an unlisted scope is `none`."""
    return [
        f"{scope}: {level} (granted {granted.get(scope, 'none')})"
        for scope, level in sorted(requested.items())
        if LEVELS.index(level) > LEVELS.index(granted.get(scope, "none"))
    ]


def call_violations(workflows, calls, target, granted):
    """Problems with `calls`, a chain of (workflow, job) pairs, going on to call `target`.

    `granted` is what the chain grants, or None when nothing in it says.
    """
    chain = " -> ".join(map(":".join, calls))
    if target not in workflows:
        return [f"{chain} calls {target}, which does not exist"]
    if target in {workflow for workflow, _ in calls}:
        return [f"{chain} calls {target} again"]
    ceiling = first_declared(granted, RESTRICTED_DEFAULT)
    called = workflows[target]
    top = declared(called)
    found = [f"{chain} -> {target} asks for {item}" for item in excess(top or {}, ceiling)]
    for name, job in called["jobs"].items():
        own = declared(job)
        found += [f"{chain} -> {target}:{name} asks for {item}" for item in excess(own or {}, ceiling)]
        nested = local_target(job)
        if nested is not None:
            found += call_violations(
                workflows, (*calls, (target, name)), nested, first_declared(own, top, granted)
            )
    return found


def violations(workflows):
    found = []
    for name, workflow in workflows.items():
        if triggers(workflow) == {"workflow_call"}:
            continue  # never starts a run itself; checked through its callers
        for job_name, job in workflow["jobs"].items():
            target = local_target(job)
            if target is not None:
                granted = first_declared(declared(job), declared(workflow))
                found += call_violations(workflows, ((name, job_name),), target, granted)
    return found


class WorkflowPermissionContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflows = load_workflows()

    def test_no_reusable_workflow_call_asks_for_more_than_its_caller_grants(self):
        self.assertEqual(violations(self.workflows), [], "GitHub refuses to start these workflows")

    def test_the_release_still_calls_ci_with_read_only_access(self):
        # Also proves that the check above had a real call to look at.
        checks = self.workflows["release.yml"]["jobs"]["checks"]
        self.assertEqual(local_target(checks), "ci.yml")
        granted = first_declared(declared(checks), declared(self.workflows["release.yml"]))
        self.assertEqual(granted, {"contents": "read"})

    def test_performance_history_is_written_only_by_pushes_to_main(self):
        writers = {
            name for name, workflow in self.workflows.items()
            for job in workflow["jobs"].values()
            if any("build/downloaded-perf" in step.get("run", "") for step in job.get("steps", []))
        }
        self.assertEqual(writers, {"main.yml"})
        main = self.workflows["main.yml"]
        self.assertEqual(main["true"], {"push": {"branches": ["main"]}})
        self.assertEqual(declared(main), {"contents": "read"})
        self.assertEqual(local_target(main["jobs"]["checks"]), "ci.yml")
        self.assertIsNone(declared(main["jobs"]["checks"]))
        self.assertEqual(declared(main["jobs"]["publish-perf-data"]), {"contents": "write"})
        self.assertEqual(main["jobs"]["publish-perf-data"]["needs"], "checks")
        # ci.yml runs once per push to main, not also on its own trigger.
        self.assertEqual(triggers(self.workflows["ci.yml"]), {"pull_request", "workflow_call"})

    def test_no_workflow_publishes_to_github_pages(self):
        # markdev.vbcr.dev is not served by GitHub Pages, so a deploy job fails on every push.
        for name, workflow in self.workflows.items():
            scopes = [declared(workflow), *(declared(job) for job in workflow["jobs"].values())]
            steps = [step.get("uses", "") for job in workflow["jobs"].values() for step in job.get("steps", [])]
            with self.subTest(name):
                self.assertFalse([scope for scope in scopes if scope and scope.get("pages") == "write"])
                self.assertFalse([uses for uses in steps if "-pages" in uses.split("@")[0]])
        self.assertEqual(triggers(self.workflows["website.yml"]), {"push", "workflow_dispatch"})

    def test_release_prep_never_starts_from_a_push(self):
        prep = self.workflows["release-prep.yml"]
        self.assertEqual(triggers(prep), {"pull_request", "workflow_dispatch"})
        self.assertEqual(prep["jobs"]["prepare-release-pr"]["if"], "github.event_name == 'workflow_dispatch'")

    def test_a_caller_never_shares_its_concurrency_group_with_ci(self):
        # A called workflow sees its caller's github.workflow. Two equal groups in
        # one run would make the call cancel, or wait for, the run it is part of.
        def group(workflow, caller):
            return workflow["concurrency"]["group"].replace("${{ github.workflow }}", caller["name"])

        ci = self.workflows["ci.yml"]
        for name in ("main.yml", "release.yml"):
            with self.subTest(name):
                caller = self.workflows[name]
                self.assertNotEqual(group(ci, caller), group(caller, caller))


class PermissionRuleTests(unittest.TestCase):
    """The rules on their own, since no real workflow should ever break them."""

    @staticmethod
    def call(called, caller=None, job=None, **others):
        calling = {"uses": LOCAL_PREFIX + "called.yml", **(job or {})}
        return violations({
            "caller.yml": {"true": "push", **(caller or {}), "jobs": {"call": calling}},
            "called.yml": {"true": "workflow_call", **called},
            **{f"{name}.yml": {"true": "workflow_call", **workflow} for name, workflow in others.items()},
        })

    @staticmethod
    def job(permissions):
        return {"jobs": {"work": {"permissions": permissions}}}

    def test_an_unreachable_write_job_is_still_a_violation(self):
        called = {
            "permissions": {"contents": "read"},
            "jobs": {"work": {"if": "false", "permissions": {"contents": "write"}}},
        }
        self.assertEqual(
            self.call(called, {"permissions": {"contents": "read"}}),
            ["caller.yml:call -> called.yml:work asks for contents: write (granted read)"],
        )

    def test_the_calling_job_overrides_its_workflow_in_both_directions(self):
        write, read = {"contents": "write"}, {"contents": "read"}
        self.assertEqual(self.call(self.job(write), {"permissions": read}, {"permissions": write}), [])
        self.assertEqual(len(self.call(self.job(write), {"permissions": write}, {"permissions": read})), 1)

    def test_an_unlisted_scope_and_an_empty_block_grant_nothing(self):
        for granted in ({"contents": "write"}, {}):
            with self.subTest(granted):
                self.assertEqual(len(self.call(self.job({"actions": "read"}), {"permissions": granted})), 1)
        self.assertEqual(self.call(self.job({}), {"permissions": {}}), [])
        self.assertEqual(self.call(self.job({"actions": "none"}), {"permissions": {}}), [])

    def test_read_all_and_write_all(self):
        for granted, requested, allowed in (
            ("write-all", "write-all", True),
            ("write-all", {"contents": "write", "id-token": "write"}, True),
            ("read-all", "read-all", True),
            ("read-all", {"contents": "write"}, False),
            ("read-all", "write-all", False),
            ({"contents": "write"}, "read-all", False),
        ):
            with self.subTest(granted=granted, requested=requested):
                found = self.call(self.job(requested), {"permissions": granted})
                self.assertEqual(found == [], allowed, found)

    def test_an_undeclared_caller_grants_only_the_restricted_default(self):
        self.assertEqual(self.call(self.job({"contents": "read", "packages": "read"})), [])
        for requested in ({"contents": "write"}, {"actions": "read"}):
            with self.subTest(requested):
                self.assertEqual(len(self.call(self.job(requested))), 1)

    def test_a_called_workflow_that_declares_nothing_asks_for_nothing(self):
        self.assertEqual(self.call({"jobs": {"work": {}}}, {"permissions": {}}), [])

    def test_the_called_workflows_own_block_is_checked(self):
        called = {"permissions": {"contents": "write"}, "jobs": {"work": {}}}
        self.assertEqual(
            self.call(called, {"permissions": {"contents": "read"}}),
            ["caller.yml:call -> called.yml asks for contents: write (granted read)"],
        )

    def test_nested_calls_keep_the_tightest_grant(self):
        inner = self.job({"contents": "write"})
        write = {"permissions": {"contents": "write"}}

        def middle(top=None, job=None):
            return {**(top or {}), "jobs": {"next": {"uses": LOCAL_PREFIX + "inner.yml", **(job or {})}}}

        read = {"permissions": {"contents": "read"}}
        self.assertEqual(self.call(middle(), write, inner=inner), [])
        for name, called, caller in (
            ("outer caller", middle(), read),
            ("middle workflow", middle(top=read), write),
            ("middle job", middle(job=read), write),
        ):
            with self.subTest(name):
                self.assertIn(
                    "caller.yml:call -> called.yml:next -> inner.yml:work asks for contents: write (granted read)",
                    self.call(called, caller, inner=inner),
                )

    def test_a_called_workflow_with_its_own_trigger_is_also_checked_as_a_caller(self):
        called = {"true": ["push", "workflow_call"], "jobs": {"next": {"uses": LOCAL_PREFIX + "inner.yml"}}}
        self.assertEqual(
            self.call(called, {"permissions": "write-all"}, inner=self.job({"contents": "write"})),
            ["called.yml:next -> inner.yml:work asks for contents: write (granted read)"],
        )

    def test_a_missing_or_circular_call_is_reported(self):
        again = {"jobs": {"next": {"uses": LOCAL_PREFIX + "called.yml"}}}
        self.assertEqual(len(self.call(again)), 1)
        missing = {"jobs": {"next": {"uses": LOCAL_PREFIX + "absent.yml"}}}
        self.assertEqual(len(self.call(missing)), 1)

    def test_a_misspelled_permission_is_an_error_and_not_a_pass(self):
        for value in ("read", None, {"content": "read"}, {"contents": "admin"}):
            with self.subTest(value), self.assertRaises(ValueError):
                self.call(self.job(value), {"permissions": "write-all"})


if __name__ == "__main__":
    unittest.main()
