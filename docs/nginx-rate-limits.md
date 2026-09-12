# Nginx API 요청 제한

호스트 Nginx는 백엔드의 사용자별 이용 정책과 별도로 공개 요청의 순간 폭주를 막는다.
정적 프론트, ACME challenge와 배포 상태 확인 경로에는 이 제한을 적용하지 않는다.

## 적용 정책

| 대상 | key | 제한 | 초과 응답 |
|---|---|---|---|
| `/api/`, `/oauth2/`, `/login/` | 클라이언트 IP | 평균 10 req/s, burst 20, nodelay | 429 |
| `/oauth2/authorization/` | 클라이언트 IP | 평균 10 req/min, burst 5, nodelay | 429 |

서버 전체 RPS 상한은 두지 않는다. 전체 상한은 실제 부하 시험으로 안정 처리량을 확인한 뒤 별도로 결정한다.
검색·이미지 분석 시작 요청도 Nginx 전용 제한을 추가하지 않는다. 검색 시작은 일반 채팅 메시지 API와 경로를
공유하고, 백엔드가 PostgreSQL의 `PENDING`, `RUNNING` 상태를 이용해 사용자당 동시 검색을 2개로
제한하기 때문이다. 계정별 검색 횟수와 SSE 연결 lease 정책은 메인서버가 소유하며, 최신 계약은
[메인서버의 인증·이용 정책](https://github.com/catchNextMoving/main-server/blob/main/DOCS/ko/auth/AUTH_AND_TRIAL_POLICY_ko.md)을 따른다.
이 정책을 IP 기반 Nginx 제한으로 대체하거나 이 문서에 중복 정의하지 않는다.

일반 API와 OAuth 제한은 동시에 평가된다. OAuth 로그인 시작 요청은 두 제한을 모두 만족해야 하며,
OAuth callback인 `/login/oauth2/code/`에는 일반 API 제한만 적용한다.

## SSE와 Redis의 역할

Redis Pub/Sub은 검색 상태 이벤트를 모든 API color에 전달한다. 실제 `SseEmitter` 목록은 각 API JVM의
메모리에 저장되며 계정별 연결 lease 관리 정책은 메인서버 소유다. 백엔드의 사용자당 2개 검색 제한은 SSE 연결 수가 아니라
서로 다른 thread에서 동시에 실행할 수 있는 검색 작업 수다.

Nginx는 공유 네트워크의 정상 사용자를 함께 차단할 수 있으므로 SSE 동시 연결을 IP별로 제한하지 않는다.
SSE 연결 시작 요청에는 일반 API 요청 속도 제한만 적용한다. 계정별 연결 제한과 그 복구 동작은
백엔드 계약을 따르며, 아래 개발 PC 예외가 이를 해제하지 않는다.

## 개발 PC 부하 테스트 예외

정확한 사설 IP 하나의 일반 API 제한만 `on`/`off`로 제어하는
[`scripts/nginx-loadtest-exemption.py`](../scripts/nginx-loadtest-exemption.py)와 관련 테스트는 이 저장소가 소유한다.
기본 자동 만료는 없으며 `off` 또는 재부팅까지 유지한다. OAuth와 계정별 검색 제한은 그대로다.
실행·이전 도구 이관·복구 절차는 [부하 테스트용 Nginx IP 예외](nginx-loadtest-exemption.md)를 따른다.
예외가 활성화된 상태에서 아래 설정 적용이나 배포를 실행하지 않는다.

## 운영 서버 적용

저장소 설정과 실제 `/etc/nginx` 설정의 차이를 없애고, 검사 실패 시 기존 설정으로 되돌리려면 다음 전용
스크립트를 root로 실행한다.

```bash
sudo bash /home/wcwdfu/deployment/scripts/apply-nginx-config.sh
```

스크립트는 인증서 존재 여부에 따라 HTTP 준비 설정 또는 TLS 설정을 선택한다. 새 설정을 설치한 뒤
`nginx -t`가 성공한 경우에만 graceful reload하고, 검사나 reload가 실패하면 기존 설정을 복원한다.
