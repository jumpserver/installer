#!/bin/sh
set -eu
[ "$(id -u)" = 0 ] || { echo 'Run as root.' >&2; exit 1; }
for command in curl docker ip nsenter nft openssl python3 ss wg systemctl systemd-run; do
    command -v "$command" >/dev/null || { echo "Missing command: $command" >&2; exit 1; }
done
src=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
for file in gateway.py jms-private-access.service jms-private-access.tmpfiles gateway.env.example; do
    [ -s "$src/$file" ] || { echo "Missing private access resource: $file" >&2; exit 1; }
done
case "${1:-}" in
    --check) exit 0 ;;
    '') ;;
    *) echo 'Usage: install.sh [--check]' >&2; exit 1 ;;
esac
conf=/etc/jumpserver/private-access
dest=/usr/local/lib/jumpserver/private-access
umask 077
install -d -m 700 "$conf"
install -d -m 755 "$dest"
install -m 644 "$src/gateway.py" "$dest/gateway.py"
install -m 644 "$src/jms-private-access.service" /etc/systemd/system/jms-private-access.service
# Keep this directory inode across service restarts for the read-only console bind mount.
install -d -m 755 /etc/tmpfiles.d
install -m 644 "$src/jms-private-access.tmpfiles" /etc/tmpfiles.d/jms-private-access.conf
install -d -o 0 -g 65534 -m 0750 /run/jumpwaf-vpn
if [ ! -e "$conf/gateway.env" ]; then
    install -m 600 "$src/gateway.env.example" "$conf/gateway.env"
fi
if [ ! -e "$conf/wireguard.key" ]; then
    (set -C; wg genkey > "$conf/wireguard.key")
fi
if [ ! -e "$conf/snapshot.token" ]; then
    (set -C; python3 -c 'import secrets; print(secrets.token_urlsafe(48))' > "$conf/snapshot.token")
fi
systemctl daemon-reload
echo 'Installed. Configure Core and gateway.env, then start jms-private-access.service.'
