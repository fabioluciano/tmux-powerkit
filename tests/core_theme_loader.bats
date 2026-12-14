#!/usr/bin/env bats
# =============================================================================
# BATS tests for src/core/theme_loader.sh
# Covers: _expand_path, list_themes, list_variants, list_all_themes,
#         load_theme, is_theme_loaded, get_current_theme, reload_theme,
#         get_theme_name, get_theme_variant, load_powerkit_theme
# =============================================================================

load './helpers/test_helper.bash'

setup() {
    setup_test_root
    unset TMUX
}

write_custom_theme() {
    cp "$POWERKIT_ROOT/src/themes/catppuccin/mocha.sh" "$1"
    printf '\nTHEME_COLORS[statusbar-bg]="%s"\n' "$2" >> "$1"
}

print_theme() {
    bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh" || exit
        _TMUX_OPTIONS_CACHE[@powerkit_custom_theme_path]="$1"
        load_theme custom local || exit
        printf "%s %s\n" "$(get_current_theme)" "$(get_powerkit_color statusbar-bg)"
    ' _ "$1"
}

# =============================================================================
# _expand_path
# =============================================================================

@test "_expand_path tilde expands to HOME directory" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        _expand_path "~"
    ' _ "$POWERKIT_ROOT"
    assert_success
    [[ "$output" == "$HOME" ]]
}

@test "_expand_path tilde with subpath expands correctly" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        _expand_path "~/.config"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "${HOME}/.config"
}

@test "_expand_path absolute path returned unchanged" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        _expand_path "/tmp/test"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "/tmp/test"
}

@test "_expand_path empty string returns empty" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        _expand_path ""
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output ""
}

# =============================================================================
# list_themes
# =============================================================================

@test "list_themes returns non-empty list including catppuccin" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        list_themes
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "catppuccin"
}

@test "list_themes returns multiple themes (at least 30)" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        list_themes | wc -l | tr -d " "
    ' _ "$POWERKIT_ROOT"
    assert_success
    # Should have at least 30 themes
    [[ $output -ge 30 ]]
}

# =============================================================================
# list_variants
# =============================================================================

@test "list_variants catppuccin returns mocha, macchiato, frappe, latte" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        list_variants "catppuccin"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "mocha"
    assert_output --partial "latte"
}

@test "list_variants tokyo-night returns night, storm, day" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        list_variants "tokyo-night"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "night"
    assert_output --partial "storm"
    assert_output --partial "day"
}

@test "list_variants nonexistent theme returns empty" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        list_variants "nonexistent_theme_xyz"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output ""
}

# =============================================================================
# list_all_themes
# =============================================================================

@test "list_all_themes returns non-empty combinations" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        list_all_themes
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "catppuccin/mocha"
    assert_output --partial "tokyo-night/night"
}

# =============================================================================
# load_theme
# =============================================================================

@test "load_theme catppuccin mocha succeeds and populates THEME_COLORS" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        load_theme "catppuccin" "mocha" 2>/dev/null
        printf "%s" "${#THEME_COLORS[@]}"
    ' _ "$POWERKIT_ROOT"
    assert_success
    # Should have at least 10 theme colors defined
    [[ $output -ge 10 ]]
}

@test "load_theme nonexistent falls back to default" {
    run print_theme "$BATS_TEST_TMPDIR/missing.sh"
    assert_success
    assert_output "catppuccin/mocha #313244"

    write_custom_theme "$BATS_TEST_TMPDIR/missing.sh" '#123456'
    run print_theme "$BATS_TEST_TMPDIR/missing.sh"
    assert_success
    assert_output "custom/local #123456"
}

@test "load_theme follows a custom path change in the same shell" {
    write_custom_theme "$BATS_TEST_TMPDIR/first.sh" '#123456'
    write_custom_theme "$BATS_TEST_TMPDIR/second.sh" '#abcdef'
    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh" || exit
        _TMUX_OPTIONS_CACHE[@powerkit_custom_theme_path]="$1"
        load_theme custom local || exit
        _TMUX_OPTIONS_CACHE[@powerkit_custom_theme_path]="$2"
        load_theme custom local || exit
        get_powerkit_color statusbar-bg
    ' _ "$BATS_TEST_TMPDIR/first.sh" "$BATS_TEST_TMPDIR/second.sh"
    assert_success
    assert_output '#abcdef'
}

@test "a fresh process ignores an invalid changed palette and caches the fallback identity" {
    local path="$BATS_TEST_TMPDIR/custom.sh"
    write_custom_theme "$path" '#123456'
    run print_theme "$path"
    assert_success
    assert_output 'custom/local #123456'

    write_custom_theme "$path" 'not-a-color'
    run print_theme "$path"
    assert_success
    assert_output 'catppuccin/mocha #313244'

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh" || exit
        load_powerkit_theme || exit
        get_current_theme
    '
    assert_success
    assert_output 'catppuccin/mocha'
}

@test "load_theme follows symlink target change in the same shell" {
    write_custom_theme "$BATS_TEST_TMPDIR/target_a.sh" '#112233'
    write_custom_theme "$BATS_TEST_TMPDIR/target_b.sh" '#445566'
    local link="$BATS_TEST_TMPDIR/current.sh"
    ln -sf "$BATS_TEST_TMPDIR/target_a.sh" "$link"

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh" || exit
        _TMUX_OPTIONS_CACHE[@powerkit_custom_theme_path]="$1"
        load_theme custom local || exit
        ln -sf "$3" "$1" || exit
        load_theme custom local || exit
        get_powerkit_color statusbar-bg
    ' _ "$link" "$BATS_TEST_TMPDIR/target_a.sh" "$BATS_TEST_TMPDIR/target_b.sh"
    assert_success
    assert_output '#445566'
}

@test "load_theme rejects palette missing a required key and falls back" {
    local path="$BATS_TEST_TMPDIR/missing_key.sh"
    write_custom_theme "$path" '#123456'
    printf "\nunset 'THEME_COLORS[message-fg]'\n" >> "$path"

    run print_theme "$path"
    assert_success
    assert_output 'catppuccin/mocha #313244'
}
# =============================================================================
# is_theme_loaded
# =============================================================================

@test "is_theme_loaded returns 1 before loading any theme" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        is_theme_loaded
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "is_theme_loaded returns 0 after loading a theme" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        load_theme "catppuccin" "mocha" 2>/dev/null
        is_theme_loaded
    ' _ "$POWERKIT_ROOT"
    assert_success
}

# =============================================================================
# get_current_theme
# =============================================================================

@test "get_current_theme returns theme/variant after load" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        load_theme "tokyo-night" "storm" 2>/dev/null
        get_current_theme
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "tokyo-night/storm"
}

# =============================================================================
# get_theme_name / get_theme_variant
# =============================================================================

@test "get_theme_name returns theme name" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        load_theme "catppuccin" "latte" 2>/dev/null
        get_theme_name
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "catppuccin"
}

@test "get_theme_variant returns variant name" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        load_theme "catppuccin" "latte" 2>/dev/null
        get_theme_variant
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "latte"
}

# =============================================================================
# reload_theme
# =============================================================================

@test "reload_theme sources an unchanged file and refreshes the persisted palette" {
    local path="$BATS_TEST_TMPDIR/custom.sh"
    write_custom_theme "$path" '#123456'
    printf '\nTHEME_COLORS[statusbar-bg]="${TEST_THEME_BG:-#123456}"\n' >> "$path"
    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh" || exit
        _TMUX_OPTIONS_CACHE[@powerkit_custom_theme_path]="$1"
        load_theme custom local || exit
        TEST_THEME_BG="#abcdef"
        reload_theme || exit
        get_powerkit_color statusbar-bg
    ' _ "$path"
    assert_success
    assert_output '#abcdef'

    run print_theme "$path"
    assert_success
    assert_output 'custom/local #abcdef'
}

# =============================================================================
# get_powerkit_color
# =============================================================================

@test "get_powerkit_color resolves theme color after load" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        load_theme "catppuccin" "mocha" 2>/dev/null
        get_powerkit_color "statusbar-bg"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_regex "$output" '^#[0-9a-f]{6}$'
}
