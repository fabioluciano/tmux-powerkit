#!/usr/bin/env bats

load './helpers/test_helper.bash'

setup() {
    setup_test_root
}

@test "lifecycle payload preserves tmux-looking plugin text literally" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/core/lifecycle.sh"
        _build_plugin_output i "#[fg=red] #{session_name} #(uname)" active ok
    ' _ "$POWERKIT_ROOT"
    assert_success
    [[ "$output" == *'#[fg=red] #{session_name} #(uname)'* ]]
}

@test "powerkit-render isolates cached output by pane_id" {
    export XDG_CACHE_HOME="$BATS_TEST_TMPDIR/cache"
    run bash -c '
        unset TMUX
        source "$1/src/core/bootstrap.sh"
        cache_set "rendered_right__%1__catppuccin__mocha" "pane-one"
        cache_set "rendered_right__%2__catppuccin__mocha" "pane-two"
        out1=$("$1/bin/powerkit-render" right "%1")
        out2=$("$1/bin/powerkit-render" right "%2")
        printf "%s|%s" "$out1" "$out2"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "pane-one|pane-two"
}
