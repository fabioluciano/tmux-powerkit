#!/usr/bin/env bash
# =============================================================================
# Plugin: github
# Description: Monitor GitHub repositories for issues and PRs
# Dependencies: curl, jq (optional for better parsing), gh CLI (optional)
# =============================================================================

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/contract/plugin_contract.sh"

# =============================================================================
# Plugin Contract: Metadata
# =============================================================================

plugin_get_metadata() {
    metadata_set "id" "github"
    metadata_set "name" "GitHub"
    metadata_set "description" "Monitor GitHub repos for issues and PRs"
}

# =============================================================================
# Plugin Contract: Dependencies
# =============================================================================

plugin_check_dependencies() {
    require_cmd "curl" || return 1
    require_cmd "jq" 1 # Optional but recommended
    return 0
}

# =============================================================================
# Plugin Contract: Options
# =============================================================================

GITHUB_API="https://api.github.com"

# Actions failure alerts: monitored events, and cache keys shared with
# src/helpers/github_actions_selector.sh (the popup reads the same state).
GITHUB_ACTIONS_DEFAULT_EVENTS="push,release,workflow_dispatch,repository_dispatch"
GITHUB_ACTIONS_RUNS_KEY="github_actions_runs"
GITHUB_ACTIONS_NOTIFIED_KEY="github_actions_notified_ids"
GITHUB_ACTIONS_MUTED_KEY="github_actions_muted_ids"
# The runs cache holds state (active failures), not a refreshable value: keep it 30 days.
GITHUB_ACTIONS_STATE_TTL=2592000

plugin_declare_options() {
    # Repository configuration
    declare_option "repos" "string" "" "Comma-separated list of owner/repo"
    declare_option "token" "string" "" "GitHub personal access token"
    declare_option "filter_user" "string" "" "Filter issues/PRs by username"

    # Display options
    declare_option "show_issues" "bool" "true" "Show open issues count"
    declare_option "show_prs" "bool" "true" "Show open PRs count"
    declare_option "format" "string" "detailed" "Format style: simple or detailed"
    declare_option "separator" "string" " | " "Separator between metrics"

    # Icons
    declare_option "icon" "icon" $'\U000F02A4' "Plugin icon"
    declare_option "icon_issue" "icon" $'\U0000F41B' "Issues icon"
    declare_option "icon_pr" "icon" $'\U0000F407' "PR icon"
    declare_option "icon_actions" "icon" $'\U000F0028' "GitHub Actions failure icon"

    # Thresholds
    declare_option "warning_threshold_issues" "number" "10" "Warning when issues exceed threshold"
    declare_option "warning_threshold_prs" "number" "5" "Warning when PRs exceed threshold"

    # Cache
    declare_option "cache_ttl" "number" "300" "Cache duration in seconds"

    # Actions failure alerts
    declare_option "actions_enabled" "bool" "true" "Monitor GitHub Actions workflow failures"
    declare_option "actions_branches" "string" "@default" "Comma-separated branches to monitor; @default = repo default branch"
    declare_option "actions_events" "string" "$GITHUB_ACTIONS_DEFAULT_EVENTS" "Comma-separated workflow run events to monitor"
    declare_option "actions_notification" "string" "tmux" "Failure notification channel: none, tmux, system or both"

    # Keybindings
    declare_option "keybinding_actions" "key" "M-g" "Keybinding for Actions failures popup"
    declare_option "popup_width" "string" "60%" "Popup width"
    declare_option "popup_height" "string" "80%" "Popup height"
}

# =============================================================================
# Plugin Contract: Implementation
# =============================================================================

plugin_get_content_type() { printf 'dynamic'; }
plugin_get_presence() { printf 'conditional'; }

_get_token() {
    local token
    token=$(get_option "token")
    [[ -n "$token" ]] && {
        printf '%s' "$token"
        return 0
    }
    [[ -n "${GITHUB_TOKEN:-}" ]] && {
        printf '%s' "$GITHUB_TOKEN"
        return 0
    }
    [[ -n "${GH_TOKEN:-}" ]] && {
        printf '%s' "$GH_TOKEN"
        return 0
    }
    # Last resort: the gh CLI login (covers keyring-stored tokens).
    has_cmd gh || return 1
    token=$(run_with_timeout 5 gh auth token 2>/dev/null) || return 1
    [[ -n "$token" ]] || return 1
    printf '%s' "$token"
}

# -----------------------------------------------------------------------------
# Actions boundary helpers (pure: no tmux, network or cache access)
# -----------------------------------------------------------------------------

# CSV -> one trimmed, de-duplicated item per line. Items not matching the
# regex $2 are dropped, never kept, so a typo narrows monitoring instead of
# widening it.
_csv_items() {
    local item
    local -a items
    local -A seen=()
    IFS=',' read -ra items <<<"$1"
    for item in "${items[@]}"; do
        item=$(trim "$item")
        [[ "$item" =~ $2 ]] || continue
        [[ -n "${seen[$item]+x}" ]] && continue
        seen[$item]=1
        printf '%s\n' "$item"
    done
}

# Branch scope CSV -> branch names, `@default` kept as a per-repo marker.
# Empty input means `@default`; non-empty input with no valid name fails.
# shortcut: ASCII branch names only, extend the regex if non-ASCII branches matter.
_parse_actions_branches() {
    local csv
    csv=$(trim "${1:-}")
    [[ -z "$csv" ]] && csv="@default"
    local out
    out=$(_csv_items "$csv" '^(@default|[A-Za-z0-9_][A-Za-z0-9._/-]*)$')
    [[ -n "$out" ]] || return 1
    printf '%s\n' "$out"
}

# Event CSV -> lowercase event names. Empty input means the default events;
# non-empty input with no valid name fails.
_parse_actions_events() {
    local csv
    csv=$(trim "${1:-}")
    [[ -z "$csv" ]] && csv="$GITHUB_ACTIONS_DEFAULT_EVENTS"
    local out
    out=$(_csv_items "${csv,,}" '^[a-z][a-z_]*$')
    [[ -n "$out" ]] || return 1
    printf '%s\n' "$out"
}

# Any value other than none|tmux|system|both falls back to the default `tmux`.
_normalize_notification_mode() {
    local mode
    mode=$(trim "${1:-}")
    mode="${mode,,}"
    case "$mode" in
    none | tmux | system | both) printf '%s' "$mode" ;;
    *) printf 'tmux' ;;
    esac
}

# Cache key holding a repo's default branch.
# shortcut: sanitising can collide (a/b.c vs a/b_c), acceptable for a TTL cache of branch names.
_actions_default_branch_key() {
    printf 'github_repo_default_branch_%s' "${1//[^a-zA-Z0-9_-]/_}"
}

# API boundary: workflow-runs response on stdin -> JSON array of run records
# {id, repo, workflow, workflow_id, branch, event, conclusion, url,
#  updated_at, created_at}. Fails on a body without a workflow_runs array so an
# API error is never read as "zero runs". Values travel as JSON, never as shell text.
_normalize_actions_runs() {
    jq -ce --arg repo "$1" '
        (.workflow_runs | if type == "array" then . else error("no workflow_runs") end)
        | map(select(.id != null) | {
            id, repo: $repo, workflow: (.name // ""), workflow_id,
            branch: (.head_branch // ""), event, conclusion,
            url: .html_url, updated_at, created_at
        })
    ' 2>/dev/null
}

_verify_token() {
    local token="$1"
    [[ -z "$token" ]] && return 1

    local result
    result=$(api_fetch_with_token_header "${GITHUB_API}/user" "Authorization" "token ${token}" 5) || return 1
    return 0
}

_is_authenticated() {
    # Priority 1: Check gh CLI authentication (most reliable)
    if has_cmd "gh"; then
        run_with_timeout 10 gh auth status &>/dev/null && return 0
    fi

    # Priority 2: Verify token via API call
    local token
    token=$(_get_token)
    if [[ -n "$token" ]]; then
        _verify_token "$token" && return 0
    fi

    return 1
}

_has_repos_configured() {
    local repos
    repos=$(get_option "repos")
    [[ -n "$repos" ]] && return 0
    # gh CLI can work without explicit repos
    has_cmd "gh" && return 0
    return 1
}

plugin_get_state() {
    if [[ "$(plugin_data_get "authenticated")" != "1" ]]; then
        printf 'failed'
        return
    fi

    if ! _has_repos_configured; then
        printf 'degraded'
        return
    fi

    local total api_error actions_error failures
    total=$(plugin_data_get "total")
    api_error=$(plugin_data_get "api_error")
    actions_error=$(plugin_data_get "actions_error")
    failures=$(plugin_data_get "actions_failures")

    if [[ "$api_error" == "1" || "$actions_error" == "1" ]]; then
        printf 'degraded'
    elif [[ "${failures:-0}" -gt 0 || "${total:-0}" -gt 0 ]]; then
        printf 'active'
    else
        printf 'inactive'
    fi
}

plugin_get_health() {
    if [[ "$(plugin_data_get "authenticated")" != "1" ]]; then
        printf 'error'
        return
    fi

    local api_error
    api_error=$(plugin_data_get "api_error")
    [[ "$api_error" == "1" ]] && {
        printf 'error'; return
    }
    [[ "$(plugin_data_get "actions_failures")" -gt 0 ]] && {
        printf 'error'; return
    }

    local issues prs
    issues=$(plugin_data_get "issues")
    prs=$(plugin_data_get "prs")

    local warning_threshold_issues warning_threshold_prs
    [[ "$(plugin_data_get "actions_failures")" -gt 0 ]] && {
        printf 'error'; return
    }
    warning_threshold_issues=$(get_option "warning_threshold_issues")
    warning_threshold_prs=$(get_option "warning_threshold_prs")

    if [[ "${issues:-0}" -ge "$warning_threshold_issues" || "${prs:-0}" -ge "$warning_threshold_prs" ]]; then
        printf 'warning'
    else
        printf 'ok'
    fi
}

plugin_get_context() {
    if [[ "$(plugin_data_get "authenticated")" != "1" ]]; then
        printf 'unauthenticated'
        return
    fi

    printf -v api_error '%s' "$(plugin_data_get "api_error")"
    [[ "$api_error" == "1" ]] && {
        printf 'api_error'
        return
    }

    printf -v failures '%s' "$(plugin_data_get "actions_failures")"
    [[ "${failures:-0}" -gt 0 ]] && {
        printf 'actions_failing'; return
    }

    printf -v total '%s' "$(plugin_data_get "total")"
    printf -v issues '%s' "$(plugin_data_get "issues")"
    printf -v prs '%s' "$(plugin_data_get "prs")"
    total="${total:-0}"
    issues="${issues:-0}"
    prs="${prs:-0}"

    if ((total == 0)); then
        printf 'clear'
    elif ((issues > 0 && prs > 0)); then
        printf 'issues_and_prs'
    elif ((issues > 0)); then
        printf 'issues_only'
    elif ((prs > 0)); then
        printf 'prs_only'
    else
        printf 'activity'
    fi
}

plugin_get_icon() { get_option "icon"; }

# =============================================================================
# API Functions
# =============================================================================

_make_github_api_call() {
    local url="$1"
    printf -v token '%s' "$(_get_token)"
    # The token is passed via curl --config (stdin) so it never
    # appears in process argv. The GitHub API accepts the same
    # Authorization header that make_api_call was sending.
    api_fetch_with_token_header "$url" "Authorization" "token ${token}" 5
}

_get_api_error_message() {
    local response="$1"
    has_cmd jq && echo "$response" | jq -r '.message // empty' 2>/dev/null
}

_is_valid_api_response() {
    local response="$1"
    [[ -z "$response" ]] && return 1

    printf -v error_msg '%s' "$(_get_api_error_message "$response")"
    [[ -n "$error_msg" ]] && return 1

    return 0
}

# Count issues using Search API
_count_issues() {
    local owner="$1"
    local repo="$2"
    local filter_user="$3"

    local query="repo:${owner}/${repo}+type:issue+state:open"
    [[ -n "$filter_user" ]] && query="${query}+author:${filter_user}"

    local url="$GITHUB_API/search/issues?q=${query}&per_page=1"
    printf -v response '%s' "$(_make_github_api_call "$url")"
    # Validate response using api_validate_response
    api_validate_response "$response" || return 1

    if has_cmd jq; then
        printf -v error_msg '%s' "$(echo "$response" | jq -r '.message // empty' 2>/dev/null)"
        [[ -n "$error_msg" ]] && return 1
        echo "$response" | jq -r '.total_count // 0' 2>/dev/null
    else
        # Fallback grep parsing
        echo "$response" | grep -o '"total_count":[0-9]*' | grep -o '[0-9]*' | head -1
    fi
}

# Count PRs using Search API
_count_prs() {
    local owner="$1"
    local repo="$2"
    local filter_user="$3"

    local query="repo:${owner}/${repo}+type:pr+state:open"
    [[ -n "$filter_user" ]] && query="${query}+author:${filter_user}"

    local url="$GITHUB_API/search/issues?q=${query}&per_page=1"
    printf -v response '%s' "$(_make_github_api_call "$url")"
    # Validate response using api_validate_response
    api_validate_response "$response" || return 1

    if has_cmd jq; then
        printf -v error_msg '%s' "$(echo "$response" | jq -r '.message // empty' 2>/dev/null)"
        [[ -n "$error_msg" ]] && return 1
        echo "$response" | jq -r '.total_count // 0' 2>/dev/null
    else
        echo "$response" | grep -o '"total_count":[0-9]*' | grep -o '[0-9]*' | head -1
    fi
}

# Use gh CLI if available
_fetch_via_gh_cli() {
    printf -v show_issues '%s' "$(get_option "show_issues")"
    printf -v show_prs '%s' "$(get_option "show_prs")"
    local issues=0 prs=0

    # Check if gh has a default repo set, if not use search API
    if ! run_with_timeout 10 gh repo set-default --view &>/dev/null; then
        # Use gh search for user's issues/PRs across all repos
        if [[ "$show_issues" == "true" ]]; then
            issues=$(run_with_timeout 10 gh search issues --assignee "@me" --state open --json number 2>/dev/null | grep -c '"number"' || true)
        fi

        if [[ "$show_prs" == "true" ]]; then
            prs=$(run_with_timeout 10 gh search prs --author "@me" --state open --json number 2>/dev/null | grep -c '"number"' || true)
        fi
    else
        if [[ "$show_issues" == "true" ]]; then
            issues=$(run_with_timeout 10 gh issue list --assignee "@me" --state open --json number 2>/dev/null | grep -c '"number"' || true)
        fi

        if [[ "$show_prs" == "true" ]]; then
            prs=$(run_with_timeout 10 gh pr list --author "@me" --state open --json number 2>/dev/null | grep -c '"number"' || true)
        fi
    fi

    echo "$issues $prs 0"
}

# =============================================================================
# Main Logic
# =============================================================================

_format_repo_status() {
    local issues="$1" prs="$2" actions="${3:-0}"
    printf -v show_issues '%s' "$(get_option "show_issues")"
    printf -v show_prs '%s' "$(get_option "show_prs")"
    printf -v format '%s' "$(get_option "format")"
    printf -v separator '%s' "$(get_option "separator")"
    printf -v icon_actions '%s' "$(get_option "icon_actions")"
    printf -v icon_issue '%s' "$(get_option "icon_issue")"
    printf -v icon_pr '%s' "$(get_option "icon_pr")"
    local parts=()
    if [[ "$actions" -gt 0 ]]; then
        [[ "$format" == "detailed" ]] && parts+=("${icon_actions} ${actions}") || parts+=("${actions}a")
    fi
    if [[ "$show_issues" == "true" && "$issues" -gt 0 ]]; then
        [[ "$format" == "detailed" ]] && parts+=("${icon_issue} ${issues}") || parts+=("${issues}i")
    fi
    if [[ "$show_prs" == "true" && "$prs" -gt 0 ]]; then
        [[ "$format" == "detailed" ]] && parts+=("${icon_pr} ${prs}") || parts+=("${prs}p")
    fi
    [[ ${#parts[@]} -gt 0 ]] && join_with_separator "$separator" "${parts[@]}"
}

_get_github_info() {
    printf -v repos_csv '%s' "$(get_option "repos")"
    printf -v filter_user '%s' "$(get_option "filter_user")"
    # If no repos configured, try gh CLI for user's repos
    if [[ -z "$repos_csv" ]] && has_cmd gh; then
        printf -v result '%s' "$(_fetch_via_gh_cli)"
        echo "$result"
        return 0
    fi

    [[ -z "$repos_csv" ]] && {
        echo "0 0 0"
        return 1
    }

    IFS=',' read -ra repos <<<"$repos_csv"

    local total_issues=0 total_prs=0
    local api_error=0
    local attempted=0 failed=0

    for repo_spec in "${repos[@]}"; do
        repo_spec=$(trim "$repo_spec")
        [[ -z "$repo_spec" || "$repo_spec" != *"/"* ]] && continue

        local owner="${repo_spec%%/*}"
        local repo="${repo_spec#*/}"

        local issues=0 prs=0

        if [[ "$(get_option "show_issues")" == "true" ]]; then
            ((attempted++))
            if ! issues=$(_count_issues "$owner" "$repo" "$filter_user"); then
                api_error=1
                ((failed++))
                issues=0
            else
                total_issues=$((total_issues + issues))
            fi
        fi

        if [[ "$(get_option "show_prs")" == "true" ]]; then
            ((attempted++))
            if ! prs=$(_count_prs "$owner" "$repo" "$filter_user"); then
                api_error=1
                ((failed++))
                prs=0
            else
                total_prs=$((total_prs + prs))
            fi
        fi
    done

    # Surface a canonical outcome so consumers can distinguish
    # unauthorized / rate_limited / transport errors instead of seeing
    # a single generic api_error flag.
    local outcome="success"
    if ((attempted > 0 && failed == attempted)); then
        outcome="transport_error"
    elif ((api_error > 0)); then
        outcome="partial_failure"
    fi

    echo "$total_issues $total_prs $api_error $outcome"
}

# -----------------------------------------------------------------------------
# Actions collection
# -----------------------------------------------------------------------------

# Default branch of owner/repo, cached for a day (it almost never changes).
_actions_default_branch() {
    local key branch
    key=$(_actions_default_branch_key "$1/$2")
    cache_get "$key" 86400 && return 0
    branch=$(_make_github_api_call "$GITHUB_API/repos/$1/$2" |
        jq -er '.default_branch | select(type == "string" and length > 0)') || return 1
    cache_set "$key" "$branch"
    printf '%s' "$branch"
}

# Latest eligible completed run per (workflow, branch) that is still failing,
# as a Shape A JSON array. $3 = branch scope lines (`@default` allowed), $4 = events JSON array.
# A newer success resolves a failure; cancelled/skipped and other conclusions are ignored.
# shortcut: only the 100 most recent completed runs per repo are inspected, so a
# failure older than that window counts as resolved. Paginate if repos are busier.
_fetch_actions_failures() {
    local -
    set -o pipefail
    local owner="$1" repo="$2" branch branches_json
    local -a names=()
    while IFS= read -r branch; do
        [[ "$branch" == "@default" ]] && { branch=$(_actions_default_branch "$owner" "$repo") || return 1; }
        names+=("$branch")
    done <<<"$3"
    branches_json=$(printf '%s\n' "${names[@]}" | jq -Rn '[inputs] | unique') || return 1

    _make_github_api_call "$GITHUB_API/repos/$owner/$repo/actions/runs?status=completed&per_page=100" |
        _normalize_actions_runs "$owner/$repo" |
        jq -ce --argjson branches "$branches_json" --argjson events "$4" '
            map(select((.event | IN($events[])) and (.branch | IN($branches[]))
                       and (.conclusion | IN("success", "failure", "timed_out"))))
            | group_by(.workflow_id)
            | map(max_by(.created_at))
            | map(select(.conclusion != "success"))
        '
}

# ID caches are newline-delimited numeric GitHub run IDs.
_actions_load_ids() {
    local -n load_ref="$1"
    local key="$2" id raw
    raw=$(cache_get "$key" "$GITHUB_ACTIONS_STATE_TTL") || raw=""
    while IFS= read -r id; do [[ "$id" =~ ^[0-9]+$ ]] && load_ref["$id"]=1; done <<<"$raw"
}

_actions_save_ids() {
    local -n save_ref="$1"
    local key="$2" id joined=""
    for id in "${!save_ref[@]}"; do joined+="${joined:+$'\n'}$id"; done
    [[ -n "$joined" ]] && cache_set "$key" "$joined" || cache_clear "$key"
}

_actions_notify() {
    local mode="$1" message="$2" tmux_message="$2"
    case "$mode" in
    tmux | both)
        if has_cmd tmux; then
            # tmux expands #(...) in display-message, so # is doubled for this channel only.
            tmux_message="${message//\#/##}"
            run_with_timeout 5 tmux display-message -- "$tmux_message" >/dev/null 2>&1 || true
        fi
        ;;
    esac
    case "$mode" in
    system | both)
        if is_macos && has_cmd osascript; then
            run_with_timeout 5 osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title (item 2 of argv)' -e 'end run' "$message" "GitHub Actions" >/dev/null 2>&1 || true
        elif is_linux && has_cmd notify-send; then
            run_with_timeout 5 notify-send -- "GitHub Actions" "$message" >/dev/null 2>&1 || true
        fi
        ;;
    esac
}

_actions_process_alerts() {
    local runs="$1" mode="$2" id repo workflow branch message
    local -A active=() notified=() muted=()
    _actions_load_ids active "$GITHUB_ACTIONS_NOTIFIED_KEY"
    _actions_load_ids muted "$GITHUB_ACTIONS_MUTED_KEY"
    while IFS=$'\034' read -r id repo workflow branch; do
        [[ "$id" =~ ^[0-9]+$ ]] || continue
        [[ -n "${muted[$id]+x}" ]] && continue
        notified["$id"]=1
        [[ -n "${active[$id]+x}" ]] && continue
        _actions_notify "$mode" "GitHub Actions failed: $repo / $workflow ($branch)"
    done < <(jq -r '.[] | [.id, .repo, .workflow, .branch] | map(if type == "string" then gsub("[[:cntrl:]]"; " ") else tostring end) | join("\u001c")' <<<"$runs")

    local -A next_notified=() next_muted=()
    while IFS= read -r id; do
        [[ -n "$id" && -n "${notified[$id]+x}" ]] && next_notified["$id"]=1
        [[ -n "$id" && -n "${muted[$id]+x}" ]] && next_muted["$id"]=1
    done < <(jq -r '.[].id | tostring' <<<"$runs")
    _actions_save_ids next_notified "$GITHUB_ACTIONS_NOTIFIED_KEY"
    _actions_save_ids next_muted "$GITHUB_ACTIONS_MUTED_KEY"
}

_actions_unmuted_count() {
    local runs="$1" id count=0
    local -A muted=()
    _actions_load_ids muted "$GITHUB_ACTIONS_MUTED_KEY"
    while IFS= read -r id; do [[ -n "$id" && -z "${muted[$id]+x}" ]] && ((++count)); done < <(jq -r '.[].id | tostring' <<<"$runs")
    printf '%s' "$count"
}
_set_actions_data() {
    local count=0
    [[ "$2" != "[]" ]] && count=$(_actions_unmuted_count "$2")
    plugin_data_set "actions_outcome" "$1"
    plugin_data_set "actions_runs_json" "$2"
    plugin_data_set "actions_failures" "$count"
    plugin_data_set "actions_error" "$3"
}

# Collect active Actions failures for every configured repo into plugin data
# (actions_runs_json, actions_failures, actions_error, actions_outcome) and the
# shared runs cache. Returns 1 only when every repo request failed; then the
# cache is left alone and the cached failures stay visible.
_get_github_actions_info() {
    local repos_csv
    repos_csv=$(get_option "repos")

    [[ "$(get_option "actions_enabled")" == "true" ]] || {
        _set_actions_data disabled "[]" 0; return 0
    }
    [[ -n "$repos_csv" ]] || {
        _set_actions_data no_repos "[]" 0; return 0
    }
    has_cmd jq || {
        _set_actions_data no_jq "[]" 1; return 0
    }

    local branches events events_json
    if ! branches=$(_parse_actions_branches "$(get_option "actions_branches")") ||
        ! events=$(_parse_actions_events "$(get_option "actions_events")"); then
        _set_actions_data bad_config "[]" 1
        return 0
    fi
    events_json=$(jq -Rn '[inputs]' <<<"$events")

    local prior merged="[]" fetched repo_spec attempted=0 failed=0
    local -a repos failed_names=()
    prior=$(cache_get "$GITHUB_ACTIONS_RUNS_KEY" "$GITHUB_ACTIONS_STATE_TTL") || prior="[]"
    jq -e 'type == "array"' <<<"$prior" &>/dev/null || prior="[]"

    IFS=',' read -ra repos <<<"$repos_csv"
    for repo_spec in "${repos[@]}"; do
        repo_spec=$(trim "$repo_spec")
        [[ "$repo_spec" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || continue
        ((++attempted))
        if fetched=$(_fetch_actions_failures "${repo_spec%%/*}" "${repo_spec#*/}" "$branches" "$events_json"); then
            merged=$(jq -cn --argjson a "$merged" --argjson b "$fetched" '$a + $b')
        else
            ((++failed))
            failed_names+=("$repo_spec")
        fi
    done

    ((attempted > 0)) || {
        _set_actions_data no_repos "[]" 0; return 0
    }

    local outcome="success" err=0
    if ((failed > 0)); then
        local failed_json retained
        failed_json=$(printf '%s\n' "${failed_names[@]}" | jq -Rn '[inputs]')
        retained=$(jq -c --argjson f "$failed_json" 'map(select(.repo | IN($f[])))' <<<"$prior")
        if ((failed == attempted)); then
            _set_actions_data transport_error "$retained" 1
            return 1
        fi
        merged=$(jq -cn --argjson a "$merged" --argjson b "$retained" '$a + $b')
        outcome="partial_failure"
        err=1
    fi

    cache_set "$GITHUB_ACTIONS_RUNS_KEY" "$merged"
    _actions_process_alerts "$merged" "$(_normalize_notification_mode "$(get_option "actions_notification")")"
    _set_actions_data "$outcome" "$merged" "$err"
}

plugin_collect() {
    if _is_authenticated; then
        plugin_data_set "authenticated" "1"
    else
        plugin_data_set "authenticated" "0"
        plugin_data_set "issues" "0"
        plugin_data_set "prs" "0"
        plugin_data_set "total" "0"
        plugin_data_set "api_error" "0"
        return 0
    fi

    printf -v result '%s' "$(_get_github_info)"
    local issues prs api_error outcome
    read -r issues prs api_error outcome <<<"$result"

    issues="${issues:-0}"
    prs="${prs:-0}"
    api_error="${api_error:-0}"
    outcome="${outcome:-success}"

    local total=$((issues + prs))

    plugin_data_set "issues" "$issues"
    plugin_data_set "prs" "$prs"
    plugin_data_set "total" "$total"
    plugin_data_set "api_error" "$api_error"
    plugin_data_set "api_outcome" "$outcome"

    # Actions API errors never discard successfully collected issue/PR counts.
    _get_github_actions_info

    # If every requested counter failed, refuse to overwrite the prior
    # cache so the lifecycle can mark it stale.
    [[ "$outcome" == "transport_error" ]] && return 1
    return 0
}

plugin_render() {
    if [[ "$(plugin_data_get "authenticated")" != "1" ]]; then
        printf 'unauthenticated'
        return 0
    fi

    if ! _has_repos_configured; then
        printf 'no repos'
        return 0
    fi

    local issues prs total actions
    issues=$(plugin_data_get "issues")
    prs=$(plugin_data_get "prs")
    total=$(plugin_data_get "total")
    actions=$(plugin_data_get "actions_failures")
    issues="${issues:-0}"
    prs="${prs:-0}"
    total="${total:-0}"
    actions="${actions:-0}"
    [[ "$total" -eq 0 && "$actions" -eq 0 ]] && return 0
    _format_repo_status "$issues" "$prs" "$actions"
}

# =============================================================================
# Keybindings
# =============================================================================

plugin_setup_keybindings() {
    local actions_key width height helper_script
    actions_key=$(get_option "keybinding_actions")
    width=$(get_option "popup_width")
    height=$(get_option "popup_height")
    helper_script="${POWERKIT_ROOT}/src/helpers/github_actions_selector.sh"

    [[ -n "$actions_key" ]] && pk_bind_popup "$actions_key" "bash '$helper_script'" "$width" "$height" "github:actions"
}
