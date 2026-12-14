#!/usr/bin/env bash
# =============================================================================
# Security regression: curl argv must never contain credential material.
# Plan: .beads/issues/tmux-powerkit-7x8
#
# Each test sources a powerkit helper that performs an authenticated
# request, then verifies via the deterministic curl shim that argv
# contains NO credential substring. Credentials must travel through
# --config - (stdin) or be absent entirely from non-auth helpers.
# =============================================================================

load 'helpers/test_helper'

setup() {
    setup_test_root
    unset TMUX
}

# Install a curl shim that records argv and returns a stub body.
# Usage: _install_curl_argv_recorder <state_dir>
_install_curl_argv_recorder() {
    local state_dir="$1"
    mkdir -p "$state_dir/bin"
    cat >"$state_dir/bin/curl" <<'SHIM'
#!/usr/bin/env bash
# argv recorder: dumps each arg as a separate line, exits 0
printf '%s\n' "$@" >"$AIQUOTAS_ARGV_LOG"
[[ " $* " == *" --config - "* ]] && cat >"${AIQUOTAS_ARGV_LOG}.stdin"
printf '{}'
SHIM
    chmod +x "$state_dir/bin/curl"
}

# Assert that argv contained no credential substring.
# Usage: assert_argv_clean "<logfile>" "<substring>"
assert_argv_clean() {
    local logfile="$1"
    local needle="$2"
    [[ -s "$logfile" ]] || { echo "No curl invocation recorded"; return 1; }
    if grep -F -q -- "$needle" "$logfile" 2>/dev/null; then
        echo "FAIL: credential substring '$needle' leaked into curl argv:"
        cat "$logfile"
        return 1
    fi
}

# =============================================================================
# api.sh: api_fetch_with_auth (uses --config stdin)
# =============================================================================

@test "security: api_fetch_with_auth does not leak Authorization to argv" {
    local state_dir="$(mktemp -d -t aqt.argv.XXXXXX)"
    _install_curl_argv_recorder "$state_dir"
    export AIQUOTAS_ARGV_LOG="$state_dir/argv.log"

    run env PATH="$state_dir/bin:$PATH" \
        bash -c '
            source "$1/src/core/bootstrap.sh"
            source "$1/src/utils/api.sh"
            api_fetch_with_auth "https://api.example.com/x" "Bearer SECRET_TOKEN_AAA"
        ' _ "$POWERKIT_ROOT"

    assert_success
    assert_argv_clean "$state_dir/argv.log" "SECRET_TOKEN_AAA"
    rm -rf "$state_dir"
}

@test "security: api_fetch_with_auth basic auth does not leak credential" {
    local state_dir="$(mktemp -d -t aqt.argv.XXXXXX)"
    _install_curl_argv_recorder "$state_dir"
    export AIQUOTAS_ARGV_LOG="$state_dir/argv.log"

    run env PATH="$state_dir/bin:$PATH" \
        bash -c '
            source "$1/src/core/bootstrap.sh"
            source "$1/src/utils/api.sh"
            api_fetch_with_auth "https://api.example.com/x" "Basic dXNlcjpwYXNz"
        ' _ "$POWERKIT_ROOT"

    assert_success
    assert_argv_clean "$state_dir/argv.log" "dXNlcjpwYXNz"
    rm -rf "$state_dir"
}

# =============================================================================
# network.sh: safe_curl_with_auth (Basic via stdin)
# =============================================================================

@test "security: safe_curl_with_auth does not leak Basic user:pass to argv" {
    local state_dir="$(mktemp -d -t aqt.argv.XXXXXX)"
    _install_curl_argv_recorder "$state_dir"
    export AIQUOTAS_ARGV_LOG="$state_dir/argv.log"

    run env PATH="$state_dir/bin:$PATH" \
        bash -c '
            source "$1/src/core/bootstrap.sh"
            source "$1/src/utils/network.sh"
            safe_curl_with_auth "alice:SECRET_PWD_BBB" "https://api.example.com/x"
        ' _ "$POWERKIT_ROOT"

    assert_success
    assert_argv_clean "$state_dir/argv.log" "SECRET_PWD_BBB"
    rm -rf "$state_dir"
}

# =============================================================================
# jira_issue_selector.sh: jira_api_call (Basic via stdin)
# =============================================================================

@test "security: jira-style helper does not leak email or token to argv" {
    local state_dir="$(mktemp -d -t aqt.argv.XXXXXX)"
    _install_curl_argv_recorder "$state_dir"
    export AIQUOTAS_ARGV_LOG="$state_dir/argv.log"

    run env PATH="$state_dir/bin:$PATH" \
        bash -c '
            source "$1/src/core/bootstrap.sh"
            source "$1/src/utils/api.sh"
            source "$1/src/utils/network.sh"
            # The jira helper ultimately calls safe_curl_with_auth.
            # Verify the seam directly with a dummy Jira-style credential.
            safe_curl_with_auth "SECRET_EMAIL_CCC:SECRET_TOKEN_CCC" \
                "https://example.atlassian.net/rest/api/3/search"
        ' _ "$POWERKIT_ROOT"

    assert_success
    assert_argv_clean "$state_dir/argv.log" "SECRET_EMAIL_CCC"
    assert_argv_clean "$state_dir/argv.log" "SECRET_TOKEN_CCC"
    rm -rf "$state_dir"
}

@test "security: authenticated requests reject non-HTTPS before invoking curl" {
    _install_curl_argv_recorder "$BATS_TEST_TMPDIR"
    export AIQUOTAS_ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        url=http://service.example.invalid
        api_fetch_with_auth "$url" "Bearer test-token" && exit 10
        api_fetch_with_basic_config "$url" user test-token && exit 11
        api_fetch_with_bearer "$url" test-token && exit 12
        make_api_call "$url" private-token test-token && exit 13
        safe_curl_with_auth user:test-token "$url" && exit 14
        api_fetch_with_bearer service.example.invalid test-token && exit 15
        exit 0
    '

    assert_success
    [[ ! -e "$AIQUOTAS_ARGV_LOG" ]]
}

@test "security: authenticated helpers hand the credential to curl through --config stdin" {
    _install_curl_argv_recorder "$BATS_TEST_TMPDIR"
    export AIQUOTAS_ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        url=https://service.example.invalid
        sent() {
            grep -F -q -- "$1" "$AIQUOTAS_ARGV_LOG.stdin" && grep -q -x -- --max-time "$AIQUOTAS_ARGV_LOG"
        }
        api_fetch_with_auth "$url" "Bearer token-a" >/dev/null
        sent "Authorization: Bearer token-a" || exit 10
        make_api_call "$url" private-token token-b >/dev/null
        sent "PRIVATE-TOKEN: token-b" || exit 11
        _network_make_api_call "$url" github token-c >/dev/null
        sent "Authorization: token token-c" || exit 12
        safe_curl_with_auth user:token-d "$url" >/dev/null
        sent "Authorization: Basic $(printf %s user:token-d | base64)" || exit 13
    '

    assert_success
}

@test "security: authenticated curl refuses redirects and non-HTTPS protocols" {
    _install_curl_argv_recorder "$BATS_TEST_TMPDIR"
    export AIQUOTAS_ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        api_fetch_with_token_header "https://service.example.invalid" PRIVATE-TOKEN test-token
    '

    assert_success
    assert_output '{}'
    assert_argv_clean "$AIQUOTAS_ARGV_LOG" test-token
    local -a args
    mapfile -t args < "$AIQUOTAS_ARGV_LOG"
    [[ " $(printf '%s ' "${args[@]}")" == *' --config - '* ]]
    [[ " $(printf '%s ' "${args[@]}")" == *' --proto =https '* ]]
    [[ " $(printf '%s ' "${args[@]}")" == *' --location '* ]]
    [[ " $(printf '%s ' "${args[@]}")" == *' --max-redirs 0 '* ]]
}

@test "security: GitLab uses environment credentials only for GitLab.com" {
    _install_curl_argv_recorder "$BATS_TEST_TMPDIR"
    export AIQUOTAS_ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    run env GITLAB_TOKEN=test-token GITLAB_PRIVATE_TOKEN=test-private-token bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        source "$POWERKIT_ROOT/src/plugins/gitlab.sh"
        get_option() { case "$1" in url) printf "%s" "$base" ;; token) printf "%s" "${explicit_token:-}" ;; esac; }
        base=https://gitlab.example.invalid
        _make_gitlab_api_call "$base/api/v4/projects" && exit 10
        _make_gitlab_head_call "$base/api/v4/projects" && exit 11
        [[ ! -e "$AIQUOTAS_ARGV_LOG" ]] || exit 12
        base=https://gitlab.com/
        _make_gitlab_api_call "${base}api/v4/projects"
    '

    assert_success
    assert_output '{}'
    assert_argv_clean "$AIQUOTAS_ARGV_LOG" test-token
}

@test "security: GitLab refuses HTTP GET and HEAD even with a configured token" {
    _install_curl_argv_recorder "$BATS_TEST_TMPDIR"
    export AIQUOTAS_ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        source "$POWERKIT_ROOT/src/plugins/gitlab.sh"
        get_option() { [[ "$1" == token ]] && printf "test-token"; }
        url=http://gitlab.example.invalid/api/v4/projects
        _make_gitlab_api_call "$url" && exit 10
        _make_gitlab_head_call "$url" && exit 11
        exit 0
    '

    assert_success
    [[ ! -e "$AIQUOTAS_ARGV_LOG" ]]
}

@test "security: Bitbucket Cloud credentials stay on api.bitbucket.org" {
    run bash -c '
        source "$POWERKIT_ROOT/src/core/bootstrap.sh"
        source "$POWERKIT_ROOT/src/plugins/bitbucket.sh"
        get_option() { case "$1" in type) printf "cloud" ;; url) printf "%s" "$base" ;; esac; }
        base=https://bitbucket.example.invalid
        _get_api_url && exit 10
        base=
        _get_api_url
    '

    assert_success
    assert_output 'https://api.bitbucket.org/2.0'
}

@test "security: options viewer masks credentials and retains ordinary PowerKit values" {
    export TMUX_PLUGIN_MANAGER_PATH="$BATS_TEST_TMPDIR/plugins"
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin" "$TMUX_PLUGIN_MANAGER_PATH/example"
    printf '# @example-access-token\n' >"$TMUX_PLUGIN_MANAGER_PATH/example/example.tmux"
    cat >"$bin/tmux" <<'SHIM'
#!/usr/bin/env bash
case "$1" in
    show-options)
        printf '%s\n' '@powerkit_plugin_jira_token hidden-jira-token' \
            '@powerkit_plugin_jira_domain visible.atlassian.net'
        ;;
    show-option)
        [[ "${3:-}" == @example-access-token ]] && printf 'hidden-tpm-token\n'
        ;;
esac
SHIM
    printf '#!/usr/bin/env bash\nexec cat\n' >"$bin/less"
    chmod +x "$bin/tmux" "$bin/less"

    local action
    for action in view all; do
        run env PATH="$bin:$PATH" TMUX=isolated bash "$POWERKIT_ROOT/src/helpers/options_viewer.sh" "$action" jira
        assert_success
        assert_output --partial 'visible.atlassian.net'
        assert_line --regexp '@powerkit_plugin_jira_token.*\(configured\)'
        refute_output --partial 'hidden-jira-token'
        if [[ "$action" == all ]]; then
            assert_line --regexp '@example-access-token.*\(configured\)'
            refute_output --partial 'hidden-tpm-token'
        fi
    done
}

# =============================================================================
# Whole-src audit (regex over src/)
# =============================================================================

@test "security: no -H Authorization in $() subshells in src/" {
    local matches
    matches=$(grep -rln -F '$(' "$POWERKIT_ROOT/src" 2>/dev/null \
        | xargs grep -l '\-H[[:space:]]*.*Authorization' 2>/dev/null || true)
    [ -z "$matches" ] || { echo "Matches: $matches"; return 1; }
}

@test "security: no -u with credential value (':' or '@') in src/" {
    local matches
    # Permits -u "" (legitimate opt-out) and -u followed by flag.
    matches=$(grep -rn --include='*.sh' \
        -E 'curl[^|;]*[[:space:]]-u[[:space:]]+[^[:space:]-][^[:space:]]*[:@]' \
        "$POWERKIT_ROOT/src" 2>/dev/null || true)
    [ -z "$matches" ] || { echo "Matches: $matches"; return 1; }
}

@test "security: no --user <cred> literal in src/" {
    local matches
    matches=$(grep -rn --include='*.sh' \
        -- "--user[[:space:]]\+[^\"'-]" \
        "$POWERKIT_ROOT/src" 2>/dev/null || true)
    [ -z "$matches" ] || { echo "Matches: $matches"; return 1; }
}
