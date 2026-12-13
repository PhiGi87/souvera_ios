// SPDX-FileCopyrightText: 2026 Souvera / Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Ported from souvera_android link/net/OcsApi.kt.
//
// Thin client for the Nextcloud Talk ("Link") OCS API (app `spreed`). Uses HTTP Basic with the
// account app-password, exactly like NextcloudKit. Long-poll requests get their own long read
// timeout; everything else uses the short one. Chat is API v1, rooms are API v4.

import Foundation

actor LinkOcsApi {
    private let account: LinkAccount
    private let base: String
    private let root: String
    private let session: URLSession
    private let longPollSession: URLSession
    private let uploadSession: URLSession
    private let decoder = JSONDecoder()

    init(account: LinkAccount) {
        self.account = account
        self.root = account.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.base = self.root + "/ocs/v2.php/apps/spreed"

        let short = URLSessionConfiguration.ephemeral
        short.timeoutIntervalForRequest = Self.readTimeout
        short.timeoutIntervalForResource = Self.readTimeout
        self.session = URLSession(configuration: short)

        let long = URLSessionConfiguration.ephemeral
        long.timeoutIntervalForRequest = Self.longPollTimeout
        long.timeoutIntervalForResource = Self.longPollTimeout
        self.longPollSession = URLSession(configuration: long)

        // Uploads (DAV-PUT von Anhängen) dürfen deutlich länger dauern als
        // normale API-Calls - eigenes großzügiges Timeout.
        let upload = URLSessionConfiguration.ephemeral
        upload.timeoutIntervalForRequest = 120
        upload.timeoutIntervalForResource = 600
        self.uploadSession = URLSession(configuration: upload)
    }

    // MARK: - Rooms & chat

    /// Konversationsliste; nil bei Transport-/Serverfehlern (dann greift der
    /// lokale Cache als Offline-Fallback). Erfolgreiche Antworten werden
    /// roh im LinkCache gesichert.
    func listConversations() async -> [LinkConversation]? {
        guard let body = await get("\(base)/api/v4/room") else { return nil }
        // Cache PRO ACCOUNT: Die Konversationsliste darf zwischen
        // Accounts nicht vermischt werden.
        LinkCache.saveConversations(raw: Data(body.utf8), account: account.account)
        return decodeList(body)
    }

    /// Avatar-URL des Raums (1:1-Räume liefern den Avatar des Gegenübers).
    /// Talk Web nutzt API v1 - v4 liefert für Räume kein Bild.
    nonisolated func roomAvatarURL(token: String, avatarVersion: String = "") -> String {
        var url = "\(base)/api/v1/room/\(token)/avatar"
        if !avatarVersion.isEmpty {
            url += "?v=\(avatarVersion)"
        }
        return url
    }

    /// Avatar-URL eines Nextcloud-Benutzers (öffentliche Avatar-Route).
    nonisolated func userAvatarURL(actorId: String, size: Int = 64) -> String {
        let encoded = actorId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? actorId
        return "\(root)/index.php/avatar/\(encoded)/\(size)"
    }

    /// Lädt ein Binärbild (Avatar) mit den Konto-Zugangsdaten.
    func fetchImage(url: String) async -> Data? {
        guard let url = URL(string: url) else { return nil }
        var req = URLRequest(url: url)
        req.setValue(account.basicAuthHeader, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// Signaling-Einstellungen für Typing-Indikatoren (externer Modus):
    /// Server-URL + Ticket für den WebSocket-Hello.
    func fetchSignalingSettings() async -> [String: Any]? {
        guard let body = await get("\(base)/api/v3/signaling/settings"),
              let data = body.data(using: .utf8),
              let env = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = env["ocs"] as? [String: Any],
              let payload = ocs["data"] as? [String: Any] else { return nil }
        return payload
    }

    /// Recent history (`future=false`) or the long-poll for new messages (`future=true`). For the
    /// initial history fetch `lastKnownId` is 0 and MUST be omitted — sending `lastKnownMessageId=0`
    /// with lookIntoFuture=0 means "messages older than 0" and returns nothing. The long-poll always
    /// sends it (0 = from the beginning).
    /// Liefert `nil` bei Transport-/HTTP-/Decode-Fehler (inkl. Cancellation) - NUR `[]` bedeutet
    /// "erfolgreiche Antwort ohne Nachrichten". Die Unterscheidung ist entscheidend: Der
    /// Verlaufs-Loop darf einen FEHLER nicht als "Gesprächsanfang" missdeuten (Log 09.09.).
    func getMessages(token: String, lastKnownId: Int64, future: Bool, timeoutSeconds: Int, saveCache: Bool = true) async -> [LinkChatMessage]? {
        let includeLastKnown = future || lastKnownId > 0
        let lastKnownParam = includeLastKnown ? "&lastKnownMessageId=\(lastKnownId)" : ""
        let url = "\(base)/api/v1/chat/\(token)?lookIntoFuture=\(future ? 1 : 0)" +
            "\(lastKnownParam)&timeout=\(timeoutSeconds)&limit=\(Self.pageLimit)&setReadMarker=1"
        guard let body = await get(url, longPoll: future) else {
            CallDebugLog.log("OcsApi", "chat getMessages token=\(token) lastKnown=\(lastKnownId) future=\(future) -> FAILED (nil)")
            return nil
        }
        if !future, saveCache {
            // Nur die NEUESTE Seite cachen - der Historie-Loop würde sonst
            // mit jeder älteren Seite den Cache überschreiben.
            LinkCache.saveMessages(token: token, raw: Data(body.utf8))
        }
        let messages: [LinkChatMessage] = decodeList(body)
        CallDebugLog.log("OcsApi", "chat getMessages token=\(token) lastKnown=\(lastKnownId) future=\(future) -> \(messages.count) messages")
        // Truncation-Diagnose (Feedback 05.09. "Nachrichten nur mit ..."):
        // Der Renderer kürzt nicht - vom Server mit "…" gekürzt gelieferte
        // Texte sichtbar machen (unterscheidet "Server liefert gekürzt"
        // von "App kürzt").
        for message in messages where message.message.hasSuffix("…") {
            CallDebugLog.log("OcsApi", "chat msg \(message.id) server-truncated (\(message.message.count) chars): \(message.message.prefix(200))")
        }
        return messages
    }

    struct SendResult {
        let httpCode: Int
        let ok: Bool
        /// true, wenn der Server die Nachricht trotz Fehlercode bereits
        /// erstellt hat (Talk meldet nach Erstellung einen 400 mit
        /// error="message" - live verifiziert 15.09.).
        var likelyCreated: Bool { ok || httpCode == 400 }
        /// Die vom Server erstellte Nachricht (aus dem 201-Body) - Allows
        /// die UI, sie DIREKT einzufuegen statt aufs Poll-Echo zu warten
        /// (Run 15.09.: sonst blieb die Pending-Zeile stehen, bis der
        /// Nutzer den Chat verliess und wieder betrat).
        let created: LinkChatMessage?
    }

    func sendMessage(token: String, message: String, replyTo: Int64? = nil) async -> SendResult {
        var body: [String: Any] = ["message": message]
        if let replyTo { body["replyTo"] = replyTo }
        let payload = try? JSONSerialization.data(withJSONObject: body)
        var req = signed(url: "\(base)/api/v1/chat/\(token)", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload
        guard let (data, response) = try? await session.data(for: req) else {
            CallDebugLog.log("LinkOcsApi", "sendMessage \(token) -> transport FAILED")
            return SendResult(httpCode: -1, ok: false, created: nil)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("LinkOcsApi", "sendMessage \(token) -> \(status)")
        // 201-Body enthaelt die erstellte Nachricht (OCS-Envelope).
        var created: LinkChatMessage?
        if (200..<300).contains(status), let env = try? decoder.decode(OcsEnvelope<LinkChatMessage>.self, from: data) {
            created = env.ocs.data
            if created != nil {
                CallDebugLog.log("LinkOcsApi", "sendMessage \(token) -> created message id=\(created!.id)")
            }
        }
        return SendResult(httpCode: status, ok: (200..<300).contains(status), created: created)
    }

    /// Talk-Standard: Read-Marker für den Raum setzen (POST chat/{token}/read).
    func markRoomRead(token: String, lastReadMessage: Int64) async {
        var req = signed(url: "\(base)/api/v1/chat/\(token)/read", method: "POST")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = "lastReadMessage=\(lastReadMessage)"
        req.httpBody = body.data(using: .utf8)
        let result = try? await session.data(for: req)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("LinkOcsApi", "markRoomRead \(token) -> \(status)")
    }

    /// Lädt eine geteilte Datei aus einem Talk-Ordner (WebDAV) in eine
    /// temporäre Datei (für das iOS-Teilen-Sheet).
    func downloadChatAttachment(path: String) async -> URL? {
        var components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return nil }
        let name = components.removeLast()
        let folder = components.joined(separator: "/")
        let encodedFolder = folder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let encodedUser = account.username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? account.username
        guard let url = URL(string: "\(root)/remote.php/dav/files/\(encodedUser)/\(encodedFolder)/\(encodedName)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(account.basicAuthHeader, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: req) else {
            CallDebugLog.log("LinkOcsApi", "chat attachment download FAILED transport path=\(path)")
            return nil
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard statusCode == 200 else {
            CallDebugLog.log("LinkOcsApi", "chat attachment download FAILED status=\(statusCode) path=\(path)")
            return nil
        }
        // Run 06.10.: Erfolg loggen (bisher nur Fehler) - Diagnose der
        // fehlenden PDF-Vorschau.
        CallDebugLog.log("LinkOcsApi", "chat attachment download ok status=\(statusCode) bytes=\(data.count) path=\(path)")
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: fileURL)
        do {
            try data.write(to: fileURL)
            return fileURL
        } catch {
            return nil
        }
    }

    /// Autocomplete users/groups to start a new conversation with.
    func searchUsers(query: String) async -> [LinkSuggestion] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let url = "\(root)/ocs/v2.php/core/autocomplete/get?search=\(encoded)&itemType=call&itemId=new" +
            "&shareTypes[]=0&shareTypes[]=1&limit=\(Self.searchLimit)"
        guard let body = await get(url) else { return [] }
        return decodeList(body)
    }

    /// Creates (or returns) a conversation with [invite]; roomType 1 = one-to-one user, 2 = group.
    func createConversation(invite: String, roomType: Int) async -> String? {
        let encoded = invite.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? invite
        let src = roomType == LinkRoomType.group.rawValue ? "&source=groups" : ""
        let req = signed(url: "\(base)/api/v4/room?roomType=\(roomType)&invite=\(encoded)\(src)", method: "POST")
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode ?? 500 < 300 else { return nil }
        let env: OcsEnvelope<LinkConversation>? = try? decoder.decode(OcsEnvelope<LinkConversation>.self, from: data)
        return env?.ocs.data?.token
    }

    /// Creates a public group conversation for a calendar event (mirrors the
    /// Nextcloud Calendar web app): room name = event title, the conversation
    /// is linked to the event via Talk's object reference (objectType=event,
    /// objectId=event UID) and the event notes become the room description.
    /// Returns the conversation token and display name.
    /// Erstellt den mit einem Termin verknüpften Channel als NORMALEN
    /// öffentlichen Raum (roomType=3) - bewusst OHNE objectType/objectId:
    /// Event-verknüpfte Räume blendet Talk in der Browser-/App-Raumliste aus,
    /// normale öffentliche Räume erscheinen überall.
    func createEventRoom(name: String, objectId: String, description: String) async -> (token: String, name: String)? {
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "roomType", value: "3"),
            URLQueryItem(name: "roomName", value: name),
            URLQueryItem(name: "description", value: description)
        ]
        guard let query = components.query else { return nil }
        let url = "\(base)/api/v4/room?\(query)"
        // Server kann kurz 503 liefern - mit kleinem Abstand wiederholen.
        for attempt in 1...3 {
            let req = signed(url: url, method: "POST")
            guard let (data, response) = try? await session.data(for: req) else {
                JmapLog.write("createEventRoom attempt \(attempt): transport failure (event \(objectId))")
                if attempt < 3 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                continue
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data.prefix(400), encoding: .utf8) ?? ""
            JmapLog.write("createEventRoom attempt \(attempt): HTTP \(status) \(body)")
            if status < 300 {
                let env: OcsEnvelope<LinkConversation>? = try? decoder.decode(OcsEnvelope<LinkConversation>.self, from: data)
                guard let token = env?.ocs.data?.token else { return nil }
                return (token, env?.ocs.data?.displayName ?? name)
            }
            if status == 503 || status >= 500 {
                if attempt < 3 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                continue
            }
            return nil
        }
        return nil
    }

    /// Adds participants: internal Souvera users by user id (`source=users`),
    /// external guests by email (`source=emails`, Talk sends the invite).
    /// Raum öffentlich schalten (Gäste können über den Link beitreten).
    func makeRoomPublic(token: String) async {
        let req = signed(url: "\(base)/api/v4/room/\(token)/public", method: "POST")
        _ = try? await session.data(for: req)
    }

    /// Raum privat schalten (Gäste-Zugang deaktivieren).
    func makeRoomPrivate(token: String) async {
        let req = signed(url: "\(base)/api/v4/room/\(token)/public", method: "DELETE")
        _ = try? await session.data(for: req)
    }

    /// Raum-Details (v4) laden - u. a. `type` (public/group) für den
    /// Gäste-Toggle. Liefert das `ocs.data`-Dictionary oder nil.
    func getRoom(token: String) async -> [String: Any]? {
        guard let body = await get("\(base)/api/v4/room/\(token)"),
              let data = body.data(using: .utf8),
              let env = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = env["ocs"] as? [String: Any],
              let payload = ocs["data"] as? [String: Any] else { return nil }
        return payload
    }

    func addParticipants(token: String, userIds: [String], emails: [String], federatedIds: [String] = []) async {
        for userId in userIds {
            let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? userId
            let req = signed(url: "\(base)/api/v4/room/\(token)/participants?source=users&newParticipant=\(encoded)", method: "POST")
            _ = try? await session.data(for: req)
        }
        for email in emails {
            let encoded = email.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? email
            let req = signed(url: "\(base)/api/v4/room/\(token)/participants?source=emails&newParticipant=\(encoded)", method: "POST")
            _ = try? await session.data(for: req)
        }
        for federatedId in federatedIds {
            let encoded = federatedId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? federatedId
            let req = signed(url: "\(base)/api/v4/room/\(token)/participants?source=federated_users&newParticipant=\(encoded)", method: "POST")
            _ = try? await session.data(for: req)
        }
    }

    /// Deletes a conversation completely (used when the Talk link is removed
    /// from a calendar event).
    @discardableResult
    func deleteRoom(token: String) async -> Int {
        let req = signed(url: "\(base)/api/v4/room/\(token)", method: "DELETE")
        let result = try? await session.data(for: req)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "deleteRoom \(token) -> \(status)")
        return status
    }

    /// Enables or disables the lobby for non-moderators (Talk stores this as
    /// lobbyState). Used when external guests join an event room.
    @discardableResult
    func setLobby(token: String, enabled: Bool) async -> Bool {
        let req = signed(url: "\(base)/api/v4/room/\(token)/webinar/lobby?state=\(enabled ? 1 : 0)", method: "PUT")
        guard let (_, response) = try? await session.data(for: req) else {
            CallDebugLog.log("OcsApi", "setLobby \(token) -> transport FAILED")
            return false
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "setLobby \(token) state=\(enabled ? 1 : 0) -> \(status)")
        return (200..<300).contains(status)
    }

    // MARK: - Federation / externe Teilnehmer

    /// Talk-Federation für ausgehende Einladungen aktiv? (einmalig gecacht)
    private var federationEnabledCache: Bool?

    func isFederationOutgoingEnabled() async -> Bool {
        if let federationEnabledCache { return federationEnabledCache }
        guard let body = await get("\(root)/ocs/v2.php/cloud/capabilities?format=json"),
              let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = json["ocs"] as? [String: Any],
              let capsData = ocs["data"] as? [String: Any],
              let capabilities = capsData["capabilities"] as? [String: Any],
              let spreed = capabilities["spreed"] as? [String: Any],
              let config = spreed["config"] as? [String: Any],
              let federation = config["federation"] as? [String: Any] else {
            return false
        }
        federationEnabledCache = (federation["outgoing-enabled"] as? Bool) ?? false
        return federationEnabledCache ?? false
    }

    /// Emoji-Reaktion auf eine Nachricht setzen.
    func addReaction(token: String, messageId: Int64, emoji: String) async -> Bool {
        var req = signed(url: "\(base)/api/v1/reaction/\(token)/\(messageId)", method: "POST")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? emoji
        req.httpBody = "reaction=\(encoded)".data(using: .utf8)
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "addReaction \(messageId) \(emoji) -> \(status)")
        return (200..<300).contains(status)
    }

    /// Emoji-Reaktion entfernen.
    func removeReaction(token: String, messageId: Int64, emoji: String) async -> Bool {
        var req = signed(url: "\(base)/api/v1/reaction/\(token)/\(messageId)", method: "DELETE")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? emoji
        req.httpBody = "reaction=\(encoded)".data(using: .utf8)
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "removeReaction \(messageId) \(emoji) -> \(status)")
        return (200..<300).contains(status)
    }

    /// Teilnehmer einer Konversation auflisten. includeStatus=true
    /// liefert den Nextcloud-Benutzer-Status pro Teilnehmer (Talk-Doku;
    /// nur fuer User-Accounts und < 100 Teilnehmer).
    func listParticipants(token: String) async -> [LinkParticipant] {
        guard let body = await get("\(base)/api/v4/room/\(token)/participants?includeStatus=true") else { return [] }
        let list: [LinkParticipant] = decodeList(body)
        // Diagnose (Run 15.09.): leere Anzeigenamen und fehlende Status
        // herleiten - Rohdaten-Zusammenfassung loggen.
        let summary = list.prefix(8).map { participant -> String in
            let name = participant.displayName.isEmpty ? "<leer>" : participant.displayName
            let status = participant.status ?? "-"
            return "id=\(participant.attendeeId) type=\(participant.participantType) actor=\(participant.actorType) call=\(participant.inCall) ping=\(Int(participant.lastPing)) status=\(status) name=\(name)"
        }.joined(separator: " | ")
        CallDebugLog.log("OcsApi", "participants \(token) (\(list.count)): \(summary)")
        return list
    }

    /// Teilnehmer entfernen (erfordert Moderator-Recht; attendeeId aus der
    /// Teilnehmerliste).
    func removeParticipant(token: String, attendeeId: Int) async -> Bool {
        // Run 15.09.: korrekter Talk-Endpunkt ist /attendees (nicht
        // /participants — dort 405, Log d0reaaa3mk belegt).
        var req = signed(url: "\(base)/api/v4/room/\(token)/attendees", method: "DELETE")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = "attendeeId=\(attendeeId)".data(using: .utf8)
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "removeParticipant \(token) attendee=\(attendeeId) -> \(status)")
        return (200..<300).contains(status)
    }

    // MARK: - Presence (User-Status, Run 15.09.)

    /// Bulk-Abfrage der Nextcloud-Benutzer-Status (Online/Abwesend/DND/
    /// Invisible): userId -> status. Fuer Presence-Punkte in der Lobby-
    /// Verwaltung und der Teilnehmerliste.
    /// Run 15.09.: Spreed-Capability `edit-messages` prüfen — der
    /// Bearbeiten-Menü-Eintrag wird nur angezeigt, wenn der Server
    /// Nachrichten-Bearbeitung unterstützt.
    /// Run 12.11.: nur bei Wertwechsel loggen — der Check läuft sonst bei
    /// jedem Aufruf und flutet das Log (Rauschen). nonisolated(unsafe): reine
    /// Log-Dedup-Flags, Benachtheit ist hier unkritisch.
    nonisolated(unsafe) static var lastLoggedEditMessagesState: Bool?
    /// Run 12.11.: "FAILED (no caps)" nur einmal loggen, sonst Rauschen bei
    /// jedem Check.
    nonisolated(unsafe) static var loggedNoCapsFailure = false

    func supportsMessageEditing() async -> Bool {
        // Run 12.11.: korrekter Pfad ist ocs.data.capabilities.spreed.features —
        // die Ebene "capabilities" fehlte, der Check schlug dadurch immer fehl
        // ("FAILED (no caps)"). features tolerieren [Any]-Kodierung.
        guard let body = await get("\(root)/ocs/v2.php/cloud/capabilities"),
              let data = body.data(using: .utf8),
              let env = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = env["ocs"] as? [String: Any],
              let caps = (ocs["data"] as? [String: Any])?["capabilities"] as? [String: Any],
              let spreed = caps["spreed"] as? [String: Any] else {
            if !Self.loggedNoCapsFailure {
                Self.loggedNoCapsFailure = true
                CallDebugLog.log("OcsApi", "capabilities: edit-messages check FAILED (no caps)")
            }
            return false
        }
        let features: [String]
        if let list = spreed["features"] as? [String] {
            features = list
        } else {
            features = (spreed["features"] as? [Any])?.compactMap { $0 as? String } ?? []
        }
        let supported = features.contains("edit-messages")
        if Self.lastLoggedEditMessagesState != supported {
            Self.lastLoggedEditMessagesState = supported
            Self.loggedNoCapsFailure = false
            CallDebugLog.log("OcsApi", "capabilities: edit-messages supported=\(supported)")
        }
        return supported
    }

    /// Eigenen Benutzer-Status FRISCH vom Server holen (Run 15.09.):
    /// der DB-Stand (tableAccount.userStatusStatus) wird nur bei App-Start
    /// von NCService gepflegt - der Header-Button blieb sonst solange
    /// stehen, bis man den Picker öffnete.
    func fetchOwnUserStatus() async -> String? {
        // Run 15.09.: root statt base — base enthält bereits
        // /ocs/v2.php/apps/spreed, der alte Pfad war doppelt verschachtelt
        // und schlug immer fehl (Status-Pille stale, kein Bearbeiten).
        guard let body = await get("\(root)/ocs/v2.php/apps/user_status/api/v1/user_status") else { return nil }
        guard let data = body.data(using: .utf8),
              let env = try? decoder.decode(OcsEnvelope<LinkUserStatus>.self, from: data) else { return nil }
        let status = env.ocs.data?.status
        CallDebugLog.log("OcsApi", "own user status -> \(status ?? "nil")")
        return status
    }

    func listUserStatuses() async -> (byId: [String: String], byName: [String: String]) {
        guard let body = await get("\(root)/ocs/v2.php/apps/user_status/api/v1/statuses") else { return ([:], [:]) }
        guard let data = body.data(using: .utf8),
              let env = try? decoder.decode(OcsEnvelope<[LinkUserStatus]>.self, from: data) else { return ([:], [:]) }
        var byId: [String: String] = [:]
        var byName: [String: String] = [:]
        for entry in env.ocs.data ?? [] where !entry.userId.isEmpty {
            byId[entry.userId] = entry.status
            if !entry.displayName.isEmpty {
                byName[entry.displayName] = entry.status
            }
        }
        CallDebugLog.log("OcsApi", "user statuses: \(byId.count) users (byName \(byName.count))")
        return (byId, byName)
    }

    // MARK: - Lobby-Zulassen (Run 15.09.)

    enum LobbyAdmitResult {
        case admitted
        case notSupported
        case failed
    }

    /// Einzelnen Wartenden zulassen. Die Talk-24-REST-API dokumentiert
    /// keinen Einzel-Admit-Endpunkt (nur webinary/lobby an/aus) - es wird
    /// live gegen plausible Endpunkte probeziert; gefunden = .admitted,
    /// sonst .notSupported (Aufrufer faehrt den Lobby-Toggle-Fallback).
    func admitParticipant(token: String, attendeeId: Int) async -> LobbyAdmitResult {
        // Run 16.09. (EINZEL-ADMIT): Talk kennt keinen admit-Endpunkt,
        // ABER die Attendee-Permission 8 ("Can ignore lobby",
        // constants.md) hebt die Lobby für genau diesen Teilnehmer auf —
        // der Gast kann beitreten, während die Lobby für alle anderen
        // aktiv bleibt (GET-Probe -> PUT attendees/permissions).
        var req = signed(url: "\(base)/api/v4/room/\(token)/attendees/permissions", method: "PUT")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = "attendeeId=\(attendeeId)&method=add&permissions=8".data(using: .utf8)
        guard let (_, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else {
            CallDebugLog.log("OcsApi", "admit permissions -> transport FAILED")
            return .failed
        }
        CallDebugLog.log("OcsApi", "admit permissions attendee=\(attendeeId) -> \(http.statusCode)")
        if (200..<300).contains(http.statusCode) { return .admitted }
        if [404, 405, 501].contains(http.statusCode) { return .notSupported }
        return .failed
    }

    /// Erstellt eine (öffentliche) Gruppenkonversation für externe Teilnehmer.
    func createGroupRoom(name: String) async -> String? {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        let req = signed(url: "\(base)/api/v4/room?roomType=3&roomName=\(encoded)", method: "POST")
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode ?? 500 < 300 else { return nil }
        let env: OcsEnvelope<LinkConversation>? = try? decoder.decode(OcsEnvelope<LinkConversation>.self, from: data)
        return env?.ocs.data?.token
    }

    // MARK: - Calls / signaling

    func getSignalingSettings(token: String) async -> SignalingSettings? {
        let url = "\(root)/ocs/v2.php/apps/spreed/api/v3/signaling/settings?token=\(token)"
        guard let body = await get(url),
              let data = body.data(using: .utf8),
              let env = try? decoder.decode(OcsEnvelope<SignalingSettings>.self, from: data) else { return nil }
        return env.ocs.data
    }

    /// Joins the room as an active participant; returns the Nextcloud session id (for HPB room join).
    func joinRoom(token: String) async -> String? {
        let req = signed(url: "\(base)/api/v4/room/\(token)/participants/active", method: "POST")
        guard let (data, response) = try? await session.data(for: req) else {
            CallDebugLog.log("OcsApi", "joinRoom failed (no response)")
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "joinRoom http=\(status)")
        guard status < 300 else { return nil }
        let env = try? decoder.decode(OcsEnvelope<JoinRoomData>.self, from: data)
        return env?.ocs.data?.sessionId
    }

    func joinCall(token: String, flags: Int, silent: Bool = false) async -> Int {
        // Talk expects form-encoded fields; recordingConsent is mandatory
        // when the server enforces recording consent (otherwise 400
        // {"error":"consent"} and no call is opened). A silent join does not
        // ring the other participants.
        var req = signed(url: "\(base)/api/v4/call/\(token)", method: "POST")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = "flags=\(flags)&silent=\(silent ? "true" : "false")&recordingConsent=true".data(using: .utf8)
        let result = try? await session.data(for: req)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? -1
        var bodySnippet = ""
        if let data = result?.0, let text = String(data: data, encoding: .utf8) {
            bodySnippet = String(text.prefix(200))
        }
        CallDebugLog.log("OcsApi", "joinCall http=\(status) body=\(bodySnippet)")
        // P68g: Status zurückgeben (Retry-/404-Rejoin-Logik im CallSession).
        return status
    }

    func leaveCall(token: String) async {
        let req = signed(url: "\(base)/api/v4/call/\(token)", method: "DELETE")
        _ = try? await session.data(for: req)
    }

    /// Uploads a local file into the chat using Talk 24+'s conversation
    /// subfolder attachment flow (the legacy multipart chat POST only creates
    /// a text message - the file part is ignored server-side):
    /// 1. Probe the conversation Draft folder (and filename conflicts).
    /// 2. Upload the file via WebDAV into the Draft folder (random temp name).
    /// 3. Post the attachment - the server moves the file into the shared
    ///    room subfolder and creates the chat message with the file rich object.
    /// Run 22.09. (Feedback: geteilte Inhalte in EINER Nachrichten-Bubble):
    /// `referenceId` gruppiert mehrere Dateien zu einer Nachricht, `caption`
    /// ist der Nachrichtentext dieser Bubble (statt des Dateinamens).
    func uploadFileToChat(token: String, data: Data, fileName: String, mimeType: String,
                          referenceId: String? = nil, caption: String? = nil) async -> Bool {
        let headerName = fileName
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let safeName = headerName.isEmpty ? "file" : headerName

        // 1) Draft-Ordner ermitteln (Namens-Konflikte werden serverseitig geprüft).
        guard let draftFolder = await probeAttachmentFolder(token: token, fileName: safeName) else {
            CallDebugLog.log("OcsApi", "uploadFileToChat: probeAttachmentFolder failed")
            return false
        }
        // 2) Datei per DAV in den Draft-Ordner legen (zufälliger Temp-Name).
        let tempName = "\(UUID().uuidString.lowercased()).\( (safeName as NSString).pathExtension.isEmpty ? "bin" : (safeName as NSString).pathExtension )"
        guard await davUpload(toFolder: draftFolder, tempName: tempName, data: data, mimeType: mimeType) else {
            CallDebugLog.log("OcsApi", "uploadFileToChat: davUpload failed folder=\(draftFolder)")
            return false
        }
        // 3) Als Chat-Nachricht posten (Server verschiebt die Datei in den
        //    geteilten Raum-Ordner und erzeugt die Datei-Nachricht).
        let ok = await postAttachment(token: token, filePath: "\(draftFolder)/\(tempName)",
                                      fileName: safeName, referenceId: referenceId, caption: caption)
        CallDebugLog.log("OcsApi", "uploadFileToChat http=\(ok ? "ok" : "failed") name=\(safeName)")
        return ok
    }

    /// POST chat/{token}/attachment/folder - returns the Draft folder path
    /// relative to the user root (e.g. "Souvera/Link/<room>/Draft").
    private func probeAttachmentFolder(token: String, fileName: String) async -> String? {
        var req = signed(url: "\(base)/api/v1/chat/\(token)/attachment/folder", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["fileNames": [fileName], "allowUpdate": false])
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let env = try? decoder.decode(OcsEnvelope<AttachmentFolderProbe>.self, from: data),
              let folder = env.ocs.data?.folder, !folder.isEmpty else { return nil }
        return folder
    }

    /// PUT the file into the Draft folder via WebDAV (same credentials as the
    /// rest of the app; the folder path is URL-encoded per component).
    private func davUpload(toFolder folder: String, tempName: String, data: Data, mimeType: String) async -> Bool {
        let encodedFolder = folder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder
        guard let url = URL(string: "\(root)/remote.php/dav/files/\(account.username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? account.username)/\(encodedFolder)/\(tempName)") else {
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue(account.basicAuthHeader, forHTTPHeaderField: "Authorization")
        req.setValue(mimeType.isEmpty ? "application/octet-stream" : mimeType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, response) = try? await uploadSession.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (200..<300).contains(status)
    }

    /// POST chat/{token}/attachment - finalizes the upload and posts the chat
    /// message with the file rich object.
    private func postAttachment(token: String, filePath: String, fileName: String,
                                referenceId: String? = nil, caption: String? = nil) async -> Bool {
        var req = signed(url: "\(base)/api/v1/chat/\(token)/attachment", method: "POST")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var params: [String: String] = [
            "filePath": filePath,
            "referenceId": referenceId ?? UUID().uuidString,
            "fileName": fileName,
            "allowUpdate": "false"
        ]
        let effectiveCaption = (caption?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? caption! : fileName
        if let metaData = try? JSONSerialization.data(withJSONObject: ["caption": effectiveCaption]),
           let metaDataString = String(data: metaData, encoding: .utf8) {
            params["talkMetaData"] = metaDataString
        }
        let form = params.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.value)" }
            .joined(separator: "&")
        req.httpBody = form.data(using: .utf8)
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (200..<300).contains(status)
    }

    private struct AttachmentFolderProbe: Decodable {
        let folder: String?
        let renames: [[String: String]]?
    }

    /// Shares a Souvera/Nextcloud file into the conversation via the
    /// files_sharing API (room share type 10), mirroring the Android client.
    /// The share itself creates the chat message.
    /// Deletes a chat message (own messages).
    func deleteMessage(token: String, messageId: Int64) async -> Bool {
        let req = signed(url: "\(base)/api/v1/chat/\(token)/\(messageId)", method: "DELETE")
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "deleteMessage \(messageId) http=\(status)")
        return (200..<300).contains(status)
    }

    /// Edits a chat message (own messages).
    func editMessage(token: String, messageId: Int64, text: String) async -> Bool {
        // Run 15.09.: JSON-Body (wie sendMessage, das mit 201 funktioniert) —
        // das percent-encoded Form-Encoding produzierte 400er.
        var req = signed(url: "\(base)/api/v1/chat/\(token)/\(messageId)", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["message": text])
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        CallDebugLog.log("OcsApi", "editMessage \(messageId) http=\(status)")
        return (200..<300).contains(status)
    }

    func shareFileToChat(token: String, relativePath: String) async -> Bool {
        var components = URLComponents(string: "\(root)/ocs/v2.php/apps/files_sharing/api/v1/shares")!
        components.queryItems = [
            URLQueryItem(name: "path", value: relativePath),
            URLQueryItem(name: "shareType", value: "10"),
            URLQueryItem(name: "shareWith", value: token)
        ]
        let req = signed(url: components.url?.absoluteString ?? "", method: "POST")
        guard let (data, response) = try? await session.data(for: req) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        var bodySnippet = ""
        if let text = String(data: data, encoding: .utf8) {
            bodySnippet = String(text.prefix(200))
        }
        CallDebugLog.log("OcsApi", "shareFileToChat http=\(status) body=\(bodySnippet)")
        return (200..<300).contains(status)
    }

    private struct JoinRoomData: Decodable { let sessionId: String? }

    private struct CallParticipant: Decodable {
        let displayName: String?
        let actorType: String?
        let actorId: String?
        /// Run 13.12. (Log evnuaabflo, "geparst=5 nachFilter=0"): Der echte
        /// Response-Koerper traegt die Session-Bezuege als ARRAY
        /// ("sessionIds": ["..."]) - das einzelne "sessionId"-Feld fehlt
        /// bzw. ist nil. Deralte compactMap liess jeden Teilnehmer durch
        /// das leere sessionId fallen, obwohl "inCall":3 im Body stand
        /// (inCall war also korrekt dekodiert). Die Session-Id wird daher
        /// aus sessionIds.first abgeleitet, falls "sessionId" fehlt.
        let sessionId: String?
        /// Run 13.12.: Robust gegen Servervarianten - die Talk-API liefert
        /// das Bitflag teils als Int, teils als String ("3"). Beides wird
        /// akzeptiert; null/fehlt bleibt nil (Filter: != 0).
        let inCall: Int?

        enum CodingKeys: String, CodingKey {
            case displayName, actorType, actorId, sessionId, sessionIds, inCall
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
            actorType = try c.decodeIfPresent(String.self, forKey: .actorType)
            actorId = try c.decodeIfPresent(String.self, forKey: .actorId)
            // Session-Id: bevorzugt das Singular-Feld, sonst das
            // sessionIds-Array (erste Session des Teilnehmers).
            sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
                ?? c.decodeIfPresent([String].self, forKey: .sessionIds)?.first
            // inCall: Int versuchen, bei Typ-Mismatch String -> Int
            // ("inCall":"3"); fehlt/null => nil.
            if let intValue = try? c.decodeIfPresent(Int.self, forKey: .inCall),
               intValue != nil {
                inCall = intValue
            } else if let stringValue = try? c.decodeIfPresent(String.self, forKey: .inCall) {
                // Run 13.12.: String.flatMap iteriert über Characters
                // ([Int]-Befund in CI) - direkter Int-Init stattdessen.
                inCall = Int(stringValue)
            } else {
                inCall = nil
            }
        }
    }

    /// Teilnehmer im Call mit Session-Bezug (Run 11.09.): sessionId fuer
    /// die Zuordnung zu Video-/Platzhalter-Kacheln, actorId zum
    /// Herausfiltern der eigenen Person.
    /// Run 04.12.: `inCall` wird nicht mehr verworfen - die Talk-Bitflags
    /// (Bit 0 = im Call, Bit 1 = Audio verfuegbar/NICHT gemutet, Bit 2 =
    /// Video, Bit 3 = Screen) treiben den Mic-Mute-Indikator der Kacheln
    /// (Feedback Build 202612041237: "Ich sehe nichts davon umgesetzt").
    struct LinkCallParticipant: Equatable {
        let sessionId: String
        let userId: String
        let displayName: String
        let inCall: Int
    }

    /// Display names of the room participants currently in a call.
    /// Geister-Einträge (gelöschte Nutzer, beendete Gast-Sessions) werden
    /// ausgeblendet.
    func callParticipantNames(token: String) async -> [String] {
        await callParticipants(token: token).map(\.displayName)
    }

    func callParticipants(token: String) async -> [LinkCallParticipant] {
        let (ok, participants) = await callParticipantsRaw(token: token)
        guard ok else { return [] }
        // Run 04.12.: Nur Teilnehmer mit gesetzten inCall-Bitflags (die
        // Kacheln/Mic-Indikatoren arbeiten mit diesen).
        return participants.filter { $0.inCall != 0 }
    }

    /// Run 13.12. (Feedback Build 202612051402, Log evoeaabflt): Rohvariante
    /// fuer den Call-Ende-Watchdog im CallVC. Unterschiede zur gefilterten
    /// Variante:
    /// - `inCall != 0` wird NICHT gefiltert - der Watchdog muss sehen, dass
    ///   die eigene Session auf 0 gefallen ist (nach call_ended_everyone
    ///   steht der eigene Eintrag MIT inCall == 0 noch in der Liste).
    /// - ok-Flag: Transport-/Decode-Fehler liefern ok=false. Der Watchdog
    ///   darf das NICHT als Call-Ende werten - sonst wuerden zwei
    ///   fehlgeschlagene Polls einen lebenden Call beenden.
    func callParticipantsRaw(token: String) async -> (ok: Bool, participants: [LinkCallParticipant]) {
        // Run 05.12. (Diagnose Build 202612041956, Log etluaabe71): Der
        // Teilnehmer-Poll lieferte JEDES Mal eine leere Liste - deshalb
        // jetzt Status/Rohtag im Transport (logLabel) UND hier die
        // geparste Anzahl je Filterstufe plus je Teilnehmer
        // sessionId-Praefix|inCall. So ist erkennbar, OB die Antwort
        // Eintraege enthaelt und welche Filterstufe sie aussortiert.
        let raw = await get("\(base)/api/v4/room/\(token)/participants", logLabel: "callParticipants")
        guard let body = raw, let data = body.data(using: .utf8) else {
            CallDebugLog.log("OCS", "callParticipants: keine Antwort (nil) - Transport-/Statusfehler")
            return (false, [])
        }
        guard let env = try? decoder.decode(OcsEnvelope<[CallParticipant]>.self, from: data) else {
            CallDebugLog.log("OCS", "callParticipants: DECODE fehlgeschlagen body='\(body.prefix(300))'")
            return (false, [])
        }
        let parsed = env.ocs.data ?? []
        let deletedNames = ["Deleted user", "Gelöschter Benutzer", "Gelöschte Benutzerin", "Deleted user (Guest)", "Gelöschter Benutzer (Gast)"]
        let participants = parsed
            .filter { $0.actorType != "deleted_users" }
            .compactMap { participant -> LinkCallParticipant? in
                guard let name = participant.displayName,
                      !name.isEmpty, !deletedNames.contains(name),
                      let sessionId = participant.sessionId, !sessionId.isEmpty else { return nil }
                return LinkCallParticipant(sessionId: sessionId,
                                           userId: participant.actorId ?? "",
                                           displayName: name,
                                           inCall: participant.inCall ?? 0)
            }
        // Run 05.12.: Je Teilnehmer sessionId-Praefix|inCall - das inCall-
        // Bitflag (Bit 1 = Audio) treibt den Mic-Indikator der Kacheln.
        CallDebugLog.log("OCS", "callParticipants: geparst=\(parsed.count) "
                               + "nachFilter=\(participants.count) "
                               + participants.map { "\($0.sessionId.prefix(10))|inCall=\($0.inCall)" }.joined(separator: " "))
        return (true, participants)
    }

    // MARK: - HTTP plumbing

    private func get(_ url: String, longPoll: Bool = false, logLabel: String? = nil) async -> String? {
        let used = longPoll ? longPollSession : session
        let maxAttempts = longPoll ? 1 : 3
        for attempt in 0..<maxAttempts {
            let req = signed(url: url, method: "GET")
            do {
                let (data, response) = try await used.data(for: req)
                guard let http = response as? HTTPURLResponse else { return nil }
                // Run 05.12. (Diagnose Build 202612041956, Log etluaabe71):
                // Die OCS-Teilnehmerliste kam LEER an - ohne Status/Rohtag
                // war nicht erkennbar, ob 4xx, leeres data oder Decode-
                // Problem dahintersteckt. Bei gelabelten Polls jetzt Status,
                // Groesse und Body-Praefix (300 Zeichen) mitloggen.
                if let logLabel {
                    let text = String(data: data, encoding: .utf8) ?? "<kein UTF-8>"
                    CallDebugLog.log("OCS", "\(logLabel) status=\(http.statusCode) bytes=\(data.count) body='\(text.prefix(300))'")
                }
                if http.statusCode == Self.notModified {
                    // Run 15.09.: 304 beim Lang-Poll heißt "Timeout ohne
                    // neue Nachrichten" - ein ERFOLG, kein Fehler. Als
                    // leerer Body zurückgeben (decodeList -> []), damit
                    // der Poll keinen Backoff fährt. Bei der Historie
                    // (longPoll=false) bleibt es beim nil-Fehlerpfad.
                    if longPoll { return "" }
                    return nil
                }
                guard (200..<300).contains(http.statusCode) else {
                    if attempt + 1 < maxAttempts, Self.isTransient(status: http.statusCode) {
                        try? await Task.sleep(nanoseconds: Self.retryDelay(attempt))
                        continue
                    }
                    return nil
                }
                return String(data: data, encoding: .utf8)
            } catch {
                // Kurze Transport-/Serverzuckungen abfedern, bevor der
                // Cache-Fallback der Aufrufer greift (bis zu 2 Retries).
                if attempt + 1 < maxAttempts {
                    try? await Task.sleep(nanoseconds: Self.retryDelay(attempt))
                    continue
                }
                return nil
            }
        }
        return nil
    }

    private static func isTransient(status: Int) -> Bool {
        status == 429 || status >= 500
    }

    private static func retryDelay(_ attempt: Int) -> UInt64 {
        UInt64(500_000_000 * (attempt + 1))
    }

    private func signed(url: String, method: String) -> URLRequest {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.setValue(account.basicAuthHeader, forHTTPHeaderField: "Authorization")
        req.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    private func decodeList<T: Decodable>(_ body: String) -> [T] {
        guard let data = body.data(using: .utf8),
              let env = try? decoder.decode(OcsEnvelope<[T]>.self, from: data) else { return [] }
        return env.ocs.data ?? []
    }

    private static let connectTimeout: TimeInterval = 15
    private static let readTimeout: TimeInterval = 40
    private static let longPollTimeout: TimeInterval = 60
    private static let pageLimit = 100
    private static let notModified = 304
    private static let searchLimit = 20
    static let shareTypeRoom = 10
}
