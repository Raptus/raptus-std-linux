#!/usr/bin/env bash
#
# manage-waf.sh
#
# Per-site Nginx WAF management (enable, disable, status).
# Invoked by manage-site.sh (both webserver and upstream-proxy) or directly.
#
# Usage:
#   manage-waf.sh enable  <site> <provider> [--mode=enforce|realip] [--dry-run]
#   manage-waf.sh disable <site> [--dry-run]
#   manage-waf.sh status  <site>
#
# How it works:
#   - New sites created via create-site.sh already include
#     /home/sites/<site>/conf/nginx/waf.conf in every server {} block.
#   - For existing/legacy sites without that include, 'enable' performs a
#     one-time brace-aware injection into every top-level server {} block of
#     /home/sites/<site>/conf/nginx.conf, with backup + nginx -t rollback.
#   - All subsequent provider switches, mode changes (realip <-> enforce),
#     and disables only modify /home/sites/<site>/conf/nginx/waf.conf.

set -Eeuo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
SITES_BASE="${SITES_BASE:-/home/sites}"
WAF_DIR="${WAF_DIR:-/etc/nginx/waf}"
GLOBAL_MAPS="${GLOBAL_MAPS:-/etc/nginx/conf.d/global-maps.conf}"
NO_RELOAD="${NO_RELOAD:-0}"

ALL_PROVIDERS=(wedos sucuri)

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

log() {
    local level="$1"; shift
    echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*"
}

die() {
    log ERROR "$*" >&2
    exit 1
}

usage() {
    cat >&2 <<EOF
Usage:
  $SCRIPT_NAME enable  <site> <provider> [--mode=enforce|realip] [--dry-run]
  $SCRIPT_NAME disable <site> [--dry-run]
  $SCRIPT_NAME status  <site>

Providers: ${ALL_PROVIDERS[*]}

Modes:
  enforce   Restore real client IP and return 403 for non-WAF traffic (default)
  realip    Restore real client IP only (log/observe without blocking)
EOF
    exit 2
}

is_supported_provider() {
    local p="$1" item
    for item in "${ALL_PROVIDERS[@]}"; do
        [[ "$item" == "$p" ]] && return 0
    done
    return 1
}

validate_site() {
    local site="$1"
    [[ "$site" =~ ^[A-Za-z0-9.-]+$ ]] || die "Invalid site name: '${site}'"
    [[ "$site" != *..* ]]             || die "Invalid site name: '${site}'"
    [[ -d "${SITES_BASE}/${site}" ]]  || die "Site does not exist: ${SITES_BASE}/${site}"
    [[ -f "${SITES_BASE}/${site}/conf/nginx.conf" ]] \
        || die "Nginx config not found: ${SITES_BASE}/${site}/conf/nginx.conf"
}

reload_nginx() {
    if [[ "$NO_RELOAD" == "1" ]]; then
        log INFO "NO_RELOAD=1 set, skipping Nginx reload."
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx; then
        systemctl reload nginx || die "systemctl reload nginx failed."
    else
        nginx -s reload || die "nginx -s reload failed."
    fi
}

# Injects 'include <waf_conf>;' right after every top-level 'server {' opening brace.
# Reads nginx.conf from stdin, writes modified config to stdout.
# Prints injected block count to fd 3 (if redirected) or fails if 0 blocks matched.
inject_waf_include() {
    local waf_conf="$1"
    awk -v waf_conf="$waf_conf" '
        BEGIN {
            depth = 0
            pending_server = 0
            injected = 0
        }
        {
            raw = $0
            code = $0
            sub(/#.*/, "", code)

            print raw

            if (depth == 0) {
                if (pending_server && code ~ /^[[:space:]]*\{/) {
                    if (code !~ /\}/) {
                        print "    ### WAF protection (managed by manage-site.sh waf-enable / waf-disable)"
                        print "    include                     " waf_conf ";"
                        injected++
                    }
                    pending_server = 0
                } else if (code ~ /^[[:space:]]*server[[:space:]]*\{/) {
                    if (code !~ /\}/) {
                        print "    ### WAF protection (managed by manage-site.sh waf-enable / waf-disable)"
                        print "    include                     " waf_conf ";"
                        injected++
                    }
                    pending_server = 0
                } else if (code ~ /^[[:space:]]*server[[:space:]]*$/) {
                    pending_server = 1
                } else if (code !~ /^[[:space:]]*$/) {
                    pending_server = 0
                }
            }

            opens  = gsub(/\{/, "{", code)
            closes = gsub(/\}/, "}", code)
            depth += opens - closes
            if (depth < 0) depth = 0
        }
        END {
            if (injected == 0) {
                exit 3
            }
        }
    '
}

has_waf_include() {
    local nginx_conf="$1" waf_conf="$2"
    awk -v target="$waf_conf" '
        {
            code = $0
            sub(/#.*/, "", code)
            if (code ~ /^[[:space:]]*include[[:space:]]+/ && index(code, target) > 0) {
                found = 1
                exit 0
            }
        }
        END { exit(found ? 0 : 1) }
    ' "$nginx_conf"
}

write_disabled_waf_conf() {
    local out="$1"
    cat > "$out" <<'EOF'
# WAF protection is disabled for this site.
# Enable via: manage-site.sh <domain> waf-enable <provider> [--mode=enforce|realip]
EOF
}

# --------------------------------------------------------------------------
# Actions
# --------------------------------------------------------------------------

action_status() {
    local site="$1"
    validate_site "$site"

    local nginx_conf="${SITES_BASE}/${site}/conf/nginx.conf"
    local waf_conf="${SITES_BASE}/${site}/conf/nginx/waf.conf"

    echo "Site: ${site}"
    if [[ -f "${WAF_DIR}/geo.conf" ]] && grep -qF "include ${WAF_DIR}/geo.conf;" "$GLOBAL_MAPS" 2>/dev/null; then
        echo "  Server WAF init : OK (${WAF_DIR}/geo.conf hooked)"
    else
        echo "  Server WAF init : NOT INITIALIZED (run: update-waf-ips.sh --init)"
    fi

    if has_waf_include "$nginx_conf" "$waf_conf"; then
        echo "  nginx.conf hook : PRESENT (${waf_conf})"
    else
        echo "  nginx.conf hook : MISSING (will be injected on waf-enable)"
    fi

    if [[ ! -f "$waf_conf" ]]; then
        echo "  Site WAF state  : disabled (waf.conf not present)"
    else
        local active
        active="$(awk '!/^[[:space:]]*#/ && /include/ {print}' "$waf_conf" | head -n1)"
        if [[ -z "$active" ]]; then
            echo "  Site WAF state  : disabled"
        elif [[ "$active" == *"enforce-"* ]]; then
            echo "  Site WAF state  : enabled (enforce) -> ${active}"
        elif [[ "$active" == *"-realip.conf"* ]]; then
            echo "  Site WAF state  : enabled (realip-only) -> ${active}"
        else
            echo "  Site WAF state  : custom -> ${active}"
        fi
    fi
}

action_enable() {
    local site="$1" provider="${2,,}"
    shift 2

    local mode="enforce" dry_run=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mode=enforce) mode="enforce"; shift ;;
            --mode=realip)  mode="realip"; shift ;;
            --dry-run)      dry_run=1; shift ;;
            *)              die "Unknown option: '$1'" ;;
        esac
    done

    validate_site "$site"
    is_supported_provider "$provider" || die "Unknown provider '${provider}'. Supported: ${ALL_PROVIDERS[*]}"

    local snippet
    if [[ "$mode" == "enforce" ]]; then
        snippet="${WAF_DIR}/enforce-${provider}.conf"
    else
        snippet="${WAF_DIR}/${provider}-realip.conf"
    fi

    if [[ ! -f "$snippet" || ! -f "${WAF_DIR}/geo.conf" ]]; then
        die "Server WAF configs not initialized (${snippet} missing). Run 'update-waf-ips.sh --init' first."
    fi

    if [[ -f "$GLOBAL_MAPS" ]] && ! grep -qF "include ${WAF_DIR}/geo.conf;" "$GLOBAL_MAPS"; then
        die "${GLOBAL_MAPS} does not include ${WAF_DIR}/geo.conf. Run 'update-waf-ips.sh --init' first."
    fi

    local conf_dir="${SITES_BASE}/${site}/conf/nginx"
    local nginx_conf="${SITES_BASE}/${site}/conf/nginx.conf"
    local waf_conf="${conf_dir}/waf.conf"

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "${tmp_dir:-}"' EXIT

    local new_waf="${tmp_dir}/waf.conf"
    cat > "$new_waf" <<EOF
# Managed by manage-site.sh waf-enable (provider=${provider}, mode=${mode})
# Do not edit manually; use manage-site.sh ${site} waf-enable / waf-disable.
include ${snippet};
EOF

    local needs_inject=0
    local new_nginx="${tmp_dir}/nginx.conf"
    if ! has_waf_include "$nginx_conf" "$waf_conf"; then
        needs_inject=1
        inject_waf_include "$waf_conf" < "$nginx_conf" > "$new_nginx" \
            || die "Could not locate any multi-line 'server {' blocks in ${nginx_conf}. Please add 'include ${waf_conf};' manually."
    fi

    if [[ "$dry_run" == "1" ]]; then
        echo "=== DRY RUN for ${site} (provider=${provider}, mode=${mode}) ==="
        if [[ "$needs_inject" == "1" ]]; then
            echo "--- Proposed changes to ${nginx_conf}:"
            diff -u "$nginx_conf" "$new_nginx" || true
        else
            echo "--- ${nginx_conf} already includes ${waf_conf} (no changes needed)."
        fi
        echo "--- Proposed ${waf_conf}:"
        cat "$new_waf"
        return 0
    fi

    [[ $EUID -eq 0 ]] || die "This script must be run as root."

    mkdir -p "$conf_dir"
    chmod 755 "$conf_dir"

    local had_waf=0
    [[ -f "$waf_conf" ]] && { cp -p "$waf_conf" "${tmp_dir}/waf.conf.orig"; had_waf=1; }
    cp -p "$nginx_conf" "${tmp_dir}/nginx.conf.orig"

    rollback() {
        if [[ "$needs_inject" == "1" ]]; then
            cp -p "${tmp_dir}/nginx.conf.orig" "$nginx_conf"
        fi
        if [[ "$had_waf" == "1" ]]; then
            cp -p "${tmp_dir}/waf.conf.orig" "$waf_conf"
        else
            rm -f "$waf_conf"
        fi
        log WARN "Rolled back changes for ${site}."
    }

    if [[ "$needs_inject" == "1" ]]; then
        local bak="${nginx_conf}.pre-waf.$(date +%Y%m%d-%H%M%S)"
        cp -p "$nginx_conf" "$bak"
        install -m 644 -o root -g root "$new_nginx" "$nginx_conf"
        log INFO "Injected waf.conf include into ${nginx_conf} (backup: ${bak})"
    fi

    install -m 644 -o root -g root "$new_waf" "$waf_conf"

    if ! NGINX_TEST="$(nginx -t 2>&1)"; then
        log ERROR "nginx -t failed:"
        echo "$NGINX_TEST" >&2
        rollback
        die "Aborted — Nginx was NOT reloaded."
    fi

    reload_nginx
    log INFO "WAF enabled for ${site} (provider=${provider}, mode=${mode})."
}

action_disable() {
    local site="$1"
    shift

    local dry_run=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) dry_run=1; shift ;;
            *)         die "Unknown option: '$1'" ;;
        esac
    done

    validate_site "$site"

    local conf_dir="${SITES_BASE}/${site}/conf/nginx"
    local waf_conf="${conf_dir}/waf.conf"

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "${tmp_dir:-}"' EXIT

    local new_waf="${tmp_dir}/waf.conf"
    write_disabled_waf_conf "$new_waf"

    if [[ "$dry_run" == "1" ]]; then
        echo "=== DRY RUN: disable WAF for ${site} ==="
        echo "--- Proposed ${waf_conf}:"
        cat "$new_waf"
        return 0
    fi

    [[ $EUID -eq 0 ]] || die "This script must be run as root."

    mkdir -p "$conf_dir"
    chmod 755 "$conf_dir"

    local had_waf=0
    [[ -f "$waf_conf" ]] && { cp -p "$waf_conf" "${tmp_dir}/waf.conf.orig"; had_waf=1; }

    install -m 644 -o root -g root "$new_waf" "$waf_conf"

    if ! NGINX_TEST="$(nginx -t 2>&1)"; then
        log ERROR "nginx -t failed:"
        echo "$NGINX_TEST" >&2
        if [[ "$had_waf" == "1" ]]; then
            cp -p "${tmp_dir}/waf.conf.orig" "$waf_conf"
        else
            rm -f "$waf_conf"
        fi
        die "Aborted — Nginx was NOT reloaded."
    fi

    reload_nginx
    log INFO "WAF disabled for ${site}."
}

# --------------------------------------------------------------------------
# Dispatch
# --------------------------------------------------------------------------

[[ $# -ge 2 ]] || usage

ACTION="$1"
SITE="$2"
shift 2

case "$ACTION" in
    enable)
        [[ $# -ge 1 ]] || usage
        action_enable "$SITE" "$@"
        ;;
    disable)
        action_disable "$SITE" "$@"
        ;;
    status)
        action_status "$SITE"
        ;;
    *)
        usage
        ;;
esac

# eof
