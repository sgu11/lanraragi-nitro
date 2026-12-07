// Exercise the real batch UI with isolated, delayed API responses.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { chromium } from "playwright-core";
import { expect } from "@playwright/test";

const owner = process.env.LRR_DEPLOY_BASE_URL;
assert.ok(owner, "LRR_DEPLOY_BASE_URL required");
const id = n => n.toString(16).padStart(40, "0");
const requests = [];
let mode = "full";
let release;
let gate = new Promise(resolveGate => { release = resolveGate; });
const server = createServer(async (req, res) => {
    const url = new URL(req.url, "http://fixture");
    const json = (value, status = 200) => { res.writeHead(status, { "Content-Type": "application/json" }); res.end(JSON.stringify(value)); };
    try {
        if (url.pathname.startsWith("/api/")) {
            requests.push(url.pathname);
            if (url.pathname === "/api/archives") {
                await gate;
                return mode === "full-error" ? json({ error: "fixture error" }, 503)
                    : json([{ arcid: id(1), title: "One" }, { arcid: id(2), title: "Two" }]);
            }
            if (url.pathname === "/api/archives/untagged") return json(mode === "failure" ? { error: "fixture error" } : [id(2)], mode === "failure" ? 500 : 200);
            if (url.pathname === "/api/tankoubons/TANK_1") { await gate; return json({ archives: [id(1), id(2), id(2)] }); }
            if (url.pathname === `/api/archives/${id(1)}/metadata`) return json({ arcid: id(1), title: "One" });
            if (url.pathname === `/api/archives/${id(2)}/metadata`) return json({ arcid: id(2), title: "Two" });
            return json([]);
        }
        if (url.pathname.endsWith("/mod/batch-archive-loader.js") && process.env.LRR_BATCH_LIVE !== "1") {
            res.setHeader("Content-Type", "text/javascript");
            return res.end(await readFile(resolve("public/js/mod/batch-archive-loader.js")));
        }
        if (req.method !== "GET" || !(url.pathname === "/batch" || /^\/(js|css|themes|images|fonts|webfonts|favicon)/.test(url.pathname))) {
            res.writeHead(404); return res.end();
        }
        const upstream = await fetch(new URL(req.url, owner));
        res.writeHead(upstream.status, { "Content-Type": upstream.headers.get("content-type") || "application/octet-stream" });
        res.end(Buffer.from(await upstream.arrayBuffer()));
    } catch (error) { res.writeHead(502); res.end(error.message); }
});
await new Promise(resolveServer => server.listen(0, "127.0.0.1", resolveServer));
const base = `http://127.0.0.1:${server.address().port}`;
const browser = await chromium.launch({ executablePath: process.env.CHROME_PATH || "/usr/bin/google-chrome", headless: true, args: ["--no-sandbox"] });
try {
    const page = await browser.newPage();
    await page.goto(`${base}/batch`, { waitUntil: "domcontentloaded" });
    await expect.poll(() => requests.includes("/api/archives") && requests.includes("/api/archives/untagged")).toBe(true);
    release();
    await expect(page.locator("#archivelist li")).toHaveCount(2);
    await expect(page.locator(`[id="${id(2)}"]`)).toBeChecked();
    await expect(page.locator(`[id="${id(1)}"]`)).not.toBeChecked();

    requests.length = 0;
    gate = new Promise(resolveGate => { release = resolveGate; });
    await page.evaluate(selection => localStorage.setItem("msmSelection", JSON.stringify(selection)), ["TANK_1", id(1)]);
    await page.reload({ waitUntil: "domcontentloaded" });
    await expect.poll(() => requests.includes("/api/tankoubons/TANK_1") && requests.includes(`/api/archives/${id(1)}/metadata`)).toBe(true);
    release();
    await expect(page.locator("#archivelist li")).toHaveCount(2);
    await expect(page.locator(`[id="${id(1)}"]`)).toBeChecked();
    await expect(page.locator(`[id="${id(2)}"]`)).toBeChecked();
    assert.equal(requests.filter(path => path === `/api/archives/${id(1)}/metadata`).length, 1);
    assert.equal(requests.filter(path => path === `/api/archives/${id(2)}/metadata`).length, 1);

    requests.length = 0;
    gate = new Promise(resolveGate => { release = resolveGate; });
    mode = "full-error";
    await page.locator("#batch-reset-selection").click();
    await expect.poll(() => requests.includes("/api/archives")).toBe(true);
    await expect(page.locator("#arclist-container")).toBeVisible();
    await expect(page.locator("#arclist-container")).toHaveAttribute("inert", "");
    await expect(page.locator("#arclist-container")).toHaveAttribute("aria-busy", "true");
    await expect(page.locator("#archivelist li")).toHaveCount(2);
    await expect(page.locator("#start-batch")).toBeDisabled();
    release();
    await expect(page.locator("#arclist-container")).toHaveAttribute("aria-busy", "false");
    await expect(page.locator("#arclist-container")).toHaveAttribute("inert", "");
    await expect(page.locator("#batch-reset-selection")).toBeEnabled();
    await expect(page.locator(`[id="${id(1)}"]`)).toBeChecked();

    mode = "failure";
    await page.locator("#batch-reset-selection").click();
    await expect(page.locator("#archivelist li")).toHaveCount(2);
    await expect(page.locator(`[id="${id(1)}"]`)).not.toBeChecked();
    await expect(page.locator(`[id="${id(2)}"]`)).not.toBeChecked();
    await expect(page.locator("#loading-placeholder")).toBeHidden();
    await expect(page.locator("#start-batch")).toBeEnabled();
    assert.equal(await page.evaluate(() => localStorage.getItem("msmSelection")), null);
    console.log("Batch UI: concurrent requests, stable pending content, failed reload, and retry passed");
} finally {
    release();
    await browser.close();
    await new Promise(resolveServer => server.close(resolveServer));
}
