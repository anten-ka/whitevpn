#!/bin/bash
# ============================================================================
# apply_firewall.sh — единая точка применения/снятия правил защиты WhiteVPN
#
# Решает проблемы:
#   • восстановление ВСЕХ правил после перезагрузки (systemd: whitevpn-firewall)
#   • ipset создаётся до правил iptables (правильный порядок)
#   • whitelist-ipset (whitevpn_allow) с правилом ACCEPT ПЕРЕД блокировкой —
#     белый список работает независимо от агрегации блок-листов
#   • идемпотентность: повторный запуск не плодит дубликаты правил
#
# Команды:
#   up          — включить защиту (все правила + DNS)
#   down        — выключить защиту (снять правила, вернуть системный DNS)
#   boot        — вызов при загрузке: включить, только если защита не была
#                 выключена вручную (state-файл)
#   ensure-sets — создать ipset'ы, если их нет (+восстановить из /etc/ipset.rules)
#   save        — сохранить ipset'ы в /etc/ipset.rules (для восстановления)
#   status      — краткий статус
# ============================================================================

INSTALL_DIR="/opt/block-traffic"
CONFIG_DIR="/etc/block-ips"
STATE_FILE="${CONFIG_DIR}/protection_state"
ORIG_IPV6_FWD_FILE="${CONFIG_DIR}/orig_ipv6_forwarding"
IPSET_SAVE_FILE="/etc/ipset.rules"
BLOCK_SET="blocked_ips"
ALLOW_SET="whitevpn_allow"
ALLOW6_SET="whitevpn_allow6"
DOH_SET="whitevpn_doh"
FWD6_CHAIN="WHITEVPN_FWD6"
# Известные IP публичных DoH/DoT-резолверов (выделенные, не CDN — блок на 443/853
# безопасен). Без этого клиент обходит DNS-блокировку через DNS-over-HTTPS.
DOH_IPS="1.1.1.1 1.0.0.1 1.1.1.2 1.0.0.2 1.1.1.3 1.0.0.3 8.8.8.8 8.8.4.4 9.9.9.9 9.9.9.10 9.9.9.11 149.112.112.112 149.112.112.10 149.112.112.11 94.140.14.14 94.140.15.15 94.140.14.140 94.140.14.141 208.67.222.222 208.67.220.220 185.228.168.9 185.228.169.9 76.76.2.0 76.76.10.0 45.90.28.0 45.90.30.0 77.88.8.8 77.88.8.1 223.5.5.5 223.6.6.6"
DOCKER_RULES="${INSTALL_DIR}/docker_rules.sh"
DOCKER_CONFIG="${CONFIG_DIR}/docker_containers.conf"
LOG_PREFIX="WHITEVPN_BLOCK: "

log()     { echo -e "\033[34m[INFO]\033[0m $1"; }
success() { echo -e "\033[32m[OK]\033[0m $1"; }
warn()    { echo -e "\033[33m[!]\033[0m $1"; }
error()   { echo -e "\033[31m[ОШИБКА]\033[0m $1"; }

# --- ipset ------------------------------------------------------------

ensure_sets() {
  # Восстановление из сохранённого файла (после перезагрузки)
  if ! ipset list "$BLOCK_SET" -t &>/dev/null && [ -s "$IPSET_SAVE_FILE" ]; then
    ipset restore -exist -f "$IPSET_SAVE_FILE" 2>/dev/null \
      && success "ipset восстановлен из $IPSET_SAVE_FILE"
  fi
  ipset create "$BLOCK_SET" hash:net maxelem 2097152 -exist
  ipset create "$ALLOW_SET" hash:net maxelem 65536 -exist
  ipset create "$ALLOW6_SET" hash:net family inet6 maxelem 4096 -exist
  # DoH/DoT-резолверы
  ipset create "$DOH_SET" hash:ip maxelem 1024 -exist
  local dip
  for dip in $DOH_IPS; do ipset add "$DOH_SET" "$dip" -exist 2>/dev/null; done
}

save_sets() {
  ensure_sets
  {
    ipset save "$BLOCK_SET"
    ipset save "$ALLOW_SET"
    ipset save "$ALLOW6_SET"
    ipset save "$DOH_SET"
  } > "${IPSET_SAVE_FILE}.tmp" 2>/dev/null && mv "${IPSET_SAVE_FILE}.tmp" "$IPSET_SAVE_FILE"
  success "ipset сохранён в $IPSET_SAVE_FILE"
}

# --- iptables: OUTPUT (хост / 3x-ui / Xray) ----------------------------

# Приватные диапазоны — куда VPN-клиент (через Xray freedom, помеченный mark 255)
# не должен ходить: внутренняя сеть, панель на 127.0.0.1, метаданные облака.
XRAY_MARK=255
PRIVATE_NETS_HOST="127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10"
PRIVATE_NETS_HOST_REV="100.64.0.0/10 169.254.0.0/16 192.168.0.0/16 172.16.0.0/12 10.0.0.0/8 127.0.0.0/8"

host_rules_down() {
  local pnet
  while iptables -D OUTPUT -m mark --mark $XRAY_MARK -d 127.0.0.1 -p udp --dport 53 -j ACCEPT 2>/dev/null; do :; done
  while iptables -D OUTPUT -m mark --mark $XRAY_MARK -d 127.0.0.1 -p tcp --dport 53 -j ACCEPT 2>/dev/null; do :; done
  for pnet in $PRIVATE_NETS_HOST; do
    while iptables -D OUTPUT -m mark --mark $XRAY_MARK -d "$pnet" -j DROP 2>/dev/null; do :; done
  done
  while iptables -D OUTPUT -m set --match-set "$ALLOW_SET" dst -j ACCEPT 2>/dev/null; do :; done
  while iptables -D OUTPUT -m mark --mark $XRAY_MARK -p tcp --dport 853 -j DROP 2>/dev/null; do :; done
  while iptables -D OUTPUT -m mark --mark $XRAY_MARK -p udp --dport 853 -j DROP 2>/dev/null; do :; done
  while iptables -D OUTPUT -m mark --mark $XRAY_MARK -m set --match-set "$DOH_SET" dst -p tcp --dport 443 -j DROP 2>/dev/null; do :; done
  while iptables -D OUTPUT -m mark --mark $XRAY_MARK -m set --match-set "$DOH_SET" dst -p udp --dport 443 -j DROP 2>/dev/null; do :; done
  while iptables -D OUTPUT -m set --match-set "$BLOCK_SET" dst -m limit --limit 10/min -j LOG --log-prefix "$LOG_PREFIX" --log-level 4 2>/dev/null; do :; done
  while iptables -D OUTPUT -m set --match-set "$BLOCK_SET" dst -j LOG --log-prefix "$LOG_PREFIX" --log-level 4 2>/dev/null; do :; done
  while iptables -D OUTPUT -m set --match-set "$BLOCK_SET" dst -j DROP 2>/dev/null; do :; done
}

host_rules_up() {
  local pnet
  # Снимаем прежние правила (идемпотентность + исправление порядка после v0.9)
  host_rules_down
  # Вставляем в начало OUTPUT (-I OUTPUT 1) в обратном порядке, чтобы весь блок
  # стоял строго ВЫШЕ цепочек UFW (ufw-before-output / ufw-user-output):
  #   1) Xray mark 255 -> локальный Unbound 127.0.0.1:53 ACCEPT
  #   2) Xray mark 255 -> приватные сети SSRF DROP (выше whitevpn_allow!)
  #   3) whitevpn_allow -> ACCEPT
  #   4) Xray mark 255 -> DoT/DoQ (:853 tcp/udp) и DoH (:443 tcp/udp) DROP
  #   5) blocked_ips -> rate-limited LOG
  #   6) blocked_ips -> DROP
  iptables -I OUTPUT 1 -m set --match-set "$BLOCK_SET" dst -j DROP
  iptables -I OUTPUT 1 -m set --match-set "$BLOCK_SET" dst -m limit --limit 10/min -j LOG --log-prefix "$LOG_PREFIX" --log-level 4
  iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -m set --match-set "$DOH_SET" dst -p udp --dport 443 -j DROP
  iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -m set --match-set "$DOH_SET" dst -p tcp --dport 443 -j DROP
  iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -p udp --dport 853 -j DROP
  iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -p tcp --dport 853 -j DROP
  iptables -I OUTPUT 1 -m set --match-set "$ALLOW_SET" dst -j ACCEPT
  for pnet in $PRIVATE_NETS_HOST_REV; do
    iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -d "$pnet" -j DROP
  done
  iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -d 127.0.0.1 -p tcp --dport 53 -j ACCEPT
  iptables -I OUTPUT 1 -m mark --mark $XRAY_MARK -d 127.0.0.1 -p udp --dport 53 -j ACCEPT
}

# --- DNS --------------------------------------------------------------

dns_up() {
  systemctl start unbound 2>/dev/null
  systemctl enable unbound 2>/dev/null
  [ -L /etc/resolv.conf ] && rm -f /etc/resolv.conf
  echo "nameserver 127.0.0.1" > /etc/resolv.conf
}

dns_down() {
  systemctl stop unbound 2>/dev/null
  [ -L /etc/resolv.conf ] && rm -f /etc/resolv.conf
  printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > /etc/resolv.conf
}

# --- IPv6 ------------------------------------------------------------
# Проект фильтрует IPv4 (ipset hash:net v4, Unbound do-ip6 no). Чтобы трафик
# VPN-клиента не ушёл к заблокированному ресурсу по IPv6 мимо фильтра, сохраняем
# исходное значение net.ipv6.conf.all.forwarding и режем неразрешённый IPv6-форвард
# через отдельную цепочку WHITEVPN_FWD6 (с блокировкой SSRF-диапазонов и пропуском
# whitevpn_allow6). Хостовый IPv6 (INPUT/OUTPUT: SSH, 3X-UI, docker-proxy, K-3) НЕ трогаем.
ensure_accept_ra2() {
  sysctl -w net.ipv6.conf.all.accept_ra=2 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.conf.default.accept_ra=2 >/dev/null 2>&1 || true
  local p iface cur_ra
  for p in /proc/sys/net/ipv6/conf/*/accept_ra; do
    [ -f "$p" ] || continue
    iface=$(basename "$(dirname "$p")")
    case "$iface" in all|default|lo|docker*|br-*|veth*) continue ;; esac
    cur_ra=$(cat "$p" 2>/dev/null || echo 0)
    if [ "$cur_ra" = "1" ]; then
      sysctl -w "net.ipv6.conf.${iface}.accept_ra=2" >/dev/null 2>&1 || true
    fi
  done
}

cleanup_legacy_v09_ipv6() {
  if command -v ip6tables &>/dev/null; then
    while ip6tables -D FORWARD -j DROP 2>/dev/null; do :; done
    while ip6tables -D FORWARD -p ipv6-icmp -j ACCEPT 2>/dev/null; do :; done
    while ip6tables -D FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null; do :; done
  fi
}

ipv6_up() {
  mkdir -p "$CONFIG_DIR"
  local cur_fwd snap_fwd p6
  cur_fwd=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo 0)
  if [ ! -f "$ORIG_IPV6_FWD_FILE" ]; then
    snap_fwd="$cur_fwd"
    if [ "$cur_fwd" = "0" ]; then
      if (command -v ip6tables &>/dev/null && ip6tables -C FORWARD -j DROP 2>/dev/null) \
        || grep -Eh '^[[:space:]]*net\.ipv6\.conf\.all\.forwarding[[:space:]]*=[[:space:]]*1([[:space:]]|$|#)' /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null | grep -q '1'; then
        snap_fwd="1"
      fi
    fi
    echo "$snap_fwd" > "$ORIG_IPV6_FWD_FILE"
  fi
  if [ "$cur_fwd" = "1" ] || grep -qx '1' "$ORIG_IPV6_FWD_FILE" 2>/dev/null; then
    ensure_accept_ra2
  fi
  cleanup_legacy_v09_ipv6
  sysctl -w net.ipv6.conf.all.forwarding=0 >/dev/null 2>&1
  if command -v ip6tables &>/dev/null; then
    ipset create "$ALLOW6_SET" hash:net family inet6 maxelem 4096 -exist 2>/dev/null || true
    ip6tables -N "$FWD6_CHAIN" 2>/dev/null || true
    ip6tables -F "$FWD6_CHAIN"
    ip6tables -A "$FWD6_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ip6tables -A "$FWD6_CHAIN" -p ipv6-icmp -j ACCEPT
    for p6 in ::1/128 fc00::/7 fe80::/10; do
      ip6tables -A "$FWD6_CHAIN" -d "$p6" -j DROP
    done
    if ipset list "$ALLOW6_SET" -t &>/dev/null; then
      ip6tables -A "$FWD6_CHAIN" -m set --match-set "$ALLOW6_SET" dst -j ACCEPT
    fi
    ip6tables -A "$FWD6_CHAIN" -j DROP
    ip6tables -C FORWARD -j "$FWD6_CHAIN" 2>/dev/null || ip6tables -I FORWARD 1 -j "$FWD6_CHAIN"
  fi
}

ipv6_down() {
  cleanup_legacy_v09_ipv6
  if command -v ip6tables &>/dev/null; then
    while ip6tables -D FORWARD -j "$FWD6_CHAIN" 2>/dev/null; do :; done
    ip6tables -F "$FWD6_CHAIN" 2>/dev/null
    ip6tables -X "$FWD6_CHAIN" 2>/dev/null
  fi
  if [ -f "$ORIG_IPV6_FWD_FILE" ]; then
    local orig_fwd
    orig_fwd=$(tr -dc '01' < "$ORIG_IPV6_FWD_FILE" | head -c 1)
    if [ "$orig_fwd" = "1" ]; then
      ensure_accept_ra2
      sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1
    elif [ "$orig_fwd" = "0" ]; then
      sysctl -w net.ipv6.conf.all.forwarding=0 >/dev/null 2>&1
    fi
    rm -f "$ORIG_IPV6_FWD_FILE"
  fi
}

# --- Docker -----------------------------------------------------------

docker_up() {
  [ -x "$DOCKER_RULES" ] || return 0
  command -v docker &>/dev/null || return 0
  [ -s "$DOCKER_CONFIG" ] || return 0
  # Ждём docker daemon (при загрузке может стартовать позже)
  local i=0
  while ! docker info &>/dev/null; do
    sleep 2; ((i++)); [ "$i" -ge 15 ] && { error "Docker не отвечает, пропуск docker-правил"; return 1; }
  done
  # Ждём появления сконфигурированных контейнеров в docker ps (иначе на boot
  # правила не поставятся — контейнер ещё стартует). Таймаут 60с.
  local want running j=0
  want=$(grep -vE '^#|^$' "$DOCKER_CONFIG" | head -1)
  if [ -n "$want" ]; then
    while ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$want"; do
      sleep 3; ((j++)); [ "$j" -ge 20 ] && { warn "Контейнер '$want' не поднялся за 60с — правила поставлю, но проверь"; break; }
    done
  fi
  bash "$DOCKER_RULES" apply-ipt
}

docker_down() {
  [ -x "$DOCKER_RULES" ] || return 0
  command -v docker &>/dev/null || return 0
  bash "$DOCKER_RULES" remove-ipt
}

# --- Основные команды ---------------------------------------------------

fw_up() {
  mkdir -p "$CONFIG_DIR"
  ensure_sets
  host_rules_up
  ipv6_up
  dns_up
  docker_up
  echo "enabled" > "$STATE_FILE"
  success "Защита включена (OUTPUT + Docker + DNS)"
}

fw_down() {
  mkdir -p "$CONFIG_DIR"
  host_rules_down
  ipv6_down
  docker_down
  dns_down
  echo "disabled" > "$STATE_FILE"
  success "Защита выключена"
}

fw_boot() {
  if [ -f "$STATE_FILE" ] && grep -q "disabled" "$STATE_FILE" 2>/dev/null; then
    log "Защита была выключена вручную — правила при загрузке не применяются"
    return 0
  fi
  fw_up
}

fw_status() {
  local ok=1
  ipset list "$BLOCK_SET" -t &>/dev/null && echo "ipset $BLOCK_SET: есть ($(ipset list "$BLOCK_SET" -t 2>/dev/null | awk -F: '/Number of entries/{gsub(/ /,"",$2);print $2}') записей)" || { echo "ipset $BLOCK_SET: НЕТ"; ok=0; }
  ipset list "$ALLOW_SET" -t &>/dev/null && echo "ipset $ALLOW_SET: есть ($(ipset list "$ALLOW_SET" -t 2>/dev/null | awk -F: '/Number of entries/{gsub(/ /,"",$2);print $2}') записей)" || { echo "ipset $ALLOW_SET: НЕТ"; ok=0; }
  ipset list "$ALLOW6_SET" -t &>/dev/null && echo "ipset $ALLOW6_SET: есть ($(ipset list "$ALLOW6_SET" -t 2>/dev/null | awk -F: '/Number of entries/{gsub(/ /,"",$2);print $2}') записей)" || echo "ipset $ALLOW6_SET: НЕТ"
  iptables -C OUTPUT -m set --match-set "$ALLOW_SET" dst -j ACCEPT 2>/dev/null && echo "OUTPUT ACCEPT(whitelist): есть" || { echo "OUTPUT ACCEPT(whitelist): НЕТ"; ok=0; }
  iptables -C OUTPUT -m set --match-set "$BLOCK_SET" dst -j DROP 2>/dev/null && echo "OUTPUT DROP: есть" || { echo "OUTPUT DROP: НЕТ"; ok=0; }
  systemctl is-active --quiet unbound && echo "unbound: активен" || { echo "unbound: НЕ активен"; ok=0; }
  local v6fwd; v6fwd=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null)
  echo "IPv6-форвардинг: ${v6fwd:-?} (0=закрыт)"
  [ "$ok" = "1" ] && echo "СТАТУС: защита активна" || echo "СТАТУС: защита неактивна/частична"
  return 0
}

purge_sets() {
  host_rules_down
  ipv6_down
  docker_down
  ipset destroy "$BLOCK_SET" 2>/dev/null
  ipset destroy "$ALLOW_SET" 2>/dev/null
  ipset destroy "$ALLOW6_SET" 2>/dev/null
  ipset destroy "${BLOCK_SET}_tmp" 2>/dev/null
  ipset destroy "${ALLOW_SET}_tmp" 2>/dev/null
  ipset destroy "${ALLOW6_SET}_tmp" 2>/dev/null
  ipset destroy "$DOH_SET" 2>/dev/null
  rm -f "$IPSET_SAVE_FILE" "$ORIG_IPV6_FWD_FILE"
  success "ipset-наборы уничтожены"
}

case "${1:-}" in
  up)          fw_up ;;
  down)        fw_down ;;
  purge)       purge_sets ;;
  boot)        fw_boot ;;
  ensure-sets) ensure_sets ;;
  save)        save_sets ;;
  status)      fw_status ;;
  *) echo "Использование: $0 up|down|purge|boot|ensure-sets|save|status" ;;
esac
