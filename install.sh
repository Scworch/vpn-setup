#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

readonly XRAY_CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_INSTALLER_URL="https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh"
readonly XRAY_VERSION="v26.3.27"
readonly AWG_INSTALLER_URL="https://github.com/bivlked/amneziawg-installer/releases/latest/download/install_amneziawg.sh"
readonly AWG_INSTALLER_PATH="/root/vpn-setup/install_amneziawg.sh"
readonly MTPROXY_REPOSITORY="https://github.com/TelegramMessenger/MTProxy.git"
readonly MTPROXY_CONFIG_DIR="/etc/mtproxy"
readonly MTPROXY_SERVICE="/etc/systemd/system/mtproto-proxy.service"
readonly MTPROXY_BINARY="/usr/local/bin/mtproto-proxy"

tmp_dir=""
xray_port=""
mtproto_port=""
server_endpoint=""
awg_installer_args=()
xray_link_file=""
mtproto_link_file=""

cleanup() {
  if [[ -n "$tmp_dir" && -d "$tmp_dir" ]]; then
    rm -rf -- "$tmp_dir"
  fi
}
trap cleanup EXIT

cleanup_tmp_dir() {
  if [[ -n "$tmp_dir" && -d "$tmp_dir" ]]; then
    rm -rf -- "$tmp_dir"
  fi
  tmp_dir=""
}

die() {
  printf 'Ошибка: %s\n' "$*" >&2
  exit 1
}

prompt_read() {
  local prompt_text="$1"
  local variable_name="$2"
  [[ -r /dev/tty ]] || die "Интерактивный ввод требует SSH-терминал."
  read -r -p "$prompt_text" "$variable_name" </dev/tty ||
    die "Не удалось прочитать ответ из терминала."
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Запустите скрипт от root: sudo bash install.sh"
}

require_debian_or_ubuntu() {
  [[ -r /etc/os-release ]] || die "Не удалось определить дистрибутив Linux."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "debian" || "${ID:-}" == "ubuntu" ]] ||
    die "Поддерживаются только Debian и Ubuntu."
  command -v systemctl >/dev/null 2>&1 || die "Для управления службами нужен systemd."
}

download() {
  local url="$1"
  local destination="$2"
  curl --fail --location --silent --show-error --proto '=https' --tlsv1.2 "$url" -o "$destination"
  [[ -s "$destination" ]] || die "Загруженный файл пуст: $url"
}

validate_port() {
  local value="$1"
  [[ "$value" =~ ^[0-9]{1,5}$ ]] || die "Порт должен быть числом от 1 до 65535."
  local number=$((10#$value))
  (( number >= 1 && number <= 65535 )) || die "Порт должен быть числом от 1 до 65535."
  printf '%s' "$number"
}

ensure_tcp_port_free() {
  local port="$1"
  command -v ss >/dev/null 2>&1 || die "Для проверки портов установите пакет iproute2."
  if ss -H -ltn "sport = :$port" | grep -q .; then
    die "TCP-порт $port уже занят. Выберите другой порт или остановите службу, которая его использует."
  fi
}

open_tcp_firewall_port() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow "$port/tcp" >/dev/null
  elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$port/tcp" >/dev/null
    firewall-cmd --reload >/dev/null
  else
    printf 'Откройте TCP-порт %s в firewall VPS/облака, если он включён.\n' "$port"
  fi
}

preflight_xray() {
  if [[ -e "$XRAY_CONFIG" ]]; then
    local current_config
    current_config="$(tr -d '[:space:]' < "$XRAY_CONFIG")"
    [[ "$current_config" == "{}" ]] ||
      die "Уже существует конфигурация Xray: $XRAY_CONFIG. Сначала сохраните её и настройте вручную."
  fi
}

preflight_mtproto() {
  [[ ! -e "$MTPROXY_CONFIG_DIR" && ! -e "$MTPROXY_SERVICE" && ! -e "$MTPROXY_BINARY" ]] ||
    die "Уже найдена установка MTProto; существующие файлы не будут перезаписаны."
  systemctl cat mtproto-proxy.service >/dev/null 2>&1 &&
    die "Служба mtproto-proxy.service уже существует; существующая установка не будет изменена."
  if getent passwd mtproxy >/dev/null 2>&1 || getent group mtproxy >/dev/null 2>&1; then
    die "Пользователь или группа mtproxy уже существуют; мастер не будет использовать чужую системную учётную запись."
  fi
}

prompt_server_endpoint() {
  local detected_address=""
  if command -v curl >/dev/null 2>&1; then
    detected_address="$(curl --ipv4 --fail --silent --show-error --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  fi
  if [[ -z "$detected_address" ]]; then
    prompt_read "Публичный IPv4 или DNS-адрес сервера: " server_endpoint
  else
    printf 'Обнаружен адрес сервера: %s\n' "$detected_address"
    prompt_read "Использовать его? [1=да / 2=ввести другой] " answer
    if [[ "$answer" == "2" ]]; then
      prompt_read "Публичный IPv4 или DNS-адрес сервера: " server_endpoint
    elif [[ "$answer" == "1" || -z "$answer" ]]; then
      server_endpoint="$detected_address"
    else
      die "Выберите 1 или 2."
    fi
  fi
  [[ "$server_endpoint" =~ ^[A-Za-z0-9.-]+$ && "$server_endpoint" == *.* && "$server_endpoint" != .* && "$server_endpoint" != *. && "$server_endpoint" != *..* ]] ||
    die "Укажите корректный IPv4-адрес или DNS-имя без порта."
}

is_valid_sni() {
  local hostname="$1"
  (( ${#hostname} <= 253 )) &&
    [[ "$hostname" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

install_xray_reality() {
  require_debian_or_ubuntu
  command -v apt-get >/dev/null 2>&1 || die "Для установки зависимостей нужен apt-get."

  if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl openssl
  fi

  local port_number sni_choice sni uuid key_output private_key public_key short_id
  local installer config_tmp

  while true; do
    printf '\nВыберите SNI для REALITY:\n'
    printf '  1) www.microsoft.com\n'
    printf '  2) www.apple.com\n'
    printf '  3) www.cloudflare.com\n'
    printf '  4) Ввести свой домен\n'
    prompt_read "Номер [1]: " sni_choice
    sni_choice="${sni_choice:-1}"
    case "$sni_choice" in
      1) sni="www.microsoft.com"; break ;;
      2) sni="www.apple.com"; break ;;
      3) sni="www.cloudflare.com"; break ;;
      4)
        prompt_read "Домен SNI (TLS 1.3, порт 443): " sni
        sni="${sni#"${sni%%[![:space:]]*}"}"
        sni="${sni%"${sni##*[![:space:]]}"}"
        if is_valid_sni "$sni"; then
          break
        fi
        printf 'Ошибка: "%s" не похоже на корректное DNS-имя. Попробуйте ещё раз.\n' "$sni" >&2
        ;;
      *) printf 'Ошибка: выберите номер от 1 до 4.\n' >&2 ;;
    esac
  done

  port_number="$xray_port"

  tmp_dir="$(mktemp -d)"
  installer="$tmp_dir/xray-install.sh"
  printf '\nУстанавливается Xray-core %s через официальный установщик: %s\n' "$XRAY_VERSION" "$XRAY_INSTALLER_URL"
  download "$XRAY_INSTALLER_URL" "$installer"
  bash "$installer" install --version "$XRAY_VERSION" --force

  command -v xray >/dev/null 2>&1 || [[ -x /usr/local/bin/xray ]] ||
    die "Официальный установщик завершился, но бинарный файл Xray не найден."
  local xray_bin
  xray_bin="$(command -v xray || printf '%s' /usr/local/bin/xray)"

  uuid="$("$xray_bin" uuid | tr -d '[:space:]')"
  [[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]] || die "Xray вернул некорректный UUID."
  key_output="$("$xray_bin" x25519)"
  private_key="$(printf '%s\n' "$key_output" | sed -nE 's/^[[:space:]]*Private(Key| key):[[:space:]]*//Ip' | head -n 1)"
  public_key="$(printf '%s\n' "$key_output" | sed -nE 's/^[[:space:]]*(Password([[:space:]]+\(PublicKey\))?|Public(Key| key)):[[:space:]]*//Ip' | head -n 1)"
  [[ -n "$private_key" && -n "$public_key" ]] ||
    die "Xray не вернул ожидаемые PrivateKey и Password/PublicKey. Проверьте версию и вывод команды: $xray_bin x25519."
  [[ "$private_key" =~ ^[A-Za-z0-9_-]+$ && "$public_key" =~ ^[A-Za-z0-9_-]+$ ]] ||
    die "Xray вернул ключи в неожиданном формате."
  short_id="$(openssl rand -hex 8)"

  config_tmp="$tmp_dir/config.json"
  cat > "$config_tmp" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": $port_number,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "$sni:443",
          "xver": 0,
          "serverNames": [
            "$sni"
          ],
          "privateKey": "$private_key",
          "shortIds": [
            "$short_id"
          ]
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ]
}
EOF

  "$xray_bin" run -test -config "$config_tmp" ||
    die "Проверка конфигурации Xray не прошла; работающую конфигурацию не заменяли."
  install -o root -g xray -m 640 "$config_tmp" "$XRAY_CONFIG"
  systemctl daemon-reload
  systemctl enable xray >/dev/null
  systemctl restart xray
  if ! systemctl is-active --quiet xray; then
    journalctl -u xray -n 30 --no-pager >&2 || true
    die "Служба Xray не запустилась."
  fi

  open_tcp_firewall_port "$port_number"

  mkdir -p /root/vpn-setup
  chmod 700 /root/vpn-setup
  xray_link_file="/root/vpn-setup/vless-reality-$(date +%Y%m%d-%H%M%S).txt"
  printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#vpn-setup\n' \
    "$uuid" "$server_endpoint" "$port_number" "$sni" "$public_key" "$short_id" > "$xray_link_file"
  chmod 600 "$xray_link_file"
  cleanup_tmp_dir
}

install_mtproto_proxy() {
  require_debian_or_ubuntu
  command -v apt-get >/dev/null 2>&1 || die "Для установки зависимостей нужен apt-get."

  if ! command -v curl >/dev/null 2>&1 ||
    ! command -v openssl >/dev/null 2>&1 ||
    ! command -v git >/dev/null 2>&1 ||
    ! command -v make >/dev/null 2>&1 ||
    ! command -v cc >/dev/null 2>&1 ||
    [[ ! -f /usr/include/openssl/ssl.h || ! -f /usr/include/zlib.h ]]; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential curl git libssl-dev openssl zlib1g-dev
  fi

  tmp_dir="$(mktemp -d)"
  local source_dir="$tmp_dir/MTProxy"
  local proxy_secret="$tmp_dir/proxy-secret"
  local proxy_config="$tmp_dir/proxy-multi.conf"
  local client_secret binary

  printf '\nЗагружается официальный исходный код MTProxy: %s\n' "$MTPROXY_REPOSITORY"
  git clone --depth 1 "$MTPROXY_REPOSITORY" "$source_dir"
  make -C "$source_dir" -j2
  binary="$source_dir/objs/bin/mtproto-proxy"
  [[ -x "$binary" ]] || die "Сборка MTProxy завершилась, но бинарный файл не найден."

  download "https://core.telegram.org/getProxySecret" "$proxy_secret"
  download "https://core.telegram.org/getProxyConfig" "$proxy_config"
  (( $(wc -c < "$proxy_secret") >= 16 )) || die "Telegram вернул некорректный proxy-secret."
  client_secret="$(openssl rand -hex 16)"

  useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin mtproxy
  install -d -o root -g mtproxy -m 750 "$MTPROXY_CONFIG_DIR"
  install -o root -g mtproxy -m 640 "$proxy_secret" "$MTPROXY_CONFIG_DIR/proxy-secret"
  install -o root -g mtproxy -m 640 "$proxy_config" "$MTPROXY_CONFIG_DIR/proxy-multi.conf"
  install -o root -g root -m 755 "$binary" "$MTPROXY_BINARY"
  cat > "$tmp_dir/mtproto-proxy.service" <<EOF
[Unit]
Description=Telegram MTProto Proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=mtproxy
Group=mtproxy
ExecStart=$MTPROXY_BINARY -H $mtproto_port -S $client_secret --aes-pwd $MTPROXY_CONFIG_DIR/proxy-secret $MTPROXY_CONFIG_DIR/proxy-multi.conf -M 1
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
  install -o root -g root -m 644 "$tmp_dir/mtproto-proxy.service" "$MTPROXY_SERVICE"
  systemctl daemon-reload
  if ! systemctl enable --now mtproto-proxy.service; then
    journalctl -u mtproto-proxy.service -n 30 --no-pager >&2 || true
    die "Не удалось включить или запустить службу MTProto Proxy."
  fi
  if ! systemctl is-active --quiet mtproto-proxy.service; then
    journalctl -u mtproto-proxy.service -n 30 --no-pager >&2 || true
    die "Служба MTProto Proxy не запустилась."
  fi
  open_tcp_firewall_port "$mtproto_port"

  install -d -m 700 /root/vpn-setup
  mtproto_link_file="/root/vpn-setup/mtproto-proxy-$(date +%Y%m%d-%H%M%S).txt"
  printf 'tg://proxy?server=%s&port=%s&secret=%s\n' "$server_endpoint" "$mtproto_port" "$client_secret" > "$mtproto_link_file"
  chmod 600 "$mtproto_link_file"
  cleanup_tmp_dir
}

prepare_amneziawg() {
  printf '\nБудет запущен сторонний установщик AmneziaWG:\n%s\n' "$AWG_INSTALLER_URL"
  printf 'Он работает с правами root и может изменить пакеты, настройки сети и firewall; изучите его README перед продолжением.\n'
  prompt_read "Продолжить? [1=да / 2=нет] " answer
  [[ "$answer" == "1" ]] || die "Установка отменена."

  printf '\nВыберите версию протокола:\n'
  printf '  1) Только AmneziaWG 3.1 (остановиться, если система не поддерживает)\n'
  printf '  2) Автовыбор (3.1, если поддерживается; иначе совместимая версия)\n'
  prompt_read "Номер [1]: " protocol_choice
  protocol_choice="${protocol_choice:-1}"
  case "$protocol_choice" in
    1) awg_installer_args+=(--protocol=3.1) ;;
    2) ;;
    *) die "Выберите 1 или 2." ;;
  esac
}

install_amneziawg() {
  require_debian_or_ubuntu
  if ! command -v curl >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl
  fi

  tmp_dir="$(mktemp -d)"
  local installer="$tmp_dir/install_amneziawg.sh"
  download "$AWG_INSTALLER_URL" "$installer"
  install -d -m 700 /root/vpn-setup
  install -m 700 "$installer" "$AWG_INSTALLER_PATH"

  printf '\nУстановщик AmneziaWG сохранён в %s.\n' "$AWG_INSTALLER_PATH"
  printf 'Для продолжения после перезагрузки выполните:\n  bash %s' "$AWG_INSTALLER_PATH"
  if (( ${#awg_installer_args[@]} > 0 )); then
    printf ' %q' "${awg_installer_args[@]}"
  fi
  printf '\n\n'

  bash "$AWG_INSTALLER_PATH" "${awg_installer_args[@]}"
  cleanup_tmp_dir
}

print_amneziawg_summary() {
  local awg_dir="/root/awg"
  local awg_pointer="/etc/amneziawg-installer.dir"
  local candidate=""
  local config_file
  local found_clients=0
  local -a client_files=()

  if [[ -e "$awg_pointer" || -L "$awg_pointer" ]]; then
    if [[ -f "$awg_pointer" && ! -L "$awg_pointer" ]]; then
      candidate="$(<"$awg_pointer")"
      if [[ "$candidate" == /* && -d "$candidate" && -f "$candidate/awgsetup_cfg.init" ]]; then
        awg_dir="$candidate"
      else
        printf 'Не удалось определить каталог AmneziaWG из %s; проверьте его вручную.\n' "$awg_pointer"
      fi
    else
      printf 'Файл указателя AmneziaWG %s некорректен; проверьте каталог конфигураций вручную.\n' "$awg_pointer"
    fi
  fi

  printf '\nAmneziaWG:\n'
  printf '  Серверный конфиг: /etc/amnezia/amneziawg/awg0.conf\n'
  printf '  Каталог установки и клиентских файлов: %s\n' "$awg_dir"
  for config_file in "$awg_dir" "$awg_dir/clients"; do
    [[ -d "$config_file" ]] || continue
    while IFS= read -r -d '' candidate; do
      client_files+=("$candidate")
    done < <(find "$config_file" -maxdepth 1 -type f \( -name '*.conf' -o -name '*.png' -o -name '*.vpnuri' \) -print0)
  done

  if (( ${#client_files[@]} > 0 )); then
    printf '  Клиентские конфиги, QR-коды и ссылки:\n'
    for config_file in "${client_files[@]}"; do
      printf '    %s\n' "$config_file"
      found_clients=1
    done
  fi
  if (( ! found_clients )); then
    printf '  Клиентские файлы пока не найдены. Проверьте каталог выше; если установщик AmneziaWG запросил перезагрузку, продолжите установку сохранённой командой.\n'
  fi
}

print_installation_summary() {
  local awg_selected="$1"
  printf '\n========== РЕЗУЛЬТАТ УСТАНОВКИ ==========\n'

  if [[ -n "$xray_link_file" ]]; then
    [[ -s "$xray_link_file" ]] || die "Не найдена сохранённая ссылка Xray: $xray_link_file"
    printf '\nXray + VLESS + REALITY:\n'
    printf '  Ссылка для NekoBox и совместимых клиентов:\n  '
    cat "$xray_link_file"
    printf '  Конфигурация сервера: %s\n' "$XRAY_CONFIG"
    printf '  Файл со ссылкой: %s\n' "$xray_link_file"
  fi

  if [[ -n "$mtproto_link_file" ]]; then
    [[ -s "$mtproto_link_file" ]] || die "Не найдена сохранённая ссылка MTProto: $mtproto_link_file"
    printf '\nMTProto Proxy для Telegram:\n'
    printf '  Ссылка:\n  '
    cat "$mtproto_link_file"
    printf '  Конфигурация Telegram: %s/proxy-secret и %s/proxy-multi.conf\n' "$MTPROXY_CONFIG_DIR" "$MTPROXY_CONFIG_DIR"
    printf '  Файл со ссылкой: %s\n' "$mtproto_link_file"
  fi

  if (( awg_selected )); then
    print_amneziawg_summary
  fi

  printf '\nСсылки содержат секреты доступа. Не публикуйте их и передавайте только доверенным пользователям.\n'
}

main() {
  require_root

  printf 'VPN Setup — мастер установки для Debian/Ubuntu\n\n'
  printf '  1) Xray + VLESS + REALITY (ссылка для NekoBox и совместимых клиентов)\n'
  printf '  2) AmneziaWG 3.1 (конфиг/ссылка для совместимого клиента Amnezia)\n'
  printf '  3) MTProto Proxy для Telegram\n'
  printf 'Можно выбрать несколько вариантов, например: 1,3 или 1 2 3.\n'
  printf '  0) Выход\n'
  prompt_read "Выберите номер или несколько через запятую: " selection

  if [[ "$selection" == "0" ]]; then
    printf 'Выход.\n'
    return
  fi
  selection="${selection//,/ }"
  local -a selected_services=()
  read -r -a selected_services <<< "$selection"
  (( ${#selected_services[@]} > 0 )) || die "Выберите хотя бы один вариант."

  local install_xray=0 install_amneziawg=0 install_mtproto=0 selected
  for selected in "${selected_services[@]}"; do
    case "$selected" in
      1)
        (( install_xray == 0 )) || die "Вариант Xray указан несколько раз."
        install_xray=1
        ;;
      2)
        (( install_amneziawg == 0 )) || die "Вариант AmneziaWG указан несколько раз."
        install_amneziawg=1
        ;;
      3)
        (( install_mtproto == 0 )) || die "Вариант MTProto указан несколько раз."
        install_mtproto=1
        ;;
      *) die "Допустимы варианты 1, 2, 3 или 0 для выхода." ;;
    esac
  done

  require_debian_or_ubuntu
  if (( install_xray )); then
    preflight_xray
    local default_xray_port=443 port_input
    if (( install_mtproto )); then
      default_xray_port=443
    fi
    prompt_read "Порт TCP для Xray [$default_xray_port]: " port_input
    xray_port="$(validate_port "${port_input:-$default_xray_port}")"
  fi
  if (( install_mtproto )); then
    preflight_mtproto
    local default_mtproto_port=443 port_input
    if (( install_xray )); then
      default_mtproto_port=8443
    fi
    prompt_read "Порт TCP для MTProto [$default_mtproto_port]: " port_input
    mtproto_port="$(validate_port "${port_input:-$default_mtproto_port}")"
  fi

  if (( install_xray && install_mtproto )); then
    [[ "$xray_port" != "$mtproto_port" ]] ||
      die "Xray и MTProto не могут использовать один TCP-порт. Выберите разные порты."
  fi
  if (( install_xray )); then ensure_tcp_port_free "$xray_port"; fi
  if (( install_mtproto )); then ensure_tcp_port_free "$mtproto_port"; fi

  if (( install_xray || install_mtproto )); then
    prompt_server_endpoint
  fi
  if (( install_amneziawg )); then
    prepare_amneziawg
  fi

  if (( install_xray )); then install_xray_reality; fi
  if (( install_mtproto )); then install_mtproto_proxy; fi
  if (( install_amneziawg )); then install_amneziawg; fi
  print_installation_summary "$install_amneziawg"
}

main "$@"
