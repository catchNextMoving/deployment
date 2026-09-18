# 배포 아키텍처

## 목표 흐름

운영 배포는 `main` 변경 즉시 실행하지 않습니다. 서비스 저장소의 `develop → main` 릴리스 PR을 사용자가
merge commit 방식으로 병합하면 검증된 SemVer 태그를 만들고 이미지 발행과 중앙 배포 요청을 시작합니다.

```text
develop → main 릴리스 PR
  -> PR 테스트와 릴리스 정보 검증
  -> 사용자가 merge commit 방식으로 병합
  -> main merge commit에 annotated SemVer 태그 생성
  -> linux/amd64 Docker 이미지 빌드
  -> GHCR에 릴리스 태그와 source SHA 태그 발행
  -> image digest와 source SHA로 deployment Workflow 호출
  -> 중앙 런타임 파일 동기화
  -> 배포 비활성 상태이면 서비스별 pending 요청만 기록
  -> 활성 상태이면 서비스별 전환 수행
  -> API 배포 성공 뒤 같은 source SHA의 모니터링 자산 적용
```

허용하는 릴리스 태그는 `vX.Y.Z`와 `vX.Y.Z-beta.N`입니다. GHCR에는 릴리스 태그와 source SHA 태그를
함께 만들지만 중앙 Workflow에는 반드시 `image@sha256:<digest>` 형식만 전달합니다.

서비스 저장소의 빌드 Job은 GitHub-hosted runner에서 실행하고, 실제 배포 Job만 `deployment` 저장소
전용 self-hosted runner에서 실행합니다. 서버가 꺼져 있으면 중앙 runner는 offline이므로 요청은
runner가 다시 online이 될 때까지 GitHub Actions에서 대기합니다.

## 저장소 간 통신

서비스 저장소의 기본 `GITHUB_TOKEN`은 다른 저장소의 Workflow를 호출할 수 없습니다. 다음 방식으로
저장소 간 권한을 최소화합니다.

1. `deployment` 저장소는 `workflow_dispatch`와 네 입력(`service`, `image`, `source_repository`,
   `source_sha`)을 받습니다.
2. GitHub App은 `deployment` 저장소의 Actions write와 `main-server` 저장소의 Contents read 권한만
   가지며 두 저장소에만 설치합니다.
3. 서비스 Workflow가 `actions/create-github-app-token@v3`의 `client-id` 입력으로 짧게 유효한
   installation token을 발급받습니다. deprecated `app-id` 입력은 사용하지 않습니다.
4. 서비스 Workflow는 GHCR digest로 고정한 이미지와 source commit을 중앙 Workflow에 전달합니다.
5. 중앙 Workflow는 API 배포에 한해 같은 App의 짧은 수명 토큰을 Contents read로 제한해 발급하고,
   전달받은 main-server source commit에서 모니터링 자산을 가져옵니다.

개인 계정에 종속되는 장기 PAT는 사용하지 않습니다. 중앙 Workflow의 `GITHUB_TOKEN`은 별도로 부여한
GHCR package Actions read 권한으로 private 이미지를 pull하고, main-server 소스는 GitHub App의
Contents read 토큰으로만 읽습니다.

## 서비스 저장소 계약

각 서비스 저장소는 중앙 배포 구현을 포함하지 않지만 다음 조건을 제공해야 합니다.

- 재현 가능한 `Dockerfile`
- 고정된 컨테이너 내부 포트
- liveness/readiness 상태 확인
- 환경변수 기반 설정
- 표준 출력과 표준 오류 로그
- `SIGTERM` graceful shutdown
- 서버 주소나 `localhost`에 의존하지 않는 서비스 탐색
- 애플리케이션 실행과 분리 가능한 DB migration
- SemVer 릴리스 태그와 source SHA 태그가 같은 image digest를 가리키도록 발행

서비스 저장소는 Nginx, 외부 포트, 운영 비밀값, Blue/Green 전환, 서버 SSH 정보를 소유하지 않습니다.

## 서비스별 배포 모델

- `weasel-api`와 `analyize-server`는 Blue/Green으로 배포합니다.
- `web-front`는 컨테이너를 상시 실행하지 않고 `/dist`를 고유 release 디렉터리에 추출한 뒤
  `current` symlink를 원자적으로 바꿉니다.
- `weasel-batch`는 실행 이미지만 기록하며 systemd가 자동 또는 수동 one-shot 작업으로 실행합니다.
- PostgreSQL, 두 Redis, 내부 검색 gateway와 로컬 SSD 데이터는 애플리케이션 color와 무관하게 한 벌만 공유합니다.
- PostgreSQL을 시작·재시작·교체하는 중앙 작업은 애플리케이션 배포 lock으로 직렬화합니다. 컨테이너 세대가
  바뀌면 활성 검색 color를 재시작하고 검색서버 직접 및 gateway 경유 readiness를 모두 검증합니다.
- 호스트 Nginx는 공개 프론트/API ingress와 API color 전환을 소유합니다.
- 개발 PC 부하 테스트용 Nginx IP 예외 on/off, 복구, 전용 테스트·CI도 중앙 저장소가 소유합니다.
  서비스 저장소에는 별도 호스트 Nginx 수정 도구를 두지 않습니다. [운영 절차](nginx-loadtest-exemption.md)를 따릅니다.
- Docker 내부 `search-gateway`가 검색서버 color 전환을 소유하며 외부 또는 호스트 포트를 공개하지 않습니다.
- Prometheus·Grafana·Loki·Alloy·Alertmanager·PMM과 exporter는 애플리케이션 color와 무관하게 상시 실행합니다.
- 현황 API·검색서버 카드는 중앙 배포에서 운영 슬롯 표시 규칙을 적용하며, 현재 수집 값이 없는 color는 연결 끊김으로 표시합니다.
- Grafana와 PMM 화면은 기본적으로 loopback에 바인딩하며 승인된 RFC1918 사설 주소에만 직접 공개합니다.
- PMM Client는 Docker 내부 TLS로 PMM Server에 연결하고, PostgreSQL Query Analytics는 `pg_stat_statements`를 사용합니다.

## 수동 배치 실행

API는 UID/GID `10001:10001`로 실행하며 read-only로 bind mount한
`/run/catchnexttrading/manual-batch.sock`에 숫자 request ID 한 줄만 보냅니다. Docker socket, host
systemd와 sudo는 API에 노출하지 않습니다. 호스트의 `catchnext-api` 그룹은 GID `10001`로 고정하며
socket inode는 `root:catchnext-api`, `0660`으로 제한합니다.

systemd socket은 `Accept=yes`로 연결마다 짧은 handler service를 시작합니다. handler는 EOF까지 입력을
검증하고 DB에서 해당 요청이 `LAUNCH_REQUESTED`인지 이벤트 시점에 한 번만 확인합니다. 확인을 통과한 ID는
기존 `catchnext-batch-manual@<requestId>.service`로 넘기며 systemd가 요청을 수락한 경우에만 `STARTED`를
응답합니다. 유휴 상태에는 handler 프로세스와 수동 요청 DB 조회가 없습니다.

운영 API의 blue와 green은 같은 read-only mount와 launcher 환경을 사용합니다. socket이 없거나 응답하지
않거나 `ERROR`를 반환하면 API가 요청을 `LAUNCH_FAILED`로 기록합니다. 자동 일일 배치 timer와
`run-batch.sh automatic` 경로는 이 수동 실행 경로와 독립적입니다. 기존 polling 서버의 전환 순서와 검증은
[`manual-batch-socket-cutover.md`](manual-batch-socket-cutover.md)를 따릅니다.

## 내부 검색 라우팅

- API는 `catchnext-internal` 네트워크의 고정 DNS `http://search-gateway:8000`만 호출합니다.
- 내부 gateway는 Nginx 컨테이너로 실행하며 활성 `analyize-server-blue:8000` 또는
  `analyize-server-green:8000`으로 요청을 전달합니다.
- 검색서버 배포 스크립트가 gateway 설정을 원자 교체하고 설정 검사, reload와 실제 검색 readiness를
  확인합니다. 실패하면 이전 설정을 복구하고 새 color를 내립니다.
- API와 검색서버 사이 요청은 Docker 네트워크 안에서 끝나며 `host.docker.internal`, `docker0`, 호스트
  방화벽 또는 고정 bridge IP에 의존하지 않습니다.

## 외부 ingress 단계

- bootstrap은 Let’s Encrypt 인증서 파일 유무에 따라 HTTP 발급 준비 설정과 완성된 TLS 설정 중 하나를
  선택합니다.
- 인증서 발급 전 TCP 80은 `catchnexttrading.com`과 `www.catchnexttrading.com`의 ACME challenge 및
  `/deployment-health`만 응답합니다.
- 인증서가 없는 동안 일반 HTTP 요청은 503으로 차단하고 로그인, API와 프론트를 평문으로 제공하지 않습니다.
- 알 수 없는 Host 요청은 기본 server에서 연결을 종료합니다.
- 인증서 발급 후 애플리케이션은 TLS 1.2와 TLS 1.3을 사용하는 TCP 443에서만 제공하고 HTTP는 HTTPS로
  리다이렉트합니다.
- 대표 주소는 `https://catchnexttrading.com`이며 `www`는 대표 주소로 리다이렉트합니다.
- 검색서버와 PostgreSQL·Redis는 외부 ingress에 연결하지 않습니다. PostgreSQL 관리 포트만 SSH tunnel을
  위해 호스트 loopback `127.0.0.1:15432`에 바인딩하며 공인 인터페이스에는 공개하지 않습니다.

## Blue/Green 배포 원칙

- `blue`와 `green`은 API와 검색 애플리케이션의 배포·관찰 구간에만 함께 실행합니다.
- PostgreSQL과 영속 데이터는 한 벌을 공유합니다.
- API 새 color는 자체 readiness와 컨테이너 내부의 검색 gateway readiness가 모두 성공한 뒤 호스트 Nginx upstream을 전환합니다.
- 검색서버 새 color는 자체 readiness 성공 뒤 내부 gateway upstream을 전환하고 gateway 경유 readiness를 다시 확인합니다.
- 실패 시 현재 color와 해당 upstream을 유지합니다.
- 전환 후 15분 동안 10초 간격으로 새 color를 관찰합니다. 세 번 연속 readiness가 실패하면 실행 중인 이전
  color로 upstream을 자동 복구하고 실패한 새 color를 내립니다.
- 관찰을 통과하면 이전 color에 graceful stop을 수행합니다. 컨테이너와 image digest는 삭제하지 않아 다음
  배포가 해당 color를 교체할 때까지 재기동 롤백에 사용할 수 있습니다.
- 관찰 종료 뒤 장애는 중앙 `Roll back production service` Workflow가 중지된 이전 color를 재기동하고
  readiness 확인 뒤 upstream을 되돌립니다. 롤백으로 교체된 color는 다시 중지합니다.
- DB migration은 구버전과 신버전이 동시에 사용할 수 있도록 expand/contract 방식으로 작성합니다.
- 스케줄러와 배치 작업은 Blue/Green 컨테이너에서 실행하지 않고 별도 one-shot 경로로 분리합니다.

## 자동배포 안전장치

- Workflow `concurrency.queue: max`와 서버의 `flock`으로 모든 중앙 배포·롤백 요청을 빠짐없이 대기열에
  보관하고 직렬화합니다.
- `latest`나 가변 태그가 아니라 검증된 image digest만 pull하고 실행합니다.
- API와 검색서버는 자체 readiness 실패 시 트래픽을 전환하지 않습니다.
- 전환 뒤 관찰 구간의 연속 readiness 실패는 이전 color로 자동 rollback하며, 관찰 성공 뒤에만 이전
  컨테이너를 중지합니다.
- API는 새 컨테이너에서 내부 검색 gateway 연결을 확인하지 못하면 공개 upstream을 전환하지 않습니다.
- 내부 검색 gateway는 새 검색 color 연결을 확인하지 못하면 이전 설정으로 rollback합니다.
- 프론트는 완성된 release만 공개하고 동일 digest 재실행 시 기존 검증본을 재사용합니다.
- 배포 비활성 상태의 요청은 서비스별 최신 pending 상태만 기록하며 자동 재생하지 않습니다.
- 운영 비밀값은 Git에 저장하지 않고 `/etc/catchnexttrading`에서 읽습니다.
- 실제 배포 Workflow만 self-hosted runner를 사용하며 PR 시크릿 검사는 GitHub-hosted runner에서 실행합니다.
- 배포 기록에는 서비스명, source commit과 image digest를 남기고 Blue/Green 서비스에는 color도 기록합니다.
- API 배포가 15분 관찰까지 통과하면 같은 source commit의 Grafana·PMM 대시보드와 Prometheus 규칙을
  렌더링하고 관련 모니터링 컨테이너만 재생성한다. 자산 적용 실패 시 이전 모니터링 release로 복구하고
  Workflow를 실패 처리하되 이미 검증된 API 전환은 유지한다.

## 호환되지 않는 백엔드 DB 변경

점검이 필요한 릴리스는 [백엔드 점검 릴리스 준비](backend-maintenance-release.md)를 따릅니다.
prepared 상태에서는 API·Batch 이미지를 별도로 보관하고 현재 실행 상태를 유지합니다.
paused 이후에는 신규 배치와 일반 배포·롤백을 차단합니다. 전용 점검 Workflow가 기존 프로세스를 중지하고
V35~V38을 한 트랜잭션으로 적용합니다. 캔들 값 대조 후 새 API·Batch를 활성화하고 15분 관찰을 통과하면
배치를 재개합니다. 전체 DB 백업은 수행하지 않으며 DB 커밋 후 구버전 복구는 금지합니다.
이후 일반 백엔드 배포와 API 롤백에서도 이미지에 적용된 마이그레이션 SQL이 보존됐는지 검사합니다.
