#!/bin/bash
# Default-deny egress firewall for autonomous Claude Code sessions.
#
# Same approach as the firewall in Anthropic's reference devcontainer: build an
# allowlist of the IPs Claude Code needs (Anthropic API + GitHub + npm registry),
# then drop every other outbound connection. A prompt-injected or misbehaving
# agent inside the container cannot reach arbitrary hosts.
#
# Runs as root (via the single sudoers rule baked into the image) when the
# container starts with FIREWALL=1. Requires NET_ADMIN + NET_RAW capabilities.
#
# Extend the allowlist per project without editing this file:
#   FIREWALL_ALLOW_DOMAINS="pypi.org files.pythonhosted.org"
#
# Honest limits: this is blast-radius reduction, not a guarantee. DNS (port 53)
# stays open so the allowlist can resolve, which leaves DNS tunneling as an exfil
# channel, and allowlisted hosts (e.g. github.com) are themselves reachable.
set -euo pipefail

IPSET_NAME=claude-allowed

# Required domains per https://code.claude.com/docs/en/network-config :
# api.anthropic.com (API + telemetry), claude.ai and platform.claude.com
# (sign-in; OAuth token exchange and refresh go to platform.claude.com, so
# subscription sessions break without it), registry.npmjs.org (plugins/MCP).
# console.anthropic.com, statsig.com, sentry.io are carried over from the
# firewall in Anthropic's reference devcontainer (anthropics/claude-code).
ALLOWED_DOMAINS=(
    api.anthropic.com
    claude.ai
    claude.com
    platform.claude.com
    console.anthropic.com
    statsig.com
    sentry.io
    registry.npmjs.org
)
read -ra EXTRA_DOMAINS <<< "${FIREWALL_ALLOW_DOMAINS:-}"

# --- Build the allowlist set (network is still open at this point) ------------

ipset destroy "$IPSET_NAME" 2>/dev/null || true
ipset create "$IPSET_NAME" hash:net

echo "[firewall] adding GitHub IP ranges (api.github.com/meta)..."
gh_meta=$(curl -fsSL --max-time 20 https://api.github.com/meta)
while read -r cidr; do
    [[ "$cidr" == *:* ]] && continue  # IPv4 only; IPv6 is dropped wholesale below
    ipset add "$IPSET_NAME" "$cidr" -exist
done < <(jq -r '[.web[], .api[], .git[], .packages[]?] | unique | .[]' <<< "$gh_meta")

for domain in "${ALLOWED_DOMAINS[@]}" ${EXTRA_DOMAINS[@]+"${EXTRA_DOMAINS[@]}"}; do
    ips=$(dig +short A "$domain" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)
    if [ -z "$ips" ]; then
        echo "[firewall] WARNING: could not resolve $domain; it will be blocked" >&2
        continue
    fi
    while read -r ip; do
        ipset add "$IPSET_NAME" "$ip/32" -exist
    done <<< "$ips"
    echo "[firewall] allowed $domain"
done

# --- Apply default-deny ------------------------------------------------------

iptables -F INPUT
iptables -F OUTPUT
iptables -A INPUT  -i lo -j ACCEPT
iptables -A INPUT  -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
# DNS stays open so the allowlist can resolve (Docker's embedded resolver
# forwards upstream). The ipset is a startup snapshot: if a CDN rotates an
# allowlisted domain to a new IP mid-session, that connection drops until the
# firewall re-runs (restart the container).
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
iptables -A OUTPUT -p tcp --dport 53 -j ACCEPT
iptables -A OUTPUT -m set --match-set "$IPSET_NAME" dst -j ACCEPT
iptables -P INPUT   DROP
iptables -P OUTPUT  DROP
iptables -P FORWARD DROP

# No IPv6 allowlist: drop v6 entirely so nothing slips around the v4 rules.
if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -F INPUT 2>/dev/null || true
    ip6tables -F OUTPUT 2>/dev/null || true
    ip6tables -A INPUT  -i lo -j ACCEPT 2>/dev/null || true
    ip6tables -A OUTPUT -o lo -j ACCEPT 2>/dev/null || true
    ip6tables -P INPUT   DROP 2>/dev/null || true
    ip6tables -P OUTPUT  DROP 2>/dev/null || true
    ip6tables -P FORWARD DROP 2>/dev/null || true
fi

# --- Verify ------------------------------------------------------------------

if curl -s -o /dev/null --max-time 5 https://example.com; then
    echo "[firewall] VERIFICATION FAILED: example.com is reachable" >&2
    exit 1
fi
if ! curl -s -o /dev/null --max-time 10 https://api.anthropic.com; then
    echo "[firewall] VERIFICATION FAILED: api.anthropic.com is NOT reachable" >&2
    exit 1
fi
echo "[firewall] active: example.com blocked, api.anthropic.com reachable"
