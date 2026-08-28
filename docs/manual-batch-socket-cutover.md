# 수동 배치 socket 전환

## 실행 구조

API 컨테이너는 `/run/catchnexttrading`을 read-only로 bind mount하고
`/run/catchnexttrading/manual-batch.sock`에 request ID와 개행만 전송합니다. 컨테이너 프로세스의
UID/GID는 `10001:10001`이며 호스트의 `catchnext-api` 그룹도 GID `10001`로 고정합니다. socket은
`root:catchnext-api`, `0660`으로 생성합니다. API에는 Docker socket,
호스트 systemd, sudo 권한을 제공하지 않습니다.

`catchnext-batch-manual-launcher.socket`은 별도 프로세스 없이 연결을 기다립니다. `Accept=yes`로 연결마다
`catchnext-batch-manual-launcher@.service`를 실행하며 handler는 다음 순서만 수행하고 종료합니다.

1. 최대 20바이트를 EOF까지 읽고 정규화된 `1..9223372036854775807`과 개행 한 개만 허용합니다.
2. DB에서 해당 ID가 `LAUNCH_REQUESTED`인지 한 번 확인합니다.
3. `systemctl --no-block start catchnext-batch-manual@<id>.service`가 요청을 수락하면 `STARTED`를 응답합니다.
4. 입력, DB 상태 또는 systemd 요청이 실패하면 `ERROR`를 응답합니다.

유휴 상태에는 연결별 service가 없고 DB 조회도 발생하지 않습니다. 자동 일일 배치는 기존
`catchnext-batch-daily.timer`와 `catchnext-batch-daily.service`를 그대로 사용합니다.

## 신규 서버

bootstrap과 중앙 배포 활성화 순서는 다음과 같습니다.

```bash
sudo bash /home/wcwdfu/deployment/scripts/bootstrap-runtime.sh
sudo bash /home/wcwdfu/deployment/scripts/start-infra.sh
sudo bash /home/wcwdfu/deployment/scripts/enable-deployment.sh
```

`enable-deployment.sh`는 수동 launcher socket만 enable/start하며 자동 일일 timer는 활성화하지 않습니다.

## 기존 운영 서버 무유실 전환

중앙 배포 저장소 변경과 Unix socket launcher가 포함된 weasel 릴리스가 모두 승인된 뒤 다음 순서를 지킵니다.

1. 변경 전 상태를 기록합니다.

   ```bash
   sudo systemctl status catchnext-batch-queue.timer catchnext-batch-queue.service --no-pager
   sudo systemctl list-timers --all --no-pager | grep catchnext-batch
   docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | grep -E 'weasel-api|catchnext-postgres'
   ```

2. socket, API 환경값과 다음 API 컨테이너의 mount를 먼저 준비합니다. 이 단계는 기존 queue timer를
   중지하거나 제거하지 않습니다.

   ```bash
   sudo bash /home/wcwdfu/deployment/scripts/prepare-manual-batch-socket.sh
   sudo systemctl status catchnext-batch-manual-launcher.socket --no-pager
   sudo stat -c '%U:%g %a %n' /run/catchnexttrading/manual-batch.sock
   ```

3. Unix socket launcher가 포함된 `weasel-api` digest를 중앙 Workflow로 배포합니다. 같은 digest를 한 번 더
   배포해 blue와 green을 모두 새 Compose와 이미지로 재생성합니다. 각 배포의 15분 관찰이 끝나면 직전
   color는 stopped 상태로 보존되므로, 두 번째 배포 뒤에는 최신 color 하나만 실행됩니다. mount와 환경을 확인합니다.

   ```bash
   for color in blue green; do
     docker inspect "weasel-api-${color}" | jq -e '
       .[0] as $container
       | any($container.Mounts[];
           .Source == "/run/catchnexttrading"
           and .Destination == "/run/catchnexttrading"
           and .RW == false)
       and ($container.Config.Env | index("ADMIN_BATCH_MANUAL_LAUNCHER_MODE=unix-socket") != null)
     '
   done
   ```

4. 어드민에서 수동 요청 한 건을 만들고 POST 응답의 request ID를 기록합니다. 수 초 안에 해당 service와
   one-shot 컨테이너가 시작되며 요청 상태가 `LAUNCH_REQUESTED`에서 `RUNNING` 이후 종결 상태로 이동하는지
   확인합니다.

   ```bash
   request_id=<어드민_POST_request_ID>
   sudo systemctl status "catchnext-batch-manual@${request_id}.service" --no-pager
   sudo journalctl -u 'catchnext-batch-manual-launcher@*' -u "catchnext-batch-manual@${request_id}.service" \
     --since '-10 minutes' --no-pager
   docker ps --filter label=io.catchnexttrading.role=one-shot-batch
   ```

5. 두 API color가 새 launcher를 사용하고 기존 `QUEUED`가 0일 때만 polling을 제거합니다. 스크립트가 이
   조건을 다시 검사하고 하나라도 맞지 않으면 변경 없이 중단합니다.

   ```bash
   sudo bash /home/wcwdfu/deployment/scripts/retire-manual-batch-queue.sh
   ```

## 최종 확인

```bash
sudo systemctl is-enabled catchnext-batch-manual-launcher.socket
sudo systemctl is-active catchnext-batch-manual-launcher.socket
sudo systemctl list-timers --all --no-pager | grep catchnext-batch
sudo systemctl status catchnext-batch-daily.timer --no-pager
test ! -e /etc/systemd/system/catchnext-batch-queue.timer
test ! -e /etc/systemd/system/catchnext-batch-queue.service
test ! -e /opt/catchnexttrading/runtime/scripts/dispatch-queued-batches.sh
```

`catchnext-batch-manual-launcher.socket`은 `enabled`, `active`여야 하고 수동 queue timer는 목록에 없어야
합니다. 자동 일일 timer의 기존 enable/disable 정책은 전환 전과 같아야 합니다. 잘못된 socket 입력,
없는 ID와 이미 완료된 ID는 `ERROR`이고 service를 시작하지 않아야 합니다. socket을 중지한 상태의 어드민
POST가 `LAUNCH_FAILED`가 되는지 확인한 뒤 socket을 즉시 다시 시작합니다.
