#!/usr/bin/env bash
# =============================================================================
# src/plugins/aiquotas/_http.sh — Aiquotas HTTP-specific helpers
# Plan: .omo/plans/aiquotas-refactor.md (post-refactor consolidation)
# =============================================================================
# HTTP compatibility seams, status mapping, and error message extraction.
# Generic HTTP helpers come from utils/api.sh.
# Time helpers come from utils/time.sh (time_iso_*, time_epoch_*).
#
# Loaded eagerly by aiquotas.sh.
# =============================================================================

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/core/guard.sh"
source_guard "aiquotas_http" && return 0

# Credential-safe HTTPS GET. The credential header goes to curl via stdin
# (`-H @-`), never argv. Redirects are refused so a credential cannot follow a
# 3xx to another host, and only https is allowed. The real HTTP status is read
# with `-w`, so a 429 with an empty body is still a 429.
# Usage: _aiquotas_http_get_meta_authed out_body out_status url timeout header_name header_value [curl_args...]
# Returns curl's exit code; on transport failure body="" and status="000".
_aiquotas_http_get_meta_authed() {
    local -n _hga_body="$1" _hga_status="$2"
    local _hga_url="$3" _hga_timeout="${4:-5}" _hga_name="$5" _hga_value="$6"
    shift 6
    local _hga_raw _hga_rc
    _hga_raw=$(printf '%s: %s\n' "$_hga_name" "$_hga_value" | curl -s \
        --proto '=https' --max-redirs 0 \
        --connect-timeout "$_hga_timeout" \
        --max-time "$((_hga_timeout * 2))" \
        -H @- -w '%{http_code}' "$@" "$_hga_url" 2>/dev/null)
    _hga_rc=$?
    if ((_hga_rc != 0 || ${#_hga_raw} < 3)); then
        _hga_body=""
        _hga_status="000"
        return "$((_hga_rc != 0 ? _hga_rc : 1))"
    fi
    _hga_status="${_hga_raw: -3}"
    _hga_body="${_hga_raw%???}"
}

# Decide which credential may be sent to an endpoint.
# The official URL uses the provider's own key. Any other URL must be https and
# must use its own POWERKIT_AIQUOTAS_<ENDPOINT>_KEY, so an official key is never
# sent to a third-party host. Returns 1 (no HTTP call) when not allowed.
# Usage: _aiquotas_resolve_endpoint_auth out_key endpoint_id url official_key
_aiquotas_resolve_endpoint_auth() {
    local -n _rea_key="$1"
    local _rea_id="$2" _rea_url="$3" _rea_official="$4"
    local _rea_upper="${_rea_id^^}" _rea_var
    [[ "$_rea_url" == https://* ]] || return 1
    if [[ "$_rea_url" == "${AIQUOTAS_DEFAULT_URLS[$_rea_id]:-}" ]]; then
        _rea_key="$_rea_official"
    else
        _rea_var="POWERKIT_AIQUOTAS_${_rea_upper}_KEY"
        _rea_key="${!_rea_var:-}"
    fi
    [[ -n "$_rea_key" ]]
}

# Map a numeric HTTP status to the canonical status enum used in
# provider_outcomes: 2xx->ok, 401/403->unauthorized, 429->rate_limited, else->unavailable.
_aiquotas_http_status_to_canonical() {
    local status="$1"
    case "$status" in
    2*) printf 'ok' ;;
    401 | 403) printf 'unauthorized' ;;
    429) printf 'rate_limited' ;;
    *) printf 'unavailable' ;;
    esac
}

# Compose a human-readable error string from a non-2xx HTTP body. Prefers
# the provider's error.message; falls back to a placeholder when empty.
_aiquotas_http_status_error_message() {
    local body="$1"
    local endpoint="$2"
    if [[ -z "$body" ]]; then
        printf '%s: HTTP response body empty' "$endpoint"
        return
    fi
    local msg
    msg=$(jq -r '
        if type == "object" and (.error.message // null) != null
        then .error.message
        elif type == "object" and (.message // null) != null
        then .message
        else "" end' <<<"$body" 2>/dev/null) || msg=""
    if [[ -z "$msg" ]]; then
        printf '%s: HTTP error response' "$endpoint"
    else
        printf '%s: %s' "$endpoint" "$msg"
    fi
}

# Fetch every page of a has_more/next_page report (Anthropic and OpenAI admin
# APIs). The cursor is URL-encoded because it may contain + & = characters.
# Hitting max_pages with has_more still true is reported as unavailable so a
# truncated report never looks complete; pages fetched so far are kept.
# Usage: _aiquotas_fetch_pages out_pages out_status out_error url timeout max_pages label header_name header_value [curl_args...]
# out_pages is a JSON array holding one parsed response per page.
_aiquotas_fetch_pages() {
    local -n _fp_pages="$1" _fp_status="$2" _fp_error="$3"
    local _fp_url="$4" _fp_timeout="$5" _fp_max="$6" _fp_label="$7" _fp_hname="$8" _fp_hvalue="$9"
    shift 9
    local _fp_cursor="" _fp_n=0 _fp_body _fp_code _fp_page_url _fp_more _fp_next
    _fp_pages='[]'
    _fp_status="ok"
    _fp_error=""
    while :; do
        _fp_page_url="$_fp_url"
        if [[ -n "$_fp_cursor" ]]; then
            _fp_page_url+="&page=$(jq -rn --arg c "$_fp_cursor" '$c | @uri')"
        fi
        _aiquotas_http_get_meta_authed _fp_body _fp_code "$_fp_page_url" "$_fp_timeout" \
            "$_fp_hname" "$_fp_hvalue" "$@" || {
            _fp_status="unavailable"
            _fp_error="$_fp_label fetch transport failure"
            return 0
        }
        if [[ "$_fp_code" != 2* ]]; then
            _fp_status=$(_aiquotas_http_status_to_canonical "$_fp_code")
            _fp_error=$(_aiquotas_http_status_error_message "$_fp_body" "$_fp_label")
            return 0
        fi
        if ! _fp_pages=$(jq -c --argjson b "$_fp_body" '. + [$b]' <<<"$_fp_pages" 2>/dev/null); then
            _fp_pages='[]'
            _fp_status="malformed"
            _fp_error="$_fp_label response is not JSON"
            return 0
        fi
        _fp_n=$((_fp_n + 1))
        IFS=$'\t' read -r _fp_more _fp_next < <(
            jq -r '[(.has_more // false | tostring), (.next_page // "")] | @tsv' <<<"$_fp_body" 2>/dev/null)
        [[ "$_fp_more" == "true" && -n "$_fp_next" ]] || return 0
        if ((_fp_n >= _fp_max)); then
            _fp_status="unavailable"
            _fp_error="$_fp_label pagination truncated at max_pages=$_fp_max"
            return 0
        fi
        _fp_cursor="$_fp_next"
    done
}

# Merge two endpoint outcomes: the first failure wins, errors are joined.
# Usage: _aiquotas_merge_outcome out_status out_error status1 error1 status2 error2
_aiquotas_merge_outcome() {
    local -n _mo_status="$1" _mo_error="$2"
    _mo_status="$3"
    _mo_error="$4"
    if [[ "$5" != "ok" ]]; then
        if [[ "$_mo_status" == "ok" ]]; then
            _mo_status="$5"
            _mo_error="$6"
        else
            _mo_error="${_mo_error:+$_mo_error; }$6"
        fi
    fi
}

# Print the canonical document for an official adapter.
# Usage: _aiquotas_emit_document provider status error records_json
_aiquotas_emit_document() {
    jq -nc --arg p "$1" --arg st "$2" --arg er "$3" --argjson recs "$4" '
        {schema_version: 1, records: $recs,
         provider_outcomes: [{provider: $p, source: "official", status: $st,
                              error: (if $er == "" then null else $er end)}]}'
}

log_debug "aiquotas_http" "Aiquotas HTTP-specific helpers loaded"
