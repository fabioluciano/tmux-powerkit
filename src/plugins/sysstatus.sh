#!/usr/bin/env bash
# =============================================================================
# Plugin: sysstatus
# Description: Display aggregated system health badge (OK/WARN/CRIT)
# Dependencies: None (POSIX commands only)
# =============================================================================

POWERKIT_ROOT="${POWERKIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
. "${POWERKIT_ROOT}/src/contract/plugin_contract.sh"

# =============================================================================
# Plugin Contract: Metadata
# =============================================================================

plugin_get_metadata() {
    metadata_set "id" "sysstatus"
    metadata_set "name" "System Status"
    metadata_set "description" "Display aggregated system health badge"
}

# =============================================================================
# Plugin Contract: Dependencies
# =============================================================================

plugin_check_dependencies() {
    # All commands are POSIX: ps, free/awk, df, cat
    # Platform-specific: top (available everywhere), vm_stat/sysctl (macOS)
    return 0
}

# =============================================================================
# Plugin Contract: Options
# =============================================================================

plugin_declare_options() {
    declare_option "icon" "icon" $'\U000F05F6' "Plugin icon (heart-pulse)"
    declare_option "cpu_warning" "number" "70" "CPU warning threshold (%)"
    declare_option "cpu_critical" "number" "90" "CPU critical threshold (%)"
    declare_option "mem_warning" "number" "80" "Memory warning threshold (%)"
    declare_option "mem_critical" "number" "95" "Memory critical threshold (%)"
    declare_option "disk_warning" "number" "80" "Disk warning threshold (%)"
    declare_option "disk_critical" "number" "95" "Disk critical threshold (%)"
    declare_option "temp_warning" "number" "75" "Temperature warning threshold (°C)"
    declare_option "temp_critical" "number" "90" "Temperature critical threshold (°C)"
    declare_option "format" "string" "badge" "Display format: badge, count, detail"
    declare_option "cache_ttl" "number" "10" "Cache duration in seconds"
}

# =============================================================================
# Plugin Contract: Implementation
# =============================================================================

plugin_get_content_type() { printf 'dynamic'; }
plugin_get_presence() { printf 'always'; }

plugin_get_state() { printf 'active'; }

plugin_get_health() {
    local cpu_health mem_health disk_health temp_health

    cpu_health=$(plugin_data_get "cpu_health")
    mem_health=$(plugin_data_get "mem_health")
    disk_health=$(plugin_data_get "disk_health")
    temp_health=$(plugin_data_get "temp_health")

    # Aggregate using health_max; missing core metrics degrade health instead of reporting ok
    local worst_health="ok"
    local missing=0 m

    for m in "$cpu_health" "$mem_health" "$disk_health"; do
        case "$m" in
        ok | warning | error) worst_health=$(health_max "$worst_health" "$m") ;;
        *) ((++missing)) ;;
        esac
    done

    [[ -n "$temp_health" && "$temp_health" != "unknown" ]] && worst_health=$(health_max "$worst_health" "$temp_health")

    if ((missing == 3)); then
        worst_health=$(health_max "$worst_health" "error")
    elif ((missing > 0)); then
        worst_health=$(health_max "$worst_health" "warning")
    fi

    printf '%s' "$worst_health"
}

plugin_get_context() {
    plugin_context_from_health "$(plugin_get_health)" "system"
}

plugin_get_icon() {
    get_option "icon"
}

# =============================================================================
# System Metrics Collection (Private Functions)
# =============================================================================

_shared_metric_health() {
    local plugin="$1"
    local key="$2"
    local warn_th="$3"
    local crit_th="$4"
    local value
    value=$(_datastore_get "$plugin" "$key")

    [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
    evaluate_threshold_health "${value%%.*}" "$warn_th" "$crit_th"
}

_collect_cpu_health() {
    local warn_th crit_th
    warn_th=$(get_option "cpu_warning")
    crit_th=$(get_option "cpu_critical")

    _shared_metric_health "cpu" "percent" "$warn_th" "$crit_th" && return 0

    local cpu_pct=""

    if is_macos; then
        # macOS: top -l1 sample (busy = 100 - idle so user+sys are counted)
        cpu_pct=$(top -l1 2>/dev/null | awk '/^CPU usage/ {if (match($0, /[0-9]+(\.[0-9]+)?%[[:space:]]*idle/)) {s=substr($0, RSTART, RLENGTH); sub(/%.*/, "", s); v=100-s; if (v<0) v=0; printf "%.0f", v}}')
    elif is_linux; then
        # Linux: top -bn1 batch mode (busy = 100 - idle so us+sy+wa+... are counted)
        cpu_pct=$(top -bn1 2>/dev/null | awk '/^%Cpu/ {if (match($0, /[0-9]+(\.[0-9]+)?[[:space:]]*%?[[:space:]]*id/)) {s=substr($0, RSTART, RLENGTH); sub(/[^0-9.].*/, "", s); v=100-s; if (v<0) v=0; printf "%.0f", v}}')
    fi

    if [[ ! "$cpu_pct" =~ ^[0-9]+$ ]]; then
        printf 'unknown'
        return 1
    fi

    evaluate_threshold_health "$cpu_pct" "$warn_th" "$crit_th"
}

_collect_mem_health() {
    local warn_th crit_th
    warn_th=$(get_option "mem_warning")
    crit_th=$(get_option "mem_critical")

    _shared_metric_health "memory" "percent" "$warn_th" "$crit_th" && return 0

    local mem_pct=""

    if is_macos; then
        # macOS: memory_pressure
        local free_pct
        free_pct=$(memory_pressure 2>/dev/null | awk '/System-wide memory free percentage:/ {gsub(/%/,"",$5); print $5}')
        if [[ "$free_pct" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            mem_pct=$((100 - ${free_pct%%.*}))
        fi
    elif is_linux; then
        # Linux: /proc/meminfo
        local mem_info
        mem_info=$(awk '/^MemAvailable/ {avail=$2} /^MemTotal/ {total=$2} END {if (total>0) printf "%.0f", (total-avail)/total*100}' /proc/meminfo 2>/dev/null)
        [[ "$mem_info" =~ ^[0-9]+$ ]] && mem_pct="$mem_info"
    fi

    if [[ ! "$mem_pct" =~ ^[0-9]+$ ]]; then
        printf 'unknown'
        return 1
    fi

    evaluate_threshold_health "$mem_pct" "$warn_th" "$crit_th"
}

_collect_disk_health() {
    local warn_th crit_th
    warn_th=$(get_option "disk_warning")
    crit_th=$(get_option "disk_critical")

    _shared_metric_health "disk" "max_percent" "$warn_th" "$crit_th" && return 0

    # Cross-platform: df -h /
    local disk_pct
    disk_pct=$(df / 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}')

    if [[ ! "$disk_pct" =~ ^[0-9]+$ ]]; then
        printf 'unknown'
        return 1
    fi

    evaluate_threshold_health "$disk_pct" "$warn_th" "$crit_th"
}

_collect_temp_health() {
    local warn_th crit_th
    warn_th=$(get_option "temp_warning")
    crit_th=$(get_option "temp_critical")

    if [[ "$(_datastore_get "temperature" "available")" == "1" ]]; then
        _shared_metric_health "temperature" "temp_c" "$warn_th" "$crit_th" && return 0
    fi

    local temp_c=""

    if is_macos; then
        # macOS: osx-cpu-temp or smctemp if available
        if has_cmd "osx-cpu-temp"; then
            temp_c=$(osx-cpu-temp 2>/dev/null | awk '{gsub(/°C/,""); print $1}')
        elif has_cmd "smctemp"; then
            temp_c=$(smctemp 2>/dev/null | awk '{print $2}')
        fi
    elif is_linux; then
        # Linux: /sys/class/thermal/thermal_zone0/temp (millidegrees)
        if [[ -f /sys/class/thermal/thermal_zone0/temp ]]; then
            temp_c=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
            if [[ "$temp_c" =~ ^[0-9]+$ ]]; then
                temp_c=$((temp_c / 1000))
            else
                temp_c=""
            fi
        fi
    fi

    # If no temp available, skip (don't affect health)
    [[ -z "$temp_c" ]] && return 1

    evaluate_threshold_health "$temp_c" "$warn_th" "$crit_th"
}

# =============================================================================
# Main Logic
# =============================================================================

plugin_collect() {
    local cpu_health mem_health disk_health temp_health
    cpu_health=$(_collect_cpu_health) || true
    mem_health=$(_collect_mem_health) || true
    disk_health=$(_collect_disk_health) || true

    plugin_data_set "cpu_health" "${cpu_health:-unknown}"
    plugin_data_set "mem_health" "${mem_health:-unknown}"
    plugin_data_set "disk_health" "${disk_health:-unknown}"

    temp_health=$(_collect_temp_health) || temp_health=""
    plugin_data_set "temp_health" "$temp_health"

    # Return failure only if all core metrics failed so stale cache is preserved
    [[ "${cpu_health:-unknown}" == "unknown" && "${mem_health:-unknown}" == "unknown" && "${disk_health:-unknown}" == "unknown" ]] && return 1
    return 0
}

plugin_render() {
    local format health cpu_health mem_health disk_health temp_health
    format=$(get_option "format")
    health=$(plugin_get_health)
    cpu_health=$(plugin_data_get "cpu_health")
    mem_health=$(plugin_data_get "mem_health")
    disk_health=$(plugin_data_get "disk_health")
    temp_health=$(plugin_data_get "temp_health")

    case "$format" in
    count)
        local warn_count=0 crit_count=0 unknown_count=0 m

        for m in "$cpu_health" "$mem_health" "$disk_health" "$temp_health"; do
            [[ "$m" == "warning" ]] && ((++warn_count))
            [[ "$m" == "error" ]] && ((++crit_count))
        done
        for m in "$cpu_health" "$mem_health" "$disk_health"; do
            [[ -z "$m" || "$m" == "unknown" ]] && ((++unknown_count))
        done
        if ((crit_count > 0)); then
            printf '%d CRIT' "$crit_count"
        elif ((warn_count > 0)); then
            printf '%d WARN' "$warn_count"
        elif ((unknown_count > 0)); then
            printf '%d UNK' "$unknown_count"
        else
            printf 'OK'
        fi
        ;;
    detail)
        local details=()

        case "$cpu_health" in
        error) details+=("CPU CRIT") ;;
        warning) details+=("CPU WARN") ;;
        ok) ;;
        *) details+=("CPU UNK") ;;
        esac
        case "$mem_health" in
        error) details+=("MEM CRIT") ;;
        warning) details+=("MEM WARN") ;;
        ok) ;;
        *) details+=("MEM UNK") ;;
        esac
        case "$disk_health" in
        error) details+=("DISK CRIT") ;;
        warning) details+=("DISK WARN") ;;
        ok) ;;
        *) details+=("DISK UNK") ;;
        esac
        [[ "$temp_health" == "error" ]] && details+=("TEMP CRIT")
        [[ "$temp_health" == "warning" ]] && details+=("TEMP WARN")

        if [[ ${#details[@]} -eq 0 ]]; then
            printf 'OK'
        else
            join_with_separator "|" "${details[@]}"
        fi
        ;;
    badge | *)
        case "$health" in
        error) printf 'CRIT' ;;
        warning) printf 'WARN' ;;
        *) printf 'OK' ;;
        esac
        ;;
    esac
}
