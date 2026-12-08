#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/dev-script-tests.XXXXXX")"
trap 'rm -rf "$TEMP_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0
FIXTURE_COUNT=0

create_fixture() {
    FIXTURE_COUNT=$((FIXTURE_COUNT + 1))
    FIXTURE="$TEMP_ROOT/fixture-$FIXTURE_COUNT"
    mkdir -p "$FIXTURE/Scripts" "$FIXTURE/.github/workflows" "$FIXTURE/bin" "$FIXTURE/build" \
        "$FIXTURE/SourcePackages/checkouts" "$FIXTURE/OpenSuperMLXTests" "$FIXTURE/OpenSuperMLXUnitTests"
    cp "$REPOSITORY_ROOT/Scripts/dev.sh" "$FIXTURE/Scripts/dev.sh"
    cp "$REPOSITORY_ROOT/.github/workflows/build.yml" "$FIXTURE/.github/workflows/build.yml"
    printf 'final class RecordingStoreTests: XCTestCase {}\n' > "$FIXTURE/OpenSuperMLXTests/RecordingStoreTests.swift"
    printf 'final class StreamingInferenceTests: XCTestCase {}\n' > "$FIXTURE/OpenSuperMLXUnitTests/StreamingInferenceTests.swift"
    local artifact
    for artifact in libautocorrect_swift.dylib libtext_processing_rs.dylib libomp.dylib processor_main; do
        : > "$FIXTURE/build/$artifact"
    done
    git -C "$FIXTURE" init -q

    cat > "$FIXTURE/bin/xcodebuild" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" > "$XCODEBUILD_ARGS"
STUB
    cat > "$FIXTURE/bin/security" <<'STUB'
#!/bin/bash
printf '%s\n' "${SECURITY_OUTPUT:-}"
STUB
    chmod +x "$FIXTURE/bin/"*
}

run_dev() {
    (
        cd "$FIXTURE"
        PATH="$FIXTURE/bin:/usr/bin:/bin:/usr/sbin:/sbin" XCODEBUILD_ARGS="$FIXTURE/xcodebuild-args" \
            /bin/bash Scripts/dev.sh "$@"
    )
}

assert_arg() {
    if ! grep -qxF -- "$1" "$FIXTURE/xcodebuild-args"; then
        printf 'xcodebuild was not given %s; got:\n%s\n' "$1" "$(cat "$FIXTURE/xcodebuild-args" 2>/dev/null)" >&2
        return 1
    fi
}

assert_common_args() {
    local arg
    for arg in -skipPackagePluginValidation -skipMacroValidation -onlyUsePackageVersionsFromResolvedFile \
        SourcePackages build "platform=macOS,arch=arm64"; do
        assert_arg "$arg" || return 1
    done
}

test_class_name_resolves_target() {
    create_fixture
    run_dev test RecordingStoreTests/testMigrations StreamingInferenceTests
    assert_arg test
    assert_arg CODE_SIGNING_ALLOWED=NO
    assert_arg -only-testing:OpenSuperMLXTests/RecordingStoreTests/testMigrations
    assert_arg -only-testing:OpenSuperMLXUnitTests/StreamingInferenceTests
    assert_common_args
}

test_unknown_class_fails() {
    create_fixture
    if run_dev test MissingTests > "$FIXTURE/output" 2>&1; then
        echo "dev.sh accepted an unknown test class" >&2
        return 1
    fi
    [[ ! -f "$FIXTURE/xcodebuild-args" ]]
}

test_default_run_matches_ci_skips() {
    create_fixture
    run_dev test
    assert_arg -only-testing:OpenSuperMLXTests
    assert_arg -only-testing:OpenSuperMLXUnitTests
    local skip
    while IFS= read -r skip; do
        assert_arg "$skip" || return 1
    done < <(grep -oE -- '-skip-testing:[^ \\]+' "$REPOSITORY_ROOT/.github/workflows/build.yml")
}

test_build_without_dev_identity_is_unsigned() {
    create_fixture
    run_dev build 2> "$FIXTURE/stderr"
    assert_arg build
    assert_arg CODE_SIGNING_ALLOWED=NO
    assert_common_args
    grep -q 'Keychain Access' "$FIXTURE/stderr"
}

test_build_with_dev_identity_is_signed() {
    create_fixture
    SECURITY_OUTPUT='  1) 0123456789012345678901234567890123456789 "OpenSuperMLX Dev"' run_dev build
    assert_arg "CODE_SIGN_IDENTITY=OpenSuperMLX Dev"
    assert_arg CODE_SIGNING_ALLOWED=YES
}

test_missing_native_library_points_to_run_sh() {
    create_fixture
    rm "$FIXTURE/build/libomp.dylib"
    if run_dev build > "$FIXTURE/output" 2>&1; then
        echo "dev.sh built without native libraries" >&2
        return 1
    fi
    grep -q 'run ./run.sh build' "$FIXTURE/output"
}

test_cli_uses_scratch_home_with_shared_models() {
    create_fixture
    local binary="$FIXTURE/build/Build/Products/Debug/OpenSuperMLX.app/Contents/MacOS/OpenSuperMLX"
    mkdir -p "$(dirname "$binary")" "$FIXTURE/home"
    cat > "$binary" <<'STUB'
#!/bin/bash
printf '%s\n' "$CFFIXED_USER_HOME" "$@" > "$CLI_ARGS"
STUB
    chmod +x "$binary"
    (
        cd "$FIXTURE"
        HOME="$FIXTURE/home" CLI_ARGS="$FIXTURE/cli-args" PATH="$FIXTURE/bin:/usr/bin:/bin" \
            /bin/bash Scripts/dev.sh cli config set selectedModel null
    )
    local home root
    home="$(head -n 1 "$FIXTURE/cli-args")"
    root="$(cd "$FIXTURE" && pwd)"
    [[ "$home" == "$root/build/cli-home" ]] || { echo "CLI home was $home" >&2; return 1; }
    [[ "$(sed -n 2,5p "$FIXTURE/cli-args" | tr '\n' ' ')" == "config set selectedModel null " ]] || return 1
    [[ "$(readlink "$home/Library/Application Support/org.axot.OpenSuperMLX/mlx-models")" \
        == "$FIXTURE/home/Library/Application Support/org.axot.OpenSuperMLX/mlx-models" ]]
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

run_case "test names resolve to their target" test_class_name_resolves_target
run_case "unknown test class fails before xcodebuild" test_unknown_class_fails
run_case "default test run uses the CI skip list" test_default_run_matches_ci_skips
run_case "build without the dev identity is unsigned with a setup hint" test_build_without_dev_identity_is_unsigned
run_case "build with the dev identity signs with it" test_build_with_dev_identity_is_signed
run_case "missing native library points to run.sh" test_missing_native_library_points_to_run_sh
run_case "cli runs against a scratch home that shares models" test_cli_uses_scratch_home_with_shared_models

printf '\n%d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
