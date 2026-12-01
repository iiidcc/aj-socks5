#!/bin/bash
# AJ-SOCKS5-MENU 1

# 基于 TikTok-AJ/socket5-out-xray 的 AJ.sh (48c5309)，用于 Debian / Ubuntu + systemd。
set -eo pipefail
export LC_ALL=C

CONFIG_DIR=/usr/local/etc/xray
CONFIG_PATH=$CONFIG_DIR/config.json
USED_PORTS_FILE=$CONFIG_DIR/used_ports.txt
STATE=/var/lib/aj-socks5
SELF=/usr/local/lib/aj-socks5/AJ.sh
UNIT=/etc/systemd/system/xray.service
CORE=/usr/local/bin/xray
CRON_FILE=/etc/cron.d/aj-socks5-logs
OLD_CRON="0 0 * * 1 echo '' > /usr/local/etc/xray/access.log && echo '' > /usr/local/etc/xray/error.log"
UPSTREAM_SHA=6ed32079a2db28f975a327b0c333422a33019f581c17d4aa06a2ddf5ea216485
XTLS_REV=9d3ad49a3294d4c1d042f1fb6a16360b4d1befd1
XTLS_SHA=91fd40e9b6f222b5819f3ba91f0bfb4bb8c4d425a7c0ffe9d8b155d25ed79609
AUTO_MODE=false
TUNE_SYSTEM=false
SOCKS5_COUNT=1
COUNTRY=""
fail() { echo "错误：$*" >&2; exit 1; }

# 原版节点的配置、端口记录和入站标签必须互相对应。
is_legacy_install() {
  [[ -s $CONFIG_PATH && -f $USED_PORTS_FILE ]] || return 1
  [[ -s $USED_PORTS_FILE || -f $STATE/managed ]] || return 1
  python3 - "$CONFIG_PATH" "$USED_PORTS_FILE" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        c = json.load(f)
    with open(sys.argv[2]) as f:
        ports = [int(p) for p in f.read().splitlines()]
    nodes = c["inbounds"]
    ok = isinstance(nodes, list) and [n["port"] for n in nodes] == ports and all(
        n["protocol"] == "socks" and n["tag"] == "inbound-" + str(n["port"]) for n in nodes)
    ok = ok and c["log"].get("access") == "/usr/local/etc/xray/access.log"
except (OSError, KeyError, TypeError, ValueError):
    ok = False
sys.exit(0 if ok else 1)
PY
}

# 只记录本脚本实际改过的值。只读容器或不支持 BBR 的内核可以跳过优化。
SYSCTL_FILE=/etc/sysctl.d/90-aj-socks5.conf
set_managed_sysctl() {
  local key=$1 value=$2 stage=$3 old
  old=$(sysctl -n "$key" 2>/dev/null) || return 0
  [[ $old != "$value" ]] || return 0
  if sysctl -q -w "$key=$value" 2>/dev/null; then
    printf '%s\t%s\t%s\n' "$key" "$old" "$value" >> "$STATE/sysctl-before"
    printf '%s = %s\n' "$key" "$value" >> "$stage"
  fi
}
apply_system_tuning() {
  local stage file iface
  [[ ! -e $STATE/sysctl-before && ! -e $SYSCTL_FILE && ! -L $SYSCTL_FILE ]] || return 0
  stage=$(mktemp "${SYSCTL_FILE%/*}/.aj-socks5.XXXXXXXX" 2>/dev/null) || return 0
  printf '# Managed by AJ SOCKS5\n' > "$stage"
  : > "$STATE/sysctl-before"
  # 写入 all 会覆盖每个网卡各自的设置。按网卡保存旧值，default 管理未来的网卡。
  for file in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
    [[ -f $file ]] || continue
    iface=${file%/*}; iface=${iface##*/}
    [[ $iface != all && $iface =~ ^[a-zA-Z0-9_.:-]+$ ]] || continue
    set_managed_sysctl "net/ipv6/conf/$iface/disable_ipv6" 1 "$stage"
  done
  set_managed_sysctl net.ipv4.tcp_congestion_control bbr "$stage"
  if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
    set_managed_sysctl net.core.default_qdisc fq "$stage"
  fi
  if [[ -s $STATE/sysctl-before ]]; then
    chmod 0644 "$stage"
    if mv -T -- "$stage" "$SYSCTL_FILE"; then
      sha256sum "$SYSCTL_FILE" > "$STATE/sysctl-file.sha256"
    else
      rm -f -- "$stage"
      echo "内核优化仅在本次开机有效。"
    fi
  else
    rm -f -- "$stage" "$STATE/sysctl-before"
  fi
}
set_managed_timezone() {
  local zone=$1 current original last
  current=$(timedatectl show -p Timezone --value 2>/dev/null) || return 0
  [[ -n $current && $current != "$zone" ]] || return 0
  original=$current
  if [[ -s $STATE/timezone-before ]]; then
    IFS=$'\t' read -r original last < "$STATE/timezone-before"
    [[ $current == "$last" ]] || return 0
  fi
  if timedatectl set-timezone "$zone" 2>/dev/null; then
    printf '%s\t%s\n' "$original" "$zone" > "$STATE/timezone-before"
  fi
}
restore_system_tuning() {
  local key old applied
  if [[ -f $STATE/sysctl-file.sha256 && ! -L $SYSCTL_FILE ]] &&
     sha256sum --check --status "$STATE/sysctl-file.sha256" 2>/dev/null; then
    rm -f -- "$SYSCTL_FILE"
  fi
  if [[ -f $STATE/sysctl-before ]]; then
    while IFS=$'\t' read -r key old applied; do
      if [[ -n $key && $(sysctl -n "$key" 2>/dev/null) == "$applied" ]]; then
        sysctl -q -w "$key=$old" 2>/dev/null || echo "未能恢复 $key。"
      fi
    done < "$STATE/sysctl-before"
  fi
  if [[ -s $STATE/timezone-before ]]; then
    IFS=$'\t' read -r old applied < "$STATE/timezone-before"
    if [[ $(timedatectl show -p Timezone --value 2>/dev/null) == "$applied" ]]; then
      timedatectl set-timezone "$old" 2>/dev/null || echo "未能恢复原时区 $old。"
    fi
  fi
  rm -f -- "$STATE/sysctl-before" "$STATE/sysctl-file.sha256" "$STATE/timezone-before"
}

# 获取当前服务器国家代码（通过 ipinfo.io）
get_current_country() {
  curl -fsS --max-time 6 https://ipinfo.io/country 2>/dev/null || true
}

# 交互式选择国家代码（支持自动模式静默处理）
detect_country() {
  local detected
  detected=$(get_current_country)
  if [[ -n "$detected" ]]; then
    detected=${detected//[^A-Za-z]/}  # 去除可能的换行符等
  fi

  if $AUTO_MODE; then
    COUNTRY="$detected"
    echo "🌍 自动模式：检测到国家代码 $COUNTRY"
    # 其他地区使用系统 DNS。
    if [[ ! " US GB DE FR JP MX ES OTHER " =~ " $COUNTRY " ]]; then
      COUNTRY=OTHER
    fi
    return
  fi

  # 手动模式：提示使用检测到的国家或让用户自行输入
  if [[ -n "$detected" ]]; then
    echo "🌍 检测到当前 IP 所在国家代码：$detected"
  else
    echo "⚠️ 无法检测国家代码，请手动选择。"
    detected=""
  fi
  if [[ -n "$detected" && " US GB DE FR JP MX ES OTHER " =~ " $detected " ]]; then
    read -p "👉 是否使用检测到的国家代码? 按回车默认[Y] (Y/n): " use_detected
    if [[ "$use_detected" =~ ^[Nn]$ ]]; then
      detected=""
    fi
  else
    detected=""
  fi
  if [[ -z "$detected" ]]; then
    echo "可选国家代码： [US] [GB] [DE] [FR] [JP] [MX] [ES] [OTHER]"
    read -p "请输入国家代码，其他地区直接回车: " COUNTRY
    COUNTRY=${COUNTRY:-OTHER}
  else
    echo "已选择国家代码: $detected"
    COUNTRY="$detected"
  fi

  # 再次验证用户选择的国家代码是否受支持
  if [[ ! " US GB DE FR JP MX ES OTHER " =~ " $COUNTRY " ]]; then
    echo "❌ 不支持的国家代码: $COUNTRY"
    exit 1
  fi
}

# 生成一个未使用的随机端口 (20000-65000)
generate_random_port() {
  local port attempt
  for ((attempt=0; attempt<100; attempt++)); do
    port=$(shuf -i 20000-65000 -n1) || return 1
    # 确保该端口未被占用
    if ! grep -qx "$port" "$1" && ! lsof -i:"$port" &>/dev/null; then
      echo "$port"
      return
    fi
  done
  echo "未找到空闲节点端口，请检查已有监听或减少节点数量。" >&2
  return 1
}

# 安装所需依赖
install_dependencies() {
  echo "📦 正在安装依赖组件..."
  apt-get update -y && DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl unzip qrencode lsof ufw cron python3 iproute2
}

# 设置对应国家的时区和 DNS
setup_timezone_and_dns() {
  # 国家代码与时区和DNS服务器映射
  declare -A TIMEZONES=(
    [OTHER]="UTC"
    [US]="America/Los_Angeles"
    [GB]="Europe/London"
    [DE]="Europe/Berlin"
    [FR]="Europe/Paris"
    [JP]="Asia/Tokyo"
    [MX]="America/Mexico_City"
    [ES]="Europe/Madrid"
  )
  declare -A DNS_SERVERS=(
    [OTHER]='["localhost"]'
    [US]='["tls://8.8.8.8","tls://8.8.4.4","localhost"]'
    [GB]='["tls://1.1.1.1","tls://1.0.0.1","localhost"]'
    [DE]='["tls://9.9.9.9","tls://149.112.112.112","localhost"]'
    [FR]='["tls://80.67.169.12","tls://80.67.169.40","localhost"]'
    [JP]='["tls://210.130.1.1","tls://210.130.1.2","localhost"]'
    [MX]='["tls://8.8.8.8","tls://8.8.4.4","localhost"]'
    [ES]='["tls://62.36.225.150","tls://8.8.8.8","localhost"]'
  )
  local timezone="${TIMEZONES[$COUNTRY]}"
  local dns_servers="${DNS_SERVERS[$COUNTRY]}"
  if [[ -z "$timezone" || -z "$dns_servers" ]]; then
    echo "❌ 不支持的国家代码: $COUNTRY"
    exit 1
  fi
  if "$TUNE_SYSTEM" && [[ $COUNTRY != OTHER ]]; then set_managed_timezone "$timezone"; fi
  DNS_JSON="$dns_servers"
}

# 只登记安装前不存在的核心文件，卸载时保留其他工具预置的文件。
core_files=(
  "$CORE" "$UNIT" /etc/systemd/system/xray@.service
  /etc/systemd/system/xray.service.d/10-donot_touch_single_conf.conf
  /etc/systemd/system/xray@.service.d/10-donot_touch_single_conf.conf
  /usr/local/share/xray/geoip.dat /usr/local/share/xray/geosite.dat
  /var/log/xray/access.log /var/log/xray/error.log
)
core_dirs=(
  /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d
  /usr/local/share/xray /var/log/xray
)

check_install_layout() {
  local path load fragment exec_start
  for path in "$STATE" "$STATE/managed" "$STATE/core-files" "$STATE/core-dirs" \
              "$CONFIG_DIR" "$CONFIG_PATH" "$USED_PORTS_FILE" "$CRON_FILE" \
              "$CONFIG_DIR/access.log" "$CONFIG_DIR/error.log" "${core_files[@]}"; do
    [[ $(realpath -m -- "$path") == "$path" ]] || fail "检测到重定向的安装路径：$path，已停止。"
  done
  if [[ -e $CRON_FILE ]] && ! grep -Fxq '# Managed by AJ SOCKS5' "$CRON_FILE"; then
    fail "定时任务 $CRON_FILE 已由其他工具管理。"
  fi
  load=$(systemctl show xray.service -p LoadState --value) || [[ $load == not-found ]] || fail "无法查询 xray.service。"
  if [[ $load != not-found ]]; then
    fragment=$(systemctl show xray.service -p FragmentPath --value)
    [[ $load == loaded && $fragment == "$UNIT" ]] || fail "已有其他 Xray 服务：${fragment:-$load}，已停止。"
    exec_start=$(systemctl show xray.service -p ExecStart --value)
    if [[ $exec_start != *"path=$CORE "* || ( $exec_start != *" $CONFIG_PATH "* && $exec_start != *"=$CONFIG_PATH "* ) ]]; then
      fail "已有 xray.service 指向不同的程序或配置，已停止。"
    fi
  fi
}

register_install() {
  local legacy=false path
  check_install_layout
  if [[ -f $STATE/managed && -e $USED_PORTS_FILE ]] && ! is_legacy_install; then
    fail "当前 Xray 配置与 AJ 的端口记录不符，已停止以保留现有配置。"
  fi
  if [[ -f $STATE/managed && ! -e $USED_PORTS_FILE && -s $CONFIG_PATH ]]; then
    python3 -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1])) == {} else 1)' "$CONFIG_PATH" ||
      fail "缺少 AJ 端口记录且已有非空配置，已停止以保留该配置。"
  fi
  if [[ ! -f $STATE/managed ]]; then
    if is_legacy_install; then
      legacy=true
    elif [[ -e $CONFIG_PATH || -e $USED_PORTS_FILE || -e $CONFIG_DIR/access.log || -e $CONFIG_DIR/error.log ||
            -e $UNIT || -e $CORE || -e /etc/xray/config.json || -e /etc/systemd/system/xray@.service ||
            -e /usr/lib/systemd/system/xray@.service ]] || command -v xray >/dev/null 2>&1; then
      fail "检测到已有 Xray，无法确认由 AJ 安装。为保留原服务，已停止。"
    fi
    [[ ! -e $STATE || -z $(ls -A -- "$STATE") ]] || fail "状态目录 $STATE 已包含其他文件。"
    install -d -m 0700 "$STATE"
    : > "$STATE/core-files"
    for path in "${core_files[@]}"; do
      if [[ ! -e $path ]] || { "$legacy" && [[ $path == "$CORE" || $path == "$UNIT" ]]; }; then
        printf '%s\n' "$path" >> "$STATE/core-files"
      fi
    done
    : > "$STATE/core-dirs"
    for path in "${core_dirs[@]}"; do
      if [[ ! -e $path ]]; then printf '%s\n' "$path" >> "$STATE/core-dirs"; fi
    done
    touch "$STATE/managed"
  fi
}

install_xray() {
  local installer
  if [[ ! -f $UNIT || ! -x $CORE ]] || ! "$CORE" version >/dev/null 2>&1; then
    echo "正在安装 Xray 核心…"
    installer=$(mktemp)
    if ! curl -fLsS --retry 2 "https://raw.githubusercontent.com/XTLS/Xray-install/$XTLS_REV/install-release.sh" -o "$installer" ||
       ! printf '%s  %s\n' "$XTLS_SHA" "$installer" | sha256sum --check --status ||
       ! bash "$installer" install; then
      rm -f -- "$installer"
      fail "Xray 官方安装器下载、校验或安装失败。"
    fi
    rm -f -- "$installer"
  fi
  systemctl daemon-reload
  [[ $(systemctl show xray.service -p LoadState --value) == loaded ]] || fail "未找到 xray.service。"
  check_install_layout
  service_user=$(systemctl show xray.service -p User --value)
  service_user=${service_user:-root}
  service_group=$(systemctl show xray.service -p Group --value)
  service_group=${service_group:-$(id -gn "$service_user")}
}

prepare_log_files() {
  local file
  [[ ! -L $CONFIG_DIR && $(realpath -m "$CONFIG_DIR") == "$CONFIG_DIR" ]] || fail "配置目录指向其他路径。"
  install -d -m 0750 -o root -g "$service_group" "$CONFIG_DIR"
  for file in "$CONFIG_DIR/access.log" "$CONFIG_DIR/error.log"; do
    if [[ -L $file || ( -e $file && ! -f $file ) ]]; then fail "异常的日志文件类型：$file"; fi
    if [[ ! -e $file ]]; then (umask 077; set -C; : > "$file"); fi
    [[ $(stat -c %h "$file") == 1 ]] || fail "日志文件具有多个硬链接：$file"
    chown "$service_user:$service_group" "$file"
    chmod 0640 "$file"
  done
}

# 仅标记和清理本脚本添加的 UFW 规则；不改全局策略或现有 SSH 放行规则。
fw_tag=aj-socks5
list_managed_rules() {
  local current
  command -v ufw >/dev/null || return 0
  current=$(ufw show added) || return 1
  sed -nE "s/^ufw allow ([0-9]+\/(tcp|udp)) comment '?$fw_tag'?$/\1/p" <<< "$current"
}
open_node_ports() {
  local port proto rule current
  current=$(ufw show added)
  while read -r port; do
    for proto in tcp udp; do
      rule="$port/$proto"
      if ! grep -Eq "^ufw (allow|deny|reject|limit) $rule([[:space:]]|$)" <<< "$current"; then
        ufw allow "$rule" comment "$fw_tag"
      fi
    done
  done < "$USED_PORTS_FILE"
}
prune_node_rules() {
  command -v ufw >/dev/null || return 0
  local keep_file="${1:-/dev/null}" current rule port
  current=$(list_managed_rules)
  while read -r rule; do
    [[ -n $rule ]] || continue
    port=${rule%/*}
    if ! grep -Fxq "$port" "$keep_file"; then ufw --force delete allow "$rule" comment "$fw_tag"; fi
  done <<< "$current"
}

stage_node_files() {
  rollback_nodes=false
  was_running=false
  stage_dir=$(mktemp -d "$CONFIG_DIR/.aj-stage.XXXXXXXX")
  trap finish_install EXIT
  if [[ -f $CONFIG_PATH ]]; then cp -p -- "$CONFIG_PATH" "$stage_dir/old.json"; fi
  if [[ -f $USED_PORTS_FILE ]]; then cp -p -- "$USED_PORTS_FILE" "$stage_dir/old.ports"; fi
  if systemctl is-active --quiet xray.service; then was_running=true; fi
}

# 生成 Xray 配置文件
generate_xray_config() {
  stage_node_files
  local tmp_config="$stage_dir/new.json" tmp_ports="$stage_dir/new.ports"
  # 清空旧的已使用端口记录
  : > "$tmp_ports"
  chmod 0600 "$tmp_ports"
  # 构建 inbounds 配置段落
  INBOUNDS_JSON='['
  for ((i=0; i<SOCKS5_COUNT; i++)); do
    local PORT
    PORT=$(generate_random_port "$tmp_ports")
    echo "$PORT" >> "$tmp_ports"
    INBOUNDS_JSON+="
      {
        \"listen\": \"0.0.0.0\",
        \"port\": $PORT,
        \"protocol\": \"socks\",
        \"settings\": {
          \"auth\": \"password\",
          \"accounts\": [
            {\"user\": \"$node_user\", \"pass\": \"$node_pass\"}
          ],
          \"udp\": true
        },
        \"tag\": \"inbound-$PORT\",
        \"sniffing\": {
          \"enabled\": true,
          \"destOverride\": [\"http\", \"tls\"]
        }
      },"
  done
  # 移除最后一个多余的逗号并闭合数组
  INBOUNDS_JSON="${INBOUNDS_JSON%,}]"
  # 生成完整配置 JSON 并写入文件
  cat > "$tmp_config" <<EOF
{
  "log": {
    "access": "/usr/local/etc/xray/access.log",
    "error": "/usr/local/etc/xray/error.log",
    "loglevel": "warning"
  },
  "dns": {
    "servers": $DNS_JSON
  },
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "protocol": ["bittorrent"],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "domain": ["geosite:category-ads-all"],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "network": "tcp,udp",
        "outboundTag": "direct"
      }
    ]
  },
  "inbounds": $INBOUNDS_JSON,
  "outbounds": [
    {
      "protocol": "freedom",
      "settings": {},
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "settings": {},
      "tag": "blocked"
    }
  ]
}
EOF
  chown "root:$service_group" "$tmp_config"
  chmod 0640 "$tmp_config"
  commit_node_files
}

commit_node_files() {
  "$CORE" run -test -config "$stage_dir/new.json"
  list_managed_rules > "$stage_dir/old.ufw"
  was_enabled=false
  if systemctl is-enabled --quiet xray.service; then was_enabled=true; fi
  rollback_nodes=true
  mv -fT "$stage_dir/new.json" "$CONFIG_PATH"
  mv -fT "$stage_dir/new.ports" "$USED_PORTS_FILE"
}

finish_install() {
  local status=$? current rule
  trap - EXIT
  set +e
  if [[ -n $stage_dir && -d $stage_dir ]]; then
    if "$rollback_nodes"; then
      echo "节点切换未完成，正在还原原有配置。" >&2
      if [[ -f $stage_dir/old.json ]]; then mv -fT "$stage_dir/old.json" "$CONFIG_PATH"; else rm -f -- "$CONFIG_PATH"; fi
      if [[ -f $stage_dir/old.ports ]]; then mv -fT "$stage_dir/old.ports" "$USED_PORTS_FILE"; else rm -f -- "$USED_PORTS_FILE"; fi
      if "$was_running" && [[ -f $CONFIG_PATH ]]; then systemctl restart xray.service; else systemctl stop xray.service; fi
      if "$was_enabled"; then systemctl enable xray.service; else systemctl disable xray.service; fi
      if current=$(list_managed_rules); then
        while read -r rule; do
          [[ -n $rule ]] || continue
          if ! grep -Fxq "$rule" <<< "$current"; then ufw allow "$rule" comment "$fw_tag" || echo "还原 UFW $rule 时失败。" >&2; fi
        done < "$stage_dir/old.ufw"
        while read -r rule; do
          [[ -n $rule ]] || continue
          if ! grep -Fxq "$rule" "$stage_dir/old.ufw"; then ufw --force delete allow "$rule" comment "$fw_tag" || echo "清理 UFW $rule 时失败。" >&2; fi
        done <<< "$current"
      else
        echo "无法读取 UFW 规则，未能自动还原防火墙。" >&2
      fi
    fi
    rm -f -- "$stage_dir/new.json" "$stage_dir/new.ports" "$stage_dir/old.json" "$stage_dir/old.ports" "$stage_dir/old.ufw"
    rmdir "$stage_dir"
  fi
  exit "$status"
}

start_xray() {
  systemctl enable xray.service
  if [[ ${1:-restart} == existing ]]; then
    systemctl start xray.service
  else
    systemctl restart xray.service
  fi
  verify_node_ports
}

verify_node_ports() {
  # 要求每个端口都返回 SOCKS5 的用户名/密码认证方法，避免把仅记录在文件中的端口报为可用。
  python3 - "$USED_PORTS_FILE" <<'PY'
import socket, sys, time
with open(sys.argv[1]) as f:
    ports = [int(p) for p in f]
if not ports:
    sys.exit("未生成 SOCKS5 端口")
for port in ports:
    for attempt in range(15):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1) as sock:
                sock.sendall(bytes([5, 1, 2]))
                if sock.makefile("rb").read(2) == bytes([5, 2]):
                    break
        except OSError:
            pass
        time.sleep(0.2)
    else:
        sys.exit(f"端口 {port} 未通过 SOCKS5 握手，请查看 journalctl -u xray.service -n 30")
PY
  systemctl is-active --quiet xray.service || fail "xray.service 未运行。"
}

print_qr_codes() {
  [[ -s $CONFIG_PATH && -s $USED_PORTS_FILE ]] || { echo "没有已安装的 AJ 节点。"; return 0; }
  local ip links link
  ip=$(curl -4fsS --max-time 6 https://ifconfig.me/ip 2>/dev/null) || ip=""
  links=$(python3 - "$CONFIG_PATH" "$ip" "$(hostname -I 2>/dev/null || true)" <<'PY'
import ipaddress, json, sys
from urllib.parse import quote
with open(sys.argv[1]) as f:
    config = json.load(f)
def ipv4(value):
    try:
        return ipaddress.IPv4Address(value)
    except ValueError:
        return None
host = ipv4(sys.argv[2].strip())
if host is None or not host.is_global:
    addresses = [ipv4(entry) for entry in sys.argv[3].split()]
    addresses = [a for a in addresses if a is not None and not a.is_loopback]
    host = next((a for a in addresses if a.is_global), None)
    if host is None:
        host = addresses[0] if addresses else "YOUR_SERVER_IP"
        print("未确认公网 IPv4；使用以下节点前，请把主机地址核对或改为服务器对外地址。", file=sys.stderr)
for node in config.get("inbounds", []):
    if node.get("protocol") == "socks" and node.get("settings", {}).get("auth") == "password":
        for item in node["settings"]["accounts"]:
            user = quote(item["user"], safe="")
            password = quote(item["pass"], safe="")
            print(f"socks://{user}:{password}@{host}:{node['port']}#SOCKS5-{host}-{node['port']}")
PY
  )
  [[ -n $links ]] || { echo "没有配置密码认证的 SOCKS5 节点。"; return 0; }
  while IFS= read -r link; do
    printf '\n节点链接：%s\n' "$link"
    printf '%s' "$link" | qrencode -t ANSIUTF8
  done <<< "$links"
}

delete_selected_node() {
  local port=$1 proto rule
  register_install
  stage_node_files
  python3 - "$CONFIG_PATH" "$stage_dir/new.json" "$stage_dir/new.ports" "$port" <<'PY'
import json, sys
source, dest, port_file, port = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    config = json.load(f)
nodes = config["inbounds"]
selected = [n for n in nodes if n["port"] == int(port)]
if len(selected) != 1 or selected[0].get("tag") != "inbound-" + port or selected[0].get("protocol") != "socks":
    sys.exit("无法唯一确定要删除的 AJ 节点。")
nodes.remove(selected[0])
with open(dest, "w", encoding="utf-8") as f:
    json.dump(config, f, ensure_ascii=False, indent=2)
    f.write("\n")
with open(port_file, "w", encoding="ascii") as f:
    for node in nodes:
        print(node["port"], file=f)
PY
  chown --reference="$CONFIG_PATH" "$stage_dir/new.json"
  chmod --reference="$CONFIG_PATH" "$stage_dir/new.json"
  chown --reference="$USED_PORTS_FILE" "$stage_dir/new.ports"
  chmod --reference="$USED_PORTS_FILE" "$stage_dir/new.ports"
  commit_node_files

  if [[ ! -s $USED_PORTS_FILE ]]; then
    systemctl stop xray.service
    systemctl disable xray.service
  elif "$was_running"; then
    systemctl restart xray.service
    verify_node_ports
  fi
  for proto in tcp udp; do
    rule="$port/$proto"
    if grep -Fxq "$rule" "$stage_dir/old.ufw"; then
      ufw --force delete allow "$rule" comment "$fw_tag"
    fi
  done
  rollback_nodes=false
  printf '已删除端口 %s 的节点。\n' "$port"
  if [[ ! -s $USED_PORTS_FILE ]]; then echo "已无节点，Xray 已停止。需要新节点时运行 aj --auto。"; fi
}

view_nodes() {
  local choice port confirmation
  print_qr_codes
  [[ -s $USED_PORTS_FILE && -s $CONFIG_PATH ]] || return 0
  printf '\n%s\n' '1. 删除节点' '0. 退出'
  IFS= read -rp '请选择 [0]：' choice || return 0
  case "$choice" in
    0|'') return 0 ;;
    1) ;;
    *) echo "无效选项。"; return 0 ;;
  esac
  is_legacy_install || fail "节点清单与 Xray 配置不一致，无法删除。"
  printf '可删除的节点端口：'; paste -sd ' ' "$USED_PORTS_FILE"
  while :; do
    IFS= read -rp '输入要删除的端口（回车取消）：' port || return 0
    [[ -n $port && $port != 0 ]] || return 0
    if [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && grep -Fxq -- "$port" "$USED_PORTS_FILE"; then break; fi
    echo "未找到该节点，请从上面的端口中选择。"
  done
  if [[ $(grep -c . "$USED_PORTS_FILE") -eq 1 ]]; then
    echo "这是最后一个节点。删除后会停止 Xray，并关闭它的开机自启。"
  else
    echo "运行中的 Xray 会短暂重启，其他节点保留原端口和密码。"
  fi
  IFS= read -rp "确认删除端口 $port 的节点？[y/N] " confirmation || return 0
  case "$confirmation" in
    [yY]|[yY][eE][sS]) delete_selected_node "$port" ;;
    *) echo "已取消删除。" ;;
  esac
}

remove_legacy_cron() {
  command -v crontab >/dev/null || return 0
  local jobs filtered
  jobs=$(crontab -l 2>/dev/null) || return 0
  if grep -Fxq "$OLD_CRON" <<< "$jobs"; then
    filtered=$(awk -v target="$OLD_CRON" '$0 != target' <<< "$jobs")
    if [[ -n $filtered ]]; then printf '%s\n' "$filtered" | crontab -; else crontab - </dev/null; fi
  fi
}
schedule_log_cleanup() {
  remove_legacy_cron
  local tmp
  tmp=$(mktemp)
  printf '# Managed by AJ SOCKS5\n0 0 * * 1 %s /usr/bin/truncate --no-create --size=0 %s/access.log %s/error.log\n' \
    "$service_user" "$CONFIG_DIR" "$CONFIG_DIR" > "$tmp"
  install -m 0644 "$tmp" "$CRON_FILE"
  rm -f -- "$tmp"
}

known_script() {
  [[ -f $1 ]] || return 1
  [[ $(sha256sum "$1" | cut -d' ' -f1) == "$UPSTREAM_SHA" ]]
}
managed_menu() {
  [[ -f $SELF && ! -L $SELF ]] || return 1
  grep -Fxq '# AJ-SOCKS5-MENU 1' "$SELF" ||
    [[ $(sha256sum "$SELF" | cut -d' ' -f1) == cbf4e5a4149f7a49732c14f7fead85b2e4083fd45a2c7e0bb6d6d290a8e6831f ]]
}

setup_existing_node() {
  local dep
  for dep in curl python3 qrencode ufw crontab; do
    if ! command -v "$dep" >/dev/null; then install_dependencies; break; fi
  done
  if "$TUNE_SYSTEM"; then detect_country; apply_system_tuning; setup_timezone_and_dns; fi
  install_xray
  prepare_log_files
  start_xray existing
  open_node_ports
  install_commands
  schedule_log_cleanup
  print_qr_codes
  echo "已有节点已通过握手检查，沿用原端口和账号。"
}
install_commands() {
  local name destination tmp
  destination=${SELF%/*}
  [[ $(realpath -m -- "$destination") == "$destination" ]] || fail "菜单安装目录指向其他路径。"
  if [[ -e $SELF || -L $SELF ]]; then
    managed_menu || fail "菜单路径 $SELF 已由其他程序使用。"
  fi
  install -d -m 0755 "$destination"
  if [[ $AJ_SOURCE != "$SELF" ]]; then
    tmp=$(mktemp "$destination/.aj-menu.XXXXXXXX")
    if ! install -m 0755 -- "$AJ_SOURCE" "$tmp" || ! mv -fT -- "$tmp" "$SELF"; then
      rm -f -- "$tmp"
      fail "无法安装快捷菜单。"
    fi
  fi
  if [[ ! -d /usr/local/bin ]]; then install -d -m 0755 /usr/local/bin; fi
  for name in /usr/local/bin/aj /usr/local/bin/AJ; do
    if [[ -L $name && $(readlink -f "$name") == "$SELF" ]]; then continue; fi
    if [[ ! -e $name && ! -L $name ]] || known_script "$name" || [[ $(realpath -m "$name") == "$AJ_SOURCE" ]]; then
      ln -sfnT "$SELF" "$name"
    else
      echo "保留已有命令 $name；可使用 $SELF 打开本菜单。"
    fi
  done
}

full_install() {
  local count mode=${1:-install}
  if [[ -s $CONFIG_PATH && -s $USED_PORTS_FILE ]] && ! command -v python3 >/dev/null; then
    apt-get update -y && DEBIAN_FRONTEND=noninteractive apt-get install -y python3
  fi
  if [[ $mode == install && -s $USED_PORTS_FILE ]] && is_legacy_install; then
    register_install
    setup_existing_node
    return
  fi
  detect_country
  if ! "$AUTO_MODE"; then
    read -rp "要创建几个节点？[1] " count
    SOCKS5_COUNT=${count:-1}
  fi
  [[ $SOCKS5_COUNT =~ ^[1-9][0-9]{0,4}$ ]] && (( SOCKS5_COUNT <= 45001 )) || fail "节点数量须在 1 到 45001 之间。"
  register_install
  install_dependencies
  if "$TUNE_SYSTEM"; then apply_system_tuning; fi
  setup_timezone_and_dns
  install_xray
  prepare_log_files
  node_user=aj
  node_pass=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
  generate_xray_config
  start_xray
  open_node_ports
  schedule_log_cleanup
  install_commands
  prune_node_rules "$USED_PORTS_FILE"
  print_qr_codes
  rollback_nodes=false
  echo "部署完成，所有节点已通过本机 SOCKS5 握手测试。"
}

uninstall_xray() {
  if [[ ! -f $STATE/managed ]] && ! is_legacy_install; then
    echo "未发现本脚本管理的 Xray 节点。"
    return 0
  fi
  register_install
  local path name instances shared=false
  instances=$(systemctl list-units 'xray@*.service' --all --plain --no-legend --no-pager)
  if [[ -n $instances ]] || compgen -G '/etc/systemd/system/*.wants/xray@*.service' >/dev/null; then shared=true; fi
  if [[ $(systemctl show xray.service -p LoadState --value) != not-found ]]; then
    systemctl stop xray.service
    systemctl disable xray.service
  fi
  prune_node_rules
  if [[ -f $CRON_FILE ]] && grep -Fxq '# Managed by AJ SOCKS5' "$CRON_FILE"; then rm -f -- "$CRON_FILE"; fi
  remove_legacy_cron
  rm -f -- "$CONFIG_PATH" "$USED_PORTS_FILE" "$CONFIG_DIR/access.log" "$CONFIG_DIR/error.log"
  for path in "${core_files[@]}"; do
    if grep -Fxq "$path" "$STATE/core-files"; then
      if "$shared" && [[ $path != "$UNIT" && $path != "$UNIT.d/"* ]]; then continue; fi
      rm -f -- "$path"
    fi
  done
  systemctl daemon-reload
  if ! "$shared" && [[ -f $STATE/core-dirs ]]; then
    for path in "${core_dirs[@]}"; do
      if [[ -d $path ]] && grep -Fxq "$path" "$STATE/core-dirs"; then
        rmdir --ignore-fail-on-non-empty -- "$path"
      fi
    done
  fi
  for name in /usr/local/bin/AJ /usr/local/bin/aj; do
    if [[ -L $name && $(realpath -m "$name") == "$SELF" ]] || known_script "$name"; then rm -f -- "$name"; fi
  done
  restore_system_tuning
  if managed_menu; then rm -f -- "$SELF"; fi
  rm -f -- "$STATE/core-files" "$STATE/core-dirs" "$STATE/managed"
  rmdir --ignore-fail-on-non-empty "$STATE" "$CONFIG_DIR" "$(dirname "$SELF")" 2>/dev/null || true
  if "$shared"; then echo "检测到其他 Xray 实例，已保留共享核心。"; fi
  echo "AJ SOCKS5 已卸载。"
}

usage() {
  printf '%s\n' 'aj 或 AJ                  打开菜单（首次下载后使用 bash AJ.sh）' \
    'bash AJ.sh --auto         自动安装；已有 AJ 节点则保留并检查' \
    'bash AJ.sh --uninstall    卸载 AJ 管理的节点和服务' \
    '--tune-system             安装时同时调整 IPv6、BBR 和支持地区的时区'
}
action=""
for option in "$@"; do
  case "$option" in
    -h|--help) usage; exit 0 ;;
    --auto) [[ -z $action ]] || fail "请只选择一种操作。"; AUTO_MODE=true; action=1 ;;
    --uninstall) [[ -z $action ]] || fail "请只选择一种操作。"; action=4 ;;
    --tune-system) TUNE_SYSTEM=true ;;
    *) usage >&2; exit 2 ;;
  esac
done
[[ -n ${BASH_SOURCE[0]:-} && -f ${BASH_SOURCE[0]} ]] || fail "请先将 AJ.sh 完整下载为文件再运行，见 README 的一键命令。"
AJ_SOURCE=$(realpath -- "${BASH_SOURCE[0]}")
if (( EUID != 0 )); then
  command -v sudo >/dev/null || fail "此操作需要管理员权限，请切换到 root 后运行。"
  exec sudo -- /bin/bash "$AJ_SOURCE" "$@"
fi
if [[ -z $action ]]; then
  printf '%s\n' '1. 安装或检查现有节点' '2. 重新安装（重新生成端口和密码）' '3. 查看节点信息' '4. 一键卸载 AJ SOCKS5'
  read -rp '选择 [1-4]，回车默认安装：' action
  action=${action:-1}
fi
command -v apt-get >/dev/null && command -v systemctl >/dev/null &&
  systemctl show -p Version --value >/dev/null 2>&1 || fail "需要运行 systemd 的 Debian 或 Ubuntu 系统。"
# 防止两个安装/卸载进程交叉更改同一组配置与规则。
exec 9>/run/aj-socks5.lock
flock -n 9 || fail "另一个 AJ 操作正在执行。"
case "$action" in
  1) full_install ;;
  2) full_install reinstall ;;
  3) view_nodes ;;
  4) uninstall_xray ;;
  *) fail "无效的菜单选项。" ;;
esac
