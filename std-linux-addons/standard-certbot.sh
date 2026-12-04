#!/bin/bash
echo "### Setting up certbot"

cd /root/scripts/rsl
git pull >/dev/null
source /root/scripts/rsl/common.inc

set -eo pipefail

# Defekte Fremd-Repos (z.B. EOL-Versionen) sollen die Installation nicht blockieren
DNF="dnf -y --setopt=skip_if_unavailable=True"

$DNF install epel-release
$DNF install snapd

systemctl enable --now snapd.socket
[ -e /snap ] || ln -s /var/lib/snapd/snap /snap

# Warten, bis snapd vollständig initialisiert ist
snap wait system seed.loaded

if ! snap list certbot >/dev/null 2>&1; then
    snap install --classic certbot
fi
[ -e /usr/bin/certbot ] || ln -s /snap/bin/certbot /usr/bin/certbot

certbot --version
systemctl list-timers | grep -q certbot \
    && echo "Renewal timer active" \
    || echo "WARNING: no certbot renewal timer found"

echo ""
echo "You can now use the certbot command"
echo ""

#eof
