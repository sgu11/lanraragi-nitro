// Real app/Redis/Chromium contracts for extraction, storage and reader ownership.
// Live mode creates and deletes only this run's synthetic archive IDs.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdtemp, mkdir, readFile, writeFile, chmod, unlink } from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";

const repo = fileURLToPath(new URL("../../", import.meta.url));
const root = await mkdtemp(path.join(os.tmpdir(), "lrr-image-pipeline-"));
const run = randomUUID();
const liveIndex = process.argv.indexOf("--live");
const live = liveIndex >= 0;
let base = live ? process.argv[liveIndex + 1]?.replace(/\/$/, "") : undefined;
let redisPort, browser;
const env = { ...process.env };
const children = [], created = new Set(), checks = [];
const record = message => { checks.push(message); console.error(message); };
let auth = {};
const keyIndex = process.argv.indexOf("--api-key-file");
if (keyIndex >= 0) auth = { Authorization: `Bearer ${Buffer.from((await readFile(process.argv[keyIndex + 1], "utf8")).trim()).toString("base64")}` };
if (live) assert.ok(base && /^https?:\/\//.test(base));
function command(program, args, options = {}) {
    const result = spawnSync(program, args, { cwd: repo, env, encoding: "utf8", ...options });
    assert.equal(result.status, 0, result.stderr || result.stdout);
    return result.stdout.trim();
}
function redis(db, ...args) {
    assert.ok(!live);
    return command("redis-cli", ["-p", String(redisPort), "-n", String(db), ...args]);
}
async function port() {
    const server = net.createServer();
    await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
    const value = server.address().port;
    await new Promise(resolve => server.close(resolve));
    return value;
}
function start(program, args) {
    const log = [];
    const child = spawn(program, args, { cwd: repo, env, detached: true, stdio: ["ignore", "pipe", "pipe"] });
    child.stdout.on("data", chunk => log.push(chunk.toString()));
    child.stderr.on("data", chunk => log.push(chunk.toString()));
    children.push({ child, log });
}
async function until(probe, label, timeout = 90000) {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
        if (await probe()) return;
        for (const { child, log } of children) if (child.exitCode !== null) throw new Error(log.join(""));
        await new Promise(resolve => setTimeout(resolve, 100));
    }
    throw new Error(`Timed out: ${label}`);
}
async function api(route, options = {}) {
    const response = await fetch(`${base}/api${route}`, { ...options, headers: { ...auth, ...options.headers } });
    return { status: response.status, body: await response.json() };
}
async function upload(name) {
    const bytes = await readFile(path.join(root, "fixtures", `${name}.zip`));
    const form = new FormData();
    form.set("file", new Blob([bytes]), `${run}-${name}.zip`);
    form.set("file_checksum", createHash("sha1").update(bytes).digest("hex").toUpperCase());
    form.set("title", `Synthetic image pipeline ${run}`);
    form.set("tags", "test:synthetic-image-pipeline");
    const result = await api("/archives/upload", { method: "PUT", body: form });
    assert.equal(result.status, 200, JSON.stringify(result));
    created.add(result.body.id);
    return result.body.id;
}
try {
    for (const dir of ["content", "thumb", "temp", "log", "fixtures"]) await mkdir(path.join(root, dir));
    command("python3", ["-", path.join(root, "fixtures")], { input: `
import sys,pathlib,zipfile,subprocess,random,struct,zlib,base64
r=pathlib.Path(sys.argv[1]); rng=random.Random(81)
def png(w,h):
 def chunk(t,b): return struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b)&0xffffffff)
 return b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\\0'+rng.randbytes(w*3) for _ in range(h))))+chunk(b'IEND',b'')
(r/'small.png').write_bytes(png(80,120))
# Flat large pages demonstrate the pixel/size policy even below the byte threshold.
subprocess.run(['vips','black',str(r/'large.v'),'3000','4500','--bands','3'],check=True)
subprocess.run(['vips','copy',str(r/'large.v'),str(r/'large.jpg')+'[Q=90]'],check=True)
with zipfile.ZipFile(r/'pages.zip','w',compression=zipfile.ZIP_STORED) as z:
 z.writestr('cover_credits.png',(r/'small.png').read_bytes())
 for n in range(1,41): z.writestr(f'{n:03d}.jpg',(r/'large.jpg').read_bytes())
with zipfile.ZipFile(r/'broken.zip','w') as z: z.writestr('1.png',b'undecodable synthetic page')
frame=base64.b64decode('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7')
animation=frame[:19]+bytes([33,255,11])+b'NETSCAPE2.0'+bytes([3,1,0,0,0])+frame[19:-1]*2+b';'
(r/'animation.gif').write_bytes(animation)
with zipfile.ZipFile(r/'animation.zip','w') as z: z.writestr('1.gif',animation)
# Extension case or a mislabeled member must not flatten animations.
def chunk(t,b): return struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b)&0xffffffff)
raw=zlib.compress((b'\\0'+b'\\0'*9000)*2)
control=lambda seq:chunk(b'fcTL',struct.pack('>IIIIIHHBB',seq,3000,2,0,0,1,10,0,0))
apng=b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',3000,2,8,2,0,0,0))+chunk(b'acTL',struct.pack('>II',2,0))
apng+=control(0)+chunk(b'IDAT',raw)+control(1)+chunk(b'fdAT',struct.pack('>I',2)+raw)+chunk(b'IEND',b'')
subprocess.run(['vips','crop',str(r/'large.v'),str(r/'frame.webp'),'0','0','3000','2'],check=True)
static=(r/'frame.webp').read_bytes(); frame=b''; offset=12
while offset+8<=len(static):
 length=int.from_bytes(static[offset+4:offset+8],'little'); end=offset+8+length+(length%2)
 if static[offset:offset+4] in [b'VP8 ',b'VP8L',b'ALPH']: frame+=static[offset:end]
 offset=end
def riffchunk(t,b): return t+struct.pack('<I',len(b))+b+(b'\\0' if len(b)%2 else b'')
small=lambda n:n.to_bytes(3,'little')
webp=riffchunk(b'VP8X',b'\\2\\0\\0\\0'+small(2999)+small(1))+riffchunk(b'ANIM',b'\\0'*6)
webp+=riffchunk(b'ANMF',b'\\0'*6+small(2999)+small(1)+small(100)+b'\\0'+frame)*2
webp=b'RIFF'+struct.pack('<I',len(webp)+4)+b'WEBP'+webp
for extension,payload in [('PNG',apng),('WEBP',webp)]:
 (r/f'animation.{extension}').write_bytes(payload)
 with zipfile.ZipFile(r/f'animation-{extension}.zip','w') as z:
  z.writestr(f'1.{extension}',payload); z.writestr('2.jpg',payload)
` });
    if (!live) {
        redisPort = await port();
        base = `http://127.0.0.1:${await port()}`;
        Object.assign(env, { LRR_REDIS_ADDRESS: `127.0.0.1:${redisPort}`, LRR_NETWORK: base,
            LRR_DATA_DIRECTORY: path.join(root, "content"), LRR_THUMB_DIRECTORY: path.join(root, "thumb"),
            LRR_TEMP_DIRECTORY: path.join(root, "temp"), LRR_LOG_DIRECTORY: path.join(root, "log"),
            LRR_DEDUP_AUTO_SIGNALS: "none", LRR_WORKERS: "2", LRR_IMAGE_WORKER_TIMEOUT: "5" });
        start("redis-server", ["--port", String(redisPort), "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--dir", root]);
        await until(() => spawnSync("redis-cli", ["-p", String(redisPort), "PING"], { encoding: "utf8" }).stdout.trim() === "PONG", "Redis");
        redis(2, "HSET", "LRR_CONFIG", "enablepass", "0", "replacedupe", "1", "enableresize", "1", "sizethreshold", "1000", "tempmaxsize", "64");
        start("perl", ["script/launcher.pl", "-f", "script/lanraragi"]);
        await until(async () => { try { return (await fetch(base)).ok; } catch { return false; } }, "app");
    }
    browser = await chromium.launch({ executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome", headless: true, args: ["--disable-gpu"] });
    const page = await browser.newPage({ viewport: { width: 1000, height: 800 }, extraHTTPHeaders: auth });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    const animatedId = await upload("animation");
    const animatedFiles = (await api(`/archives/${animatedId}/files`)).body.pages;
    const animationURL = new URL(animatedFiles[0], base); animationURL.searchParams.set("size", "1280");
    const animationResponse = await fetch(animationURL, { headers: auth });
    assert.equal(animationResponse.status, 200);
    assert.match(animationResponse.headers.get("content-type"), /^image\/gif/);
    assert.deepEqual(Buffer.from(await animationResponse.arrayBuffer()), await readFile(path.join(root, "fixtures", "animation.gif")));
    record("animated GIF remains byte-identical through the display variant API");
    for (const format of ["PNG", "WEBP"]) {
        const animationId = await upload(`animation-${format}`);
        const animationPages = (await api(`/archives/${animationId}/files`)).body.pages;
        const expected = await readFile(path.join(root, "fixtures", `animation.${format}`));
        for (const source of animationPages) {
            const url = new URL(source, base); url.searchParams.set("size", "1280"); url.searchParams.set("crop", "border");
            const response = await fetch(url, { headers: auth });
            assert.equal(response.status, 200);
            assert.match(response.headers.get("content-type"), new RegExp(`^image/${format.toLowerCase()}`));
            const bytes = Buffer.from(await response.arrayBuffer());
            assert.deepEqual(bytes, expected);
            await page.evaluate(async bytes => {
                const object = URL.createObjectURL(new Blob([new Uint8Array(bytes)]));
                const image = new Image(); image.src = object; await image.decode(); URL.revokeObjectURL(object);
                if (image.naturalWidth !== 3000 || image.naturalHeight !== 2) throw new Error("Animation fixture did not decode");
            }, [...bytes]);
        }
    }
    record("APNG/animated WebP preserve all bytes with uppercase or mismatched member extensions and crop/resize enabled");
    const id = await upload("pages");
    let files = (await api(`/archives/${id}/files`)).body.pages;
    assert.equal(files.length, 41);
    assert.equal(new Set(files.map(source => new URL(source, base).searchParams.get("path"))).size, 41);
    assert.match(files[0], /v=p2-/);
    record("cover/credit overlap has one page and versioned reader URLs");
    if (!live) {
        command("perl", ["-MStorable=nfreeze", "-e", 'open my $fh, ">:raw", $ARGV[0] or die $!; print {$fh} nfreeze(["cover_credits.png", (map {sprintf("%03d.jpg", $_)} 1..40), "cover_credits.png"]); close $fh or die $!;', path.join(root, "old-pages.bin")]);
        command("redis-cli", ["-p", String(redisPort), "-n", "0", "-x", "HSET", id, "pagefiles"], { input: await readFile(path.join(root, "old-pages.bin")) });
        const stamp = `STAMPS_42_${Date.now()}`;
        redis(0, "HSET", stamp, "archive_id", id, "content", "synthetic stamp", "position", "0.5,0.5");
        redis(0, "HSET", id, "pagecount", "42", "progress", "42", "toc", JSON.stringify({ 42: "synthetic bookmark" }), "stamps", JSON.stringify([stamp]));
        const repaired = (await api(`/archives/${id}/files?filesv=2`)).body;
        files = repaired.pages;
        assert.equal(files.length, 41);
        assert.equal(redis(0, "HGET", id, "progress"), "41");
        assert.deepEqual(JSON.parse(redis(0, "HGET", id, "toc")), { 1: "synthetic bookmark" });
        assert.equal(redis(0, "HGET", stamp, "page"), "1");
        assert.equal((await api(`/archives/${id}/stamps/1`)).body.result[0].id, stamp);
        assert.equal(repaired.page_mapping[42], 1);
        record("historical cached duplicates retain completed progress while remapping TOC/stamps and preserving IDs");
    }

    const small = await fetch(new URL(files[0], base), { headers: auth });
    assert.equal(small.status, 200);
    assert.match(small.headers.get("content-type"), /^image\/png(?:;|$)/);
    assert.match(small.headers.get("cache-control"), /private, no-cache/);
    const etag = small.headers.get("etag");
    assert.ok(etag);
    assert.equal((await fetch(new URL(files[0], base), { headers: { ...auth, "If-None-Match": etag } })).status, 304);
    record("unchanged PNG MIME and conditional browser revalidation");
    await page.goto(base);
    const sizes = await page.evaluate(async ({ source, base }) => {
        async function decode(url) {
            const start = performance.now();
            const response = await fetch(url); const blob = await response.blob();
            const obj = URL.createObjectURL(blob); const img = new Image(); img.src = obj; await img.decode();
            const result = { width: img.naturalWidth, height: img.naturalHeight, bytes: blob.size, milliseconds: performance.now() - start };
            URL.revokeObjectURL(obj); return result;
        }
        const original = new URL(source, base); original.searchParams.set("original", "true");
        const display = new URL(source, base); display.searchParams.set("size", "1280");
        return { original: await decode(original), display: await decode(display), warm: await decode(display) };
    }, { source: files[1], base });
    assert.equal(sizes.original.width, 3000);
    assert.equal(sizes.display.width, 1280);
    assert.ok(sizes.display.bytes < sizes.original.bytes);
    record("fresh-worker decode after upload native thumbnail; bounded display variant; original preserved");
    if (!live) {
        const cancelled = new URL(files[20], base); cancelled.searchParams.set("size", "2560");
        const controller = new AbortController();
        const request = fetch(cancelled, { signal: controller.signal });
        await until(() => {
            for (const line of command("ps", ["-eo", "pid,args"]).split("\n")) {
                if (!line.includes("-MLANraragi::Utils::ImagePipelineWorker") || !line.includes(path.join(root, "temp"))) continue;
                const requestFile = line.trim().split(/\s+/).at(-2);
                const job = JSON.parse(command("perl", ["-MStorable=retrieve", "-MMojo::JSON=encode_json", "-e",
                    'my $j=eval {retrieve($ARGV[0])}; print encode_json($j || {});', requestFile]));
                if (job.path === "020.jpg" && Number(job.size) === 2560) return true;
            }
            return false;
        }, "cold page worker before client cancellation", 10000);
        controller.abort();
        await assert.rejects(request, { name: "AbortError" });
        const survivor = await fetch(cancelled);
        assert.equal(survivor.status, 200); await survivor.arrayBuffer();
        await new Promise(resolve => setTimeout(resolve, 100));
        assert.ok(children.every(({log}) => !/Transaction already destroyed|Unhandled rejected promise/.test(log.join(""))),
            "Disconnect does not render into a destroyed transaction");
        record("cancelled client preserves shared native work/cache without destroyed-transaction errors");
        const slow = new URL(files[3], base); slow.searchParams.set("size", "4096");
        let stopped;
        const pending = fetch(slow);
        await until(() => {
            const result = command("ps", ["-eo", "pid,args"]);
            const line = result.split("\n").find(line => line.includes("-MLANraragi::Utils::ImagePipelineWorker") && line.includes(path.join(root, "temp")));
            if (!line) return false;
            stopped = Number(line.trim().split(/\s+/)[0]);
            process.kill(stopped, "SIGSTOP");
            return true;
        }, "fixture fresh worker", 10000);
        assert.equal((await pending).status, 503);
        assert.equal((await fetch(slow)).status, 200);
        record("hard deadline kills a stopped native worker and releases capacity for retry");
    }

    if (!live) {
        const dir = path.join(root, "thumb", id.slice(0, 2));
        const cover = path.join(dir, `${id}.jpg`);
        const previous = await readFile(cover);
        await chmod(dir, 0o555);
        try {
            const failed = await api(`/archives/${id}/thumbnail?page=2`, { method: "PUT" });
            assert.equal(failed.status, 400, JSON.stringify(failed));
            assert.equal(failed.body.success, 0, JSON.stringify(failed));
            assert.deepEqual(await readFile(cover), previous);
        } finally { await chmod(dir, 0o755); }
        const updated = await api(`/archives/${id}/thumbnail?page=2`, { method: "PUT" });
        assert.equal(updated.body.success, 1);
        const thumb = await fetch(`${base}/api/archives/${id}/thumbnail?thumbv=2`);
        const revision = thumb.headers.get("etag");
        await api(`/archives/${id}/thumbnail?page=1`, { method: "PUT" });
        assert.equal((await fetch(`${base}/api/archives/${id}/thumbnail?thumbv=2`, { headers: { "If-None-Match": revision } })).status, 200);
        record("failed thumbnail publication preserves the previous file; cover changes invalidate its ETag");
    }
    // Remove only our synthetic thumbnail so a real 202 job can repair it.
    if (!live) {
        const cover = path.join(root, "thumb", id.slice(0, 2), `${id}.jpg`);
        await unlink(cover);
        const queued = await fetch(`${base}/api/archives/${id}/thumbnail?no_fallback=true&thumbv=2`);
        assert.equal(queued.status, 202);
    }
    await page.evaluate(async id => {
        const common = await import("lrr-common");
        const image = document.createElement("img"); image.id = "pipeline-thumbnail";
        image.dataset.thumbnailSrc = String(new common.ApiURL(`/api/archives/${id}/thumbnail?no_fallback=true&thumbv=2`));
        document.body.append(image); common.loadThumbnail(image);
    }, id);
    await page.waitForFunction(() => { const img = document.getElementById("pipeline-thumbnail"); return img?.src.startsWith("blob:") && img.complete && img.naturalWidth > 0; }, null, { timeout: 120000 });
    await page.evaluate(() => document.getElementById("pipeline-thumbnail").remove());
    record("202 thumbnail job becomes a decoded image and releases DOM ownership");
    if (!live) await page.evaluate(({id}) => localStorage.setItem(`${id}-reader`, "42"), {id});
    await page.evaluate(() => { localStorage.infiniteScroll = "false"; localStorage.doublePageMode = "false"; localStorage.preload = "4"; });
    await page.goto(`${base}/reader?id=${id}&p=2`);
    await page.waitForFunction(() => document.querySelector("#img")?.naturalWidth === 1280);
    if (!live) assert.equal(await page.evaluate(id => localStorage.getItem(`${id}-reader`), id), "41",
        "Local completed progress stays complete after duplicate-page migration");
    for (const number of [10, 2, 10]) {
        await page.evaluate(async number => { const reader = await import("lrr-reader-common"); await reader.goToPage(number - 1); }, number);
        await page.waitForFunction(() => document.querySelector("#img")?.dataset.filename && document.querySelector("#img")?.naturalWidth > 0);
    }
    assert.match(await page.locator("#imgLink").getAttribute("href"), /original=true/);
    record("forward/back/forward reader DOM reuse and original image link");
    await page.locator(".toggle-archive-overlay:visible").first().click();
    await page.locator("#archivePagesOverlay").waitFor({ state: "visible" });
    await page.locator("#pages-section .quick-thumbnail").first().scrollIntoViewIfNeeded();
    const visibleOverviewPages = await page.evaluate(() => new Promise(resolve => {
        const observer = new IntersectionObserver(entries => {
            observer.disconnect();
            resolve(entries.filter(entry => entry.isIntersecting).map(entry => entry.target.getAttribute("page")));
        });
        document.querySelectorAll("#pages-section .quick-thumbnail").forEach(card => observer.observe(card));
    }));
    assert.ok(visibleOverviewPages.length > 0, "Page overview contains visible cards");
    await page.waitForFunction(indexes => {
        return indexes.every(index => {
            const card = document.querySelector(`#pages-section .quick-thumbnail[page="${index}"]`);
            const image = card.querySelector("img[data-thumbnail-src]");
            return image?.complete && image.naturalWidth > 0 && !card.querySelector(".ttspinner");
        });
    }, visibleOverviewPages, { timeout: 120000 });
    await page.keyboard.press("Escape");
    await page.locator("#archivePagesOverlay").waitFor({ state: "hidden" });
    record("reader page overview decodes visible thumbnails and clears spinners through the shared owner");
    let neighborFailures = 0;
    await page.route("**/page?**", async route => {
        if (new URL(route.request().url()).searchParams.get("path") === "004.jpg") {
            neighborFailures++; await route.fulfill({ status: 503, body: "synthetic optional neighbor failure" });
        } else await route.continue();
    });
    await page.evaluate(() => { localStorage.doublePageMode = "true"; localStorage.preload = "0"; });
    await page.goto(`${base}/reader?id=${id}&p=6`);
    await page.waitForFunction(() => [document.getElementById("img"), document.getElementById("img_doublepage")].every(img => img?.dataset.filename && img.complete && img.naturalWidth > 0));
    assert.ok(neighborFailures > 0);
    await page.unroute("**/page?**");
    await page.evaluate(() => { localStorage.doublePageMode = "false"; });
    record("failed optional double-page dimension probe does not block a healthy spread");

    await page.evaluate(() => { localStorage.infiniteScroll = "true"; });
    await page.reload();
    await page.waitForFunction(() => document.querySelectorAll("#display .reader-image").length === 41);
    for (const number of [20, 35, 4]) {
        await page.evaluate(number => document.getElementById(`page-${number}`).scrollIntoView(), number);
        console.error(`infinite page ${number}`);
        await page.waitForFunction(number => { const img = document.getElementById(`page-${number}`); return img?.complete && img.naturalWidth > 0; }, number).catch(async error => {
            console.error(JSON.stringify(await page.evaluate(number => ({ scroll: scrollY, target: document.getElementById(`page-${number}`).outerHTML, rect: document.getElementById(`page-${number}`).getBoundingClientRect().toJSON(), retained: [...document.querySelectorAll("#display .reader-image[src]")].map(img => img.id) }), number)));
            throw error;
        });
        await page.waitForTimeout(600);
    }
    await page.waitForFunction(() => document.querySelectorAll("#display .reader-image[src]").length <= 16);
    const materialized = await page.locator("#display .reader-image[src]").count();
    assert.ok(materialized <= 16, `retained ${materialized} images`);
    const geometry = await page.evaluate(() => { const img = document.getElementById("page-35"); return { src: img.getAttribute("src"), height: img.getBoundingClientRect().height }; });
    assert.equal(geometry.src, null); assert.ok(geometry.height > 100);
    assert.deepEqual(errors, []);
    record("infinite scroll evicts decoded resources and preserves page height");
    if (!live) {
        const broken = await upload("broken");
        assert.ok((await api(`/archives/${broken}/metadata`)).body.arcid);
        record("committed ordinary upload stays successful after native thumbnail failure");
    }
    console.log(JSON.stringify({ success: true, live, checks, sizes, materialized, evidence: root }));
} finally {
    if (browser) await browser.close();
    if (base) for (const id of created) await api(`/archives/${id}`, { method: "DELETE" });
    for (const { child, log } of children) {
        await writeFile(path.join(root, `${child.pid}.log`), log.join(""));
        try { process.kill(-child.pid, "SIGTERM"); } catch { /* Stopped. */ }
    }
}
