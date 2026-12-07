// Real HTTP contract tests. Default: disposable app/Redis. --live uses only
// uniquely named synthetic fixtures and deletes only IDs created by this run.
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
const root = await mkdtemp(path.join(os.tmpdir(), "lrr-upload-validation-"));
const liveIndex = process.argv.indexOf("--live");
const live = liveIndex >= 0;
const children = [];
const created = new Set();
const checks = [];
const run = randomUUID();
const credential = randomUUID();
const env = { ...process.env };
let base = live ? process.argv[liveIndex + 1]?.replace(/\/$/, "") : undefined;
let redisPort;
let browser;
let auth = {};
const authIndex = process.argv.indexOf("--api-key-file");
if (authIndex >= 0) {
    const key = (await readFile(process.argv[authIndex + 1], "utf8")).trim();
    auth = { Authorization: `Bearer ${Buffer.from(key).toString("base64")}` };
}
if (live) assert.ok(base && /^https?:\/\//.test(base), "--live requires an explicit URL");

export function manifestDigest(manifest) {
    const pages = manifest.pages.map((page) => ({ ...page, bytes: Buffer.from(page.path, "utf8") }))
        .sort((a, b) => Buffer.compare(a.bytes, b.bytes));
    const lines = pages.map((page) => `${page.bytes.toString("hex")}\t${page.size}\t${page.sha256}\n`).join("");
    return createHash("sha256").update(`lrr-upload-manifest-v1\n${manifest.expected_pagecount}\n${lines}`, "ascii").digest("hex");
}
function command(program, args, options = {}) {
    const result = spawnSync(program, args, { cwd: repo, env, encoding: "utf8", ...options });
    assert.equal(result.status, 0, `${program}: ${result.stderr || result.stdout}`);
    return result.stdout.trim();
}
function redis(db, ...args) {
    assert.ok(!live, "Live tests never directly mutate production Redis");
    return command("redis-cli", ["-p", `${redisPort}`, "-n", `${db}`, ...args]);
}
async function port() {
    const server = net.createServer();
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const number = server.address().port;
    await new Promise((resolve) => server.close(resolve));
    return number;
}
function start(program, args) {
    const log = [];
    const child = spawn(program, args, { cwd: repo, env, detached: true, stdio: ["ignore", "pipe", "pipe"] });
    child.stdout.on("data", (chunk) => log.push(chunk.toString()));
    child.stderr.on("data", (chunk) => log.push(chunk.toString()));
    children.push({ child, log });
}
async function until(probe, label, timeout = 90_000) {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
        if (await probe()) return;
        await new Promise((resolve) => setTimeout(resolve, 150));
    }
    throw new Error(`Timed out: ${label}`);
}
async function api(route, options = {}) {
    const response = await fetch(`${base}/api${route}`, { ...options, headers: { ...auth, ...options.headers } });
    return { status: response.status, body: await response.json() };
}
function stableMetadata(metadata) {
    const copy = { ...metadata };
    // An independently queued detector may finish while uploads are tested.
    for (const key of Object.keys(copy)) if (key.startsWith("firstspreadstart")) delete copy[key];
    return copy;
}
try {
    for (const dir of ["content", "thumb", "temp", "log", "fixtures"]) await mkdir(path.join(root, dir));
    command("python3", ["-", path.join(root, "fixtures"), run], { input: `
import sys,random,struct,zlib,zipfile,io,json,hashlib,pathlib,subprocess
root=pathlib.Path(sys.argv[1]); rng=random.Random(sys.argv[2])
def png(w,h,flat=False):
 def chunk(t,b): return struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b)&0xffffffff)
 row=b'\\0'+rng.randbytes(w*3) if flat else None
 raw=row*h if flat else b''.join(b'\\0'+rng.randbytes(w*3) for _ in range(h))
 return b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b'')
first=png(512,400); second=png(32,24); other=png(32,24)
(root/'source.png').write_bytes(second)
subprocess.run(['vips','copy',str(root/'source.png'),str(root/'source.webp')],check=True)
webp=(root/'source.webp').read_bytes()
def save(name,entries):
 out=io.BytesIO()
 with zipfile.ZipFile(out,'w',compression=zipfile.ZIP_STORED) as z:
  for p,b in entries: z.writestr(zipfile.ZipInfo(p,(2026,1,1,0,0,0)),b)
 (root/(name+'.zip')).write_bytes(out.getvalue())
 pages=[{'path':p,'size':len(b),'sha256':hashlib.sha256(b).hexdigest()} for p,b in entries if p.endswith(('.png','.webp'))]
 (root/(name+'.json')).write_text(json.dumps({'version':1,'expected_pagecount':len(pages),'pages':pages},ensure_ascii=False))
save('valid',[('1.png',first),('페이지/2.webp',webp),('info.txt',b'synthetic validation fixture')])
save('variant',[('1.png',first),('페이지/2.webp',webp),('3.png',other)])
save('single',[('1.png',first)])
save('different',[('1.png',other)])
save('html',[('1.png',first),('2.webp',b'<html>CDN error</html>')])
save('truncated-image',[('1.png',first),('2.png',second[:-35])])
save('duplicate-path',[('1.png',first),('1.png',other)])
save('pixels',[('1.png',png(6001,4000,flat=True))])
save('pixel-boundary',[('1.png',png(6000,4000,flat=True))])
original=(root/'valid.zip').read_bytes()
(root/'truncated.zip').write_bytes(original[:-12])
bad=bytearray(original); at=bad.index(b'synthetic validation fixture'); bad[at]^=1
(root/'crc-sidecar.zip').write_bytes(bad)
bad=bytearray(original); at=bad.index(b'RIFF'); bad[at+25]^=1
(root/'crc-image.zip').write_bytes(bad)
` });
    async function fixture(name) {
        return { bytes: await readFile(path.join(root, "fixtures", `${name}.zip`)),
            manifest: JSON.parse(await readFile(path.join(root, "fixtures", `${name}.json`), "utf8")) };
    }
    const valid = await fixture("valid");
    if (!live) {
        redisPort = await port();
        base = `http://127.0.0.1:${await port()}`;
        Object.assign(env, { LRR_REDIS_ADDRESS: `127.0.0.1:${redisPort}`, LRR_NETWORK: base,
            LRR_DATA_DIRECTORY: path.join(root, "content"), LRR_THUMB_DIRECTORY: path.join(root, "thumb"),
            LRR_TEMP_DIRECTORY: path.join(root, "temp"), LRR_LOG_DIRECTORY: path.join(root, "log"),
            LRR_DEDUP_AUTO_SIGNALS: "none", LRR_WORKERS: "2" });
        start("redis-server", ["--port", `${redisPort}`, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--dir", root]);
        await until(() => spawnSync("redis-cli", ["-p", `${redisPort}`, "PING"], { encoding: "utf8" }).stdout.trim() === "PONG", "Redis");
        redis(2, "HSET", "LRR_CONFIG", "htmltitle", "Validation fixture", "enablepass", "0", "apikey", credential, "replacedupe", "1", "tempmaxsize", "64");
        auth = { Authorization: `Bearer ${Buffer.from(credential).toString("base64")}` };
        start("perl", ["script/launcher.pl", "-f", "script/lanraragi"]);
        await until(async () => { try { return (await fetch(base)).ok; } catch { return false; } }, "app");
    }
    assert.deepEqual((await api("/info")).body.upload_validation_versions, [1]);
    checks.push("capability negotiation");
    async function upload(bytes, manifest, name, checksum, fields = {}) {
        const form = new FormData();
        form.set("file", new Blob([bytes]), `${run}-${name}.zip`);
        form.set("file_checksum", checksum ?? createHash("sha1").update(bytes).digest("hex").toUpperCase());
        form.set("title", `Synthetic upload validation ${run}`);
        form.set("tags", "test:synthetic-upload-validation");
        if (manifest !== null) form.set("archive_validation", typeof manifest === "string" ? manifest : JSON.stringify(manifest));
        for (const [key, value] of Object.entries(fields)) form.set(key, value);
        const response = await api("/archives/upload", { method: "PUT", body: form });
        if (response.status === 200) created.add(response.body.id);
        return response;
    }
    function passed(response, manifest, status = 200) {
        assert.equal(response.status, status, JSON.stringify(response));
        assert.equal(response.body.success, status === 200 ? 1 : 0);
        assert.equal(response.body.pagecount, manifest.expected_pagecount);
        assert.deepEqual(response.body.validation, { version: 1, status: "passed", manifest_sha256: manifestDigest(manifest) });
    }
    const op = { upload_operation_id: randomUUID(), archive_sha256: createHash("sha256").update(valid.bytes).digest("hex") };
    const dupeOp = { ...op, upload_operation_id: randomUUID() };
    const route = (operation) => `/archives/upload/operations/${operation.upload_operation_id}`;
    if (!live) {
        assert.deepEqual((await api("/info")).body.upload_operation_status_versions, [1]);
        assert.equal((await fetch(`${base}/api${route(op)}`)).status, 401);
        assert.deepEqual(await api(route(op)), { status: 404, body: { code: "upload_operation_not_found" } });
        const missing = new FormData();
        for (const [k, v] of Object.entries(op)) missing.set(k, v);
        missing.set("archive_validation", JSON.stringify(valid.manifest));
        assert.equal((await api("/archives/upload", { method: "PUT", body: missing })).status, 400);
        for (const fields of [{ archive_sha256: op.archive_sha256 }, { upload_operation_id: randomUUID() },
            { ...op, archive_sha256: op.archive_sha256.toUpperCase() }, { ...op, upload_operation_id: "invalid" }]) {
            assert.equal((await upload(valid.bytes, valid.manifest, "valid", undefined, fields)).status, 422);
        }
        assert.equal((await upload(valid.bytes, null, "valid", undefined, op)).status, 422);
        const mismatch = { ...op, archive_sha256: "0".repeat(64), upload_operation_id: randomUUID() };
        const rejected = await upload(valid.bytes, valid.manifest, "valid", undefined, mismatch);
        assert.equal(rejected.body.code, "archive_sha256_mismatch", JSON.stringify(rejected));
        assert.equal((await api(route(mismatch))).status, 404);
        const conflict = await upload(valid.bytes, valid.manifest, "valid", undefined, { ...mismatch, archive_sha256: op.archive_sha256 });
        assert.equal(conflict.body.code, "upload_operation_conflict", JSON.stringify(conflict));
        checks.push("authenticated lookup, missing file, paired fields, immutable failed binding and full ZIP digest");
    }
    const initial = () => upload(valid.bytes, valid.manifest, "valid", undefined, live ? {} : op);
    const simultaneous = await Promise.all(live ? [initial()] : [initial(), initial()]);
    const response = simultaneous.find((candidate) => candidate.status === 200);
    assert.ok(response, JSON.stringify(simultaneous));
    for (const candidate of simultaneous) {
        if (candidate.status === 503) assert.equal(candidate.body.code, "archive_busy");
        else assert.deepEqual(candidate, response);
    }
    if (!live) {
        assert.equal(redis(0, "SCARD", "LRR_ALL_ARCHIVES"), "1");
        assert.equal(redis(2, "HLEN", "LRR_FILEMAP"), "1");
        checks.push("same UUID concurrent PUTs register exactly one archive");
    }
    passed(response, valid.manifest);
    const id = response.body.id;
    assert.equal((await api(`/archives/${id}/metadata`)).body.pagecount, 2);
    assert.deepEqual((await api(`/archives/${id}/metadata`)).body.upload_validation, response.body.validation);
    assert.deepEqual(Buffer.from(await (await fetch(`${base}/api/archives/${id}/download`, { headers: auth })).arrayBuffer()), valid.bytes);
    checks.push("valid receipt, Unicode manifest digest, metadata and downloaded bytes");
    if (!live) {
        const job = redis(0, "HGET", id, "upload_postprocess_job");
        assert.match(job, /^\d+$/);
        await until(async () => {
            const status = (await api(`/minion/${job}`)).body;
            assert.equal(status.task, "validated_upload_postprocess");
            assert.notEqual(status.state, "failed", JSON.stringify(status));
            return status.state === "finished";
        }, "validated thumbnail and plugin job");
    }
    const boundary = await fixture("pixel-boundary");
    passed(await upload(boundary.bytes, boundary.manifest, "pixel-boundary"), boundary.manifest);
    checks.push("accepts a raster at the 24 million pixel limit");
    const before = stableMetadata((await api(`/archives/${id}/metadata`)).body);
    const reversed = { ...valid.manifest, pages: [...valid.manifest.pages].reverse() };
    const dupe = await upload(valid.bytes, reversed, "dupe", undefined, live ? {} : dupeOp);
    passed(dupe, valid.manifest, 409);
    assert.equal(dupe.body.code, "exact_duplicate");
    assert.equal(dupe.body.id, id);
    assert.deepEqual(stableMetadata((await api(`/archives/${id}/metadata`)).body), before);
    checks.push("exact duplicate receipt without replacement or metadata change");

    if (!live) {
        const expected = { state: "committed", archive_sha256: op.archive_sha256, id, current: true,
            pagecount: 2, validation: response.body.validation };
        assert.deepEqual((await api(route(op))).body, expected);
        assert.deepEqual((await api(route(dupeOp))).body, { ...expected, duplicate: true });
        const digestHeader = "X-LRR-Upload-Archive-SHA256";
        async function digestLookup(target, digest) {
            const res = await fetch(`${base}/api${route(target)}`, { headers: { [digestHeader]: digest } });
            return { status: res.status, body: await res.json() };
        }
        const missing = { status: 404, body: { code: "upload_operation_not_found" } };
        assert.deepEqual(await digestLookup(op, op.archive_sha256), { status: 200, body: expected });
        assert.deepEqual(await digestLookup(dupeOp, op.archive_sha256), { status: 200, body: { ...expected, duplicate: true } });
        for (const digest of ["0".repeat(64), op.archive_sha256.toUpperCase(), "invalid"]) {
            assert.deepEqual(await digestLookup(op, digest), missing);
        }
        assert.deepEqual(await digestLookup({ upload_operation_id: randomUUID() }, op.archive_sha256), missing);
        redis(2, "HSET", "LRR_CONFIG", "enablepass", "1");
        try {
            assert.equal((await digestLookup(op, op.archive_sha256)).status, 401);
            assert.deepEqual((await api(route(op))).body, expected);
        } finally { redis(2, "HSET", "LRR_CONFIG", "enablepass", "0"); }
        checks.push("passwordless scoped digest, indistinguishable miss, immediate password protection and credentialed success");
        const previousJob = redis(0, "HGET", id, "upload_postprocess_job");
        assert.match(previousJob, /^\d+$/);
        const replay = await upload(valid.bytes, reversed, "valid", undefined, op);
        assert.deepEqual(replay, response);
        assert.equal(redis(0, "HGET", id, "upload_postprocess_job"), previousJob);
        const changedTitle = await upload(valid.bytes, reversed, "valid", undefined, { ...op, title: "other" });
        assert.equal(changedTitle.body.code, "upload_operation_conflict");
        const sameDigestOtherFile = await upload(valid.bytes, reversed, "other-name", undefined, op);
        assert.equal(sameDigestOtherFile.body.code, "upload_operation_conflict");
        checks.push("historical new and duplicate receipts, canonical replay, unchanged job and request conflicts");
    }

    const wrongHash = structuredClone(valid.manifest);
    wrongHash.pages[1].sha256 = "0".repeat(64);
    const wrongCount = (await fixture("variant")).manifest;
    const cases = [
        ["missing-page", valid.bytes, wrongCount, "manifest_mismatch"],
        ["wrong-bytes", valid.bytes, wrongHash, "manifest_mismatch"],
        ["html", (await fixture("html")).bytes, (await fixture("html")).manifest, "image_invalid"],
        ["truncated-image", (await fixture("truncated-image")).bytes, (await fixture("truncated-image")).manifest, "image_invalid"],
        ["truncated", await readFile(path.join(root, "fixtures", "truncated.zip")), valid.manifest, "archive_invalid"],
        ["crc-sidecar", await readFile(path.join(root, "fixtures", "crc-sidecar.zip")), valid.manifest, "archive_invalid"],
        ["crc-image", await readFile(path.join(root, "fixtures", "crc-image.zip")), valid.manifest, "archive_invalid"],
        ["duplicate-path", (await fixture("duplicate-path")).bytes, valid.manifest, "archive_invalid"],
        ["pixels", (await fixture("pixels")).bytes, (await fixture("pixels")).manifest, "validation_limit_exceeded"],
        ["invalid-json", valid.bytes, "{", "validation_invalid"],
        ["unsupported-version", valid.bytes, { ...valid.manifest, version: 2 }, "unsupported_validation_version"],
        ["unsafe-path", valid.bytes, { ...valid.manifest, pages: valid.manifest.pages.map((p) => ({ ...p, path: `../${p.path}` })) }, "validation_invalid"]
    ];
    const localMap = !live ? redis(2, "HGETALL", "LRR_FILEMAP") : undefined;
    for (const [name, bytes, manifest, code] of cases) {
        const failed = await upload(bytes, manifest, name);
        assert.equal(failed.status, 422, `${name}: ${JSON.stringify(failed)}`);
        assert.equal(failed.body.success, 0);
        assert.equal(failed.body.code, code, `${name}: ${JSON.stringify(failed)}`);
        assert.equal(failed.body.validation, undefined, name);
    }
    if (!live) assert.equal(redis(2, "HGETALL", "LRR_FILEMAP"), localMap);
    assert.deepEqual(stableMetadata((await api(`/archives/${id}/metadata`)).body), before);
    checks.push("reject incomplete manifest, HTML, damaged raster/container, CRC (including sidecar), duplicates, bounds and invalid requests");
    const checksum = await upload(valid.bytes, valid.manifest, "checksum", "0".repeat(40));
    assert.equal(checksum.status, 417);
    assert.equal(checksum.body.code, "checksum_mismatch");
    const variant = await fixture("variant");
    const separate = await upload(variant.bytes, variant.manifest, "valid");
    passed(separate, variant.manifest);
    assert.notEqual(separate.body.id, id);
    assert.deepEqual(stableMetadata((await api(`/archives/${id}/metadata`)).body), before);
    checks.push("checksum separate from content validation; prefix collision has its own entry");

    const single = await fixture("single");
    const different = await fixture("different");
    const conflict = await upload(different.bytes, different.manifest, "valid");
    assert.equal(conflict.status, 409, JSON.stringify(conflict));
    assert.equal(conflict.body.code, "filename_conflict");
    assert.equal(conflict.body.validation, undefined);
    if (!live) {
        redis(2, "SET", `upload:${run}-busy.zip`, "fixture", "EX", "20");
        const busy = await upload(single.bytes, single.manifest, "busy");
        assert.equal(busy.status, 503, JSON.stringify(busy));
        assert.equal(busy.body.code, "archive_busy");
        redis(2, "DEL", `upload:${run}-busy.zip`);
        const legacy = await upload(single.bytes, null, "legacy");
        assert.equal(legacy.status, 200, JSON.stringify(legacy));
        assert.equal(legacy.body.validation, undefined);
        const legacyOp = { upload_operation_id: randomUUID(), archive_sha256: createHash("sha256").update(single.bytes).digest("hex") };
        const legacyDupe = await upload(single.bytes, single.manifest, "legacy", undefined, legacyOp);
        assert.equal(legacyDupe.body.code, "exact_duplicate");
        assert.equal((await api(route(legacyOp))).body.current, true);
        assert.equal((await api(`/archives/${legacy.body.id}/metadata`)).body.upload_validation, undefined);
        // Removing only a fixture tests that the validation receipt never
        // schedules automatic restoration of a later user-deleted archive.
        assert.equal((await api(`/archives/${legacy.body.id}`, { method: "DELETE" })).body.success, 1);
        created.delete(legacy.body.id);
        const deleted = (await api(route(legacyOp))).body;
        assert.equal(deleted.current, false);
        assert.equal(deleted.duplicate, true);
        assert.equal(deleted.id, legacy.body.id);
        passed(await upload(single.bytes, single.manifest, "legacy", undefined, legacyOp), single.manifest, 409);
        await new Promise((resolve) => setTimeout(resolve, 700));
        assert.equal((await api(`/archives/${legacy.body.id}/metadata`)).body.success, 0);
    }
    checks.push("filename conflict preserves original; local busy/manual-upload/deletion boundaries");
    if (!live) {
        const mapBefore = redis(2, "HGETALL", "LRR_FILEMAP");
        redis(2, "ACL", "SETUSER", "default", "-hset");
        try {
            const failedCommit = await upload(different.bytes, different.manifest, "failed-commit");
            assert.equal(failedCommit.status, 500, JSON.stringify(failedCommit));
            assert.equal(failedCommit.body.success, 0, JSON.stringify(failedCommit));
            assert.equal(failedCommit.body.code, "upload_commit_failed");
            assert.equal(failedCommit.body.validation, undefined);
        } finally {
            redis(2, "ACL", "SETUSER", "default", "+hset");
        }
        assert.equal(redis(2, "HGETALL", "LRR_FILEMAP"), mapBefore);
        assert.deepEqual(stableMetadata((await api(`/archives/${id}/metadata`)).body), before);
        checks.push("real Redis write failure rolls publication back and preserves existing metadata/filemap");
        const names = ["concurrent-a", "concurrent-b"];
        const simultaneous = await Promise.all(names.map((name) => upload(different.bytes, different.manifest, name)));
        assert.equal(simultaneous.filter((r) => r.status === 200).length, 1);
        const committedId = simultaneous.find((r) => r.status === 200).body.id;
        for (let i = 0; i < simultaneous.length; i++) {
            let r = simultaneous[i];
            const wasBusy = r.status === 503;
            for (let attempt = 0; r.status === 503 && attempt < 20; attempt++) {
                assert.equal(r.body.code, "archive_busy");
                await new Promise((resolve) => setTimeout(resolve, 250));
                r = await upload(different.bytes, different.manifest, names[i]);
            }
            assert.ok([200, 409].includes(r.status), JSON.stringify(r));
            if (wasBusy) assert.equal(r.status, 409, "retry must observe the committed duplicate");
            assert.equal(r.body.id, committedId);
            passed(r, different.manifest, r.status);
            if (r.status === 409) assert.equal(r.body.code, "exact_duplicate");
        }
        const edited = new FormData();
        edited.set("title", "Synthetic user title edit");
        edited.set("tags", "test:synthetic-upload-validation");
        assert.equal((await api(`/archives/${id}/metadata`, { method: "PUT", body: edited })).status, 200);
        assert.deepEqual((await api(`/archives/${id}/metadata`)).body.upload_validation, response.body.validation);
        checks.push("concurrent uploads commit once; title/tag edits retain the receipt");
    }
    browser = await chromium.launch({ executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome", headless: true,
        args: ["--no-sandbox"] });
    const page = await browser.newPage({ extraHTTPHeaders: auth });
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    await page.goto(`${base}/reader?id=${id}`);
    await page.waitForFunction(() => [...document.querySelectorAll("img.reader-image")]
        .some((img) => img.dataset.filename && img.complete && img.naturalWidth > 0));
    await page.evaluate(async () => {
        for (const img of document.querySelectorAll("img.reader-image")) {
            if (img.dataset.filename && img.complete && img.naturalWidth > 0) await img.decode();
        }
    });
    // Direct decode of every actual reader page crosses the HTTP extraction
    // boundary, independent of how many pages fit the first reader spread.
    const files = (await api(`/archives/${id}/files`)).body;
    const pages = files.pages ?? files;
    assert.ok(Array.isArray(pages), JSON.stringify(files));
    for (const item of pages) {
        const url = typeof item === "string" ? item : item.url;
        const response = await fetch(new URL(url, base), { headers: auth });
        assert.equal(response.status, 200, `reader image status: ${response.status} ${url}`);
        assert.match(response.headers.get("content-type"), /^image\//);
        await page.evaluate(async (source) => { const img = new Image(); img.src = source; await img.decode(); },
            new URL(url, base).href);
    }
    assert.equal(errors.length, 0, JSON.stringify(errors));
    checks.push("Chromium reader and all image pages decode without page errors");
    if (!live) {
        const file = redis(0, "HGET", id, "file");
        await writeFile(file, Buffer.concat([valid.bytes, Buffer.from("synthetic user edit")]));
        assert.equal((await api(`/archives/${id}/metadata`)).body.upload_validation, undefined);
        for (const operation of [op, dupeOp]) {
            const history = (await api(route(operation))).body;
            assert.equal(history.current, false);
            assert.equal(history.state, "committed");
            assert.deepEqual(history.validation, response.body.validation);
        }
        await writeFile(file, valid.bytes);
        const replacement = await upload(valid.bytes, null, "valid");
        assert.equal(replacement.status, 200, JSON.stringify(replacement));
        assert.equal((await api(`/archives/${id}/metadata`)).body.upload_validation, undefined);
        checks.push("file editing suppresses old receipts; manual replacement clears persisted receipt");
    }
    console.log(JSON.stringify({ success: true, live, checks, evidence: root, created_ids: [...created] }));
} finally {
    if (browser) await browser.close();
    if (live && base) {
        for (const id of created) {
            const removed = await api(`/archives/${id}`, { method: "DELETE" });
            assert.equal(removed.body.success, 1, "cleanup is restricted to IDs created by this run");
        }
    }
    if (!live && base) {
        try {
            await fetch(`${base}/api/shinobu/stop`, { method: "POST", headers: auth, signal: AbortSignal.timeout(3000) });
        } catch { /* The isolated app may already have stopped. */ }
    }
    for (const { child, log } of children.reverse()) {
        await writeFile(path.join(root, `${child.pid}.log`), log.join(""));
        try { process.kill(-child.pid, "SIGTERM"); } catch { /* Already stopped. */ }
    }
}
