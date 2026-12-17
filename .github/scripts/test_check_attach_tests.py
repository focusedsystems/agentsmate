import os
import unittest

import check_attach_tests as checker
import validated_tmux_version as validated

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")


def fixture(name):
    with open(os.path.join(HERE, "fixtures", name + ".txt")) as handle:
        return handle.read()


class CheckerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(os.path.join(HERE, "required-tmux-tests.txt")) as handle:
            cls.required = checker.parse_required(handle.read())

    def problems(self, log, exit_text="0\n", bundles=2):
        return checker.check(fixture(log) if not log.startswith("<") else log[1:], self.required, exit_text, bundles)

    def test_the_list_has_the_twelve_tests(self):
        self.assertEqual(len(self.required), 12)
        self.assertEqual(sum(k == "AttachOnlyTmuxTests" for k, _ in self.required), 9)
        self.assertEqual(sum(k == "TmuxHubProbeTests" for k, _ in self.required), 2)
        self.assertEqual(sum(k == "RunnerFactsTests" for k, _ in self.required), 1)

    def test_every_required_test_exists_in_the_sources(self):
        for klass, name in self.required:
            path = os.path.join(ROOT, "Tests", "AgentsMateTests", klass + ".swift")
            with open(path) as handle:
                self.assertIn(f"func {name}(", handle.read(), f"{klass}.{name} is listed but not in the source")

    def test_the_good_run_passes(self):
        self.assertEqual(self.problems("good"), [])

    def test_a_missing_tmux_means_every_test_skipped(self):
        problems = self.problems("tmux_missing")
        self.assertEqual(sum("skipped" in p for p in problems), 12)

    def test_one_skipped_attach_test_fails(self):
        self.assertEqual([p for p in self.problems("one_attach_skipped") if "skipped" in p].__len__(), 1)

    def test_one_skipped_hub_probe_test_fails(self):
        problems = self.problems("one_probe_skipped")
        self.assertTrue(any(p.startswith("TmuxHubProbeTests.") and p.endswith(": skipped") for p in problems))

    def test_a_missing_or_renamed_test_fails(self):
        for log in ("one_attach_missing", "one_probe_missing", "one_renamed"):
            problems = self.problems(log)
            self.assertTrue(any("never started" in p for p in problems), log)

    def test_a_missing_or_failing_facts_test_fails(self):
        self.assertTrue(any(p.startswith("RunnerFactsTests.") and "never started" in p for p in self.problems("facts_test_missing")))
        self.assertTrue(any(p.startswith("RunnerFactsTests.") and p.endswith(": failed") for p in self.problems("facts_failing")))

    def test_a_failing_test_fails(self):
        self.assertTrue(any(p.endswith(": failed") for p in self.problems("one_failing")))
        self.assertTrue(any(p.startswith("TmuxHubProbeTests.") and p.endswith(": failed") for p in self.problems("probe_failing")))

    def test_the_last_result_counts_so_an_earlier_pass_cannot_hide_a_later_failure(self):
        self.assertTrue(any("started 2 times" in p for p in self.problems("pass_then_fail_same_test")))
        self.assertTrue(any("started 2 times" in p for p in self.problems("fail_then_pass_same_test")))

    def test_a_crash_midway_fails(self):
        problems = self.problems("crash_mid_run")
        self.assertTrue(any("started but never finished" in p for p in problems))
        self.assertTrue(any("crash" in p for p in problems))
        self.assertTrue(any("final summary" in p for p in problems))

    def test_a_run_that_did_not_reach_its_end_fails(self):
        self.assertTrue(any("final summary" in p for p in self.problems("no_final_summary")))

    def test_a_bundle_that_never_ended_fails(self):
        self.assertTrue(any("never ended" in p for p in self.problems("bundle_never_ended")))

    def test_too_few_bundles_fails(self):
        self.assertTrue(any("fewer than" in p for p in self.problems("good", bundles=3)))

    def test_a_class_that_never_started_fails(self):
        self.assertEqual(sum("never started" in p for p in self.problems("class_absent")), 12)

    def test_a_shortened_or_empty_log_fails(self):
        self.assertTrue(self.problems("shortened_log"))
        self.assertTrue(any("empty" in p for p in self.problems("empty_log")))

    def test_the_exit_status_must_exist_be_a_number_and_be_zero(self):
        for text, expected in (("1\n", "status 1"), ("124\n", "status 124"), ("139\n", "status 139"), ("done\n", "missing or not a number"), ("", "missing or not a number")):
            problems = checker.check(fixture("good"), self.required, text, 2)
            self.assertTrue(any(expected in p for p in problems), text)

    def test_the_facts_line_must_be_there_once_whole_small_and_without_a_home_path(self):
        expectations = {"facts_line_missing": "is missing", "facts_line_repeated": "printed 2 times", "facts_line_partial": "partial",
                        "facts_line_oversized": "over the limit", "facts_line_home_path": "home path"}
        for log, expected in expectations.items():
            self.assertTrue(any(expected in p for p in self.problems(log)), log)

    def test_the_facts_and_the_tests_must_come_from_one_process(self):
        self.assertTrue(any("did not all run in one process" in p for p in self.problems("process_mismatch")))
        self.assertTrue(any("no PROCESS-ID line from RunnerFactsTests" in p for p in self.problems("process_label_missing")))

    def test_the_separate_probe_run_needs_only_its_own_process_line(self):
        required = [r for r in self.required if r[0] == "TmuxHubProbeTests"]
        log = fixture("good")
        self.assertEqual(checker.check(log, required, "0\n", 2, 2, ("TmuxHubProbeTests",), False), [])

    def test_a_prefix_on_every_line_still_reads(self):
        prefixed = "".join("Build and test\tTest\t2026-01-01T00:00:00.0000000Z " + line + "\n" for line in fixture("good").splitlines())
        self.assertEqual(checker.check(prefixed, self.required, "0\n", 2), [])


class FreshnessTests(unittest.TestCase):
    def test_files_older_than_the_marker_or_missing_fail(self):
        import tempfile, time
        with tempfile.TemporaryDirectory() as d:
            old = os.path.join(d, "old.log"); open(old, "w").write("x")
            time.sleep(0.05)
            marker = os.path.join(d, "started"); open(marker, "w").write("")
            time.sleep(0.05)
            new = os.path.join(d, "new.log"); open(new, "w").write("x")
            self.assertEqual(checker.check_fresh([new], marker), [])
            self.assertTrue(any("older than this run" in p for p in checker.check_fresh([old], marker)))
            self.assertTrue(any("does not exist" in p for p in checker.check_fresh([os.path.join(d, "none")], marker)))
            self.assertTrue(any("marker" in p for p in checker.check_fresh([new], os.path.join(d, "no-marker"))))


class ValidatedVersionTests(unittest.TestCase):
    def test_the_real_source_names_valid_versions(self):
        with open(os.path.join(ROOT, "Sources", "AgentsMate", "OpenSync", "AttachOnly.swift")) as handle:
            versions = validated.validated_versions(handle.read())
        self.assertTrue(versions)
        for version in versions:
            self.assertRegex(version, r"^\d+(\.\d+)*[a-z]?$")

    def test_one_version(self):
        self.assertEqual(validated.validated_versions('public static let testedTmuxVersions: [String] = ["3.8"]'), ["3.8"])

    def test_several_versions_in_order(self):
        self.assertEqual(validated.validated_versions('static let testedTmuxVersions: [String] = ["3.8", "3.8a"]'), ["3.8", "3.8a"])

    def test_an_empty_list_fails_clearly(self):
        with self.assertRaisesRegex(ValueError, "lists 0 versions"):
            validated.validated_versions("static let testedTmuxVersions: [String] = []")

    def test_a_repeated_version_fails_clearly(self):
        with self.assertRaisesRegex(ValueError, "repeats a version"):
            validated.validated_versions('static let testedTmuxVersions: [String] = ["3.8", "3.8"]')

    def test_a_changed_declaration_fails_clearly(self):
        with self.assertRaisesRegex(ValueError, "was not found"):
            validated.validated_versions('static let testedTmuxVersions = Set(["3.8"])')

    def test_a_odd_version_string_fails(self):
        with self.assertRaisesRegex(ValueError, "not a tmux version"):
            validated.validated_versions('static let testedTmuxVersions: [String] = ["3.8", "3.8; rm -rf /"]')

    def test_an_installed_version_in_the_list_passes(self):
        source = 'static let testedTmuxVersions: [String] = ["3.8", "3.8a"]'
        self.assertEqual(validated.check_installed(source, "3.8"), "3.8")
        self.assertEqual(validated.check_installed(source, "3.8a"), "3.8a")

    def test_any_other_installed_version_fails(self):
        source = 'static let testedTmuxVersions: [String] = ["3.8", "3.8a"]'
        for installed in ["3.8b", "3.9", "3.7c", "3", "3.8a ", "", "next-3.9"]:
            with self.assertRaisesRegex(ValueError, "validated only against 3.8, 3.8a", msg=installed):
                validated.check_installed(source, installed)

    def test_an_installed_version_is_not_checked_against_a_broken_list(self):
        with self.assertRaisesRegex(ValueError, "lists 0 versions"):
            validated.check_installed("static let testedTmuxVersions: [String] = []", "3.8")


if __name__ == "__main__":
    unittest.main()
