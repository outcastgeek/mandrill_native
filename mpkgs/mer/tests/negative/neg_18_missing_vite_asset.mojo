# expected-error: StaticAssetError: asset path is absent from compile-time Vite manifest
"""Negative proof #18: Referencing a static asset absent from the compile-time Vite manifest MUST fail to compile."""

from std.collections import Array
from mer.assets import ViteAssetManifest, ViteManifestEntry


comptime TEST_MANIFEST_ENTRIES: Array[ViteManifestEntry, 2] = [
    ViteManifestEntry(
        StaticString("css/styles.css"),
        StaticString("/static/css/styles.DVnnjMk2.css"),
    ),
    ViteManifestEntry(
        StaticString("js/home.js"),
        StaticString("/static/js/home.K7zSkPUU.js"),
    ),
]
comptime TEST_MANIFEST = ViteAssetManifest[2, TEST_MANIFEST_ENTRIES]


def main():
    # `js/missing.js` is NOT in `TEST_MANIFEST` -> MUST fail `comptime assert`!
    _ = TEST_MANIFEST.url_for["js/missing.js"]()
