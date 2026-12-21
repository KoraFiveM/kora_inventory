import { describe, expect, it } from "vitest"
import { artworkCandidates, rememberArtwork } from "@/lib/artwork"

const images = {
    sources: ["nui://kora_inventory/images", "nui://ox_inventory/web/images"],
    extensions: ["webp", "png"],
}

describe("artworkCandidates", () => {
    it("tries a whole source before moving to the next", () => {
        expect(artworkCandidates({ name: "water", image: "water.webp" }, images)).toEqual([
            "nui://kora_inventory/images/water.webp",
            "nui://ox_inventory/web/images/water.webp",
            "nui://kora_inventory/images/water.png",
            "nui://ox_inventory/web/images/water.png",
        ])
    })

    it("returns nothing when no source is configured", () => {
        expect(artworkCandidates({ name: "water", image: "water.webp" }, { extensions: ["webp"] })).toEqual([])
    })

    it("rejects names that are not plain identifiers", () => {
        expect(artworkCandidates({ name: "a b", image: "a b.webp" }, images)).toEqual([])
    })

    it("tries the remembered URL first", () => {
        rememberArtwork({ name: "bread" }, "nui://ox_inventory/web/images/bread.png")
        expect(artworkCandidates({ name: "bread", image: "bread.webp" }, images)[0]).toBe("nui://ox_inventory/web/images/bread.png")
    })

    it("keeps a full per-item URL untouched", () => {
        expect(artworkCandidates({ name: "x", image: "https://cdn.example/x.webp", imageOverride: true }, images)).toEqual(["https://cdn.example/x.webp"])
    })
})
