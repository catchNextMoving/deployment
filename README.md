# deployment

CatchNextTrading 온프레미스 서버의 배포 상태와 배포 자동화를 관리하는 저장소입니다.

- 서비스별 Docker 이미지 버전
- Docker Compose와 컨테이너 네트워크
- Nginx 및 Blue/Green 트래픽 전환
- 상태 확인, 롤백, GitHub Actions 배포

현재 단계에서는 self-hosted runner 연결 테스트만 제공합니다.

## Runner 설치

온프레미스 서버에서 실행합니다.

```bash
sudo bash /home/wcwdfu/deployment/scripts/install-actions-runner.sh
```

스크립트는 `cnt-auto-deploy` 전용 계정을 만들고 이 저장소 전용 runner를 systemd 서비스로 등록합니다. Docker 그룹은 사실상 root에 가까운 권한이므로 runner 범위를 조직 전체로 넓히지 않습니다.

설치 후 GitHub의 `Actions` 탭에서 `Self-hosted runner smoke test`를 실행합니다.

전체 설계와 서비스 계약은 [배포 아키텍처](docs/deployment-architecture.md)를 참고합니다.
