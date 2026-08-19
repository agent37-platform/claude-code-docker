#!/bin/bash
# Entrypoint: optionally raise the egress firewall, then exec the requested command.
set -euo pipefail

# Opt-in default-deny egress firewall for autonomous sessions.
# Requires NET_ADMIN + NET_RAW (see the "yolo" service in docker-compose.yml).
if [ "${FIREWALL:-0}" = "1" ]; then
    sudo --preserve-env=FIREWALL_ALLOW_DOMAINS /usr/local/bin/init-firewall.sh
fi

exec "$@"
