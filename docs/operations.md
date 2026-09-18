# 온프레미스 중앙 배포 운영 절차

## 확정된 서비스 방식

| 식별자 | 이미지 | 운영 방식 |
|---|---|---|
| `web-front` | `ghcr.io/catchnextmoving/web-front` | `/dist`를 source SHA와 image digest 고유 release로 추출한 뒤 symlink 원자 교체 |
| `weasel-api` | `ghcr.io/catchnextmoving/weasel-api` | Blue/Green, Nginx 전환 후 15분 관찰하고 이전 color 중지 |
| `analyize-server` | `ghcr.io/catchnextmoving/analyize-server` | Blue/Green, 내부 gateway 전환 후 15분 관찰하고 이전 color 중지 |
| `weasel-batch` | `ghcr.io/catchnextmoving/weasel-batch` | 상시 실행하지 않고 systemd에서 one-shot 실행 |

PostgreSQL 18 + pgvector와 Redis 8.2 Extended 계열은 애플리케이션 color와 무관하게 한 벌만 운영합니다.
검색서버는 별도 `search_readonly` PostgreSQL 계정을 사용합니다. 현재 정책에 따라 자동 DB 백업은
구성하지 않습니다.

## 서버 경로

- `/home/cnt-auto-deploy`: self-hosted runner 서비스 계정 홈
- `/opt/catchnexttrading/actions-runner`: GitHub Actions runner 설치 경로
- `/etc/catchnexttrading/infra.env`: DB와 Redis 운영 비밀값
- `/etc/catchnexttrading/weasel.env`: API와 Batch 운영 환경
- `/etc/catchnexttrading/analyize.env`: 검색서버 운영 환경
- `/opt/catchnexttrading/runtime`: 중앙 Compose와 배포 스크립트
- `/opt/catchnexttrading/state`: 활성 color, 이미지 digest, pending 요청
- `/opt/catchnexttrading/state/search-gateway`: 활성 검색 color를 가리키는 내부 gateway 설정
- `/opt/catchnexttrading/frontend`: 프론트 정적 release와 `current` symlink
- `/opt/catchnexttrading/data/attachments/chat`: 채팅 이미지 로컬 SSD 저장 경로
- `/opt/catchnexttrading/data/attachments/community`: 커뮤니티 이미지 로컬 SSD 저장 경로
- `/opt/catchnexttrading/data/binance`: Binance 배치 로컬 SSD 저장 경로

환경파일은 Git에 커밋하지 않습니다.

## 0. self-hosted runner

운영자 계정에서 GitHub CLI 로그인을 마친 뒤 runner를 설치합니다.

```bash
sudo bash /home/wcwdfu/deployment/scripts/install-actions-runner.sh
```

이 스크립트는 `cnt-auto-deploy` 시스템 계정을 만들고 `catchNextMoving/deployment` 저장소 전용
runner를 `wcwdfu-server-deploy-01` 이름과 `canect-onprem`, `deployment` label로 등록합니다. runner는
systemd 서비스로 시작되지만 물리 서버가 꺼져 있으면 GitHub에서 offline으로 표시되고 중앙 배포 Job은
서버가 다시 켜질 때까지 대기합니다.

## 1. 서버 bootstrap과 공용 인프라

```bash
sudo bash /home/wcwdfu/deployment/scripts/bootstrap-runtime.sh
sudo bash /home/wcwdfu/deployment/scripts/start-infra.sh
```

bootstrap은 다음 작업을 수행합니다.

- Nginx, curl, jq, OpenSSL 설치
- 런타임/상태/데이터 디렉터리 권한 설정
- PostgreSQL·Redis 비밀번호 자동 생성
- 검색용 PostgreSQL 읽기 전용 계정 초기화 스크립트 설치
- Nginx와 batch one-shot 및 수동 launcher socket systemd 단위 설치
- Nginx가 Docker보다 먼저 시작되지 않도록 systemd 시작 순서 설정
- runner에 Nginx 설정검사와 reload만 허용하는 sudoers 설치
- Ubuntu 기본 Nginx 공개 사이트 비활성화

`start-infra.sh`는 PostgreSQL+pgvector, 세션 Redis, 검색 Redis와 내부 검색 gateway를 시작합니다.
PostgreSQL은 운영자의 SSH tunnel 접속을 위해 호스트 loopback `127.0.0.1:15432`에만 바인딩합니다.
Redis와 내부 검색 gateway는 호스트 포트를 공개하지 않고 `catchnext-internal` Docker 네트워크에서만
접근할 수 있습니다. 새 PostgreSQL volume의 최초 초기화 때 pgvector extension과 `search_readonly`
계정을 만들고, 이후 기동에서도 pgvector extension 존재 여부를 다시 확인합니다.

PostgreSQL 컨테이너가 새로 생성되거나 재시작되면 기존 검색서버 connection pool에는 종료된 연결이
남을 수 있습니다. 중앙의 PostgreSQL 수명주기 스크립트는 배포 lock을 공유하고, PostgreSQL 세대 변경을
감지한 뒤 현재 활성 검색 color를 재시작합니다. 검색서버 직접 readiness와 내부 gateway 경유 readiness가
모두 성공해야 작업이 완료됩니다. 활성 검색 배포 상태가 아직 없으면 복구 단계는 건너뜁니다.

운영 중 `docker restart catchnext-postgres`를 단독으로 실행하지 않습니다. 불가피하게 중앙 스크립트 밖에서
PostgreSQL을 재시작했다면 DB가 healthy가 된 직후
`/opt/catchnexttrading/runtime/scripts/recover-search-after-postgres-restart.sh`를 실행해야 합니다. 이 복구는
운영 안전망이며, 검색서버 자체의 끊어진 pooled connection 폐기·재연결 처리를 대체하지 않습니다.

### 개발 PC pgAdmin 접속

PostgreSQL의 `15432` 포트는 loopback 전용이므로 공유기 포트포워딩이나 UFW 허용 규칙을 추가하지 않습니다.
개발 PC의 pgAdmin에서 서버를 등록할 때 다음 값을 사용합니다.

- Connection: host `127.0.0.1`, port `15432`, maintenance database `weasel`
- SSH Tunnel: tunnel host는 운영 서버의 SSH 주소, tunnel port `22`, username과 identity file은 운영자 SSH 계정
- Database username/password: `/etc/catchnexttrading/infra.env`의 `POSTGRES_USER`와 `POSTGRES_PASSWORD`

SSH tunnel 인증과 PostgreSQL 인증은 서로 별개입니다. 운영 DB를 단순 조회하는 용도라면 애플리케이션 계정
대신 별도 읽기 전용 PostgreSQL 계정을 발급합니다. 서버에서 `127.0.0.1:15432` 연결이 되더라도 외부
클라이언트는 SSH tunnel 없이는 이 포트에 접근할 수 없어야 합니다.

### 영속 데이터와 재부팅

- PostgreSQL과 두 Redis는 Docker named volume에 저장되고 `restart: unless-stopped`로 구성됩니다.
- 채팅·커뮤니티 이미지와 Binance 파일은 object storage 없이 `/opt/catchnexttrading/data` 아래 로컬 SSD에
  저장됩니다. 애플리케이션 컨테이너 UID/GID `10001:10001`만 쓰도록 bootstrap에서 권한을 설정합니다.
- 프론트 release와 `current` symlink도 `/opt/catchnexttrading/frontend`에 남습니다.
- runner와 Nginx는 systemd 서비스이고, Nginx는 Docker가 active가 된 뒤 시작됩니다. 중앙 배포 활성화
  후 수동 batch launcher socket도 재부팅 시 다시 시작됩니다. 연결이 없을 때 handler 프로세스와 DB 조회는
  발생하지 않습니다. 서버 기동 후 Docker, runner, Nginx와 launcher socket 상태를 확인합니다.
- 현재 PostgreSQL과 로컬 파일의 자동 백업은 구성하지 않았습니다. 디스크 고갈과 장치 장애는 별도
  모니터링·백업 정책을 결정하기 전까지 운영 위험으로 남습니다.

## 2. 애플리케이션 비밀값

`/etc/catchnexttrading/weasel.env`의 다음 외부 값을 실제 운영값으로 교체해야 합니다.

- Google OAuth client ID/secret
- PortOne API/store/channel/webhook 값
- `IDENTITY_HASH_SECRET`
- 최종 공개 시 `FRONTEND_BASE_URL`

검색이 OpenAI를 사용하도록 정책을 바꿀 때만 `/etc/catchnexttrading/analyize.env`의
`OPENAI_API_KEY`와 backend 선택값을 바꿉니다. 현재 local OCR + heuristic 구성에서는 키가 없어도 됩니다.
운영 `.env`, 토큰과 개인키는 Git에 커밋하지 않습니다.

## 3. GitHub App과 GHCR 연결

GitHub App은 `deployment` 저장소의 Actions 권한을 write로, `main-server` 저장소의 Contents 권한을
read로 두고 두 저장소에만 설치합니다. 현재 Workflow가 참조하는 Actions variable 이름은 저장소별로
다르므로 다음 이름을 그대로 사용합니다.

| 소스 저장소 | Actions variable | Actions secret |
|---|---|---|
| `catchNextMoving/main-server` | `CNT_DEPLOY_CLIENT_ID` | `CNT_DEPLOY_APP_PRIVATE_KEY` |
| `catchNextMoving/analyize-server` | `CNT_DEPLOY_CLIENT_ID` | `CNT_DEPLOY_APP_PRIVATE_KEY` |
| `catchNextMoving/web-front` | `CNT_DEPLOY_APP_CLIENT_ID` | `CNT_DEPLOY_APP_PRIVATE_KEY` |
| `catchNextMoving/deployment` | `CNT_DEPLOY_CLIENT_ID` | `CNT_DEPLOY_APP_PRIVATE_KEY` |

GitHub App token 발급은 `actions/create-github-app-token@v3`의 `client-id` 입력을 사용합니다. 기존
`app-id` 입력은 deprecated이므로 새 Workflow나 수정에서 다시 사용하지 않습니다. 위 variable 이름은
각 서비스의 `develop` Workflow에 반영된 현재 전환 규격이며 다음 릴리스 PR에 포함되어 `main`으로 이동합니다.

`deployment` 저장소에도 같은 App의 Client ID와 private key를 등록해야 합니다. 중앙 API 배포는 이
자격증명으로 `main-server` Contents read에만 한정된 짧은 수명 토큰을 만들고, 배포가 통과한 source SHA의
대시보드와 알림 규칙을 자동 적용합니다. 자격증명이 없거나 App이 `main-server`에 설치되지 않았다면
모니터링이 활성화된 API 배포는 컨테이너 전환 전에 실패합니다.

각 GHCR package가 최초 생성된 뒤 package 설정의 Actions access에서
`catchNextMoving/deployment` 저장소에 read 권한을 부여합니다.

- `ghcr.io/catchnextmoving/weasel-api`
- `ghcr.io/catchnextmoving/weasel-batch`
- `ghcr.io/catchnextmoving/analyize-server`
- `ghcr.io/catchnextmoving/web-front`

중앙 Workflow의 `GITHUB_TOKEN`은 이 package 권한으로 private 이미지를 pull합니다. 개인 PAT는 사용하지
않습니다.

## 4. 운영 릴리스 트리거

세 서비스 저장소는 `main` push 즉시 배포하지 않습니다. `develop → main` 릴리스 PR 제목을 다음 중
하나로 작성하고, PR 검사 통과 후 사용자가 **Create a merge commit** 방식으로 병합합니다.

- `release: vX.Y.Z`
- `release: vX.Y.Z-beta.N`

병합된 main commit에 annotated tag를 만들고 linux/amd64 이미지를 GHCR에 릴리스 태그와 source SHA
태그로 발행합니다. 중앙에는 SemVer 문자열이나 가변 태그를 전달하지 않고 다음 네 값만 전달합니다.

- `service`
- `image` (`ghcr.io/...@sha256:<digest>`)
- `source_repository`
- `source_sha` (태그가 가리키는 main merge commit의 40자리 SHA)

## 5. 중앙 자동배포 활성화

```bash
sudo bash /home/wcwdfu/deployment/scripts/enable-deployment.sh
```

스크립트는 남아 있는 `change-me` 값을 거부하고 공용 인프라 health를 확인한 뒤
`/opt/catchnexttrading/state/deployment-enabled` marker를 만듭니다. marker가 없을 때 들어온 중앙 배포
요청은 실제 컨테이너를 변경하지 않고 서비스별 최신 요청만 `state/pending`에 기록합니다.

pending 요청은 활성화 후 자동 실행되지 않습니다. GHCR package read 권한과 운영 비밀값을 준비하고
활성화한 다음 해당 중앙 Workflow를 다시 실행해야 합니다.

## 백엔드 DB 변경을 위한 점검 준비

구버전과 호환되지 않는 DB 변경은 [점검 릴리스 준비](backend-maintenance-release.md)에 따라
중앙 보류 장치를 먼저 켭니다. 보류 상태의 이미지 확보 성공은 운영 배포 성공을 의미하지 않습니다.
V34→V38은 **캔들 bigint 점검 전환** Workflow로 전체 DB 백업 없이 서비스 중지·단일 트랜잭션 이전·
값 대조·새 버전 전환을 수행합니다. 완료 후 일반 배포에서도 구버전 이미지 실행을 차단합니다.
DB 커밋 이후에는 기존 Blue/Green 구버전 자동 롤백 절차를 적용하지 않습니다.

## 6. 중앙 배포 동작

스크립트는 서비스별 허용 소스 저장소와 이미지 이름을 검증하고 전체 배포 lock을 잡습니다.

API와 검색서버는 비활성 color를 새 digest로 기동합니다. 자체 readiness는 최대 60회 시도하며 각 요청의
timeout은 3초, 시도 간 대기는 2초입니다. 검색서버는 성공 후 Docker 내부 gateway upstream을 새 color로
원자 교체하고 gateway 경유 readiness를 확인합니다. 실패하면 gateway 설정을 복구하고 target color를 내립니다.

API는 자체 readiness 성공 후 새 API 컨테이너 안에서 `http://search-gateway:8000/api/v1/health/readiness`를
최대 10회 확인합니다. 이 연결 검사가 성공해야 호스트 Nginx의 공개 API upstream을 전환합니다. 연결 검사나
Nginx reload가 실패하면 target color를 내리고 현재 공개 API를 유지합니다.

정상 전환 뒤에는 이전 color를 실행한 채 15분 동안 10초 간격으로 새 color readiness를 확인합니다. 검색서버는
내부 gateway 경유 readiness도 함께 확인합니다. 세 번 연속 실패하면 upstream을 이전 color로 자동 복구하고
실패한 새 color를 내리며 Workflow를 실패 처리합니다. 관찰을 통과하면 이전 color에 Compose의 graceful stop
시간과 동일한 종료 유예를 적용합니다. 이전 컨테이너와 image digest는 삭제하지 않고 다음 배포가 그 color를
교체할 때까지 보존합니다. 따라서 평상시에는 서비스별 활성 color 한 개만 실행됩니다. 15분 관찰 때문에 중앙
배포 Workflow 제한은 45분입니다.

### 관찰 종료 후 수동 롤백

관찰 종료 뒤 새 버전 장애가 확인되면 `deployment` 저장소 Actions에서
`Roll back production service` Workflow를 실행하고 `weasel-api` 또는 `analyize-server`를 선택합니다.
Workflow는 다음 순서로 동작합니다.

1. 서비스별 `previous.env`가 가리키는 중지된 이전 color와 image digest를 검증합니다.
2. 보존된 컨테이너를 재기동합니다. 컨테이너가 없으면 보존된 로컬 image digest와 현재 Compose로 재생성합니다.
3. 자체 readiness를 확인하고 API는 검색 gateway 연결, 검색서버는 gateway upstream 전환까지 검증합니다.
4. 트래픽 전환 성공 뒤 문제가 생긴 현재 color를 graceful stop하고 현재·이전 상태 기록을 서로 바꿉니다.

실행 중인 배포와 롤백은 같은 Actions `concurrency` 대기열과 서버 `flock`을 사용하므로 요청이 서로
취소되거나 동시에 상태를 바꾸지 않습니다.
이전 상태 파일이나 stopped 컨테이너를 운영자가 먼저 삭제하면 자동 재생성 또는 롤백이 실패할 수 있으므로,
다음 배포 전에는 수동으로 정리하지 않습니다. 롤백은 DB를 되돌리지 않으므로 migration은 이전 이미지와
호환되는 expand/contract 방식이어야 합니다.

프론트는 실행 컨테이너로 서비스하지 않습니다. 이미지의 `/dist`를
`releases/<source_sha>-<image_digest>` 고유 경로에 추출하고 `index.html`을 확인한 뒤
`frontend/current` symlink만 원자적으로 바꿉니다. 동일 digest를 다시 배포하면 검증된 release를
재사용하며 현재 서비스 중인 release 디렉터리는 배포 과정에서 삭제하지 않습니다. release 자동 정리는
아직 없으므로 현재 target을 확인하지 않은 수동 삭제는 금지합니다.

Batch 배포는 활성 digest만 기록합니다. 어드민 API는 DB에 요청을 `LAUNCH_REQUESTED`로 저장한 뒤 host
socket에 숫자 request ID 한 줄을 전달합니다. socket activation handler는 상태를 한 번 확인하고 기존
manual systemd template으로 one-shot 컨테이너를 시작합니다. 유휴 polling과 수동 queue timer는 없습니다.
기존 polling 서버는 [수동 배치 socket 전환 절차](manual-batch-socket-cutover.md)에 따라 새 API 검증과
잔여 `QUEUED=0` 확인 후에만 timer를 제거합니다.

API 배포가 15분 관찰을 통과하면 중앙 배포는 전달받은 `main-server` source SHA로 모니터링 release를
렌더링하고 Prometheus, Grafana, PMM Server, PostgreSQL exporter만 재생성합니다. 새 대시보드가 API로
조회되는 것까지 확인하며 실패하면 이전 모니터링 release와 컨테이너 구성을 복구합니다. 애플리케이션
전환은 이미 검증을 통과했으므로 유지하고 중앙 Workflow는 실패로 표시해 운영자가 원인을 확인하게 합니다.

### 기존 host-gateway 검색 경로 전환

기존 운영 서버는 다음 순서로 무중단 전환합니다.

1. 이 변경이 중앙 저장소 `main`에 병합된 뒤 현재 승인된 API image digest와 source SHA로 `weasel-api`
   중앙 배포 Workflow를 다시 실행합니다.
2. Workflow가 최신 런타임을 동기화하고 내부 gateway를 현재 활성 검색 color로 기동합니다. 새 API color는
   Compose가 주입한 `SEARCH_ENGINE_BASE_URL=http://search-gateway:8000`으로 gateway 연결을 확인한 뒤 공개됩니다.
3. API 컨테이너에서 gateway readiness와 실제 검색을 확인합니다. 기존 `/etc/catchnexttrading/weasel.env`의
   host-gateway 값은 Compose 환경변수가 우선하므로 전환을 막지 않습니다.
4. API 전환 성공 후에만 `sudo bash /home/wcwdfu/deployment/scripts/bootstrap-runtime.sh`를 다시 실행하여
   호스트 Nginx의 기존 `172.17.0.1:19000` listener를 제거합니다.

검색서버 이미지는 이 전환을 위해 다시 빌드할 필요가 없습니다. 이후 검색서버 배포부터 내부 gateway가 활성
color를 원자적으로 전환합니다. API 전환 전에 bootstrap을 먼저 다시 실행하면 기존 API의 검색 경로가 끊기므로
순서를 바꾸지 않습니다.

## 7. 내부 포트와 Nginx

| 용도 | 호스트 바인딩 | 공개 여부 |
|---|---|---|
| HTTP와 인증서 갱신 | `0.0.0.0:80`, `[::]:80` | ACME challenge 제공 후 대표 HTTPS 주소로 이동 |
| 공개 HTTPS | `0.0.0.0:443`, `[::]:443` | 프론트와 API 공개 |
| 프론트와 API 내부 진입점 | `127.0.0.1:18080` | 외부 비공개 |
| 검색 Blue/Green | `127.0.0.1:18000`, `127.0.0.1:18001` | 외부 비공개 |
| API Blue/Green | `127.0.0.1:18180`, `127.0.0.1:18181` | 외부 비공개 |
| API 컨테이너의 검색 접근 | `search-gateway:8000` | `catchnext-internal` 전용, 호스트 바인딩 없음 |
| PostgreSQL 관리 접속 | `127.0.0.1:15432` → 컨테이너 `5432` | SSH tunnel 전용, 외부 비공개 |
| PostgreSQL 애플리케이션 접속·Redis | `catchnext-internal` Docker network | 호스트 포트 없음 |

호스트 Nginx는 Ubuntu systemd 서비스로 실행하며 공개 HTTPS의 `/api`, `/oauth2`, `/login`을 활성 API
color로 전달하고 나머지 경로는 프론트 정적 파일로 제공합니다. 별도 Nginx 컨테이너인 `search-gateway`는
Docker 내부에서만 활성 검색 color를 라우팅합니다. 검색서버와 gateway는 외부에 직접 공개하지 않습니다.

개발 PC 부하 테스트의 IP 제한 예외는 중앙 저장소의
[`scripts/nginx-loadtest-exemption.py`](../scripts/nginx-loadtest-exemption.py)로 제어합니다.
[예외 on/off 및 이관 절차](nginx-loadtest-exemption.md)를 따르며, 예외가 켜진 상태에서는 배포나
Nginx 설정 적용을 실행하지 않습니다. 서비스 저장소의 예전 스크립트 복사본은 사용하지 않습니다.

bootstrap은 다음 인증서와 개인키가 모두 있을 때 TLS 설정을 설치합니다.

```text
/etc/letsencrypt/live/catchnexttrading.com/fullchain.pem
/etc/letsencrypt/live/catchnexttrading.com/privkey.pem
```

인증서가 없으면 TCP 80에서 ACME challenge와 `/deployment-health`만 응답하고 나머지는 503으로
차단하는 준비 설정을 설치합니다. 인증서가 있으면 TCP 80은 ACME challenge를 계속 제공하면서 모든 일반
요청을 대표 HTTPS 주소로 보냅니다.

## 8. 외부 공개와 TLS 준비

최초 외부 공개는 다음 순서로 진행합니다.

1. HTTP 준비 설정을 설치하고 UFW 및 공유기에서 TCP 80을 서버 `172.30.1.200`으로 연결합니다.
2. 가비아의 루트와 `www` A 레코드를 공인 IPv4 `39.26.103.69`로 변경합니다.
3. Certbot webroot 방식으로 두 도메인이 포함된 인증서를 발급합니다.
4. bootstrap을 다시 실행해 인증서를 참조하는 TLS 설정을 설치합니다.
5. UFW와 공유기에서 TCP 443을 서버 `172.30.1.200`으로 연결합니다.
6. Google OAuth 콜백과 `FRONTEND_BASE_URL`을 대표 HTTPS 주소로 변경합니다.
7. 외부 접속, HTTP/HTTPS 리다이렉트와 인증서 자동 갱신을 검증합니다.

TLS 설정 적용과 로컬 확인:

```bash
sudo bash /home/wcwdfu/deployment/scripts/bootstrap-runtime.sh
curl --insecure --resolve catchnexttrading.com:443:127.0.0.1 \
  https://catchnexttrading.com/deployment-health
```

정상 응답은 `ok`입니다. 로컬 확인 후 TCP 443 방화벽과 포트포워딩을 적용하고 외부에서 다시 검증합니다.

아직 활성화하지 않는 항목:

- 자동 일일 Binance batch timer
- PostgreSQL과 로컬 SSD 파일 자동 백업

목표 공개 주소는 `https://catchnexttrading.com`이며 `www.catchnexttrading.com`은 대표 주소로
리다이렉트합니다. 서버 내부 IP는 `172.30.1.200`이고, 2026-08-27에 확인한 공인 IPv4는
`39.26.103.69`이며 두 DNS A 레코드도 이 주소를 가리킵니다. 공인 IP가 고정 회선인지 공유기에서
확인해야 하며, 동적 IP라면 추후 DNS 자동 갱신 정책이 필요합니다. 검색서버, PostgreSQL과 Redis 포트는
외부에 공개하지 않습니다.

인증서 자동 갱신 검증:

```bash
sudo certbot renew --dry-run --run-deploy-hooks
systemctl list-timers --all | grep certbot
```

성공한 갱신 뒤에는 `/etc/letsencrypt/renewal-hooks/deploy/catchnexttrading-reload-nginx`가 Nginx 설정을
검사하고 reload하여 새 인증서를 적용합니다.

자동 일일 배치 시간은 별도 결정 후 `catchnext-batch-daily.timer`의 `OnCalendar`를 확정하고
`systemctl enable --now catchnext-batch-daily.timer`로 활성화합니다. 저장소의 현재 `03:00 Asia/Seoul`
값은 확정 전 제안값일 뿐입니다.

## 9. 인프라 버전 업그레이드 스크립트

`upgrade-infra-versions.sh`는 PostgreSQL 16과 Redis 7.4의 **빈 데이터**를 PostgreSQL 18과 Redis
8.2로 교체하기 위해 만든 일회성 안전 스크립트입니다. 사용자 테이블이나 Redis key가 있으면 중단하며,
성공 후에도 이전 volume은 명시적인 운영자 정리 전까지 rollback 용도로 보존합니다. 현재 기본 Compose는
`pgvector/pgvector:pg18`, `redis:8.2-alpine`과 별도의 18/8.2 volume 이름을 사용합니다.
