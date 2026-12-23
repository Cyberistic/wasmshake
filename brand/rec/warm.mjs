import { chromium } from "playwright-core";
const b = await chromium.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
const urls = new Set();
for (const url of process.argv.slice(2)) {
  const p = await b.newPage({ viewport: { width: 1600, height: 1000 } });
  p.on("request", (r) => { if (r.url().includes("/image/")) urls.add(r.url()); });
  await p.goto(url, { waitUntil: "domcontentloaded" }); await p.waitForTimeout(2500);
  await p.evaluate(async () => { for (let y = 0; y < document.body.scrollHeight; y += 600) { scrollTo(0, y); await new Promise((r) => setTimeout(r, 150)); } });
  await p.waitForTimeout(1000); await p.close();
}
await b.close();
console.log("unique image urls:", urls.size);
const H = { Accept: "image/avif,image/webp,image/apng,image/*,*/*;q=0.8", "User-Agent": "Mozilla/5.0" };
for (let pass = 1; pass <= 3; pass++) {
  let bad = 0;
  for (const u of urls) {
    const t = Date.now();
    try { const r = await fetch(u, { headers: H }); await r.arrayBuffer(); if (!r.ok) bad++; if (pass === 1 || !r.ok) console.log(pass, r.status, r.headers.get("x-cache") ?? "-", `${Date.now() - t}ms`, u.replace(/^.*photo-/, "").slice(0, 70)); }
    catch (e) { bad++; console.log(pass, "ERR", u.slice(-60)); }
  }
  console.log(`pass ${pass}: ${bad} failed`); if (!bad) break;
}
