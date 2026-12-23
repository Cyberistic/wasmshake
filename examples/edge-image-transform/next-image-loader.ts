// Drop-in Next.js Custom Image Loader for WasmShake Cloudflare Workers Edge Image Transform
// Compatible with `next.config.js`:
//   images: { loader: 'custom', loaderFile: './next-image-loader.ts' }

export interface NextImageLoaderProps {
  readonly src: string;
  readonly width: number;
  readonly quality?: number | undefined;
}

export interface EdgeLoaderOptions {
  readonly baseUrl: string;
  readonly format?: 'avif' | 'webp' | 'png' | 'jpeg' | undefined;
  readonly fit?: 'contain' | 'cover' | 'scale-down' | undefined;
  readonly thumbhash?: boolean | undefined;
}

const DEFAULT_EDGE_BASE = 'https://images.edge.example.com';

export function createEdgeImageLoader(
  options?: EdgeLoaderOptions | undefined,
): (props: NextImageLoaderProps) => string {
  const base = (options?.baseUrl ?? DEFAULT_EDGE_BASE).replace(/\/+$/, '');
  return ({ src, width, quality }: NextImageLoaderProps): string => {
    const normalizedSrc = src.startsWith('http://') || src.startsWith('https://')
      ? src
      : `${base}${src.startsWith('/') ? '' : '/'}${src}`;
    const params = new URLSearchParams();
    params.set('width', String(Math.max(1, Math.round(width))));
    params.set('quality', String(Math.min(100, Math.max(1, Math.round(quality ?? 80)))));
    if (options?.format !== undefined) {
      params.set('format', options.format);
    }
    if (options?.thumbhash === true) {
      params.set('thumbhash', '1');
    }
    return `${base}/image/${normalizedSrc.replace(/%/g, '%25').replace(/\?/g, '%3F').replace(/#/g, '%23')}?${params.toString()}`;
  };
}

const defaultLoader = createEdgeImageLoader();
export default defaultLoader;
