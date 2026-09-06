import os
import pathlib
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class BackendReleaseGuardTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        (self.state / "deployment-enabled").touch()
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        for name in ("backend-release-control.sh", "backend-release-guard.sh",
                     "deploy-service.sh", "run-batch.sh", "handle-manual-batch-connection.sh"):
            source = (ROOT / "scripts" / name).read_text()
            source = source.replace("/opt/catchnexttrading/state", str(self.state))
            (self.scripts / name).write_text(source)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.docker_log = self.root / "docker.log"
        docker = self.bin / "docker"
        docker.write_text("""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  pull) exit "${FAKE_PULL_CODE:-0}" ;;
  ps) printf '%s' "${FAKE_RUNNING_BATCHES:-}" ;;
  *) echo "unexpected docker operation" >&2; exit 99 ;;
esac
""")
        docker.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.bin) + ":" + os.environ["PATH"],
                        BACKEND_RELEASE_STATE_ROOT=str(self.state),
                        FAKE_DOCKER_LOG=str(self.docker_log),
                        GITHUB_STEP_SUMMARY=str(self.root / "summary"))
        self.image = "ghcr.io/catchnextmoving/weasel-api@sha256:" + "a" * 64
        self.sha = "b" * 40

    def run_script(self, name, *args, input=None):
        return subprocess.run(["bash", str(self.scripts / name), *args],
                              env=self.env, input=input, text=True, capture_output=True, timeout=10)

    def control(self, action):
        return self.run_script("backend-release-control.sh", action)

    def deploy(self, service="weasel-api"):
        image = self.image.replace("weasel-api", service)
        return self.run_script("deploy-service.sh", service, image, "catchNextMoving/main-server", self.sha)

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def docker_calls(self):
        return self.docker_log.read_text() if self.docker_log.exists() else ""

    def test_hold_is_idempotent_and_does_not_touch_running_services(self):
        self.assert_ok(self.control("hold"))
        self.assert_ok(self.control("hold"))
        self.assertEqual((self.state / "backend-release-hold/phase").read_text(), "prepared\n")
        self.assertEqual(self.docker_calls(), "")

    def test_both_images_are_staged_without_changing_active_state(self):
        self.assert_ok(self.control("hold"))
        for service in ("weasel-api", "weasel-batch"):
            active = self.state / (service + ".env")
            active.write_text("existing-production-state\n")
            self.assert_ok(self.deploy(service))
            self.assertEqual(active.read_text(), "existing-production-state\n")
            staged = (self.state / "backend-release-hold" / (service + ".env")).read_text()
            self.assertIn("source_sha=" + self.sha, staged)
            self.assertIn("service=" + service, staged)
        self.assertEqual(len(self.docker_calls().splitlines()), 2)
        self.assertTrue(all(line.startswith("pull ") for line in self.docker_calls().splitlines()))
        self.assertIn("운영 반영은 아직", (self.root / "summary").read_text())

    def test_pull_failure_does_not_record_a_ready_image(self):
        self.assert_ok(self.control("hold"))
        self.env["FAKE_PULL_CODE"] = "1"
        self.assertNotEqual(self.deploy().returncode, 0)
        self.assertFalse((self.state / "backend-release-hold/weasel-api.env").exists())

    def test_paused_phase_blocks_deploy_and_rollback(self):
        self.assert_ok(self.control("hold"))
        self.assert_ok(self.control("pause-batches"))
        self.docker_log.unlink()
        self.assertNotEqual(self.deploy().returncode, 0)
        result = self.run_script("deploy-service.sh", "rollback", "weasel-api")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.docker_calls(), "")

    def test_missing_phase_fails_closed(self):
        (self.state / "backend-release-hold").mkdir()
        self.assertNotEqual(self.deploy().returncode, 0)
        self.assertNotEqual(self.control("hold").returncode, 0)
        self.assertEqual(self.docker_calls(), "")

    def test_only_unused_prepared_hold_can_be_cancelled(self):
        self.assert_ok(self.control("hold"))
        self.assert_ok(self.control("cancel"))
        self.assertFalse((self.state / "backend-release-hold").exists())
        self.assertEqual(self.docker_calls(), "")
        self.assertEqual(len(list(self.state.glob("backend-release-cancelled-*"))), 1)
        self.assert_ok(self.control("hold"))
        self.assert_ok(self.deploy())
        self.assertNotEqual(self.control("cancel").returncode, 0)
        self.assert_ok(self.control("pause-batches"))
        self.assertNotEqual(self.control("cancel").returncode, 0)
        self.assertNotEqual(self.control("hold").returncode, 0)

    def test_pause_keeps_new_jobs_blocked_when_existing_container_remains(self):
        self.assert_ok(self.control("hold"))
        self.env["FAKE_RUNNING_BATCHES"] = "existing-month-recovery"
        self.assertNotEqual(self.control("pause-batches").returncode, 0)
        self.assertEqual((self.state / "backend-release-hold/phase").read_text(), "paused\n")
        self.assertEqual(self.run_script("run-batch.sh", "automatic").returncode, 75)
        self.assertEqual(self.run_script("run-batch.sh", "manual", "123").returncode, 75)

    def test_manual_socket_rejects_before_querying_db(self):
        self.assert_ok(self.control("hold"))
        self.assert_ok(self.control("pause-batches"))
        self.docker_log.unlink()
        result = self.run_script("handle-manual-batch-connection.sh", input="123\n")
        self.assert_ok(result)
        self.assertEqual(result.stdout, "ERROR\n")
        self.assertEqual(self.docker_calls(), "")

    def test_pause_waits_for_batch_lock_and_then_keeps_launches_blocked(self):
        self.assert_ok(self.control("hold"))
        marker = self.root / "batch-locked"
        child = subprocess.Popen(["bash", "-c",
                                  'exec 8>"$1"; flock -s 8; touch "$2"; sleep 0.5',
                                  "test", str(self.state / "backend-batch.lock"), str(marker)])
        self.addCleanup(lambda: child.poll() is None and child.kill())
        deadline = time.monotonic() + 3
        while not marker.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(marker.exists())
        started = time.monotonic()
        self.assert_ok(self.control("pause-batches"))
        self.assertGreater(time.monotonic() - started, 0.2)
        child.wait(timeout=3)
        self.assertEqual(self.run_script("run-batch.sh", "automatic").returncode, 75)


if __name__ == "__main__":
    unittest.main()
