# 온프레미스 중앙 배포 운영 절차

## 확정된 서비스 방식

| 식별자 | 이미지 | 운영 방식 |
|---|---|---|
| `web-front` | `ghcr.io/catchnextmoving/web-front` | 이미지의 `/dist`를 release 디렉터리로 추출한 뒤 symlink 원자 교체 |
| `weasel-api` | `ghcr.io/catchnextmoving/weasel-api` | Blue/Green, readiness 성공 후 Nginx 전환 |
| `analyize-server` | `ghcr.io/catchnextmoving/analyize-server` | Blue/Green, readiness 성공 후 내부 Nginx 전환 |
| `weasel-batch` | `ghcr.io/catchnextmoving/weasel-batch` | 상시 실행하지 않고 systemd에서 one-shot 실행 |

PostgreSQL 18 + pgvector와 Redis 8.2 Extended 계열은 애플리케이션 color와 무관하게 한 벌만 운영합니다.
검색서버는 별도 `search_readonly` PostgreSQL 계정을 사용합니다. 현재 정책에 따라 자동 DB 백업은
구성하지 않습니다.

## 서버 경로

- `/etc/catchnexttrading/infra.env`: DB와 Redis 운영 비밀값
- `/etc/catchnexttrading/weasel.env`: API와 Batch 운영 환경
- `/etc/catchnexttrading/analyize.env`: 검색서버 운영 환경
- `/opt/catchnexttrading/runtime`: 중앙 Compose와 배포 스크립트
- `/opt/catchnexttrading/state`: 활성 color, 이미지 digest, pending 요청
- `/opt/catchnexttrading/frontend`: 프론트 정적 release
- `/opt/catchnexttrading/data`: 첨부파일과 배치 임시 데이터

환경파일은 Git에 커밋하지 않습니다.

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
- Nginx와 batch systemd 단위 설치
- runner에 Nginx 설정검사와 reload만 허용하는 sudoers 설치
- Ubuntu 기본 Nginx 공개 사이트 비활성화

`start-infra.sh`는 PostgreSQL+pgvector, 세션 Redis, 검색 Redis만 시작합니다. 데이터베이스와 Redis는
호스트 포트를 공개하지 않고 `catchnext-internal` Docker 네트워크에서만 접근할 수 있습니다.

## 2. 애플리케이션 비밀값

`/etc/catchnexttrading/weasel.env`의 다음 외부 값을 실제 운영값으로 교체해야 합니다.

- Google OAuth client ID/secret
- PortOne API/store/channel/webhook 값
- `IDENTITY_HASH_SECRET`
- 최종 공개 시 `FRONTEND_BASE_URL`

검색이 OpenAI를 사용하도록 정책을 바꿀 때만 `/etc/catchnexttrading/analyize.env`의
`OPENAI_API_KEY`와 backend 선택값을 바꿉니다. 현재 local OCR + heuristic 구성에서는 키가 없어도 됩니다.

## 3. GitHub App 연결

GitHub App은 `deployment` 저장소에만 설치하고 Actions 권한을 write로 둡니다. App ID와 private key는
각 소스 저장소에 다음 이름으로 등록합니다.

- Actions variable: `CNT_DEPLOY_APP_ID`
- Actions secret: `CNT_DEPLOY_APP_PRIVATE_KEY`

조직 무료 플랜의 private 저장소에서는 이 값을 각 저장소에 등록합니다.

대상 저장소:

- `catchNextMoving/web-front`
- `catchNextMoving/main-server`
- `catchNextMoving/analyize-server`

각 GHCR package가 최초 생성된 뒤 package 설정의 Actions access에서
`catchNextMoving/deployment` 저장소에 read 권한을 부여합니다. 중앙 Workflow의 `GITHUB_TOKEN`은 이
권한으로 private 이미지를 pull합니다.

## 4. 중앙 자동배포 활성화

```bash
sudo bash /home/wcwdfu/deployment/scripts/enable-deployment.sh
```

스크립트는 남아 있는 `change-me` 값을 거부하고, 공용 인프라 health를 확인한 뒤
`/opt/catchnexttrading/state/deployment-enabled` marker를 만듭니다. marker가 없을 때 들어온 중앙 배포
요청은 실제 컨테이너를 변경하지 않고 서비스별 최신 요청만 pending 상태로 기록합니다. 활성화 후 해당
Workflow를 다시 실행하면 됩니다.

## 5. 배포 동작

중앙 Workflow는 네 입력을 받습니다.

- `service`
- `image` (반드시 `@sha256:...` digest)
- `source_repository`
- `source_sha`

스크립트가 서비스별 허용 저장소와 이미지 이름을 대조하고 전체 배포 lock을 잡습니다.

API와 검색서버는 비활성 color를 새 digest로 기동하고 readiness를 최대 2분 확인합니다. 성공해야 Nginx
upstream을 원자적으로 바꾸고 reload합니다. 실패하면 기존 upstream을 유지합니다. 직전 color는 계속
실행되므로 다음 배포 전까지 빠른 롤백 기반으로 남습니다.

프론트는 실행 컨테이너로 서비스하지 않습니다. 이미지의 `/dist`를
`releases/<source_sha>-<image_digest>` 고유 경로에 추출하고 `index.html`을 확인한 뒤
`frontend/current` symlink만 원자적으로 바꿉니다. 동일 digest를 다시 배포하면 검증된 release를
재사용하며 현재 서비스 중인 release 디렉터리는 배포 과정에서 삭제하지 않습니다.

Batch 이미지는 활성 digest만 기록합니다. 어드민 API가 DB에 저장한 `QUEUED` 수동 요청은 30초 간격
systemd timer가 찾아 숫자 request ID만 one-shot 컨테이너에 전달합니다.

## 아직 활성화하지 않는 항목

- 외부 80/443 공개
- 도메인과 TLS 인증서
- 자동 일일 Binance batch timer
- PostgreSQL 자동 백업

자동 일일 배치 시간은 별도 결정 후 `catchnext-batch-daily.timer`의 `OnCalendar`를 확정하고
`systemctl enable --now catchnext-batch-daily.timer`로 활성화합니다.
