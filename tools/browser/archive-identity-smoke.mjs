// Disposable native app + Redis; never operates on a configured production URL.
// Exercises uploads, prefix collisions, filewatcher rescans and reader deletion.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { chmod, copyFile, mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";

const repo = fileURLToPath(new URL("../../", import.meta.url));
const root = await mkdtemp(path.join(os.tmpdir(), "lrr-archive-identity-"));
for (const dir of ["content", "thumb", "temp", "log", "fixtures"]) await mkdir(path.join(root, dir));
async function port() {
    const server = net.createServer();
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const result = server.address().port;
    await new Promise((resolve) => server.close(resolve));
    return result;
}
const redisPort = await port();
const appPort = await port();
const base = `http://127.0.0.1:${appPort}`;
const env = { ...process.env, LRR_REDIS_ADDRESS: `127.0.0.1:${redisPort}`,
    LRR_NETWORK: base, LRR_DATA_DIRECTORY: path.join(root, "content"),
    LRR_THUMB_DIRECTORY: path.join(root, "thumb"), LRR_TEMP_DIRECTORY: path.join(root, "temp"),
    LRR_LOG_DIRECTORY: path.join(root, "log"), LRR_DEDUP_AUTO_SIGNALS: "none", LRR_WORKERS: "2" };
function command(program, args, options = {}) {
    const result = spawnSync(program, args, { cwd: repo, env, encoding: "utf8", ...options });
    assert.equal(result.status, 0, `${program}: ${result.stderr || result.stdout}`);
    return result.stdout.trim();
}
function redis(db, ...args) {
    return command("redis-cli", ["--raw", "-h", "127.0.0.1", "-p", `${redisPort}`, "-n", `${db}`, ...args]);
}
async function until(probe, label, timeout = 90_000) {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
        if (await probe()) return;
        await new Promise((resolve) => setTimeout(resolve, 200));
    }
    throw new Error(`Timed out: ${label}`);
}
async function api(route, options) {
    const response = await fetch(`${base}/api${route}`, options);
    return { status: response.status, body: await response.json() };
}
const children = [];
function start(program, args) {
    const child = spawn(program, args, { cwd: repo, env, detached: true, stdio: ["ignore", "pipe", "pipe"] });
    const lines = [];
    child.stdout.on("data", (chunk) => lines.push(chunk.toString()));
    child.stderr.on("data", (chunk) => lines.push(chunk.toString()));
    children.push({ child, lines });
    return child;
}
let browser;
const results = [];
try {
    // STORE archives share >512,000 bytes but differ by page count or tail bytes.
    command("python3", ["-", path.join(root, "fixtures")], { input: `
import pathlib,random,struct,sys,zlib,zipfile
root=pathlib.Path(sys.argv[1]); random.seed(42)
def png(seed):
 r=random.Random(seed); w,h=600,400
 raw=b''.join(b'\\0'+r.randbytes(w*3) for _ in range(h))
 def chunk(t,b):return struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b)&0xffffffff)
 return b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw,0))+chunk(b'IEND',b'')
pages=[png(i) for i in range(7)]
for name,seq in [('a',[0,1]),('b',[0,1,2]),('c',[0,1,3]),('d',[0,1,2,3]),('e',[4,5]),('f',[4,5,6])]:
 with zipfile.ZipFile(root/(name+'.zip'),'w',compression=zipfile.ZIP_STORED) as z:
  for i,p in enumerate(seq):
   info=zipfile.ZipInfo(str(i+1).zfill(3)+'.png',(2026,1,1,0,0,0)); z.writestr(info,pages[p])
` });
    const fixtures = await Promise.all(["a", "b", "c", "d", "e", "f"].map((name) => readFile(path.join(root, "fixtures", `${name}.zip`))));
    const prefixes = fixtures.map((bytes) => createHash("sha1").update(bytes.subarray(0, 512000)).digest("hex"));
    assert.equal(new Set(prefixes.slice(0, 4)).size, 1);
    assert.equal(prefixes[4], prefixes[5]);
    assert.notEqual(prefixes[4], prefixes[0]);
    assert.equal(fixtures[1].length, fixtures[2].length, "same-size different-content fixture");
    start("redis-server", ["--port", `${redisPort}`, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--dir", root]);
    await until(() => {
        const probe = spawnSync("redis-cli", ["-p", `${redisPort}`, "PING"], { encoding: "utf8" });
        return probe.stdout.trim() === "PONG";
    }, "isolated Redis");
    redis(2, "HSET", "LRR_CONFIG", "htmltitle", "Identity E2E", "enablepass", "0", "replacedupe", "0");
    start("perl", ["script/launcher.pl", "-f", "script/lanraragi"]);
    await until(async () => {
        try { return (await fetch(base)).ok; } catch { return false; }
    }, "isolated app");
    async function upload(index, filename = "fixture.zip") {
        const form = new FormData();
        form.set("file", new Blob([fixtures[index]]), filename);
        form.set("title", `Identity fixture ${index}`);
        form.set("tags", "artist:identity-e2e");
        return api("/archives/upload", { method: "PUT", body: form });
    }
    const uploads = [];
    for (let i = 0; i < 3; i++) {
        const response = await upload(i);
        assert.equal(response.status, 200, JSON.stringify(response));
        uploads.push(response.body.id);
    }
    assert.equal(uploads[0], prefixes[0], "original prefix ID retained");
    assert.equal(new Set(uploads).size, 3, "different page sets have separate IDs");
    assert.deepEqual(await Promise.all(uploads.map(async (id) => (await api(`/archives/${id}/metadata`)).body.pagecount)), [2, 3, 3]);
    const duplicate = await upload(0, "renamed.zip");
    assert.equal(duplicate.status, 409);
    assert.equal(duplicate.body.id, uploads[0], "byte-identical upload is a verified duplicate");
    redis(2, "HSET", "LRR_CONFIG", "replacedupe", "1");
    const extraPages = await upload(3);
    assert.equal(extraPages.status, 200, JSON.stringify(extraPages));
    assert.ok(!uploads.includes(extraPages.body.id), "replacement mode also separates different contents");
    assert.equal((await api(`/archives/${uploads[0]}/metadata`)).body.pagecount, 2);
    assert.equal((await api(`/archives/${extraPages.body.id}/metadata`)).body.pagecount, 4);
    redis(2, "HSET", "LRR_CONFIG", "replacedupe", "0");
    results.push("same-name uploads split different page counts and same-size tail differences; exact copy stays duplicate");
    const concurrent = await Promise.all([4, 5].map((index) => upload(index, `concurrent-${index}.zip`)));
    for (let i = 0; i < concurrent.length; i++) {
        assert.ok([200, 503].includes(concurrent[i].status), `competing new contents never report a false duplicate: ${JSON.stringify(concurrent[i])}`);
        if (concurrent[i].status === 503) concurrent[i] = await upload(i + 4, `concurrent-${i + 4}.zip`);
        assert.equal(concurrent[i].status, 200, JSON.stringify(concurrent[i]));
    }
    assert.notEqual(concurrent[0].body.id, concurrent[1].body.id);
    results.push("concurrent prefix collisions register both versions, with safe retry when needed");

    // Simulate an old alias mapping. A real watcher restart must split it while
    // preserving the original metadata and content; no mocked model calls.
    const legacy = path.join(root, "content", "legacy-shadow.cbz");
    await copyFile(path.join(root, "fixtures", "b.zip"), legacy);
    redis(2, "HSET", "LRR_FILEMAP", legacy, uploads[0]);
    const originalFile = redis(0, "HGET", uploads[0], "file");
    assert.equal((await api("/shinobu/restart", { method: "POST" })).body.success, 1);
    await until(() => {
        const id = redis(2, "HGET", "LRR_FILEMAP", legacy);
        return id && id !== uploads[0] && redis(0, "HGET", id, "file") === legacy;
    }, "legacy shadow separate visible entry");
    assert.equal(redis(0, "HGET", uploads[0], "file"), originalFile);
    assert.equal(redis(0, "HGET", uploads[0], "title"), "Identity fixture 0");
    await until(async () => ((await readFile(path.join(root, "log", "shinobu.log"), "utf8")).match(/dutifully watching/g) || []).length >= 2,
        "watcher ready after rescan");
    results.push("watcher separates legacy alias without changing original ID/title/file");

    // An identical physical alias remains after deleting the selected file.
    const copy = path.join(root, "content", "같은 파일.cbz");
    await copyFile(path.join(root, "fixtures", "a.zip"), copy);
    await until(() => {
        const id = redis(2, "HGET", "LRR_FILEMAP", copy);
        return id && id !== uploads[0] && redis(0, "HGET", id, "file") === copy;
    }, "identical copy has its own visible entry");
    await until(() => redis(2, "HEXISTS", "LRR_FILEMAP_PENDING", copy) === "0", "copy committed");
    assert.equal(redis(0, "HGET", uploads[0], "file"), originalFile, "copy does not steal selected path");
    const copyId = redis(2, "HGET", "LRR_FILEMAP", copy);
    assert.equal((await api(`/archives/${copyId}/metadata`)).status, 200);
    results.push("identical physical copies have separate visible entries");
    assert.equal((await api(`/archives/${copyId}`, { method: "DELETE" })).body.success, 1);
    assert.equal((await api("/shinobu/stop", { method: "POST" })).body.success, 1);
    // Recreate an old shared-ID mapping to verify deletion before a rescan.
    await copyFile(path.join(root, "fixtures", "a.zip"), copy);
    redis(2, "HSET", "LRR_FILEMAP", copy, uploads[0]);
    await chmod(path.join(root, "content"), 0o500);
    try {
        const failed = await api(`/archives/${uploads[0]}`, { method: "DELETE" });
        assert.equal(failed.body.success, 0, JSON.stringify(failed));
        assert.equal(redis(0, "HGET", uploads[0], "file"), originalFile);
        assert.ok(existsSync(originalFile));
    } finally { await chmod(path.join(root, "content"), 0o700); }
    results.push("unlink failure preserves file, metadata and indexes");

    const chrome = [process.env.CHROME_PATH, "/usr/bin/google-chrome", "/usr/bin/chromium"].filter(Boolean).find(existsSync);
    assert.ok(chrome, "Set CHROME_PATH to installed Chromium");
    browser = await chromium.launch({ executablePath: chrome, headless: true, args: ["--no-sandbox"], ignoreDefaultArgs: ["--disable-back-forward-cache"] });
    const page = await browser.newPage();
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    await page.goto(`${base}/reader?id=${uploads[0]}`);
    await page.waitForFunction(() => [...document.querySelectorAll("img.reader-image")].some((img) => img.complete && img.naturalWidth > 0));
    await page.locator(".toggle-archive-overlay").first().click();
    const fields = ["title", "tags", "summary", "progress", "isnew", "lastreadtime"];
    await page.waitForTimeout(1000);
    const before = fields.map((field) => redis(0, "HGET", uploads[0], field));
    await page.locator("#delete-archive").click();
    await page.locator(".swal2-confirm").click();
    await until(() => !existsSync(originalFile) && redis(0, "HGET", uploads[0], "file") === copy, "reader delete retains remaining copy");
    assert.deepEqual(fields.map((field) => redis(0, "HGET", uploads[0], field)), before);
    assert.equal(redis(2, "HEXISTS", "LRR_FILEMAP", originalFile), "0");
    await page.goto(`${base}/reader?id=${uploads[0]}`);
    await page.waitForFunction(() => [...document.querySelectorAll("img.reader-image")].some((img) => img.complete && img.naturalWidth > 0));
    await page.locator("img.reader-image").first().evaluate((img) => img.decode());
    assert.deepEqual(errors, []);
    results.push("reader delete switches to Unicode copy; human metadata and decoded pages survive");
    const last = await api(`/archives/${uploads[0]}`, { method: "DELETE" });
    assert.equal(last.body.success, 1);
    assert.equal(redis(0, "EXISTS", uploads[0]), "0");
    assert.equal(redis(2, "HEXISTS", "LRR_FILEMAP", copy), "0");
    assert.ok(!existsSync(copy));
    // A separated variant remains a duplicate even after the prefix archive is gone.
    const duplicateVariant = await upload(1);
    assert.equal(duplicateVariant.status, 409);
    assert.equal(duplicateVariant.body.id, uploads[1]);
    assert.equal((await api("/shinobu/restart", { method: "POST" })).body.success, 1);
    await until(async () => (await api("/shinobu")).body.is_alive === 1, "watcher alive after final delete");
    assert.equal(redis(0, "EXISTS", uploads[1]), "1");
    assert.equal(redis(0, "EXISTS", uploads[2]), "1");
    results.push("last-copy deletion removes hash and mapping; other variants survive and remain deduplicated");

    // Keep a library tab open while deleting from a separate reader tab, then
    // exercise the same-tab history path. These deletes use only this fixture.
    const context = await browser.newContext();
    if (process.env.LRR_IDENTITY_LIVE_ASSETS) {
        await context.route(/\/mod\/(common|index_datatables|reader_common)\.js(?:\?.*)?$/, async route => {
            const url = new URL(route.request().url());
            const response = await fetch(new URL(url.pathname + url.search, process.env.LRR_IDENTITY_LIVE_ASSETS));
            assert.ok(response.ok, `live asset ${url.pathname}: ${response.status}`);
            await route.fulfill({ status: 200, contentType: "text/javascript", body: await response.text() });
        });
    }
    await context.addInitScript(() => {
        if (!sessionStorage.fixtureSettings) {
            localStorage.indexViewMode = "1";
            localStorage.carouselHidden = "1";
            sessionStorage.fixtureSettings = "1";
        }
        window.addEventListener("pageshow", event => { sessionStorage.fixtureRestored = String(event.persisted); });
    });
    const library = await context.newPage();
    const cdp = await context.newCDPSession(library);
    const cacheMisses = [];
    await cdp.send("Page.enable");
    cdp.on("Page.backForwardCacheNotUsed", event => cacheMisses.push(event.notRestoredExplanations));
    await library.goto(base);
    const archiveLink = (id) => library.locator(`#thumbs_container a[href*="/reader?id=${id}"]`).first();
    await archiveLink(uploads[1]).waitFor();
    await archiveLink(uploads[2]).waitFor();
    await library.evaluate(() => {
        document.getElementById("overlay-shade").style.display = "none";
        const overlay = document.getElementById("updateOverlay");
        if (overlay) overlay.style.display = "none";
    });
    await library.evaluate(() => { window.fixtureLibraryInstance = "retained"; });
    const reader = await context.newPage();
    await reader.goto(`${base}/reader?id=${uploads[1]}`);
    await reader.waitForFunction(() => [...document.querySelectorAll("img.reader-image")].some((img) => img.complete && img.naturalWidth > 0));
    const signalBeforeFailure = await reader.evaluate(() => localStorage.getItem("lrr-library-change:"));
    const deleteUrl = `**/api/archives/${uploads[1]}`;
    await reader.route(deleteUrl, route => route.fulfill({ status: 200, json: { success: 0 } }));
    await reader.keyboard.press("Delete");
    const failedResponse = reader.waitForResponse(response => response.request().method() === "DELETE" && response.url().endsWith(`/api/archives/${uploads[1]}`));
    await reader.locator(".swal2-confirm").click();
    await failedResponse;
    await reader.waitForTimeout(500);
    assert.equal(await reader.evaluate(() => localStorage.getItem("lrr-library-change:")), signalBeforeFailure, "failed deletion sends no refresh signal");
    assert.equal(redis(0, "EXISTS", uploads[1]), "1", "failed deletion preserves archive");
    assert.equal(await archiveLink(uploads[1]).count(), 1, "failed deletion leaves the library unchanged");
    await reader.unroute(deleteUrl);
    await reader.keyboard.press("Delete");
    await reader.locator(".swal2-confirm").click();
    await until(() => redis(0, "EXISTS", uploads[1]) === "0", "reader delete completed");
    await until(async () => await archiveLink(uploads[1]).count() === 0, "other library tab refreshed");
    assert.equal(await archiveLink(uploads[2]).count(), 1, "other archives remain visible");
    assert.equal(await library.evaluate(() => window.fixtureLibraryInstance), "retained", "library was updated without a page reload");
    await reader.close();

    const visibleIds = await library.evaluate(() => JSON.parse(localStorage.currArchiveIds));
    assert.ok(visibleIds.length > 1, "history fixture has a next archive");
    const sameTabId = visibleIds[0];
    await library.waitForLoadState("networkidle");
    // Avoid pointer-intent image prefetch here: its multi-megabyte fixture can
    // exceed Chromium's buffer for a page entering the back-forward cache.
    await archiveLink(sameTabId).evaluate(link => link.click());
    await library.waitForURL(`**/reader?id=${sameTabId}*`);
    await library.waitForFunction(() => [...document.querySelectorAll("img.reader-image")].some((img) => img.complete && img.naturalWidth > 0));
    await library.keyboard.press("Delete");
    await library.locator(".swal2-confirm").click();
    await until(() => redis(0, "EXISTS", sameTabId) === "0", "same-tab reader delete completed");
    await library.waitForURL(url => url.pathname.endsWith("/reader") && !url.search.includes(sameTabId));
    await library.waitForLoadState("domcontentloaded");
    await library.waitForFunction(() => [...document.querySelectorAll("img.reader-image")].some(img => img.complete && img.naturalWidth > 0));
    const backUrls = [];
    for (let step = 0; step < 4 && new URL(library.url()).pathname.endsWith("/reader"); step++) {
        await library.goBack({ waitUntil: "commit" });
        backUrls.push(library.url());
    }
    assert.ok(!new URL(library.url()).pathname.endsWith("/reader"), `history returns to library: ${backUrls.join(", ")}`);
    await until(async () => await archiveLink(sameTabId).count() === 0, "returned library excludes deleted archive");
    assert.equal(await library.evaluate(() => sessionStorage.fixtureRestored), "true", `history restores the cached library: ${JSON.stringify(cacheMisses)}`);
    assert.equal(await library.evaluate(() => window.fixtureLibraryInstance), "retained", "cached library was refreshed in place");
    await context.close();
    results.push("Delete key refreshes another library tab and same-tab return; failed delete leaves the list intact");
    console.log(JSON.stringify({ success: true, checks: results, evidence: root }, null, 2));
} finally {
    if (browser) await browser.close();
    // Shinobu starts its own process group; stop it before the launcher so it
    // cannot outlive the isolated fixture or keep its output pipes open.
    try { await fetch(`${base}/api/shinobu/stop`, { method: "POST", signal: AbortSignal.timeout(3000) }); } catch { /* App may already have stopped. */ }
    for (const { child } of children.reverse()) {
        try { process.kill(-child.pid, "SIGTERM"); } catch { /* Already stopped. */ }
    }
    for (let i = 0; i < children.length; i++) {
        await writeFile(path.join(root, `process-${i}.log`), children[i].lines.join(""));
    }
    console.error(`Isolated evidence: ${root}`);
}
