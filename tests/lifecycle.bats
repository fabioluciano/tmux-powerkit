#!/usr/bin/env bats

load './helpers/test_helper.bash'

setup() {
    setup_test_root
}

@test "lifecycle payload has exactly five unit-separator fields" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        value=$(_build_plugin_output "i" $'"'"'text\nmore\x1f'"'"' active good)
        IFS=$'"'"'\x1f'"'"' read -r icon content state health stale <<<"$value"
        printf "%s|%s|%s|%s|%s" "$icon" "$content" "$state" "$health" "$stale"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "i|text more |active|good|0"
}

@test "lifecycle rejects invalid output enums" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _validate_plugin_output_values bogus good conditional
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

# =============================================================================
# is_plugin_hidden_by_presence
# =============================================================================

@test "is_plugin_hidden_by_presence conditional+inactive returns 0 (hidden)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        is_plugin_hidden_by_presence "conditional" "inactive"
    ' _ "$POWERKIT_ROOT"
    assert_success
}

@test "is_plugin_hidden_by_presence always+inactive returns 1 (visible)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        is_plugin_hidden_by_presence "always" "inactive"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "is_plugin_hidden_by_presence conditional+active returns 1 (visible)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        is_plugin_hidden_by_presence "conditional" "active"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "is_plugin_hidden_by_presence always+active returns 1 (visible)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        is_plugin_hidden_by_presence "always" "active"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "is_plugin_hidden_by_presence conditional+degraded returns 1 (visible)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        is_plugin_hidden_by_presence "conditional" "degraded"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "is_plugin_hidden_by_presence conditional+failed returns 1 (visible)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        is_plugin_hidden_by_presence "conditional" "failed"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

# =============================================================================
# _validate_plugin_output_values
# =============================================================================

@test "_validate_plugin_output_values accepts active+ok+always" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _validate_plugin_output_values "active" "ok" "always"
    ' _ "$POWERKIT_ROOT"
    assert_success
}

@test "_validate_plugin_output_values accepts all valid states" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _validate_plugin_output_values "active" "good" "conditional" && \
        _validate_plugin_output_values "inactive" "info" "conditional" && \
        _validate_plugin_output_values "degraded" "warning" "always" && \
        _validate_plugin_output_values "failed" "error" "always"
    ' _ "$POWERKIT_ROOT"
    assert_success
}

@test "_validate_plugin_output_values rejects invalid state" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _validate_plugin_output_values "bogus" "ok" "always"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "_validate_plugin_output_values rejects invalid health" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _validate_plugin_output_values "active" "bogus" "always"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "_validate_plugin_output_values rejects invalid presence" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _validate_plugin_output_values "active" "ok" "bogus"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

# =============================================================================
# _build_plugin_output
# =============================================================================

@test "_build_plugin_output with stale=1 outputs 5th field as 1" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        value=$(_build_plugin_output "icon" "text" "active" "warning" 1)
        IFS=$'"'"'\x1f'"'"' read -r icon content state health stale <<<"$value"
        printf "%s|%s|%s|%s|%s" "$icon" "$content" "$state" "$health" "$stale"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "icon|text|active|warning|1"
}

@test "_build_plugin_output with default stale outputs 5th field as 0" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        value=$(_build_plugin_output "icon" "text" "active" "ok")
        IFS=$'"'"'\x1f'"'"' read -r icon content state health stale <<<"$value"
        printf "%s|%s|%s|%s|%s" "$icon" "$content" "$state" "$health" "$stale"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "icon|text|active|ok|0"
}

@test "_build_plugin_output sanitizes newlines in content" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        value=$(_build_plugin_output "i" $'"'"'line1\nline2'"'"' "active" "ok")
        IFS=$'"'"'\x1f'"'"' read -r icon content state health stale <<<"$value"
        printf "%s|%s|%s|%s|%s" "$icon" "$content" "$state" "$health" "$stale"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "i|line1 line2|active|ok|0"
}
@test "Git collection keeps two explicit pane contexts separate" {
    local first="$BATS_TEST_TMPDIR/first repo" second="$BATS_TEST_TMPDIR/second repo"
    git init -q -b first "$first"
    git init -q -b second "$second"

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        tmux() {
            case "$*" in
                *"-t %101"*pane_current_path*) printf "%s" "$first_repo" ;;
                *"-t %202"*pane_current_path*) printf "%s" "$second_repo" ;;
                *) return 1 ;;
            esac
        }
        first_repo="$1" second_repo="$2"
        for pane in %101 %202 %101; do
            value=$(collect_plugin_render_data git "$pane") || exit 1
            IFS=$'"'"'\x1f'"'"' read -r _ content _ <<<"$value"
            printf "%s\n" "$content"
        done
    ' _ "$first" "$second"
    assert_success
    assert_output $'first\nsecond\nfirst'
}

@test "Failed refreshes keep stale data only until the last success expires" {
    mkdir -p "$BATS_TEST_TMPDIR/src/plugins"
    cat >"$BATS_TEST_TMPDIR/src/plugins/expiry.sh" <<'PLUGIN'
plugin_collect() { [[ ! -e "$BATS_TEST_TMPDIR/collection_failed" ]]; }
plugin_get_state() { printf active; }
plugin_get_presence() { printf always; }
plugin_get_health() { printf ok; }
plugin_get_icon() { printf icon; }
plugin_render() { printf sample; }
PLUGIN

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        POWERKIT_ROOT="$BATS_TEST_TMPDIR"
        get_tmux_option() { [[ "$1" == @powerkit_lazy_loading ]] && printf false || printf "%s" "$2"; }
        show_collection() {
            local value status=0
            value=$(collect_plugin_render_data expiry) || status=$?
            printf "%s:%s\n" "$status" "${value//$'"'"'\x1f'"'"'/|}"
        }
        show_collection
        touch "$BATS_TEST_TMPDIR/collection_failed"
        touch -t 202001020000 "$_CACHE_DIR/plugin_expiry_data"
        collected=$(_file_mtime "$_CACHE_DIR/plugin_expiry_data")
        _CYCLE_TIMESTAMP=$((collected + 3600))
        show_collection
        _CYCLE_TIMESTAMP=$((collected + 86400))
        show_collection
        _CYCLE_TIMESTAMP=$((collected + 86401))
        show_collection
        rm "$BATS_TEST_TMPDIR/collection_failed"
        # The failure marker was written just now; retries wait for the TTL.
        _CYCLE_TIMESTAMP=$((EPOCHSECONDS + 3600))
        show_collection
    '
    assert_success
    assert_output $'0:icon|sample|active|ok|0\n0:icon|sample|active|ok|1\n0:icon|sample|active|ok|1\n1:HIDDEN\n0:icon|sample|active|ok|0'
}

@test "External plugins run in a bounded child shell" {
    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        secret=kept
        a=$(collect_external_plugin_render_data q1 "external(\"i\"|\"say '"'"'hi'"'"' \$(printf ok)\"|\"\"|\"\"|\"60\")")
        b=$(collect_external_plugin_render_data q2 "external(\"i\"|\"\$(secret=lost; sleep 9)\"|\"\"|\"\"|\"60\")")
        IFS=$'"'"'\x1f'"'"' read -r _ ca _ <<<"$a"
        IFS=$'"'"'\x1f'"'"' read -r _ cb _ <<<"$b"
        printf "%s\n%s\n%s\n" "$ca" "$cb" "$secret"
    '
    assert_success
    assert_line --index 0 "say 'hi' ok"
    assert_line --index 1 '$(secret=lost; sleep 9)'
    assert_line --index 2 'kept'
}
