// remote-print MCP server for AI assistants (Meta Muse custom connector, or any MCP client with OAuth).
//
// What it can do: keep an encrypted print request here (KV, 7 days).
// What it cannot do: print, or touch GitHub. The Mac pulls requests from here and prints them, but only
// after you turned "AI 자동 인쇄" on once with Face ID on the phone page (signed, checked by the Mac).
//
// The whole server lives under a secret path (/mcp/<SECRET>, /p/<SECRET>/...). The address is the key:
// paste it into the AI assistant once. While auto-print is on, whoever has it can print (rate-limited on the Mac).
//
// Env: OAUTH_KV (KV), RECIPIENT (Mac's age public key), PAGE_URL, secret SECRET.
import { OAuthProvider } from "@cloudflare/workers-oauth-provider";
import { Encrypter } from "age-encryption";

const MAX_BYTES = 20_000_000;
const MAX_TEXT = 100_000;
const MAX_PER_HOUR = 30;
const MAX_PENDING = 50;
const TTL = 7 * 86400;
const enc = new TextEncoder();

const hex = (buf) => [...new Uint8Array(buf)].map((x) => x.toString(16).padStart(2, "0")).join("");
const b64 = (bytes) => { let s = ""; for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000)); return btoa(s); };
const clean = (s, n) => String(s ?? "").replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, n);

function kindOf(b) {
  const h = hex(b.subarray(0, 8));
  if (h.startsWith("255044462d")) return "PDF";
  if (h === "89504e470d0a1a0a") return "PNG";
  if (h.startsWith("ffd8ff")) return "JPEG";
  return "";
}

// ---------- pending requests (KV) ----------
// shortcut: KV counter is approximate (eventually consistent); fine for stopping spam, not exact accounting.
async function rateLimited(env) {
  const key = `rl:${Math.floor(Date.now() / 3600_000)}`;
  const n = Number(await env.OAUTH_KV.get(key)) || 0;
  if (n >= MAX_PER_HOUR) return true;
  await env.OAUTH_KV.put(key, String(n + 1), { expirationTtl: 7200 });
  return false;
}

// Same doc.age + meta.json layout the phone uses.
async function queueJob(env, plain, title, src) {
  if (await rateLimited(env)) throw new Error(`시간당 ${MAX_PER_HOUR}건까지만 요청할 수 있습니다.`);
  if ((await env.OAUTH_KV.list({ prefix: "job:", limit: MAX_PENDING })).keys.length >= MAX_PENDING)
    throw new Error("대기 중인 요청이 너무 많습니다. 맥북이 켜져 있는지, 휴대폰에서 AI 비서 자동 인쇄가 켜져 있는지 확인하세요.");
  const e = new Encrypter(); e.addRecipient(env.RECIPIENT);
  const doc = await e.encrypt(plain);
  const job = `${Date.now().toString(36)}-${hex(crypto.getRandomValues(new Uint8Array(4)))}`;
  const meta = JSON.stringify({
    v: 1, job, created: Date.now(), sha256: hex(await crypto.subtle.digest("SHA-256", doc)), size: doc.length,
    src: clean(src, 40) || "AI 비서", title: clean(title, 80),
  });
  await env.OAUTH_KV.put(`job:${job}`, doc, { metadata: { m: meta }, expirationTtl: TTL });
  return `인쇄 요청을 넣었습니다 ("${clean(title, 80)}"). 맥북이 1분 안에 가져가 인쇄합니다. 인쇄되지 않으면 휴대폰에서 ${env.PAGE_URL} 의 "AI 비서 자동 인쇄"가 켜져 있는지 확인하세요.`;
}

// ---------- MCP tools ----------
const TOOLS = [
  {
    name: "print_text",
    description: "집 프린터로 글을 인쇄 요청합니다 (Queue text for printing on the user's home printer). 마크다운 없이 줄바꿈만 쓴 평문으로 보내세요.",
    inputSchema: { type: "object", properties: {
      title: { type: "string", description: "문서 제목 (인쇄물 맨 위와 맥북 기록에 남음)" },
      text: { type: "string", description: `인쇄할 평문 텍스트 (최대 ${MAX_TEXT}자)` },
    }, required: ["title", "text"] },
  },
  {
    name: "print_url",
    description: "공개 https 주소의 PDF·PNG·JPEG 파일을 집 프린터로 인쇄 요청합니다 (Queue a public PDF/PNG/JPEG URL for printing).",
    inputSchema: { type: "object", properties: {
      url: { type: "string", description: "https:// 로 시작하는 파일 주소" },
      title: { type: "string", description: "문서 제목 (인쇄물 맨 위와 맥북 기록에 남음)" },
    }, required: ["url"] },
  },
];

async function callTool(env, name, args, src) {
  if (name === "print_text") {
    const text = String(args?.text ?? "");
    if (!text.trim()) throw new Error("text 가 비어 있습니다.");
    if (text.length > MAX_TEXT) throw new Error(`text 는 ${MAX_TEXT}자까지입니다.`);
    return queueJob(env, enc.encode(`RPTXT1\n${clean(args.title, 80)}\n\n${text}`), args.title, src);
  }
  if (name === "print_url") {
    let u; try { u = new URL(String(args?.url)); } catch { throw new Error("url 형식이 잘못됐습니다."); }
    if (u.protocol !== "https:") throw new Error("https 주소만 받습니다.");
    const r = await fetch(u, { redirect: "follow" });  // global_fetch_strictly_public: no private addresses
    if (!r.ok) throw new Error(`파일을 받지 못했습니다 (${r.status})`);
    if (Number(r.headers.get("content-length")) > MAX_BYTES) throw new Error("20MB 이하만 인쇄할 수 있습니다.");
    const b = new Uint8Array(await r.arrayBuffer());
    if (b.length > MAX_BYTES) throw new Error("20MB 이하만 인쇄할 수 있습니다.");
    const kind = kindOf(b);
    if (!kind) throw new Error("PDF, PNG, JPEG 파일만 인쇄할 수 있습니다.");
    return queueJob(env, b, args.title || `${kind} · ${u.hostname}${u.pathname}`.slice(0, 80), src);
  }
  throw new Error(`없는 도구: ${name}`);
}

// Minimal MCP over streamable HTTP (stateless, JSON responses).
async function handleRpc(env, msg, src) {
  const { id, method, params } = msg ?? {};
  const ok = (result) => ({ jsonrpc: "2.0", id, result });
  if (id === undefined) return null;  // notification
  if (method === "initialize")
    return ok({ protocolVersion: params?.protocolVersion || "2025-06-18", capabilities: { tools: {} },
                serverInfo: { name: "remote-print", version: "1.0.0" },
                instructions: "사용자의 집 프린터로 인쇄를 요청합니다. 요청하면 집 맥북이 1분 안에 가져가 인쇄합니다." });
  if (method === "ping") return ok({});
  if (method === "tools/list") return ok({ tools: TOOLS });
  if (method === "tools/call") {
    try { return ok({ content: [{ type: "text", text: await callTool(env, params?.name, params?.arguments, src) }] }); }
    catch (e) { return ok({ content: [{ type: "text", text: e.message }], isError: true }); }
  }
  return { jsonrpc: "2.0", id, error: { code: -32601, message: "Method not found" } };
}

const mcpHandler = {
  async fetch(request, env, ctx) {
    if (request.method !== "POST") return new Response("Method Not Allowed", { status: 405, headers: { Allow: "POST" } });
    let body; try { body = await request.json(); } catch { return Response.json({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } }, { status: 400 }); }
    const src = ctx.props?.client;
    const out = Array.isArray(body)
      ? (await Promise.all(body.map((m) => handleRpc(env, m, src)))).filter(Boolean)
      : await handleRpc(env, body, src);
    if (out === null || (Array.isArray(out) && !out.length)) return new Response(null, { status: 202 });
    return Response.json(out);
  },
};

// ---------- phone page API (/p/<SECRET>/...) and auto sign-in ----------
function sameSecret(a, b) {  // constant time
  const x = enc.encode(String(a)), y = enc.encode(String(b));
  let d = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) d |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return d === 0;
}

async function phoneApi(request, env, rest) {
  const cors = { "Access-Control-Allow-Origin": new URL(env.PAGE_URL).origin, "Access-Control-Allow-Methods": "GET, DELETE",
                 "Cache-Control": "no-store", Vary: "Origin" };
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  const [what, job] = rest;
  if (what === "list" && request.method === "GET") {
    const { keys } = await env.OAUTH_KV.list({ prefix: "job:", limit: MAX_PENDING });
    return Response.json(keys.filter((k) => k.metadata?.m).map((k) => ({ job: k.name.slice(4), meta: k.metadata.m })), { headers: cors });
  }
  if (!/^[\w-]{1,64}$/.test(job || "")) return new Response("bad job", { status: 400, headers: cors });
  if (what === "doc" && request.method === "GET") {
    const doc = await env.OAUTH_KV.get(`job:${job}`, "arrayBuffer");
    return doc ? new Response(doc, { headers: { ...cors, "Content-Type": "application/octet-stream" } }) : new Response("gone", { status: 404, headers: cors });
  }
  if (what === "job" && request.method === "DELETE") {
    await env.OAUTH_KV.delete(`job:${job}`);
    return new Response(null, { status: 204, headers: cors });
  }
  return new Response("not found", { status: 404, headers: cors });
}

const defaultHandler = {
  async fetch(request, env) {
    const url = new URL(request.url);
    const parts = url.pathname.split("/").filter(Boolean);
    if (parts[0] === "p" && env.SECRET && sameSecret(parts[1] ?? "", env.SECRET)) return phoneApi(request, env, parts.slice(2));
    if (url.pathname !== "/authorize") return new Response("not found", { status: 404 });
    // No password page: only someone holding the secret address can reach /mcp/<SECRET>, and nothing
    // prints without Face ID on the phone. So any client that asks gets a token for that address.
    const oauth = env.OAUTH_PROVIDER;
    let auth;
    try { auth = await oauth.parseAuthRequest(request); }
    catch (e) {
      if (e?.redirectTo) return Response.redirect(e.redirectTo, 302);
      return new Response("잘못된 연결 요청입니다.", { status: 400 });
    }
    const client = clean((await oauth.lookupClient(auth.clientId))?.clientName, 40) || "AI 비서";
    const { redirectTo } = await oauth.completeAuthorization({
      request: auth, userId: "owner", scope: auth.scope, props: { client }, metadata: { client },
    });
    return Response.redirect(redirectTo, 302);
  },
};

// The public URL is only known per request (workers.dev or a custom domain), so build one provider per origin.
const providers = new Map();
export default {
  fetch(request, env, ctx) {
    if (!env.SECRET || env.SECRET.length < 32) return new Response("SECRET 이 설정되지 않았습니다.", { status: 500 });
    const url = new URL(request.url), origin = url.origin;
    // API-key mode (connectors that ask for an API key instead of OAuth sign-in):
    // URL .../mcp, key = the same secret. Sent as "Authorization: Bearer <key>" or an "X-API-Key" header.
    if (url.pathname === "/mcp" || url.pathname === `/mcp/${env.SECRET}`) {
      const h = request.headers;
      const key = (h.get("x-api-key") || h.get("api-key") || (h.get("authorization") || "").replace(/^Bearer\s+/i, "")).trim();
      if (key && sameSecret(key, env.SECRET)) return mcpHandler.fetch(request, env, { props: { client: "AI 비서" } });
    }
    if (!providers.has(origin)) providers.set(origin, new OAuthProvider({
      apiRoute: `/mcp/${env.SECRET}`,
      apiHandler: mcpHandler,
      defaultHandler,
      authorizeEndpoint: "/authorize",
      tokenEndpoint: "/oauth/token",
      clientRegistrationEndpoint: "/oauth/register",
      clientIdMetadataDocumentEnabled: true,
      resourceMetadata: { resource: `${origin}/mcp/${env.SECRET}`, authorization_servers: [origin] },
    }));
    return providers.get(origin).fetch(request, env, ctx);
  },
};
