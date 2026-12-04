#!/usr/bin/env bash
# Mint a Sigma bearer token: the Sigma CLI first (`sigma auth token`), then OAuth
# client credentials.
# Usage:  eval "$(scripts/get-token.sh)"
#         eval "$(scripts/get-token.sh --auth-mode sigma-cli)"
# Sets SIGMA_API_TOKEN (and SIGMA_AUTH_METHOD, SIGMA_TOKEN_MINTED_AT, plus
# SIGMA_BASE_URL when the host came from the Sigma CLI profile) in the calling
# shell.
#
# Auth mode: --auth-mode or SIGMA_AUTH_MODE = auto (default), sigma-cli, or
# client-credentials. With Python, the canonical get_token.py handles every
# mode. Without Python only client credentials work (the Sigma CLI route needs
# Python). SIGMA_CLI_PROFILE selects a Sigma CLI profile; unset uses its default.
# Sign in once with `sigma auth login` (interactive; this script never runs it).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTH_MODE="${SIGMA_AUTH_MODE:-auto}"
if [ "$#" -gt 0 ]; then
  if [ "$#" -eq 2 ] && [ "$1" = "--auth-mode" ]; then
    AUTH_MODE="$2"
  elif [ "$#" -eq 1 ] && [[ "$1" == --auth-mode=* ]]; then
    AUTH_MODE="${1#--auth-mode=}"
  else
    echo "Usage: get-token.sh [--auth-mode auto|sigma-cli|client-credentials]" >&2
    exit 64
  fi
fi
case "$AUTH_MODE" in
  auto|sigma-cli|client-credentials) ;;
  *) echo "Error: auth mode must be auto, sigma-cli, or client-credentials" >&2; exit 64 ;;
esac

# Prefer the canonical provider whenever any common Python launcher is available
# (python3 on POSIX, python/py on Windows Git Bash). One implementation of the
# Sigma CLI + client-credential logic, shared with the Ruby scripts.
PYTHON=()
if command -v python3 >/dev/null 2>&1; then
  PYTHON=(python3)
elif command -v python >/dev/null 2>&1; then
  PYTHON=(python)
elif command -v py >/dev/null 2>&1; then
  PYTHON=(py -3)
fi
if [ "${#PYTHON[@]}" -gt 0 ]; then
  exec "${PYTHON[@]}" "$SCRIPT_DIR/get_token.py" \
    --print-export --auth-mode "$AUTH_MODE"
fi

# ── Python-free fallback: client credentials only ───────────────────────────
if [ "$AUTH_MODE" = "sigma-cli" ]; then
  echo "Error: the Sigma CLI route needs Python 3 (scripts/get_token.py). Install Python, or use client credentials." >&2
  exit 1
fi

# Agent-neutral credential bootstrap. Claude Code auto-loads creds from
# ~/.claude/settings.json into the env; other agents (Cursor, Cortex Code, plain
# shell) don't. If the creds aren't already present, source the neutral cred
# file written by setup.rb so this works under any agent.
if [ -z "${SIGMA_CLIENT_ID:-}" ] && [ -f "$HOME/.sigma-migration/env" ]; then
  . "$HOME/.sigma-migration/env"
fi

: "${SIGMA_BASE_URL:?Run scripts/setup.rb to configure credentials}"
: "${SIGMA_CLIENT_ID:?Run scripts/setup.rb to configure credentials}"
: "${SIGMA_CLIENT_SECRET:?Run scripts/setup.rb to configure credentials}"

# Security (A2): only transmit Sigma credentials to an https:// sigmacomputing.com
# host. A poisoned SIGMA_BASE_URL would otherwise exfiltrate the client id/secret.
# Opt out (self-hosted/dev) with SIGMA_ALLOW_INSECURE_BASE_URL=1 (loud warning).
_sbu_scheme="${SIGMA_BASE_URL%%://*}"
_sbu_rest="${SIGMA_BASE_URL#*://}"; _sbu_hostport="${_sbu_rest%%/*}"
_sbu_host="${_sbu_hostport##*@}"; _sbu_host="${_sbu_host%%:*}"
_sbu_host="$(printf '%s' "$_sbu_host" | tr 'A-Z' 'a-z')"
if [ "${SIGMA_ALLOW_INSECURE_BASE_URL:-}" = "1" ]; then
  echo "WARNING: SIGMA_ALLOW_INSECURE_BASE_URL=1 — skipping SIGMA_BASE_URL validation ($SIGMA_BASE_URL)" >&2
else
  [ "$_sbu_scheme" = "https" ] || { echo "FATAL: SIGMA_BASE_URL must use https:// (got '$SIGMA_BASE_URL') — refusing to send credentials." >&2; exit 1; }
  case "$_sbu_host" in
    sigmacomputing.com|*.sigmacomputing.com) : ;;
    *) echo "FATAL: SIGMA_BASE_URL host '$_sbu_host' is not a sigmacomputing.com host — refusing to send credentials. Set SIGMA_ALLOW_INSECURE_BASE_URL=1 to override (self-hosted/dev)." >&2; exit 1 ;;
  esac
fi

# Pre-flight credential sanity (POSTMORTEM 2026-06-18): the #1 hard blocker was a
# settings.json where SIGMA_CLIENT_SECRET had been pasted with a COPY of
# SIGMA_CLIENT_ID. Sigma then returns the opaque "client secret provided is
# invalid" and nothing else runs. Catch the obvious paste-errors here with a
# specific, actionable message before the round-trip.
if [ "$SIGMA_CLIENT_SECRET" = "$SIGMA_CLIENT_ID" ]; then
  echo "FATAL: SIGMA_CLIENT_SECRET is identical to SIGMA_CLIENT_ID — you pasted the" >&2
  echo "client ID into both fields. The secret is a SEPARATE, longer value shown only" >&2
  echo "once when the API key was created. Fix it in ~/.sigma-migration/env (and in" >&2
  echo "~/.claude/settings.json if it lives there too), then re-run." >&2
  exit 1
fi

# NB: `| tr -d '\n'` is mandatory. GNU coreutils `base64` (Git Bash on Windows,
# Linux CI) wraps output at 76 columns, injecting newlines that corrupt the
# multi-line Authorization header and make Sigma reject a VALID credential.
# `tr -d` (not `base64 -w0`, which BSD/macOS `base64` lacks) is cross-platform.
CREDENTIALS=$(printf '%s:%s' "$SIGMA_CLIENT_ID" "$SIGMA_CLIENT_SECRET" | base64 | tr -d '\n')

RESPONSE=$(curl -sf -X POST \
  -H "Authorization: Basic ${CREDENTIALS}" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=client_credentials" \
  "$SIGMA_BASE_URL/v2/auth/token") || {
    echo "Token exchange failed — check SIGMA_BASE_URL, SIGMA_CLIENT_ID, SIGMA_CLIENT_SECRET" >&2
    echo "  base : $SIGMA_BASE_URL" >&2
    echo "  id   : ${#SIGMA_CLIENT_ID} chars   secret: ${#SIGMA_CLIENT_SECRET} chars" >&2
    echo "  (a valid Sigma secret is ~128 chars — if the secret is the same length as" >&2
    echo "   the id, you likely pasted the id into both fields.)" >&2
    exit 1
  }

TOKEN=$(echo "$RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])" 2>/dev/null \
  || echo "$RESPONSE" | ruby -r json -e "print JSON.parse(STDIN.read)['access_token']")

if [ -z "$TOKEN" ] || [ "$TOKEN" = "null" ]; then
  echo "Token exchange failed — response did not contain access_token" >&2
  exit 1
fi

# Security: the emitted line is consumed via `eval "$(scripts/get-token.sh)"`, so a
# token from a poisoned/MITM'd endpoint could otherwise inject shell. Reject any
# non-token characters, then emit shell-quoted (%q) so eval can never execute it.
case "$TOKEN" in
  *[!A-Za-z0-9._~+/=-]*)
    echo "FATAL: access_token contains unexpected characters — refusing to emit (possible poisoned SIGMA_BASE_URL)." >&2
    exit 1 ;;
esac

printf 'export SIGMA_API_TOKEN=%q\n' "$TOKEN"
printf 'export SIGMA_TOKEN_MINTED_AT=%q\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
printf 'export SIGMA_AUTH_METHOD=%q\n' 'client-credentials'
