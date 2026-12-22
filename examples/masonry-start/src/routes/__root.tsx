import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { createRootRoute, HeadContent, Outlet, Scripts } from "@tanstack/react-router";
import { ImageTransformerProvider } from "@wasmshake/image-transform-effect/react";
import { useState } from "react";
import { EDGE_CDN_URL } from "../lib/photos";
import appCss from "../styles/app.css?url";

export const Route = createRootRoute({
  head: () => ({
    meta: [
      { charSet: "utf-8" },
      { name: "viewport", content: "width=device-width, initial-scale=1" },
      { title: "WasmShake — Boba Taro Edge Image Masonry (TanStack + Effect + Cloudflare)" },
    ],
    links: [
      { rel: "icon", type: "image/svg+xml", href: "/wasmshake-taro.svg" },
      { rel: "preconnect", href: "https://fonts.googleapis.com" },
      { rel: "preconnect", href: "https://fonts.gstatic.com", crossOrigin: "anonymous" },
      {
        rel: "stylesheet",
        href: "https://fonts.googleapis.com/css2?family=Bricolage+Grotesque:opsz,wght@12..96,500;12..96,700;12..96,800&family=IBM+Plex+Mono:wght@500;600&display=swap",
      },
      { rel: "stylesheet", href: appCss },
    ],
  }),
  component: RootDocument,
});

function RootDocument() {
  const [queryClient] = useState(
    () =>
      new QueryClient({
        defaultOptions: {
          queries: {
            staleTime: Number.POSITIVE_INFINITY,
            retry: 1,
          },
        },
      }),
  );

  return (
    <html lang="en">
      <head>
        <HeadContent />
      </head>
      <body>
        <QueryClientProvider client={queryClient}>
          <ImageTransformerProvider cdnUrl={EDGE_CDN_URL} concurrency={6}>
            <Outlet />
          </ImageTransformerProvider>
        </QueryClientProvider>
        <Scripts />
      </body>
    </html>
  );
}
