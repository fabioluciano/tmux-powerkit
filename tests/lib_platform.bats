#!/usr/bin/env bats
# =============================================================================
# BATS tests for src/utils/platform.sh
# Covers: get_os, is_macos, is_linux, has_cmd, get_arch,
#         is_in_tmux, get_terminal, macos_cycle_appearance
# =============================================================================

load './helpers/test_helper.bash'

setup() {
    setup_test_root
}

# =============================================================================
# get_os / is_macos / is_linux
# =============================================================================

@test "get_os returns a non-empty lowercase string" {
    run bash -c 'source "$1" && get_os' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    refute_output ""
    # uname -s returns e.g. "Darwin" / "Linux"; get_os lowercases it.
    assert_output "$(uname -s | tr '[:upper:]' '[:lower:]')"
}

@test "is_macos and is_linux are mutually exclusive on the current host" {
    # On any host, at most one of is_macos/is_linux should be true.
    # A buggy platform detector returning both would be caught here.
    run bash -c '
        source "$1"
        if is_macos && is_linux; then exit 1; fi
        if ! is_macos && ! is_linux && [[ "$(get_os)" != "freebsd" ]]; then exit 2; fi
        exit 0
    ' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}

@test "is_macos is consistent with get_os" {
    run bash -c '
        source "$1"
        os=$(get_os)
        if [[ "$os" == "darwin" ]]; then
            is_macos || exit 1
        else
            is_macos && exit 1
        fi
        exit 0
    ' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}

@test "is_linux is consistent with get_os" {
    run bash -c '
        source "$1"
        os=$(get_os)
        if [[ "$os" == "linux" ]]; then
            is_linux || exit 1
        else
            is_linux && exit 1
        fi
        exit 0
    ' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}

# =============================================================================
# has_cmd / get_cmd_path
# =============================================================================

@test "has_cmd returns success for commands in PATH" {
    run bash -c 'source "$1" && has_cmd "bash"' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}

@test "has_cmd returns failure for missing commands" {
    run bash -c 'source "$1" && has_cmd "definitely_not_a_real_command_xyz123"' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_failure
}

@test "get_cmd_path returns full path for existing commands" {
    run bash -c 'source "$1" && get_cmd_path "bash"' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output "$(command -v bash)"
}

@test "get_cmd_path returns empty for missing commands" {
    run bash -c 'source "$1" && get_cmd_path "definitely_not_a_real_command_xyz123"' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output ""
}

# =============================================================================
# get_arch / is_64bit / is_arm
# =============================================================================

@test "get_arch matches uname -m" {
    run bash -c 'source "$1" && get_arch' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output "$(uname -m)"
}

@test "is_64bit is consistent with get_arch" {
    run bash -c '
        source "$1"
        arch=$(get_arch)
        case "$arch" in
            x86_64|amd64|arm64|aarch64) is_64bit ;;
            *) is_64bit && exit 1 ;;
        esac
    ' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}

# =============================================================================
# Environment detection
# =============================================================================

@test "is_in_tmux returns failure when TMUX is unset" {
    run bash -c 'unset TMUX; source "$1"; is_in_tmux' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_failure
}

@test "is_in_tmux returns success when TMUX is set" {
    run bash -c 'export TMUX=test; source "$1"; is_in_tmux' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}

@test "get_current_user returns USER" {
    run bash -c 'source "$1" && get_current_user' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output "${USER:-${USERNAME:-unknown}}"
}

@test "get_shell returns basename of SHELL" {
    run bash -c 'source "$1" && get_shell' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output "$(basename "${SHELL:-/bin/sh}")"
}

# =============================================================================
# get_terminal
# =============================================================================

@test "get_terminal returns a non-empty string" {
    run bash -c 'source "$1" && get_terminal' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    refute_output ""
}

@test "get_terminal prefers TERM_PROGRAM when set" {
    run bash -c 'source "$1" && TERM_PROGRAM="TestApp" get_terminal' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output "TestApp"
}

# =============================================================================
# Caching: get_os is idempotent across calls
# =============================================================================

@test "get_os returns the same value across calls (caching works)" {
    run bash -c '
        source "$1"
        first=$(get_os)
        second=$(get_os)
        third=$(get_os)
        [[ "$first" == "$second" && "$second" == "$third" ]]
    ' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
}
# =============================================================================
# macos_cycle_appearance (system calls stubbed)
# =============================================================================

_cycle_from() {
    # $1 = current mode, $2 = AppleInterfaceStyle ("Dark" or empty)
    run bash -c '
        source "$1/src/utils/platform.sh"
        MODE="$2"
        is_macos() { return 0; }
        get_macos_appearance_mode() { printf "%s" "$MODE"; }
        defaults() {
            if [[ "$1 $3" == "read AppleInterfaceStyle" ]]; then
                [[ -n "$STYLE" ]] && printf "%s\n" "$STYLE" || return 1
            else
                printf "defaults %s\n" "$*"
            fi
        }
        osascript() { printf "osascript %s\n" "$*"; }
        macos_dispatch_appearance() { printf "dispatch %s\n" "$1"; }
        macos_cycle_appearance
    ' _ "$POWERKIT_ROOT" "$1"
}

@test "macos_cycle_appearance from auto while light forces dark" {
    STYLE="" _cycle_from auto
    assert_success
    assert_output --partial "dark mode to true"
    assert_output --partial "dispatch 1"
}

@test "macos_cycle_appearance from auto while dark forces light" {
    STYLE="Dark" _cycle_from auto
    assert_success
    assert_output --partial "dark mode to false"
    assert_output --partial "dispatch 0"
}

@test "macos_cycle_appearance from forced dark restores light, then returns to auto" {
    STYLE="Dark" _cycle_from dark
    assert_success
    # Restore first: writing the auto key alone leaves the forced appearance on screen
    assert_line --index 0 --partial "dark mode to false"
    assert_line --index 1 --partial "AppleInterfaceStyleSwitchesAutomatically -bool true"
    assert_line --index 2 "dispatch 0"
}

@test "macos_cycle_appearance from forced light restores dark, then returns to auto" {
    STYLE="" _cycle_from light
    assert_success
    assert_line --index 0 --partial "dark mode to true"
    assert_line --index 1 --partial "AppleInterfaceStyleSwitchesAutomatically -bool true"
    assert_line --index 2 "dispatch 1"
}

@test "failed system appearance change does not publish a tmux update" {
    run bash -c '
        source "$1/src/utils/platform.sh"
        is_macos() { return 0; }
        get_macos_appearance_mode() { printf auto; }
        defaults() { return 1; }
        osascript() { return 1; }
        macos_dispatch_appearance() { printf published; }
        macos_cycle_appearance
    ' _ "$POWERKIT_ROOT"
    assert_failure
    refute_output --partial published
}

@test "run_with_timeout stops a slow command without timeout(1) and keeps exit codes" {
    run bash -c '
        source "$1"
        has_cmd() { return 1; }  # force the pure-bash watchdog (stock macOS)
        start=$SECONDS
        out=$(run_with_timeout 1 sleep 10); rc=$?
        printf "slow=%s elapsed_ok=%s\n" "$rc" "$(( SECONDS - start < 4 ))"
        printf "fast=%s\n" "$(run_with_timeout 3 printf ok)"
        run_with_timeout 3 false; printf "false=%s\n" "$?"
    ' _ "$POWERKIT_ROOT/src/utils/platform.sh"
    assert_success
    assert_output $'slow=124 elapsed_ok=1\nfast=ok\nfalse=1'
}
