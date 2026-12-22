import { chromium } from "playwright-core";
const b = await chromium.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
for (const url of process.argv.slice(2)) {
  const p = await b.newPage({ viewport: { width: 1600, height: 1000 } });
  await p.goto(url, { waitUntil: "networkidle", timeout: 60000 }).catch(() => {});
  const info = await p.evaluate(() => ({
    ranges: [...document.querySelectorAll('input[type=range]')].map(e => ({ id: e.id, tid: e.dataset.testid, aria: e.getAttribute('aria-label'), min: e.min, max: e.max, val: e.value, y: Math.round(e.getBoundingClientRect().top) })),
    buttons: [...document.querySelectorAll('button')].map(e => e.textContent.trim().slice(0, 30)).slice(0, 30),
    imgs: document.querySelectorAll('img').length,
    gridTop: Math.round((document.querySelector('img')?.getBoundingClientRect().top) ?? -1),
    h: document.documentElement.scrollHeight,
  }));
  console.log(url, JSON.stringify(info));
}
await b.close();
