#!/bin/bash

source /root/scripts/rsl/common.inc

if test -z "$1"
then
    echo "Usage: $0 <domain.tld> [--www]"
    echo
    exit 1
fi

SITE="$1"
SSLDIR="/home/sites/$SITE/ssl"
LIVEDIR="/etc/letsencrypt/live/$SITE"

DOMAINS=(-d "$SITE")
if test "$2" = "--www"
then
    DOMAINS+=(-d "www.$SITE")
fi

if ! test -d "/home/sites/$SITE"
then
    echo "Cannot find site $SITE" >&2
    exit 2
fi

if ! command -v certbot >/dev/null 2>&1
then
    echo "FATAL: Certbot is not installed. Run std-linux-addons/standard-certbot.sh first." >&2
    exit 3
fi

if test -z "$ADMIN_EMAIL" && ! test -d /etc/letsencrypt/accounts
then
    echo "FATAL: ADMIN_EMAIL is not set in /root/.rslcfg" >&2
    exit 3
fi

# Global deploy hook: reload nginx after every successful renewal
HOOK=/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
if ! test -x "$HOOK"
then
    mkdir -p "$(dirname "$HOOK")"
    printf '#!/bin/sh\nnginx -t && systemctl reload nginx\n' > "$HOOK"
    chmod 755 "$HOOK"
fi

if ! certbot certonly --nginx --agree-tos -n -m "$ADMIN_EMAIL" \
        --cert-name "$SITE" "${DOMAINS[@]}" >> "$LOGFILE" 2>&1
then
    echo "Certbot failed. See $LOGFILE" >&2
    exit 4
fi

if ! test -f "$LIVEDIR/fullchain.pem" || ! test -f "$LIVEDIR/privkey.pem"
then
    echo "Cannot find valid certificate in $LIVEDIR. Aborting." >&2
    exit 4
fi

# Backup existing files and symlinks (e.g. self-signed cert from create-site.sh)
mkdir -p "$SSLDIR"
BACKUP_SUFFIX=".bak-`date +%Y%m%d-%H%M%S`"
for f in package.pem private.key
do
    if test -e "$SSLDIR/$f" || test -L "$SSLDIR/$f"
    then
        cp -P "$SSLDIR/$f" "$SSLDIR/$f$BACKUP_SUFFIX"
    fi
done

ln -sfn "$LIVEDIR/fullchain.pem" "$SSLDIR/package.pem"
ln -sfn "$LIVEDIR/privkey.pem"   "$SSLDIR/private.key"

if ! nginx -t >> "$LOGFILE" 2>&1
then
    echo "Nginx configuration is not ok. Restoring previous files. See $LOGFILE" >&2
    for f in package.pem private.key
    do
        if test -e "$SSLDIR/$f$BACKUP_SUFFIX" || test -L "$SSLDIR/$f$BACKUP_SUFFIX"
        then
            rm -f "$SSLDIR/$f"
            mv "$SSLDIR/$f$BACKUP_SUFFIX" "$SSLDIR/$f"
        fi
    done
    exit 5
fi

# Symlink backups hold no data, keep only backups of regular files
for f in package.pem private.key
do
    if test -L "$SSLDIR/$f$BACKUP_SUFFIX"
    then
        rm -f "$SSLDIR/$f$BACKUP_SUFFIX"
    fi
done

# Daily renewal, independent of how certbot was installed (dnf or snap).
# Nginx reload is handled by the deploy hook above.
if test -z "`grep 'certbot renew' /etc/crontab`"
then
    echo "" >> /etc/crontab
    echo "### Certbot" >> /etc/crontab
    echo "00    23   * * *   root    certbot renew -q >> /var/log/certbot.log 2>&1" >> /etc/crontab
fi

systemctl reload nginx
echo "Certificate for ${DOMAINS[*]} installed."

# eof
