//! The locales with number data, sorted. `src/intl/gen/numbers.mjs` writes one file each under
//! `src/intl/data`, and `build.zig` reads the list to stage them for the SDK tests.

/// Every tag with a file, sorted.
pub const all = [_][]const u8{
    "ar", "ar-EG", "bn",    "ca",    "cs",    "da",    "de",    "de-AT",   "de-CH",   "de-LI",
    "el", "en",    "en-AU", "en-CA", "en-CH", "en-GB", "en-IN", "es",      "es-419",  "es-MX",
    "fa", "fa-AF", "fi",    "fil",   "fr",    "fr-BE", "fr-CA", "fr-CH",   "he",      "hi",
    "hu", "id",    "it",    "it-CH", "ja",    "ko",    "ms",    "nb",      "nl",      "nl-BE",
    "no", "pl",    "pt",    "pt-PT", "ro",    "ru",    "sr",    "sr-Latn", "sv",      "sw",
    "ta", "th",    "tr",    "uk",    "ur",    "vi",    "zh",    "zh-HK",   "zh-Hant",
};
