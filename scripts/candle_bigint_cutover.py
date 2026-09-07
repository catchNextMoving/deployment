#!/usr/bin/env python3
"""V34 -> V38 캔들 bigint 점검 전환. 전체 DB 백업은 수행하지 않습니다."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

from backend_image import inspect_image, require_floor

STATE = Path("/opt/catchnexttrading/state")
RUNTIME = Path("/opt/catchnexttrading/runtime")
POSTGRES = "catchnext-postgres"
MIGRATOR = "catchnext-candle-bigint-migration"
MAINTENANCE = "catchnext-backend-maintenance"
ENV_FILE = "/etc/catchnexttrading/weasel.env"


def atomic(path, text, mode=0o600):
    path = Path(path)
    temporary = path.with_name(path.name + ".next")
    with temporary.open("w") as stream:
        os.chmod(temporary, mode)
        stream.write(text)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)


def command(args, **kwargs):
    result = subprocess.run(args, check=True, text=True, capture_output=True, **kwargs)
    return result.stdout.strip()


def state_values(path):
    result = {}
    for line in Path(path).read_text().splitlines():
        key, value = line.split("=", 1)
        if key in result:
            raise ValueError("중복 상태 키: " + key)
        result[key] = value
    return result


def candidate_pair(hold, sha):
    if not re.fullmatch("[0-9a-f]{40}", sha):
        raise ValueError("40자리 릴리스 커밋이 필요합니다.")
    pair = {}
    for service in ("weasel-api", "weasel-batch"):
        values = state_values(hold / (service + ".env"))
        expected = "ghcr.io/catchnextmoving/" + service + "@sha256:"
        if (values.get("service") != service or values.get("source_repository") != "catchNextMoving/main-server"
                or values.get("source_sha") != sha
                or not re.fullmatch(re.escape(expected) + "[0-9a-f]{64}", values.get("image", ""))):
            raise ValueError("준비된 API·Batch의 저장소, 커밋 또는 digest가 일치하지 않습니다.")
        pair[service] = values
    return pair


def db(sql):
    return command(["docker", "exec", "-i", POSTGRES, "sh", "-ec",
                    'exec psql -X -qAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'],
                   input=sql)


def db_version():
    return int(db("SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1;"))


def require_schema(version):
    if db_version() != version:
        raise ValueError("예상한 DB 마이그레이션 버전과 다릅니다.")
    expected = "bigint" if version == 38 else "integer"
    invalid = db("""
        SELECT count(*) FROM pg_partition_tree('kline_candle') p
        WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid=p.relid
          AND a.attname='trade_count' AND NOT a.attisdropped
          AND format_type(a.atttypid,a.atttypmod)='""" + expected + """')
        OR EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid=p.relid
          AND a.attname='legacy_trade_count' AND NOT a.attisdropped);
    """)
    if invalid != "0" or db("SELECT count(*) FROM flyway_schema_history WHERE NOT success;") != "0":
        raise ValueError("캔들 컬럼 또는 Flyway 이력 검증에 실패했습니다.")


def candle_summary():
    return db("""
      SET TIME ZONE 'UTC';
      COPY (
        SELECT tableoid::regclass::text AS partition, interval_code,
          count(*) AS rows, count(trade_count) AS known,
          count(*) FILTER (WHERE trade_count=0) AS zeros,
          sum(trade_count::numeric) AS total,
          sum(hashtextextended(row(market_symbol_id,interval_code,open_time,close_time,
            source_open_time,source_close_time,source_time_unit,open_price,high_price,
            low_price,close_price,volume,quote_asset_volume,trade_count::bigint,
            taker_buy_base_volume,taker_buy_quote_volume,source_file_id,
            created_at,updated_at)::text,0)::numeric) AS fingerprint
        FROM kline_candle GROUP BY tableoid,interval_code ORDER BY 1,2
      ) TO STDOUT WITH (FORMAT CSV, HEADER);
    """) + "\n"


def container_info(name):
    ids = command(["docker", "ps", "-aq", "--filter", "name=^/" + name + "$"])
    if not ids:
        return None
    raw = json.loads(command(["docker", "inspect", "--format",
                             '{"running":{{.State.Running}},"exit":{{.State.ExitCode}},"restart":{{json .HostConfig.RestartPolicy}}}',
                             name]))
    return raw


def health(port):
    try:
        raw = command(["curl", "--fail", "--silent", "--show-error", "--max-time", "5",
                       f"http://127.0.0.1:{port}/actuator/health/readiness"])
        return json.loads(raw).get("status") == "UP"
    except (subprocess.CalledProcessError, ValueError):
        return False


def wait_health(port):
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        if health(port):
            return
        time.sleep(3)
    raise ValueError("새 API의 readiness 확인에 실패했습니다.")


def upstream(port):
    path = STATE / "nginx/api-upstream.conf"
    old = path.read_text()
    atomic(path, f"server 127.0.0.1:{port};\n", 0o640)
    try:
        command(["sudo", "-n", "/usr/sbin/nginx", "-t"])
        command(["sudo", "-n", "/usr/bin/systemctl", "reload", "nginx"])
    except subprocess.CalledProcessError:
        atomic(path, old, 0o640)
        command(["sudo", "-n", "/usr/sbin/nginx", "-t"])
        command(["sudo", "-n", "/usr/bin/systemctl", "reload", "nginx"])
        raise



def require_search_contract():
    active = state_values(STATE / "analyize-server.env")
    color = active.get("color")
    port = active.get("port")
    if color not in {"blue", "green"} or port != str(18000 if color == "blue" else 18001):
        raise ValueError("활성 검색서버 상태를 확인하지 못했습니다.")
    schema = json.loads(command(["curl", "--fail", "--silent", "--show-error", "--max-time", "5",
                                 f"http://127.0.0.1:{port}/openapi.json"]))
    models = schema.get("components", {}).get("schemas", {})
    for name in ("AnalysisSearchRequest", "SearchResultsRequest"):
        field = models.get(name, {}).get("properties", {}).get("account_tier", {})
        reference = field.get("$ref", "")
        enum = models.get(reference.rsplit("/", 1)[-1], field).get("enum", [])
        if set(enum) != {"FREE", "PAID"} or field.get("default") != "FREE":
            raise ValueError("검색서버의 이용 등급 요청 호환 버전을 먼저 배포해야 합니다.")


def set_restart(name, policy):
    value = policy["Name"] or "no"
    if value == "on-failure" and policy["MaximumRetryCount"]:
        value += ":" + str(policy["MaximumRetryCount"])
    command(["docker", "update", "--restart", value, name])


class Cutover:
    def __init__(self, sha, state=STATE, completed=False):
        self.sha = sha
        self.hold = state / ("backend-release-completed-" + sha if completed else "backend-release-hold")
        self.pair = candidate_pair(self.hold, sha)
        self.work = self.hold / "cutover"
        self.work.mkdir(mode=0o700, exist_ok=True)

    def phase(self):
        return (self.hold / "phase").read_text().strip()

    def set_phase(self, phase):
        atomic(self.hold / "phase", phase + "\n")

    def images(self):
        manifests = [inspect_image(self.pair[s]["image"], self.sha) for s in ("weasel-api", "weasel-batch")]
        if manifests[0] != manifests[1]:
            raise ValueError("API·Batch의 마이그레이션이 다릅니다.")
        versions = {int(re.fullmatch(r"V([0-9]+)__.+\.sql", name).group(1)) for name in manifests[0]}
        if versions != set(range(1, 39)):
            raise ValueError("이번 실행 경로는 검토된 V1~V38 이미지만 허용합니다.")
        # job 선택 환경변수가 있으면 no-job 실행 계약을 보장할 수 없습니다.
        for line in Path(ENV_FILE).read_text().splitlines():
            if line.split("=", 1)[0].strip() in {"JOB", "BINANCE_INGESTION_JOB", "SPRING_APPLICATION_JSON"}:
                raise ValueError("배치 자동 실행에 영향을 주는 환경 설정을 먼저 확인해야 합니다.")
        return {"source_sha": self.sha, "migrations": manifests[0]}

    def inspect(self):
        self.images()
        require_search_contract()
        if self.phase() == "prepared":
            require_schema(34)
        self.disk_check()
        print("API·Batch 커밋과 V1~V38 SQL 일치 확인. 현재 DB 버전:", db_version(), flush=True)

    def disk_check(self):
        candle_bytes = int(db("SELECT sum(pg_total_relation_size(relid))::bigint FROM pg_partition_tree('kline_candle') WHERE isleaf;"))
        if shutil.disk_usage(STATE).free < 2 * candle_bytes:
            raise ValueError("DB 이전 중 행·인덱스·WAL 증가를 위한 디스크 여유가 부족합니다.")
        if db("SELECT count(*) FROM pg_replication_slots WHERE restart_lsn IS NOT NULL;") != "0":
            raise ValueError("WAL 보존 슬롯이 있어 이전 중 디스크 사용량을 먼저 확인해야 합니다.")

    def maintenance_endpoint(self):
        if not container_info(MAINTENANCE):
            config = self.work / "nginx.conf"
            atomic(config, """worker_processes 1;
events { worker_connections 64; }
http { access_log off; server { listen 8080; default_type application/json;
add_header Retry-After 300 always;
return 503 '{"message":"서비스 점검 중입니다. 잠시 후 다시 이용해주세요."}';
} }
""", 0o644)
            image = command(["docker", "inspect", "--format", "{{.Image}}", "catchnext-search-gateway"])
            command(["docker", "run", "-d", "--name", MAINTENANCE, "--restart", "unless-stopped",
                     "--memory", "64m", "--publish", "127.0.0.1:18182:8080",
                     "--volume", str(config) + ":/etc/nginx/nginx.conf:ro", image])
        else:
            command(["docker", "start", MAINTENANCE])
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            try:
                code = command(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
                                "--max-time", "3", "http://127.0.0.1:18182/"])
            except subprocess.CalledProcessError:
                code = ""
            if code == "503":
                upstream(18182)
                return
            time.sleep(1)
        raise ValueError("점검 안내 응답을 확인하지 못했습니다.")

    def stop_old(self):
        snapshot = self.work / "original.json"
        if not snapshot.exists():
            api = state_values(STATE / "weasel-api.env")
            color = api.get("color")
            if color not in {"blue", "green"} or api.get("port") != str(18180 if color == "blue" else 18181):
                raise ValueError("현재 API color가 올바르지 않습니다.")
            containers = {name: info for name in ("weasel-api-blue", "weasel-api-green",
                           "analyize-server-blue", "analyize-server-green") if (info := container_info(name))}
            atomic(snapshot, json.dumps({"api": api, "containers": containers,
                                         "batch": state_values(STATE / "weasel-batch.env")}))
        self.maintenance_endpoint()
        for name in json.loads(snapshot.read_text())["containers"]:
            command(["docker", "update", "--restart", "no", name])
            command(["docker", "stop", "--time", "45", name])
        clients = db("""SELECT count(*) FROM pg_stat_activity WHERE datname=current_database()
                     AND backend_type='client backend' AND pid<>pg_backend_pid()
                     AND usename IN (current_user, 'search_readonly');""")
        if clients != "0":
            raise ValueError("API·검색 외 DB 접속이 남았습니다. 점검 상태에서 접속을 확인해야 합니다.")

    def migrate(self):
        if self.phase() not in {"prepared", "paused", "migrating"}:
            raise ValueError("현재 상태에서는 DB 이전을 시작할 수 없습니다.")
        floor = self.images()
        require_search_contract()
        self.disk_check()
        if self.phase() == "prepared":
            self.set_phase("paused")
        with (STATE / "backend-batch.lock").open("a") as batch_lock:
            deadline = time.monotonic() + 300
            while True:
                try:
                    fcntl.flock(batch_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise ValueError("진행 중인 배치 종료를 기다리는 중입니다. 차단을 유지합니다.")
                    time.sleep(2)
            if command(["docker", "ps", "-q", "--filter", "label=io.catchnexttrading.role=one-shot-batch"]):
                raise ValueError("기존 배치 컨테이너가 남았습니다.")
            migrator = container_info(MIGRATOR)
            if migrator and migrator["running"]:
                raise ValueError("이전 마이그레이션 실행이 아직 진행 중입니다. 중복 실행하지 않습니다.")
            before = self.work / "before.csv"
            if not before.exists():
                require_schema(34)
            self.stop_old()
            if not before.exists():
                print("캔들 값 비교 기준을 계산합니다.", flush=True)
                atomic(self.work / "batch-job-count", db("SELECT count(*) FROM batch_job_execution;"))
                atomic(before, candle_summary())
            if db_version() != 38:
                require_schema(34)
                atomic(STATE / "backend-schema-minimum.json", json.dumps(floor))
                self.set_phase("migrating")
                if migrator:
                    command(["docker", "rm", MIGRATOR])
                print("V35~V38을 하나의 Flyway 트랜잭션으로 적용합니다. 전체 DB 백업은 수행하지 않습니다.", flush=True)
                with (self.work / "migration.log").open("w") as log:
                    os.chmod(log.name, 0o600)
                    subprocess.run(["docker", "run", "--name", MIGRATOR, "--restart", "no",
                                    "--network", "catchnext-internal", "--env-file", ENV_FILE,
                                    "--entrypoint", "java", self.pair["weasel-batch"]["image"],
                                    "-jar", "/app/application.jar", "--spring.profiles.active=prod",
                                    "--binance.ingestion.enabled=false", "--spring.batch.job.enabled=false",
                                    "--spring.flyway.group=true", "--spring.flyway.target=38"],
                                   stdout=log, stderr=subprocess.STDOUT, check=True)
            require_schema(38)
            print("변경 전후 캔들 값을 대조합니다.", flush=True)
            atomic(self.work / "after.csv", candle_summary())
            if before.read_bytes() != (self.work / "after.csv").read_bytes():
                raise ValueError("캔들 대조 결과가 다릅니다. 점검 상태를 유지합니다.")
            if (self.work / "batch-job-count").read_text() != db("SELECT count(*) FROM batch_job_execution;"):
                raise ValueError("마이그레이션 중 예상하지 않은 배치 실행 이력이 생겼습니다.")
            self.set_phase("migrated")
            print("V38 및 단일 bigint 컬럼 확인. 캔들 대조 일치. 배치 job 실행 없음.", flush=True)

    def activate(self):
        if self.phase() not in {"migrated", "activated"}:
            raise ValueError("DB 검증 완료 후에만 새 서비스를 시작할 수 있습니다.")
        require_schema(38)
        self.images()
        original = json.loads((self.work / "original.json").read_text())
        for name, info in original["containers"].items():
            if name.startswith("analyize-server-") and info["running"]:
                set_restart(name, info["restart"])
                command(["docker", "start", name])
        color = "green" if original["api"]["color"] == "blue" else "blue"
        port = 18181 if color == "green" else 18180
        env = dict(os.environ, IMAGE=self.pair["weasel-api"]["image"], COLOR=color, HOST_PORT=str(port))
        command(["docker", "compose", "--project-name", "catchnext-weasel-api-" + color,
                 "--file", str(RUNTIME / "compose/weasel-api.yml"), "up", "--detach", "--force-recreate", "weasel-api"], env=env)
        wait_health(port)
        search_ready = False
        for _ in range(20):
            try:
                command(["docker", "exec", "weasel-api-" + color, "sh", "-ec",
                         'if command -v curl >/dev/null; then curl -fsS --max-time 5 http://search-gateway:8000/api/v1/health/readiness; else wget -q -T 5 -O - http://search-gateway:8000/api/v1/health/readiness; fi'])
                search_ready = True
                break
            except subprocess.CalledProcessError:
                time.sleep(3)
        if not search_ready:
            raise ValueError("새 API에서 검색 gateway 연결을 확인하지 못했습니다.")
        api = dict(self.pair["weasel-api"], color=color, port=str(port))
        for service, values in (("weasel-api", api), ("weasel-batch", self.pair["weasel-batch"])):
            values = dict(values, deployed_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
            atomic(STATE / (service + ".env"), "".join(k + "=" + v + "\n" for k, v in values.items()), 0o640)
        previous = STATE / "weasel-api.previous.env"
        if previous.exists():
            os.replace(previous, self.work / "incompatible-previous-api.env")
        self.set_phase("activated")
        print("새 API·Batch 상태 기록 완료. 공개 요청과 신규 배치는 아직 점검 상태입니다.", flush=True)

    def resume(self):
        if self.phase() != "activated":
            raise ValueError("새 버전 검증 후에만 점검을 해제할 수 있습니다.")
        require_schema(38)
        for service in ("weasel-api", "weasel-batch"):
            active = state_values(STATE / (service + ".env"))
            if active.get("image") != self.pair[service]["image"] or active.get("source_sha") != self.sha:
                raise ValueError("활성 이미지와 검증한 릴리스가 다릅니다.")
        api = state_values(STATE / "weasel-api.env")
        port = int(api["port"])
        wait_health(port)
        old_color = "green" if api["color"] == "blue" else "blue"
        old = container_info("weasel-api-" + old_color)
        if old and (old["running"] or old["restart"]["Name"] != "no"):
            raise ValueError("구버전 API 실행 또는 자동 재시작 설정이 남았습니다.")
        floor = json.loads((STATE / "backend-schema-minimum.json").read_text())
        if floor["source_sha"] != self.sha:
            raise ValueError("구버전 이미지 차단 기준이 일치하지 않습니다.")
        require_floor(inspect_image(api["image"], self.sha), floor)
        upstream(port)
        print("새 API로 연결했습니다. 15분 관찰 후 배치를 재개합니다.", flush=True)
        failures = 0
        try:
            for tick in range(90):
                time.sleep(10)
                failures = 0 if health(port) else failures + 1
                if failures >= 3:
                    raise ValueError("새 API 관찰 실패. 점검 응답으로 돌아갑니다.")
                if tick % 6 == 5:
                    print(f"API 정상 관찰: {(tick + 1) * 10}/900초", flush=True)
        except BaseException:
            upstream(18182)
            raise
        os.replace(self.hold, STATE / ("backend-release-completed-" + self.sha))
        subprocess.run(["docker", "rm", "-f", MAINTENANCE], check=False, stdout=subprocess.DEVNULL)
        for service in ("weasel-api", "weasel-batch"):
            (STATE / "pending" / (service + ".env")).unlink(missing_ok=True)
        print("점검 해제 완료. 새 버전만 실행되며 예약·수동 배치를 다시 허용합니다.", flush=True)

    def backfill(self):
        if (STATE / "backend-release-hold").exists():
            raise ValueError("점검 해제 후에만 과거 장기봉을 보충합니다.")
        active = state_values(STATE / "weasel-batch.env")
        if active.get("source_sha") != self.sha or active.get("image") != self.pair["weasel-batch"]["image"]:
            raise ValueError("활성 Batch 이미지가 점검한 릴리스와 다릅니다.")
        require_schema(38)
        bounds = db("SELECT to_char(min(open_time) AT TIME ZONE 'UTC','YYYY-MM-DD') || '|' || to_char(max(open_time) AT TIME ZONE 'UTC','YYYY-MM-DD') FROM kline_candle WHERE interval_code='1d' AND is_complete AND close_time<current_timestamp;")
        if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}\|[0-9]{4}-[0-9]{2}-[0-9]{2}", bounds):
            raise ValueError("보충에 사용할 완료 일봉 기간을 확인하지 못했습니다.")
        start, end = bounds.split("|")
        with (STATE / "backend-batch.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if command(["docker", "ps", "-q", "--filter", "label=io.catchnexttrading.role=one-shot-batch"]):
                raise ValueError("진행 중인 배치가 있습니다. 종료 후 보충을 실행합니다.")
            print(f"저장된 일봉 {start} ~ {end}로 주·월·년봉을 보충합니다.", flush=True)
            with (self.work / "backfill.log").open("w") as log:
                os.chmod(log.name, 0o600)
                subprocess.run(["docker", "compose", "--project-name", "catchnext-batch",
                                "--file", str(RUNTIME / "compose/weasel-batch.yml"), "run", "--rm", "--no-deps",
                                "weasel-batch", "--job=aggregate-candles", "--source-interval=1d",
                                "--target-intervals=1w,1M,1y", "--start-day=" + start, "--end-day=" + end],
                               env=dict(os.environ, IMAGE=active["image"]), stdout=log,
                               stderr=subprocess.STDOUT, check=True)
        print("장기봉 보충 완료. 집계 결과와 자동배치 갱신을 확인하세요.", flush=True)

    def abort(self):
        if self.phase() not in {"paused", "migrating"}:
            raise ValueError("DB 커밋 전 실패에만 구버전 복구를 허용합니다.")
        info = container_info(MIGRATOR)
        if info and info["running"]:
            raise ValueError("마이그레이션 실행 중에는 복구할 수 없습니다.")
        require_schema(34)
        if (self.work / "before.csv").exists() and (self.work / "before.csv").read_text() != candle_summary():
            raise ValueError("V34 데이터가 이전 전과 다릅니다.")
        snapshot = self.work / "original.json"
        if not snapshot.exists():
            os.replace(self.hold, STATE / ("backend-release-aborted-" + self.sha))
            print("서비스 중지 전 차단을 해제했습니다.", flush=True)
            return
        original = json.loads(snapshot.read_text())
        for name, previous in original["containers"].items():
            set_restart(name, previous["restart"])
            if previous["running"]:
                command(["docker", "start", name])
        wait_health(int(original["api"]["port"]))
        upstream(int(original["api"]["port"]))
        (STATE / "backend-schema-minimum.json").unlink(missing_ok=True)
        os.replace(self.hold, STATE / ("backend-release-aborted-" + self.sha))
        if container_info(MAINTENANCE):
            command(["docker", "rm", "-f", MAINTENANCE])
        print("V34 유지와 데이터 일치를 확인하고 기존 서비스를 재개했습니다.", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["inspect", "migrate", "activate", "resume", "abort", "backfill"])
    parser.add_argument("source_sha")
    args = parser.parse_args()
    os.umask(0o077)
    def interrupted(signum, frame):
        raise InterruptedError("점검 Workflow 실행이 중단됐습니다.")
    signal.signal(signal.SIGTERM, interrupted)
    with (STATE / "deployment.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        cutover = Cutover(args.source_sha, completed=args.action == "backfill")
        getattr(cutover, args.action)()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        print("점검 전환 중단: " + str(exc), file=sys.stderr)
        print("상태와 로컬 실행 기록을 보존했습니다. 구버전으로 자동 롤백하지 않습니다.", file=sys.stderr)
        sys.exit(1)
