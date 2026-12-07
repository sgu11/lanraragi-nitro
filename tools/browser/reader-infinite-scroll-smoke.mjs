// Real Chromium reader with synthetic pages; owner requests are GET-only.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { chromium } from "playwright-core";
import { expect } from "@playwright/test";

const owner = process.env.LRR_DEPLOY_BASE_URL;
assert.ok(owner, "LRR_DEPLOY_BASE_URL required");
const root = resolve(import.meta.dirname, "../..");
const archive = "e".repeat(40);
const total = 40;
const errors = [];
const receipts = [];
const server = createServer(async (req, res) => {
    const url = new URL(req.url, "http://fixture");
    const json = value => {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(value));
    };
    try {
        if (url.pathname === "/fixture/page") {
            res.setHeader("Content-Type", "image/svg+xml");
            return res.end('<svg xmlns="http://www.w3.org/2000/svg" width="600" height="800"><rect width="100%" height="100%" fill="#6699ee"/></svg>');
        }
        if (!["GET", "HEAD"].includes(req.method)) return json({ success: true });
        if (url.pathname.endsWith("/metadata")) return json({
            id: archive, title: "Infinite scroll fixture", pagecount: total,
            progress: 1, tags: "webtoon", summary: "", extension: "cbz",
        });
        if (url.pathname.endsWith("/files")) return json({
            pages: Array.from({ length: total }, (_, i) => `/fixture/page?path=${i}.svg`),
        });
        if (url.pathname.startsWith("/api/")) return json([]);
        const local = url.pathname.match(/^\/(js|css)\/(?:[^/]+\/)?(mod\/[^/]+\.js|[^/]+\.(?:js|css))$/);
        if (local && process.env.LRR_INFINITE_LIVE !== "1") {
            const bytes = await readFile(resolve(root, "public", local[1], local[2])).catch(() => null);
            if (bytes) {
                res.setHeader("Content-Type", local[1] === "js" ? "text/javascript" : "text/css");
                return res.end(bytes);
            }
        }
        if (!(url.pathname === "/reader" || /^\/(js|css|themes|images|webfonts|fonts|favicon)/.test(url.pathname))) {
            res.statusCode = 404;
            return res.end();
        }
        const upstream = await fetch(new URL(req.url, owner));
        res.statusCode = upstream.status;
        res.setHeader("Content-Type", upstream.headers.get("content-type") || "text/plain");
        res.end(Buffer.from(await upstream.arrayBuffer()));
    } catch (error) {
        errors.push(error.message);
        res.statusCode = 502;
        res.end("fixture unavailable");
    }
});
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
const browser = await chromium.launch({
    headless: true,
    ...(process.env.CHROME_PATH ? { executablePath: process.env.CHROME_PATH } : {}),
});
try {
    for (const mobile of [false, true]) {
        const context = await browser.newContext({
            hasTouch: true, isMobile: mobile,
            viewport: mobile ? { width: 390, height: 844 } : { width: 1000, height: 700 },
        });
        const page = await context.newPage();
        page.on("pageerror", error => errors.push(error.message));
        await page.addInitScript(preload => Object.assign(localStorage, {
            infiniteScroll: "true", ignoreProgress: "true", fitMode: "fit-width",
            showOverlayByDefault: "false", mobileFullscreen: "false", preloadCount: preload,
        }), mobile ? "8" : "0");
        await page.goto(`http://127.0.0.1:${server.address().port}/reader?id=${archive}`, { waitUntil: "networkidle" });
        await expect(page.locator("#display .reader-image")).toHaveCount(total);
        async function readyWindow(center) {
            await expect.poll(() => page.evaluate(({ center, total }) => {
                for (let i = Math.max(0, center - 4); i <= Math.min(total - 1, center + 8); i++) {
                    const img = document.getElementById(`page-${i}`);
                    if (!img?.getAttribute("src") || !img.complete || img.naturalWidth === 0) return false;
                }
                return true;
            }, { center, total })).toBe(true);
        }
        await readyWindow(0);
        // The eighth page is well beyond the browser lazy-load distance.
        assert.ok(await page.locator("#page-8").evaluate(img => img.getBoundingClientRect().top > innerHeight + 1200));
        await expect(page.locator("#page-8")).toHaveAttribute("loading", "eager");
        // Native scrolling only: jump ahead, reverse, then jump to the end.
        for (const center of [16, 24, 16, 39]) {
            await page.locator(`#page-${center}`).evaluate(img => img.scrollIntoView({ block: "center", behavior: "instant" }));
            try { await readyWindow(center); } catch (error) {
                console.error(JSON.stringify({ mobile, center, state: await page.locator("#display .reader-image").evaluateAll(imgs => imgs.map(img => ({ id: img.id, src: !!img.getAttribute("src"), ready: img.complete && img.naturalWidth > 0, top: img.getBoundingClientRect().top, bottom: img.getBoundingClientRect().bottom }))) }));
                throw error;
            }
            await expect.poll(() => page.locator("#display .reader-image[src]").count()).toBeLessThanOrEqual(13);
            receipts.push({ mobile, center, retained: await page.locator("#display .reader-image[src]").count() });
        }
        const evicted = await page.locator("#page-0").evaluate(img => ({ src: img.getAttribute("src"), height: img.getBoundingClientRect().height }));
        assert.equal(evicted.src, null);
        assert.ok(evicted.height > 100);
        await context.close();
    }
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({ success: true, live: process.env.LRR_INFINITE_LIVE === "1", receipts }));
} finally {
    await browser.close();
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
}
