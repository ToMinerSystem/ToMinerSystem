#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="1.0.1"

# Customer customization: change this block for white-label builds.
APP_NAME="ToMinerSystem TMS"
APP_ID="tominersystem"
DOWNLOAD_HOST="https://github.com/ToMinerSystem/ToMinerSystem/raw/main/TMS/linux"
SERVICE_NAME="ToMinerSystem-TMS"

# TMS-1.0.1 是 x86_64 ELF，末尾紧接同版本的原始 ARM64 ELF，两个程序均未压缩。
readonly PROGRAM_NAME="TMS-${VERSION}"
readonly PROGRAM_SHA256="8b4ec28cc17da0a9c10db86f920fa9b8779d360b56325a48ec2535524fa7dfa0"
readonly X86_64_BYTES=5426904
# Linux 二进制采用 glibc 2.17 兼容基线，系统识别用于自动选择依赖安装方式。

readonly VERSION APP_NAME APP_ID DOWNLOAD_HOST SERVICE_NAME
readonly SERVICE_USER="${APP_ID}"
readonly INSTALL_DIR="${TMS_LOCAL_INSTALL_DIR:-/opt/ToMinerSystem-TMS}"
readonly CONFIG_DIR="${TMS_LOCAL_CONFIG_DIR:-/etc/ToMinerSystem-TMS}"
readonly CONFIG_FILE="${CONFIG_DIR}/local-relay.toml"
readonly WEB_PORT_FILE="${CONFIG_DIR}/web-port"
readonly INSTALLED_VERSION_FILE="${CONFIG_DIR}/installed-version"
readonly INSTALLED_ARCH_FILE="${CONFIG_DIR}/installed-architecture"
readonly INSTALLED_BINARY_NAME="TMS"
readonly BINARY="${INSTALL_DIR}/bin/${INSTALLED_BINARY_NAME}"
readonly UNIT="${SERVICE_NAME}.service"
readonly UNIT_FILE="/etc/systemd/system/${UNIT}"
readonly LEGACY_SERVICE_NAME="tominersystem-tms"
readonly LEGACY_CONFIG_DIR="/etc/tominersystem-tms"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly DOWNLOAD_BASE_URL="${TMS_DOWNLOAD_BASE_URL:-${DOWNLOAD_HOST}}"
readonly WEB_PORT_MIN=52347
readonly WEB_PORT_MAX=61892

OS_ID=""
OS_PRETTY_NAME=""
PACKAGE_FAMILY=""
CPU_ARCH=""
EXPECTED_ELF_MACHINE=""
NOLOGIN_SHELL="/sbin/nologin"
SYSTEMD_PROTECT_SYSTEM="strict"
SYSTEMD_WRITE_DIRECTIVE="ReadWritePaths"

downloaded_program=""
selected_binary_name=""
staged_binary=""
backup_dir=""
rollback_needed=false
was_active=false
was_stopped=false
legacy_active=false
legacy_enabled=false
new_unit=false
restart_pending=false

rollback() {
  echo "安装未完成，正在恢复更新前的程序和配置。" >&2
  local failed=false name
  systemctl stop "${UNIT}" >/dev/null 2>&1 || true
  if [[ -f "${backup_dir}/TMS" ]]; then
    if ! cp -a -- "${backup_dir}/TMS" "${BINARY}.restore" || ! mv -fT -- "${BINARY}.restore" "${BINARY}"; then
      failed=true
    fi
  else
    rm -f -- "${BINARY}" || failed=true
  fi
  if [[ "${new_unit}" == true ]]; then
    systemctl disable "${UNIT}" >/dev/null 2>&1 || true
    rm -f -- "${UNIT_FILE}" || failed=true
  else
    cp -a -- "${backup_dir}/unit" "${UNIT_FILE}" || failed=true
  fi
  # 仅清理新程序可能创建、且备份中不存在的文件，不删除用户的其他文件。
  for name in local-relay.toml.bak synced-server-ca.pem installed-version installed-architecture; do
    if [[ ! -e "${backup_dir}/config/${name}" ]]; then
      rm -f -- "${CONFIG_DIR}/${name}" || failed=true
    fi
  done
  cp -a -- "${backup_dir}/config/." "${CONFIG_DIR}/" || failed=true
  systemctl daemon-reload || failed=true
  if [[ "${was_active}" == true ]]; then systemctl start "${UNIT}" || failed=true; fi
  if [[ "${legacy_enabled}" == true ]]; then systemctl enable "${LEGACY_SERVICE_NAME}.service" || failed=true; fi
  if [[ "${legacy_active}" == true ]]; then systemctl start "${LEGACY_SERVICE_NAME}.service" || failed=true; fi
  if [[ "${failed}" == true ]]; then
    echo "自动恢复不完整，请检查备份：${backup_dir}" >&2
  else
    echo "已恢复到更新前的状态。备份：${backup_dir}" >&2
  fi
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM HUP
  set +e
  if [[ "${rollback_needed}" == true ]]; then
    rollback
  elif [[ "${restart_pending}" == true ]]; then
    if [[ "${was_active}" == true ]]; then systemctl start "${UNIT}"; fi
    if [[ "${legacy_active}" == true ]]; then systemctl start "${LEGACY_SERVICE_NAME}.service"; fi
  fi
  if [[ -n "${staged_binary}" ]]; then rm -f -- "${staged_binary}"; fi
  if [[ -n "${downloaded_program}" ]]; then rm -f -- "${downloaded_program}"; fi
  exit "${status}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

fail() {
  echo "错误：$*" >&2
  exit 1
}

version_is_valid() {
  [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

detect_cpu_architecture() {
  local machine
  machine="$(uname -m)" || fail "无法识别服务器架构"
  case "${machine,,}" in
    x86_64|amd64)
      CPU_ARCH="x86_64"
      EXPECTED_ELF_MACHINE="62"
      ;;
    aarch64|arm64)
      CPU_ARCH="aarch64"
      EXPECTED_ELF_MACHINE="183"
      ;;
    *)
      fail "不支持的 CPU 架构：${machine}。当前版本支持 x86_64 和 aarch64（ARM64）"
      ;;
  esac
}

detect_supported_linux() {
  local systemd_version
  [[ "${EUID}" -eq 0 ]] \
    || fail "请使用 root 权限运行：sudo bash install.sh ${1:-install}"
  [[ -r /etc/os-release ]] || fail "无法识别 Linux 系统：缺少 /etc/os-release"

  OS_ID="$(awk -F= '$1 == "ID" { value=$2; gsub(/^"|"$/, "", value); print tolower(value); exit }' /etc/os-release)"
  OS_PRETTY_NAME="$(awk -F= '$1 == "PRETTY_NAME" { value=substr($0, index($0, "=") + 1); gsub(/^"|"$/, "", value); print value; exit }' /etc/os-release)"
  case "${OS_ID}" in
    ubuntu|debian)
      PACKAGE_FAMILY="debian"
      ;;
    centos|rhel|rocky|almalinux|ol|fedora)
      PACKAGE_FAMILY="rpm"
      ;;
    *)
      fail "不支持的 Linux 系统：${OS_PRETTY_NAME:-${OS_ID:-unknown}}。当前支持 Ubuntu、Debian、CentOS、RHEL、Rocky Linux、AlmaLinux、Oracle Linux 和 Fedora"
      ;;
  esac

  detect_cpu_architecture
  command -v systemctl >/dev/null 2>&1 || fail "当前 Linux 系统没有 systemd"
  if command -v nologin >/dev/null 2>&1; then
    NOLOGIN_SHELL="$(command -v nologin)"
  fi
  systemd_version="$(systemctl --version | awk 'NR == 1 { print $2; exit }')"
  if [[ "${systemd_version}" =~ ^[0-9]+$ ]] && (( systemd_version < 231 )); then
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
    rpm)
      if command -v dnf >/dev/null 2>&1; then
        dnf install -y ca-certificates curl iproute openssl shadow-utils util-linux
      elif command -v yum >/dev/null 2>&1; then
        yum install -y ca-certificates curl iproute openssl shadow-utils util-linux
      else
        fail "RPM 系统中未找到 dnf 或 yum"
      fi
      update-ca-trust 2>/dev/null || true
      ;;
    *)
      fail "未初始化 Linux 包管理器"
      ;;
  esac
}

port_is_listening() {
  local port="$1"
  ss -H -ltn 2>/dev/null | awk -v expected="${port}" '
    { value=$4; sub(/^.*:/, "", value); if (value == expected) found=1 }
    END { exit(found ? 0 : 1) }
  '
}

random_web_port() {
  local random_value candidate
  for _ in {1..256}; do
    random_value="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')"
    candidate=$((WEB_PORT_MIN + random_value % (WEB_PORT_MAX - WEB_PORT_MIN + 1)))
    if ! port_is_listening "${candidate}"; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

binary_name_for() {
  local release_version="$1"
  if [[ "$release_version" == "$VERSION" ]]; then
    echo "$PROGRAM_NAME"
  else
    echo "TMS-${release_version}-linux-${CPU_ARCH}"
  fi
}

expected_sha256_for() {
  local release_version="$1"
  case "${release_version}:${CPU_ARCH}" in
    1.0.0:x86_64)
      echo "4c2d6df5a3216a908e6934b3f23aa0b6577ccef2233029d67fcc3cb7dd83c51d"
      ;;
    1.0.0:aarch64)
      echo "8200ce47c18581231ecbf4a2b9fa83979859aff18817bc040a8402e0059551cb"
      ;;
    1.0.1:x86_64)
      echo "4ef26d8c2c8a32817189fc504f1a2477e8084147a977a81dbbf7f3a59152fb75"
      ;;
    1.0.1:aarch64)
      echo "324498f00cb2b6d13ee254ab7d31e4afceff52b9a8e554da891b7c7f0b915b51"
      ;;
    *)
      return 1
      ;;
  esac
}

select_native_program() {
  local program="$1" destination="$2" digest
  digest="$(sha256sum "$program" | awk '{print $1}')"
  [[ "$digest" == "$PROGRAM_SHA256" ]] || fail "$PROGRAM_NAME SHA-256 校验失败，请重新获取完整程序"
  # tail -c +N 从第 N 个字节开始，位置从 1 起算。写入后还会校验单架构 ELF。
  case "$CPU_ARCH" in
    x86_64) head -c "$X86_64_BYTES" -- "$program" > "$destination" ;;
    aarch64) tail -c "+$((X86_64_BYTES + 1))" -- "$program" > "$destination" ;;
    *) fail "不支持的 CPU 架构：$CPU_ARCH" ;;
  esac
}

obtain_release() {
  local release_version="$1" destination="$2" dir source=""
  local -a dirs=("$SCRIPT_DIR/linux" "$SCRIPT_DIR")
  selected_binary_name="$(binary_name_for "$release_version")"
  # 新版不携带旧程序。仅在用户明确选择旧版时查找历史目录或下载独立旧文件。
  if [[ "$release_version" == 1.0.0 ]]; then
    dirs+=("$SCRIPT_DIR/../1.0.0/linux" "$SCRIPT_DIR/linux/1.0.0" "$SCRIPT_DIR/../../1.0.0/TMS/linux")
  fi
  for dir in "${dirs[@]}"; do
    if [[ -f "$dir/$selected_binary_name" ]]; then
      source="$dir/$selected_binary_name"
      break
    fi
  done
  if [[ -z "$source" ]]; then
    downloaded_program="$(mktemp)"
    curl --fail --location --proto '=https' --tlsv1.2 --retry 2 --connect-timeout 15 --max-time 180 \
      "${DOWNLOAD_BASE_URL%/}/${selected_binary_name}" --output "$downloaded_program" \
      || fail "下载 ${selected_binary_name} 失败，请将该程序放在安装脚本旁"
    source="$downloaded_program"
  fi
  if [[ "$release_version" == "$VERSION" ]]; then
    select_native_program "$source" "$destination"
  else
    cat -- "$source" > "$destination"
  fi
}

verify_release() {
  local binary="$1" release_version="$2" magic expected_sha256 actual_sha256 elf_machine
  magic="$(od -An -N4 -tx1 "${binary}" | tr -d ' \n')"
  [[ "${magic}" == "7f454c46" ]] || fail "${selected_binary_name} 不是 Linux ELF 程序"
  elf_machine="$(od -An -j18 -N2 -tu2 "${binary}" | tr -d ' ')"
  [[ "${elf_machine}" == "${EXPECTED_ELF_MACHINE}" ]] \
    || fail "下载程序的 CPU 架构与当前 ${CPU_ARCH} 系统不一致"

  expected_sha256="$(expected_sha256_for "${release_version}")" \
    || fail "安装脚本中没有 TMS ${release_version} ${CPU_ARCH} 的 SHA-256 校验值"
  actual_sha256="$(sha256sum "${binary}" | awk '{print tolower($1)}')"
  if [[ "$actual_sha256" != "$expected_sha256" ]]; then
    # GitHub 原版 1.0.0 使用不同于离线包的构建，按版本和架构严格匹配。
    case "$release_version:$CPU_ARCH:$actual_sha256" in
      1.0.0:x86_64:ed04a5b24174c109a47a7ce4d62b6113187baedbdb704326f8f569ffed1d1a3f) ;;
      1.0.0:aarch64:40311bfa2275990d8aebdfe0a8f1e60b50722280002b5507712a582a3b657c3e) ;;
      *) fail "$selected_binary_name SHA-256 校验失败" ;;
    esac
  fi
}

installed_version() {
  local value=""
  if [[ -r "${INSTALLED_VERSION_FILE}" ]]; then
    value="$(tr -d '[:space:]' < "${INSTALLED_VERSION_FILE}")"
  fi
  if version_is_valid "${value}"; then
    echo "${value}"
  else
    echo "未安装"
  fi
}

installed_architecture() {
  if [[ -r "${INSTALLED_ARCH_FILE}" ]]; then
    tr -d '[:space:]' < "${INSTALLED_ARCH_FILE}"
  else
    echo "未记录"
  fi
}

prepare_config() {
  if ! getent group "${SERVICE_USER}" >/dev/null 2>&1; then
    groupadd --system "${SERVICE_USER}"
  fi
  if ! id "${SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --gid "${SERVICE_USER}" --home-dir "${CONFIG_DIR}" \
      --no-create-home --shell "${NOLOGIN_SHELL}" "${SERVICE_USER}"
  fi
  if [[ ! -d "${CONFIG_DIR}" ]]; then
    install -d -o "${SERVICE_USER}" -g "${SERVICE_USER}" -m 0750 "${CONFIG_DIR}"
  fi
  if [[ ! -e "${CONFIG_FILE}" && -r "${LEGACY_CONFIG_DIR}/local-relay.toml" ]]; then
    # 旧目录中的 CA、备份及自定义证书与 TOML 一同迁移，不覆盖新目录的已有文件。
    cp -an -- "${LEGACY_CONFIG_DIR}/." "${CONFIG_DIR}/"
  fi
  if [[ ! -e "${CONFIG_FILE}" ]]; then
    install -o "${SERVICE_USER}" -g "${SERVICE_USER}" -m 0640 /dev/stdin "${CONFIG_FILE}" <<'EOF'
log_level = "info"
web_identity = ""
identity_confirmed = false
routes = []
EOF
  fi
  if [[ ! -e "${WEB_PORT_FILE}" ]]; then
    local port
    port="$(random_web_port)" || fail "无法找到空闲 Web 端口"
    printf '%s\n' "${port}" | install -o "${SERVICE_USER}" -g "${SERVICE_USER}" -m 0640 /dev/stdin "${WEB_PORT_FILE}"
  fi
}

snapshot_installation() {
  install -d -m 0700 "${INSTALL_DIR}/backups"
  backup_dir="$(mktemp -d "${INSTALL_DIR}/backups/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX")"
  if [[ -f "${BINARY}" ]]; then cp -a -- "${BINARY}" "${backup_dir}/TMS"; fi
  if [[ -f "${UNIT_FILE}" ]]; then
    cp -a -- "${UNIT_FILE}" "${backup_dir}/unit"
  else
    new_unit=true
  fi
  if [[ "${new_unit}" == false ]]; then
    case "$(systemctl is-active "${UNIT}" 2>/dev/null || true)" in
      active|activating|reloading) was_active=true ;;
      inactive|deactivating) was_stopped=true ;;
    esac
  fi
  if [[ "${new_unit}" == true ]]; then
    if systemctl is-active --quiet "${LEGACY_SERVICE_NAME}.service"; then legacy_active=true; fi
    if systemctl is-enabled --quiet "${LEGACY_SERVICE_NAME}.service" 2>/dev/null; then legacy_enabled=true; fi
  fi
  # 先停写再快照，避免同步线程在复制配置时写入。快照失败也要恢复原服务。
  restart_pending=true
  if [[ "${new_unit}" == false ]]; then
    systemctl stop "${UNIT}"
  fi
  if [[ "${legacy_active}" == true ]]; then systemctl stop "${LEGACY_SERVICE_NAME}.service"; fi
  cp -a -- "${CONFIG_DIR}/." "${backup_dir}/config" || fail "无法备份 TMS 配置，未替换程序"
  rollback_needed=true
  restart_pending=false
  if [[ "${legacy_enabled}" == true ]]; then systemctl disable "${LEGACY_SERVICE_NAME}.service"; fi
}

write_service() {
  local web_port="$1"
  if [[ "${new_unit}" == false ]]; then
    # 旧安装器写入的通配地址会被两个版本的本地控制台拒绝。只修复该参数。
    if grep -q '^ExecStart=.* --web-listen 0\.0\.0\.0:' "${UNIT_FILE}"; then
      sed -i '/^ExecStart=/s/ --web-listen 0\.0\.0\.0:/ --web-listen 127.0.0.1:/' "${UNIT_FILE}"
    fi
    return
  fi
  cat > "${UNIT_FILE}" <<EOF
[Unit]
Description=${APP_NAME} local encrypted relay
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${CONFIG_DIR}
ExecStart=${INSTALL_DIR}/bin/${INSTALLED_BINARY_NAME} --headless --web-listen 127.0.0.1:${web_port} --config ${CONFIG_FILE}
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
}

verify_service() {
  local port="$1" wanted="$2"
  for _ in {1..15}; do
    if systemctl is-active --quiet "${UNIT}" && \
       curl --noproxy '*' --fail --silent --max-time 2 "http://127.0.0.1:${port}/api/status" \
         | grep -F "\"version\":\"${wanted}\"" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  fail "TMS ${wanted} 健康检查失败，请查看 journalctl -u ${SERVICE_NAME}"
}

write_marker() {
  local file="$1" value="$2" tmp
  tmp="$(mktemp "${file}.XXXXXXXX")"
  printf '%s\n' "${value}" > "${tmp}"
  chmod 0644 "${tmp}"
  mv -fT -- "${tmp}" "${file}"
}

install_tms() {
  local requested_version="${1:-${VERSION}}" mode="${2:-install}" web_port current_version
  case "${requested_version}" in
    1.0.0|1.0.1) ;;
    *) fail "可安装版本为 1.0.0 或 1.0.1" ;;
  esac
  detect_supported_linux "${mode}"
  echo "自动识别服务器架构：${CPU_ARCH}，将安装 TMS ${requested_version}"
  if ! command -v flock >/dev/null; then install_dependencies; fi
  install -d -o root -g root -m 0755 "${INSTALL_DIR}" "${INSTALL_DIR}/bin"
  exec 9>"${INSTALL_DIR}/.install.lock"
  flock -n 9 || fail "另一个 TMS 安装或更新任务正在运行"
  current_version="$(installed_version)"
  if [[ "${mode}" == update ]]; then
    [[ -f "${BINARY}" ]] || fail "尚未安装 TMS，请先选择安装"
    case "${current_version}" in
      1.0.0|1.0.1|未安装) ;;
      *) fail "无法从 ${current_version} 自动更新到 ${VERSION}，请先确认版本" ;;
    esac
    echo "当前版本：${current_version}，目标版本：${requested_version}，架构：${CPU_ARCH}"
  fi
  if [[ -e "${BINARY}" || -e "${INSTALLED_VERSION_FILE}" ]]; then
    [[ -s "${CONFIG_FILE}" && -s "${WEB_PORT_FILE}" ]] \
      || fail "原配置或管理端口文件缺失，已停止以避免重置设置：${CONFIG_DIR}"
  fi
  if [[ "${mode}" == update && "${current_version}" == "${VERSION}" \
        && "$(installed_architecture)" == "${CPU_ARCH}" \
        && "$(sha256sum "${BINARY}" | awk '{print $1}')" == "$(expected_sha256_for "${VERSION}")" ]]; then
    echo "当前已是 TMS ${VERSION}，无需重启。"
    return 0
  fi

  # 本地已有完整依赖和程序时，升级不依赖 GitHub API 或软件源。
  if ! command -v curl >/dev/null || ! command -v ss >/dev/null || ! command -v useradd >/dev/null; then
    install_dependencies
  fi
  staged_binary="$(mktemp "${INSTALL_DIR}/bin/.TMS.XXXXXXXX")"
  obtain_release "${requested_version}" "${staged_binary}"
  verify_release "${staged_binary}" "${requested_version}"
  chmod 0755 "${staged_binary}"
  prepare_config
  web_port="$(tr -d '\r\n' < "${WEB_PORT_FILE}")"
  if [[ ! "${web_port}" =~ ^[0-9]{1,5}$ ]] || (( 10#${web_port} < 1 || 10#${web_port} > 65535 )); then
    fail "保存的 Web 端口无效，请检查 ${WEB_PORT_FILE}"
  fi
  # 校验候选程序及原始 TOML，成功前不停止旧服务。
  "${staged_binary}" --config "${CONFIG_FILE}" --check || fail "新版本不能读取原配置，未替换程序"
  snapshot_installation
  mv -fT -- "${staged_binary}" "${BINARY}"
  staged_binary=""
  write_service "${web_port}"
  systemctl daemon-reload
  if [[ "${new_unit}" == true ]]; then systemctl enable "${UNIT}"; fi
  if [[ "${mode}" == update && "${was_stopped}" == true ]]; then
    echo "服务原已停止，保留停止状态。"
  else
    systemctl start "${UNIT}"
    verify_service "${web_port}" "${requested_version}"
    echo "管理地址：http://127.0.0.1:${web_port}/"
  fi
  write_marker "${INSTALLED_ARCH_FILE}" "${CPU_ARCH}"
  write_marker "${INSTALLED_VERSION_FILE}" "${requested_version}"
  rollback_needed=false
  echo "TMS ${requested_version} (${CPU_ARCH}) 安装完成。"
  echo "识别码、线路、证书和管理端口保存在 ${CONFIG_DIR}。"
  echo "更新前备份：${backup_dir}"
  echo "查看日志：journalctl -u ${SERVICE_NAME} -f"
}

update_tms() {
  install_tms "${VERSION}" update
}

choose_install_version() {
  local choice
  echo "  1. 1.0.1（推荐）"
  echo "  2. 1.0.0（独立旧版，需历史文件或联网下载）"
  read -r -p "选择版本 [1-2]，回车安装 ${VERSION}：" choice || return 0
  case "${choice}" in
    1|1.0.1|"") install_tms "${VERSION}" ;;
    2|1.0.0) install_tms 1.0.0 ;;
    *) fail "无效版本，请选择 1 或 2" ;;
  esac
}

run_service_action() {
  local action="$1"
  detect_supported_linux "${action}"
  systemctl "${action}" "${SERVICE_NAME}.service"
  systemctl status "${SERVICE_NAME}.service" --no-pager --full || true
}

uninstall_tms() {
  detect_supported_linux uninstall
  systemctl disable --now "${SERVICE_NAME}.service" 2>/dev/null || true
  systemctl disable --now "${LEGACY_SERVICE_NAME}.service" 2>/dev/null || true
  rm -f -- "/etc/systemd/system/${SERVICE_NAME}.service"
  rm -f -- "/etc/systemd/system/${LEGACY_SERVICE_NAME}.service"
  systemctl daemon-reload
  rm -f -- "${INSTALL_DIR}/bin/${INSTALLED_BINARY_NAME}"
  rmdir -- "${INSTALL_DIR}/bin" "${INSTALL_DIR}" 2>/dev/null || true
  rm -f -- "${INSTALLED_VERSION_FILE}" "${INSTALLED_ARCH_FILE}"
  echo "TMS 程序已卸载；识别码、线路配置和 Web 端口保留在 ${CONFIG_DIR}。"
}

show_menu() {
  local choice current_version current_arch
  current_version="$(installed_version)"
  current_arch="$(installed_architecture)"
  echo ""
  echo "========================================"
  echo " ${APP_NAME} ${VERSION} Linux 管理工具"
  echo " 当前安装版本：${current_version}"
  echo " 当前安装架构：${current_arch}"
  echo " 当前系统架构：$(uname -m)"
  echo "========================================"
  echo "  1. 安装 TMS（自动匹配服务器架构）"
  echo "  2. 更新 TMS"
  echo "  3. 停止运行 TMS"
  echo "  4. 启动 TMS"
  echo "  5. 重启 TMS"
  echo "  6. 卸载 TMS"
  echo "========================================"
  read -r -p "请选择 [1-6]：" choice || return 0
  case "${choice}" in
    1) choose_install_version ;;
    2) update_tms ;;
    3) run_service_action stop ;;
    4) run_service_action start ;;
    5) run_service_action restart ;;
    6) uninstall_tms ;;
    *) fail "无效选项，请输入 1-6" ;;
  esac
}

if [[ "$#" -eq 0 ]]; then
  show_menu
  exit 0
fi

command_name="$1"
case "${command_name}" in
  install)
    install_tms "${2:-${VERSION}}"
    ;;
  install-version)
    [[ -n "${2:-}" ]] || fail "install-version 需要版本号，例如 ${VERSION}"
    install_tms "$2"
    ;;
  update)
    update_tms
    ;;
  start|stop|restart)
    run_service_action "${command_name}"
    ;;
  status)
    detect_supported_linux status
    systemctl status "${SERVICE_NAME}.service" --no-pager --full || true
    ;;
  web-port)
    detect_supported_linux web-port
    [[ -r "${WEB_PORT_FILE}" ]] || fail "尚未安装或 Web 端口文件不存在"
    cat "${WEB_PORT_FILE}"
    ;;
  uninstall)
    uninstall_tms
    ;;
  *)
    echo "用法：sudo bash install.sh [install [x.y.z]|install-version x.y.z|update|start|stop|restart|status|web-port|uninstall]" >&2
    echo "不带参数运行时显示交互式选择菜单。" >&2
    exit 2
    ;;
esac
