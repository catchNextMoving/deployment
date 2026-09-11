# 검색 Blue/Green 배포 연속성 검증

## 목적

readiness 확인만으로는 실제 사용자 검색, SSE 재연결, DB snapshot 복원과 진행 중 작업의 최종 상태를
검증할 수 없다. 이 검증은 운영 ingress를 통해 검색을 반복하면서 API 또는 검색서버 Blue/Green 배포를
실행하고, 트래픽 전환 전후의 요청을 `requestId` 단위로 판정한다.

현재 검색 실행 작업은 요청을 받은 API JVM의 `TaskExecutor`에 있다. 정상 배포에서는 이전 color를 15분
관찰 구간 동안 유지하므로 진행 중 검색이 완료될 수 있다. API 프로세스를 강제 종료한 작업을 다른 API가
이어받는 구조는 아니며, 해당 장애 주입은 정상 Blue/Green 검증과 분리한다.

## 검증 항목

- 동일한 `WEASEL_SESSION`으로 배포 전후 `/api/v1/auth/me`가 같은 계정을 반환한다.
- 두 thread의 SSE가 최초 `connected`, `snapshot`을 수신한다.
- 배포 전에 baseline 검색이 `SUCCEEDED`인지 확인하고, 실패하면 배포를 시작하지 않는다.
- 배포 중 두 thread에서 검색을 반복하고 모든 `requestId`와 서버의 `createdAt`·`completedAt`을 기록한다.
- 배포 스크립트가 라우팅 성공 직후 출력하는 epoch marker를 공개 upstream 전환 시점으로 기록한다.
- 전환 전에 수락되고 전환 후 종료된 검색이 최소 한 건 존재한다.
- 정상 배포에서 생성한 모든 검색이 `SUCCEEDED`로 끝난다.
- 전환 직후와 5분·10분 시점에 신규 검색을 접수해 15분 관찰 구간의 새 upstream을 확인한다.
- 이전 API 종료 시 `server-restarting`을 받고 새 API 연결에서 `snapshot`을 다시 받는다.
- 배포 완료 후 신규 검색도 `SUCCEEDED`로 끝난다.

## 실행 전 준비

테스트 계정의 `WEASEL_SESSION` 값은 저장소나 명령행에 넣지 않는다. 권한을 제한한 환경변수 또는 파일로
전달한다. USER 계정은 최근 60분 검색 횟수 제한을 사용하므로 직전 검색 이력을 확인하고 baseline 1회,
전환 전 최대 8회, 관찰 구간 3회, 배포 후 1회에 충분한 여유를 확보한다. ADMIN도 계정당 동시 검색
2개 제한은 적용된다.

테스트는 기본적으로 자체 생성한 합성 캔들 PNG를 사용한다. 실제 사용자 첨부파일을 fixture로 재사용하지
않는다. 실행기는 프런트엔드와 동일하게 공개 ping으로 `XSRF-TOKEN`을 먼저 발급받고 unsafe 요청마다
cookie와 `X-XSRF-TOKEN` header를 함께 전송한다. 생성한 thread는 검증이 끝나면 API로 soft delete한다.

## 실행

배포 명령은 `--` 뒤에 배열 인자로 전달한다. 셸 문자열을 평가하지 않는다.

```bash
export SEARCH_CONTINUITY_WEASEL_SESSION='<보호된 테스트 세션 값>'

python3 scripts/search_deployment_continuity.py \
  --service weasel-api \
  --report /tmp/search-deployment-continuity-report.json \
  -- \
  /opt/catchnexttrading/runtime/scripts/deploy-service.sh \
  weasel-api \
  'ghcr.io/catchnextmoving/weasel-api@sha256:<digest>' \
  catchNextMoving/main-server \
  '<source-sha>'
```

중앙 배포는 전환 후 15분 관찰을 수행하므로 기본 실행 제한은 25분이다. 실행기는 배포 출력을 그대로
보여주되 세션 값은 출력하지 않는다. 상세 결과는 JSON에 저장하며 실패 조건이 하나라도 있으면 종료 코드
1을 반환한다.

반복 가능한 운영 검증은 GitHub Actions의 `Verify search continuity during Blue Green deployment` 수동
Workflow를 사용한다. Workflow는 운영 상태 파일에서 현재 활성 이미지 digest와 source SHA를 검증해 읽고,
같은 이미지를 반대 color에 재배포한다. 따라서 새 릴리스나 이미지 빌드는 만들지 않는다.

GitHub `production` environment에 `SEARCH_CONTINUITY_WEASEL_SESSION` secret을 등록하고 실행 직전에
로그인으로 갱신한다. Spring Session 만료 뒤에는 재사용할 수 없다. secret은 명령행, 로그와 JSON artifact에
기록하지 않으며 배포 subprocess 환경에서도 제거한다.

기본 `base_url`은 공개 TLS·DNS·라우터까지 포함하는 `https://catchnexttrading.com`이다. 온프레미스 호스트가
공개 주소로 NAT loopback을 지원하지 않을 때만 `http://127.0.0.1:18080`을 대안으로 사용한다. 이 대안은
호스트 Nginx 이후의 애플리케이션 전환만 검증하며 공개 TLS·DNS·라우터 경로는 검증하지 않는다. 세션 cookie
유출을 막기 위해 실행기는 이 두 origin 외의 주소와 모든 HTTP redirect를 거부한다.

## 판정 경계

이 시나리오의 성공은 계획된 Blue/Green 전환에서 검색 접수, 완료와 SSE 복원이 유지됐다는 증거다.
다음 항목을 대신하지 않는다.

- `docker kill` 또는 전원 장애에서 진행 중 검색이 성공한다는 보장
- OpenAI 요청 수락 직후 search-idempotency Redis 완료 기록 전 crash의 exactly-once 보장
- 대규모 동시 사용자 처리량과 p95/p99 부하 한계
- 검색 결과의 유사도 품질 평가

`analyize-server` 전환에서 전환 전 생성·전환 후 완료된 요청은 전체 검색 파이프라인이 사용자 관점에서
지속됐다는 증거다. 단일 요청 내부의 어느 계산 단계가 어느 search color에서 수행됐는지를 직접 식별하는
증거는 아니며, 관찰 구간에 새로 접수한 검색으로 새 gateway 경로의 성공을 별도 확인한다.

강제 종료 검증에서는 성공률이 아니라 기존 execution lease와 복구 주기 안에 대상 요청이 `FAILED`로
확정되고 `PENDING` 또는 `RUNNING`으로 남지 않는지를 별도 판정한다.
