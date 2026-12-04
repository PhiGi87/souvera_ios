// SPDX-FileCopyrightText: 2026 Souvera / Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Ported from souvera_android link/call/HpbSignalingClient.kt.
//
// Minimal client for the Nextcloud "High Performance Backend" signaling server
// (nextcloud-spreed-signaling protocol) used by Talk/"Link" calls. Handles the hello/welcome
// handshake (ticket auth), joining the call's room, and relaying WebRTC offer/answer/candidate
// messages between participant sessions. Wire-protocol correctness is validated on-device against
// the live HPB.

import Foundation

protocol HpbSignalingListener: AnyObject {
    func onConnected(ownSessionId: String, mcuActive: Bool)
    /// The signaling room join was confirmed - only now may joinCall run.
    func onRoomJoined()
    /// The server confirmed via participants/update that our own session is
    /// in-call; only now may we publish to the MCU (Janus rejects earlier
    /// publishers).
    func onSelfInCall()
    func onParticipants(sessionIds: [String])
    func onOffer(fromSession: String, sid: String?, roomType: String, sdp: String)
    func onAnswer(fromSession: String, sid: String?, roomType: String, sdp: String)
    func onCandidate(fromSession: String, sid: String?, roomType: String, candidate: [String: Any])
    /// Ein Teilnehmer hat den Call verlassen - ist die EIGENE Session
    /// dabei (jemand hat "fuer alle beendet" gedrueckt), muss der Call
    /// enden (Run-Feedback 11.09.: Call blieb offen).
    func onSessionsLeft(sessionIds: [String])
    /// Ein Teilnehmer hat seinen Bildschirmfreigabe-Stream (an-)geschaltet
    /// (unmute/mute mit roomType=screen) - talk-ios fordert daraufhin
    /// AKTIV den Screen-Offer an (NCCallController sendSendOfferMessage
    /// roomType screen).
    func onScreenShareActivity(fromSession: String, active: Bool)
    /// Bildschirmfreigabe wurde beendet - Screen-Peer/Stream/Kachel
    /// aufraeumen (talk-ios processUnshareScreen).
    func onScreenShareEnded(fromSession: String, roomType: String)
    /// Anzeigename einer Session (nickChanged-Signaling).
    func onSessionNick(session: String, name: String)
    /// Video an/aus der Remote-Session (mute/unmute name=video) - steuert
    /// das Avatar-Overlay der Kachel (talk-web: Avatar statt schwarz).
    func onRemoteVideoMuted(session: String, roomType: String, muted: Bool)
    /// Mikrofon an/aus der Remote-Session (mute/unmute name=audio bzw.
    /// ohne video-name, Run 04.12.) - Mikrofon-Indikator auf der Kachel.
    func onRemoteAudioMuted(session: String, roomType: String, muted: Bool)
    func onClosed()
}

/// Run 04.12.: Default-Implementierung (No-op), damit bestehende Listener
/// den neuen Audio-Mute-Callback optional nutzen koennen.
extension HpbSignalingListener {
    func onRemoteAudioMuted(session: String, roomType: String, muted: Bool) {}
}

final class HpbSignalingClient: NSObject, URLSessionWebSocketDelegate {
    private let settings: SignalingSettings
    private let backendUrl: String
    private let roomToken: String
    private weak var listener: HpbSignalingListener?

    private var session: URLSession!
    private var socket: URLSessionWebSocketTask?
    private var ownSessionId = ""
    /// P68q: nil = Room-Join erfolgt später per joinRoom(sessionId:)
    /// (frische Session, kein Ghost). Bei gesetzter Session (Reconnect-
    /// Fallback) wird der Room-Join automatisch nach dem Hello gesendet.
    private var ncSessionId: String?
    private var roomJoinSent = false
    /// P68h: Zähler für kollabierte Candidate-Logs.
    private var candidateSendCount = 0
    private var recvCandidateCount = 0

    private let roomTypeVideo = "video"

    init(settings: SignalingSettings, backendUrl: String, roomToken: String, ncSessionId: String?, listener: HpbSignalingListener) {
        self.settings = settings
        self.backendUrl = backendUrl
        self.roomToken = roomToken
        self.ncSessionId = ncSessionId
        self.listener = listener
        super.init()
    }

    /// P68q: Raum mit der FRISCHEN Session joinen (über die bestehende
    /// Verbindung). Der Aufrufer sorgt dafür, dass die Session frisch ist -
    /// eine einzige Session bedeutet keine "Gelöschter Benutzer"-Geister
    /// für den Call-Partner.
    func joinRoom(sessionId: String) {
        guard socket != nil else { return }
        ncSessionId = sessionId
        CallDebugLog.log("HpbSignaling", "join room with fresh session id")
        sendRoomJoin()
    }

    func connect() {
        guard let url = Self.websocketURL(for: settings.server) else {
            CallDebugLog.log("HpbSignaling", "invalid signaling server URL: \(settings.server)")
            listener?.onClosed()
            return
        }
        CallDebugLog.log("HpbSignaling", "connect \(url.absoluteString)")
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        socket = session.webSocketTask(with: url)
        socket?.resume()
        receiveLoop()
    }

    /// Builds the WebSocket URL for the external signaling server. Talk
    /// returns the HPB address with an https:// scheme (e.g.
    /// https://talk-sig-….oncloud.zone); URLSession requires ws/wss for
    /// WebSocket tasks, so the scheme is normalized. Missing schemes
    /// default to wss.
    static func websocketURL(for server: String) -> URL? {
        let trimmed = server.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: trimmed) else {
            if trimmed.isEmpty { return nil }
            return URL(string: "wss://\(trimmed)/spreed")
        }
        switch components.scheme {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default: components.scheme = "wss"
        }
        guard let host = components.host, !host.isEmpty else { return nil }
        if !(components.path).hasSuffix("/spreed") {
            components.path = "/spreed"
        }
        return components.url
    }

    func close() {
        // P70: laufenden Throttle-Reconnect abbrechen (User hat aufgelegt).
        reconnecting = false
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    // MARK: - Sending

    /// talk-ios NCSignalingMessage.functionDict(): roomType UND sid werden
    /// mitgesendet - der Echo-Wert des eingehenden Offers, damit der
    /// MCU die Antwort der richtigen Verbindung (video vs. screen)
    /// zuordnen kann.
    func sendOffer(toSession: String, sdp: String, roomType: String = "video", sid: String? = nil) {
        sendPayload(to: toSession, type: "offer", sdp: sdp, roomType: roomType, sid: sid)
    }

    func sendAnswer(toSession: String, sdp: String, roomType: String = "video", sid: String? = nil) {
        sendPayload(to: toSession, type: "answer", sdp: sdp, roomType: roomType, sid: sid)
    }

    func sendRequestOffer(toSession: String, roomType: String = "video") {
        sendMessage(to: toSession, data: ["to": toSession, "type": "requestoffer", "roomType": roomType])
    }

    func sendCandidate(toSession: String, candidate: [String: Any], roomType: String = "video", sid: String? = nil) {
        var data: [String: Any] = [
            "to": toSession, "type": "candidate", "roomType": roomType,
            "payload": ["type": "candidate", "candidate": candidate]
        ]
        if let sid { data["sid"] = sid }
        sendMessage(to: toSession, data: data)
    }

    private func sendPayload(to toSession: String, type: String, sdp: String, roomType: String, sid: String?) {
        var data: [String: Any] = [
            "to": toSession, "type": type, "roomType": roomType,
            "payload": ["type": type, "sdp": sdp]
        ]
        if let sid { data["sid"] = sid }
        CallDebugLog.log("HpbSignaling", "send to=\(toSession.prefix(12)) type=\(type) roomType=\(roomType) sid=\(sid ?? "-")")
        sendMessage(to: toSession, data: data)
    }

    private func sendMessage(to toSession: String, data: [String: Any]) {
        let envelope: [String: Any] = [
            "type": "message",
            "message": [
                "recipient": ["type": "session", "sessionid": toSession],
                "data": data
            ]
        ]
        // P68h: Candidate-Flut kollabieren (nur jede 15. Zeile loggen) -
        // entlastet das Log massiv und den Aufbau-Pfad.
        let msgType = data["type"] as? String ?? ""
        if msgType == "candidate" {
            candidateSendCount += 1
            if candidateSendCount % 15 == 1 {
                CallDebugLog.log("HpbSignaling", "send candidate #\(candidateSendCount) to=\(toSession)")
            }
        } else {
            CallDebugLog.log("HpbSignaling", "send to=\(toSession) type=\(msgType)")
        }
        send(envelope)
    }

    private func sendHello() {
        let hello: [String: Any] = [
            "version": "1.0",
            "features": ["chat-relay"],
            "auth": [
                "url": backendUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/ocs/v2.php/apps/spreed/api/v3/signaling/backend",
                "params": ["userid": settings.userId, "ticket": settings.ticket]
            ]
        ]
        send(["type": "hello", "hello": hello])
    }

    private func sendRoomJoin() {
        guard !roomJoinSent, let ncSessionId else { return }
        roomJoinSent = true
        send(["type": "room", "room": ["roomid": roomToken, "sessionid": ncSessionId]])
    }

    private func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        socket?.send(.string(text)) { _ in }
    }

    // MARK: - Receiving

    private func receiveLoop() {
        socket?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case let .string(text) = message { self.handle(text) }
                self.receiveLoop()
            case .failure(let error):
                CallDebugLog.log("HpbSignaling", "socket failure: \(error.localizedDescription)")
                // P70: Waehrend eines intenierten Throttle-Reconnects den
                // Call nicht abbrechen - der Reconnect baut neu auf.
                if !self.reconnecting {
                    self.listener?.onClosed()
                } else {
                    CallDebugLog.log("HpbSignaling", "socket closed by reconnect (call kept alive)")
                }
            }
        }
    }

    private var roomJoinedNotified = false
    /// P70: Einmal-Reconnect bei "throttled OCS response" vor dem Room-Join.
    private var throttledReconnectAttempted = false
    /// true, waehrend der intenierte Reconnect laeuft (onClosed unterdrueckt).
    private var reconnecting = false

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let type = root["type"] as? String
        CallDebugLog.log("HpbSignaling", "recv \(type ?? "?")")
        switch type {
        case "welcome": sendHello()
        case "hello": handleHello(root)
        case "room":
            // The signaling room join is confirmed - only now may the call
            // be opened via the OCS API.
            if !roomJoinedNotified {
                roomJoinedNotified = true
                listener?.onRoomJoined()
            }
        case "event": handleEvent(root)
        case "message": handleMessage(root)
        case "error":
            // Fehler-Details loggen (MCU/HPB-Ablehnungen sind sonst unsichtbar).
            CallDebugLog.log("HpbSignaling", "recv error body: \(String(text.prefix(600)))")
            // P70: "throttled OCS response" beim AUFBAU (vor dem Room-Join,
            // z. B. wenn der NC-Server drosselt): EINMALIG automatisch neu
            // verbinden, statt den Anruf sterben zu lassen. Nach dem
            // Room-Join gibt es eine MCU-Session - dort kein Reconnect.
            if text.contains("throttled OCS response"),
               !roomJoinedNotified, !throttledReconnectAttempted {
                throttledReconnectAttempted = true
                reconnecting = true
                CallDebugLog.log("HpbSignaling", "throttled during setup - reconnecting once in 3s")
                socket?.cancel(with: .goingAway, reason: nil)
                socket = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.reconnecting else { return }
                    self.reconnecting = false
                    self.connect()
                }
            }
        default: break
        }
    }

    private func handleHello(_ root: [String: Any]) {
        let hello = root["hello"] as? [String: Any]
        ownSessionId = hello?["sessionid"] as? String ?? ""
        let features = ((hello?["server"] as? [String: Any])?["features"] as? [String]) ?? []
        let mcuActive = features.contains("mcu")
        CallDebugLog.log("HpbSignaling", "hello mcu=\(mcuActive)")
        listener?.onConnected(ownSessionId: ownSessionId, mcuActive: mcuActive)
        // P68q: Automatischer Room-Join nur, wenn die Session bereits beim
        // Init übergeben wurde (Reconnect-Fallback). Der Normalfall joint
        // später per joinRoom(sessionId:) mit der frischen Session.
        if ncSessionId != nil {
            sendRoomJoin()
        }
    }

    /// Only "participants/update" carries the in-call participant list (with
    /// the inCall flag). "room/join" is mere presence and must NOT trigger
    /// peer connections (mirrors the Android client).
    private func handleEvent(_ root: [String: Any]) {
        guard let event = root["event"] as? [String: Any] else { return }
        let target = event["target"] as? String
        let type = event["type"] as? String
        // "leave": Sessions, die den Call verlassen haben (auch die
        // EIGENE, wenn jemand "fuer alle beendet" drueckt). Die Payload-
        // Form variiert (Array von Objekten ODER Objekt mit users/
        // sessions-Liste) - beide Formen akzeptieren, Roh-JSON loggen,
        // damit Abweichungen im Log sichtbar sind (Run 12.09.: Cast
        // schlug still fehl, "fuer alle beenden" zog nicht).
        if target == "room", type == "leave" {
            var sessions: [String] = []
            let leave = event["leave"]
            if let list = leave as? [String] {
                // BEKANNT gewordene Form (Log dzkmaaa1ku): plain Array von
                // Session-ID-Strings.
                sessions = list
            } else if let list = leave as? [[String: Any]] {
                for entry in list {
                    if let s = entry["sessionId"] as? String ?? entry["sessionid"] as? String {
                        sessions.append(s)
                    }
                }
            } else if let dict = leave as? [String: Any] {
                for key in ["users", "sessions", "sessionIds"] {
                    if let list = dict[key] as? [[String: Any]] {
                        for entry in list {
                            if let s = entry["sessionId"] as? String ?? entry["sessionid"] as? String {
                                sessions.append(s)
                            }
                        }
                    } else if let list = dict[key] as? [String] {
                        sessions.append(contentsOf: list)
                    }
                }
            }
            CallDebugLog.log("HpbSignaling", "event leave raw=\(leave ?? "nil") parsedSessions=\(sessions.map { String($0.prefix(8)) })")
            if !sessions.isEmpty {
                listener?.onSessionsLeft(sessionIds: sessions)
            }
            return
        }
        guard target == "participants", type == "update",
              let users = (event["update"] as? [String: Any])?["users"] as? [[String: Any]] else {
            if target == "room", type == "message", let raw = event["message"] {
                CallDebugLog.log("HpbSignaling", "event target=room type=message raw=\(raw)")
            } else {
                CallDebugLog.log("HpbSignaling", "event target=\(target ?? "?") type=\(type ?? "?") (ignored)")
            }
            return
        }

        var selfInCall = false
        var remotes: [String] = []
        // P68z: User-Zuordnung diagnostizieren ("Gelöschter Benutzer" beim
        // Call-Partner entsteht, wenn die MCU unsere Session ohne userId
        // broadcastet). Roh-Zeile je Teilnehmer: userId/session/inCall.
        var userLine = "participants raw:"
        for user in users {
            let userId = (user["userId"] as? String) ?? (user["userid"] as? String) ?? ""
            let inCall = (user["inCall"] as? Int ?? 0) != 0
            let session = (user["sessionId"] as? String) ?? (user["sessionid"] as? String) ?? ""
            let actor = (user["actorType"] as? String) ?? (user["actortype"] as? String) ?? ""
            userLine += " [userId=\(userId.isEmpty ? "-" : userId.prefix(16)) actor=\(actor) inCall=\(inCall) session=\(session.prefix(8))]"
            guard inCall, !session.isEmpty else { continue }
            if session == ownSessionId {
                selfInCall = true
            } else {
                remotes.append(session)
            }
        }
        CallDebugLog.log("HpbSignaling", "participants/update self=\(selfInCall) remotes=\(remotes.count)")
        CallDebugLog.log("HpbSignaling", userLine)
        if selfInCall {
            listener?.onSelfInCall()
        }
        // Auch bei leerer Liste melden: sonst erfährt der CallSession nie,
        // dass der letzte Remote-Teilnehmer gegangen ist (Raster bliebe
        // stehen statt in 1:1 zu wechseln).
        listener?.onParticipants(sessionIds: remotes)
    }

    private func handleMessage(_ root: [String: Any]) {
        guard let message = root["message"] as? [String: Any],
              let from = (message["sender"] as? [String: Any])?["sessionid"] as? String,
              let data = message["data"] as? [String: Any] else { return }
        let payload = data["payload"] as? [String: Any]
        let roomType = data["roomType"] as? String ?? "video"
        // talk-ios: die "sid" des Peers korreliert Answer/Candidate mit der
        // richtigen Verbindung am Server - PFLICHT bei Sessions mit zwei
        // Streams (video + screen), sonst landet die Antwort am falschen
        // Peer (Screenshare blieb schwarz).
        let sid = data["sid"] as? String
        // P68h: empfangene Candidate-Flut kollabieren (nur jede 15.).
        let recvType = data["type"] as? String ?? "?"
        if recvType == "candidate" {
            recvCandidateCount += 1
            if recvCandidateCount % 15 == 1 {
                CallDebugLog.log("HpbSignaling", "recv candidate #\(recvCandidateCount) from=\(from.prefix(8))")
            }
        } else {
            // Run 04.12.: Bei mute/unmute den payload-name mitloggen
            // (name=audio|video) - die Flag-Analyse der Logs kann damit
            // den Medienkanal jeder Meldung direkt zuordnen.
            let msgName = (recvType == "mute" || recvType == "unmute")
                ? (payload?["name"] as? String ?? "-") : nil
            CallDebugLog.log("HpbSignaling", "recv msg from=\(from.prefix(8)) type=\(recvType) roomType=\(roomType)" +
                             (msgName.map { " name=\($0)" } ?? ""))
        }
        switch data["type"] as? String {
        case "offer": if let sdp = payload?["sdp"] as? String { listener?.onOffer(fromSession: from, sid: sid, roomType: roomType, sdp: sdp) }
        case "answer": if let sdp = payload?["sdp"] as? String { listener?.onAnswer(fromSession: from, sid: sid, roomType: roomType, sdp: sdp) }
        case "candidate": if let cand = payload?["candidate"] as? [String: Any] { listener?.onCandidate(fromSession: from, sid: sid, roomType: roomType, candidate: cand) }
        case "unmute", "mute":
            // "last wins" (Run 04.12.): das Backend replays den
            // Medienzustand periodisch (~10 s, Log etieaabe7c) - jede
            // Meldung geht direkt an die Kachel und ueberschreibt den
            // vorherigen Wert korrekt.
            let muted = (data["type"] as? String) == "mute"
            if roomType == "screen" {
                listener?.onScreenShareActivity(fromSession: from,
                                                active: !muted)
            } else if roomType == "video" {
                let name = payload?["name"] as? String
                if name == "video" {
                    // Kamera-Zustand (bisheriger Pfad).
                    listener?.onRemoteVideoMuted(session: from, roomType: roomType, muted: muted)
                } else {
                    // Run 04.12. (Feedback Build 202611251237): Mikrofon-
                    // Zustand (name == "audio" bzw. ohne name) - fiel
                    // bisher auf den Boden, deshalb fehlte die Mic-Anzeige
                    // komplett.
                    listener?.onRemoteAudioMuted(session: from, roomType: roomType, muted: muted)
                }
            }
        case "unshareScreen":
            // Freigabe beendet (Run-Feedback 12.09.: Screen-Kachel fror ein
            // und verdeckte das Kamerabild) - talk-ios processUnshareScreen:
            // Screen-Peer schliessen, Stream+Kachel entfernen.
            listener?.onScreenShareEnded(fromSession: from, roomType: roomType)
        case "nickChanged":
            // Session-Name direkt aus dem Signaling (talk-ios
            // processNickChanged) - sofortige Namen statt 10s-Poll-Wartezeit.
            if let nick = payload?["name"] as? String, !nick.isEmpty {
                listener?.onSessionNick(session: from, name: nick)
            }
        default: break
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        sendHello()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        listener?.onClosed()
    }
}
