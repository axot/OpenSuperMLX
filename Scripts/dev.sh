#!/bin/bash
# Development entry point. Run `Scripts/dev.sh help` for usage.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SCHEME="OpenSuperMLX"
DEV_IDENTITY="OpenSuperMLX Dev"
NATIVE_ARTIFACTS=(build/libautocorrect_swift.dylib build/libtext_processing_rs.dylib build/libomp.dylib build/processor_main)
NATIVE_INPUTS=(asian-autocorrect text-processing-rs WeTextProcessing patches Scripts/resolve_and_patch.sh
    OpenSuperMLX.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)
COMMON_ARGS=(-scheme "$SCHEME" -destination 'platform=macOS,arch=arm64' -derivedDataPath build
    -clonedSourcePackagesDirPath SourcePackages -onlyUsePackageVersionsFromResolvedFile
    -skipPackagePluginValidation -skipMacroValidation)

usage() {
    cat <<'USAGE'
Usage: Scripts/dev.sh <command> [arguments]

  build                 Incremental Debug build for Swift changes (about 5 s when warm).
  test [TEST ...]       Run tests without a model or microphone. TEST is a class, Class/method,
                        or Target/Class[/method]. Without TEST, runs both unit test targets with
                        the hardware-dependent classes CI skips.
  lint [--fix]          Check Swift conventions and the CI script tests. --fix rewrites
                        file headers and import order.
  cli [ARGS ...]        Run the built binary headlessly, e.g. `cli diagnose --json`, with
                        settings and recordings in build/cli-home (downloaded models are
                        shared). Run the binary itself to use your real settings.

Run ./run.sh build instead of `build` on a fresh clone and after changing a submodule, patches/,
Package.resolved, or deleting build/. ./run.sh without arguments also launches the GUI.
USAGE
}

fail() {
    printf 'dev.sh: %s\n' "$1" >&2
    exit 1
}

check_prerequisites() {
    if git submodule status 2>/dev/null | grep -q '^-'; then
        fail "submodules are not checked out; run: git submodule update --init --recursive && ./run.sh build"
    fi
    local artifact
    for artifact in "${NATIVE_ARTIFACTS[@]}"; do
        [[ -f "$artifact" ]] || fail "$artifact is missing; run ./run.sh build once to build the native libraries"
    done
    [[ -d SourcePackages/checkouts ]] || fail "SourcePackages/ is missing; run ./run.sh build once"
    local changed
    changed="$(git status --porcelain --ignore-submodules=none -- "${NATIVE_INPUTS[@]}" 2>/dev/null || true)"
    if [[ -n "$changed" ]]; then
        printf 'dev.sh: native or package inputs changed; run ./run.sh build to rebuild them:\n%s\n' "$changed" >&2
    fi
}

signing_args() {
    if security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$DEV_IDENTITY\""; then
        printf '%s\n' CODE_SIGN_IDENTITY="$DEV_IDENTITY" CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=YES \
            CODE_SIGNING_ALLOWED=YES ENABLE_DEBUG_DYLIB=NO ENABLE_HARDENED_RUNTIME=NO
    else
        cat >&2 <<HINT
dev.sh: no "$DEV_IDENTITY" signing identity; building unsigned, so macOS asks for Microphone,
Accessibility and Screen Recording again after each build. To keep permissions, create it once in
Keychain Access > Certificate Assistant > Create a Certificate (Self Signed Root, Code Signing),
set it to Always Trust, and allow all applications to access its private key.
HINT
        printf '%s\n' CODE_SIGNING_ALLOWED=NO
    fi
}

# Prints the -skip-testing arguments of the hosted CI test step so local runs match CI.
ci_skip_args() {
    awk '/- name: Run integration tests \(hosted\)/ { in_step = 1; next }
         in_step && /- name:/ { exit }
         in_step { while (match($0, /-skip-testing:[^ \\]+/)) { print substr($0, RSTART, RLENGTH); $0 = substr($0, RSTART + RLENGTH) } }' \
        .github/workflows/build.yml
}

# Maps a class or Class/method to Target/Class[/method] by locating the test class.
only_testing_arg() {
    local test="$1" class target
    case "$test" in
        OpenSuperMLXTests/*|OpenSuperMLXUnitTests/*|OpenSuperMLXUITests/*)
            printf -- '-only-testing:%s\n' "$test"
            return ;;
    esac
    class="${test%%/*}"
    target="$(grep -rlE "class[[:space:]]+$class[[:space:]]*:" OpenSuperMLXTests OpenSuperMLXUnitTests 2>/dev/null \
        | head -n 1 | cut -d/ -f1)"
    [[ -n "$target" ]] || fail "no test class named $class in OpenSuperMLXTests or OpenSuperMLXUnitTests"
    printf -- '-only-testing:%s/%s\n' "$target" "$test"
}

command="${1:-help}"
[[ $# -gt 0 ]] && shift
case "$command" in
    build)
        check_prerequisites
        sign=()
        while IFS= read -r arg; do sign+=("$arg"); done < <(signing_args)
        xcodebuild "${COMMON_ARGS[@]}" -configuration Debug -jobs 8 -quiet "${sign[@]}" build
        ;;
    test)
        check_prerequisites
        args=()
        if [[ $# -eq 0 ]]; then
            args=(-only-testing:OpenSuperMLXUnitTests -only-testing:OpenSuperMLXTests)
            while IFS= read -r arg; do args+=("$arg"); done < <(ci_skip_args)
        else
            for test in "$@"; do
                args+=("$(only_testing_arg "$test")")
            done
        fi
        xcodebuild test "${COMMON_ARGS[@]}" CODE_SIGNING_ALLOWED=NO "${args[@]}"
        ;;
    lint)
        python3 Scripts/lint_swift_conventions.py "$@"
        for test_script in .github/scripts/*.test.sh; do
            bash "$test_script" > /dev/null || fail "$test_script failed; run it directly for details"
        done
        ;;
    cli)
        binary="build/Build/Products/Debug/OpenSuperMLX.app/Contents/MacOS/OpenSuperMLX"
        [[ -x "$binary" ]] || fail "$binary is missing; run Scripts/dev.sh build"
        # A scratch home keeps CLI checks from changing the settings and recordings that the
        # Debug app and other worktrees share; models stay shared to avoid re-downloads.
        home="$ROOT/build/cli-home"
        support="Library/Application Support/org.axot.OpenSuperMLX"
        mkdir -p "$home/$support" "$HOME/$support/mlx-models"
        [[ -e "$home/$support/mlx-models" ]] || ln -s "$HOME/$support/mlx-models" "$home/$support/mlx-models"
        CFFIXED_USER_HOME="$home" exec "$binary" "$@"
        ;;
    help|-h|--help)
        usage
        ;;
    *)
        usage >&2
        exit 64
        ;;
esac
