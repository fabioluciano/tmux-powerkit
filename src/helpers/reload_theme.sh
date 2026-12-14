#!/usr/bin/env bash
# Helper script to reload theme after selection

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

# Bootstrap minimal to get functions
. "${POWERKIT_ROOT}/src/core/bootstrap.sh"
powerkit_bootstrap_minimal

# Delete all theme caches (files and in-memory cache)
cache_clear_prefix "theme_colors__"
cache_clear "current_theme"

# CRITICAL: Clear in-memory global variables that cause fast-path to skip reload
unset _CURRENT_THEME
unset _CURRENT_VARIANT
unset _CURRENT_THEME_PATH
# shellcheck disable=SC2034  # Variables used by bootstrap/theme system
declare -gA THEME_COLORS=()
# shellcheck disable=SC2034
declare -gA _COLOR_VARIANTS=()
# NOW do full bootstrap (will load theme fresh from file)
powerkit_bootstrap

# Render everything
. "${POWERKIT_ROOT}/src/renderer/renderer.sh"
render_all

# Force tmux to refresh
tmux refresh-client -S
