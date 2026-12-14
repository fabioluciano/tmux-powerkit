#!/usr/bin/env bash
# =============================================================================
# PowerKit Core: Lifecycle Manager
# Description: Manages plugin lifecycle phases
# =============================================================================

# Source guard
POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/core/guard.sh"
source_guard "lifecycle" && return 0

. "${POWERKIT_ROOT}/src/core/logger.sh"
. "${POWERKIT_ROOT}/src/core/datastore.sh"
. "${POWERKIT_ROOT}/src/core/options.sh"
. "${POWERKIT_ROOT}/src/core/cache.sh"

# =============================================================================
# Plugin Context
# =============================================================================

# Pane the current render is for, and each pane's directory once resolved
declare -g _CURRENT_PANE_ID=""
declare -gA _CONTEXT_PANE_PATHS=()

# Plugins that implement plugin_should_be_active() for pane/dynamic context checks
declare -gA _PLUGINS_WITH_CONTEXT_CHECK=([git]=1 [terraform]=1)

# =============================================================================
# Visibility Helpers
# =============================================================================

# Check if plugin should be hidden based on presence mode and state
# Centralizes the visibility logic used in multiple places (DRY principle)
# Usage: is_plugin_hidden_by_presence "presence" "state"
# Returns: 0 if hidden, 1 if visible
is_plugin_hidden_by_presence() {
    local presence="$1"
    local state="$2"
    [[ "$presence" == "conditional" && "$state" == "inactive" ]]
}

# Check plugin visibility using context (plugin_should_be_active)
# Must be called AFTER plugin is sourced and options declared
# Usage: _check_plugin_context_visibility
# Returns: 0 if visible, 1 if hidden
_check_plugin_context_visibility() {
    local presence
    presence=$(plugin_get_presence 2>/dev/null || echo "always")

    # For conditional plugins, check plugin_should_be_active if defined
    if [[ "$presence" == "conditional" ]]; then
        if declare -F plugin_should_be_active &>/dev/null; then
            plugin_should_be_active || return 1
        fi
    fi

    return 0
}

# Get plugin icon with fallback to default option
# Must be called AFTER plugin is sourced and options declared
# Usage: icon=$(_get_plugin_icon)
_get_plugin_icon() {
    if declare -F plugin_get_icon &>/dev/null; then
        plugin_get_icon
    else
        get_option "icon" 2>/dev/null || echo ""
    fi
}

# Get plugin cache TTL with fallback to default
# Must be called AFTER plugin is sourced and options declared
# Usage: ttl=$(_get_plugin_cache_ttl)
_get_plugin_cache_ttl() {
    local ttl
    ttl=$(get_option "cache_ttl" 2>/dev/null || echo 30)

    # Battery saver multiplier
    if is_battery_saver_active; then
        # Double TTL when on battery (minimum 10s)
        ((ttl = ttl * 2))
        ((ttl < 10)) && ttl=10
    fi

    printf '%s' "$ttl"
}

# =============================================================================
# Lazy Loading: Background Refresh Functions
# =============================================================================

_build_plugin_output() {
    local icon="$1"
    local content="$2"
    local state="$3"
    local health="$4"
    local stale="${5:-0}"
    local delim=$'\x1f'
    local safe_content="${content//${delim}/ }"
    local safe_icon="${icon//${delim}/ }"

    safe_content="${safe_content//$'\n'/ }"
    printf '%s%s%s%s%s%s%s%s%s' "$safe_icon" "$delim" "$safe_content" "$delim" "$state" "$delim" "$health" "$delim" "$stale"
}

_validate_plugin_output_values() {
    local state="$1"
    local health="$2"
    local presence="$3"

    is_valid_state "$state" && is_valid_health "$health" && is_valid_presence "$presence"
}

# Resolve the directory of the pane being rendered, once per pane and process.
# Call it in the parent shell so the subshells that collect plugins inherit it.
resolve_context_pane_path() {
    local key="${_CURRENT_PANE_ID:-active}"
    [[ -n "${_CONTEXT_PANE_PATHS[$key]+x}" ]] && return 0
    # shellcheck disable=SC2086 # -t and its value are two words on purpose
    _CONTEXT_PANE_PATHS["$key"]=$(tmux display-message -p ${_CURRENT_PANE_ID:+-t "$_CURRENT_PANE_ID"} '#{pane_current_path}' 2>/dev/null)
}

# Directory that context-sensitive plugins (git, terraform) report on
_get_context_pane_path() {
    resolve_context_pane_path
    printf '%s' "${_CONTEXT_PANE_PATHS[${_CURRENT_PANE_ID:-active}]}"
}

# Cache key suffix that keeps one directory's data from showing in another
_plugin_cache_context_suffix() {
    [[ -v _PLUGINS_WITH_CONTEXT_CHECK[$1] ]] || return 0
    printf '_ctx_%s' "$(string_hash "$(_get_context_pane_path)")"
}

# Set the stale field (5th) of the lifecycle payload held in the named variable
_mark_plugin_output_stale() {
    local -n _mpos_ref="$1"
    local delim=$'\x1f'
    if [[ "$_mpos_ref" == *"$delim"*"$delim"*"$delim"*"$delim"* ]]; then
        _mpos_ref="${_mpos_ref%"$delim"*}${delim}1"
    else
        _mpos_ref+="${delim}1"
    fi
}

# Spawn background refresh for a plugin
# Uses lock file to prevent concurrent refreshes
# Usage: _spawn_plugin_refresh "plugin_name" "cache_key" "ttl_cache_key"
_spawn_plugin_refresh() {
    local name="$1"
    local cache_key="$2"
    local ttl_cache_key="$3"
    local lock_dir="${_CACHE_DIR}/.lock_${cache_key}"

    # Hand the job the directory this cache key was computed for: the pane may
    # have moved on by the time the job runs.
    local pane_path=""
    [[ -v _PLUGINS_WITH_CONTEXT_CHECK[$name] ]] && pane_path=$(_get_context_pane_path)

    # Atomic lock acquisition via mkdir
    if ! mkdir "$lock_dir" 2>/dev/null; then
        local lock_age now
        now=$(_get_now)
        lock_age=$((now - $(_file_mtime "$lock_dir" 2>/dev/null || echo 0)))
        if ((lock_age > 60)); then
            rmdir "$lock_dir" 2>/dev/null || true
            mkdir "$lock_dir" 2>/dev/null || return 0
        else
            return 0
        fi
    fi

    # Spawn background process using bash explicitly
    # Pass all needed variables as arguments to avoid subshell issues
    bash -c '
        name="$1"
        lock_dir="$2"
        POWERKIT_ROOT="$3"
        cache_key="$4"
        ttl_cache_key="$5"
        pane_id="$6"
        export POWERKIT_ROOT

        # Cleanup lock on exit
        trap "rmdir \"$lock_dir\" 2>/dev/null || true" EXIT

        plugin_file="${POWERKIT_ROOT}/src/plugins/${name}.sh"
        [[ ! -f "$plugin_file" ]] && exit 1

        # Source bootstrap (auto-loads core + utils modules)
        . "${POWERKIT_ROOT}/src/core/bootstrap.sh"

        # Set plugin context
        _set_plugin_context "$name"
        _CURRENT_PANE_ID="$pane_id"
        [[ -n "$7" ]] && _CONTEXT_PANE_PATHS["${pane_id:-active}"]="$7"

        # Source plugin
        . "$plugin_file"

        # Declare options
        declare -F plugin_declare_options &>/dev/null && plugin_declare_options

        # Check dependencies
        if declare -F plugin_check_dependencies &>/dev/null && ! plugin_check_dependencies; then
            cache_clear "${cache_key}_failed"
            cache_set "$cache_key" "HIDDEN"
            cache_set "$ttl_cache_key" "${_DEFAULT_CACHE_TTL_LONG:-3600}"
            exit 0
        fi

        # Collect data
        plugin_data_clear
        if ! plugin_collect; then
            cache_set "${cache_key}_failed" "1"
            exit 1
        fi

        # Get state
        state=$(plugin_get_state)

        # Check visibility using unified helper
        presence=$(plugin_get_presence)
        if is_plugin_hidden_by_presence "$presence" "$state"; then
            cache_clear "${cache_key}_failed"
            cache_set "$cache_key" "HIDDEN"
            exit 0
        fi

        # Get health
        if ! declare -F plugin_get_health &>/dev/null; then
            printf "failed"
            exit 1
        fi
        health=$(plugin_get_health)

        _validate_plugin_output_values "$state" "$health" "$presence" || exit 1

        # Get icon
        if ! declare -F plugin_get_icon &>/dev/null; then
            printf "failed"
            exit 1
        fi
        icon=$(plugin_get_icon)

        # Get content
        content=$(plugin_render)

        output=$(_build_plugin_output "$icon" "$content" "$state" "$health")

        cache_clear "${cache_key}_failed"
        cache_set "$cache_key" "$output"

        # Cache TTL
        ttl=$(_get_plugin_cache_ttl)
        cache_set "$ttl_cache_key" "$ttl"
    ' _ "$name" "$lock_dir" "$POWERKIT_ROOT" "$cache_key" "$ttl_cache_key" "$_CURRENT_PANE_ID" "$pane_path" &>/dev/null &
    disown
}

# Synchronous plugin collection (blocking)
# Usage: _collect_plugin_sync "plugin_name" "plugin_file" "cache_key" "ttl_cache_key"
_collect_plugin_sync() {
    local name="$1"
    local plugin_file="$2"
    local cache_key="$3"
    local ttl_cache_key="$4"

    # Source plugin
    # shellcheck disable=SC1090
    . "$plugin_file"

    # Check dependencies (calls require_macos_binary for macOS plugins)
    if declare -F plugin_check_dependencies &>/dev/null; then
        if ! plugin_check_dependencies; then
            # Dependencies not met - return HIDDEN and cache it with long TTL
            cache_set "$cache_key" "HIDDEN"
            cache_set "$ttl_cache_key" "${_DEFAULT_CACHE_TTL_LONG:-3600}"
            printf 'HIDDEN'
            return 0
        fi
    fi

    # Declare options
    declare -F plugin_declare_options &>/dev/null && plugin_declare_options

    # Get and cache TTL
    local ttl
    ttl=$(_get_plugin_cache_ttl)
    cache_set "$ttl_cache_key" "$ttl"

    # Collect data
    plugin_data_clear
    if ! plugin_collect; then
        # Keep the last good data (its mtime stays the time of the last success)
        # and record the failed attempt, so retries are paced like a TTL.
        cache_set "${cache_key}_failed" "1"
        local existing_cache
        existing_cache=$(cache_get "$cache_key" "${_DEFAULT_CACHE_TTL_DAY:-86400}" 2>/dev/null)
        if [[ -n "$existing_cache" && "$existing_cache" != "HIDDEN" ]]; then
            _mark_plugin_output_stale existing_cache
            printf '%s' "$existing_cache"
            return 0
        fi
        # Nothing recent enough to show (but don't cache HIDDEN on failure)
        printf 'HIDDEN'
        return 1
    fi

    # Get state
    local state
    state=$(plugin_get_state)

    # Check visibility using unified helper
    local presence
    presence=$(plugin_get_presence)
    if is_plugin_hidden_by_presence "$presence" "$state"; then
        cache_set "$cache_key" "HIDDEN"
        printf 'HIDDEN'
        return 0
    fi

    # Get health
    if ! declare -F plugin_get_health &>/dev/null; then
        printf 'failed'
        return 1
    fi
    local health
    health=$(plugin_get_health)

    if ! _validate_plugin_output_values "$state" "$health" "$presence"; then
        printf 'failed'
        return 1
    fi

    # Get icon
    if ! declare -F plugin_get_icon &>/dev/null; then
        printf 'failed'
        return 1
    fi
    local icon
    icon=$(plugin_get_icon)

    # Get content
    local content
    content=$(plugin_render)

    local output
    output=$(_build_plugin_output "$icon" "$content" "$state" "$health")

    # Clear stale failure marker and cache fresh output
    cache_clear "${cache_key}_failed"
    cache_set "$cache_key" "$output"
    printf '%s' "$output"
}

# =============================================================================
# Plugin Data Collection (for renderer)
# =============================================================================

# Collect all data needed for rendering a plugin
# Uses cache when available, collects fresh data when needed
# Implements Stale-While-Revalidate pattern for non-blocking updates
#
# Usage: collect_plugin_render_data "plugin_name"
#
# OUTPUT FORMAT (5 fields, Unit Separator delimited):
#   "icon<US>content<US>state<US>health<US>stale"
#   - icon: Plugin icon character
#   - content: Rendered text from plugin_render()
#   - state: inactive|active|degraded|failed
#   - health: ok|good|info|warning|error
#   - stale: 0=fresh data, 1=cached/stale data
#   - Returns "HIDDEN" if plugin not visible
#
# STALE-WHILE-REVALIDATE PATTERN:
#   Cache State        | Age              | Behavior                    | stale
#   -------------------|------------------|-----------------------------|---------
#   FRESH              | age ≤ TTL        | Return cache immediately    | 0
#   STALE              | TTL < age ≤ TTL×3| Return cache + bg refresh   | 1
#   VERY OLD           | age > TTL×3      | Synchronous collection      | 0
#   MISSING            | no cache         | Synchronous collection      | 0
#   COLLECTION FAILED  | any              | Return previous cache       | 1
#
# VISUAL INDICATION:
#   When stale=1, renderer applies @powerkit_stale_color_variant (default: -darker)
#   to background colors, providing visual feedback that cached data is displayed.
#
# NOTE: Colors are NOT resolved here - that's the renderer's responsibility
#       per the contract separation (lifecycle = data, renderer = UI)
collect_plugin_render_data() {
    local name="$1"
    # Scoped to this call: callees and plugins read the pane through it
    local _CURRENT_PANE_ID="${2:-$_CURRENT_PANE_ID}"

    [[ "$name" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1

    local plugin_file="${POWERKIT_ROOT}/src/plugins/${name}.sh"
    [[ ! -f "$plugin_file" ]] && return 1

    _set_plugin_context "$name"

    # Cache keys (scoped by pane directory for context-sensitive plugins)
    local ctx_suffix
    ctx_suffix=$(_plugin_cache_context_suffix "$name")
    local cache_key="plugin_${name}${ctx_suffix}_data"
    local ttl_cache_key="plugin_${name}${ctx_suffix}_ttl"

    # Get TTL (use cached value to avoid sourcing plugin just for TTL)
    local ttl
    ttl=$(cache_get "$ttl_cache_key" 86400 2>/dev/null) || ttl="${_DEFAULT_CACHE_TTL_SHORT:-30}"

    # Get cache file info directly (avoid cache_get overhead for age calculation)
    local cache_file="${_CACHE_DIR}/${cache_key}"
    local fail_file="${cache_file}_failed"
    local cache_age=-1
    local cached_data=""

    if [[ -f "$cache_file" ]]; then
        local now mtime
        now=$(_get_now)
        mtime=$(_file_mtime "$cache_file")
        cache_age=$((now - mtime))
        cached_data=$(<"$cache_file")
    fi

    # attempt_age paces refreshes. After a failed refresh it is the age of the
    # failure marker, while the data keeps the age of the last success.
    local attempt_age=$cache_age
    if [[ $cache_age -ge 0 && -f "$fail_file" ]]; then
        attempt_age=$((now - $(_file_mtime "$fail_file")))
        if ((cache_age > ${_DEFAULT_CACHE_TTL_DAY:-86400})); then
            cached_data="HIDDEN" # too old to show; the marker still paces retries
        elif [[ -n "$cached_data" && "$cached_data" != "HIDDEN" ]]; then
            _mark_plugin_output_stale cached_data
        fi
    fi

    # =========================================================================
    # LAZY LOADING DECISION LOGIC
    # =========================================================================

    # Check if lazy loading is enabled
    local lazy_loading
    lazy_loading=$(get_tmux_option "@powerkit_lazy_loading" "${POWERKIT_DEFAULT_LAZY_LOADING:-true}")

    if [[ "$lazy_loading" != "true" ]]; then
        # Lazy loading disabled - use original behavior
        if [[ $attempt_age -ge 0 && $attempt_age -le $ttl && -n "$cached_data" ]]; then
            printf '%s' "$cached_data"
            return 0
        fi
        _collect_plugin_sync "$name" "$plugin_file" "$cache_key" "$ttl_cache_key"
        return
    fi

    # FRESH: age <= TTL → return cache immediately
    if [[ $attempt_age -ge 0 && $attempt_age -le $ttl && -n "$cached_data" ]]; then
        # For plugins with dynamic context checks (e.g. git, terraform, docker, swap), verify visibility
        if [[ "$cached_data" != "HIDDEN" && -v _PLUGINS_WITH_CONTEXT_CHECK[$name] ]]; then
            clear_options_cache "$name" 2>/dev/null || true
            # shellcheck disable=SC1090
            . "$plugin_file"
            declare -F plugin_declare_options &>/dev/null && plugin_declare_options

            # Use unified visibility check
            if ! _check_plugin_context_visibility; then
                printf 'HIDDEN'
                return 0
            fi
        fi

        printf '%s' "$cached_data"
        return 0
    fi

    # Get stale multiplier
    local stale_multiplier
    stale_multiplier=$(get_tmux_option "@powerkit_stale_multiplier" "${POWERKIT_DEFAULT_STALE_MULTIPLIER:-3}")
    local stale_limit=$((ttl * stale_multiplier))

    # STALE WINDOW: TTL < age <= TTL*multiplier → return cache + background refresh.
    # Natural aging does not set the stale flag; only a failed refresh does.
    if [[ $attempt_age -gt $ttl && $attempt_age -le $stale_limit && -n "$cached_data" ]]; then
        # For plugins with dynamic context checks, verify visibility before refresh
        if [[ -v _PLUGINS_WITH_CONTEXT_CHECK[$name] ]]; then
            clear_options_cache "$name" 2>/dev/null || true
            # shellcheck disable=SC1090
            . "$plugin_file"
            declare -F plugin_declare_options &>/dev/null && plugin_declare_options

            # Use unified visibility check
            if ! _check_plugin_context_visibility; then
                _spawn_plugin_refresh "$name" "$cache_key" "$ttl_cache_key"
                printf 'HIDDEN'
                return 0
            fi
        fi

        _spawn_plugin_refresh "$name" "$cache_key" "$ttl_cache_key"
        printf '%s' "$cached_data"
        return 0
    fi

    # VERY OLD or MISSING: collect synchronously (blocking)
    _collect_plugin_sync "$name" "$plugin_file" "$cache_key" "$ttl_cache_key"
}

# =============================================================================
# External Plugin Data Collection
# =============================================================================

# Collect render data for external plugin
# Returns data in same format as regular plugins: icon<US>content<US>state<US>health<US>stale
# Also returns accent colors via global variables for renderer to use
#
# Usage: collect_external_plugin_render_data "external_id" "spec"
# Sets: _EXTERNAL_ACCENT, _EXTERNAL_ACCENT_ICON (global vars for renderer)
collect_external_plugin_render_data() {
    local id="$1"
    local spec="$2"

    # Parse external plugin format: external("icon"|"content"|"accent"|"accent_icon"|"ttl")
    local icon="" content="" accent="" accent_icon="" ttl=""

    if [[ "$spec" =~ external\(\"([^\"]*)\"\|\"([^\"]*)\"\|\"([^\"]*)\"\|\"([^\"]*)\"\|\"([^\"]*)\"\) ]]; then
        icon="${BASH_REMATCH[1]}"
        content="${BASH_REMATCH[2]}"
        accent="${BASH_REMATCH[3]:-ok-base}"
        accent_icon="${BASH_REMATCH[4]:-ok-base-lighter}"
        ttl="${BASH_REMATCH[5]:-60}"
    else
        log_warn "lifecycle" "Invalid external plugin format: $spec"
        return 1
    fi

    # Cache key for this external plugin
    local cache_key="external_${id}_data"

    # Check cache - try to get cached data within TTL
    local cached_data=""
    if cached_data=$(cache_get "$cache_key" "$ttl"); then
        # Cache hit - return cached data
        printf '%s' "$cached_data"
        return 0
    fi

    # Execute content command if it looks like a command
    local output=""
    if [[ ("$content" == "\$("* || "$content" == "#("*) && "$content" == *")" ]]; then
        # Pure command: strip the wrapper and execute directly.
        # Avoids re-quoting the command, so embedded quotes work as written.
        local cmd="${content#\$(}"
        cmd="${cmd#\#(}"
        cmd="${cmd%\)}"
        # Own shell + time limit: a slow or hostile command cannot stall the
        # render or overwrite PowerKit's own variables.
        output=$(run_with_timeout 5 bash -c "$cmd" 2>/dev/null) || output="$content"
    elif [[ "$content" == *'$('* || "$content" == *'#('* ]]; then
        # Command substitution embedded in text - expand it
        local cmd="${content}"
        # Convert #(...) to $(...) for eval
        cmd="${cmd//#\(/\$(}"
        # Expand the text once, like a double-quoted string, in a child shell.
        output=$(run_with_timeout 5 bash -c 'eval "cat <<__POWERKIT_EXT__
$1
__POWERKIT_EXT__"' _ "$cmd" 2>/dev/null) || output="$content"
    else
        output="$content"
    fi

    # Build output in standard format: icon<US>content<US>state<US>health<US>stale<US>accent<US>accent_icon
    # We add accent and accent_icon as extra fields for external plugins
    local _delim=$'\x1f'
    # Escape US and newline in content and icon
    local safe_content="${output//$_delim/ }"
    safe_content="${safe_content//$'\n'/ }"
    local safe_icon="${icon//$_delim/ }"
    local result="${safe_icon}${_delim}${safe_content}${_delim}active${_delim}ok${_delim}0${_delim}${accent}${_delim}${accent_icon}"

    # Cache the result using cache API
    cache_set "$cache_key" "$result"

    printf '%s' "$result"
}
