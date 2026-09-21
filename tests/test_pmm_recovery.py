import os
import pathlib
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]


class PmmRecoveryTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.docker_log = self.root / "docker.log"
        self.restarted = self.root / "restarted"

        docker = self.bin / "docker"
        docker.write_text(
            """#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
if [[ "$1" == "inspect" && "$*" == *'.State.Running'* ]]; then
  printf 'true\n'
  exit 0
fi
if [[ "$1" == "inspect" && "$*" == *'.State.Health'* ]]; then
  if [[ -e "$FAKE_RESTARTED" ]]; then
    printf 'healthy\n'
  else
    printf '%s\n' "${FAKE_HEALTH:-unhealthy}"
  fi
  exit 0
fi
if [[ "$1" == "exec" && "$*" != *'artifact_pid='* ]]; then
  [[ -n "${FAKE_STALE_PID:-}" ]] || exit 1
  printf '%s\n' "$FAKE_STALE_PID"
  exit 0
fi
if [[ "$1" == "exec" && "$*" == *'artifact_pid='* ]]; then
  exit "${FAKE_REMOVE_CODE:-0}"
fi
if [[ "$1" == "restart" ]]; then
  touch "$FAKE_RESTARTED"
  exit 0
fi
exit 99
"""
        )
        docker.chmod(0o755)

        sleep = self.bin / "sleep"
        sleep.write_text("#!/usr/bin/env bash\nexit 0\n")
        sleep.chmod(0o755)

        self.env = dict(
            os.environ,
            PATH=str(self.bin) + ":" + os.environ["PATH"],
            PMM_RECOVERY_ALLOW_NON_ROOT="true",
            PMM_RECOVERY_CONTAINER_ATTEMPTS="2",
            PMM_RECOVERY_READINESS_ATTEMPTS="2",
            PMM_RECOVERY_RETRY_INTERVAL_SECONDS="0",
            FAKE_DOCKER_LOG=str(self.docker_log),
            FAKE_RESTARTED=str(self.restarted),
        )
        self.script = ROOT / "scripts" / "recover-pmm-after-unclean-shutdown.sh"

    def run_recovery(self):
        return subprocess.run(
            ["bash", str(self.script)],
            env=self.env,
            text=True,
            capture_output=True,
            timeout=10,
        )

    def docker_calls(self):
        return self.docker_log.read_text() if self.docker_log.exists() else ""

    def test_healthy_pmm_is_not_restarted(self):
        self.env["FAKE_HEALTH"] = "healthy"

        result = self.run_recovery()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already healthy", result.stdout)
        self.assertNotIn("restart", self.docker_calls())

    def test_stale_pid_is_removed_before_restart(self):
        self.env["FAKE_STALE_PID"] = "39"

        result = self.run_recovery()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.docker_calls()
        self.assertIn("artifact_pid=", calls)
        self.assertIn("/run/postgresql/.s.PGSQL.*.lock", calls)
        self.assertIn("/tmp/.s.PGSQL.*.lock", calls)
        self.assertIn("restart --time 30 catchnext-pmm-server", calls)
        self.assertIn("completed successfully", result.stdout)

    def test_unrelated_unhealthy_state_is_not_restarted(self):
        result = self.run_recovery()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not become healthy", result.stderr)
        self.assertNotIn("restart", self.docker_calls())

    def test_refuses_restart_when_stale_pid_removal_fails(self):
        self.env["FAKE_STALE_PID"] = "39"
        self.env["FAKE_REMOVE_CODE"] = "1"

        result = self.run_recovery()

        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("restart", self.docker_calls())


if __name__ == "__main__":
    unittest.main()
