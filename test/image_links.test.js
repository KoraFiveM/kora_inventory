'use strict';

// Plain-Node test for server/compat/image_links.js (no FXServer needed).
// Run from the repo root: node --test test/image_links.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');

const links = require('../server/compat/image_links.js');

function tree() {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'kora-image-links-'));
    const kora = path.join(root, '[pre]', 'kora_inventory');
    const stub = path.join(root, '[compat]', 'nested', 'ox_inventory');
    const write = (file, body) => {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, body);
    };
    write(path.join(kora, 'images', 'water_bottle.webp'), 'webp-water');
    write(path.join(kora, 'images', 'bandage.png'), 'png-bandage');
    write(path.join(kora, 'images', 'phone.webp'), 'webp-phone');
    write(path.join(kora, 'images', 'custom.png'), 'kora-custom');
    write(path.join(kora, 'html', 'images', 'water_bottle.png'), 'legacy-water');
    write(path.join(kora, 'html', 'images', 'lockpick.png'), 'legacy-lockpick');
    write(path.join(kora, 'html', 'images', 'README.md'), 'not art');
    write(path.join(stub, 'web', 'images', '.gitkeep'), '');
    return { root, kora, stub, write };
}

const ITEMS = [
    { name: 'water', image: 'water_bottle.png' },
    { name: 'bandage' },
    { name: 'lockpick', image: 'lockpick.png' },
    { name: 'phone', image: 'https://example.com/phone.png' },
    { name: '../evil', image: 'bandage.png' },
    { name: 'ghost', image: 'ghost.png' },
];

function plan(kora, items = ITEMS, stub = 'qb-inventory') {
    return links.planLinks(links.indexSources(fs, kora), items, links.STUBS[stub]);
}

function sync(kora, stub, options = {}) {
    return links.syncFolder(options.fsApi || fs, {
        stubRoot: stub,
        folder: 'web/images',
        koraRoot: kora,
        plan: options.plan || plan(kora),
    });
}

test('qb plan: definition image filenames and <name>.png, showing what the kora UI shows', () => {
    const { kora } = tree();
    const result = plan(kora);
    const at = (name) => result.get(name) && path.relative(kora, result.get(name));

    assert.equal(at('water_bottle.png'), path.join('images', 'water_bottle.webp'), 'kora art beats the legacy PNG');
    assert.equal(at('water.png'), path.join('images', 'water_bottle.webp'), '<name>.png uses the item image');
    assert.equal(at('bandage.png'), path.join('images', 'bandage.png'));
    assert.equal(at('lockpick.png'), path.join('html', 'images', 'lockpick.png'), 'legacy set fills a gap');
    assert.equal(at('phone.png'), path.join('images', 'phone.webp'), 'URL images fall back to the item name');
    assert.equal(result.has('water_bottle.webp'), false, 'files no item asks for are not linked (download size)');
    assert.equal(result.has('custom.png'), false);
    assert.equal(result.has('ghost.png'), false, 'missing art is not linked');
    assert.deepEqual([...result.keys()].sort(), ['bandage.png', 'lockpick.png', 'phone.png', 'water.png', 'water_bottle.png']);
    for (const target of result.values()) assert.ok(path.isAbsolute(target), 'targets are absolute');
});

test('ox plan: only <item name>.png', () => {
    const { kora } = tree();
    const result = plan(kora, ITEMS, 'ox_inventory');
    assert.deepEqual([...result.keys()].sort(), ['bandage.png', 'lockpick.png', 'phone.png', 'water.png']);
    assert.equal(path.relative(kora, result.get('water.png')), path.join('images', 'water_bottle.webp'));
});

test('sync creates symlinks, keeps owner files and is idempotent', () => {
    const { kora, stub, write } = tree();
    const dir = path.join(stub, 'web', 'images');
    write(path.join(dir, 'custom.png'), 'owner-custom');
    write(path.join(dir, 'lockpick.png'), 'owner-lockpick');
    write(path.join(dir, 'bandage.png'), 'png-bandage');
    fs.symlinkSync('/somewhere/else.png', path.join(dir, 'phone.png'));

    const first = sync(kora, stub);
    assert.equal(first.denied, false);
    assert.equal(first.changed, true);
    assert.equal(first.mode, 'symlink');
    assert.equal(first.kept, 2, 'a planned name the owner already filled (file or link) is kept');
    assert.equal(first.replaced, 1, 'an identical copy is replaced by a link');

    const water = path.join(dir, 'water.png');
    assert.ok(fs.lstatSync(water).isSymbolicLink());
    assert.equal(fs.readlinkSync(water), path.join(kora, 'images', 'water_bottle.webp'));
    assert.equal(fs.readFileSync(water, 'utf8'), 'webp-water');
    assert.ok(fs.lstatSync(path.join(dir, 'bandage.png')).isSymbolicLink());
    assert.equal(fs.readFileSync(path.join(dir, 'lockpick.png'), 'utf8'), 'owner-lockpick');
    assert.equal(fs.readFileSync(path.join(dir, 'custom.png'), 'utf8'), 'owner-custom', 'unplanned owner files are untouched');
    assert.equal(fs.readlinkSync(path.join(dir, 'phone.png')), '/somewhere/else.png');
    assert.equal(fs.readFileSync(path.join(dir, '.gitkeep'), 'utf8'), '');

    const state = JSON.parse(fs.readFileSync(path.join(stub, links.STATE_FILE), 'utf8'));
    assert.ok(state.links.includes('water.png'));
    assert.equal(state.links.includes('custom.png'), false);
    assert.equal(state.links.includes('lockpick.png'), false);

    const second = sync(kora, stub);
    assert.equal(second.changed, false);
    assert.equal(second.unchanged, first.linked);
});

test('sync removes its own stale links and repairs moved targets', () => {
    const { root, kora, stub } = tree();
    const dir = path.join(stub, 'web', 'images');
    sync(kora, stub);

    fs.unlinkSync(path.join(kora, 'html', 'images', 'lockpick.png'));
    const removed = sync(kora, stub);
    assert.equal(removed.changed, true);
    assert.equal(fs.existsSync(path.join(dir, 'lockpick.png')), false);

    // The whole server folder moves: old absolute links dangle until the next sync.
    const moved = path.join(root, '[pre]', 'renamed', 'kora_inventory');
    fs.mkdirSync(path.dirname(moved), { recursive: true });
    fs.renameSync(kora, moved);
    const repaired = sync(moved, stub);
    assert.equal(repaired.changed, true);
    assert.equal(fs.readlinkSync(path.join(dir, 'water.png')), path.join(moved, 'images', 'water_bottle.webp'));
    assert.equal(fs.readFileSync(path.join(dir, 'water.png'), 'utf8'), 'webp-water');
});

test('falls back to hard links where symlinks are refused (Windows without the privilege)', () => {
    const { kora, stub } = tree();
    const noSymlinks = Object.assign(Object.create(fs), {
        symlinkSync() {
            const err = new Error('operation not permitted');
            err.code = 'EPERM';
            throw err;
        },
    });
    const first = sync(kora, stub, { fsApi: noSymlinks });
    assert.equal(first.mode, 'hardlink');
    const water = path.join(stub, 'web', 'images', 'water.png');
    assert.equal(fs.lstatSync(water).isSymbolicLink(), false);
    assert.equal(fs.statSync(water).ino, fs.statSync(path.join(kora, 'images', 'water_bottle.webp')).ino);

    const second = sync(kora, stub, { fsApi: noSymlinks });
    assert.equal(second.changed, false, 'hard links are recognised as current');

    // The owner writes their own file over one of the hard links.
    fs.unlinkSync(water);
    fs.writeFileSync(water, 'owner-water');
    const third = sync(kora, stub, { fsApi: noSymlinks });
    assert.equal(third.kept, 1);
    assert.equal(fs.readFileSync(water, 'utf8'), 'owner-water', 'an owner file replacing a hard link is not overwritten');
});

test('a missing add_filesystem_permission is reported, not thrown', () => {
    const { kora, stub } = tree();
    const sandboxed = Object.assign(Object.create(fs), {
        symlinkSync() {
            const err = new Error('Access to this API has been restricted');
            err.code = 'ERR_ACCESS_DENIED';
            throw err;
        },
    });
    const report = sync(kora, stub, { fsApi: sandboxed });
    assert.equal(report.denied, true);
    assert.equal(fs.existsSync(path.join(stub, links.STATE_FILE)), false);
});

test('the stub table matches the two legacy URL folders', () => {
    assert.deepEqual(links.STUBS, {
        ox_inventory: { folder: 'web/images', definitionImages: false },
        'qb-inventory': { folder: 'html/images', definitionImages: true },
    });
});
