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

    # Thresholds
    declare_option "warning_threshold_issues" "number" "10" "Warning when issues exceed threshold"
    declare_option "warning_threshold_prs" "number" "5" "Warning when PRs exceed threshold"

    # Cache
    declare_option "cache_ttl" "number" "300" "Cache duration in seconds"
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
    return 1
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

    local total api_error
    total=$(plugin_data_get "total")
    api_error=$(plugin_data_get "api_error")

    if [[ "$api_error" == "1" ]]; then
        printf 'degraded'
    elif [[ "${total:-0}" -gt 0 ]]; then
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
        printf 'error'
        return
    }

    local issues prs
    issues=$(plugin_data_get "issues")
    prs=$(plugin_data_get "prs")

    local warning_threshold_issues warning_threshold_prs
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
    local issues="$1"
    local prs="$2"

    printf -v show_issues '%s' "$(get_option "show_issues")"
    printf -v show_prs '%s' "$(get_option "show_prs")"
    printf -v format '%s' "$(get_option "format")"
    printf -v separator '%s' "$(get_option "separator")"
    printf -v icon_issue '%s' "$(get_option "icon_issue")"
    printf -v icon_pr '%s' "$(get_option "icon_pr")"
    local parts=()

    if [[ "$show_issues" == "true" && "$issues" -gt 0 ]]; then
        if [[ "$format" == "detailed" ]]; then
            parts+=("${icon_issue} ${issues}")
        else
            parts+=("${issues}i")
        fi
    fi

    if [[ "$show_prs" == "true" && "$prs" -gt 0 ]]; then
        if [[ "$format" == "detailed" ]]; then
            parts+=("${icon_pr} ${prs}")
        else
            parts+=("${prs}p")
        fi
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

    local issues prs total
    issues=$(plugin_data_get "issues")
    prs=$(plugin_data_get "prs")
    total=$(plugin_data_get "total")

    issues="${issues:-0}"
    prs="${prs:-0}"
    total="${total:-0}"

    [[ "$total" -eq 0 ]] && return 0

    _format_repo_status "$issues" "$prs"
}
