#!/usr/bin/env python3
# NOTE: mints a Sigma bearer token from a signed-in Sigma CLI profile
# (`sigma auth token`) or from SIGMA_CLIENT_ID/SECRET (env or
# ~/.sigma-migration/env). The orchestrator mints in-process for client
# credentials and shells out to this script for the Sigma CLI.
"""get_token.py — shell-neutral Sigma token minting (Python stdlib only).

The cross-shell twin of get-token.sh. Where get-token.sh prints
`export SIGMA_API_TOKEN=...` (a bash idiom that cannot run in PowerShell /
cmd), this writes the token to <WORK>/auth.json so EVERY shell — bash,
PowerShell, cmd, or an agent driving any of them — uses the exact same
invocation:

    python scripts/get_token.py --workdir <WORK>        # writes <WORK>/auth.json (0600)
    python scripts/get_token.py --print-export          # bash: eval "$(...)" compatibility
    python scripts/get_token.py --print-token           # bare token to stdout (for scripting)
    python scripts/get_token.py --auth-mode sigma-cli   # restrict to one source

Two token sources, chosen by --auth-mode / SIGMA_AUTH_MODE:

  auto (default)      the Sigma CLI first, then client credentials
  sigma-cli           the Sigma CLI only
  client-credentials  OAuth client credentials only

Sigma CLI source. The `sigma` binary must be the Sigma Computing CLI
(`sigma auth --help` lists `token`; an unrelated tool can own that name). This
script runs `sigma auth status` (noninteractive — it NEVER runs `sigma auth
login`) to read the profile's host and require `Auth: OK`, then `sigma auth
token`, which prints a bare JWT. Sign in once, interactively, with
`sigma auth login`. SIGMA_CLI_PROFILE picks a profile (`-p`); unset uses the
CLI's default profile. SIGMA_BASE_URL is optional on this route: when set it
must be the same host the profile reports, otherwise the CLI token is refused
(a token minted for one org's host is never sent to another); when unset, the
profile's host is used after the usual https / sigmacomputing.com validation.

An explicit SIGMA_CLI_PROFILE (set by the caller, not copied from
~/.sigma-migration/env) pins the org: in auto mode client credentials
are then not tried, and a CLI failure is an error rather than a silent switch
to another org's credentials.

Client-credential source (unchanged): SIGMA_CLIENT_ID / SIGMA_CLIENT_SECRET /
SIGMA_BASE_URL from the environment or ~/.sigma-migration/env.

auth.json shape:
  {"SIGMA_API_TOKEN": "...", "SIGMA_BASE_URL": "...", "SIGMA_AUTH_METHOD":
   "sigma-cli"|"client-credentials", "SIGMA_TOKEN_MINTED_AT": "<iso8601>"?}
SIGMA_TOKEN_MINTED_AT is omitted for the Sigma CLI (the CLI owns token
lifetime and does not report a mint time). It is read by lib/sigma_rest.rb
(env vars still win) and MUST be covered by .gitignore — it holds a live
bearer token.
"""

import argparse
import base64
import datetime
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

NEUTRAL_ENV = os.path.expanduser("~/.sigma-migration/env")

AUTH_MODES = ("auto", "sigma-cli", "client-credentials")
SIGMA_CLI_TIMEOUT = 30
_JWT_RE = re.compile(r"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$")
_BEARER_RE = re.compile(r"^[A-Za-z0-9._~+/=-]+$")
_CLI_PROFILE_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._@ ()-]{0,127}$")
_CLI_BASE_RE = re.compile(
    r"^[ \t]*(?:Base URL|API host):[ \t]*(\S+)[ \t]*$", re.MULTILINE
)
_CLI_AUTH_RE = re.compile(r"^[ \t]*Auth:[ \t]*(.*?)[ \t]*$", re.MULTILINE)


class TokenProviderError(RuntimeError):
    pass


class SigmaCliUnavailable(TokenProviderError):
    """The Sigma CLI cannot supply a token (absent, signed out, or refused).

    ``warn`` marks cases where a real Sigma CLI is present but unusable, so auto
    mode tells the user why it moved on to client credentials."""

    def __init__(self, message, warn=False):
        super().__init__(message)
        self.warn = warn


def _ssl_ctx():
    """Verified SSL context that tolerates OpenSSL 3.x strictness: prefer the OS
    trust store via truststore (matches curl/Ruby, accepts chains the stock
    bundle rejects), then certifi, then the stock verified context. Never
    disables verification."""
    import ssl
    try:
        import truststore
        return truststore.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    except Exception:
        pass
    try:
        import certifi
        return ssl.create_default_context(cafile=certifi.where())
    except Exception:
        return ssl.create_default_context()


def _load_neutral_env():
    """If Sigma creds aren't already in the environment, load them from the
    neutral cred file written by setup.rb. Existing env always wins — mirrors
    the `ENV[key] ||= raw` behaviour of sigma_rest.rb.

    Skipped when SIGMA_CLIENT_ID is already exported (the environment is then
    treated as complete), mirroring sigma_rest.rb."""
    if os.environ.get("SIGMA_CLIENT_ID") or not os.path.exists(NEUTRAL_ENV):
        return
    line_re = re.compile(r"\A\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)=(.*)\Z")
    with open(NEUTRAL_ENV, encoding="utf-8") as fh:
        for line in fh:
            m = line_re.match(line.rstrip("\n"))
            if not m:
                continue
            key, raw = m.group(1), m.group(2).strip()
            if len(raw) >= 2 and (
                (raw.startswith("'") and raw.endswith("'"))
                or (raw.startswith('"') and raw.endswith('"'))
            ):
                raw = raw[1:-1]
            if key == "SIGMA_CLI_PROFILE" and key not in os.environ:
                # A profile copied from the file is a default, not a caller's
                # explicit choice (children inherit this marker).
                os.environ["SIGMA_CLI_PROFILE_FROM_FILE"] = raw
            os.environ.setdefault(key, raw)


def _die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def _sigma_host_ok(base):
    p = urllib.parse.urlparse(base or "")
    host = (p.hostname or "").lower()
    return p.scheme == "https" and (
        host == "sigmacomputing.com" or host.endswith(".sigmacomputing.com")
    )


def _validate_base_url(base):
    """Security (A2): only transmit Sigma credentials to an https://
    sigmacomputing.com host. A poisoned SIGMA_BASE_URL would otherwise
    exfiltrate the client id/secret. Opt out (self-hosted/dev) with
    SIGMA_ALLOW_INSECURE_BASE_URL=1 (loud warning)."""
    if os.environ.get("SIGMA_ALLOW_INSECURE_BASE_URL") == "1":
        print(f"WARNING: SIGMA_ALLOW_INSECURE_BASE_URL=1 — skipping SIGMA_BASE_URL validation ({base})", file=sys.stderr)
        return
    p = urllib.parse.urlparse(base or "")
    host = (p.hostname or "").lower()
    if p.scheme != "https":
        _die(f"FATAL: SIGMA_BASE_URL must use https:// (got '{base}') — refusing to send Sigma credentials.")
    if not (host == "sigmacomputing.com" or host.endswith(".sigmacomputing.com")):
        _die(f"FATAL: SIGMA_BASE_URL host '{host}' is not a sigmacomputing.com host — refusing to send Sigma credentials. Set SIGMA_ALLOW_INSECURE_BASE_URL=1 to override (self-hosted/dev).")


def _normalize_origin(base):
    """scheme://host (lowercased, no trailing slash/default port) for comparing
    the CLI profile's host with SIGMA_BASE_URL."""
    p = urllib.parse.urlparse(base or "")
    host = (p.hostname or "").lower().rstrip(".")
    port = f":{p.port}" if p.port not in (None, 443) else ""
    return f"{p.scheme.lower()}://{host}{port}"


# ── Sigma CLI source ─────────────────────────────────────────────────────────

def _cli_run(argv):
    """Run one Sigma CLI command: argv list (no shell), no stdin, bounded time.

    Returns (returncode, stdout, stderr) as text. Output is never logged here;
    callers must not echo it because `auth token` prints a bearer token."""
    try:
        # Not injectable: argv is a list (no shell), argv[0] comes from
        # shutil.which and was verified via `auth --help`, and SIGMA_CLI_PROFILE
        # is regex-validated and cannot start with '-'.
        proc = subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=SIGMA_CLI_TIMEOUT,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise SigmaCliUnavailable(
            f"`sigma auth {argv[2]}` timed out after {SIGMA_CLI_TIMEOUT}s", warn=True
        ) from exc
    except OSError as exc:
        raise SigmaCliUnavailable(
            f"could not run the Sigma CLI: {exc.strerror or exc}"
        ) from exc
    return (
        proc.returncode,
        proc.stdout.decode("utf-8", "replace"),
        proc.stderr.decode("utf-8", "replace"),
    )


def _mint_sigma_cli(configured_base=None):
    """Return (base_url, token) from the Sigma CLI or raise SigmaCliUnavailable.

    Never invokes `sigma auth login` (interactive) and never prints the token."""
    binary = shutil.which("sigma")
    if binary is None:
        raise SigmaCliUnavailable("the Sigma CLI (`sigma`) is not on PATH")

    profile = os.environ.get("SIGMA_CLI_PROFILE", "").strip()
    if profile and not _CLI_PROFILE_RE.fullmatch(profile):
        raise TokenProviderError(
            "SIGMA_CLI_PROFILE must be a profile name (letters, digits, "
            "'.', '_', '@', '-', spaces, parentheses; not starting with '-')"
        )
    profile_args = ["-p", profile] if profile else []

    code, out, err = _cli_run([binary, "auth", "--help"])
    if code != 0 or not re.search(r"\btoken\b", out + err):
        raise SigmaCliUnavailable(
            "`sigma` on PATH is not the Sigma Computing CLI "
            "(`sigma auth --help` failed or does not list `token`)"
        )

    login_hint = "run `sigma auth login` in an interactive terminal"
    # `auth status` writes its report to stderr (stdout is empty), so read both.
    code, out, err = _cli_run([binary] + profile_args + ["auth", "status"])
    report = f"{out}\n{err}"
    if code != 0:
        raise SigmaCliUnavailable(
            f"`sigma auth status` failed (exit {code}); {login_hint}", warn=True
        )
    auth_line = _CLI_AUTH_RE.search(report)
    if not auth_line or not auth_line.group(1).upper().startswith("OK"):
        raise SigmaCliUnavailable(
            f"the Sigma CLI profile is not authenticated; {login_hint}", warn=True
        )
    base_line = _CLI_BASE_RE.search(report)
    if not base_line:
        raise SigmaCliUnavailable(
            "Sigma CLI profile Base URL was not reported by `sigma auth status`; "
            "refusing a token with no known host",
            warn=True,
        )
    reported = base_line.group(1)
    # CLI v1.2.5+ prints `API host:` with a bare host; older CLIs print a full `Base URL:`.
    if "://" not in reported:
        reported = "https://" + reported
    cli_base = _normalize_origin(reported)
    if os.environ.get("SIGMA_ALLOW_INSECURE_BASE_URL") != "1" and not _sigma_host_ok(cli_base):
        raise SigmaCliUnavailable(
            f"Sigma CLI profile Base URL refused: {cli_base} is not an "
            "https:// sigmacomputing.com host",
            warn=True,
        )
    if configured_base and _normalize_origin(configured_base) != cli_base:
        raise SigmaCliUnavailable(
            f"Sigma CLI profile Base URL ({urllib.parse.urlsplit(cli_base).hostname}) "
            f"differs from SIGMA_BASE_URL ({urllib.parse.urlsplit(_normalize_origin(configured_base)).hostname}); "
            "refusing to use a token minted for a different host. Select the "
            "matching profile with SIGMA_CLI_PROFILE or unset SIGMA_BASE_URL",
            warn=True,
        )

    code, out, _err = _cli_run([binary] + profile_args + ["auth", "token"])
    if code != 0:
        raise SigmaCliUnavailable(
            f"`sigma auth token` failed (exit {code}); {login_hint}", warn=True
        )
    token = out.strip()
    if not _JWT_RE.fullmatch(token):
        raise SigmaCliUnavailable(
            "Sigma CLI `auth token` output was not a JWT; refusing it", warn=True
        )
    return cli_base, token


# ── Client-credential source ─────────────────────────────────────────────────

def _mint_client_credentials():
    base = os.environ.get("SIGMA_BASE_URL")
    cid = os.environ.get("SIGMA_CLIENT_ID")
    secret = os.environ.get("SIGMA_CLIENT_SECRET")
    if not base or not cid or not secret:
        _die(
            "FATAL: Sigma credentials not set.\n"
            "  Sign in with the Sigma CLI once (`sigma auth login`), or\n"
            "  run 'ruby scripts/setup.rb' once (writes ~/.sigma-migration/env),\n"
            "  or set SIGMA_BASE_URL / SIGMA_CLIENT_ID / SIGMA_CLIENT_SECRET in the environment."
        )

    # Security (A2): validate the base URL BEFORE the client id/secret leaves this process.
    _validate_base_url(base)

    # Pre-flight sanity (POSTMORTEM 2026-06-18): the #1 hard blocker was a
    # settings.json where SIGMA_CLIENT_SECRET was a COPY of SIGMA_CLIENT_ID.
    # Sigma returns the opaque "client secret provided is invalid" and nothing
    # else runs. Catch that obvious paste-error here with an actionable message.
    if secret == cid:
        _die(
            "FATAL: SIGMA_CLIENT_SECRET is identical to SIGMA_CLIENT_ID — you pasted the\n"
            "client ID into both fields. The secret is a SEPARATE, longer value shown only\n"
            "once when the API key was created. Fix it in ~/.sigma-migration/env (and in\n"
            "~/.claude/settings.json if it lives there too), then re-run."
        )

    creds = base64.b64encode(f"{cid}:{secret}".encode()).decode()
    req = urllib.request.Request(
        f"{base}/v2/auth/token",
        data=b"grant_type=client_credentials",
        headers={
            "Authorization": f"Basic {creds}",
            "Content-Type": "application/x-www-form-urlencoded",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=30, context=_ssl_ctx()) as resp:
            payload = json.load(resp)
    except urllib.error.HTTPError as e:
        _die(
            "Token exchange failed — check SIGMA_BASE_URL, SIGMA_CLIENT_ID, SIGMA_CLIENT_SECRET\n"
            f"  base : {base}\n"
            f"  id   : {len(cid)} chars   secret: {len(secret)} chars\n"
            "  (a valid Sigma secret is ~128 chars — if the secret is the same length as\n"
            f"   the id, you likely pasted the id into both fields.)\n"
            f"  server -> {e.code} {e.reason}"
        )
    except urllib.error.URLError as e:
        _die(f"Token exchange failed — could not reach {base}: {e.reason}")

    token = payload.get("access_token")
    if not token:
        _die("Token exchange failed — response did not contain access_token")
    # Security: the token is emitted for `eval "$(... --print-export)"`; reject any
    # non-token characters so a poisoned/MITM'd endpoint cannot inject shell.
    if not _BEARER_RE.fullmatch(token):
        _die("access_token contains unexpected characters — refusing (possible poisoned SIGMA_BASE_URL)")
    return base, token


# ── Source selection ─────────────────────────────────────────────────────────

def _iso_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _resolve_auth_mode(cli_mode=None):
    mode = cli_mode or os.environ.get("SIGMA_AUTH_MODE", "auto")
    if mode not in AUTH_MODES:
        raise TokenProviderError(
            "SIGMA_AUTH_MODE must be one of: " + ", ".join(AUTH_MODES)
        )
    return mode


def mint_token(auth_mode=None):
    """Return (base_url, token, minted_at_or_None, auth_method)."""
    # Decided BEFORE the settings file is read: a SIGMA_CLI_PROFILE the caller
    # set chooses the org, so no other credential source may stand in for it.
    # A profile that a loader copied from the settings file (recorded in
    # SIGMA_CLI_PROFILE_FROM_FILE) is not explicit.
    profile_env = os.environ.get("SIGMA_CLI_PROFILE", "").strip()
    pinned = bool(profile_env) and profile_env != os.environ.get(
        "SIGMA_CLI_PROFILE_FROM_FILE", ""
    ).strip()
    _load_neutral_env()
    mode = _resolve_auth_mode(auth_mode)
    base_value = os.environ.get("SIGMA_BASE_URL")

    if mode in ("auto", "sigma-cli"):
        try:
            base, token = _mint_sigma_cli(base_value)
        except SigmaCliUnavailable as exc:
            if mode == "sigma-cli":
                raise TokenProviderError(f"Sigma CLI auth unavailable: {exc}") from exc
            if pinned:
                raise TokenProviderError(
                    f"Sigma CLI profile {os.environ.get('SIGMA_CLI_PROFILE', '').strip()!r} "
                    f"was chosen explicitly (SIGMA_CLI_PROFILE), so client credentials "
                    f"are not used: {exc}. Fix the profile (`sigma auth login`) or "
                    "unset SIGMA_CLI_PROFILE to use client credentials"
                ) from exc
            if exc.warn:
                print(
                    f"Sigma CLI auth unavailable ({exc}); trying client credentials.",
                    file=sys.stderr,
                )
        else:
            # The CLI owns token lifetime and does not report when it was minted.
            return base, token, None, "sigma-cli"

    base, token = _mint_client_credentials()
    return base, token, _iso_now(), "client-credentials"


def _write_auth_json(workdir, base, token, minted_at, method):
    os.makedirs(workdir, exist_ok=True)
    auth_path = os.path.join(workdir, "auth.json")
    payload = {
        "SIGMA_API_TOKEN": token,
        "SIGMA_BASE_URL": base,
        "SIGMA_AUTH_METHOD": method,
    }
    if minted_at:
        payload["SIGMA_TOKEN_MINTED_AT"] = minted_at
    # Write 0600 from the start (no world-readable window for a live token).
    fd = os.open(auth_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(payload, fh)
    try:
        os.chmod(auth_path, 0o600)  # no-op on Windows, harmless
    except OSError:
        pass
    return auth_path


def _print_exports(base, token, minted_at, method):
    if not os.environ.get("SIGMA_BASE_URL"):
        # The host came from the Sigma CLI profile; hand it to eval callers.
        print(f"export SIGMA_BASE_URL={shlex.quote(base)}")
    print(f"export SIGMA_API_TOKEN={shlex.quote(token)}")
    if minted_at:
        print(f"export SIGMA_TOKEN_MINTED_AT={minted_at}")
    else:
        print("unset SIGMA_TOKEN_MINTED_AT")
    print(f"export SIGMA_AUTH_METHOD={method}")


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Mint a Sigma bearer token (Sigma CLI first, then client credentials; shell-neutral)."
    )
    ap.add_argument("--workdir", help="write <WORKDIR>/auth.json (mode 0600)")
    ap.add_argument("--print-export", action="store_true",
                    help="print `export SIGMA_API_TOKEN=...` (bash eval compatibility)")
    ap.add_argument("--print-token", action="store_true",
                    help="print the bare token to stdout")
    ap.add_argument("--auth-mode", choices=AUTH_MODES,
                    help="override SIGMA_AUTH_MODE (auto, sigma-cli, client-credentials)")
    args = ap.parse_args(argv)

    try:
        base, token, minted_at, method = mint_token(args.auth_mode)
    except TokenProviderError as exc:
        print(f"FATAL: {exc}", file=sys.stderr)
        return 1

    wrote = False
    if args.workdir:
        auth_path = _write_auth_json(args.workdir, base, token, minted_at, method)
        print(f"wrote {auth_path} (Sigma token via {method}; expires ~1h)", file=sys.stderr)
        wrote = True

    if args.print_export:
        _print_exports(base, token, minted_at, method)
    elif args.print_token:
        print(token)
    elif not wrote:
        # Default with no flags: behave like get-token.sh so `eval "$(...)"`
        # keeps working in bash and nobody's muscle memory breaks.
        _print_exports(base, token, minted_at, method)
    return 0


if __name__ == "__main__":
    sys.exit(main())
