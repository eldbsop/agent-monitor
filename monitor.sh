#!/bin/bash
export LC_ALL=C
LOG=/var/log/agent-app/monitor.log
MAX=$((10*1024*1024))

# 1. 상태 확인: 실패하면 종료
PID=$(pgrep -n -f 'agent-app-linux-(arm64|x86)$')
if [ -z "$PID" ]; then echo "[ERROR] process not running"; exit 1; fi
echo "[OK] process (PID: $PID)"

if ! ss -ltnH 'sport = :15034' | grep -q .; then echo "[ERROR] port 15034 not listening"; exit 1; fi
echo "[OK] port 15034"

# 2. 방화벽: 경고만
grep -q '^ENABLED=yes' /etc/ufw/ufw.conf || echo "[WARNING] firewall inactive"

# 3. 자원 수집
read_cpu() { read -r _ u n s i w q sq st _ < /proc/stat; TOTAL=$((u+n+s+i+w+q+sq+st)); IDLE=$((i+w)); }
read_cpu; T1=$TOTAL; I1=$IDLE
sleep 1
read_cpu
CPU=$(awk -v t=$((TOTAL-T1)) -v i=$((IDLE-I1)) 'BEGIN{printf "%.1f", (t-i)*100/t}')
MEM=$(free | awk '/^Mem:/ {printf "%.1f", ($2-$7)*100/$2}')
DISK=$(df -P / | awk 'NR==2 {sub("%","",$5); print $5}')
echo "CPU:$CPU% MEM:$MEM% DISK_USED:$DISK%"

# 4. 임계값 경고
over() { awk -v v="$1" -v l="$2" 'BEGIN{exit !(v>l)}'; }
over "$CPU" 20 && echo "[WARNING] CPU $CPU% > 20%"
over "$MEM" 10 && echo "[WARNING] MEM $MEM% > 10%"
over "$DISK" 80 && echo "[WARNING] DISK $DISK% > 80%"

# 5. 로그 회전: 현재 1개 + 과거 9개
if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -ge $((MAX-200)) ]; then
  for n in 8 7 6 5 4 3 2 1; do
    [ -f "$LOG.$n" ] && mv -f "$LOG.$n" "$LOG.$((n+1))"
  done
  mv -f "$LOG" "$LOG.1"
fi

# 6. 기록
echo "[$(date '+%F %T')] PID:$PID CPU:$CPU% MEM:$MEM% DISK_USED:$DISK%" >> "$LOG"
echo "[INFO] Log appended: $LOG"
