// Real-browser demo recorder: CDP screencast frames (timestamped) -> CFR mp4.
// usage: node rec.mjs <url> <out.mp4> [scrollTop]
import { chromium } from "playwright-core";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";

const [url, out, top = "300"] = process.argv.slice(2);
const W = 1600, H = Number(process.env.H ?? 1000), dir = `frames_${Date.now()}`;
mkdirSync(dir);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const browser = await chromium.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
const page = await browser.newPage({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
const cdp = await page.context().newCDPSession(page);
await cdp.send("Network.enable");
await cdp.send("Network.setCacheDisabled", { cacheDisabled: true });
if (process.env.THROTTLE) await cdp.send("Network.emulateNetworkConditions", { offline: false, latency: 150, downloadThroughput: 380_000, uploadThroughput: 200_000 });

const frames = [];
cdp.on("Page.screencastFrame", async ({ data, metadata, sessionId }) => {
  const i = frames.length;
  writeFileSync(`${dir}/f${String(i).padStart(5, "0")}.jpg`, Buffer.from(data, "base64"));
  frames.push(metadata.timestamp);
  await cdp.send("Page.screencastFrameAck", { sessionId }).catch(() => {});
});

await page.goto("about:blank");
await cdp.send("Page.startScreencast", { format: "jpeg", quality: 95, maxWidth: W, maxHeight: H, everyNthFrame: 1 });
const t0 = Date.now();
await page.goto(url, { waitUntil: "domcontentloaded", timeout: 60000 });
// frame: toolbar slider at the top, grid filling the rest (re-applied after hydration)
const frame = (pad) => page.evaluate((pad) => { const s = document.querySelector('[data-testid="opacity-slider"]'); if (s) window.scrollTo(0, window.scrollY + s.getBoundingClientRect().top - pad); }, pad);
await page.waitForSelector('[data-testid="opacity-slider"]', { timeout: 30000 });
if (!process.env.NOSCROLL) { await frame(Number(top)); await sleep(500); await frame(Number(top)); }
// let the images arrive over the blur
await page.waitForFunction(() => [...document.images].filter((i) => i.complete && i.naturalWidth > 0).length >= 11, null, { timeout: 20000 }).catch(() => {});
await sleep(1500);

// drag the ThumbHash <-> image slider: image -> thumbhash -> image
const s = page.locator('[data-testid="opacity-slider"]');
const box = await s.boundingBox();
if (box) {
  const y = box.y + box.height / 2, x1 = box.x + box.width - 4, x0 = box.x + 4;
  await page.mouse.move(x1, y);
  await page.mouse.down();
  for (let k = 0; k <= 40; k++) { await page.mouse.move(x1 + (x0 - x1) * (k / 40), y); await sleep(30); }
  await sleep(700);
  for (let k = 0; k <= 40; k++) { await page.mouse.move(x0 + (x1 - x0) * (k / 40), y); await sleep(30); }
  await page.mouse.up();
}
await sleep(600);
// slow scroll through the grid
if (!process.env.NOSCROLL) {
const from = await page.evaluate(() => window.scrollY);
for (let k = 1; k <= 60; k++) { await page.evaluate((y) => window.scrollTo(0, y), from + k * 12); await sleep(33); }
}
await sleep(800);
await cdp.send("Page.stopScreencast");
await browser.close();

// build a constant-frame-rate video from the timestamped frames
const T = frames.map((t) => t - frames[0]);
let concat = "ffconcat version 1.0\n";
for (let i = 0; i < T.length; i++) {
  const d = i + 1 < T.length ? T[i + 1] - T[i] : 0.5;
  concat += `file f${String(i).padStart(5, "0")}.jpg\nduration ${Math.max(d, 0.001).toFixed(4)}\n`;
}
concat += `file f${String(T.length - 1).padStart(5, "0")}.jpg\n`;
writeFileSync(`${dir}/list.txt`, concat);
execFileSync("ffmpeg", ["-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", `${dir}/list.txt`, "-vf", "fps=30,format=yuv420p",
  "-c:v", "libx264", "-crf", "16", "-preset", "slow", out]);
console.log(`${frames.length} frames over ${(T.at(-1) ?? 0).toFixed(1)}s (wall ${((Date.now() - t0) / 1000).toFixed(1)}s) -> ${out}`);
rmSync(dir, { recursive: true });
