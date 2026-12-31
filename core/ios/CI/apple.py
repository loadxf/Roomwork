"""Validate one Debug simulator build with two disjoint native XCTest invocations."""

import json
import os
import platform
import plistlib
import re
import select
import signal
import stat
import subprocess
import sys
import time
import zlib
from collections import Counter, defaultdict
from contextlib import contextmanager
from hashlib import sha256
from pathlib import Path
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

# The 25 minute step leaves 30s outside the driver. Boot overlaps the build.
BUILD_SECONDS = 705
INVENTORY_SECONDS = 120
POST_INVENTORY_SECONDS = 335
TEST_SECONDS = 765
RESULT_SECONDS = 20
UI_RESERVE = 2 * RESULT_SECONDS + 20
UI_FLOOR = 120 + UI_RESERVE
SIMULATOR_CHECK_SECONDS = 45
HOSTED_RESERVE = 2 * RESULT_SECONDS + SIMULATOR_CHECK_SECONDS + 15 + UI_FLOOR
BOOT_RESERVE = 5
UI = "RoomworkUITests"
HOSTED = "RoomworkTests"
TARGETS = (HOSTED, UI)
capture_end = None

# Bind this slot to the reviewed recipe and the reviewed product and test inputs.
PARENT = "57dc6845ed3372a961973bf291a1b024f1d4ab37"
PARENT_MANIFEST = "13b9fe2821f053e4cf31ce7171e67f263d0ed2746d74541b752aba10afe4b8d6"
INPUT_NAMES_SHA256 = "c3c284b593787f2b0147954543278ee8a7920989db84826c2befff15469086b5"
PRIOR_RECIPES = {
    ".github/workflows/roomwork-ios.yml": "0dd4571dfb414d656021eb64d661229cef14ceb4f47da9c57f9a26e44797a76e",
    "core/ios/CI/apple.py": "1736287005e73a74d10a5e52c940e926ff20e47a976580fe68e89c9a58e6ca77",
    "core/ios/RoomworkUITests/PairingTests.swift": "a0227d8195c7d88449c755936d158e0eb151b7c814ce0be4ec731c0156a2c42c",
}
SLOT_SHA256 = "bec1cdcff1914f041bc4e7c1ef1376ec1756856ddc65c6ce6a665de0f23db33a"


TEXT_SIGNALS = {
    "host-launch": r"failed to launch (?:the )?test host|test host failed to launch",
    "app-launch": r"failed to launch (?:the )?(?:app|application)\b|could not launch .?local\.roomwork\.Roomwork\b",
    "runner-launch": r"runner failed to launch|failed to launch (?:the )?test runner|failed to initialize the test runner",
    "automation": r"automation access|automation session|accessibility server",
    "crash-text": r"\bcrashed\b|crash report|exited with signal",
    "no-tests": r"\bno tests were run\b|executed 0 tests\b",
    "debug dylib": r"Roomwork\.debug\.dylib",
    "loader": r"(?m)^[ \t]*(?:dyld(?:\[[0-9]{1,12}\])?:[ \t]*)?(?:library not loaded:|symbol not found:)|no LC_RPATH|missing framework",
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
    "Diagnostic deadline reached. Teardown time reserved.": "deadline",
    "Build deadline exceeded": "build-timeout",
    "No build budget left before diagnostics": "deadline",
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
    "XCTest configuration mismatch": "configuration",
    "Invalid UI offline environment": "configuration-ui-environment",
    "Invalid hosted offline environment": "configuration-hosted-environment",
    "XCTest identity changed": "identity",
    "XCTest validation failed": "tests",
    "Unconfirmed child teardown": "teardown",
    "Unsafe test continuation": "continuation-blocked",
    "Invalid execution directory": "workdir",
    "Simulator shutdown failed. Termination unconfirmed.": "shutdown",
    "Invalid simulator selection": "selection",
    "Outside the reviewed public push, runner or attempt": "slot",
}
OPERATIONS = {
    "boot",
    "bootstatus",
    "xcresulttool",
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


class BudgetExhausted(DiagnosticFailure):
    """The shared clock prevented a launch. No command was started."""


class CommandTimeout(DiagnosticFailure):
    """Keep the timeout distinct from a nonzero command exit without parsing stderr."""


@contextmanager
def stage(name, limit=None):
    start = time.monotonic()
    detail = "" if limit is None else f" limit={limit}s"
    print(f"Phase {name} start{detail}", flush=True)
    status = "failed"
    verdict = {}
    try:
        yield verdict
        status = verdict.get("status", "passed")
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
        timeout = min(timeout, int(capture_end - time.monotonic()))
        if timeout <= 0:
            raise BudgetExhausted("Diagnostic deadline reached. Teardown time reserved.")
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
    remaining = max(0, int(deadline - time.monotonic()))
    limit = max(0, min(INVENTORY_SECONDS, remaining - POST_INVENTORY_SECONDS))
    print(f"Simulator inventory start limit={limit}s build_remaining={remaining}s", flush=True)
    started = time.monotonic()
    status = "failed"
    try:
        require(limit > 0, "insufficient build time")
        raw = capture("xcrun", "simctl", "list", "-j", timeout=limit)
        selected = choose_phone(json.loads(raw, object_pairs_hook=unique_fields))
        require(deadline - time.monotonic() >= POST_INVENTORY_SECONDS, "insufficient build time")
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
        remaining = max(0, int(deadline - time.monotonic()))
        print(f"Simulator inventory {status} elapsed={elapsed:.1f}s build_remaining={remaining}s", flush=True)


def prepare(work):
    work.mkdir()
    deadline = capture_end if capture_end is not None else time.monotonic() + BUILD_SECONDS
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
    # Xcode writes workspace metadata. Keep the verified checkout pristine.
    for name in names:
        dest = work / "source" / name
        dest.parent.mkdir(exist_ok=True, parents=True)
        with dest.open("xb") as out:
            out.write((ROOT.parents[1] / name).read_bytes())
    require(bound_inputs(names, work / "source"), "Build inputs changed")
    require(platform.machine() == "arm64", "Expected native Apple silicon")
    xcode = capture("xcodebuild", "-version")
    require(xcode == "Xcode 26.6\nBuild version 17F113", "Expected Xcode 26.6 build 17F113")
    ios = capture("xcrun", "--sdk", "iphoneos", "--show-sdk-version")
    sim = capture("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version")
    require(ios == sim == "26.5", "Unexpected iOS SDK")
    require(platform.mac_ver()[0].startswith("26."), "Unexpected runner image")
    require(capture("xcrun", "swiftc", "--version").startswith("Apple Swift version 6.3.3 "), "Unexpected Swift")
    runtime, phone = simulator_inventory(deadline)
    require(
        runtime == "26.5"
        and phone["name"] == "iPhone 17"
        and phone["state"] == "Shutdown"
        and phone["deviceTypeIdentifier"] == "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
        "Unexpected simulator",
    )
    print("Verified ARM64 macOS 26 Xcode 26.6 Swift 6.3.3 SDK 26.5 iPhone 17 runtime 26.5", flush=True)
    print("Reviewed input digest verified before build", flush=True)
    (work / "destination").write_text(phone["udid"])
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


def secondary(label, operation):
    """Keep the original build or launch failure when a second operation also fails."""
    try:
        return operation() is not False
    except (Exception, SystemExit) as error:
        kind = "timeout" if isinstance(error, (CommandTimeout, subprocess.TimeoutExpired)) else "unconfirmed"
        print(f"{label} failed ({kind})", flush=True)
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


def read_pipe(stream, timeout, tail, markers=None):
    # Keep one bounded tail even on a noisy tool. Never write raw output to disk.
    end = time.monotonic() + timeout
    while (remaining := end - time.monotonic()) > 0 and select.select([stream], [], [], remaining)[0]:
        block = os.read(stream.fileno(), 65536)
        if not block:
            return bytes(tail)
        if markers is not None:
            markers.feed(block)
        tail.extend(block)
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

    run_xcode(work, name, command, float((work / "deadline").read_text()))


def run_xcode(work, name, command, deadline, expected=()):
    tick = time.monotonic()
    if capture_end is not None:
        deadline = min(deadline, capture_end)
    remaining = deadline - tick
    require(remaining > 0, "No build budget left before diagnostics")
    print(f"Xcode phase={name} build_remaining={remaining:g}s", flush=True)

    run = subprocess.Popen(
        command,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        cwd=work / "source/core/ios",
    )
    finished = False
    timeout_error = None
    limit = max(0, deadline - time.monotonic())
    tail = bytearray()
    markers = MarkerStream(name) if name in TARGETS else None
    try:
        raw = read_pipe(run.stdout, limit, tail, markers) if markers else read_pipe(run.stdout, limit, tail)
        run.wait(timeout=max(0, deadline - time.monotonic()))
        if time.monotonic() > deadline:
            raise CommandTimeout("Output deadline exceeded")

        finished = True
    except (CommandTimeout, subprocess.TimeoutExpired):
        print(
            f"{name} timed out wait_limit={limit:g}s elapsed={time.monotonic() - tick:.1f}s build_remaining={max(0, int(deadline - time.monotonic()))}s",
            flush=True,
        )
        if name == "simulator-build" and (work / "boot-pending").is_file():
            print("boot=pending", flush=True)
        if name in TARGETS:
            terminal_evidence(name, bytes(tail), expected)
        print(last_work(bytes(tail)), flush=True)

        timeout_error = CommandTimeout("Build deadline exceeded" if name == "simulator-build" else "Test timeout")
        raise timeout_error from None
    finally:
        if not finished:
            stopped = time.monotonic()
            reaped = secondary("Child teardown", lambda: reap_group(run))
            if timeout_error is not None:
                timeout_error.reaped = reaped
            print(
                "Xcode child="
                + ("reaped" if reaped else "unconfirmed")
                + f" teardown={time.monotonic() - stopped:.1f}s",
                flush=True,
            )
        run.stdout.close()
        if markers and name == UI:
            for step, rects in markers.rectangles.items():
                if rects is not None:
                    evidence(UI, "stream", "", index=6, step=step, rects=rects)
            if markers.send is not None:
                evidence(UI, "stream", "", index=6, send=markers.send)
                if markers.send[0] == LANE_CODE and 6 in markers.lanes:
                    evidence(UI, "stream", "", index=6, lane=markers.lanes[6])
            for ordinal, refusal in markers.captures.items():
                evidence(UI, "stream", "", capture=[ordinal, *refusal])
                detail = markers.keyboards.get(ordinal)
                if detail and detail[:2] == refusal:
                    evidence(UI, "stream", "", keyboard=[ordinal, *detail])
                    node = markers.nodes.get(ordinal)
                    if node and node[0] == refusal[0] and refusal[1] in WALK_CODES:
                        evidence(UI, "stream", "", node=[ordinal, *node])
                    board = markers.boards.get(ordinal)
                    if board and board[0] == refusal[0] and refusal[1] == BOARD_CODE:
                        evidence(UI, "stream", "", board=[ordinal, *board])
            for index, row in markers.reveals.items():
                evidence(UI, "stream", "", index=index, reveal=row)
                look = markers.looks.get(index)
                # The same event: caller, drags, second tries and number of looks.
                if look and [*look[:3], sum(look[LOOK_COUNTS])] == [row[0], *row[2:4], row[-2]]:
                    evidence(UI, "stream", "", index=index, look=look)
            for index, timing in markers.timings.items():
                evidence(UI, "stream", "", index=index, timing=timing)
        if markers and markers.records:
            evidence(name, "stream", "", markers=markers.records)
    if run.returncode:
        if name in TARGETS:
            terminal_evidence(name, raw, expected)
        print(last_work(raw), flush=True)
    # Allow a short natural exit after the leader, charged to this command.
    settle = min(tick + remaining, time.monotonic() + 0.25)
    for attempt in range(6):
        try:
            os.killpg(run.pid, 0)
        except ProcessLookupError:
            break
        left = settle - time.monotonic()
        if left <= 0 or attempt == 5:
            # This group still belongs to our new session. Never advance after forced teardown.
            secondary("Child teardown", lambda: reap_group(run))
            raise DiagnosticFailure("Unconfirmed child teardown")
        time.sleep(min(0.05, left))
    if run.returncode:
        raise DiagnosticFailure(
            f"{name} xcodebuild failed with exit {run.returncode}", operation="xcodebuild", status=run.returncode
        )
    print(f"{name} xcodebuild succeeded", flush=True)


def bundle_info(bundle):
    path = bundle / "Info.plist"
    require(
        path.resolve() == path and path.is_file() and path.stat().st_nlink == 1 and path.stat().st_size <= LIMIT,
        "Missing or redirected bundle metadata",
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
    require(binary.stat().st_size <= 256 * 1024 * 1024, "Oversized executable")
    print("Verified ARM64 executable", flush=True)
    return bundle


def reviewed_slot():
    expected = {
        "GITHUB_REPOSITORY": "loadxf/Roomwork",
        "GITHUB_REPOSITORY_ID": "1516185299",
        "GITHUB_REF": "refs/heads/ios/core-test",
        "GITHUB_EVENT_NAME": "push",
        "GITHUB_RUN_NUMBER": "25",
        "RUNNER_ENVIRONMENT": "github-hosted",
        "RUNNER_OS": "macOS",
        "RUNNER_ARCH": "ARM64",
        "GITHUB_SERVER_URL": "https://github.com",
        "GITHUB_ACTOR": "loadxf",
        "GITHUB_TRIGGERING_ACTOR": "loadxf",
        "GITHUB_WORKFLOW": "Roomwork iOS",
        "ROOMWORK_VISIBILITY": "public",
        "ROOMWORK_PRIVATE": "false",
        "ROOMWORK_FORK": "false",
        "ROOMWORK_FORCED": "false",
        "ROOMWORK_CREATED": "false",
        "ROOMWORK_DELETED": "false",
        "GITHUB_RUN_ATTEMPT": "1",
        "GITHUB_JOB": "ios",
        "GITHUB_WORKFLOW_REF": "loadxf/Roomwork/.github/workflows/roomwork-ios.yml@refs/heads/ios/core-test",
        "ROOMWORK_PUSH_BASE": PARENT,
        "DEVELOPER_DIR": "/Applications/Xcode_26.6.app/Contents/Developer",
    }
    sha = os.environ.get("GITHUB_SHA", "")
    return (
        bool(re.fullmatch("[a-f0-9]{40}", sha))
        and sha
        not in (
            PARENT,
            "92df2b4e2a50ab4144f7c02606c28e7ecaaf1a5f",
            "a8558eaf95b4b4e8912598e00c3a9f7ae42d429a",
            "0" * 40,
        )
        and sha == os.environ.get("GITHUB_WORKFLOW_SHA")
        and all(os.environ.get(key) == value for key, value in expected.items())
    )


def checkout_names():
    # The project copy used by Xcode is outside this checkout.
    root = ROOT.parents[1]
    pending = [root]
    names = []
    visited = 0
    while pending:
        for path in pending.pop().iterdir():
            visited += 1
            if visited > 256 or path.is_symlink():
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


def bound_inputs(names, root=None):
    if len(names) != 34 or sha256("".join(name + "\n" for name in names).encode()).hexdigest() != INPUT_NAMES_SHA256:
        return False
    if set(PRIOR_RECIPES) != {
        ".github/workflows/roomwork-ios.yml",
        "core/ios/CI/apple.py",
        "core/ios/RoomworkUITests/PairingTests.swift",
    }:
        return False
    manifest = sha256()
    prior = sha256()
    for name in names:
        path = (root or ROOT.parents[1]) / name
        if path.resolve() != path or not path.is_file() or path.stat().st_nlink != 1 or path.stat().st_size >= 512_000:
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
        reviewed_slot() and int(float((work / "deadline").read_text()) - time.monotonic()) > BOOT_RESERVE,
        "Hosted verification outside reviewed slot or boot budget",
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


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("Duplicate field")
    return fields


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
            command,
            status,
            *(
                data.decode("utf-8", "strict" if command[1] == "xcresulttool" else "replace")
                for data in streams.values()
            ),
        )
    finally:
        child.stdout.close()
        child.stderr.close()
        if not complete:
            try:
                reap_group(child)
            except (OSError, subprocess.SubprocessError) as exc:
                raise subprocess.SubprocessError("Unconfirmed child teardown") from exc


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


class ResultError(ValueError):
    """Only fixed rule names leave the decoder."""


def check(ok, reason):
    if not ok:
        raise ResultError(reason)


def result_count(value):
    check(type(value) is int and 0 <= value <= 10000, "count")
    return value


def case_identifiers(target, key):
    return key, target + "/" + key, target + "." + key


ROW_IDENTITY = (
    "targetName",
    "testIdentifierString",
    "testIdentifier",
    "nodeIdentifier",
    "testName",
    "testIdentifierURL",
)


def check_display(value, others):
    # Xcode may show a case in many forms, so a display field proves nothing. It must only not name another case. Whole
    # words are compared, at each of at most three levels of percent escapes. A longer word is not the name in it.
    check(type(value) is str and len(value) <= 2048, "identifier")
    for _ in range(4):
        check(others.isdisjoint(re.findall(r"\w+", value, re.ASCII)), "identifier")
        plain = re.sub("%([0-9A-Fa-f]{2})", lambda match: chr(int(match[1], 16)), value)
        if plain == value:
            return
        value = plain
    raise ResultError("identifier")


def summary_passed(summary, phone, count, *, expected=(), target=None, verified=None):
    devices = summary["devicesAndConfigurations"]
    check(type(devices) is list and len(devices) <= 1, "configuration")
    if devices:
        check(devices[0]["device"]["deviceId"] == phone, "destination")
    counts = [result_count(summary[key]) for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests")]
    total, passed, failed, skipped = counts
    print(f"Summary total={total} passed={passed} failed={failed} skipped={skipped}", flush=True)
    failures = summary.get("testFailures", [])
    check(type(failures) is list and len(failures) <= 1000, "failures")
    if failures:
        hints = classify(" ".join(str(f.get("failureText", ""))[:2048] for f in failures[:32]))
        print("Failure text hints=" + (",".join(hints) or "none"), flush=True)
    check(devices, "empty-configuration")
    config = devices[0]
    result = "Failed" if failed else "Passed"
    check(config.get("result", result) == result, "configuration-outcome")
    check(total == count and passed + failed == total and skipped == 0, "total")
    for record in (summary, config):
        for key in ("expectedFailures", "skippedTests", "unknownTests", "repeatedTests", "unexpectedFailures"):
            check(result_count(record.get(key, 0)) == 0, "nonpass")
        for key, value in (("passedTests", passed), ("failedTests", failed), ("totalTestCount", count)):
            check(result_count(record.get(key, value)) == value, "total")
    check(summary["result"] == result and bool(failures) == bool(failed), "outcome")
    if verified is not None:
        for record in (summary, config):
            check(record.get("targetName", target) == target, "target")
        rows = defaultdict(list)
        # Every target, class and method of both bundles.
        names = {name for owner, keys in required_tests().items() for name in (owner, *"/".join(keys).split("/"))}
        for failure in failures:
            label = failure["testIdentifierString"]
            check(type(label) is str and type(failure["failureText"]) is str and failure["failureText"], "failures")
            index = case_index(label, target, expected)
            check(index, "identifier")
            aliases = case_identifiers(target, expected[index - 1])
            check(failure.get("targetName", target) == target, "target")
            for key in ("testIdentifierString", "testIdentifier", "nodeIdentifier"):
                if key not in failure:
                    continue
                value = failure[key]
                # A numeric TestFailure ID has no case semantics. The textual ID is mandatory.
                if key == "testIdentifier" and type(value) is int:
                    check(value >= 0, "identifier")
                else:
                    check(type(value) is str and value.removesuffix("()") in aliases, "identifier")
            others = names - {target, *expected[index - 1].split("/")}
            for key in ("testName", "testIdentifierURL"):
                check_display(failure.get(key, ""), others)
            rows[index].append(failure)
        if len(failures) > len(rows):
            print(f"Failure rows={len(failures)} cases={len(rows)}", flush=True)
        for same in rows.values():
            # One execution has one identity. A repeated text could be a repeated record.
            check(len({tuple(row.get(key) for key in ROW_IDENTITY) for row in same}) == 1, "row-identity")
            check(len({row["failureText"] for row in same}) == len(same), "duplicate")
        check(len(rows) == failed, "failures")
        verified["summary"] = {index: len(same) for index, same in rows.items()}
    check(not failed, "nonpass")


def children(node):
    rows = node.get("children", [])
    check(type(rows) is list and len(rows) <= 128, "children")
    return rows


def tree_evidence(tree, phone, target, expected):
    # Missing evidence cannot pass, but must not hide a contradictory identity elsewhere.
    empty = False
    check(tree.get("targetName", target) == target, "target")
    if "devices" in tree:
        devices = tree["devices"]
        check(type(devices) is list and len(devices) <= 1, "destination")
        if devices:
            check(devices[0]["deviceId"] == phone, "destination")
        else:
            empty = True
    if "testPlanConfigurations" in tree:
        configs = tree["testPlanConfigurations"]
        check(type(configs) is list and len(configs) <= 1, "configuration")
        check(not configs or type(configs[0]) is dict, "configuration")
        empty |= not configs
    owners = {key.split("/")[0] for key in expected}
    found = set()
    bad = {}
    failures = 0
    hints = set()

    def test_children(node):
        nonlocal failures
        check(node.get("targetName", target) == target, "target")
        rows = []
        for child in children(node):
            if isinstance(child, dict) and child.get("nodeType") == "Failure Message" and not children(child):
                check(child.get("targetName", target) == target, "target")
                failures += 1
                text = child.get("name")
                if failures <= 32 and isinstance(text, str):
                    hints.update(classify(text[:2048]))
            else:
                rows.append(child)
        return rows

    # A name without a target ancestor is not proof of bundle identity.
    roots = tree["testNodes"]
    check(type(roots) is list and len(roots) <= 1, "root")
    check(roots, "empty-root")
    root = roots[0]
    parents_passed = True
    bundles = roots
    if root["nodeType"] == "Test Plan":
        parents_passed = root.get("result", "Passed") == "Passed"
        bundles = test_children(root)
        check(len(bundles) <= 1, "bundle-count")
    pending = []
    if bundles:
        root = bundles[0]
        kind = "UI test bundle" if target == UI else "Unit test bundle"
        check(root["nodeType"] in (kind, "Test Bundle") and root["name"] in (target, target + ".xctest"), "target")
        parents_passed &= root.get("result", "Passed") == "Passed"
        pending = [(node, None) for node in test_children(root)]
    seen_suites = set()
    unsupported = 0
    while pending:
        node, owner = pending.pop()
        if node["nodeType"] == "Test Suite":
            suite = node["name"].removeprefix(target + ".")
            check(owner is None and suite in owners and suite not in seen_suites, "suite")
            seen_suites.add(suite)
            nested = test_children(node)
            empty |= not nested
            parents_passed &= node.get("result", "Passed") == "Passed"
            pending.extend((child, suite) for child in nested)
            continue
        check(node["nodeType"] == "Test Case", "node-type")
        label = node["name"].removesuffix("()")
        identifier = node.get("nodeIdentifier", label).removesuffix("()")
        method = identifier.split("/")[-1]
        parts = identifier.split("/")
        if owner is None:
            check(len(parts) >= 2, "owner")
            owner = parts[-2].removeprefix(target + ".")
        key = owner + "/" + method
        qualified = case_identifiers(target, key)
        labels = (
            method,
            *qualified,
            owner + "." + method,
            target + "." + owner + "." + method,
            f"-[{owner} {method}]",
            f"-[{target}.{owner} {method}]",
        )
        check(key in expected and identifier in (method, *qualified) and label in labels, "identifier")
        for field in ("testIdentifierString", "testIdentifier"):
            if field in node:
                check(type(node[field]) is str and node[field].removesuffix("()") in qualified, "identifier")
        check(key not in found, "duplicate")
        found.add(key)
        check(not {"repetitions", "retries", "iterations"}.intersection(node), "repeat")
        if node.get("result") != "Passed":
            bad[expected.index(key) + 1] = node
        if test_children(node):
            unsupported += 1
    return found, bad, failures, hints, unsupported, bundles, empty, parents_passed


def failure_multiplicity(rows, bad):
    # Both reads describe the same executions. J23 gave one summary row for every failed case, though one of those
    # cases held two messages. Xcode may also give a row for each message. It may not do both in one result, and
    # neither side may repeat a message, leave one out or name another case.
    messages = {index: [message["name"] for message in children(node)] for index, node in bad.items()}
    counts = [
        [index, min(rows.get(index, 0), 999), len(messages.get(index, []))] for index in sorted({*rows, *messages})
    ]
    print("Failure multiplicity=" + json.dumps(counts[:16], separators=(",", ":")), flush=True)
    check(all(len(set(names)) == len(names) for names in messages.values()), "failure-rows")
    one_row_each = all(count == 1 for count in rows.values())
    check(one_row_each or all(count == len(messages.get(index, [])) for index, count in rows.items()), "failure-rows")
    check(rows.keys() == messages.keys(), "case-outcome")


def tree_passed(tree, phone, target, expected, *, verified=None):
    found, bad, failures, hints, unsupported, bundles, empty, parents_passed = tree_evidence(
        tree, phone, target, expected
    )
    print(f"Cases identified={len(found)} nonpass={len(bad)} first_nonpass={min(bad, default=0)}", flush=True)
    if failures:
        print(f"Failure messages={failures} hints=" + (",".join(sorted(hints)) or "none"), flush=True)
    if unsupported:
        print(f"Unsupported case children={unsupported}", flush=True)
        raise ResultError("case-children")
    if verified is not None and bad:
        # A genuine failed case is distinguishable from an incomplete or inconsistent result.
        def failed_node(node):
            result = node.get("result")
            if node["nodeType"] == "Test Case":
                check(result in ("Passed", "Failed"), "case-outcome")
                messages = children(node)
                check(bool(messages) == (result == "Failed"), "failure-message")
                for message in messages:
                    check(type(message.get("name")) is str and message["name"], "failure-message")
                return result == "Failed"
            rows = children(node)
            check(rows and all(child["nodeType"] != "Failure Message" for child in rows), "failure-message")
            # Evaluate every child, including siblings after the first failure.
            outcomes = [failed_node(child) for child in rows]
            aggregate = "Failed" if any(outcomes) else "Passed"
            check(node.get("result", aggregate) == aggregate, "parent-outcome")
            return aggregate == "Failed"

        check(failed_node(tree["testNodes"][0]), "parent-outcome")
        if "summary" in verified:
            failure_multiplicity(verified["summary"], bad)
    else:
        check(not bad, "case-outcome")
        check(not failures, "failure-message")
        check(parents_passed or not bundles, "parent-outcome")
    check(bundles, "empty-plan")
    check(not empty, "empty-evidence")
    check(found == set(expected), "missing")
    if verified is not None:
        check(tree.get("devices"), "destination")
        verified["tests"] = set(bad)
    check(not bad, "case-outcome")


# Diagnostic matches are observations only. No captured string becomes a verdict or a command.
NATIVE_SIGNALS = {
    "launch": r"failed to launch|could not launch|launch (?:failed|denied)|unable to launch|launch request was denied",
    "wait": r"timed? ?out (?:while )?waiting|wait(?:ing)? for .{0,80} timed out|waitforexistence",
    "foreground": r"did not (?:reach|enter|transition to|become|bring .{0,64} to) (?:the )?foreground|must reach the foreground|waiting .{0,80}foreground|failed to .{0,60}foreground|never .{0,48}foreground",
    "element": r"not hittable|not visible|failed to (?:find|tap)|no matches found|unable to reveal|waitforexistence|element .{0,60}(?:exist|visible|hittable)",
    "assertion": r"XCTAssert|XCTFail|assertion fail(?:ed|ure)",
    "daemon": r"test manager daemon|testmanagerd|test runner .{0,48}(?:connect|respond)|(?:connection|communication).{0,48}(?:runner|daemon)|DTXConnection",
    "bundle-load": r"(?:load|inject).{0,60}(?:test bundle|\.xctest)|(?:bundle|\.xctest).{0,48}(?:not be loaded|failed to load)|injection failed",
    "bootstrap": r"early unexpected exit|bootstrapp?ing|failed to bootstrap|test runner exited",
    "host-exit": r"(?:host|application|app|Roomwork) .{0,30}(?:exited|terminated)",
    "host-crash": r"(?:test host|host application|application|app|Roomwork) (?:has )?crashed\b",
    "signing": r"code ?sign(?:ature|ing)|signature (?:invalid|verification failed)|invalid signature|not signed",
    "entitlement": r"(?:missing|lacks?|without|requires?|does not have).{0,48}entitlement|entitlement.{0,48}(?:missing|not present)",
    "configuration": r"Info\.plist|UISceneConfiguration|scene manifest|missing bundle identifier|failed to instantiate|could not find a storyboard",
    "missing-library": r"(?m)^[ \t]*(?:dyld(?:\[[0-9]{1,12}\])?:[ \t]*)?Library not loaded:",
    "missing-symbol": r"(?m)^[ \t]*(?:dyld(?:\[[0-9]{1,12}\])?:[ \t]*)?Symbol not found:",
    "swift-fatal": r"\bfatal error:|swift runtime failure:|unexpectedly found nil while unwrapping",
    "uncaught": r"uncaught exception|terminating app due to",
    "selector": r"unrecognized selector sent to",
    "key-value": r"not key value coding-compliant",
    "environment-object": r"no observable object|environmentobject .{0,48}missing",
    "main-thread": r"must be (?:used|called) (?:from|on) (?:the )?main thread|main thread checker:",
    "sandbox": r"sandbox: .{0,80}deny\(",
    "launch-denied": r"request was denied|LaunchDenied|application launch disallowed",
    "process-missing": r"no such process|process (?:is )?not running|application (?:is )?not running",
    "scene-delegate": r"scene delegate|UISceneSession|UIScene lifecycle",
    "app-delegate": r"application delegate|UIApplicationMain.{0,48}(?:failed|must)",
    "privacy-key": r"privacy-sensitive data|usage description|NSLocalNetworkUsageDescription",
    "nil-unwrap": r"unexpectedly found nil",
    "precondition": r"precondition failed",
    "actor-isolation": r"incorrect actor executor|actor-isolated function|swift_task_checkIsolated",
    "multiple-main": r"there can only be one UIApplication instance",
    "storyboard": r"could not find a storyboard|could not load NIB",
    "invalid-cast": r"could not cast value of type",
}
DOMAINS = (
    "FBSOpenApplicationServiceErrorDomain FBSOpenApplicationErrorDomain FBSWorkspaceErrorDomain "
    "RBSRequestErrorDomain RBSServiceErrorDomain RBSAssertionErrorDomain RBSErrorDomain "
    "DTXMessageServiceErrorDomain DTXConnectionErrorDomain IDETestOperationsObserverErrorDomain "
    "IDEFoundationErrorDomain IDELaunchErrorDomain IDEDebugSessionErrorDomain IDETestRunnerErrorDomain "
    "com.apple.CoreSimulator.SimError com.apple.CoreSimulator.SimLaunchHostService.RequestError "
    "SimError NSCocoaErrorDomain NSPOSIXErrorDomain NSOSStatusErrorDomain NSMachErrorDomain "
    "XCTestErrorDomain XCTestManagerErrorDomain XCTRunnerErrorDomain IXErrorDomain MIInstallerErrorDomain "
    "NSURLErrorDomain NSUnderlyingErrorDomain com.apple.dt.xctest.error"
).split()
SWIFT_FILES = [
    stem + ".swift"
    for stem in (
        "Design Handoff PhoneVault ProposalView PythonReview Rooms RoomworkApp Work ClientTests ProposalTests "
        "RecoveryTests PairingTests Proposal Records Service Workspace"
    ).split()
]
TOKENS = {
    "exception": "NSInvalidArgumentException NSInternalInconsistencyException NSRangeException NSUnknownKeyException NSGenericException NSInvalidUnarchiveOperationException NSInvalidArchiveOperationException NSMallocException NSFileHandleOperationException XCTestFailureException NSInvalidDestinationException",
    "signal": "SIGABRT SIGSEGV SIGTRAP SIGILL SIGBUS SIGKILL SIGTERM SIGQUIT SIGFPE",
    "mach": "EXC_BAD_ACCESS EXC_BREAKPOINT EXC_CRASH EXC_BAD_INSTRUCTION EXC_RESOURCE EXC_GUARD EXC_ARITHMETIC",
    "framework": "UIKitCore UIKit SwiftUI SwiftUICore XCTest XCTestCore XCUIAutomation Foundation CoreFoundation Security CryptoKit libswiftCore.dylib libobjc.A.dylib QuartzCore CoreSimulator",
    "app": "Roomwork RoomworkTests RoomworkUITests RoomworkUITests-Runner Roomwork.debug.dylib",
}


def native_fields(text):
    text = text[-65536:]
    fields = {"signals": [k for k, pattern in NATIVE_SIGNALS.items() if re.search(pattern, text, re.I | re.ASCII)]}
    location = re.search(
        r"(?<![\w.-])(" + "|".join(map(re.escape, SWIFT_FILES)) + r")(?::|\()([1-9][0-9]{0,3})\b", text
    )
    if location and location[1] in SWIFT_FILES:
        fields.update(file=location[1], line=int(location[2]))
    for key, words in TOKENS.items():
        prefix = r"(?m)^[ \t]*[0-9]{1,4}[ \t]+" if key in ("framework", "app") else r"(?<![\w.])"
        match = re.search(prefix + "(" + "|".join(map(re.escape, words.split())) + r")(?![\w.-])", text)
        if match:
            fields[key] = match[1]
    for match in re.finditer(r"\bDomain[ =:]{1,4}([a-zA-Z.]{2,80})[ ,\r\n]{1,8}Code[ =:]{1,4}(-?[0-9]{1,10})\b", text):
        if match[1] in DOMAINS and -(2**31) <= int(match[2]) < 2**31:
            fields.setdefault("errors", []).append([match[1], int(match[2])])
            if len(fields["errors"]) == 3:
                break
    return fields


APP_STAGES = set(
    "init-hosted init-unpaired init-paired active inactive background unknown wake woke locked paired unpaired view-locked view-pair view-desk".split()
)
PROBE = re.compile(r"(?:^|\s)RWUI:([1267]):(paired):(fixture):|(?:^|\s)RWUI:([349]):(unpaired):(fixture|foreground):")
STATES = {"unknown", "notRunning", "runningBackgroundSuspended", "runningBackground", "runningForeground"}


def snapshot(text, index):
    match = PROBE.search(text)
    if not match or text.count("RWUI:") != 1:
        return None
    number, role, stage = match.groups()[:3] if match[1] else match.groups()[3:]
    state, _, bits = text[match.end() :].strip().partition(":")
    if (
        int(number) == index
        and state in STATES
        and (bits == "-" or state == "runningForeground" and re.fullmatch(r"[01?]{8}", bits))
    ):
        return [role, stage, state, bits]
    return None


# Match PairingTests.CaptureStage and CaptureGuard. Stages 2 and 3 share owned() and the trees around the shot.
OWNERSHIP_CODES = frozenset({2, 3, 4, 5, 6, *range(9, 21), *range(30, 45)})
CAPTURE_CODES = {1: range(1, 9), 2: OWNERSHIP_CODES, 3: OWNERSHIP_CODES, 4: range(21, 30)}
KEYBOARD_CODES = range(35, 43)
WALK_CODES = (11, 15)
BOARD_CODE = 11  # keyboard content, the only refusal that RWBOARD explains
LANE_CODE = 22  # window identity, the only refusal that RWLANE explains
LOOK_COUNTS = slice(7, 23)  # one count for each way in which a look can end


COORDINATE = r"(?:0|-?[1-9][0-9]{0,3})"
COUNT = r"(?:0|[1-9][0-9]{0,2})"
MILLISECONDS = r"(?:0|[1-9][0-9]{0,4})"


def paired(*pairs):
    # Each pair of edges is whole and in order, or absent as a whole.
    return all(low == high == -4097 or -4096 <= low <= high <= 4096 for low, high in pairs)


def send_failure(line):
    # Only a complete terminal observation. -4097 in both positions means no usable pair.
    if not re.fullmatch(rf"RWSEND:6:(?:[1-9]|1[0-9]|2[0-3]):[0-4]:[01]{{4}}:{COORDINATE}(?:,{COORDINATE}){{3}}", line):
        return None
    reason, swipes, flags, bounds = line.partition("RWSEND:6:")[2].split(":")
    values = list(map(int, bounds.split(",")))
    if not paired(values[:2], values[2:]):
        return None
    return [int(reason), int(swipes), *map(int, flags), *values]


def keyboard_node(line):
    # Which rule of the keyboard walk refused which kind of node. Counts and attribute bits only, never a value.
    if not re.fullmatch(rf"RWNODE:[79]:[23]:(?:[1-9]|1[0-8]):[0-9](?::{COUNT}){{5}}:[01]{{8}}", line):
        return None
    *numbers, bits = line.split(":")[1:]
    return [*map(int, numbers), *map(int, bits)]


def keyboard_census(line):
    # Every node of a refused keyboard, up to 64 in tree order: a digit for its kind and one for what speaks against it.
    # Only a key or a button can have a wrong place or a wrong name, and only a container can hold text it may not.
    if not re.fullmatch(r"RWBOARD:[79]:[23]:[1-9][0-9]{0,2}:(?:[45][0-57-9]|[1-36-9][02-6]){1,64}", line):
        return None
    ordinal, stage, total, nodes = line.split(":")[1:]
    return [int(ordinal), int(stage), int(total), nodes] if len(nodes) == 2 * min(int(total), 64) else None


def lane_refusal(line):
    # Which guard refused a Send drag as window identity, and what it saw: windows, roots and the root at fault, a node
    # as in RWNODE with rule 0 where no walk of a keyboard refused it, its bounds as read, and the lane.
    small = r"(?:0|[1-9][0-9]?)"
    if not re.fullmatch(
        rf"RWLANE:6:(?:[1-9]|10)(?::{small}){{3}}:(?:0|[1-9]|1[0-8]):[0-9](?::{COUNT}){{5}}:[01]{{8}}:"
        rf"{COORDINATE}(?:,{COORDINATE}){{6}}",
        line,
    ):
        return None
    *numbers, bits, tail = line.split(":")[2:]
    guard, windows, roots, root, rule = map(int, numbers[:5])
    x, y, width, height, at, top, bottom = values = list(map(int, tail.split(",")))
    absent = {-4097}
    if not (
        max(windows, root) <= roots
        and (guard == 2) == (windows not in (1, 2) and guard != 1)
        # Two guards look at no single root, and one may not find it. Two walk a keyboard, and only those have a rule.
        and (guard == 2 or (root > 0) == (guard > 3))
        and (rule > 0) == (guard in (5, 6))
        and (set(values[:4]) == absent or -4096 <= min(x, y) and min(width, height) >= 0 and max(values[:4]) <= 4096)
        and (set(values[4:]) == absent if guard == 1 else 0 <= at <= 4096 and 0 <= top < bottom <= 4096)
    ):
        return None
    return [*map(int, numbers), *map(int, bits), *values]


def reveal_failure(line):
    # The last state of an ordinary reveal. Three vertical pairs, each whole or absent, then the page's crowd and time.
    if not re.fullmatch(
        r"RWROW:[1-9]:[1-9][0-9]{0,3}:(?:[1-9]|1[0-9]|2[0-6]):[0-6]:[0-2]:(?:[1-9]|1[01]):[01]{5}:"
        rf"(?:{COORDINATE},){{6}}{COUNT},{COUNT},{MILLISECONDS}",
        line,
    ):
        return None
    *numbers, bits, tail = line.split(":")[1:]
    values = list(map(int, tail.split(",")))
    if not paired(values[:2], values[2:4], values[4:6]):
        return None
    return [*map(int, numbers), *map(int, bits), *values]


def reveal_history(line):
    # Every look of the same reveal since its last drag: how the last one ended, the milliseconds before the first look,
    # of the first look and of the longest, sixteen counts by end, five counts of scrolls, and the last whole look.
    if not re.fullmatch(
        r"RWLOOK:[1-9]:[1-9][0-9]{0,3}:[0-6]:[0-2]:(?:[0-9]|1[0-5]):"
        rf"{MILLISECONDS}(?:,{MILLISECONDS}){{2}}:{COUNT}(?:,{COUNT}){{15}}:{COUNT}(?:,{COUNT}){{4}}:"
        rf"{MILLISECONDS},(?:[0-9]|1[01])(?:,{COORDINATE}){{4}}",
        line,
    ):
        return None
    *numbers, times, ends, scrolls, known = [list(map(int, part.split(","))) for part in line.split(":")[1:]]
    last = numbers[4][0]
    if not (
        times[1] <= times[2]
        and (ends[last] > 0 or last == 0 and not any(ends) and times[2] == 0)
        and max(scrolls) <= 99
        # A whole look has a step, and without one there is nothing to show.
        and (known[1] > 0) == (ends[0] > 0)
        and (known[1] > 0 or known == [0, 0, *[-4097] * 4])
        and paired(known[2:4], known[4:])
    ):
        return None
    return [*(n[0] for n in numbers), *times, *ends, *scrolls, *known]


class MarkerStream:
    # One target invocation. Preserve init boundaries, even if the tail rolls over.
    def __init__(self, target):
        self.target = target
        self.records = []
        self.rectangles = {}
        self.captures = {}
        self.send = None
        self.seen_send = False
        self.seen = set()
        self.keyboards = {}
        self.nodes = {}
        self.boards = {}
        self.lanes = {}
        self.reveals = {}
        self.looks = {}
        self.timings = {}
        self.counts = Counter()
        self.pending = b""

    def record(self, kind, rows, index, values, capacity):
        if self.counts[kind] > capacity:
            return
        self.counts[kind] += 1
        if self.counts[kind] > capacity:
            rows.clear()
        elif (kind, index) in self.seen:
            rows.pop(index, None)
        else:
            self.seen.add((kind, index))
            rows[index] = values

    def feed(self, block):
        if self.target != UI and len(self.records) >= 48:
            return
        lines = (self.pending + block).split(b"\n")
        self.pending = lines.pop()[:513]
        for raw in lines:
            if len(raw) > 512 or b"RW" not in raw:
                continue
            line = raw.decode(errors="replace").removesuffix("\r")
            if self.target == UI:
                prefix = PREFIX.match(line)
                if re.search(r"RW(?:CAP|SEND|RECT|UI|KEY|NODE|BOARD|LANE|ROW|LOOK|TIME):[0-9]", prefix[0]):
                    continue
                line = line[prefix.end() :]
                if re.match(r"RW(?:KEY|NODE|BOARD|LANE|ROW|LOOK|TIME):", line) and not NUMERIC_PREFIX.fullmatch(
                    prefix[0]
                ):
                    continue
            if self.target == UI and line.startswith("RWSEND:"):
                if data := send_failure(line):
                    self.send = None if self.seen_send else data
                    self.seen_send = True
                continue
            if self.target == UI and line.startswith("RWCAP:"):
                if re.fullmatch(r"RWCAP:[1-9]:[1-4]:[1-9][0-9]?", line):
                    ordinal, stage, reason = map(int, line[6:].split(":"))
                    if reason in CAPTURE_CODES[stage] and (reason not in KEYBOARD_CODES or ordinal in (7, 9)):
                        self.record("capture", self.captures, ordinal, [stage, reason], 9)
                continue
            if self.target == UI and line.startswith("RWKEY:"):
                if re.fullmatch(rf"RWKEY:[79]:[23]:(?:1[15]|3[5-9]|4[0-2]):{COORDINATE}(?:,{COORDINATE}){{15}}", line):
                    _, ordinal, stage, reason, values = line.split(":")
                    coords = list(map(int, values.split(",")))
                    if all(-4097 <= n <= 4096 for n in coords):
                        self.record("key", self.keyboards, int(ordinal), [int(stage), int(reason), *coords], 2)
                continue
            if self.target == UI and line.startswith("RWNODE:"):
                if data := keyboard_node(line):
                    self.record("node", self.nodes, data[0], data[1:], 2)
                continue
            if self.target == UI and line.startswith("RWBOARD:"):
                if data := keyboard_census(line):
                    self.record("board", self.boards, data[0], data[1:], 2)
                continue
            if self.target == UI and line.startswith("RWLANE:"):
                if data := lane_refusal(line):
                    self.record("lane", self.lanes, 6, data, 1)
                continue
            if self.target == UI and line.startswith("RWROW:"):
                if data := reveal_failure(line):
                    self.record("reveal", self.reveals, data[0], data[1:], 9)
                continue
            if self.target == UI and line.startswith("RWLOOK:"):
                if data := reveal_history(line):
                    self.record("look", self.looks, data[0], data[1:], 9)
                continue
            if self.target == UI and line.startswith("RWTIME:"):
                if re.fullmatch(r"RWTIME:[1-9](?::(?:0|[1-9][0-9]{0,6})){3}", line):
                    index, elapsed, reveal, capture = map(int, line[7:].split(":"))
                    if reveal + capture <= elapsed <= (BUILD_SECONDS + TEST_SECONDS) * 1000:
                        self.record("time", self.timings, index, [elapsed, reveal, capture], 9)
                continue
            if self.target == UI and re.fullmatch(rf"RWRECT:6:[12]:{COORDINATE}(?:,{COORDINATE}){{19}}", line):
                step, values = line.split("RWRECT:6:")[1].split(":")
                rects = [int(x) for x in values.split(",")]
                if all((-4096 if i % 4 < 2 else 0) <= n <= 4096 for i, n in enumerate(rects)):
                    self.rectangles[int(step)] = rects if int(step) not in self.rectangles else None
                continue
            if len(self.records) >= 48:
                continue
            if self.target == HOSTED:
                stage = line.rpartition("RWAPP:")[2]
                if stage in APP_STAGES and re.fullmatch(LOG_PREFIX + r"RWAPP:[a-z-]+", line):
                    self.records.append(stage)
            elif self.target == UI and re.fullmatch(r"RWUI:[1-4679]:[A-Za-z01?:-]+", line):
                index = int(line.partition("RWUI:")[2][0])
                if data := snapshot(line, index):
                    self.records.append([index, *data])
            if self.target != UI and len(self.records) >= 48:
                break


def evidence(target, source, text, index=0, **values):
    if target == UI and source in ("xcodebuild", "summary", "tests") and index and (data := snapshot(text, index)):
        values["snapshot"] = data
    if (
        target == HOSTED
        and source in ("summary", "tests", "console")
        and ("exception" in text or "Assertion fail" in text)
    ):
        values["incident"] = incident(text)
    if target == HOSTED and source == "console":
        stream = MarkerStream(target)
        stream.feed(text.encode() + b"\n")
        if stream.records:
            values["markers"] = stream.records
    row = dict(target=target, source=source, index=index, **values, **native_fields(text))
    print("Native evidence " + json.dumps(row, separators=(",", ":")), flush=True)
    return row


# Only known technical terms can cross the log boundary. A matching
# exception class alone never establishes an assertion or a throw site.
SYSTEM_NAMES = set(
    """
UIApplication UIApplicationMain UIApplicationInstantiateSingleton UIApplicationDelegate UIApplicationSceneManifest
UIScene UISceneDelegate UISceneSession UISceneConfiguration UISceneConnectionOptions UIWindow UIWindowScene
UIWindowSceneDelegate UIViewController UIView UIButton UIControl UIScrollView UILabel UITableView UITableViewCell
UICollectionView UICollectionViewLayout UICollectionViewCell UICollectionViewFlowLayout UITextField
UIHostingController UINavigationController UINavigationBar UINavigationItem UITabBarController UIStackView
UIGestureRecognizer UIKeyboardImpl UIResponder UITraitCollection UIFont UIStoryboard UINib NSLayoutConstraint
NSLayoutAnchor NSLayoutManager NSBundle NSException NSObject NSDictionary NSArray NSString NSUserDefaults NSThread
NSAssertionHandler NSNotificationCenter NSApplication NSRunLoop NSProcessInfo NSFileManager NSOperationQueue
XCTest XCTestCore XCTestCase XCTestSuite XCTestDriver XCTestObservationCenter XCTestConfiguration
XCTRunner XCTRunnerDaemonSession XCUIApplication XCUIElement XCTestManager SwiftUI UIKit UIKitCore Foundation
CoreFoundation AppKit GraphicsServices FrontBoardServices FBSScene FBSSceneSettings UIApplicationSceneSettings
UISceneLifecycle UIApp UIWindowSceneSessionRoleApplication Roomwork RoomworkApp RoomworkTests Workspace PhoneVault
""".split()
)
SYMBOLS = set(
    """
__exceptionPreprocess objc_exception_throw objc_exception_rethrow UIApplicationMain UIApplicationInstantiateSingleton
_UIApplicationMain _UIApplicationMainPreparations _UIApplicationMainWithInfo _UIApplicationLoadEnvironment
_UIApplicationInitialize _UIApplicationInitializeWithContext UIApplicationInitialize NSApplicationMain
UIApplicationDelegateClassName NSStringFromClass NSClassFromString dispatch_assert_queue
_dispatch_call_block_and_release _dispatch_client_callout _dispatch_main_queue_drain CFRunLoopRunSpecific
GSEventRunModal swift_task_checkIsolated main start RoomworkApp.main RoomworkApp.init RoomworkApp.body
SwiftUI.App.main SwiftUI.runApp RoomworkApp_main Roomwork_main XCTestMain XCTMain
""".split()
)
PARTS = set(
    """
a an and as at for from in is it of on or to with without by the not if can did will should has do
app application delegate main run start launch scene configuration manifest session connection sessions
connect connecting create creation new init initialize finish initialization shared singleton principal class
load loaded loadable nib storyboard named bundle method object function file line number description failure
handle handler raise format exception assertion invalid parameter check require ensure validate perform
window windows root controller child parent view views event events add remove insert update set get make
install transition content display layout size collection table index path cell item constraints anchor subview
navigation bar title tab stack data source visible register observer trait environment options role request
activation activate active state lifecycle foreground background notification system client
test tests runner host manager daemon suite case default begin end action send execute executable process
processes identifier interaction user interface device target context info key value build prepare setup
initial initializers before after block completion queue thread accessor return error reason result status
hidden first responder subclass conforms protocol launchable initializing
""".split()
)
WORDS = set(
    """
a about after all already also an and another any app application apps are as at attempt attempted back
be because been before being by called can cannot class could does each end expected failed failing first
for found from given had has have if in initialized instance instead into invalid is it launch loaded may
more must named needs never no not of on once one only or passed provided requires run satisfying second
set should single than that the there this to twice unable unexpected unknown until used using valid was
when while will with within without allowed available able support supported present missing parameter
main thread queue background foreground actor process running initialization initialize instantiated create
created creating delegate implement implements conform conforms protocol subclass principal object selector
method function call calling required key value nil null non empty true false nonnil argument type return
returned shared singleton initial root window windows view controller scene scenes configuration manifest
session sessions connection options lifecycle bundle executable identifier info plist storyboard nib load
find resource path file test tests runner host target linked framework library registered update updates
layout constraint constraints activate anchors hierarchy common ancestor index section items item number
data source cell collection table row navigation bar stack exception failure assertion condition unrecognized
sent message invalidation default access state operation active activation use enabled
disabled specified provide either both screen device interface invalidating
""".split()
)
TECHNICAL = set(
    """
app application apps class launch main thread queue actor process delegate protocol subclass selector nil
singleton instance initialized bundle storyboard nib window windows scene session configuration manifest
view controller parameter assertion layout constraint constraints test tests runner host method exception
""".split()
)
IMAGES = set((TOKENS["framework"] + " " + TOKENS["app"]).split()) | {
    "GraphicsServices",
    "FrontBoardServices",
    "libdispatch.dylib",
    "libswift_Concurrency.dylib",
    "XCTestSupport",
    "XCTestSwiftSupport",
    "XCTAutomationSupport",
    "AppKit",
    "CoreGraphics",
    "CoreAutoLayout",
    "AttributeGraph",
}
LOG_PREFIX = (
    r"^[ \t]*(?:(?:[0-9]{4}-[0-9]{2}-[0-9]{2}[ T])?[0-9:]{8}(?:\.[0-9]{1,9})?(?:[+-][0-9:]{4,5}|Z)?[ \t]+)?"
    r"(?:([A-Za-z0-9._-]{1,80}\[[0-9]{1,12})(?::[0-9a-fA-F]{1,16})?\][ \t]+)?"
    r"(?:\[[A-Za-z0-9._:-]{1,64}\][ \t]+){0,3}"
)
HEADER = re.compile(
    LOG_PREFIX + r"(?:\*{3} )?"
    r"(Assertion fail(?:ure|ed) in |Terminating app due to uncaught exception |uncaught exception |First throw call stack:)(.*)"
)
PREFIX = re.compile(LOG_PREFIX)
NUMERIC_PREFIX = re.compile(
    r"[ \t]*(?:(?:[0-9]{4}-[0-9]{2}-[0-9]{2}[ T])?[0-9]{2}:[0-9]{2}:[0-9]{2}"
    r"(?:\.[0-9]{1,9})?(?:[+-][0-9:]{4,5}|Z)?[ \t]+)?"
    r"(?:(?:RoomworkUITests-Runner|XCTRunner)\[[0-9]{1,12}(?::[0-9a-fA-F]{1,16})?\][ \t]+)?"
    r"(?:\[(?:UI|Default|General)\][ \t]+)?"
)
FRAME = re.compile(r"([0-9]{1,3})\s+([\w.+?-]{1,80})\s+(?:0x[0-9a-fA-F]{1,16}|\?{3}|<redacted>)(?:\s+(.+))?", re.ASCII)


def safe_symbol(value):
    value = re.sub(r" \+ [0-9]{1,10}$", "", value.strip())
    if value in SYMBOLS or value in SYSTEM_NAMES:
        return value
    if value in ("$s8Roomwork0A3AppV5$mainyyFZ", "Roomwork.RoomworkApp.$main()", "static Roomwork.RoomworkApp.$main()"):
        return "RoomworkApp.main"
    method = re.fullmatch(r"([+-])\[([A-Za-z]{2,48}) (_?[A-Za-z:]{1,112})\]", value)
    if method and method[2] in SYSTEM_NAMES and "::" not in value:
        pieces = re.findall("[A-Z]?[a-z]+|[A-Z]+(?=[A-Z]|:|$)", method[3])
        if "".join(pieces) == method[3].replace(":", "").lstrip("_") and all(p.lower() in PARTS for p in pieces):
            return value
        return method[2]
    return "filtered"


def reason_fields(value):
    if (
        not value
        or len(value) > 512
        or not value.isascii()
        or not value.isprintable()
        or any(mark in value for mark in ("::", "%", "\x60"))
    ):
        return {"reasonState": "filtered"}
    # Never tokenize inside a description, path, subexpression or quotation.
    # Keep only the preceding technical words if the value is dynamic.
    head = re.split(r"""[<>{}\[\]'"=\\/@]""", value, maxsplit=1)[0]
    if head != value:
        value = (head if head.endswith(" ") else head.rpartition(" ")[0]) + " MASK"
    out = []
    technical = False
    for word in value.split():
        stem = word.rstrip(".,:")
        if word in (stem, stem + ".", stem + ",", stem + ":") and (
            stem in SYSTEM_NAMES or stem in SYMBOLS or stem in WORDS or stem.istitle() and stem.lower() in WORDS
        ):
            technical |= stem in SYSTEM_NAMES or stem in SYMBOLS or stem.lower() in TECHNICAL
            out.append(word)
        elif not out or out[-1] != "[masked]":
            out.append("[masked]")
    reason = " ".join(out)
    if not technical or len(out) < 2 or len(reason) > 200:
        return {"reasonState": "filtered"}
    return {"reasonState": "masked" if "[masked]" in out else "retained", "reason": reason}


def first_throw(lines, proc):
    frames = []
    previous = -1
    gaps = False
    stop = "limit" if len(lines) == 256 else "end"
    for line in lines:
        prefix = PREFIX.match(line)
        if prefix[1] and prefix[1] != proc:
            stop = "process"
            break
        line = line[prefix.end() :].strip()
        if not line or line == "(" and previous == -1:
            continue
        if line == ")":
            stop = "closed"
            break
        if line.startswith("(0x") and previous == -1:
            return {"stack": "unsymbolicated", "stop": "addresses"}
        m = FRAME.fullmatch(line)
        if not m:
            stop = "boundary"
            break
        index = int(m[1])
        if index <= previous:
            stop = "order"
            break
        gaps |= index != previous + 1 or m[2] not in IMAGES
        previous = index
        if m[2] in IMAGES:
            frames.append([index, m[2], safe_symbol(m[3] or "") if len(m[3] or "") <= 384 else "filtered"])
    project = next((f for f in frames if f[1] in TOKENS["app"].split()), None)
    selected = frames[:16]
    if project and project not in selected:
        selected[-1] = project
    status = ("ordered" if frames else "filtered") if stop == "closed" else "partial"
    return {"stack": status, "frames": selected, "stop": stop, "gaps": gaps or len(frames) > 16}


def assertion_site(raw):
    symbol, _, location = raw.partition(", ")
    name, _, number = location.rsplit("/", 1)[-1].partition(":")
    stem, _, ext = name.partition(".")
    site = [safe_symbol(symbol)]
    number = number.strip().removesuffix(".")
    if (name in SWIFT_FILES or stem in SYSTEM_NAMES and ext in ("m", "mm", "swift", "h")) and re.fullmatch(
        "[1-9][0-9]{0,4}", number
    ):
        site.extend([name, int(number)])
    return site


def incident(text):
    lines = text[-65536:].split("\n")
    errors, sites, throws = [], [], []
    for i, line in enumerate(lines):
        m = HEADER.fullmatch(line.rstrip("\r"))
        if m:
            group = errors if "exception" in m[2] else sites if m[2].startswith("Assertion") else throws
            if len(group) < 32:
                group.append((i, m[1], m[3]))
    counts = [len(errors), len(sites), len(throws)]
    if not errors and not sites:
        return {
            "counts": counts,
            "state": "unavailable"
            if throws or text.lstrip().startswith("libc++abi: terminating due to uncaught exception")
            else "absent",
        }
    ambiguity = [label for label, n in zip(("errors", "sites", "throws"), counts, strict=True) if n > 1]
    event = {"counts": counts, "reasonState": "unavailable", "stack": "unavailable"}
    if errors:
        pos, proc, detail = errors[0]
        kind, sep, clause = detail.partition(", reason:")
        kind = kind.strip().strip("'\"")
        event["class"] = kind if kind in TOKENS["exception"].split() else "filtered"
        if sep:
            value = clause.strip(" ")
            event.update(
                reason_fields(value[1:-1] if len(value) > 1 and value[0] in "'\"" and value[-1] == value[0] else "")
            )
        if throws and throws[0][0] == pos + 1 and (not throws[0][1] or throws[0][1] == proc):
            event.update(first_throw(lines[pos + 2 : pos + 258], proc))
        elif throws:
            ambiguity.append("detached-throw")
        if sites and (sites[0][0] != pos - 1 or sites[0][1] != proc):
            ambiguity.append("detached-site")
    if sites:
        # This sample observation is independent of attribution to an exception.
        site = assertion_site(sites[0][2])
        if len(sites) == 32 or any(row[2] != sites[0][2] for row in sites[1:]):
            ambiguity.append("conflict")
        elif not ambiguity:
            event["site"] = site
        elif site != ["filtered"]:
            event["observedSite"] = site
    if ambiguity:
        event["ambiguity"] = ambiguity
    event["state"] = "ambiguous" if ambiguity else "single"
    return event


def case_index(label, target, expected, owner=None):
    key = label.removesuffix("()")
    for i, case in enumerate(expected, 1):
        cls, method = case.split("/")
        if owner and owner != cls:
            continue
        if key in (
            case,
            target + "/" + case,
            target + "." + case,
            cls + "." + method,
            target + "." + cls + "." + method,
            f"-[{cls} {method}]",
            f"-[{target}.{cls} {method}]",
        ) or (owner == cls and key == method):
            return i
    return 0


def terminal_evidence(target, data, expected):
    text = log_tail(data)[0].decode(errors="replace")
    evidence(target, "xcodebuild", text, incident=incident(text))
    ordinal = 0
    for line in text.split("\n")[-512:]:
        if ": error:" in line:
            field = re.split(r"\s*:\s+", line.partition(": error:")[2].strip(), maxsplit=1)[0]
        elif " : failed" in line:
            field = line.partition(" : failed")[0].strip()
        else:
            continue
        index = case_index(field, target, expected)
        if index:
            ordinal += 1
            evidence(target, "xcodebuild", line[:8192], index, ordinal=ordinal)
            if ordinal == 16:
                break


def observations(doc, kind, target, expected, selection):
    # Only walk bounded failure paths, even when the ownership check will reject a suite.
    def rows(value):
        return value[:128] if type(value) is list else []

    def short(value):
        return value[:8192] if type(value) is str else ""

    summary = kind == "summary"
    shapes = set()
    pending = [
        (n, 0, "none", 0, None, None) for n in reversed(rows(doc.get("testFailures" if summary else "testNodes")))
    ]
    count = 0
    for _ in range(512):
        if not pending or count == 16:
            break
        node, depth, suite, index, duration, owner = pending.pop()
        if type(node) is not dict or depth > 8:
            continue
        label = short(node.get("name"))
        role = node.get("nodeType")
        if role == "Test Suite":
            owner = None
            if label in ("All tests", "Selected tests", "System Failures"):
                suite = label
            elif label in (target, target + ".xctest"):
                suite = "target"
            elif label.removeprefix(target + ".") in {k.split("/")[0] for k in expected}:
                owner = label.removeprefix(target + ".")
                suite = "declared"
            else:
                suite = "other"
            if suite != "declared" and suite not in shapes:
                shapes.add(suite)
                print("Suite shape=" + suite, flush=True)
        if summary or role == "Test Case":
            ident = short(node.get("testIdentifierString") or node.get("testIdentifier") or node.get("nodeIdentifier"))
            index = case_index(ident or label, target, expected, owner)
            if not summary and label and case_index(label, target, expected, owner) != index:
                index = 0
            duration = node.get("durationInSeconds")
        nested = rows(node.get("children"))
        if (
            summary
            or role == "Failure Message"
            or (role == "Test Case" and node.get("result") == "Failed" and not nested)
        ):
            count += 1
            values = {"ordinal": count, "suite": suite}
            if type(duration) in (int, float) and 0 <= duration <= 300:
                values["seconds"] = round(duration, 1)
            text = short(node.get("failureText")) or label
            row = evidence(target, kind, text, index, **values)
            if target == UI and index:
                ident = expected[index - 1] + "()"
                paired = ident.startswith(
                    (
                        "PairingTests/testEmptyWorkActions",
                        "PairingTests/testOfflinePaired",
                        "PairingTests/testSlowOfflineLockedRecovery",
                        "PairingTests/testVisualDark",
                        "PairingTests/testVisualLight",
                        "PairingTests/testVisualLocked",
                    )
                )
                crash = "host-crash" in row["signals"] and not paired
                selection.append((0 if crash else 1, index, ident, paired))
            elif not selection:
                selection.append(None)
        if not summary and depth < 8:
            pending.extend(
                (n, depth + 1, suite, index, duration, owner) for n in reversed(nested[: 512 - len(pending)])
            )


def activity_steps(raw):
    if len(raw) > 262144:
        return []
    doc = json.loads(raw, object_pairs_hook=unique_fields, parse_constant=invalid_constant)
    pending = [doc]
    steps = []
    for _ in range(256):
        if not pending or len(steps) == 16:
            break
        node = pending.pop()
        if type(node) is list:
            pending.extend(reversed(node[:64]))
        elif type(node) is dict:
            title = node.get("title")
            if type(title) is str:
                for role, pattern in (
                    ("quiescence", r"quiescen|wait for .{0,80} to idle|wait for .{0,80} to settle"),
                    ("foreground", r"foreground"),
                    ("test-start", r"^start test\b"),
                    ("launch", r"^(?:launch|open)\b"),
                    ("wait", r"^wait|waitforexistence"),
                ):
                    if re.search(pattern, title[:256], re.I):
                        duration = node.get("durationInSeconds", node.get("duration"))
                        seconds = (
                            round(duration, 1) if type(duration) in (float, int) and 0 <= duration <= 300 else None
                        )
                        steps.append([role, seconds])
                        break
            pending.extend(
                node[k] for k in ("activities", "childActivities", "subactivities", "children", "testRuns") if k in node
            )
    return steps


def extra_read(bundle, target, choice, activities=False):
    # Protect the simulator transition, second target, reads and teardown.
    source = "activities" if activities else "details" if choice else "console"
    reserve = UI_FLOOR + SIMULATOR_CHECK_SECONDS + 15 if target == HOSTED else 15
    if capture_end is None or capture_end - time.monotonic() < reserve + 12:
        print(f"Optional {source}=budget", flush=True)
        return True
    try:
        tool = ("xcrun", "xcresulttool")
        if choice:
            index, ident = choice
            action = "activities" if activities else "test-details"
            help_text = capture(*tool, "help", "get", "test-results", action, timeout=2)[:8192]
            if not all(token in help_text for token in ("--test-id", "--path", action)):
                print(f"Optional {source}=unsupported", flush=True)
                return True
            args = ("test-results", action, "--test-id", ident)
        else:
            help_text = capture(*tool, "help", "get", "log", timeout=2)[:8192]
            if not all(token in help_text for token in ("--type", "console", "--path")):
                print("Optional console=unsupported", flush=True)
                return True
            index = 0
            args = ("log", "--type", "console")
        raw = capture(*tool, "get", *args, "--path", str(bundle), timeout=5)
        if activities:
            evidence(target, source, "", index, steps=activity_steps(raw))
        else:
            evidence(target, source, raw[-65536:].replace("\\n", "\n"), index)
        status = "read"
    except CommandTimeout as error:
        print(failure_outcome(error), flush=True)
        status = "timeout"
    except DiagnosticFailure as error:
        print(failure_outcome(error), flush=True)
        status = "tool"
    except subprocess.SubprocessError:
        status = "teardown"
    except (ValueError, OSError, OverflowError, RecursionError):
        status = "unavailable"
    print(f"Optional {source}={status}", flush=True)
    return status != "teardown"


def read_result(kind, bundle, phone, target, expected, selection=None, verified=None):
    try:
        raw = capture(
            "xcrun", "xcresulttool", "get", "test-results", kind, "--path", str(bundle), timeout=RESULT_SECONDS
        )
        doc = json.loads(raw, object_pairs_hook=unique_fields, parse_constant=invalid_constant)
        if selection is not None and type(doc) is dict:
            observations(doc, kind, target, expected, selection)
        if kind == "summary":
            summary_passed(doc, phone, len(expected), expected=expected, target=target, verified=verified)
        else:
            tree_passed(doc, phone, target, expected, verified=verified)
    except ResultError as error:
        return str(error)
    except CommandTimeout as error:
        print(failure_outcome(error), flush=True)
        return "timeout"
    except DiagnosticFailure as error:
        print(failure_outcome(error), flush=True)
        return "tool"
    except subprocess.SubprocessError:
        return "teardown"
    except (OSError, ValueError, OverflowError, RecursionError):
        return "decode"
    except (TypeError, KeyError, AttributeError, IndexError):
        return "shape"
    return "passed"


def invalid_constant(_):
    raise ValueError("Invalid JSON number")


def run_target(work, config, phone, target, expected, seconds):
    bundle = work / (target + ".xcresult")
    require(not bundle.exists() and not bundle.is_symlink(), "XCTest identity changed")
    command = [
        "/usr/bin/xcodebuild",
        "-xctestrun",
        str(config),
        "-destination",
        "platform=iOS Simulator,id=" + phone,
        "-parallel-testing-enabled",
        "NO",
        "-only-testing:" + target,
        "-resultBundlePath",
        str(bundle),
        "test-without-building",
    ]
    command_status = "passed"
    readable = True
    try:
        deadline = time.monotonic() + seconds
        if capture_end is not None:
            deadline = min(deadline, capture_end - (UI_RESERVE if target == UI else HOSTED_RESERVE))
        run_xcode(work, target, command, deadline, expected)
    except CommandTimeout as error:
        command_status = "timeout"
        readable = getattr(error, "reaped", False)
    except DiagnosticFailure as error:
        print(failure_outcome(error), flush=True)
        readable = error.operation == "xcodebuild" and valid_exit(error.status) and error.status > 0
        command_status = "exit" if readable else "unsafe"
        exit_code = error.status
    except (OSError, ValueError, subprocess.SubprocessError):
        command_status = "unavailable"
        readable = False
    print(f"Target {target} command={command_status} expected={len(expected)}", flush=True)
    if not bundle.is_dir() or bundle.is_symlink() or bundle.resolve() != bundle:
        print("Result bundle=absent-or-unsafe", flush=True)
        return ("no-bundle" if command_status == "passed" else command_status), False
    if not readable:
        return command_status, False
    first = command_status
    selection = []
    verified = {}
    for kind in ("summary", "tests"):
        status = read_result(kind, bundle, phone, target, expected, selection, verified)
        print(f"Result {kind}={status}", flush=True)
        if first == "passed":
            first = status
        if status == "teardown":
            return first, False
    safe = (
        verified.keys() == {"summary", "tests"}
        and verified["tests"] == set(verified["summary"])
        and (
            (command_status == "passed" and not verified["tests"])
            or (command_status == "exit" and exit_code == 65 and bool(verified["tests"]))
        )
    )
    if selection and first != "passed" and safe:
        choices = sorted(item for item in selection if item)
        if target == HOSTED:
            safe = extra_read(bundle, target, None)
        elif choices:
            best = choices[0]
            safe = extra_read(bundle, target, best[1:3])
            for paired in (True, False):
                case = next((item for item in choices if item[3] == paired), None)
                if safe and case:
                    safe = extra_read(bundle, target, case[1:3], activities=True)
    return first, safe


def validate_configuration(plist):
    reason = "XCTest configuration mismatch"
    if "TestConfigurations" in plist:
        configs = plist["TestConfigurations"]
        require(len(configs) == 1 and configs[0].get("IsEnabled", True) is True, reason)
        entries = configs[0]["TestTargets"]
    else:
        entries = [v for k, v in plist.items() if k != "__xctestrun_metadata__"]
    require(len(entries) == 2 and {item["BlueprintName"] for item in entries} == set(TARGETS), reason)
    products = "__TESTROOT__/Debug-iphonesimulator/"
    app_path = products + "Roomwork.app"
    for item in entries:
        name = item["BlueprintName"]
        ui = name == UI
        host = products + "RoomworkUITests-Runner.app" if ui else app_path
        host_id = "local.roomwork.RoomworkUITests.xctrunner" if ui else "local.roomwork.Roomwork"
        suffix = "/PlugIns/" + name + ".xctest"
        require(
            item["TestHostPath"] == host
            and item["TestBundlePath"] in ("__TESTHOST__" + suffix, host + suffix)
            and item.get("IsUITestBundle", False) is ui
            and (not ui or item["UITargetAppPath"] == app_path)
            and item.get("IsEnabled", True) is True
            and item.get("TestHostBundleIdentifier", host_id) == host_id
            and not item.get("SkipTestIdentifiers")
            and not item.get("OnlyTestIdentifiers"),
            reason,
        )
        runner = item.get("EnvironmentVariables", {})
        flag = "ROOMWORK_OFFLINE_TEST"
        if not ui:
            require(isinstance(runner, dict) and runner.get(flag) == "1", "Invalid hosted offline environment")
            continue
        app_env = item.get("UITargetAppEnvironmentVariables", {})
        require(
            all(isinstance(env, dict) and (flag not in env or env[flag] == "1") for env in (runner, app_env))
            and (flag in runner or flag in app_env),
            "Invalid UI offline environment",
        )
        # The pinned UI cases independently select the two offline fixtures via launch arguments.
        location = "both" if flag in runner and flag in app_env else "runner" if flag in runner else "app"
        print("UI offline flag=" + location, flush=True)


def configuration(work):
    products = work / "DerivedData/Build/Products"
    paths = list(products.glob("*.xctestrun"))
    require(len(paths) == 1, "XCTest configuration mismatch")
    path = paths[0]
    require(
        path.resolve() == path and path.is_file() and path.stat().st_nlink == 1 and path.stat().st_size <= LIMIT,
        "XCTest configuration mismatch",
    )
    raw = path.read_bytes()
    try:
        validate_configuration(plistlib.loads(raw))
    except (ValueError, TypeError, AttributeError, KeyError, IndexError, ExpatError, plistlib.InvalidFileException):
        raise DiagnosticFailure("XCTest configuration mismatch") from None
    return path, sha256(raw).digest()


def product_identity(work):
    host = work / "DerivedData/Build/Products/Debug-iphonesimulator/Roomwork.app"
    runner = host.parent / "RoomworkUITests-Runner.app"
    return configuration(work), host_inventory(host), host_inventory(runner)


def check_inputs(work):
    names = checkout_names()
    require(bound_inputs(names) and bound_inputs(names, work / "source"), "Build inputs changed")


def build(work):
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
        identity = product_identity(work)
    deadline = float((work / "deadline").read_text())
    remaining = int(deadline - time.monotonic())
    pending = work / "boot-pending"
    require(pending.read_text() == phone, "Simulator selection changed before boot confirmation")
    limit = min(270, remaining - BOOT_RESERVE)
    require(limit > 0, "Insufficient time to confirm simulator readiness before launch")
    print(f"Confirming iPhone readiness after Debug build limit={limit}s", flush=True)
    with stage("boot-confirm", limit):
        capture("xcrun", "simctl", "bootstatus", phone, "-b", timeout=limit)
    remaining = int(deadline - time.monotonic())
    print(f"iPhone boot confirmed. Build time remaining={max(0, remaining)}s", flush=True)

    check_inputs(work)
    print("Reviewed input digest verified after Debug build", flush=True)
    return phone, identity


def simulator_check(phone, end):
    # Charge all post-verdict identity checks before sizing this single probe.
    limit = min(SIMULATOR_CHECK_SECONDS, int(end - time.monotonic()) - UI_FLOOR)
    with stage("simulator-check", max(0, limit)):
        require(limit > 0, "Diagnostic deadline reached. Teardown time reserved.")
        raw = capture("xcrun", "simctl", "list", "devices", "-j", timeout=limit)
        try:
            groups = json.loads(raw, object_pairs_hook=unique_fields, parse_constant=invalid_constant)["devices"]
            require(isinstance(groups, dict), "Unexpected simulator")
            states = []
            for group in groups.values():
                require(isinstance(group, list), "Unexpected simulator")
                for device in group:
                    udid, state = device["udid"], device["state"]
                    require(isinstance(udid, str) and udid and isinstance(state, str) and state, "Unexpected simulator")
                    if udid == phone:
                        states.append(state)
            require(states == ["Booted"], "Unexpected simulator")
        except (KeyError, TypeError, ValueError, RecursionError, OverflowError):
            raise DiagnosticFailure("Unexpected simulator") from None
        require(end - time.monotonic() >= UI_FLOOR, "Diagnostic deadline reached. Teardown time reserved.")


def target_seconds(target, left):
    # 40s reads, 45s transition, 15s checks/reaping and the whole second floor.
    if target == HOSTED:
        return min(240, left - HOSTED_RESERVE)
    return left - UI_RESERVE


def validate(work, phone, identity, end):
    expected = required_tests()
    require(len(expected[UI]) == 9 and len(expected[HOSTED]) == 66, "XCTest identity changed")
    config = identity[0][0]
    first = "passed"
    started = set()
    try:
        for target in TARGETS:
            require(
                product_identity(work) == identity and (work / "destination").read_text() == phone,
                "XCTest identity changed",
            )
            seconds = target_seconds(target, int(end - time.monotonic()))
            require(seconds >= 120, "Diagnostic deadline reached. Teardown time reserved.")
            with stage(target + "-collection", seconds) as phase:
                started.add(target)
                status, safe = run_target(work, config, phone, target, expected[target], seconds)
                if status != "passed":
                    phase["status"] = "timeout" if status == "timeout" else "failed"
                if first == "passed" and status != "passed":
                    first = status
                    print(f"First failure target={target} reason={first}", flush=True)
                print(f"Verdict {target}={status}", flush=True)
            check_inputs(work)
            require(
                reviewed_slot() and (work / "destination").read_text() == phone and product_identity(work) == identity,
                "XCTest identity changed",
            )
            if target == HOSTED:
                require(safe, "Unsafe test continuation")
                simulator_check(phone, end)
            elif not safe:
                print("Final target safety=unconfirmed", flush=True)
                require(status != "passed", "Unsafe test continuation")
    finally:
        for target in TARGETS:
            if target not in started:
                print(f"Verdict {target}=not-run", flush=True)
    require(first == "passed", "XCTest validation failed")
    print("Verified offline XCTest UI=9 hosted=66", flush=True)


def cleanup(work):
    destination = work / "destination"
    require(
        not destination.is_symlink()
        and (destination.is_file() or (not destination.exists() and not (work / "boot-pending").exists())),
        "Invalid simulator selection",
    )
    if destination.is_file():
        require(
            destination.resolve() == destination
            and destination.stat().st_nlink == 1
            and destination.stat().st_size == 36,
            "Invalid simulator selection",
        )
        phone = destination.read_text()
        require(re.fullmatch(r"[A-Fa-f0-9-]{36}", phone), "Invalid simulator selection")
        pending = work / "boot-pending"
        require(
            not pending.is_symlink()
            and (
                not pending.exists()
                or (pending.is_file() and pending.stat().st_size == 36 and pending.read_text() == phone)
            ),
            "Invalid simulator selection",
        )
        start = time.monotonic()
        try:
            capture("xcrun", "simctl", "shutdown", phone, timeout=15)
            request = "succeeded"
        except CommandTimeout:
            request = "timeout"
        except SystemExit:
            request = "failed"
        except (OSError, ValueError, OverflowError, subprocess.SubprocessError):
            request = "unavailable"
        probe = time.monotonic()
        print(f"Shutdown request={request} limit=15s elapsed={probe - start:.1f}s", flush=True)
        try:
            inventory = json.loads(
                capture("xcrun", "simctl", "list", "devices", "-j", timeout=10), object_pairs_hook=unique_fields
            )
            states = [p["state"] for group in inventory["devices"].values() for p in group if p["udid"] == phone]
            state = "confirmed" if states == ["Shutdown"] else "unconfirmed"
        except CommandTimeout:
            state = "timeout"
        except SystemExit:
            state = "failed"
        except (
            OSError,
            KeyError,
            AttributeError,
            ValueError,
            OverflowError,
            subprocess.SubprocessError,
            TypeError,
            RecursionError,
        ):
            state = "unavailable"
        print(f"Shutdown verification={state} limit=10s elapsed={time.monotonic() - probe:.1f}s", flush=True)
        require(state == "confirmed", "Simulator shutdown failed. Termination unconfirmed.")


DARK_TEST = "testVisualDarkAudiencesAndLandscapeTyping"
LIGHT_TEST = "testVisualLightTabsAndWorkTargets"
SCREENS = {
    "work-light": LIGHT_TEST,
    "work-wide": LIGHT_TEST,
    "shared-light": LIGHT_TEST,
    "private-light": LIGHT_TEST,
    "shared-dark": DARK_TEST,
    "private-dark": DARK_TEST,
    "typing-wide": DARK_TEST,
    "locked-large": "testVisualLockedAtLargeType",
    "address-large": "testVisualPairingErrorWithKeyboardAndCorrection",
}


FRAME_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_~+=/-]{1,255}")
FRAME_REASONS = frozenset(
    {
        "frame-action",
        "frame-activities",
        "frame-alias",
        "frame-attachments",
        "frame-case",
        "frame-chunk",
        "frame-color",
        "frame-copy",
        "frame-count",
        "frame-crc",
        "frame-deadline",
        "frame-deflate",
        "frame-destination",
        "frame-device",
        "frame-end",
        "frame-existing",
        "frame-export",
        "frame-extent",
        "frame-extra",
        "frame-filter",
        "frame-format",
        "frame-header",
        "frame-iccp",
        "frame-id",
        "frame-idot",
        "frame-incomplete",
        "frame-invocation",
        "frame-metadata",
        "frame-missing",
        "frame-name",
        "frame-order",
        "frame-orphan",
        "frame-owner",
        "frame-path",
        "frame-pixels",
        "frame-plan",
        "frame-provenance",
        "frame-reference",
        "frame-reserved",
        "frame-result",
        "frame-run",
        "frame-scope",
        "frame-selection",
        "frame-size",
        "frame-suite",
        "frame-summary",
        "frame-target",
        "frame-tree",
        "frame-type",
        "frame-read",
        "frame-timeout",
        "frame-tool",
    }
)


def frame_reason(error, fallback):
    if type(error) is ResultError and len(error.args) == 1:
        code = error.args[0]
        if type(code) is str and code in FRAME_REASONS:
            return code
    return fallback


def objects(doc, references, names=None):
    # Walk each edge once. A claim can compete even when its enclosing array
    # or activity is malformed and therefore cannot confer ownership.
    pending = [(doc, 0, "", False)]
    count = 0
    while pending:
        node, depth, edge, in_name = pending.pop()
        if in_name and isinstance(node, str) and node in SCREENS:
            check(names is not None, "frame-orphan")
            names[node] += 1
        if not isinstance(node, (dict, list)):
            continue
        count += len(node)
        check(depth <= 64 and count <= 100_000, "frame-size")
        if isinstance(node, list):
            pending.extend((child, depth + 1, "", in_name) for child in node)
            continue
        if kind(node) == "Reference" and edge != "payloadRef":
            ref = reference_id(node)
            check(ref is not None, "frame-reference")
            references.add(ref)
        for key, child in node.items():
            if key.endswith("Ref") and key != "payloadRef":
                ref = reference_id(child)
                check(ref is not None, "frame-reference")
                references.add(ref)
            # Keep malformed nested name claims, without interpreting a type
            # descriptor, UTI or reference identifier as an attachment label.
            nested = in_name and key not in ("id", "_type", "uniformTypeIdentifier") and not key.endswith("Ref")
            pending.append((child, depth + 1, key, key == "name" or nested))
        yield node


def kind(node):
    info = node.get("_type") if isinstance(node, dict) else None
    name = info.get("_name") if isinstance(info, dict) else None
    return name if isinstance(name, str) else None


def array_rows(wrapper):
    if not isinstance(wrapper, dict) or wrapper.keys() - {"_type", "_values"}:
        return None
    if "_type" in wrapper and wrapper["_type"] != {"_name": "Array"}:
        return None
    rows = wrapper.get("_values", [] if "_type" in wrapper else None)
    return rows if isinstance(rows, list) else None


def single(node, field, expected):
    rows = array_rows(node.get(field))
    check(rows is not None and len(rows) == 1 and kind(rows[0]) == expected, "frame-scope")
    return rows[0]


def frame_action(root, phone, references):
    check(kind(root) == "ActionsInvocationRecord", "frame-invocation")
    action = single(root, "actions", "ActionRecord")
    result = action["actionResult"]
    destination = action["runDestination"]
    device = destination["targetDeviceRecord"]
    check(
        action["schemeCommandName"]["_value"] == "Test"
        and kind(result) == "ActionResult"
        and kind(destination) == "ActionRunDestinationRecord"
        and kind(device) == "ActionDeviceRecord"
        and device["identifier"]["_value"] == phone,
        "frame-action",
    )
    for node in objects(root, references):
        check(
            kind(node) != "ActionTestAttachment" and "payloadRef" not in node and "attachments" not in node,
            "frame-orphan",
        )
        if kind(node) == "ActionRecord" or "runDestination" in node:
            check(node is action, "frame-action")
        if kind(node) == "ActionRunDestinationRecord" or "targetDeviceRecord" in node:
            check(node is destination, "frame-destination")
        if "testsRef" in node:
            check(node is result, "frame-plan")
    ref = result["testsRef"]["id"]["_value"]
    check(FRAME_ID.fullmatch(ref), "frame-plan")
    return ref


def frame_method(node):
    field = node.get("identifier")
    value = field.get("_value") if isinstance(field, dict) else None
    if not isinstance(value, str):
        return None, False
    # A malformed bare method still competes with the correctly qualified claim.
    method = value.rsplit("/", 1)[-1].removesuffix("()")
    valid = value in ("PairingTests/" + method, "PairingTests/" + method + "()")
    if "name" in node:
        label = node["name"]
        valid &= isinstance(label, dict) and label.get("_value") in (method, method + "()")
    return method, valid


def reference_id(ref):
    key = ref.get("id") if isinstance(ref, dict) else None
    value = key.get("_value") if isinstance(key, dict) else None
    # A container in a scalar slot could hide multiple competing IDs.
    check(
        not isinstance(ref, list) and not isinstance(key, list) and not isinstance(value, (dict, list)),
        "frame-reference",
    )
    return value if isinstance(value, str) and FRAME_ID.fullmatch(value) else None


def typed_field(node, expected):
    return isinstance(node, dict) and ("_type" not in node or kind(node) == expected)


def frame_claims(plan, identified, references):
    check(kind(plan) == "ActionTestPlanRunSummaries", "frame-plan")
    run = single(plan, "summaries", "ActionTestPlanRunSummary")
    target = single(run, "testableSummaries", "ActionTestableSummary")
    check(target["targetName"]["_value"] == UI, "frame-target")
    if "name" in target:
        check(target["name"]["_value"] in (UI, UI + ".xctest"), "frame-target")
    # Only metadata reached through this testable's suite edges can own a summary.
    nodes = list(objects(plan, references))
    scoped = set()
    pending = [array_rows(target.get("tests"))]
    while pending:
        rows = pending.pop()
        check(type(rows) is list and len(rows) <= 128, "frame-suite")
        for row in rows:
            if kind(row) == "ActionTestSummaryGroup":
                pending.append(array_rows(row.get("subtests")))
            else:
                check(kind(row) == "ActionTestMetadata", "frame-case")
                scoped.add(id(row))
    counts = Counter()
    claims = defaultdict(list)
    issues = set()
    for node in nodes:
        if kind(node) == "ActionTestPlanRunSummary" or "testableSummaries" in node:
            check(node is run, "frame-run")
        if kind(node) == "ActionTestableSummary" or "targetName" in node:
            check(node is target, "frame-target")
        check(
            kind(node) != "ActionTestAttachment" and "payloadRef" not in node and "attachments" not in node,
            "frame-orphan",
        )
        if kind(node) != "ActionTestMetadata" and "summaryRef" not in node:
            continue
        check(id(node) in scoped and len(scoped) <= 18, "frame-orphan")
        method, valid = frame_method(node)
        counts[method] += 1
        ref = reference_id(node.get("summaryRef"))
        if ref:
            claims[ref].append(method if valid else None)
        if not ref:
            issues.add("frame-reference")
        if not valid or method not in identified or counts[method] != 1:
            issues.add("frame-owner")
    check(len(claims) <= 9, "frame-count")
    owners = {}
    for ref, methods in claims.items():
        method = methods[0]
        unique = len(methods) == 1 and counts[method] == 1 and method in identified
        owners[ref] = method if unique else None
        if not unique:
            issues.add("frame-owner")
    return owners, issues


def scoped_attachments(summary, issues):
    # Only direct members reached through intact activity edges may export.
    # Keep walking other branches when a sibling is malformed.
    def rows(parent, field, reason):
        if field not in parent:
            return []
        items = array_rows(parent[field])
        if items is None:
            issues.add(reason)
            return []
        return items

    pending = list(rows(summary, "activitySummaries", "frame-activities"))
    activities = set()
    scoped = set()
    while pending:
        row = pending.pop()
        if kind(row) != "ActionTestActivitySummary":
            issues.add("frame-activities")
            continue
        activities.add(id(row))
        pending.extend(rows(row, "subactivities", "frame-activities"))
        for item in rows(row, "attachments", "frame-attachments"):
            if kind(item) != "ActionTestAttachment":
                issues.add("frame-attachments")
            else:
                scoped.add(id(item))
    return activities, scoped


def unrelated_refusal(name):
    # A label never becomes a path. Reserve whole frame tokens in either
    # order, plus compact spellings and one-character truncations at a join.
    # The answer is the first rule that the name breaks, or None. It is all that a report may say about the name.
    if not name:
        return "empty"
    if any(ord(c) < 32 or 127 <= ord(c) < 160 for c in name):
        return "control"
    if not name.isascii():
        return "non-ascii"
    if not re.fullmatch(r"[A-Za-z0-9 ._()-]+", name):
        return "punctuation"
    if len(name) > 256:
        return "length"
    if not name[0].isalnum() or name.endswith((" ", ".")):
        return "edge"
    if ".." in name:
        return "dots"
    parts = re.findall("[a-z0-9]+", name.lower())
    compact = "".join(parts)
    found = set()
    for key in SCREENS:
        stem, variant = key.split("-")
        if stem in parts or variant in parts:
            found.add("token")
        if stem + variant in compact or variant + stem in compact:
            found.add("compact")
        if abs(len(compact) - len(stem + variant)) <= 1 and (compact.startswith(stem) or compact.endswith(variant)):
            found.add("near")
    return next((rule for rule in ("token", "compact", "near") if rule in found), None)


TYPE_WORDS = {
    "image": {"public.image", "public.png", "public.jpeg", "public.heic", "public.heif", "public.tiff"},
    "text": {"public.text", "public.plain-text", "public.utf8-plain-text", "public.json", "public.log", "public.xml"},
    "movie": {"public.movie", "public.mpeg-4", "com.apple.quicktime-movie"},
    "data": {"public.data", "public.item", "public.content", "public.archive", "public.zip-archive"},
}


def attachment_type(value):
    # A closed word for a uniform type identifier, never the identifier. "malformed" is a refusal of its own.
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", value):
        return "malformed"
    for word, names in TYPE_WORDS.items():
        if value in names:
            return word
    return "apple" if value.startswith("com.apple.") else "other"


GROUPS = 16  # refused groups that a report names


def unrelated_report(rejected):
    rows = [
        f"Synthetic unrelated rule={rule} type={sort} owner={owner} count={min(count, 999)}"
        for (rule, sort, owner), count in sorted(rejected.items())
    ]
    more = min(len(rows) - GROUPS, 999)
    return rows[:GROUPS] + ([f"Synthetic unrelated omitted={more}"] if more > 0 else [])


def frame_selection(owners, get, plan_id, references=()):
    # Resolve conflicts only after inventorying every readable summary.
    reserved = {plan_id, *owners, *references}
    names = Counter()
    payloads = Counter()
    unrelated = Counter()
    rejected = Counter()
    methods = sorted(x.partition("/")[2] for x in required_tests()[UI])
    candidates = []
    issues = set()
    refused = {}
    for ref, owner in owners.items():
        summary = get("--id", ref)
        check(kind(summary) == "ActionTestSummary", "frame-summary")
        if owner is None or frame_method(summary) != (owner, True):
            issues.add("frame-summary")
            owner = None
        nodes = list(objects(summary, reserved, names))
        activities, scoped = scoped_attachments(summary, issues)
        for node in nodes:
            check(node is summary or kind(node) != "ActionTestSummary", "frame-summary")
            if "activitySummaries" in node and node is not summary:
                issues.add("frame-orphan")
            if id(node) not in activities and (
                "attachments" in node or "subactivities" in node or kind(node) == "ActionTestActivitySummary"
            ):
                issues.add("frame-orphan")
            if "payloadRef" not in node and kind(node) != "ActionTestAttachment":
                continue
            if id(node) not in scoped:
                issues.add("frame-orphan")
            payload = reference_id(node.get("payloadRef"))
            if payload:
                payloads[payload] += 1
            field = node.get("name")
            name = field.get("_value") if isinstance(field, dict) else None
            reference = node.get("payloadRef")
            if (
                not payload
                or kind(node) != "ActionTestAttachment"
                or not isinstance(name, str)
                or not typed_field(field, "String")
                or not typed_field(node.get("uniformTypeIdentifier"), "String")
                or not typed_field(reference, "Reference")
                or not typed_field(reference.get("id"), "String")
            ):
                issues.add("frame-attachments")
                if isinstance(name, str) and name in SCREENS:
                    refused[name] = "frame-attachments"
            elif name in SCREENS:
                candidates.append((name, payload, owner if id(node) in scoped else None, node))
            else:
                # A bad name does not hide a bad type. Neither one can prove that its payload is an unrelated one.
                rule = unrelated_refusal(name)
                sort = attachment_type(node["uniformTypeIdentifier"].get("_value"))
                proven = owner if id(node) in scoped else None
                if rule:
                    issues.add("frame-name")
                if sort == "malformed":
                    issues.add("frame-attachments")
                if rule or sort == "malformed":
                    rejected[rule or "none", sort, methods.index(proven) + 1 if proven in methods else 0] += 1
                elif proven:
                    unrelated[payload] += 1
    # The store may keep equal system attachments once. That is harmless only when every claim to the payload is a
    # proven unrelated attachment. One named, malformed or unscoped claim, or any other use of the id, is a conflict.
    taken = payloads.keys() & reserved
    aliases = taken | {key for key, count in payloads.items() if count > 1 and unrelated[key] != count}
    if taken:
        issues.add("frame-reserved")
    if aliases or any(count > 1 for count in names.values()):
        issues.add("frame-alias")
    chosen = {}
    for name, payload, owner, item in candidates:
        if names[name] != 1 or payload in aliases:
            refused[name] = "frame-alias"
            continue
        try:
            chosen.update(frame_ids([item], owner))
        except (KeyError, TypeError, ResultError) as error:
            refused[name] = frame_reason(error, "frame-type")
    return chosen, issues, refused, rejected


def frame_ids(items, method):
    selected = {}
    for item in items:
        name = item.get("name", {}).get("_value")
        # System activities also contain automatic screenshots. Never select those.
        if name not in SCREENS:
            continue
        check(SCREENS[name] == method and name not in selected, "frame-name")
        check(item["uniformTypeIdentifier"]["_value"] == "public.png", "frame-type")
        payload = item["payloadRef"]["id"]["_value"]
        check(FRAME_ID.fullmatch(payload), "frame-id")
        selected[name] = payload
    return selected


# Chunks that are refused by kind. The report says which group, never the bytes of the tag or its body.
CHUNK_REASONS = {
    b"iDOT": "frame-idot",
    b"iCCP": "frame-iccp",
    **dict.fromkeys((b"PLTE", b"tRNS", b"sBIT", b"bKGD", b"hIST", b"sPLT", b"mDCV", b"cLLI"), "frame-color"),
    **dict.fromkeys((b"tEXt", b"zTXt", b"iTXt", b"eXIf", b"tIME"), "frame-metadata"),
}


def frame_bytes(path, remaining):
    check(
        path.name in {name + ".png" for name in SCREENS}
        and path.is_absolute()
        and not path.is_symlink()
        and path.parent.resolve() == path.parent,
        "frame-path",
    )
    info = path.lstat()
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and 45 <= info.st_size <= remaining, "frame-size")
    data = path.read_bytes()
    check(
        len(data) == info.st_size
        and data.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
        and data.endswith(b"\x00\x00\x00\x00IEND\xaeB\x60\x82"),
        "frame-format",
    )
    width, height = (int.from_bytes(data[i : i + 4], "big") for i in (16, 20))
    expected = (2622, 1206) if path.stem.endswith("-wide") else (1206, 2622)
    check((width, height) == expected, "frame-extent")
    # Only fixed, public color/scale descriptors. Profiles, free text, iDOT,
    # orientation, animations and unknown ImageIO metadata are not evidence.
    descriptors = {
        b"sRGB": {bytes([intent]) for intent in range(4)},
        b"gAMA": {(45455).to_bytes(4, "big")},
        b"cHRM": {b"".join(x.to_bytes(4, "big") for x in (31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000))},
        b"pHYs": {ppm.to_bytes(4, "big") * 2 + b"\x01" for ppm in (2835, 3780)},
        b"cICP": {b"\x01\x0d\x00\x01"},
    }
    offset = 8
    seen = set()
    compressed = bytearray()
    while offset < len(data):
        size = int.from_bytes(data[offset : offset + 4], "big")
        kind = data[offset + 4 : offset + 8]
        end = offset + 12 + size
        check(
            end <= len(data) and zlib.crc32(data[offset + 4 : end - 4]) == int.from_bytes(data[end - 4 : end], "big"),
            "frame-crc",
        )
        body = data[offset + 8 : end - 4]
        if kind == b"IHDR":
            check(offset == 8 and body[8:] in (b"\x08\x02\0\0\0", b"\x08\x06\0\0\0"), "frame-header")
        elif kind == b"IDAT":
            compressed.extend(body)
        elif kind == b"IEND":
            check(end == len(data) and not body, "frame-end")
        else:
            check(kind in descriptors, CHUNK_REASONS.get(kind, "frame-chunk"))
            check(kind not in seen and b"IDAT" not in seen, "frame-order")
            check(body in descriptors[kind], "frame-color")
        seen.add(kind)
        offset = end
    stride = 1 + width * (3 if data[25] == 2 else 4)
    decoder = zlib.decompressobj()
    try:
        pixels = decoder.decompress(compressed, stride * height + 1)
    except zlib.error:
        raise ResultError("frame-deflate") from None
    check(decoder.eof and not decoder.unused_data and len(pixels) == stride * height, "frame-pixels")
    check(all(value <= 4 for value in pixels[::stride]), "frame-filter")
    return data


def frame_time():
    check(capture_end is None or time.monotonic() < capture_end, "frame-deadline")


def screens(work):
    frame_time()
    bundle = work / (UI + ".xcresult")
    check(bundle.resolve() == bundle and bundle.is_dir(), "frame-result")
    raw = work / "selected"
    raw.mkdir()

    def get(*args):
        command = args if args and args[0] == "test-results" else ("object", "--legacy", "--format", "json", *args)
        frame_time()
        try:
            data = capture("xcrun", "xcresulttool", "get", *command, "--path", str(bundle), timeout=5)
        except BudgetExhausted:
            raise ResultError("frame-deadline") from None
        except (CommandTimeout, subprocess.TimeoutExpired):
            raise ResultError("frame-timeout") from None
        except (DiagnosticFailure, OSError, subprocess.SubprocessError):
            raise ResultError("frame-tool") from None
        frame_time()
        return json.loads(data, object_pairs_hook=unique_fields, parse_constant=invalid_constant)

    # This phase runs even after validation failed. Re-establish identity from the
    # same bundle without requiring a passing test verdict or trusting display names.
    errors = (KeyError, TypeError, AttributeError, ValueError, DiagnosticFailure, OSError)
    phase = "frame-destination"
    try:
        # Both records are written before boot confirmation and retained through shutdown.
        path = work / "destination"
        pending = work / "boot-pending"
        for record in (path, pending):
            check(
                record.resolve() == record
                and record.is_file()
                and record.stat().st_nlink == 1
                and record.stat().st_size == 36,
                "frame-destination",
            )
        phone = path.read_text()
        check(pending.read_text() == phone, "frame-destination")
        check(re.fullmatch(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", phone), "frame-destination")
        phase = "frame-device"
        devices = get("test-results", "summary")["devicesAndConfigurations"]
        check(type(devices) is list and len(devices) == 1 and devices[0]["device"]["deviceId"] == phone, "frame-device")
        phase = "frame-tree"
        tree = get("test-results", "tests")
        check(tree["devices"], "frame-device")
        expected = required_tests()[UI]
        found, _, _, _, unsupported, bundles, empty, _ = tree_evidence(tree, phone, UI, expected)
        check(bundles and not empty and not unsupported, "frame-tree")
        phase = "frame-action"
        references = set()
        plan_id = frame_action(get(), phone, references)
        phase = "frame-plan"
        owners, issues = frame_claims(get("--id", plan_id), {key.split("/")[1] for key in found}, references)
        check(plan_id not in owners, "frame-plan")
        phase = "frame-summary"
        chosen, invalid, refused, rejected = frame_selection(owners, get, plan_id, references)
        issues.update(invalid)
    except (*errors, IndexError, RecursionError, OverflowError) as error:
        reason = "frame-timeout" if isinstance(error, CommandTimeout) else frame_reason(error, phase)
        print(f"Synthetic selector reason={reason}", flush=True)
        if reason == "frame-deadline":
            raise
        raise ResultError("frame-provenance") from None
    for issue in sorted(issues):
        print(f"Synthetic selector reason={issue}", flush=True)
    for row in unrelated_report(rejected):
        print(row, flush=True)
    remaining = 20 * 1024 * 1024
    images = {}
    attempted = set()
    for name, ref in chosen.items():
        path = raw / (name + ".png")
        check(not path.exists() and not path.is_symlink(), "frame-existing")
        attempted.add(path.name)
        phase = "frame-export"
        frame_time()
        try:
            capture(
                "xcrun",
                "xcresulttool",
                "export",
                "object",
                "--legacy",
                "--path",
                str(bundle),
                "--id",
                ref,
                "--type",
                "file",
                "--output-path",
                str(path),
                timeout=5,
            )
            frame_time()
            phase = "frame-read"
            images[path.name] = frame_bytes(path, remaining)
        except BudgetExhausted:
            raise ResultError("frame-deadline") from None
        except errors as error:
            frame_time()
            refused[name] = "frame-timeout" if isinstance(error, CommandTimeout) else frame_reason(error, phase)
            continue
        frame_time()
        remaining -= len(images[path.name])
    for ordinal, name in enumerate(SCREENS, 1):
        if name + ".png" not in images:
            reason = refused.get(name, "frame-missing")
            print(f"Synthetic rejected ordinal={ordinal} reason={reason}", flush=True)
    frame_time()
    if not images:
        print(f"Synthetic validated=0 missing={len(SCREENS)}", flush=True)
    check({p.name for p in raw.iterdir()} <= attempted, "frame-extra")
    check(images, "frame-selection")
    stage = work / "screens"
    frame_time()
    stage.mkdir()
    for filename, data in images.items():
        frame_time()
        try:
            with (stage / filename).open("xb") as f:
                frame_time()
                f.write(data)
            frame_time()
            check(frame_bytes(stage / filename, len(data)) == data, "frame-copy")
            frame_time()
        except errors as error:
            ordinal = tuple(SCREENS).index(Path(filename).stem) + 1
            reason = frame_reason(error, "frame-copy")
            print(f"Synthetic readback ordinal={ordinal} reason={reason}", flush=True)
            raise
    check({p.name for p in stage.iterdir()} == images.keys(), "frame-extra")
    frame_time()
    # The checked frames stay on this runner. Only counts and reason codes are reported.
    print(f"Synthetic validated={len(images)} missing={len(SCREENS) - len(images)}", flush=True)
    check(not issues and not refused and len(images) == len(SCREENS), "frame-incomplete")


def main(phase, work):
    global capture_end
    require(reviewed_slot(), "Outside the reviewed public push, runner or attempt")

    require(
        Path.cwd() == ROOT
        and Path(os.environ["GITHUB_WORKSPACE"]).resolve() == ROOT.parents[1]
        and work.resolve() == work
        and work == Path(os.environ["RUNNER_TEMP"]).resolve() / "roomwork"
        and not work.is_relative_to(ROOT.parents[1]),
        "Invalid execution directory",
    )
    if phase == "screens":
        capture_end = time.monotonic() + 48
        try:
            check_inputs(work)
            screens(work)
        finally:
            capture_end = None
        return
    if phase == "cleanup":
        with stage("shutdown"):
            cleanup(work)
        return

    require(phase == "validate", "Expected native validation")
    print("External crash reports=not-assessed", flush=True)
    capture_end = time.monotonic() + BUILD_SECONDS
    try:
        with stage("prepare"):
            prepare(work)
        with stage("build-and-boot"):
            phone, identity = build(work)
            require(time.monotonic() <= capture_end, "Build deadline exceeded")
        capture_end += TEST_SECONDS
        with stage("native-tests"):
            validate(work, phone, identity, capture_end)
            require(time.monotonic() <= capture_end, "Diagnostic deadline reached. Teardown time reserved.")
    finally:
        capture_end = None


def valid_exit(code):
    return type(code) is int and -127 <= code <= 255 and code != 0


def failure_outcome(error):
    fallback = "Diagnostic command failed. See fixed phase outcomes."
    if reason := frame_reason(error, None):
        return f"Diagnostic failure reason={reason}"
    if type(error) not in (DiagnosticFailure, HostedAddition, CommandTimeout, BudgetExhausted):
        return fallback
    fields = vars(error)
    op, code, tags, limit = (fields.get(key) for key in ("operation", "status", "categories", "limit"))
    if op is None:
        reason = FAILURE_REASONS.get(error.code) if type(error.code) is str else None
        return f"Diagnostic failure reason={reason}" if reason else fallback
    if type(op) is not str or op not in OPERATIONS:
        return fallback
    if type(error) is CommandTimeout:
        if type(limit) is int and 1 <= limit <= BUILD_SECONDS + TEST_SECONDS:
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
