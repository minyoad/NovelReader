import Foundation

/// Cleans a value the user pasted into a service field.
///
/// Pasting an API key out of a web page drags along characters that look like
/// nothing: zero-width spaces, word joiners and a byte-order mark, which some
/// editors keep when the key was copied from a rendered page rather than a
/// text box. `trimmingCharacters(in: .whitespacesAndNewlines)` does **not**
/// remove them — they are not whitespace as far as Unicode is concerned — so
/// the key went into `Authorization: Bearer …` intact.
///
/// A request header carrying one of these is malformed. What happened on
/// device with fish.audio was exactly that: the key ended in U+200B, and every
/// first synthesis round-tripped a header the service rejected before the
/// retry path got anywhere. From the reader it looked like "starting playback
/// takes a long time", with no error to show for it.
///
/// The same pollution breaks a base URL (a zero-width space makes `URL()`
/// return nil) and a voice reference (the service answers 400 for an id that
/// does not exist). So every field that ends up in a request goes through here.
public enum ServiceText {
    /// Every code point that is invisible but not Unicode whitespace.
    ///
    /// U+200B–U+200F zero-width space/non-joiner/joiner and directional marks,
    /// U+2060 word joiner, U+FEFF byte-order mark. Deliberately not the whole
    /// `Cf` category: that would eat the direction marks some languages need
    /// inside text, and these fields are never prose.
    private static let invisibleScalars: Set<Unicode.Scalar> = [
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{200E}", "\u{200F}",
        "\u{2060}", "\u{FEFF}",
    ]

    /// Strips invisible padding and surrounding whitespace from a pasted value.
    ///
    /// Filters by **unicode scalar**, not by `Character`. A zero-width joiner
    /// next to a letter forms a single grapheme cluster with it, so a
    /// `Character`-level filter never sees the joiner on its own and leaves it
    /// in the string — which is the bug this had when the test for
    /// `"sk-\u{200D}abc"` first ran.
    public static func clean(_ value: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: value.unicodeScalars.filter { !invisibleScalars.contains($0) })
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when `clean` would change `value` — i.e. the stored value has
    /// something in it that should not be sent.
    public static func isPolluted(_ value: String) -> Bool {
        clean(value) != value
    }
}
