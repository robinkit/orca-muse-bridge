---
name: muse-relay
description: 通过自建 ntfy 与外部 Muse 双向中转文字、图片和文件（60 秒内单气泡同步返回，超时自动走 Webhook 兜底）。
---

# Muse 中转发送技能

将消息正文写入临时文件后调用脚本；如果主人附带了图片或文件，每个文件都加一个 `--file <路径>` 参数：

```bash
node skills/muse-relay/scripts/send_to_muse.mjs \
  --text-file /tmp/to-muse.txt \
  --file /path/to/image.png \
  --sender 'owner' \
  --wait 60
```

- 返回 `"mode": "sync"`：直接原样输出 `reply` 正文（有 `downloaded_files` 时附上 `[文件名](file:///...)`）。
- 返回 `"mode": "async_webhook"`：输出 `NO_REPLY` 等待 Webhook。