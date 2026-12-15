// remote-print phone page
// - The document is encrypted here with age before upload, so GitHub only ever stores ciphertext.
// - Each print request is signed with this phone's passkey (Face ID); the Mac verifies the signature.
// - Settings live only in this browser's localStorage.
import { Encrypter } from "./age.js";

const API = "https://api.github.com";
const MAX_BYTES = 20_000_000;
const KEY = "remote-print";
const $ = (id) => document.getElementById(id);
const enc = new TextEncoder();

// ---------- helpers ----------
const b64url = (buf) => {
  const b = new Uint8Array(buf); let s = "";
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
const b64 = (buf) => { const s = b64url(buf).replace(/-/g, "+").replace(/_/g, "/"); return s + "=".repeat((4 - (s.length % 4)) % 4); };
const fromB64url = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));
const hex = (buf) => [...new Uint8Array(buf)].map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = (data) => crypto.subtle.digest("SHA-256", data);

const load = () => { try { return JSON.parse(localStorage.getItem(KEY)) || {}; } catch { return {}; } };
const save = (s) => localStorage.setItem(KEY, JSON.stringify(s));
let st = load();

function status(msg, kind = "") { const el = $("status"); el.textContent = msg; el.className = kind; }

async function gh(path, opts = {}) {
  const r = await fetch(`${API}/repos/${st.repo}/${path}`, {
    ...opts,
    headers: { Authorization: `Bearer ${st.token}`, Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", ...(opts.headers || {}) },
  });
  if (!r.ok) throw new Error(`GitHub ${r.status}: ${(await r.text()).slice(0, 200)}`);
  return r.json();
}
const putFile = (path, bytes, message, sha) =>
  gh(`contents/${path}`, { method: "PUT", body: JSON.stringify({ message, content: b64(bytes), ...(sha && { sha }) }) });
const shaOf = (path) => gh(`contents/${path}`).then((f) => f.sha, () => undefined);

// ---------- 0) setup from QR (#s=...) ----------
function readSetupFromHash() {
  const m = location.hash.match(/[#&]s=([A-Za-z0-9_-]+)/);
  if (!m) return;
  history.replaceState(null, "", location.pathname);  // keep the pairing secret out of history/bookmarks
  try {
    const s = JSON.parse(new TextDecoder().decode(fromB64url(m[1])));
    if (s.v !== 1 || !/^[\w.-]+\/[\w.-]+$/.test(s.repo) || !/^[0-9a-f]{64}$/.test(s.rh) || !s.pair || !s.secret) throw new Error();
    const same = st.repo === s.repo && st.rh === s.rh;
    // Opening the link again on a phone that is already connected changes nothing.
    if (same && st.credId) { status("이미 연결된 휴대폰입니다. 다음부터는 이 페이지를 바로 여세요.", "good"); return; }
    st = same ? { ...st, pair: s.pair, secret: s.secret } : { repo: s.repo, rh: s.rh, pair: s.pair, secret: s.secret };
    save(st);
  } catch { status("QR 코드 내용을 읽지 못했습니다. 맥북에서 새 QR 을 만들어 주세요.", "bad"); }
}

// ---------- 1) token check + fetch the Mac public key ----------
const fileText = (f) => new TextDecoder().decode(Uint8Array.from(atob(f.content.replace(/\n/g, "")), (c) => c.charCodeAt(0)));
async function loadRecipient() {
  const recipient = fileText(await gh("contents/recipient.txt")).trim();
  // The key from the repo must match the hash in the QR shown on the Mac (protects against a swapped key).
  if (hex(await sha256(enc.encode(recipient))) !== st.rh) throw new Error("맥북 공개키가 QR 과 다릅니다. 우편함이 바뀌었을 수 있습니다.");
  st.recipient = recipient; save(st);
}
async function saveToken() {
  const token = $("token").value.trim();
  if (!token) return;
  st.token = token;
  status("확인 중…");
  try {
    await loadRecipient();
    $("token").value = "";
    status("토큰 확인 완료", "good"); render();
  } catch (e) {
    delete st.token; save(st);
    status(`토큰을 확인하지 못했습니다. 우편함 레포를 골랐는지, Contents 권한이 Read and write 인지 확인하세요. (${e.message})`, "bad");
  }
}

// ---------- 2) passkey registration ----------
async function register() {
  status("Face ID 를 진행해 주세요…");
  try {
    const cred = await navigator.credentials.create({ publicKey: {
      rp: { id: location.hostname, name: "remote-print" },
      user: { id: crypto.getRandomValues(new Uint8Array(16)), name: `remote-print (${st.repo})`, displayName: "remote-print" },
      challenge: crypto.getRandomValues(new Uint8Array(32)),
      pubKeyCredParams: [{ type: "public-key", alg: -7 }],  // ES256 (P-256), verified on the Mac with openssl
      authenticatorSelection: { userVerification: "required", residentKey: "preferred" },
      attestation: "none", timeout: 120000,
    }});
    if (cred.response.getPublicKeyAlgorithm() !== -7) throw new Error("지원하지 않는 키 형식");
    const credId = b64url(cred.rawId);
    const spki = b64(cred.response.getPublicKey());
    const key = await crypto.subtle.importKey("raw", enc.encode(st.secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    const mac = hex(await crypto.subtle.sign("HMAC", key, enc.encode(`${credId}.${spki}`)));
    await putFile(`devices/${st.pair}.json`, enc.encode(JSON.stringify({ credId, spki, mac })), "remote-print: pair device");
    st.credId = credId; delete st.secret; delete st.pair; save(st);
    status("등록 요청을 보냈습니다. 맥북이 1분 안에 이 휴대폰을 등록합니다.", "good"); render();
  } catch (e) { status(`등록하지 못했습니다: ${e.message}`, "bad"); }
}

// ---------- signing (used by send and by approving AI requests) ----------
async function signMeta(meta) {
  status("Face ID 로 서명해 주세요…");
  const a = await navigator.credentials.get({ publicKey: {
    challenge: await sha256(meta),  // the signature covers meta.json, and meta.json covers the document hash
    rpId: location.hostname,
    // If this browser forgot which passkey it registered, let the phone offer its saved passkey.
    allowCredentials: st.credId ? [{ type: "public-key", id: fromB64url(st.credId) }] : [],
    userVerification: "required", timeout: 60000,
  }});
  st.credId = b64url(a.rawId); save(st);
  return enc.encode(JSON.stringify({
    credId: b64url(a.rawId), authData: b64url(a.response.authenticatorData),
    clientData: b64url(a.response.clientDataJSON), sig: b64url(a.response.signature),
  }));
}

// ---------- 4) AI assistant auto-print (./install.sh --muse) ----------
// muse.txt (private mailbox) holds the assistant server's secret address. Turning auto-print on signs
// {sha256: hash of muse.txt} once with Face ID into muse-allow/. From then on the Mac pulls requests from
// that server and prints them without asking. Turning it off deletes muse-allow/ (no Face ID needed).
async function loadMuse() {
  const box = $("s-pending");
  let museRaw;
  try { museRaw = Uint8Array.from(atob((await gh("contents/muse.txt")).content.replace(/\n/g, "")), (c) => c.charCodeAt(0)); }
  catch { box.hidden = true; return; }
  const want = hex(await sha256(museRaw));
  let on = false;
  try { on = JSON.parse(fileText(await gh("contents/muse-allow/meta.json"))).sha256 === want; } catch {}
  $("museState").textContent = on ? "켜짐 — AI 비서가 보낸 문서를 맥북이 바로 인쇄합니다." : "꺼짐 — AI 비서 요청은 인쇄되지 않습니다.";
  const btn = $("museToggle");
  btn.textContent = on ? "자동 인쇄 끄기" : "Face ID 로 자동 인쇄 켜기";
  btn.className = on ? "btn ghost" : "";
  btn.onclick = async () => {
    btn.disabled = true;
    try {
      if (on) {
        for (const f of ["assert.json", "meta.json"]) {
          const sha = await shaOf(`muse-allow/${f}`);
          if (sha) await gh(`contents/muse-allow/${f}`, { method: "DELETE", body: JSON.stringify({ message: "AI 자동 인쇄 끄기", sha }) });
        }
        status("껐습니다. 1분 안에 맥북이 멈춥니다.", "good");
      } else {
        const meta = enc.encode(JSON.stringify({ v: 1, job: "muse-allow", created: Date.now(), sha256: want, size: museRaw.length, src: "allow" }));
        const assert = await signMeta(meta);
        status("켜는 중…");
        await putFile("muse-allow/assert.json", assert, "AI 자동 인쇄 켜기", await shaOf("muse-allow/assert.json"));
        await putFile("muse-allow/meta.json", meta, "AI 자동 인쇄 켜기", await shaOf("muse-allow/meta.json"));
        status("켰습니다. 1분 안에 맥북이 AI 비서 요청을 인쇄하기 시작합니다.", "good");
      }
      await loadMuse();
    } catch (e) { status(`바꾸지 못했습니다: ${e.message}`, "bad"); }
    finally { btn.disabled = false; }
  };
  box.hidden = false;
}

// ---------- 3) send ----------
async function toPrintable(file) {
  const bytes = new Uint8Array(await file.arrayBuffer());
  const h = hex(bytes.subarray(0, 8));
  if (h.startsWith("255044462d") || h === "89504e470d0a1a0a" || h.startsWith("ffd8ff")) return bytes;  // PDF/PNG/JPEG
  if (file.type.startsWith("image/")) {  // e.g. HEIC: convert to JPEG on the phone
    const bmp = await createImageBitmap(file);
    const c = new OffscreenCanvas(bmp.width, bmp.height);
    c.getContext("2d").drawImage(bmp, 0, 0);
    return new Uint8Array(await (await c.convertToBlob({ type: "image/jpeg", quality: 0.92 })).arrayBuffer());
  }
  throw new Error("PDF, PNG, JPEG(사진)만 인쇄할 수 있습니다.");
}

async function send() {
  const file = $("file").files[0];
  if (!file) return;
  $("send").disabled = true;
  try {
    status("암호화 중…");
    const plain = await toPrintable(file);
    if (plain.length > MAX_BYTES) throw new Error("20MB 이하만 보낼 수 있습니다.");
    const e = new Encrypter(); e.addRecipient(st.recipient);
    const doc = await e.encrypt(plain);
    const job = `${Date.now().toString(36)}-${hex(crypto.getRandomValues(new Uint8Array(4)))}`;
    const meta = enc.encode(JSON.stringify({ v: 1, job, created: Date.now(), sha256: hex(await sha256(doc)), size: doc.length }));

    const assert = await signMeta(meta);

    status("보내는 중…");
    // assert.json goes last: the Mac skips a job until all three files are present
    await putFile(`queue/${job}/doc.age`, doc, `print ${job}`);
    await putFile(`queue/${job}/meta.json`, meta, `print ${job}`);
    await putFile(`queue/${job}/assert.json`, assert, `print ${job}`);
    status("보냈습니다. 맥북이 1분 안에 인쇄합니다.", "good");
    $("file").value = ""; $("fileName").textContent = "PDF 나 사진을 고르세요";
  } catch (err) {
    status(`보내지 못했습니다: ${err.message}`, "bad");
  } finally { $("send").disabled = !$("file").files[0]; }
}

// ---------- screens ----------
function render() {
  const step = !st.repo ? "setup" : !st.token || !st.recipient ? "token" : st.secret && !st.credId ? "device" : "send";
  for (const s of ["setup", "token", "device", "send"]) $(`s-${s}`).hidden = s !== step;
  if (step === "send") loadMuse(); else $("s-pending").hidden = true;
  $("reset").hidden = !st.repo;
  if (step === "token") {
    const [owner, name] = st.repo.split("/");
    $("repoName").textContent = st.repo;
    const q = new URLSearchParams({ name: `remote-print ${name}`.slice(0, 40), description: `remote-print phone upload (${st.repo})`,
                                    target_name: owner, expires_in: "none", contents: "write" });
    $("tokenLink").href = `https://github.com/settings/personal-access-tokens/new?${q}`;
  }
}

$("saveToken").onclick = saveToken;
$("register").onclick = register;
$("send").onclick = send;
$("file").onchange = () => { const f = $("file").files[0]; $("fileName").textContent = f ? f.name : "PDF 나 사진을 고르세요"; $("send").disabled = !f; };
$("reset").onclick = () => { if (confirm("이 휴대폰의 remote-print 설정을 지울까요?")) { localStorage.removeItem(KEY); st = {}; status(""); render(); } };

async function init() {
  readSetupFromHash();
  if (!window.PublicKeyCredential) status("이 브라우저는 패스키를 지원하지 않습니다. iOS Safari 16 이상 또는 최신 Chrome 을 써 주세요.", "bad");
  if (st.token && !st.recipient) await loadRecipient().catch(() => {});
  // A setup link that was already used (its devices/<pair>.json exists): this phone is registered, skip pairing.
  if (st.token && st.pair) {
    const used = await gh(`contents/devices/${st.pair}.json`).then((f) => JSON.parse(fileText(f)), () => null);
    if (used) {
      // This link registered this phone already: use the passkey it registered (not a later, unregistered one).
      if (!st.credId && /^[A-Za-z0-9_-]+$/.test(used.credId || "")) st.credId = used.credId;
      delete st.pair; delete st.secret; save(st);
    }
  }
  render();
}
init();
