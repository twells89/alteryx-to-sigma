#!/usr/bin/env python3
"""Offline tests for get_token.py's Sigma CLI route (a fake `sigma` on PATH).

    python3 scripts/test/test_get_token.py
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PROVIDER = os.path.join(os.path.dirname(HERE), "get_token.py")
FAKE = os.path.join(HERE, "fake_sigma.sh")


class GetTokenCli(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        shutil.copy(FAKE, os.path.join(self.bin, "sigma"))
        os.chmod(os.path.join(self.bin, "sigma"), 0o755)
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(self.home)
        self.log = os.path.join(self.tmp, "sigma.log")

    def run_provider(self, *args, env=None, with_cli=True):
        base = {
            "PATH": (self.bin + os.pathsep if with_cli else "") + "/usr/bin:/bin",
            "HOME": self.home,
            "FAKE_SIGMA_LOG": self.log,
        }
        base.update(env or {})
        return subprocess.run(
            [sys.executable, PROVIDER, *args], env=base, capture_output=True, text=True
        )

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as fh:
            return fh.read().splitlines()

    def test_cli_supplies_token_and_host_without_any_env(self):
        r = self.run_provider("--print-export")
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertIn("export SIGMA_BASE_URL=https://aws-api.sigmacomputing.com", lines)
        self.assertIn("export SIGMA_API_TOKEN=aaa.bbb.tok1", lines)
        self.assertIn("unset SIGMA_TOKEN_MINTED_AT", lines)
        self.assertIn("export SIGMA_AUTH_METHOD=sigma-cli", lines)
        self.assertNotIn("auth login", " ".join(self.calls()))

    def test_bare_token_mode(self):
        r = self.run_provider("--print-token")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "aaa.bbb.tok1"))

    def test_profile_is_passed_through(self):
        r = self.run_provider("--print-token", env={"SIGMA_CLI_PROFILE": "work (1)"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(any(c.startswith("-p work (1) auth status") for c in self.calls()), self.calls())
        self.assertTrue(any(c.startswith("-p work (1) auth token") for c in self.calls()), self.calls())

    def test_bad_profile_name_rejected(self):
        r = self.run_provider("--print-token", env={"SIGMA_CLI_PROFILE": "-x"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("SIGMA_CLI_PROFILE must be a profile name", r.stderr)

    def test_host_mismatch_refuses_cli_token(self):
        r = self.run_provider(
            "--auth-mode", "sigma-cli", "--print-token",
            env={"SIGMA_BASE_URL": "https://api.eu.aws.sigmacomputing.com"},
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("differs from SIGMA_BASE_URL", r.stderr)
        self.assertNotIn("auth token", " ".join(self.calls()))

    def test_matching_base_url_with_trailing_slash_is_accepted(self):
        r = self.run_provider(
            "--print-export", env={"SIGMA_BASE_URL": "https://aws-api.sigmacomputing.com/"}
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        # Caller already has a base URL, so it is not re-exported.
        self.assertNotIn("SIGMA_BASE_URL", r.stdout)

    def test_non_sigma_host_from_cli_refused(self):
        r = self.run_provider(
            "--auth-mode", "sigma-cli", "--print-token",
            env={"FAKE_SIGMA_BASE": "https://evil.example.com"},
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not an https:// sigmacomputing.com host", r.stderr)
        self.assertNotIn("auth token", " ".join(self.calls()))

    def test_signed_out_cli_in_sigma_cli_mode_is_an_error(self):
        r = self.run_provider(
            "--auth-mode", "sigma-cli", "--print-token",
            env={"FAKE_SIGMA_AUTH": "FAILED (not logged in)"},
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("sigma auth login", r.stderr)

    def test_signed_out_cli_in_auto_mode_falls_through_to_credentials_error(self):
        r = self.run_provider(
            "--print-token", env={"FAKE_SIGMA_AUTH": "FAILED (not logged in)"}
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("trying client credentials", r.stderr)
        self.assertIn("Sigma credentials not set", r.stderr)

    def test_explicit_profile_never_falls_back_to_client_credentials(self):
        r = self.run_provider(
            "--print-token",
            env={
                "SIGMA_CLI_PROFILE": "work",
                "FAKE_SIGMA_AUTH": "FAILED (not logged in)",
                "SIGMA_BASE_URL": "https://aws-api.sigmacomputing.com",
                "SIGMA_CLIENT_ID": "id",
                "SIGMA_CLIENT_SECRET": "secret",
            },
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("chosen explicitly", r.stderr)

    def test_profile_from_settings_file_does_not_pin(self):
        os.makedirs(os.path.join(self.home, ".sigma-migration"))
        with open(os.path.join(self.home, ".sigma-migration", "env"), "w") as fh:
            fh.write("export SIGMA_CLI_PROFILE='filed'\n")
        r = self.run_provider(
            "--print-token", env={"FAKE_SIGMA_AUTH": "FAILED (not logged in)"}
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("chosen explicitly", r.stderr)
        self.assertIn("Sigma credentials not set", r.stderr)

    def test_unrelated_sigma_binary_is_ignored(self):
        r = self.run_provider("--print-token", env={"FAKE_SIGMA_HELP_TOKEN": "0"})
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("auth status", " ".join(self.calls()))

    def test_missing_cli_in_auto_mode_reaches_credentials_error(self):
        r = self.run_provider("--print-token", with_cli=False)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Sigma credentials not set", r.stderr)

    def test_non_jwt_output_refused(self):
        r = self.run_provider(
            "--auth-mode", "sigma-cli", "--print-token",
            env={"FAKE_SIGMA_TOKEN": "not a jwt; rm -rf /"},
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not a JWT", r.stderr)

    def test_client_credentials_mode_never_calls_the_cli(self):
        r = self.run_provider("--auth-mode", "client-credentials", "--print-token")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_invalid_auth_mode_env(self):
        r = self.run_provider("--print-token", env={"SIGMA_AUTH_MODE": "browser"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("SIGMA_AUTH_MODE must be one of", r.stderr)

    def test_workdir_writes_private_auth_json_with_method(self):
        wd = os.path.join(self.tmp, "wd")
        r = self.run_provider("--workdir", wd)
        self.assertEqual(r.returncode, 0, r.stderr)
        path = os.path.join(wd, "auth.json")
        with open(path) as fh:
            data = json.load(fh)
        self.assertEqual(data["SIGMA_API_TOKEN"], "aaa.bbb.tok1")
        self.assertEqual(data["SIGMA_AUTH_METHOD"], "sigma-cli")
        self.assertEqual(data["SIGMA_BASE_URL"], "https://aws-api.sigmacomputing.com")
        self.assertNotIn("SIGMA_TOKEN_MINTED_AT", data)  # CLI tokens carry no known age
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertNotIn("tok1", r.stdout)  # token stays out of stdout in --workdir mode


if __name__ == "__main__":
    unittest.main()
