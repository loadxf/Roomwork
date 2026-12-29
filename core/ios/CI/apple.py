"""One unsigned Apple build and offline XCTest run. Only summarized evidence leaves runner temp."""
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
SCHEME = ["-project", "Roomwork.xcodeproj", "-scheme", "Roomwork"]
UNSIGNED = ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY="]
LIMIT = 12 * 1024 * 1024


def require(test, message):
    if not test:
        raise SystemExit(message)


def capture(*args):
    require(args[0] in {"xcodebuild", "git", "xcrun"}, "Unexpected Apple build command")
    result = subprocess.run(["/usr/bin/" + args[0], *args[1:]], check=False, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True)
    require(result.returncode == 0, f"{' '.join(args[:2])} exited {result.returncode}")
    return result.stdout.strip()


def choose_phone(inventory):
    runtimes = [runtime for runtime in inventory["runtimes"] if runtime.get("isAvailable")
                and runtime["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
                and re.fullmatch(r"26\.[0-5](?:\.\d+)?", runtime["version"])]
    for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
        phones = [p for p in inventory["devices"].get(runtime["identifier"], [])
                  if p.get("isAvailable") and p.get("deviceTypeIdentifier", "").startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-")
                  and p["state"] in ("Booted", "Shutdown") and re.fullmatch(r"iPhone [A-Za-z0-9 .()-]+", p["name"])
                  and re.fullmatch(r"[A-Fa-f0-9-]{36}", p["udid"])]
        if phones:
            phone = min(phones, key=lambda p: (p["name"] != "iPhone 17", p["name"], p["udid"]))
            return runtime["version"], phone
    raise SystemExit("No available iPhone on a compatible installed iOS 26.0–26.5 runtime")


def prepare(work):
    work.mkdir()
    sha = os.environ["GITHUB_SHA"]
    require(re.fullmatch("[a-f0-9]{40}", sha) and capture("git", "rev-parse", "HEAD") == sha, "Wrong revision")
    require(platform.machine() == "arm64", "Expected an ARM Mac")
    xcode = capture("xcodebuild", "-version")
    require(xcode == "Xcode 26.6\nBuild version 17F113", "Expected Xcode 26.6 build 17F113")
    ios = capture("xcrun", "--sdk", "iphoneos", "--show-sdk-version")
    sim = capture("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version")
    require(ios == sim == "26.5", "Unexpected iOS SDK")
    runtime, phone = choose_phone(json.loads(capture("xcrun", "simctl", "list", "-j")))
    info = dict(commit=sha, xcode=xcode, iosSDK=ios, simulatorSDK=sim, runtime=runtime,
                phone=phone["name"], arch=platform.machine(), macOS=platform.mac_ver()[0],
                swift=capture("xcrun", "swiftc", "--version").splitlines()[0])
    print(json.dumps(info), flush=True)
    (work / "build.json").write_text(json.dumps(info))
    (work / "destination").write_text(phone["udid"])
    if phone["state"] != "Booted":
        capture("xcrun", "simctl", "boot", phone["udid"])
    capture("xcrun", "simctl", "bootstatus", phone["udid"], "-b")
    print("iPhone boot confirmed")


def xcode(work, name, destination, *args):
    log = work / (name + ".log")
    with log.open("wb") as output:
        run = subprocess.run(["/usr/bin/xcodebuild", *SCHEME, "-destination", destination,
                              "-derivedDataPath", str(work / "DerivedData"), *UNSIGNED, *args],
                             check=False, stdout=output, stderr=subprocess.STDOUT)
    diagnostics = []
    for line in log.read_text(errors="replace").splitlines():
        if re.search(r"error:|failed \(|\*\* .* FAILED \*\*|Executed \d+ tests?|Testing failed|Testing cancelled", line, re.I):
            cleaned = re.sub(r"(?:/[^/:\s]+)+/", "", line)
            cleaned = re.sub(r"\b[0-9a-fA-F-]{36}\b", "[simulator]", cleaned)
            diagnostics.append(cleaned[:400])
    print("\n".join(dict.fromkeys(diagnostics[:60])))
    require(run.returncode == 0, f"{name} xcodebuild failed with exit {run.returncode}")
    print(f"{name} xcodebuild succeeded")


def app(work, sdk):
    bundle = work / "DerivedData/Build/Products" / ("Release-" + sdk) / "Roomwork.app"
    metadata = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(metadata["CFBundleIdentifier"] == "local.roomwork.Roomwork" and metadata["DTPlatformName"] == sdk
            and metadata["CFBundleExecutable"] == "Roomwork" and not (bundle / "_CodeSignature").exists()
            and not (bundle / "embedded.mobileprovision").exists(), "Unexpected bundle or signing material")
    binary = bundle / "Roomwork"
    require("arm64" in capture("xcrun", "lipo", "-archs", str(binary)).split(), "Missing arm64")
    print(f"Verified unsigned {sdk} arm64 bundle, executable SHA256 {sha256(binary.read_bytes()).hexdigest()}")
    return bundle


def device(work):
    xcode(work, "device", "generic/platform=iOS", "-configuration", "Release", "build")
    app(work, "iphoneos")


def test(work):
    destination = "platform=iOS Simulator,id=" + (work / "destination").read_text()
    xcode(work, "simulator-tests", destination, "-configuration", "Debug", "-parallel-testing-enabled", "NO",
          "-only-testing:RoomworkTests", "-only-testing:RoomworkUITests", "-resultBundlePath",
          str(work / "tests.xcresult"), "test")


def required_tests():
    suites = {}
    for name in ("RoomworkTests", "RoomworkUITests"):
        methods = [method for path in (ROOT / name).glob("*.swift")
                   for method in re.findall(r"\bfunc (test\w+)\(\)", path.read_text(encoding="utf-8"))]
        require(methods and len(methods) == len(set(methods)), "Missing or duplicate XCTest methods")
        suites[name] = sorted(methods)
    return suites


def verify_tests(summary, tree):
    suites = required_tests()
    names = sorted(name for methods in suites.values() for name in methods)
    found = []
    nodes = list(tree["testNodes"])
    while nodes:
        node = nodes.pop()
        nodes.extend(node.get("children", []))
        if node["nodeType"] == "Test Case":
            require(node.get("result") == "Passed", "Failed or skipped XCTest case")
            found.append(node["name"].removesuffix("()"))
    require(sorted(found) == names, f"Expected {len(names)} XCTest methods, received {len(found)} matching nodes")
    require(summary["result"] == "Passed" and summary["totalTestCount"] == summary["passedTests"] == len(names)
            and summary["failedTests"] == summary["skippedTests"] == summary.get("expectedFailures", 0) == 0,
            "Unexpected failures, skips, or empty suite")
    counts = {key: summary[key] for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests")}
    print(json.dumps({**counts, **{name: len(methods) for name, methods in suites.items()}}))
    return {**counts, "passed": suites}


def package(bundle, destination, info):
    allowed = {"Roomwork", "Info.plist", "PkgInfo", "Assets.car", "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png"}
    require(not bundle.is_symlink(), "Linked bundle")
    parts = sorted(bundle.iterdir())
    require(all(file.name in allowed and file.is_file() and not file.is_symlink() for file in parts)
            and {"Roomwork", "Info.plist", "Assets.car"} <= {file.name for file in parts}, "Unexpected app content")
    require(sum(f.stat().st_size for f in parts) <= LIMIT, "Simulator app exceeds 12 MiB")
    destination.mkdir()
    archive = destination / "Roomwork-simulator.zip"
    with ZipFile(archive, "x", compression=ZIP_DEFLATED) as files:
        for file in parts:
            data = file.read_bytes()
            require(not any(word in data for word in (b"/Users/", b"/home/runner/", b"BEGIN PRIVATE KEY")),
                    "Unexpected private path or credential material in simulator bundle")
            files.write(file, "Roomwork.app/" + file.name)
    with ZipFile(archive) as files:
        require(files.testzip() is None, "Invalid simulator zip")
    report = destination / "tests.json"
    report.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    require(archive.stat().st_size + report.stat().st_size < LIMIT, "Evidence exceeds size bound")
    lines = [f"{sha256(file.read_bytes()).hexdigest()}  {file.name}" for file in (archive, report)]
    (destination / "SHA256SUMS").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))


def evidence(work):
    def results(kind):
        return json.loads(capture("xcrun", "xcresulttool", "get", "test-results", kind,
                                  "--path", str(work / "tests.xcresult")))
    info = json.loads((work / "build.json").read_text())
    info.update(verify_tests(results("summary"), results("tests")))
    info["unsignedDeviceExecutable"] = sha256((app(work, "iphoneos") / "Roomwork").read_bytes()).hexdigest()
    xcode(work, "simulator-release", "generic/platform=iOS Simulator", "-configuration", "Release",
          "SWIFT_SERIALIZE_DEBUGGING_OPTIONS=NO", "COPY_PHASE_STRIP=YES", "build")
    package(app(work, "iphonesimulator"), work / "evidence", info)


if __name__ == "__main__":
    steps = {"prepare": prepare, "device": device, "test": test, "evidence": evidence}
    steps[sys.argv[1]](Path(os.environ["RUNNER_TEMP"]) / "roomwork")
