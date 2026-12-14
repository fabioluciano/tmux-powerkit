#!/usr/bin/env bash
# Plugin: livetennis
# Description: Live tennis matches from livetennisapi.com.
# Dependencies: curl, jq

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/contract/plugin_contract.sh"

_LIVETENNIS_URL="https://api.livetennisapi.com/api/public/v1/matches?status=live&limit=200"
_LIVETENNIS_MAX_BYTES=2097152

# Validates the API page and turns it into {"rows": [...], "partial": bool}.
# Any unexpected shape is an error, so a bad response never replaces good data.
_LIVETENNIS_JQ='
def pyor($d): if . == null or . == false or . == 0 or . == "" or . == [] or . == {} then $d else . end;
def clean($key; $limit):
    if type != "string" then ""
    else (if $key != "" then split($key) | join("[redacted]") else . end)
        | gsub("[\\p{C}#|]"; " ") | [splits("\\s+") | select(. != "")] | join(" ") | .[:$limit]
    end;
def int_in($lo; $hi): type == "number" and . == floor and . >= $lo and . <= $hi;
def score_text($key):
    if . == null then "score unavailable"
    elif type != "object" or (.server | . != null and . != 1 and . != 2) then error("score")
    elif .games == null or .games == [] then "score unavailable"
    else
        .games as $g
        | if ($g | type) != "array" or ($g | length) != 2 or any($g[]; type != "array")
            or ($g[0] | length) != ($g[1] | length) or ($g[0] | length) < 1 or ($g[0] | length) > 5
            or any($g[][]; int_in(0; 1000) | not)
          then error("games") else . end
        | ([range($g[0] | length) as $i | "\($g[0][$i])-\($g[1][$i])"] | join(" ")) as $games
        | (.points // null) as $p
        | if $p != null and (($p | type) != "array" or (($p | length) != 0 and ($p | length) != 2)
            or any($p[]; . != null and type != "string"))
          then error("points") else . end
        | $games
          + (if ($p // []) | length > 0
             then " (" + ([$p[] | clean($key; 8) | if . == "" then "?" else . end] | join("-")) + ")"
             else "" end)
          + (if .is_tiebreak == true then " (tiebreak)" else "" end)
          + (if .stale == true then " (score stale)" else "" end)
    end;
def snapshot($key):
    if type != "object" or (.data | type) != "array" then error("data") else . end
    | .data as $data
    | (if has("meta") then .meta else {} end) as $meta
    | if ($data | length) > 200 or ($meta | type) != "object" then error("page") else . end
    | $meta.total as $total
    | (if $meta | has("has_more") then $meta.has_more else false end) as $more
    | if ($more | type) != "boolean" or ($total != null and ($total | int_in(0; 1e15) | not))
      then error("metadata") else . end
    | {
        rows: [
            $data[]
            | if type != "object" then error("match") else . end
            | if (.status | IN("live", "upcoming", "completed", "cancelled")) | not
              then error("status") else . end
            | select(.status == "live")
            | (.players | pyor({})) as $players
            | if ($players | type) != "object" then error("players") else . end
            | [$players.p1, $players.p2
               | pyor({})
               | if type != "object" then error("player") else . end
               | .name | clean($key; 128) | if . == "" then "Unknown player" else . end] as $names
            | {name1: $names[0], name2: $names[1], score: (.score | score_text($key) | clean($key; 80))}
        ],
        partial: ($more or ($data | length) == 200 or ($total != null and $total > ($data | length)))
      };
'

plugin_get_metadata() {
    metadata_set "id" "livetennis"
    metadata_set "name" "Live tennis"
    metadata_set "description" "Live tennis matches"
}

plugin_check_dependencies() {
    require_cmd "curl" || return 1
    require_cmd "jq" || return 1
    return 0
}

plugin_declare_options() {
    declare_option "player" "string" "" "Local player name filter"
    declare_option "icon" "icon" "T" "Plugin icon"
    # The free API plan allows 100 requests a day; 900s keeps it at 96.
    declare_option "cache_ttl" "number" "900" "Cache duration in seconds"
}

plugin_get_content_type() { printf 'dynamic'; }
plugin_get_presence() { printf 'always'; }

# Prints the validated snapshot JSON; non-zero on any failure.
_livetennis_fetch() {
    local key="$1" body code
    body=$(mktemp "${TMPDIR:-/tmp}/powerkit-livetennis.XXXXXX") || return 1
    # The key goes through stdin (-H @-), never argv; redirects are refused.
    code=$(printf 'X-API-Key: %s\n' "$key" | curl -s --proto '=https' --max-redirs 0 \
        --max-time 8 --max-filesize "$_LIVETENNIS_MAX_BYTES" \
        -H @- -H 'Accept: application/json' -o "$body" -w '%{http_code}' \
        "$_LIVETENNIS_URL" 2>/dev/null)
    if [[ "$code" == 200 ]] && (($(wc -c <"$body") <= _LIVETENNIS_MAX_BYTES)) &&
        jq -c --arg key "$key" "$_LIVETENNIS_JQ"' snapshot($key)' "$body" 2>/dev/null; then
        rm -f "$body"
        return 0
    fi
    rm -f "$body"
    return 1
}

plugin_collect() {
    local key="${LIVETENNIS_API_KEY:-}" snapshot fields
    plugin_data_set "error" ""
    if [[ -z "$key" ]]; then
        plugin_data_set "error" "Set LIVETENNIS_API_KEY"
        return 0
    fi
    # Printable ASCII only: the key becomes an HTTP header.
    if ((${#key} > 1024)) || [[ "$(printf '%s' "$key" | LC_ALL=C tr -d '!-~'; printf x)" != x ]]; then
        plugin_data_set "error" "Invalid LIVETENNIS_API_KEY"
        return 0
    fi

    snapshot=$(_livetennis_fetch "$key") || return 1
    fields=$(jq -r --arg key "$key" --arg player "$(get_option "player")" "$_LIVETENNIS_JQ"'
        .rows as $rows
        | ($player | clean($key; 128) | ascii_downcase) as $q
        | (first($rows[] | select($q == "" or (.name1 | ascii_downcase | contains($q))
                                 or (.name2 | ascii_downcase | contains($q)))) // null) as $sel
        | (if $sel != null then "\($sel.name1 | clean($key; 32)) vs \($sel.name2 | clean($key; 32)) \($sel.score)"
           elif ($rows | length) > 0 and $q != "" then "No matching live matches"
           else "No live matches" end) as $text
        | [$text, ($rows | length | tostring), (.partial | tostring)] | join("\u001f")' <<<"$snapshot") || return 1

    local text count partial
    IFS=$'\x1f' read -r text count partial <<<"$fields"
    plugin_data_set "text" "$text"
    plugin_data_set "count" "$count"
    plugin_data_set "partial" "$partial"
}

plugin_render() {
    local error
    error=$(plugin_data_get "error")
    [[ -n "$error" ]] && { printf '%s' "$error"; return; }
    local suffix=""
    [[ "$(plugin_data_get "partial")" == "true" ]] && suffix=" (partial)"
    printf '%s · %s live%s' "$(plugin_data_get "text")" "$(plugin_data_get "count")" "$suffix"
}

plugin_get_state() {
    [[ -n "$(plugin_data_get "error")" ]] && { printf 'failed'; return; }
    [[ -n "$(plugin_data_get "text")" ]] && printf 'active' || printf 'failed'
}

plugin_get_health() {
    [[ -n "$(plugin_data_get "error")" ]] && { printf 'error'; return; }
    [[ "$(plugin_data_get "partial")" == "true" ]] && printf 'warning' || printf 'ok'
}

plugin_get_context() {
    [[ -n "$(plugin_data_get "error")" ]] && { printf 'unconfigured'; return; }
    [[ "$(plugin_data_get "partial")" == "true" ]] && printf 'partial' || printf 'live'
}

plugin_get_icon() { get_option "icon"; }
