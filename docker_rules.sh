#!/bin/bash
# ============================================================================
# docker_rules.sh — управление iptables/DNS-блокировкой для Docker-контейнеров
# Часть проекта WhiteVPN (блокировка для Docker/AmneziaWG)
#
# Команды:
#   scan               — сканирование контейнеров (человекочитаемый вывод)
#   scan-json          — сканирование (JSON, для бота)
#   auto-setup         — автонастройка (интерактивно, с подтверждением)
#   auto-setup-confirm — автонастройка без подтверждения (для бота)
#   select             — выбрать контейнеры вручную (интерактивно)
#   list-containers    — список контейнеров (JSON)
#   select-by-name     — выбрать контейнеры по именам
#   enable             — включить блокировку
#   disable            — отключить блокировку
#   status             — статус блокировки
#   apply-ipt          — только iptables (+DNAT DNS)
#   remove-ipt         — убрать iptables (+DNAT DNS)
#   unbound-on         — настроить Unbound для Docker
#   unbound-off        — убрать Docker из Unbound
#   dns-on             — настроить DNS Docker-демона
#   dns-off            — вернуть DNS по умолчанию
#   cleanup            — полная очистка
# ============================================================================

DOCKER_CONFIG="/etc/block-ips/docker_containers.conf"
UNBOUND_CONF="/etc/unbound/unbound.conf"
IPSET_NAME="blocked_ips"
ALLOW_SET="whitevpn_allow"
DOH_SET="whitevpn_doh"
DOCKER_CHAIN="WHITEVPN_DOCKER"
DNS_NAT_CHAIN="WHITEVPN_DNS"
HOSTGUARD_CHAIN="WHITEVPN_HOSTGUARD"
DOH_IPS="1.1.1.1 1.0.0.1 1.1.1.2 1.0.0.2 1.1.1.3 1.0.0.3 8.8.8.8 8.8.4.4 9.9.9.9 9.9.9.10 9.9.9.11 149.112.112.112 149.112.112.10 149.112.112.11 94.140.14.14 94.140.15.15 94.140.14.140 94.140.14.141 208.67.222.222 208.67.220.220 185.228.168.9 185.228.169.9 76.76.2.0 76.76.10.0 45.90.28.0 45.90.30.0 77.88.8.8 77.88.8.1 223.5.5.5 223.6.6.6"
DAEMON_JSON="/etc/docker/daemon.json"
MARKER="# whitevpn-docker"
LOG_PREFIX="WHITEVPN_BLOCK: "
# Приватные/служебные диапазоны — VPN-клиент не должен достучаться до внутренней
# сети сервера (SSRF: панель, соседние контейнеры, облачные метаданные 169.254).
PRIVATE_NETS="127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10"
VERSION="0.10"

log()     { echo -e "\033[34m[INFO]\033[0m $1"; }
success() { echo -e "\033[32m[OK]\033[0m $1"; }
error()   { echo -e "\033[31m[ОШИБКА]\033[0m $1"; }
warn()    { echo -e "\033[33m[!]\033[0m $1"; }

check_docker() {
  if ! command -v docker &>/dev/null; then
    error "Docker не установлен."
    return 1
  fi
  if ! docker info &>/dev/null 2>&1; then
    error "Docker daemon не запущен."
    return 1
  fi
  return 0
}

get_network_subnet() {
  docker network inspect --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' "$1" 2>/dev/null \
    | grep -v ':' | grep -v '^$' | head -1
}

get_network_gateway() {
  docker network inspect --format '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' "$1" 2>/dev/null \
    | grep -v ':' | grep -v '^$' | head -1
}

get_docker_gateway() {
  local gateway
  gateway=$(docker network inspect bridge --format '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' 2>/dev/null | grep -v ':' | grep -v '^$' | head -1)
  if [ -z "$gateway" ]; then
    local first_net
    first_net=$(docker network ls --format '{{.Name}}' | grep -v "^none$\|^host$" | head -1)
    [ -n "$first_net" ] && gateway=$(docker network inspect "$first_net" --format '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' 2>/dev/null | grep -v ':' | grep -v '^$' | head -1)
  fi
  echo "$gateway"
}

# Список "subnet|gateway" для всех сетей выбранных контейнеров
get_configured_pairs() {
  [ -f "$DOCKER_CONFIG" ] || return
  local pairs=()
  while IFS= read -r container; do
    [ -z "$container" ] && continue
    [[ "$container" =~ ^# ]] && continue
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$container"; then
      local nets
      nets=$(docker inspect --format '{{range $net, $conf := .NetworkSettings.Networks}}{{$net}} {{end}}' "$container" 2>/dev/null)
      for net in $nets; do
        [ "$net" = "host" ] && continue
        local subnet gateway
        subnet=$(get_network_subnet "$net")
        gateway=$(get_network_gateway "$net")
        [ -z "$gateway" ] && gateway=$(get_docker_gateway)
        [ -n "$subnet" ] && [ -n "$gateway" ] && pairs+=("${subnet}|${gateway}")
      done
    fi
  done < "$DOCKER_CONFIG"
  [ ${#pairs[@]} -gt 0 ] && printf '%s\n' "${pairs[@]}" | sort -u
}

get_configured_subnets() {
  get_configured_pairs | cut -d'|' -f1 | sort -u
}

is_docker_protected() {
  iptables -C DOCKER-USER -j "$DOCKER_CHAIN" 2>/dev/null \
    && iptables -S "$DOCKER_CHAIN" 2>/dev/null | grep -q "$IPSET_NAME"
}

# --- Классификация контейнеров по образу ------------------------------

json_escape() {
  echo -n "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# Возвращает машинный тип: VPN | PANEL | OTHER
classify_container() {
  local lower_image
  lower_image=$(echo "$1" | tr '[:upper:]' '[:lower:]')
  case "$lower_image" in
    *amneziawg*|*amnezia*|*awg*)          echo "VPN" ;;
    *wireguard*|*wg-easy*|*wg-quick*)     echo "VPN" ;;
    *openvpn*)                            echo "VPN" ;;
    *outline*|*shadowbox*)                echo "VPN" ;;
    *softether*|*ipsec*|*strongswan*)     echo "VPN" ;;
    *3x-ui*|*x-ui*|*mhsanaei*)            echo "PANEL" ;;
    *xray*|*v2ray*|*sing-box*|*vless*)    echo "PANEL" ;;
    *)                                    echo "OTHER" ;;
  esac
}

type_label() {
  case "$1" in
    VPN)   echo "VPN" ;;
    PANEL) echo "Прокси-панель" ;;
    *)     echo "Другое" ;;
  esac
}

find_compose_file() {
  docker inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$1" 2>/dev/null | grep -v '^<no value>$' | head -1
}

patch_compose_dns() {
  local compose_file="$1"
  local gateway="$2"

  if [ ! -f "$compose_file" ]; then
    error "Файл не найден: $compose_file"
    return 1
  fi

  if grep -q "dns:" "$compose_file" 2>/dev/null; then
    if grep -q "$gateway" "$compose_file" 2>/dev/null; then
      log "DNS уже настроен в $compose_file"
      return 0
    fi
    warn "В $compose_file уже есть секция dns:, пропускаем (правьте вручную)"
    return 1
  fi

  cp "$compose_file" "${compose_file}.bak.$(date +%s)"

  local patch_out
  patch_out=$(GATEWAY="$gateway" COMPOSE_FILE="$compose_file" python3 << 'PYEOF'
import os, sys
gw = os.environ["GATEWAY"]
path = os.environ["COMPOSE_FILE"]
try:
    with open(path) as f:
        lines = f.readlines()
    result, added = [], False
    for line in lines:
        result.append(line)
        stripped = line.lstrip()
        if not added and (stripped.startswith('image:') or stripped.startswith('container_name:')):
            indent = len(line) - len(stripped)
            result.append(' ' * indent + 'dns:\n')
            result.append(' ' * indent + f'  - {gw}\n')
            added = True
    if added:
        with open(path, 'w') as f:
            f.writelines(result)
        print('OK')
    else:
        print('SKIP')
except Exception as e:
    print(f'ERROR:{e}', file=sys.stderr)
    sys.exit(1)
PYEOF
)
  [ "$patch_out" = "OK" ] && return 0
  return 1
}

verify_dns() {
  local container="$1"
  local test_result
  test_result=$(docker exec "$container" sh -c "nslookup google.com 2>/dev/null | head -1" 2>/dev/null)
  [ -n "$test_result" ] && return 0
  test_result=$(docker exec "$container" sh -c "getent hosts google.com 2>/dev/null" 2>/dev/null)
  [ -n "$test_result" ] && return 0
  return 1
}

restart_container() {
  local container="$1"
  local compose_file
  compose_file=$(find_compose_file "$container")

  if [ -n "$compose_file" ]; then
    local compose_dir
    compose_dir=$(dirname "$compose_file")
    log "Перезапускаю через docker-compose ($compose_dir)..."
    (cd "$compose_dir" && docker compose down && docker compose up -d) 2>/dev/null || \
    (cd "$compose_dir" && docker-compose down && docker-compose up -d) 2>/dev/null
  else
    log "Перезапускаю контейнер $container..."
    docker restart "$container" 2>/dev/null
  fi
}

# =======================================================================
# СКАНИРОВАНИЕ
# =======================================================================

scan_server() {
  check_docker || return 1

  local panel_found=""
  local panel_name=""
  local vpn_containers=()
  local other_containers=()

  echo ""
  echo -e "\033[36m--- Сканирование Docker-контейнеров ---------------\033[0m"
  echo ""

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local name image status ctype
    name=$(echo "$line" | cut -f1)
    image=$(echo "$line" | cut -f2)
    status=$(echo "$line" | cut -f3-)
    ctype=$(classify_container "$image")

    local protected="нет"
    if [ -f "$DOCKER_CONFIG" ] && grep -qx "$name" "$DOCKER_CONFIG" 2>/dev/null; then
      protected="да"
    fi

    local nets
    nets=$(docker inspect --format '{{range $net, $conf := .NetworkSettings.Networks}}{{$net}}({{$conf.IPAddress}}) {{end}}' "$name" 2>/dev/null)

    local compose
    compose=$(find_compose_file "$name" 2>/dev/null)
    [ -z "$compose" ] && compose="---"

    case "$ctype" in
      PANEL)
        panel_found="true"
        panel_name="$name"
        ;;
      VPN)
        vpn_containers+=("$name|$image|$ctype|$protected|$nets|$compose")
        ;;
      *)
        other_containers+=("$name|$image|$ctype|$protected|$nets|$compose")
        ;;
    esac
  done < <(docker ps --format $'{{.Names}}\t{{.Image}}\t{{.Status}}' | sort)

  if [ -n "$panel_found" ]; then
    success "Панель 3X-UI обнаружена (контейнер: $panel_name)"
  fi

  echo ""

  if [ ${#vpn_containers[@]} -gt 0 ]; then
    echo -e "  \033[1mVPN-контейнеры (рекомендуется защита):\033[0m"
    echo "  --------------------------------------------------"
    for entry in "${vpn_containers[@]}"; do
      IFS='|' read -r name image ctype protected nets compose <<< "$entry"
      if [ "$protected" = "да" ]; then
        echo -e "    \033[32m[OK]\033[0m $name ($image)"
      else
        echo -e "    \033[33m[!]\033[0m  $name ($image) — \033[33mне защищён\033[0m"
      fi
      echo "         Сети: $nets"
      [ "$compose" != "---" ] && echo "         Compose: $compose"
    done
    echo ""
  fi

  if [ ${#other_containers[@]} -gt 0 ]; then
    echo -e "  \033[1mПрочие контейнеры:\033[0m"
    echo "  --------------------------------------------------"
    for entry in "${other_containers[@]}"; do
      IFS='|' read -r name image ctype protected nets compose <<< "$entry"
      if [ "$protected" = "да" ]; then
        echo -e "    \033[32m[OK]\033[0m $name ($image) — $(type_label "$ctype")"
      else
        echo -e "    \033[90m[--]\033[0m $name ($image) — $(type_label "$ctype")"
      fi
    done
    echo ""
  fi

  if [ ${#vpn_containers[@]} -eq 0 ] && [ ${#other_containers[@]} -eq 0 ] && [ -z "$panel_found" ]; then
    warn "Docker-контейнеры не найдены."
  fi
}

scan_json() {
  check_docker || { echo '{"error":"Docker не запущен"}'; return 1; }
  echo "{"
  echo '  "containers": ['
  local first=true
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local name image ctype selected
    name=$(echo "$line" | cut -f1)
    image=$(echo "$line" | cut -f2)
    ctype=$(classify_container "$image")
    selected=false
    [ -f "$DOCKER_CONFIG" ] && grep -qx "$name" "$DOCKER_CONFIG" 2>/dev/null && selected=true
    [ "$first" = true ] && first=false || echo ","
    printf '    {"name":"%s","image":"%s","type":"%s","selected":%s}' \
      "$(json_escape "$name")" "$(json_escape "$image")" "$ctype" "$selected"
  done < <(docker ps --format $'{{.Names}}\t{{.Image}}\t{{.Status}}' | sort)
  echo ""
  echo "  ],"
  local prot=false
  is_docker_protected && prot=true
  echo "  \"protected\": $prot"
  echo "}"
}

# =======================================================================
# АВТОНАСТРОЙКА
# =======================================================================

auto_setup() {
  local confirm_mode="${1:-ask}"
  check_docker || return 1

  local gateway
  gateway=$(get_docker_gateway)
  if [ -z "$gateway" ]; then
    error "Не удалось определить gateway IP Docker-сети."
    return 1
  fi

  local vpn_names=()
  local vpn_images=()
  local vpn_compose=()

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local name image ctype
    name=$(echo "$line" | cut -f1)
    image=$(echo "$line" | cut -f2)
    ctype=$(classify_container "$image")

    if [ "$ctype" = "VPN" ]; then
      vpn_names+=("$name")
      vpn_images+=("$image")
      local cf
      cf=$(find_compose_file "$name" 2>/dev/null)
      vpn_compose+=("${cf:-}")
    fi
  done < <(docker ps --format $'{{.Names}}\t{{.Image}}\t{{.Status}}' | sort)

  if [ ${#vpn_names[@]} -eq 0 ]; then
    warn "VPN-контейнеры не обнаружены."
    log "Если контейнер назван нестандартно — используйте ручной выбор (select)."
    return 1
  fi

  echo ""
  echo -e "\033[36m--- Автонастройка Docker-защиты ---------------------\033[0m"
  echo ""
  echo -e "  \033[1mНайденные VPN-контейнеры:\033[0m"
  for i in "${!vpn_names[@]}"; do
    echo "    - ${vpn_names[$i]} (${vpn_images[$i]})"
    local nets_info
    nets_info=$(docker inspect --format '{{range $net, $conf := .NetworkSettings.Networks}}{{$net}}({{$conf.IPAddress}}) {{end}}' "${vpn_names[$i]}" 2>/dev/null)
    echo "      Сети: $nets_info"
    [ -n "${vpn_compose[$i]}" ] && echo "      Compose: ${vpn_compose[$i]}"
  done

  echo ""
  echo -e "  \033[1mБудет выполнено:\033[0m"
  echo "    1. Блокировка iptables (цепочка DOCKER-USER + белый список)"
  echo "    2. Перенаправление DNS контейнеров на Unbound (DNAT :53)"
  echo "    3. Настройка Unbound для Docker-подсетей"
  echo "    4. Настройка DNS Docker-демона (daemon.json -> $gateway)"
  echo "    5. Перезапуск Docker и контейнеров"
  echo "    6. Проверка работы DNS в контейнерах"
  echo ""
  warn "Контейнеры будут перезапущены!"
  echo ""

  if [ "$confirm_mode" = "ask" ]; then
    read -rp "  Продолжить настройку? (y/n): " answer
    if [[ ! "$answer" =~ ^[yYдД] ]]; then
      log "Отменено."
      return 1
    fi
  fi

  echo ""

  mkdir -p "$(dirname "$DOCKER_CONFIG")"
  printf '%s\n' "${vpn_names[@]}" > "$DOCKER_CONFIG"
  success "Контейнеры сохранены в конфиге: ${vpn_names[*]}"

  apply_docker_rules
  configure_unbound_docker

  # Перечитываем gateway (переменную мог не сохранить apply_docker_rules) и проверяем
  gateway=$(get_docker_gateway)
  if [ -n "$gateway" ]; then
    local new_config
    new_config=$(GATEWAY="$gateway" python3 << 'PYEOF'
import json, os
gw = os.environ["GATEWAY"]
try:
    with open("/etc/docker/daemon.json") as f:
        cfg = json.load(f)
except Exception:
    cfg = {}
cfg["dns"] = [gw]
print(json.dumps(cfg, indent=2))
PYEOF
)
    if [ -n "$new_config" ]; then
      [ -f "$DAEMON_JSON" ] && cp "$DAEMON_JSON" "${DAEMON_JSON}.bak.$(date +%s)"
      echo "$new_config" > "$DAEMON_JSON"
      success "daemon.json: dns -> $gateway"
    fi
  else
    warn "gateway пуст — daemon.json не изменён (DNAT :53 всё равно направит DNS в Unbound)"
  fi

  for i in "${!vpn_names[@]}"; do
    if [ -n "${vpn_compose[$i]}" ]; then
      if patch_compose_dns "${vpn_compose[$i]}" "$gateway"; then
        success "docker-compose.yml: dns -> $gateway (${vpn_names[$i]})"
      fi
    fi
  done

  log "Перезапускаю Docker-демон..."
  if systemctl restart docker; then
    success "Docker-демон перезапущен"
  else
    error "Не удалось перезапустить Docker"
  fi

  local wait_count=0
  while ! docker info &>/dev/null 2>&1; do
    sleep 2
    ((wait_count++))
    [ $wait_count -ge 15 ] && { error "Docker не запустился за 30 секунд"; break; }
  done

  for name in "${vpn_names[@]}"; do
    restart_container "$name"
    success "$name перезапущен"
  done

  sleep 3

  # После рестарта Docker цепочки и compose-подсети могли пересоздаться — применяем заново
  apply_docker_rules
  configure_unbound_docker

  for name in "${vpn_names[@]}"; do
    if docker ps --format '{{.Names}}' | grep -qx "$name"; then
      if verify_dns "$name"; then
        success "Проверка DNS в $name... работает!"
      else
        warn "Проверка DNS в $name... не удалось проверить (в образе нет nslookup)"
      fi
    fi
  done

  echo ""
  echo -e "\033[32m=== Готово! Docker-защита настроена ===\033[0m"
  echo ""
}

# =======================================================================
# КРАТКИЙ СТАТУС
# =======================================================================

brief_status() {
  check_docker || return 1
  echo ""
  local total=0 protected=0
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local name
    name=$(echo "$line" | cut -f1)
    ((total++))
    if [ -f "$DOCKER_CONFIG" ] && grep -qx "$name" "$DOCKER_CONFIG" 2>/dev/null; then
      ((protected++))
    fi
  done < <(docker ps --format $'{{.Names}}\t{{.Image}}' | sort)
  local rules="выкл"
  is_docker_protected && rules="вкл"
  echo "  Контейнеров: $total | В защите: $protected | Правила DOCKER-USER ($DOCKER_CHAIN): $rules"
  echo ""
}

# =======================================================================
# ВЫБОР КОНТЕЙНЕРОВ
# =======================================================================

select_containers() {
  check_docker || return 1

  local containers=()
  while IFS= read -r line; do
    [ -n "$line" ] && containers+=("$line")
  done < <(docker ps --format $'{{.Names}}\t{{.Image}}\t{{.Status}}' | sort)

  if [ ${#containers[@]} -eq 0 ]; then
    error "Нет запущенных Docker-контейнеров."
    return 1
  fi

  echo ""
  log "Запущенные Docker-контейнеры:"
  echo "  ----------------------------------------------------------"
  printf "  %-4s %-20s %-30s %-14s %s\n" "№" "Имя" "Образ" "Тип" "Защита"
  echo "  ----------------------------------------------------------"

  local names=()
  local i=1
  for line in "${containers[@]}"; do
    local name image ctype protected_mark
    name=$(echo "$line" | cut -f1)
    image=$(echo "$line" | cut -f2)
    ctype=$(classify_container "$image")
    names+=("$name")

    protected_mark="\033[90m---\033[0m"
    if [ -f "$DOCKER_CONFIG" ] && grep -qx "$name" "$DOCKER_CONFIG" 2>/dev/null; then
      protected_mark="\033[32m[OK]\033[0m"
    fi

    printf "  %-4s %-20s %-30s %-14s " "$i)" "$name" "$image" "$(type_label "$ctype")"
    echo -e "$protected_mark"
    ((i++))
  done

  echo "  ----------------------------------------------------------"
  echo ""
  echo "  Введите номера через пробел (например: 1 3 5)"
  echo "  'all' — выбрать все, '0' — отмена"
  echo ""
  read -rp "  Ваш выбор: " choice

  [ "$choice" = "0" ] && { log "Отменено."; return 1; }

  local selected=()
  if [ "$choice" = "all" ]; then
    selected=("${names[@]}")
  else
    for num in $choice; do
      if [[ "$num" =~ ^[0-9]+$ ]] && [ "$num" -ge 1 ] && [ "$num" -le ${#names[@]} ]; then
        selected+=("${names[$((num-1))]}")
      else
        error "Неверный номер: $num"
      fi
    done
  fi

  [ ${#selected[@]} -eq 0 ] && { error "Ничего не выбрано."; return 1; }

  mkdir -p "$(dirname "$DOCKER_CONFIG")"
  printf '%s\n' "${selected[@]}" > "$DOCKER_CONFIG"
  success "Выбрано ${#selected[@]} контейнер(ов):"
  for name in "${selected[@]}"; do echo "    - $name"; done
  return 0
}

list_containers() {
  check_docker || return 1
  echo "["
  local first=true
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local name image ctype
    name=$(echo "$line" | cut -f1)
    image=$(echo "$line" | cut -f2)
    ctype=$(classify_container "$image")

    local selected=false
    [ -f "$DOCKER_CONFIG" ] && grep -qx "$name" "$DOCKER_CONFIG" 2>/dev/null && selected=true

    [ "$first" = true ] && first=false || echo ","
    printf '  {"name":"%s","image":"%s","type":"%s","selected":%s}' \
      "$(json_escape "$name")" "$(json_escape "$image")" "$ctype" "$selected"
  done < <(docker ps --format $'{{.Names}}\t{{.Image}}\t{{.Status}}' | sort)
  echo ""
  echo "]"
}

select_by_name() {
  check_docker || return 1
  local names=("$@")
  [ ${#names[@]} -eq 0 ] && { error "Не указаны имена контейнеров."; return 1; }

  local valid=()
  local running
  running=$(docker ps --format '{{.Names}}' 2>/dev/null)

  for name in "${names[@]}"; do
    if echo "$running" | grep -qx "$name"; then
      valid+=("$name")
    else
      error "Контейнер '$name' не найден среди запущенных."
    fi
  done

  [ ${#valid[@]} -eq 0 ] && { error "Ни один контейнер не выбран."; return 1; }

  mkdir -p "$(dirname "$DOCKER_CONFIG")"
  printf '%s\n' "${valid[@]}" > "$DOCKER_CONFIG"
  success "Выбрано ${#valid[@]} контейнер(ов)."
  return 0
}

# =======================================================================
# ПРАВИЛА IPTABLES (DOCKER-USER -> WHITEVPN_DOCKER + DNAT DNS + HOSTGUARD)
# =======================================================================

cleanup_legacy_v09_rules() {
  # Безопасная очистка прямых правил v0.9 (без eval, строго по подсетям конфига)
  local pairs subnet gateway pnet proto
  pairs=$(get_configured_pairs)
  [ -z "$pairs" ] && return 0
  while IFS='|' read -r subnet gateway; do
    [ -z "$subnet" ] && continue
    for pnet in $PRIVATE_NETS; do
      while iptables -D DOCKER-USER -s "$subnet" -d "$pnet" -j DROP 2>/dev/null; do :; done
    done
    while iptables -D DOCKER-USER -s "$subnet" -d "$gateway" -p udp --dport 53 -j ACCEPT 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -d "$gateway" -p tcp --dport 53 -j ACCEPT 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -m set --match-set "$IPSET_NAME" dst -j DROP 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -m set --match-set "$IPSET_NAME" dst -j LOG --log-prefix "$LOG_PREFIX" --log-level 4 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -m set --match-set "$ALLOW_SET" dst -j RETURN 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -p tcp --dport 853 -j DROP 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -m set --match-set "$DOH_SET" dst -p tcp --dport 443 -j DROP 2>/dev/null; do :; done
    while iptables -D DOCKER-USER -s "$subnet" -m set --match-set "$DOH_SET" dst -p udp --dport 443 -j DROP 2>/dev/null; do :; done
    for proto in udp tcp; do
      while iptables -t nat -D PREROUTING -s "$subnet" -p "$proto" --dport 53 ! -d "$gateway" -j DNAT --to-destination "${gateway}:53" 2>/dev/null; do :; done
    done
  done <<< "$pairs"
}

apply_docker_rules() {
  check_docker || return 1
  local pairs
  pairs=$(get_configured_pairs)
  [ -z "$pairs" ] && { error "Нет подсетей. Выберите контейнеры сначала (select / auto-setup)."; return 1; }
  ipset list "$IPSET_NAME" -t &>/dev/null || { error "ipset '$IPSET_NAME' не существует. Запустите обновление списков."; return 1; }
  ipset create "$ALLOW_SET" hash:net maxelem 65536 -exist
  ipset create "$DOH_SET" hash:ip maxelem 1024 -exist
  local dip
  for dip in $DOH_IPS; do ipset add "$DOH_SET" "$dip" -exist 2>/dev/null; done

  log "Применяю правила DOCKER-USER ($DOCKER_CHAIN) + DNAT DNS ($DNS_NAT_CHAIN)..."
  cleanup_legacy_v09_rules

  # 1. Подцепочка фильтрации контейнеров (единый переход из DOCKER-USER, не конфликтует
  # с goKaskad / UFW и гарантирует детерминированный порядок сверху вниз).
  iptables -N DOCKER-USER 2>/dev/null || true
  iptables -N "$DOCKER_CHAIN" 2>/dev/null || true
  iptables -F "$DOCKER_CHAIN"
  iptables -A "$DOCKER_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN

  # 2. Подцепочка принудительного перенаправления DNS в Unbound (nat/PREROUTING)
  iptables -t nat -N "$DNS_NAT_CHAIN" 2>/dev/null || true
  iptables -t nat -F "$DNS_NAT_CHAIN"

  local subnet gateway proto pnet
  while IFS='|' read -r subnet gateway; do
    [ -z "$subnet" ] && continue

    # DNS к Unbound (gateway:53) — разрешаем до SSRF-блока приватных диапазонов
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -d "$gateway" -p udp --dport 53 -j ACCEPT
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -d "$gateway" -p tcp --dport 53 -j ACCEPT

    # Блок приватных диапазонов (SSRF-защита) — ПЕРЕД whitelist, чтобы клиент
    # не мог достучаться до внутренней сети или 169.254.169.254 даже через whitelist.
    for pnet in $PRIVATE_NETS; do
      iptables -A "$DOCKER_CHAIN" -s "$subnet" -d "$pnet" -j DROP
    done

    # Белый список IP — приоритет над DoH и блок-листом
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -m set --match-set "$ALLOW_SET" dst -j RETURN

    # Блок обхода DNS через DoT (:853) и DoH (:443 к известным резолверам)
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -p tcp --dport 853 -j DROP
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -m set --match-set "$DOH_SET" dst -p tcp --dport 443 -j DROP
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -m set --match-set "$DOH_SET" dst -p udp --dport 443 -j DROP

    # Блок-лист IP: LOG -> DROP
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -m set --match-set "$IPSET_NAME" dst -j LOG --log-prefix "$LOG_PREFIX" --log-level 4
    iptables -A "$DOCKER_CHAIN" -s "$subnet" -m set --match-set "$IPSET_NAME" dst -j DROP
    success "$DOCKER_CHAIN: $subnet (ESTABLISHED -> DNS -> SSRF -> whitelist -> DoT/DoH -> LOG -> DROP)"

    # DNAT: любой DNS-запрос из контейнера принудительно попадает в Unbound.
    for proto in udp tcp; do
      iptables -t nat -A "$DNS_NAT_CHAIN" -s "$subnet" ! -d "$gateway" -p "$proto" --dport 53 -j DNAT --to-destination "${gateway}:53"
    done
    success "DNAT DNS: $subnet -> ${gateway}:53"
  done <<< "$pairs"

  iptables -C DOCKER-USER -j "$DOCKER_CHAIN" 2>/dev/null || iptables -I DOCKER-USER 1 -j "$DOCKER_CHAIN"
  iptables -t nat -C PREROUTING -j "$DNS_NAT_CHAIN" 2>/dev/null || iptables -t nat -I PREROUTING 1 -j "$DNS_NAT_CHAIN"

  # 3. Host-guard: трафик контейнер->ХОСТ (gateway IP) идёт через INPUT, а не
  # DOCKER-USER. Первым правилом пропускаем ESTABLISHED,RELATED — иначе ответные
  # пакеты контейнера к хосту (docker-proxy для IPv6 UDP/TCP портов AmneziaWG /
  # WireGuard, healthcheck'и) дропаются! Новые попытки (NEW/INVALID) из контейнера
  # к сервисам хоста (SSH :22, панель x-ui и др.), кроме DNS :53, режутся.
  iptables -N "$HOSTGUARD_CHAIN" 2>/dev/null || true
  iptables -F "$HOSTGUARD_CHAIN"
  iptables -A "$HOSTGUARD_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  local sn
  while IFS= read -r sn; do
    [ -z "$sn" ] && continue
    iptables -A "$HOSTGUARD_CHAIN" -s "$sn" -p udp --dport 53 -j RETURN
    iptables -A "$HOSTGUARD_CHAIN" -s "$sn" -p tcp --dport 53 -j RETURN
    iptables -A "$HOSTGUARD_CHAIN" -s "$sn" -j DROP
  done <<< "$(get_configured_subnets)"
  iptables -C INPUT -j "$HOSTGUARD_CHAIN" 2>/dev/null || iptables -I INPUT 1 -j "$HOSTGUARD_CHAIN"
}

remove_docker_rules() {
  log "Удаляю правила Docker-блокировки..."
  local removed=0

  cleanup_legacy_v09_rules

  while iptables -D DOCKER-USER -j "$DOCKER_CHAIN" 2>/dev/null; do ((removed++)); done
  iptables -F "$DOCKER_CHAIN" 2>/dev/null && ((removed++))
  iptables -X "$DOCKER_CHAIN" 2>/dev/null

  while iptables -t nat -D PREROUTING -j "$DNS_NAT_CHAIN" 2>/dev/null; do ((removed++)); done
  iptables -t nat -F "$DNS_NAT_CHAIN" 2>/dev/null && ((removed++))
  iptables -t nat -X "$DNS_NAT_CHAIN" 2>/dev/null

  while iptables -D INPUT -j "$HOSTGUARD_CHAIN" 2>/dev/null; do ((removed++)); done
  iptables -F "$HOSTGUARD_CHAIN" 2>/dev/null && ((removed++))
  iptables -X "$HOSTGUARD_CHAIN" 2>/dev/null

  success "Удалено подцепочек/переходов: $removed"
}

# =======================================================================
# UNBOUND
# =======================================================================

configure_unbound_docker() {
  check_docker || return 1
  local subnets
  subnets=$(get_configured_subnets)
  [ -z "$subnets" ] && { error "Нет подсетей."; return 1; }

  log "Настраиваю Unbound для Docker..."
  local iface_changed=0
  if grep -q "interface: 127.0.0.1" "$UNBOUND_CONF" 2>/dev/null; then
    sed -i 's/interface: 127.0.0.1/interface: 0.0.0.0/' "$UNBOUND_CONF"
    iface_changed=1
    success "Unbound: interface -> 0.0.0.0"
  fi
  while IFS= read -r subnet; do
    [ -z "$subnet" ] && continue
    if ! grep -q "access-control: $subnet allow" "$UNBOUND_CONF" 2>/dev/null; then
      sed -i "/access-control: 127.0.0.0\/8 allow/a\\    access-control: $subnet allow $MARKER" "$UNBOUND_CONF"
      success "Unbound: access-control $subnet"
    fi
  done <<< "$subnets"
  # ВАЖНО: смена interface требует полного restart — reload НЕ перепривязывает сокеты,
  # unbound останется слушать 127.0.0.1 и контейнеры не достучатся до DNS.
  if [ "$iface_changed" = "1" ]; then
    systemctl restart unbound
    success "Unbound перезапущен (interface 0.0.0.0)"
  else
    systemctl reload unbound 2>/dev/null || systemctl restart unbound
  fi
  success "Unbound настроен для Docker-подсетей"
}

remove_unbound_docker() {
  log "Удаляю Docker-подсети из Unbound..."
  sed -i "/$MARKER/d" "$UNBOUND_CONF" 2>/dev/null
  # Возвращаем interface на localhost (restart для перепривязки сокета)
  if grep -q "interface: 0.0.0.0" "$UNBOUND_CONF" 2>/dev/null; then
    sed -i 's/interface: 0.0.0.0/interface: 127.0.0.1/' "$UNBOUND_CONF"
    systemctl restart unbound
  else
    systemctl reload unbound 2>/dev/null || systemctl restart unbound
  fi
  success "Docker-настройки Unbound удалены."
}

# =======================================================================
# DNS DOCKER-ДЕМОНА
# =======================================================================

configure_docker_dns() {
  check_docker || return 1
  local gateway
  gateway=$(get_docker_gateway)
  [ -z "$gateway" ] && { error "Не удалось определить gateway."; return 1; }

  log "Настраиваю DNS Docker-демона на $gateway..."
  local new_config
  new_config=$(GATEWAY="$gateway" python3 << 'PYEOF'
import json, os
gw = os.environ["GATEWAY"]
try:
    with open("/etc/docker/daemon.json") as f:
        cfg = json.load(f)
except Exception:
    cfg = {}
cfg["dns"] = [gw]
print(json.dumps(cfg, indent=2))
PYEOF
)
  if [ -n "$new_config" ]; then
    [ -f "$DAEMON_JSON" ] && cp "$DAEMON_JSON" "${DAEMON_JSON}.bak.$(date +%s)"
    echo "$new_config" > "$DAEMON_JSON"
  else
    echo "{\"dns\": [\"$gateway\"]}" > "$DAEMON_JSON"
  fi

  success "daemon.json: dns -> $gateway"
  log "Перезапуск Docker-демона..."
  systemctl restart docker
  success "Docker-демон перезапущен."
  echo ""
  warn "Пересоздайте контейнеры для применения DNS!"
  echo ""
}

remove_docker_dns() {
  [ ! -f "$DAEMON_JSON" ] && { log "daemon.json не найден."; return 0; }
  log "Удаляю DNS из Docker-демона..."
  local new_config
  new_config=$(python3 << 'PYEOF'
import json
try:
    with open("/etc/docker/daemon.json") as f:
        cfg = json.load(f)
except Exception:
    cfg = {}
cfg.pop("dns", None)
if cfg:
    print(json.dumps(cfg, indent=2))
PYEOF
)
  if [ -z "$new_config" ]; then
    rm -f "$DAEMON_JSON"
  else
    echo "$new_config" > "$DAEMON_JSON"
  fi
  systemctl restart docker
  success "DNS Docker-демона сброшен."
}

# =======================================================================
# ПОЛНОЕ ВКЛЮЧЕНИЕ/ВЫКЛЮЧЕНИЕ
# =======================================================================

enable_docker_blocking() {
  log "Включаю блокировку для Docker-контейнеров..."
  apply_docker_rules || return 1
  configure_unbound_docker
  if [ ! -f "$DAEMON_JSON" ] || ! grep -q '"dns"' "$DAEMON_JSON" 2>/dev/null; then
    echo ""
    warn "DNS Docker-демона не настроен — контейнерам без явного dns: нужен 'dns-on'."
    if [ -t 0 ]; then
      read -rp "Настроить DNS сейчас (перезапустит Docker)? (y/n): " setup_dns
      [[ "$setup_dns" =~ ^[yYдД] ]] && configure_docker_dns
    else
      log "Неинтерактивный режим — пропуск. Используйте 'dns-on' вручную."
    fi
  fi
  success "Docker-блокировка включена."
}

disable_docker_blocking() {
  log "Отключаю Docker-блокировку..."
  remove_docker_rules
  success "Docker-блокировка отключена."
}

# =======================================================================
# СТАТУС
# =======================================================================

show_docker_status() {
  echo ""
  log "=== Состояние защиты Docker-контейнеров ==="
  echo ""

  if [ -f "$DOCKER_CONFIG" ]; then
    echo "  Контейнеры в конфиге:"
    while IFS= read -r name; do
      [ -z "$name" ] && continue
      local state="\033[31mне запущен\033[0m"
      docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$name" && state="\033[32mзапущен\033[0m"
      echo -e "    - $name ($state)"
    done < "$DOCKER_CONFIG"
  else
    echo "  Конфиг: не создан"
  fi
  echo ""

  echo "  Правила DOCKER-USER ($DOCKER_CHAIN):"
  local rules
  if is_docker_protected; then
    rules=$(iptables -S "$DOCKER_CHAIN" 2>/dev/null | grep '^-A' || true)
    echo "$rules" | while IFS= read -r line; do echo "    $line"; done
  else
    echo "    (нет правил)"
  fi
  echo ""

  echo "  Host-guard (INPUT -> $HOSTGUARD_CHAIN):"
  local hg
  if iptables -C INPUT -j "$HOSTGUARD_CHAIN" 2>/dev/null; then
    hg=$(iptables -S "$HOSTGUARD_CHAIN" 2>/dev/null | grep '^-A' || true)
    echo "$hg" | while IFS= read -r line; do echo "    $line"; done
  else
    echo "    (нет правил)"
  fi
  echo ""

  echo "  DNAT DNS (nat/PREROUTING -> $DNS_NAT_CHAIN):"
  local dnat
  if iptables -t nat -C PREROUTING -j "$DNS_NAT_CHAIN" 2>/dev/null; then
    dnat=$(iptables -t nat -S "$DNS_NAT_CHAIN" 2>/dev/null | grep '^-A' || true)
  else
    dnat=""
  fi
  if [ -n "$dnat" ]; then
    echo "$dnat" | while IFS= read -r line; do echo "    $line"; done
  else
    echo "    (нет правил)"
  fi
  echo ""

  echo "  Unbound Docker:"
  local unbound_rules
  unbound_rules=$(grep "$MARKER" "$UNBOUND_CONF" 2>/dev/null || true)
  if [ -n "$unbound_rules" ]; then
    echo "$unbound_rules" | while IFS= read -r line; do echo "    $line"; done
  else
    echo "    (нет)"
  fi
  echo ""

  echo "  DNS Docker-демона:"
  if [ -f "$DAEMON_JSON" ] && grep -q '"dns"' "$DAEMON_JSON" 2>/dev/null; then
    local dns_val
    dns_val=$(python3 -c "import json; print(json.load(open('/etc/docker/daemon.json')).get('dns','---'))" 2>/dev/null || echo "---")
    echo "    $dns_val"
  else
    echo "    (не настроен)"
  fi
  echo ""
}

# =======================================================================
# CLI
# =======================================================================

case "${1:-}" in
  scan)               scan_server ;;
  scan-json)          scan_json ;;
  auto-setup)         auto_setup "ask" ;;
  auto-setup-confirm) auto_setup "force" ;;
  brief-status)       brief_status ;;
  select)             select_containers ;;
  list-containers)    list_containers ;;
  select-by-name)     shift; select_by_name "$@" ;;
  enable)             enable_docker_blocking ;;
  disable)            disable_docker_blocking ;;
  status)             show_docker_status ;;
  apply-ipt)          apply_docker_rules ;;
  remove-ipt)         remove_docker_rules ;;
  unbound-on)         configure_unbound_docker ;;
  unbound-off)        remove_unbound_docker ;;
  dns-on)             configure_docker_dns ;;
  dns-off)            remove_docker_dns ;;
  cleanup)
    remove_docker_rules
    remove_unbound_docker
    remove_docker_dns
    rm -f "$DOCKER_CONFIG"
    systemctl daemon-reload 2>/dev/null
    success "Полная очистка Docker-блокировки завершена."
    ;;
  *)
    echo "WhiteVPN Docker — блокировка трафика контейнеров (v$VERSION)"
    echo ""
    echo "Использование: $0 <команда>"
    echo ""
    echo "  scan               — сканирование контейнеров"
    echo "  scan-json          — сканирование (JSON)"
    echo "  auto-setup         — автонастройка (с подтверждением)"
    echo "  auto-setup-confirm — автонастройка (без подтверждения)"
    echo "  brief-status       — краткий статус (для меню)"
    echo "  select             — ручной выбор контейнеров"
    echo "  list-containers    — список контейнеров (JSON)"
    echo "  select-by-name     — выбор по именам"
    echo "  enable             — включить блокировку"
    echo "  disable            — отключить блокировку"
    echo "  status             — подробный статус"
    echo "  apply-ipt          — только правила iptables (+DNAT)"
    echo "  remove-ipt         — убрать правила iptables (+DNAT)"
    echo "  unbound-on         — Unbound для Docker"
    echo "  unbound-off        — убрать Docker из Unbound"
    echo "  dns-on             — DNS демона -> Unbound"
    echo "  dns-off            — DNS демона -> по умолчанию"
    echo "  cleanup            — полная очистка"
    ;;
esac
