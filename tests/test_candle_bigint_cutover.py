import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import call, patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import backend_image as image
import candle_bigint_cutover as cutover


class ImageContractTest(unittest.TestCase):
    def test_reads_shared_sql_from_nested_boot_jar(self):
        with tempfile.TemporaryDirectory() as folder:
            core_bytes = io.BytesIO()
            with zipfile.ZipFile(core_bytes, "w") as core:
                core.writestr("db/migration/V36__consolidate.sql", "select 36;")
            app_path = Path(folder) / "app.jar"
            with zipfile.ZipFile(app_path, "w") as app:
                app.writestr("BOOT-INF/lib/weasel-core-0.1.jar", core_bytes.getvalue())
            manifest = image.jar_migrations(app_path)
            self.assertEqual(list(manifest), ["V36__consolidate.sql"])
            self.assertEqual(len(next(iter(manifest.values()))), 64)

    def test_old_or_rewritten_migrations_fail_current_schema_floor(self):
        floor = {"migrations": {"V36__consolidate.sql": "expected"}}
        for manifest in ({}, {"V36__consolidate.sql": "changed"}):
            with self.assertRaises(ValueError):
                image.require_floor(manifest, floor)
        image.require_floor({"V36__consolidate.sql": "expected", "V38__next.sql": "new"}, floor)


class CutoverTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.hold = self.root / "backend-release-hold"
        self.hold.mkdir()
        (self.hold / "phase").write_text("prepared\n")
        self.sha = "a" * 40
        for service in ("weasel-api", "weasel-batch"):
            (self.hold / (service + ".env")).write_text(
                f"service={service}\nsource_repository=catchNextMoving/main-server\nsource_sha={self.sha}\n"
                f"image=ghcr.io/catchnextmoving/{service}@sha256:" + "b" * 64 + "\n")
        env_file = self.root / "weasel.env"
        env_file.write_text("DB_PROD_URL=not-a-real-database\n")
        for name, value in (("STATE", self.root), ("ENV_FILE", str(env_file))):
            patcher = patch.object(cutover, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.release = cutover.Cutover(self.sha, state=self.root)
        self.manifest = {f"V{i}__migration.sql": str(i) for i in range(1, 39)}

    def test_mismatched_api_batch_commit_fails_before_commands(self):
        path = self.hold / "weasel-batch.env"
        path.write_text(path.read_text().replace(self.sha, "c" * 40))
        with patch.object(cutover, "command") as command:
            with self.assertRaises(ValueError):
                cutover.Cutover(self.sha, state=self.root)
            command.assert_not_called()

    def test_pair_images_must_have_same_reviewed_migrations(self):
        with patch.object(cutover, "inspect_image", side_effect=[self.manifest, {}]):
            with self.assertRaises(ValueError):
                self.release.images()
        with patch.object(cutover, "inspect_image", return_value=self.manifest):
            self.assertEqual(self.release.images()["migrations"], self.manifest)
        with patch.object(cutover, "inspect_image", return_value={k: v for k, v in self.manifest.items() if not k.startswith("V38__")}):
            with self.assertRaises(ValueError):
                self.release.images()
        next_version = dict(self.manifest, **{"V39__new.sql": "new"})
        with patch.object(cutover, "inspect_image", return_value=next_version):
            with self.assertRaises(ValueError):
                self.release.images()

    def test_job_environment_is_rejected(self):
        Path(cutover.ENV_FILE).write_text("JOB=run-daily-pipeline\n")
        with patch.object(cutover, "inspect_image", return_value=self.manifest):
            with self.assertRaisesRegex(ValueError, "자동 실행"):
                self.release.images()

    def migration_mocks(self, summaries, failure=False):
        patches = [
            patch.object(self.release, "images", return_value={"source_sha": self.sha, "migrations": self.manifest}),
            patch.object(self.release, "stop_old"),
            patch.object(self.release, "disk_check"),
            patch.object(cutover, "require_search_contract"),
            patch.object(cutover, "container_info", return_value=None),
            patch.object(cutover, "command", return_value=""),
            patch.object(cutover, "require_schema"),
            patch.object(cutover, "candle_summary", side_effect=summaries),
            patch.object(cutover, "db", return_value="0"),
            patch.object(cutover, "db_version", return_value=34),
            patch.object(cutover.subprocess, "run",
                         side_effect=subprocess.CalledProcessError(1, ["docker", "run"]) if failure else None)
        ]
        mocks = [p.start() for p in patches]
        for p in patches:
            self.addCleanup(p.stop)
        return mocks

    def test_failed_migration_keeps_services_gated_and_has_no_backup_command(self):
        mocks = self.migration_mocks(["baseline\n"], failure=True)
        with self.assertRaises(subprocess.CalledProcessError):
            self.release.migrate()
        self.assertEqual(self.release.phase(), "migrating")
        self.assertTrue((self.root / "backend-schema-minimum.json").exists())
        args = mocks[-1].call_args.args[0]
        self.assertIn("--spring.flyway.group=true", args)
        self.assertIn("--spring.flyway.target=38", args)
        self.assertIn("--binance.ingestion.enabled=false", args)
        self.assertFalse(any(value.startswith("--job") for value in args))
        self.assertFalse(any("pg_dump" in str(call) for mock in mocks for call in mock.mock_calls))

    def test_success_requires_unchanged_candle_values(self):
        self.migration_mocks(["same\n", "same\n"])
        self.release.migrate()
        self.assertEqual(self.release.phase(), "migrated")

    def test_changed_candle_values_do_not_allow_activation(self):
        self.migration_mocks(["before\n", "after\n"])
        with self.assertRaisesRegex(ValueError, "대조 결과"):
            self.release.migrate()
        self.assertEqual(self.release.phase(), "migrating")
        with self.assertRaises(ValueError):
            self.release.activate()

    def test_running_migrator_is_not_duplicated_or_stopped(self):
        with patch.object(self.release, "images", return_value={}), \
             patch.object(self.release, "disk_check"), \
             patch.object(cutover, "require_search_contract"), \
             patch.object(cutover, "command", return_value=""), \
             patch.object(cutover, "container_info", return_value={"running": True}), \
             patch.object(self.release, "stop_old") as stop:
            with self.assertRaisesRegex(ValueError, "중복 실행"):
                self.release.migrate()
            stop.assert_not_called()

    def test_abort_cannot_restore_old_binary_after_v38_commit(self):
        self.release.set_phase("migrating")
        with patch.object(cutover, "container_info", return_value=None), \
             patch.object(cutover, "db_version", return_value=38), \
             patch.object(cutover, "command") as command:
            with self.assertRaises(ValueError):
                self.release.abort()
            command.assert_not_called()

    def test_resume_refuses_unvalidated_phase(self):
        with patch.object(cutover, "upstream") as upstream:
            with self.assertRaises(ValueError):
                self.release.resume()
            upstream.assert_not_called()

    def test_all_partition_types_are_required(self):
        with patch.object(cutover, "db_version", return_value=38), \
             patch.object(cutover, "db", return_value="1"):
            with self.assertRaises(ValueError):
                cutover.require_schema(38)


    def prepare_activation(self):
        api = dict(self.release.pair["weasel-api"], color="green", port="18181")
        (self.release.work / "original.json").write_text(json.dumps({"api": api, "containers": {}}))
        for service, values in (("weasel-api", api), ("weasel-batch", self.release.pair["weasel-batch"])):
            (self.root / (service + ".env")).write_text("".join(k + "=" + v + "\n" for k, v in values.items()))
        (self.root / "backend-schema-minimum.json").write_text(json.dumps({"source_sha": self.sha, "migrations": self.manifest}))

    def test_failed_new_api_readiness_keeps_old_state_and_maintenance(self):
        self.prepare_activation()
        self.release.set_phase("migrated")
        old_state = (self.root / "weasel-api.env").read_bytes()
        with patch.object(cutover, "require_schema"), patch.object(self.release, "images"), \
             patch.object(cutover, "command"), patch.object(cutover, "upstream") as upstream, \
             patch.object(cutover, "wait_health", side_effect=ValueError("not ready")):
            with self.assertRaisesRegex(ValueError, "not ready"):
                self.release.activate()
        upstream.assert_not_called()
        self.assertEqual((self.root / "weasel-api.env").read_bytes(), old_state)
        self.assertEqual(self.release.phase(), "migrated")

    def resume_mocks(self, healthy=True, interruption=False, old_running=False):
        patches = [patch.object(cutover, "require_schema"), patch.object(cutover, "wait_health"),
                   patch.object(cutover, "container_info", return_value={"running": old_running, "restart": {"Name": "no"}}),
                   patch.object(cutover, "inspect_image", return_value=self.manifest),
                   patch.object(cutover, "upstream"), patch.object(cutover, "health", return_value=healthy),
                   patch.object(cutover.time, "sleep", side_effect=InterruptedError() if interruption else None),
                   patch.object(cutover.subprocess, "run")]
        mocks = [p.start() for p in patches]
        for p in patches:
            self.addCleanup(p.stop)
        return mocks

    def test_public_observation_failure_or_interrupt_restores_maintenance_and_gate(self):
        self.prepare_activation()
        self.release.set_phase("activated")
        mocks = self.resume_mocks(healthy=False)
        with self.assertRaisesRegex(ValueError, "관찰 실패"):
            self.release.resume()
        self.assertEqual(mocks[4].call_args_list, [call(18181), call(18182)])
        self.assertEqual(self.release.phase(), "activated")
        mocks[4].reset_mock()
        mocks[6].side_effect = InterruptedError()
        with self.assertRaises(InterruptedError):
            self.release.resume()
        self.assertEqual(mocks[4].call_args_list, [call(18181), call(18182)])
        self.assertTrue(self.hold.exists())

    def test_gate_removed_only_after_entire_successful_observation(self):
        self.prepare_activation()
        self.release.set_phase("activated")
        mocks = self.resume_mocks()
        def observation(_):
            self.assertTrue(self.hold.exists())
        mocks[6].side_effect = observation
        self.release.resume()
        self.assertEqual(mocks[5].call_count, 90)
        self.assertFalse(self.hold.exists())
        self.assertTrue((self.root / ("backend-release-completed-" + self.sha)).exists())
        self.assertEqual(mocks[4].call_args_list, [call(18181)])

    def test_old_running_api_blocks_public_resume(self):
        self.prepare_activation()
        self.release.set_phase("activated")
        mocks = self.resume_mocks(old_running=True)
        with self.assertRaisesRegex(ValueError, "구버전 API"):
            self.release.resume()
        mocks[4].assert_not_called()
        self.assertTrue(self.hold.exists())

    def test_abort_can_release_gate_when_batch_drain_failed_before_service_stop(self):
        self.release.set_phase("paused")
        with patch.object(cutover, "require_schema"), \
             patch.object(cutover, "container_info", return_value=None), \
             patch.object(cutover, "command") as command:
            self.release.abort()
        command.assert_not_called()
        self.assertFalse(self.hold.exists())
        self.assertTrue((self.root / ("backend-release-aborted-" + self.sha)).exists())


    def test_incompatible_search_server_blocks_before_downtime(self):
        with patch.object(self.release, "images", return_value={}), \
             patch.object(cutover, "require_search_contract", side_effect=ValueError("검색서버 호환 실패")), \
             patch.object(self.release, "stop_old") as stop:
            with self.assertRaisesRegex(ValueError, "검색서버"):
                self.release.migrate()
        stop.assert_not_called()
        self.assertEqual(self.release.phase(), "prepared")

    def test_search_contract_requires_both_requests_and_free_default(self):
        (self.root / "analyize-server.env").write_text("color=blue\nport=18000\n")
        with patch.object(cutover, "command", return_value='{"components":{"schemas":{}}}'):
            with self.assertRaisesRegex(ValueError, "검색서버"):
                cutover.require_search_contract()
        models = {name: {"properties": {"account_tier": {"$ref": "#/components/schemas/AccountTier", "default": "FREE"}}}
                  for name in ("AnalysisSearchRequest", "SearchResultsRequest")}
        models["AccountTier"] = {"enum": ["FREE", "PAID"]}
        with patch.object(cutover, "command", return_value=json.dumps({"components": {"schemas": models}})):
            cutover.require_search_contract()


if __name__ == "__main__":
    unittest.main()
