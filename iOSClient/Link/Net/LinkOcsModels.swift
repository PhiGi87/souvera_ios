// SPDX-FileCopyrightText: 2026 Souvera / Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Ported from souvera_android link/net/OcsModels.kt — the Nextcloud Talk ("Link") OCS API model layer.

import Foundation
import SwiftUI
import UIKit

/// Generic Nextcloud OCS v2 response envelope: `{ocs: {meta, data}}`.
struct OcsEnvelope<T: Decodable>: Decodable {
    let ocs: OcsBody<T>
}

struct OcsBody<T: Decodable>: Decodable {
    let meta: OcsMeta
    let data: T?
}

struct OcsMeta: Decodable {
    let status: String?
    let statuscode: Int
    let message: String?
}

/// A Talk ("Link") conversation as returned by `spreed`'s room API (v4).
struct LinkConversation: Decodable, Identifiable {
    let token: String
    let displayName: String
    let type: Int
    let unreadMessages: Int
    let hasCall: Bool
    let lastActivity: TimeInterval
    /// `lastMessage` is a chat-message object, or `[]`/absent when none — decoded loosely.
    let lastMessage: LinkChatMessage?
    /// Zuletzt gelesene Nachrichten-ID (Talk liefert sie im Raum-Objekt) -
    /// Basis für die "Neue Nachrichten"-Trennlinie und den Read-Marker.
    let lastReadMessage: Int64
    /// Talk participant type: 1 = owner, 2 = moderator, 3 = user, 4 = guest.
    /// Löschen einer Konversation erfordert Owner oder Moderator.
    let participantType: Int
    /// Avatar-Version (Cache-Busting für den Raum-Avatar).
    let avatarVersion: String
    /// True, wenn der Raum einen eigenen Avatar hat.
    let isCustomAvatar: Bool
    /// Numerische Raum-ID (Signaling-"roomid" für WebSocket/Typing).
    let roomId: Int
    /// Lobby-Status des Raums (0 = aus, 1 = an) - Grundlage für den
    /// Lobby-Toggle in den Raum-Einstellungen (Run 15.09.); var, damit
    /// toggleLobby den Stand sofort am currentRoom spiegeln kann.
    var lobbyState: Int

    var id: String { token }

    /// Nur Owner/Moderatoren dürfen einen Channel löschen.
    var canDelete: Bool { participantType == 1 || participantType == 2 }
    /// Teilnehmer hinzufügen erfordert ebenfalls Owner-/Moderator-Recht.
    var canManage: Bool { participantType == 1 || participantType == 2 }

    enum CodingKeys: String, CodingKey {
        case token, displayName, type, unreadMessages, hasCall, lastActivity, lastMessage, participantType, avatarVersion, isCustomAvatar, lastReadMessage, roomId = "id"
        case lobbyState
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decode(String.self, forKey: .token)
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        type = (try? c.decode(Int.self, forKey: .type)) ?? 0
        unreadMessages = (try? c.decode(Int.self, forKey: .unreadMessages)) ?? 0
        hasCall = (try? c.decode(Bool.self, forKey: .hasCall)) ?? false
        lastActivity = (try? c.decode(TimeInterval.self, forKey: .lastActivity)) ?? 0
        lastReadMessage = (try? c.decode(Int64.self, forKey: .lastReadMessage)) ?? 0
        // Server sends `[]` when there is no last message; that fails object decoding, so tolerate it.
        lastMessage = try? c.decode(LinkChatMessage.self, forKey: .lastMessage)
        participantType = (try? c.decode(Int.self, forKey: .participantType)) ?? 0
        avatarVersion = (try? c.decode(String.self, forKey: .avatarVersion)) ?? ""
        lobbyState = (try? c.decode(Int.self, forKey: .lobbyState)) ?? 0
        isCustomAvatar = (try? c.decode(Bool.self, forKey: .isCustomAvatar)) ?? false
        roomId = (try? c.decode(Int.self, forKey: .roomId)) ?? 0
    }

    /// Last message preview text; falls back to a file marker for shared files.
    func lastMessageText() -> String {
        guard let msg = lastMessage else { return "" }
        if let file = msg.fileName() { return "📎 \(file)" }
        return msg.displayText()
    }

    var isOneToOne: Bool { type == LinkRoomType.oneToOne.rawValue }
    /// Öffentlicher Raum (Gäste können über den Link beitreten) - Talk bildet
    /// das über den Raumtyp `public` ab (kein eigenes "allowGuests"-Flag).
    var isPublic: Bool { type == LinkRoomType.public.rawValue }
}

enum LinkRoomType: Int {
    case oneToOne = 1
    case group = 2
    case `public` = 3
    case changelog = 4
}

/// A single chat message in a conversation.
struct LinkChatMessage: Codable, Identifiable {
    let id: Int64
    let token: String
    let actorId: String
    let actorDisplayName: String
    let actorType: String
    let timestamp: TimeInterval
    let message: String
    let systemMessage: String
    /// Rich-object parameters; kept as raw JSON so we can pull out shared-file names.
    let messageParameters: [String: LinkRichObject]?
    /// Emoji-Reaktionen: Emoji -> Anzahl.
    var reactions: [String: Int] = [:]
    /// Emojis, mit denen der aktuelle Nutzer selbst reagiert hat.
    var reactionsSelf: [String] = []
    /// Elternteil bei Antworten (Talk liefert die volle Nachricht mit; als
    /// eigener Typ, um die Struct-Rekursion zu vermeiden).
    let parent: LinkParent?
    /// Bearbeitungs-Metadaten (Run 15.09., capability `edit-messages`):
    /// lastEditTimestamp > 0 = Nachricht wurde bearbeitet. Default 0,
    /// damit makePending-JSON ohne den Key dekodiert.
    var lastEditTimestamp: TimeInterval = 0

    enum CodingKeys: String, CodingKey {
        case id, token, actorId, actorDisplayName, actorType, timestamp, message, systemMessage, messageParameters, reactions, reactionsSelf, parent, lastEditTimestamp
    }

    /// Offline-Warteschlange (Run 11.09.): Temporaere Nachricht mit
    /// NEGATIVER ID (kollisionsfrei zu Server-IDs) - wird nach dem
    /// erfolgreichen Senden durch die echte Server-Nachricht ersetzt.
    static func makePending(id: Int64, token: String, actorId: String, displayName: String, timestamp: TimeInterval, text: String, replyParent: LinkParent?, attachmentFileName: String? = nil) -> LinkChatMessage {
        var obj: [String: Any] = [
            "id": id,
            "token": token,
            "actorId": actorId,
            "actorDisplayName": displayName,
            "actorType": "users",
            "timestamp": Int(timestamp),
            "message": text,
            "systemMessage": ""
        ]
        if let replyParent, let data = try? JSONEncoder().encode(replyParent),
           let parentObj = try? JSONSerialization.jsonObject(with: data) {
            obj["parent"] = parentObj
        }
        // Anhang: fileInfo()-faehige Parameter (Chip mit Dateiname).
        if let attachmentFileName {
            obj["messageParameters"] = ["file": [
                "type": "file",
                "name": attachmentFileName
            ]]
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let msg = try? JSONDecoder().decode(LinkChatMessage.self, from: data) {
            return msg
        }
        return LinkChatMessage(pendingId: id, token: token, actorId: actorId, displayName: displayName, timestamp: timestamp, text: text)
    }

    /// Fallback ohne Decoder (falls JSON-Erzeugung scheitert).
    private init(pendingId: Int64, token: String, actorId: String, displayName: String, timestamp: TimeInterval, text: String) {
        self.id = pendingId
        self.token = token
        self.actorId = actorId
        self.actorDisplayName = displayName
        self.actorType = "users"
        self.timestamp = timestamp
        self.message = text
        self.systemMessage = ""
        self.messageParameters = nil
        self.reactions = [:]
        self.reactionsSelf = []
        self.parent = nil
        self.lastEditTimestamp = 0
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        token = (try? c.decode(String.self, forKey: .token)) ?? ""
        actorId = (try? c.decode(String.self, forKey: .actorId)) ?? ""
        actorDisplayName = (try? c.decode(String.self, forKey: .actorDisplayName)) ?? ""
        actorType = (try? c.decode(String.self, forKey: .actorType)) ?? ""
        timestamp = (try? c.decode(TimeInterval.self, forKey: .timestamp)) ?? 0
        message = (try? c.decode(String.self, forKey: .message)) ?? ""
        systemMessage = (try? c.decode(String.self, forKey: .systemMessage)) ?? ""
        // messageParameters can be `[]` (empty array) or an object; tolerate both.
        messageParameters = try? c.decode([String: LinkRichObject].self, forKey: .messageParameters)
        // reactions kann ein Objekt oder `[]` sein; tolerant dekodieren.
        reactions = (try? c.decode([String: Int].self, forKey: .reactions)) ?? [:]
        reactionsSelf = (try? c.decode([String].self, forKey: .reactionsSelf)) ?? []
        parent = try? c.decode(LinkParent.self, forKey: .parent)
    }

    /// Talk erzeugt für jede Reaktion eine Systemnachricht; der Browser
    /// blendet diese aus der Ansicht aus (die Reaktion steht ohnehin am
    /// Elternteil). Diese Nachrichten gehören nicht in den Verlauf.
    var isReactionEvent: Bool {
        systemMessage == "reaction" || systemMessage == "reaction_revoked" || systemMessage == "reaction_deleted"
    }

    /// Call-Verlaufsmeldungen (beitreten/verlassen/beendet ...) sollen im
    /// Verlauf nicht erscheinen (Run-Feedback 11.09.) - NUR verpasste
    /// Anrufe bleiben sichtbar. Läuft ein Call, zeigt stattdessen der
    /// Call-Button seinen aktiven Zustand.
    var isCallSystemMessage: Bool {
        guard isSystemMessage, systemMessage.hasPrefix("call_") else { return false }
        return systemMessage != "call_missed" && systemMessage != "call_tried"
    }

    /// Gemeinsames Ausblend-Kriterium fuer den Verlauf (Reaktions-Events
    /// + Call-Verlaufsmeldungen).
    var isHiddenSystemMessage: Bool {
        isReactionEvent || isCallSystemMessage
    }

    /// Text für die Weiterleitung (wie Talk Web): Mention-Platzhalter werden
    /// zu @"<id>" bzw. **Name** (mention-call) aufgelöst, andere Platzhalter
    /// zu ihren Namen; Datei-Nachrichten fallen auf "📎 Name" zurück.
    func forwardText() -> String {
        var text = message
        if let params = messageParameters {
            for (key, object) in params where key.hasPrefix("mention-") {
                let replacement: String
                if key.hasPrefix("mention-call") {
                    replacement = object.name ?? object.id ?? key
                } else {
                    replacement = "@\"\(object.id ?? object.name ?? key)\""
                }
                text = text.replacingOccurrences(of: "{\(key)}", with: replacement)
            }
            for (key, object) in params where !key.hasPrefix("mention-") {
                let name = object.name ?? object.id ?? ""
                if !name.isEmpty {
                    text = text.replacingOccurrences(of: "{\(key)}", with: name)
                }
            }
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let file = fileName() {
            text = "📎 \(file)"
        }
        return text
    }

    /// File name if this message is a shared file (Talk puts a `file` rich-object parameter), else nil.
    func fileName() -> String? {
        messageParameters?.values.first(where: { $0.type == "file" })?.name
    }

    /// Run 22.09. (Feedback: optionale Nachricht beim Teilen): Talk
    /// parst die Caption einer Datei-Nachricht als NACHRICHTENTEXT
    /// (SystemMessage.php: `$parsedMessage = $metaData['caption']`) -
    /// nur bei reiner '{file}'-Nachricht liegt sie (falls ueberhaupt) im
    /// `metaData`-Parameter. nil = reine Datei-Nachricht ohne Caption.
    var captionText: String? {
        if let text = fileCaption(), !text.isEmpty { return text }
        if let caption = messageParameters?["metaData"]?.caption?
            .trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
            return caption
        }
        return nil
    }

    /// File metadata if this message carries a shared/uploaded file.
    func fileInfo() -> LinkFileInfo? {
        guard let file = messageParameters?.values.first(where: { $0.type == "file" }),
              let name = file.name else { return nil }
        return LinkFileInfo(
            name: name,
            path: file.path,
            size: Int64(file.size ?? "0") ?? 0
        )
    }

    var isSystemMessage: Bool { !systemMessage.isEmpty }

    /// AttributedString für die Bubble: {mention-...}-Platzhalter werden als
    /// @Name mit hellem Orangen-Hintergrund (Pill) gerendet, alle anderen
    /// Platzhalter als Klartext ersetzt. Rohe @"Name"-Reste (alte, unparste
    /// Nachrichten) werden ebenfalls als Pille dargestellt.
    func attributedDisplayText() -> AttributedString {
        var legacyMentions: [String: String] = [:]
        var working = message
        var legacyIndex = 0
        while let range = working.range(of: #"@\"[^\"]+\""#, options: .regularExpression) {
            let raw = String(working[range])
            let name = String(raw.dropFirst(2).dropLast())
            let key = "mention-legacy-\(legacyIndex)"
            legacyIndex += 1
            legacyMentions[key] = name
            working.replaceSubrange(range, with: "{\(key)}")
        }
        var output = AttributedString()
        var remaining = Substring(working)
        while let open = remaining.firstIndex(of: "{") {
            output += AttributedString(String(remaining[..<open]))
            if let close = remaining[open...].firstIndex(of: "}") {
                let key = String(remaining[remaining.index(after: open)..<close])
                let name = messageParameters?[key]?.name ?? messageParameters?[key]?.id ?? legacyMentions[key] ?? key
                var piece = AttributedString(key.hasPrefix("mention-") ? "@\(name)" : name)
                if key.hasPrefix("mention-") {
                    // Schrift je nach Modus: hell = schwarz, dunkel = orange
                    // (orange auf hellem Grund wäre zu kontrastarm).
                    piece.foregroundColor = Color(uiColor: UIColor { trait in
                        trait.userInterfaceStyle == .dark ? .systemOrange : .black
                    })
                    piece.backgroundColor = Color.orange.opacity(0.22)
                }
                output += piece
                remaining = remaining[remaining.index(after: close)...]
            } else {
                output += AttributedString(String(remaining[open...]))
                remaining = ""
            }
        }
        output += AttributedString(String(remaining))
        // URLs in der Nachricht als tappbare Links markieren (extern im
        // Browser, interne Call-Links öffnen das Link-Modul).
        let plain = String(output.characters)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let nsText = plain as NSString
            for match in detector.matches(in: plain, options: [], range: NSRange(location: 0, length: nsText.length)) {
                guard let url = match.url,
                      match.range.location >= 0,
                      match.range.location + match.range.length <= output.characters.count else { continue }
                let start = output.index(output.startIndex, offsetByCharacters: match.range.location)
                let end = output.index(output.startIndex, offsetByCharacters: match.range.location + match.range.length)
                output[start..<end].link = url
                output[start..<end].underlineStyle = .single
            }
        }
        return output
    }

    /// Platzhalter wie {user1} oder {mention-user1} werden durch die Namen
    /// aus den messageParameters ersetzt (Systemnachrichten UND normale
    /// Nachrichten - sonst zeigt z. B. die Kanal-Vorschau rohe Platzhalter).
    func displayText() -> String {
        Self.resolvePlaceholders(in: message, parameters: messageParameters)
    }

    /// P68k: Text-Nachricht des Absenders bei Datei/Bild-Nachrichten - der
    /// {file}-Platzhalter wird entfernt, die übrigen Platzhalter aufgelöst.
    /// Leer = keine Caption.
    func fileCaption() -> String? {
        guard fileName() != nil else { return nil }
        var working = message
        if let fileKey = messageParameters?.first(where: { $0.value.type == "file" })?.key {
            working = working.replacingOccurrences(of: "{\(fileKey)}", with: "")
        }
        let resolved = Self.resolvePlaceholders(in: working, parameters: messageParameters)
        let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// P68l (1b): Gemeinsame Platzhalter-Auflösung (Bubble UND Zitat):
    /// {user1}/{mention-user1}/... werden durch die Namen aus den
    /// messageParameters ersetzt; Mentions erhalten das @-Präfix.
    static func resolvePlaceholders(in text: String, parameters: [String: LinkRichObject]?) -> String {
        guard let params = parameters, !params.isEmpty else { return text }
        var resolved = text
        for (key, object) in params {
            let name = object.name ?? object.id ?? ""
            if !name.isEmpty {
                let value = key.hasPrefix("mention-") ? "@\(name)" : name
                resolved = resolved.replacingOccurrences(of: "{\(key)}", with: value)
            }
        }
        return resolved
    }

    /// The deleted message id when this is a `message_deleted` system
    /// message (Talk keeps the deleted id in the parent rich object).
    var deletedParentId: Int64? {
        guard isSystemMessage, systemMessage == "message_deleted" else { return nil }
        if let parent = messageParameters?.values.first, let id = parent.id {
            return Int64(id)
        }
        return nil
    }
}

/// A Talk rich-object parameter (only the fields we use).
/// Teilnehmer einer Konversation (GET participants).
struct LinkParticipant: Decodable, Identifiable {
    let attendeeId: Int
    let actorType: String
    let actorId: String
    let displayName: String
    let participantType: Int
    /// Im Call/Jetzt-aktiv-Flag (Run 15.09.).
    let inCall: Int
    /// Letzter Ping (Unix-Sekunden) - 0/alt = offline.
    let lastPing: TimeInterval
    /// Nextcloud-Benutzer-Status (online/away/dnd/busy/invisible) - nur
    /// mit includeStatus=true und fuer User-Accounts (Run 15.09.).
    let status: String?
    /// Signaling-Session-IDs (512 Zeichen) - Schluessel fuer die Anreicherung
    /// mit Gast-Namen/E-Mails aus den Signaling-Events (Run 15.09.).
    let sessionIds: [String]
    /// Run 16.09.: Effektive Attendee-Permissions (Bitmaske). Bit 8 =
    /// "Darf Lobby ignorieren" - gesetzt, sobald ein wartender Gast per
    /// Einzel-Admit zugelassen wurde (auch VOR dem Beitreten!). Klassi-
    /// fizierung Warten/Zugelassen ueber dieses Flag, NICHT ueber
    /// sessionIds (ein Gast hat erst beim Beitreten eine Session) oder
    /// inCall (erst im Call gesetzt).
    let attendeePermissions: Int

    var canIgnoreLobby: Bool { attendeePermissions & 8 != 0 }

    var id: Int { attendeeId }

    enum CodingKeys: String, CodingKey {
        case attendeeId, actorType, actorId, displayName, participantType
        case inCall, lastPing, status, sessionIds, attendeePermissions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        attendeeId = (try? c.decode(Int.self, forKey: .attendeeId)) ?? 0
        actorType = (try? c.decode(String.self, forKey: .actorType)) ?? ""
        actorId = (try? c.decode(String.self, forKey: .actorId)) ?? ""
        // Namens-Handling (Run 15.09., 2. Runde): der Rohwert bleibt
        // unangetastet (leer = leer) - Gaeste wuerden sonst den kryptischen
        // Session-Hash als "Namen" bekommen. Anzeige-Regeln (Gast/E-Mail)
        // liegen in der Lobby-View/Teilnehmerliste.
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        participantType = (try? c.decode(Int.self, forKey: .participantType)) ?? 0
        // Lobby-Verwaltung (Run 15.09.): Call-Status + Ping; alte Server
        // liefern die Felder evtl. nicht -> tolerant Defaults.
        inCall = (try? c.decode(Int.self, forKey: .inCall)) ?? 0
        lastPing = (try? c.decode(Double.self, forKey: .lastPing)) ?? 0
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        sessionIds = (try? c.decode([String].self, forKey: .sessionIds)) ?? []
        // Feld fehlt auf aelteren Servern -> 0 (dann gilt weiterhin inCall).
        attendeePermissions = (try? c.decode(Int.self, forKey: .attendeePermissions)) ?? -1
    }
}

/// Elternteil einer Antwort (Talk liefert die volle Nachricht als `parent`,
/// ohne weitere Verschachtelung). Eigener Typ statt rekursivem
/// LinkChatMessage (Struct-Rekursion wäre nicht zulässig).
struct LinkParent: Codable {
    init(from source: LinkChatMessage) {
        id = source.id
        actorId = source.actorId
        actorDisplayName = source.actorDisplayName
        timestamp = source.timestamp
        message = source.message
        systemMessage = source.systemMessage
        messageParameters = source.messageParameters
        reactions = nil
    }

    let id: Int64
    let actorId: String
    let actorDisplayName: String
    let timestamp: TimeInterval
    let message: String
    let systemMessage: String
    /// P68l (1b): Parameter des Elternteils - ohne sie blieben
    /// {mention-user1}-Platzhalter im Antwort-Zitat roh stehen.
    let messageParameters: [String: LinkRichObject]?
    /// Reaktions-Summary des Elternteils: Reaktions-Events liefern den
    /// Parent MIT aktualisiertem Summary (talk-ios ersetzt daraus die
    /// Nachricht) - Grundlage fuer die Reaktions-Pills (Run 12.09.).
    var reactions: [String: Int]?

    var isSystemMessage: Bool { !systemMessage.isEmpty }

    enum CodingKeys: String, CodingKey {
        case id, actorId, actorDisplayName, timestamp, message, systemMessage, messageParameters, reactions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int64.self, forKey: .id)) ?? 0
        actorId = (try? c.decode(String.self, forKey: .actorId)) ?? ""
        actorDisplayName = (try? c.decode(String.self, forKey: .actorDisplayName)) ?? ""
        timestamp = (try? c.decode(TimeInterval.self, forKey: .timestamp)) ?? 0
        message = (try? c.decode(String.self, forKey: .message)) ?? ""
        systemMessage = (try? c.decode(String.self, forKey: .systemMessage)) ?? ""
        messageParameters = (try? c.decode([String: LinkRichObject].self, forKey: .messageParameters))
        reactions = (try? c.decode([String: Int].self, forKey: .reactions))
    }

    /// Zitat-Text mit aufgelösten Platzhaltern (Mentions -> @Name).
    var resolvedDisplayText: String {
        LinkChatMessage.resolvePlaceholders(in: message, parameters: messageParameters)
    }
}

struct LinkRichObject: Codable {
    let type: String?
    let name: String?
    let id: String?
    let path: String?
    let size: String?
    /// Run 22.09. (Feedback: optionale Nachricht beim Teilen): Talk legt
    /// die Caption einer Datei-Nachricht ggf. als `metaData`-Parameter
    /// mit ab - tolerant mitdekodieren.
    let caption: String?
    enum CodingKeys: String, CodingKey { case type, name, id, path, size, caption }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try? c.decode(String.self, forKey: .type)
        name = try? c.decode(String.self, forKey: .name)
        id = try? c.decode(String.self, forKey: .id)
        path = try? c.decode(String.self, forKey: .path)
        size = try? c.decode(String.self, forKey: .size)
        caption = try? c.decode(String.self, forKey: .caption)
    }
}

struct LinkFileInfo {
    let name: String
    let path: String?
    let size: Int64
}

/// A user/group suggestion from the autocomplete API, used to start a new conversation.
struct LinkSuggestion: Decodable, Identifiable {
    let id: String
    let label: String
    let source: String

    init(id: String, label: String, source: String) {
        self.id = id
        self.label = label
        self.source = source
    }

    enum CodingKeys: String, CodingKey { case id, label, source }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = (try? c.decode(String.self, forKey: .label)) ?? ""
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
    }
}


/// Offline-Warteschlange (Run 11.09.): eine geparkte Nachricht, die bei
/// Rueckkehr online automatisch gesendet wird. ID ist NEGATIV und
/// identisch mit der Temp-Nachricht-ID im Chat-Verlauf (Marker-Zuordnung).
struct LinkPendingMessage: Codable, Equatable {
    /// 1 Haken = in der Warteschlange (Cache), 2 Haken = vom Server
    /// angenommen (WhatsApp/Talk-Konvention, Run-Feedback 11.09.).
    enum PendingState: String, Codable {
        case queued
        case sent
        /// Endgültig vom Server abgelehnt (Run 04.12.): der Verifikations-
        /// Lauf nach einem 400 hat bestätigt, dass die Nachricht
        /// serverseitig NICHT existiert. Sichtbarer Fail-State (rotes
        /// Ausrufezeichen) statt stiller Drop / ewiger 2 Haken. Die
        /// Persistenz ist reines Codable-JSON: der neue Case wird normal
        /// encodiert; beim Dekodieren alter Bestände greift der
        /// `?? .queued`-Fallback im Custom-Init weiter.
        case failed
    }

    /// Art des geparkten Elements (Run 12.09.): Text oder lokaler Anhang
    /// (Foto/Datei vom Geraet - Bytes liegen in der Pending-Ablage).
    enum PendingKind: String, Codable {
        case text
        case attachment
    }

    let id: Int64
    let token: String
    let text: String
    let replyTo: Int64?
    let createdAt: TimeInterval
    var state: PendingState
    var kind: PendingKind
    /// Anhang: Dateiname + MIME (Bytes in der Pending-Ablage).
    var fileName: String?
    var mimeType: String?
    /// Fehlversuche beim Flush WAEHREND online (Server lehnt ab, z. B.
    /// 503): nach 3 Versuchen wird der Eintrag entfernt - sonst haengen
    /// nicht zustellbare Nachrichten ewig mit 1 Haken (Run-Feedback
    /// 13.09.). Transportfehler zaehlen nicht (offline = warten).
    var attempts: Int

    init(id: Int64, token: String, text: String, replyTo: Int64?,
         createdAt: TimeInterval, state: PendingState = .queued,
         kind: PendingKind = .text, fileName: String? = nil, mimeType: String? = nil,
         attempts: Int = 0) {
        self.id = id
        self.token = token
        self.text = text
        self.replyTo = replyTo
        self.createdAt = createdAt
        self.state = state
        self.kind = kind
        self.fileName = fileName
        self.mimeType = mimeType
        self.attempts = attempts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        token = try c.decode(String.self, forKey: .token)
        text = try c.decode(String.self, forKey: .text)
        replyTo = try c.decodeIfPresent(Int64.self, forKey: .replyTo)
        createdAt = try c.decode(TimeInterval.self, forKey: .createdAt)
        // Altbestand ohne state-/kind-Schluessel: queued/text.
        state = (try? c.decode(PendingState.self, forKey: .state)) ?? .queued
        kind = (try? c.decode(PendingKind.self, forKey: .kind)) ?? .text
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName)
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
        attempts = (try? c.decode(Int.self, forKey: .attempts)) ?? 0
    }
}


/// Offline-Reaktion (Run 12.09.): eine geparkte Reaktions-Operation,
/// kollabiert zum Endzustand (eigene-1-Reaktion-Prinzip). desired = das
/// Emoji, das am Ende gesetzt sein soll (nil = entfernt); removes = die
/// Emojis, die der Flush vorher wegnehmen muss (überschriebener Server-
/// Stand). ID = NEGATIVE messageId.
struct LinkPendingReaction: Codable, Equatable {
    let id: Int64
    let token: String
    let messageId: Int64
    var desired: String?
    var removes: [String]
    var createdAt: TimeInterval
    var state: LinkPendingMessage.PendingState
}

/// Nextcloud-Benutzer-Status (Presence, Run 15.09.): Ergebnis der Bulk-
/// Abfrage /user_status/api/v1/statuses - Grundlage fuer die Presence-
/// Punkte in Lobby-Verwaltung und Online-Status-Button.
struct LinkUserStatus: Decodable {
    let userId: String
    let status: String
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case userId
        case status
        case displayName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = (try? c.decode(String.self, forKey: .userId)) ?? ""
        status = (try? c.decode(String.self, forKey: .status)) ?? "offline"
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
    }
}

/// User-Daten aus dem Signaling (Run 15.09.): der Talk-Backend liefert im
/// `user`-Objekt der Session-Events den Klartext-Namen und - bei per E-Mail
/// eingeladenen Gaesten - die E-Mail-Adresse (die OCS-Teilnehmerliste
/// liefert dafuer nur den SHA-256-Hash).
struct LinkSignalingUserInfo {
    let sessionId: String
    let displayName: String?
    let email: String?
}
