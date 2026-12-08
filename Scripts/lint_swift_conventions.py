#!/usr/bin/env python3
"""Checks the Swift conventions of the app and test targets.

Usage: Scripts/lint_swift_conventions.py [--fix] [--root DIR] [PATH ...]

Without PATH arguments every tracked Swift file in the app and test targets is
checked. --fix rewrites file headers and import blocks; other findings need a
manual change. Exit status is 1 when any finding remains.
"""

import argparse
import functools
import os
import re
import subprocess
import sys

TARGET_DIRECTORIES = ("OpenSuperMLX", "OpenSuperMLXTests", "OpenSuperMLXUnitTests", "OpenSuperMLXUITests")
TEST_DIRECTORIES = ("OpenSuperMLXTests", "OpenSuperMLXUnitTests")
APP_DIRECTORY = "OpenSuperMLX"
# Command-line output is the product of these files, so stdout writes are allowed there.
STDOUT_ALLOWED = ("OpenSuperMLX/CLI/", "OpenSuperMLX/CLITranscribe.swift")
LOGGER_SUBSYSTEM = "OpenSuperMLX"
MARK_REQUIRED_ABOVE_LINES = 80

# Files that predate the MARK rule. Remove an entry once the file gains a MARK.
MARK_BASELINE = {
    "OpenSuperMLX/AACRecordingWriter.swift",
    "OpenSuperMLX/CLITranscribe.swift",
    "OpenSuperMLX/EngineInitTransaction.swift",
    "OpenSuperMLX/FileDropHandler.swift",
    "OpenSuperMLX/Indicator/ErrorToastManager.swift",
    "OpenSuperMLX/Indicator/IndicatorWindowManager.swift",
    "OpenSuperMLX/Indicator/RecordingRecoveryPanel.swift",
    "OpenSuperMLX/Models/Recording.swift",
    "OpenSuperMLX/Onboarding/OnboardingView.swift",
    "OpenSuperMLX/OpenSuperMLXApp.swift",
    "OpenSuperMLX/Services/TranscriptMCPHTTPServer.swift",
    "OpenSuperMLX/TranscriptionQueue.swift",
    "OpenSuperMLX/Utils/AutocorrectWrapper.swift",
    "OpenSuperMLX/Utils/FocusUtils.swift",
    "OpenSuperMLX/Utils/KeyboardLayoutProvider.swift",
    "OpenSuperMLXTests/AACRecordingWriterTests.swift",
    "OpenSuperMLXTests/AudioRecorderTests.swift",
    "OpenSuperMLXTests/MicDeviceBindingProbeTests.swift",
    "OpenSuperMLXTests/MicrophoneCaptureBufferTests.swift",
    "OpenSuperMLXTests/MicrophoneCaptureRecoveryTests.swift",
    "OpenSuperMLXTests/PCMRetryBufferTests.swift",
    "OpenSuperMLXTests/PreparedMicrophoneInputTests.swift",
    "OpenSuperMLXTests/RecordingCompatibilityTests.swift",
    "OpenSuperMLXTests/RecordingDetailsStateTests.swift",
    "OpenSuperMLXTests/RecordingDetailsViewTests.swift",
    "OpenSuperMLXTests/RecordingRecoveryLifecycleTests.swift",
    "OpenSuperMLXTests/RecordingSaveCoordinatorTests.swift",
    "OpenSuperMLXTests/StreamingAudioServiceArchiveTests.swift",
    "OpenSuperMLXTests/StreamingWindowRecoveryTests.swift",
    "OpenSuperMLXTests/TranscriptSearchTests.swift",
    "OpenSuperMLXTests/TranscriptionQueueTests.swift",
}

# Source files without a <Name>*Tests.swift file, with the reason. A new entry needs a reason a
# reviewer accepts: SwiftUI views and process entry points are not unit tested.
UNTESTED_SOURCES = {
    "OpenSuperMLX/CLI/CLIError.swift": "error-code enum; covered through command tests",
    "OpenSuperMLX/CLITranscribe.swift": "legacy CLI path that loads the real model",
    "OpenSuperMLX/ContentView.swift": "SwiftUI view",
    "OpenSuperMLX/DesignTokens.swift": "constants only",
    "OpenSuperMLX/Engines/TranscriptionEngine.swift": "protocol only",
    "OpenSuperMLX/FileDropHandler.swift": "drag-and-drop glue around TranscriptionQueue",
    "OpenSuperMLX/Indicator/ErrorToastManager.swift": "window presentation",
    "OpenSuperMLX/Indicator/RecordingRecoveryPanel.swift": "window presentation",
    "OpenSuperMLX/OpenSuperMLXApp.swift": "app entry point",
    "OpenSuperMLX/PresetsPane.swift": "SwiftUI view",
    "OpenSuperMLX/RecordingDockView.swift": "SwiftUI view",
    "OpenSuperMLX/SettingsRedesignView.swift": "SwiftUI view",
    "OpenSuperMLX/ShareCardView.swift": "SwiftUI view",
    "OpenSuperMLX/StatsView.swift": "legacy: StatsViewModel has no tests yet",
    "OpenSuperMLX/Utils/AutocorrectWrapper.swift": "legacy: native dylib bridge has no tests yet",
    "OpenSuperMLX/Utils/DevConfig.swift": "DEBUG-only configuration",
    "OpenSuperMLX/Utils/FocusUtils.swift": "Accessibility API calls against the focused app",
    "OpenSuperMLX/Utils/LanguageUtil.swift": "legacy: no tests yet",
    "OpenSuperMLX/Utils/NotificationName+App.swift": "constants only",
    "OpenSuperMLX/Utils/PipelineTrace.swift": "legacy: no tests yet",
    "OpenSuperMLX/Utils/RepetitionCleaner.swift": "legacy: no tests yet",
    "OpenSuperMLX/main.swift": "process entry point",
}

APPLE_MODULE_FALLBACK = {
    "Accelerate", "AppKit", "ApplicationServices", "AudioToolbox", "AVFoundation", "Carbon", "Cocoa",
    "Combine", "CoreAudio", "CoreGraphics", "CoreMedia", "CoreML", "Darwin", "Dispatch", "Foundation",
    "Network", "os", "OSLog", "ScreenCaptureKit", "Security", "SwiftUI", "Synchronization",
    "UniformTypeIdentifiers", "XCTest",
}

IMPORT_PATTERN = re.compile(r"^(?P<attributes>(?:@\w+(?:\([^)]*\))?\s+)*)import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(?P<module>[A-Za-z_][\w.]*)\s*$")
PRINT_PATTERN = re.compile(r"(?<![\w.])(?:print|debugPrint)\(")
LOGGER_PATTERN = re.compile(r"Logger\(\s*subsystem:\s*(?P<value>[^,)]*)")
TEST_CLASS_PATTERN = re.compile(r"^\s*(?P<modifiers>(?:@\w+\s+|public\s+|internal\s+|private\s+|fileprivate\s+|open\s+|final\s+)*)class\s+(?P<name>\w+)\s*:\s*XCTestCase\b", re.M)
HEADER_PATTERN = re.compile(r"^//\s+(?P<name>\S+\.swift)\s*$")


class Finding:
    def __init__(self, path, line, check, message):
        self.path, self.line, self.check, self.message = path, line, check, message

    def __str__(self):
        return f"{self.path}:{self.line}: [{self.check}] {self.message}"


# MARK: - Module classification

@functools.lru_cache(maxsize=None)
def sdk_search_paths():
    try:
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, stderr=subprocess.DEVNULL).strip()
        platform = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-platform-path"], text=True, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.CalledProcessError):
        return ()
    return (
        os.path.join(sdk, "System/Library/Frameworks"),
        os.path.join(sdk, "usr/lib/swift"),
        os.path.join(platform, "Developer/Library/Frameworks"),
    )


@functools.lru_cache(maxsize=None)
def is_apple_module(module):
    top = module.split(".")[0]
    paths = sdk_search_paths()
    if not paths:
        return top in APPLE_MODULE_FALLBACK
    for directory in paths:
        for candidate in (f"{top}.framework", f"{top}.swiftmodule", f"{top}.swiftinterface"):
            if os.path.exists(os.path.join(directory, candidate)):
                return True
    return False


# MARK: - Headers and imports

def expected_header(path):
    target = path.split("/")[0]
    return [f"// {os.path.basename(path)}", f"// {target}", ""]


def header_name(lines):
    for line in lines[:3]:
        match = HEADER_PATTERN.match(line)
        if match:
            return match.group("name")
        if line.strip() not in ("", "//"):
            return None
    return None


def import_region(lines):
    """Returns (start, end) of the leading import block, or None when it cannot be rewritten safely."""
    start = None
    end = None
    for index, line in enumerate(lines):
        stripped = line.strip()
        if IMPORT_PATTERN.match(stripped):
            if start is None:
                start = index
            end = index + 1
        elif stripped == "" or (start is None and stripped.startswith("//")):
            continue
        elif start is None and stripped.startswith("#"):
            return None
        else:
            break
    if start is None:
        return None
    if any(lines[i].strip() and not IMPORT_PATTERN.match(lines[i].strip()) for i in range(start, end)):
        return None
    return start, end


def sorted_imports(import_lines):
    def key(line):
        module = IMPORT_PATTERN.match(line.strip()).group("module")
        return (0 if is_apple_module(module) else 1, module.lower(), line)

    ordered = sorted(dict.fromkeys(line.strip() for line in import_lines), key=key)
    apple = [line for line in ordered if key(line)[0] == 0]
    other = [line for line in ordered if key(line)[0] == 1]
    return apple + ([""] if apple and other else []) + other


def check_imports(path, lines):
    region = import_region(lines)
    if region is None:
        return []
    start, end = region
    current = lines[start:end]
    wanted = sorted_imports([line for line in current if line.strip()])
    if current == wanted:
        return []
    return [Finding(path, start + 1, "import-order", "Apple frameworks first, then a blank line and other modules; alphabetical within each group (run with --fix)")]


def fix_file(path, lines):
    region = import_region(lines)
    if region:
        start, end = region
        lines = lines[:start] + sorted_imports([line for line in lines[start:end] if line.strip()]) + lines[end:]
    if header_name(lines) is None:
        lines = expected_header(path) + lines
    elif header_name(lines) != os.path.basename(path):
        for index, line in enumerate(lines[:3]):
            if HEADER_PATTERN.match(line):
                lines[index] = re.sub(r"\S+\.swift", os.path.basename(path), line)
                break
    return lines


# MARK: - Checks

def strip_comments_and_strings(line):
    line = re.sub(r'"(?:[^"\\]|\\.)*"', '""', line)
    return line.split("//", 1)[0]


def check_file(path, text, test_stems):
    lines = text.split("\n")
    findings = []
    name = header_name(lines)
    if name is None:
        findings.append(Finding(path, 1, "file-header", f"start the file with '// {os.path.basename(path)}' (run with --fix)"))
    elif name != os.path.basename(path):
        findings.append(Finding(path, 1, "file-header", f"header names {name}, file is {os.path.basename(path)} (run with --fix)"))

    findings += check_imports(path, lines)

    in_app = path.startswith(APP_DIRECTORY + "/")
    for number, line in enumerate(lines, 1):
        code = strip_comments_and_strings(line)
        if in_app and not path.startswith(STDOUT_ALLOWED) and PRINT_PATTERN.search(code):
            findings.append(Finding(path, number, "no-print", "print() does not reach the unified log; use os.Logger"))
        if "[DEBUG-ISSUE]" in line:
            findings.append(Finding(path, number, "debug-marker", "remove temporary [DEBUG-ISSUE] diagnostics before committing"))
        logger = LOGGER_PATTERN.search(line)
        if in_app and logger and logger.group("value").strip() != f'"{LOGGER_SUBSYSTEM}"':
            findings.append(Finding(path, number, "logger-subsystem", f'use Logger(subsystem: "{LOGGER_SUBSYSTEM}", category: ...)'))

    for match in TEST_CLASS_PATTERN.finditer(text):
        if "final" not in match.group("modifiers").split():
            number = text.count("\n", 0, match.start("name")) + 1
            findings.append(Finding(path, number, "final-test-class", f"declare {match.group('name')} as final class"))

    has_mark = "// MARK:" in text
    long_file = len(lines) > MARK_REQUIRED_ABOVE_LINES
    if long_file and not has_mark and path not in MARK_BASELINE:
        findings.append(Finding(path, 1, "mark-sections", f"files over {MARK_REQUIRED_ABOVE_LINES} lines are organized with '// MARK: - ' sections"))
    if path in MARK_BASELINE and (has_mark or not long_file):
        findings.append(Finding(path, 1, "mark-sections", "remove this file from MARK_BASELINE in Scripts/lint_swift_conventions.py"))

    if in_app:
        stem = os.path.splitext(os.path.basename(path))[0]
        tested = any(test == stem + "Tests" or (test.startswith(stem) and test.endswith("Tests")) for test in test_stems)
        if not tested and path not in UNTESTED_SOURCES:
            findings.append(Finding(path, 1, "source-has-tests", f"add OpenSuperMLXTests/{stem}Tests.swift, or list the file in UNTESTED_SOURCES with the reason it cannot be unit tested"))
        if tested and path in UNTESTED_SOURCES:
            findings.append(Finding(path, 1, "source-has-tests", "remove this file from UNTESTED_SOURCES in Scripts/lint_swift_conventions.py"))
    return findings


# MARK: - Entry point

def tracked_swift_files(root):
    output = subprocess.check_output(["git", "-C", root, "ls-files", "-z", "--", *[f"{d}/*.swift" for d in TARGET_DIRECTORIES]])
    return sorted(path for path in output.decode().split("\0") if path)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--fix", action="store_true", help="rewrite file headers and import blocks in place")
    parser.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    parser.add_argument("paths", nargs="*")
    options = parser.parse_args(argv)
    root = os.path.realpath(options.root)

    tracked = tracked_swift_files(root)
    stale = []
    test_stems = {os.path.splitext(os.path.basename(p))[0] for p in tracked if p.startswith(tuple(d + "/" for d in TEST_DIRECTORIES))}
    if options.paths:
        requested = {os.path.relpath(os.path.realpath(p), root) for p in options.paths}
        paths = [p for p in tracked if p in requested] + sorted(p for p in requested if p not in tracked and p.endswith(".swift") and p.startswith(TARGET_DIRECTORIES))
    else:
        paths = tracked
        stale = sorted((MARK_BASELINE | set(UNTESTED_SOURCES)) - set(tracked))
        for path in stale:
            print(f"Scripts/lint_swift_conventions.py:1: [stale-baseline] {path} no longer exists; remove it from the baseline")

    findings = []
    for path in paths:
        full = os.path.join(root, path)
        with open(full, encoding="utf-8") as handle:
            text = handle.read()
        if options.fix:
            fixed = "\n".join(fix_file(path, text.split("\n")))
            if fixed != text:
                with open(full, "w", encoding="utf-8") as handle:
                    handle.write(fixed)
                text = fixed
        findings += check_file(path, text, test_stems)

    for finding in findings:
        print(finding)
    failed = bool(findings) or (not options.paths and bool(stale))
    if failed:
        print(f"{len(findings)} Swift convention finding(s)", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
