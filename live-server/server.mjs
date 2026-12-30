#!/usr/bin/env node
/**
 * VisionClaw local live-server (zero external dependencies, Node 22+).
 *
 * Replaces the Anthropic Managed Agents gateway for local/self-hosted use:
 *  - Validates a single shared ACCESS_TOKEN (and optional GATEWAY_SERVICE_TOKEN).
 *  - Answers the minimum iOS + agent endpoints (/health, /apps, /pending-notifications, /notes).
 *  - Mints LiveKit HS256 room JWTs at POST /livekit-token for Gemini Live / OpenAI Realtime via agent/main.py.
 *  - Brokers OpenAI GPT-Live-1.2 WebRTC SDP offers at POST /gpt-live/session (and /api/session)
 *    using POST /v1/live/sessions while keeping OPENAI_API_KEY strictly on the server.
 *
 * Docs referenced:
 *  - https://developers.openai.com/api/docs/guides/live
 *  - https://developers.openai.com/api/docs/guides/voice-webrtc?api=live
 *  - https://developers.openai.com/api/docs/guides/live-conversations
 *  - https://developers.openai.com/api/docs/models/gpt-live-1.2
 */

import http from "node:http";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const DEFAULT_INSTRUCTIONS =
  "You are VisionClaw running on Ray-Ban Meta smart glasses. Be concise, natural, and direct. " +
  "Answer questions about the camera view directly. If you cannot see a detail clearly, ask for a closer look.";

const MAX_BODY_BYTES = 64 * 1024;
const MAX_NOTES_PER_USER = 200;

/** Load key=value pairs from a .env file into env if not already defined. */
export function loadDotEnv(filePath) {
  if (!fs.existsSync(filePath)) return;
  const raw = fs.readFileSync(filePath, "utf8");
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq <= 0) continue;
    const key = trimmed.slice(0, eq).trim();
    let val = trimmed.slice(eq + 1).trim();
    if (
      (val.startsWith('"') && val.endsWith('"')) ||
      (val.startsWith("'") && val.endsWith("'"))
    ) {
      val = val.slice(1, -1);
    }
    if (process.env[key] === undefined) {
      process.env[key] = val;
    }
  }
}

function base64UrlEncode(input) {
  const buf = typeof input === "string" ? Buffer.from(input, "utf8") : input;
  return buf.toString("base64").replace(/=/g, "").replace(/\+/g, "-").replace(/\//g, "_");
}

/** Mint a LiveKit-compatible HS256 JWT without external dependencies. */
export function mintLiveKitJwt({ apiKey, apiSecret, identity, room, metadata, ttlSeconds = 900 }) {
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: "HS256", typ: "JWT" };
  const payload = {
    iss: apiKey,
    sub: identity,
    iat: now,
    nbf: now,
    exp: now + ttlSeconds,
    jti: crypto.randomUUID(),
    metadata: typeof metadata === "string" ? metadata : JSON.stringify(metadata),
    video: {
      roomJoin: true,
      room,
      canPublish: true,
      canSubscribe: true,
    },
  };
  const signingInput = `${base64UrlEncode(JSON.stringify(header))}.${base64UrlEncode(JSON.stringify(payload))}`;
  const sig = crypto.createHmac("sha256", apiSecret).update(signingInput).digest();
  return `${signingInput}.${base64UrlEncode(sig)}`;
}

function timingSafeMatch(provided, expected) {
  if (!provided || !expected) return false;
  const a = Buffer.from(provided, "utf8");
  const b = Buffer.from(expected, "utf8");
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function parseIntClamped(val, fallback, min, max) {
  const n = Number.parseInt(String(val ?? ""), 10);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(Math.max(n, min), max);
}

function readJsonBody(req, maxBytes = MAX_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on("data", (chunk) => {
      total += chunk.length;
      if (total > maxBytes) {
        const err = new Error("Payload too large");
        err.statusCode = 413;
        reject(err);
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      if (total === 0) {
        resolve({});
        return;
      }
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
      } catch {
        const err = new Error("Invalid JSON body");
        err.statusCode = 400;
        reject(err);
      }
    });
    req.on("error", reject);
  });
}

function sendJson(res, status, data) {
  const body = JSON.stringify(data);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

export function createLiveServer(overrides = {}) {
  const env = { ...process.env, ...overrides };
  const accessToken = (env.ACCESS_TOKEN || "").trim();
  const serviceToken = (env.GATEWAY_SERVICE_TOKEN || "").trim();
  const defaultUserId = (env.DEFAULT_USER_ID || "nick").trim() || "nick";

  const livekitUrl = (env.LIVEKIT_URL || "").trim();
  const livekitApiKey = (env.LIVEKIT_API_KEY || "").trim();
  const livekitApiSecret = (env.LIVEKIT_API_SECRET || "").trim();

  const openaiApiKey = (env.OPENAI_API_KEY || "").trim();
  const geminiApiKey = (env.GEMINI_API_KEY || env.GOOGLE_API_KEY || "").trim();
  const geminiBaseUrl = (env.GEMINI_BASE_URL || "https://generativelanguage.googleapis.com").replace(/\/+$/, "");
  // gemini-live-1 is Google's recommended production Live model for BidiGenerateContent.
  const geminiLiveModel = (env.GEMINI_LIVE_MODEL || "gemini-live-1").trim();
  const openaiBaseUrl = (env.OPENAI_BASE_URL || "https://api.openai.com").replace(/\/+$/, "");
  const gptLiveModel = (env.GPT_LIVE_MODEL || "gpt-live-1.2").trim();
  const gptLiveVoice = (env.GPT_LIVE_VOICE || "").trim();
  const gptLiveInstructions = (env.GPT_LIVE_INSTRUCTIONS || DEFAULT_INSTRUCTIONS).trim();
  const gptLiveDelegationModel = (env.GPT_LIVE_DELEGATION_MODEL || "").trim();
  const maxSessionSeconds = parseIntClamped(env.GPT_LIVE_MAX_SESSION_SECONDS, 600, 30, 3600);
  // OpenAI Live API docs: idle_timeout_s accepts a whole number from 5 to 60.
  const idleTimeoutS = parseIntClamped(env.GPT_LIVE_IDLE_TIMEOUT_S, 30, 5, 60);

  // Lightweight in-memory state for agent convenience tools (notes, pending notifications).
  const notesByUser = new Map();
  const pendingByUser = new Map();

  function authenticate(req) {
    const auth = req.headers.authorization || "";
    if (!auth.startsWith("Bearer ")) return null;
    const token = auth.slice("Bearer ".length).trim();
    if (!token) return null;

    if (accessToken && timingSafeMatch(token, accessToken)) {
      const headerUser = String(req.headers["x-user-id"] || "").trim();
      return headerUser || defaultUserId;
    }
    if (serviceToken && timingSafeMatch(token, serviceToken)) {
      const headerUser = String(req.headers["x-user-id"] || "").trim();
      return headerUser || defaultUserId;
    }
    return null;
  }

  function getUserNotes(userId) {
    if (!notesByUser.has(userId)) notesByUser.set(userId, []);
    return notesByUser.get(userId);
  }

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url || "/", "http://localhost");
      const method = (req.method || "GET").toUpperCase();
      const pathname = url.pathname;

      if (method === "GET" && pathname === "/health") {
        sendJson(res, 200, {
          ok: true,
          mode: "local-live-server",
          livekitConfigured: Boolean(livekitUrl && livekitApiKey && livekitApiSecret),
          openaiConfigured: Boolean(openaiApiKey),
          geminiConfigured: Boolean(geminiApiKey),
          geminiLiveModel,
          gptLiveModel,
          maxSessionSeconds,
          idleTimeoutS,
        });
        return;
      }

      const userId = authenticate(req);
      if (!userId) {
        sendJson(res, 401, { error: { message: "Invalid or missing access token" } });
        return;
      }

      // iOS access-code gate + agent reconnect check
      if (method === "GET" && pathname === "/apps") {
        sendJson(res, 200, { apps: [] });
        return;
      }

      // Agent parked notifications
      if (pathname === "/pending-notifications") {
        if (method === "GET") {
          const items = pendingByUser.get(userId) || [];
          pendingByUser.set(userId, []);
          sendJson(res, 200, { notifications: items });
          return;
        }
        if (method === "POST") {
          const body = await readJsonBody(req);
          const text = String(body?.text ?? "").trim();
          if (!text) {
            sendJson(res, 400, { error: { message: "text is required" } });
            return;
          }
          const items = pendingByUser.get(userId) || [];
          items.push({ id: crypto.randomUUID(), text, createdAt: Date.now() });
          pendingByUser.set(userId, items);
          sendJson(res, 200, { ok: true });
          return;
        }
      }

      // Agent voice notes (optional, in-memory)
      if (pathname === "/notes") {
        if (method === "GET") {
          const tag = url.searchParams.get("tag");
          let notes = getUserNotes(userId);
          if (tag) notes = notes.filter((n) => n.tag === tag);
          sendJson(res, 200, { notes: [...notes].reverse() });
          return;
        }
        if (method === "POST") {
          const body = await readJsonBody(req);
          const text = String(body?.text ?? "").trim();
          if (!text) {
            sendJson(res, 400, { error: { message: "text is required" } });
            return;
          }
          const tag = body?.tag ? String(body.tag).trim() : null;
          const note = { id: crypto.randomUUID(), text, tag, createdAt: Date.now() };
          const notes = getUserNotes(userId);
          notes.push(note);
          if (notes.length > MAX_NOTES_PER_USER) {
            notesByUser.set(userId, notes.slice(-MAX_NOTES_PER_USER));
          }
          sendJson(res, 201, { note });
          return;
        }
      }

      if (method === "DELETE" && pathname.startsWith("/notes/")) {
        const noteId = decodeURIComponent(pathname.slice("/notes/".length));
        const notes = getUserNotes(userId);
        const next = notes.filter((n) => n.id !== noteId);
        if (next.length === notes.length) {
          sendJson(res, 404, { error: { message: "Note not found" } });
          return;
        }
        notesByUser.set(userId, next);
        sendJson(res, 200, { ok: true });
        return;
      }

      // LiveKit room ticket for Gemini Live (default) or OpenAI Realtime worker
      if (method === "POST" && pathname === "/livekit-token") {
        if (!livekitUrl || !livekitApiKey || !livekitApiSecret) {
          sendJson(res, 503, { error: { message: "LiveKit is not configured on this server" } });
          return;
        }
        const body = await readJsonBody(req);
        const engine = body?.engine === "openai" ? "openai" : "gemini";
        const rawSource = body?.source;
        const source = rawSource === "glasses" || rawSource === "phone" ? rawSource : undefined;
        const assistive = body?.profile === "assistive";

        const metadata = { engine };
        if (source) metadata.source = source;
        if (assistive) metadata.profile = "assistive";

        const room = `vc-${userId}-${Date.now().toString(36)}`;
        const token = mintLiveKitJwt({
          apiKey: livekitApiKey,
          apiSecret: livekitApiSecret,
          identity: userId,
          room,
          metadata,
        });
        sendJson(res, 200, { url: livekitUrl, room, token });
        return;
      }

      // Travel Guide: mint a short-lived Gemini Live ephemeral token so the phone
      // can open the Live WebSocket directly without holding the Gemini API key.
      // https://ai.google.dev/gemini-api/docs/live-api/ephemeral-tokens
      // https://ai.google.dev/gemini-api/docs/live-api/get-started-websocket
      if (method === "POST" && pathname === "/gemini-live/token") {
        if (!geminiApiKey) {
          sendJson(res, 503, { error: { message: "GEMINI_API_KEY is not configured on this server" } });
          return;
        }
        const now = Date.now();
        const upstream = await fetch(geminiBaseUrl + "/v1beta/auth_tokens", {
          method: "POST",
          headers: { "x-goog-api-key": geminiApiKey, "Content-Type": "application/json" },
          body: JSON.stringify({
            uses: 1,
            expireTime: new Date(now + 30 * 60 * 1000).toISOString(),
            newSessionExpireTime: new Date(now + 60 * 1000).toISOString(),
          }),
        });
        if (!upstream.ok) {
          console.error("[live-server] Gemini auth_tokens failed with HTTP " + upstream.status);
          sendJson(res, upstream.status >= 400 && upstream.status < 600 ? upstream.status : 502, {
            error: { message: "Could not mint Gemini Live token" },
          });
          return;
        }
        let tokenName = "";
        try {
          const parsed = await upstream.json();
          tokenName = typeof parsed?.name === "string" ? parsed.name : "";
        } catch {
          tokenName = "";
        }
        if (!tokenName) {
          sendJson(res, 502, { error: { message: "Gemini token response had no name" } });
          return;
        }
        sendJson(res, 200, {
          token: tokenName,
          model: geminiLiveModel,
          websocketUrl:
            "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained?access_token=" +
            encodeURIComponent(tokenName),
        });
        return;
      }

      // OpenAI GPT-Live-1.2 WebRTC SDP exchange (POST /v1/live/sessions)
      if (method === "POST" && (pathname === "/gpt-live/session" || pathname === "/api/session")) {
        if (!openaiApiKey) {
          sendJson(res, 503, { error: { message: "OPENAI_API_KEY is not configured on this server" } });
          return;
        }
        const body = await readJsonBody(req);
        const sdp = typeof body?.sdp === "string" ? body.sdp.trim() : "";
        if (!sdp) {
          sendJson(res, 400, { error: { message: "An SDP offer is required" } });
          return;
        }

        const instructions =
          typeof body?.instructions === "string" && body.instructions.trim()
            ? body.instructions.trim()
            : gptLiveInstructions;
        // The one link from Travel Guide: what Nick is facing, added to the
        // session instructions at call start. Capped well under 500 tokens.
        const facing = typeof body?.facing === "string" ? body.facing.trim().slice(0, 1500) : "";

        // Matches OpenAI Live API WebRTC spec:
        // https://developers.openai.com/api/docs/guides/voice-webrtc?api=live
        // https://developers.openai.com/api/docs/guides/live-conversations#configure-standby
        const sessionConfig = {
          model: gptLiveModel,
          instructions: facing ? instructions + "\n\n" + facing : instructions,
          wake_policy: { type: "speech" },
          idle_timeout_s: idleTimeoutS,
        };
        if (gptLiveVoice) {
          sessionConfig.audio = { output: { voice: gptLiveVoice } };
        }
        if (gptLiveDelegationModel) {
          sessionConfig.delegation = {
            type: "responses",
            responses: {
              model: gptLiveDelegationModel,
              instructions:
                "Use web search when current facts are needed. Return concise, grounded results for a spoken conversation.",
              tools: [{ type: "web_search" }],
              tool_choice: "auto",
            },
          };
        }

        const upstream = await fetch(`${openaiBaseUrl}/v1/live/sessions`, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${openaiApiKey}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            session: sessionConfig,
            transport: {
              type: "webrtc",
              sdp,
            },
          }),
        });

        const rawText = await upstream.text();
        if (!upstream.ok) {
          console.error(`[live-server] OpenAI /v1/live/sessions failed with HTTP ${upstream.status}`);
          sendJson(res, upstream.status >= 400 && upstream.status < 600 ? upstream.status : 502, {
            error: { message: "Live session creation failed" },
          });
          return;
        }

        let parsed;
        try {
          parsed = JSON.parse(rawText);
        } catch {
          sendJson(res, 502, { error: { message: "Invalid response from OpenAI Live API" } });
          return;
        }

        sendJson(res, 201, {
          ...parsed,
          limits: {
            max_session_seconds: maxSessionSeconds,
            idle_timeout_s: idleTimeoutS,
          },
        });
        return;
      }

      sendJson(res, 404, { error: { message: "Not found" } });
    } catch (err) {
      const status = err?.statusCode || 500;
      const message = status < 500 ? err.message : "Internal server error";
      if (status >= 500) {
        console.error("[live-server] unhandled error:", err?.message || err);
      }
      sendJson(res, status, { error: { message } });
    }
  });

  return { server };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const dir = path.dirname(fileURLToPath(import.meta.url));
  loadDotEnv(path.join(dir, ".env"));

  if (!process.env.ACCESS_TOKEN) {
    console.error("[live-server] FATAL: set ACCESS_TOKEN in environment or live-server/.env");
    process.exit(1);
  }

  const host = process.env.HOST || "0.0.0.0";
  const port = parseIntClamped(process.env.PORT, 8787, 1, 65535);
  const { server } = createLiveServer();
  server.listen(port, host, () => {
    console.log(`[live-server] listening on http://${host}:${port}`);
  });
}
