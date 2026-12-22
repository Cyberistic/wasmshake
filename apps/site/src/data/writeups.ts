import writeupIndex from "../../../../docs/writeups/index.json";
import md01 from "../../../../docs/writeups/01-gpu-lifting-wasm-to-wgsl.md?raw";
import md02 from "../../../../docs/writeups/02-cracking-monolithic-wasm.md?raw";
import md03 from "../../../../docs/writeups/03-cloudflare-workers-edge-image.md?raw";
import md04 from "../../../../docs/writeups/04-formal-verification-and-attestation.md?raw";
import md05 from "../../../../docs/writeups/05-tanstack-and-effect-ui-architecture.md?raw";

export interface WriteupEntry {
  readonly slug: string;
  readonly title: string;
  readonly subtitle: string;
  readonly readingTime: string;
  readonly tag: string;
  readonly accent: string;
  readonly heroStat: string;
  readonly file: string;
  readonly markdown: string;
}

const CONTENT_BY_FILE: Record<string, string> = {
  "01-gpu-lifting-wasm-to-wgsl.md": md01,
  "02-cracking-monolithic-wasm.md": md02,
  "03-cloudflare-workers-edge-image.md": md03,
  "04-formal-verification-and-attestation.md": md04,
  "05-tanstack-and-effect-ui-architecture.md": md05,
};

export const WRITEUPS: readonly WriteupEntry[] = writeupIndex.map((item) => ({
  ...item,
  markdown: CONTENT_BY_FILE[item.file] ?? "",
}));
