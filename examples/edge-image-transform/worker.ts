// Drop-In Cloudflare Workers Free-Tier `next-image-transformation` Service
// Powered by WasmShake v0.9.0 (`photon.wasm` + `webp_enc.wasm` + `libheif.wasm`)
//
// URL Contract:
//   GET /healthz
//   GET /image/<remote_url>?width=400&quality=80&format=webp|png|jpeg|json&thumbhash=1&meta=1
//
// Features:
//   - Input formats:  PNG, JPEG, WebP, Apple `.heic`
//   - Output formats: WebP (lossy with quality), PNG, JPEG (with quality)
//   - Automatic `Accept: image/webp` content negotiation
//   - Strict `env.ALLOWED_REMOTE_DOMAINS` hostname allowlist + SSRF guard (403 Forbidden)
//   - Response headers: `X-Image-Width`, `X-Image-Height`, `X-Original-Width`, `X-Original-Height`,
//     optional `X-ThumbHash` (`?thumbhash=1`), `Cache-Control: public, max-age=31536000, immutable`
//   - Optional `?meta=1` / `?format=json` typed metadata JSON response
//   - Cloudflare `caches.default` edge caching, ZERO runtime `WebAssembly.compile`, ZERO Node polyfills

import { decodeAndTransformImage, type OutputFormat } from './codecs';
import { bytesToBase64, rgbaToThumbHash } from './thumbhash';

export interface Env {
  readonly ALLOWED_REMOTE_DOMAINS?: string | undefined;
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
const MAX_TARGET_WIDTH = 4096;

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
  // IPv4 literal checks for RFC1918 / loopback / link-local / CGNAT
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
  // IPv6 ULA / link-local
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

function isAllowedRemoteUrl(rawUrl: string, env: Env): { readonly ok: true; readonly url: URL } | { readonly ok: false; readonly reason: string } {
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

function negotiateFormat(
  explicitParam: string | null,
  acceptHeader: string | null,
): { readonly format: OutputFormat; readonly metaOnly: boolean } {
  const f = (explicitParam ?? '').trim().toLowerCase();
  if (f === 'json') {
    const fallback: OutputFormat = (acceptHeader ?? '').includes('image/webp') ? 'webp' : 'png';
    return { format: fallback, metaOnly: true };
  }
  if (f === 'webp') return { format: 'webp', metaOnly: false };
  if (f === 'png') return { format: 'png', metaOnly: false };
  if (f === 'jpeg' || f === 'jpg') return { format: 'jpeg', metaOnly: false };

  // Automatic Accept header negotiation (`image/webp` preferred when accepted!)
  const accept = (acceptHeader ?? '').toLowerCase();
  if (accept.includes('image/webp')) return { format: 'webp', metaOnly: false };
  if (accept.includes('image/jpeg')) return { format: 'jpeg', metaOnly: false };
  return { format: 'png', metaOnly: false };
}

function parsePositiveInt(val: string | null, min: number, max: number): number | undefined {
  if (val === null || val.trim() === '') return undefined;
  const n = Number.parseInt(val, 10);
  if (!Number.isFinite(n) || n < min) return undefined;
  return Math.min(max, n);
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response('Method Not Allowed', { status: 405 });
    }

    const reqUrl = new URL(request.url);

    if (reqUrl.pathname === '/healthz') {
      return new Response(
        JSON.stringify({
          ok: true,
          service: 'wasmshake-edge-image-transform',
          version: '0.9.0',
          inputs: ['png', 'jpeg', 'webp', 'heic'],
          outputs: ['webp', 'png', 'jpeg'],
          features: ['lanczos3-resize', 'thumbhash', 'meta-json', 'ssrf-guard', 'caches.default'],
        }),
        {
          status: 200,
          headers: { 'content-type': 'application/json; charset=utf-8' },
        },
      );
    }

    if (!reqUrl.pathname.startsWith(IMAGE_ROUTE_PREFIX)) {
      return new Response('Not Found (use /image/<remote_url>?width=400&quality=80)', { status: 404 });
    }

    const rawRemote = decodeURIComponent(reqUrl.pathname.slice(IMAGE_ROUTE_PREFIX.length));
    const check = isAllowedRemoteUrl(rawRemote, env);
    if (!check.ok) {
      return new Response(JSON.stringify({ error: 'Forbidden', reason: check.reason }), {
        status: 403,
        headers: { 'content-type': 'application/json; charset=utf-8' },
      });
    }

    const targetWidth = parsePositiveInt(reqUrl.searchParams.get('width'), 1, MAX_TARGET_WIDTH);
    const quality = parsePositiveInt(reqUrl.searchParams.get('quality'), 1, 100) ?? 80;
    const neg = negotiateFormat(reqUrl.searchParams.get('format'), request.headers.get('accept'));
    const metaOnly = neg.metaOnly || reqUrl.searchParams.get('meta') === '1';
    const wantThumbhash = metaOnly || reqUrl.searchParams.get('thumbhash') === '1';

    // Key edge cache by canonical URL + negotiated format so WebP vs PNG never collide.
    const cacheKeyUrl = new URL(reqUrl.toString());
    cacheKeyUrl.searchParams.set('__neg_fmt', metaOnly ? 'json' : neg.format);
    const cacheKey = new Request(cacheKeyUrl.toString(), { method: 'GET' });
    const cache = getEdgeCache();
    if (cache !== null) {
      const hit = await cache.match(cacheKey);
      if (hit !== undefined) {
        const cloned = new Response(hit.body, hit);
        cloned.headers.set('x-cache', 'HIT');
        return cloned;
      }
    }

    const upstream = await fetch(check.url.toString(), {
      method: 'GET',
      headers: { accept: 'image/*' },
    });
    if (!upstream.ok) {
      return new Response(`Upstream fetch failed: ${upstream.status}`, { status: 502 });
    }
    const upstreamBytes = new Uint8Array(await upstream.arrayBuffer());

    const result = await decodeAndTransformImage({
      bytes: upstreamBytes,
      targetWidth,
      quality,
      outputFormat: neg.format,
      needRgbaForThumbhash: wantThumbhash,
    });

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
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'cache-control': 'public, max-age=31536000, immutable',
          vary: 'Accept',
          'x-image-width': String(result.width),
          'x-image-height': String(result.height),
          'x-original-width': String(result.originalWidth),
          'x-original-height': String(result.originalHeight),
          'x-thumbhash': thumbhashB64,
          'x-cache': 'MISS',
        },
      });
    } else {
      const headers = new Headers({
        'content-type': result.contentType,
        'content-length': String(result.bytes.byteLength),
        'cache-control': 'public, max-age=31536000, immutable',
        vary: 'Accept',
        'x-image-width': String(result.width),
        'x-image-height': String(result.height),
        'x-original-width': String(result.originalWidth),
        'x-original-height': String(result.originalHeight),
        'x-cache': 'MISS',
      });
      if (wantThumbhash && thumbhashB64.length > 0) {
        headers.set('x-thumbhash', thumbhashB64);
      }
      const bodySlice = new Uint8Array(result.bytes.byteLength);
      bodySlice.set(result.bytes);
      response = new Response(bodySlice, { status: 200, headers });
    }

    if (cache !== null) {
      ctx.waitUntil(cache.put(cacheKey, response.clone()));
    }
    return response;
  },
};
