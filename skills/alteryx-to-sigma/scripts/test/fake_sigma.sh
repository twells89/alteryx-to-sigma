#!/usr/bin/env bash
# Stand-in for the Sigma CLI, used only by the auth tests. Behavior is steered by
# env vars; every invocation's argv is appended to $FAKE_SIGMA_LOG when set.
#   FAKE_SIGMA_HELP_TOKEN=0   `auth --help` omits `token` (an unrelated `sigma`)
#   FAKE_SIGMA_BASE=<url>     host `auth status` reports   (default https://aws-api.sigmacomputing.com)
#   FAKE_SIGMA_AUTH=<text>    value of the `Auth:` line     (default "OK (token acquired)")
#   FAKE_SIGMA_TOKEN=<text>   what `auth token` prints      (default a counter-based JWT)
#   FAKE_SIGMA_COUNT=<file>   counter file so each `auth token` yields a new JWT
[ -n "${FAKE_SIGMA_LOG:-}" ] && echo "$*" >> "$FAKE_SIGMA_LOG"
[ "${1:-}" = "-p" ] && shift 2
[ "${1:-}" = "auth" ] || exit 2
case "${2:-}" in
  --help)
    if [ "${FAKE_SIGMA_HELP_TOKEN:-1}" = "0" ]; then echo "usage: sigma auth [login|status]"; else echo "usage: sigma auth [login|status|token]"; fi ;;
  status)
    # The real CLI writes this report to stderr and nothing to stdout.
    { echo "Profile:   fake"
      echo "Base URL:  ${FAKE_SIGMA_BASE:-https://aws-api.sigmacomputing.com}"
      echo "Auth:      ${FAKE_SIGMA_AUTH:-OK (token acquired)}"; } >&2 ;;
  token)
    if [ -n "${FAKE_SIGMA_TOKEN:-}" ]; then echo "$FAKE_SIGMA_TOKEN"; exit 0; fi
    n=1
    if [ -n "${FAKE_SIGMA_COUNT:-}" ]; then
      [ -f "$FAKE_SIGMA_COUNT" ] && n=$(( $(cat "$FAKE_SIGMA_COUNT") + 1 ))
      echo "$n" > "$FAKE_SIGMA_COUNT"
    fi
    echo "aaa.bbb.tok${n}" ;;
  *) exit 2 ;;
esac
