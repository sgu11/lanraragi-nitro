// Real library cards, redraws and tooltip ownership in Chromium.
// Candidate modules can be substituted before deployment; backend access is GET-only.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { chromium } from "playwright-core";

const base = process.env.LANRARAGI_BASE_URL || "http://localhost:3000";
const candidate = process.env.LANRARAGI_THUMBNAIL_CANDIDATE === "1";
const version = JSON.parse(await readFile(new URL("../../package.json", import.meta.url), "utf8")).version;
const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROME_PATH,
    args: ["--disable-gpu"] });
const checks = [], contexts = [];
async function open(width, crop = true, mode = "1") {
    const context = await browser.newContext({ viewport: { width, height: 900 } });
    contexts.push(context);
    await context.addInitScript(({ crop, mode, version }) => {
        Object.assign(localStorage, { indexViewMode: mode, cropthumbs: String(crop),
            carouselHidden: "1", lrrVersion: version, sawContextMenuToast: "true" });
        window.thumbnailBlobs = { created: 0, revoked: 0 };
        const create = URL.createObjectURL.bind(URL), revoke = URL.revokeObjectURL.bind(URL);
        URL.createObjectURL = blob => { window.thumbnailBlobs.created++; return create(blob); };
        URL.revokeObjectURL = url => { window.thumbnailBlobs.revoked++; revoke(url); };
    }, { crop, mode, version });
    if (candidate) for (const module of ["common", "index_datatables"]) {
        const body = await readFile(new URL(`../../public/js/mod/${module}.js`, import.meta.url), "utf8");
        await context.route(new RegExp(`/mod/${module}\\.js(?:\\?.*)?$`), route =>
            route.fulfill({ status: 200, contentType: "text/javascript", body }));
    }
    const page = await context.newPage();
    page.errors = [];
    page.on("pageerror", error => page.errors.push(error.message));
    await page.goto(base, { waitUntil: "domcontentloaded" });
    await page.waitForFunction(() => localStorage.currArchiveIds && document.querySelector(".dataTables_wrapper"));
    return page;
}
async function visibleCardsReady(page) {
    await page.waitForFunction(() => {
        const cards = [...document.querySelectorAll("#thumbs_container .id3")].filter(card => {
            const r = card.getBoundingClientRect(); return r.width > 0 && r.bottom > 0 && r.top < innerHeight;
        });
        return cards.length > 0 && cards.every(card => {
            const image = card.querySelector("img[data-thumbnail-src]");
            return image?.complete && image.naturalWidth > 0 && !card.querySelector(".ttspinner");
        });
    }, null, { timeout: 30000 });
}
try {
    for (const width of [1280, 390]) for (const crop of [true, false]) {
        const page = await open(width, crop);
        await visibleCardsReady(page);
        await page.locator("#thumbs_container .id1").last().scrollIntoViewIfNeeded();
        await visibleCardsReady(page);
        const before = await page.evaluate(() => localStorage.currArchiveIds);
        const pager = page.locator(".dataTables_wrapper > .top .dataTables_paginate");
        await pager.locator(".paginate_button").filter({ hasText: /^2$/ }).click();
        await page.waitForFunction(() => localStorage.currDatatablesPage === "2");
        await visibleCardsReady(page);
        await pager.locator(".paginate_button").filter({ hasText: /^1$/ }).click();
        await page.waitForFunction(() => localStorage.currDatatablesPage === "1");
        await visibleCardsReady(page);
        assert.equal(await page.evaluate(() => localStorage.currArchiveIds), before);
        assert.ok(await page.evaluate(() => window.thumbnailBlobs.revoked > 0), "Redraw releases Blob ownership");
        assert.deepEqual(page.errors, []);
        checks.push({ width, crop, library: "automatic decode, scroll, 1 -> 2 -> 1, Blob release" });
        await page.context().close();
    }
    for (const width of [1280, 390]) {
        const page = await open(width, true, "0");
        const title = page.locator("table.datatables tbody td.title a[href*='/reader?id=']").first();
        await title.hover();
        await page.waitForFunction(() => [...document.querySelectorAll(".tippy-box .lazy-tooltip-thumbnail")]
            .some(image => image.complete && image.naturalWidth > 0 && image.src.startsWith("blob:")));
        await title.evaluate(element => element._tippy.hide());
        await page.waitForFunction(() => !document.querySelector(".tippy-box .lazy-tooltip-thumbnail"));
        await page.waitForFunction(() => window.thumbnailBlobs.revoked > 0);
        await title.evaluate(element => element._tippy.show());
        await page.waitForFunction(() => [...document.querySelectorAll(".tippy-box .lazy-tooltip-thumbnail")]
            .some(image => image.complete && image.naturalWidth > 0 && image.src.startsWith("blob:")));
        assert.deepEqual(page.errors, []);
        checks.push({ width, tooltip: "mount -> hide -> remount decode" });
        await page.context().close();
    }
    const page = await open(1280);
    await visibleCardsReady(page);
    const started = [], failed = [];
    const id = number => "f".repeat(39) + number;
    const fixture = /\/api\/archives\/f{39}[1-9]\/thumbnail/;
    const good = '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="60"><rect width="40" height="60" fill="green"/></svg>';
    let retry = 0;
    page.on("requestfailed", request => { if (fixture.test(request.url())) failed.push(request.url()); });
    await page.route(fixture, async route => {
        const number = Number(new URL(route.request().url()).pathname.match(/f{39}([1-9])/)[1]);
        started.push(number);
        if (number <= 4) return; // Controlled requests with no response headers.
        if (number === 7 && retry++ < 2) return route.fulfill({ status: 202, contentType: "application/json", body: "{}" });
        if (number === 8) return route.fulfill({ status: 200, contentType: "image/jpeg", body: "invalid image bytes" });
        if (number === 9) return route.fulfill({ status: 202, contentType: "application/json", body: '{"job":7777777}' });
        await route.fulfill({ status: 200, contentType: "image/svg+xml", body: good });
    });
    await page.route("**/api/minion/7777777", route => route.fulfill({ status: 200,
        contentType: "application/json", body: '{"state":"failed"}' }));
    await page.clock.install();
    await page.evaluate(async ids => {
        const common = await import("lrr-common");
        for (const id of ids) {
            const image = document.createElement("img"); image.id = `fixture-${id.slice(-1)}`;
            const owner = document.createElement("div"); owner.className = "id3 quick-thumbnail";
            const spinner = document.createElement("i"); spinner.className = "ttspinner";
            owner.append(image, spinner); document.body.append(owner);
            common.loadThumbnail(image, new common.ApiURL(`/api/archives/${id}/thumbnail`));
        }
    }, [1, 2, 3, 4, 5, 6].map(id));
    await page.waitForTimeout(100);
    assert.deepEqual(started, [1, 2, 3, 4], "Four workers bound stalled network requests");
    await page.evaluate(() => { document.getElementById("fixture-1").remove(); document.getElementById("fixture-5").remove(); });
    await page.waitForFunction(() => document.getElementById("fixture-6")?.naturalWidth > 0);
    assert.ok(failed.length > 0, "Detached active request is aborted");
    assert.ok(!started.includes(5), "Detached queued image never requests data");
    await page.clock.fastForward(120001);
    await page.waitForFunction(() => [2, 3, 4].every(number => {
        const image = document.getElementById(`fixture-${number}`);
        return image?.src.endsWith("/img/noThumb.png") && image.complete && image.naturalWidth > 0;
    }));
    await page.clock.resume();
    await page.evaluate(async ids => {
        const common = await import("lrr-common");
        for (const id of ids) {
            const image = document.createElement("img"); image.id = `fixture-${id.slice(-1)}`;
            const owner = document.createElement("div"); owner.className = "id3 quick-thumbnail";
            const spinner = document.createElement("i"); spinner.className = "ttspinner";
            owner.append(image, spinner); document.body.append(owner);
            common.loadThumbnail(image, new common.ApiURL(`/api/archives/${id}/thumbnail`));
        }
    }, [7, 8, 9].map(id));
    await page.waitForFunction(() => [7, 8, 9].every(number => {
        const image = document.getElementById(`fixture-${number}`);
        return image?.complete && image.naturalWidth > 0
            && (number === 7 ? image.src.startsWith("blob:") : image.src.endsWith("/img/noThumb.png"))
            && !image.closest(".id3")?.querySelector(".ttspinner");
    }));
    assert.deepEqual(page.errors, []);
    checks.push({ failures: "202 retry, corrupt image, failed job, stalled response timeout, active/queued detach" });
    console.log(JSON.stringify({ success: true, candidate, checks }, null, 2));
} finally {
    await Promise.allSettled(contexts.map(context => context.close()));
    await browser.close();
}
