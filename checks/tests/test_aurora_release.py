"""Tests the Aurora upgrade pull request: scripts/aurora-target.sh against a stubbed aws,
and scripts/release-pr.sh's `open` with RELEASE_KIND=aurora against a stubbed gh.

Both read or edit the real fleet.tf, so a change to its layout that would break them fails
here. The stubbed versions are made up.
"""

import base64
import json
import os
import re
import subprocess
import tempfile
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
with open(os.path.join(ROOT, "fleet.tf")) as f:
    FLEET_TF = f.read()
CURRENT = re.search(r'engine_version = "8\.0\.mysql_aurora\.([0-9.]+)"', FLEET_TF).group(1)

AWS_STUB = """#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
cfg = json.loads(os.environ["STUB"])
if cfg.get("fail"):
    sys.exit("AccessDenied")
if a[1] == "describe-db-engine-versions":
    print(json.dumps({"DBEngineVersions": [{"ValidUpgradeTarget": [
        {"EngineVersion": v, "IsMajorVersionUpgrade": m} for v, m in cfg["targets"]]}]}))
elif a[1] == "describe-orderable-db-instance-options":
    version = a[a.index("--engine-version") + 1]
    print(0 if version in cfg.get("not_offered", []) else 3)
else:
    sys.exit("unexpected aws call: " + " ".join(a))
"""

# Records what's written; serves fleet.tf and two open pull requests, one of each kind.
GH_STUB = """#!/usr/bin/env python3
import base64, json, os, sys
a = sys.argv[1:]
with open(os.environ["LOG"], "a") as f:
    f.write(json.dumps(a) + "\\n")
if a[:2] == ["pr", "list"]:
    print(json.dumps([{"number": 7, "headRefName": "fleet-release-9.9.9", "isCrossRepository": False},
                      {"number": 8, "headRefName": "aurora-release-3.90.0", "isCrossRepository": False}]))
elif a[:2] == ["pr", "create"]:
    print("https://github.com/owner/repo/pull/9")
elif a[0] == "api" and "/compare/" in a[1]:
    print(0)
elif a[0] == "api" and a[1].endswith("/ref/heads/main"):
    print("abc")
elif a[0] == "api" and "/contents/fleet.tf?ref=" in a[1]:
    print(json.dumps({"sha": "def", "content": base64.b64encode(open("fleet.tf", "rb").read()).decode()}))
"""

BASE64_STUB = """#!/usr/bin/env python3
import base64, sys
data = sys.stdin.buffer.read()
sys.stdout.buffer.write(base64.b64decode(data) if "-d" in sys.argv else base64.b64encode(data))
"""


def run(script, args, stubs, **env):
    with tempfile.TemporaryDirectory() as tmp:
        for name, text in stubs.items():
            path = os.path.join(tmp, name)
            with open(path, "w") as f:
                f.write(text)
            os.chmod(path, 0o755)
        log = os.path.join(tmp, "log")
        full = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], LOG=log, **env)
        result = subprocess.run(
            ["bash", os.path.join("scripts", script), *args], cwd=ROOT, env=full, capture_output=True, text=True
        )
        calls = []
        if os.path.exists(log):
            with open(log) as f:
                calls = [json.loads(line) for line in f]
        return result, calls


class TargetTest(unittest.TestCase):
    def target(self, **cfg):
        return run("aurora-target.sh", [], {"aws": AWS_STUB}, STUB=json.dumps(cfg))[0]

    def test_newest_minor_never_major(self):
        r = self.target(targets=[["8.0.mysql_aurora.3.90.0", False], ["8.0.mysql_aurora.3.100.1", False],
                                 ["8.0.mysql_aurora.3.200.0", True], ["8.4.mysql_aurora.8.4.8", False]])
        self.assertEqual(r.stdout.strip(), f"{CURRENT} 3.100.1", r.stderr)

    def test_skips_a_version_the_instance_class_cannot_run(self):
        r = self.target(targets=[["8.0.mysql_aurora.3.90.0", False], ["8.0.mysql_aurora.3.91.0", False]],
                        not_offered=["8.0.mysql_aurora.3.91.0"])
        self.assertEqual(r.stdout.strip(), f"{CURRENT} 3.90.0", r.stderr)

    def test_nothing_newer(self):
        for targets in ([], [["8.4.mysql_aurora.8.4.8", True]], [["8.0.mysql_aurora.3.1.0", False]]):
            with self.subTest(targets=targets):
                self.assertEqual(self.target(targets=targets).stdout.strip(), f"{CURRENT} {CURRENT}")

    def test_an_aws_error_fails(self):
        r = self.target(fail=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")


class OpenTest(unittest.TestCase):
    def test_changes_only_the_version_and_leaves_fleets_pull_request(self):
        r, calls = run("release-pr.sh", ["open", "3.91.2", "Title", "/dev/null"],
                       {"gh": GH_STUB, "base64": BASE64_STUB}, RELEASE_KIND="aurora", GITHUB_REPOSITORY="owner/repo")
        self.assertEqual(r.returncode, 0, r.stderr)
        put = next(c for c in calls if "PUT" in c)
        self.assertIn("repos/owner/repo/contents/fleet.tf", put)
        self.assertIn("branch=aurora-release-3.91.2", put)
        content = next(x for x in put if x.startswith("content="))[len("content="):]
        self.assertEqual(base64.b64decode(content).decode(),
                         FLEET_TF.replace(f"mysql_aurora.{CURRENT}\"", "mysql_aurora.3.91.2\""))
        self.assertEqual([c[2] for c in calls if c[:2] == ["pr", "close"]], ["8"])


if __name__ == "__main__":
    unittest.main()
