#!/usr/bin/env bash
#
# update-waf-ips.sh
#
# Server-wide WAF IP allowlist updater for Nginx (shared by webserver & proxy).
# Fetches/generates provider IP lists once per server under /etc/nginx/waf/:
#
#   /etc/nginx/waf/bypass-ips.conf          127.0.0.1, ::1, and OUR_IPS from /root/.rslcfg
#   /etc/nginx/waf/static-ips.conf          Manually maintained server-wide bypass IPs (created once)
#   /etc/nginx/waf/<provider>-ips.conf      geo entries ("<ip/cidr> 1;")
#   /etc/nginx/waf/<provider>-realip.conf   real_ip_header + real_ip_recursive + set_real_ip_from
#   /etc/nginx/waf/geo.conf                 Global geo $realip_remote_addr blocks (http context)
#   /etc/nginx/waf/enforce-<provider>.conf  Reusable server {} snippet (realip + 403 block)
#
# Usage:
#   update-waf-ips.sh [OPTIONS] [PROVIDER...]
#
# Options:
#   --init        Bootstrap/migrate server: generate all provider configs, hook geo.conf
#                 into /etc/nginx/conf.d/global-maps.conf, and install cron job
#   --no-reload   Write files and run nginx -t, but do not reload Nginx (env: NO_RELOAD=1)
#   --force       Rewrite files even if IP lists did not change (env: FORCE=1)
#   -h, --help    Show this help
#
# Providers:
#   wedos         Dynamic list from https://ips.wedos.global/ips.txt
#   sucuri        Static list (https://docs.sucuri.net)
#   (default: all supported providers)
#
# Environment overrides:
#   WAF_DIR=/etc/nginx/waf
#   GLOBAL_MAPS=/etc/nginx/conf.d/global-maps.conf
#   CRON_FILE=/etc/cron.d/update-waf-ips
#   RSL_CFG=/root/.rslcfg
#   MIN_ENTRIES=3
#   NO_RELOAD=0
#   FORCE=0
#
# Exit codes:
#   0 = OK (updated or unchanged)
#   1 = Error (download, validation, nginx -t, reload)
#   2 = Invalid arguments

set -Eeuo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
SCRIPT_PATH="/root/scripts/rsl/std-webserver-nginx/scripts/update-waf-ips.sh"

WAF_DIR="${WAF_DIR:-/etc/nginx/waf}"
GLOBAL_MAPS="${GLOBAL_MAPS:-/etc/nginx/conf.d/global-maps.conf}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/update-waf-ips}"
RSL_CFG="${RSL_CFG:-/root/.rslcfg}"
MIN_ENTRIES="${MIN_ENTRIES:-3}"
NO_RELOAD="${NO_RELOAD:-0}"
FORCE="${FORCE:-0}"
INIT_MODE=0

ALL_PROVIDERS=(wedos sucuri)

SUCURI_IPS=(
    "192.88.134.0/23"
    "185.93.228.0/22"
    "66.248.200.0/22"
    "2a02:fe80::/29"
    "208.109.0.0/22"
)

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

log() {
    local level="$1"; shift
    local msg="$*"
    echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $msg"
    command -v logger >/dev/null 2>&1 && logger -t "$SCRIPT_NAME" "[$level] $msg" || true
}

die() {
    log ERROR "$*" >&2
    exit 1
}

usage() {
    cat >&2 <<EOF
Usage: $SCRIPT_NAME [OPTIONS] [PROVIDER...]

Options:
  --init        Initialize /etc/nginx/waf/, hook global-maps.conf, and install cron job
  --no-reload   Write configs and run nginx -t, but skip nginx reload
  --force       Rewrite configs even if no IPs changed
  -h, --help    Show this help

Providers (default: ${ALL_PROVIDERS[*]}):
  wedos         Dynamic IPs from https://ips.wedos.global/ips.txt
  sucuri        Static Sucuri WAF IP ranges

Examples:
  $SCRIPT_NAME --init           # First-time setup on new or existing server
  $SCRIPT_NAME                  # Update all providers (used by cron)
  $SCRIPT_NAME wedos            # Update Wedos IPs only
EOF
    exit 2
}

provider_realip_header() {
    case "$1" in
        wedos)  echo "X-Forwarded-For" ;;
        sucuri) echo "X-Sucuri-ClientIP" ;;
        *)      return 1 ;;
    esac
}

provider_source_desc() {
    case "$1" in
        wedos)  echo "https://ips.wedos.global/ips.txt" ;;
        sucuri) echo "static (Sucuri documented ranges)" ;;
        *)      return 1 ;;
    esac
}

is_supported_provider() {
    local p="$1" item
    for item in "${ALL_PROVIDERS[@]}"; do
        [[ "$item" == "$p" ]] && return 0
    done
    return 1
}

# Strictly validates IPv4/IPv6 addresses and CIDRs line-by-line (stdin -> stdout).
# Strips '#' comments and whitespace, rejects overly broad masks (/0-/7 v4, /0-/15 v6),
# rejects invalid octets/syntax, deduplicates and sorts.
validate_ip_list() {
    awk '
        function valid_v4(ip,   n, a, i) {
            n = split(ip, a, ".")
            if (n != 4) return 0
            for (i = 1; i <= 4; i++) {
                if (a[i] !~ /^[0-9]+$/ || a[i] > 255) return 0
            }
            return 1
        }
        function valid_v6(ip,   parts, n, i, dcolon) {
            if (ip ~ /:::/) return 0
            dcolon = gsub(/::/, "::", ip)
            if (dcolon > 1) return 0
            if (ip !~ /^[0-9A-Fa-f:]+$/) return 0
            if (index(ip, ":") == 0) return 0
            n = split(ip, parts, ":")
            if (n < 3 || n > 8) return 0
            for (i = 1; i <= n; i++) {
                if (length(parts[i]) > 4) return 0
            }
            return 1
        }
        {
            sub(/#.*/, "", $0)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
            if ($0 == "") next

            # Reject anything containing whitespace or unexpected characters
            if ($0 !~ /^[0-9A-Fa-f.:]+(\/[0-9]{1,3})?$/) next

            addr = $0; mask = ""
            if (index($0, "/") > 0) {
                if (split($0, p, "/") != 2) next
                addr = p[1]; mask = p[2]
            }

            if (index(addr, ".") > 0) {
                if (!valid_v4(addr)) next
                if (addr == "0.0.0.0") next
                if (mask != "" && (mask + 0 < 8 || mask + 0 > 32)) next
            } else {
                if (!valid_v6(addr)) next
                if (addr == "::") next
                if (mask != "" && (mask + 0 < 16 || mask + 0 > 128)) next
            }
            print tolower($0)
        }
    ' | sort -u
}

# Fetch raw IP list for a provider into output file.
fetch_provider_raw() {
    local provider="$1" out="$2"
    case "$provider" in
        wedos)
            local url="https://ips.wedos.global/ips.txt"
            log INFO "Fetching Wedos WAF IPs from ${url}"
            curl --fail --silent --show-error --location \
                 --proto '=https' --tlsv1.2 \
                 --connect-timeout 10 --max-time 60 \
                 --retry 3 --retry-delay 5 \
                 --output "$out" "$url" \
                || die "Failed to fetch Wedos IPs from ${url}"
            [[ -s "$out" ]] || die "Fetched Wedos IP list is empty."
            ;;
        sucuri)
            printf '%s\n' "${SUCURI_IPS[@]}" > "$out"
            ;;
        *)
            die "Unknown provider: '${provider}'"
            ;;
    esac
}

# Compare two files ignoring comment lines (timestamps change every run).
same_content() {
    [[ -f "$2" ]] || return 1
    cmp -s <(grep -v '^#' "$1") <(grep -v '^#' "$2")
}

# --------------------------------------------------------------------------
# Parse arguments
# --------------------------------------------------------------------------

PROVIDERS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --init)      INIT_MODE=1; shift ;;
        --no-reload) NO_RELOAD=1; shift ;;
        --force)     FORCE=1; shift ;;
        -h|--help)   usage ;;
        -*)          echo "Unknown option: $1" >&2; usage ;;
        *)           PROVIDERS+=("${1,,}"); shift ;;
    esac
done

if [[ ${#PROVIDERS[@]} -eq 0 ]]; then
    PROVIDERS=("${ALL_PROVIDERS[@]}")
else
    for p in "${PROVIDERS[@]}"; do
        is_supported_provider "$p" || die "Unknown provider '${p}'. Supported: ${ALL_PROVIDERS[*]}"
    done
fi

[[ $EUID -eq 0 ]] || die "This script must be run as root."

for bin in curl nginx flock awk install; do
    command -v "$bin" >/dev/null 2>&1 || die "Required command not found: $bin"
done

# --------------------------------------------------------------------------
# Global lock (serializes updates + nginx -t / reload across the server)
# --------------------------------------------------------------------------

LOCK_FILE="/run/lock/update-waf-ips.lock"
mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || die "Another instance of ${SCRIPT_NAME} is already running."

TMP_DIR="$(mktemp -d)"
STAGE_DIR="${TMP_DIR}/stage"
BACKUP_DIR="${TMP_DIR}/backup"
mkdir -p "$STAGE_DIR" "$BACKUP_DIR"

cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

# --------------------------------------------------------------------------
# Prepare WAF directory and static-ips.conf template
# --------------------------------------------------------------------------

mkdir -p "$WAF_DIR"
chmod 755 "$WAF_DIR"

STATIC_IPS="${WAF_DIR}/static-ips.conf"
if [[ ! -f "$STATIC_IPS" ]]; then
    cat > "$STATIC_IPS" <<'EOF'
# static-ips.conf
# Manually maintained server-wide bypass IPs (e.g. monitoring or office IPs
# not listed in /root/.rslcfg OUR_IPS) allowed to access origins directly.
# Never overwritten by update-waf-ips.sh.
#
# Format (nginx geo syntax): <IP or CIDR> 1;   # comment
#
# Examples:
# 203.0.113.10     1;   # Office
# 198.51.100.0/28  1;   # Monitoring
EOF
    chmod 644 "$STATIC_IPS"
    log INFO "Created template: ${STATIC_IPS}"
fi

STAMP="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# --------------------------------------------------------------------------
# Stage bypass-ips.conf (localhost + OUR_IPS from /root/.rslcfg)
# --------------------------------------------------------------------------

BYPASS_RAW="${TMP_DIR}/bypass.raw"
{
    echo "127.0.0.1"
    echo "::1"
    if [[ -f "$RSL_CFG" ]]; then
        # Extract OUR_IPS safely without executing arbitrary shell code
        OUR_IPS_VAL="$(awk -F= '/^[[:space:]]*OUR_IPS[[:space:]]*=/{sub(/^[^=]*=/, ""); gsub(/["'\''[:space:]]/, ""); print}' "$RSL_CFG" | tail -n1)"
        if [[ -n "$OUR_IPS_VAL" ]]; then
            tr ',' '\n' <<< "$OUR_IPS_VAL"
        fi
    fi
} > "$BYPASS_RAW"

BYPASS_LIST="${TMP_DIR}/bypass.list"
validate_ip_list < "$BYPASS_RAW" > "$BYPASS_LIST"

{
    echo "# Auto-generated by ${SCRIPT_NAME} on ${STAMP}"
    echo "# Source: localhost + OUR_IPS from ${RSL_CFG}"
    echo "# DO NOT EDIT MANUALLY"
    awk '{ printf "    %s 1;\n", $0 }' "$BYPASS_LIST"
} > "${STAGE_DIR}/bypass-ips.conf"

# --------------------------------------------------------------------------
# Stage provider configs
# --------------------------------------------------------------------------

for p in "${PROVIDERS[@]}"; do
    RAW="${TMP_DIR}/${p}.raw"
    LIST="${TMP_DIR}/${p}.list"
    HEADER="$(provider_realip_header "$p")"
    SRC="$(provider_source_desc "$p")"

    fetch_provider_raw "$p" "$RAW"
    validate_ip_list < "$RAW" > "$LIST"

    COUNT="$(wc -l < "$LIST" | tr -d ' ')"
    log INFO "Provider '${p}': ${COUNT} valid IP entries"

    [[ "$COUNT" -ge "$MIN_ENTRIES" ]] \
        || die "Provider '${p}': too few valid entries (${COUNT} < ${MIN_ENTRIES}). Aborting without changes."

    {
        echo "# Auto-generated by ${SCRIPT_NAME} on ${STAMP}"
        echo "# Provider: ${p} | Source: ${SRC} | Entries: ${COUNT}"
        echo "# DO NOT EDIT MANUALLY"
        awk '{ printf "    %s 1;\n", $0 }' "$LIST"
    } > "${STAGE_DIR}/${p}-ips.conf"

    {
        echo "# Auto-generated by ${SCRIPT_NAME} on ${STAMP}"
        echo "# Provider: ${p} | Source: ${SRC} | Entries: ${COUNT}"
        echo "# DO NOT EDIT MANUALLY"
        echo "real_ip_header ${HEADER};"
        echo "real_ip_recursive on;"
        awk '{ printf "set_real_ip_from %s;\n", $0 }' "$LIST"
    } > "${STAGE_DIR}/${p}-realip.conf"

    {
        echo "# Auto-generated by ${SCRIPT_NAME}"
        echo "# Include inside a vhost server {} block to enforce ${p} WAF access."
        echo "# DO NOT EDIT MANUALLY"
        echo "include ${WAF_DIR}/${p}-realip.conf;"
        echo "if (\$waf_${p}_allowed = 0) {"
        echo "    return 403;"
        echo "}"
    } > "${STAGE_DIR}/enforce-${p}.conf"
done

# --------------------------------------------------------------------------
# Stage geo.conf (always covers all supported providers)
# --------------------------------------------------------------------------

{
    echo "# Auto-generated by ${SCRIPT_NAME}"
    echo "# Included in http {} context via ${GLOBAL_MAPS}"
    echo "# Uses \$realip_remote_addr (original peer IP before real_ip rewrite)."
    echo "# DO NOT EDIT MANUALLY"
    for p in "${ALL_PROVIDERS[@]}"; do
        echo ""
        echo "geo \$realip_remote_addr \$waf_${p}_allowed {"
        echo "    default 0;"
        echo "    include ${WAF_DIR}/bypass-ips.conf;"
        echo "    include ${WAF_DIR}/static-ips.conf;"
        echo "    include ${WAF_DIR}/${p}-ips.conf;"
        echo "}"
    done
} > "${STAGE_DIR}/geo.conf"

# Ensure every provider's ips.conf exists on disk if only a subset was updated,
# so geo.conf never references a missing file.
for p in "${ALL_PROVIDERS[@]}"; do
    if [[ ! -f "${STAGE_DIR}/${p}-ips.conf" && ! -f "${WAF_DIR}/${p}-ips.conf" ]]; then
        echo "# Placeholder created by ${SCRIPT_NAME} - run '${SCRIPT_NAME} ${p}' to populate" \
            > "${STAGE_DIR}/${p}-ips.conf"
    fi
done

# --------------------------------------------------------------------------
# Detect changes
# --------------------------------------------------------------------------

CHANGED_FILES=()
for staged in "${STAGE_DIR}"/*.conf; do
    fname="$(basename "$staged")"
    target="${WAF_DIR}/${fname}"
    if [[ "$FORCE" == "1" ]] || ! same_content "$staged" "$target"; then
        CHANGED_FILES+=("$fname")
    fi
done

GLOBAL_MAPS_NEEDS_HOOK=0
if [[ "$INIT_MODE" == "1" ]]; then
    if [[ -f "$GLOBAL_MAPS" ]]; then
        if ! grep -qF "include ${WAF_DIR}/geo.conf;" "$GLOBAL_MAPS"; then
            GLOBAL_MAPS_NEEDS_HOOK=1
        fi
    else
        log WARN "${GLOBAL_MAPS} not found; skipping global-maps.conf hook."
    fi
fi

# --------------------------------------------------------------------------
# Install cron job on --init (does not require nginx reload)
# --------------------------------------------------------------------------

if [[ "$INIT_MODE" == "1" ]]; then
    cat > "$CRON_FILE" <<EOF
# Managed by ${SCRIPT_NAME} --init
# Refresh global WAF IP lists every 2 hours (only reloads Nginx on change)
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
0 */2 * * * root ${SCRIPT_PATH} >/dev/null 2>&1
EOF
    chmod 644 "$CRON_FILE"
    log INFO "Installed cron job: ${CRON_FILE}"
fi

if [[ ${#CHANGED_FILES[@]} -eq 0 && "$GLOBAL_MAPS_NEEDS_HOOK" == "0" ]]; then
    log INFO "No WAF IP changes detected. Nothing to reload."
    exit 0
fi

# --------------------------------------------------------------------------
# Install staged files with full backup & rollback on nginx -t failure
# --------------------------------------------------------------------------

for fname in "${CHANGED_FILES[@]}"; do
    target="${WAF_DIR}/${fname}"
    if [[ -f "$target" ]]; then
        cp -p "$target" "${BACKUP_DIR}/${fname}"
    fi
done

if [[ "$GLOBAL_MAPS_NEEDS_HOOK" == "1" ]]; then
    cp -p "$GLOBAL_MAPS" "${BACKUP_DIR}/global-maps.conf"
fi

rollback() {
    for fname in "${CHANGED_FILES[@]}"; do
        target="${WAF_DIR}/${fname}"
        if [[ -f "${BACKUP_DIR}/${fname}" ]]; then
            cp -p "${BACKUP_DIR}/${fname}" "$target"
        else
            rm -f "$target"
        fi
    done
    if [[ "$GLOBAL_MAPS_NEEDS_HOOK" == "1" && -f "${BACKUP_DIR}/global-maps.conf" ]]; then
        cp -p "${BACKUP_DIR}/global-maps.conf" "$GLOBAL_MAPS"
    fi
    log WARN "Rolled back WAF config changes."
}

for fname in "${CHANGED_FILES[@]}"; do
    install -m 644 -o root -g root "${STAGE_DIR}/${fname}" "${WAF_DIR}/${fname}"
done

if [[ "$GLOBAL_MAPS_NEEDS_HOOK" == "1" ]]; then
    {
        echo ""
        echo "### Global WAF IP geo maps (managed by update-waf-ips.sh)"
        echo "include ${WAF_DIR}/geo.conf;"
    } >> "$GLOBAL_MAPS"
    log INFO "Added geo.conf include to ${GLOBAL_MAPS}"
fi

if ! NGINX_TEST="$(nginx -t 2>&1)"; then
    log ERROR "nginx -t failed:"
    echo "$NGINX_TEST" >&2
    rollback
    die "Aborted — Nginx was NOT reloaded."
fi

log INFO "nginx -t OK (updated: ${CHANGED_FILES[*]:-global-maps.conf})."

if [[ "$NO_RELOAD" == "1" ]]; then
    log INFO "NO_RELOAD=1 set, skipping Nginx reload."
    exit 0
fi

if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx; then
    systemctl reload nginx || die "systemctl reload nginx failed."
else
    nginx -s reload || die "nginx -s reload failed."
fi

log INFO "Nginx reloaded successfully."
exit 0

# eof
