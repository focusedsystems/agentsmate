import os
import unittest

import check_attach_tests as checker

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = os.path.join(HERE, "..", "..", "Tests", "AgentsMateTests", "AttachOnlyTmuxTests.swift")


def fixture(name):
    with open(os.path.join(HERE, "fixtures", name + ".txt")) as handle:
        return handle.read()


class CheckerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(SOURCE) as handle:
            cls.names = checker.expected_names(handle.read())

    def problems(self, name, status=0):
        return checker.check(fixture(name), self.names, status)

    def test_the_source_has_the_nine_tests(self):
        self.assertGreaterEqual(len(self.names), checker.MINIMUM)

    def test_the_good_run_passes(self):
        self.assertEqual(self.problems("good"), [])

    def test_a_missing_tmux_means_every_test_skipped_and_fails(self):
        problems = self.problems("tmux_missing")
        self.assertEqual(sum("skipped" in p for p in problems), len(self.names))

    def test_one_skipped_test_fails(self):
        self.assertEqual([p for p in self.problems("one_skipped") if "skipped" in p].__len__(), 1)

    def test_one_missing_test_fails(self):
        problems = self.problems("one_missing")
        self.assertEqual(len(problems), 1)
        self.assertIn("never started", problems[0])

    def test_one_failing_test_fails(self):
        problems = self.problems("one_failing")
        self.assertTrue(any("failed" in p and p.endswith(": failed") for p in problems))
        self.assertTrue(any("final summary says the run failed" in p for p in problems))

    def test_a_crash_midway_fails_and_names_the_test_that_did_not_finish(self):
        problems = self.problems("crash_mid_run")
        self.assertTrue(any("started but never finished" in p for p in problems))
        self.assertTrue(any("crash" in p for p in problems))
        self.assertTrue(any("final summary" in p for p in problems))

    def test_a_class_that_never_started_fails(self):
        problems = self.problems("class_absent")
        self.assertTrue(any("missing, renamed or filtered out" in p for p in problems))

    def test_a_nonzero_exit_status_fails_even_when_the_log_looks_good(self):
        self.assertEqual(self.problems("good", status=1), ["swift test exited with status 1"])

    def test_too_few_tests_in_the_source_fails(self):
        self.assertTrue(any("fewer than" in p for p in checker.check(fixture("good"), self.names[:8], 0)))

    def test_a_log_with_a_prefix_on_every_line_still_reads(self):
        prefixed = "".join("Build and test\tTest\t2026-01-01T00:00:00.0000000Z " + line + "\n" for line in fixture("good").splitlines())
        self.assertEqual(checker.check(prefixed, self.names, 0), [])


if __name__ == "__main__":
    unittest.main()
