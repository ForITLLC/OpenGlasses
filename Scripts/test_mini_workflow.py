"""The unprivileged runner must never touch the owner's simulator devices."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]


class MiniWorkflowTests(unittest.TestCase):
    def test_only_unsigned_simulator_sdk_checks_on_main(self):
        name = "forit-macos-simulator.yml"
        for retired in (name, "submit-for-review.yml"):
            self.assertFalse((ROOT / ".github/workflows" / retired).exists())
        workflow = (ROOT / ".forgejo/workflows" / name).read_text()
        self.assertEqual(re.findall(r"^    runs-on: (.+)$", workflow, re.M), ["mini"])
        self.assertIn("  push:\n    branches: [main]", workflow)
        self.assertIn("  workflow_dispatch:", workflow)
        self.assertIn("if: github.ref == 'refs/heads/main'", workflow)
        self.assertRegex(workflow, r"uses: https://code\.forgejo\.org/actions/checkout@[0-9a-f]{40}\n")
        self.assertIn("persist-credentials: false", workflow)
        self.assertIn("xcrun --sdk iphonesimulator swiftc", workflow)
        self.assertIn("test_mini_workflow", workflow)
        self.assertNotRegex(workflow.lower(), r"pull_request|secrets[.\[]|simctl|ci-sim-lane|mini-simulator\.sh|codesign|testflight|asc_")

    def test_operator_check_is_scoped_to_the_working_phone(self):
        script = (ROOT / "Scripts/mini-simulator.sh").read_text()
        self.assertIn('test "$(id -u)" = 501', script)
        self.assertIn('FORIT_SOURCE_COMMIT', script)
        self.assertIn('/Users/Shared/ci-sim/ci-sim-lane.sh --lane OpenGlasses', script)
        self.assertIn("phone=A86BCF14-B009-4600-BB0B-B96341D39170", script)
        self.assertNotRegex(script, r"A5E302B9|erase|delete|xcrun")
        self.assertLess(script.index('lane check "$phone"'), script.index("trap finish EXIT"))
        self.assertLess(script.index("trap finish EXIT"), script.index('lane boot "$phone"'))
        self.assertIn('lane simctl shutdown "$phone"', script)
