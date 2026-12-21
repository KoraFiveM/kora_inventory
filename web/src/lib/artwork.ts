import type { InventoryItem, UiConfig } from "@/lib/types"

/**
 * Item name -> a safe `nui://` URL, or undefined.
 *
 * Item records reach the browser from shared item definitions any resource can
 * extend, so a name is untrusted text on the way into an `src`. Anything but a
 * plain identifier is rejected outright rather than escaped -- item names are
 * already constrained to that shape, so there is nothing legitimate to lose.
 */
function localImageUrl(base: string | undefined, name: string, extension: string) {
    if (!base) return undefined
    if (!/^[a-z0-9_-]+$/i.test(name)) return undefined
    if (!/^[a-z0-9]+$/i.test(extension)) return undefined
    return `${base.replace(/\/+$/, "")}/${name}.${extension}`
}

/** Sources outer, extensions inner: a whole source is tried before the next one. */
function urlsFor(name: string, extensions: string[], images: NonNullable<UiConfig["images"]>) {
    const urls: string[] = []
    for (const base of images.sources ?? []) {
        for (const extension of extensions) {
            const url = localImageUrl(base, name, extension)
            if (url) urls.push(url)
        }
    }
    return urls
}

/**
 * Every URL worth trying for one item's artwork, best first.
 *
 * Ordered rather than probed: there is no way to ask whether a `nui://` file
 * exists without requesting it, and an `<img onError>` chain gets that for free
 * with no HEAD requests and no manifest to keep in sync.
 */
function localArtworkCandidates(image: string, images: NonNullable<UiConfig["images"]>) {
    const filename = image.split(/[\\/]/).pop() ?? ""
    const extension = /\.([a-z0-9]+)$/i.exec(filename)?.[1]
    const name = extension ? filename.slice(0, -(extension.length + 1)) : filename
    if (!name) return []

    const extensions = extension ? [extension] : images.extensions ?? []
    return urlsFor(name, extensions, images)
}

// Item name -> the URL that last loaded, so grid redraws do not walk the
// source chain (and 404 on every earlier source) again.
const loaded = new Map<string, string>()

export function rememberArtwork(item: Pick<InventoryItem, "name">, url: string) {
    loaded.set(item.name, url)
}

export function artworkCandidates(item: Pick<InventoryItem, "name" | "image" | "imageOverride">, images: NonNullable<UiConfig["images"]>) {
    const candidates = listArtworkCandidates(item, images)
    const known = loaded.get(item.name)
    return known && candidates.includes(known) ? [known, ...candidates.filter((url) => url !== known)] : candidates
}

function listArtworkCandidates(item: Pick<InventoryItem, "name" | "image" | "imageOverride">, images: NonNullable<UiConfig["images"]>) {
    const image = typeof item.image === "string" ? item.image : ""

    // info.image is the only per-item setting that may point outside the local
    // image folder. Preserve a full URL exactly as the item supplied it.
    if (item.imageOverride && (image.startsWith("https://") || image.startsWith("nui://"))) {
        return [image]
    }

    // A filename in info.image replaces the definition filename, but stays
    // under kora_inventory/images. Normal items use their definition filename.
    if (item.imageOverride && image) {
        return localArtworkCandidates(image, images)
    }

    const candidates = image ? localArtworkCandidates(image, images) : []
    for (const url of urlsFor(item.name, images.extensions ?? [], images)) {
        if (!candidates.includes(url)) candidates.push(url)
    }
    return candidates
}
