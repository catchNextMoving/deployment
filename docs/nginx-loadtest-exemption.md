# 부하 테스트용 Nginx IP 예외

`scripts/nginx-loadtest-exemption.py`는 서버 운영자가 sudo로 실행하는 임시 도구다.
명령이 실패하고 원본 복구 검사가 성공한 경우 예외 적용 성공이 아니다. 마지막 `Enabled` 메시지와 개발 PC 응답 헤더를 확인한다.
SSH에서 확인된 발생기 주소는 `172.30.1.9`이며, HTTP에서 실제 적용됐는지는 아래 응답 헤더로 확인해야 한다.

```bash
sudo python3 /opt/catchnexttrading/runtime/scripts/nginx-loadtest-exemption.py on --ip 172.30.1.9
sudo python3 /opt/catchnexttrading/runtime/scripts/nginx-loadtest-exemption.py status
sudo python3 /opt/catchnexttrading/runtime/scripts/nginx-loadtest-exemption.py off
# 선택 사항: 120분 후 자동 해제
sudo python3 /opt/catchnexttrading/runtime/scripts/nginx-loadtest-exemption.py on --ip 172.30.1.9 --minutes 120
```

적용은 실제 부하 실행 직전에 한다. **시간을 생략하면 자동 만료 없이 `off` 또는 서버 재부팅까지 유지한다.**
자동 만료가 필요할 때만 양수 `--minutes`를 지정한다. 기존 60분 상한은 없고, 지정된 경우에만
root 소유 복구 스크립트를 systemd timer로 실행한다. `on`은 예외 켜기(대상 IP 제한 제외), `off`는 예외 끄기(정상 제한 복원)다.
기존 `enable`/`disable`은 별칭이며 `enable`도 시간을 생략하면 수동 해제 방식이다.
동일 IP/시간 설정으로 `on`을 반복하면 변경하지 않고, 기존 만료 시각도 연장하지 않는다.
IP나 만료 방식을 바꿀 때는 먼저 `off`를 실행한다. 이미 정상 상태에서 `off`를 반복해도 안전하다.
이전 타이머와 복구 서비스는 새 예외를 만들기 전에 중지하며, 중지 실패 시 적용하지 않는다.
`status`는 디스크 설정 상태만 표시하므로 실제 적용은 응답 헤더로 확인한다. 종료 시 `off`는 운영자가 반드시 수행한다.
일반 API 제한만 정확한 `/32`에 대해 제외하고 OAuth 제한은 그대로 둔다. 나머지 IP는 기존 10 req/s, burst 20 제한을 유지한다.
기존 shared-memory zone의 key를 바꾸지 않고 임시 zone을 사용한다. 설정 검사 실패 시 원본을 복원한다.
IP 허용 규칙 자체는 `/run`에만 저장하므로 서버 재부팅 시 사라져 일반 IP 제한으로 돌아간다.
Nginx 1.28의 `geo`/`map` 내부 include는 wildcard를 처리하지 않으므로 사용하지 않는다.
`server`의 기본 플래그를 0으로 설정하고 일반 include로 임시 규칙을 읽는다. 규칙은 정확한
`$remote_addr`가 일치할 때 플래그만 1로 바꾸며 URL 변경이나 proxy 동작은 하지 않는다.
임시 디렉터리 전체가 없어도 설정 검사와 시작이 가능해야 한다. 검사 이미지는 운영과 같은
Nginx 1.28.3의 digest로 고정하며, `stable-alpine` 같은 가변 태그를 사용하지 않는다.
재부팅으로 허용 규칙이 사라졌다면 `off`로 남은 설정/상태를 정리한 후 다시 `on`한다.
동시 적용/복구는 파일 잠금으로 차단하며, 복구 중 reload가 실패해도 같은 명령으로 재시도할 수 있다.

개발 PC에서 도메인/TLS를 유지한 내부주소 연결의 응답 헤더 `X-Catchnext-Loadtest-Exempt: 1`을 확인한다.
0이면 중단하고 NAT 경로를 확인한다. X-Forwarded-For 위조로 예외를 만들지 않는다.
예외가 활성화된 동안 Nginx 수정·배포를 하지 않는다. 중간에 다른 변경이 생기면 복구 도구는
IP 허용 파일을 제거하고 현재 설정의 검사/reload를 시도하되, 원본으로 덮어쓰지 않고 운영자 조정을 요청한다.
설정 검사/reload 자체가 실패하면 실행 중인 Nginx에는 이전 설정이 남을 수 있으므로 로그와 응답 헤더를 확인해야 한다.

## 소유권과 서버 반영

이 도구와 Nginx 전용 테스트·CI는 중앙 `deployment` 저장소가 소유한다. 메인서버는 합성 계정 발급, 검색 API/SSE 부하 발생기와 검색 데이터 정리만 소유한다. 서비스 소스 저장소에서 호스트 Nginx 설정을 수정하지 않는다.

중앙 저장소 변경을 병합해도 운영 예외가 자동 활성화되지는 않는다. 검증한 중앙 저장소 checkout에서 기존 `scripts/sync-runtime.sh`를 실행하면 `scripts/` 전체가 런타임에 복사된다. 이 동기화는 다른 런타임 파일도 함께 복사하므로 승인된 중앙 revision에서 예외가 꺼진 상태로 수행한다. 새 애플리케이션 이미지를 만들 필요는 없다. 동기화 전에는 검증된 checkout의 `scripts/nginx-loadtest-exemption.py`를 직접 sudo로 실행할 수도 있다.

기존 도구에서 이관할 때 상태 경로 `/var/lib/catchnext-loadtest-nginx`, 규칙 경로 `/run/catchnext-loadtest-nginx`, systemd unit 이름은 유지한다. 이전 타이머 방식의 예외가 켜져 있으면 새 도구로 먼저 `off`한 후 `on`한다. 기존 root 전용 원본 snapshot이나 활성 상태 파일을 직접 삭제하지 않는다. 이전 홈 디렉터리 복사본을 새 도구와 번갈아 실행하지 않는다. 롤백은 새 도구의 `off`로 먼저 정상 제한을 복원한 뒤 수행한다.

이 도구는 TLS 운영 Nginx 설정의 헤더 anchor를 확인한다. 인증서 발급 전 HTTP 준비 설정은 적용 대상이 아니며 변경 없이 거부한다. `status`는 sudo가 필요하고 설정 조회만 수행한다. sudo 권한을 배포 runner에 추가하지 않는다.

## 자동 검사

`.github/workflows/nginx-loadtest-exemption.yml`은 GitHub-hosted runner의 격리 Nginx에서 정확한 IP 예외, 다른 IP 및 OAuth 제한, 복구, 재시작을 검사한다. 운영 서버·DB·사용자 세션은 사용하지 않는다. 테스트와 스크립트는 이 저장소의 실제 TLS 설정과도 호환성을 검사한다.

```bash
RUN_NGINX_DOCKER=yes python3 -B -m unittest discover -s tests -p 'test_nginx_loadtest_exemption.py' -v
```
