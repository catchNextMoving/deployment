# deployment

CatchNextTrading 온프레미스 서버의 중앙 배포 저장소입니다.

이 저장소가 소유하는 범위:

- PostgreSQL + pgvector
- Spring Session/SSE용 Redis와 검색 멱등성용 Redis
- Nginx 라우팅
- `weasel-api`, `analyize-server` Blue/Green 배포
- `web-front` 정적 파일 원자적 교체
- `weasel-batch` one-shot 실행과 수동 요청 큐 처리
- GitHub Actions self-hosted runner 기반 중앙 배포

서비스 소스 저장소를 운영 서버에 clone할 필요는 없습니다. 각 서비스는 GHCR 이미지를 만들고 이 저장소의
`deploy-service.yml`을 호출하며, 서버는 digest로 고정된 이미지만 받아 배포합니다.

## 서버 초기 구성

```bash
sudo bash /home/wcwdfu/deployment/scripts/bootstrap-runtime.sh
sudo bash /home/wcwdfu/deployment/scripts/start-infra.sh
```

첫 명령은 Nginx와 런타임 디렉터리, systemd 단위, 로컬 환경파일을 설치합니다. PostgreSQL과 두 Redis의
비밀번호는 무작위로 생성되어 `/etc/catchnexttrading`에만 저장됩니다. 두 번째 명령은 공용 인프라만
시작합니다.

외부 서비스 키를 입력한 뒤 전체 자동배포를 활성화합니다.

```bash
sudoedit /etc/catchnexttrading/weasel.env
sudoedit /etc/catchnexttrading/analyize.env
sudo bash /home/wcwdfu/deployment/scripts/enable-deployment.sh
```

Nginx는 도메인·TLS·방화벽 정책을 결정하기 전까지 `127.0.0.1:18080`에만 열립니다. 자동 일일 배치
timer도 실행 시각을 확정하기 전까지 활성화하지 않습니다.

자세한 연결 순서와 운영 방법은 [운영 준비 절차](docs/operations.md), 설계 원칙은
[배포 아키텍처](docs/deployment-architecture.md)를 참고합니다.
