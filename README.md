# 컴퓨터가 알아서 자기 상태를 점검하게 만들기

Ubuntu 서버에 접속 보안, 방화벽, 권한 체계를 구성하고 앱을 실행한 뒤, `monitor.sh`와 cron으로 1분마다 상태를 기록했습니다.

## 1. 실습 환경

| 항목 | 내용 |
|---|---|
| 호스트 | macOS (Apple Silicon) |
| 가상 머신 | Multipass, `agent-server` |
| OS | Ubuntu 22.04.5 LTS (`aarch64`) |
| 실행 앱 | `agent-app-linux-arm64` |

흐름: 접속 보안 → 방화벽 → 계정/권한 → 앱 실행 → 관제 → 자동화

## 2. SSH 설정

기본 포트를 노리는 자동 공격을 줄이고, 전권 계정인 root의 원격 로그인을 막았습니다. 포트를 바꾸기 전에 SSH 키를 등록했습니다.

```bash
sudo cp -n /etc/ssh/sshd_config /etc/ssh/sshd_config.bak
sudo sed -i -E 's/^#?Port .*/Port 20022/' /etc/ssh/sshd_config
sudo sed -i -E 's/^#?PermitRootLogin .*/PermitRootLogin no/' /etc/ssh/sshd_config
sudo sshd -t
sudo systemctl restart ssh

sudo sshd -T | grep -E '^(port|permitrootlogin) '
sudo ss -tulnp | grep sshd
```

![SSH 설정 확인](images/01-ssh.png)

## 3. 방화벽 (UFW)

들어오는 연결은 기본 차단하고 SSH(20022)와 앱(15034)만 허용했습니다.

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 20022/tcp
sudo ufw allow 15034/tcp
sudo ufw enable
sudo ufw status verbose
```

![방화벽 확인](images/02-ufw.png)

## 4. 계정, 그룹, 권한

| 계정 | 역할 | agent-common | agent-core |
|---|---|---|---|
| agent-admin | 운영, cron 실행 | O | O |
| agent-dev | 개발, 스크립트 소유 | O | O |
| agent-test | QA | O | X |

```bash
sudo groupadd agent-common
sudo groupadd agent-core
sudo useradd -m -s /bin/bash agent-admin
sudo useradd -m -s /bin/bash agent-dev
sudo useradd -m -s /bin/bash agent-test
sudo usermod -aG agent-common,agent-core agent-admin
sudo usermod -aG agent-common,agent-core agent-dev
sudo usermod -aG agent-common agent-test

sudo apt update && sudo apt install -y acl
APP=/home/agent-admin/agent-app
sudo setfacl -m g:agent-common:--x /home/agent-admin
sudo install -d -o agent-admin -g agent-common -m 750 $APP
sudo install -d -o agent-admin -g agent-common -m 2770 $APP/upload_files
sudo install -d -o agent-admin -g agent-core -m 2770 $APP/api_keys
sudo install -d -o agent-dev -g agent-core -m 750 $APP/bin
sudo install -d -o agent-admin -g agent-core -m 2770 /var/log/agent-app
sudo setfacl -d -m g:agent-common:rwx $APP/upload_files
sudo setfacl -d -m g:agent-core:rwx $APP/api_keys /var/log/agent-app
```

공유 폴더(`upload_files`)와 보안 폴더(`api_keys`, 로그)를 분리해 필요한 사람만 접근하게 했습니다. `agent-test`는 업로드 폴더에 파일을 만들 수 있지만, 키 폴더는 `Permission denied`로 차단됩니다.

![계정과 디렉토리 권한](images/03-permission.png)
![ACL과 차단 확인](images/04-acl.png)

## 5. 앱 실행 환경

앱 파일을 `scp`로 서버에 옮긴 뒤 배치했습니다.

```bash
# 맥에서 실행
scp -P 20022 ~/Downloads/agent-app/agent-app-linux-arm64 ubuntu@<서버 IP>:/tmp/

# 서버에서 실행
APP=/home/agent-admin/agent-app
sudo install -o agent-admin -g agent-core -m 750 /tmp/agent-app-linux-arm64 $APP/
echo 'agent_api_key_test' | sudo -u agent-admin tee $APP/api_keys/t_secret.key
sudo -u agent-admin cp $APP/api_keys/t_secret.key $APP/api_keys/secret.key
sudo chmod 660 $APP/api_keys/t_secret.key $APP/api_keys/secret.key
```

환경 변수 (`$AGENT_HOME/agent.env`)

```bash
export AGENT_HOME=/home/agent-admin/agent-app
export AGENT_PORT=15034
export AGENT_UPLOAD_DIR=$AGENT_HOME/upload_files
export AGENT_KEY_PATH=$AGENT_HOME/api_keys
export AGENT_LOG_DIR=/var/log/agent-app
```

root가 아닌 `agent-admin`으로 실행했습니다.

```bash
sudo -iu agent-admin
source ~/agent-app/agent.env
cd $AGENT_HOME
./agent-app-linux-arm64
```

![Agent READY](images/05-ready.png)

### 문제 해결: 과제 명세와 앱의 차이

| 오류 메시지 | 조치 |
|---|---|
| `Key Path Mismatch` | `AGENT_KEY_PATH`를 파일이 아닌 `api_keys` 폴더로 변경 |
| `Missing File: secret.key` | 명세의 `t_secret.key`를 `secret.key`로 복사 |

## 6. 관제 스크립트 (monitor.sh)

경로는 `$AGENT_HOME/bin/monitor.sh`, 소유는 `agent-dev:agent-core`, 권한은 `750`입니다. 소스는 [monitor.sh](monitor.sh)에 있습니다.

| 기능 | 방법 |
|---|---|
| 프로세스, 포트 확인 (실패 시 `exit 1`) | `pgrep`, `ss` |
| 방화벽 설정 확인 (경고만) | `/etc/ufw/ufw.conf`의 `ENABLED` 값 |
| CPU, 메모리, 디스크 | `/proc/stat`, `free`, `df` |
| 임계값 경고 | CPU 20%, MEM 10%, DISK 80% 초과 |
| 로그 회전 | 약 10MB마다, 현재 파일 포함 최대 10개 |

```bash
M=/home/agent-admin/agent-app/bin/monitor.sh
sudo chown agent-dev:agent-core $M
sudo chmod 750 $M
sudo -u agent-admin $M
```

![monitor.sh 실행 결과](images/06-monitor.png)

## 7. 자동 실행 (cron)

```bash
echo '* * * * * /home/agent-admin/agent-app/bin/monitor.sh >/dev/null 2>&1' | sudo crontab -u agent-admin -
sudo crontab -u agent-admin -l
sudo tail -n 5 /var/log/agent-app/monitor.log
```

1분 간격으로 로그가 쌓이는 것을 확인했습니다.

```
[2026-12-26 21:33:02] PID:3293 CPU:3.3% MEM:18.4% DISK_USED:20%
[2026-12-26 21:34:03] PID:3293 CPU:5.5% MEM:27.6% DISK_USED:20%
[2026-12-26 21:35:02] PID:3293 CPU:2.0% MEM:17.8% DISK_USED:20%
[2026-12-26 21:36:02] PID:3293 CPU:2.9% MEM:25.4% DISK_USED:20%
[2026-12-26 21:37:02] PID:3293 CPU:3.0% MEM:21.8% DISK_USED:20%
```

![cron 자동 실행](images/07-cron.png)

## 8. 배운 점

- **환경 변수**: 실행 조건을 고정하면 누가 실행해도 같은 경로와 포트를 사용합니다.
- **cron**: 사람이 보고 있지 않아도 기록이 남아 장애 전후를 추적할 수 있습니다.
- **로그 회전**: 로그가 디스크를 가득 채워 서비스가 멈추는 것을 막습니다.
