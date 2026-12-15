#!/bin/bash
# vpn-watchdog — сторож VPN. Запускается раз в минуту (vpn-watchdog.timer) и сам чинит то, что сломалось:
#   * не загружен модуль ядра -> пробует загрузить, без автоматического apt/DKMS;
#   * выключилась пересылка пакетов -> включает;
#   * упал интерфейс awg0 или слушает не тот порт -> перезапускает с увеличивающейся паузой;
#   * пропали правила iptables (их снёс ufw, docker, другой скрипт) -> ставит заново;
#   * сменился сетевой интерфейс выхода -> переписывает NAT;
#   * сменился внешний IP сервера -> пересобирает конфиги устройств под новый IP.
# Журнал: /var/log/vpn-watchdog.log

IFACE=awg0
LOG=/var/log/vpn-watchdog.log
SERVER=/etc/vpn/server.json
LOCK=/run/vpn-watchdog.lock

exec 9>"$LOCK"
flock -n 9 || exit 0

log() {
  echo "$(date '+%F %T') $*" >>"$LOG"; logger -t vpn-watchdog "$*"
  # В бота — то же сообщение не чаще раза в час (иначе повторяющийся сбой спамит каждую минуту).
  local key last
  key="/run/vpn-watchdog.sent.$(printf '%s' "$*" | md5sum | cut -c1-12)"
  last=$(stat -c %Y "$key" 2>/dev/null || echo 0)
  (( $(date +%s) - last < 3600 )) && return 0
  touch "$key"
  if [[ -x /usr/local/bin/vpn-bot && -f /etc/vpn/bot.env ]]; then
    (timeout 30 /usr/local/bin/vpn-bot notify "🛠 Сторож: $*" 9>&- >/dev/null 2>&1 &)
  fi
}
# Пауза между попытками: 60, 120, 240, 480, затем 900 секунд.
# /run очищается при загрузке, время берём монотонное.
counter() {
  local n
  n=$(cat "$1" 2>/dev/null)
  [[ $n =~ ^(0|[1-9][0-9]{0,11})$ ]] || n=0
  printf '%s\n' "$n"
}
retry_due() {
  local name=$1 now last n delay
  now=$(awk '{print int($1)}' /proc/uptime)
  last=$(counter "/run/vpn-watchdog.retry.$name")
  n=$(counter "/run/vpn-watchdog.count.$name")
  (( n > 5 )) && n=5
  delay=$((60 * (1 << (n > 0 ? n - 1 : 0))))
  (( delay > 900 )) && delay=900
  [[ ! -f /run/vpn-watchdog.retry.$name ]] || (( now - last >= delay )) || return 1
  printf '%s\n' "$now" >"/run/vpn-watchdog.retry.$name"
  printf '%s\n' "$((n < 5 ? n + 1 : 5))" >"/run/vpn-watchdog.count.$name"
}
retry_clear() {
  rm -f "/run/vpn-watchdog.retry.$1" "/run/vpn-watchdog.count.$1"
}
snapshot() {
  {
    printf '\n%s — %s\n' "$(date '+%F %T')" "$1"
    uptime
    ps -eo pid,comm,pcpu,pmem --sort=-pcpu | head -12
    cat /proc/pressure/cpu /proc/pressure/io 2>/dev/null
  } >>"$LOG"
}
# Отдельная диагностика зависаний ядра, без автоматической перезагрузки.
kernel_event=$(journalctl -k -b --since '10 minutes ago' --no-pager -o short-monotonic 2>/dev/null |
  grep -Ei 'soft lockup|hard lockup|rcu.*stall|blocked for more than' | tail -1)
if [[ -n $kernel_event ]]; then
  event_id=$(printf '%s' "$kernel_event" | sha256sum | cut -d' ' -f1)
  if [[ $(cat /run/vpn-watchdog.kernel-event 2>/dev/null) != "$event_id" ]]; then
    printf '%s\n' "$event_id" >/run/vpn-watchdog.kernel-event
    log "ядро сообщило о зависании — нужна проверка VPS; подробности в journalctl -k"
    snapshot "зависание ядра"
  fi
fi
jget() { python3 -c "import json,sys; print(json.load(open('$SERVER'))['$1'])"; }

[[ -f $SERVER ]] || exit 0

# Журнал не должен расти бесконечно.
if [[ -f $LOG ]] && (( $(stat -c %s "$LOG") > 1048576 )); then
  tail -n 2000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

# 1. Модуль ядра
if ! lsmod | grep -q '^amneziawg'; then
  retry_due module || exit 1
  if ! modprobe amneziawg 2>/dev/null; then
    log "модуль amneziawg не загружается (ядро $(uname -r)) — нужна ручная проверка dkms status; автоматическая сборка отключена"
    exit 1
  fi
fi

retry_clear module

# 2. Пересылка пакетов
if [[ "$(sysctl -n net.ipv4.ip_forward)" != 1 ]]; then
  sysctl -qw net.ipv4.ip_forward=1
  log "пересылка пакетов была выключена — включил"
fi

# 3. Интерфейс выхода в интернет
WAN_NOW="$(ip -4 route show default | awk '{print $5; exit}')"
if [[ -n "$WAN_NOW" && "$WAN_NOW" != "$(jget wan)" ]]; then
  log "интерфейс выхода сменился: $(jget wan) -> $WAN_NOW — обновляю NAT"
  /usr/local/bin/vpn init --wan "$WAN_NOW" >/dev/null 2>&1 && log "NAT обновлён"
fi

# 4. Интерфейс VPN
PORT="$(jget port)"
healthy() {
  ip link show "$IFACE" >/dev/null 2>&1 && [[ "$(awg show "$IFACE" listen-port 2>/dev/null)" == "$PORT" ]]
}
if ! healthy; then
  if retry_due awg; then
    log "VPN не работает — перезапускаю с ограничением частоты"
    snapshot "перед восстановлением AmneziaWG"
    systemctl restart "awg-quick@$IFACE" 2>>"$LOG"
    if healthy; then
      log "VPN снова работает"
      retry_clear awg
    fi
  fi
else
  retry_clear awg
fi

# 5. Правила iptables
if healthy; then
  if /usr/local/sbin/vpn-rules check; then
    retry_clear rules
  elif retry_due rules; then
    log "правила iptables пропали — ставлю заново"
    /usr/local/sbin/vpn-rules up 2>>"$LOG" && log "правила восстановлены"
  fi
fi

# 6. Внешний IP (раз в 10 минут, чтобы не дёргать сервисы). Если IP задан вручную (install.sh --ip),
#    есть файл /etc/vpn/ip-fixed и IP не трогаем.
if (( 10#$(date +%M) % 10 == 0 )); then
  [[ -f /etc/vpn/ip-fixed ]] || IP_NOW="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null)"
  if [[ "${IP_NOW:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$IP_NOW" != "$(jget ip)" ]]; then
    log "внешний IP сменился: $(jget ip) -> $IP_NOW — пересобираю конфиги устройств"
    /usr/local/bin/vpn init --ip "$IP_NOW" >>"$LOG" 2>&1
    log "ВНИМАНИЕ: новые конфиги в /root/vpn-configs — импортируйте их на устройства (если есть бот — он их пришлёт)"
  fi
  # Есть ли у самого сервера интернет (если нет — проблема у хостинга, а не у VPN).
  if ! ping -c 2 -W 3 -q 1.1.1.1 >/dev/null 2>&1 && ! ping -c 2 -W 3 -q 8.8.8.8 >/dev/null 2>&1; then
    log "две внешние цели не отвечают на ICMP — возможна проблема сети VPS (не доказательство отказа VPN)"
  fi
fi

# 7. Блокировка рекламы: если dnsmasq упал, у устройств с ней не открываются сайты — поднимаем.
if [[ -f /etc/vpn/adblock-on ]] && healthy; then
  if ss -lun | grep -q "10.8.0.1:53 "; then
    retry_clear dns
  elif retry_due dns; then
    log "DNS с блокировкой рекламы (dnsmasq) не работает — перезапускаю"
    systemctl restart dnsmasq 2>>"$LOG"
    sleep 2
    if ss -lun | grep -q "10.8.0.1:53 "; then
      retry_clear dns
      log "dnsmasq снова работает"
    fi
  fi
fi

# 8. TikTok через Cloudflare WARP (warp.sh): туннель поднят, WARP отвечает, список адресов свежий.
#    WARP не отвечает — убираем маршрут, чтобы TikTok шёл хотя бы с IP сервера, а не пропадал.
if [[ -f /etc/vpn/warp-on ]]; then
  if ! ip link show warp >/dev/null 2>&1; then
    if retry_due warp; then
      systemctl restart wg-quick@warp 2>>"$LOG"
      if ip link show warp >/dev/null 2>&1; then
        log "туннель WARP поднят; проверяю доступность"
      else
        log "туннель WARP не поднимается — повторю с паузой"
      fi
    fi
  fi
  if ip link show warp >/dev/null 2>&1 &&
     /usr/local/sbin/vpn-warp test 2>/dev/null | grep -q 'warp=on'; then
    rm -f /run/vpn-watchdog.warp-bad
    good=$(counter /run/vpn-watchdog.warp-good)
    (( good < 2 )) && good=$((good + 1))
    echo "$good" >/run/vpn-watchdog.warp-good
    if (( good >= 2 )); then
      retry_clear warp
      if ! /usr/local/sbin/vpn-warp check; then
        if retry_due warp-rules; then
          /usr/local/sbin/vpn-warp rules-up 2>>"$LOG" && log "WARP работает — маршруты восстановлены"
        fi
      else
        retry_clear warp-rules
        if (( 10#$(date +%M) % 10 == 5 )); then
          /usr/local/sbin/vpn-warp refresh 2>>"$LOG"
        fi
      fi
    fi
  else
    rm -f /run/vpn-watchdog.warp-good
    bad=$(counter /run/vpn-watchdog.warp-bad)
    (( bad < 3 )) && bad=$((bad + 1))
    echo "$bad" >/run/vpn-watchdog.warp-bad
    if (( bad >= 3 )) && ip route show table 7777 2>/dev/null | grep -q .; then
      if ip route flush table 7777; then
        log "WARP не отвечает три проверки подряд — временно используется IP сервера"
      fi
    fi
  fi
fi

# 9. Ресурсы сервера (как мониторинг в MOST): о проблеме, которая держится 2 проверки подряд, —
#    🔴 в бота; когда прошла — 🟢.
alert() {  # имя, 1/0 (плохо?), текст проблемы, текст «прошло»
  local f="/run/vpn-watchdog.alert.$1" n
  if [[ $2 == 1 ]]; then
    n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$f"
    if (( n == 2 )); then
      [[ $1 != cpu ]] || snapshot "высокая загрузка CPU"
      echo "$(date '+%F %T') 🔴 $3" >>"$LOG"
      [[ -x /usr/local/bin/vpn-bot && -f /etc/vpn/bot.env ]] && (timeout 30 /usr/local/bin/vpn-bot notify "🔴 $3" 9>&- >/dev/null 2>&1 &)
    fi
  elif [[ -f "$f" ]]; then
    if (( $(cat "$f") >= 2 )); then
      echo "$(date '+%F %T') 🟢 $4" >>"$LOG"
      [[ -x /usr/local/bin/vpn-bot && -f /etc/vpn/bot.env ]] && (timeout 30 /usr/local/bin/vpn-bot notify "🟢 $4" 9>&- >/dev/null 2>&1 &)
    fi
    rm -f "$f"
  fi
}
read -r _ u1 n1 s1 i1 w1 q1 sq1 _ </proc/stat; sleep 1; read -r _ u2 n2 s2 i2 w2 q2 sq2 _ </proc/stat
busy=$(( (u2 + n2 + s2 + q2 + sq2) - (u1 + n1 + s1 + q1 + sq1) )); idle=$(( (i2 + w2) - (i1 + w1) ))
CPU=$(( 100 * busy / (busy + idle > 0 ? busy + idle : 1) ))
MEM=$(awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END {printf "%d", 100 * (1 - a / t)}' /proc/meminfo)
DISK=$(df -P / | awk 'NR==2 {gsub("%", "", $5); print $5}')
alert cpu  $(( CPU >= 90 ))  "процессор сервера загружен на ${CPU}% — VPN может тормозить" "процессор снова в норме (${CPU}%)"
alert mem  $(( MEM >= 90 ))  "память сервера занята на ${MEM}%" "память снова в норме (${MEM}%)"
alert disk $(( DISK >= 90 )) "диск сервера заполнен на ${DISK}% — почистите место (журналы: journalctl --vacuum-size=100M)" "место на диске есть (${DISK}%)"
exit 0
