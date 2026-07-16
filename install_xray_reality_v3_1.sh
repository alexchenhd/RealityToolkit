#!/usr/bin/env bash
# Xray VLESS Reality 一键安装 v3.1
# 支持：Debian 11/12/13、Ubuntu 22.04/24.04 及相近版本
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_VERSION="3.1"
PORT="${PORT:-443}"
SNI="${SNI:-www.cloudflare.com}"
TARGET="${TARGET:-${SNI}:443}"
FLOW="xtls-rprx-vision"
CONF="/usr/local/etc/xray/config.json"
LINK_FILE="/root/vless_link.txt"
INFO_FILE="/root/xray_reality_info.txt"
BACKUP_DIR="/root/xray-backups"
INSTALL_URL="https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh"
TMP_FILES=()
OLD_CONFIG_BACKUP=""
XRAY_WAS_ACTIVE="no"

say() { printf '\n[%s] %s\n' "$1" "$2"; }
die() { printf '\n❌ %s\n' "$*" >&2; exit 1; }

cleanup() {
  local f
  for f in "${TMP_FILES[@]:-}"; do
    [[ -e "$f" ]] && rm -f "$f"
  done
}
ROLLBACK_RUNNING=0
rollback() {
  local rc=$?
  if [[ "$ROLLBACK_RUNNING" -eq 1 ]]; then
    exit "$rc"
  fi
  ROLLBACK_RUNNING=1
  trap - ERR
  printf '\n❌ v%s 在第 %s 行失败，退出码：%s\n' "$SCRIPT_VERSION" "${BASH_LINENO[0]:-未知}" "$rc" >&2
  if [[ -n "$OLD_CONFIG_BACKUP" && -f "$OLD_CONFIG_BACKUP" ]]; then
    printf '正在恢复旧配置：%s\n' "$OLD_CONFIG_BACKUP" >&2
    cp -a "$OLD_CONFIG_BACKUP" "$CONF" || true
    systemctl restart xray 2>/dev/null || true
  fi
  printf '排查日志：journalctl -u xray -n 100 --no-pager\n' >&2
  cleanup
  exit "$rc"
}
trap rollback ERR
trap cleanup EXIT

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "请使用 root 用户执行。"
[[ -r /etc/os-release ]] || die "找不到 /etc/os-release，无法识别系统。"
. /etc/os-release
case "${ID:-}" in
  ubuntu|debian) ;;
  *) die "仅支持 Debian/Ubuntu，当前系统：${ID:-未知}。" ;;
esac
command -v systemctl >/dev/null 2>&1 || die "此脚本要求 systemd。"

printf '========================================\n'
printf ' Xray VLESS Reality 一键安装 v%s\n' "$SCRIPT_VERSION"
printf '========================================\n'

say 1 "安装基础依赖"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl jq openssl iproute2

say 2 "检查 ${PORT}/TCP 端口"
PORT_LINES="$(ss -H -ltnp "sport = :${PORT}" 2>/dev/null || true)"
if [[ -n "$PORT_LINES" ]]; then
  if grep -qE 'users:\(\("xray"|/xray' <<<"$PORT_LINES"; then
    printf '检测到旧 Xray 正在占用 %s/TCP，将备份配置后升级。\n' "$PORT"
    XRAY_WAS_ACTIVE="yes"
  else
    printf '%s\n' "$PORT_LINES"
    die "${PORT}/TCP 被其他程序占用，请先释放该端口。"
  fi
fi

say 3 "安装或更新官方 Xray-core"
INSTALLER="$(mktemp)"
TMP_FILES+=("$INSTALLER")
curl -fL --retry 5 --retry-delay 2 --connect-timeout 10 \
  "$INSTALL_URL" -o "$INSTALLER"
bash "$INSTALLER" install

XRAY_BIN="$(command -v xray || true)"
[[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]] || die "安装结束后找不到 xray。"
systemctl daemon-reload

say 4 "备份现有配置"
install -d -m 700 "$BACKUP_DIR"
if [[ -f "$CONF" ]]; then
  OLD_CONFIG_BACKUP="${BACKUP_DIR}/config-$(date +%Y%m%d-%H%M%S).json"
  cp -a "$CONF" "$OLD_CONFIG_BACKUP"
  printf '已备份：%s\n' "$OLD_CONFIG_BACKUP"
fi
systemctl stop xray 2>/dev/null || true

say 5 "生成并验证 Reality 密钥"
KEY_OUTPUT="$("$XRAY_BIN" x25519)"
PRIVATE_KEY="$(
  awk -F':[[:space:]]*' '/^PrivateKey:/ {print $2; exit}' <<<"$KEY_OUTPUT"
)"
PUBLIC_KEY="$(
  awk -F':[[:space:]]*' \
    '/^(Password \(PublicKey\)|Password|PublicKey):/ {print $NF; exit}' \
    <<<"$KEY_OUTPUT"
)"
KEY_RE='^[A-Za-z0-9_-]{43}$'
[[ "$PRIVATE_KEY" =~ $KEY_RE ]] ||
  die "PrivateKey 解析失败。原始输出：$KEY_OUTPUT"
[[ "$PUBLIC_KEY" =~ $KEY_RE ]] ||
  die "PublicKey 解析失败。原始输出：$KEY_OUTPUT"

VERIFY_OUTPUT="$("$XRAY_BIN" x25519 -i "$PRIVATE_KEY")"
VERIFY_PUBLIC="$(
  awk -F':[[:space:]]*' \
    '/^(Password \(PublicKey\)|Password|PublicKey):/ {print $NF; exit}' \
    <<<"$VERIFY_OUTPUT"
)"
[[ "$VERIFY_PUBLIC" == "$PUBLIC_KEY" ]] ||
  die "Reality 公私钥不匹配，已停止安装。"

say 6 "生成 UUID、Short ID 和公网 IPv4"
UUID="$("$XRAY_BIN" uuid 2>/dev/null || true)"
if [[ ! "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$ ]]; then
  UUID="$(cat /proc/sys/kernel/random/uuid)"
fi
[[ "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$ ]] ||
  die "UUID 格式异常：$UUID"

SHORT_ID="$(openssl rand -hex 8)"
[[ "$SHORT_ID" =~ ^[0-9a-f]{16}$ ]] || die "Short ID 生成失败。"

PUBLIC_IP=""
for ENDPOINT in \
  "https://api.ipify.org" \
  "https://ipv4.icanhazip.com" \
  "https://ipinfo.io/ip"
do
  CANDIDATE="$(
    curl -4fsS --connect-timeout 5 --max-time 10 "$ENDPOINT" 2>/dev/null |
    tr -d '[:space:]' || true
  )"
  if [[ "$CANDIDATE" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    PUBLIC_IP="$CANDIDATE"
    break
  fi
done
[[ -n "$PUBLIC_IP" ]] || die "无法自动获取公网 IPv4。"

# 防止环境变量被复制过程污染。
[[ "$SNI" =~ ^[A-Za-z0-9.-]+$ ]] || die "SNI 含非法字符：$SNI"
[[ "$TARGET" == "${SNI}:443" ]] || die "TARGET 必须与 SNI 对应：${SNI}:443"

say 7 "使用 jq 生成配置并逐项自检"
install -d -m 755 "$(dirname "$CONF")"
TMP_CONF="$(mktemp)"
TMP_FILES+=("$TMP_CONF")

jq -n \
  --arg uuid "$UUID" \
  --arg flow "$FLOW" \
  --arg target "$TARGET" \
  --arg sni "$SNI" \
  --arg privateKey "$PRIVATE_KEY" \
  --arg shortId "$SHORT_ID" \
  --argjson port "$PORT" \
'{
  log: {loglevel: "warning"},
  inbounds: [{
    listen: "0.0.0.0",
    port: $port,
    protocol: "vless",
    settings: {
      clients: [{id: $uuid, flow: $flow}],
      decryption: "none"
    },
    streamSettings: {
      network: "tcp",
      security: "reality",
      realitySettings: {
        show: false,
        target: $target,
        xver: 0,
        serverNames: [$sni],
        privateKey: $privateKey,
        shortIds: [$shortId]
      }
    }
  }],
  outbounds: [{
    protocol: "freedom",
    tag: "direct"
  }]
}' > "$TMP_CONF"

jq -e \
  --arg uuid "$UUID" \
  --arg flow "$FLOW" \
  --arg target "$TARGET" \
  --arg sni "$SNI" \
  --arg privateKey "$PRIVATE_KEY" \
  --arg shortId "$SHORT_ID" \
'
  .inbounds[0].protocol == "vless" and
  .inbounds[0].settings.clients[0].id == $uuid and
  .inbounds[0].settings.clients[0].flow == $flow and
  .inbounds[0].streamSettings.network == "tcp" and
  .inbounds[0].streamSettings.security == "reality" and
  .inbounds[0].streamSettings.realitySettings.target == $target and
  .inbounds[0].streamSettings.realitySettings.serverNames == [$sni] and
  .inbounds[0].streamSettings.realitySettings.privateKey == $privateKey and
  .inbounds[0].streamSettings.realitySettings.shortIds == [$shortId]
' "$TMP_CONF" >/dev/null || die "配置内容自检失败。"

install -m 600 "$TMP_CONF" "$CONF"

say 8 "按 systemd 实际服务用户设置配置权限"
SERVICE_USER="$(systemctl show -p User --value xray.service 2>/dev/null || true)"
SERVICE_GROUP="$(systemctl show -p Group --value xray.service 2>/dev/null || true)"
SERVICE_USER="${SERVICE_USER:-root}"
if [[ -z "$SERVICE_GROUP" ]]; then
  SERVICE_GROUP="$(id -gn "$SERVICE_USER" 2>/dev/null || true)"
fi
SERVICE_GROUP="${SERVICE_GROUP:-$SERVICE_USER}"
id "$SERVICE_USER" >/dev/null 2>&1 ||
  die "systemd 配置的 Xray 用户不存在：$SERVICE_USER"
chown "$SERVICE_USER:$SERVICE_GROUP" "$CONF"
chmod 600 "$CONF"
chmod 755 "$(dirname "$CONF")"

# 以 root 测试 JSON，再以服务用户验证可读权限。
"$XRAY_BIN" run -test -config "$CONF"
runuser -u "$SERVICE_USER" -- test -r "$CONF" ||
  die "Xray 服务用户 $SERVICE_USER 无法读取配置文件。"

say 9 "自动处理 UFW"
if command -v ufw >/dev/null 2>&1; then
  UFW_STATUS="$(ufw status 2>/dev/null | head -n1 || true)"
  if grep -qi '^Status: active' <<<"$UFW_STATUS"; then
    if ! ufw status | grep -Eq "^${PORT}/tcp[[:space:]]+ALLOW"; then
      ufw allow "${PORT}/tcp"
    fi
    ufw reload
    ufw status | grep -E "^(${PORT}/tcp|${PORT}/tcp \(v6\))" || true
  else
    printf 'UFW 未启用，无需添加规则。\n'
  fi
else
  printf '系统未安装 UFW，跳过。\n'
fi

say 10 "启动并检查 Xray"
systemctl enable xray >/dev/null
systemctl restart xray
sleep 2

if ! systemctl is-active --quiet xray; then
  journalctl -u xray -n 100 --no-pager || true
  die "Xray 服务启动失败。"
fi

LISTEN_OUTPUT="$(ss -H -ltnp "sport = :${PORT}" 2>/dev/null || true)"
grep -q 'xray' <<<"$LISTEN_OUTPUT" ||
  die "Xray 服务 active，但没有监听 ${PORT}/TCP。"

say 11 "生成、验证并保存 VLESS 链接"
RAW_NODE_NAME="$(hostname -s | tr -cd 'A-Za-z0-9._-')"
RAW_NODE_NAME="${RAW_NODE_NAME:0:40}"
NODE_NAME="Reality-${RAW_NODE_NAME}"
NODE_NAME="${NODE_NAME:-Reality-VPS}"
VLESS_LINK="vless://${UUID}@${PUBLIC_IP}:${PORT}?type=tcp&security=reality&pbk=${PUBLIC_KEY}&fp=chrome&sni=${SNI}&sid=${SHORT_ID}&flow=${FLOW}#${NODE_NAME}"

[[ "$VLESS_LINK" == vless://* ]] || die "VLESS 链接前缀异常。"
[[ "$VLESS_LINK" != *'['* && "$VLESS_LINK" != *']'* &&
   "$VLESS_LINK" != *'('* && "$VLESS_LINK" != *')'* &&
   "$VLESS_LINK" != *'\'* ]] ||
  die "VLESS 链接含 Markdown/转义污染字符。"
[[ "$VLESS_LINK" == *"pbk=${PUBLIC_KEY}"* ]] ||
  die "VLESS 链接 PublicKey 自检失败。"
[[ "$VLESS_LINK" == *"sni=${SNI}"* ]] ||
  die "VLESS 链接 SNI 自检失败。"
[[ "$VLESS_LINK" == *"sid=${SHORT_ID}"* ]] ||
  die "VLESS 链接 Short ID 自检失败。"

printf '%s\n' "$VLESS_LINK" > "$LINK_FILE"
chmod 600 "$LINK_FILE"

cat > "$INFO_FILE" <<INFO
Xray Reality 安装信息
====================
版本: $("$XRAY_BIN" version | sed -n '1p')
服务器IP: $PUBLIC_IP
端口: $PORT
UUID: $UUID
Flow: $FLOW
SNI: $SNI
Target: $TARGET
PublicKey: $PUBLIC_KEY
ShortID: $SHORT_ID
配置文件: $CONF
VLESS链接文件: $LINK_FILE
INFO
chmod 600 "$INFO_FILE"

say 12 "最终验收"
"$XRAY_BIN" run -test -config "$CONF"
if ! systemctl is-active --quiet xray; then
  journalctl -u xray -n 100 --no-pager || true
  die "最终验收失败：Xray 服务不是 active。"
fi
FINAL_LISTEN="$(ss -H -ltnp "sport = :${PORT}" 2>/dev/null || true)"
grep -q 'xray' <<<"$FINAL_LISTEN" ||
  die "最终验收失败：Xray 未监听 ${PORT}/TCP。"
ss -lntp "sport = :${PORT}" || true

printf '\n========================================\n'
printf '✅ 安装成功\n'
printf '========================================\n'
printf 'Xray 服务：active\n'
printf '配置权限：%s:%s 600\n' "$SERVICE_USER" "$SERVICE_GROUP"
printf 'VLESS 文件：%s\n' "$LINK_FILE"
printf '参数文件：%s\n\n' "$INFO_FILE"
printf '%s\n' "$VLESS_LINK"
printf '\n注意：如果 VPS 提供商还绑定了云防火墙，请在网页后台放行 TCP/%s。\n' "$PORT"

# 成功后取消错误回滚。
trap - ERR
