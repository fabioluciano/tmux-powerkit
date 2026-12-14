#!/usr/bin/env bats

load './helpers/test_helper.bash'

setup() {
    setup_test_root
    unset TMUX
    export LIVETENNIS_API_KEY="local-fixture-secret"
    export LIVETENNIS_TEST_PLAYER=""
    export LIVETENNIS_TEST_BODY="$BATS_TEST_TMPDIR/body.json"
    export LIVETENNIS_TEST_CODE=200
    export LIVETENNIS_TEST_LOG="$BATS_TEST_TMPDIR/curl"
    mock_dir="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$mock_dir"
    export PATH="$mock_dir:$PATH"
    # curl shim: records argv and the stdin header, writes the body to -o.
    cat >"$mock_dir/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$LIVETENNIS_TEST_LOG.argv"
cat >"$LIVETENNIS_TEST_LOG.stdin"
out=""
while (($#)); do [[ "$1" == -o ]] && out="$2"; shift; done
cat "$LIVETENNIS_TEST_BODY" >"$out"
printf '%s' "$LIVETENNIS_TEST_CODE"
EOF
    chmod +x "$mock_dir/curl"
    body '{"data":[
        {"status":"live","players":{"p1":{"name":"Alcaraz"},"p2":{"name":"Sinner"}},
         "score":{"games":[[6,3],[4,4]],"points":["30",null],"server":1}},
        {"status":"live","players":{"p1":{"name":"Swiatek"},"p2":{"name":"Sabalenka"}},"score":null},
        {"status":"upcoming","players":{}}],
        "meta":{"total":2,"has_more":false}}'
}

body() { printf '%s\n' "$1" >"$LIVETENNIS_TEST_BODY"; }

run_livetennis() {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        source "$1/src/plugins/livetennis.sh"
        _set_plugin_context livetennis
        plugin_declare_options
        get_option() {
            case "$1" in
                player) printf "%s" "$LIVETENNIS_TEST_PLAYER" ;;
                icon) printf "T" ;;
                *) printf "" ;;
            esac
        }
        eval "$2"
    ' _ "$POWERKIT_ROOT" "$1"
}

summary='plugin_collect || exit; printf "%s|%s|%s|%s" "$(plugin_render)" "$(plugin_get_state)" "$(plugin_get_health)" "$(plugin_get_context)"'

@test "livetennis declares a quota-safe cache TTL and needs curl and jq" {
    run_livetennis '
        declare_option() { printf "%s=%s:%s\n" "$1" "$2" "$3"; }
        plugin_declare_options
        require_cmd() { printf "dep=%s\n" "$1"; }
        plugin_check_dependencies
    '
    assert_success
    assert_line "cache_ttl=number:900"
    assert_line "dep=curl"
    assert_line "dep=jq"
}

@test "livetennis renders the first live match with scores and the live count" {
    run_livetennis "$summary"
    assert_success
    assert_output "Alcaraz vs Sinner 6-4 3-4 (30-?) · 2 live|active|ok|live"
}

@test "livetennis filters by player, case-insensitively" {
    export LIVETENNIS_TEST_PLAYER="sabalenka"
    run_livetennis "$summary"
    assert_output "Swiatek vs Sabalenka score unavailable · 2 live|active|ok|live"
    export LIVETENNIS_TEST_PLAYER="nobody"
    run_livetennis "$summary"
    assert_output "No matching live matches · 2 live|active|ok|live"
}

@test "livetennis keeps an empty snapshot visible" {
    body '{"data":[],"meta":{"has_more":false}}'
    run_livetennis "$summary"
    assert_output "No live matches · 0 live|active|ok|live"
}

@test "livetennis marks a truncated page as partial with warning health" {
    body '{"data":[{"status":"live","players":{"p1":{"name":"A"},"p2":{"name":"B"}}}],"meta":{"total":5}}'
    run_livetennis "$summary"
    assert_output "A vs B score unavailable · 1 live (partial)|active|warning|partial"
}

@test "livetennis reports a missing or invalid key without calling the API" {
    unset LIVETENNIS_API_KEY
    run_livetennis "$summary"
    assert_output "Set LIVETENNIS_API_KEY|failed|error|unconfigured"
    export LIVETENNIS_API_KEY=$'bad key\n'
    run_livetennis "$summary"
    assert_output "Invalid LIVETENNIS_API_KEY|failed|error|unconfigured"
    [[ ! -e "$LIVETENNIS_TEST_LOG.argv" ]]
}

@test "livetennis sends the key on stdin only, over HTTPS without redirects" {
    run_livetennis 'plugin_collect'
    assert_success
    run grep -c "local-fixture-secret" "$LIVETENNIS_TEST_LOG.argv"
    assert_output 0
    grep -qx "X-API-Key: local-fixture-secret" "$LIVETENNIS_TEST_LOG.stdin"
    grep -qx -- "=https" "$LIVETENNIS_TEST_LOG.argv"
    grep -qx -- "--max-redirs" "$LIVETENNIS_TEST_LOG.argv"
}

@test "livetennis redacts the key and strips control and tmux characters from names" {
    body '{"data":[{"status":"live","players":{"p1":{"name":"X local-fixture-secret"},"p2":{"name":"#[fg=red]|Bad\u0007"}}}]}'
    run_livetennis 'plugin_collect || exit; plugin_render'
    assert_output "X [redacted] vs [fg=red] Bad score unavailable · 1 live"
}

@test "livetennis failures keep the previous data for the lifecycle" {
    run_livetennis '
        plugin_collect || exit
        for case in "500|{}" "200|{broken" "200|{}" "200|{\"data\":[{\"status\":\"odd\"}]}" \
                    "200|{\"data\":[{\"status\":\"live\",\"score\":{\"games\":[[1],[1,2]]}}]}"; do
            export LIVETENNIS_TEST_CODE="${case%%|*}"
            printf "%s\n" "${case#*|}" >"$LIVETENNIS_TEST_BODY"
            plugin_collect && exit 1
        done
        printf "%s|%s" "$(plugin_render)" "$(plugin_get_state)"
    '
    assert_success
    assert_output "Alcaraz vs Sinner 6-4 3-4 (30-?) · 2 live|active"
}

@test "livetennis render and state reads do not call the API" {
    run_livetennis '
        plugin_collect || exit
        rm "$LIVETENNIS_TEST_LOG.argv"
        plugin_render >/dev/null; plugin_get_state >/dev/null; plugin_get_health >/dev/null
        plugin_get_context >/dev/null; plugin_get_icon >/dev/null
        [[ ! -e "$LIVETENNIS_TEST_LOG.argv" ]]
    '
    assert_success
}

@test "livetennis renders plain text and uses its configured icon" {
    run_livetennis 'plugin_collect || exit; plugin_render; printf "\n%s" "$(plugin_get_icon)"'
    refute_output --partial '#['
    assert_line --index 1 "T"
}

@test "livetennis command reports a missing key through the real executor" {
    unset LIVETENNIS_API_KEY
    run "$POWERKIT_ROOT/bin/powerkit-plugin" livetennis
    assert_success
    assert_output --partial "Set LIVETENNIS_API_KEY"
}
