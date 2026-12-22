import { chromium } from "playwright-core";
const b = await chromium.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
for (const url of process.argv.slice(2)) {
  const p = await b.newPage({ viewport: { width: 1496, height: 900 } });
  await p.goto(url, { waitUntil: "domcontentloaded" }); await p.waitForTimeout(4000);
  const snap = () => p.evaluate(() => [...document.querySelectorAll("button, input, figure, section, header")].map((e) => { const r = e.getBoundingClientRect(); return [Math.round(r.left), Math.round(r.top + scrollY), Math.round(r.width), Math.round(r.height)].join(","); }));
  const H = () => p.evaluate(() => document.documentElement.scrollHeight);
  const base = await snap(), h0 = await H();
  await p.getByRole("button", { name: /Probe Cloudflare CDN Batch/i }).click();
  for (const t of [300, 1500, 5000]) {
    await p.waitForTimeout(t); const now = await snap();
    const moved = now.map((r, i) => (r !== base[i] ? `${i}:${base[i]}->${r}` : null)).filter(Boolean);
    console.log(url.slice(-4), `t+${t}`, "docH", (await H()) - h0, "moved", moved.length, moved.slice(0, 3).join(" | "));
  }
}
await b.close();
