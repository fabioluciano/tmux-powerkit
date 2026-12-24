#!/usr/bin/env bash
# =============================================================================
# Helper: github_actions_selector
# Description: Interactive GitHub Actions failure browser
# Type: popup
# =============================================================================

# Source helper base (handles all initialization)
. "$(dirname "${BASH_SOURCE[0]}")/../contract/helper_contract.sh"
helper_init

# =============================================================================
# Metadata
# =============================================================================

helper_get_metadata() {
    helper_metadata_set "id" "github_actions_selector"
    helper_metadata_set "name" "GitHub Actions Selector"
    helper_metadata_set "description" "Inspect and act on failing GitHub Actions runs"
    helper_metadata_set "type" "popup"
}

helper_get_actions() {
    echo "browse - Browse failing workflow runs (default)"
}

# Same cache keys as src/plugins/github.sh.
RUNS_KEY="github_actions_runs"
MUTED_KEY="github_actions_muted_ids"
STATE_TTL=2592000

# =============================================================================
# Data
# =============================================================================

# Active failures minus muted runs, one per line:
# id <TAB> repo <TAB> workflow <TAB> branch <TAB> age
# Control characters in user-controlled fields become spaces, so a row never
# breaks the tab layout. Returns 1 when there is nothing to list.
_actions_rows() {
    local runs muted
    runs=$(cache_get "$RUNS_KEY" "$STATE_TTL") || return 1
    muted=$(cache_get "$MUTED_KEY" "$STATE_TTL") || muted=""
    jq -r --arg muted "$muted" '
        def age($ts):
            ($ts | try fromdateiso8601 catch null) as $t
            | if $t == null then "?"
              else ((now - $t) | floor) as $s
              | if $s < 60 then "<1m"
                elif $s < 3600 then "\($s / 60 | floor)m"
                elif $s < 86400 then "\($s / 3600 | floor)h"
                else "\($s / 86400 | floor)d" end
              end;
        ($muted | split("\n") | map(select(test("^[0-9]+$")))) as $m
        | .[]
        | select((.id | tostring) | test("^[0-9]+$"))
        | select(((.id | tostring) | IN($m[])) | not)
        | [(.id | tostring), .repo, .workflow, .branch, age(.updated_at)]
        | map(if type == "string" then gsub("[[:cntrl:]]"; " ") else tostring end)
        | @tsv
    ' <<<"$runs" 2>/dev/null
}

# Browser URL of a run id, empty when unknown.
_run_url() {
    local runs
    runs=$(cache_get "$RUNS_KEY" "$STATE_TTL") || return 1
    jq -r --arg id "$1" 'first(.[] | select((.id | tostring) == $id) | .url) // empty' <<<"$runs" 2>/dev/null
}

# =============================================================================
# Actions
# =============================================================================

_message_and_wait() {
    printf '\n%s\n\n' "$1"
    printf 'Press any key to close...'
    read -rsn1 || true
}

# gh opens the run page in the browser; when gh is missing or fails, the run
# URL is handed to the OS opener.
_open_run() {
    local id="$1" repo="$2" url="$3"
    if has_cmd gh && gh run view "$id" --repo "$repo" --web; then
        toast "Opened run $id in browser" "success"
        return 0
    fi
    [[ "$url" =~ ^https://[A-Za-z0-9.-]+(/|$) ]] || {
        _message_and_wait "Cannot open run $id: no browser URL"
        return 1
    }
    if has_cmd open; then
        open "$url"
    elif has_cmd xdg-open; then
        xdg-open "$url"
    elif has_cmd wslview; then
        wslview "$url"
    else
        _message_and_wait "Cannot open a browser. URL: $url"
        return 1
    fi
}

_rerun_run() {
    local id="$1" repo="$2"
    has_cmd gh || {
        _message_and_wait "gh is required to rerun failed jobs"
        return 1
    }
    if gh run rerun "$id" --repo "$repo" --failed; then
        toast "Rerunning failed jobs of run $id" "success"
    else
        _message_and_wait "Failed to rerun run $id"
        return 1
    fi
}

# Add the run id to the mute set the plugin and this popup share.
_mute_run() {
    local id="$1" existing line ids=""
    existing=$(cache_get "$MUTED_KEY" "$STATE_TTL") || existing=""
    while IFS= read -r line; do
        [[ "$line" =~ ^[0-9]+$ && "$line" != "$id" ]] && ids+="$line"$'\n'
    done <<<"$existing"
    cache_set "$MUTED_KEY" "${ids}${id}" || return 1
    toast "Muted run $id" "success"
}

# =============================================================================
# Main
# =============================================================================

main() {
    has_cmd jq || {
        _message_and_wait "jq is required for reading cached runs"
        return 1
    }
    has_cmd fzf || {
        _message_and_wait "fzf is required for interactive selection"
        return 1
    }

    local rows selected id repo workflow branch age url action
    rows=$(_actions_rows) || rows=""
    [[ -n "$rows" ]] || {
        _message_and_wait "No failing GitHub Actions runs."
        return 0
    }

    selected=$(printf '%s\n' "$rows" | fzf --delimiter=$'\t' --with-nth=2.. --prompt "Select run >" \
        --header "repo / workflow / branch / age" --height "100%") || selected=""
    [[ -n "$selected" ]] || return 0

    IFS=$'\t' read -r id repo workflow branch age <<<"$selected"
    [[ "$id" =~ ^[0-9]+$ ]] || return 1
    [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
        _message_and_wait "Unexpected repository value"
        return 1
    }

    action=$(printf '%s\n' "open" "rerun failed jobs" "mute this run" | fzf --prompt "Action >" --height "100%") || action=""
    case "$action" in
    "open")
        url=$(_run_url "$id") || url=""
        _open_run "$id" "$repo" "$url"
        ;;
    "rerun failed jobs") _rerun_run "$id" "$repo" ;;
    "mute this run") _mute_run "$id" ;;
    *) return 0 ;; # cancelled: no action
    esac
}

# =============================================================================
# Main Entry Point
# =============================================================================

helper_main() {
    local action="${1:-browse}"

    case "$action" in
    browse | "") main ;;
    *)
        echo "Unknown action: $action" >&2
        return 1
        ;;
    esac
}

# Dispatch to handler
helper_dispatch "$@"
