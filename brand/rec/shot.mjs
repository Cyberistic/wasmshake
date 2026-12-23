import { chromium } from "playwright-core";
const b = await chromium.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
const p = await b.newPage({ viewport: { width: 1600, height: 1000 } });
await p.goto(process.argv[2], { waitUntil: "domcontentloaded" }); await p.waitForTimeout(6000);
await p.evaluate(() => { const s = document.querySelector('[data-testid="opacity-slider"]'); scrollTo(0, scrollY + s.getBoundingClientRect().top - 30); });
await p.waitForTimeout(600); await p.screenshot({ path: "/tmp/demo_img.png" });
await p.evaluate(() => { const s = document.querySelector('[data-testid="opacity-slider"]'); Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(s, "0"); s.dispatchEvent(new Event("input", { bubbles: true })); s.dispatchEvent(new Event("change", { bubbles: true })); });
await p.waitForTimeout(600); await p.screenshot({ path: "/tmp/demo_th.png" });
await b.close();
