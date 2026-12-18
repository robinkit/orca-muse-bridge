#!/usr/bin/env bash
# Muse Hook 轮询脚本 v2（支持自动下载 Orca 发来的图片/文件附件到本地 inbox-files/）
set -euo pipefail

if [ -n "${HATCH_HOOK_RUNTIME:-}" ] && [ -f "$HATCH_HOOK_RUNTIME" ]; then
  # shellcheck disable=SC1090
  source "$HATCH_HOOK_RUNTIME"
fi

do_wake() {
  local kind="$1"
  local payload="$2"
  if declare -F wake >/dev/null 2>&1; then
    wake "$kind" "$payload"
  else
    printf '{"wake":true,"kind":"%s","payload":%s}\n' "$kind" "$payload"
  fi
}

do_silent() {
  local reason="${1:-idle}"
  if declare -F silent >/dev/null 2>&1; then
    silent "$reason"
  fi
}

STATE_DIR="${ORCA_BRIDGE_STATE_DIR:-$HOME/hooks/state/orca-bridge}"
ENV_FILE="${ORCA_BRIDGE_ENV_FILE:-$STATE_DIR/bridge.env}"
INBOX_FILES_DIR="$STATE_DIR/inbox-files"
mkdir -p "$STATE_DIR" "$INBOX_FILES_DIR"

if [ ! -f "$ENV_FILE" ]; then
  do_silent "bridge.env missing"
  exit 0
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

: "${NTFY_URL:?NTFY_URL missing in $ENV_FILE}"
: "${NTFY_TOPIC:=orca-to-muse}"
: "${NTFY_TOKEN:=}"

LOCK_FILE="$STATE_DIR/orca-watch.lock"
CURSOR_FILE="$STATE_DIR/last_ntfy_id"
PENDING_FILE="$STATE_DIR/orca-pending.json"
PROCESSING_FILE="$STATE_DIR/orca-processing.json"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  exit 0
fi

if [ -f "$PROCESSING_FILE" ] && [ ! -f "$PENDING_FILE" ]; then
  now_ts=$(date +%s)
  mod_ts=$(stat -c %Y "$PROCESSING_FILE" 2>/dev/null || stat -f %m "$PROCESSING_FILE" 2>/dev/null || echo "$now_ts")
  if [ $((now_ts - mod_ts)) -gt 600 ]; then
    mv "$PROCESSING_FILE" "$PENDING_FILE"
  fi
fi

SINCE="30s"
if [ -f "$CURSOR_FILE" ]; then
  LAST_ID=$(tr -d '[:space:]' < "$CURSOR_FILE")
  if [ -n "$LAST_ID" ]; then
    SINCE="$LAST_ID"
  fi
fi

CURL_AUTH_ARGS=()
if [ -n "${NTFY_TOKEN}" ]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${NTFY_TOKEN}")
fi

RAW_NDJSON=$(curl -sS --max-time 15 \
  "${CURL_AUTH_ARGS[@]}" \
  "${NTFY_URL%/}/${NTFY_TOPIC}/json?poll=1&since=${SINCE}" || true)

TOTAL_PENDING=$(python3 - "$RAW_NDJSON" "$PENDING_FILE" "$CURSOR_FILE" "$INBOX_FILES_DIR" "$NTFY_TOKEN" <<'PY'
import json, os, re, sys, tempfile, urllib.request

raw, pending_path, cursor_path, inbox_dir, token = sys.argv[1:6]
existing = []
if os.path.exists(pending_path):
    try:
        existing = json.loads(open(pending_path, encoding="utf-8").read())
    except Exception:
        existing = []
if not isinstance(existing, list):
    existing = []

seen_ids = {m.get("msg_id") for m in existing if isinstance(m, dict)}
last_ntfy_id = None
added = 0

def safe_name(name: str) -> str:
    return re.sub(r'[<>:"/\\|?*\x00-\x1f]+', "_", name).strip() or "attachment.bin"

for line in raw.splitlines():
    line = line.strip()
    if not line:
        continue
    try:
        ev = json.loads(line)
    except Exception:
        continue
    if ev.get("event") != "message":
        continue
    nid = ev.get("id")
    if nid:
        last_ntfy_id = nid
    msg_raw = ev.get("message", "")
    try:
        payload = json.loads(msg_raw)
    except Exception:
        payload = {"msg_id": nid or "", "from": "orca", "text": msg_raw, "reply_agent_msg_id": ""}
    if payload.get("type") in ("bridge-check", "healthcheck"):
        continue
    mid = payload.get("msg_id") or nid
    if mid in seen_ids:
        continue
    payload["msg_id"] = mid
    payload["ntfy_id"] = nid

    # 自动用 curl 下载附带的图片/文件到本地 inbox-files/ 供 Muse 直接读取/看图
    local_files = []
    for idx, att in enumerate(payload.get("attachments") or [], 1):
        url = att.get("url")
        if not url:
            continue
        fname = safe_name(att.get("name") or f"file_{idx}")
        dest = os.path.join(inbox_dir, f"{mid}_{fname}")
        try:
            import subprocess
            cmd = ["curl", "-fsSL", "--max-time", "30"]
            if token:
                cmd += ["-H", f"Authorization: Bearer {token}"]
            cmd += ["-o", dest, url]
            subprocess.run(
                cmd,
                check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            )
            local_files.append(dest)
        except Exception as e:
            att["download_error"] = str(e)
    if local_files:
        payload["local_files"] = local_files

    existing.append(payload)
    seen_ids.add(mid)
    added += 1

if added > 0:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(pending_path), prefix=".pending.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(existing, f, ensure_ascii=False, indent=2)
    os.replace(tmp, pending_path)

if last_ntfy_id:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(cursor_path), prefix=".cursor.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(last_ntfy_id)
    os.replace(tmp, cursor_path)

print(len(existing))
PY
)

if [ "${TOTAL_PENDING:-0}" -gt 0 ]; then
  do_wake "new_orca_messages" "{\"count\":$TOTAL_PENDING,\"pending_file\":\"$PENDING_FILE\"}"
else
  do_silent "no new messages"
fi
