#!/usr/bin/env node
/**
 * 将 Orca 消息与图片/文件通过自建 ntfy 转发给 Muse，
 * 并原地通过流式 JSON (NDJSON) 等待同步回话与附件下载。
 * 零外部依赖，兼容 Node.js 18.3+（Windows / macOS / Linux 通用）。
 */
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { parseArgs } from "node:util";

const UA = "orca-muse-relay/2.2";

const MIME_MAP = {
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".gif": "image/gif",
  ".webp": "image/webp",
  ".svg": "image/svg+xml",
  ".bmp": "image/bmp",
  ".pdf": "application/pdf",
  ".txt": "text/plain",
  ".md": "text/markdown",
  ".json": "application/json",
  ".csv": "text/csv",
  ".html": "text/html",
  ".zip": "application/zip",
  ".gz": "application/gzip",
  ".tar": "application/x-tar",
  ".mp3": "audio/mpeg",
  ".wav": "audio/wav",
  ".mp4": "video/mp4",
};

function guessMime(filename) {
  const ext = path.extname(filename).toLowerCase();
  return MIME_MAP[ext] || "application/octet-stream";
}

function loadEnv(envPath) {
  if (!fs.existsSync(envPath)) {
    throw new Error(`凭据文件不存在: ${envPath}`);
  }
  const content = fs.readFileSync(envPath, "utf8").replace(/^\uFEFF/, "");
  const out = {};
  for (const rawLine of content.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#") || !line.includes("=")) continue;
    const idx = line.indexOf("=");
    const k = line.slice(0, idx).trim();
    let v = line.slice(idx + 1).trim();
    if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) {
      v = v.slice(1, -1);
    }
    out[k] = v;
  }
  return out;
}

function safeFilename(name) {
  const cleaned = String(name || "")
    .replace(/[<>:"/\\|?*\x00-\x1f]+/g, "_")
    .trim();
  return cleaned || "attachment.bin";
}

function asciiHeaderFilename(name) {
  const parsed = path.parse(name);
  const stem = parsed.name.replace(/[^A-Za-z0-9._-]+/g, "_").replace(/^_+|_+$/g, "") || "file";
  const ext = parsed.ext.replace(/[^A-Za-z0-9.]+/g, "").slice(0, 12);
  return `${stem.slice(0, 48)}${ext}`;
}

function authHeaders(token, extra = {}) {
  const headers = { "User-Agent": UA, ...extra };
  if (token) headers.Authorization = `Bearer ${token}`;
  return headers;
}

async function uploadFile(baseUrl, filesTopic, token, filePath) {
  if (!fs.existsSync(filePath) || !fs.statSync(filePath).isFile()) {
    throw new Error(`附件不存在: ${filePath}`);
  }
  const raw = fs.readFileSync(filePath);
  const baseName = path.basename(filePath);
  const resp = await fetch(`${baseUrl.replace(/\/+$/, "")}/${filesTopic.replace(/^\/+/, "")}`, {
    method: "PUT",
    headers: authHeaders(token, {
      Filename: asciiHeaderFilename(baseName),
    }),
    body: raw,
    signal: AbortSignal.timeout(60_000),
  });
  if (!resp.ok) {
    const detail = await resp.text().catch(() => "");
    throw new Error(`ntfy 附件上传失败 (HTTP ${resp.status}): ${detail.slice(0, 200)}`);
  }
  const res = await resp.json();
  const att = res?.attachment || {};
  if (!att.url) {
    throw new Error(`ntfy 附件上传未返回 url: ${JSON.stringify(res)}`);
  }
  return {
    name: baseName,
    url: att.url,
    size: att.size ?? raw.length,
    mime: att.type || guessMime(baseName),
  };
}

async function downloadAttachments(attachments, token, msgId, downloadDir) {
  if (!Array.isArray(attachments) || attachments.length === 0) return [];
  fs.mkdirSync(downloadDir, { recursive: true });
  const saved = [];
  for (let i = 0; i < attachments.length; i++) {
    const att = attachments[i];
    if (!att?.url) continue;
    const name = safeFilename(att.name || `file_${i + 1}`);
    const dest = path.join(downloadDir, `${msgId}_${name}`);
    const resp = await fetch(att.url, {
      method: "GET",
      headers: authHeaders(token),
      signal: AbortSignal.timeout(60_000),
    });
    if (!resp.ok) {
      throw new Error(`附件下载失败 (HTTP ${resp.status}): ${att.url}`);
    }
    const buf = Buffer.from(await resp.arrayBuffer());
    fs.writeFileSync(dest, buf);
    saved.push(dest);
  }
  return saved;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitForReply(baseUrl, replyTopic, token, msgId, sinceTs, waitSeconds) {
  const deadline = Date.now() + waitSeconds * 1000;
  const replyUrl = `${baseUrl.replace(/\/+$/, "")}/${replyTopic.replace(/^\/+/, "")}/json?since=${sinceTs}`;

  while (Date.now() < deadline) {
    const remainingMs = Math.max(2000, deadline - Date.now());
    const sliceMs = Math.min(remainingMs, 30_000);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), sliceMs);

    try {
      const resp = await fetch(replyUrl, {
        method: "GET",
        headers: authHeaders(token),
        signal: controller.signal,
      });
      if (!resp.ok || !resp.body) {
        clearTimeout(timer);
        await sleep(1500);
        continue;
      }

      const reader = resp.body.getReader();
      const decoder = new TextDecoder("utf-8");
      let buffer = "";

      while (Date.now() < deadline) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let nlIdx;
        while ((nlIdx = buffer.indexOf("\n")) !== -1) {
          const line = buffer.slice(0, nlIdx).trim();
          buffer = buffer.slice(nlIdx + 1);
          if (!line) continue;
          let ev;
          try {
            ev = JSON.parse(line);
          } catch {
            continue;
          }
          if (ev?.event !== "message") continue;
          let payload;
          try {
            payload = JSON.parse(ev.message || "");
          } catch {
            continue;
          }
          if (payload?.reply_to === msgId) {
            clearTimeout(timer);
            controller.abort();
            reader.cancel().catch(() => {});
            return payload;
          }
        }
      }
      clearTimeout(timer);
    } catch (err) {
      clearTimeout(timer);
      if (err?.name === "AbortError") continue;
      if (Date.now() < deadline) await sleep(1500);
    }
  }
  return null;
}

async function main() {
  const { values } = parseArgs({
    options: {
      text: { type: "string", default: "" },
      "text-file": { type: "string" },
      file: { type: "string", multiple: true, default: [] },
      sender: { type: "string", default: "owner" },
      "reply-agent-msg-id": { type: "string", default: "" },
      wait: { type: "string", default: "60" },
      "download-dir": {
        type: "string",
        default: path.join(os.homedir(), "Downloads", "muse-files"),
      },
      "env-file": {
        type: "string",
        default: path.join(os.homedir(), ".ssh", "orca-muse-ntfy.env"),
      },
    },
    strict: true,
  });

  let text = values.text || "";
  if (values["text-file"]) {
    text = fs.readFileSync(values["text-file"], "utf8").replace(/^\uFEFF/, "");
  }
  text = text.trim();
  const files = values.file || [];
  if (!text && files.length === 0) {
    console.error("ERROR: 消息内容和附件不能同时为空");
    process.exit(2);
  }

  const waitSeconds = Math.max(0, Number.parseInt(values.wait, 10) || 0);
  const env = loadEnv(values["env-file"]);
  const baseUrl = (env.NTFY_URL || "").replace(/\/+$/, "");
  const topic = (env.NTFY_TOPIC || "orca-to-muse").replace(/^\/+/, "");
  const replyTopic = (env.NTFY_REPLY_TOPIC || "muse-to-orca").replace(/^\/+/, "");
  const filesTopic = (env.NTFY_FILES_TOPIC || "orca-files").replace(/^\/+/, "");
  const token = (env.NTFY_TOKEN || "").trim();
  if (!baseUrl) {
    throw new Error("凭据文件缺少 NTFY_URL");
  }

  const uploaded = [];
  for (const fp of files) {
    uploaded.push(await uploadFile(baseUrl, filesTopic, token, fp));
  }

  const nowTs = Math.floor(Date.now() / 1000);
  const msgId = `orca-${nowTs}-${crypto.randomBytes(4).toString("hex")}`;
  const payload = {
    msg_id: msgId,
    ts: nowTs,
    wait_until: nowTs + waitSeconds,
    from: values.sender,
    reply_agent_msg_id: values["reply-agent-msg-id"],
    text: text || "（见附件）",
    attachments: uploaded,
  };

  const pubResp = await fetch(`${baseUrl}/${topic}`, {
    method: "POST",
    headers: authHeaders(token, {
      "Content-Type": "application/json; charset=utf-8",
      Title: "orca:message",
    }),
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(20_000),
  });
  if (!pubResp.ok) {
    const detail = await pubResp.text().catch(() => "");
    throw new Error(`ntfy 发布消息失败 (HTTP ${pubResp.status}): ${detail.slice(0, 200)}`);
  }
  const pubRes = await pubResp.json();
  const ntfyId = pubRes?.id || null;

  if (waitSeconds > 0) {
    const replyPayload = await waitForReply(baseUrl, replyTopic, token, msgId, nowTs - 2, waitSeconds);
    if (replyPayload !== null) {
      const savedFiles = await downloadAttachments(
        replyPayload.attachments || [],
        token,
        msgId,
        values["download-dir"],
      );
      console.log(
        JSON.stringify({
          ok: true,
          mode: "sync",
          msg_id: msgId,
          ntfy_id: ntfyId,
          uploaded_count: uploaded.length,
          reply: String(replyPayload.text || "").trim(),
          downloaded_files: savedFiles,
        }),
      );
      return;
    }
  }

  console.log(
    JSON.stringify({
      ok: true,
      mode: "async_webhook",
      msg_id: msgId,
      ntfy_id: ntfyId,
      uploaded_count: uploaded.length,
    }),
  );
}

main().catch((err) => {
  console.error(`ERROR: ${err?.message || err}`);
  process.exit(1);
});
