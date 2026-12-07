// Disposable app/Redis/Chromium coverage for the upstream sync's user flows.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdtemp, mkdir, readFile, writeFile } from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";

const repo = fileURLToPath(new URL("../../", import.meta.url));
const root = await mkdtemp(path.join(os.tmpdir(), "lrr-upstream-sync-"));
for (const dir of ["content", "thumb", "temp", "log", "fixtures"]) await mkdir(path.join(root, dir));
const children = [];
const checks = [];
const run = randomUUID();

async function freePort() {
    const socket = net.createServer();
    await new Promise((resolve) => socket.listen(0, "127.0.0.1", resolve));
    const port = socket.address().port;
    await new Promise((resolve) => socket.close(resolve));
    return port;
}

const redisPort = await freePort();
const base = `http://127.0.0.1:${await freePort()}`;
const env = { ...process.env, LRR_REDIS_ADDRESS: `127.0.0.1:${redisPort}`, LRR_NETWORK: base,
    LRR_DATA_DIRECTORY: path.join(root, "content"), LRR_THUMB_DIRECTORY: path.join(root, "thumb"),
    LRR_TEMP_DIRECTORY: path.join(root, "temp"), LRR_LOG_DIRECTORY: path.join(root, "log"),
    LRR_DEDUP_AUTO_SIGNALS: "none", LRR_WORKERS: "2" };

function command(program, args, options = {}) {
    const result = spawnSync(program, args, { cwd: repo, env, encoding: "utf8", ...options });
    assert.equal(result.status, 0, `${program}: ${result.stderr || result.stdout}`);
    return result.stdout.trim();
}

function redis(db, ...args) {
    return command("redis-cli", ["--raw", "-p", `${redisPort}`, "-n", `${db}`, ...args]);
}

function start(program, args) {
    const log = [];
    const child = spawn(program, args, { cwd: repo, env, detached: true, stdio: ["ignore", "pipe", "pipe"] });
    child.stdout.on("data", (chunk) => log.push(chunk.toString()));
    child.stderr.on("data", (chunk) => log.push(chunk.toString()));
    children.push({ child, log });
}

async function until(probe, description, timeout = 90000) {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
        if (await probe()) return;
        for (const { child, log } of children) if (child.exitCode !== null) throw new Error(log.join(""));
        await new Promise((resolve) => setTimeout(resolve, 150));
    }
    throw new Error(`Timed out: ${description}`);
}

async function api(route, options = {}) {
    const response = await fetch(`${base}/api${route}`, options);
    return { status: response.status, body: await response.json() };
}

function pageNames(result) {
    return result.pages.map((source) => new URL(source, base).searchParams.get("path"));
}

let browser;
try {
    command("python3", ["-", path.join(root, "fixtures")], { input: `
import hashlib,json,pathlib,random,struct,sys,zlib,zipfile
root=pathlib.Path(sys.argv[1])
def png(seed):
 rng=random.Random(seed); w,h=80,120
 raw=b''.join(b'\\0'+rng.randbytes(w*3) for _ in range(h))
 def chunk(t,b): return struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b)&0xffffffff)
 return b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b'')
for number,name in enumerate(['legacy','normal','validated','later','unicode']):
 middle='페이지/제외.png' if name == 'unicode' else 'thumb.png'
 entries=[('001.png',png(number*10)),(middle,png(number*10+1)),('003.png',png(number*10+2))]
 with zipfile.ZipFile(root/(name+'.zip'),'w',compression=zipfile.ZIP_STORED) as archive:
  for member,data in entries: archive.writestr(member,data)
 pages=[{'path':member,'size':len(data),'sha256':hashlib.sha256(data).hexdigest()} for member,data in entries]
 (root/(name+'.json')).write_text(json.dumps({'version':1,'expected_pagecount':len(pages),'pages':pages}))
` });
    start("redis-server", ["--port", `${redisPort}`, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--dir", root]);
    await until(() => spawnSync("redis-cli", ["-p", `${redisPort}`, "PING"], { encoding: "utf8" }).stdout.trim() === "PONG", "Redis");
    redis(2, "HSET", "LRR_CONFIG", "htmltitle", "Upstream sync fixture", "enablepass", "0", "tempmaxsize", "64");
    start("perl", ["script/launcher.pl", "-f", "script/lanraragi"]);
    await until(async () => { try { return (await fetch(base)).ok; } catch { return false; } }, "app");

    async function upload(name, validate = false) {
        const bytes = await readFile(path.join(root, "fixtures", `${name}.zip`));
        const form = new FormData();
        form.set("file", new Blob([bytes]), `${run}-${name}.zip`);
        form.set("file_checksum", createHash("sha1").update(bytes).digest("hex").toUpperCase());
        form.set("title", `Synthetic upstream sync ${name}`);
        if (validate) form.set("archive_validation", await readFile(path.join(root, "fixtures", `${name}.json`), "utf8"));
        const result = await api("/archives/upload", { method: "PUT", body: form });
        assert.equal(result.status, 200, JSON.stringify(result));
        return result.body;
    }

    const legacy = await upload("legacy");
    redis(0, "HDEL", legacy.id, "pagefiles_ignore_pattern");
    const stamp = "STAMPS_2_upstream_sync";
    redis(0, "HSET", legacy.id, "progress", "2", "toc", JSON.stringify({ 2: "bookmark" }), "stamps", JSON.stringify([stamp]));
    redis(0, "HSET", stamp, "archive_id", legacy.id, "page", "2", "content", "marker", "position", "0.5,0.5");
    const before = ["progress", "toc", "stamps"].map((field) => redis(0, "HGET", legacy.id, field));

    browser = await chromium.launch({ executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome", headless: true, args: ["--no-sandbox"] });
    const page = await browser.newPage();
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    await page.goto(`${base}/config`);
    await page.locator(".collapsible-title", { hasText: "Archive Files" }).click();
    const rule = page.locator('input[name="ignoredfiles"]');
    await rule.waitFor({ state: "visible" });
    async function saveRule(value) {
        await rule.fill(value);
        const response = page.waitForResponse((candidate) => candidate.url() === `${base}/config` && candidate.request().method() === "POST");
        await page.locator("#save").click();
        return (await response).json();
    }
    assert.equal((await saveRule("(")).success, 0);
    assert.equal((await saveRule("(?i)^thumb\\.png$")).success, 1);
    assert.equal(redis(2, "HGET", "LRR_CONFIG", "ignoredfiles"), "(?i)^thumb\\.png$");
    checks.push("real settings form rejects an invalid expression and saves a valid rule");

    for (const force of ["false", "true"]) {
        const result = await api(`/archives/${legacy.id}/files?force=${force}&filesv=2`);
        assert.deepEqual(pageNames(result.body), ["001.png", "003.png", "thumb.png"]);
    }
    assert.deepEqual(["progress", "toc", "stamps"].map((field) => redis(0, "HGET", legacy.id, field)), before);
    assert.equal(redis(0, "HGET", stamp, "page"), "2");
    checks.push("legacy archive pages, progress, bookmark and stamp survive rule changes and forced rescans");

    const normal = await upload("normal");
    assert.equal(redis(0, "HGET", normal.id, "pagefiles_ignore_pattern"), "(?i)^thumb\\.png$");
    assert.deepEqual(pageNames((await api(`/archives/${normal.id}/files`)).body), ["001.png", "003.png"]);
    assert.equal((await api(`/archives/${normal.id}/metadata`)).body.pagecount, 2);
    const validated = await upload("validated", true);
    assert.equal(validated.pagecount, 3);
    assert.equal(validated.validation.status, "passed");
    assert.equal((await api(`/archives/${validated.id}/metadata`)).body.pagecount, 3);
    assert.equal(pageNames((await api(`/archives/${validated.id}/files`)).body).length, 3);
    checks.push("new regular archives filter pages; validated uploads preserve all pages and their receipt");

    assert.equal((await saveRule("^003\\.png$")).success, 1);
    assert.deepEqual(pageNames((await api(`/archives/${normal.id}/files?force=true`)).body), ["001.png", "003.png"]);
    const later = await upload("later");
    assert.deepEqual(pageNames((await api(`/archives/${later.id}/files`)).body), ["001.png", "thumb.png"]);
    checks.push("the rule is snapshotted per archive even across later changes and forced rescans");

    assert.equal((await saveRule("^페이지/제외\\.png$")).success, 1);
    const unicode = await upload("unicode");
    assert.deepEqual(pageNames((await api(`/archives/${unicode.id}/files`)).body), ["001.png", "003.png"]);
    checks.push("Unicode archive member paths match the saved Unicode rule");

    const entry = await (await fetch(`${base}/api/opds/${legacy.id}`)).text();
    const catalog = await (await fetch(`${base}/api/opds`)).text();
    assert.ok(entry.includes("?page={pageNumber}"));
    assert.ok(catalog.includes("?page={pageNumber}"));
    const legacyPages = (await api(`/archives/${legacy.id}/files`)).body.pages;
    async function bytes(url) {
        const response = await fetch(new URL(url, base));
        assert.equal(response.status, 200, url);
        return Buffer.from(await response.arrayBuffer());
    }
    assert.deepEqual(await bytes(`/api/opds/${legacy.id}/pse?page=0`), await bytes(legacyPages[0]));
    assert.deepEqual(await bytes(`/api/opds/${legacy.id}/pse?page=1`), await bytes(legacyPages[1]));
    assert.deepEqual(await bytes(`/api/opds/${legacy.id}/pse?page=-1`), await bytes(legacyPages[0]));
    assert.deepEqual(await bytes(`/api/opds/${legacy.id}/pse?page=99`), await bytes(legacyPages[0]));
    checks.push("OPDS catalog and entry retain the placeholder; zero-based and out-of-range pages return the expected image");

    await page.goto(`${base}/reader?id=${normal.id}`);
    await page.waitForFunction(() => [...document.querySelectorAll("img.reader-image")].some((img) => img.complete && img.naturalWidth > 0));
    const readerImage = page.locator("#display .reader-image:visible").first();
    await readerImage.click({ button: "right" });
    const downloadItem = page.locator(".context-menu-item").filter({ hasText: /save image/i });
    await downloadItem.waitFor({ state: "visible" });
    const downloadPromise = page.waitForEvent("download");
    await downloadItem.click();
    const download = await downloadPromise;
    assert.equal(download.suggestedFilename(), "001.png");
    await readerImage.click({ button: "right" });
    const openItem = page.locator(".context-menu-item:visible").filter({ hasText: /open in new tab/i }).last();
    const [popup] = await Promise.all([page.waitForEvent("popup"), openItem.click()]);
    await popup.waitForLoadState();
    assert.equal(new URL(popup.url()).searchParams.get("path"), "001.png");
    await popup.close();
    checks.push("reader context menu downloads the named page and opens its original image");
    for (const source of (await api(`/archives/${normal.id}/files`)).body.pages) {
        await page.evaluate(async (url) => { const image = new Image(); image.src = url; await image.decode(); }, new URL(source, base).href);
    }
    assert.deepEqual(errors, []);
    checks.push("Chromium renders and decodes the filtered reader pages without page errors");
    console.log(JSON.stringify({ success: true, checks, evidence: root }));
} finally {
    if (browser) await browser.close();
    try { await fetch(`${base}/api/shinobu/stop`, { method: "POST", signal: AbortSignal.timeout(3000) }); } catch { /* App may already have stopped. */ }
    for (const { child, log } of children) {
        await writeFile(path.join(root, `${child.pid}.log`), log.join(""));
        try { process.kill(-child.pid, "SIGTERM"); } catch { /* Already stopped. */ }
        child.stdout.destroy();
        child.stderr.destroy();
        child.unref();
    }
}
