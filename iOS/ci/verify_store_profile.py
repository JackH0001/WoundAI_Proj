"""Check the generated store profile without building, signing or changing the main project."""
import hashlib
import json
import sys
from pathlib import Path
import subprocess
import tempfile
from xml.etree import ElementTree


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_commerce_plan(ios, project, expected_plan):
    """Only the project name and native target IDs vary between the three local test plans."""
    objects = json.loads(subprocess.check_output(
        ["plutil", "-convert", "json", "-o", "-", str(project / "project.pbxproj")]))["objects"]
    ids = {node["name"]: key for key, node in objects.items() if node["isa"] == "PBXNativeTarget"}
    tree = ElementTree.parse(project / "xcshareddata/xcschemes/WoundLiteCommerceLab.xcscheme")
    action = tree.find("TestAction")
    plans = action.findall("./TestPlans/TestPlanReference")
    require(action.get("buildConfiguration") == "Debug" and len(plans) == 1 and
            plans[0].get("default") == "YES" and plans[0].get("reference") == "container:" + expected_plan,
            f"{project.name} must use its own single Debug commerce test plan")
    expected = json.loads((ios / "WoundLiteCommerce.xctestplan").read_bytes())
    require(expected["defaultOptions"]["storeKitConfigurationFileReference"] ==
            {"identifier": "container:WoundLiteCommerce.storekit"} and
            (ios / "WoundLiteCommerce.storekit").is_file(), "Missing local StoreKit configuration")
    require(len(expected["testTargets"]) == 1 and set(expected["testTargets"][0]) == {"target", "parallelizable"}
            and expected["testTargets"][0]["parallelizable"] is False,
            "Run the full local commerce bundle without parallel StoreKit sessions")
    for target, name in [(expected["defaultOptions"]["targetForVariableExpansion"], "WoundLite"),
                         (expected["testTargets"][0]["target"], "WoundLiteTests")]:
        target.update(containerPath="container:" + project.name, name=name, identifier=ids[name])
    actual = json.loads((ios / expected_plan).read_bytes())
    require(actual == expected, f"{expected_plan} must match its generated app and test bundle, with no test filters")


def verify_commerce_profiles(ios, output):
    verify_commerce_plan(ios, output / "WoundAILiteStore.xcodeproj", "WoundLiteCommerceStore.xctestplan")
    for spec, project, plan in [
        ("project.yml", "WoundMeasurementApp.xcodeproj", "WoundLiteCommerce.xctestplan"),
        ("project.lite-sandbox.yml", "WoundAILiteNativeSandbox.xcodeproj", "WoundLiteCommerceNative.xctestplan"),
    ]:
        subprocess.run(["xcodegen", "generate", "--spec", str(ios / spec), "--project", str(output)], check=True)
        verify_commerce_plan(ios, output / project, plan)


def verify(ios, output):
    subprocess.run(["xcodegen", "generate", "--spec", str(ios / "project.lite-store.yml"),
                    "--project", str(output)], check=True)
    project = output / "WoundAILiteStore.xcodeproj"
    objects = json.loads(subprocess.check_output(
        ["plutil", "-convert", "json", "-o", "-", str(project / "project.pbxproj")]))["objects"]
    targets = {node["name"]: (key, node) for key, node in objects.items() if node["isa"] == "PBXNativeTarget"}
    app_id, app = targets["WoundLite"]
    scheme = ElementTree.parse(project / "xcshareddata/xcschemes/WoundLite.xcscheme")
    archived = scheme.findall(".//BuildActionEntry[@buildForArchiving='YES']/BuildableReference")
    require(scheme.find("ArchiveAction").get("buildConfiguration") == "Release" and
            any(ref.get("BlueprintIdentifier") == app_id and ref.get("ReferencedContainer") == "container:" + project.name
                for ref in archived), "The WoundLite scheme must archive the store app in Release")

    for target_name in ("WoundLite", "WoundLiteTests"):
        configs = objects[targets[target_name][1]["buildConfigurationList"]]["buildConfigurations"]
        settings = {objects[k]["name"]: objects[k]["buildSettings"] for k in configs}
        for name in ("Debug", "Release"):
            cfg = settings[name]
            flags = set(cfg["SWIFT_ACTIVE_COMPILATION_CONDITIONS"].split())
            require({"WOUND_LITE_NATIVE_SANDBOX", "WOUND_LITE_STORE_DISTRIBUTION"} <= flags,
                    f"{target_name} {name} is missing store routing")
            if target_name == "WoundLite":
                require("WOUND_LITE" in flags and cfg["PRODUCT_BUNDLE_IDENTIFIER"] == "com.woundai.lite" and
                        cfg["CODE_SIGN_ENTITLEMENTS"] == "LiteNativeSandbox/WoundLite.entitlements",
                        f"{name} bundle or entitlement configuration differs")
                for key in ("WOUNDLITE_OWNER_REVIEW", "WOUNDLITE_SAVED_RECORD_TEST", "WOUNDLITE_RESEARCH_CAPTURE"):
                    require(cfg[key] == "NO", f"{name} unexpectedly sets {key} to {cfg[key]}")

    ui = targets["WoundLiteNativeUITests"][1]
    for key in objects[ui["buildConfigurationList"]]["buildConfigurations"]:
        flags = objects[key]["buildSettings"]["SWIFT_ACTIVE_COMPILATION_CONDITIONS"].split()
        require("WOUND_LITE_STORE_DISTRIBUTION" in flags, "Store UI tests must use the store language assertions")

    phases = [objects[k] for k in app["buildPhases"]]
    checks = [phase for phase in phases if phase.get("isa") == "PBXShellScriptBuildPhase"
              and "check_store_origin.py" in " ".join(phase.get("inputPaths", []))]
    require(len(checks) == 1, "Store archive must validate the production origin")
    check = checks[0]
    require(check.get("inputPaths") == ["$(SRCROOT)/ci/check_store_origin.py",
                                        "$(SRCROOT)/LiteNativeStore/PersonalService.plist"]
            and str(check.get("alwaysOutOfDate")) == "1"
            and phases.index(check) < next(i for i, ph in enumerate(phases) if ph["isa"] == "PBXSourcesBuildPhase"),
            "Store origin validation must run before compiling on every archive")
    # Execute the generated phase against isolated inputs. Empty production
    # config must block Archive (ACTION=install), but not simulator tests.
    sample = output / "origin.plist"
    import plistlib
    for action, origin, should_allow in (("build", "", True), ("install", "", False),
                                         ("archive", "http://service.example.org", False),
                                         ("install", "https://personal.example.org", True)):
        sample.write_bytes(plistlib.dumps({"ProductionOrigin": origin}))
        result = subprocess.run(["/bin/sh", "-c", check["shellScript"]], capture_output=True, text=True,
                                env={"ACTION": action, "PATH": "/usr/bin:/bin",
                                     "SCRIPT_INPUT_FILE_0": str(ios / "ci/check_store_origin.py"),
                                     "SCRIPT_INPUT_FILE_1": str(sample),
                                     "WOUNDLITE_NATIVE_SANDBOX_ORIGIN": "https://sandbox.example.org",
                                     "WOUNDLITE_BACKEND_URL": "https://research.example.org"})
        require((result.returncode == 0) == should_allow and
                (should_allow or "WoundLite store archive blocked" in result.stderr),
                f"Unexpected production guard result for {action}")

    parent = {child: key for key, group in objects.items() for child in group.get("children", [])}

    def resource_path(ref):
        path = Path(objects[ref].get("path", ""))
        while ref in parent:
            ref = parent[ref]
            path = Path(objects[ref].get("path", "")) / path
        return (output / path).resolve()

    resources = [resource_path(objects[build_file]["fileRef"]) for phase in app["buildPhases"]
                 if objects[phase]["isa"] == "PBXResourcesBuildPhase" for build_file in objects[phase]["files"]]
    for expected in (ios / "LiteNativeStore/PersonalService.plist", ios / "LiteNativeSandbox/PrivacyInfo.xcprivacy",
                     ios.parent / "site/privacy/store/woundlite.html"):
        matches = [path for path in resources if path.name == expected.name]
        require(matches == [expected] and expected.is_file(), f"{expected.name} must come from {expected}")

    require(not any(path.name == "PrivacyApproval.sha256" for path in resources),
            "Privacy approval must remain a build input only")
    verify_privacy_phase(ios, output, phases)


def verify_privacy_phase(ios, output, phases):
    checks = [phase for phase in phases if phase["isa"] == "PBXShellScriptBuildPhase"
              and "check_store_privacy.py" in " ".join(phase.get("inputPaths", []))]
    require(len(checks) == 1, "Missing or duplicated archive privacy check")
    check = checks[0]
    require(check["inputPaths"] == ["$(SRCROOT)/ci/check_store_privacy.py",
                                    "$(SRCROOT)/../site/privacy/store/woundlite.html",
                                    "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/woundlite.html",
                                    "$(SRCROOT)/LiteNativeStore/PrivacyApproval.sha256"]
            and str(check.get("alwaysOutOfDate")) == "1"
            and phases.index(check) > max(i for i, ph in enumerate(phases) if ph["isa"] == "PBXResourcesBuildPhase"),
            "Check the bundled notice after copying resources on every store archive")
    source, bundled, approval = (output / name for name in ("source.html", "woundlite.html", "approval"))
    script = ios / "ci/check_store_privacy.py"
    tracked = ios / "LiteNativeStore/PrivacyApproval.sha256"
    require(script.is_file() and tracked.is_file() and not tracked.is_symlink(),
            "Missing checked-in privacy guard or approval file")

    def run(action, allow, label, page=source, pin=approval):
        result = subprocess.run(["/bin/sh", "-c", check["shellScript"]], capture_output=True, text=True,
                                env={"ACTION": action, "PATH": "/usr/bin:/bin", "SCRIPT_INPUT_FILE_0": str(script),
                                     "SCRIPT_INPUT_FILE_1": str(page), "SCRIPT_INPUT_FILE_2": str(bundled),
                                     "SCRIPT_INPUT_FILE_3": str(pin)})
        require((result.returncode == 0) == allow and
                (allow or "WoundLite store archive blocked" in result.stderr),
                f"Unexpected privacy check for {action}, {label}. {result.stderr.strip()}")

    # CI checks the tracked inputs with a stand-in for the copied resource.
    # Only the explicit PENDING state permits CI to proceed with a blocked archive.
    page = ios.parent / "site/privacy/store/woundlite.html"
    require(not page.is_symlink() and 0 < page.stat().st_size <= 1024 * 1024,
            "Expected a nonempty publication source up to 1 MiB")
    bundled.write_bytes(page.read_bytes())
    pending = tracked.read_bytes() in (b"PENDING", b"PENDING\n")
    # Inspect the real markup even when the approval check would exit early.
    # The actual archive guard never receives allow_draft.
    import runpy
    validator = runpy.run_path(str(script))
    validator["check_layout"](page.read_bytes(), allow_draft=pending)
    run("install", not pending, "checked-in privacy notice", page, tracked)
    print("Store privacy approval pending. Archive blocked." if pending else "Approved store notice verified.")

    # Only temporary fixtures receive synthetic approvals.
    fixture = (b'<meta name="woundailite-audience" content="app-store">'
               b'<input type="radio" name="policy-language" id="read-zh" checked>'
               b'<input type="radio" name="policy-language" id="read-en">'
               b'<section lang="zh-Hant">one</section><section lang="en">two</section>')
    source.write_bytes(fixture)
    bundled.write_bytes(fixture)
    run("archive", False, "missing approval")
    approval.write_text("PENDING\n")
    run("build", True, "simulator")
    run("install", False, "pending approval")
    approval.write_text("0" * 64)
    run("archive", False, "stale approval")
    approval.write_text(hashlib.sha256(fixture).hexdigest() + "\n")
    run("install", True, "approved fixture")
    run("archive", True, "approved fixture")
    bundled.write_bytes(fixture + b"changed")
    run("install", False, "mismatched bundle")
    bundled.unlink()
    run("archive", False, "missing bundle")
    bundled.symlink_to(source)
    run("install", False, "linked bundle")
    bundled.unlink()
    largest = fixture.ljust(1024 * 1024)
    source.write_bytes(largest)
    bundled.write_bytes(largest)
    approval.write_text(hashlib.sha256(largest).hexdigest())
    run("install", True, "1 MiB fixture")
    for invalid in (largest + b" ", fixture.replace(b"one", b"<!--empty-->"),
                    fixture.replace(b"two", b"<p>&nbsp;</p>"), fixture.replace(b"zh-Hant", b"zh-hant"),
                    fixture.replace(b"</section>", b"", 1), fixture.replace(b"read-zh", b"other"),
                    fixture.replace(b'read-en">', b'read-en" checked>'),
                    fixture + b'<meta name="woundailite-status" content="draft">',
                    fixture + b"Draft for review", fixture + "尚未生效".encode(),
                    fixture + b"Under review \xc2\xb7", fixture + "待核實".encode(),
                    fixture + b'<meta name="robots" content="noindex">',
                    fixture + b"TestFlight", fixture.replace(b"app-store", b"beta"),
                    fixture.replace(b"zh-Hant", b"en"), fixture.replace(b'"en"', b'"fr"')):
        source.write_bytes(invalid)
        bundled.write_bytes(invalid)
        approval.write_text(hashlib.sha256(invalid).hexdigest())
        run("install", False, "invalid fixture even with matching approval")


if __name__ == "__main__":
    ios = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix=".ci-store-profile-", dir=ios) as directory:
        verify(ios, Path(directory))
        verify_commerce_profiles(ios, Path(directory))
    subprocess.run([sys.executable, "-ISB", str(ios / "ci/test_store_origin.py")], check=True)
    print("Store archive scheme, app and test settings, and app resources verified.")
