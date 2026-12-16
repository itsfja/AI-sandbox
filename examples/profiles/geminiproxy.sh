# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: Gemini CLI on any 3rd-party OpenAI-compatible API
# (agent "geminiproxy", CT 1065).
#
# Gemini CLI speaks only Google's Generative Language API
# (/v1beta/models/<model>:generateContent and :streamGenerateContent). This
# profile pairs the official @google/gemini-cli with a small, zero-dependency
# Node.js translation proxy running on 127.0.0.1 inside the sandbox:
#
#   gemini CLI -> http://127.0.0.1:4141 (Gemini API)
#              -> upstream /chat/completions (OpenAI-compatible API)
#
# By default it points at DeepSeek (https://api.deepseek.com/v1,
# deepseek-v4-pro for main/pro turns, deepseek-flash for Gemini CLI's
# internal flash/lite helper calls) using the same DEEPSEEK_API_KEY as the
# other DeepSeek profiles. Point it at any other OpenAI-compatible provider
# (OpenRouter, OpenAI, Chutes, Groq, vLLM, Ollama, llama-server) via
# /root/.ai-sandbox/geminiproxy/config.env:
#
#   GEMINI_OPENAI_BASE_URL=https://openrouter.ai/api/v1
#   GEMINI_MODEL=anthropic/claude-sonnet-4
#   GEMINI_SMALL_MODEL=google/gemini-2.5-flash
#
# Or a local LAN llama-server / Ollama (an empty secrets.env is allowed when
# the upstream needs no key; add EGRESS_ALLOW for the LAN address and port):
#
#   GEMINI_OPENAI_BASE_URL=http://192.168.3.50:8080/v1
#   GEMINI_MODEL=qwen3-coder
#   EGRESS_ALLOW=192.168.3.50:8080
#
# Install on the Proxmox host:
#   install -D -o root -g root -m 644 examples/profiles/geminiproxy.sh /root/.ai-sandbox/profiles/geminiproxy.sh
# then (DeepSeek default; for another provider use OPENAI_API_KEY=<key>):
#   install -d -m 700 /root/.ai-sandbox/geminiproxy
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/geminiproxy/secrets.env
#   chmod 600 /root/.ai-sandbox/geminiproxy/secrets.env
#   /root/ai-sandbox.sh up geminiproxy
#
# The upstream API key lives only in /etc/ai-sandbox-gemini-proxy/upstream.env
# (mode 600, loaded by the systemd proxy service). Gemini CLI receives only a
# per-spawn random localhost proxy token in /root/.gemini/.env, so shell
# commands the agent runs do not inherit the upstream provider key.
#
# Reuses profile_gemini_install, profile_gemini_verify and profile_gemini_policy
# from ai-sandbox.sh: a golden bake installs Node 22 + @google/gemini-cli once,
# and /etc/gemini-cli/settings.json enforces the same default-deny policy.
#
# Limitations of 3rd-party backends behind Gemini CLI:
#   - Google-only server tools (googleSearch / urlContext) are stripped so the
#     upstream does not reject requests; shell/file tools and fallback fetch work.
#   - :countTokens returns a local character-based token estimate.
#   - The proxy handles 16 requests, and 40 MB of their bodies, at a time.
#     Beyond that it answers 503, which Gemini CLI retries.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_geminiproxy_meta() {
  PROFILE_CTID=1065
  PROFILE_LABEL="Gemini CLI (3rd-party proxy)"
  PROFILE_VSCODE_EXT="google.gemini-cli-vscode-ide-companion"
  PROFILE_SECRET_VAR="DEEPSEEK_API_KEY"
}

# Reuse the built-in gemini profile's installer verbatim so `bake` installs
# Node 22 and @google/gemini-cli once when both agents are baked.
profile_geminiproxy_install() { profile_gemini_install; }

profile_geminiproxy_verify()  { profile_gemini_verify; }

profile_geminiproxy_policy()  { profile_gemini_policy; }

profile_geminiproxy_credential_paths() {
  echo /etc/ai-sandbox-gemini-proxy/upstream.env
  echo /root/.gemini/.env
}

profile_geminiproxy_credentials_hint() {
  echo "  for the DeepSeek default, create a key at platform.deepseek.com/api_keys, then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
  echo "  for another OpenAI-compatible provider, set GEMINI_OPENAI_BASE_URL and GEMINI_MODEL in"
  echo "  ${INSTANCE_DIR}/config.env and put OPENAI_API_KEY=<key> in $SECRETS_FILE"
  echo "  (for a keyless local LAN server, an empty $SECRETS_FILE is enough)"
}

# Warn when the sandbox firewall will drop traffic to GEMINI_OPENAI_BASE_URL's
# host and port (delegates to ai-sandbox.sh's shared 10#-safe helper).
profile_geminiproxy_egress_note() {   # $1 = host, $2 = port
  if declare -F profile_egress_note >/dev/null; then
    profile_egress_note "$1" "$2" GEMINI_OPENAI_BASE_URL geminiproxy 0
    return 0
  fi
  local h="$1" port="$2" o1 o2 o3 o4 a e bits n1 n2 n3 n4 b mask private=0
  [ "${FIREWALL:-on}" = on ] && [ "${EGRESS_POLICY:-lan-block}" != off ] || return 0
  if [[ ! "$h" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    if [ "$EGRESS_POLICY" = strict ]; then
      echo "note: EGRESS_POLICY=strict drops traffic to $h unless its address and port are listed in EGRESS_ALLOW" >&2
    fi
    return 0
  fi
  o1=$((10#${BASH_REMATCH[1]})); o2=$((10#${BASH_REMATCH[2]}))
  o3=$((10#${BASH_REMATCH[3]})); o4=$((10#${BASH_REMATCH[4]}))
  a=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
  if [ "$o1" -eq 10 ] || { [ "$o1" -eq 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ]; } \
     || { [ "$o1" -eq 192 ] && [ "$o2" -eq 168 ]; } || { [ "$o1" -eq 169 ] && [ "$o2" -eq 254 ]; } \
     || { [ "$o1" -eq 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ]; }; then
    private=1
  fi
  [ "$EGRESS_POLICY" = strict ] || [ "$private" -eq 1 ] || return 0
  while IFS= read -r e; do
    [[ "$e" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?(:([0-9]{1,5})(/(tcp|udp))?)?$ ]] || continue
    n1=$((10#${BASH_REMATCH[1]})); n2=$((10#${BASH_REMATCH[2]}))
    n3=$((10#${BASH_REMATCH[3]})); n4=$((10#${BASH_REMATCH[4]}))
    bits=$((10#${BASH_REMATCH[6]:-32}))
    if [ -n "${BASH_REMATCH[8]}" ]; then
      [ "$((10#${BASH_REMATCH[8]}))" -eq "$port" ] && [ "${BASH_REMATCH[10]:-tcp}" = tcp ] || continue
    fi
    b=$(( (n1 << 24) | (n2 << 16) | (n3 << 8) | n4 ))
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
    [ $(( a & mask )) -eq $(( b & mask )) ] && return 0
  done < <(csv_entries "${EGRESS_ALLOW:-}")
  echo "warning: EGRESS_POLICY=$EGRESS_POLICY drops traffic to $h port $port, so geminiproxy cannot reach GEMINI_OPENAI_BASE_URL." >&2
  echo "  to allow just that port, add EGRESS_ALLOW=$h:$port to ${STATE_DIR}/${AGENT}/config.env, then run: up $AGENT" >&2
}

# Zero-dependency Node.js (>=20) translation proxy:
#   Gemini /v1beta/models/<model>:(generateContent|streamGenerateContent|countTokens)
#   <-> OpenAI-compatible /chat/completions
profile_geminiproxy_proxy_source() {
  cat <<'PROXY_EOF'
#!/usr/bin/env node
// ai-sandbox: zero-dependency Gemini <-> OpenAI-compatible loopback proxy.
import http from 'node:http';
import crypto from 'node:crypto';

const HOST = process.env.PROXY_HOST || '127.0.0.1';
const PORT = Number(process.env.PROXY_PORT || '4141');
const PROXY_TOKEN = process.env.PROXY_TOKEN || '';
const UPSTREAM_BASE = (process.env.UPSTREAM_BASE_URL || '').replace(/\/+$/, '');
const UPSTREAM_KEY = process.env.UPSTREAM_API_KEY || '';
const DEFAULT_MODEL = process.env.UPSTREAM_MODEL || '';
const SMALL_MODEL = process.env.UPSTREAM_SMALL_MODEL || DEFAULT_MODEL;
const TIMEOUT_MS = Number(process.env.UPSTREAM_TIMEOUT_MS || '300000');
const STREAM_USAGE = (process.env.UPSTREAM_STREAM_USAGE || 'on') !== 'off';
const MAX_BODY_BYTES = 20 * 1024 * 1024;
const MAX_UPSTREAM_BYTES = 20 * 1024 * 1024;
// The service has 512 MB (MemoryMax), and a request takes several times its
// size while it is parsed and rewritten. So only so many are handled at once,
// and they hold only so much data between them; one that does not fit gets a
// 503, to be tried again.
const MAX_IN_FLIGHT = 16;
const MAX_HELD_BYTES = 40 * 1024 * 1024;
const MAX_ERROR_BYTES = 64 * 1024;
const MAX_ERROR_CHARS = 2000;
const MAX_SSE_LINE_BYTES = 4 * 1024 * 1024;
const MAX_TOOL_CALLS = 128;
const MAX_TOOL_ARGS_BYTES = 2 * 1024 * 1024;
const MAX_SCHEMA_DEPTH = 32;

if (!UPSTREAM_BASE || !DEFAULT_MODEL || !PROXY_TOKEN) {
  console.error('gemini-openai-proxy: UPSTREAM_BASE_URL, UPSTREAM_MODEL, and PROXY_TOKEN are required');
  process.exit(1);
}

const TOKEN_DIGEST = crypto.createHash('sha256').update(PROXY_TOKEN).digest();

// This server's own names. A request under any other one comes from a web page
// whose name was pointed at 127.0.0.1 (DNS rebinding), or from a mistake.
const OWN_HOSTS = new Set([HOST, '127.0.0.1', 'localhost', '[::1]'].map((h) => `${h}:${PORT}`));

function tokenValid(req, url) {
  let got = req.headers['x-goog-api-key'];
  if (Array.isArray(got)) got = got[0];
  if (!got) {
    const auth = req.headers['authorization'];
    if (typeof auth === 'string' && /^Bearer\s+/i.test(auth)) got = auth.replace(/^Bearer\s+/i, '');
  }
  if (!got) got = url.searchParams.get('key') || '';
  if (!got) return false;
  return crypto.timingSafeEqual(crypto.createHash('sha256').update(String(got)).digest(), TOKEN_DIGEST);
}

function httpError(statusCode, message) {
  const err = new Error(message);
  err.statusCode = statusCode;
  return err;
}

function geminiError(code, message) {
  const map = { 400: 'INVALID_ARGUMENT', 401: 'UNAUTHENTICATED', 403: 'PERMISSION_DENIED', 404: 'NOT_FOUND', 413: 'INVALID_ARGUMENT', 429: 'RESOURCE_EXHAUSTED', 503: 'UNAVAILABLE', 504: 'DEADLINE_EXCEEDED' };
  return { error: { code, message: String(message || 'Upstream error'), status: map[code] || 'INTERNAL' } };
}

// What the upstream said about an error, fit to pass on: one line, not too
// long, and without the upstream key, which some servers quote.
function upstreamMessage(text, fallback) {
  let msg = text;
  try {
    const parsed = JSON.parse(text);
    msg = parsed?.error?.message || (typeof parsed?.error === 'string' && parsed.error) || parsed?.message || text;
  } catch {}
  if (typeof msg !== 'string') msg = JSON.stringify(msg) || '';
  if (UPSTREAM_KEY.length >= 8) msg = msg.split(UPSTREAM_KEY).join('[key]');
  msg = msg.replace(/[\u0000-\u001f\u007f-\u009f]+/g, ' ').trim();
  if (msg.length > MAX_ERROR_CHARS) msg = `${msg.slice(0, MAX_ERROR_CHARS)}...`;
  return msg || fallback || 'Upstream error';
}

let inFlight = 0;
let heldBytes = 0;

// Run fn with one of the MAX_IN_FLIGHT slots; what it holds is given back
// when it is done, however it ends.
async function withSlot(req, fn) {
  if (inFlight >= MAX_IN_FLIGHT) {
    req.resume();   // take in the body, so the client gets to read the answer
    throw httpError(503, 'Proxy is busy (too many requests at once); try again');
  }
  const slot = { bytes: 0 };
  inFlight++;
  try {
    return await fn(slot);
  } finally {
    inFlight--;
    heldBytes -= slot.bytes;
  }
}

function hold(slot, bytes) {
  if (heldBytes + bytes > MAX_HELD_BYTES) {
    throw httpError(503, 'Proxy is busy (too much data at once); try again');
  }
  slot.bytes += bytes;
  heldBytes += bytes;
}

function sendJson(res, status, obj, extraHeaders = {}) {
  if (res.writableEnded || res.destroyed) return;
  const buf = Buffer.from(JSON.stringify(obj));
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'content-length': buf.length, ...extraHeaders });
  res.end(buf);
}

function readBody(req, slot) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      chunks.length = 0;
      reject(err);
    };
    req.on('data', (c) => {
      if (settled) return;   // keep reading, and drop it
      total += c.length;
      try {
        if (total > MAX_BODY_BYTES) throw httpError(413, 'Request body too large');
        hold(slot, c.length);
      } catch (err) {
        fail(err);
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => {
      if (!settled) { settled = true; resolve(Buffer.concat(chunks).toString('utf8')); }
    });
    req.on('error', fail);
    // a client that leaves halfway through its body never gets to 'end'
    req.on('close', () => fail(httpError(400, 'Client closed the connection')));
  });
}

async function readUpstreamText(upstream, slot, maxBytes, cut = false) {   // cut: stop at maxBytes instead of failing
  const reader = upstream.body?.getReader();
  if (!reader) return '';
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      if (total + value.byteLength > maxBytes) {
        if (!cut) throw httpError(502, 'Upstream response too large');
        chunks.push(Buffer.from(value.subarray(0, maxBytes - total)));
        break;
      }
      total += value.byteLength;
      hold(slot, value.byteLength);
      chunks.push(Buffer.from(value));
    }
  } finally {
    await reader.cancel().catch(() => {});
  }
  return Buffer.concat(chunks).toString('utf8');
}

// Route Google/Gemini built-in model names and internal utility aliases to the
// configured primary or small upstream model; pass explicit 3rd-party model IDs
// through unchanged so `gemini -m <model>` works directly.
function resolveModel(raw) {
  let decoded;
  try {
    decoded = decodeURIComponent(String(raw || ''));
  } catch {
    throw httpError(400, 'Malformed model path encoding');
  }
  const name = decoded.replace(/^models\//, '');
  if (!name) return DEFAULT_MODEL;
  if (/^(gemini-|gemma-|auto$|auto-|pro$|flash$|flash-lite$)/i.test(name)) {
    if (/(flash|lite)/i.test(name) && !/pro/i.test(name)) return SMALL_MODEL;
    return DEFAULT_MODEL;
  }
  return name;
}

// Normalize Gemini's OpenAPI-subset schema (e.g. uppercase TYPE enums, nullable)
// into standard JSON Schema accepted by OpenAI-compatible endpoints.
function normalizeSchema(schema, depth = 0) {
  if (depth > MAX_SCHEMA_DEPTH) throw httpError(400, 'Tool schema nesting depth exceeded');
  if (Array.isArray(schema)) return schema.map((item) => normalizeSchema(item, depth + 1));
  if (!schema || typeof schema !== 'object') return schema;
  const out = {};
  for (const [k, v] of Object.entries(schema)) {
    if (k === 'nullable' || k === 'propertyOrdering' || k === '__proto__' || k === 'constructor' || k === 'prototype') continue;
    if (k === 'type' && typeof v === 'string') {
      out.type = v.toLowerCase();
    } else if (k === 'properties' && v && typeof v === 'object' && !Array.isArray(v)) {
      const props = {};
      for (const [pk, pv] of Object.entries(v)) {
        if (pk === '__proto__' || pk === 'constructor' || pk === 'prototype') continue;
        props[pk] = normalizeSchema(pv, depth + 1);
      }
      out.properties = props;
    } else {
      out[k] = normalizeSchema(v, depth + 1);
    }
  }
  return out;
}

function extractText(parts) {
  if (!Array.isArray(parts)) return '';
  return parts.filter((p) => p && typeof p.text === 'string' && !p.thought).map((p) => p.text).join('\n');
}

function serializeToolResponse(resp) {
  if (resp == null) return '';
  if (typeof resp === 'string') return resp;
  try { return JSON.stringify(resp); } catch { return String(resp); }
}

function safeParseArgs(str) {
  if (str && typeof str === 'object') return Array.isArray(str) ? { value: str } : str;
  const s = String(str || '').trim();
  if (!s) return {};
  try {
    const parsed = JSON.parse(s);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : { value: parsed };
  } catch {
    return { _raw: s };
  }
}

function mapFinishReason(reason) {
  switch (reason) {
    case 'length': return 'MAX_TOKENS';
    case 'content_filter': return 'SAFETY';
    case 'stop':
    case 'tool_calls':
    case 'function_call':
    default: return 'STOP';
  }
}

function mapUsage(u) {
  if (!u || typeof u !== 'object') return undefined;
  const prompt = Number(u.prompt_tokens || 0);
  const comp = Number(u.completion_tokens || 0);
  const out = {
    promptTokenCount: prompt,
    candidatesTokenCount: comp,
    totalTokenCount: Number(u.total_tokens || (prompt + comp)),
  };
  const thoughts = u.completion_tokens_details?.reasoning_tokens;
  if (typeof thoughts === 'number' && thoughts > 0) out.thoughtsTokenCount = thoughts;
  return out;
}

function buildOpenAIRequest(body, model, stream) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    throw httpError(400, 'Request body must be a JSON object');
  }
  const messages = [];
  const sys = body.systemInstruction || body.system_instruction;
  let sysText = '';
  if (sys) {
    sysText = typeof sys === 'string' ? sys : extractText(sys.parts);
  }

  const rawCfg = body.generationConfig || body.generation_config;
  const cfg = rawCfg && typeof rawCfg === 'object' && !Array.isArray(rawCfg) ? rawCfg : {};
  const wantJson = cfg.responseMimeType === 'application/json' || cfg.response_mime_type === 'application/json';
  if (wantJson) {
    const schema = cfg.responseJsonSchema || cfg.responseSchema || cfg.response_schema;
    const hint = schema
      ? `Respond with valid JSON matching this JSON Schema: ${JSON.stringify(normalizeSchema(schema))}`
      : 'Respond with valid JSON.';
    sysText = sysText ? `${sysText}\n\n${hint}` : hint;
  }
  if (sysText) messages.push({ role: 'system', content: sysText });

  const pendingByName = new Map();
  let callSeq = 0;

  for (const turn of Array.isArray(body.contents) ? body.contents : []) {
    const role = turn?.role === 'model' ? 'assistant' : 'user';
    const parts = Array.isArray(turn?.parts) ? turn.parts : [];

    if (role === 'assistant') {
      const texts = [];
      const thoughts = [];
      const toolCalls = [];
      for (const p of parts) {
        if (!p || typeof p !== 'object') continue;
        if (typeof p.text === 'string') {
          if (p.thought) thoughts.push(p.text);
          else texts.push(p.text);
        } else if (p.functionCall) {
          const fc = p.functionCall;
          const id = fc.id || `call_${++callSeq}`;
          const name = String(fc.name || '');
          toolCalls.push({
            id,
            type: 'function',
            function: { name, arguments: JSON.stringify(fc.args ?? {}) },
          });
          if (!pendingByName.has(name)) pendingByName.set(name, []);
          pendingByName.get(name).push(id);
        }
      }
      if (!texts.length && !thoughts.length && !toolCalls.length) continue;
      const msg = {
        role: 'assistant',
        content: texts.length ? texts.join('') : (toolCalls.length ? null : ''),
      };
      if (thoughts.length) msg.reasoning_content = thoughts.join('');
      if (toolCalls.length) msg.tool_calls = toolCalls;
      messages.push(msg);
      continue;
    }

    const toolMsgs = [];
    const contentParts = [];
    let hasImage = false;
    for (const p of parts) {
      if (!p || typeof p !== 'object') continue;
      if (p.functionResponse) {
        const fr = p.functionResponse;
        const name = String(fr.name || '');
        let id = fr.id;
        const q = pendingByName.get(name);
        if (!id && q && q.length) id = q.shift();
        if (!id) id = `call_${++callSeq}`;
        toolMsgs.push({
          role: 'tool',
          tool_call_id: id,
          content: serializeToolResponse(fr.response),
        });
      } else if (typeof p.text === 'string') {
        contentParts.push({ type: 'text', text: p.text });
      } else if (p.inlineData || p.inline_data) {
        const d = p.inlineData || p.inline_data;
        const mime = String(d?.mimeType || d?.mime_type || 'application/octet-stream');
        if (mime.startsWith('image/') && typeof d?.data === 'string' && d.data) {
          hasImage = true;
          contentParts.push({ type: 'image_url', image_url: { url: `data:${mime};base64,${d.data}` } });
        } else {
          contentParts.push({ type: 'text', text: `[Attachment omitted: ${mime}]` });
        }
      }
    }
    for (const tm of toolMsgs) messages.push(tm);
    if (contentParts.length) {
      if (hasImage) {
        messages.push({ role: 'user', content: contentParts });
      } else {
        messages.push({ role: 'user', content: contentParts.map((c) => c.text).join('\n') });
      }
    }
  }

  const req = { model, messages, stream };
  if (stream && STREAM_USAGE) req.stream_options = { include_usage: true };

  if (typeof cfg.temperature === 'number') req.temperature = cfg.temperature;
  if (typeof cfg.topP === 'number') req.top_p = cfg.topP;
  if (typeof cfg.maxOutputTokens === 'number' && cfg.maxOutputTokens > 0) req.max_tokens = cfg.maxOutputTokens;
  if (Array.isArray(cfg.stopSequences) && cfg.stopSequences.length) req.stop = cfg.stopSequences;
  if (wantJson) req.response_format = { type: 'json_object' };

  const tools = [];
  for (const t of Array.isArray(body.tools) ? body.tools : []) {
    const decls = t?.functionDeclarations || t?.function_declarations;
    if (!Array.isArray(decls)) continue;
    for (const fn of decls) {
      if (!fn?.name) continue;
      const rawParams = fn.parametersJsonSchema || fn.parameters;
      const normalized = rawParams ? normalizeSchema(rawParams) : null;
      const params = normalized && typeof normalized === 'object' && !Array.isArray(normalized)
        ? normalized
        : { type: 'object', properties: {} };
      if (!params.type) params.type = 'object';
      if (params.type === 'object' && !params.properties) params.properties = {};
      tools.push({
        type: 'function',
        function: {
          name: fn.name,
          description: fn.description || '',
          parameters: params,
        },
      });
    }
  }
  if (tools.length) {
    req.tools = tools;
    const fcc = body.toolConfig?.functionCallingConfig || body.tool_config?.function_calling_config;
    if (fcc?.mode) {
      const m = String(fcc.mode).toUpperCase();
      if (m === 'NONE') req.tool_choice = 'none';
      else if (m === 'AUTO') req.tool_choice = 'auto';
      else if (m === 'ANY') {
        const allow = fcc.allowedFunctionNames || fcc.allowed_function_names;
        req.tool_choice = Array.isArray(allow) && allow.length === 1
          ? { type: 'function', function: { name: allow[0] } }
          : 'required';
      }
    }
  }

  return req;
}

function openAIResponseToGemini(data, modelVersion) {
  const choice = data?.choices?.[0] || {};
  const msg = choice.message || {};
  const parts = [];
  const reasoning = msg.reasoning_content ?? msg.reasoning;
  if (typeof reasoning === 'string' && reasoning.length) parts.push({ text: reasoning, thought: true });
  if (typeof msg.content === 'string' && msg.content.length) parts.push({ text: msg.content });
  if (Array.isArray(msg.tool_calls)) {
    for (const tc of msg.tool_calls) {
      if (!tc?.function?.name) continue;
      parts.push({
        functionCall: {
          id: tc.id || undefined,
          name: String(tc.function.name),
          args: safeParseArgs(tc.function.arguments),
        },
      });
    }
  }
  const out = {
    candidates: [{
      content: { role: 'model', parts },
      finishReason: mapFinishReason(choice.finish_reason),
      index: 0,
    }],
    modelVersion: data?.model || modelVersion,
  };
  const usage = mapUsage(data?.usage);
  if (usage) out.usageMetadata = usage;
  return out;
}

async function handleGenerate(req, res, slot, url, rawModel, stream) {
  let body;
  try {
    body = JSON.parse(await readBody(req, slot) || '{}');
  } catch (err) {
    throw err.statusCode ? err : httpError(400, err.message);
  }

  const upstreamModel = resolveModel(rawModel);
  const payload = buildOpenAIRequest(body, upstreamModel, stream);
  const headers = { 'content-type': 'application/json' };
  if (UPSTREAM_KEY) headers['authorization'] = `Bearer ${UPSTREAM_KEY}`;

  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(new Error('Upstream request timed out')), TIMEOUT_MS);
  res.on('close', () => { if (!res.writableEnded) ac.abort(); });

  let upstream;
  try {
    upstream = await fetch(`${UPSTREAM_BASE}/chat/completions`, {
      method: 'POST',
      headers,
      body: JSON.stringify(payload),
      redirect: 'error',
      signal: ac.signal,
    });
  } catch (err) {
    clearTimeout(timer);
    const code = ac.signal.aborted ? 504 : 502;
    return sendJson(res, code, geminiError(code, `Upstream fetch failed: ${err?.message || err}`));
  }

  if (!upstream.ok) {
    let errText = '';
    try { errText = await readUpstreamText(upstream, slot, MAX_ERROR_BYTES, true); } catch {}
    clearTimeout(timer);
    // only an error status is passed on: a 304, say, cannot carry the message
    const code = upstream.status >= 400 && upstream.status <= 599 ? upstream.status : 502;
    const fallback = `Upstream answered HTTP ${upstream.status}`;
    return sendJson(res, code, geminiError(code, upstreamMessage(errText, fallback)));
  }

  if (!stream) {
    try {
      const rawText = await readUpstreamText(upstream, slot, MAX_UPSTREAM_BYTES);
      const data = JSON.parse(rawText);
      clearTimeout(timer);
      return sendJson(res, 200, openAIResponseToGemini(data, upstreamModel));
    } catch (err) {
      clearTimeout(timer);
      if (err?.statusCode) throw err;
      return sendJson(res, 502, geminiError(502, `Invalid upstream JSON: ${err?.message || err}`));
    }
  }

  const sse = (url.searchParams.get('alt') || '').toLowerCase() === 'sse';
  const emit = (chunkObj) => {
    if (res.writableEnded || res.destroyed) return;
    if (sse) {
      res.write(`data: ${JSON.stringify(chunkObj)}\r\n\r\n`);
    } else {
      res.write(`${emitCount ? ',' : ''}${JSON.stringify(chunkObj)}`);
      emitCount++;
    }
  };
  let emitCount = 0;
  // Resolves once the client has taken in what was written, or is gone: a
  // slow client slows the upstream down, instead of filling this process.
  const clientReady = () => new Promise((resolve) => {
    if (!res.writableNeedDrain || ac.signal.aborted) return resolve();
    const done = () => {
      res.off('drain', done);
      res.off('close', done);
      ac.signal.removeEventListener('abort', done);
      resolve();
    };
    res.on('drain', done);
    res.on('close', done);
    ac.signal.addEventListener('abort', done);
  });

  if (res.writableEnded || res.destroyed) {
    clearTimeout(timer);
    await upstream.body?.cancel().catch(() => {});
    return;
  }

  res.writeHead(200, sse
    ? { 'content-type': 'text/event-stream; charset=utf-8', 'cache-control': 'no-cache', 'connection': 'keep-alive' }
    : { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-cache' });
  if (!sse) res.write('[');

  const toolAcc = new Map();
  let modelVersion = upstreamModel;
  let finished = false;
  let pendingFinish = null;
  let lastUsage = null;

  const flushFinish = (reason, usage) => {
    const parts = [];
    const sorted = [...toolAcc.entries()].sort((a, b) => a[0] - b[0]);
    for (const [, tc] of sorted) {
      if (!tc.name) continue;
      parts.push({
        functionCall: {
          id: tc.id || undefined,
          name: tc.name,
          args: safeParseArgs(tc.args),
        },
      });
    }
    toolAcc.clear();
    const out = {
      candidates: [{
        content: { role: 'model', parts },
        finishReason: mapFinishReason(reason),
        index: 0,
      }],
      modelVersion,
    };
    const u = mapUsage(usage);
    if (u) out.usageMetadata = u;
    emit(out);
    finished = true;
    pendingFinish = null;
  };

  const processLine = (line) => {
    const trimmed = line.trim();
    if (!trimmed || !trimmed.startsWith('data:')) return;
    const dataStr = trimmed.slice(5).trim();
    if (!dataStr || dataStr === '[DONE]') {
      if (!finished) flushFinish(pendingFinish || 'stop', lastUsage);
      return;
    }
    let evt;
    try { evt = JSON.parse(dataStr); } catch { return; }
    if (!evt || typeof evt !== 'object') return;   // "data: null" is valid JSON
    if (evt.model) modelVersion = evt.model;
    if (evt.usage) lastUsage = evt.usage;

    const choice = evt.choices?.[0];
    if (!choice) {
      if (evt.usage && finished) {
        emit({ candidates: [], usageMetadata: mapUsage(evt.usage), modelVersion });
      }
      return;
    }
    const delta = choice.delta || {};
    const reasoning = delta.reasoning_content ?? delta.reasoning;
    if (typeof reasoning === 'string' && reasoning.length) {
      emit({ candidates: [{ content: { role: 'model', parts: [{ text: reasoning, thought: true }] }, index: 0 }], modelVersion });
    }
    if (typeof delta.content === 'string' && delta.content.length) {
      emit({ candidates: [{ content: { role: 'model', parts: [{ text: delta.content }] }, index: 0 }], modelVersion });
    }
    if (Array.isArray(delta.tool_calls)) {
      for (const tc of delta.tool_calls) {
        if (!tc || typeof tc !== 'object') continue;
        const idx = Number.isInteger(tc.index) ? tc.index : 0;
        let entry = toolAcc.get(idx);
        if (!entry) {
          if (toolAcc.size >= MAX_TOOL_CALLS) throw new Error('Too many tool calls in upstream stream');
          entry = { id: '', name: '', args: '' };
          toolAcc.set(idx, entry);
        }
        if (tc.id) entry.id = String(tc.id);
        if (tc.function?.name) {
          entry.name += String(tc.function.name);
          if (entry.name.length > 1024) throw new Error('Tool name too large in upstream stream');
        }
        if (typeof tc.function?.arguments === 'string') {
          hold(slot, tc.function.arguments.length);
          entry.args += tc.function.arguments;
          if (entry.args.length > MAX_TOOL_ARGS_BYTES) throw new Error('Tool arguments too large in upstream stream');
        }
      }
    }
    if (choice.finish_reason) {
      pendingFinish = choice.finish_reason;
      flushFinish(choice.finish_reason, evt.usage || lastUsage);
    }
  };

  const reader = upstream.body?.getReader();
  const decoder = new TextDecoder();
  let buf = '';

  try {
    while (reader) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      if (buf.length > MAX_SSE_LINE_BYTES) throw new Error('Upstream SSE line too large');
      const lines = buf.split(/\r?\n/);
      buf = lines.pop() || '';
      for (const line of lines) {
        processLine(line);
        await clientReady();
      }
    }
    buf += decoder.decode();
    if (buf.trim()) processLine(buf);
    if (!finished) flushFinish(pendingFinish || 'stop', lastUsage);
  } catch (err) {
    if (!finished) {
      emit(geminiError(502, `Upstream stream error: ${err?.message || err}`));
    }
  } finally {
    clearTimeout(timer);
    if (reader) await reader.cancel().catch(() => {});
    if (!res.writableEnded && !res.destroyed) {
      if (!sse) res.write(']');
      res.end();
    }
  }
}

async function handleCountTokens(req, res, slot) {
  const raw = await readBody(req, slot);
  const est = Math.max(1, Math.ceil(raw.length / 4));
  return sendJson(res, 200, { totalTokens: est });
}

const server = http.createServer(async (req, res) => {
  try {
    if (!OWN_HOSTS.has(String(req.headers.host || '').toLowerCase())) {
      return sendJson(res, 403, geminiError(403, 'Unexpected Host header'));
    }
    // a path, and not "//name/path", which would be read as another host's URL
    if (!/^\/(?![/\\])/.test(req.url || '')) {
      return sendJson(res, 400, geminiError(400, 'Malformed request URL'));
    }
    let url;
    try {
      url = new URL(req.url, `http://${HOST}:${PORT}`);
    } catch {
      return sendJson(res, 400, geminiError(400, 'Malformed request URL'));
    }
    if (req.method === 'GET' && url.pathname === '/healthz') {
      return sendJson(res, 200, { ok: true, model: DEFAULT_MODEL, smallModel: SMALL_MODEL });
    }
    if (!tokenValid(req, url)) {
      return sendJson(res, 401, geminiError(401, 'Invalid or missing proxy API key'));
    }

    const m = url.pathname.match(/^\/v1(?:beta)?\/models\/(.+?):(generateContent|streamGenerateContent|countTokens)$/);
    if (req.method === 'POST' && m) {
      const [, modelPath, action] = m;
      return await withSlot(req, (slot) => (action === 'countTokens'
        ? handleCountTokens(req, res, slot)
        : handleGenerate(req, res, slot, url, modelPath, action === 'streamGenerateContent')));
    }

    if (req.method === 'GET' && /^\/v1(?:beta)?\/models\/?$/.test(url.pathname)) {
      const names = [...new Set([DEFAULT_MODEL, SMALL_MODEL])];
      return sendJson(res, 200, {
        models: names.map((n) => ({
          name: `models/${n}`,
          displayName: n,
          supportedGenerationMethods: ['generateContent', 'streamGenerateContent', 'countTokens'],
        })),
      });
    }

    const single = url.pathname.match(/^\/v1(?:beta)?\/models\/(.+)$/);
    if (req.method === 'GET' && single) {
      const n = resolveModel(single[1]);
      return sendJson(res, 200, {
        name: `models/${n}`,
        displayName: n,
        supportedGenerationMethods: ['generateContent', 'streamGenerateContent', 'countTokens'],
      });
    }

    return sendJson(res, 404, geminiError(404, `Unsupported route: ${req.method} ${url.pathname}`));
  } catch (err) {
    const code = err?.statusCode || 500;
    if (!res.headersSent && !res.writableEnded && !res.destroyed) {
      const headers = { 413: { connection: 'close' }, 503: { 'retry-after': '1' } }[code];
      sendJson(res, code, geminiError(code, err?.message || 'Internal proxy error'), headers);
    } else if (!res.writableEnded && !res.destroyed) {
      res.end();
    }
  }
});

server.headersTimeout = 30000;
server.requestTimeout = 60000;   // for a whole request to arrive, over loopback
server.keepAliveTimeout = 60000;
server.maxConnections = 64;

server.listen(PORT, HOST, () => {
  console.log(`gemini-openai-proxy listening on http://${HOST}:${PORT} -> ${UPSTREAM_BASE} (model=${DEFAULT_MODEL}, small=${SMALL_MODEL})`);
});
PROXY_EOF
}

# secrets.env holds DEEPSEEK_API_KEY=<key> for the default DeepSeek endpoint, or
# OPENAI_API_KEY=<key> when GEMINI_OPENAI_BASE_URL points at a custom provider
# (parsed, never executed). For a keyless local LAN server (custom
# GEMINI_OPENAI_BASE_URL pointing off DeepSeek), an empty secrets.env is accepted.
#
# Upstream credentials go only into /etc/ai-sandbox-gemini-proxy/upstream.env
# (mode 600, loaded by the systemd service). Gemini CLI gets only a per-spawn
# random token for http://127.0.0.1:<port> in /root/.gemini/.env.
profile_geminiproxy_credentials() {
  local base host port_url is_deepseek=0 key model small proxy_port timeout_ms stream_usage token
  base="${GEMINI_OPENAI_BASE_URL:-https://api.deepseek.com/v1}"
  base="${base%/}"
  # plain http(s)://host[:port][/path], so it can never break out of env/JSON
  [[ "$base" =~ ^https?://([A-Za-z0-9.-]+)(:([0-9]{1,5}))?(/[A-Za-z0-9._~/-]*)?$ ]] \
    || die "invalid GEMINI_OPENAI_BASE_URL '$base' (expected https://<host>/v1 or http://<ip>:<port>/v1)"
  host="${BASH_REMATCH[1]}"
  port_url="${BASH_REMATCH[3]}"
  if [ -n "$port_url" ]; then
    [[ "$port_url" =~ ^[1-9][0-9]*$ ]] && [ "$port_url" -le 65535 ] \
      || die "invalid port '$port_url' in GEMINI_OPENAI_BASE_URL"
  else
    [[ "$base" == https:* ]] && port_url=443 || port_url=80
  fi
  if declare -F is_loopback_host >/dev/null; then
    if is_loopback_host "$host"; then
      die "GEMINI_OPENAI_BASE_URL points at the sandbox itself ($host); use the address of the host serving the model"
    fi
  else
    case "${host,,}" in
      localhost|localhost.|*.localhost|*.localhost.|127.*|0.0.0.0)
        die "GEMINI_OPENAI_BASE_URL points at the sandbox itself ($host); use the address of the host serving the model" ;;
    esac
  fi
  [[ "$base" =~ ^https://api\.deepseek\.com(/|$) ]] && is_deepseek=1

  # Select key strictly by target provider so keys are never leaked across providers
  if [ "$is_deepseek" -eq 1 ]; then
    key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
    [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  else
    key="$(secrets_get OPENAI_API_KEY "$SECRETS_FILE")"
  fi
  [ -z "$key" ] || [[ "$key" =~ ^[A-Za-z0-9_.+/=-]+$ ]] \
    || die "API key in $SECRETS_FILE has characters a key never contains"
  if [ -n "$key" ] && [[ "$base" == http://* ]]; then
    echo "warning: sending OPENAI_API_KEY over plaintext HTTP ($base); use https:// for remote endpoints" >&2
  fi

  if [ "$is_deepseek" -eq 1 ]; then
    model="${GEMINI_MODEL:-deepseek-v4-pro}"
    small="${GEMINI_SMALL_MODEL:-deepseek-flash}"
  else
    model="${GEMINI_MODEL:-}"
    [ -n "$model" ] || die "GEMINI_MODEL must be set in ${INSTANCE_DIR}/config.env when using a custom GEMINI_OPENAI_BASE_URL"
    small="${GEMINI_SMALL_MODEL:-$model}"
  fi
  [[ "$model" =~ ^[A-Za-z0-9_.:/@-]{1,160}$ ]] \
    || die "invalid GEMINI_MODEL '$model'"
  [[ "$small" =~ ^[A-Za-z0-9_.:/@-]{1,160}$ ]] \
    || die "invalid GEMINI_SMALL_MODEL '$small'"

  proxy_port="${GEMINI_PROXY_PORT:-4141}"
  [[ "$proxy_port" =~ ^[1-9][0-9]{3,4}$ ]] && [ "$proxy_port" -ge 1024 ] && [ "$proxy_port" -le 65535 ] \
    || die "invalid GEMINI_PROXY_PORT '$proxy_port' (expected 1024..65535)"

  timeout_ms="${GEMINI_PROXY_TIMEOUT_MS:-300000}"
  [[ "$timeout_ms" =~ ^[1-9][0-9]{3,6}$ ]] && [ "$timeout_ms" -le 1800000 ] \
    || die "invalid GEMINI_PROXY_TIMEOUT_MS '$timeout_ms' (expected 1000..1800000)"

  stream_usage="${GEMINI_PROXY_STREAM_USAGE:-on}"
  case "$stream_usage" in
    on|off) ;;
    *) die "invalid GEMINI_PROXY_STREAM_USAGE '$stream_usage' (expected on or off)" ;;
  esac

  profile_geminiproxy_egress_note "$host" "$port_url"

  token="ai-sandbox-$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
  [[ "$token" =~ ^ai-sandbox-[0-9a-f]{48}$ ]] || die "failed to generate proxy token"

  profile_geminiproxy_proxy_source \
    | ct_push_stdin /usr/local/lib/ai-sandbox/gemini-openai-proxy.mjs 755 || return 1

  {
    printf 'PROXY_HOST=127.0.0.1\n'
    printf 'PROXY_PORT=%s\n' "$proxy_port"
    printf 'PROXY_TOKEN=%s\n' "$token"
    printf 'UPSTREAM_BASE_URL=%s\n' "$base"
    printf 'UPSTREAM_API_KEY=%s\n' "$key"
    printf 'UPSTREAM_MODEL=%s\n' "$model"
    printf 'UPSTREAM_SMALL_MODEL=%s\n' "$small"
    printf 'UPSTREAM_TIMEOUT_MS=%s\n' "$timeout_ms"
    printf 'UPSTREAM_STREAM_USAGE=%s\n' "$stream_usage"
  } | ct_push_stdin /etc/ai-sandbox-gemini-proxy/upstream.env 600 || return 1

  ct_push_stdin /etc/systemd/system/ai-sandbox-gemini-proxy.service 644 <<'EOF' || return 1
[Unit]
Description=AI-sandbox Gemini CLI to OpenAI-compatible loopback proxy
After=network.target

[Service]
Type=simple
User=_geminiproxy
Group=_geminiproxy
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=/etc/ai-sandbox-gemini-proxy/upstream.env
ExecStart=/usr/bin/env node /usr/local/lib/ai-sandbox/gemini-openai-proxy.mjs
Restart=on-failure
RestartSec=1
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
MemoryMax=512M
TasksMax=64

[Install]
WantedBy=multi-user.target
EOF

  {
    printf 'GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:%s\n' "$proxy_port"
    printf 'GEMINI_API_KEY=%s\n' "$token"
  } | ct_push_stdin /root/.gemini/.env 600 || return 1

  {
    printf '{\n'
    printf '  "security": { "auth": { "selectedType": "gemini-api-key" } },\n'
    printf '  "model": { "name": "%s" },\n' "$model"
    printf '  "privacy": { "usageStatisticsEnabled": false }\n'
    printf '}\n'
  } | ct_push_stdin /root/.gemini/settings.json 600 || return 1

  ct_run bash -c '
    set -euo pipefail
    port="$1"
    id -u _geminiproxy >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin _geminiproxy
    chmod 755 /usr/local/lib/ai-sandbox
    chown -R root:root /etc/ai-sandbox-gemini-proxy
    chmod 700 /etc/ai-sandbox-gemini-proxy
    chmod 600 /etc/ai-sandbox-gemini-proxy/upstream.env
    touch /etc/environment
    grep -v "^GOOGLE_GEMINI_BASE_URL=" /etc/environment > /etc/environment.tmp || [ $? -eq 1 ]
    printf "GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:%s\n" "$port" >> /etc/environment.tmp
    chmod 644 /etc/environment.tmp
    mv /etc/environment.tmp /etc/environment
    systemctl daemon-reload
    systemctl enable ai-sandbox-gemini-proxy.service
    systemctl restart ai-sandbox-gemini-proxy.service
    for _ in $(seq 1 40); do
      curl -fsS "http://127.0.0.1:${port}/healthz" >/dev/null 2>&1 && exit 0
      sleep 0.2
    done
    echo "error: ai-sandbox-gemini-proxy did not answer /healthz within 8s" >&2
    journalctl -u ai-sandbox-gemini-proxy.service -n 20 --no-pager >&2 || true
    exit 1
  ' bash "$proxy_port" || return 1

  echo "credentials injected (host: $SECRETS_FILE -> CT: /etc/ai-sandbox-gemini-proxy/upstream.env; $model / $small via $base through 127.0.0.1:$proxy_port)"
  if [ "$is_deepseek" -eq 1 ] && [ -n "$key" ] && declare -F deepseek_key_check >/dev/null; then
    deepseek_key_check "$key"
  fi
}
