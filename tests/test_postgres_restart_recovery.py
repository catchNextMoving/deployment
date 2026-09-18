import os
import pathlib
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]


class PostgresRestartRecoveryTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.docker_log = self.root / "docker.log"
        self.curl_log = self.root / "curl.log"

        docker = self.bin / "docker"
        docker.write_text(
            """#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  inspect)
    case "$2" in
      analyize-server-blue|analyize-server-green)
        printf '%s\n' "${FAKE_ANALYZE_RUNNING:-true}"
        ;;
      catchnext-search-gateway)
        printf '%s\n' "${FAKE_GATEWAY_RUNNING:-true}"
        ;;
      *)
        exit 99
        ;;
    esac
    ;;
  restart)
    exit "${FAKE_RESTART_CODE:-0}"
    ;;
  exec)
    exit "${FAKE_GATEWAY_CODE:-0}"
    ;;
  *)
    exit 99
    ;;
esac
"""
        )
        docker.chmod(0o755)

        curl = self.bin / "curl"
        curl.write_text(
            """#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
exit "${FAKE_CURL_CODE:-0}"
"""
        )
        curl.chmod(0o755)

        sleep = self.bin / "sleep"
        sleep.write_text("#!/usr/bin/env bash\nexit 0\n")
        sleep.chmod(0o755)

        self.env = dict(
            os.environ,
            PATH=str(self.bin) + ":" + os.environ["PATH"],
            CATCHNEXT_STATE_ROOT=str(self.state),
            SEARCH_RECOVERY_READINESS_ATTEMPTS="2",
            SEARCH_RECOVERY_GATEWAY_ATTEMPTS="2",
            SEARCH_RECOVERY_RETRY_INTERVAL_SECONDS="0",
            FAKE_DOCKER_LOG=str(self.docker_log),
            FAKE_CURL_LOG=str(self.curl_log),
        )
        self.script = ROOT / "scripts" / "recover-search-after-postgres-restart.sh"

    def write_state(self, color="green", port="18001", service="analyize-server"):
        (self.state / "analyize-server.env").write_text(
            f"service={service}\ncolor={color}\nport={port}\n"
        )

    def run_recovery(self):
        return subprocess.run(
            ["bash", str(self.script), "test PostgreSQL restart"],
            env=self.env,
            text=True,
            capture_output=True,
            timeout=10,
        )

    def docker_calls(self):
        return self.docker_log.read_text() if self.docker_log.exists() else ""

    def test_skips_when_search_has_not_been_deployed(self):
        result = self.run_recovery()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("skipped", result.stdout)
        self.assertEqual(self.docker_calls(), "")

    def test_restarts_active_color_and_verifies_direct_and_gateway_readiness(self):
        self.write_state()

        result = self.run_recovery()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.docker_calls()
        self.assertIn("inspect analyize-server-green", calls)
        self.assertIn("restart --time 30 analyize-server-green", calls)
        self.assertIn("inspect catchnext-search-gateway", calls)
        self.assertIn("exec catchnext-search-gateway wget", calls)
        self.assertIn("127.0.0.1:18001/api/v1/health/readiness", self.curl_log.read_text())

    def test_rejects_state_that_does_not_match_the_color_port(self):
        self.write_state(color="blue", port="18001")

        result = self.run_recovery()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid analyize-server deployment state", result.stderr)
        self.assertEqual(self.docker_calls(), "")

    def test_fails_closed_when_direct_readiness_does_not_recover(self):
        self.write_state()
        self.env["FAKE_CURL_CODE"] = "1"

        result = self.run_recovery()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not become ready", result.stderr)
        self.assertIn("restart --time 30 analyize-server-green", self.docker_calls())
        self.assertNotIn("exec catchnext-search-gateway", self.docker_calls())

    def test_fails_closed_when_gateway_cannot_reach_recovered_search(self):
        self.write_state()
        self.env["FAKE_GATEWAY_CODE"] = "1"

        result = self.run_recovery()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Search gateway could not reach", result.stderr)


class StartInfraRecoveryHookTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        self.runtime = self.root / "runtime"
        (self.runtime / "compose").mkdir(parents=True)
        (self.runtime / "compose" / "infra.yml").write_text("services: {}\n")
        self.config = self.root / "infra.env"
        self.config.write_text("POSTGRES_DB=weasel\n")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.docker_log = self.root / "docker.log"
        self.inspect_count = self.root / "inspect-count"
        self.recovery_log = self.root / "recovery.log"

        docker = self.bin / "docker"
        docker.write_text(
            """#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
if [[ "$1" == "inspect" ]]; then
  count=0
  [[ ! -f "$FAKE_INSPECT_COUNT" ]] || count="$(cat "$FAKE_INSPECT_COUNT")"
  count=$((count + 1))
  printf '%s' "$count" > "$FAKE_INSPECT_COUNT"
  if [[ "$count" == "1" ]]; then
    printf '%s\n' "$FAKE_POSTGRES_BEFORE"
  else
    printf '%s\n' "$FAKE_POSTGRES_AFTER"
  fi
  exit 0
fi
[[ "$1" == "compose" || "$1" == "exec" ]]
"""
        )
        docker.chmod(0o755)

        recovery = self.root / "recover.sh"
        recovery.write_text(
            """#!/usr/bin/env bash
printf 'lock=%s|reason=%s\n' "${SEARCH_RECOVERY_LOCK_HELD:-}" "$1" > "$FAKE_RECOVERY_LOG"
"""
        )
        recovery.chmod(0o755)

        self.env = dict(
            os.environ,
            PATH=str(self.bin) + ":" + os.environ["PATH"],
            CATCHNEXT_STATE_ROOT=str(self.state),
            CATCHNEXT_RUNTIME_ROOT=str(self.runtime),
            CATCHNEXT_INFRA_CONFIG_FILE=str(self.config),
            SEARCH_RECOVERY_SCRIPT=str(recovery),
            FAKE_DOCKER_LOG=str(self.docker_log),
            FAKE_INSPECT_COUNT=str(self.inspect_count),
            FAKE_RECOVERY_LOG=str(self.recovery_log),
            FAKE_POSTGRES_BEFORE="same|time",
            FAKE_POSTGRES_AFTER="same|time",
        )
        self.script = ROOT / "scripts" / "start-infra.sh"

    def run_start(self):
        return subprocess.run(
            ["bash", str(self.script)],
            env=self.env,
            text=True,
            capture_output=True,
            timeout=10,
        )

    def test_does_not_recycle_search_when_postgres_generation_is_unchanged(self):
        result = self.run_start()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.recovery_log.exists())

    def test_recovers_search_when_postgres_generation_changes(self):
        self.env["FAKE_POSTGRES_AFTER"] = "replacement|later"
        result = self.run_start()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            self.recovery_log.read_text(),
            "lock=true|reason=start-infra changed the PostgreSQL container generation\n",
        )


if __name__ == "__main__":
    unittest.main()
