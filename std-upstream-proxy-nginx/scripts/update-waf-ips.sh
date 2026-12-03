#!/usr/bin/env bash
# Shared server-wide WAF IP updater (canonical script lives in std-webserver-nginx)
exec /root/scripts/rsl/std-webserver-nginx/scripts/update-waf-ips.sh "$@"

# eof
