"""Unsigned Apple checks and offline XCTest. Only summarized evidence leaves runner temp."""

import json
import os
import platform
import plistlib
import re
import subprocess
import sys
import time
from datetime import datetime
from hashlib import sha256
from pathlib import Path
from uuid import uuid4
from zipfile import ZIP_DEFLATED, BadZipFile, ZipFile

ROOT = Path(__file__).resolve().parents[1]
SCHEME = ["-project", "Roomwork.xcodeproj", "-scheme", "Roomwork"]
UNSIGNED = ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY="]
LIMIT = 12 * 1024 * 1024
BUILD_SECONDS = 930
DIAGNOSTIC_SECONDS = 45
INVENTORY_SECONDS = 120
# Preserve the swiftc probe, boot, bootstatus and the existing minimum launch window.
POST_INVENTORY_SECONDS = 30 + 30 + 270 + 150
capture_end = None

# One continuation of job 4. The device step passed before the simulator build timed out.
JOB4 = {
    "builtInThisJob": False,
    "run": 52550189863,
    "job": 162590200305,
    "attempt": 1,
    "jobConclusion": "failure",
    "deviceStep": "success",
    "commit": "a4b345d183a0188e548838118607998fea0459ae",
    "tree": "febd13df53af5f56cff5418519a39ad48b148aef",
    "ciManifestSHA256": "a3f98f52b6dbf58fe6e9b7cb67301d4d3f380172508e3c2b5bc078ac8097e1dc",
    "diagnosticsSHA256": "fa44202fc5b0f387a6ded36b78ef1e92c48b424c82d4bcdd746eaab50353430d",
    "unsignedReleaseArm64SHA256": "5ba8ce74c8368b00315fc422604aa95e844ada06ec651d2a634fe200b7e31cfc",
}
INPUT_NAMES_SHA256 = "c3c284b593787f2b0147954543278ee8a7920989db84826c2befff15469086b5"
PRIOR_RECIPES = {
    ".github/workflows/roomwork-ios.yml": "114f61a75df45f740b0c7d6eb5cf6473bdf4da1f7e67c662d872bdeb01cb613f",
    "core/ios/CI/apple.py": "6ef340d4a10e0d94c9704feb13fa182639521885ea19d474b0fc23eb11b6d9d4",
}
CONTINUATION_SHA256 = "44d2a96486d5e410e72184eaa79f096eae161e01090692e5243b62ed42d6c328"


def require(test, message):
    if not test:
        raise SystemExit(message)


def capture(*args, timeout=30):
    require(args[0] in {"xcodebuild", "git", "xcrun"}, "Unexpected Apple build command")
    if capture_end is not None:
        timeout = min(timeout, int(capture_end - time.time()))
        require(timeout > 0, "Diagnostic deadline reached. Teardown time reserved.")
    label = args[1] if args[0] == "xcrun" else args[0]
    try:
        result = subprocess.run(
            ["/usr/bin/" + args[0], *args[1:]],
            check=False,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise SystemExit(f"{label} timed out after {timeout}s") from None
    if result.returncode:
        kinds = classify((result.stderr or "")[-65536:] + (result.stdout or "")[-65536:])
        raise SystemExit(f"{label} exited {result.returncode}, categories {kinds}")
    return result.stdout.strip()


def choose_phone(inventory):
    runtimes = [
        runtime
        for runtime in inventory["runtimes"]
        if runtime.get("isAvailable")
        and runtime["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
        and re.fullmatch(r"26\.\d{1,2}(?:\.\d{1,2})?", runtime["version"])
    ]

    def preference(runtime):
        version = tuple(map(int, runtime["version"].split(".")))
        return version[:2] == (26, 5), version

    for runtime in sorted(runtimes, key=preference, reverse=True):
        phones = [
            p
            for p in inventory["devices"].get(runtime["identifier"], [])
            if p.get("isAvailable")
            and p.get("deviceTypeIdentifier", "").startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-")
            and p["state"] in ("Booted", "Shutdown")
            and re.fullmatch(r"iPhone [A-Za-z0-9 .()-]+", p["name"])
            and re.fullmatch(r"[A-Fa-f0-9-]{36}", p["udid"])
        ]
        if phones:
            phone = min(phones, key=lambda p: (p["name"] != "iPhone 17", p["name"], p["udid"]))
            return runtime["version"], phone
    raise SystemExit("No available iPhone on an installed iOS 26.x runtime for the selected Xcode")


def simulator_inventory(deadline):
    remaining = max(0, int(deadline - time.time()))
    limit = max(0, min(INVENTORY_SECONDS, remaining - POST_INVENTORY_SECONDS))
    print(f"Simulator inventory start limit={limit}s build_remaining={remaining}s", flush=True)
    started = time.monotonic()
    status = "failed"
    try:
        require(limit > 0, "insufficient build time")
        raw = capture("xcrun", "simctl", "list", "-j", timeout=limit)
        selected = choose_phone(json.loads(raw))
        require(deadline - time.time() >= POST_INVENTORY_SECONDS, "insufficient build time")
        status = "ready"
        return selected
    except SystemExit as error:
        # capture and choose_phone return only fixed diagnostics, categories and numbers.
        raise SystemExit(f"Simulator inventory: {error}") from None
    except OSError:
        raise SystemExit("Simulator inventory: command unavailable") from None
    except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
        raise SystemExit("Simulator inventory: malformed response") from None
    finally:
        elapsed = time.monotonic() - started
        remaining = max(0, int(deadline - time.time()))
        print(f"Simulator inventory {status} elapsed={elapsed:.1f}s build_remaining={remaining}s", flush=True)


def prepare(work):
    work.mkdir()
    deadline = time.time() + BUILD_SECONDS
    (work / "deadline").write_text(str(deadline))
    sha = os.environ["GITHUB_SHA"]
    require(re.fullmatch("[a-f0-9]{40}", sha) and capture("git", "rev-parse", "HEAD") == sha, "Wrong revision")
    require(platform.machine() == "x86_64", "Unsigned simulator testing requires the standard Intel image")
    xcode = capture("xcodebuild", "-version")
    require(xcode == "Xcode 26.6\nBuild version 17F113", "Expected Xcode 26.6 build 17F113")
    ios = capture("xcrun", "--sdk", "iphoneos", "--show-sdk-version")
    sim = capture("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version")
    require(ios == sim == "26.5", "Unexpected iOS SDK")
    runtime, phone = simulator_inventory(deadline)
    info = {
        "commit": sha,
        "xcode": xcode,
        "iosSDK": ios,
        "simulatorSDK": sim,
        "runtime": runtime,
        "phone": phone["name"],
        "arch": platform.machine(),
        "macOS": platform.mac_ver()[0],
        "swift": capture("xcrun", "swiftc", "--version").splitlines()[0],
    }
    print(json.dumps(info), flush=True)
    (work / "build.json").write_text(json.dumps(info))
    (work / "destination").write_text(phone["udid"])
    if phone["state"] != "Booted":
        capture("xcrun", "simctl", "boot", phone["udid"])
    if continuation_slot():
        (work / "boot-pending").write_text(phone["udid"])
        print("Boot requested. Readiness required after Debug compilation.", flush=True)
        return
    capture("xcrun", "simctl", "bootstatus", phone["udid"], "-b", timeout=270)
    print("iPhone boot confirmed")
    print(f"Build time remaining after boot={max(0, int(deadline - time.time()))}s", flush=True)


def classify(raw):
    signals = {
        "debug dylib": r"Roomwork\.debug\.dylib",
        "loader": r"dyld|library not loaded|symbol not found|no LC_RPATH|missing framework",
        "signature": r"code sign|codesign|signature invalid",
        "abort": r"SIGABRT|signal abrt|abort trap|signal 6\b",
        "bootstrap": r"bootstrapping|early unexpected exit|failed to launch|not running",
        "environment": r"No Observable object|environment object",
        "assertion": r"XCTAssert|assertion fail",
        "exception": r"uncaught exception|fatal error|EXC_BAD_ACCESS",
        "permission": r"not permitted|denied|missing entitlement|permission",
        "runtime": r"invalid device|runtime not found|unavailable device|CoreSimulator",
        "architecture": r"wrong architecture|incompatible architecture|bad cpu type",
        "installation": r"install failed|failed to install|bundle is invalid",
        "plist": r"Info.plist|missing bundle identifier",
        "timeout": r"timeout|timed out",
    }
    return [tag for tag, pattern in signals.items() if re.search(pattern, raw, re.IGNORECASE)]


def inspect_binary(binary):
    loads = capture("xcrun", "otool", "-l", str(binary))
    links = capture("xcrun", "otool", "-L", str(binary))
    known = ("SwiftUI", "Foundation", "UIKit", "Security", "CryptoKit", "XCTest")
    libraries = [lib for lib in known if f"/{lib}.framework/" in links]
    runpaths = [path for path in ("@executable_path/Frameworks", "@loader_path/Frameworks") if f"path {path} " in loads]
    signed = "cmd LC_CODE_SIGNATURE" in loads
    print(
        "Mach-O inspection",
        {
            "signedCommand": signed,
            "frameworks": libraries,
            "runpaths": runpaths,
            "debugImage": "Roomwork.debug.dylib" in links,
        },
        flush=True,
    )
    require(not signed, "Unexpected signature load command. Stop before launch or packaging.")
    require("Roomwork.debug.dylib" not in links, "Unexpected Debug image")


def crash_summary(raw, start, end):
    """Only matching reports may contribute fixed categories and image-relative offsets."""
    try:
        header, body = raw.split("\n", 1)
        metadata, report = json.loads(header), json.loads(body)
        if not isinstance(metadata, dict) or not isinstance(report, dict):
            return None
        bundle = "local.roomwork.Roomwork"
        identities = []
        if "bundleID" in metadata:
            identities.append(metadata["bundleID"])
        info = report.get("bundleInfo", {})
        if not isinstance(info, dict):
            return None
        if "CFBundleIdentifier" in info:
            identities.append(info["CFBundleIdentifier"])
        stamp = report["captureTime"]
        pattern = "%Y-%m-%d %H:%M:%S.%f %z" if "." in stamp else "%Y-%m-%d %H:%M:%S %z"
        timestamp = datetime.strptime(stamp, pattern).timestamp()
        overlap = "." not in stamp and timestamp < start < timestamp + 1
        if not (
            start <= end
            and timestamp <= end
            and (timestamp >= start or overlap)
            and report["procName"] == "Roomwork"
            and metadata.get("app_name", "Roomwork") == "Roomwork"
            and identities
            and all(identity == bundle for identity in identities)
        ):
            return None
        signal = report.get("exception", {}).get("signal")
        labels = classify(json.dumps([report.get(k) for k in ("exception", "termination", "asi")]))
        frames = []
        for thread in report.get("threads", []):
            if thread.get("triggered") is not True:
                continue
            for frame in thread.get("frames", [])[:24]:
                index, offset = frame.get("imageIndex"), frame.get("imageOffset")
                if type(index) is not int or type(offset) is not int or not (0 <= offset < 2**32):
                    continue
                if not 0 <= index < len(report.get("usedImages", [])):
                    continue
                image = report["usedImages"][index].get("name")
                if image in ("Roomwork", "SwiftUI", "UIKitCore", "libswiftCore.dylib", "dyld", "XCTestCore"):
                    frames.append(f"{image}+{offset}")
        return {
            "timing": "same-second-overlap" if overlap else "in-window",
            "signal": signal if signal in ("SIGABRT", "SIGSEGV", "SIGBUS", "SIGTRAP", "SIGILL") else "unknown",
            "categories": labels,
            "frames": frames[:5],
        }
    except (KeyError, IndexError, TypeError, ValueError, AttributeError, RecursionError):
        return None


def report_crash(work, started):
    # Access only this job's private simulator and its result bundle. Never crawl host profiles.
    bundle = work / "tests.xcresult"
    diagnostics = work / "diagnostics"
    if bundle.is_dir():
        try:
            capture(
                "xcrun",
                "xcresulttool",
                "export",
                "diagnostics",
                "--path",
                str(bundle),
                "--output-path",
                str(diagnostics),
                timeout=15,
            )
        except SystemExit:
            print("No exportable test diagnostics")
    end = time.time()
    possible = None
    if diagnostics.is_dir():
        for path in diagnostics.rglob("Roomwork*.ips"):
            if (
                path.is_symlink()
                or not path.resolve().is_relative_to(diagnostics.resolve())
                or not path.is_file()
                or path.stat().st_size > 4_194_304
            ):
                continue
            summary = crash_summary(path.read_text(errors="replace"), started, end)
            if summary and summary["timing"] == "same-second-overlap":
                possible = summary
            elif summary:
                print("Current app crash", json.dumps(summary))
                return
    if possible:
        print("Same-second report, attribution unconfirmed", json.dumps(possible))
    destination = work / "destination"
    if destination.is_file() and re.fullmatch(r"[A-Fa-f0-9-]{36}", destination.read_text()):
        # The direct launch has no xcresult. Ask only this simulator about the app process.
        interval = min(120, max(1, int(time.time() - started) + 1))
        try:
            output = capture(
                "xcrun",
                "simctl",
                "spawn",
                destination.read_text(),
                "log",
                "show",
                "--style",
                "compact",
                "--last",
                f"{interval}s",
                "--predicate",
                'process == "Roomwork"',
                timeout=8,
            )
            print("Simulator log categories", classify(output[-65536:]))
        except SystemExit:
            print("Simulator log unavailable")
    print("No complete matching crash report. Cause unconfirmed.")


def end_process(process):
    if process.poll() is None:
        process.terminate()
    try:
        process.wait(timeout=4)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=4)


def secondary(label, operation):
    """Keep the original build or launch failure when a second operation also fails."""
    try:
        operation()
    except (OSError, ValueError, KeyError, TypeError, SystemExit, subprocess.TimeoutExpired) as error:
        print(f"{label} failed ({type(error).__name__})", flush=True)
        return False
    return True


def stable_launch(process, ready, timeout):
    deadline = time.monotonic() + timeout
    while process.poll() is None and time.monotonic() < deadline:
        if ready():
            # Ignore a marker followed by a crash during initial rendering.
            time.sleep(2)
            return process.poll() is None and ready()
        time.sleep(0.2)
    return False


def failed_result(work):
    bundle = work / "tests.xcresult"
    if not bundle.exists():
        print("No XCTest result bundle produced")
        return
    try:
        raw = capture("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle), timeout=12)
        summary = json.loads(raw)
        require(isinstance(summary, dict), "Invalid result")
    except (SystemExit, ValueError):
        print("XCTest summary absent or incomplete")
        return
    counts = {
        key: summary[key]
        for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests")
        if type(summary.get(key)) is int
    }
    print("XCTest failure summary", json.dumps(counts), classify(raw))


def xcode(work, name, destination, *args):
    log = work / (name + ".log")
    remaining = int(float((work / "deadline").read_text()) - time.time())
    require(remaining > 0, "No build budget left before diagnostics")
    started = time.time()
    with log.open("wb") as output:
        command = [
            "/usr/bin/xcodebuild",
            *SCHEME,
            "-destination",
            destination,
            "-derivedDataPath",
            str(work / "DerivedData"),
            *UNSIGNED,
            *args,
        ]
        run = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT)
        try:
            run.wait(timeout=remaining)
        except subprocess.TimeoutExpired:
            secondary("Timed out build teardown", lambda: end_process(run))
            print(f"{name} timed out. Diagnostic reserve retained.")
            if name == "simulator-tests":
                secondary("XCTest diagnosis", lambda: failed_result(work))
                secondary("Crash diagnosis", lambda: report_crash(work, started))
            raise SystemExit("Build deadline exceeded") from None
    raw = log.read_text(errors="replace")
    counts = re.findall(r"Executed \d+ tests?, with \d+ failures?", raw)
    print("\n".join(dict.fromkeys(counts)))
    if run.returncode:
        files = {
            f.name
            for folder in ("Roomwork", "Shared", "RoomworkTests", "RoomworkUITests")
            for f in (ROOT / folder).glob("*.swift")
        }
        locations = sorted(
            {
                line
                for line in re.findall(r"\b[A-Za-z]+\.swift:\d+(?::\d+)?: error:", raw)
                if line.partition(":")[0] in files
            }
        )
        print("Build or test diagnostics", classify(raw), locations[:20], flush=True)
        if name == "simulator-tests":
            secondary("XCTest diagnosis", lambda: failed_result(work))
            secondary("Crash diagnosis", lambda: report_crash(work, started))
    require(run.returncode == 0, f"{name} xcodebuild failed with exit {run.returncode}")
    print(f"{name} xcodebuild succeeded")


def app(work, sdk, configuration="Release"):
    bundle = work / "DerivedData/Build/Products" / (configuration + "-" + sdk) / "Roomwork.app"
    metadata = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(
        metadata["CFBundleIdentifier"] == "local.roomwork.Roomwork"
        and metadata["DTPlatformName"] == sdk
        and metadata["CFBundleExecutable"] == "Roomwork"
        and not (bundle / "_CodeSignature").exists()
        and not (bundle / "embedded.mobileprovision").exists(),
        "Unexpected bundle or signing material",
    )
    binary = bundle / "Roomwork"
    expected = "arm64" if sdk == "iphoneos" else "x86_64"
    require(capture("xcrun", "lipo", "-archs", str(binary)).split() == [expected], "Unexpected executable architecture")
    inspect_binary(binary)
    print(f"Verified unsigned {sdk} {expected} bundle, executable SHA256 {sha256(binary.read_bytes()).hexdigest()}")
    return bundle


def device(work):
    xcode(work, "device", "generic/platform=iOS", "-configuration", "Release", "build")
    app(work, "iphoneos")


def continuation_slot():
    expected = {
        "GITHUB_REPOSITORY": "loadxf/Roomwork",
        "GITHUB_REPOSITORY_ID": "1516185299",
        "GITHUB_REF": "refs/heads/ios/core-test",
        "GITHUB_EVENT_NAME": "push",
        "GITHUB_RUN_NUMBER": "5",
        "GITHUB_RUN_ATTEMPT": "1",
        "GITHUB_JOB": "ios",
        "GITHUB_WORKFLOW_REF": "loadxf/Roomwork/.github/workflows/roomwork-ios.yml@refs/heads/ios/core-test",
        "ROOMWORK_PUSH_BASE": JOB4["commit"],
        "DEVELOPER_DIR": "/Applications/Xcode_26.6.app/Contents/Developer",
    }
    return all(os.environ.get(key) == value for key, value in expected.items())


def same_toolchain(info):
    return (
        info["commit"] == os.environ["GITHUB_SHA"] != JOB4["commit"]
        and info["xcode"] == "Xcode 26.6\nBuild version 17F113"
        and info["iosSDK"] == info["simulatorSDK"] == info["runtime"] == "26.5"
        and info["arch"] == "x86_64"
        and info["macOS"] == "26.7.3"
        and info["swift"] == "Apple Swift version 6.3.3 (swiftlang-6.3.3.1.3 clang-2100.1.1.101)"
    )


def checkout_names():
    # Inspect the clean checkout before Xcode creates any local workspace metadata.
    root = ROOT.parents[1]
    pending = [root]
    names = []
    while pending:
        for path in pending.pop().iterdir():
            if path.is_symlink():
                return []
            name = path.relative_to(root).as_posix()
            if path.is_dir():
                if name != ".git":
                    pending.append(path)
            elif not path.is_file() or not re.fullmatch(r"[A-Za-z0-9._/-]+", name):
                return []
            elif name != "README.md":
                names.append(name)
    return sorted(names)


def bound_inputs(names):
    if len(names) != 34 or sha256("".join(name + "\n" for name in names).encode()).hexdigest() != INPUT_NAMES_SHA256:
        return False
    manifest = sha256()
    prior = sha256()
    for name in names:
        path = ROOT.parents[1] / name
        if path.resolve() != path or not path.is_file() or path.stat().st_size >= 512_000:
            return False
        data = path.read_bytes()
        if name == "core/ios/CI/apple.py":
            # Include the complete recipe, zeroing only this manifest's own digest slot.
            if data.count(CONTINUATION_SHA256.encode()) != 1:
                return False
            data = data.replace(CONTINUATION_SHA256.encode(), b"0" * 64, 1)
        digest = sha256(data).hexdigest()
        manifest.update(f"{digest}  {name}\n".encode())
        prior.update(f"{PRIOR_RECIPES.get(name, digest)}  {name}\n".encode())
    return manifest.hexdigest() == CONTINUATION_SHA256 and prior.hexdigest() == JOB4["ciManifestSHA256"]


def resolve_device(work):
    record = work / "build.json"
    info = json.loads(record.read_text())
    require("priorDeviceBuild" not in info, "Unexpected prior device record")
    if continuation_slot() and same_toolchain(info):
        names = checkout_names()
        if bound_inputs(names):
            (work / "bound-inputs").write_text(json.dumps(names))
            info["priorDeviceBuild"] = JOB4
            record.write_text(json.dumps(info))
            print("No device build in this job. Prior unsigned device evidence:", json.dumps(JOB4), flush=True)
            return
    print("Building and verifying unsigned generic iOS Release in this job.", flush=True)
    device(work)


def verify_debug(bundle, links):
    require(
        "Roomwork.debug.dylib" not in links and not (bundle / "Roomwork.debug.dylib").exists(),
        "Unexpected Debug trampoline. Recheck ENABLE_DEBUG_DYLIB.",
    )
    runner = bundle.parent / "RoomworkUITests-Runner.app"
    for host, target in ((bundle, "RoomworkTests"), (runner, "RoomworkUITests")):
        plugin = host / "PlugIns" / (target + ".xctest")
        require((plugin / target).is_file() and (plugin / "Info.plist").is_file(), f"Missing hosted {target} bundle")
        metadata = plistlib.loads((plugin / "Info.plist").read_bytes())
        require(
            metadata["CFBundleExecutable"] == target and metadata["CFBundleIdentifier"] == "local.roomwork." + target,
            f"Wrong test bundle for {target}",
        )
    print("Direct Debug executable and both hosted XCTest bundles confirmed")


def launch(work):
    phone = (work / "destination").read_text()
    destination = "platform=iOS Simulator,id=" + phone
    xcode(work, "simulator-build", destination, "-configuration", "Debug", "ARCHS=x86_64", "build-for-testing")
    bundle = app(work, "iphonesimulator", "Debug")
    verify_debug(bundle, capture("xcrun", "otool", "-L", str(bundle / "Roomwork")))
    for target, directory in [
        ("RoomworkTests", bundle),
        ("RoomworkUITests", bundle.parent / "RoomworkUITests-Runner.app"),
    ]:
        inspect_binary(directory / "PlugIns" / (target + ".xctest") / target)
    remaining = int(float((work / "deadline").read_text()) - time.time())
    pending = work / "boot-pending"
    if pending.exists() or continuation_slot():
        require(pending.read_text() == phone, "Simulator selection changed before boot confirmation")
        limit = min(270, remaining - 150)
        require(limit > 0, "Insufficient time to confirm simulator readiness before launch")
        print(f"Confirming iPhone readiness after Debug build limit={limit}s", flush=True)
        capture("xcrun", "simctl", "bootstatus", phone, "-b", timeout=limit)
        remaining = int(float((work / "deadline").read_text()) - time.time())
        print(f"iPhone boot confirmed. Build time remaining={max(0, remaining)}s", flush=True)
    require(remaining >= 150, "Too little time for a bounded launch and failure diagnostics")
    capture("xcrun", "simctl", "install", phone, str(bundle), timeout=60)
    identifier = "local.roomwork.Roomwork"
    console = work / "fixture-console.log"
    stamp = str(uuid4()).upper()
    container = Path(capture("xcrun", "simctl", "get_app_container", phone, identifier, "data"))
    require(container.is_absolute() and container.is_dir(), "Missing simulator data container")
    marker = container / "Library/Caches" / stamp
    command = [
        "/usr/bin/xcrun",
        "simctl",
        "launch",
        "--console",
        phone,
        identifier,
        "-OfflinePairingFixture",
        "-VerifySimulatorLaunch",
        stamp,
    ]
    started = time.time()
    with console.open("xb") as output:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
        stable = False
        try:
            ready = stable_launch(process, lambda: marker.is_file() and marker.read_bytes() == b"ready", 60)
            stable = ready and process.poll() is None
            require(stable, "The installed Debug app did not stay alive at offline pairing")
        finally:
            terminated = secondary(
                "App termination", lambda: capture("xcrun", "simctl", "terminate", phone, identifier, timeout=10)
            )
            closed = secondary("Console teardown", lambda: end_process(process))
            if not stable or not terminated or not closed:
                secondary(
                    "Launch diagnosis",
                    lambda: print("Launch diagnostics", classify(console.read_text(errors="replace")), flush=True),
                )
                secondary("Crash diagnosis", lambda: report_crash(work, started))
        require(terminated and closed, "Simulator launch teardown could not be confirmed")
    print("Offline pairing visible and stable. Simulator app terminated successfully.")


def test(work):
    destination = "platform=iOS Simulator,id=" + (work / "destination").read_text()
    xcode(
        work,
        "simulator-tests",
        destination,
        "-configuration",
        "Debug",
        "ARCHS=x86_64",
        "-parallel-testing-enabled",
        "NO",
        "-only-testing:RoomworkTests",
        "-only-testing:RoomworkUITests",
        "-resultBundlePath",
        str(work / "tests.xcresult"),
        "test-without-building",
    )


def required_tests():
    suites = {}
    all_names = set()
    for name in ("RoomworkTests", "RoomworkUITests"):
        methods = []
        for path in sorted((ROOT / name).glob("*.swift")):
            source = path.read_text(encoding="utf-8")
            owners = re.findall(r"^final class (\w+): XCTestCase \{", source, re.MULTILINE)
            require(owners == [path.stem], "Expected a single concrete XCTestCase per test source")
            declarations = re.findall(r"\bfunc (test\w+)\s*\(", source)
            cases = re.findall(r"\bfunc (test\w+)\(\)", source)
            require(cases and declarations == cases, "Missing or malformed XCTest methods")
            for method in cases:
                require(method not in all_names, "Duplicate XCTest name across targets")
                all_names.add(method)
                methods.append(path.stem + "/" + method)
        require(methods, "Empty test target")
        suites[name] = sorted(methods)
    return suites


def verify_tests(summary, tree):
    suites = required_tests()
    expected = {test: target for target, methods in suites.items() for test in methods}
    owners = {test.split("/")[0] for test in expected}
    found = []
    nodes = [(node, None, None) for node in tree["testNodes"]]
    while nodes:
        node, target, owner = nodes.pop()
        name = node.get("name", "")
        label = name.removesuffix(".xctest")
        if name.endswith(".xctest"):
            require(label in suites, "Unexpected XCTest bundle")
        if label in suites:
            target = label
        if label.split(".")[-1] in owners:
            owner = label.split(".")[-1]
        nodes.extend((child, target, owner) for child in node.get("children", []))
        if node["nodeType"] == "Test Case":
            require(node.get("result") == "Passed", "Failed or skipped XCTest case")
            method = node["name"].removesuffix("()")
            parts = node.get("nodeIdentifier", method).removesuffix("()").split("/")
            require(parts[-1] == method, "XCTest method does not match its identifier")
            if len(parts) > 1:
                key = parts[-2].split(".")[-1]
                require(owner in (None, key), "XCTest class mismatch")
                owner = key
            identity = f"{owner}/{method}"
            require(identity in expected and target in (None, expected[identity]), "Unexpected XCTest target or class")
            found.append(identity)
    require(
        sorted(found) == sorted(expected),
        f"Expected {len(expected)} XCTest methods, received {len(found)} matching nodes",
    )
    require(
        summary["result"] == "Passed"
        and summary["totalTestCount"] == summary["passedTests"] == len(expected)
        and summary["failedTests"] == summary["skippedTests"] == summary.get("expectedFailures", 0) == 0,
        "Unexpected failures, skips, or empty suite",
    )
    counts = {key: summary[key] for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests")}
    print(json.dumps({**counts, **{name: len(methods) for name, methods in suites.items()}}))
    return {**counts, "passed": suites}


PART_LABELS = {"Roomwork": "executable", "Info.plist": "Info.plist", "PkgInfo": "PkgInfo", "Assets.car": "Assets.car"}


def part_label(name):
    if name in PART_LABELS:
        return PART_LABELS[name]
    if re.fullmatch(r"AppIcon(20|29|40|57|60|72|76|83\.5)x\1(?:@[123]x)?(?:~(?:iphone|ipad))?\.png", name):
        return "icon"
    return "unknown"


def bundle_name(name):
    return part_label(name) != "unknown"


def validate_part(name, data):
    label = part_label(name)
    require(label != "unknown", "Archive refused [unexpected-entry] unknown")
    for category, markers in (
        ("private-path", ("/Users/", "/home/", "/private/var/", "/var/folders/", "/Volumes/", "/__w/")),
        ("signing-material", ("BEGIN PRIVATE KEY", "embedded.mobileprovision")),
        ("debug-image", ("Roomwork.debug.dylib",)),
    ):
        for marker in markers:
            require(
                not any(marker.encode(enc) in data for enc in ("utf-8", "utf-16le", "utf-16be")),
                f"Archive refused [{category}] {label}",
            )
    if label == "icon":
        require(data.startswith(b"\x89PNG\r\n\x1a\n"), "Archive refused [invalid-icon] icon")
    if label == "executable":
        require(b"__DWARF" not in data and b"__debug_info" not in data, "Archive refused [debug-section] executable")


def package(bundle, destination, info):
    label = "bundle"
    try:
        require(not bundle.is_symlink() and bundle.resolve() == bundle, "Archive refused [linked] bundle")
        parts = sorted(bundle.iterdir())
        size = 0
        for file in parts:
            label = part_label(file.name)
            require(bundle_name(file.name), "Archive refused [unexpected-entry] unknown")
            require(not file.is_symlink(), f"Archive refused [linked] {label}")
            require(file.is_file(), f"Archive refused [not-regular] {label}")
            stat = file.stat()
            require(stat.st_nlink == 1, f"Archive refused [hardlink] {label}")
            size += stat.st_size
        names = {file.name for file in parts}
        for name in ("Roomwork", "Info.plist", "Assets.car"):
            require(name in names, f"Archive refused [missing-entry] {PART_LABELS[name]}")
        require(size <= LIMIT, "Archive refused [app-size] bundle")
        for file in parts:
            label = part_label(file.name)
            validate_part(file.name, file.read_bytes())
        label = "archive"
        write_archive(parts, destination, info)
    except (OSError, BadZipFile, RuntimeError, ValueError):
        raise SystemExit(f"Archive refused [io] {label}") from None


def write_archive(parts, destination, info):
    destination.mkdir()
    archive = destination / "Roomwork-simulator.zip"
    with ZipFile(archive, "x", compression=ZIP_DEFLATED) as files:
        for file in parts:
            files.write(file, "Roomwork.app/" + file.name)
    with ZipFile(archive) as files:
        require(files.testzip() is None, "Archive refused [integrity] archive")
    report = destination / "tests.json"
    report.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    require(archive.stat().st_size + report.stat().st_size < LIMIT, "Archive refused [evidence-size] archive")
    lines = [f"{sha256(file.read_bytes()).hexdigest()}  {file.name}" for file in (archive, report)]
    (destination / "SHA256SUMS").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))


def evidence(work):
    def results(kind):
        return json.loads(
            capture("xcrun", "xcresulttool", "get", "test-results", kind, "--path", str(work / "tests.xcresult"))
        )

    info = json.loads((work / "build.json").read_text())
    info.update(verify_tests(results("summary"), results("tests")))
    if "priorDeviceBuild" in info:
        require(
            info["priorDeviceBuild"] == JOB4
            and continuation_slot()
            and same_toolchain(info)
            and bound_inputs(json.loads((work / "bound-inputs").read_text())),
            "Prior device evidence no longer matches this build",
        )
        print("Simulator report includes prior job 4 evidence only for the device build.")
    else:
        info["unsignedDeviceExecutable"] = sha256((app(work, "iphoneos") / "Roomwork").read_bytes()).hexdigest()
    xcode(
        work,
        "simulator-release",
        "generic/platform=iOS Simulator",
        "-configuration",
        "Release",
        "ARCHS=x86_64",
        "ONLY_ACTIVE_ARCH=YES",
        "SWIFT_SERIALIZE_DEBUGGING_OPTIONS=NO",
        "GCC_GENERATE_DEBUGGING_SYMBOLS=NO",
        "DEBUG_INFORMATION_FORMAT=",
        "DEPLOYMENT_POSTPROCESSING=YES",
        "STRIP_INSTALLED_PRODUCT=YES",
        "STRIP_STYLE=all",
        "build",
    )
    package(app(work, "iphonesimulator"), work / "evidence", info)


def cleanup(work):
    destination = work / "destination"
    if destination.is_file():
        phone = destination.read_text()
        require(re.fullmatch(r"[A-Fa-f0-9-]{36}", phone), "Invalid simulator selection")
        try:
            capture("xcrun", "simctl", "shutdown", phone, timeout=15)
        except SystemExit as original:
            try:
                inventory = json.loads(capture("xcrun", "simctl", "list", "devices", "-j", timeout=10))
                states = [p["state"] for group in inventory["devices"].values() for p in group if p["udid"] == phone]
            except (SystemExit, KeyError, AttributeError, ValueError, TypeError):
                raise original from None
            if states != ["Shutdown"]:
                raise
            print("Selected iPhone already shut down")


if __name__ == "__main__":
    steps = {
        "prepare": prepare,
        "device": resolve_device,
        "launch": launch,
        "test": test,
        "evidence": evidence,
        "cleanup": cleanup,
    }
    try:
        work = Path(os.environ["RUNNER_TEMP"]).resolve() / "roomwork"
        phase = sys.argv[1]
        if phase not in ("prepare", "cleanup"):
            capture_end = float((work / "deadline").read_text()) + DIAGNOSTIC_SECONDS
        steps[phase](work)
    except (OSError, ValueError, TypeError, KeyError, subprocess.TimeoutExpired) as error:
        raise SystemExit(f"Apple check failed ({type(error).__name__}). No raw diagnostics exported.") from None
