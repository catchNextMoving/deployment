# deployment

CatchNextTrading 온프레미스 서버의 중앙 배포 저장소입니다.

이 저장소가 소유하는 범위:

- PostgreSQL + pgvector
- Spring Session/SSE용 Redis와 검색 멱등성용 Redis
- 호스트 Nginx 공개 라우팅과 Docker 내부 검색 gateway
- `weasel-api`, `analyize-server` Blue/Green 배포와 15분 관찰 후 이전 color 중지
- `web-front` 정적 파일 원자적 교체
- `weasel-batch` one-shot 실행과 socket activation 기반 수동 요청 처리
- Prometheus·Grafana·Loki·Alloy·Alertmanager·PMM 상시 모니터링과 보관 정책
- GitHub Actions self-hosted runner 기반 중앙 배포

서비스 소스 저장소를 운영 서버에 clone할 필요는 없습니다. 각 서비스의 릴리스 Workflow가 annotated
SemVer 태그와 linux/amd64 GHCR 이미지를 만들고 이 저장소의 `deploy-service.yml`을 호출합니다. 서버는
전달받은 digest로 고정된 이미지만 배포합니다.

## 서버 초기 구성

Ubuntu와 Docker 설치, 배포 저장소 clone, 운영자 계정의 `gh auth login`을 마친 뒤 다음 순서로 실행합니다.

```bash
sudo bash /home/wcwdfu/deployment/scripts/install-actions-runner.sh
sudo bash /home/wcwdfu/deployment/scripts/bootstrap-runtime.sh
sudo bash /home/wcwdfu/deployment/scripts/start-infra.sh
```

첫 명령은 `cnt-auto-deploy` 전용 계정과 GitHub Actions self-hosted runner systemd 서비스를
구성합니다. 두 번째 명령은 호스트 Nginx, 런타임 디렉터리, batch systemd 단위와 로컬 환경파일을
설치합니다. PostgreSQL과 두 Redis의 비밀번호는 무작위로 생성되어 `/etc/catchnexttrading`에만
저장됩니다. 세 번째 명령은 PostgreSQL, 두 Redis와 Docker 내부 검색 gateway를 시작합니다.

외부 서비스 키를 입력한 뒤 전체 자동배포를 활성화합니다.

```bash
sudoedit /etc/catchnexttrading/weasel.env
sudoedit /etc/catchnexttrading/analyize.env
sudo bash /home/wcwdfu/deployment/scripts/enable-deployment.sh
```

활성화 전 중앙 요청은 실제 배포하지 않고 서비스별 최신 pending 요청만 기록합니다. 활성화 후에는
해당 중앙 Workflow를 다시 실행해야 하며 pending 요청은 자동 재생되지 않습니다.

애플리케이션의 호스트 내부 진입점은 `127.0.0.1:18080`입니다. API 컨테이너는
`catchnext-internal` 네트워크의 `http://search-gateway:8000`을 통해 활성 검색서버 color에 접근하며,
검색 요청은 호스트 방화벽을 통과하지 않습니다. Let’s Encrypt 인증서가 있으면 bootstrap이
`nginx/catchnexttrading-tls.conf`를 선택해 `https://catchnexttrading.com`을 제공하고, HTTP와
`www` 요청은 대표 HTTPS 주소로 보냅니다. 인증서가 없는 새 서버에서는 ACME challenge와 상태 확인만
허용하는 HTTP 준비 설정을 선택합니다. 자동 일일 배치 timer는 실행 시각을 확정하기 전까지 활성화하지
않습니다.

운영 모니터링 설치와 버전 전환은 [운영 모니터링](docs/monitoring.md)을 따릅니다.
현황의 API·검색서버 카드는 블루·그린의 현재 수집 상태를 표시하며, 종료된 슬롯은 `연결 끊김`으로 표시합니다.

실제 사용자 검색과 SSE 재연결을 포함한 반복 검증은
[검색 Blue/Green 배포 연속성 검증](docs/search-deployment-continuity.md)을 따릅니다.

자세한 연결 순서와 운영 방법은 [운영 준비 절차](docs/operations.md), 설계 원칙은
[배포 아키텍처](docs/deployment-architecture.md), 공개 API 보호 정책은
[Nginx API 요청 제한](docs/nginx-rate-limits.md)을 참고합니다.

DB 변경으로 점검 배포가 필요한 백엔드 릴리스는 [점검 릴리스 준비](docs/backend-maintenance-release.md)를 따릅니다.
보류 장치를 먼저 켜면 메인서버 PR 병합 후에도 이미지 확보까지만 수행합니다. 전용 점검 Workflow에서
DB 이전, 새 버전 검증, 공개·배치 재개와 장기봉 보충을 차례대로 실행합니다.
