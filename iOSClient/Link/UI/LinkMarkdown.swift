// SPDX-FileCopyrightText: 2026 Souvera / Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Run 13.12. (Feedback Build 202612051402): Chat-Nachrichten zeigten
// literal `**...**` statt fett - Talk liefert Markdown-Inline-Formatierung
// als Rohtext, die Bubble renderte ihn unverändert. Diese Datei enthält
// einen LEICHTEN Inline-Markdown-Parser (kein Block-Layout: Überschriften,
// Listen bleiben bewusst literal - Out-of-Scope).
//
// Unterstützt (untereinander kombinierbar):
//   **text**  -> fett
//   *text*    -> kursiv
//   _text_    -> kursiv
//   `code`    -> monospaced, dezent hinterlegt
//   \*\*      -> bleibt literal ** (Escape)
//
// Robustheitsregeln (Vollständigkeit > Perfektion):
//   - Es geht NIE Text verloren: jeder nicht verbrauchte Marker (unmatched,
//     falsches Flanking, offener Marker am Ende) bleibt literal stehen.
//   - Code-Spans sind opak: innerhalb von `...` wird nichts weiter geparst.
//   - Wortgrenzen-Regel (vereinfachtes CommonMark-Flanking): Marker mitten
//     im Wort (snake_case, "2*3*4") bleiben literal.
//
// SwiftUI rendert die Stile über `inlinePresentationIntent` in Text:
// .stronglyEmphasized = fett, .emphasized = kursiv, .code = monospaced.
// Font/Farbe der Bubble bleiben unberührt (Intents relativieren sich auf
// die umgebende Schrift).
//
// unit-testbarer Referenzfall (nachgebildete Screenshot-Nachricht, Log
// evoeaabflt - viele `**Blöcke**` über mehrere Sätze gemischt):
//
//   Eingabe:
//     "Bitte **alle Blöcke prüfen** und danach *kurz* Bescheid geben. "
//     + "Der zweite Absatz hat **mehrere **Markierungen** im Satz**. "
//     + "Code wie `build.sh` bleibt mono. Ein \\* Stern und snake_case "
//     + "wie mein_wert bleiben **unverändert**."
//
//   Verhalten (verifiziert gegen die Referenzimplementierung des
//   Algorithmus; kein Zeichen der Nachricht geht verloren):
//     - "alle Blöcke prüfen" fett, "kurz" kursiv
//     - zweiter Satz: nur "mehrere " wird fett (das erste Paar); die
//       restlichen Marker haben kein gültiges Gegenstück und bleiben
//       ALS LITERAL STEHEN - nichts wird verschluckt
//     - "build.sh" monospaced, "\\*" -> "*", "mein_wert" literal
//     - "**unverändert**" fett

import SwiftUI

/// Leichter Inline-Markdown-Parser für Chat-Bubbles (Run 13.12.).
enum LinkMarkdown {

    /// Stil-Flags eines Ausschnitts (kombinierbar: `**fett *kursiv***`).
    struct Style: OptionSet, Equatable {
        let rawValue: UInt8
        static let bold = Style(rawValue: 1 << 0)
        static let italic = Style(rawValue: 1 << 1)
        static let code = Style(rawValue: 1 << 2)
    }

    // MARK: - Öffentliche Einstiegspunkte

    /// Reiner Text -> AttributedString mit Inline-Stilen (unit-testbar).
    static func attributed(_ text: String) -> AttributedString {
        let chars = Array(text)
        let parsed = parse(chars)
        let merged = mergedSpans(parsed)
        var output = AttributedString()
        for (range, style) in merged {
            var piece = AttributedString(String(chars[range]))
            applyStyles(style, to: &piece)
            output += piece
        }
        return output
    }

    /// Variante für bereits attributierte Bubbles (Mention-Pills, Links):
    /// der Parser läuft über die Plain-Zeichen des `base`, und die Ausgabe
    /// wird span-weise aus dem UNVERÄNDerten Original kopiert - so bleiben
    /// alle vorhandenen Attribute (Pill-Hintergrund, link) erhalten, ohne
    /// dass Ranges im `base` mutiert werden müssen. Verbrauchte Marker und
    /// Escape-Backslashes fallen einfach weg.
    static func attributed(_ base: AttributedString) -> AttributedString {
        let plain = Array(base.characters)
        // Fast path: kein Marker/Escape im Text -> nichts zu tun.
        guard plain.contains(where: { $0 == "*" || $0 == "_" || $0 == "`" || $0 == "\\" }) else {
            return base
        }
        let parsed = parse(plain)
        let merged = mergedSpans(parsed)
        // Fast path: Parser hat nichts verbraucht und nichts gestylt.
        guard parsed.consumed.count > 0 || merged.contains(where: { $1 != [] }) else {
            return base
        }
        // Zeichenposition -> AttributedString.Index (base bleibt NICHT
        // mutiert, daher bleiben alle Indizes gültig).
        var indices: [AttributedString.Index] = []
        indices.reserveCapacity(plain.count)
        // Run 13.12.: base.index(after:) existiert an AttributedString
        // nicht (CI-Befund 101) - die CharacterView-Indices liefern die
        // Positionen sequenziell.
        for charIndex in base.characters.indices {
            indices.append(charIndex)
        }
        func slice(_ range: Range<Int>) -> AttributedSubstring {
            let upper = range.upperBound < indices.count ? indices[range.upperBound] : base.endIndex
            return base[indices[range.lowerBound]..<upper]
        }
        var output = AttributedString()
        for (range, style) in merged {
            // Text + ALLE Original-Attribute dieses Ausschnitts kopieren.
            var piece = AttributedString(slice(range))
            if style != [] {
                var intent: InlinePresentationIntent = []
                if style.contains(.bold) { intent.insert(.stronglyEmphasized) }
                if style.contains(.italic) { intent.insert(.emphasized) }
                if style.contains(.code) { intent.insert(.code) }
                piece.inlinePresentationIntent = intent
                // "Dezent hinterlegt" nur, wenn der Ausschnitt nicht schon
                // einen eigenen Hintergrund trägt (Mention-Pill).
                if style.contains(.code), piece.backgroundColor == nil {
                    piece.backgroundColor = Color.primary.opacity(0.08)
                }
            }
            output += piece
        }
        return output
    }

    // MARK: - Tokenizer

    private enum MarkerKind {
        case bold, italic, code
        var style: Style {
            switch self {
            case .bold: return .bold
            case .italic: return .italic
            case .code: return .code
            }
        }
    }

    private enum Token {
        /// Klartext (auch das Zeichen hinter einem Escape-Backslash).
        case text(Range<Int>)
        /// Escape-Backslash - wird aus der Ausgabe entfernt.
        case dropped(Range<Int>)
        /// Marker- Sequenz (z. B. `**`) mit Öffnungs-Flanking.
        case marker(kind: MarkerKind, range: Range<Int>, canOpen: Bool)
    }

    /// Zeichen, die ein Backslash escapen kann (`\*`, `\_`, `` \` ``, `\\`).
    private static let escapable: Set<Character> = ["*", "_", "`", "\\"]

    private static func tokenize(_ chars: [Character]) -> [Token] {
        var tokens: [Token] = []
        var i = 0
        var codeOpen = false
        var textStart: Int?

        func flushText(upto end: Int) {
            if let start = textStart {
                tokens.append(.text(start..<end))
                textStart = nil
            }
        }

        while i < chars.count {
            let c = chars[i]
            // Escape (nur ausserhalb von Code - dort ist alles literal).
            if !codeOpen, c == "\\", i + 1 < chars.count, escapable.contains(chars[i + 1]) {
                flushText(upto: i)
                tokens.append(.dropped(i..<i + 1))
                tokens.append(.text(i + 1..<i + 2))
                i += 2
                continue
            }
            if c == "`" {
                flushText(upto: i)
                tokens.append(.marker(kind: .code, range: i..<i + 1, canOpen: true))
                codeOpen.toggle()
                i += 1
                continue
            }
            if codeOpen {
                // Code-Span ist opak: keine Marker innerhalb.
                if textStart == nil { textStart = i }
                i += 1
                continue
            }
            if c == "*", i + 1 < chars.count, chars[i + 1] == "*" {
                flushText(upto: i)
                tokens.append(.marker(kind: .bold, range: i..<i + 2, canOpen: canOpen(chars, at: i, length: 2)))
                i += 2
                continue
            }
            if c == "*" || c == "_" {
                flushText(upto: i)
                tokens.append(.marker(kind: .italic, range: i..<i + 1, canOpen: canOpen(chars, at: i, length: 1)))
                i += 1
                continue
            }
            if textStart == nil { textStart = i }
            i += 1
        }
        flushText(upto: chars.count)
        return tokens
    }

    /// Wortgrenzen-Regel (vereinfachtes CommonMark-Flanking): ein Marker
    /// kann öffnen, wenn kein Wortzeichen davor steht und danach kein
    /// Whitespace folgt. Sonst bleibt er literal (snake_case, "2*3*4").
    private static func canOpen(_ chars: [Character], at index: Int, length: Int) -> Bool {
        let before = index > 0 ? chars[index - 1] : nil
        let after = index + length < chars.count ? chars[index + length] : nil
        func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        let beforeIsWord = before.map(isWordChar) ?? false
        let afterIsWhitespace = after.map(\.isWhitespace) ?? false
        return !beforeIsWord && !afterIsWhitespace
    }

    // MARK: - Auflösung

    private struct Span {
        var range: Range<Int>
        /// IDs der offenen Marker, die diesen Ausschnitt stilisieren
        /// (IDs statt Flags: bei kreuzenden gleichen Markern kann der
        /// Retrospektiv-Schritt gezielt EINEN Beitrag entfernen).
        var openerIds: Set<Int>
    }

    private struct Parsed {
        var spans: [Span] = []
        /// Verbrauchte Quell-Ranges (geschlossene Marker + Escape-
        /// Backslashes) - im String-Fall implizit weg, im AttributedString-
        /// Fall explizit nicht kopiert.
        var consumed: [Range<Int>] = []
        /// openerId -> MarkerKind (IDs sind Array-Indizes).
        var kinds: [MarkerKind] = []
    }

    private static func parse(_ chars: [Character]) -> Parsed {
        var result = Parsed()
        struct Open { let id: Int; let kind: MarkerKind; let contentStart: Int; let range: Range<Int> }
        var stack: [Open] = []

        func activeIds() -> Set<Int> { Set(stack.map(\.id)) }
        func appendContent(_ range: Range<Int>, ids: Set<Int>) {
            guard !range.isEmpty else { return }
            result.spans.append(Span(range: range, openerIds: ids))
        }

        for token in tokenize(chars) {
            switch token {
            case .text(let range):
                appendContent(range, ids: activeIds())
            case .dropped(let range):
                result.consumed.append(range)
            case .marker(let kind, let range, let canOpen):
                if let top = stack.last, top.kind == kind {
                    // Schliessen: der Inhalt zwischen contentStart und
                    // Marker wurde im Walk bereits als Text-Spans MIT dem
                    // aktiven Stil emittiert (Text-Tokens tragen ihre
                    // Stile zum Emissionszeitpunkt) - hier wird nur der
                    // Marker selbst verbraucht und der Stapel geräumt.
                    // Ausnahme: leerer Inhalt (z. B. "****") - nicht
                    // schliessen, Marker bleibt literal (kein Textverlust).
                    if top.contentStart == range.lowerBound {
                        result.spans.append(Span(range: range, openerIds: []))
                    } else {
                        result.consumed.append(range)
                        stack.removeLast()
                    }
                } else if canOpen {
                    let id = result.kinds.count
                    result.kinds.append(kind)
                    stack.append(Open(id: id, kind: kind, contentStart: range.upperBound, range: range))
                } else {
                    // Falsches Flanking: Marker bleibt literal.
                    result.spans.append(Span(range: range, openerIds: []))
                }
            }
        }
        // Eingabe-Ende: noch offene Marker bleiben literal, und ihr Stil-
        // Beitrag wird retrospektiv aus allen Spans ab ihrem Inhaltstart
        // entfernt ("unmatched Marker bleiben literal").
        for open in stack {
            result.spans.append(Span(range: open.range, openerIds: []))
        }
        for open in stack {
            for i in result.spans.indices where result.spans[i].range.lowerBound >= open.contentStart {
                result.spans[i].openerIds.remove(open.id)
            }
        }
        return result
    }

    /// Spans nach Quellposition sortieren und gleichstilige Nachbarn
    /// zusammenfassen -> partitionierte Ausgabe-Ranges mit Stil.
    private static func mergedSpans(_ parsed: Parsed) -> [(Range<Int>, Style)] {
        let sorted = parsed.spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var merged: [(Range<Int>, Style)] = []
        for span in sorted {
            var style: Style = []
            for id in span.openerIds { style.insert(parsed.kinds[id].style) }
            if let last = merged.last,
               last.0.upperBound == span.range.lowerBound,
               last.1 == style {
                merged[merged.count - 1].0 = last.0.lowerBound..<span.range.upperBound
            } else {
                merged.append((span.range, style))
            }
        }
        return merged
    }

    private static func applyStyles(_ style: Style, to piece: inout AttributedString) {
        var intent: InlinePresentationIntent = []
        if style.contains(.bold) { intent.insert(.stronglyEmphasized) }
        if style.contains(.italic) { intent.insert(.emphasized) }
        if style.contains(.code) { intent.insert(.code) }
        if !intent.isEmpty {
            piece.inlinePresentationIntent = intent
        }
        if style.contains(.code) {
            piece.backgroundColor = Color.primary.opacity(0.08)
        }
    }
}
