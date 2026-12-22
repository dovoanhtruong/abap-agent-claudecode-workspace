#!/usr/bin/env bash
# PreToolUse guard for Bash / Read / Grep: blocks the side doors around pre-cud-guard.sh.
# The SAP MCP servers are guarded per server (DEV full, every other server read-only), but the
# same SAP session can be reached without MCP:
#   1. the browser session cookie files (*_cookies.txt) — reading or passing them = acting as the user;
#   2. the vsp CLI pointed at a system (--url / --cookie-file / SAP_URL / .vsp.json / --sso ...);
#   3. a raw HTTP client (curl, wget, python, node, ...) aimed at an S/4HANA Cloud host.
# All three are denied for every system — SAP access goes through the MCP tools only.
# Residual risk: string matching cannot catch an obfuscated command (encoded, assembled at runtime).
#
# DEPENDENCY-FREE ON PURPOSE: pure bash/sed/grep/tr only (macOS /bin/bash 3.2, Windows Git Bash).
set -uo pipefail

input=$(cat)
lc=$(printf '%s' "$input" | tr '[:upper:]' '[:lower:]')

deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$1"
  exit 0
}

# 1. SAP session cookie files: never read, grep, copy or pass along.
if echo "$lc" | grep -qE 'cookies?\.txt'; then
  deny "sap-dev-rule.md §2: SAP session cookie files are off-limits to the agent. SAP access goes through the MCP tools only."
fi

tool_name=$(printf '%s' "$lc" | grep -oE '"tool_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 \
  | sed -E 's/.*"([^"]*)"$/\1/')
[[ "$tool_name" == "bash" ]] || exit 0

# 2. vsp CLI connected to a system (version/help/lint-only calls stay allowed).
if echo "$lc" | grep -qE 'vsp(-(darwin|linux|windows)[a-z0-9_-]*|\.exe)?([[:space:]"'"'"']|$)' \
   && echo "$lc" | grep -qE -- '--url|--cookie|--user|--password|--sso|--saml|--browser-auth|--credential-cmd|--transport-cmd|sap_url|sap_cookie|\.vsp\.json|--system'; then
  deny "sap-dev-rule.md §2: the vsp CLI must not connect to an SAP system from Bash — it bypasses the per-server MCP guard. Use the sap_* MCP tools."
fi

# 3. Raw HTTP to an S/4HANA Cloud / BTP host.
if echo "$lc" | grep -qE '(s4hana\.cloud\.sap|\.ondemand\.com|hana\.ondemand)' \
   && echo "$lc" | grep -qE '(curl|wget|http|fetch|requests|urllib|openssl|python|node|ruby|perl|nc[[:space:]]|socat|telnet)'; then
  deny "sap-dev-rule.md §2: no direct HTTP calls to SAP hosts from Bash — they bypass the per-server MCP guard. Use the sap_* MCP tools."
fi

exit 0
