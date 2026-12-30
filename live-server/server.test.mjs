import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import crypto from "node:crypto";
import { createLiveServer } from "./server.mjs";

function listen(server) {
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      resolve(`http://127.0.0.1:${addr.port}`);
    });
  });
}

function close(server) {
  return new Promise((resolve) => server.close(() => resolve()));
}

function verifyHs256Jwt(token, secret) {
  const parts = token.split(".");
  assert.equal(parts.length, 3, "JWT must have 3 dot-separated parts");
  const [headerB64, payloadB64, sigB64] = parts;
  const expectedSig = crypto
    .createHmac("sha256", secret)
    .update(`${headerB64}.${payloadB64}`)
    .digest("base64")
    .replace(/=/g, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");
  assert.equal(sigB64, expectedSig, "JWT HS256 signature mismatch");
  const header = JSON.parse(Buffer.from(headerB64, "base64url").toString("utf8"));
  const payload = JSON.parse(Buffer.from(payloadB64, "base64url").toString("utf8"));
  return { header, payload };
}

test("live-server end-to-end with fake keys and mock OpenAI upstream", async () => {
  let lastUpstreamAuth = null;
  let lastUpstreamBody = null;

  const mockOpenAI = http.createServer((req, res) => {
    assert.equal(req.method, "POST");
    assert.equal(req.url, "/v1/live/sessions");
    lastUpstreamAuth = req.headers.authorization;
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      lastUpstreamBody = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      res.writeHead(201, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          session: { id: "live_test_123" },
          transport: { type: "webrtc", sdp: "v=0\r\nMockAnswerSDP" },
        })
      );
    });
  });

  const mockOpenAIUrl = await listen(mockOpenAI);
  const { server } = createLiveServer({
    ACCESS_TOKEN: "test-access-code",
    LIVEKIT_URL: "ws://127.0.0.1:7880",
    LIVEKIT_API_KEY: "devkey",
    LIVEKIT_API_SECRET: "super-secret-livekit-key",
    OPENAI_API_KEY: "sk-fake-test-key",
    OPENAI_BASE_URL: mockOpenAIUrl,
    GPT_LIVE_MODEL: "gpt-live-1.2",
    GPT_LIVE_MAX_SESSION_SECONDS: "600",
    GPT_LIVE_IDLE_TIMEOUT_S: "30",
  });
  const baseUrl = await listen(server);

  try {
    // 1. /health (unauthenticated)
    const healthRes = await fetch(`${baseUrl}/health`);
    assert.equal(healthRes.status, 200);
    const health = await healthRes.json();
    assert.equal(health.ok, true);
    assert.equal(health.livekitConfigured, true);
    assert.equal(health.openaiConfigured, true);
    assert.equal(health.gptLiveModel, "gpt-live-1.2");
    assert.equal(health.maxSessionSeconds, 600);

    // 2. Auth rejection on /apps
    const unauthRes = await fetch(`${baseUrl}/apps`);
    assert.equal(unauthRes.status, 401);
    const wrongRes = await fetch(`${baseUrl}/apps`, {
      headers: { Authorization: "Bearer wrong-token" },
    });
    assert.equal(wrongRes.status, 401);

    // 3. /apps succeeds with valid token
    const appsRes = await fetch(`${baseUrl}/apps`, {
      headers: { Authorization: "Bearer test-access-code" },
    });
    assert.equal(appsRes.status, 200);
    assert.deepEqual(await appsRes.json(), { apps: [] });

    // 4. /livekit-token mints valid HS256 JWT with Gemini default
    const lkRes = await fetch(`${baseUrl}/livekit-token`, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-access-code",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ source: "glasses" }),
    });
    assert.equal(lkRes.status, 200);
    const lkBody = await lkRes.json();
    assert.equal(lkBody.url, "ws://127.0.0.1:7880");
    assert.match(lkBody.room, /^vc-nick-/);
    const { header, payload } = verifyHs256Jwt(lkBody.token, "super-secret-livekit-key");
    assert.equal(header.alg, "HS256");
    assert.equal(payload.iss, "devkey");
    assert.equal(payload.sub, "nick");
    assert.equal(payload.video.roomJoin, true);
    assert.equal(payload.video.room, lkBody.room);
    assert.deepEqual(JSON.parse(payload.metadata), { engine: "gemini", source: "glasses" });

    // 5. /notes CRUD
    const createNote = await fetch(`${baseUrl}/notes`, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-access-code",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ text: "Check Ray-Ban firmware", tag: "glasses" }),
    });
    assert.equal(createNote.status, 201);
    const { note } = await createNote.json();
    const listNotes = await fetch(`${baseUrl}/notes?tag=glasses`, {
      headers: { Authorization: "Bearer test-access-code" },
    });
    assert.equal((await listNotes.json()).notes.length, 1);
    const delNote = await fetch(`${baseUrl}/notes/${note.id}`, {
      method: "DELETE",
      headers: { Authorization: "Bearer test-access-code" },
    });
    assert.equal(delNote.status, 200);

    // 6. /gpt-live/session exchanges SDP with OpenAI /v1/live/sessions
    const sdpRes = await fetch(`${baseUrl}/gpt-live/session`, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-access-code",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ sdp: "v=0\r\nMockOfferSDP" }),
    });
    assert.equal(sdpRes.status, 201);
    const sdpJson = await sdpRes.json();
    assert.equal(sdpJson.session.id, "live_test_123");
    assert.equal(sdpJson.transport.type, "webrtc");
    assert.equal(sdpJson.transport.sdp, "v=0\r\nMockAnswerSDP");
    assert.deepEqual(sdpJson.limits, { max_session_seconds: 600, idle_timeout_s: 30 });
    assert.equal(lastUpstreamAuth, "Bearer sk-fake-test-key");
    assert.equal(lastUpstreamBody.session.model, "gpt-live-1.2");
    assert.deepEqual(lastUpstreamBody.session.wake_policy, { type: "speech" });
    assert.equal(lastUpstreamBody.session.idle_timeout_s, 30);
    assert.deepEqual(lastUpstreamBody.transport, { type: "webrtc", sdp: "v=0\r\nMockOfferSDP" });
  } finally {
    await close(server);
    await close(mockOpenAI);
  }
});

test("returns 503 for /gpt-live/session when OPENAI_API_KEY is unset", async () => {
  const { server } = createLiveServer({
    ACCESS_TOKEN: "test-access-code",
    OPENAI_API_KEY: "",
  });
  const baseUrl = await listen(server);
  try {
    const res = await fetch(`${baseUrl}/gpt-live/session`, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-access-code",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ sdp: "v=0\r\nOffer" }),
    });
    assert.equal(res.status, 503);
  } finally {
    await close(server);
  }
});

test("gemini ephemeral token + GPT-Live facing context with fake keys", async () => {
  let geminiReq = null;
  let liveBody = null;
  const mock = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const body = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
      if (req.url === "/v1beta/auth_tokens") {
        geminiReq = { key: req.headers["x-goog-api-key"], body };
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ name: "auth_tokens/fake-ephemeral" }));
        return;
      }
      if (req.url === "/v1/live/sessions") {
        liveBody = body;
        res.writeHead(201, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ session: { id: "live_x" }, transport: { type: "webrtc", sdp: "answer" } }));
        return;
      }
      res.writeHead(404);
      res.end("{}");
    });
  });
  const mockUrl = await listen(mock);
  const { server } = createLiveServer({
    ACCESS_TOKEN: "test-access-code",
    GEMINI_API_KEY: "fake-gemini-key",
    GEMINI_BASE_URL: mockUrl,
    OPENAI_API_KEY: "sk-fake",
    OPENAI_BASE_URL: mockUrl,
  });
  const baseUrl = await listen(server);
  try {
    const unauth = await fetch(baseUrl + "/gemini-live/token", { method: "POST" });
    assert.equal(unauth.status, 401);

    const tok = await fetch(baseUrl + "/gemini-live/token", {
      method: "POST",
      headers: { Authorization: "Bearer test-access-code" },
    });
    assert.equal(tok.status, 200);
    const tj = await tok.json();
    assert.equal(tj.token, "auth_tokens/fake-ephemeral");
    assert.equal(tj.model, "gemini-live-1");
    assert.match(tj.websocketUrl, /BidiGenerateContentConstrained\?access_token=auth_tokens%2Ffake-ephemeral$/);
    assert.equal(geminiReq.key, "fake-gemini-key");
    assert.equal(geminiReq.body.uses, 1);
    assert.ok(!JSON.stringify(tj).includes("fake-gemini-key"));

    const live = await fetch(baseUrl + "/gpt-live/session", {
      method: "POST",
      headers: { Authorization: "Bearer test-access-code", "Content-Type": "application/json" },
      body: JSON.stringify({ sdp: "offer", facing: "Nick is facing: Test Church; about 20 m away." }),
    });
    assert.equal(live.status, 201);
    assert.equal(liveBody.session.model, "gpt-live-1.2");
    assert.match(liveBody.session.instructions, /Nick is facing: Test Church/);
  } finally {
    await close(server);
    await close(mock);
  }
});

test("gemini token returns 503 when no Gemini key is set", async () => {
  const { server } = createLiveServer({ ACCESS_TOKEN: "t", GEMINI_API_KEY: "", GOOGLE_API_KEY: "" });
  const baseUrl = await listen(server);
  try {
    const res = await fetch(baseUrl + "/gemini-live/token", {
      method: "POST",
      headers: { Authorization: "Bearer t" },
    });
    assert.equal(res.status, 503);
  } finally {
    await close(server);
  }
});
