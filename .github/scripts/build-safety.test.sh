#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BUILD_WORKFLOW="$REPOSITORY_ROOT/.github/workflows/build.yml"
RUN_SCRIPT="$REPOSITORY_ROOT/run.sh"
TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/build-safety-tests.XXXXXX")"
trap 'rm -rf "$TEMP_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0
FIXTURE_COUNT=0

extract_workflow_step() {
    local step_name="$1"

    awk -v target="$step_name" '
        /^[[:space:]]*- name:[[:space:]]*/ {
            if (capturing) exit
            name = $0
            sub(/^[[:space:]]*- name:[[:space:]]*/, "", name)
            if (name == target) capturing = 1
        }
        capturing { print }
    ' "$BUILD_WORKFLOW"
}

assert_test_step_uses_pipefail() {
    local step_name="$1"
    local step_block
    local xcodebuild_line
    local xcpretty_line
    local pipefail_line

    step_block="$(extract_workflow_step "$step_name")"
    if [[ -z "$step_block" ]]; then
        printf 'build.yml is missing step: %s\n' "$step_name" >&2
        return 1
    fi

    xcodebuild_line="$(printf '%s\n' "$step_block" | awk '
        /^[[:space:]]*xcodebuild[[:space:]]+test([[:space:]]|$)/ { print NR; exit }
    ')"
    xcpretty_line="$(printf '%s\n' "$step_block" | awk '
        /\|[[:space:]]*xcpretty([[:space:]]|$)/ { print NR; exit }
    ')"
    pipefail_line="$(printf '%s\n' "$step_block" | awk '
        /^[[:space:]]*set[[:space:]].*pipefail/ { print NR; exit }
    ')"

    if [[ -z "$xcodebuild_line" || -z "$xcpretty_line" || "$xcpretty_line" -lt "$xcodebuild_line" ]]; then
        printf '%s must run xcodebuild test through xcpretty\n' "$step_name" >&2
        return 1
    fi
    if [[ -z "$pipefail_line" || "$pipefail_line" -ge "$xcodebuild_line" ]]; then
        printf '%s must enable pipefail before xcodebuild test is piped to xcpretty\n' "$step_name" >&2
        return 1
    fi
}

assert_test_step_skips_package_validation() {
    local step_name="$1"
    local step_block

    step_block="$(extract_workflow_step "$step_name")"
    if [[ "$step_block" != *"-skipPackagePluginValidation"* ]]; then
        printf '%s must skip Swift package plug-in validation\n' "$step_name" >&2
        return 1
    fi
    if [[ "$step_block" != *"-skipMacroValidation"* ]]; then
        printf '%s must skip Swift macro validation\n' "$step_name" >&2
        return 1
    fi
}

assert_spm_resolution_is_reproducible() {
    local step_block

    step_block="$(extract_workflow_step "Verify SPM resolution is reproducible")"
    if [[ "$step_block" != *"git diff --exit-code --"* ||
          "$step_block" != *"OpenSuperMLX.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"* ]]; then
        echo "CI must fail when SPM resolution rewrites Package.resolved" >&2
        return 1
    fi
}

assert_wetext_dependencies_are_static() {
    local build_file="$1"
    local configure_command

    configure_command="$(awk '
        /cmake -B WeTextProcessing\/build -S WeTextProcessing\/runtime/ {
            print
            while ($0 ~ /\\[[:space:]]*$/ && getline) print
            exit
        }
    ' "$build_file")"
    if [[ ! "$configure_command" =~ -DBUILD_SHARED_LIBS=OFF([[:space:]]|$) ]]; then
        printf '%s must statically link WeTextProcessing dependencies\n' "$build_file" >&2
        return 1
    fi
}

assert_bridging_header_compiles() {
    clang -fsyntax-only -x c -include "$REPOSITORY_ROOT/Bridge.h" /dev/null
}

assert_nemo_wrapper_typechecks() {
    swiftc -typecheck -import-objc-header "$REPOSITORY_ROOT/Bridge.h" \
        -I "$REPOSITORY_ROOT/text-processing-rs/swift/include/CNemoTextProcessing" \
        "$REPOSITORY_ROOT/OpenSuperMLX/Utils/NemoTextProcessing.swift"
}

assert_hosted_tests_skip_audio_graph() {
    local step_block

    step_block="$(extract_workflow_step "Run integration tests (hosted)")"
    if [[ "$step_block" != *"-skip-testing:OpenSuperMLXTests/StreamingAudioServiceGraphTests"* ]]; then
        echo "hosted CI must skip hardware-dependent StreamingAudioServiceGraphTests" >&2
        return 1
    fi
}

assert_native_artifacts_are_built_and_signed() {
    local project_file="$REPOSITORY_ROOT/OpenSuperMLX.xcodeproj/project.pbxproj"
    local release_workflow="$REPOSITORY_ROOT/.github/workflows/release.yml"
    local artifacts artifact failed=0

    artifacts="$(sed -nE 's/.*lastKnownFileType = "compiled\.mach-o\.[a-z]+";.* path = build\/([^;]+);.*/\1/p' "$project_file" | sort -u)"
    if [[ -z "$artifacts" ]]; then
        echo "found no native artifacts under build/ in project.pbxproj" >&2
        return 1
    fi

    while IFS= read -r artifact; do
        if ! grep -Eq "^[[:space:]]*cp .*\./build/$artifact\$" "$RUN_SCRIPT"; then
            printf 'run.sh must copy %s into build/\n' "$artifact" >&2
            failed=1
        fi
        if ! grep -Eq "codesign .*\./build/$artifact([[:space:];]|\$)" "$RUN_SCRIPT"; then
            printf 'run.sh must sign build/%s\n' "$artifact" >&2
            failed=1
        fi
        if ! grep -Eq -- "--options runtime --timestamp \./build/$artifact\$" "$release_workflow"; then
            printf 'release.yml must sign build/%s with hardened runtime and timestamp\n' "$artifact" >&2
            failed=1
        fi
        if ! grep -Eq "/$artifact\"\$" "$release_workflow"; then
            printf 'release.yml must verify the embedded %s signature\n' "$artifact" >&2
            failed=1
        fi
    done <<< "$artifacts"
    return "$failed"
}

assert_skipped_test_classes_exist() {
    local skipped class failed=0

    skipped="$( {
        grep -oE -- '-skip-testing:OpenSuperMLX(Unit)?Tests/[A-Za-z0-9_]+' "$BUILD_WORKFLOW" | cut -d/ -f2
        python3 -c 'import json, sys
for target in json.load(open(sys.argv[1]))["testTargets"]:
    print("\n".join(target.get("skippedTests", [])))' "$REPOSITORY_ROOT/OpenSuperMLX.xctestplan"
    } | sort -u)"
    while IFS= read -r class; do
        [[ -n "$class" ]] || continue
        if ! grep -rqE "class[[:space:]]+$class[[:space:]]*:" "$REPOSITORY_ROOT/OpenSuperMLXTests" "$REPOSITORY_ROOT/OpenSuperMLXUnitTests"; then
            printf 'skipped test class %s does not exist\n' "$class" >&2
            failed=1
        fi
    done <<< "$skipped"
    return "$failed"
}

create_command_stubs() {
    cat > "$FIXTURE_BIN/security" <<'STUB'
#!/bin/bash
if [[ "$*" != "find-identity -v -p codesigning" ]]; then
    printf 'unexpected security command: %s\n' "$*" >&2
    exit 64
fi
STUB

    cat > "$FIXTURE_BIN/cargo" <<'STUB'
#!/bin/bash
[[ "${1:-}" == "build" ]] || exit 64
STUB

    cat > "$FIXTURE_BIN/cp" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$#" -eq 2 ]] || exit 64
mkdir -p "$(dirname "$2")"
: > "$2"
STUB

    cat > "$FIXTURE_BIN/install_name_tool" <<'STUB'
#!/bin/bash
exit 0
STUB

    cat > "$FIXTURE_BIN/codesign" <<'STUB'
#!/bin/bash
set -euo pipefail

call_number=0
if [[ -f "$CODESIGN_CALL_STATE" ]]; then
    read -r call_number < "$CODESIGN_CALL_STATE"
fi
call_number=$((call_number + 1))
printf '%s\n' "$call_number" > "$CODESIGN_CALL_STATE"
artifact="${!#}"
printf '%s\t%s\n' "$call_number" "$artifact" >> "$CODESIGN_CALL_LOG"

if [[ "$call_number" -eq "$CODESIGN_FAIL_CALL" ]]; then
    exit 73
fi
STUB

    cat > "$FIXTURE_BIN/xcodebuild" <<'STUB'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$XCODEBUILD_CALL_LOG"
STUB

    chmod +x "$FIXTURE_BIN"/*
}

create_run_fixture() {
    FIXTURE_COUNT=$((FIXTURE_COUNT + 1))
    FIXTURE_ROOT="$TEMP_ROOT/fixture-$FIXTURE_COUNT"
    FIXTURE_BIN="$FIXTURE_ROOT/bin"
    FIXTURE_CODESIGN_STATE="$FIXTURE_ROOT/codesign-call-state"
    FIXTURE_CODESIGN_LOG="$FIXTURE_ROOT/codesign-call-log"
    FIXTURE_XCODEBUILD_LOG="$FIXTURE_ROOT/xcodebuild-call-log"
    FIXTURE_RESOLVE_LOG="$FIXTURE_ROOT/resolve-call-log"

    mkdir -p "$FIXTURE_BIN" "$FIXTURE_ROOT/Scripts" "$FIXTURE_ROOT/build"
    /bin/cp "$RUN_SCRIPT" "$FIXTURE_ROOT/run.sh"
    printf 'fixture\n' > "$FIXTURE_ROOT/build/processor_main"
    printf 'fixture\n' > "$FIXTURE_ROOT/build/zh_itn_tagger.fst"
    printf 'fixture\n' > "$FIXTURE_ROOT/build/zh_itn_verbalizer.fst"

    cat > "$FIXTURE_ROOT/Scripts/resolve_and_patch.sh" <<'STUB'
#!/bin/bash
set -euo pipefail
printf 'called\n' >> "$RESOLVE_CALL_LOG"
STUB

    create_command_stubs
    chmod +x "$FIXTURE_ROOT/run.sh" "$FIXTURE_ROOT/Scripts/resolve_and_patch.sh"
}

run_fixture() {
    local failing_call="$1"

    (
        cd "$FIXTURE_ROOT"
        PATH="$FIXTURE_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
        CODESIGN_FAIL_CALL="$failing_call" \
        CODESIGN_CALL_STATE="$FIXTURE_CODESIGN_STATE" \
        CODESIGN_CALL_LOG="$FIXTURE_CODESIGN_LOG" \
        XCODEBUILD_CALL_LOG="$FIXTURE_XCODEBUILD_LOG" \
        RESOLVE_CALL_LOG="$FIXTURE_RESOLVE_LOG" \
            /bin/zsh ./run.sh build
    )
}

has_artifact_signing_failure() {
    local output_file="$1"
    local artifact="$2"

    awk -v artifact="$artifact" '
        BEGIN { artifact = tolower(artifact) }
        {
            line = tolower($0)
            if (index(line, artifact) &&
                line ~ /(codesign|code[ -]?sign|signing)/ &&
                line ~ /(fail|error|unable|cannot|could not)/) {
                found = 1
            }
        }
        END { exit !found }
    ' "$output_file"
}

assert_codesign_failure_stops_build() {
    local failing_call="$1"
    local artifact="$2"
    local output_file
    local failed_artifact
    local status=0
    local assertion_failed=0

    create_run_fixture
    output_file="$FIXTURE_ROOT/run-output"
    run_fixture "$failing_call" > "$output_file" 2>&1 || status=$?

    failed_artifact="$(awk -v call="$failing_call" '$1 == call { print $2 }' "$FIXTURE_CODESIGN_LOG")"
    if [[ "$failed_artifact" != *"$artifact" ]]; then
        printf 'fixture expected codesign call %s to target %s, got %s\n' \
            "$failing_call" "$artifact" "${failed_artifact:-nothing}" >&2
        assertion_failed=1
    fi
    if [[ "$status" -eq 0 ]]; then
        printf 'run.sh returned zero after %s codesign failure; expected nonzero\n' "$artifact" >&2
        assertion_failed=1
    fi
    if ! has_artifact_signing_failure "$output_file" "$artifact"; then
        printf 'run.sh did not report an artifact-specific codesign failure for %s\n' "$artifact" >&2
        assertion_failed=1
    fi

    return "$assertion_failed"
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

run_case "unit test step preserves xcodebuild failure" \
    assert_test_step_uses_pipefail "Run unit tests (hostless)"
run_case "integration test step preserves xcodebuild failure" \
    assert_test_step_uses_pipefail "Run integration tests (hosted)"
run_case "unit tests allow declared Swift package plug-ins" \
    assert_test_step_skips_package_validation "Run unit tests (hostless)"
run_case "integration tests allow declared Swift package plug-ins" \
    assert_test_step_skips_package_validation "Run integration tests (hosted)"
run_case "SPM resolution must leave Package.resolved unchanged" \
    assert_spm_resolution_is_reproducible
run_case "local ITN build statically links native dependencies" \
    assert_wetext_dependencies_are_static "$RUN_SCRIPT"
run_case "release ITN build statically links native dependencies" \
    assert_wetext_dependencies_are_static "$REPOSITORY_ROOT/.github/workflows/release.yml"
run_case "native bridging header compiles against checked-out submodules" \
    assert_bridging_header_compiles
run_case "Nemo wrapper typechecks against the native FFI" \
    assert_nemo_wrapper_typechecks
run_case "hosted tests skip hardware-dependent audio graph tests" \
    assert_hosted_tests_skip_audio_graph
run_case "CI and the test plan skip only existing test classes" \
    assert_skipped_test_classes_exist
run_case "every embedded native artifact is built and signed locally and for release" \
    assert_native_artifacts_are_built_and_signed
run_case "libomp codesign failure stops run.sh" \
    assert_codesign_failure_stops_build 3 "libomp.dylib"
run_case "processor_main codesign failure stops run.sh" \
    assert_codesign_failure_stops_build 4 "processor_main"

printf '\n%d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
