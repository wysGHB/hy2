#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C.UTF-8 2>/dev/null || true

CONFIG_FILE="/etc/hysteria/config.yaml"
CERT_DIR="/etc/hysteria/certs"
HY2_DIR="/etc/hysteria"
SERVICE_NAME="hysteria-server"
SHORTCUT_BIN="/usr/local/bin/h2"
HY2_BIN="/usr/local/bin/hysteria"
SYSCTL_HY2="/etc/sysctl.d/99-hy2-lowlatency.conf"
ACME_SH="$HOME/.acme.sh/acme.sh"

TMP_DIR="$(mktemp -d /tmp/hy2-script.XXXXXX)"
cleanup_tmp() {
  [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR" || true
}
trap cleanup_tmp EXIT

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "错误：请使用 root 权限运行此脚本（例如 sudo bash $0）。"
  exit 1
fi

show_help() {
  cat <<'EOF'
用法：
  sudo bash hy2.sh              启动主脚本交互菜单
  sudo bash hy2.sh uninstall    一键卸载 Hysteria2 及相关组件
  sudo bash hy2.sh -h | --help  显示帮助信息

快捷命令（安装后可用）：
  h2                            打开交互管理界面
  h2 url                        一键获取订阅/分享链接
EOF
}

# 检查 UDP 端口是否被占用
is_udp_port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -anu 2>/dev/null | awk -v p=":$port" 'NR>1 && $5 ~ (p"$") {found=1} END {exit !found}'
    return $?
  elif command -v netstat >/dev/null 2>&1; then
    netstat -anu 2>/dev/null | awk -v p=":$port" '$4 ~ (p"$") {found=1} END {exit !found}'
    return $?
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$port" <<'EOF'
import socket, sys
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    s.bind(("0.0.0.0", port))
    sys.exit(1)
except OSError:
    sys.exit(0)
finally:
    s.close()
EOF
    return $?
  fi
  return 1
}

# 查找可用空闲 UDP 端口
find_free_udp_port() {
  local start_port="${1:-8443}"
  local p="$start_port"
  while [[ "$p" -le 65535 ]]; do
    if ! is_udp_port_in_use "$p"; then
      echo "$p"
      return 0
    fi
    p=$((p + 1))
  done
  p=10000
  while [[ "$p" -lt "$start_port" ]]; do
    if ! is_udp_port_in_use "$p"; then
      echo "$p"
      return 0
    fi
    p=$((p + 1))
  done
  echo "错误：未找到可用空闲 UDP 端口。" >&2
  return 1
}

# 解析当前配置默认值（若已存在配置则优先沿用）
load_existing_defaults() {
  DEF_PORT="443"
  DEF_PASS="ChangeMe_Hy2_Pass"
  DEF_DOMAIN="example.com"
  DEF_MASC_URL="https://news.ycombinator.com/"

  if [[ -f "$CONFIG_FILE" ]]; then
    local p pass cert url
    p=$(grep -E "^listen:" "$CONFIG_FILE" | head -n1 | awk -F: '{print $NF}' | tr -d ' "' || true)
    pass=$(grep -E "^[[:space:]]*password:" "$CONFIG_FILE" | head -n1 | awk '{print $2}' | tr -d '"' || true)
    cert=$(grep -E "^[[:space:]]*cert:" "$CONFIG_FILE" | head -n1 | awk '{print $2}' | tr -d '"' || true)
    url=$(grep -E "^[[:space:]]*url:" "$CONFIG_FILE" | head -n1 | awk '{print $2}' | tr -d '"' || true)

    [[ -n "$p" ]] && DEF_PORT="$p"
    [[ -n "$pass" ]] && DEF_PASS="$pass"
    [[ -n "$url" ]] && DEF_MASC_URL="$url"
    if [[ -n "$cert" ]]; then
      local base
      base=$(basename "$cert")
      [[ "$base" != "selfsigned.crt" ]] && DEF_DOMAIN="${base%.crt}"
    fi
  fi
}

# 一键单独更改认证密码
change_password_only() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "错误：未找到 $CONFIG_FILE，请先执行完整安装。"
    return 1
  fi

  local cur_pass new_pass
  cur_pass=$(grep -E "^[[:space:]]*password:" "$CONFIG_FILE" | head -n1 | awk '{print $2}' | tr -d '"' || true)
  echo "当前认证密码: ${cur_pass:-未设置}"
  read -r -p "请输入新的认证密码（留空则自动生成随机密码）: " new_pass

  if [[ -z "$new_pass" ]]; then
    if command -v openssl >/dev/null 2>&1; then
      new_pass=$(openssl rand -hex 12)
    else
      new_pass="Hy2_$(date +%s)_$RANDOM"
    fi
  fi

  cp -f "$CONFIG_FILE" "${CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  if grep -qE "^[[:space:]]*password:" "$CONFIG_FILE"; then
    sed -i -E "s|^([[:space:]]*password:[[:space:]]*).*|\1${new_pass}|" "$CONFIG_FILE"
  else
    echo "修改失败：未在 $CONFIG_FILE 中找到 password 字段。"
    return 1
  fi

  systemctl restart "$SERVICE_NAME"
  echo "认证密码已更新为: ${new_pass}"
  if [[ -x "$SHORTCUT_BIN" ]]; then
    "$SHORTCUT_BIN" status
  fi
}

# 一键卸载 Hysteria2 及相关组件
uninstall_hy2() {
  echo ""
  echo "警告：此操作将停止 Hysteria2 服务，并删除配置、证书、快捷命令及内核文件。"
  read -r -p "确认要卸载 Hysteria2 吗？[y/N]: " CONFIRM_UNINSTALL
  if [[ "${CONFIRM_UNINSTALL,,}" != "y" && "${CONFIRM_UNINSTALL,,}" != "yes" ]]; then
    echo "已取消卸载。"
    return 0
  fi

  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$SERVICE_NAME" 2>/dev/null || true

  for svc_file in \
    "/etc/systemd/system/${SERVICE_NAME}.service" \
    "/etc/systemd/system/${SERVICE_NAME}@.service" \
    "/lib/systemd/system/${SERVICE_NAME}.service"
  do
    [[ -f "$svc_file" ]] && rm -f "$svc_file"
  done
  systemctl daemon-reload 2>/dev/null || true

  [[ -e "$HY2_BIN" ]] && rm -f "$HY2_BIN"
  [[ -d "$HY2_DIR" ]] && rm -rf "$HY2_DIR"

  if [[ -f "$SYSCTL_HY2" ]]; then
    rm -f "$SYSCTL_HY2"
    sysctl --system >/dev/null 2>&1 || true
  fi

  [[ -e "$SHORTCUT_BIN" ]] && rm -f "$SHORTCUT_BIN"

  echo "Hysteria2 卸载完成。"
}

# 安装带交互界面与 `h2 url` 的 /usr/local/bin/h2 快捷指令
install_h2_shortcut() {
  local self_script
  self_script="$(readlink -f "$0" 2>/dev/null || echo "$0")"

  cat >"$SHORTCUT_BIN" <<EOF
#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C.UTF-8 2>/dev/null || true

CONFIG_FILE="/etc/hysteria/config.yaml"
CERT_DIR="/etc/hysteria/certs"
HY2_DIR="/etc/hysteria"
SERVICE_NAME="hysteria-server"
HY2_BIN="/usr/local/bin/hysteria"
SYSCTL_HY2="/etc/sysctl.d/99-hy2-lowlatency.conf"
SOURCE_SCRIPT="${self_script}"

if [[ -t 1 ]]; then
  C_RESET="\033[0m"
  C_BOLD="\033[1m"
  C_DIM="\033[2m"
  C_GREEN="\033[32m"
  C_RED="\033[31m"
  C_YELLOW="\033[33m"
  C_CYAN="\033[36m"
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_GREEN=""; C_RED=""; C_YELLOW=""; C_CYAN=""
fi

load_hy2_info() {
  if [[ ! -f "\$CONFIG_FILE" ]]; then
    echo -e "\${C_RED}错误：未找到配置文件 \${CONFIG_FILE}\${C_RESET}" >&2
    return 1
  fi

  PORT=\$(grep -E "^listen:" "\$CONFIG_FILE" | head -n1 | awk -F: '{print \$NF}' | tr -d ' "' || true)
  PASS=\$(grep -E "^[[:space:]]*password:" "\$CONFIG_FILE" | head -n1 | awk '{print \$2}' | tr -d '"' || true)
  CERT_FILE=\$(grep -E "^[[:space:]]*cert:" "\$CONFIG_FILE" | head -n1 | awk '{print \$2}' | tr -d '"' || true)
  UP_BW=\$(grep -E "^[[:space:]]*up:" "\$CONFIG_FILE" | head -n1 | sed -E 's/^[[:space:]]*up:[[:space:]]*//' | tr -d '"' || true)
  DOWN_BW=\$(grep -E "^[[:space:]]*down:" "\$CONFIG_FILE" | head -n1 | sed -E 's/^[[:space:]]*down:[[:space:]]*//' | tr -d '"' || true)
  MASC_URL=\$(grep -E "^[[:space:]]*url:" "\$CONFIG_FILE" | head -n1 | awk '{print \$2}' | tr -d '"' || true)

  BASE_CERT=\$(basename "\${CERT_FILE:-unknown}")
  IS_SELFSIGNED=0
  if [[ "\$BASE_CERT" == "selfsigned.crt" ]]; then
    IS_SELFSIGNED=1
    HOST_ADDR=\$(curl -fsSL4 --max-time 3 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print \$1}' || echo "127.0.0.1")
    SHARE_LINK="hysteria2://\${PASS}@\${HOST_ADDR}:\${PORT}/?insecure=1&sni=\${HOST_ADDR}#hy2-selfsigned"
  else
    HOST_ADDR="\${BASE_CERT%.crt}"
    SHARE_LINK="hysteria2://\${PASS}@\${HOST_ADDR}:\${PORT}/?sni=\${HOST_ADDR}#hy2-node"
  fi
}

print_url_only() {
  load_hy2_info || return 1
  echo "\${SHARE_LINK}"
}

show_status_panel() {
  load_hy2_info || return 1

  SVC_ACTIVE=\$(systemctl is-active "\$SERVICE_NAME" 2>/dev/null || echo "unknown")
  SVC_ENABLED=\$(systemctl is-enabled "\$SERVICE_NAME" 2>/dev/null || echo "unknown")
  MAIN_PID=\$(systemctl show -p MainPID --value "\$SERVICE_NAME" 2>/dev/null || echo "-")
  MEM_CURRENT=\$(systemctl show -p MemoryCurrent --value "\$SERVICE_NAME" 2>/dev/null || echo "")
  ACTIVE_ENTER=\$(systemctl show -p ActiveEnterTimestamp --value "\$SERVICE_NAME" 2>/dev/null || echo "-")

  if [[ "\$SVC_ACTIVE" == "active" ]]; then
    STATUS_BADGE="\${C_GREEN}● 运行中 (active)\${C_RESET}"
  elif [[ "\$SVC_ACTIVE" == "inactive" ]]; then
    STATUS_BADGE="\${C_RED}● 已停止 (inactive)\${C_RESET}"
  else
    STATUS_BADGE="\${C_YELLOW}● \${SVC_ACTIVE}\${C_RESET}"
  fi

  if [[ -n "\$MEM_CURRENT" && "\$MEM_CURRENT" =~ ^[0-9]+\$ && "\$MEM_CURRENT" -gt 0 ]]; then
    if command -v numfmt >/dev/null 2>&1; then
      MEM_HUMAN=\$(numfmt --to=iec --suffix=B "\$MEM_CURRENT" 2>/dev/null || echo "\${MEM_CURRENT} B")
    else
      MEM_HUMAN="\$((MEM_CURRENT / 1024 / 1024)) MB"
    fi
  else
    MEM_HUMAN="-"
  fi

  UDP_LISTEN_STATE="\${C_DIM}未检测到监听\${C_RESET}"
  if [[ -n "\$PORT" ]]; then
    if command -v ss >/dev/null 2>&1 && ss -anu 2>/dev/null | grep -qE ":\${PORT}([[:space:]]|\$)"; then
      UDP_LISTEN_STATE="\${C_GREEN}UDP :\${PORT} 已监听\${C_RESET}"
    elif command -v netstat >/dev/null 2>&1 && netstat -anu 2>/dev/null | grep -qE ":\${PORT}([[:space:]]|\$)"; then
      UDP_LISTEN_STATE="\${C_GREEN}UDP :\${PORT} 已监听\${C_RESET}"
    fi
  fi

  if [[ -n "\$UP_BW" || -n "\$DOWN_BW" ]]; then
    BW_DISPLAY="↑ \${UP_BW:-默认} / ↓ \${DOWN_BW:-默认} (Brutal)"
  else
    BW_DISPLAY="未设上限 (默认 BBR)"
  fi

  CERT_EXPIRY="-"
  if [[ -n "\$CERT_FILE" && -f "\$CERT_FILE" ]] && command -v openssl >/dev/null 2>&1; then
    EXP_RAW=\$(openssl x509 -in "\$CERT_FILE" -noout -enddate 2>/dev/null | cut -d= -f2- || true)
    [[ -n "\$EXP_RAW" ]] && CERT_EXPIRY="\$EXP_RAW"
  fi

  echo ""
  echo -e "\${C_CYAN}\${C_BOLD}==================== Hysteria2 状态与链接 ====================\${C_RESET}"
  echo -e "  运行状态  : \${STATUS_BADGE}  |  开机自启: \${C_BOLD}\${SVC_ENABLED}\${C_RESET}"
  echo -e "  监听端口  : \${UDP_LISTEN_STATE}"
  echo -e "  进程/内存 : PID \${C_BOLD}\${MAIN_PID:- -}\${C_RESET}  |  内存: \${C_BOLD}\${MEM_HUMAN}\${C_RESET}"
  echo -e "  启动时间  : \${C_DIM}\${ACTIVE_ENTER}\${C_RESET}"
  echo -e "  节点地址  : \${C_BOLD}\${HOST_ADDR}:\${PORT}\${C_RESET}  (\$( [[ "\$IS_SELFSIGNED" -eq 1 ]] && echo "自签证书" || echo "域名证书" ))"
  echo -e "  带宽策略  : \${C_BOLD}\${BW_DISPLAY}\${C_RESET}"
  if [[ -n "\$MASC_URL" ]]; then
    echo -e "  伪装目标  : \${C_DIM}\${MASC_URL}\${C_RESET}"
  fi
  echo -e "  证书到期  : \${C_DIM}\${CERT_EXPIRY}\${C_RESET}"
  echo -e "\${C_CYAN}--------------------------------------------------------------\${C_RESET}"
  echo -e "  \${C_BOLD}客户端分享链接（快捷获取可用 h2 url）：\${C_RESET}"
  echo -e "  \${C_GREEN}\${SHARE_LINK}\${C_RESET}"
  if [[ "\$IS_SELFSIGNED" -eq 1 ]]; then
    echo -e "  \${C_YELLOW}提示：当前为自签证书，客户端需开启跳过证书验证 (insecure)。\${C_RESET}"
  fi
  echo -e "\${C_CYAN}==============================================================\${C_RESET}"
  echo ""
}

change_pass_ui() {
  if [[ ! -f "\$CONFIG_FILE" ]]; then
    echo -e "\${C_RED}错误：未找到 \$CONFIG_FILE\${C_RESET}"
    return 1
  fi
  local cur_pass new_pass
  cur_pass=\$(grep -E "^[[:space:]]*password:" "\$CONFIG_FILE" | head -n1 | awk '{print \$2}' | tr -d '"' || true)
  echo "当前认证密码: \${cur_pass:-未设置}"
  read -r -p "请输入新的认证密码（留空则自动生成随机密码）: " new_pass
  if [[ -z "\$new_pass" ]]; then
    if command -v openssl >/dev/null 2>&1; then
      new_pass=\$(openssl rand -hex 12)
    else
      new_pass="Hy2_\$(date +%s)_\$RANDOM"
    fi
  fi
  cp -f "\$CONFIG_FILE" "\${CONFIG_FILE}.bak.\$(date +%Y%m%d%H%M%S)"
  sed -i -E "s|^([[:space:]]*password:[[:space:]]*).*|\1\${new_pass}|" "\$CONFIG_FILE"
  systemctl restart "\$SERVICE_NAME"
  echo "认证密码已更新为: \${new_pass}"
  show_status_panel
}

service_control_ui() {
  echo ""
  echo "  1) 重启服务 (restart)"
  echo "  2) 停止服务 (stop)"
  echo "  3) 启动服务 (start)"
  read -r -p "请选择 [1-3]: " svc_op
  case "\$svc_op" in
    1) systemctl restart "\$SERVICE_NAME" && echo "已重启 \$SERVICE_NAME" ;;
    2) systemctl stop "\$SERVICE_NAME" && echo "已停止 \$SERVICE_NAME" ;;
    3) systemctl start "\$SERVICE_NAME" && echo "已启动 \$SERVICE_NAME" ;;
    *) echo "无效选项" ;;
  esac
}

uninstall_ui() {
  echo ""
  echo "警告：此操作将停止 Hysteria2 服务，并删除配置、证书、快捷命令及内核文件。"
  read -r -p "确认要卸载 Hysteria2 吗？[y/N]: " confirm
  if [[ "\${confirm,,}" != "y" && "\${confirm,,}" != "yes" ]]; then
    echo "已取消卸载。"
    return 0
  fi
  systemctl stop "\$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "\$SERVICE_NAME" 2>/dev/null || true
  for svc_file in \
    "/etc/systemd/system/\${SERVICE_NAME}.service" \
    "/etc/systemd/system/\${SERVICE_NAME}@.service" \
    "/lib/systemd/system/\${SERVICE_NAME}.service"
  do
    [[ -f "\$svc_file" ]] && rm -f "\$svc_file"
  done
  systemctl daemon-reload 2>/dev/null || true
  [[ -e "\$HY2_BIN" ]] && rm -f "\$HY2_BIN"
  [[ -d "\$HY2_DIR" ]] && rm -rf "\$HY2_DIR"
  if [[ -f "\$SYSCTL_HY2" ]]; then
    rm -f "\$SYSCTL_HY2"
    sysctl --system >/dev/null 2>&1 || true
  fi
  echo "Hysteria2 卸载完成。"
  rm -f "$SHORTCUT_BIN"
}

interactive_menu() {
  while true; do
    echo ""
    echo -e "\${C_CYAN}\${C_BOLD}==========================================\${C_RESET}"
    echo -e "\${C_CYAN}\${C_BOLD}        Hysteria2 快捷交互控制台          \${C_RESET}"
    echo -e "\${C_CYAN}\${C_BOLD}==========================================\${C_RESET}"
    echo "  1) 查看状态面板与分享链接"
    echo "  2) 获取订阅 / 分享链接 (等同 h2 url)"
    echo "  3) 一键单独更改认证密码"
    echo "  4) 服务管理（重启 / 停止 / 启动）"
    echo "  5) 完整安装 / 重新配置"
    echo "  6) 一键卸载 Hysteria2"
    echo "  0) 退出"
    read -r -p "请选择操作 [0-6]: " choice
    case "\$choice" in
      1) show_status_panel ;;
      2)
        echo ""
        print_url_only || true
        echo ""
        ;;
      3) change_pass_ui ;;
      4) service_control_ui ;;
      5)
        if [[ -f "\$SOURCE_SCRIPT" ]]; then
          bash "\$SOURCE_SCRIPT"
          exit 0
        else
          echo "未找到原始安装脚本 \$SOURCE_SCRIPT，请重新下载 hy2.sh 后运行。"
        fi
        ;;
      6)
        uninstall_ui
        exit 0
        ;;
      0) exit 0 ;;
      *) echo "无效选项，请重新选择。" ;;
    esac
  done
}

case "\${1:-}" in
  url|link)
    print_url_only
    ;;
  status)
    show_status_panel
    ;;
  menu|"")
    interactive_menu
    ;;
  -h|--help)
    cat <<'HELP_EOF'
用法：
  h2          打开交互式管理界面
  h2 url      一键输出订阅/分享链接
  h2 status   查看详细状态面板
  h2 -h       显示帮助
HELP_EOF
    ;;
  *)
    echo "未知子命令: \$1（可用: h2 | h2 url | h2 status）" >&2
    exit 1
    ;;
esac
EOF
  chmod +x "$SHORTCUT_BIN"
}

# 完整交互安装与配置流程
full_install_flow() {
  load_existing_defaults
  mkdir -p "$CERT_DIR" "$(dirname "$CONFIG_FILE")"

  echo ""
  echo "=== 1. 选择证书模式（有域名 / 无域名自签） ==="
  echo "  1) 有域名（支持检测 Nginx 80 端口冲突与方案 A/B 处理）"
  echo "  2) 无域名（自动生成自签证书，客户端需开启 insecure / 跳过证书验证）"
  read -r -p "请选择 [1/2，默认: 1]: " DOMAIN_MODE
  DOMAIN_MODE="${DOMAIN_MODE:-1}"

  CERT_PATH=""
  KEY_PATH=""
  MASC_URL="$DEF_MASC_URL"
  DOMAIN=""

  if [[ "$DOMAIN_MODE" == "2" ]]; then
    if ! command -v openssl >/dev/null 2>&1; then
      echo "未检测到 openssl，正在安装..."
      if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y -qq openssl
      elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q openssl
      elif command -v yum >/dev/null 2>&1; then
        yum install -y -q openssl
      fi
    fi

    SERVER_IP=$(curl -fsSL4 --max-time 4 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')
    CERT_PATH="${CERT_DIR}/selfsigned.crt"
    KEY_PATH="${CERT_DIR}/selfsigned.key"
    HOST_ADDR="${SERVER_IP:-127.0.0.1}"

    echo "正在生成自签证书（CN/SAN: ${HOST_ADDR}）..."
    openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
      -keyout "$KEY_PATH" \
      -out "$CERT_PATH" \
      -subj "/CN=${HOST_ADDR}" \
      -addext "subjectAltName=IP:${HOST_ADDR},DNS:localhost" >/dev/null 2>&1
    echo "自签证书已生成：${CERT_PATH}"
  else
    read -r -p "请输入你的域名 [默认: ${DEF_DOMAIN}]: " INPUT_DOMAIN
    DOMAIN="${INPUT_DOMAIN:-$DEF_DOMAIN}"
    CERT_PATH="${CERT_DIR}/${DOMAIN}.crt"
    KEY_PATH="${CERT_DIR}/${DOMAIN}.key"

    read -r -p "伪装反代地址 [默认: ${DEF_MASC_URL}]: " INPUT_MASC
    MASC_URL="${INPUT_MASC:-$DEF_MASC_URL}"
  fi

  echo ""
  echo "=== 2. 监听端口与 UDP 占用检测 ==="
  read -r -p "请输入期望监听的 UDP 端口 [默认: ${DEF_PORT}]: " INPUT_PORT
  TARGET_PORT="${INPUT_PORT:-$DEF_PORT}"

  if is_udp_port_in_use "$TARGET_PORT"; then
    FREE_PORT=$(find_free_udp_port "$TARGET_PORT")
    echo "检测到 UDP ${TARGET_PORT} 已被占用，自动改用空闲端口: ${FREE_PORT}"
    FINAL_PORT="$FREE_PORT"
  else
    FINAL_PORT="$TARGET_PORT"
    echo "UDP ${FINAL_PORT} 空闲可用。"
  fi

  echo ""
  echo "=== 3. 自定义认证密码 ==="
  read -r -p "请输入认证密码 [默认: ${DEF_PASS}]: " INPUT_PASS
  PASS="${INPUT_PASS:-$DEF_PASS}"

  # 有域名时检查 Nginx 80 端口冲突并给出方案 A / 方案 B
  if [[ "$DOMAIN_MODE" == "1" ]]; then
    NGINX_80_ACTIVE=0
    if command -v ss >/dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -E ":80[[:space:]]" | grep -qi "nginx"; then
      NGINX_80_ACTIVE=1
    elif systemctl is-active --quiet nginx 2>/dev/null; then
      NGINX_80_ACTIVE=1
    fi

    if [[ "$NGINX_80_ACTIVE" -eq 1 && "$FINAL_PORT" != "80" && "$FINAL_PORT" != "443" ]]; then
      echo ""
      echo "=================================================================="
      echo "提示：检测到 Nginx 正在监听 80 端口，而 Hysteria2 监听在 :${FINAL_PORT}。"
      echo "外网访问 http://${DOMAIN}:80/.well-known/acme-challenge/... 时"
      echo "可能会打到 Nginx 而不是 Hysteria2（或被 Nginx 拦截/重置）。"
      echo "请选择处理方案："
      echo "  [A] 方案 A：在 Nginx 中为 ${DOMAIN} 配置反代转发 /.well-known/acme-challenge/ 到 127.0.0.1:${FINAL_PORT}"
      echo "  [B] 方案 B：改用 acme.sh + 域名托管商 API 签发证书并填入 Hysteria2 tls（最不易与 Nginx 冲突）"
      echo "  [S] 跳过自动处理"
      echo "=================================================================="
      read -r -p "请选择方案 [A/B/S，默认: B]: " NGINX_PLAN
      NGINX_PLAN="${NGINX_PLAN:-B}"

      case "${NGINX_PLAN^^}" in
        A)
          mkdir -p /etc/nginx/conf.d
          NGINX_CONF="/etc/nginx/conf.d/${DOMAIN}-hy2-acme.conf"
          cat >"$NGINX_CONF" <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        proxy_pass http://127.0.0.1:${FINAL_PORT};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }
}
EOF
          if nginx -t >/dev/null 2>&1; then
            systemctl reload nginx 2>/dev/null || nginx -s reload
            echo "已写入 Nginx 反代配置 ${NGINX_CONF} 并重载 Nginx。"
          else
            echo "警告：Nginx 配置语法测试未通过，请手动检查 ${NGINX_CONF}。"
          fi
          ;;
        B)
          if ! command -v curl >/dev/null 2>&1; then
            echo "错误：需要 curl 以安装 acme.sh。"
            exit 1
          fi
          if [[ ! -x "$ACME_SH" ]]; then
            echo "正在安装 acme.sh..."
            curl -fsSL https://get.acme.sh | sh
          fi

          echo ""
          read -r -p "请输入域名托管商 DNS API 插件名（如 dns_cf / dns_ali / dns_dp）[默认: dns_cf]: " DNS_PROVIDER
          DNS_PROVIDER="${DNS_PROVIDER:-dns_cf}"

          echo "请输入对应的环境变量与 API 密钥/Token（可输入一行或多行 export KEY=VALUE，完成后输入空行结束）："
          API_ENV_LINES=""
          while IFS= read -r line; do
            [[ -z "$line" ]] && break
            API_ENV_LINES+="${line}"$'\n'
          done

          if [[ -n "$API_ENV_LINES" ]]; then
            set -a
            eval "$API_ENV_LINES"
            set +a
          fi

          read -r -p "请输入证书通知邮箱（可选，直接回车跳过）: " ACME_EMAIL
          if [[ -n "$ACME_EMAIL" ]]; then
            "$ACME_SH" --register-account -m "$ACME_EMAIL" >/dev/null 2>&1 || true
          fi

          echo "正在通过 acme.sh (${DNS_PROVIDER}) 为 ${DOMAIN} 签发证书..."
          "$ACME_SH" --issue --dns "$DNS_PROVIDER" -d "$DOMAIN"
          "$ACME_SH" --install-cert -d "$DOMAIN" \
            --key-file "$KEY_PATH" \
            --fullchain-file "$CERT_PATH" \
            --reloadcmd "systemctl restart ${SERVICE_NAME} || true"

          if [[ -n "$API_ENV_LINES" && -f "$HOME/.acme.sh/account.conf" ]]; then
            while IFS= read -r line; do
              clean_line="${line#export }"
              var_name="${clean_line%%=*}"
              var_val="${clean_line#*=}"
              if [[ -n "$var_name" && -n "$var_val" ]]; then
                if grep -qE "^${var_name}=" "$HOME/.acme.sh/account.conf"; then
                  sed -i "s|^${var_name}=.*|${var_name}=${var_val}|" "$HOME/.acme.sh/account.conf"
                else
                  echo "${var_name}=${var_val}" >>"$HOME/.acme.sh/account.conf"
                fi
              fi
            done <<<"$API_ENV_LINES"
          fi
          echo "证书已安装至: ${CERT_PATH} 与 ${KEY_PATH}"
          ;;
        *)
          echo "已跳过 Nginx / acme.sh 自动处理。"
          ;;
      esac
    fi
  fi

  echo ""
  echo "=== 4. 带宽与延迟策略 ==="
  echo "  1) 千兆高吞吐（850 mbps 上/下行）"
  echo "  2) 稳健均衡（800 mbps 上/下行）"
  echo "  3) 低延迟优先（省略 bandwidth 段，走默认 BBR）"
  echo "  4) 自定义带宽（手动输入上/下行 mbps）"
  read -r -p "请选择 [1-4，默认: 2]: " BW_CHOICE
  BW_CHOICE="${BW_CHOICE:-2}"

  BANDWIDTH_BLOCK=""
  case "$BW_CHOICE" in
    1)
      BANDWIDTH_BLOCK=$'bandwidth:\n  up: 850 mbps\n  down: 850 mbps\n'
      ;;
    2)
      BANDWIDTH_BLOCK=$'bandwidth:\n  up: 800 mbps\n  down: 800 mbps\n'
      ;;
    3)
      BANDWIDTH_BLOCK=""
      ;;
    4)
      read -r -p "请输入上行带宽（数字，单位 mbps）: " UP_M
      read -r -p "请输入下行带宽（数字，单位 mbps）: " DOWN_M
      BANDWIDTH_BLOCK=$'bandwidth:\n  up: '"${UP_M}"$' mbps\n  down: '"${DOWN_M}"$' mbps\n'
      ;;
    *)
      BANDWIDTH_BLOCK=$'bandwidth:\n  up: 800 mbps\n  down: 800 mbps\n'
      ;;
  esac

  echo ""
  echo "=== 5. 内核 UDP 缓冲区与 BBR/fq 调优 ==="
  read -r -p "是否应用内核 UDP 缓冲区与 BBR/fq 调优？[y/N]: " TUNE_SYS
  if [[ "${TUNE_SYS,,}" == "y" || "${TUNE_SYS,,}" == "yes" ]]; then
    cat >"$SYSCTL_HY2" <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 4194304
net.core.wmem_max = 4194304
EOF
    sysctl --system >/dev/null 2>&1 || true
    echo "已应用 ${SYSCTL_HY2}"
  fi

  echo ""
  echo "=== 6. 安装/检查 Hysteria2 二进制与写入配置 ==="
  if ! command -v hysteria >/dev/null 2>&1 && [[ ! -x "$HY2_BIN" ]]; then
    echo "正在通过官方脚本安装 Hysteria2..."
    bash <(curl -fsSL https://get.hy2.sh/)
  fi

  if [[ -f "$CONFIG_FILE" ]]; then
    cp -f "$CONFIG_FILE" "${CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  fi

  if [[ "$DOMAIN_MODE" == "2" ]]; then
    cat >"$CONFIG_FILE" <<EOF
listen: :${FINAL_PORT}

tls:
  cert: ${CERT_PATH}
  key: ${KEY_PATH}

auth:
  type: password
  password: ${PASS}

${BANDWIDTH_BLOCK}masquerade:
  type: string
  string:
    content: "OK"
    headers:
      content-type: text/plain
    statusCode: 200
EOF
  else
    cat >"$CONFIG_FILE" <<EOF
listen: :${FINAL_PORT}

tls:
  cert: ${CERT_PATH}
  key: ${KEY_PATH}

auth:
  type: password
  password: ${PASS}

${BANDWIDTH_BLOCK}masquerade:
  type: proxy
  proxy:
    url: ${MASC_URL}
    rewriteHost: true
EOF
  fi

  install_h2_shortcut

  systemctl daemon-reload || true
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
  sleep 1

  "$SHORTCUT_BIN" status
}

case "${1:-}" in
  -h|--help)
    show_help
    exit 0
    ;;
  uninstall)
    uninstall_hy2
    exit 0
    ;;
  "")
    ;;
  *)
    echo "未知参数：$1"
    show_help
    exit 1
    ;;
esac

echo "=========================================="
echo "      Hysteria2 完整部署与管理工具          "
echo "=========================================="
echo "  1) 完整安装 / 重新配置"
echo "  2) 一键单独更改认证密码"
echo "  3) 打开 h2 快捷交互控制台"
echo "  4) 一键获取分享链接 (等同 h2 url)"
echo "  5) 一键卸载 Hysteria2"
read -r -p "请选择操作 [1-5，默认: 1]: " MAIN_CHOICE
MAIN_CHOICE="${MAIN_CHOICE:-1}"

case "$MAIN_CHOICE" in
  1)
    full_install_flow
    ;;
  2)
    change_password_only
    ;;
  3)
    if [[ -x "$SHORTCUT_BIN" ]]; then
      "$SHORTCUT_BIN"
    else
      echo "尚未生成 $SHORTCUT_BIN，请先执行选项 1。"
    fi
    ;;
  4)
    if [[ -x "$SHORTCUT_BIN" ]]; then
      "$SHORTCUT_BIN" url
    else
      echo "尚未生成 $SHORTCUT_BIN，请先执行选项 1。"
    fi
    ;;
  5)
    uninstall_hy2
    ;;
  *)
    echo "无效选项，退出。"
    exit 1
    ;;
esac