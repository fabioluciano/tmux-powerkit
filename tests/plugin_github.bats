#!/usr/bin/env bats
# =============================================================================
# BATS tests for github plugin
# =============================================================================

load './helpers/test_helper.bash'

setup() {
    setup_test_root
    # Keep the developer's tmux options out of the tests.
    unset TMUX
}

# =============================================================================
# Contract Minimum
# =============================================================================

@test "contract: all required functions exist and return valid enums" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 1; }
        plugin_collect
        ct=$(plugin_get_content_type) && ps=$(plugin_get_presence) && st=$(plugin_get_state) && hl=$(plugin_get_health) && ic=$(plugin_get_icon) && rd=$(plugin_render) && cx=$(plugin_get_context)
        echo "ct=${ct} ps=${ps} st=${st} hl=${hl} ic=${ic} rd=${rd} cx=${cx}"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "ct=dynamic"
    assert_output --partial "ps=conditional"
    assert_output --regexp "st=(active|inactive|degraded|failed)"
    assert_output --regexp "hl=(ok|good|info|warning|error)"
    refute_output --partial "rd=#"
}

# =============================================================================
# Behavioral Tests
# =============================================================================

@test "github: successful collection returns zero" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 0; }
        _get_github_info() { echo "1 2 0 success"; }
        plugin_collect
    ' _ "$POWERKIT_ROOT"
    assert_success
}

@test "github: unauthenticated → state=failed, health=error" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 1; }
        plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health)"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "state=failed"
    assert_output --partial "health=error"
}

@test "github: auth + repos + 0 issues → state=inactive, health=ok" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 0; }
        _has_repos_configured() { return 0; }
        _get_github_info() { echo "0 0 0"; return 0; }
        plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health) total=$(plugin_data_get total)"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "state=inactive"
    assert_output --partial "health=ok"
    assert_output --partial "total=0"
}

@test "github: auth + repos + 12 issues → state=active, health=warning" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 0; }
        _has_repos_configured() { return 0; }
        _get_github_info() { echo "12 0 0"; return 0; }
        plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health) total=$(plugin_data_get total)"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "state=active"
    assert_output --partial "health=warning"
    assert_output --partial "total=12"
}

@test "github: auth + repos + 1 issue + 0 PRs → state=active, health=ok" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 0; }
        _has_repos_configured() { return 0; }
        _get_github_info() { echo "1 0 0"; return 0; }
        get_option() {
            case "$1" in
                warning_threshold_issues) printf "10" ;;
                warning_threshold_prs) printf "5" ;;
                *) printf "" ;;
            esac
        }
        plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health) total=$(plugin_data_get total)"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "state=active"
    assert_output --partial "health=ok"
    assert_output --partial "total=1"
}

@test "github: auth + no repos → state=degraded" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 0; }
        _has_repos_configured() { return 1; }
        plugin_collect
        echo "state=$(plugin_get_state)"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "state=degraded"
}

@test "github: render does NOT contain tmux formatting" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        _is_authenticated() { return 0; }
        _has_repos_configured() { return 0; }
        _get_github_info() { echo "5 2 0"; return 0; }
        plugin_collect
        plugin_render
    ' _ "$POWERKIT_ROOT"
    assert_success
    refute_output --partial '#['
}

@test "github: plugin_get_icon returns non-empty string" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        icon=$(plugin_get_icon)
        [[ -n "$icon" ]] && echo "icon_ok" || echo "icon_empty"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "icon_ok"
}

@test "github: plugin_get_metadata exists" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_get_metadata
        id=$(metadata_get "id")
        echo "id=$id"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "id=github"
}

# =============================================================================
# Actions: options and boundary helpers
# =============================================================================

@test "github actions: option defaults" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        for o in keybinding_actions popup_width popup_height actions_enabled actions_branches actions_events actions_notification; do
            echo "$o=$(get_option "$o")"
        done
        [[ -n "$(get_option icon_actions)" ]] && echo icon_actions=set
        get_plugin_keybinding_options github || true
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "keybinding_actions=M-g"
    assert_output --partial "popup_width=60%"
    assert_output --partial "popup_height=80%"
    assert_output --partial "actions_enabled=true"
    assert_output --partial "actions_branches=@default"
    assert_output --partial "actions_events=push,release,workflow_dispatch,repository_dispatch"
    assert_output --partial "actions_notification=tmux"
    assert_output --partial "icon_actions=set"
    assert_line "keybinding_actions"
}

@test "github actions: _parse_actions_branches keeps @default, trims, dedupes, drops invalid" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        echo "empty=$(_parse_actions_branches "" | paste -sd, -)"
        echo "default=$(_parse_actions_branches "@default, beta ,beta" | paste -sd, -)"
        echo "explicit=$(_parse_actions_branches "main,beta" | paste -sd, -)"
        echo "mixed=$(_parse_actions_branches "main,bad branch,-x" | paste -sd, -)"
        _parse_actions_branches "bad branch,;rm" >/dev/null && echo "allinvalid=ok" || echo "allinvalid=fail"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "empty=@default"
    assert_output --partial "default=@default,beta"
    assert_output --partial "explicit=main,beta"
    assert_output --partial "mixed=main"
    assert_output --partial "allinvalid=fail"
}

@test "github actions: _parse_actions_events defaults, lowercases, drops invalid" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        echo "empty=$(_parse_actions_events "" | paste -sd, -)"
        echo "custom=$(_parse_actions_events "Push, schedule;x" | paste -sd, -)"
        _parse_actions_events "1,;" >/dev/null && echo "allinvalid=ok" || echo "allinvalid=fail"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "empty=push,release,workflow_dispatch,repository_dispatch"
    assert_output --partial "custom=push"
    assert_output --partial "allinvalid=fail"
}

@test "github actions: _normalize_notification_mode" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        for m in none tmux system both " BOTH " "" bogus; do printf "[%s]" "$(_normalize_notification_mode "$m")"; done
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "[none][tmux][system][both][both][tmux][tmux]"
}

@test "github actions: _normalize_actions_runs emits run records and keeps metacharacters inert" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        printf "%s" "{\"workflow_runs\":[{\"id\":42,\"name\":\"CI \$(touch /tmp/pwn)\",\"workflow_id\":7,\"head_branch\":\"main\",\"event\":\"push\",\"conclusion\":\"failure\",\"html_url\":\"https://x/42\",\"updated_at\":\"u\",\"created_at\":\"c\",\"extra\":1},{\"name\":\"no id\"}]}" |
            _normalize_actions_runs "o/r"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output '[{"id":42,"repo":"o/r","workflow":"CI $(touch /tmp/pwn)","workflow_id":7,"branch":"main","event":"push","conclusion":"failure","url":"https://x/42","updated_at":"u","created_at":"c"}]'
}

@test "github actions: _normalize_actions_runs fails on API error bodies" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        printf "%s" "{\"message\":\"API rate limit exceeded\"}" | _normalize_actions_runs "o/r"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

@test "github actions: _get_token falls back to gh auth token only when option and env are unset" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        unset GITHUB_TOKEN GH_TOKEN
        has_cmd() { [[ "$1" == gh ]]; }
        run_with_timeout() { shift; "$@"; }
        gh() { echo ghtoken; }
        echo "fallback=$(_get_token)"
        GH_TOKEN=envtoken
        echo "env=$(_get_token)"
        unset GH_TOKEN
        gh() { return 1; }
        _get_token && echo "none=ok" || echo "none=fail"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "fallback=ghtoken"
    assert_output --partial "env=envtoken"
    assert_output --partial "none=fail"
}

@test "github actions: default-branch cache key is filesystem-safe and collision-free" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _actions_default_branch_key "owner/re.po"; echo
        _actions_default_branch_key "owner/re_po"; echo
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_line "github_repo_default_branch_6f776e65722f72652e706f"
    assert_line "github_repo_default_branch_6f776e65722f72655f706f"
    refute_output --partial "/"
}

# =============================================================================
# Actions: collection
# =============================================================================

# Stubs the API boundary. A request for .../repos/o/r/actions/runs?x reads
# $F/repos_o_r_actions_runs.json; a missing file is a transport error.
# Also puts logging tmux/osascript/notify-send mocks first on PATH ($LOG gets one
# `tool|arg|arg` line per call), so no test can reach a real one.
setup_actions_api() {
    export F="$BATS_TEST_TMPDIR/api" STUBS="$BATS_TEST_TMPDIR/stubs.sh" LOG="$BATS_TEST_TMPDIR/notify.log"
    mkdir -p "$F" "$BATS_TEST_TMPDIR/bin"
    : >"$LOG"
    cat >"$BATS_TEST_TMPDIR/bin/tmux" <<'EOF'
#!/usr/bin/env bash
{ printf '%s' "${0##*/}"; printf '|%s' "$@"; echo; } >>"$LOG"
EOF
    chmod +x "$BATS_TEST_TMPDIR/bin/tmux"
    cp "$BATS_TEST_TMPDIR/bin/tmux" "$BATS_TEST_TMPDIR/bin/osascript"
    cp "$BATS_TEST_TMPDIR/bin/tmux" "$BATS_TEST_TMPDIR/bin/notify-send"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    cat >"$STUBS" <<'EOF'
_is_authenticated() { return 0; }
_has_repos_configured() { return 0; }
_make_github_api_call() {
    local p="${1#https://api.github.com/}"
    p="${p%%\?*}"
    p="${p//\//_}"
    [[ -f "$F/$p.json" ]] && cat "$F/$p.json"
}
setopt() { _PLUGIN_OPTIONS_CACHE["github:$1"]="$2"; }
is_macos() { return 0; }
ids() { plugin_data_get actions_runs_json | jq -r 'map(.id) | sort | join(",")'; }
EOF
}

# api_repo owner/repo default_branch
api_repo() { printf '{"default_branch":"%s"}' "$2" >"$F/repos_${1//\//_}.json"; }

# api_runs owner/repo "id:workflow_id:branch:event:conclusion:created" ...
# `created` is an opaque sortable string.
api_runs() {
    local repo="$1" r id wf br ev co cr
    shift
    for r in "$@"; do
        IFS=: read -r id wf br ev co cr <<<"$r"
        jq -cn --argjson id "$id" --argjson wf "$wf" --arg br "$br" --arg ev "$ev" --arg co "$co" --arg cr "$cr" \
            '{id: $id, name: "wf\($wf)", workflow_id: $wf, head_branch: $br, event: $ev, conclusion: $co,
              html_url: "https://github.com/o/r/actions/runs/\($id)", updated_at: $cr, created_at: $cr}'
    done | jq -cs '{workflow_runs: .}' >"$F/repos_${repo//\//_}_actions_runs.json"
}

# actions_run SCRIPT: runs the script file with the plugin loaded and the API stubbed.
actions_run() {
    local script="$BATS_TEST_TMPDIR/actions_run.sh"
    printf '%s' "$1" >"$script"
    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        source "$POWERKIT_ROOT/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        source "$STUBS"
        source "$1"
    ' _ "$script"
}

@test "github actions: default scope keeps only important failures on the default branch" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r \
        "1:10:main:push:failure:05" \
        "2:11:main:pull_request:failure:05" \
        "3:12:main:dynamic:failure:05" \
        "4:13:main:schedule:failure:05" \
        "5:14:feature:push:failure:05" \
        "6:15:main:push:cancelled:05" \
        "7:16:main:push:skipped:05" \
        "8:17:main:release:timed_out:05" \
        "9:18:main:workflow_dispatch:success:05"
    actions_run 'setopt repos o/r
        _get_github_actions_info
        echo "rc=$? ids=$(ids) n=$(plugin_data_get actions_failures) err=$(plugin_data_get actions_error) out=$(plugin_data_get actions_outcome)"
        echo "cached_default=$(cache_get github_repo_default_branch_6f2f72 86400)"'
    assert_success
    assert_line "rc=0 ids=1,8 n=2 err=0 out=success"
    assert_line "cached_default=main"
}

@test "github actions: only the latest eligible run per workflow counts" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r \
        "1:10:main:push:failure:01" "2:10:main:push:success:02" \
        "3:11:main:push:success:01" "4:11:main:push:failure:02" \
        "5:12:main:push:failure:01" "6:12:main:push:cancelled:02" \
        "7:13:main:push:failure:01" "8:13:main:pull_request:success:02"
    actions_run 'setopt repos o/r; _get_github_actions_info; echo "ids=$(ids)"'
    assert_output "ids=4,5,7"
}

@test "github actions: @default,beta adds beta; main,beta excludes the default branch" {
    setup_actions_api
    api_repo o/r develop
    api_runs o/r "1:10:develop:push:failure:01" "2:11:beta:push:failure:01" "3:12:main:push:failure:01"
    actions_run 'setopt repos o/r
        setopt actions_branches "@default, beta"; _get_github_actions_info; echo "plus=$(ids)"
        setopt actions_branches "main,beta"; _get_github_actions_info; echo "only=$(ids)"'
    assert_line "plus=1,2"
    assert_line "only=2,3"
}

@test "github actions: explicit branches need no repository metadata request" {
    setup_actions_api
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; setopt actions_branches main; _get_github_actions_info; echo "rc=$? ids=$(ids)"'
    assert_output "rc=0 ids=1"
}

@test "github actions: only a run inside the branch scope can resolve a workflow" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01" "2:10:feature:push:success:02"
    actions_run 'setopt repos o/r; _get_github_actions_info; echo "unmonitored=$(ids)"
        setopt actions_branches "@default,feature"; _get_github_actions_info; echo "monitored=$(ids)"'
    assert_line "unmonitored=1"
    assert_line "monitored="
}

@test "github actions: an over-long repo name resolves the default branch without caching" {
    setup_actions_api
    local long_repo="o/$(printf 'r%.0s' {1..150})"
    export LONG_REPO="$long_repo"
    api_repo "$long_repo" main
    api_runs "$long_repo" "1:10:main:push:failure:01"
    actions_run 'setopt repos "$LONG_REPO"; _get_github_actions_info
        echo "ids=$(ids) cached=$(ls "$XDG_CACHE_HOME/tmux-powerkit/data" | grep -c "^github_repo_default_branch" || true)"'
    assert_output "ids=1 cached=0"
}

@test "github actions: invalid branch config degrades instead of widening scope" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; setopt actions_branches "bad branch"
        _get_github_actions_info
        echo "rc=$? ids=[$(ids)] err=$(plugin_data_get actions_error) out=$(plugin_data_get actions_outcome)"'
    assert_output "rc=0 ids=[] err=1 out=bad_config"
}

@test "github actions: total API failure keeps cached failures and reports an error" {
    setup_actions_api
    actions_run 'setopt repos o/r
        prior="[{\"id\":5,\"repo\":\"o/r\",\"workflow\":\"w\",\"workflow_id\":1,\"branch\":\"main\",\"event\":\"push\",\"conclusion\":\"failure\",\"url\":\"u\",\"updated_at\":\"t\",\"created_at\":\"t\"}]"
        cache_set github_actions_runs "$prior"
        _get_github_actions_info
        echo "rc=$? ids=$(ids) n=$(plugin_data_get actions_failures) err=$(plugin_data_get actions_error) out=$(plugin_data_get actions_outcome)"
        [[ "$(cache_get github_actions_runs 86400)" == "$prior" ]] && echo cache_untouched'
    assert_line "rc=1 ids=5 n=1 err=1 out=transport_error"
    assert_line "cache_untouched"
}

@test "github actions: an API error body is a failure, not zero runs" {
    setup_actions_api
    api_repo o/r main
    printf '{"message":"API rate limit exceeded"}' >"$F/repos_o_r_actions_runs.json"
    actions_run 'setopt repos o/r; _get_github_actions_info; echo "rc=$? out=$(plugin_data_get actions_outcome)"'
    assert_output "rc=1 out=transport_error"
}

@test "github actions: partial failure keeps the failed repo's cached runs and refreshes the rest" {
    setup_actions_api
    api_repo o/ok main
    api_runs o/ok "20:10:main:push:failure:01"
    actions_run 'setopt repos "o/ok,o/bad"
        prior="[{\"id\":5,\"repo\":\"o/bad\",\"workflow_id\":1,\"branch\":\"main\"},{\"id\":6,\"repo\":\"o/ok\",\"workflow_id\":2,\"branch\":\"main\"}]"
        cache_set github_actions_runs "$prior"
        _get_github_actions_info
        echo "rc=$? ids=$(ids) err=$(plugin_data_get actions_error) out=$(plugin_data_get actions_outcome)"
        echo "cached=$(cache_get github_actions_runs 86400 | jq -r "map(.id) | sort | join(\",\")")"'
    assert_line "rc=0 ids=5,20 err=1 out=partial_failure"
    assert_line "cached=5,20"
}

@test "github actions: missing jq skips collection with a degraded outcome" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r
        has_cmd() { [[ "$1" != jq ]] && command -v "$1" >/dev/null; }
        _get_github_actions_info
        echo "rc=$? n=$(plugin_data_get actions_failures) err=$(plugin_data_get actions_error) out=$(plugin_data_get actions_outcome)"
        cache_get github_actions_runs 86400 || echo cache_empty'
    assert_line "rc=0 n=0 err=1 out=no_jq"
    assert_line "cache_empty"
}

@test "github actions: disabled or without repos reports nothing and no error" {
    setup_actions_api
    actions_run 'setopt repos o/r; setopt actions_enabled false
        _get_github_actions_info; echo "disabled rc=$? n=$(plugin_data_get actions_failures) err=$(plugin_data_get actions_error)"
        setopt actions_enabled true; setopt repos ""
        _get_github_actions_info; echo "norepos rc=$? n=$(plugin_data_get actions_failures) err=$(plugin_data_get actions_error)"'
    assert_line "disabled rc=0 n=0 err=0"
    assert_line "norepos rc=0 n=0 err=0"
}

@test "github actions: plugin_collect keeps issue/PR counts and adds Actions data" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r
        _get_github_info() { echo "3 1 0 success"; }
        plugin_collect
        echo "rc=$? issues=$(plugin_data_get issues) prs=$(plugin_data_get prs) total=$(plugin_data_get total) actions=$(plugin_data_get actions_failures)"'
    assert_output "rc=0 issues=3 prs=1 total=4 actions=1"
}

@test "github actions: Actions API failure does not discard issue/PR data" {
    setup_actions_api
    actions_run 'setopt repos o/r
        _get_github_info() { echo "3 1 0 success"; }
        plugin_collect
        echo "rc=$? issues=$(plugin_data_get issues) err=$(plugin_data_get actions_error)"'
    assert_output "rc=0 issues=3 err=1"
}

# =============================================================================
# Actions: health, rendering, deduplication, notifications
# =============================================================================

@test "github actions: an active failure makes health error even with zero issues and PRs" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_info() { echo "0 0 0 success"; }; plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health) ctx=$(plugin_get_context) total=$(plugin_data_get total)"'
    assert_output "state=active health=error ctx=actions_failing total=0"
}

@test "github actions: without a failure the issue/PR threshold health is unchanged" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01" "2:10:main:push:success:02"
    actions_run 'setopt repos o/r; _get_github_info() { echo "12 0 0 success"; }; plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health) ctx=$(plugin_get_context)"'
    assert_output "state=active health=warning ctx=issues_only"
}

@test "github actions: render shows the failure count first, compact and without tmux formatting" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_info() { echo "3 1 0 success"; }; plugin_collect
        setopt format simple; echo "simple=$(plugin_render)"
        setopt format detailed; setopt icon_actions A; setopt icon_issue I; setopt icon_pr P; echo "detailed=$(plugin_render)"
        _get_github_info() { echo "0 0 0 success"; }; plugin_collect
        echo "only=$(plugin_render)"'
    assert_line "simple=1a | 3i | 1p"
    assert_line "detailed=A 1 | I 3 | P 1"
    assert_line "only=A 1"
    refute_output --partial '#['
}

@test "github actions: an Actions API error degrades state without raising health" {
    setup_actions_api
    actions_run 'setopt repos o/r; _get_github_info() { echo "0 0 0 success"; }; plugin_collect
        echo "state=$(plugin_get_state) health=$(plugin_get_health)"'
    assert_output "state=degraded health=ok"
}

@test "github actions: a muted run is neither counted nor notified" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; cache_set github_actions_muted_ids "1"
        _get_github_info() { echo "0 0 0 success"; }; plugin_collect
        echo "n=$(plugin_data_get actions_failures) state=$(plugin_get_state) health=$(plugin_get_health) muted=$(cache_get github_actions_muted_ids 86400)"'
    assert_output "n=0 state=inactive health=ok muted=1"
    [[ ! -s "$LOG" ]]
}

@test "github actions: repeated collection notifies a run_id once" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_actions_info; _get_github_actions_info; _get_github_actions_info'
    assert_success
    run cat "$LOG"
    assert_output "tmux|display-message|--|GitHub Actions failed: o/r / wf10 (main)"
}

@test "github actions: a later success keeps the run_id and a new failure notifies again" {
    setup_actions_api
    api_repo o/r main
    notified() { sort "$XDG_CACHE_HOME/tmux-powerkit/data/github_actions_notified_ids" 2>/dev/null | paste -sd, - || true; }

    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_actions_info'
    run notified
    assert_output "1"

    api_runs o/r "1:10:main:push:failure:01" "2:10:main:push:success:02"
    actions_run 'setopt repos o/r; _get_github_actions_info'
    run notified
    assert_output "1"

    api_runs o/r "1:10:main:push:failure:01" "2:10:main:push:success:02" "3:10:main:push:failure:03"
    actions_run 'setopt repos o/r; _get_github_actions_info'
    run notified
    assert_output "1,3"

    run grep -c '^tmux|' "$LOG"
    assert_output "2"
}

@test "github actions: notification channels dispatch only what is configured" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r
        try() { : >"$LOG"; cache_clear github_actions_notified_ids; setopt actions_notification "$1"; _get_github_actions_info
                echo "$1=$(cut -d"|" -f1 "$LOG" | sort | paste -sd, -)"; }
        try none; try tmux; try system; try both; try bogus
        is_macos() { return 1; }
        is_linux() { return 0; }
        try system'
    assert_line "none="
    assert_line "tmux=tmux"
    assert_line "system=osascript"
    assert_line "both=osascript,tmux"
    assert_line "bogus=tmux"
    assert_line "system=notify-send"
}

@test "github actions: run metadata reaches notifiers only as arguments" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    local evil="\$(touch $BATS_TEST_TMPDIR/pwn1) #(touch $BATS_TEST_TMPDIR/pwn2) \`touch $BATS_TEST_TMPDIR/pwn3\` \"q\""
    jq --arg n "$evil" '.workflow_runs[0].name = $n' "$F/repos_o_r_actions_runs.json" >"$F/new.json"
    mv "$F/new.json" "$F/repos_o_r_actions_runs.json"
    actions_run 'setopt repos o/r; setopt actions_notification both; _get_github_actions_info'
    assert_success
    [[ ! -e "$BATS_TEST_TMPDIR/pwn1" && ! -e "$BATS_TEST_TMPDIR/pwn2" && ! -e "$BATS_TEST_TMPDIR/pwn3" ]]
    run cat "$LOG"
    # tmux expands #(...) in messages, so # is doubled.
    assert_output --partial "tmux|display-message|--|GitHub Actions failed: o/r / \$(touch $BATS_TEST_TMPDIR/pwn1) ##(touch $BATS_TEST_TMPDIR/pwn2)"
    assert_output --partial "osascript|-e|on run argv|-e|display notification (item 1 of argv) with title (item 2 of argv)|-e|end run|GitHub Actions failed: o/r / \$(touch $BATS_TEST_TMPDIR/pwn1) #(touch $BATS_TEST_TMPDIR/pwn2)"
}

@test "github actions: missing notifier commands do not break collection" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; setopt actions_notification both
        has_cmd() { case "$1" in tmux | osascript | notify-send) return 1 ;; *) command -v "$1" >/dev/null ;; esac; }
        _get_github_info() { echo "0 0 0 success"; }
        plugin_collect
        echo "rc=$? health=$(plugin_get_health) notified=$(cache_get github_actions_notified_ids 86400)"'
    assert_output "rc=0 health=error notified=1"
    [[ ! -s "$LOG" ]]
}

@test "github actions: total API failure leaves notified and muted state untouched" {
    setup_actions_api
    actions_run 'setopt repos o/r; cache_set github_actions_notified_ids "1"; cache_set github_actions_muted_ids "2"
        _get_github_actions_info
        echo "rc=$? notified=$(cache_get github_actions_notified_ids 86400) muted=$(cache_get github_actions_muted_ids 86400)"'
    assert_output "rc=1 notified=1 muted=2"
    [[ ! -s "$LOG" ]]
}

@test "github actions: muted ids survive a resolved run" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; cache_set github_actions_muted_ids "$(printf "1\n7")"
        _get_github_actions_info
        echo "muted=$(cache_get github_actions_muted_ids 86400 | sort | paste -sd, -)"'
    assert_output "muted=1,7"
}

@test "github actions: a repos list without a valid entry clears the popup runs cache" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_actions_info
        setopt repos "not-a-repo"; _get_github_actions_info
        echo "out=$(plugin_data_get actions_outcome)"
        cache_get github_actions_runs 2592000 || echo runs_cache_cleared'
    assert_line "out=no_repos"
    assert_line "runs_cache_cleared"
}

@test "github actions: a run missing from the completed window keeps its notified and muted ids" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_actions_info'
    run grep -c '^tmux|' "$LOG"
    assert_output "1"

    api_runs o/r "9:11:main:push:success:01"
    actions_run 'setopt repos o/r; cache_set github_actions_muted_ids "1"; _get_github_actions_info
        echo "notified=$(cache_get github_actions_notified_ids 86400 | sort | paste -sd, -) muted=$(cache_get github_actions_muted_ids 86400 | sort | paste -sd, -)"'
    assert_output "notified=1 muted=1"

    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_actions_info; echo "n=$(plugin_data_get actions_failures)"'
    assert_output "n=0"
    run grep -c '^tmux|' "$LOG"
    assert_output "1"
}

@test "github actions: disabling Actions clears the popup runs cache" {
    setup_actions_api
    api_repo o/r main
    api_runs o/r "1:10:main:push:failure:01"
    actions_run 'setopt repos o/r; _get_github_actions_info
        setopt actions_enabled false; _get_github_actions_info
        cache_get github_actions_runs 2592000 || echo runs_cache_cleared'
    assert_output "runs_cache_cleared"
}

# =============================================================================
# Actions: popup helper and keybinding
# =============================================================================

# popup_cache KEY CONTENT: writes a file into the PowerKit cache directory.
popup_cache() {
    mkdir -p "$XDG_CACHE_HOME/tmux-powerkit/data"
    printf '%s' "$2" >"$XDG_CACHE_HOME/tmux-powerkit/data/$1"
}

# run_record ID: a jq object expression for one run of o/r, workflow CI, branch main.
run_record() {
    printf '{id: %s, repo: "o/r", workflow: "CI", workflow_id: 10, branch: "main", event: "push", conclusion: "failure", url: "https://github.com/o/r/actions/runs/%s", updated_at: $ts, created_at: $ts}' "$1" "$1"
}

# popup_runs '<jq array expression>': writes the runs cache; $ts is 2h ago, $tmp the test dir.
popup_runs() {
    local ts
    ts=$(jq -rn 'now - 7200 | todateiso8601')
    popup_cache github_actions_runs "$(jq -cn --arg ts "$ts" --arg tmp "$BATS_TEST_TMPDIR" "$1")"
}

# popup_run SCRIPT: sources the popup helper (metadata only), stubs
# fzf/gh/open/toast as shell functions, then runs the script file.
popup_run() {
    export GH_LOG="$BATS_TEST_TMPDIR/gh.log" OPEN_LOG="$BATS_TEST_TMPDIR/open.log" FZF_STDIN="$BATS_TEST_TMPDIR/fzf.stdin"
    : >"$GH_LOG"
    : >"$OPEN_LOG"
    : >"$FZF_STDIN"
    local script="$BATS_TEST_TMPDIR/popup_run.sh"
    printf '%s' "$1" >"$script"
    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        source "$POWERKIT_ROOT/src/helpers/github_actions_selector.sh" --metadata >/dev/null
        toast() { :; }
        gh() { printf "%s\n" "$*" >>"$GH_LOG"; return "${GH_RC:-0}"; }
        open() { printf "%s\n" "$*" >>"$OPEN_LOG"; }
        fzf() {
            local a
            for a in "$@"; do
                if [[ "$a" == "Action >" ]]; then
                    [[ -n "${FAKE_ACTION:-}" ]] && printf "%s\n" "$FAKE_ACTION"
                    return 0
                fi
            done
            cat >"$FZF_STDIN"
            sed -n "${FAKE_LINE:-1}p" "$FZF_STDIN"
        }
        source "$1"
    ' _ "$script"
}

@test "github actions popup: metadata declares a popup helper" {
    run bash "$POWERKIT_ROOT/src/helpers/github_actions_selector.sh" --metadata
    assert_success
    assert_output --partial "id=github_actions_selector"
    assert_output --partial "type=popup"
}

@test "github actions popup: keybinding defaults to M-g with the configured popup size" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/github.sh"
        _set_plugin_context github
        plugin_declare_options
        pk_bind_popup() { local IFS="|"; echo "$*"; }
        echo "bind=$(plugin_setup_keybindings)"
        _PLUGIN_OPTIONS_CACHE["github:keybinding_actions"]=""
        echo "unbound=[$(plugin_setup_keybindings)]"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output --partial "bind=M-g|bash '"
    assert_output --partial "src/helpers/github_actions_selector.sh'|60%|80%|github:actions"
    assert_output --partial "unbound=[]"
}

@test "github actions popup: missing fzf shows a message and opens no selector" {
    popup_runs "[$(run_record 42)]"
    popup_run 'has_cmd() { [[ "$1" != fzf ]] && command -v "$1" >/dev/null; }
        main && echo "rc=0" || echo "rc=$?"'
    assert_output --partial "fzf is required"
    assert_output --partial "rc=1"
    [[ ! -s "$FZF_STDIN" ]]
}

@test "github actions popup: empty state shows a message and opens no selector" {
    popup_run 'main && echo "rc=0" || echo "rc=$?"'
    assert_output --partial "No failing"
    assert_output --partial "rc=0"
    [[ ! -s "$FZF_STDIN" ]]
}

@test "github actions popup: lists repo, workflow, branch and age with the run id hidden" {
    popup_runs "[$(run_record 42)]"
    popup_run 'main >/dev/null
        echo "cols=$(cut -f2- "$FZF_STDIN" | tr "\t" "|")"
        echo "id=$(cut -f1 "$FZF_STDIN")"'
    assert_line "cols=o/r|CI|main|2h"
    assert_line "id=42"
}

@test "github actions popup: muted runs are not listed" {
    popup_runs "[$(run_record 42),$(run_record 43)]"
    popup_cache github_actions_muted_ids "43"
    popup_run 'main >/dev/null; echo "ids=$(cut -f1 "$FZF_STDIN" | paste -sd, -)"'
    assert_output "ids=42"
}

@test "github actions popup: open calls gh with argument boundaries" {
    popup_runs "[$(run_record 42)]"
    export FAKE_ACTION=open
    popup_run 'main; echo "gh=$(cat "$GH_LOG")"'
    assert_line "gh=run view 42 --repo o/r --web"
    [[ ! -s "$OPEN_LOG" ]]
}

@test "github actions popup: open falls back to the OS browser when gh fails" {
    popup_runs "[$(run_record 42)]"
    export FAKE_ACTION=open GH_RC=1
    popup_run 'main; echo "open=$(cat "$OPEN_LOG")"'
    assert_line "open=https://github.com/o/r/actions/runs/42"
}

@test "github actions popup: rerun failed jobs runs gh rerun only when selected" {
    popup_runs "[$(run_record 42)]"
    export FAKE_ACTION="rerun failed jobs"
    popup_run 'main; echo "gh=$(cat "$GH_LOG")"'
    assert_line "gh=run rerun 42 --repo o/r --failed"
}

@test "github actions popup: rerun without gh reports a message and does nothing" {
    popup_runs "[$(run_record 42)]"
    export FAKE_ACTION="rerun failed jobs"
    popup_run 'has_cmd() { [[ "$1" != gh ]] && command -v "$1" >/dev/null; }
        main && echo "rc=0" || echo "rc=$?"'
    assert_output --partial "gh is required"
    assert_output --partial "rc=1"
}

@test "github actions popup: cancelling the action prompt does nothing" {
    popup_runs "[$(run_record 42)]"
    export FAKE_ACTION=""
    popup_run 'main
        echo "gh=[$(cat "$GH_LOG")] open=[$(cat "$OPEN_LOG")] muted=[$(cache_get github_actions_muted_ids 2592000)] rows=$(wc -l <"$FZF_STDIN" | tr -d " ")"'
    assert_line "gh=[] open=[] muted=[] rows=1"
}

@test "github actions popup: mute records the run id and keeps other ids" {
    popup_runs "[$(run_record 42)]"
    popup_cache github_actions_muted_ids "7"
    export FAKE_ACTION="mute this run"
    popup_run 'main
        echo "muted=[$(cache_get github_actions_muted_ids 2592000 | paste -sd, -)] gh=[$(cat "$GH_LOG")]"'
    assert_line "muted=[7,42] gh=[]"
}

@test "github actions popup: untrusted run fields cannot run commands or open non-https urls" {
    popup_runs '[{id: 42, repo: "o/r", workflow: ("CI $(touch " + $tmp + "/pwn)"), workflow_id: 10, branch: ("; touch " + $tmp + "/pwn"), event: "push", conclusion: "failure", url: "file:///etc/passwd", updated_at: $ts, created_at: $ts}, {id: "abc", repo: "o/r", workflow: "bad", workflow_id: 11, branch: "main", event: "push", conclusion: "failure", url: "https://x/1", updated_at: $ts, created_at: $ts}]'
    export FAKE_ACTION=open GH_RC=1
    popup_run 'main && echo "rc=0" || echo "rc=$?"
        echo "open=[$(cat "$OPEN_LOG")] rows=$(wc -l <"$FZF_STDIN" | tr -d " ")"'
    [[ ! -e "$BATS_TEST_TMPDIR/pwn" ]]
    assert_output --partial "no browser URL"
    assert_line "open=[] rows=1"
}
