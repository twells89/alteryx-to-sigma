# Alteryx → Sigma — Quickstart

Data-model only. Local converter. No MCP — the `.yxmd` never leaves the box.

## Convert (offline — no Sigma tenant, no token, no npm install)

```bash
cd skills/alteryx-to-sigma

node converter/cli.mjs fixtures/orders-join.yxmd \
  --connection PLACEHOLDER-CONNECTION-ID \
  --out /tmp/alteryx-dm.json --gaps-out /tmp/alteryx-gaps.json
```

If `stats.dbtOfframps > 0`, read `/tmp/alteryx-gaps.json` and
`refs/dbt-offramp.md` **before** posting. That ETL belongs in dbt; Sigma
reads the materialized table.

## Auth (once)

Pick one. Both work with every script here.

**Sigma CLI — no client id or secret.** Sign in with the
Sigma CLI and the scripts mint tokens
from that profile (the API host comes from the profile too):

```bash
brew install sigmacomputing/tap/sigma-computing-cli
sigma auth login                 # interactive, once; the scripts never run this
ruby scripts/setup.rb --cli      # optional: verifies the sign-in
                                 #   [--cli-profile NAME] [--connection-id UUID]
```

**Client credentials** (service accounts, CI, no CLI installed):

```bash
ruby scripts/setup.rb            # prompts, or pass --client-id/--client-secret
```

This writes `SIGMA_BASE_URL` / `SIGMA_CLIENT_ID` / `SIGMA_CLIENT_SECRET` to
`~/.claude/settings.json` and `~/.sigma-migration/env`. Every script here
auto-sources the neutral file, so usually there is nothing else to do.

`SIGMA_AUTH_MODE` picks the source: `auto` (default) tries the Sigma CLI first
(when `sigma` is on `PATH`), then client credentials; `sigma-cli` and
`client-credentials` use only that one. `SIGMA_CLI_PROFILE` selects a CLI
profile; setting it in your environment pins the run to that profile (no
fallback to client credentials). If `SIGMA_BASE_URL` is also set it must match
the profile's host, otherwise the CLI token is refused.

To mint a token by hand:

```bash
eval "$(scripts/get-token.sh)"                  # bash/zsh
eval "$(scripts/get-token.sh --auth-mode sigma-cli)"
python3 scripts/get_token.py --workdir /tmp/alteryx-run   # any shell (PowerShell/cmd)
```

A CLI token carries no known age, so on a 401 the scripts re-mint once through
the CLI and retry.

## End to end (convert + reuse-check + POST + column-type gate)

```bash
ruby scripts/migrate-alteryx.rb \
  --yxmd fixtures/orders-join.yxmd \
  --connection-id "$SIGMA_CONNECTION_ID" \
  [--database DEMO_DB --schema DEMO] \
  [--folder "$SIGMA_FOLDER_ID"] \
  --workdir /tmp/alteryx-run
```

`--database` / `--schema` override the catalog path parsed from the ODBC
`File` string, for when the `.yxmd` was built against a different
environment. The run is a PASS only when the posted model has **zero
`type=error` columns** — that is what `parity-final.json` records.

## Rebuild the converter after a `.ts` edit

`converter/cli.mjs` is generated, and production runs the bundle:

```bash
( cd converter && npm ci && npm run bundle )
ruby ../../tools/check-alteryx-bundle.rb --write
```
