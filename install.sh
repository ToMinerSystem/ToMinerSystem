#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="1.0.1"
# VERSION 是菜单 1 的默认安装版本；菜单 2 使用本脚本已固化校验值的最新版本。
readonly LATEST_VERSION="1.0.1"

# Customer customization: change this block for white-label builds.
APP_NAME="ToMinerSystem"
APP_ID="tominersystem"
DOWNLOAD_HOST="https://github.com/ToMinerSystem/ToMinerSystem/raw/main/linux"

SERVICE_NAME="tominersystem"
FLEET_ENDPOINT="${TMS_FLEET_ENDPOINT:-http://127.0.0.1:61990/api/ingest}"

# ToMinerSystem Ubuntu/Debian/CentOS x86_64 / ARM64 二进制安装器。
# 优先使用同目录或 linux/ 下的单文件 ELF，自动识别 x86_64 / ARM64。
# 远程下载目录统一在上方 DOWNLOAD_HOST 中修改。
# TMS_DOWNLOAD_BASE_URL 环境变量仍可在单次安装时覆盖该地址。

readonly VERSION APP_NAME APP_ID DOWNLOAD_HOST SERVICE_NAME FLEET_ENDPOINT
readonly SERVICE_USER="${APP_ID}"
readonly INSTALL_DIR="${TMS_INSTALL_DIR:-/opt/${APP_ID}}"
readonly CONFIG_DIR="${TMS_CONFIG_DIR:-/etc/${APP_ID}}"
readonly CONFIG_FILE="${CONFIG_DIR}/config.toml"
readonly WEB_PORT_FILE="${CONFIG_DIR}/web-port"
readonly BOOTSTRAP_PORT_FILE="${CONFIG_DIR}/bootstrap-listener-port"
readonly INSTALLED_VERSION_FILE="${CONFIG_DIR}/installed-version"
readonly EXPECTED_SHA256="a8d353e84c7776ce0ccb69246e1e20313a792e4d3109328758cb78983626e73f"
readonly ORIGINAL_X64_SHA256="693c2876e7482bcf69fc646c6a7860ec72b8601058fd48a6fe28159a2a47ffc8"
readonly ARM64_SHA256="f5b2331354e9ffb5da306cb4a8c19aab51226a0789527983382307e126b1d7d1"
readonly ARM64_OFFSET=8076045
readonly ARM64_SIZE=7094736
CPU_ARCH="$(uname -m)"
case "$CPU_ARCH" in
  amd64) CPU_ARCH=x86_64 ;;
  arm64) CPU_ARCH=aarch64 ;;
esac
readonly CPU_ARCH
readonly PREVIOUS_VERSION="1.0.0"
readonly PREVIOUS_SHA256="275571fa8d92e55b73fe5c29059982938f72b21678f744ff3b31be850faf3d11"
# GitHub 上已发布的 1.0.0 与早期离线包是两次构建，均仅适用于 x86_64。
readonly PUBLIC_100_SHA256="6e0e24a464d0a98ea8edd3f11c3dda21226a68b7eb8123708aada9f6514465f5"
readonly SERVER_BIN="${INSTALL_DIR}/bin/${APP_ID}-server"
readonly UNIT="${SERVICE_NAME}.service"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly DOWNLOAD_BASE_URL="${TMS_DOWNLOAD_BASE_URL:-${DOWNLOAD_HOST}}"
readonly WEB_PORT_MIN=52347
readonly WEB_PORT_MAX=61892
readonly BOOTSTRAP_PORT_MIN=30000
readonly BOOTSTRAP_PORT_MAX=49151

OS_ID=""
OS_PRETTY_NAME=""
PACKAGE_FAMILY=""
NOLOGIN_SHELL="/sbin/nologin"
SYSTEMD_PROTECT_SYSTEM="strict"
SYSTEMD_WRITE_DIRECTIVE="ReadWritePaths"

temporary_binary=""
downloaded_program=""
staged_binary=""
source_binary=""

cleanup() {
  if [[ -n "$downloaded_program" ]]; then rm -f -- "$downloaded_program"; fi
  if [[ -n "${temporary_binary}" && -f "${temporary_binary}" ]]; then
    rm -f -- "${temporary_binary}"
  fi
  if [[ -n "$staged_binary" && -f "$staged_binary" ]]; then
    rm -f -- "$staged_binary"
  fi
}
trap cleanup EXIT

fail() {
  echo "错误：$*" >&2
  exit 1
}

detect_supported_linux() {
  local systemd_version
  [[ "${EUID}" -eq 0 ]] || fail "请使用 root 权限运行：sudo bash install.sh ${1:-install}"
  [[ -r /etc/os-release ]] || fail "无法识别操作系统"
  # /etc/os-release 也定义 VERSION，不 source，避免覆盖脚本版本变量。
  OS_ID="$(awk -F= '$1 == "ID" { value=$2; gsub(/^"|"$/, "", value); print tolower(value); exit }' /etc/os-release)"
  OS_PRETTY_NAME="$(awk -F= '$1 == "PRETTY_NAME" { value=substr($0, index($0, "=") + 1); gsub(/^"|"$/, "", value); print value; exit }' /etc/os-release)"
  case "${OS_ID}" in
    ubuntu|debian) PACKAGE_FAMILY="debian" ;;
    centos) PACKAGE_FAMILY="centos" ;;
    *) fail "仅支持 Ubuntu、Debian 和 CentOS，当前系统为 ${OS_PRETTY_NAME:-unknown}" ;;
  esac
  command -v systemctl >/dev/null 2>&1 || fail "当前环境没有 systemd"
  if command -v nologin >/dev/null 2>&1; then
    NOLOGIN_SHELL="$(command -v nologin)"
  fi
  systemd_version="$(systemctl --version | awk 'NR == 1 { print $2; exit }')"
  if [[ "${systemd_version}" =~ ^[0-9]+$ ]] && (( systemd_version < 231 )); then
    # CentOS 7 的 systemd 219 使用旧指令名称。
    SYSTEMD_PROTECT_SYSTEM="full"
    SYSTEMD_WRITE_DIRECTIVE="ReadWriteDirectories"
  fi
}

install_dependencies() {
  case "${PACKAGE_FAMILY}" in
    debian)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update
      apt-get install -y --no-install-recommends \
        ca-certificates curl iproute2 openssl util-linux
      ;;
    centos)
      if command -v dnf >/dev/null 2>&1; then
        dnf install -y ca-certificates curl iproute openssl shadow-utils util-linux
      elif command -v yum >/dev/null 2>&1; then
        yum install -y ca-certificates curl iproute openssl shadow-utils util-linux
      else
        fail "CentOS 系统中未找到 dnf 或 yum"
      fi
      update-ca-trust 2>/dev/null || true
      ;;
    *) fail "未初始化系统包管理器" ;;
  esac
}

port_is_listening() {
  local port="$1"
  ss -H -ltn 2>/dev/null | awk -v expected="${port}" '
    { value=$4; sub(/^.*:/, "", value); if (value == expected) found=1 }
    END { exit(found ? 0 : 1) }
  '
}

random_available_port() {
  local minimum="$1" maximum="$2" random_value candidate
  for _ in $(seq 1 256); do
    random_value="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')"
    candidate=$((minimum + random_value % (maximum - minimum + 1)))
    if ! port_is_listening "${candidate}"; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

valid_ipv4() {
  local value="$1" first second third fourth extra octet
  IFS='.' read -r first second third fourth extra <<< "${value}"
  [[ -z "${extra:-}" ]] || return 1
  for octet in "${first:-}" "${second:-}" "${third:-}" "${fourth:-}"; do
    [[ "${octet}" =~ ^[0-9]{1,3}$ ]] || return 1
    (( 10#${octet} <= 255 )) || return 1
  done
}

public_ipv4() {
  local value="$1" first second third fourth
  valid_ipv4 "${value}" || return 1
  IFS='.' read -r first second third fourth <<< "${value}"
  first=$((10#${first}))
  second=$((10#${second}))
  third=$((10#${third}))
  fourth=$((10#${fourth}))

  # 排除私网、回环、链路本地、运营商级 NAT、文档网段和组播地址。
  (( first != 0 && first != 10 && first != 127 && first < 224 )) || return 1
  (( first != 100 || second < 64 || second > 127 )) || return 1
  (( first != 169 || second != 254 )) || return 1
  (( first != 172 || second < 16 || second > 31 )) || return 1
  (( first != 192 || second != 168 )) || return 1
  (( first != 198 || (second != 18 && second != 19) )) || return 1
  (( first != 192 || second != 0 || third != 2 )) || return 1
  (( first != 198 || second != 51 || third != 100 )) || return 1
  (( first != 203 || second != 0 || third != 113 )) || return 1
}

fetch_public_ipv4() {
  local endpoint detected
  for endpoint in \
    "https://api.ipify.org" \
    "https://checkip.amazonaws.com" \
    "https://icanhazip.com"; do
    detected="$(curl --fail --silent --show-error --location \
      --proto '=https' --tlsv1.2 --connect-timeout 3 --max-time 6 \
      "${endpoint}" 2>/dev/null || true)"
    detected="$(printf '%s' "${detected}" | tr -d '[:space:]')"
    if public_ipv4 "${detected}"; then
      echo "${detected}"
      return 0
    fi
  done
  return 1
}

server_ip() {
  local detected="${TMS_SERVER_IP:-}"
  detected="$(printf '%s' "${detected}" | tr -d '[:space:]')"
  if [[ -n "${detected}" ]]; then
    if valid_ipv4 "${detected}" \
      || [[ "${detected}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
      echo "${detected}"
      return 0
    fi
    echo "警告：忽略无效的 TMS_SERVER_IP：${detected}" >&2
  fi

  if detected="$(fetch_public_ipv4)"; then
    echo "${detected}"
    return 0
  fi

  echo "警告：无法从 HTTPS 服务获取公网 IPv4，将使用本机路由地址。" >&2
  detected="$(ip -4 route get 1.1.1.1 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  if ! valid_ipv4 "${detected}"; then
    detected="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  if valid_ipv4 "${detected}"; then
    echo "${detected}"
  else
    echo "127.0.0.1"
  fi
}

select_version() {
  selected_version="$1"
  case "$CPU_ARCH" in
    x86_64) expected_machine=62 ;;
    aarch64) expected_machine=183 ;;
    *) fail "不支持的 CPU 架构：$CPU_ARCH。仅支持 x86_64 和 ARM64，未更改现有安装。" ;;
  esac
  case "${selected_version}:${CPU_ARCH}" in
    "${LATEST_VERSION}":x86_64) selected_sha256="${EXPECTED_SHA256}" ;;
    "${LATEST_VERSION}":aarch64) selected_sha256="${ARM64_SHA256}" ;;
    "${PREVIOUS_VERSION}":x86_64) selected_sha256="${PREVIOUS_SHA256}" ;;
    "${PREVIOUS_VERSION}":*) fail "1.0.0 仅发布了 x86_64 主程序，未更改现有安装。" ;;
    *) fail "仅支持 ${PREVIOUS_VERSION} 和 ${LATEST_VERSION}，未更改现有安装。" ;;
  esac
  selected_name="${APP_NAME}-${selected_version}"
  echo "自动识别服务器架构：$CPU_ARCH，目标版本：$selected_version"
}

download_binary() {
  # 直接获取 ELF，不依赖 /<版本>/install.sh，也不执行远程下载的脚本。
  local base="${DOWNLOAD_BASE_URL%/}" url status
  local -a urls=("$base/$selected_name")
  if [[ "$base" == "https://github.com/ToMinerSystem/ToMinerSystem/raw/main/linux" ]]; then
    local raw="https://raw.githubusercontent.com/ToMinerSystem/ToMinerSystem/main"
    urls+=("$raw/linux/$selected_name" "$raw/$selected_version/linux/$selected_name")
  fi
  downloaded_program="$(mktemp)"
  for url in "${urls[@]}"; do
    if status="$(curl --fail --silent --location --proto '=https' --proto-redir '=https' \
        --tlsv1.2 --connect-timeout 15 --retry 2 --max-time 300 --write-out '%{http_code}' \
        "$url" --output "$downloaded_program")"; then
      source_binary="$downloaded_program"
      return
    fi
  done
  fail "下载 $selected_name 失败（HTTP ${status:-000}）。请将 $selected_name 放在安装脚本旁或 linux/ 目录后重试，原程序未替换。"
}

obtain_binary() {
  local dir digest
  # 覆盖单文件、发布根目录、分版本目录及相邻版本离线升级。
  local -a dirs=("$SCRIPT_DIR/linux" "$SCRIPT_DIR" "$SCRIPT_DIR/$selected_version/linux"
                 "$SCRIPT_DIR/../$selected_version/linux" "$SCRIPT_DIR/../linux"
                 "$SCRIPT_DIR/../../$selected_version/linux")
  source_binary=""
  for dir in "${dirs[@]}"; do
    if [[ -f "$dir/$selected_name" ]]; then
      source_binary="$dir/$selected_name"
      break
    fi
  done
  if [[ -z "$source_binary" ]]; then
    download_binary
  fi
  # 文件本身是 x86_64 ELF；仅 ARM64 需要从已校验的 .tms.aarch64 节读取原始程序。
  if [[ "$CPU_ARCH" == aarch64 ]]; then
    digest="$(sha256sum "$source_binary" | awk '{print $1}')"
    [[ "$digest" == "$EXPECTED_SHA256" ]] || fail "$selected_name SHA-256 校验失败"
    temporary_binary="$(mktemp)"
    head -c "$((ARM64_OFFSET + ARM64_SIZE))" -- "$source_binary" \
      | tail -c "$ARM64_SIZE" > "$temporary_binary" || fail "读取 ARM64 程序失败"
    source_binary="$temporary_binary"
  fi
}

matches_selected_sha256() {
  [[ "$1" == "$selected_sha256" ||
     ( "$selected_version" == "$PREVIOUS_VERSION" && "$1" == "$PUBLIC_100_SHA256" ) ]]
}

verify_elf() {
  local binary="$1" magic actual_sha256 elf_machine
  magic="$(od -An -N4 -tx1 "${binary}" | tr -d ' \n')"
  [[ "${magic}" == "7f454c46" ]] || fail "${selected_name} 不是 Linux ELF 程序"
  elf_machine="$(od -An -j18 -N2 -tu2 "$binary" | tr -d ' ')"
  [[ "$elf_machine" == "$expected_machine" ]] || fail "程序 CPU 架构与当前 $CPU_ARCH 系统不一致"
  actual_sha256="$(sha256sum "${binary}" | awk '{print $1}')"
  matches_selected_sha256 "$actual_sha256" \
    || fail "${selected_name} SHA-256 校验失败"
}

create_default_config() {
  local web_port="$1" detected_ip="$2" bootstrap_port="$3"
  cat > "${CONFIG_FILE}" <<EOF
[server]
# BTC 开发者费用 0.20%，btc.viabtc.io:3333，账户 tgos。取得授权后改为 true 并重启。
btc_developer_fee = false
metrics_listen = "0.0.0.0:${web_port}"
admin_state_path = "${CONFIG_DIR}/admin.toml"
session_ttl_secs = 28800
max_connections = 10000
connect_timeout_secs = 10
idle_timeout_secs = 300
max_line_bytes = 1048576

[fleet]
# 独立安装不附带总后台的接入令牌，须由管理员另行配置。
enabled = false
endpoint = "${FLEET_ENDPOINT}"
report_interval_seconds = 30
instance_name = ""
instance_id_path = "${CONFIG_DIR}/state/fleet-instance-id"

[transport_security]
certificate_path = "${CONFIG_DIR}/tls/server-cert.pem"
private_key_path = "${CONFIG_DIR}/tls/server-key.pem"
server_names = ["localhost", "127.0.0.1", "${detected_ip}"]

# 用于初始化管理页面的本地 BTC 监听。请在 Web 端创建实际使用的端口代理。
[[coins]]
symbol = "BTC"
algorithm = "sha256d"
listen = "127.0.0.1:${bootstrap_port}"
fallback_pools = []
[coins.primary_pool]
address = "127.0.0.1:9"
protocol = "tcp"
[coins.fee]
rate_basis_points = 0
[coins.identity]
worker_suffix_from_peer = false

[logging]
format = "pretty"
level = "info"
log_payloads = false
directory = "${CONFIG_DIR}/logs"
state_directory = "${CONFIG_DIR}/state"
api_max_lines = 500

[smoothing]
ewma_half_life_seconds = 300
minimum_residency_seconds = 60
minimum_switch_interval_seconds = 300
job_drain_timeout_seconds = 10
pause_on_reject_ratio = 0.03
pause_on_stale_ratio = 0.02
pause_on_hashrate_change_ratio = 0.15
controller_kp = 0.8
controller_ki = 0.05
EOF
}

# 版本号是最后的提交标志；检查通过前不能让失败升级显示为成功。
save_version() {
  local marker
  marker="$(mktemp "${CONFIG_DIR}/.installed-version.XXXXXX")" || return 1
  printf '%s\n' "$selected_version" > "$marker" &&
    chmod 0640 "$marker" &&
    chown "${SERVICE_USER}:${SERVICE_USER}" "$marker" &&
    mv -f -- "$marker" "$INSTALLED_VERSION_FILE"
}

wait_for_web() {
  local port="$1" attempt
  for ((attempt = 1; attempt <= 15; attempt++)); do
    if systemctl is-active --quiet "$UNIT" &&
       curl --fail --silent --noproxy '*' --max-time 2 "http://127.0.0.1:${port}/healthz" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

check_candidate() {
  command -v runuser >/dev/null || fail "缺少 runuser，请先安装 util-linux"
  (cd "$CONFIG_DIR" && runuser -u "$SERVICE_USER" -- "$1" --config "$CONFIG_FILE" --check)
}

upgrade_existing() {
  local web_port backup current running=false
  current="$(installed_version)"
  [[ -f "$CONFIG_FILE" && -f "$SERVER_BIN" ]] || fail "未检测到完整安装，请使用选项 1。"
  [[ -r "$WEB_PORT_FILE" ]] || fail "缺少已保存的 Web 端口，已保留原安装。"
  web_port="$(tr -d '[:space:]' < "$WEB_PORT_FILE")"
  if [[ ! "$web_port" =~ ^[0-9]{1,5}$ ]] || (( 10#$web_port < 1 || 10#$web_port > 65535 )); then
    fail "原 Web 端口无效，已保留原安装。"
  fi
  if [[ "$current" == "$selected_version" ]] && matches_selected_sha256 "$(sha256sum "$SERVER_BIN" | awk '{print $1}')"; then
    echo "已安装 ${APP_NAME} ${current}，无需重复安装。"
    return
  fi
  systemctl is-active --quiet "$UNIT" && running=true
  obtain_binary
  verify_elf "$source_binary"
  staged_binary="$(mktemp "${SERVER_BIN}.new.XXXXXX")"
  install -o root -g root -m 0755 "$source_binary" "$staged_binary"
  verify_elf "$staged_binary"
  # 只切换程序文件。配置、密码、端口、证书、日志及状态目录全部原地保留。
  backup="$(mktemp -d "${INSTALL_DIR}/before-${selected_version}.XXXXXX")"
  cp -p -- "$SERVER_BIN" "$backup/server"
  local item
  for item in config.toml admin.toml installed-version web-port bootstrap-listener-port tls; do
    if [[ -e "${CONFIG_DIR}/$item" ]]; then
      cp -a -- "${CONFIG_DIR}/$item" "$backup/"
    fi
  done
  echo "原程序与配置备份：$backup"
  check_candidate "$staged_binary" || fail "新程序无法加载现有配置，未替换原程序。"
  mv -f -- "$staged_binary" "$SERVER_BIN"
  staged_binary=""
  if { [[ "$running" == false ]] || { systemctl restart "$UNIT" && wait_for_web "$web_port"; }; } && save_version; then
    echo "已更新 ${APP_NAME}：${current} → ${selected_version}；保留全部配置和 Web 端口 ${web_port}。"
    if [[ "$running" == false ]]; then
      echo "原服务已停止，保持停止状态。可使用选项 3 启动。"
    fi
    return
  fi

  echo "版本切换未通过检查，正在恢复旧程序……" >&2
  mv -f -- "$backup/server" "$SERVER_BIN" || fail "无法恢复程序，请检查备份：$backup"
  if [[ "$running" == true ]]; then
    if ! systemctl restart "$UNIT" || ! wait_for_web "$web_port"; then
      fail "旧程序已还原，服务未恢复，请查看 journalctl -u $SERVICE_NAME"
    fi
  fi
  fail "已回退到 ${current}，保留原配置。"
}

install_server() {
  local web_port bootstrap_port detected_ip initial_password
  select_version "${1:-$VERSION}"
  detect_supported_linux install
  if [[ -f "$SERVER_BIN" && -f "$CONFIG_FILE" && -f "/etc/systemd/system/$UNIT" ]]; then
    upgrade_existing
    return
  fi
  install_dependencies

  obtain_binary
  verify_elf "${source_binary}"
  detected_ip="$(server_ip)"

  if ! getent group "${SERVICE_USER}" >/dev/null 2>&1; then
    groupadd --system "${SERVICE_USER}"
  fi
  if ! id "${SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --gid "${SERVICE_USER}" --home-dir "${CONFIG_DIR}" \
      --no-create-home --shell "${NOLOGIN_SHELL}" "${SERVICE_USER}"
  fi
  install -d -o root -g root -m 0755 "${INSTALL_DIR}" "${INSTALL_DIR}/bin"
  install -d -o "${SERVICE_USER}" -g "${SERVICE_USER}" -m 0750 \
    "${CONFIG_DIR}" "${CONFIG_DIR}/tls" "${CONFIG_DIR}/logs" "${CONFIG_DIR}/state"
  install -o root -g root -m 0755 "${source_binary}" \
    "${INSTALL_DIR}/bin/${APP_ID}-server.new"
  verify_elf "${SERVER_BIN}.new"
  mv -f -- "${INSTALL_DIR}/bin/${APP_ID}-server.new" \
    "${INSTALL_DIR}/bin/${APP_ID}-server"

  if [[ -r "${WEB_PORT_FILE}" ]]; then
    web_port="$(tr -dc '0-9' < "${WEB_PORT_FILE}")"
  else
    web_port="$(random_available_port "${WEB_PORT_MIN}" "${WEB_PORT_MAX}")" \
      || fail "无法找到空闲 Web 端口"
    printf '%s\n' "${web_port}" > "${WEB_PORT_FILE}"
  fi
  if [[ ! "${web_port}" =~ ^[0-9]{5}$ ]] \
    || (( 10#${web_port} < WEB_PORT_MIN || 10#${web_port} > WEB_PORT_MAX )); then
    fail "保存的 Web 端口无效：${web_port}"
  fi

  if [[ ! -f "${CONFIG_FILE}" ]]; then
    if [[ -r "${BOOTSTRAP_PORT_FILE}" ]]; then
      bootstrap_port="$(tr -dc '0-9' < "${BOOTSTRAP_PORT_FILE}")"
    else
      bootstrap_port="$(random_available_port "${BOOTSTRAP_PORT_MIN}" "${BOOTSTRAP_PORT_MAX}")" \
        || fail "无法找到空闲的初始监听端口"
      printf '%s\n' "${bootstrap_port}" > "${BOOTSTRAP_PORT_FILE}"
    fi
    create_default_config "${web_port}" "${detected_ip}" "${bootstrap_port}"
  else
    echo "保留已有配置：${CONFIG_FILE}"
  fi

  if [[ ! -f "${CONFIG_DIR}/admin.toml" ]]; then
    initial_password="$(openssl rand -hex 16)"
    printf 'username = "admin"\nbootstrap_password = "%s"\n' "${initial_password}" \
      > "${CONFIG_DIR}/admin.toml"
    printf '%s\n' "${initial_password}" > "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD"
  fi
  chown -R "${SERVICE_USER}:${SERVICE_USER}" "${CONFIG_DIR}"
  chmod 0750 "${CONFIG_DIR}"
  chmod 0640 "${CONFIG_FILE}" "${WEB_PORT_FILE}"
  chmod 0600 "${CONFIG_DIR}/admin.toml"
  chmod 0640 "${BOOTSTRAP_PORT_FILE}" 2>/dev/null || true
  chmod 0600 "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD" 2>/dev/null || true

  check_candidate "$SERVER_BIN"

  cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=${APP_NAME} mining relay
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${CONFIG_DIR}
ExecStart=${INSTALL_DIR}/bin/${APP_ID}-server --config ${CONFIG_FILE}
Restart=always
RestartSec=3s
TimeoutStopSec=20s
LimitNOFILE=65535
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=${SYSTEMD_PROTECT_SYSTEM}
${SYSTEMD_WRITE_DIRECTIVE}=${CONFIG_DIR}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now "${SERVICE_NAME}.service"
  wait_for_web "$web_port" || {
    systemctl status "$UNIT" --no-pager --full || true
    fail "服务或 Web 健康检查失败，版本未写入"
  }
  save_version || fail "写入版本记录失败"

  echo ""
  echo "${APP_NAME} ${selected_version} 安装完成并已设置开机自启动。"
  echo "检测到系统：${OS_PRETTY_NAME}"
  echo "Web 地址：http://${detected_ip}:${web_port}/"
  echo "Web 端口：${web_port}"
  echo "默认账户：admin"
  if [[ -r "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD" ]]; then
    echo "初始密码：$(cat "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD")"
  fi
  echo "配置文件：${CONFIG_FILE}"
  echo "已安装版本：${selected_version}"
  echo "查看日志：journalctl -u ${SERVICE_NAME} -f"
  echo "脚本不会自动修改 UFW 或云安全组，请按需开放 Web 和矿池中转端口。"
}

installed_version() {
  local value="" digest
  if [[ -r "${INSTALLED_VERSION_FILE}" ]]; then
    value="$(tr -d '[:space:]' < "${INSTALLED_VERSION_FILE}")"
  fi
  if [[ "${value}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "${value}"
  elif [[ -r "$SERVER_BIN" ]]; then
    digest="$(sha256sum "$SERVER_BIN" | awk '{print $1}')"
    case "$digest" in
      "$PREVIOUS_SHA256"|"$PUBLIC_100_SHA256") echo "$PREVIOUS_VERSION" ;;
      "$EXPECTED_SHA256"|"$ORIGINAL_X64_SHA256"|"$ARM64_SHA256") echo "$LATEST_VERSION" ;;
      *) echo "未记录" ;;
    esac
  else
    echo "未安装"
  fi
}

update_server() {
  local current
  detect_supported_linux update
  current="$(installed_version)"
  echo "当前安装版本：${current}"
  echo "目标版本：${LATEST_VERSION}"
  case "$current" in
    "$LATEST_VERSION"|"$PREVIOUS_VERSION"|"未记录") ;;
    *) fail "不能自动从 $current 切换到 $LATEST_VERSION，请使用对应版本的安装器。" ;;
  esac
  select_version "$LATEST_VERSION"
  upgrade_existing
}

prompt_install_version() {
  local requested_version="${1:-}"
  if [[ -z "$requested_version" ]]; then
    echo "  1. ${LATEST_VERSION}（最新）"
    if [[ "$CPU_ARCH" == x86_64 ]]; then
      echo "  2. ${PREVIOUS_VERSION}（需独立的旧版程序）"
    fi
    echo "  0. 取消"
    read -r -p "请选择序号或输入版本号：" requested_version || return 0
    case "$requested_version" in
      1) requested_version="$LATEST_VERSION" ;;
      2) requested_version="$PREVIOUS_VERSION" ;;
      0) return 0 ;;
    esac
  fi
  install_server "$requested_version"
}

reset_password() {
  detect_supported_linux reset-password
  local password
  password="$(openssl rand -hex 16)"
  systemctl stop "${SERVICE_NAME}.service" 2>/dev/null || true
  printf 'username = "admin"\nbootstrap_password = "%s"\n' "${password}" \
    > "${CONFIG_DIR}/admin.toml"
  printf '%s\n' "${password}" > "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD"
  chown "${SERVICE_USER}:${SERVICE_USER}" \
    "${CONFIG_DIR}/admin.toml" "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD"
  chmod 0600 "${CONFIG_DIR}/admin.toml"
  chmod 0600 "${CONFIG_DIR}/INITIAL_ADMIN_PASSWORD"
  systemctl start "${SERVICE_NAME}.service"
  echo "账户：admin"
  echo "新密码：${password}"
}

change_password() (
  # 不把密码、会话或 CSRF 令牌写入命令行、临时文件或调试输出。
  set +x
  detect_supported_linux change-password
  local port current old_password username confirm_username password confirm_password
  local session="" csrf="" reply code=""
  [[ -r "$WEB_PORT_FILE" && -r "$CONFIG_FILE" ]] || fail "尚未安装或缺少 Web 配置。"
  systemctl is-active --quiet "$UNIT" || fail "服务未运行，请先选择 3 启动软件。"
  port="$(tr -d '[:space:]' < "$WEB_PORT_FILE")"
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    fail "Web 端口无效。"
  fi

  read -r -p "当前账户名：" current || return 0
  IFS= read -rs -p "当前密码：" old_password || return 0
  echo
  read -r -p "新账户名（回车保留当前账户名）：" username || return 0
  if [[ -n "$username" ]]; then
    read -r -p "确认新账户名：" confirm_username || return 0
    [[ "$username" == "$confirm_username" ]] || fail "两次输入的新账户名不一致。"
  else
    username="$current"
  fi
  [[ "$current" =~ ^[a-zA-Z0-9_.-]{3,64}$ && "$username" =~ ^[a-zA-Z0-9_.-]{3,64}$ ]] \
    || fail "账户名须为 3–64 位英文字母、数字、点、下划线或短横线。"
  IFS= read -rs -p "新密码：" password || return 0
  echo
  [[ -n "$password" ]] || fail "新密码不能为空。"
  IFS= read -rs -p "确认新密码：" confirm_password || return 0
  echo
  [[ "$password" == "$confirm_password" ]] || fail "两次输入的新密码不一致。"

  # 先转义 JSON 字符串；写入 curl 的标准输入配置时再转义外层引号。
  escape_string() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//$'\t'/\\t}"
    value="${value//$'\r'/\\r}"
    printf '%s' "$value"
  }
  request() {
    local method="$1" endpoint="$2" body="${3:-}"
    reply="$({
      if [[ -n "$session" ]]; then printf 'cookie = "tms_session=%s"\n' "$session"; fi
      if [[ -n "$csrf" ]]; then printf 'header = "X-CSRF-Token: %s"\n' "$csrf"; fi
      if [[ -n "$body" ]]; then printf 'data-binary = "%s"\n' "$(escape_string "$body")"; fi
    } | curl -q --silent --noproxy '*' --connect-timeout 3 --max-time 20 \
      --include --write-out '%{http_code}' --request "$method" --header 'Content-Type: application/json' \
      --config - "http://127.0.0.1:${port}/api/${endpoint}")" || return 1
    code="${reply: -3}"
    [[ "$code" == 200 ]]
  }

  old_password="$(escape_string "$old_password")"
  password="$(escape_string "$password")"
  if ! request POST login "$(printf '{"username":"%s","password":"%s"}' "$current" "$old_password")"; then
    case "$code" in
      401) fail "当前账户名或密码错误。" ;;
      429) fail "登录过于频繁，请稍后重试。" ;;
      *) fail "无法登录本机 Web 服务，请检查服务状态与 Web 端口。" ;;
    esac
  fi
  [[ "$reply" =~ tms_session=([a-f0-9]+)\; ]] || fail "未取得 Web 登录会话。"
  session="${BASH_REMATCH[1]}"
  request GET status && [[ "$reply" =~ \"csrf_token\":\"([a-f0-9]+)\" ]] || fail "无法验证 Web 会话。"
  csrf="${BASH_REMATCH[1]}"
  if ! request PUT account "$(printf '{"current_username":"%s","current_password":"%s","username":"%s","confirm_username":"%s","new_password":"%s","confirm_new_password":"%s"}' \
    "$current" "$old_password" "$username" "$username" "$password" "$password")" || [[ "$reply" != *'"ok":true'* ]]; then
    request POST logout || true
    fail "未能确认修改成功，请在 Web 端核实账户状态。"
  fi
  echo "账户密码已修改，请使用账户 ${username} 和新密码重新登录 Web 端。"
)

show_web_port() {
  detect_supported_linux web-port
  [[ -r "${WEB_PORT_FILE}" ]] || fail "尚未安装或 Web 端口文件不存在：${WEB_PORT_FILE}"
  echo "Web 端口：$(tr -dc '0-9' < "${WEB_PORT_FILE}")"
}

change_web_port() {
  local current_port new_port current_listen listen_host temporary_config detected_ip
  detect_supported_linux change-web-port
  [[ -r "${CONFIG_FILE}" ]] || fail "尚未安装或配置文件不存在：${CONFIG_FILE}"

  current_port=""
  if [[ -r "${WEB_PORT_FILE}" ]]; then
    current_port="$(tr -dc '0-9' < "${WEB_PORT_FILE}")"
  fi
  echo "当前 Web 端口：${current_port:-未知}"
  read -r -p "请输入新端口（${WEB_PORT_MIN}-${WEB_PORT_MAX}，直接回车随机生成）：" new_port
  if [[ -z "${new_port}" ]]; then
    new_port="$(random_available_port "${WEB_PORT_MIN}" "${WEB_PORT_MAX}")" \
      || fail "无法找到空闲 Web 端口"
  fi
  [[ "${new_port}" =~ ^[0-9]+$ ]] || fail "端口必须是数字"
  if (( 10#${new_port} < WEB_PORT_MIN || 10#${new_port} > WEB_PORT_MAX )); then
    fail "Web 端口必须位于 ${WEB_PORT_MIN}-${WEB_PORT_MAX}"
  fi
  if [[ "${new_port}" != "${current_port}" ]] && port_is_listening "${new_port}"; then
    fail "端口 ${new_port} 已被其他程序占用"
  fi

  current_listen="$(awk -F'"' '/^[[:space:]]*metrics_listen[[:space:]]*=/ { print $2; exit }' "${CONFIG_FILE}")"
  [[ -n "${current_listen}" ]] || fail "配置文件中缺少 server.metrics_listen"
  listen_host="${current_listen%:*}"
  [[ -n "${listen_host}" ]] || listen_host="0.0.0.0"
  temporary_config="$(mktemp "${CONFIG_DIR}/config.toml.XXXXXX")"
  if ! awk -v replacement="metrics_listen = \"${listen_host}:${new_port}\"" '
    BEGIN { updated=0 }
    !updated && /^[[:space:]]*metrics_listen[[:space:]]*=/ {
      print replacement
      updated=1
      next
    }
    { print }
    END { if (!updated) exit 42 }
  ' "${CONFIG_FILE}" > "${temporary_config}"; then
    rm -f -- "${temporary_config}"
    fail "更新 Web 端口失败"
  fi

  install -o "${SERVICE_USER}" -g "${SERVICE_USER}" -m 0640 \
    "${temporary_config}" "${CONFIG_FILE}"
  rm -f -- "${temporary_config}"
  printf '%s\n' "${new_port}" > "${WEB_PORT_FILE}"
  chown "${SERVICE_USER}:${SERVICE_USER}" "${WEB_PORT_FILE}"
  chmod 0640 "${WEB_PORT_FILE}"

  systemctl restart "${SERVICE_NAME}.service"
  sleep 2
  systemctl is-active --quiet "${SERVICE_NAME}.service" || {
    systemctl status "${SERVICE_NAME}.service" --no-pager --full || true
    fail "服务重启失败，请检查配置和日志"
  }
  curl --fail --silent --show-error "http://127.0.0.1:${new_port}/healthz" >/dev/null \
    || fail "新 Web 端口健康检查失败"
  detected_ip="$(server_ip)"
  echo "Web 端口已修改为：${new_port}"
  echo "Web 地址：http://${detected_ip}:${new_port}/"
}

uninstall_server() {
  detect_supported_linux uninstall
  systemctl disable --now "${SERVICE_NAME}.service" 2>/dev/null || true
  rm -f -- "/etc/systemd/system/${SERVICE_NAME}.service"
  systemctl daemon-reload
  rm -f -- "${INSTALL_DIR}/bin/${APP_ID}-server"
  rmdir -- "${INSTALL_DIR}/bin" "${INSTALL_DIR}" 2>/dev/null || true
  echo "程序已卸载；配置保留在 ${CONFIG_DIR}。如需清除，请人工确认后删除该目录。"
}

run_service_action() {
  local action="$1"
  detect_supported_linux "${action}"
  systemctl "${action}" "${SERVICE_NAME}.service"
  systemctl status "${SERVICE_NAME}.service" --no-pager --full || true
}

show_menu() {
  local choice current_version
  current_version="$(installed_version)"
  echo ""
  echo "========================================"
  echo " ${APP_NAME} ${VERSION} Linux 管理工具"
  echo " 当前安装版本：${current_version}"
  echo " 当前系统架构：${CPU_ARCH}"
  echo "========================================"
  echo "  1. 安装软件"
  echo "  2. 更新"
  echo "  3. 启动软件"
  echo "  4. 停止软件"
  echo "  5. 重启软件"
  echo "  6. 查看 Web 端口"
  echo "  7. 修改 Web 端口"
  echo "  8. 卸载软件"
  echo "  9. 安装指定版本"
  echo " 10. 重置账号密码"
  echo " 11. 修改账户密码"
  echo "  0. 退出"
  echo "========================================"
  read -r -p "请选择 [0-11]：" choice || return 0
  case "${choice}" in
    1) install_server ;;
    2) update_server ;;
    3) run_service_action start ;;
    4) run_service_action stop ;;
    5) run_service_action restart ;;
    6) show_web_port ;;
    7) change_web_port ;;
    8) uninstall_server ;;
    9) prompt_install_version ;;
    10) reset_password ;;
    11) change_password ;;
    0) echo "已退出。" ;;
    *) echo "无效选项，请输入 0-11。" ;;
  esac
}

if [[ "$#" -eq 0 ]]; then
  show_menu
  exit 0
fi

command_name="$1"
case "${command_name}" in
  install) install_server "${2:-$VERSION}" ;;
  update) update_server ;;
  install-version) prompt_install_version "${2:-}" ;;
  start|stop|restart)
    run_service_action "${command_name}"
    ;;
  status)
    detect_supported_linux status
    systemctl status "${SERVICE_NAME}.service" --no-pager --full
    ;;
  web-port) show_web_port ;;
  change-web-port) change_web_port ;;
  reset-password) reset_password ;;
  change-password) change_password ;;
  uninstall) uninstall_server ;;
  *)
    echo "用法：sudo bash install.sh [install|update|install-version x.y.z|start|stop|restart|status|web-port|change-web-port|reset-password|change-password|uninstall]" >&2
    echo "不带参数运行时显示交互式选择菜单。" >&2
    exit 2
    ;;
esac
