import { chromium } from "playwright-core";
const b = await chromium.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
for (const url of process.argv.slice(2)) {
  const p = await b.newPage({ viewport: { width: 1496, height: 900 } });
  await p.goto(url, { waitUntil: "domcontentloaded" }); await p.waitForTimeout(5000);
  const snap = () => p.evaluate(() => [...document.querySelectorAll("button, input, figure, section, header, main")].map((e) => { const r = e.getBoundingClientRect(); return [Math.round(r.left), Math.round(r.top + scrollY), Math.round(r.width), Math.round(r.height)].join(","); }));
  const base = await snap();
  const report = async (label) => { const now = await snap(); const m = now.map((r, i) => (r !== base[i] ? `${i}:${base[i]}->${r}` : null)).filter(Boolean); console.log(url.slice(-4), label.padEnd(12), "moved", m.length, m.slice(0, 2).join(" | ")); };
  for (const v of [0, 7, 55, 100]) {
    await p.evaluate((v) => { const s = document.querySelector('[data-testid="opacity-slider"]'); Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(s, String(v)); s.dispatchEvent(new Event("input", { bubbles: true })); s.dispatchEvent(new Event("change", { bubbles: true })); }, v);
    await p.waitForTimeout(300); await report(`slider ${v}`);
  }
  await p.getByRole("button", { name: /Probe Cloudflare CDN Batch/i }).click();
  await p.waitForTimeout(200); await report("probe +0.2s"); await p.waitForTimeout(4000); await report("probe +4s");
  const imgs = await p.evaluate(() => [...document.images].filter((i) => i.complete && i.naturalWidth > 0).length);
  console.log(url.slice(-4), "images loaded:", imgs);
}
await b.close();
