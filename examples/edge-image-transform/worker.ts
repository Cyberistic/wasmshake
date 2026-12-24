// Drop-In Cloudflare Workers `next-image-transformation` Service
// Powered by WasmShake v0.10.0 — 100% Static SIMD128 Codecs (zero cold splits!):
//   `fast_codecs.wasm` (PNG + WebP dec/enc/YUV420 transcode) + `jpeg_fast.wasm` (Odin SIMD128 JPEG/Lanczos3/EXIF)
//   + `mozjpeg_dec.wasm` (progressive/CMYK JPEG fallback) + `libheif.wasm` (SIMD128 HEIC) + `avif_enc.wasm` (SIMD128 libaom AVIF)
//
// URL Contract:
//   GET  /healthz
//   GET  /image/<remote_url>?width=400&height=400&fit=cover|contain|scale-down&quality=80&format=avif|webp|png|jpeg|json&thumbhash=1&meta=1[&sig=<hmac-sha256-hex>]
//   POST /transform?width=400&height=400&fit=cover|contain|scale-down&quality=80&format=avif|webp|png|jpeg|json&thumbhash=1&meta=1[&sig=<hmac-sha256-hex>]
//        (raw image bytes in request body; respects MAX_INPUT_BYTES=15 MiB, MAX_PIXELS=20 MP, SIGNING_SECRET)
//
// Production Hardening (v0.10.0):
//   - Input formats:  PNG, 12 MP JPEG (MozJPEG), WebP, tiled Apple `.heic`
//   - Output formats: AVIF (shaken libaom), WebP, PNG, JPEG + `Accept: image/avif, image/webp` negotiation
//   - EXIF Orientation auto-rotate (all 8 orientations 1..8, little-endian II & big-endian MM)
//   - `height` + `fit=contain|cover|scale-down` exact center-cropping
//   - Redirect-hop SSRF re-validation (`fetchWithSafeRedirects`, `redirect: 'manual'`, max 5 hops, 403/502)
//   - Optional HMAC-SHA256 Signed URL verification (`env.SIGNING_SECRET`, Web Crypto `crypto.subtle`, constant-time)
//   - DoS/OOM guards: `MAX_INPUT_BYTES` (15 MiB) & `MAX_PIXELS` (20 MP) -> `413 Payload Too Large`
//   - Cloudflare `caches.default`, ZERO runtime `WebAssembly.compile`, ZERO `WebAssembly.Module()`, ZERO Node polyfills

import {
  decodeAndTransformImage,
  detectInputFormat,
  PayloadTooLargeError,
  resolveAutoOutputFormat,
  type FitMode,
  type InputFormat,
  type OutputFormat,
} from './codecs';
import { bytesToBase64, rgbaToThumbHash } from './thumbhash';

export interface Env {
  readonly ALLOWED_REMOTE_DOMAINS?: string | undefined;
  readonly SIGNING_SECRET?: string | undefined;
  // What to do when a codec traps (split codecs load cold code instead, so this means a real failure):
  //   "recover" (default): serve the original image, uncached
  //   "error": fail hard with 500 and nothing else (never cached)
  readonly WASMSHAKE_ON_TRAP?: string | undefined;
}

export interface ExecutionContext {
  waitUntil(promise: Promise<unknown>): void;
  passThroughOnException?(): void;
}

interface CfCache {
  match(request: Request | string): Promise<Response | undefined>;
  put(request: Request | string, response: Response): Promise<void>;
}

export interface ImageMetaResponse {
  readonly width: number;
  readonly height: number;
  readonly originalWidth: number;
  readonly originalHeight: number;
  readonly format: OutputFormat;
  readonly bytes: number;
  readonly thumbhash: string;
}

const IMAGE_ROUTE_PREFIX = '/image/';
const TRANSFORM_ROUTE = '/transform';
const MAX_TARGET_DIM = 4096;
const MAX_INPUT_BYTES = 15 * 1024 * 1024; // 15 MiB input cap
const MAX_REDIRECT_HOPS = 5;
const FETCH_HOP_TIMEOUT_MS = 10_000;

function getEdgeCache(): CfCache | null {
  const g = globalThis as unknown as { caches?: { default?: CfCache } };
  return g.caches?.default ?? null;
}

function isPrivateIPv4Octets(a: number, b: number, c: number, d: number): boolean {
  if (a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255) return true;
  if (a === 10 || a === 127 || a === 0) return true;
  if (a === 169 && b === 254) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  if (a === 100 && b >= 64 && b <= 127) return true;
  if (a >= 224) return true;
  return false;
}

function parseIPv4Octets(addr: string): readonly [number, number, number, number] | null {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(addr);
  if (m === null) return null;
  const a = Number(m[1]);
  const b = Number(m[2]);
  const c = Number(m[3]);
  const d = Number(m[4]);
  if (a > 255 || b > 255 || c > 255 || d > 255) return null;
  return [a, b, c, d];
}

function parseIPv6Hextets(raw: string): Uint16Array | null {
  const zoneIdx = raw.indexOf('%');
  const addr = zoneIdx >= 0 ? raw.slice(0, zoneIdx) : raw;
  if (addr.length === 0) return null;

  const doubleColonParts = addr.split('::');
  if (doubleColonParts.length > 2) return null;

  const parseSide = (part: string, allowIpv4Tail: boolean): number[] | null => {
    if (part.length === 0) return [];
    const tokens = part.split(':');
    const out: number[] = [];
    for (let i = 0; i < tokens.length; i += 1) {
      const tok = tokens[i] ?? '';
      if (allowIpv4Tail && i === tokens.length - 1 && tok.includes('.')) {
        const octets = parseIPv4Octets(tok);
        if (octets === null) return null;
        out.push(((octets[0] << 8) | octets[1]) >>> 0);
        out.push(((octets[2] << 8) | octets[3]) >>> 0);
      } else {
        if (!/^[0-9a-f]{1,4}$/.test(tok)) return null;
        out.push(Number.parseInt(tok, 16));
      }
    }
    return out;
  };

  const hasCompression = doubleColonParts.length === 2;
  const left = parseSide(doubleColonParts[0] ?? '', !hasCompression);
  if (left === null) return null;

  if (!hasCompression) {
    if (left.length !== 8) return null;
    return Uint16Array.from(left);
  }

  const right = parseSide(doubleColonParts[1] ?? '', true);
  if (right === null) return null;
  const missing = 8 - left.length - right.length;
  if (missing < 1) return null;

  const out = new Uint16Array(8);
  for (let i = 0; i < left.length; i += 1) out[i] = left[i] ?? 0;
  for (let i = 0; i < right.length; i += 1) out[left.length + missing + i] = right[i] ?? 0;
  return out;
}

export function isPrivateOrBlockedHost(hostname: string): boolean {
  const h = hostname.toLowerCase().replace(/^\[|\]$/g, '');
  if (h.length === 0) return true;

  // Distinguish IPv6 literals (contain ':') from DNS hostnames so valid hostnames starting
  // with 'fc'/'fd' (e.g. fcdn.example.com) are not falsely blocked.
  if (h.includes(':')) {
    const g = parseIPv6Hextets(h);
    // Fail closed on any malformed IPv6 literal.
    if (g === null) return true;
    const g0 = g[0] ?? 0;
    const g1 = g[1] ?? 0;
    const g2 = g[2] ?? 0;
    const g3 = g[3] ?? 0;
    const g4 = g[4] ?? 0;
    const g5 = g[5] ?? 0;
    const g6 = g[6] ?? 0;
    const g7 = g[7] ?? 0;

    // :: (unspecified) and ::1 (loopback)
    if (g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0 && g6 === 0 && (g7 === 0 || g7 === 1)) {
      return true;
    }
    // ::ffff:0:0/96 (IPv4-mapped IPv6 — block unconditionally, incl. any embedded IPv4)
    if (g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0xffff) {
      return true;
    }
    // ::/96 (deprecated IPv4-compatible IPv6) — check embedded IPv4
    if (g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0) {
      if (isPrivateIPv4Octets(g6 >>> 8, g6 & 0xff, g7 >>> 8, g7 & 0xff)) return true;
    }
    // ::ffff:0:0:0/96 (SIIT IPv4-translated) — check embedded IPv4
    if (g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0xffff && g5 === 0) {
      if (isPrivateIPv4Octets(g6 >>> 8, g6 & 0xff, g7 >>> 8, g7 & 0xff)) return true;
    }
    // fe80::/10 (link-local: fe80..febf)
    if ((g0 & 0xffc0) === 0xfe80) return true;
    // fc00::/7 (unique local address: fc00..fdff)
    if ((g0 & 0xfe00) === 0xfc00) return true;
    // 64:ff9b::/96 (NAT64 well-known prefix) & 64:ff9b:1::/48 (local-use NAT64)
    if (g0 === 0x0064 && g1 === 0xff9b && ((g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0) || g2 === 0x0001)) {
      return true;
    }
    // ff00::/8 (multicast)
    if ((g0 & 0xff00) === 0xff00) return true;
    return false;
  }

  const cleanHost = h.replace(/\.+$/, '');
  if (
    cleanHost === 'localhost' ||
    cleanHost === '0.0.0.0' ||
    cleanHost.endsWith('.local') ||
    cleanHost.endsWith('.internal') ||
    cleanHost.endsWith('.localhost')
  ) {
    return true;
  }
  const ipv4 = parseIPv4Octets(cleanHost);
  if (ipv4 !== null) {
    return isPrivateIPv4Octets(ipv4[0], ipv4[1], ipv4[2], ipv4[3]);
  }
  return false;
}

function parseAllowedDomains(env: Env): readonly string[] {
  const raw = env.ALLOWED_REMOTE_DOMAINS ?? '';
  return raw
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter((s) => s.length > 0);
}

// A decoded photo is width*height*4 bytes of RGBA; a page asking for 12 uncached images at once would put
// all of them in one isolate and blow its 128 MB limit. Queue transforms instead (cache hits never wait).
const MAX_CONCURRENT_TRANSFORMS = 2;
let activeTransforms = 0;
const transformWaiters: Array<() => void> = [];

async function withTransformSlot<T>(fn: () => Promise<T>): Promise<T> {
  if (activeTransforms >= MAX_CONCURRENT_TRANSFORMS) {
    await new Promise<void>((resolve) => transformWaiters.push(resolve));
  }
  activeTransforms++;
  try {
    return await fn();
  } finally {
    activeTransforms--;
    transformWaiters.shift()?.();
  }
}

const INPUT_MIME: Record<InputFormat, string> = {
  png: 'image/png',
  jpeg: 'image/jpeg',
  webp: 'image/webp',
  heic: 'image/heic',
};

// Last resort when even the full codecs fail on an input: serve the original image as-is and
// never cache it. Only bytes that are recognisably an image are passed through, with our own
// content-type, so an upstream HTML page can never be served from this origin.
function passthroughOriginal(bytes: Uint8Array, metaOnly: boolean): Response {
  const fmt = detectInputFormat(bytes);
  if (metaOnly || fmt === null) {
    return new Response(JSON.stringify({ error: 'Transform Failed', reason: 'codec trapped on this input' }), {
      status: 502,
      headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })),
    });
  }
  const body = new Uint8Array(bytes.byteLength);
  body.set(bytes);
  return new Response(body, {
    status: 200,
    headers: withCorsHeaders(new Headers({
      'content-type': INPUT_MIME[fmt],
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
      'x-wasmshake-fallback': 'original',
    })),
  });
}

export function isAllowedRemoteUrl(
  rawUrl: string,
  env: Env,
): { readonly ok: true; readonly url: URL } | { readonly ok: false; readonly reason: string } {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return { ok: false, reason: 'Invalid remote image URL' };
  }
  if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
    return { ok: false, reason: `Disallowed URL scheme: ${parsed.protocol}` };
  }
  if (isPrivateOrBlockedHost(parsed.hostname)) {
    return { ok: false, reason: `Blocked private/internal host: ${parsed.hostname}` };
  }
  const allowed = parseAllowedDomains(env);
  if (allowed.length === 0) {
    return { ok: false, reason: 'ALLOWED_REMOTE_DOMAINS is not configured' };
  }
  const host = parsed.hostname.toLowerCase();
  const matched = allowed.some((rule) => {
    if (rule === '*') return true;
    if (rule.startsWith('*.')) {
      const suffix = rule.slice(1);
      return host.endsWith(suffix) && host.length > suffix.length;
    }
    return host === rule;
  });
  if (!matched) {
    return { ok: false, reason: `Host '${host}' is not in ALLOWED_REMOTE_DOMAINS` };
  }
  return { ok: true, url: parsed };
}

type SafeFetchResult =
  | { readonly ok: true; readonly response: Response }
  | { readonly ok: false; readonly status: 403 | 502 | 504; readonly reason: string };

function createTimeoutSignal(ms: number): { readonly signal: AbortSignal; readonly cleanup: () => void } {
  if (typeof AbortSignal !== 'undefined' && typeof AbortSignal.timeout === 'function') {
    return { signal: AbortSignal.timeout(ms), cleanup: () => {} };
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new Error(`Fetch timed out after ${ms}ms`)), ms);
  return { signal: controller.signal, cleanup: () => clearTimeout(timer) };
}

type ReadBodyResult =
  | { readonly ok: true; readonly bytes: Uint8Array }
  | { readonly ok: false; readonly receivedBytes: number };

async function readBodyWithLimit(source: Request | Response, maxBytes: number): Promise<ReadBodyResult> {
  if (source.body === null) {
    const buf = new Uint8Array(await source.arrayBuffer());
    if (buf.byteLength > maxBytes) {
      return { ok: false, receivedBytes: buf.byteLength };
    }
    return { ok: true, bytes: buf };
  }

  const reader = source.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value.byteLength === 0) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, receivedBytes: total };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  if (chunks.length === 0) {
    return { ok: true, bytes: new Uint8Array(0) };
  }
  if (chunks.length === 1) {
    return { ok: true, bytes: chunks[0]! };
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, bytes: merged };
}

/**
 * Fetch remote image with `redirect: 'manual'` and re-validate EVERY redirect hop
 * against `isAllowedRemoteUrl` (preventing open-redirect SSRF to IMDS/RFC1918/internal hosts).
 */
async function fetchWithSafeRedirects(
  initialUrl: URL,
  env: Env,
  maxHops = MAX_REDIRECT_HOPS,
): Promise<SafeFetchResult> {
  let currentUrl = initialUrl;

  for (let hop = 0; hop <= maxHops; hop += 1) {
    const { signal, cleanup } = createTimeoutSignal(FETCH_HOP_TIMEOUT_MS);
    let res: Response;
    try {
      res = await fetch(currentUrl.toString(), {
        method: 'GET',
        headers: { accept: 'image/*' },
        redirect: 'manual',
        signal,
      });
    } catch (err: unknown) {
      cleanup();
      const timedOut = signal.aborted || (err instanceof Error && (err.name === 'TimeoutError' || err.name === 'AbortError'));
      return {
        ok: false,
        status: timedOut ? 504 : 502,
        reason: timedOut ? `Upstream fetch timed out after ${FETCH_HOP_TIMEOUT_MS}ms` : 'Upstream fetch failed',
      };
    }
    cleanup();

    const isRedirect =
      res.status === 301 ||
      res.status === 302 ||
      res.status === 303 ||
      res.status === 307 ||
      res.status === 308;

    if (!isRedirect) {
      if (!res.ok) {
        void res.body?.cancel();
        return { ok: false, status: 502, reason: `Upstream fetch failed: ${res.status}` };
      }
      return { ok: true, response: res };
    }

    const location = res.headers.get('location');
    void res.body?.cancel();

    if (hop >= maxHops) {
      return { ok: false, status: 502, reason: `Too many redirects (> ${maxHops} hops)` };
    }

    if (location === null || location.trim() === '') {
      return { ok: false, status: 502, reason: `Upstream redirect (${res.status}) missing Location header` };
    }

    let resolved: URL;
    try {
      resolved = new URL(location, currentUrl);
    } catch {
      return { ok: false, status: 403, reason: 'Invalid redirect Location URL' };
    }

    const hopCheck = isAllowedRemoteUrl(resolved.toString(), env);
    if (!hopCheck.ok) {
      return { ok: false, status: 403, reason: `Redirect hop blocked: ${hopCheck.reason}` };
    }
    currentUrl = hopCheck.url;
  }

  return { ok: false, status: 502, reason: `Too many redirects (> ${maxHops} hops)` };
}

/** Canonical signing string: pathname + sorted query parameters excluding `sig`. */
export function buildCanonicalSigningInput(pathname: string, searchParams: URLSearchParams): string {
  const entries: [string, string][] = [];
  searchParams.forEach((value, key) => {
    if (key !== 'sig') entries.push([key, value]);
  });
  entries.sort((a, b) => (a[0] === b[0] ? (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0) : a[0] < b[0] ? -1 : 1));
  if (entries.length === 0) return pathname;
  const canonicalParams = new URLSearchParams(entries);
  return `${pathname}?${canonicalParams.toString()}`;
}

function bytesToHex(bytes: Uint8Array): string {
  let hex = '';
  for (let i = 0; i < bytes.length; i += 1) {
    hex += (bytes[i] ?? 0).toString(16).padStart(2, '0');
  }
  return hex;
}

function hexToBytes(hex: string): Uint8Array | null {
  if (hex.length === 0 || (hex.length & 1) !== 0 || !/^[0-9a-fA-F]+$/.test(hex)) {
    return null;
  }
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i += 1) {
    out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

function timingSafeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) {
    diff |= (a[i] ?? 0) ^ (b[i] ?? 0);
  }
  return diff === 0;
}

/** Compute lowercase hex HMAC-SHA256 signature using Web Crypto `crypto.subtle`. */
export async function signImagePath(pathname: string, searchParams: URLSearchParams, secret: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    'raw',
    enc.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const payload = enc.encode(buildCanonicalSigningInput(pathname, searchParams));
  const sigBuf = await crypto.subtle.sign('HMAC', key, payload);
  return bytesToHex(new Uint8Array(sigBuf));
}

async function verifySignedUrl(url: URL, secret: string): Promise<boolean> {
  const provided = url.searchParams.get('sig');
  if (provided === null) return false;
  const providedBytes = hexToBytes(provided.trim());
  if (providedBytes === null || providedBytes.length !== 32) return false;

  const expectedHex = await signImagePath(url.pathname, url.searchParams, secret);
  const expectedBytes = hexToBytes(expectedHex);
  if (expectedBytes === null) return false;
  return timingSafeEqual(providedBytes, expectedBytes);
}

export function negotiateFormat(
  explicitParam: string | null,
  acceptHeader: string | null,
): { readonly format: OutputFormat | 'auto'; readonly metaOnly: boolean } {
  const f = (explicitParam ?? '').trim().toLowerCase();
  const accept = (acceptHeader ?? '').toLowerCase();
  if (f === 'json') {
    const fallback: OutputFormat | 'auto' = accept.includes('image/avif')
      ? 'avif'
      : accept.includes('image/webp')
        ? 'webp'
        : accept.includes('image/jpeg')
          ? 'jpeg'
          : accept.includes('image/png')
            ? 'png'
            : 'auto';
    return { format: fallback, metaOnly: true };
  }
  if (f === 'avif') return { format: 'avif', metaOnly: false };
  if (f === 'webp') return { format: 'webp', metaOnly: false };
  if (f === 'png') return { format: 'png', metaOnly: false };
  if (f === 'jpeg' || f === 'jpg') return { format: 'jpeg', metaOnly: false };

  if (accept.includes('image/avif')) return { format: 'avif', metaOnly: false };
  if (accept.includes('image/webp')) return { format: 'webp', metaOnly: false };
  if (accept.includes('image/jpeg')) return { format: 'jpeg', metaOnly: false };
  if (accept.includes('image/png')) return { format: 'png', metaOnly: false };
  // `Accept: */*`, `image/*`, or omitted: defer to input format (PNG -> PNG, photographic -> JPEG)
  // instead of bloating JPEGs/HEICs into 8.5x larger PNGs!
  return { format: 'auto', metaOnly: false };
}

function parseFitMode(val: string | null): FitMode {
  const f = (val ?? '').trim().toLowerCase();
  if (f === 'cover') return 'cover';
  if (f === 'contain') return 'contain';
  return 'scale-down';
}

function parsePositiveInt(val: string | null, min: number, max: number): number | undefined {
  if (val === null || val.trim() === '') return undefined;
  const n = Number.parseInt(val, 10);
  if (!Number.isFinite(n) || n < min) return undefined;
  return Math.min(max, n);
}

const CORS_HEADERS: Readonly<Record<string, string>> = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, HEAD, POST, OPTIONS',
  'access-control-allow-headers':
    'Accept, Content-Type, Cache-Control, Pragma, If-None-Match, If-Modified-Since',
  'access-control-expose-headers':
    'x-image-width, x-image-height, x-original-width, x-original-height, x-thumbhash, x-cache, cf-cache-status, x-transform-ms, x-peak-memory-bytes, server-timing',
  'cross-origin-resource-policy': 'cross-origin',
  'timing-allow-origin': '*',
};

function withCorsHeaders(headers: Headers): Headers {
  for (const [k, v] of Object.entries(CORS_HEADERS)) {
    headers.set(k, v);
  }
  return headers;
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: withCorsHeaders(new Headers()) });
    }
    if (request.method !== 'GET' && request.method !== 'HEAD' && request.method !== 'POST') {
      return new Response('Method Not Allowed', { status: 405, headers: withCorsHeaders(new Headers()) });
    }

    const reqUrl = new URL(request.url);

    if (reqUrl.pathname === '/healthz') {
      return new Response(
        JSON.stringify({
          ok: true,
          service: 'wasmshake-edge-image-transform',
          version: '0.10.0',
          static_codecs: ['fast_codecs', 'jpeg_fast', 'mozjpeg_dec', 'libheif', 'avif_enc'],
          cold_splits: 0,
          inputs: ['png', 'jpeg', 'webp', 'heic'],
          outputs: ['avif', 'webp', 'png', 'jpeg'],
          features: [
            'lanczos3-resize',
            'exif-auto-rotate',
            'fit-cover-contain-scale-down',
            'thumbhash',
            'meta-json',
            'direct-post-transform',
            'redirect-ssrf-guard',
            'hmac-sha256-signing',
            'dos-413-limits',
            'caches.default',
          ],
        }),
        {
          status: 200,
          headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8' })),
        },
      );
    }

    const isDirectPost = request.method === 'POST' && reqUrl.pathname === TRANSFORM_ROUTE;
    if (!isDirectPost && (request.method === 'POST' || !reqUrl.pathname.startsWith(IMAGE_ROUTE_PREFIX))) {
      return new Response(
        'Not Found (use GET /image/<remote_url>?width=400&quality=80 or POST /transform?width=400&quality=80)',
        { status: 404, headers: withCorsHeaders(new Headers()) },
      );
    }

    // Optional HMAC-SHA256 Signed URL Verification (`env.SIGNING_SECRET`)
    if (env.SIGNING_SECRET !== undefined && env.SIGNING_SECRET.length > 0) {
      const valid = await verifySignedUrl(reqUrl, env.SIGNING_SECRET);
      if (!valid) {
        return new Response(JSON.stringify({ error: 'Unauthorized', reason: 'Missing or invalid HMAC-SHA256 signature' }), {
          status: 401,
          headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8' })),
        });
      }
    }

    const targetWidth = parsePositiveInt(reqUrl.searchParams.get('width'), 1, MAX_TARGET_DIM);
    const targetHeight = parsePositiveInt(reqUrl.searchParams.get('height'), 1, MAX_TARGET_DIM);
    const fit = parseFitMode(reqUrl.searchParams.get('fit'));
    const quality = parsePositiveInt(reqUrl.searchParams.get('quality'), 1, 100) ?? 80;
    const neg = negotiateFormat(reqUrl.searchParams.get('format'), request.headers.get('accept'));
    const metaOnly = neg.metaOnly || reqUrl.searchParams.get('meta') === '1';
    const wantThumbhash = metaOnly || reqUrl.searchParams.get('thumbhash') === '1';

    let upstreamBytes: Uint8Array;
    let sourceLabel = 'direct-post';
    let cacheKey: Request | null = null;
    const cache = isDirectPost ? null : getEdgeCache();

    if (isDirectPost) {
      const clHeader = request.headers.get('content-length');
      if (clHeader !== null) {
        const declaredBytes = Number.parseInt(clHeader, 10);
        if (Number.isFinite(declaredBytes) && declaredBytes > MAX_INPUT_BYTES) {
          return new Response(
            JSON.stringify({ error: 'Payload Too Large', reason: `Input exceeds ${MAX_INPUT_BYTES} byte limit` }),
            { status: 413, headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8' })) },
          );
        }
      }
      const bodyRead = await readBodyWithLimit(request, MAX_INPUT_BYTES);
      if (!bodyRead.ok) {
        return new Response(
          JSON.stringify({ error: 'Payload Too Large', reason: `Input (${bodyRead.receivedBytes} B) exceeds ${MAX_INPUT_BYTES} byte limit` }),
          { status: 413, headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8' })) },
        );
      }
      if (bodyRead.bytes.byteLength === 0) {
        return new Response(
          JSON.stringify({ error: 'Bad Request', reason: 'Empty request body (expected PNG, JPEG, WebP, or HEIC bytes)' }),
          { status: 400, headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8' })) },
        );
      }
      upstreamBytes = bodyRead.bytes;
    } else {
      let rawRemote: string;
      try {
        rawRemote = decodeURIComponent(reqUrl.pathname.slice(IMAGE_ROUTE_PREFIX.length));
      } catch {
        return new Response(
          JSON.stringify({ error: 'Bad Request', reason: 'Malformed percent-encoding in image URL' }),
          { status: 400, headers: { 'content-type': 'application/json; charset=utf-8' } },
        );
      }
      const check = isAllowedRemoteUrl(rawRemote, env);
      if (!check.ok) {
        return new Response(JSON.stringify({ error: 'Forbidden', reason: check.reason }), {
          status: 403,
          headers: { 'content-type': 'application/json; charset=utf-8' },
        });
      }
      sourceLabel = String(check.url);

      // Key edge cache by canonical URL + negotiated format so AVIF vs WebP vs PNG never collide.
      const cacheKeyUrl = new URL(reqUrl.toString());
      cacheKeyUrl.searchParams.set('__neg_fmt', metaOnly ? 'json' : neg.format);
      cacheKey = new Request(cacheKeyUrl.toString(), { method: 'GET' });
      if (cache !== null) {
        const hit = await cache.match(cacheKey);
        if (hit !== undefined) {
          const cloned = new Response(hit.body, hit);
          cloned.headers.set('x-cache', 'HIT');
          withCorsHeaders(cloned.headers);
          return cloned;
        }
      }

      const fetched = await fetchWithSafeRedirects(check.url, env, MAX_REDIRECT_HOPS);
      if (!fetched.ok) {
        const errorLabel = fetched.status === 403 ? 'Forbidden' : fetched.status === 504 ? 'Gateway Timeout' : 'Bad Gateway';
        return new Response(
          JSON.stringify({ error: errorLabel, reason: fetched.reason }),
          {
            status: fetched.status,
            headers: { 'content-type': 'application/json; charset=utf-8' },
          },
        );
      }

      const clHeader = fetched.response.headers.get('content-length');
      if (clHeader !== null) {
        const declaredBytes = Number.parseInt(clHeader, 10);
        if (Number.isFinite(declaredBytes) && declaredBytes > MAX_INPUT_BYTES) {
          void fetched.response.body?.cancel();
          return new Response(
            JSON.stringify({ error: 'Payload Too Large', reason: `Input exceeds ${MAX_INPUT_BYTES} byte limit` }),
            { status: 413, headers: { 'content-type': 'application/json; charset=utf-8' } },
          );
        }
      }

      let bodyRead: ReadBodyResult;
      try {
        bodyRead = await readBodyWithLimit(fetched.response, MAX_INPUT_BYTES);
      } catch (err: unknown) {
        const timedOut = err instanceof Error && (err.name === 'TimeoutError' || err.name === 'AbortError');
        return new Response(
          JSON.stringify({
            error: timedOut ? 'Gateway Timeout' : 'Bad Gateway',
            reason: timedOut ? 'Upstream body read timed out' : 'Upstream body read failed',
          }),
          { status: timedOut ? 504 : 502, headers: { 'content-type': 'application/json; charset=utf-8' } },
        );
      }
      if (!bodyRead.ok) {
        return new Response(
          JSON.stringify({ error: 'Payload Too Large', reason: `Input (${bodyRead.receivedBytes} B) exceeds ${MAX_INPUT_BYTES} byte limit` }),
          { status: 413, headers: { 'content-type': 'application/json; charset=utf-8' } },
        );
      }
      upstreamBytes = bodyRead.bytes;
    }

    const outputFormat: OutputFormat =
      neg.format === 'auto' ? resolveAutoOutputFormat(detectInputFormat(upstreamBytes)) : neg.format;

    if (env.WASMSHAKE_ON_TRAP !== undefined && env.WASMSHAKE_ON_TRAP !== 'recover' && env.WASMSHAKE_ON_TRAP !== 'error') {
      throw new Error(`WASMSHAKE_ON_TRAP must be "recover" or "error", got ${JSON.stringify(env.WASMSHAKE_ON_TRAP)}`);
    }
    const transform = () => withTransformSlot(() =>
      decodeAndTransformImage({
        bytes: upstreamBytes,
        targetWidth,
        targetHeight,
        fit,
        quality,
        outputFormat,
        needRgbaForThumbhash: wantThumbhash,
        skipEncode: metaOnly,
      }),
    );
    const tTransformStart = performance.now();
    let result;
    try {
      result = await transform();
    } catch (err: unknown) {
      if (err instanceof PayloadTooLargeError) {
        return new Response(JSON.stringify({ error: 'Payload Too Large', reason: err.message }), {
          status: 413,
          headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8' })),
        });
      }
      if (!(err instanceof WebAssembly.RuntimeError)) throw err;
      // All 5 codecs are statically shaken (zero cold splits), so a trap here is a real codec
      // failure. Log it and serve the original image uncached, or fail hard with WASMSHAKE_ON_TRAP=error.
      console.error(JSON.stringify({
        event: 'wasmshake.trap',
        source: sourceLabel,
        format: outputFormat,
        stack: String(err.stack ?? err),
      }));
      if (env.WASMSHAKE_ON_TRAP === 'error') {
        return new Response(JSON.stringify({ error: 'Trap', reason: 'codec trapped on this input (WASMSHAKE_ON_TRAP=error)' }), {
          status: 500,
          headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })),
        });
      }
      return passthroughOriginal(upstreamBytes, metaOnly);
    }

    let thumbhashB64 = '';
    if (wantThumbhash && result.rgba !== undefined) {
      const thBytes = rgbaToThumbHash(result.rgbaWidth ?? result.width, result.rgbaHeight ?? result.height, result.rgba);
      thumbhashB64 = bytesToBase64(thBytes);
    }
    const transformMs = Number((performance.now() - tTransformStart).toFixed(2));
    const cacheControl = isDirectPost ? 'no-store' : 'public, max-age=31536000, immutable';

    let response: Response;
    if (metaOnly) {
      const meta: ImageMetaResponse = {
        width: result.width,
        height: result.height,
        originalWidth: result.originalWidth,
        originalHeight: result.originalHeight,
        format: result.format,
        bytes: result.bytes.byteLength,
        thumbhash: thumbhashB64,
      };
      const headers = withCorsHeaders(
        new Headers({
          'content-type': 'application/json; charset=utf-8',
          'cache-control': cacheControl,
          vary: 'Accept',
          'x-image-width': String(result.width),
          'x-image-height': String(result.height),
          'x-original-width': String(result.originalWidth),
          'x-original-height': String(result.originalHeight),
          'x-thumbhash': thumbhashB64,
          'x-transform-ms': String(transformMs),
          'x-peak-memory-bytes': String(result.peakMemoryBytes),
          'server-timing': `transform;dur=${transformMs}`,
          'x-cache': isDirectPost ? 'BYPASS' : 'MISS',
        }),
      );
      if (!isDirectPost) {
        headers.set('cdn-cache-control', 'public, max-age=31536000, immutable');
      }
      response = new Response(JSON.stringify(meta), { status: 200, headers });
    } else {
      const headers = withCorsHeaders(
        new Headers({
          'content-type': result.contentType,
          'content-length': String(result.bytes.byteLength),
          'cache-control': cacheControl,
          vary: 'Accept',
          'x-image-width': String(result.width),
          'x-image-height': String(result.height),
          'x-original-width': String(result.originalWidth),
          'x-original-height': String(result.originalHeight),
          'x-transform-ms': String(transformMs),
          'x-peak-memory-bytes': String(result.peakMemoryBytes),
          'server-timing': `transform;dur=${transformMs}`,
          'x-cache': isDirectPost ? 'BYPASS' : 'MISS',
        }),
      );
      if (!isDirectPost) {
        headers.set('cdn-cache-control', 'public, max-age=31536000, immutable');
      }
      if (wantThumbhash && thumbhashB64.length > 0) {
        headers.set('x-thumbhash', thumbhashB64);
      }
      response = new Response(result.bytes, { status: 200, headers });
    }

    if (cache !== null && cacheKey !== null) {
      ctx.waitUntil(cache.put(cacheKey, response.clone()));
    }
    return response;
  },
};
