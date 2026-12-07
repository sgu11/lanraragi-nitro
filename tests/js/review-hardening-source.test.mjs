import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

const source = (path) => readFile(new URL(`../../${path}`, import.meta.url), "utf8");

test("admin and utility pages resolve common and server through the import map", async () => {
    const pagesWithServer = [
        "public/js/edit.js",
        "public/js/category.js",
        "public/js/config.js",
        "public/js/plugins.js",
        "public/js/stats.js",
        "public/js/upload.js",
        "public/js/backup.js",
        "public/js/duplicates.js",
    ];

    for (const file of pagesWithServer) {
        const js = await source(file);
        assert.match(js, /from "lrr-common"/, `${file} must import lrr-common`);
        assert.match(js, /from "lrr-server"/, `${file} must import lrr-server`);
        assert.doesNotMatch(js, /from "\.\/mod\/(?:common|server)\.js"/, `${file} must not bypass import map`);
    }

    const logsJs = await source("public/js/logs.js");
    assert.match(logsJs, /from "lrr-common"/);
    assert.doesNotMatch(logsJs, /from "\.\/mod\/common\.js"/);
});

test("reader modulepreload list covers every reader-* module imported by reader_common.js", async () => {
    const [readerCommon, readerTemplate] = await Promise.all([
        source("public/js/mod/reader_common.js"),
        source("templates/reader.html.tt2"),
    ]);

    const imported = [...readerCommon.matchAll(/from "lrr-(reader-[a-z-]+)"/g)].map((m) => m[1]);
    assert.ok(imported.length > 0, "reader_common.js must import reader-* modules");
    for (const mod of new Set(imported)) {
        assert.match(
            readerTemplate,
            new RegExp(`<link rel="modulepreload"[^>]+/mod/${mod}\\.js\\?\\$asset_version`),
            `reader.html.tt2 missing modulepreload for ${mod}.js`,
        );
    }
});

test("category page provides live filtering and avoids full DOM re-sort on single toggle", async () => {
    const [categoryJs, categoryTpl] = await Promise.all([
        source("public/js/category.js"),
        source("templates/category.html.tt2"),
    ]);

    assert.match(categoryTpl, /id="category-archive-filter"/);
    assert.match(categoryJs, /Category\.filterArchiveList/);
    assert.doesNotMatch(categoryJs, /\$\(a\)\.find\("label"\)\.text\(\)/);
});

test("right-click grid selection remains focused on bulk selection and delete", async () => {
    const gridSelection = await source("public/js/mod/index_grid_selection.js");
    assert.match(gridSelection, /function handlePointerDown\(event\)/);
    assert.match(gridSelection, /function handleContextMenuCapture\(event\)/);
    assert.match(gridSelection, /case "delete":/);
});
