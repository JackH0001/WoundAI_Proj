"""Run synthetic MMH export regressions on an isolated English emulator only."""
import collections
import os
from pathlib import Path
import re
import subprocess

PACKAGE = "com.woundai.app.mmhps20261007.validation"
NAMESPACE = "com.woundmeasurement.app"
MINIMUM = {
    "ClinicalResearchControllerTest": 20,
    "MedicalRuntimeTest": 6,
    "PrivateExportSettingsTest": 4,
    "RasterProvenanceTest": 5,
    "SavedMeasurementExportTest": 18,
}
SUITE = ",".join(f"{NAMESPACE}.pipeline.{name}" for name in MINIMUM)
FOLDER = f"{NAMESPACE}.data.store.PrivateExportFolderSystemTest"
SELECT = FOLDER + "#a_selectFolderAndDeliverVerifiedBytes"
RESTORE = FOLDER + "#b_afterProcessRestartReadbackThenRevoke"


def verify(output, selection):
    """am instrument may return exit code 0 for failed or skipped tests."""
    results = set()
    fields = {}
    for line in output.splitlines():
        if line.startswith("INSTRUMENTATION_STATUS: "):
            key, _, value = line.split(": ", 1)[1].partition("=")
            fields[key] = value
        elif line.startswith("INSTRUMENTATION_STATUS_CODE: "):
            code = line.rsplit(" ", 1)[-1]
            if code != "1":
                case = fields.get("class", "") + "#" + fields.get("test", "")
                if code != "0" or case in results or not all(case.split("#")):
                    raise ValueError(f"Failed, skipped or duplicate test {case} ({code})")
                results.add(case)
            fields.clear()
    if not re.search(r"(?m)^INSTRUMENTATION_CODE: -1\s*\Z", output):
        raise ValueError("AndroidJUnitRunner did not finish normally")
    totals = re.findall(r"(?m)^OK \((\d+) tests?\)\s*$", output)
    if totals != [str(len(results))] or "INSTRUMENTATION_FAILED:" in output or "FAILURES!!!" in output:
        raise ValueError("Missing, conflicting or incomplete runner summary")
    if selection == SUITE:
        if any(case.split("#")[0] not in SUITE.split(",") for case in results):
            raise ValueError("Unexpected test class")
        counts = collections.Counter(case.split("#")[0] for case in results)
        for name, minimum in MINIMUM.items():
            if counts[f"{NAMESPACE}.pipeline.{name}"] < minimum:
                raise ValueError(f"Incomplete test class {name}")
        consent = f"{NAMESPACE}.pipeline.SavedMeasurementExportTest#clinicalWithoutCareConsentProducesNoCopy"
        if consent not in results:
            raise ValueError("Care consent test did not run")
    elif selection not in (SELECT, RESTORE) or results != {selection}:
        raise ValueError("Expected exactly one DocumentsUI phase")
    return len(results)


def adb(*args, timeout=90):
    serial = os.environ.get("ANDROID_SERIAL", "")
    if serial and not re.fullmatch(r"emulator-\d+", serial):
        raise RuntimeError("Only an emulator is allowed")
    selector = ["-s", serial] if serial else ["-e"]
    return subprocess.check_output(["adb", *selector, *args], timeout=timeout, text=True)


def main():
    if adb("shell", "getprop", "ro.kernel.qemu").strip() != "1":
        raise RuntimeError("Use a dedicated, empty English emulator")
    paths = Path("app/build/outputs/apk")
    for path in ("mmhValidation/app-mmhValidation.apk",
                 "androidTest/mmhValidation/app-mmhValidation-androidTest.apk"):
        adb("install", "-r", "-t", str(paths / path))
    logs = Path("app/build/reports/mmh-instrumentation")
    logs.mkdir(parents=True, exist_ok=True)
    for name, selection in (("suite", SUITE), ("select", SELECT), ("restore", RESTORE)):
        # No reinstall or pm clear between the two system picker phases.
        adb("shell", "am", "force-stop", PACKAGE)
        output = adb("shell", "am", "instrument", "-w", "-r", "-e", "class",
                     selection, PACKAGE + ".test/androidx.test.runner.AndroidJUnitRunner",
                     timeout=900)
        (logs / (name + ".txt")).write_text(output, encoding="utf-8")
        print(name, verify(output, selection), "passed", flush=True)


if __name__ == "__main__":
    main()
