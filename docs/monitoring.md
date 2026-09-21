# 운영 모니터링

중앙 배포 저장소는 운영 Prometheus·Grafana·Loki·Alloy·Alertmanager·PMM과 PostgreSQL·Redis·호스트
exporter를 상시 실행한다. 애플리케이션 대시보드와 Prometheus 알림 규칙은 중앙에 복제하지 않고
`catchNextMoving/main-server`의 검증된 40자 commit SHA에서 받아 환경 값을 렌더링한다.
메인서버의 PMM PostgreSQL 대시보드도 같은 SHA에서 렌더링하고, PMM Grafana에 파일 provisioning으로
자동 설치한다. 운영 API·검색서버 상태 카드의 슬롯 표시 규칙은 중앙 배포에서 적용한다. PMM은 중앙 Prometheus와 PMM 내부 Metrics·ClickHouse datasource를 고정 UID로 연결한다.

검색 서버 저장소의 구현은 중앙 배포 범위가 아니다. 검색 수집은 기본 비활성 상태이며 검색 서버가
인증된 `GET /metrics`와 JSON 로그 계약을 제공한 뒤 중앙 플래그로 연결한다.

## 역할과 경로

- `/etc/catchnexttrading/monitoring.env`: 이미지 버전, 보관 정책과 운영 비밀 값
- `/etc/catchnexttrading/monitoring/`: Prometheus가 읽는 API·검색 메트릭 비밀번호 파일
- `/opt/catchnexttrading/monitoring/releases/<source_sha>-<render_config_hash>`: 소스와 접근 주소가 고정된 불변 대시보드·알림 원본
- `/opt/catchnexttrading/monitoring/current`: 현재 선택한 원본
- `/opt/catchnexttrading/monitoring/previous`: 즉시 되돌릴 이전 원본
- `/opt/catchnexttrading/state/monitoring/targets`: 실행 중인 Blue/Green 수집 대상

Prometheus·Loki·Alloy·Alertmanager는 호스트 loopback에만 연다. Grafana는 기본값도 loopback이며,
필요할 때만 서버에 할당된 RFC1918 사설 IPv4 주소에 바인딩할 수 있다.

| 화면 | 호스트 주소 |
|---|---|
| Grafana | `http://<GRAFANA_BIND_ADDRESS>:13000` |
| PMM | `http://<PMM_BIND_ADDRESS>:18081` |
| Prometheus | `http://127.0.0.1:19090` |
| Loki readiness | `http://127.0.0.1:13100/ready` |
| Alloy health | `http://127.0.0.1:12345/-/healthy` |
| Alertmanager | `http://127.0.0.1:19093` |

외부에 직접 공개하지 않는다. 원격 운영자는 SSH tunnel이나 별도로 승인한 인증 프록시를 사용한다.

### Grafana 내부망 직접 접속

신뢰하는 내부망에서 SSH tunnel 없이 Grafana에 접속할 때만 서버의 사설 IPv4 주소를 지정한다.
설정 스크립트는 loopback 또는 서버에 실제 할당된 RFC1918 주소만 허용하고 모니터링 스택을 재기동한다.

```bash
sudo bash /opt/catchnexttrading/runtime/scripts/configure-grafana-access.sh 172.30.1.200
```

적용 후 같은 내부망에서는 `http://172.30.1.200:13000`으로 접속한다. 외부 인터넷 접근을 위해
`0.0.0.0`이나 공인 IP를 지정하는 것은 안 된다. loopback 전용으로 되돌릴 때는 같은 스크립트에
`127.0.0.1`을 전달한다.

### PMM 내부망 직접 접속

PMM은 데이터베이스 성능 이력을 연속으로 수집해야 하므로 Grafana와 함께 상시 실행한다. 신뢰하는
내부망에서만 PMM 화면을 열고, 서버의 사설 IPv4 주소를 지정한다.

```bash
sudo bash /opt/catchnexttrading/runtime/scripts/configure-pmm-access.sh 172.30.1.200
```

적용 후 같은 내부망에서는 `http://172.30.1.200:18081`로 접속한다. 초기 사용자는 `admin`이고 비밀번호는
root 전용 `/etc/catchnexttrading/monitoring.env`의 `PMM_ADMIN_PASSWORD`다. PMM Client는 화면용 HTTP
포트가 아니라 Docker 내부 HTTPS `pmm-server:8443`으로 통신한다. `0.0.0.0`, 공인 IP 및 공유기 포트
포워딩은 허용하지 않는다.

## 보관과 용량 정책

| 데이터 | 정책 |
|---|---|
| Prometheus 메트릭 | 최대 30일 또는 10GB 중 먼저 도달한 기준 |
| Loki 애플리케이션 로그 | 14일 보관, 10GiB 운영 예산 |
| PMM 메트릭·Query Analytics | 30일 보관, 15초 기본 수집, 10GiB 운영 예산 |
| Docker 원본 로그 | 컨테이너당 20MB 파일 5개, 최대 약 100MB |
| Alertmanager silence·notification 상태 | 5일 |

Loki의 filesystem 저장소는 디스크 사용량을 기준으로 데이터를 삭제하지 않는다. 중앙 타이머가 실제 Loki와
PMM 볼륨 크기를 5분마다 측정해 node-exporter textfile metric으로 노출한다. Loki는 8GiB부터 warning,
10GiB부터 critical, PMM은 8GiB부터 warning, 10GiB부터 critical 알림을 발생시킨다. 용량 도달 시 데이터를 임의 삭제하지 않고 로그 폭주 원인과 compactor의 14일
retention 동작을 먼저 확인한다. 운영에서는 `DEBUG`와 `TRACE` 로그를 Loki에 보내지 않는다.

메트릭·로그 원본은 운영 복구 백업 대상이 아니다. 대시보드·알림·설정은 Git과 메인 서버 source SHA에서
재생성하고, Grafana UI에서 provisioned dashboard를 직접 수정하지 않는다.

## 최초 설치

먼저 메인 서버 모니터링 변경이 `main`에 포함된 릴리스 commit인지 확인한다. 브랜치 commit은 운영에
사용할 수 없으며 리허설에서만 `--allow-unreleased`를 허용한다.

```bash
sudo bash /home/wcwdfu/deployment/scripts/bootstrap-monitoring.sh
sudo bash /opt/catchnexttrading/runtime/scripts/sync-monitoring-assets.sh <main-server-source-sha>
sudo bash /opt/catchnexttrading/runtime/scripts/enable-pmm-postgres-query-analytics.sh
sudo bash /opt/catchnexttrading/runtime/scripts/configure-pmm-access.sh 172.30.1.200
sudo bash /opt/catchnexttrading/runtime/scripts/test-monitoring.sh
```

bootstrap은 기존 `/etc/catchnexttrading/weasel.env`에 운영 메트릭 활성화 값과 무작위 비밀번호를
원자적으로 기록한다. 기존 API 컨테이너는 변경하지 않으며 다음 API 배포부터 적용된다.
`enable-pmm-postgres-query-analytics.sh`는 `pg_stat_statements`를 preload하기 위해 PostgreSQL을 한 번
재시작하므로 짧은 DB 중단을 전제로 실행한다. 이 작업은 애플리케이션 배포와 같은 lock을 사용하며,
PostgreSQL 복구 후 활성 검색 color를 재시작하고 직접·gateway readiness를 확인한다. 검색 복구 검증이
실패하면 스크립트도 실패한다. 실제 쿼리 값 예시는 수집하지 않는다.
`start-monitoring.sh`는 최소 권한 `weasel_monitor` DB 계정을 생성·갱신하고 PMM 서버·클라이언트를 포함한
모니터링 컨테이너를 기동한 뒤 운영 PostgreSQL 등록까지 검증한다.

### 강제 종료 후 PMM 자동 복구

PMM Server는 내부 PostgreSQL 데이터를 `catchnext-pmm-data` 볼륨에 저장한다. 물리 서버가 강제로
종료되면 `/srv/postgres*/postmaster.pid`와 `/run/postgresql/.s.PGSQL.*.lock`,
`/tmp/.s.PGSQL.*.lock`이 남을 수 있다.
다음 컨테이너의 같은 PID를 PostgreSQL로 오인하면 PMM readiness가 계속 실패한다.
`catchnext-pmm-recovery.service`는 Docker 기동 뒤 PMM의 health 상태를 확인하고 다음 조건을 모두
만족할 때에만 같은 PID를 가진 stale 런타임 파일을 제거한다.

- PMM 컨테이너가 실행 중이지만 healthy가 아니다.
- 내부 PostgreSQL PID 또는 소켓 lock 파일의 첫 줄이 숫자 PID다.
- 해당 PID의 실행 파일이 PostgreSQL이 아니다.

정리 후 PMM 컨테이너를 한 번 재시작하고 최대 3분 동안 healthy 상태를 검증한다. 실제 PostgreSQL
프로세스가 확인되면 런타임 파일을 건드리지 않고 실패하므로 데이터 볼륨의 임의 삭제로 이어지지 않는다.
이 단위는 `bootstrap-monitoring.sh`가 설치·활성화하며, 모니터링이 활성화된 서버의 다음 부팅부터 자동
실행된다. 수동 복구와 상태 확인은 다음 명령을 사용한다.

```bash
sudo systemctl restart catchnext-pmm-recovery.service
systemctl status catchnext-pmm-recovery.service --no-pager
docker inspect catchnext-pmm-server --format '{{.State.Health.Status}}'
```

복구 구현은 중앙 배포 저장소의 `scripts/recover-pmm-after-unclean-shutdown.sh`와
`systemd/catchnext-pmm-recovery.service`가 소유한다. PMM 이미지나 메인 서버 애플리케이션 저장소에서
별도 처리하지 않는다.

최초 설치 이후의 정상 API 배포는 15분 관찰을 통과한 source SHA로 새 monitoring release를 자동 생성하고,
Prometheus·Grafana·PMM Server·PostgreSQL exporter를 재생성해 적용한다. 대시보드 조회 검증이 실패하면
직전 monitoring release로 자동 복구하며 API 전환은 유지한 채 Workflow를 실패 처리한다.

수동으로 메인 서버 SHA를 바꿀 때는 `sync-monitoring-assets.sh`로 새 release를 먼저 생성한 뒤
`start-monitoring.sh`를 다시 실행한다. 생성 실패 시 `current`는 바뀌지 않는다. 적용 후 문제가 있으면
다음 명령으로 직전 원본과 컨테이너 구성을 복구한다.

```bash
sudo bash /opt/catchnexttrading/runtime/scripts/rollback-monitoring-assets.sh
```

## Blue/Green과 로그

`deploy-service.sh`는 모니터링 활성화 이후 컨테이너 시작·중지 때마다 target JSON을 원자 교체한다.
전환 관찰 중에는 실행 중인 두 color를 모두 직접 수집하고 종료된 color는 제거한다. API target에는
`service`, `environment`, `instance`, `deployment_slot` 라벨을 붙인다.

현황 대시보드의 API·검색서버 카드는 블루·그린을 항상 표시한다. 현재 수집 값이 `1`이면 `정상`, `0`이거나
종료 후 target에서 제거되어 값이 없으면 `연결 끊김`으로 표시한다. 기간 전체의 마지막 정상 값을
재사용하지 않고 조회 종료 시점의 instant query를 사용하므로, 최근 24시간을 선택해도 종료된 슬롯이
정상으로 남지 않는다. 현재 상태를 확인할 때는 조회 종료 시점을 `now`로 둔다.
정상 종료한 이전 슬롯의 `연결 끊김`은 전체 서비스 장애를 의미하지 않는다. 표시용 0은 Prometheus에
저장하지 않아 기존 수집 대상과 장애 알림에는 영향을 주지 않는다.

이 운영 슬롯 표시 규칙은 중앙의 `configure-api-status-dashboard.py`가 메인서버 대시보드 렌더링 후
적용한다. 적용 스크립트의 해시도 render config hash에 포함하므로 같은 main-server SHA를 다시
동기화해도 수정 전 monitoring release를 재사용하지 않는다. 기존 release는 롤백을 위해 보존한다.
검증은 저장소 루트에서 `python3 -m unittest discover -s tests -v`로 실행한다. Docker와
`prom/prometheus:v3.14.0` 이미지가 필요하며 운영 컨테이너를 변경하지 않는다.

API와 배치는 운영 표준 출력의 Logstash JSON을 Docker `json-file`로 보관한다. Alloy는 Docker socket을
마운트하지 않고 `/var/lib/docker/containers`를 읽기 전용으로 tail하며, 내부 JSON에 `service`가 있는
애플리케이션 로그만 Loki로 전달한다. 요청 ID나 SQL 원문은 Loki 인덱스 라벨로 만들지 않는다.

## 검색 서버 연결

검색 서버가 메인 서버의 검색 모니터링 계약을 구현하고 해당 운영 이미지가 배포된 뒤에만 진행한다.

1. `/etc/catchnexttrading/analyize.env`에 검색 서버가 요구하는 인증·JSON 로그 값을 설정한다.
2. `/etc/catchnexttrading/monitoring.env`의 `SEARCH_MONITORING_ENABLED`를 `true`로 변경한다.
3. 실행 중인 검색 color를 새 설정이 포함된 이미지로 순차 배포한다.
4. `update-monitoring-targets.sh`, `test-monitoring.sh`로 수집 상태를 확인한다.

플래그가 `false`면 검색 대시보드 원본은 유지하지만 Prometheus target은 만들지 않으므로 미구현 서버에
대한 잘못된 수집 실패 알림이 발생하지 않는다.

## 아직 별도 승인이 필요한 항목

- Alertmanager의 외부 수신처와 관련 secret
- Grafana를 외부 도메인으로 제공할지 여부와 접근 인증 방식
- PostgreSQL jsonlog 적용과 재시작 시점
- PMM 내부망 HTTP 대신 신뢰 인증서가 적용된 HTTPS를 사용할지 여부
- 보관 기간을 늘리기 전 실제 Prometheus·Loki 디스크 증가량 검토
