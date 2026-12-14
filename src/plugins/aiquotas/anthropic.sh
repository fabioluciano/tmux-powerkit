#!/usr/bin/env bash
# =============================================================================
# aiquotas adapter — anthropic
# Plan: .omo/plans/aiquotas-refactor.md
# =============================================================================
# Companion adapter for the aiquotas plugin. Provides _aiquotas_collect_anthropic
# which emits a canonical metrics document for the Anthropic official endpoint.
#
# Loaded lazily by _aiquotas_load_provider in the entry point. NEVER source this
# file directly — go through the loader.
# =============================================================================

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/core/guard.sh"
source_guard "aiquotas_anthropic" && return 0

# -----------------------------------------------------------------------------
# Anthropic adapter
# -----------------------------------------------------------------------------
#
# Collects token usage (paginated) and cost (cents -> monetary) from the
# official Anthropic Admin API. Sources:
#   * Usage:  GET {anthropic_usage_url}?starting_at=...&ending_at=...&bucket_width=...
#             Authorization headers: x-api-key + anthropic-version
#   * Cost:   GET {anthropic_cost_url}?starting_at=...&ending_at=...&bucket_width=...
#
# Returns the canonical JSON document on stdout. Exits 0 even on partial
# failure (document carries a provider_outcomes entry with the error);
# exits non-zero only when jq cannot assemble a valid envelope.

_aiquotas_collect_anthropic() {
    local official_key="${ANTHROPIC_ADMIN_KEY:-${ANTHROPIC_API_KEY:-}}"
    local usage_base cost_base timeout window bucket max_pages
    usage_base=$(get_option "anthropic_usage_url")
    cost_base=$(get_option "anthropic_cost_url")
    timeout=$(get_option "timeout")
    window=$(get_option "report_window_days")
    bucket=$(get_option "usage_bucket_width")
    max_pages=$(get_option "max_pages")

    if [[ -z "$usage_base" || -z "$cost_base" ]]; then
        _aiquotas_emit_document anthropic unconfigured "anthropic usage/cost URL not configured" '[]'
        return 0
    fi

    local usage_key cost_key
    if ! _aiquotas_resolve_endpoint_auth usage_key anthropic_usage "$usage_base" "$official_key" ||
        ! _aiquotas_resolve_endpoint_auth cost_key anthropic_cost "$cost_base" "$official_key"; then
        _aiquotas_emit_document anthropic unconfigured \
            "ANTHROPIC_ADMIN_KEY not set, or a custom URL lacks https/POWERKIT_AIQUOTAS_ANTHROPIC_{USAGE,COST}_KEY" '[]'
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

    # Filter CSVs (sent only when non-empty).
    local group_by models workspaces api_keys
    group_by=$(get_option "anthropic_group_by")
    models=$(get_option "anthropic_models")
    workspaces=$(get_option "anthropic_workspace_ids")
    api_keys=$(get_option "anthropic_api_key_ids")

    local iso_start iso_end
    iso_start=$(_aiquotas_iso_start "$window")
    iso_end=$(_aiquotas_iso_end)

    local usage_url="${usage_base}?starting_at=${iso_start}&ending_at=${iso_end}&bucket_width=${bucket}"
    if [[ -n "$models" ]]; then usage_url+="&models%5B%5D=${models//,/+}"; fi
    if [[ -n "$workspaces" ]]; then usage_url+="&workspace_ids%5B%5D=${workspaces//,/+}"; fi
    if [[ -n "$api_keys" ]]; then usage_url+="&api_key_ids%5B%5D=${api_keys//,/+}"; fi
    if [[ -n "$group_by" ]]; then usage_url+="&group_by%5B%5D=${group_by//,/+}"; fi

    # The cost report only supports daily buckets, whatever the usage bucket is.
    local cost_url="${cost_base}?starting_at=${iso_start}&ending_at=${iso_end}&bucket_width=1d"

    local usage_pages usage_status usage_error cost_pages cost_status cost_error
    _aiquotas_fetch_pages usage_pages usage_status usage_error \
        "$usage_url" "$timeout" "$max_pages" "usage" "x-api-key" "$usage_key" \
        -H "anthropic-version: 2023-06-01" -H "Accept: application/json"
    _aiquotas_fetch_pages cost_pages cost_status cost_error \
        "$cost_url" "$timeout" "$max_pages" "cost" "x-api-key" "$cost_key" \
        -H "anthropic-version: 2023-06-01" -H "Accept: application/json"

    local usage_records cost_records
    usage_records=$(jq -c --arg ws "$iso_start" --arg we "$iso_end" '
        [
            .[] | (.data // [])[] | (.results // [])[] |
            ((.cache_creation // null) as $cc |
             if $cc == null then null
             else (($cc.ephemeral_5m_input_tokens // 0) + ($cc.ephemeral_1h_input_tokens // 0)) end) as $created |
            {
                metric_kind: "token_usage",
                value: (if (.uncached_input_tokens // null) != null
                        then ((.uncached_input_tokens // 0)
                            + (.output_tokens // 0)
                            + ($created // 0)
                            + (.cache_read_input_tokens // 0))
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
                     input_tokens: (.uncached_input_tokens // null),
                     cached_input_tokens: (.cache_read_input_tokens // null),
                     cache_creation_tokens: $created,
                     output_tokens: (.output_tokens // null),
                     requests: null,
                     project: null,
                     line_item: null,
                     resource: null}
            }
        ]' <<<"$usage_pages" 2>/dev/null) || usage_records='[]'
    cost_records=$(jq -c --arg ws "$iso_start" --arg we "$iso_end" '
        [
            .[] | (.data // [])[] | (.results // [])[] |
            # Anthropic cost `amount` is a decimal string in cents.
            (try ((.amount | tonumber) / 100) catch null) as $amount |
            {
                metric_kind: "monetary_spend",
                value: $amount,
                limit: null,
                remaining: null,
                unit: "currency",
                currency: (.currency // null),
                window_start: $ws,
                window_end: $we,
                reset_at: null,
                source: "official",
                status: "ok",
                error: null,
                dimensions: {model: (.model // null),
                     input_tokens: null, cached_input_tokens: null,
                     cache_creation_tokens: null, output_tokens: null,
                     requests: null, project: null, line_item: null,
                     resource: null}
            }
        ]' <<<"$cost_pages" 2>/dev/null) || cost_records='[]'

    # USAGE is the primary signal: its failure status wins over COST's.
    local final_status final_error
    _aiquotas_merge_outcome final_status final_error \
        "$usage_status" "$usage_error" "$cost_status" "$cost_error"

    _aiquotas_emit_document anthropic "$final_status" "$final_error" \
        "$(jq -nc --argjson a "$usage_records" --argjson b "$cost_records" '$a + $b')"
}
