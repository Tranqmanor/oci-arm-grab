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

# ── 微信推送（没配 SERVERCHAN_KEY 就只打日志）───────────────────────────────
notify() {
  local msg="$1"
  log "NOTIFY: $msg"
  [ -n "${SERVERCHAN_KEY:-}" ] || return 0
  python3 - "$SERVERCHAN_KEY" "$msg" <<'PY' || log "  serverchan 推送失败（忽略）"
import sys, urllib.parse, urllib.request
key, desp = sys.argv[1], sys.argv[2]
url = "https://sctapi.ftqq.com/%s.send" % key
data = urllib.parse.urlencode({"title": "Oracle ARM \u62a2\u5230\u4e86", "desp": desp}).encode()
try:
    urllib.request.urlopen(url, data=data, timeout=15).read()
    print("serverchan ok")
except Exception as exc:
    print("serverchan error:", exc)
    sys.exit(1)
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

  # rc!=0：脚本判定为致命错误（认证/参数/权限类）。通知限流，别刷屏。
  fatal_rounds=$((fatal_rounds + 1))
  if [ $((fatal_rounds % 5)) -eq 1 ]; then
    notify "抢机异常退出 rc=$rc（第 $fatal_rounds 轮）——多半是配置或权限问题，请看容器日志"
  fi
  sleep 120
done

