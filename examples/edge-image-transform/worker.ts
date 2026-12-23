// Drop-In Cloudflare Workers Free-Tier `next-image-transformation` Service
// Powered by WasmShake v0.10.0 (`photon` + `mozjpeg_dec` + `webp_enc` + `libheif` + `avif_enc`)
//
// URL Contract:
//   GET /healthz
//   GET /image/<remote_url>?width=400&height=400&fit=cover|contain|scale-down&quality=80&format=avif|webp|png|jpeg|json&thumbhash=1&meta=1[&sig=<hmac-sha256-hex>]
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
  isColdTrap,
  PayloadTooLargeError,
  switchToFullCodecs,
  usingFullCodecs,
  type FitMode,
  type InputFormat,
  type OutputFormat,
} from './codecs';
import { bytesToBase64, rgbaToThumbHash } from './thumbhash';

export interface Env {
  readonly ALLOWED_REMOTE_DOMAINS?: string | undefined;
  readonly SIGNING_SECRET?: string | undefined;
  // What to do when a profile-shaken codec traps on an input outside its profile:
  //   "recover" (default): switch to the static *_full codecs and retry, then pass the original through
  //   "error": fail hard with 500 and nothing else (no fallback codec, no passthrough, never cached)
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
const MAX_TARGET_DIM = 4096;
export const MAX_INPUT_BYTES = 15 * 1024 * 1024; // 15 MiB input cap
const MAX_REDIRECT_HOPS = 5;

function getEdgeCache(): CfCache | null {
  const g = globalThis as unknown as { caches?: { default?: CfCache } };
  return g.caches?.default ?? null;
}

function isPrivateOrBlockedHost(hostname: string): boolean {
  const h = hostname.toLowerCase().replace(/^\[|\]$/g, '');
  if (
    h === 'localhost' ||
    h === '::1' ||
    h === '0.0.0.0' ||
    h.endsWith('.local') ||
    h.endsWith('.internal') ||
    h.endsWith('.localhost')
  ) {
    return true;
  }
  const ipv4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(h);
  if (ipv4 !== null) {
    const a = Number(ipv4[1]);
    const b = Number(ipv4[2]);
    if (a === 10 || a === 127 || a === 0) return true;
    if (a === 169 && b === 254) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 100 && b >= 64 && b <= 127) return true;
  }
  if (h.startsWith('fc') || h.startsWith('fd') || h.startsWith('fe80:')) return true;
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
  | { readonly ok: false; readonly status: 403 | 502; readonly reason: string };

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
    const res = await fetch(currentUrl.toString(), {
      method: 'GET',
      headers: { accept: 'image/*' },
      redirect: 'manual',
    });

    const isRedirect =
      res.status === 301 ||
      res.status === 302 ||
      res.status === 303 ||
      res.status === 307 ||
      res.status === 308;

    if (!isRedirect) {
      if (!res.ok) {
        return { ok: false, status: 502, reason: `Upstream fetch failed: ${res.status}` };
      }
      return { ok: true, response: res };
    }

    if (hop >= maxHops) {
      return { ok: false, status: 502, reason: `Too many redirects (> ${maxHops} hops)` };
    }

    const location = res.headers.get('location');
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

function negotiateFormat(
  explicitParam: string | null,
  acceptHeader: string | null,
): { readonly format: OutputFormat; readonly metaOnly: boolean } {
  const f = (explicitParam ?? '').trim().toLowerCase();
  if (f === 'json') {
    const accept = (acceptHeader ?? '').toLowerCase();
    const fallback: OutputFormat = accept.includes('image/avif')
      ? 'avif'
      : accept.includes('image/webp')
        ? 'webp'
        : 'png';
    return { format: fallback, metaOnly: true };
  }
  if (f === 'avif') return { format: 'avif', metaOnly: false };
  if (f === 'webp') return { format: 'webp', metaOnly: false };
  if (f === 'png') return { format: 'png', metaOnly: false };
  if (f === 'jpeg' || f === 'jpg') return { format: 'jpeg', metaOnly: false };

  const accept = (acceptHeader ?? '').toLowerCase();
  if (accept.includes('image/avif')) return { format: 'avif', metaOnly: false };
  if (accept.includes('image/webp')) return { format: 'webp', metaOnly: false };
  if (accept.includes('image/jpeg')) return { format: 'jpeg', metaOnly: false };
  return { format: 'png', metaOnly: false };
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
  'access-control-allow-methods': 'GET, HEAD, OPTIONS',
  'access-control-allow-headers':
    'Accept, Content-Type, Cache-Control, Pragma, If-None-Match, If-Modified-Since',
  'access-control-expose-headers':
    'x-image-width, x-image-height, x-original-width, x-original-height, x-thumbhash, x-cache, cf-cache-status',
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
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response('Method Not Allowed', { status: 405, headers: withCorsHeaders(new Headers()) });
    }

    const reqUrl = new URL(request.url);

    if (reqUrl.pathname === '/healthz') {
      return new Response(
        JSON.stringify({
          ok: true,
          service: 'wasmshake-edge-image-transform',
          version: '0.10.0',
          inputs: ['png', 'jpeg', 'webp', 'heic'],
          outputs: ['avif', 'webp', 'png', 'jpeg'],
          features: [
            'lanczos3-resize',
            'exif-auto-rotate',
            'fit-cover-contain-scale-down',
            'thumbhash',
            'meta-json',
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

    if (!reqUrl.pathname.startsWith(IMAGE_ROUTE_PREFIX)) {
      return new Response('Not Found (use /image/<remote_url>?width=400&quality=80)', { status: 404 });
    }

    // Optional HMAC-SHA256 Signed URL Verification (`env.SIGNING_SECRET`)
    if (env.SIGNING_SECRET !== undefined && env.SIGNING_SECRET.length > 0) {
      const valid = await verifySignedUrl(reqUrl, env.SIGNING_SECRET);
      if (!valid) {
        return new Response(JSON.stringify({ error: 'Unauthorized', reason: 'Missing or invalid HMAC-SHA256 signature' }), {
          status: 401,
          headers: { 'content-type': 'application/json; charset=utf-8' },
        });
      }
    }

    const rawRemote = decodeURIComponent(reqUrl.pathname.slice(IMAGE_ROUTE_PREFIX.length));
    const check = isAllowedRemoteUrl(rawRemote, env);
    if (!check.ok) {
      return new Response(JSON.stringify({ error: 'Forbidden', reason: check.reason }), {
        status: 403,
        headers: { 'content-type': 'application/json; charset=utf-8' },
      });
    }

    const targetWidth = parsePositiveInt(reqUrl.searchParams.get('width'), 1, MAX_TARGET_DIM);
    const targetHeight = parsePositiveInt(reqUrl.searchParams.get('height'), 1, MAX_TARGET_DIM);
    const fit = parseFitMode(reqUrl.searchParams.get('fit'));
    const quality = parsePositiveInt(reqUrl.searchParams.get('quality'), 1, 100) ?? 80;
    const neg = negotiateFormat(reqUrl.searchParams.get('format'), request.headers.get('accept'));
    const metaOnly = neg.metaOnly || reqUrl.searchParams.get('meta') === '1';
    const wantThumbhash = metaOnly || reqUrl.searchParams.get('thumbhash') === '1';

    // Key edge cache by canonical URL + negotiated format so AVIF vs WebP vs PNG never collide.
    const cacheKeyUrl = new URL(reqUrl.toString());
    cacheKeyUrl.searchParams.set('__neg_fmt', metaOnly ? 'json' : neg.format);
    const cacheKey = new Request(cacheKeyUrl.toString(), { method: 'GET' });
    const cache = getEdgeCache();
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
      return new Response(
        JSON.stringify({ error: fetched.status === 403 ? 'Forbidden' : 'Bad Gateway', reason: fetched.reason }),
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
        return new Response(
          JSON.stringify({ error: 'Payload Too Large', reason: `Input exceeds ${MAX_INPUT_BYTES} byte limit` }),
          { status: 413, headers: { 'content-type': 'application/json; charset=utf-8' } },
        );
      }
    }

    const upstreamBytes = new Uint8Array(await fetched.response.arrayBuffer());
    if (upstreamBytes.byteLength > MAX_INPUT_BYTES) {
      return new Response(
        JSON.stringify({ error: 'Payload Too Large', reason: `Input (${upstreamBytes.byteLength} B) exceeds ${MAX_INPUT_BYTES} byte limit` }),
        { status: 413, headers: { 'content-type': 'application/json; charset=utf-8' } },
      );
    }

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
        outputFormat: neg.format,
        needRgbaForThumbhash: wantThumbhash,
      }),
    );
    let result;
    try {
      result = await transform();
    } catch (err: unknown) {
      if (err instanceof PayloadTooLargeError) {
        return new Response(JSON.stringify({ error: 'Payload Too Large', reason: err.message }), {
          status: 413,
          headers: { 'content-type': 'application/json; charset=utf-8' },
        });
      }
      if (!isColdTrap(err)) throw err;
      // A profile-shaken codec reached code the training images never ran. Log it (the stack
      // names the wasm function, which feeds the next profile), switch to the full codecs and
      // retry once. The recovered result is correct, so it is cached like any other.
      console.error(JSON.stringify({
        event: 'wasmshake.cold_trap',
        fullCodecs: usingFullCodecs(),
        source: String(check.url),
        format: neg.format,
        stack: String((err as Error).stack ?? err),
      }));
      if (env.WASMSHAKE_ON_TRAP === 'error') {
        return new Response(JSON.stringify({ error: 'Cold Trap', reason: 'codec reached code outside its profile (WASMSHAKE_ON_TRAP=error)' }), {
          status: 500,
          headers: withCorsHeaders(new Headers({ 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })),
        });
      }
      if (usingFullCodecs()) return passthroughOriginal(upstreamBytes, metaOnly);
      switchToFullCodecs();
      try {
        result = await transform();
      } catch (retryErr: unknown) {
        console.error(JSON.stringify({ event: 'wasmshake.full_codec_failed', source: String(check.url), error: String(retryErr) }));
        return passthroughOriginal(upstreamBytes, metaOnly);
      }
    }

    let thumbhashB64 = '';
    if (wantThumbhash && result.rgba !== undefined) {
      const thBytes = rgbaToThumbHash(result.width, result.height, result.rgba);
      thumbhashB64 = bytesToBase64(thBytes);
    }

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
      response = new Response(JSON.stringify(meta), {
        status: 200,
        headers: withCorsHeaders(
          new Headers({
            'content-type': 'application/json; charset=utf-8',
            'cache-control': 'public, max-age=31536000, immutable',
            'cdn-cache-control': 'public, max-age=31536000, immutable',
            vary: 'Accept',
            'x-image-width': String(result.width),
            'x-image-height': String(result.height),
            'x-original-width': String(result.originalWidth),
            'x-original-height': String(result.originalHeight),
            'x-thumbhash': thumbhashB64,
            'x-cache': 'MISS',
          }),
        ),
      });
    } else {
      const headers = withCorsHeaders(
        new Headers({
          'content-type': result.contentType,
          'content-length': String(result.bytes.byteLength),
          'cache-control': 'public, max-age=31536000, immutable',
          'cdn-cache-control': 'public, max-age=31536000, immutable',
          vary: 'Accept',
          'x-image-width': String(result.width),
          'x-image-height': String(result.height),
          'x-original-width': String(result.originalWidth),
          'x-original-height': String(result.originalHeight),
          'x-cache': 'MISS',
        }),
      );
      if (wantThumbhash && thumbhashB64.length > 0) {
        headers.set('x-thumbhash', thumbhashB64);
      }
      const bodySlice = new Uint8Array(result.bytes.byteLength);
      bodySlice.set(result.bytes);
      response = new Response(bodySlice, { status: 200, headers });
    }

    response.headers.set('x-wasmshake-codecs', usingFullCodecs() ? 'full' : 'shaken');
    if (cache !== null) {
      ctx.waitUntil(cache.put(cacheKey, response.clone()));
    }
    return response;
  },
};
