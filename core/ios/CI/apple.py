"""Qualify one reviewed iOS revision on a disposable Apple silicon simulator."""

import json
import os
import platform
import plistlib
import re
import stat
import subprocess
import sys
import time
from contextlib import contextmanager
from datetime import datetime
from hashlib import sha256
from pathlib import Path
from uuid import uuid4
from xml.parsers.expat import ExpatError
from zipfile import ZIP_DEFLATED, BadZipFile, ZipFile

ROOT = Path(__file__).resolve().parents[1]
SCHEME = ["-project", "Roomwork.xcodeproj", "-scheme", "Roomwork"]
UNSIGNED = ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY="]
SIMULATOR = [
    "-sdk",
    "iphonesimulator",
    "ARCHS=arm64",
    "CODE_SIGNING_ALLOWED=YES",
    "CODE_SIGN_IDENTITY=-",
    "CODE_SIGN_STYLE=Manual",
    "DEVELOPMENT_TEAM=",
    "PROVISIONING_PROFILE=",
    "PROVISIONING_PROFILE_SPECIFIER=",
]
LIMIT = 12 * 1024 * 1024
# Inside the 21-minute step reserve 45 seconds for diagnostics and 15 for startup and exit.
BUILD_SECONDS = 1200
DIAGNOSTIC_SECONDS = 45
INVENTORY_SECONDS = 120
INSTALL_SECONDS = 180
PAIRING_SECONDS = 63  # 60s polling, a final 2s stability check and rounding.
LAUNCH_SECONDS = 95  # Install and container lookup share the time above PAIRING_SECONDS.
POST_INVENTORY_SECONDS = 30 + 30 + 180 + LAUNCH_SECONDS
capture_end = None

# Bind this slot to the reviewed recipe and the same 32 product inputs as the parent.
PARENT = "484edbd60c9ed436aab6010b5d9bafe8a1683f5a"
PARENT_MANIFEST = "a9ee1572b2cff6b7cc82a9ab37a74ac2b3ff4d0a0bca5c4cf35096ac0454c35e"
INPUT_NAMES_SHA256 = "c3c284b593787f2b0147954543278ee8a7920989db84826c2befff15469086b5"
PRIOR_RECIPES = {
    ".github/workflows/roomwork-ios.yml": "d1022221adf045c102399636cf62e9dccc0fb395ad57aad245740cdbfae02324",
    "core/ios/CI/apple.py": "0f4ec39e0bb1679d3557e85d99768393ca07c0904f21522e1a7464aff740168a",
}
SLOT_SHA256 = "0e178bbb12079bf93a92ff197571b712cf94897185c7b668ad871088d11a5ed4"


def require(test, message):
    if not test:
        raise SystemExit(message)


class CommandTimeout(SystemExit):
    """Keep the timeout distinct from a nonzero command exit without parsing stderr."""


@contextmanager
def stage(name, limit=None):
    start = time.monotonic()
    detail = "" if limit is None else f" limit={limit}s"
    print(f"Phase {name} start{detail}", flush=True)
    status = "failed"
    try:
        yield
        status = "passed"
    except (CommandTimeout, subprocess.TimeoutExpired):
        status = "timeout"
        raise
    finally:
        print(f"Phase {name} {status} elapsed={time.monotonic() - start:.1f}s{detail}", flush=True)


class HostedAddition(SystemExit):
    """Only an exact, complete added-unit diagnostic can request a separate sealed-host check."""

    def __init__(self, message, entries):
        super().__init__(message)
        self.entries = entries


def hosted_additions(args, result):
    if (
        args[:3] != ("codesign", "--verify", "--strict")
        or result.returncode != 1
        or result.stdout
        or not result.stderr
        or len(result.stderr) > 65536
    ):
        return False
    host = Path(args[-1])
    if host.parts[-2:] != ("Debug-iphonesimulator", "Roomwork.app"):
        return False
    header, *entries = result.stderr.splitlines()
    prefix = f"file added: {host / 'PlugIns' / 'RoomworkTests.xctest'}"
    if (
        header == f"{host}: a sealed resource is missing or invalid"
        and bool(entries)
        and all(
            row.startswith(prefix)
            and re.fullmatch(
                r"(/(Info\.plist|RoomworkTests|_CodeSignature(/CodeResources)?|Fixtures(/[a-z]+\.json)?))?",
                row[len(prefix) :],
            )
            for row in entries
        )
    ):
        return {"PlugIns/RoomworkTests.xctest" + row[len(prefix) :] for row in entries}
    return False


def capture(*args, timeout=30):
    if args[0] == "codesign":
        require(
            len(args) == 4
            and args[1:3] in {("--verify", "--strict"), ("--display", "--verbose=4")}
            and not args[-1].startswith("-"),
            "Only read-only signature inspection is allowed",
        )
    else:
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
        raise CommandTimeout(f"{label} timed out after {timeout}s") from None
    if result.returncode:
        kinds = classify((result.stderr or "")[-65536:] + (result.stdout or "")[-65536:])
        message = f"{label} exited {result.returncode}, categories {kinds}"
        if entries := hosted_additions(args, result):
            raise HostedAddition(message, entries)
        raise SystemExit(message)
    if args[:2] == ("codesign", "--display"):
        return result.stderr.strip()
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
    # A shallow checkout still contains the commit header. Reject a merge or a multi-commit push.
    header = capture("git", "cat-file", "commit", "HEAD").partition("\n\n")[0]
    require(
        [line for line in header.splitlines() if line.startswith("parent ")] == ["parent " + PARENT], "Wrong parent"
    )
    require(
        capture("git", "rev-parse", "HEAD:README.md") == "74d0cc82a135f25e90ab20dbf8ff3dd7b4b0f480",
        "Unexpected inherited README",
    )
    names = checkout_names()
    require(bound_inputs(names), "Unreviewed build inputs")
    (work / "bound-inputs").write_text(json.dumps(names))
    require(platform.machine() == "arm64", "Expected native Apple silicon")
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
    print("Reviewed input digest verified before build", SLOT_SHA256, flush=True)
    (work / "build.json").write_text(json.dumps(info))
    (work / "destination").write_text(phone["udid"])
    if phone["state"] != "Booted":
        capture("xcrun", "simctl", "boot", phone["udid"])
        print("Simulator boot request succeeded. Readiness unconfirmed.", flush=True)
    (work / "boot-pending").write_text(phone["udid"])
    print("Boot requested. Readiness required after Debug compilation.", flush=True)


def classify(raw):
    signals = {
        "debug dylib": r"Roomwork\.debug\.dylib",
        "loader": r"dyld|library not loaded|symbol not found|no LC_RPATH|missing framework",
        "signature": r"code sign|codesign|signature invalid|invalid signature",
        "unsigned": r"code object is not signed at all",
        "sealed-resource": r"a sealed resource is missing or invalid",
        "file-added": r"file added:",
        "file-modified": r"file modified:",
        "file-missing": r"file missing:",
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


def inspect_binary(binary, *, simulator=False, harness=False):
    require(binary.is_file() and binary.resolve() == binary, "Missing or linked product executable")
    archs = capture("xcrun", "lipo", "-archs", str(binary)).split()
    # Xcode supplies the UI harness executable, which can include an Intel simulator slice.
    require(
        archs == ["arm64"] or (harness and sorted(archs) == ["arm64", "x86_64"]), "Unexpected executable architecture"
    )
    loads = capture("xcrun", "otool", "-arch", "arm64", "-l", str(binary))
    links = capture("xcrun", "otool", "-arch", "arm64", "-L", str(binary))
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
    platforms = re.findall(r"^[ \t]*PLATFORM[ \t]+(\S+)[ \t]*$", loads.upper(), re.MULTILINE)
    allowed = {"IOSSIMULATOR", "7"} if simulator else {"IOS", "2"}
    require(
        "cmd LC_BUILD_VERSION" in loads and len(platforms) == 1 and platforms[0] in allowed,
        "Unexpected Mach-O platform",
    )
    require(signed == simulator, "Unexpected signature load command state")
    require("Roomwork.debug.dylib" not in links, "Unexpected Debug image")


def verify_product(bundle, executable, *, simulator=True, harness=False, host_work=None):
    require(
        bundle.resolve() == bundle
        and not any(bundle.rglob("*.mobileprovision"))
        and not any(bundle.rglob("*.provisionprofile")),
        "Linked product or unexpected provisioning material",
    )
    inspect_binary(bundle / executable, simulator=simulator, harness=harness)
    seal = bundle / "_CodeSignature"
    if not simulator:
        require(not seal.exists() and not seal.is_symlink(), "Device product must be unsigned")
        return
    require(
        seal.resolve() == seal and (seal / "CodeResources").is_file() and not (seal / "CodeResources").is_symlink(),
        "Missing Simulator resource seal",
    )
    try:
        capture("codesign", "--verify", "--strict", str(bundle))
    except HostedAddition as issue:
        if host_work is None or not simulator or harness or executable != "Roomwork":
            raise
        print("Direct Debug host verification failed:", str(issue), flush=True)
        verify_host_view(host_work, bundle, issue.entries)

    lines = capture("codesign", "--display", "--verbose=4", str(bundle)).splitlines()
    identity = [row for row in lines if row.startswith(("Signature", "Authority=", "TeamIdentifier="))]
    require(
        sorted(identity) == ["Signature=adhoc", "TeamIdentifier=not set"],
        "Simulator signature is not identity-free ad hoc",
    )
    print("Verified ad hoc ARM64 Simulator product", "Xcode UI harness" if harness else executable, flush=True)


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
    has_result = bundle.is_dir()
    if has_result:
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
    available = diagnostics.is_dir()
    print(
        f"Crash source={'job-diagnostics' if available else 'unavailable'} "
        f"result_bundle={'present' if has_result else 'absent'}",
        flush=True,
    )
    if available:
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
            if output:
                sample = output[-65536:] if len(output) <= 65536 else output[-65536:].partition("\n")[2]
                print("Simulator log categories", launch_signals(sample))
            else:
                print("Simulator log empty")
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


XCODE_TAIL_BYTES = 64 * 1024
PLANNING_HEADERS = {
    b"ComputeTargetDependencyGraph": "dependencies",
    b"Prepare packages": "packages",
    b"GatherProvisioningInputs": "build-inputs",
    b"CreateBuildDescription": "build-description",
}
WORK_LABELS = {
    b"PreparePackages": "packages",
    b"WriteAuxiliaryFile": "auxiliary-files",
    b"CompileAssetCatalog": "assets",
    b"CompileAssetCatalogVariant": "assets",
    b"SwiftDriver": "swift-driver",
    b"SwiftEmitModule": "swift-module",
    b"SwiftCompile": "swift-compile",
    b"CompileC": "native-compile",
    b"Ld": "link",
    b"ProcessInfoPlistFile": "plist",
    b"CopySwiftLibs": "swift-libraries",
    b"Touch": "touch",
}


def log_tail(log):
    # A writer may still own the file. Never follow its growth or interpret a cut first line.
    with log.open("rb", buffering=0) as src:
        size = src.seek(0, os.SEEK_END)
        offset = src.seek(max(0, size - XCODE_TAIL_BYTES - 1))
        data = src.read(min(size, XCODE_TAIL_BYTES + 1))
    partial = "yes" if data and not data.endswith(b"\n") else "no"
    if offset > 0:
        return data.partition(b"\n")[2], "tail", partial
    return data, "full" if data else "empty", partial


def last_work(log):
    try:
        data, sample, partial = log_tail(log)
    except OSError:
        return "sample=unavailable last_observed=none"
    # Task headers indicate observed work, never completion or the reason for a stall.
    for line in reversed(data.split(b"\n")[:-1]):
        if label := PLANNING_HEADERS.get(line.removesuffix(b"\r")):
            break
        token, separator, _ = line.partition(b" ")
        if separator and token in WORK_LABELS:
            label = WORK_LABELS[token]
            break
    else:
        label = "none"
    signals = ",".join(classify(data.decode(errors="replace"))) or "none"
    return f"sample={sample} partial={partial} last_observed={label} signals={signals}"


def xcode(work, name, destination, *args):
    require(name in {"device", "simulator-build", "simulator-tests", "simulator-release"}, "Unknown build phase")
    # Phase-specific options must never select a different SDK, signer or device.
    require(
        not any(
            option.startswith(
                (
                    "CODE_SIGN",
                    "DEVELOPMENT_TEAM",
                    "PROVISIONING_",
                    "OTHER_CODE_SIGN_FLAGS",
                    "SDKROOT",
                    "ARCHS",
                    "-allowProvisioning",
                    "-sdk",
                    "-destination",
                    "-xcconfig",
                )
            )
            for option in args
        ),
        "Unexpected signing or destination override",
    )
    if name == "device":
        require(destination == "generic/platform=iOS", "Unexpected device destination")
    elif name == "simulator-release":
        require(destination == "generic/platform=iOS Simulator", "Unexpected Simulator Release destination")
    else:
        require(
            re.fullmatch(r"platform=iOS Simulator,id=[A-Fa-f0-9-]{36}", destination), "Unexpected Simulator destination"
        )
    log = work / (name + ".log")
    deadline = float((work / "deadline").read_text())
    started = time.time()
    tick = time.monotonic()
    remaining = int(deadline - started)
    require(remaining > 0, "No build budget left before diagnostics")
    print(f"Xcode phase={name} build_remaining={remaining}s", flush=True)
    with log.open("wb") as output:
        command = [
            "/usr/bin/xcodebuild",
            *SCHEME,
            "-destination",
            destination,
            "-derivedDataPath",
            str(work / "DerivedData"),
            *(UNSIGNED if name == "device" else SIMULATOR),
            *args,
        ]
        run = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT)

        # Process creation consumes the same budget. A clock rollback cannot extend this wait.
        def budget(now):
            return max(0, min(int(deadline - time.time()), remaining - int(now - tick)))

        limit = budget(time.monotonic())
        try:
            run.wait(timeout=limit)
        except subprocess.TimeoutExpired:
            stopped = time.monotonic()
            left = budget(stopped)
            print(f"{name} timed out. Diagnostic reserve retained.", flush=True)
            reaped = secondary("Timed out build teardown", lambda: end_process(run))
            teardown = time.monotonic() - stopped
            print(
                f"elapsed={stopped - tick:.1f}s build_remaining={left}s wait_limit={limit}s "
                f"child={'reaped' if reaped else 'unconfirmed'} teardown={teardown:.1f}s",
                flush=True,
            )
            if name == "simulator-build" and (work / "boot-pending").is_file():
                print("boot=pending", flush=True)
            print(last_work(log), flush=True)
            if name == "simulator-tests":
                secondary("XCTest diagnosis", lambda: failed_result(work))
                secondary("Crash diagnosis", lambda: report_crash(work, started))
            raise CommandTimeout("Build deadline exceeded") from None
    raw = log_tail(log)[0].decode(errors="replace")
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


def bundle_info(bundle):
    path = bundle / "Info.plist"
    require(
        path.resolve() == path and path.is_file() and path.stat().st_nlink == 1, "Missing or redirected bundle metadata"
    )
    return plistlib.loads(path.read_bytes())


def app(work, sdk, configuration="Release"):
    bundle = work / "DerivedData/Build/Products" / (configuration + "-" + sdk) / "Roomwork.app"
    metadata = bundle_info(bundle)
    require(
        metadata["CFBundleIdentifier"] == "local.roomwork.Roomwork"
        and metadata["DTPlatformName"] == sdk
        and metadata["CFBundleExecutable"] == "Roomwork"
        and sdk in {"iphoneos", "iphonesimulator"},
        "Unexpected product bundle",
    )
    debug_host = configuration == "Debug" and sdk == "iphonesimulator"
    verify_product(bundle, "Roomwork", simulator=sdk == "iphonesimulator", host_work=work if debug_host else None)
    binary = bundle / "Roomwork"
    print(f"Verified {sdk} arm64 executable SHA256 {sha256(binary.read_bytes()).hexdigest()}")
    return bundle


def device(work):
    info = json.loads((work / "build.json").read_text())
    require("priorDeviceBuild" not in info and "unsignedDeviceExecutable" not in info, "Unexpected prior device record")
    xcode(work, "device", "generic/platform=iOS", "-configuration", "Release", "build")
    binary = app(work, "iphoneos") / "Roomwork"
    info["unsignedDeviceExecutable"] = sha256(binary.read_bytes()).hexdigest()
    (work / "build.json").write_text(json.dumps(info))


def reviewed_slot():
    expected = {
        "GITHUB_REPOSITORY": "loadxf/Roomwork",
        "GITHUB_REPOSITORY_ID": "1516185299",
        "GITHUB_REF": "refs/heads/ios/core-test",
        "GITHUB_EVENT_NAME": "push",
        "GITHUB_RUN_NUMBER": "8",
        "RUNNER_ENVIRONMENT": "github-hosted",
        "RUNNER_OS": "macOS",
        "RUNNER_ARCH": "ARM64",
        "ROOMWORK_PRIVATE": "true",
        "GITHUB_RUN_ATTEMPT": "1",
        "GITHUB_JOB": "ios",
        "GITHUB_WORKFLOW_REF": "loadxf/Roomwork/.github/workflows/roomwork-ios.yml@refs/heads/ios/core-test",
        "ROOMWORK_PUSH_BASE": PARENT,
        "DEVELOPER_DIR": "/Applications/Xcode_26.6.app/Contents/Developer",
    }
    sha = os.environ.get("GITHUB_SHA", "")
    return (
        bool(re.fullmatch("[a-f0-9]{40}", sha))
        and sha != PARENT
        and sha == os.environ.get("GITHUB_WORKFLOW_SHA")
        and all(os.environ.get(key) == value for key, value in expected.items())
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
            if data.count(SLOT_SHA256.encode()) != 1:
                return False
            data = data.replace(SLOT_SHA256.encode(), b"0" * 64, 1)
        digest = sha256(data).hexdigest()
        manifest.update(f"{digest}  {name}\n".encode())
        prior.update(f"{PRIOR_RECIPES.get(name, digest)}  {name}\n".encode())
    return manifest.hexdigest() == SLOT_SHA256 and prior.hexdigest() == PARENT_MANIFEST


def verify_plugin(host, target):
    directory = host / "PlugIns"
    plugin = directory / (target + ".xctest")
    require(
        directory.resolve() == directory
        and directory.is_dir()
        and list(directory.iterdir()) == [plugin]
        and plugin.resolve() == plugin
        and (plugin / target).is_file(),
        f"Unexpected hosted {target} layout",
    )
    metadata = bundle_info(plugin)
    require(
        metadata.get("DTPlatformName", "iphonesimulator") == "iphonesimulator"
        and metadata["CFBundleExecutable"] == target
        and metadata["CFBundleIdentifier"] == "local.roomwork." + target,
        f"Wrong test bundle for {target}",
    )
    verify_product(plugin, target)


def host_chunks(path, size):
    with path.open("rb") as source:
        while size:
            block = source.read(min(size, 65536))
            require(block, "Short Debug host read")
            size -= len(block)
            yield block
        require(not source.read(1), "Growing Debug host file")


def host_inventory(root):
    # Include directories so an extra empty container or a redirected subtree cannot disappear in comparison.
    files = {}
    pending = [root]
    remaining = 256 * 1024 * 1024
    while pending:
        for path in pending.pop().iterdir():
            entry = path.lstat()
            name = path.relative_to(root).as_posix()
            require(len(files) < 2048 and path.resolve() == path and not path.is_symlink(), "Unsafe Debug host path")
            if stat.S_ISDIR(entry.st_mode):
                pending.append(path)
                files[name] = None
                continue
            remaining -= entry.st_size
            require(stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1 and remaining >= 0, "Unsafe Debug host file")
            digest = sha256()
            for block in host_chunks(path, entry.st_size):
                digest.update(block)
            files[name] = digest.digest()
    return files


def verify_host_view(work, bundle, reported):
    require(
        reviewed_slot() and float((work / "deadline").read_text()) - time.time() > 150,
        "Hosted verification outside reviewed slot or launch budget",
    )
    require(bundle == work / "DerivedData/Build/Products/Debug-iphonesimulator/Roomwork.app", "Wrong Debug host")
    names = json.loads((work / "bound-inputs").read_text())
    require(bound_inputs(names), "Unreviewed hosted test inputs")
    before = host_inventory(bundle)
    plugin = "PlugIns/RoomworkTests.xctest"
    fixtures = {
        name.split("/")[-1]: sha256((ROOT.parents[1] / name).read_bytes()).digest()
        for name in names
        if name.startswith("core/ios/RoomworkTests/Fixtures/")
    }
    expected = {
        "PlugIns",
        plugin,
        plugin + "/Fixtures",
        plugin + "/Info.plist",
        plugin + "/RoomworkTests",
        plugin + "/_CodeSignature",
        plugin + "/_CodeSignature/CodeResources",
    }
    expected.update(plugin + "/Fixtures/" + name for name in fixtures)
    require(
        fixtures
        and reported <= expected
        and {name for name in before if name.split("/")[0] == "PlugIns"} == expected
        and all(before[plugin + "/Fixtures/" + name] == digest for name, digest in fixtures.items()),
        "Unexpected hosted unit contents",
    )
    verify_plugin(bundle, "RoomworkTests")
    # Preserve every other entry, including any Frameworks. The original seal and host executable are never rewritten.
    kept = {name: digest for name, digest in before.items() if name not in expected}
    seal = bundle / "_CodeSignature/CodeResources"
    require(seal.stat().st_size <= LIMIT, "Oversized Debug resource seal")
    try:
        resources = plistlib.loads(seal.read_bytes())
    except (plistlib.InvalidFileException, ValueError, ExpatError):
        raise SystemExit("Malformed Debug resource seal") from None
    require(
        isinstance(resources, dict)
        and isinstance(resources.get("files2"), dict)
        and "Assets.car" in resources["files2"]
        and set(resources) <= {"files", "files2", "rules", "rules2"}
        and all(
            name in {"Info.plist", "Roomwork", "PkgInfo", "_CodeSignature/CodeResources"} or name in resources["files2"]
            for name, digest in kept.items()
            if digest is not None
        )
        and all(
            name == "_CodeSignature"
            or (name == "Frameworks" or name.startswith("Frameworks/"))
            and any(item.startswith(name + "/") for item in resources["files2"])
            for name, digest in kept.items()
            if digest is None
        )
        and all(
            isinstance(resources.get(key, {}), dict) and set(resources.get(key, {})) <= kept.keys()
            for key in ("files", "files2")
        ),
        "Inconsistent Debug host seal",
    )
    view = work / "sealed-host"
    view.mkdir()
    copy = view / "Roomwork.app"
    copy.mkdir()
    remaining = 256 * 1024 * 1024
    for name, digest in kept.items():
        source = bundle / name
        target = copy / name
        if digest is None:
            target.mkdir()
            continue
        entry = source.lstat()
        remaining -= entry.st_size
        require(
            remaining >= 0 and source.resolve() == source and stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1,
            "Changed Debug host path",
        )
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
        with os.fdopen(os.open(target, flags, entry.st_mode & 0o700), "wb") as dst:
            for block in host_chunks(source, entry.st_size):
                dst.write(block)
    require(host_inventory(copy) == kept, "Debug host copy mismatch")
    capture("codesign", "--verify", "--strict", str(copy))
    require(host_inventory(copy) == kept and host_inventory(bundle) == before, "Debug host changed during verification")
    print("Strict verification passed on identical sealed host bytes. Hosted unit verified separately.", flush=True)


def verify_debug(bundle, links):
    require(
        "Roomwork.debug.dylib" not in links and not (bundle / "Roomwork.debug.dylib").exists(),
        "Unexpected Debug trampoline. Recheck ENABLE_DEBUG_DYLIB.",
    )
    runner = bundle.parent / "RoomworkUITests-Runner.app"
    # Toolchain plists may omit DTPlatformName. The ARM64 Mach-O platform is mandatory for every product.
    runner_info = bundle_info(runner)
    require(
        runner_info.get("DTPlatformName", "iphonesimulator") == "iphonesimulator"
        and runner_info["CFBundleIdentifier"] == "local.roomwork.RoomworkUITests.xctrunner"
        and runner_info["CFBundleExecutable"] in {"RoomworkUITests-Runner", "XCTRunner"},
        "Unexpected UI test harness",
    )
    verify_product(runner, runner_info["CFBundleExecutable"], harness=True)
    for host, target in ((bundle, "RoomworkTests"), (runner, "RoomworkUITests")):
        verify_plugin(host, target)
    print("Direct Debug executable and both hosted XCTest bundles confirmed")


def launch_marker(marker):
    if not marker.is_file():
        return "absent"
    with marker.open("rb") as source:
        return "ready" if source.read(6) == b"ready" else "invalid"


def launch_observation(process, marker, ready_checks, tick):
    # This child is the console client. Its exit status cannot establish the app's PID or cause of death.
    code = process.poll()
    if code is None:
        state = "running"
    elif code < 0:
        state = "signal"
    else:
        state = "exit-zero" if code == 0 else "exit-nonzero"
    try:
        snapshot = launch_marker(marker)
    except OSError:
        snapshot = "unreadable"
    print(
        f"Launch observation console={state} marker={snapshot} ready_checks={ready_checks} "
        f"wait={time.monotonic() - tick:.1f}s",
        flush=True,
    )


def launch_signals(text):
    matches = classify(text)
    labels = [tag for tag in matches if tag not in {"loader", "exception"}]
    # A dyld frame can accompany an unrelated exception. Treat only complete diagnostic headers as such.
    complete = text.rpartition("\n")[0]
    prefix = r"(?im)^dyld(?:\[[0-9]+\])?:[ \t]+"
    if re.search(prefix + r"Library not loaded:[ \t]+\S", complete):
        labels.append("loader-library-text")
    elif re.search(prefix + r"Symbol not found:[ \t]+\S", complete):
        labels.append("loader-symbol-text")
    elif "loader" in matches:
        labels.append("loader-mention")
    folded = text.casefold()
    for pattern, label in (
        ("fatal error", "fatal-error-text"),
        ("uncaught exception", "uncaught-exception-text"),
        ("exc_bad_access", "bad-access-text"),
    ):
        if pattern in folded:
            labels.append(label)
    return labels


def launch_output(console, window):
    data, sample, partial = log_tail(console)
    print(
        f"Launch diagnostics {window} sample={sample} partial={partial}",
        launch_signals(data.decode(errors="replace")),
        flush=True,
    )


def launch(work):
    phone = (work / "destination").read_text()
    destination = "platform=iOS Simulator,id=" + phone
    require(
        not (work / "DerivedData").exists() and not (work / "DerivedData").is_symlink(), "Expected fresh Debug products"
    )
    with stage("simulator-debug"):
        xcode(work, "simulator-build", destination, "-configuration", "Debug", "build-for-testing")
        bundle = app(work, "iphonesimulator", "Debug")
        verify_debug(bundle, capture("xcrun", "otool", "-L", str(bundle / "Roomwork")))
    deadline = float((work / "deadline").read_text())
    remaining = int(deadline - time.time())
    pending = work / "boot-pending"
    require(pending.read_text() == phone, "Simulator selection changed before boot confirmation")
    limit = min(270, remaining - LAUNCH_SECONDS)
    require(limit > 0, "Insufficient time to confirm simulator readiness before launch")
    print(f"Confirming iPhone readiness after Debug build limit={limit}s", flush=True)
    with stage("boot-confirm", limit):
        capture("xcrun", "simctl", "bootstatus", phone, "-b", timeout=limit)
    remaining = int(deadline - time.time())
    print(f"iPhone boot confirmed. Build time remaining={max(0, remaining)}s", flush=True)
    require(remaining >= LAUNCH_SECONDS, "Too little time for a bounded launch and failure diagnostics")
    require(bound_inputs(json.loads((work / "bound-inputs").read_text())), "Build inputs changed")
    print("Reviewed input digest verified after Debug build", SLOT_SHA256, flush=True)

    def setup_limit(seconds):
        limit = min(seconds, int(deadline - time.time()) - PAIRING_SECONDS)
        require(limit > 0, "Simulator setup exhausted the pairing reserve")
        return limit

    limit = setup_limit(INSTALL_SECONDS)
    with stage("install", limit):
        capture("xcrun", "simctl", "install", phone, str(bundle), timeout=limit)
    identifier = "local.roomwork.Roomwork"
    console = work / "fixture-console.log"
    stamp = str(uuid4()).upper()
    limit = setup_limit(30)
    with stage("container-lookup", limit):
        container = Path(capture("xcrun", "simctl", "get_app_container", phone, identifier, "data", timeout=limit))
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
    require(deadline - started >= PAIRING_SECONDS, "Insufficient time for a complete pairing observation")
    with console.open("xb") as output:
        with stage("launch-console"):
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
        stable = False
        ready_checks = 0
        tick = time.monotonic()

        def ready():
            nonlocal ready_checks
            if launch_marker(marker) != "ready":
                return False
            ready_checks += 1
            return True

        try:
            with stage("marker-stability", 62):
                stable = stable_launch(process, ready, 60) and process.poll() is None
                if not stable:
                    error = CommandTimeout if not ready_checks and time.monotonic() - tick >= 60 else SystemExit
                    raise error("Offline pairing unconfirmed. Console did not stay alive or the marker was not stable")
        finally:
            if not stable:
                secondary("Launch observation", lambda: launch_observation(process, marker, ready_checks, tick))
                secondary("Launch diagnosis", lambda: launch_output(console, "before-termination"))
            terminated = secondary(
                "App termination", lambda: capture("xcrun", "simctl", "terminate", phone, identifier, timeout=10)
            )
            closed = secondary("Console teardown", lambda: end_process(process))
            if not stable or not terminated or not closed:
                secondary("Launch diagnosis", lambda: launch_output(console, "through-teardown"))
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
        "-parallel-testing-enabled",
        "NO",
        "-only-testing:RoomworkTests",
        "-only-testing:RoomworkUITests",
        "-resultBundlePath",
        str(work / "tests.xcresult"),
        "test-without-building",
    )
    # Preserve suite evidence even if either Release build later exhausts the job.
    checked_results(work)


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
    if name == "_CodeSignature/CodeResources":
        return "resource-seal"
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
    if label == "resource-seal":
        seal = plistlib.loads(data)
        require(
            isinstance(seal, dict)
            and set(seal) <= {"files", "files2", "rules", "rules2"}
            and "files2" in seal
            and all(
                isinstance(seal.get(k, {}), dict)
                and all(name in PART_LABELS or part_label(name) == "icon" for name in seal.get(k, {}))
                for k in ("files", "files2")
            ),
            "Archive refused [signature-content] resource-seal",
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
        seal = bundle / "_CodeSignature"
        if seal in parts:
            require(
                not seal.is_symlink() and seal.is_dir() and list(seal.iterdir()) == [seal / "CodeResources"],
                "Archive refused [signature-layout] resource-seal",
            )
            parts[parts.index(seal)] = seal / "CodeResources"
        size = 0
        for file in parts:
            name = file.relative_to(bundle).as_posix()
            label = part_label(name)
            require(bundle_name(name), "Archive refused [unexpected-entry] unknown")
            require(not file.is_symlink(), f"Archive refused [linked] {label}")
            require(file.is_file(), f"Archive refused [not-regular] {label}")
            stat = file.stat()
            require(stat.st_nlink == 1, f"Archive refused [hardlink] {label}")
            size += stat.st_size
        names = {file.relative_to(bundle).as_posix() for file in parts}
        for name in ("Roomwork", "Info.plist", "Assets.car"):
            require(name in names, f"Archive refused [missing-entry] {PART_LABELS[name]}")
        require(size <= LIMIT, "Archive refused [app-size] bundle")
        for file in parts:
            name = file.relative_to(bundle).as_posix()
            label = part_label(name)
            validate_part(name, file.read_bytes())
        require("_CodeSignature/CodeResources" in names, "Archive refused [missing-entry] resource-seal")
        label = "archive"
        write_archive(bundle, parts, destination, info)
    except (OSError, BadZipFile, RuntimeError, ValueError, plistlib.InvalidFileException):
        raise SystemExit(f"Archive refused [io] {label}") from None


def write_archive(bundle, parts, destination, info):
    destination.mkdir()
    archive = destination / "Roomwork-simulator.zip"
    with ZipFile(archive, "x", compression=ZIP_DEFLATED) as files:
        for file in parts:
            files.write(file, "Roomwork.app/" + file.relative_to(bundle).as_posix())
    with ZipFile(archive) as files:
        require(files.testzip() is None, "Archive refused [integrity] archive")
    report = destination / "tests.json"
    report.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    lines = [f"{sha256(file.read_bytes()).hexdigest()}  {file.name}" for file in (archive, report)]
    sums = ("\n".join(lines) + "\n").encode()
    require(
        archive.stat().st_size + report.stat().st_size + len(sums) < LIMIT, "Archive refused [evidence-size] archive"
    )
    (destination / "SHA256SUMS").write_bytes(sums)
    print("\n".join(lines))


def checked_results(work):
    def results(kind):
        return json.loads(
            capture("xcrun", "xcresulttool", "get", "test-results", kind, "--path", str(work / "tests.xcresult"))
        )

    return verify_tests(results("summary"), results("tests"))


def evidence(work):
    info = json.loads((work / "build.json").read_text())
    info.update(checked_results(work))
    require("priorDeviceBuild" not in info and "unsignedDeviceExecutable" in info, "Fresh device evidence missing")
    require(
        info["unsignedDeviceExecutable"] == sha256((app(work, "iphoneos") / "Roomwork").read_bytes()).hexdigest(),
        "Device executable changed",
    )
    xcode(
        work,
        "simulator-release",
        "generic/platform=iOS Simulator",
        "-configuration",
        "Release",
        "ONLY_ACTIVE_ARCH=YES",
        "SWIFT_SERIALIZE_DEBUGGING_OPTIONS=NO",
        "GCC_GENERATE_DEBUGGING_SYMBOLS=NO",
        "DEBUG_INFORMATION_FORMAT=",
        "DEPLOYMENT_POSTPROCESSING=YES",
        "STRIP_INSTALLED_PRODUCT=YES",
        "STRIP_STYLE=all",
        "build",
    )
    bundle = app(work, "iphonesimulator")
    require(bound_inputs(json.loads((work / "bound-inputs").read_text())), "Build inputs changed")
    print("Reviewed input digest verified after build", SLOT_SHA256, flush=True)
    info.update(
        simulatorSigning="ad hoc only",
        simulatorExecutable=sha256((bundle / "Roomwork").read_bytes()).hexdigest(),
        normalizedInputsSHA256=SLOT_SHA256,
    )
    with stage("package"):
        package(bundle, work / "evidence", info)


def upload_digest(work):
    require(bound_inputs(json.loads((work / "bound-inputs").read_text())), "Build inputs changed")
    root = work / "evidence"
    files = [root / name for name in ("Roomwork-simulator.zip", "tests.json", "SHA256SUMS")]
    require(root.resolve() == root and set(root.iterdir()) == set(files), "Unexpected evidence layout")
    for path in files:
        require(path.resolve() == path and path.is_file() and path.stat().st_nlink == 1, "Invalid evidence file")
    # Leave space under the 12 MiB cap for the three-entry, uncompressed artifact wrapper.
    require(sum(p.stat().st_size for p in files) <= LIMIT - 4096, "Evidence exceeds upload budget")
    sums = "".join(f"{sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in files[:2]).encode()
    require(files[2].read_bytes() == sums, "Evidence checksum mismatch")
    return sha256(sums).hexdigest()


def cleanup(work):
    destination = work / "destination"
    if destination.is_file():
        phone = destination.read_text()
        require(re.fullmatch(r"[A-Fa-f0-9-]{36}", phone), "Invalid simulator selection")
        start = time.monotonic()
        try:
            capture("xcrun", "simctl", "shutdown", phone, timeout=15)
            request = "succeeded"
        except CommandTimeout:
            request = "timeout"
        except SystemExit:
            request = "failed"
        except OSError:
            request = "unavailable"
        probe = time.monotonic()
        print(f"Shutdown request={request} limit=15s elapsed={probe - start:.1f}s", flush=True)
        if request == "succeeded":
            print("Shutdown verification=not-needed", flush=True)
            return
        try:
            inventory = json.loads(capture("xcrun", "simctl", "list", "devices", "-j", timeout=10))
            states = [p["state"] for group in inventory["devices"].values() for p in group if p["udid"] == phone]
            state = "confirmed" if states == ["Shutdown"] else "unconfirmed"
        except CommandTimeout:
            state = "timeout"
        except SystemExit:
            state = "failed"
        except (OSError, KeyError, AttributeError, ValueError, TypeError, RecursionError):
            state = "unavailable"
        print(f"Shutdown verification={state} limit=10s elapsed={time.monotonic() - probe:.1f}s", flush=True)
        require(state == "confirmed", "Simulator shutdown failed. Termination unconfirmed.")


def main(phase, work):
    global capture_end
    require(reviewed_slot(), "Outside the reviewed private push, runner or attempt")
    if phase == "cleanup":
        with stage("shutdown"):
            cleanup(work)
        outcome = os.environ.get("ROOMWORK_QUALIFICATION")
        require(outcome in {"success", "failure", "cancelled", "skipped"}, "Missing qualification status")
        if outcome == "success":
            with stage("upload-check"):
                require((work / "destination").is_file(), "Missing shutdown target")
                require(upload_digest(work) == os.environ.get("ROOMWORK_PACKAGE_SHA256"), "Upload receipt mismatch")
        return
    require(phase == "qualify", "Only full qualification is enabled")
    capture_end = time.time() + BUILD_SECONDS + DIAGNOSTIC_SECONDS
    try:
        with stage("prepare"):
            prepare(work)  # Exclusive work directory prevents a second run in this job.
        with stage("launch"):
            launch(work)
        with stage("xctest"):
            test(work)
        with stage("unsigned-device"):
            device(work)
        with stage("simulator-release"):
            evidence(work)
        with stage("qualification-receipt"):
            digest = upload_digest(work)
            require(time.time() <= capture_end - DIAGNOSTIC_SECONDS, "Qualification exceeded build budget")
            with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
                output.write(f"package_sha256={digest}\n")
    finally:
        capture_end = None


if __name__ == "__main__":
    try:
        require(len(sys.argv) == 2, "Expected one qualification command")
        main(sys.argv[1], Path(os.environ["RUNNER_TEMP"]).resolve() / "roomwork")
    except (
        OSError,
        ValueError,
        TypeError,
        KeyError,
        plistlib.InvalidFileException,
        subprocess.TimeoutExpired,
    ) as error:
        raise SystemExit(f"Apple check failed ({type(error).__name__}). No raw diagnostics exported.") from None
