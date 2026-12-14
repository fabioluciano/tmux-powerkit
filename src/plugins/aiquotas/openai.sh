#!/usr/bin/env bash
# =============================================================================
# aiquotas adapter — openai
# Plan: .omo/plans/aiquotas-refactor.md
# =============================================================================
# Companion adapter for the aiquotas plugin. Provides _aiquotas_collect_openai
# which emits a canonical metrics document for the OpenAI official endpoint.
#
# Loaded lazily by _aiquotas_load_provider in the entry point. NEVER source this
# file directly — go through the loader.
# =============================================================================

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/core/guard.sh"
source_guard "aiquotas_openai" && return 0

# OpenAI adapter
# -----------------------------------------------------------------------------
#
# Prefers ChatGPT Plus/Pro quota from the local Codex OAuth file. Falls back
# to token usage (paginated via has_more/next_page) and cost from the official
# OpenAI Admin API when Codex OAuth is unavailable.
#
#   * Usage: GET {openai_usage_url}?start_time=<unix>&end_time=<unix>&bucket_width=...
#             Authorization: Bearer <key>
#   * Cost:  GET {openai_cost_url}?start_time=<unix>&end_time=<unix>&bucket_width=...
#
# Returns the canonical JSON document on stdout.

_aiquotas_collect_openai_codex() {
    local auth_file="$1"
    local timeout
    timeout=$(get_option "timeout")
    timeout="${timeout:-5}"

    local access_token account_id
    IFS=$'\t' read -r access_token account_id < <(
        jq -r '[(.tokens.access_token // ""), (.tokens.account_id // "")] | @tsv' "$auth_file" 2>/dev/null
    )

    if [[ -z "$access_token" ]]; then
        jq -nc '
            {schema_version:1, records:[],
             provider_outcomes:[{provider:"openai",source:"official",
                                  status:"unconfigured",
                                  error:"Codex OAuth access token not found"}]}
        '
        return 0
    fi

    local body status
    _aiquotas_http_get_meta_authed body status \
        "https://chatgpt.com/backend-api/wham/usage" "$timeout" \
        "Authorization" "Bearer $access_token" \
        -H "User-Agent: tmux-powerkit/1.0" \
        -H "ChatGPT-Account-Id: $account_id" || {
        jq -nc '
            {schema_version:1, records:[],
             provider_outcomes:[{provider:"openai",source:"official",
                                  status:"unavailable",
                                  error:"ChatGPT quota fetch transport failure"}]}
        '
        return 0
    }

    if [[ "$status" != 2* ]]; then
        local error
        error=$(_aiquotas_http_status_error_message "$body" "ChatGPT quota")
        jq -nc --arg status "$(_aiquotas_http_status_to_canonical "$status")" --arg error "$error" '
            {schema_version:1, records:[],
             provider_outcomes:[{provider:"openai",source:"official",status:$status,error:$error}]}
        '
        return 0
    fi

    local now
    now=$(time_iso_now)
    jq -nc --arg now "$now" --argjson response "$body" '
        # The /backend-api/wham/usage endpoint is undocumented and its schema
        # has shifted across releases. The parser below tries every known
        # alias in priority order so users on different plans / versions
        # still see their windows. Field priority order follows the
        # gubasso/codex-session reverse-engineered spec (2026-05-26).
        def safe_get($o; $k):
            if $o == null then null
            elif ($o | type) != "object" then null
            elif ($o[$k] // null) != null then $o[$k]
            else null end;

        def pick_window_obj($rl):
            if $rl == null then null
            elif safe_get($rl; "primary_window") != null then $rl.primary_window
            elif safe_get($rl; "primary")        != null then $rl.primary
            elif safe_get($rl; "five_hour")      != null then $rl.five_hour
            else null end;

        def pick_secondary_obj($rl):
            if $rl == null then null
            elif safe_get($rl; "secondary_window") != null then $rl.secondary_window
            elif safe_get($rl; "secondary")        != null then $rl.secondary
            elif safe_get($rl; "weekly")           != null then $rl.weekly
            else null end;

        # used_percent / usedPercent = % CONSUMED (0-100).
        # percent_left (legacy)      = % REMAINING (0-100) — invert.
        def pick_used($obj):
            if $obj == null then null
            elif safe_get($obj; "used_percent") != null then $obj.used_percent
            elif safe_get($obj; "usedPercent") != null then $obj.usedPercent
            elif safe_get($obj; "percent_left") != null then (100 - $obj.percent_left)
            else null end;

        # reset_at (current)        = unix seconds (integer).
        # reset_time_ms (legacy)    = unix milliseconds — divide by 1000.
        # reset_at (legacy string)  = ISO-8601 — kept as-is and passed
        #                               straight to window_end so the
        #                               threshold evaluator can parse it.
        def pick_reset_epoch($obj):
            if $obj == null then null
            elif safe_get($obj; "reset_at") != null and ($obj.reset_at | type) == "number"
                 then $obj.reset_at
            elif safe_get($obj; "reset_time_ms") != null
                 then ($obj.reset_time_ms / 1000)
            else null end;

        def pick_reset_iso($obj):
            if $obj == null then null
            elif safe_get($obj; "reset_at") != null and ($obj.reset_at | type) == "number"
                 then $obj.reset_at | todateiso8601
            elif safe_get($obj; "reset_time_ms") != null
                 then ($obj.reset_time_ms / 1000) | todateiso8601
            elif safe_get($obj; "reset_at") != null and ($obj.reset_at | type) == "string"
                 then $obj.reset_at
            else null end;

        # Root key: try the current plural first, then the legacy singular.
        ($response.rate_limits // $response.rate_limit // null) as $rl |

        (pick_window_obj($rl))    as $window |
        (pick_secondary_obj($rl)) as $secondary |

        (pick_used($window))      as $used |
        (pick_reset_epoch($window)) as $reset_epoch |
        (pick_reset_iso($window))   as $reset_at |

        if ($used | type) != "number" then
            {schema_version:1, records:[],
             provider_outcomes:[{provider:"openai",source:"official",
                                  status:"malformed",error:"ChatGPT quota response has no primary window"}]}
        else
            ($used | if . < 0 then 0 elif . > 100 then 100 else . end) as $clamped_used |
            (pick_used($secondary)) as $weekly_used_raw |
            ($weekly_used_raw | if . == null then null
                                elif . < 0 then 0
                                elif . > 100 then 100
                                else . end) as $weekly_used |
            (if $weekly_used == null then null else 100 - $weekly_used end) as $weekly_remaining |
            {schema_version:1,
             records:[{
                 provider:"openai", metric_kind:"quota", value:$clamped_used,
                 limit:100, remaining:(100 - $clamped_used), unit:"percent", currency:null,
                 window_start:$now, window_end:$reset_at, reset_at:$reset_at,
                 source:"official", status:"ok", error:null,
                 dimensions:{
                     input_tokens:null, cached_input_tokens:null, cache_creation_tokens:null,
                     output_tokens:null, requests:null, model:($response.plan_type // null),
                     project:null, line_item:"primary", resource:"chatgpt",
                     interval_remaining_percent:(100 - $clamped_used),
                     weekly_remaining_percent:$weekly_remaining
                 }
             }],
             provider_outcomes:[{provider:"openai",source:"official",status:"ok",error:null}]}
        end
    '
}

_aiquotas_collect_openai() {
    local openai_source codex_auth_file
    openai_source=$(get_option "openai_source")
    codex_auth_file=$(get_option "openai_codex_auth_file")
    if [[ "$openai_source" == "codex" && -n "$codex_auth_file" && -r "$codex_auth_file" ]]; then
        _aiquotas_collect_openai_codex "$codex_auth_file"
        return
    fi

    local official_key="${OPENAI_ADMIN_KEY:-${OPENAI_API_KEY:-}}"
    local usage_base cost_base timeout window bucket max_pages
    usage_base=$(get_option "openai_usage_url")
    cost_base=$(get_option "openai_cost_url")
    timeout=$(get_option "timeout")
    window=$(get_option "report_window_days")
    bucket=$(get_option "usage_bucket_width")
    max_pages=$(get_option "max_pages")

    if [[ -z "$usage_base" || -z "$cost_base" ]]; then
        _aiquotas_emit_document openai unconfigured "openai usage/cost URL not configured" '[]'
        return 0
    fi

    local usage_key cost_key
    if ! _aiquotas_resolve_endpoint_auth usage_key openai_usage "$usage_base" "$official_key" ||
        ! _aiquotas_resolve_endpoint_auth cost_key openai_cost "$cost_base" "$official_key"; then
        _aiquotas_emit_document openai unconfigured \
            "OPENAI_ADMIN_KEY not set, or a custom URL lacks https/POWERKIT_AIQUOTAS_OPENAI_{USAGE,COST}_KEY" '[]'
        return 0
    fi

    timeout="${timeout:-5}"
    window="${window:-1}"
    window="${window//[^0-9]/}"
    [[ -z "$window" || "$window" -lt 1 ]] && window=1
    bucket="${bucket:-1d}"
    max_pages="${max_pages:-100}"
    max_pages="${max_pages//[^0-9]/}"
    [[ -z "$max_pages" || "$max_pages" -lt 1 ]] && max_pages=1

    local group_by models projects api_keys users
    group_by=$(get_option "openai_group_by")
    models=$(get_option "openai_models")
    projects=$(get_option "openai_project_ids")
    api_keys=$(get_option "openai_api_key_ids")
    users=$(get_option "openai_user_ids")

    local start_ts end_ts
    start_ts=$(_aiquotas_epoch_start "$window")
    end_ts=$(_aiquotas_epoch_end)

    local usage_url="${usage_base}?start_time=${start_ts}&end_time=${end_ts}&bucket_width=${bucket}"
    if [[ -n "$group_by" ]]; then usage_url+="&group_by=${group_by//,/+}"; fi
    if [[ -n "$models" ]]; then usage_url+="&models=${models//,/+}"; fi
    if [[ -n "$projects" ]]; then usage_url+="&project_ids=${projects//,/+}"; fi
    if [[ -n "$api_keys" ]]; then usage_url+="&api_key_ids=${api_keys//,/+}"; fi
    if [[ -n "$users" ]]; then usage_url+="&user_ids=${users//,/+}"; fi

    # The costs endpoint only supports daily buckets, whatever the usage bucket is.
    local cost_url="${cost_base}?start_time=${start_ts}&end_time=${end_ts}&bucket_width=1d"

    local usage_pages usage_status usage_error cost_pages cost_status cost_error
    _aiquotas_fetch_pages usage_pages usage_status usage_error \
        "$usage_url" "$timeout" "$max_pages" "usage" "Authorization" "Bearer $usage_key" \
        -H "Accept: application/json"
    _aiquotas_fetch_pages cost_pages cost_status cost_error \
        "$cost_url" "$timeout" "$max_pages" "cost" "Authorization" "Bearer $cost_key" \
        -H "Accept: application/json"

    local usage_records cost_records
    usage_records=$(jq -c --argjson ws "$start_ts" --argjson we "$end_ts" '
        [
            .[] | (.data // [])[] | (.results // [])[] |
            {
                metric_kind: "token_usage",
                value: (if (.input_tokens // null) != null
                        then ((.input_tokens // 0) + (.output_tokens // 0))
                        else null end),
                limit: null,
                remaining: null,
                unit: "token",
                currency: null,
                window_start: $ws,
                window_end: $we,
                reset_at: null,
                source: "official",
                status: "ok",
                error: null,
                dimensions: {model: (.model // null),
                     input_tokens: (.input_tokens // null),
                     cached_input_tokens: (.input_cached_tokens // null),
                     cache_creation_tokens: null,
                     output_tokens: (.output_tokens // null),
                     requests: (.num_model_requests // null),
                     project: (.project_id // null),
                     line_item: null,
                     resource: null}
            }
        ]' <<<"$usage_pages" 2>/dev/null) || usage_records='[]'
    cost_records=$(jq -c --argjson ws "$start_ts" --argjson we "$end_ts" '
        [
            .[] | (.data // [])[] | (.results // [])[] |
            (.amount.value // null) as $value |
            (.amount.currency // null) as $ccy |
            {
                metric_kind: "monetary_spend",
                value: $value,
                limit: null,
                remaining: null,
                unit: "currency",
                currency: (if $ccy == null then null else ($ccy | ascii_upcase) end),
                window_start: $ws,
                window_end: $we,
                reset_at: null,
                source: "official",
                status: "ok",
                error: null,
                dimensions: {model: null,
                     input_tokens: null, cached_input_tokens: null,
                     cache_creation_tokens: null, output_tokens: null,
                     requests: null, project: (.project_id // null),
                     line_item: (.line_item // null),
                     resource: null}
            }
        ]' <<<"$cost_pages" 2>/dev/null) || cost_records='[]'

    local final_status final_error
    _aiquotas_merge_outcome final_status final_error \
        "$usage_status" "$usage_error" "$cost_status" "$cost_error"

    _aiquotas_emit_document openai "$final_status" "$final_error" \
        "$(jq -nc --argjson a "$usage_records" --argjson b "$cost_records" '$a + $b')"
}
