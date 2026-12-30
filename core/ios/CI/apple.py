"""Observe one offline startup on a disposable Apple silicon simulator."""

import errno
import json
import os
import platform
import plistlib
import re
import select
import signal
import socket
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

ROOT = Path(__file__).resolve().parents[1]
SCHEME = ["-project", "Roomwork.xcodeproj", "-scheme", "Roomwork"]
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
# Leave 55 seconds for observation and teardown plus 20 seconds of step overhead.
BUILD_SECONDS = 705
DIAGNOSTIC_SECONDS = 55
INVENTORY_SECONDS = 120
INSTALL_SECONDS = 180
PAIRING_SECONDS = 63  # 60s polling, a final 2s stability check and rounding.
LAUNCH_SECONDS = 95  # Install and container lookup share the time above PAIRING_SECONDS.
POST_INVENTORY_SECONDS = 30 + 30 + 180 + LAUNCH_SECONDS
capture_end = None

# Bind this slot to the reviewed recipe and the same 32 product inputs as the parent.
PARENT = "a31468fa640024050d0af343fbef668fbbaccf62"
PARENT_MANIFEST = "98397bf1fcc22aef677ec407dbbb43cd6ea4068bfbcfff34fded0e2b827e5452"
INPUT_NAMES_SHA256 = "c3c284b593787f2b0147954543278ee8a7920989db84826c2befff15469086b5"
PRIOR_RECIPES = {
    ".github/workflows/roomwork-ios.yml": "23411aecf1f384aa1e79defdbfcde5f608963109c0acc2419e1ff52338f0b449",
    "core/ios/CI/apple.py": "aa13a9d6a160d6d3e18b64ac47735fdabc3977b313e93fc4954c8a84f88b93ac",
}
SLOT_SHA256 = "dbf115ff45d949c7e11ff3679751fb0db317dc08ca8c16d3d5c8eac4059f8557"


TEXT_SIGNALS = {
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

FAILURE_REASONS = {
    "Startup precondition": "startup-precondition",
    "Suspension unavailable": "suspension-unavailable",
    "Installed identity mismatch": "installed-image",
    "Startup client failed": "startup-client",
    "Ambiguous launch response": "launch-ambiguous",
    "Debugger startup incomplete": "debugger",
    "Debugger deadline": "debugger-timeout",
    "Startup timeout": "startup-timeout",
    "Wrong revision": "revision",
    "Wrong parent": "parent",
    "Unexpected inherited README": "readme",
    "Unreviewed build inputs": "inputs",
    "Build inputs changed": "inputs",
    "Expected native Apple silicon": "architecture",
    "Expected Xcode 26.6 build 17F113": "xcode",
    "Unexpected iOS SDK": "sdk",
    "Unexpected runner image": "runner",
    "Unexpected simulator": "simulator",
    "Unexpected Swift": "swift",
    "Simulator inventory: command unavailable": "inventory-unavailable",
    "Simulator inventory: malformed response": "inventory-malformed",
    "Simulator inventory: insufficient build time": "inventory-budget",
    "Simulator inventory: No available iPhone on an installed iOS 26.x runtime for the selected Xcode": "inventory-device",
    "Insufficient time to confirm simulator readiness before launch": "boot-budget",
    "Too little time for a bounded launch and failure diagnostics": "launch-budget",
    "Insufficient time for a complete pairing observation": "pairing-budget",
    "Diagnostic deadline reached. Teardown time reserved.": "deadline",
    "Build deadline exceeded": "build-timeout",
    "Offline pairing unconfirmed. Monitor did not stay alive or the marker was not stable": "pairing",
    "Missing simulator data container": "container",
    "Simulator setup exhausted the pairing reserve": "setup-budget",
    "Simulator signature is not identity-free ad hoc": "signature",
    "Missing Simulator resource seal": "signature",
    "Inconsistent Debug host seal": "signature",
    "Malformed Debug resource seal": "signature",
    "Oversized Debug resource seal": "signature",
    "Unexpected signature load command state": "signature",
    "Linked product or unexpected provisioning material": "signature",
    "Unexpected executable architecture": "architecture",
    "Unexpected Mach-O platform": "architecture",
    "Unreviewed hosted test inputs": "inputs",
    "Simulator selection changed before boot confirmation": "selection",
    "Conflicting or failed app observation": "observation",
    "Simulator launch teardown could not be confirmed": "teardown",
    "Simulator shutdown failed. Termination unconfirmed.": "shutdown",
    "Invalid simulator selection": "selection",
    "Outside the reviewed private push, runner or attempt": "slot",
}
OPERATIONS = {
    "install",
    "boot",
    "bootstatus",
    "get_app_container",
    "terminate",
    "shutdown",
    "list",
    "codesign",
    "xcodebuild",
    "swiftc",
    "otool",
    "lipo",
    "git",
    "--sdk",
}


class DiagnosticFailure(SystemExit):
    """Private message for callers. Only independently checked fields cross the CLI boundary."""

    def __init__(self, message, *, operation=None, status=None, categories=(), limit=None):
        super().__init__(message)
        self.operation = operation
        self.status = status
        self.categories = categories
        self.limit = limit


def require(test, message):
    if not test:
        raise DiagnosticFailure(message)


class CommandTimeout(DiagnosticFailure):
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


class HostedAddition(DiagnosticFailure):
    """Only an exact, complete added-unit diagnostic can request a separate sealed-host check."""

    def __init__(self, message, entries, **fields):
        super().__init__(message, **fields)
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
    operation = args[2] if label == "simctl" else label
    try:
        result = bounded_run(["/usr/bin/" + args[0], *args[1:]], timeout=timeout)
    except subprocess.TimeoutExpired:
        raise CommandTimeout(f"{label} timed out after {timeout}s", operation=operation, limit=timeout) from None
    if result.returncode:
        kinds = classify((result.stderr or "")[-65536:] + (result.stdout or "")[-65536:])
        message = f"{label} exited {result.returncode}, categories {kinds}"
        fields = {"operation": operation, "status": result.returncode, "categories": tuple(kinds)}
        if entries := hosted_additions(args, result):
            raise HostedAddition(message, entries, **fields)
        if args[:3] == ("xcrun", "simctl", "terminate") and valid_exit(result.returncode):
            print(f"Termination client exit={result.returncode} text_categories={kinds}", flush=True)
        raise DiagnosticFailure(message, **fields)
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
    raise DiagnosticFailure("No available iPhone on an installed iOS 26.x runtime for the selected Xcode")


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
    except DiagnosticFailure as error:
        error.code = f"Simulator inventory: {error}"
        error.args = (error.code,)
        raise
    except SystemExit:
        raise DiagnosticFailure("Simulator inventory: selection failed") from None
    except OSError:
        raise DiagnosticFailure("Simulator inventory: command unavailable") from None
    except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
        raise DiagnosticFailure("Simulator inventory: malformed response") from None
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
    require(platform.mac_ver()[0].startswith("26."), "Unexpected runner image")
    require(capture("xcrun", "swiftc", "--version").startswith("Apple Swift version 6.3.3 "), "Unexpected Swift")
    runtime, phone = simulator_inventory(deadline)
    require(runtime == "26.5" and phone["name"] == "iPhone 17", "Unexpected simulator")
    print("Verified ARM64 macOS 26 Xcode 26.6 Swift 6.3.3 SDK 26.5 iPhone 17 runtime 26.5", flush=True)
    print("Reviewed input digest verified before build", SLOT_SHA256, flush=True)
    (work / "destination").write_text(phone["udid"])
    if phone["state"] != "Booted":
        capture("xcrun", "simctl", "boot", phone["udid"])
        print("Simulator boot request succeeded. Readiness unconfirmed.", flush=True)
    (work / "boot-pending").write_text(phone["udid"])
    print("Boot requested. Readiness required after Debug compilation.", flush=True)


def classify(raw):
    return [tag for tag, pattern in TEXT_SIGNALS.items() if re.search(pattern, raw, re.IGNORECASE)]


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
        print("Direct Debug host verification reported only hosted unit additions", flush=True)
        verify_host_view(host_work, bundle, issue.entries)

    lines = capture("codesign", "--display", "--verbose=4", str(bundle)).splitlines()
    identity = [row for row in lines if row.startswith(("Signature", "Authority=", "TeamIdentifier="))]
    require(
        sorted(identity) == ["Signature=adhoc", "TeamIdentifier=not set"],
        "Simulator signature is not identity-free ad hoc",
    )
    print("Verified ad hoc ARM64 Simulator product", "Xcode UI harness" if harness else executable, flush=True)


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
        return operation() is not False
    except (Exception, SystemExit) as error:
        kind = "timeout" if isinstance(error, (CommandTimeout, subprocess.TimeoutExpired)) else "unconfirmed"
        print(f"{label} failed ({kind})", flush=True)
        return False


def stable_launch(process, ready, timeout):
    deadline = time.monotonic() + timeout
    while process.poll() is None and time.monotonic() < deadline:
        if ready():
            # Ignore a marker followed by a crash during initial rendering.
            time.sleep(2)
            return process.poll() is None and ready()
        time.sleep(0.2)
    return False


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


def read_pipe(stream, timeout, tail, *, bounded=False):
    # Keep one bounded tail even on a noisy tool. Never write raw output to disk.
    end = time.monotonic() + timeout
    while (remaining := end - time.monotonic()) > 0 and select.select([stream], [], [], remaining)[0]:
        block = os.read(stream.fileno(), min(65536, 65537 - len(tail)) if bounded else 65536)
        if not block:
            return bytes(tail)
        tail.extend(block)
        if bounded and len(tail) > 65536:
            raise ValueError("Process output limit")
        del tail[:-65538]
    raise CommandTimeout("Output deadline exceeded")


def log_tail(data):
    cut = len(data) > XCODE_TAIL_BYTES + 1
    data = data[-(XCODE_TAIL_BYTES + 1) :]
    partial = "yes" if data and not data.endswith(b"\n") else "no"
    if cut:
        return data.partition(b"\n")[2], "tail", partial
    return data, "full" if data else "empty", partial


def last_work(data):
    data, sample, partial = log_tail(data)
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
    require(
        name == "simulator-build" and args == ("-configuration", "Debug", "build-for-testing"),
        "Only simulator Debug build-for-testing allowed",
    )
    require(
        re.fullmatch(r"platform=iOS Simulator,id=[A-Fa-f0-9-]{36}", destination), "Unexpected Simulator destination"
    )
    deadline = float((work / "deadline").read_text())
    started = time.time()
    tick = time.monotonic()
    remaining = int(deadline - started)
    require(remaining > 0, "No build budget left before diagnostics")
    print(f"Xcode phase={name} build_remaining={remaining}s", flush=True)
    command = [
        "/usr/bin/xcodebuild",
        *SCHEME,
        "-destination",
        destination,
        "-derivedDataPath",
        str(work / "DerivedData"),
        *SIMULATOR,
        *args,
    ]
    run = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    limit = max(0, min(int(deadline - time.time()), remaining - int(time.monotonic() - tick)))
    tail = bytearray()
    try:
        raw = read_pipe(run.stdout, limit, tail)
        run.wait(timeout=max(0, min(deadline - time.time(), remaining - (time.monotonic() - tick))))
    except (CommandTimeout, subprocess.TimeoutExpired):
        print(
            f"{name} timed out wait_limit={limit}s elapsed={time.monotonic() - tick:.1f}s build_remaining={max(0, int(deadline - time.time()))}s",
            flush=True,
        )
        if (work / "boot-pending").is_file():
            print("boot=pending", flush=True)
        print(last_work(bytes(tail)), flush=True)
        raise CommandTimeout("Build deadline exceeded") from None
    finally:
        if run.poll() is None:
            stopped = time.monotonic()
            reaped = secondary("Build teardown", lambda: end_process(run))
            print(
                "Build child="
                + ("reaped" if reaped else "unconfirmed")
                + f" teardown={time.monotonic() - stopped:.1f}s",
                flush=True,
            )
        run.stdout.close()
    if run.returncode:
        print(last_work(raw), flush=True)
    if run.returncode:
        raise DiagnosticFailure(
            f"{name} xcodebuild failed with exit {run.returncode}", operation="xcodebuild", status=run.returncode
        )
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


def reviewed_slot():
    expected = {
        "GITHUB_REPOSITORY": "loadxf/Roomwork",
        "GITHUB_REPOSITORY_ID": "1516185299",
        "GITHUB_REF": "refs/heads/ios/core-test",
        "GITHUB_EVENT_NAME": "push",
        "GITHUB_RUN_NUMBER": "10",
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
        raise DiagnosticFailure("Malformed Debug resource seal") from None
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
    if marker.is_symlink():
        return "invalid"
    if not marker.is_file():
        return "absent"
    with marker.open("rb") as source:
        return "ready" if source.read(6) == b"ready" else "invalid"


def launch_observation(process, marker, ready_checks, tick):
    # Monitor failure and app exit are independent outcomes.
    code = process.poll()
    if code is None:
        state = "running"
    elif code < 0:
        state = "signal"
    elif isinstance(process, DebugMonitor):
        state = "not-running"
    else:
        state = "exit-zero" if code == 0 else "exit-nonzero"
    try:
        snapshot = launch_marker(marker)
    except OSError:
        snapshot = "unreadable"
    print(
        f"Launch observation monitor={state} marker={snapshot} ready_checks={ready_checks} "
        f"wait={time.monotonic() - tick:.1f}s",
        flush=True,
    )
    return code is None and snapshot == "ready"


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


BUNDLE = "local.roomwork.Roomwork"
UUID = r"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}"
SIGNALS = {
    4: "SIGILL",
    5: "SIGTRAP",
    6: "SIGABRT",
    8: "SIGFPE",
    9: "SIGKILL",
    10: "SIGBUS",
    11: "SIGSEGV",
    13: "SIGPIPE",
    15: "SIGTERM",
}
EXCEPTIONS = (
    "NSInvalidArgumentException",
    "NSInternalInconsistencyException",
    "NSRangeException",
    "NSUnknownKeyException",
    "NSGenericException",
    "NSMallocException",
)


def app_path(path, phone):
    prefix = r"/Users/(?!\.{1,2}/)[^/\x00-\x1f]+/Library/Developer/CoreSimulator/Devices/"
    return (
        re.fullmatch(
            prefix + re.escape(phone) + r"/data/Containers/Bundle/Application/" + UUID + r"/Roomwork\.app/Roomwork",
            path,
        )
        is not None
    )


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("Duplicate field")
    return fields


def canonical_uuid(value):
    if type(value) is not str or not re.fullmatch(UUID + r"|[0-9a-fA-F]{32}", value):
        return None
    return value.replace("-", "").lower()


def binary_uuid(loads):
    commands = re.findall(r"(?m)^[ \t]*cmd[ \t]+LC_UUID[ \t]*$", loads)
    field = re.search(
        r"(?m)^[ \t]*cmd[ \t]+LC_UUID[ \t]*\n(?:[ \t]*cmdsize[ \t]+24[ \t]*\n)?[ \t]*uuid[ \t]+(\S+)[ \t]*$", loads
    )
    if field and len(commands) == len(re.findall(r"(?m)^[ \t]*uuid\b", loads)) == 1:
        return canonical_uuid(field[1])
    return None


def incident(raw, phone, image, start, end, *, launch_by=None, paths=None, capture_by=None, alive_at=None):
    """A new host report can outlive a process too brief to see in ps."""
    try:
        head, body = raw.decode("utf-8").split("\n", 1)
        meta = json.loads(head, object_pairs_hook=unique_fields)
        report = json.loads(body, object_pairs_hook=unique_fields)
        pid = report["pid"]
        path = report["procPath"]
        image = canonical_uuid(image)
        identity = canonical_uuid(report["incident"])
        if not (
            type(pid) is int
            and 1 < pid <= 99999
            and app_path(path, phone)
            and (not paths or paths == {path})
            and report["procName"] == "Roomwork"
            and meta.get("app_name", "Roomwork") == "Roomwork"
            and meta.get("name", "Roomwork") == "Roomwork"
            and (meta.get("bundleID") == BUNDLE or report.get("bundleInfo", {}).get("CFBundleIdentifier") == BUNDLE)
            and meta.get("bundleID", BUNDLE) == report.get("bundleInfo", {}).get("CFBundleIdentifier", BUNDLE) == BUNDLE
            and image is not None
            and canonical_uuid(meta.get("slice_uuid", image)) == image
            and identity is not None
            and canonical_uuid(meta.get("incident_id", identity)) == identity
            and meta.get("bug_type", "309") == "309"
            and report.get("isNonFatal", False) is False
            and report.get("isSimulated", False) is False
        ):
            return None
        fmt = "%Y-%m-%d %H:%M:%S.%f %z"
        launched = datetime.strptime(report["procLaunch"], fmt).timestamp()
        capture_time = datetime.strptime(report["captureTime"], fmt)
        captured = capture_time.timestamp()
        if not start <= launched <= captured <= end or (launch_by is not None and launched > launch_by):
            return None
        if capture_by is not None and captured > capture_by:
            return None
        if alive_at is not None and captured < alive_at:
            return None
        if "timestamp" in meta:
            stamp = meta["timestamp"]
            precision = fmt if "." in stamp else "%Y-%m-%d %H:%M:%S %z"
            written = datetime.strptime(stamp, precision)
            # Only whole seconds and literal .00 may track the truncated capture second.
            coarse = stamp.split()[1].partition(".")[2] in ("", "00")
            if not (
                (coarse and written == capture_time.replace(microsecond=0)) or captured <= written.timestamp() <= end
            ):
                return None
        images = report["usedImages"]
        (app,) = [x for x in images if x.get("name") == "Roomwork"]
        if canonical_uuid(app["uuid"]) != image or app.get("path", path) != path or app.get("arch", "arm64") != "arm64":
            return None
        exc = report.get("exception", {})
        term = report.get("termination", {})
        namespace = term.get("namespace")
        signal = exc.get("signal")
        if not exc and not term:
            return None
        if namespace == "SIGNAL":
            if type(term["code"]) is not int or term["code"] not in SIGNALS:
                return None
            expected = SIGNALS[term["code"]]
            if signal is not None and signal != expected:
                return None
            signal = expected
        kind = exc.get("type")
        frames = []
        triggered = [t for t in report.get("threads", []) if t.get("triggered") is True]
        if len(triggered) == 1:
            for frame in triggered[0].get("frames", [])[:24]:
                index, offset = frame.get("imageIndex"), frame.get("imageOffset")
                if type(index) is not int or not 0 <= index < len(images):
                    continue
                label = images[index].get("name")
                size = images[index].get("size")
                if (
                    label in ("Roomwork", "SwiftUI", "SwiftUICore", "UIKitCore", "libswiftCore.dylib", "dyld")
                    and type(size) is int
                    and type(offset) is int
                    and 0 <= offset < size <= 2**32
                ):
                    frames.append(f"{label}+{offset}")
        return {
            "pid": pid,
            "signal": signal if signal in SIGNALS.values() else "unknown",
            "exception": kind
            if kind
            in ("EXC_CRASH", "EXC_BAD_ACCESS", "EXC_BREAKPOINT", "EXC_BAD_INSTRUCTION", "EXC_RESOURCE", "EXC_GUARD")
            else "unknown",
            "termination": namespace
            if namespace
            in ("SIGNAL", "DYLD", "CODESIGNING", "FRONTBOARD", "RUNNINGBOARD", "TCC", "LIBSYSTEM", "WATCHDOG")
            else "unknown",
            "frames": frames[:5],
        }
    except (KeyError, TypeError, ValueError, AttributeError, OverflowError, OSError, RecursionError):
        return None


POSIX = os.name == "posix"


def report_directory(folder):
    try:
        try:
            if folder.resolve() != folder:
                return "redirected", set()
        except RuntimeError:  # Older Python raises for symlink loops.
            return "redirected", set()
        try:
            info = folder.lstat()
        except FileNotFoundError:
            return "absent", set()
        if stat.S_ISLNK(info.st_mode):
            return "redirected", set()
        if not stat.S_ISDIR(info.st_mode):
            return "not-directory", set()
        descriptor = None
        try:
            # A pathname scan can silently enumerate a replacement, including an empty directory.
            if POSIX:
                descriptor = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                if not os.path.samestat(info, os.fstat(descriptor)):
                    return "redirected", set()
            paths = set()
            with os.scandir(descriptor if POSIX else folder) as entries:
                for i, entry in enumerate(entries):
                    if i >= 2048:
                        return "limit", set()
                    if entry.name.startswith("Roomwork-") and entry.name.endswith(".ips"):
                        paths.add(folder / entry.name)
            if POSIX and (not os.path.samestat(info, folder.lstat()) or folder.resolve(strict=True) != folder):
                return "redirected", set()
            return "inspected", paths
        finally:
            if descriptor is not None:
                os.close(descriptor)
    except RuntimeError:
        return "redirected", set()
    except PermissionError:
        return "permission", set()
    except NotADirectoryError:
        return "not-directory", set()
    except OverflowError:
        return "limit", set()
    except OSError as error:
        return ("redirected" if error.errno == errno.ELOOP else "io"), set()
    except ValueError:
        return "io", set()


def incident_files(phone):
    library = Path.home() / "Library"
    logs = library / "Developer/CoreSimulator/Devices" / phone / "data/Library/Logs"
    sources = {
        "host": report_directory(library / "Logs/DiagnosticReports"),
        "sim-crash": report_directory(logs / "CrashReporter"),
        "sim-diagnostic": report_directory(logs / "DiagnosticReports"),
    }
    print("Report sources", *(f"{name}={status}" for name, (status, _) in sources.items()), flush=True)
    return sources


class ReportCoverage:
    """Only an inspected or canonically absent baseline can establish freshness."""

    def __init__(self, sources):
        self.baseline = {name: files for name, (status, files) in sources.items() if status in ("inspected", "absent")}
        self.inspected = {name for name, (status, _) in sources.items() if status == "inspected"}
        self.incomplete = len(self.baseline) != len(sources)
        self.unresolved = False

    def summary(self):
        if self.incomplete:
            return "partial" if self.baseline else "unavailable"
        return "available" if self.inspected else "absent"

    def changes(self, sources):
        new = set()
        searched = False
        for name, (status, files) in sources.items():
            if name not in self.baseline:
                # A recovered source cannot date its files or rule out a competitor.
                if files:
                    self.unresolved = True
            elif status == "inspected":
                searched = True
                self.inspected.add(name)
                new.update(files - self.baseline[name])
            elif status != "absent" or name in self.inspected:
                self.incomplete = True
        return new, searched


def report_identity(info):
    return info.st_dev, info.st_ino, info.st_nlink, info.st_size, info.st_mtime_ns


def read_report(path, start, end):
    info = path.lstat()
    if path.resolve() != path or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > 4194304:
        raise ValueError("Unsafe report")
    flags = os.O_BINARY if os.name == "nt" else os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, os.O_RDONLY | flags), "rb") as stream:
        opened = os.fstat(stream.fileno())
        if (
            not stat.S_ISREG(opened.st_mode)
            or report_identity(opened)[:3] != report_identity(info)[:3]
            or opened.st_size > 4194304
        ):
            raise ValueError("Redirected report")
        raw = stream.read(info.st_size + 1)
        checked = os.fstat(stream.fileno())
    final = path.lstat()
    observed = end() if callable(end) else end
    previous = info
    for entry in (opened, checked, final):
        if (
            report_identity(entry)[:3] != report_identity(info)[:3]
            or not previous.st_size <= entry.st_size <= 4194304
            or not start <= previous.st_mtime <= entry.st_mtime <= observed
        ):
            raise ValueError("Changed report")
        previous = entry
    if not info.st_size <= len(raw) <= final.st_size:
        raise ValueError("Inconsistent report length")
    return raw, info, final, observed


def incomplete_report(raw):
    # Only append-only prefixes get another chance. Complete rejected documents stay rejected.
    try:
        head, separator, body = raw.decode("utf-8").partition("\n")
        if not separator:
            return True
        json.loads(head)
        json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return True
    except (ValueError, RecursionError):
        return False
    return False


def fresh_incidents(before, phone, image, start, end, *, history=None, **bounds):
    if not image:
        return "image-unavailable", []
    if before is None or not before.baseline:
        return "unavailable", []
    history = {} if history is None else history
    matches = []
    pending = rejected = False
    try:
        new, searched = before.changes(incident_files(phone))
        if before.unresolved or len(new) > 4 or not history.keys() <= new:
            return "ambiguous", []
        if not searched:
            return ("unsearched" if before.incomplete else "absent"), []
        for path in new:
            raw, info, final, observed = read_report(path, start, end)
            identity = report_identity(final)
            digest = sha256(raw).digest()
            previous = history.get(path)
            if previous:
                old, length, prefix, status = previous
                if (
                    old[:3] != identity[:3]
                    or old[3] > info.st_size
                    or old[4] > info.st_mtime_ns
                    or len(raw) < length
                    or sha256(raw[:length]).digest() != prefix
                    or (status != "pending" and (old != identity or digest != prefix))
                ):
                    return "ambiguous", []
                if status == "rejected":
                    rejected = True
                    continue
            match = incident(raw, phone, image, start, observed, **bounds)
            if match is None and not incomplete_report(raw):
                status = "rejected"
                rejected = True
            elif match is None or report_identity(info) != identity:
                status = "pending"
                pending = True
            else:
                status = "matched"
                matches.append(match)
            if previous and previous[3] == "matched" and status != "matched":
                return "ambiguous", []
            history[path] = identity, len(raw), digest, status
        if any(
            report_identity(path.lstat()) != record[0] for path, record in history.items() if record[3] != "pending"
        ):
            return "ambiguous", []
    except OSError:
        return "unavailable", []
    except ValueError:
        return "unsafe", []
    if len(matches) > 1:
        return "multiple", []
    if rejected:
        return ("ambiguous" if matches else "rejected"), []
    if pending:
        return "pending", []
    if before.incomplete:
        return ("partial-match" if matches else "partial"), matches
    return ("matched" if matches else "no-match"), matches


def process_output(command):
    until = time.monotonic() + 1
    child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        data = read_pipe(child.stdout, until - time.monotonic(), bytearray(), bounded=True)
        child.wait(timeout=max(0, until - time.monotonic()))
        return child.returncode, data.decode("utf-8")
    finally:
        child.stdout.close()
        if child.poll() is None:
            child.kill()
            child.wait(timeout=1)


def process_sample(phone, stamp=None, *, paths=None):
    # Only inspect arguments for one exact-name candidate. Never trust a PID from app stdout.
    try:
        code, raw = process_output(["/usr/bin/pgrep", "-x", "Roomwork"])
        if code == 1 and not raw:
            return "absent", None
        if code or not re.fullmatch(r"[1-9][0-9]{0,4}\n", raw) or raw == "1\n" or stamp is None:
            return "ambiguous", None
        pid = raw.strip()
        code, row = process_output(["/bin/ps", "-ww", "-p", pid, "-o", "pid=", "-o", "stat=", "-o", "command="])
        if code == 1 and not row:
            return "vanished", int(pid)
        match = re.fullmatch(
            r"[ \t]*"
            + pid
            + r"[ \t]+([RISUTZE][+<NAsLWXEVl-]*)[ \t]+(/Users/[^\r\n]+) -OfflinePairingFixture -VerifySimulatorLaunch "
            + re.escape(stamp)
            + r"\n",
            row,
        )
        if code == 0 and match and app_path(match[2], phone):
            if paths is not None:
                paths.add(match[2])
                if len(paths) > 1:
                    return "ambiguous", None
            status = (
                "exiting"
                if "E" in match[1] or match[1].startswith("Z")
                else "stopped"
                if match[1].startswith("T")
                else "running"
            )
            return status, int(pid)
        return "ambiguous", None
    except (OSError, ValueError, CommandTimeout, subprocess.TimeoutExpired):
        return "unavailable", None


def baseline(phone):
    state, _ = process_sample(phone)
    try:
        coverage = ReportCoverage(incident_files(phone))
        reports = coverage.summary()
    except (OSError, ValueError):
        coverage = None
        reports = "unavailable"
    print(f"Before launch process={state} reports={reports}", flush=True)
    return state, coverage


class ObservationWindow:
    """Keep optional delivery waits outside the mandatory sample and teardown reserves."""

    def __init__(self, started, tick):
        now = time.monotonic()
        self.stop = now + 23
        self.previous = started
        self.origin = started - tick if tick is not None else time.time() - now

    def now(self, reserve=0):
        wall = time.time()
        tick = time.monotonic()
        self.remaining = self.stop - tick
        if capture_end is not None:
            self.remaining = min(self.remaining, capture_end - wall - 25)
        if not (self.previous <= wall and abs((wall - tick) - self.origin) < 0.25 and self.remaining > reserve):
            raise CommandTimeout("Observation clock or deadline")
        self.previous = wall
        return wall

    def pause(self, delay):
        # Two up-to-four-second samples and two seconds for scan and consistency work.
        self.now()
        if self.remaining <= delay + 10:
            return False
        time.sleep(delay)
        self.now()
        return self.remaining > 9


def conflicting_samples(samples):
    gone = exiting = False
    for index, (status, pid, *_) in enumerate(samples):
        if (gone and pid is not None) or (exiting and status in ("running", "stopped")):
            return True
        if status == "exiting":
            exiting = True
        # Early absence can precede app startup. A vanished PID already constrains attribution.
        if status == "vanished" or (index and status == "absent"):
            gone = True
    return False


def observe_app(before, phone, image, stamp, started, stable, early, *, tick=None, paths=None, expected_pid=None):
    # A name-only PID constrains attribution but is never an argument match.
    window = ObservationWindow(started, tick)
    samples = [early]
    initial = state = "unsampled"
    source, matches = "unavailable", []
    history = {}
    paths = set() if paths is None else paths

    def sample():
        began = window.now(5)
        status, pid = process_sample(phone, stamp, paths=paths)
        samples.append((status, pid, window.now(), began))
        return status

    def scan():
        window.now()
        result = fresh_incidents(
            before[1],
            phone,
            image,
            started,
            window.now,
            history=history,
            paths=paths,
            launch_by=early[2] if early[1] is not None else samples[1][2],
            capture_by=next(
                (s[2] for i, s in enumerate(samples) if s[0] in ("exiting", "vanished") or (i and s[0] == "absent")),
                None,
            ),
            alive_at=max((s[-1] for s in samples[:2] if s[0] in ("running", "stopped")), default=None),
        )
        window.now()
        return result

    try:
        if before[0] == "absent" and early[0] not in ("ambiguous", "unavailable"):
            initial = state = sample()
            if state not in ("ambiguous", "unavailable"):
                source, matches = scan()
                blocked = ("ambiguous", "multiple", "unsafe", "unavailable", "image-unavailable")
                for delay in (2, 4, 6):
                    if stable or source in blocked or not window.pause(delay):
                        break
                    source, matches = scan()
                state = sample()
                if state == "stopped" or (initial == "absent" and samples[-1][1] is not None):
                    state = "ambiguous"
                elif state in ("vanished", "exiting"):
                    state = sample()
                # Bind the decision to a fresh inventory and byte read after the final PID check.
                if source not in blocked:
                    previous = source
                    source, matches = scan()
                    if stable and previous != "no-match" and source == "no-match":
                        source = "ambiguous"
                window.now()
        else:
            state = "ambiguous"
    except (CommandTimeout, OSError, ValueError):
        state = source = "unavailable"
        matches = []

    seen = {s[1] for s in samples if s[1] is not None}
    if expected_pid is not None:
        # Zero means no trustworthy launch receipt. Never attribute an unrelated report.
        if expected_pid == 0:
            state = "ambiguous"
        else:
            seen.add(expected_pid)
    if len(seen) > 1 or len(paths) > 1 or conflicting_samples(samples):
        state = "ambiguous"
    pid = next(iter(seen), None)
    if source == "matched" and matches and expected_pid is not None and matches[0]["pid"] != expected_pid:
        source = "ambiguous"
    if source == "partial-match" and (state != "absent" or len(matches) != 1 or pid not in (None, matches[0]["pid"])):
        source = "ambiguous"
    print(f"Pre-termination early={early[0]} initial={initial} final={state} reports={source}", flush=True)
    if state == initial == "running" and source in ("no-match", "absent"):
        print("App status=running", flush=True)
        return source == "no-match"
    if state == "absent" and source == "matched" and len(matches) == 1 and pid in (None, matches[0]["pid"]):
        print(
            "App status=incident",
            json.dumps({k: v for k, v in matches[0].items() if k != "pid"}, sort_keys=True),
            flush=True,
        )
    else:
        print("App status=unknown", flush=True)
    return False


def drain(stream, tail):
    # Never block on the console during marker polling, including after a detached client.
    for _ in range(16):
        block = stream.read(65536)
        if not block:
            break
        tail.extend(block)
        del tail[:-65538]


def launch_output(console, window):
    data, sample, partial = log_tail(bytes(console))
    text = data.decode(errors="replace")
    messages = []
    for record in text.split("\n")[:-1]:
        line = record.removesuffix("\r")
        if len(line) > 4096 or "\r" in line:
            continue
        match = re.fullmatch(
            r"(?:[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?"
            r"(?: ?[+-][0-9]{4})? Roomwork\[[0-9]+:[0-9]+\] )?"
            r"\*\*\* Terminating app due to uncaught exception '([A-Za-z_][A-Za-z_0-9]*)', reason: .+",
            line,
        )
        if match:
            messages.append(match[1] if match[1] in EXCEPTIONS else "other-objc")
        if re.fullmatch(r"/?(?:[\w.-]+/)*[\w.-]+\.swift:[0-9]+: Fatal error: .+", line):
            messages.append("swift-fatal")
    print(
        f"Console text only {window} sample={sample} partial={partial}",
        launch_signals(text),
        "headers",
        messages[:3],
        flush=True,
    )


# Only this private, inherited socket carries LLDB state. The simulator and the app
# are launched separately and never inherit either endpoint.
STARTUP = ("identity", "attached", "image", "suspended", "armed", "resume-entry", "entry", "resume-pairing", "running")
DEBUG_FAILURES = {
    "identity-mismatch",
    "attach-denied",
    "attach-failed",
    "image-mismatch",
    "entry-unresolved",
    "resume-failed",
    "state-unknown",
    "tool-error",
    "detach-failed",
    "detached",
    "exit-unknown",
}
FRAME_LABELS = {
    "Roomwork": "app",
    "dyld": "loader",
    "dyld_sim": "loader",
    "libswiftCore.dylib": "swift",
    "libobjc.A.dylib": "objc",
    "UIKitCore": "uikit",
    "SwiftUI": "swiftui",
    "SwiftUICore": "swiftui",
    "libsystem_kernel.dylib": "kernel",
    "libsystem_c.dylib": "libc",
    "libsystem_pthread.dylib": "pthread",
}


def same_module(module, path, image):
    spec = module.GetFileSpec()
    return (
        module.IsValid()
        and spec.IsValid()
        and spec.GetFilename() == "Roomwork"
        and spec.GetDirectory() == os.path.dirname(path)
        and canonical_uuid(module.GetUUIDString()) == image
    )


def stop_context(api, process):
    # A debugger stop is not a crash verdict. Do not evaluate a target expression
    # or publish arbitrary function names, exception strings or paths.
    for index in range(min(process.GetNumThreads(), 64)):
        thread = process.GetThreadAtIndex(index)
        reason = thread.GetStopReason()
        if reason in (api.eStopReasonInvalid, api.eStopReasonNone):
            continue
        kind = "other"
        if reason == api.eStopReasonException:
            kind = "exception"
        elif reason == api.eStopReasonSignal:
            kind = "signal"
            if thread.GetStopReasonDataCount() == 1:
                kind = SIGNALS.get(thread.GetStopReasonDataAtIndex(0), "signal")
        elif reason == api.eStopReasonBreakpoint:
            kind = "breakpoint"
        frames = []
        for number in range(min(8, thread.GetNumFrames())):
            frame = thread.GetFrameAtIndex(number)
            label = FRAME_LABELS.get(frame.GetModule().GetFileSpec().GetFilename())
            if label == "objc" and frame.GetFunctionName() in (
                "objc_exception_throw",
                "objc_terminate",
                "_objc_terminate",
            ):
                label = "objc-throw" if frame.GetFunctionName() == "objc_exception_throw" else "objc-terminate"
            if label and label not in frames:
                frames.append(label)
        return "stop " + kind + " " + ("+".join(frames) or "unknown")
    return "stop other unknown"


def debugger_state(api, process):
    state = process.GetState()
    if state == api.eStateExited:
        status = process.GetExitStatus()
        return f"exited {status}" if type(status) is int and 0 <= status <= 255 else "exit-unknown"
    if state in (api.eStateStopped, api.eStateCrashed, api.eStateSuspended):
        return stop_context(api, process)
    if state == api.eStateRunning:
        return "running"
    if state == api.eStateDetached:
        return "detached"
    return "state-unknown"


def debug_target(api, debugger, channel, request):
    phone, stamp, pid, path, image = request

    def send(message):
        channel.sendall(message.encode("ascii"))

    debugger.SetAsync(False)
    target = debugger.CreateTarget(path)
    error = api.SBError()
    if not target.IsValid() or not same_module(target.GetModuleAtIndex(0), path, image):
        return "image-mismatch"
    paths = set()
    status, observed = process_sample(phone, stamp, paths=paths)
    if status not in ("stopped", "running") or observed != pid or paths != {path}:
        return "identity-mismatch"
    send("identity")
    process = target.AttachToProcessWithID(debugger.GetListener(), pid, error)
    if error.Fail():
        detail = error.GetCString() or ""
        return (
            "attach-denied"
            if re.search(r"not allowed|not permitted|permission denied|denied attach", detail, re.I)
            else "attach-failed"
        )
    if not process.IsValid() or process.GetProcessID() != pid:
        return "attach-failed"
    send("attached")
    if process.GetState() == api.eStateExited:
        return debugger_state(api, process)
    confirmed = set()
    status, observed = process_sample(phone, stamp, paths=confirmed)
    if status not in ("stopped", "running") or observed != pid or confirmed != {path}:
        return debugger_state(api, process) if process.GetState() == api.eStateExited else "identity-mismatch"
    if not same_module(target.GetModuleAtIndex(0), path, image):
        return "image-mismatch"
    send("image")
    settle = time.monotonic() + 2
    while process.GetState() in (api.eStateAttaching, api.eStateLaunching) and time.monotonic() < settle:
        time.sleep(0.02)
    if process.GetState() != api.eStateStopped:
        event = debugger_state(api, process)
        return "state-unknown" if event == "running" else event
    # SIGSTOP and SIGTRAP can come from attachment. Preserve other first
    # stops without resuming through an exception or calling it a crash.
    initial = process.GetSelectedThread()
    reason = initial.GetStopReason()
    if reason == api.eStopReasonException or (
        reason == api.eStopReasonSignal
        and (initial.GetStopReasonDataCount() != 1 or initial.GetStopReasonDataAtIndex(0) not in (5, 17))
    ):
        return stop_context(api, process)
    send("suspended")
    bp = target.BreakpointCreateByName("main", "Roomwork")
    if not bp.IsValid() or bp.GetNumLocations() != 1:
        return "entry-unresolved"
    location = bp.GetLocationAtIndex(0)
    if not location.IsResolved() or not same_module(location.GetAddress().GetModule(), path, image):
        return "entry-unresolved"
    send("armed")
    send("resume-entry")
    # Synchronous Continue stops at entry, a different stop, or exit. The outer
    # supervisor enforces the deadline even if a debugger API call blocks.
    continued = process.Continue()
    if process.GetState() != api.eStateStopped:
        event = debugger_state(api, process)
        return "state-unknown" if event == "running" else event
    if continued.Fail():
        return "resume-failed"
    thread = process.GetSelectedThread()
    if not (
        thread.IsValid()
        and thread.GetStopReason() == api.eStopReasonBreakpoint
        and thread.GetStopReasonDataCount() == 2
        and thread.GetStopReasonDataAtIndex(0) == bp.GetID()
        and thread.GetStopReasonDataAtIndex(1) == location.GetID()
        and same_module(thread.GetFrameAtIndex(0).GetModule(), path, image)
        and 0 < thread.GetFrameAtIndex(0).GetPC() == location.GetAddress().GetLoadAddress(target) < 2**64 - 1
    ):
        return stop_context(api, process)
    send("entry")
    if not target.BreakpointDelete(bp.GetID()):
        return "resume-failed"
    previous = process.GetStopID()
    debugger.SetAsync(True)
    if process.Continue().Fail():
        return debugger_state(api, process) if process.GetState() == api.eStateExited else "resume-failed"
    send("resume-pairing")
    end = time.monotonic() + 2
    while process.GetState() == api.eStateStopped and process.GetStopID() == previous:
        if time.monotonic() >= end:
            return "resume-failed"
        time.sleep(0.02)
    while True:
        event = debugger_state(api, process)
        if event != "running":
            return event
        send("running")
        command = channel.recv(16)
        if command == b"finish":
            event = debugger_state(api, process)
            if event != "running":
                return event
            return "released" if process.Detach().Success() else "detach-failed"
        if command != b"state":
            return "tool-error"


def lldb_main(api, debugger, descriptor):
    with socket.socket(fileno=descriptor) as channel:
        channel.set_inheritable(False)
        channel.settimeout(35)
        try:
            result = debug_target(api, debugger, channel, json.loads(channel.recv(4096)))
        except (OSError, ValueError, TypeError, AttributeError, RuntimeError, IndexError, SystemExit):
            result = "tool-error"
        channel.sendall(result.encode("ascii"))


def checked_event(packet):
    message = packet.decode("ascii")
    if message in (*STARTUP, *DEBUG_FAILURES, "released"):
        return message
    if re.fullmatch(r"exited (?:0|[1-9][0-9]{0,2})", message) and int(message[7:]) <= 255:
        return message
    parts = message.split(" ")
    if (
        len(parts) == 3
        and parts[0] == "stop"
        and parts[1] in ("other", "signal", "exception", "breakpoint", *SIGNALS.values())
    ):
        frames = parts[2].split("+")
        if len(frames) <= 8 and set(frames) <= {"unknown", "objc-throw", "objc-terminate", *FRAME_LABELS.values()}:
            return message
    raise ValueError("Debugger protocol")


def reap_group(child):
    # A pipe held by a descendant must not extend either deadline. Signal only
    # the new session we created. Do not wait for EOF in teardown.
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        if child.poll() is None:
            raise
    child.wait(timeout=2)


def bounded_run(command, *, timeout):
    # Read stdout and stderr independently. A flood or a descendant holding
    # either pipe open is an error, never a partial successful receipt.
    until = time.monotonic() + timeout
    complete = False
    child = subprocess.Popen(
        command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True
    )
    try:
        streams = {child.stdout: bytearray(), child.stderr: bytearray()}
        pending = list(streams)
        while pending:
            remaining = until - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(command, timeout)
            ready = select.select(pending, [], [], remaining)[0]
            if not ready:
                raise subprocess.TimeoutExpired(command, timeout)
            for stream in ready:
                block = os.read(stream.fileno(), 65536)
                if not block:
                    pending.remove(stream)
                elif len(streams[stream]) + len(block) > LIMIT:
                    raise ValueError("Command output limit")
                else:
                    streams[stream].extend(block)
        status = child.wait(timeout=max(0, until - time.monotonic()))
        complete = True
        return subprocess.CompletedProcess(
            command, status, *(data.decode("utf-8", "replace") for data in streams.values())
        )
    finally:
        child.stdout.close()
        child.stderr.close()
        if not complete:
            reap_group(child)


def simctl_output(args, end):
    limit = min(end - time.monotonic(), 12)
    if limit <= 0:
        raise CommandTimeout("Startup timeout")
    result = bounded_run(["/usr/bin/xcrun", "simctl", *args], timeout=limit)
    status = result.returncode
    if args[0] == "launch":
        print(
            "Simulator launch client=" + ("exit-zero" if status == 0 else "signal" if status < 0 else "exit-nonzero"),
            flush=True,
        )
    require(status == 0, "Startup client failed")
    return result.stdout + result.stderr if args[0] == "help" else result.stdout


class DebugMonitor:
    def __init__(self, child, channel):
        self.child = child
        self.stdout = child.stdout
        self.channel = channel
        self.terminal = False
        self.noise = bytearray()

    def expect(self, expected, end):
        while self.child.poll() is None or select.select([self.channel], [], [], 0)[0]:
            remaining = end - time.monotonic()
            if remaining <= 0:
                raise CommandTimeout("Debugger deadline")
            drain(self.stdout, self.noise)
            self.channel.settimeout(min(remaining, 0.25))
            try:
                event = checked_event(self.channel.recv(256))
            except socket.timeout:
                continue
            if event != expected:
                self.terminal = True
                if event in DEBUG_FAILURES or event.startswith(("stop ", "exited ")):
                    print("Debugger", event, flush=True)
                else:
                    print("Debugger protocol-invalid", flush=True)
                return False
            if expected != "running":
                print("Debugger", expected, flush=True)
            return True
        print("Debugger client-ended", flush=True)
        self.terminal = True
        return False

    def poll(self):
        if self.terminal:
            return 1
        try:
            self.channel.sendall(b"state")
            if self.expect("running", time.monotonic() + 1):
                return None
        except CommandTimeout:
            print("Debugger state-timeout", flush=True)
        except (OSError, ValueError):
            print("Debugger state-unconfirmed", flush=True)
        self.terminal = True
        return 1


def close_monitor(monitor):
    child = monitor.child
    try:
        if monitor.terminal:
            return False
        monitor.channel.sendall(b"finish")
        return monitor.expect("released", time.monotonic() + 2) and child.wait(timeout=2) == 0
    finally:
        monitor.channel.close()
        if child.poll() is None:
            reap_group(child)


def attach_monitor(request, end):
    parent, peer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    child = None
    try:
        with peer:
            # No launch data or app text is interpolated into LLDB commands.
            script = (
                f'script import runpy; runpy.run_path("CI/apple.py")["lldb_main"](lldb, lldb.debugger, {peer.fileno()})'
            )
            child = subprocess.Popen(
                ["/usr/bin/xcrun", "lldb", "--no-lldbinit", "--batch", "-o", script],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                bufsize=0,
                pass_fds=(peer.fileno(),),
                env={
                    key: os.environ[key]
                    for key in ("DEVELOPER_DIR", "HOME", "TMPDIR", "PATH", "LANG", "USER", "LOGNAME")
                    if key in os.environ
                },
                start_new_session=True,
            )
        os.set_blocking(child.stdout.fileno(), False)
        parent.settimeout(1)
        parent.sendall(json.dumps(request).encode())
        monitor = DebugMonitor(child, parent)
        for expected in STARTUP:
            require(monitor.expect(expected, end), "Debugger startup incomplete")
        print("Debugger running after entry", flush=True)
        return monitor
    except (Exception, SystemExit):
        parent.close()
        if child is not None:
            child.stdout.close()
            if child.poll() is None:
                secondary("Debugger teardown", lambda: reap_group(child))
        raise


def start_monitor(command, bundle, image, paths, binding, deadline, baseline_state, marker):
    phone, identifier, stamp = command[4], command[5], command[-1]
    require(deadline - time.time() >= PAIRING_SECONDS + 55, "Insufficient time for a complete pairing observation")
    end = time.monotonic() + 55
    require(
        baseline_state == "absent" and image and not marker.exists() and not marker.is_symlink(), "Startup precondition"
    )
    help_text = simctl_output(["help", "launch"], end)
    require(re.search(r"(?<![\w-])--wait-for-debugger(?![\w-])", help_text), "Suspension unavailable")
    print("Simulator suspension supported", flush=True)
    installed = Path(simctl_output(["get_app_container", phone, identifier, "app"], end).strip()) / "Roomwork"
    binary = bundle / "Roomwork"
    require(
        app_path(str(installed), phone)
        and installed.resolve(strict=True) == installed
        and installed.is_file()
        and installed.stat().st_size == binary.stat().st_size < 128 * 1024 * 1024
        and installed.read_bytes() == binary.read_bytes(),
        "Installed identity mismatch",
    )
    paths.add(str(installed))
    print("Installed executable verified", flush=True)
    binding["attempted"] = True
    result = simctl_output(command[2:], end)
    match = re.fullmatch(re.escape(BUNDLE) + r": ([1-9][0-9]{0,4})\n", result)
    require(match and int(match[1]) > 1, "Ambiguous launch response")
    pid = int(match[1])
    binding["pid"] = pid
    print("Simulator launch PID received", flush=True)
    require(time.monotonic() < end, "Debugger deadline")
    return attach_monitor([phone, stamp, pid, str(installed), image], end)


def launch(work):
    phone = (work / "destination").read_text()
    destination = "platform=iOS Simulator,id=" + phone
    require(
        not (work / "DerivedData").exists() and not (work / "DerivedData").is_symlink(), "Expected fresh Debug products"
    )
    with stage("simulator-debug"):
        xcode(work, "simulator-build", destination, "-configuration", "Debug", "build-for-testing")
        bundle = app(work, "iphonesimulator", "Debug")
        loads = capture("xcrun", "otool", "-l", str(bundle / "Roomwork"))
        verify_debug(bundle, loads)
        image = binary_uuid(loads)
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
    identifier = BUNDLE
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
        "--wait-for-debugger",
        phone,
        identifier,
        "-OfflinePairingFixture",
        "-VerifySimulatorLaunch",
        stamp,
    ]
    before = baseline(phone)
    started = time.time()
    require(deadline - started >= PAIRING_SECONDS, "Insufficient time for a complete pairing observation")
    stable = False
    ready_checks = 0
    tail = bytearray()
    process = None
    nonblocking = False
    early = ("unsampled", None, None)
    paths = set()
    tick = resumed = time.monotonic()
    binding = {}

    def sample_console():
        if isinstance(process, DebugMonitor):
            tail.extend(process.noise)
        drain(process.stdout, tail)
        launch_output(tail, "before-termination")

    def ready():
        nonlocal ready_checks, early
        drain(process.stdout, tail)
        if launch_marker(marker) != "ready":
            if early[0] == "unsampled" and 0.4 <= time.monotonic() - resumed < 5 and before[0] == "absent":
                began = time.time()
                early = (*process_sample(phone, stamp, paths=paths), time.time(), began)
            return False
        ready_checks += 1
        return True

    try:
        with stage("suspended-startup", 55):
            try:
                process = start_monitor(command, bundle, image, paths, binding, deadline, before[0], marker)
            except (CommandTimeout, subprocess.TimeoutExpired):
                print("Startup outcome=timeout", flush=True)
                raise
            except (OSError, ValueError):
                print("Startup outcome=tool-or-protocol-error", flush=True)
                raise
            os.set_blocking(process.stdout.fileno(), False)
            nonblocking = True
            require(deadline - time.time() >= PAIRING_SECONDS, "Insufficient time for a complete pairing observation")
        resumed = time.monotonic()
        with stage("marker-stability", 62):
            stable = stable_launch(process, ready, 60) and process.poll() is None
            if not stable:
                error = CommandTimeout if not ready_checks and time.monotonic() - resumed >= 60 else DiagnosticFailure
                raise error("Offline pairing unconfirmed. Monitor did not stay alive or the marker was not stable")
    finally:
        try:
            observed = False
            if process is not None:
                observed = secondary(
                    "Launch observation", lambda: launch_observation(process, marker, ready_checks, resumed)
                )
                if not stable and nonblocking:
                    secondary("Console diagnosis", sample_console)
            else:
                print("Debugger startup unconfirmed, pairing not evaluated", flush=True)
                secondary("Launch marker", lambda: print("Pre-termination marker=" + launch_marker(marker), flush=True))
            consistent = secondary(
                "App status=unknown",
                lambda: observe_app(
                    before,
                    phone,
                    image,
                    stamp,
                    started,
                    stable,
                    early,
                    tick=tick,
                    paths=paths,
                    expected_pid=binding.get("pid", 0),
                ),
            )
            consistent = consistent and observed and process.poll() is None
        finally:
            try:
                if process is not None:
                    closed = secondary("Monitor teardown", lambda: close_monitor(process))
                    released = secondary("Monitor pipe close", process.stdout.close)
            finally:
                terminated = binding.get("attempted", False) and secondary(
                    "App termination", lambda: capture("xcrun", "simctl", "terminate", phone, identifier, timeout=10)
                )
                if terminated:
                    print("App termination request succeeded", flush=True)
    require(consistent, "Conflicting or failed app observation")
    require(terminated and closed and released, "Simulator launch teardown could not be confirmed")
    print("Offline pairing visible and stable. Simulator app terminated successfully.")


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
        return
    require(phase == "diagnose", "Only one diagnostic observation is enabled")
    capture_end = time.time() + BUILD_SECONDS + DIAGNOSTIC_SECONDS
    try:
        with stage("prepare"):
            prepare(work)  # Exclusive work directory prevents a second run in this job.
        with stage("launch"):
            launch(work)
        print("Diagnostic only. No XCTest execution or owner qualification.", flush=True)
    finally:
        capture_end = None


def valid_exit(code):
    return type(code) is int and -127 <= code <= 255 and code != 0


def failure_outcome(error):
    fallback = "Diagnostic command failed. See fixed phase outcomes."
    if type(error) not in (DiagnosticFailure, HostedAddition, CommandTimeout):
        return fallback
    fields = vars(error)
    op, code, tags, limit = (fields.get(key) for key in ("operation", "status", "categories", "limit"))
    if op is None:
        reason = FAILURE_REASONS.get(error.code) if type(error.code) is str else None
        return f"Diagnostic failure reason={reason}" if reason else fallback
    if type(op) is not str or op not in OPERATIONS:
        return fallback
    if type(error) is CommandTimeout:
        if type(limit) is int and 1 <= limit <= BUILD_SECONDS:
            return f"Diagnostic timeout operation={op} limit={limit}s"
        return fallback
    if (
        valid_exit(code)
        and type(tags) is tuple
        and len(tags) <= len(TEXT_SIGNALS)
        and all(type(t) is str and t in TEXT_SIGNALS for t in tags)
    ):
        return f"Diagnostic failure operation={op} exit={code} categories={','.join(tags) or 'none'}"
    return fallback


def cli():
    try:
        require(len(sys.argv) == 2, "Expected one diagnostic command")
        main(sys.argv[1], Path(os.environ["RUNNER_TEMP"]).resolve() / "roomwork")
    except (Exception, SystemExit) as error:
        raise SystemExit(failure_outcome(error)) from None


if __name__ == "__main__":
    cli()
