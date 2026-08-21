# 배포 아키텍처

## 목표 흐름

각 서비스 저장소의 `main` 브랜치 변경은 테스트와 이미지 빌드가 성공한 경우에만 온프레미스 배포를 요청합니다.

```text
service main merge
  -> test
  -> Docker image build
  -> GHCR push (commit SHA 또는 digest)
  -> deployment Workflow 호출
  -> inactive color 기동
  -> migration/health check
  -> Nginx 전환
  -> smoke test
  -> 이전 color 대기 또는 롤백
```

서비스 저장소의 빌드 Job은 GitHub-hosted runner에서 실행하고, 실제 배포 Job만 `deployment` 저장소 전용 self-hosted runner에서 실행합니다.

## 저장소 간 통신

서비스 저장소의 기본 `GITHUB_TOKEN`은 다른 저장소의 Workflow를 호출할 수 없습니다. 서비스 구성이 시작될 때 다음 방식으로 연결합니다.

1. `deployment` 저장소에 `workflow_dispatch` 입력을 받는 중앙 배포 Workflow를 둡니다.
2. 저장소 하나에만 설치되고 Actions 실행 권한만 가진 GitHub App을 만듭니다.
3. 각 서비스의 빌드 성공 Job이 짧게 유효한 GitHub App installation token을 발급받습니다.
4. `service`, `image digest`, `source commit`을 입력으로 중앙 Workflow를 호출합니다.

개인 계정에 종속되는 장기 PAT보다 저장소 범위와 수명을 제한할 수 있는 GitHub App을 기본안으로 사용합니다. GitHub App 구성은 서비스 Workflow를 추가할 때 함께 진행합니다.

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
- commit SHA 태그와 image digest 출력

서비스 저장소는 Nginx, 외부 포트, 운영 비밀값, Blue/Green 전환, 서버 SSH 정보를 소유하지 않습니다.

## Blue/Green 배포 원칙

- `blue`와 `green`은 애플리케이션 스택만 두 벌로 실행합니다.
- PostgreSQL과 영속 데이터는 한 벌을 공유합니다.
- 새 color가 정상 판정을 받기 전에는 Nginx를 전환하지 않습니다.
- 실패 시 현재 color를 유지하므로 서비스 중단이 없어야 합니다.
- 전환 성공 직후에도 이전 color를 잠시 보존해 빠른 롤백을 허용합니다.
- DB migration은 구버전과 신버전이 동시에 사용할 수 있도록 expand/contract 방식으로 작성합니다.
- 스케줄러와 배치 작업은 두 color에서 동시에 실행되지 않도록 별도 worker 또는 분산 락을 사용합니다.

## 자동배포 안전장치

- 배포 `concurrency`를 하나로 제한해 세 서비스 배포를 직렬화합니다.
- `latest` 대신 commit SHA 또는 digest를 사용합니다.
- health check와 smoke test 실패 시 트래픽을 전환하지 않습니다.
- 운영 비밀값은 Git에 저장하지 않고 서버 로컬 경로에서 읽습니다.
- self-hosted runner는 외부 pull request에서 실행하지 않습니다.
- 배포 기록에는 서비스명, source commit, image digest, 이전/신규 color를 남깁니다.
