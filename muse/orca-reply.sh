#!/usr/bin/env bash
# Muse 回话脚本 v4（全走 curl POST，修复 Muse 出站代理对 python PUT 不注入 Token 导致 403 的问题）
# 用法：
#   echo "回复正文" | bash orca-reply.sh --reply-to <原msg_id> [--reply-agent-msg-id <id>] [--file /path/a.png]
set -euo pipefail

STATE_DIR="${ORCA_BRIDGE_STATE_DIR:-$HOME/hooks/state/orca-bridge}"
ENV_FILE="${ORCA_BRIDGE_ENV_FILE:-$STATE_DIR/bridge.env}"
LEDGER_FILE="$STATE_DIR/sent-ledger.txt"
mkdir -p "$STATE_DIR"

# shellcheck disable=SC1090
source "$ENV_FILE"
: "${NTFY_URL:?NTFY_URL missing in $ENV_FILE}"
: "${NTFY_REPLY_TOPIC:=muse-to-orca}"
: "${NTFY_FILES_TOPIC:=orca-files}"
: "${NTFY_TOKEN:=}"
: "${ORCA_WEBHOOK_URL:?ORCA_WEBHOOK_URL missing in $ENV_FILE}"

CURL_AUTH_ARGS=()
if [ -n "${NTFY_TOKEN}" ]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${NTFY_TOKEN}")
fi

REPLY_TO=""
REPLY_AGENT_MSG_ID=""
FILES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --reply-to) REPLY_TO="$2"; shift 2 ;;
    --reply-agent-msg-id) REPLY_AGENT_MSG_ID="$2"; shift 2 ;;
    --file) FILES+=("$2"); shift 2 ;;
    *) shift ;;
  esac
done

TEXT=$(cat)
if [ -z "$TEXT" ] && [ "${#FILES[@]}" -eq 0 ]; then
  echo "ERROR: empty reply text and no files" >&2
  exit 2
fi

KEY="${REPLY_TO:-$(date +%s)}"
if [ -f "$LEDGER_FILE" ] && grep -qxF "$KEY" "$LEDGER_FILE"; then
  echo "SEND_ALREADY_SENT:$KEY"
  exit 0
fi

# 逐个用 curl POST 上传附件（优先 /orca-files，若 403 则自动回落 /muse-to-orca）
ATTACHMENTS_JSON="[]"
if [ "${#FILES[@]}" -gt 0 ]; then
  TMP_ATTS=$(mktemp)
  trap 'rm -f "$TMP_ATTS"' EXIT
  for fpath in "${FILES[@]}"; do
    [ -f "$fpath" ] || continue
    orig_name=$(basename "$fpath")
    safe_hdr=$(python3 -c 'import pathlib,re,sys; p=pathlib.Path(sys.argv[1]); s=re.sub(r"[^A-Za-z0-9._-]+","_",p.stem).strip("_") or "file"; e=re.sub(r"[^A-Za-z0-9.]+","",p.suffix)[:12]; print(f"{s[:48]}{e}")' "$orig_name")
    resp_body=""
    for topic in "${NTFY_FILES_TOPIC}" "${NTFY_REPLY_TOPIC}"; do
      tmp_resp=$(mktemp)
      code=$(curl -sS -o "$tmp_resp" -w '%{http_code}' \
        -X POST \
        "${CURL_AUTH_ARGS[@]}" \
        -H "Filename: ${safe_hdr}" \
        --data-binary "@${fpath}" \
        "${NTFY_URL%/}/${topic}" || echo "000")
      if [ "$code" -ge 200 ] && [ "$code" -lt 300 ]; then
        resp_body=$(cat "$tmp_resp")
        rm -f "$tmp_resp"
        break
      fi
      rm -f "$tmp_resp"
    done
    if [ -n "$resp_body" ]; then
      python3 - "$orig_name" "$resp_body" >> "$TMP_ATTS" <<'PY'
import json, sys
orig, raw = sys.argv[1], sys.argv[2]
try:
    att = (json.loads(raw) or {}).get("attachment") or {}
    if att.get("url"):
        print(json.dumps({
            "name": orig,
            "url": att["url"],
            "size": att.get("size", 0),
            "mime": att.get("type") or "application/octet-stream",
        }, ensure_ascii=False))
except Exception:
    pass
PY
    fi
  done
  ATTACHMENTS_JSON=$(python3 - "$TMP_ATTS" <<'PY'
import json, sys
items = []
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if line:
        items.append(json.loads(line))
print(json.dumps(items, ensure_ascii=False))
PY
)
fi

PAYLOAD=$(python3 - "$KEY" "$REPLY_TO" "$REPLY_AGENT_MSG_ID" "$TEXT" "$ATTACHMENTS_JSON" <<'PY'
import json, sys, time
key, reply_to, agent_mid, text, atts_raw = sys.argv[1:6]
print(json.dumps({
    "msg_id": f"muse-{key}",
    "reply_to": reply_to,
    "reply_agent_msg_id": agent_mid,
    "from": "muse",
    "ts": int(time.time()),
    "text": (text or "（见附件）").strip(),
    "attachments": json.loads(atts_raw),
}, ensure_ascii=False))
PY
)

USE_SYNC=0
if [[ "$REPLY_TO" =~ ^orca-([0-9]+)- ]]; then
  MSG_TS="${BASH_REMATCH[1]}"
  NOW_TS=$(date +%s)
  if [ $((NOW_TS - MSG_TS)) -lt 55 ]; then
    USE_SYNC=1
  fi
fi

if [ "$USE_SYNC" -eq 1 ]; then
  HTTP_CODE=$(curl -sS -o /dev/null -w '%{http_code}' \
    -X POST \
    "${CURL_AUTH_ARGS[@]}" \
    -H 'Content-Type: application/json; charset=utf-8' \
    -H 'Title: muse:reply' \
    --data-binary "$PAYLOAD" \
    "${NTFY_URL%/}/${NTFY_REPLY_TOPIC}")
  if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
    echo "$KEY" >> "$LEDGER_FILE"
    echo "SENT_SYNC_OK:$HTTP_CODE:$KEY"
    exit 0
  fi
fi

HTTP_CODE=$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST \
  -H 'Content-Type: application/json; charset=utf-8' \
  --data-binary "$PAYLOAD" \
  "$ORCA_WEBHOOK_URL")

if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
  echo "$KEY" >> "$LEDGER_FILE"
  echo "SENT_WEBHOOK_OK:$HTTP_CODE:$KEY"
else
  echo "SEND_FAILED:$HTTP_CODE" >&2
  exit 1
fi
