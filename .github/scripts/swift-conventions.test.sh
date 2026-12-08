#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LINT="$REPOSITORY_ROOT/Scripts/lint_swift_conventions.py"
TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/swift-conventions-tests.XXXXXX")"
trap 'rm -rf "$TEMP_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0
FIXTURE_COUNT=0

create_fixture() {
    FIXTURE_COUNT=$((FIXTURE_COUNT + 1))
    FIXTURE="$TEMP_ROOT/fixture-$FIXTURE_COUNT"
    mkdir -p "$FIXTURE/OpenSuperMLX/CLI" "$FIXTURE/OpenSuperMLXTests"
    git -C "$FIXTURE" init -q
    cat > "$FIXTURE/OpenSuperMLX/Widget.swift" <<'SWIFT'
// Widget.swift
// OpenSuperMLX

import Foundation
import os

import GRDB

private let logger = Logger(subsystem: "OpenSuperMLX", category: "Widget")

struct Widget {
    func describe() -> String { "fingerprint(x)" }
}
SWIFT
    cat > "$FIXTURE/OpenSuperMLXTests/WidgetTests.swift" <<'SWIFT'
// WidgetTests.swift
// OpenSuperMLXTests

import XCTest

@testable import OpenSuperMLX

final class WidgetTests: XCTestCase {
    func testDescribe() {}
}
SWIFT
}

# Writes stdin to a fixture path and tracks it so the lint sees it.
add_file() {
    mkdir -p "$(dirname "$FIXTURE/$1")"
    cat > "$FIXTURE/$1"
    git -C "$FIXTURE" add -A
}

run_lint() {
    git -C "$FIXTURE" add -A
    (cd "$FIXTURE" && python3 "$LINT" --root "$FIXTURE" "$@")
}

assert_conforming_files_pass() {
    create_fixture
    run_lint OpenSuperMLX/Widget.swift OpenSuperMLXTests/WidgetTests.swift
}

# Expects the lint to fail on the given path and report the given check.
assert_finding() {
    local path="$1" check="$2" output status=0
    output="$(run_lint "$path" 2>&1)" || status=$?
    if [[ "$status" -eq 0 ]]; then
        printf 'lint passed %s; expected [%s]\n' "$path" "$check" >&2
        return 1
    fi
    if [[ "$output" != *"[$check]"* ]]; then
        printf 'expected [%s] for %s, got:\n%s\n' "$check" "$path" "$output" >&2
        return 1
    fi
}

assert_print_is_rejected() {
    create_fixture
    add_file OpenSuperMLX/Noisy.swift <<'SWIFT'
// Noisy.swift
// OpenSuperMLX

import Foundation

struct Noisy {
    func run() { print("hello") }
}
SWIFT
    add_file OpenSuperMLXTests/NoisyTests.swift < /dev/null
    assert_finding OpenSuperMLX/Noisy.swift no-print
}

assert_print_is_allowed_in_cli() {
    create_fixture
    add_file OpenSuperMLX/CLI/Output.swift <<'SWIFT'
// Output.swift
// OpenSuperMLX

import Foundation

enum Output {
    static func emit() { print("{}") }
}
SWIFT
    add_file OpenSuperMLXTests/OutputTests.swift < /dev/null
    run_lint OpenSuperMLX/CLI/Output.swift
}

assert_debug_marker_is_rejected() {
    create_fixture
    add_file OpenSuperMLXTests/WidgetTests.swift <<'SWIFT'
// WidgetTests.swift
// OpenSuperMLXTests

import XCTest

final class WidgetTests: XCTestCase {
    func testDescribe() { NSLog("[DEBUG-ISSUE] here") }
}
SWIFT
    assert_finding OpenSuperMLXTests/WidgetTests.swift debug-marker
}

assert_foreign_logger_subsystem_is_rejected() {
    create_fixture
    add_file OpenSuperMLX/Widget.swift <<'SWIFT'
// Widget.swift
// OpenSuperMLX

import os

private let logger = Logger(subsystem: "com.example", category: "Widget")
SWIFT
    assert_finding OpenSuperMLX/Widget.swift logger-subsystem
}

assert_non_final_test_class_is_rejected() {
    create_fixture
    add_file OpenSuperMLXTests/WidgetTests.swift <<'SWIFT'
// WidgetTests.swift
// OpenSuperMLXTests

import XCTest

class WidgetTests: XCTestCase {}
SWIFT
    assert_finding OpenSuperMLXTests/WidgetTests.swift final-test-class
}

assert_unsorted_imports_are_fixed() {
    create_fixture
    add_file OpenSuperMLX/Widget.swift <<'SWIFT'
import GRDB
import SwiftUI
import AVFoundation
import os.log

struct Widget {}
SWIFT
    assert_finding OpenSuperMLX/Widget.swift import-order
    run_lint --fix OpenSuperMLX/Widget.swift
    local expected
    expected=$'// Widget.swift\n// OpenSuperMLX\n\nimport AVFoundation\nimport os.log\nimport SwiftUI\n\nimport GRDB\n\nstruct Widget {}'
    if [[ "$(cat "$FIXTURE/OpenSuperMLX/Widget.swift")" != "$expected" ]]; then
        printf 'unexpected --fix result:\n%s\n' "$(cat "$FIXTURE/OpenSuperMLX/Widget.swift")" >&2
        return 1
    fi
}

assert_mismatched_header_is_rejected() {
    create_fixture
    add_file OpenSuperMLX/Widget.swift <<'SWIFT'
// Gadget.swift
// OpenSuperMLX

struct Widget {}
SWIFT
    assert_finding OpenSuperMLX/Widget.swift file-header
}

assert_long_file_needs_marks() {
    create_fixture
    {
        printf '// Widget.swift\n// OpenSuperMLX\n\nstruct Widget {\n'
        for index in $(seq 1 90); do printf '    let value%d = %d\n' "$index" "$index"; done
        printf '}\n'
    } | add_file OpenSuperMLX/Widget.swift
    assert_finding OpenSuperMLX/Widget.swift mark-sections
}

assert_source_without_tests_is_rejected() {
    create_fixture
    add_file OpenSuperMLX/Gadget.swift <<'SWIFT'
// Gadget.swift
// OpenSuperMLX

struct Gadget {}
SWIFT
    assert_finding OpenSuperMLX/Gadget.swift source-has-tests
}

assert_prefixed_test_file_counts_as_tests() {
    create_fixture
    add_file OpenSuperMLX/Gadget.swift <<'SWIFT'
// Gadget.swift
// OpenSuperMLX

struct Gadget {}
SWIFT
    add_file OpenSuperMLXTests/GadgetStartupTests.swift < /dev/null
    run_lint OpenSuperMLX/Gadget.swift
}

assert_repository_is_clean() {
    python3 "$LINT"
}

run_case() {
    local name="$1"
    local output="$TEMP_ROOT/case-output"
    shift

    if "$@" > "$output" 2>&1; then
        PASS_COUNT=$((PASS_COUNT + 1))
        printf 'PASS: %s\n' "$name"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        printf 'FAIL: %s\n' "$name"
        while IFS= read -r line; do
            printf '  %s\n' "$line"
        done < "$output"
    fi
}

run_case "conforming files pass" assert_conforming_files_pass
run_case "print() is rejected in the app target" assert_print_is_rejected
run_case "print() is allowed for CLI output" assert_print_is_allowed_in_cli
run_case "[DEBUG-ISSUE] markers are rejected" assert_debug_marker_is_rejected
run_case "loggers use the OpenSuperMLX subsystem" assert_foreign_logger_subsystem_is_rejected
run_case "XCTestCase subclasses are final" assert_non_final_test_class_is_rejected
run_case "imports are grouped, sorted and fixable" assert_unsorted_imports_are_fixed
run_case "file header names the file" assert_mismatched_header_is_rejected
run_case "files over 80 lines need MARK sections" assert_long_file_needs_marks
run_case "app sources need a test file" assert_source_without_tests_is_rejected
run_case "a prefixed test file covers its source" assert_prefixed_test_file_counts_as_tests
run_case "repository follows the Swift conventions" assert_repository_is_clean

printf '\n%d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
