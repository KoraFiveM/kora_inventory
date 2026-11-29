'use strict';

// Links kora_inventory's item artwork into the optional image-path stub
// resources (KoraFiveM/ox_inventory and KoraFiveM/qb-inventory), so legacy NUI
// URLs such as nui://ox_inventory/web/images/water.png resolve to kora's art
// without a second copy of every file. See docs/compatibility.md.
//
// Why it lives here, in JavaScript (each point checked on FXServer 38621):
//   - nui://<name>/<path> is served from the running resource literally named
//     <name>; `provide` is not consulted. The files have to exist inside a
//     resource folder called ox_inventory / qb-inventory.
//   - Lua cannot create links (os.execute is disabled, io.popen only lists).
//     Node can, but only inside resources this one may write to, which takes
//     `add_filesystem_permission kora_inventory write <stub>` in server.cfg.
//   - The script sandbox refuses `..` in a path, so link targets are absolute.
//     They are rebuilt from GetResourcePath() on every start: any folder layout
//     works, and a moved server folder heals itself on the next start.
//   - kora_inventory provides the stub names. Once it has started, `start
//     ox_inventory` resolves to kora_inventory itself and can never start the
//     stub, so the stubs are started from here, while kora_inventory is still
//     starting and the names still resolve to the stub folders.
//
// Diagnostics go through Kora.logging via server/compat/image_stubs.lua.

const fs = require('fs');
const path = require('path');

const MARKER = 'kora_inventory_image_stub';
// Stub resource name -> the folder its legacy URLs point into, and which names
// those URLs use. Only those names are linked: FXServer packs a link's bytes
// under every name it has, so each extra name grows the players' download.
const STUBS = Object.freeze({
    // ox convention: <image path>/<item name>.png
    ox_inventory: Object.freeze({ folder: 'web/images', definitionImages: false }),
    // qb convention: <image path>/<QBCore.Shared.Items[name].image>, and the
    // <item name>.png some scripts build by hand.
    'qb-inventory': Object.freeze({ folder: 'html/images', definitionImages: true }),
});
// kora_inventory's artwork folders, best first: images/ is what kora's own UI
// shows; html/images is the bundled legacy qb PNG set and only fills gaps.
const SOURCES = Object.freeze(['images', 'html/images']);
// Same order as the default Config.kora_inventory.ui.images.extensions.
const EXTENSIONS = Object.freeze(['webp', 'png', 'gif', 'jpg']);
const IMAGE_FILE = /^[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*\.(?:webp|png|gif|jpe?g|svg|bmp)$/i;
const ITEM_NAME = /^[A-Za-z0-9_-]+$/;
// Names this helper created, kept in the stub's root (outside the packed image
// folder) so stale links can be removed without touching the owner's files.
const STATE_FILE = '.kora_image_links.json';
// Windows without the symlink privilege, and filesystems without symlinks.
const SYMLINK_UNSUPPORTED = new Set(['EPERM', 'ENOTSUP', 'EOPNOTSUPP', 'ENOSYS']);
const LOG_EVENT = 'kora_inventory:internal:imageLinks';

function unique(list) {
    return [...new Set(list)];
}

function splitExtension(filename) {
    const dot = filename.lastIndexOf('.');
    return dot > 0 ? [filename.slice(0, dot), filename.slice(dot + 1)] : [filename, ''];
}

// A plain filename from a definition's `image`, or null for URLs and paths.
function imageFilename(image) {
    if (typeof image !== 'string' || image.includes('://')) return null;
    const file = image.split(/[\\/]/).pop();
    return file && IMAGE_FILE.test(file) ? file : null;
}

// An explicit filename first, then the same base name in every extension.
function fileCandidates(filename) {
    const [base] = splitExtension(filename);
    return unique([filename, ...EXTENSIONS.map((extension) => `${base}.${extension}`)]);
}

// What kora's UI would show for the item (web/src/lib/artwork.ts): its image
// filename, then <name>.<ext>.
function itemCandidates(item) {
    const file = imageFilename(item.image);
    return unique([
        ...(file ? fileCandidates(file) : []),
        ...EXTENSIONS.map((extension) => `${item.name}.${extension}`),
    ]);
}

// One Map(filename -> absolute path) per SOURCES folder, in priority order.
function indexSources(fsApi, koraRoot) {
    return SOURCES.map((folder) => {
        const directory = path.join(koraRoot, folder);
        const files = new Map();
        let names = [];
        try {
            names = fsApi.readdirSync(directory);
        } catch (_) {
            return files;
        }
        for (const name of names) {
            if (!IMAGE_FILE.test(name)) continue;
            const file = path.join(directory, name);
            try {
                if (fsApi.statSync(file).isFile()) files.set(name, file);
            } catch (_) {
                // A dangling link in kora's own folder is simply skipped.
            }
        }
        return files;
    });
}

function resolve(sources, candidates) {
    for (const files of sources) {
        for (const candidate of candidates) {
            const file = files.get(candidate);
            if (file) return file;
        }
    }
    return null;
}

// Map(link name -> absolute target) for one stub. Each name points at the art
// kora's UI shows for the item. With definitionImages, the definition's own
// image filename is linked first; <item name>.png is linked last and wins.
function planLinks(sources, items, options = {}) {
    const plan = new Map();
    const add = (name, candidates) => {
        if (!IMAGE_FILE.test(name)) return;
        const target = resolve(sources, candidates);
        if (target) plan.set(name, target);
    };

    const definitions = (Array.isArray(items) ? items : Object.values(items || {}))
        .filter((item) => item && typeof item.name === 'string' && ITEM_NAME.test(item.name));
    if (options.definitionImages) {
        for (const item of definitions) {
            const file = imageFilename(item.image);
            if (file) add(file, itemCandidates(item));
        }
    }
    for (const item of definitions) add(`${item.name}.png`, itemCandidates(item));

    return plan;
}

function isInside(file, root) {
    const relative = path.relative(root, file);
    return relative !== '' && !relative.startsWith('..') && !path.isAbsolute(relative);
}

function readOwned(fsApi, stateFile) {
    try {
        const state = JSON.parse(fsApi.readFileSync(stateFile, 'utf8'));
        return new Set(Array.isArray(state.links) ? state.links.filter((name) => typeof name === 'string') : []);
    } catch (_) {
        return new Set();
    }
}

function sameBytes(fsApi, a, b) {
    try {
        if (fsApi.statSync(a).size !== fsApi.statSync(b).size) return false;
        return fsApi.readFileSync(a).equals(fsApi.readFileSync(b));
    } catch (_) {
        return false;
    }
}

// Is `file` already the right link? A symbolic link must name the exact
// target; a hard link (the Windows fallback) must be the same file on disk.
function isCurrent(fsApi, info, file, target) {
    try {
        if (info.isSymbolicLink()) return fsApi.readlinkSync(file) === target;
        if (!info.isFile()) return false;
        const linked = fsApi.statSync(target);
        return info.ino === linked.ino && info.dev === linked.dev;
    } catch (_) {
        return false;
    }
}

// Makes stubRoot/folder match the plan. Never overwrites a file or link the
// server owner put there; an identical copy (left by the old copying stub) is
// replaced by a link. Returns counts plus `changed` and `denied`.
function syncFolder(fsApi, options) {
    const { stubRoot, folder, koraRoot, plan } = options;
    const directory = path.join(stubRoot, folder);
    const stateFile = path.join(stubRoot, STATE_FILE);
    const owned = readOwned(fsApi, stateFile);
    const linked = new Set();
    const present = new Set();
    const report = {
        created: 0, replaced: 0, removed: 0, unchanged: 0, kept: 0, failed: 0,
        mode: 'symlink', changed: false, denied: false,
    };
    let hardLinks = false;

    const link = (target, file) => {
        if (!hardLinks) {
            try {
                fsApi.symlinkSync(target, file, 'file');
                return;
            } catch (err) {
                if (!SYMLINK_UNSUPPORTED.has(err && err.code)) throw err;
                hardLinks = true;
                report.mode = 'hardlink';
            }
        }
        fsApi.linkSync(target, file);
    };

    // Per-file failures are counted; a sandbox refusal aborts the whole stub.
    const attempt = (fn) => {
        try {
            fn();
            return true;
        } catch (err) {
            if (err && err.code === 'ERR_ACCESS_DENIED') throw err;
            report.failed += 1;
            return false;
        }
    };

    try {
        fsApi.mkdirSync(directory, { recursive: true });

        for (const name of fsApi.readdirSync(directory)) {
            present.add(name);
            const file = path.join(directory, name);
            let info;
            try {
                info = fsApi.lstatSync(file);
            } catch (_) {
                continue;
            }
            if (info.isDirectory()) continue;

            const target = plan.get(name);
            // A plain file is only ours while it is still a hard link (nlink 2+);
            // one the owner wrote over our link has nlink 1 and is theirs.
            let ours = owned.has(name) && (info.isSymbolicLink() || info.nlink > 1);
            if (!ours && info.isSymbolicLink()) {
                try {
                    ours = isInside(path.resolve(directory, fsApi.readlinkSync(file)), koraRoot);
                } catch (_) {
                    // Unreadable link: not provably ours, so it is left alone.
                }
            }

            if (!target) {
                if (ours && attempt(() => fsApi.unlinkSync(file))) report.removed += 1;
                continue;
            }
            if (isCurrent(fsApi, info, file, target)) {
                linked.add(name);
                report.unchanged += 1;
                continue;
            }
            if (!ours && !(info.isFile() && sameBytes(fsApi, file, target))) {
                report.kept += 1;
                continue;
            }
            if (attempt(() => { fsApi.unlinkSync(file); link(target, file); })) {
                linked.add(name);
                report.replaced += 1;
            }
        }

        for (const [name, target] of plan) {
            if (present.has(name)) continue;
            if (attempt(() => link(target, path.join(directory, name)))) {
                linked.add(name);
                report.created += 1;
            }
        }

        const names = [...linked].sort();
        if (names.length !== owned.size || names.some((name) => !owned.has(name))) {
            fsApi.writeFileSync(stateFile, `${JSON.stringify({ links: names }, null, 1)}\n`);
        }
    } catch (err) {
        if (!err || err.code !== 'ERR_ACCESS_DENIED') throw err;
        report.denied = true;
    }

    report.changed = report.created + report.replaced + report.removed > 0;
    report.linked = linked.size;
    return report;
}

// ---------------------------------------------------------------------------
// FXServer wiring. Everything above is plain Node and covered by
// test/image_links.test.js.

function log(level, code, message, fields) {
    emit(LOG_EVENT, level, code, message, fields || {});
}

function stubResources() {
    const found = [];
    for (let index = 0; index < GetNumResources(); index += 1) {
        const name = GetResourceByFindIndex(index);
        if (typeof name === 'string' && GetResourceMetadata(name, MARKER, 0) === 'yes') found.push(name);
    }
    return found;
}

function loadItems() {
    try {
        return exports.kora_core.allShared('items') || [];
    } catch (err) {
        log('warn', 'items_unavailable', 'item definitions unavailable; linking artwork by filename only', {
            error: String((err && err.message) || err),
        });
        return [];
    }
}

// Starts or repacks a stub. Only valid while kora_inventory is starting: that
// is the one window in which the stub's name resolves to the stub itself.
function startStub(stub, changed) {
    const state = GetResourceState(stub);
    if (state === 'started' && changed) {
        ExecuteCommand(`restart ${stub}`);
    } else if (state === 'stopped') {
        ExecuteCommand(`ensure ${stub}`);
    } else {
        return;
    }
    if (GetResourceState(stub) !== 'started') {
        log('warn', 'stub_not_started', `${stub} did not start`, {
            resource: stub,
            hint: `if server.cfg restricts commands: add_ace resource.${GetCurrentResourceName()} command.ensure allow`,
        });
    }
}

function run() {
    const self = GetCurrentResourceName();
    const koraRoot = path.resolve(GetResourcePath(self));
    const stubs = stubResources();
    if (stubs.length === 0) return;

    const sources = indexSources(fs, koraRoot);
    const items = loadItems();

    for (const stub of stubs) {
        const spec = STUBS[stub];
        if (!spec) {
            log('warn', 'unknown_stub', `${stub} is marked ${MARKER} but is not a known image path`, { resource: stub });
            continue;
        }
        const stubRoot = path.resolve(GetResourcePath(stub));
        // The name resolved back to kora_inventory through `provide`.
        if (stubRoot === koraRoot) continue;

        const folder = spec.folder;
        const plan = planLinks(sources, items, spec);
        const report = syncFolder(fs, { stubRoot, folder, koraRoot, plan });
        if (report.denied) {
            log('warn', 'permission_missing', `cannot link item artwork into ${stub}; add the line below to server.cfg`, {
                resource: stub,
                add: `add_filesystem_permission ${self} write ${stub}`,
            });
        } else {
            log(report.failed > 0 ? 'warn' : 'info', 'synced', `${stub}/${folder}: ${report.linked} artwork links`, {
                resource: stub,
                mode: report.mode,
                created: report.created,
                replaced: report.replaced,
                removed: report.removed,
                unchanged: report.unchanged,
                kept: report.kept,
                failed: report.failed,
            });
        }
        startStub(stub, report.changed);
    }

    // `restart ox_inventory` stops the stub and then resolves the start back
    // to kora_inventory. Say so instead of leaving the artwork silently gone.
    // The timer never fires when kora_inventory itself is stopping.
    on('onResourceStop', (name) => {
        if (!stubs.includes(name)) return;
        setTimeout(() => {
            log('warn', 'stub_stopped', `${name} stopped; start/ensure/restart ${name} resolve to ${self}, so restart ${self} to start it again`, {
                resource: name,
            });
        }, 0);
    });
}

if (typeof module === 'object' && module && module.exports) {
    module.exports = { STUBS, SOURCES, EXTENSIONS, STATE_FILE, indexSources, planLinks, syncFolder };
}

if (typeof GetCurrentResourceName === 'function') {
    try {
        run();
    } catch (err) {
        log('error', 'failed', 'artwork linking for the image-path stubs failed', {
            error: String((err && err.stack) || err),
        });
    }
}
