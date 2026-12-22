"""Check the generated store profile without building, signing or changing the main project."""
import json
import sys
from pathlib import Path
import subprocess
import tempfile
from xml.etree import ElementTree


def require(condition, message):
    if not condition:
        raise ValueError(message)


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
    for expected in (ios / "LiteNativeStore/PersonalService.plist", ios / "LiteNativeSandbox/PrivacyInfo.xcprivacy"):
        matches = [path for path in resources if path.name == expected.name]
        require(matches == [expected] and expected.is_file(), f"{expected.name} must come from {expected}")


if __name__ == "__main__":
    ios = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix=".ci-store-profile-", dir=ios) as directory:
        verify(ios, Path(directory))
    subprocess.run([sys.executable, "-ISB", str(ios / "ci/test_store_origin.py")], check=True)
    print("Store archive scheme, app and test settings, and app resources verified.")
