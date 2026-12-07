// Exercise the real library pagers in Chromium, including server-side redraws.
// LANRARAGI_INDEX_MODULE_PATH optionally substitutes a candidate module before deployment.
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { chromium } from "playwright-core";

const baseUrl = process.env.LANRARAGI_BASE_URL || "http://localhost:3000";
const candidatePath = process.env.LANRARAGI_INDEX_MODULE_PATH;
const version = JSON.parse(readFileSync(new URL("../../package.json", import.meta.url), "utf8")).version;
const chromePath = [process.env.CHROME_PATH, "/usr/bin/google-chrome", "/usr/bin/chromium",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"].filter(Boolean).find(existsSync);
assert.ok(chromePath, "Set CHROME_PATH to an installed Chrome/Chromium executable");
const candidate = candidatePath ? readFileSync(candidatePath, "utf8") : null;
const browser = await chromium.launch({ executablePath: chromePath, headless: true, args: ["--no-sandbox"] });
const results = [];

try {
    for (const width of [1280, 390]) {
        for (const mode of ["1", "0"]) {
            const context = await browser.newContext({ viewport: { width, height: 900 } });
            try {
                await context.addInitScript(({ mode, version }) => {
                    localStorage.indexViewMode = mode;
                    localStorage.carouselHidden = "1";
                    localStorage.lrrVersion = version;
                    localStorage.sawContextMenuToast = "true";
                }, { mode, version });
                if (candidate !== null) {
                    await context.route(/\/mod\/index_datatables\.js(?:\?.*)?$/, (route) =>
                        route.fulfill({ status: 200, contentType: "application/javascript", body: candidate }));
                }
                const page = await context.newPage();
                const errors = [];
                page.on("pageerror", (error) => errors.push(error.message));
                await page.goto(baseUrl, { waitUntil: "domcontentloaded" });
                const top = page.locator(".dataTables_wrapper > .top .dataTables_paginate");
                const bottom = page.locator(".dataTables_wrapper > .bottom .dataTables_paginate");
                await bottom.locator(".paginate_button.current").filter({ hasText: /^1$/ }).waitFor();
                assert.equal(await top.count(), 1, "One top pager");
                assert.equal(await bottom.count(), 1, "One bottom pager");
                assert.ok(await top.isVisible(), "Top pager is visible");
                assert.ok(await bottom.isVisible(), "Bottom pager is visible");
                const content = page.locator(mode === "1" ? "#thumbs_container" : "table.datatables");
                const contentBox = await content.boundingBox();
                const bottomBox = await bottom.boundingBox();
                assert.ok(contentBox?.height > 0, "Library content is visible");
                assert.ok(bottomBox.y >= contentBox.y + contentBox.height - 2, "Bottom pager follows library content");
                const secondPage = bottom.locator(".paginate_button").filter({ hasText: /^2$/ });
                assert.equal(await secondPage.count(), 1, "Library must contain at least two pages");
                const before = await page.evaluate(() => localStorage.currArchiveIds);
                await secondPage.scrollIntoViewIfNeeded();
                const geometry = () => content.evaluate((element) => {
                    const bounds = element.getBoundingClientRect();
                    return { top: bounds.top + window.scrollY, height: bounds.height,
                        firstId: element.querySelector(".context-menu")?.id };
                });
                const beforeGeometry = await geometry();
                const release = Promise.withResolvers();
                await page.route(/\/search\?/, async (route) => {
                    await release.promise;
                    await route.continue();
                }, { times: 1 });
                try {
                    await Promise.all([page.waitForRequest(/\/search\?/), secondPage.click()]);
                    await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(resolve)));
                    assert.deepEqual(await geometry(), beforeGeometry, "Pending search preserves the old grid geometry and rows");
                } finally {
                    release.resolve();
                }
                await page.waitForFunction(() => localStorage.currDatatablesPage === "2");
                assert.equal(await top.locator(".current").innerText(), "2", "Top pager follows bottom navigation");
                assert.equal(await bottom.locator(".current").innerText(), "2");
                assert.notEqual(await page.evaluate(() => localStorage.currArchiveIds), before, "Page content changes");
                await top.locator(".paginate_button").filter({ hasText: /^1$/ }).click();
                await page.waitForFunction(() => localStorage.currDatatablesPage === "1");
                assert.equal(await bottom.locator(".current").innerText(), "1", "Bottom pager follows top navigation");
                assert.equal(await page.evaluate(() => localStorage.currArchiveIds), before, "Returning restores first-page content");
                assert.deepEqual(errors, [], "No browser script errors");
                results.push({ width, mode: mode === "1" ? "thumbnail" : "compact", pendingGeometryStable: true, navigation: "1 → 2 → 1" });
            } finally {
                await context.close();
            }
        }
    }
} finally {
    await browser.close();
}
console.log(JSON.stringify({ candidate: candidate !== null, results }, null, 2));
