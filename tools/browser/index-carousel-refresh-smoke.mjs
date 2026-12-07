// Use the real index and Swiper with controlled, read-only search responses.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { chromium } from "playwright-core";
import { expect } from "@playwright/test";

const base = process.env.LANRARAGI_BASE_URL || "http://localhost:3000";
const { version } = JSON.parse(await readFile(new URL("../../package.json", import.meta.url), "utf8"));
const browser = await chromium.launch({
    headless: true, executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome",
});
const archive = (number) => ({
    arcid: number.toString(16).padStart(40, "0"), title: `Carousel fixture ${number}`,
    tags: "", pagecount: "1", progress: "0", isnew: "false",
});
const searchPattern = /\/api\/search\/random\?/;
const thumbnail = '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="120"><rect width="80" height="120" fill="green"/></svg>';

try {
    for (const width of [1280, 390]) {
        const page = await browser.newPage({ viewport: { width, height: 900 } });
        const errors = [];
        const gates = [];
        page.on("pageerror", (error) => errors.push(error.message));
        let next = { data: [archive(1)] };
        try {
            await page.addInitScript((currentVersion) => Object.assign(localStorage, {
                carouselHidden: "1", carouselOpen: "1", carouselType: "random",
                lrrVersion: currentVersion, sawContextMenuToast: "true",
            }), version);
            await page.route(/\/api\/(?:archives|tankoubons)\/[^/]+\/thumbnail\?/, (route) =>
                route.fulfill({ body: thumbnail, contentType: "image/svg+xml" }));
            await page.route(searchPattern, async (route) => {
                const request = next;
                request.started = true;
                const { gate, data, status = 200 } = request;
                await gate?.promise;
                await route.fulfill({ status, json: { data } });
            });
            await page.goto(base, { waitUntil: "domcontentloaded" });
            const carousel = page.locator(".index-carousel-container");
            const slide = carousel.locator(".swiper-wrapper > .swiper-slide");
            const reload = page.locator("#reload-carousel");
            await page.locator("#toggle-carousel-visibility").click();
            await expect(slide).toBeVisible();
            await expect(slide).toContainText("Carousel fixture 1");
            await expect(carousel).toHaveAttribute("aria-busy", "false");
            const height = (await carousel.boundingBox()).height;

            const beginRefresh = async (data, status) => {
                const gate = Promise.withResolvers();
                gates.push(gate);
                next = { gate, data, status };
                await Promise.all([page.waitForRequest(searchPattern), reload.press("Enter")]);
                await expect.poll(() => next.started).toBe(true);
                await expect(carousel).toHaveAttribute("aria-busy", "true");
                return gate.resolve;
            };

            const fail = await beginRefresh([], 503);
            await expect(slide).toBeVisible();
            await expect(carousel.locator("#carousel-loading")).toBeHidden();
            assert.equal((await carousel.boundingBox()).height, height);
            fail();
            await expect(carousel).toHaveAttribute("aria-busy", "false");
            await expect(slide).toContainText("Carousel fixture 1");

            const superseded = await beginRefresh([archive(2)]);
            const current = await beginRefresh([archive(3)]);
            await expect(slide).toContainText("Carousel fixture 1");
            current();
            await expect(slide).toContainText("Carousel fixture 3");
            const response = page.waitForResponse(searchPattern);
            superseded();
            await (await response).finished();
            await expect(slide).toContainText("Carousel fixture 3");

            const empty = await beginRefresh([]);
            empty();
            await expect(carousel.locator("#carousel-empty")).toBeVisible();
            await expect(slide).toHaveCount(0);
            await expect(carousel).toHaveAttribute("aria-busy", "false");
            assert.deepEqual(errors, []);
            console.log(`Carousel ${width}px: current slides survive delayed, failed and superseded requests`);
        } finally {
            for (const gate of gates) gate.resolve();
            await page.close();
        }
    }
} finally {
    await browser.close();
}
