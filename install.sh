#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

readonly XRAY_CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_INSTALLER_URL="https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh"
readonly AWG_INSTALLER_URL="https://github.com/bivlked/amneziawg-installer/releases/latest/download/install_amneziawg.sh"
readonly AWG_INSTALLER_PATH="/root/vpn-setup/install_amneziawg.sh"

tmp_dir=""

cleanup() {
  if [[ -n "$tmp_dir" && -d "$tmp_dir" ]]; then
    rm -rf -- "$tmp_dir"
  fi
}
trap cleanup EXIT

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

install_xray_reality() {
  require_debian_or_ubuntu
  command -v apt-get >/dev/null 2>&1 || die "Для установки зависимостей нужен apt-get."

  if [[ -e "$XRAY_CONFIG" ]]; then
    local current_config
    current_config="$(tr -d '[:space:]' < "$XRAY_CONFIG")"
    [[ "$current_config" == "{}" ]] ||
      die "Уже существует конфигурация Xray: $XRAY_CONFIG. Сначала сохраните её и настройте вручную."
  fi

  if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl openssl
  fi

  local endpoint port sni_choice sni uuid key_output private_key public_key short_id
  local installer config_tmp link_file

  endpoint="$(curl --ipv4 --fail --silent --show-error --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [[ -z "$endpoint" ]]; then
    prompt_read "Публичный IPv4 или DNS-адрес сервера: " endpoint
  else
    printf 'Обнаружен адрес сервера: %s\n' "$endpoint"
    prompt_read "Использовать его? [1=да / 2=ввести другой] " answer
    if [[ "$answer" == "2" ]]; then
      prompt_read "Публичный IPv4 или DNS-адрес сервера: " endpoint
    elif [[ "$answer" != "1" && -n "$answer" ]]; then
      die "Выберите 1 или 2."
    fi
  fi
  [[ "$endpoint" =~ ^[A-Za-z0-9.-]+$ && "$endpoint" == *.* && "$endpoint" != .* && "$endpoint" != *. && "$endpoint" != *..* ]] ||
    die "Укажите корректный IPv4-адрес или DNS-имя без порта."

  printf '\nВыберите SNI для REALITY:\n'
  printf '  1) www.microsoft.com\n'
  printf '  2) www.apple.com\n'
  printf '  3) www.cloudflare.com\n'
  printf '  4) Ввести свой домен\n'
  prompt_read "Номер [1]: " sni_choice
  sni_choice="${sni_choice:-1}"
  case "$sni_choice" in
    1) sni="www.microsoft.com" ;;
    2) sni="www.apple.com" ;;
    3) sni="www.cloudflare.com" ;;
    4) prompt_read "Домен SNI (TLS 1.3, порт 443): " sni ;;
    *) die "Выберите номер от 1 до 4." ;;
  esac
  [[ "$sni" =~ ^[A-Za-z0-9.-]+$ && "$sni" == *.* && "$sni" != .* && "$sni" != *. && "$sni" != *..* ]] ||
    die "Укажите корректное DNS-имя для SNI."

  prompt_read "Порт TCP [443]: " port
  port="${port:-443}"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || die "Порт должен быть числом от 1 до 65535."
  local port_number=$((10#$port))
  (( port_number >= 1 && port_number <= 65535 )) || die "Порт должен быть числом от 1 до 65535."

  tmp_dir="$(mktemp -d)"
  installer="$tmp_dir/xray-install.sh"
  printf '\nЗагружается официальный установщик Xray: %s\n' "$XRAY_INSTALLER_URL"
  download "$XRAY_INSTALLER_URL" "$installer"
  bash "$installer" install

  command -v xray >/dev/null 2>&1 || [[ -x /usr/local/bin/xray ]] ||
    die "Официальный установщик завершился, но бинарный файл Xray не найден."
  local xray_bin
  xray_bin="$(command -v xray || printf '%s' /usr/local/bin/xray)"

  uuid="$("$xray_bin" uuid | tr -d '[:space:]')"
  [[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]] || die "Xray вернул некорректный UUID."
  key_output="$("$xray_bin" x25519)"
  private_key="$(printf '%s\n' "$key_output" | sed -nE 's/^[[:space:]]*Private(Key| key):[[:space:]]*//Ip' | head -n 1)"
  public_key="$(printf '%s\n' "$key_output" | sed -nE 's/^[[:space:]]*Public(Key| key):[[:space:]]*//Ip' | head -n 1)"
  [[ -n "$private_key" && -n "$public_key" ]] || die "Не удалось получить ключи REALITY из Xray."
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

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow "$port_number/tcp" >/dev/null
  elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$port_number/tcp" >/dev/null
    firewall-cmd --reload >/dev/null
  else
    printf 'Откройте TCP-порт %s в firewall VPS/облака, если он включён.\n' "$port_number"
  fi

  mkdir -p /root/vpn-setup
  chmod 700 /root/vpn-setup
  link_file="/root/vpn-setup/vless-reality-$(date +%Y%m%d-%H%M%S).txt"
  printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#vpn-setup\n' \
    "$uuid" "$endpoint" "$port_number" "$sni" "$public_key" "$short_id" > "$link_file"
  chmod 600 "$link_file"

  printf '\nXray VLESS + REALITY запущен.\n'
  printf 'Ссылка для NekoBox и совместимых VLESS-клиентов:\n\n'
  cat "$link_file"
  printf '\n\nКопия ссылки сохранена в %s (доступ только root).\n' "$link_file"
  printf 'Ссылка содержит секрет доступа — не публикуйте её и не отправляйте посторонним.\n'
}

install_amneziawg() {
  require_debian_or_ubuntu
  if ! command -v curl >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl
  fi

  printf '\nБудет запущен сторонний установщик AmneziaWG:\n%s\n' "$AWG_INSTALLER_URL"
  printf 'Он работает с правами root и может изменить пакеты, настройки сети и firewall; изучите его README перед продолжением.\n'
  prompt_read "Продолжить? [1=да / 2=нет] " answer
  [[ "$answer" == "1" ]] || die "Установка отменена."

  printf '\nВыберите версию протокола:\n'
  printf '  1) Только AmneziaWG 3.1 (остановиться, если система не поддерживает)\n'
  printf '  2) Автовыбор (3.1, если поддерживается; иначе совместимая версия)\n'
  prompt_read "Номер [1]: " protocol_choice
  protocol_choice="${protocol_choice:-1}"
  local -a installer_args=()
  case "$protocol_choice" in
    1) installer_args+=(--protocol=3.1) ;;
    2) ;;
    *) die "Выберите 1 или 2." ;;
  esac

  tmp_dir="$(mktemp -d)"
  local installer="$tmp_dir/install_amneziawg.sh"
  download "$AWG_INSTALLER_URL" "$installer"
  install -d -m 700 /root/vpn-setup
  install -m 700 "$installer" "$AWG_INSTALLER_PATH"

  printf '\nУстановщик AmneziaWG сохранён в %s.\n' "$AWG_INSTALLER_PATH"
  printf 'Для продолжения после перезагрузки выполните:\n  bash %s' "$AWG_INSTALLER_PATH"
  if (( ${#installer_args[@]} > 0 )); then
    printf ' %q' "${installer_args[@]}"
  fi
  printf '\n\n'

  bash "$AWG_INSTALLER_PATH" "${installer_args[@]}"
}

main() {
  require_root

  printf 'VPN Setup — мастер установки для Debian/Ubuntu\n\n'
  printf '  1) Xray + VLESS + REALITY (ссылка для NekoBox и совместимых клиентов)\n'
  printf '  2) AmneziaWG 3.1 (конфиг/ссылка для совместимого клиента Amnezia)\n'
  printf '  0) Выход\n'
  prompt_read "Выберите номер: " choice

  case "$choice" in
    1) install_xray_reality ;;
    2) install_amneziawg ;;
    0) printf 'Выход.\n' ;;
    *) die "Выберите 1, 2 или 0." ;;
  esac
}

main "$@"
