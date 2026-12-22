"""Failure cases for instrumentation output from the MMH emulator job."""
import unittest

from run_mmh_emulator import MINIMUM, NAMESPACE, RESTORE, SELECT, SUITE, verify


def transcript(cases):
    output = []
    for case in cases:
        cls, method = case.split("#")
        for status in (1, 0):
            output.extend([f"INSTRUMENTATION_STATUS: class={cls}",
                           f"INSTRUMENTATION_STATUS: test={method}",
                           f"INSTRUMENTATION_STATUS_CODE: {status}"])
    output.extend([f"OK ({len(cases)} tests)", "INSTRUMENTATION_CODE: -1", ""])
    return "\n".join(output)


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.cases = [f"{NAMESPACE}.pipeline.{cls}#case{i}"
                      for cls, count in MINIMUM.items() for i in range(count)]
        self.cases[-1] = f"{NAMESPACE}.pipeline.SavedMeasurementExportTest#clinicalWithoutCareConsentProducesNoCopy"

    def test_full_suite(self):
        self.assertEqual(verify(transcript(self.cases), SUITE), len(self.cases))

    def test_missing_one_method(self):
        with self.assertRaises(ValueError):
            verify(transcript(self.cases[1:]), SUITE)

    def test_consent_cannot_be_replaced(self):
        self.cases[-1] += "Other"
        with self.assertRaises(ValueError):
            verify(transcript(self.cases), SUITE)

    def test_duplicate(self):
        with self.assertRaises(ValueError):
            verify(transcript(self.cases + self.cases[:1]), SUITE)

    def test_unexpected_class(self):
        with self.assertRaises(ValueError):
            verify(transcript(self.cases + [SELECT]), SUITE)

    def test_skipped_and_failed_statuses(self):
        for code in (-4, -3, -2, -1):
            with self.subTest(code=code), self.assertRaises(ValueError):
                verify(transcript([SELECT]).replace("CODE: 0", f"CODE: {code}"), SELECT)

    def test_folder_phases_must_be_isolated(self):
        for phase in (SELECT, RESTORE):
            self.assertEqual(verify(transcript([phase]), phase), 1)
            with self.assertRaises(ValueError):
                verify(transcript([SELECT, RESTORE]), phase)
        with self.assertRaises(ValueError):
            verify(transcript([RESTORE]), SELECT)

    def test_reject_incomplete_or_inconsistent_runner_exit(self):
        good = transcript([RESTORE])
        for output in (good.replace("OK (1 tests)", ""), good.replace("1 tests", "2 tests"),
                       good.replace("CODE: -1", "CODE: 0"), "INSTRUMENTATION_FAILED: runner\n" + good,
                       good + "FAILURES!!!", ""):
            with self.subTest(msg=output), self.assertRaises(ValueError):
                verify(output, RESTORE)


if __name__ == "__main__":
    unittest.main()
