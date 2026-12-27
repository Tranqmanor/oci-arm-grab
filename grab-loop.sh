#!/usr/bin/env bash
#
# Northflank 常驻入口。把 oci-arm-catcher.sh 包一层，补齐它本身没有的三件事：
#
#   1) 已有 A1 实例就绝不再抢。bash 版脚本自己**没有**「已有实例就停」的
#      前置检查（本地 PowerShell 版有 STOP_IF_A1_EXISTS，bash 版没有），而容器
#      随时可能被重启/迁移/回收 —— 没有这层保护就会建出第二台，两台 150GB
#      引导卷直接超出 Always Free 的 200GB 块存储额度，可能产生费用。
#   2) 抢到后扩引导卷 / 改 VPUs（原来在 GitHub workflow 的独立步骤里做）。
#   3) ServerChan 微信推送（原来也在 workflow 里）。
#
# 「是否已有实例」每轮都从 OCI API 实时查，不依赖容器内的状态文件，
# 所以容器重启或被回收后依然幂等，不会重复建实例。
set -uo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$APP_DIR"
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ── 必填项校验（缺了就直接退出，别到抢的时候才发现）────────────────────────
need=(OCI_API_KEY_PEM OCI_TENANCY_OCID OCI_USER_OCID OCI_KEY_FINGERPRINT \
      OCI_REGION COMPARTMENT_ID SUBNET_ID IMAGE_ID AVAILABILITY_DOMAIN ARM_SSH_PUB_KEY)
missing=()
for k in "${need[@]}"; do
  [ -n "${!k:-}" ] || missing+=("$k")
done
if [ ${#missing[@]} -gt 0 ]; then
  log "FATAL: 缺少环境变量 -> ${missing[*]}"
  log "  在 Northflank 的 Variables / Secrets 里补齐后重新部署。"
  exit 1
fi

OCPUS="${OCPUS:-2}"
MEMORY_GB="${MEMORY_GB:-12}"
DISPLAY_NAME="${DISPLAY_NAME:-arm-free-1}"
RETRY_INTERVAL="${RETRY_INTERVAL:-120}"
BOOT_VOLUME_SIZE_GB="${BOOT_VOLUME_SIZE_GB:-}"
BOOT_VOLUME_VPUS_PER_GB="${BOOT_VOLUME_VPUS_PER_GB:-}"
# 通知策略：默认**只在抢成功时推送**，异常退出只写容器日志。
# 想让认证/参数类致命错误也推送，在 Northflank 加 NOTIFY_FATAL=true。
NOTIFY_FATAL="${NOTIFY_FATAL:-false}"

# ── 重建 OCI CLI 配置和 SSH 公钥 ────────────────────────────────────────────
mkdir -p "$HOME/.oci" "$HOME/.ssh"
printf '%s\n' "$OCI_API_KEY_PEM" > "$HOME/.oci/oci_api_key.pem"
printf '%s\n' "$ARM_SSH_PUB_KEY" > "$HOME/.ssh/oci_arm.pub"
cat > "$HOME/.oci/config" <<EOF
[DEFAULT]
user=$OCI_USER_OCID
tenancy=$OCI_TENANCY_OCID
region=$OCI_REGION
key_file=$HOME/.oci/oci_api_key.pem
fingerprint=$OCI_KEY_FINGERPRINT
EOF
chmod 600 "$HOME/.oci/oci_api_key.pem" "$HOME/.ssh/oci_arm.pub" "$HOME/.oci/config"

# ── 生成 .env（oci-arm-catcher.sh 读脚本同目录下的 .env）────────────────────
cat > "$APP_DIR/.env" <<EOF
COMPARTMENT_ID="$COMPARTMENT_ID"
DISPLAY_NAME="$DISPLAY_NAME"
SSH_KEY_FILE="$HOME/.ssh/oci_arm.pub"
AVAILABILITY_DOMAIN="$AVAILABILITY_DOMAIN"
SUBNET_ID="$SUBNET_ID"
IMAGE_ID="$IMAGE_ID"
OCPUS="$OCPUS"
MEMORY_GB="$MEMORY_GB"
RETRY_INTERVAL="$RETRY_INTERVAL"
EOF

if ! command -v oci >/dev/null 2>&1; then
  log "FATAL: 镜像里找不到 oci CLI（Dockerfile 的 pip install oci-cli 没生效？）"
  exit 1
fi

# ── 实时查 tenancy 里的 A1 实例（空格分隔的 OCID 列表）───────────────────────
list_a1() {
  oci compute instance list -c "$OCI_TENANCY_OCID" --all --output json 2>/dev/null \
    | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
if not raw.startswith("{"):
    print("")
    raise SystemExit
d = json.loads(raw)
ids = [i["id"] for i in d.get("data", [])
       if str(i.get("shape", "")).startswith("VM.Standard.A1")
       and i.get("lifecycle-state") != "TERMINATED"]
print(" ".join(ids))'
}

# ── 通知：一次扇出到所有已配置的通道（缺哪个跳哪个，失败绝不影响抢机）────────
# 可选通道（在 Northflank 变量里按需添加，不填就不启用）：
#   SERVERCHAN_KEY                       Server酱 -> 个人微信（官方：永久免费，每天 5 条）
#   WECOM_WEBHOOK                        企业微信/钉钉 群机器人 webhook（POST JSON）
#   TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID
#   SMTP_HOST / SMTP_PORT / SMTP_USER / SMTP_PASS / MAIL_FROM / MAIL_TO   邮件
# 注意：云上出站 25 端口通常被封，邮件请用 465(SSL) 或 587(STARTTLS)。
notify() {
  local msg="$1"
  local ttl="${2:-Oracle ARM 抢到了}"
  log "NOTIFY: $ttl —— $msg"
  NOTIFY_MSG="$msg" NOTIFY_TITLE="$ttl" python3 - <<'PY'
import os, json, urllib.parse, urllib.request

msg = os.environ.get("NOTIFY_MSG", "")
title = os.environ.get("NOTIFY_TITLE", "Oracle ARM")
sent, failed, used = [], [], []

def post(url, data=None, ctype=None, timeout=15, expect=None):
    hdr = {"Content-Type": ctype} if ctype else {}
    with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=hdr), timeout=timeout) as r:
        body = r.read(500).decode("utf-8", "ignore")
    # 这些服务即使 key 无效/当日超额也返回 HTTP 200，必须查响应体，
    # 否则日志显示"已发送"而你根本收不到（最常见的静默失败）。
    if expect and expect not in body:
        raise RuntimeError("响应异常: " + body[:120].replace(chr(10), " "))
    return body

def go(name, fn):
    used.append(name)
    try:
        fn()
        sent.append(name)
    except Exception as e:
        detail = str(e)[:100] if isinstance(e, RuntimeError) else type(e).__name__
        failed.append("%s(%s)" % (name, detail))

key = os.environ.get("SERVERCHAN_KEY", "").strip()
if key:
    go("serverchan微信", lambda: post(
        "https://sctapi.ftqq.com/%s.send" % key,
        urllib.parse.urlencode({"title": title, "desp": msg}).encode(), expect='"code":0'))

wecom = os.environ.get("WECOM_WEBHOOK", "").strip()
if wecom:
    go("企微群机器人", lambda: post(wecom, json.dumps(
        {"msgtype": "text", "text": {"content": "%s\n%s" % (title, msg)}}).encode(),
        "application/json", expect='"errcode":0'))

tg_tok = os.environ.get("TELEGRAM_BOT_TOKEN", "").strip()
tg_chat = os.environ.get("TELEGRAM_CHAT_ID", "").strip()
if tg_tok and tg_chat:
    go("telegram", lambda: post(
        "https://api.telegram.org/bot%s/sendMessage" % tg_tok,
        json.dumps({"chat_id": tg_chat, "text": "%s\n%s" % (title, msg)}).encode(),
        "application/json", expect='"ok":true'))

smtp_host = os.environ.get("SMTP_HOST", "").strip()
mail_to = os.environ.get("MAIL_TO", "").strip()
if smtp_host and mail_to:
    def send_mail():
        import smtplib
        from email.mime.text import MIMEText
        port = int(os.environ.get("SMTP_PORT", "465") or 465)
        user = os.environ.get("SMTP_USER", "")
        pw = os.environ.get("SMTP_PASS", "")
        frm = os.environ.get("MAIL_FROM", "") or user
        m = MIMEText(msg, "plain", "utf-8")
        m["Subject"], m["From"], m["To"] = title, frm, mail_to
        if port == 465:
            s = smtplib.SMTP_SSL(smtp_host, port, timeout=25)
        else:
            s = smtplib.SMTP(smtp_host, port, timeout=25)
            s.ehlo()
            s.starttls()
            s.ehlo()
        try:
            if user:
                s.login(user, pw)
            s.sendmail(frm, [x.strip() for x in mail_to.split(",") if x.strip()], m.as_string())
        finally:
            s.quit()
    go("邮件", send_mail)

if used:
    print("  通知: 成功=[%s]%s" % (",".join(sent) or "-", ("  失败=[" + ",".join(failed) + "]") if failed else ""))
else:
    print("  未配置任何通知通道（可设 SERVERCHAN_KEY / WECOM_WEBHOOK / TELEGRAM_BOT_TOKEN+TELEGRAM_CHAT_ID / SMTP_HOST+MAIL_TO）")
PY
}

# ── 抢到之后的收尾：扩引导卷 / 改性能 / 推送 ────────────────────────────────
finalize() {
  local inst="$1" bv
  log "发现 A1 实例 $inst —— 执行收尾，之后不再抢"

  bv=$(oci compute boot-volume-attachment list --compartment-id "$COMPARTMENT_ID" \
        --instance-id "$inst" --no-retry --output json 2>/dev/null \
       | python3 -c 'import json,sys;raw=sys.stdin.read().strip();d=json.loads(raw) if raw.startswith("{") else {};print(d["data"][0]["boot-volume-id"] if d.get("data") else "")')

  if [ -z "$bv" ]; then
    log "  没找到 boot volume attachment，跳过扩卷（可稍后手动 oci bv boot-volume update）"
  else
    log "  boot volume = $bv"
    if [ -n "$BOOT_VOLUME_SIZE_GB" ]; then
      if oci bv boot-volume update --boot-volume-id "$bv" --size-in-gbs "$BOOT_VOLUME_SIZE_GB" --force >/dev/null 2>&1; then
        log "  已扩到 ${BOOT_VOLUME_SIZE_GB}GB"
      else
        log "  扩卷失败（可能已经是该大小，或额度不足）"
      fi
    fi
    if [ -n "$BOOT_VOLUME_VPUS_PER_GB" ]; then
      if oci bv boot-volume update --boot-volume-id "$bv" --vpus-per-gb "$BOOT_VOLUME_VPUS_PER_GB" --force >/dev/null 2>&1; then
        log "  VPUs/GB 已设为 $BOOT_VOLUME_VPUS_PER_GB（重启实例后生效）"
      else
        log "  改性能失败"
      fi
    fi
  fi

  notify "VM.Standard.A1.Flex 已创建（$inst），区域 $OCI_REGION，${OCPUS}OCPU/${MEMORY_GB}GB。去控制台或 SSH 登录。"
}

# ── 主循环 ────────────────────────────────────────────────────────────────────
log "抢机容器启动：AD=$AVAILABILITY_DOMAIN shape=${OCPUS}OCPU/${MEMORY_GB}GB interval=${RETRY_INTERVAL}s"

# 启动时就把通知通道配置情况打出来，免得抢到才发现没配
ch=""
[ -n "${SERVERCHAN_KEY:-}" ] && ch="$ch serverchan微信"
[ -n "${WECOM_WEBHOOK:-}" ] && ch="$ch 企微机器人"
[ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] && ch="$ch telegram"
[ -n "${SMTP_HOST:-}" ] && [ -n "${MAIL_TO:-}" ] && ch="$ch 邮件"
log "通知通道:${ch:- 无（只写容器日志，建议至少配一个）}"
if [ "$NOTIFY_FATAL" = "true" ] || [ "$NOTIFY_FATAL" = "1" ]; then
  log "通知策略: 成功 + 异常都推送（NOTIFY_FATAL=$NOTIFY_FATAL）"
else
  log "通知策略: 仅抢成功时推送（异常只记容器日志；如需告警设 NOTIFY_FATAL=true）"
fi

fatal_rounds=0

while true; do
  ids=$(list_a1)
  if [ -n "${ids// /}" ]; then
    # 幂等：任何时候发现已有 A1 就收尾 + 停手，不再建第二台
    finalize "${ids%% *}"
    log "已停止轮询（容器保活以便看日志）。要恢复抢机请先删掉该实例。"
    while true; do sleep 3600; done
  fi

  log "开始一轮轮询"
  ./oci-arm-catcher.sh
  rc=$?
  log "本轮结束 rc=$rc"

  if [ "$rc" -eq 0 ]; then
    # 脚本自己只在成功建实例时才 exit 0；回主循环走 finalize 分支
    fatal_rounds=0
    sleep 15
    continue
  fi

  # rc!=0：bash 版脚本只在「认证/参数/权限」这类致命错误才退出（容量类它会自己
  # 重试），所以重复推送没有意义，还会撞 Server酱 免费额度（每天 5 条）。
  # 只在第一次推告警，之后退避到 10 分钟并只记日志。
  fatal_rounds=$((fatal_rounds + 1))
  if [ "$fatal_rounds" -eq 1 ] && { [ "$NOTIFY_FATAL" = "true" ] || [ "$NOTIFY_FATAL" = "1" ]; }; then
    notify "抢机异常退出 rc=$rc，属于认证/参数类致命错误（不是没容量），需要人工看容器日志处理。" "Oracle ARM 抢机异常"
  else
    log "第 $fatal_rounds 次异常退出（rc=$rc），按 NOTIFY_FATAL=$NOTIFY_FATAL 策略只记日志、不推送"
  fi
  sleep 600
done

