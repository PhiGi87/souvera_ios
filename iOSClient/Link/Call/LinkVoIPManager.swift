// SPDX-FileCopyrightText: 2026 Souvera / Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// PushKit + CallKit for "Link" (Nextcloud Talk) VoIP calls.
//
// - Generates a PushKit VoIP token and registers it Nextcloud-push-v2-compatibly with the Souvera
//   push proxy (https://push.souvera.eu). The proxy automatically targets the VoIP APNs topic
//   `eu.souvera.app.voip` for call notifications; the device only supplies the VoIP token
//   plus the existing device public key + signature that NCPushNotification already provisioned.
// - On an incoming VoIP push, decrypts the payload with the account's device private key (same E2E
//   material as normal notifications) and reports the call to CallKit so iOS rings even when the app
//   is suspended. Answering opens the in-app call UI.
//
// The exact dual-token (APNs + VoIP) registration contract is validated on-device against the live
// proxy; failures are logged and never crash the app.

import Foundation
import PushKit
import CallKit
import AVFoundation
import WebRTC
import NextcloudKit

final class LinkVoIPManager: NSObject {
    static let shared = LinkVoIPManager()

    private let global = NCGlobal.shared
    private var voipRegistry: PKPushRegistry?
    private let provider: CXProvider
    private let callController = CXCallController()

    /// The current PushKit VoIP token as a lowercase hex string (never logged in full).
    private(set) var voipToken: String = ""
    /// Call being offered via CallKit right now (set when reporting, consumed
    /// on answer or cleared on decline).
    private(set) var pendingIncomingCall: (token: String, title: String, hasVideo: Bool)?
    /// The currently running outgoing call (owned by this manager so it can
    /// outlive the call UI when the user switches to the chat).
    private(set) var activeSession: CallSession?
    /// Run 04.10. (Fix: Chat-Wechsel beendete den Call): Startzeit des
    /// laufenden Calls - der `call_ended_everyone`-Check darf nur auf
    /// Nachrichten NACH diesem Zeitpunkt reagieren (sonst beendet eine
    /// historische Systemnachricht den laufenden Call).
    private(set) var activeCallStartedAt: Date?
    private(set) var activeCallInfo: (token: String, title: String, withVideo: Bool)?
    /// Room token of the call currently reported to CallKit, keyed by CallKit UUID.
    private var activeCalls: [UUID: String] = [:]
    /// Run 19.09.: UUID des Fallback-Calls (leerer Token, iOS-Pflicht-Report
    /// wenn die Entschlüsselung noch nicht fertig ist) - wird beendet,
    /// sobald der echte Token bekannt ist.
    private var fallbackCallUUID: UUID?

    private override init() {
        let configuration = CXProviderConfiguration()
        // Befund 4: KEIN Kamera-/Video-Button im iOS-Fullscreen - der
        // System-Tap wäre ohnehin nicht von "In Souvera öffnen"
        // unterscheidbar (CallKit kennt keine Video-Action). Video läuft
        // im App-eigenen Vollscreen.
        configuration.supportsVideo = false
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: nil)
    }

    /// Call once at startup to begin receiving VoIP pushes.
    func register() {
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        voipRegistry = registry
    }

    // MARK: - Outgoing calls (shared session)

    /// Registriert die VoIP/Talk-Geräte neu (z. B. nach Account-Wechsel
    /// oder -Hinzufügen - läuft für ALLE Accounts).
    func refreshVoipRegistration() {
        subscribeVoipToken()
    }

    /// Registriert eine bereits laufende Session (z. B. die vom Call-VC
    /// privat erzeugte) im Shared State: Damit greifen endActiveCall,
    /// das "kein Fullscreen im eigenen Call"-Guard und die Geister-
    /// Bereinigung (leaveCall) für JEDE Session.
    func noteSessionStarted(_ session: CallSession, token: String, title: String, withVideo: Bool) {
        activeSession = session
        activeCallStartedAt = Date()
        activeCallInfo = (token, title, withVideo)
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
    }

    /// P68e: true, solange der App-eigene Call-Vollscreen präsentiert ist.
    /// Das LinkView-Banner ("Zum Anruf wechseln") bleibt dann aus.
    private(set) var isCallUIPresented = false

    func noteCallUIPresented() {
        guard !isCallUIPresented else { return }
        isCallUIPresented = true
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
    }

    func noteCallUIDismissed() {
        guard isCallUIPresented else { return }
        isCallUIPresented = false
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
    }

    /// P68e: ZENTRALER Übergang in den App-Call-Vollscreen. Präsentiert den
    /// CallVC IMMER an der laufenden Session (Reattach - kein Neustart,
    /// kein Flappen). Retries, wenn das Fenster noch nicht bereit ist
    /// (App-Start aus gesperrtem Zustand). Idempotent.
    func presentCallUIIfNeeded(retriesLeft: Int = 4) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Run 16.09.: App noch nicht active (Antwort aus Sperrbildschirm/
            // Banner) — später erneut versuchen, statt zu skippen.
            guard UIApplication.shared.applicationState == .active else {
                if retriesLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                        self?.presentCallUIIfNeeded(retriesLeft: retriesLeft - 1)
                    }
                } else {
                    CallDebugLog.log("LinkVoIPManager", "presentCallUI: skipped (app inactive after retries)")
                }
                return
            }
            // App ist aktiv: ggf. die CallKit-Audio-Session nachträglich
            // adoptieren/aktivieren (Fix: Lock-Screen-Annahme war stumm).
            self.ensureCallKitAudioActiveIfNeeded()
            guard let session = self.activeSession, !session.hasEnded,
                  let info = self.activeCallInfo,
                  let account = LinkAccount.active() else {
                CallDebugLog.log("LinkVoIPManager", "presentCallUI: skipped (no active session/info/account)")
                return
            }
            if self.isCallUIPresented {
                CallDebugLog.log("LinkVoIPManager", "presentCallUI: skipped (already presented)")
                return
            }
            guard let root = UIApplication.shared.mainAppWindow?.rootViewController else {
                if retriesLeft > 0 {
                    CallDebugLog.log("LinkVoIPManager", "presentCallUI: window not ready - retry in 0.5s (\(retriesLeft) left)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        self?.presentCallUIIfNeeded(retriesLeft: retriesLeft - 1)
                    }
                } else {
                    CallDebugLog.log("LinkVoIPManager", "presentCallUI: window never ready - giving up")
                }
                return
            }
            if root.presentedViewController is LinkCallViewController {
                CallDebugLog.log("LinkVoIPManager", "presentCallUI: skipped (CallVC already in hierarchy)")
                return
            }
            let callVC = LinkCallViewController(
                account: account,
                token: info.token,
                title: info.title,
                withVideo: info.withVideo,
                session: session
            )
            callVC.modalPresentationStyle = .fullScreen
            self.isCallUIPresented = true
            CallDebugLog.log("LinkVoIPManager", "presentCallUI: presenting attached token=\(info.token.prefix(8))")
            root.present(callVC, animated: true)
        }
    }

    /// P68g Pre-Warm: NUR die Signaling-Settings werden bereits beim
    /// VoIP-Push-Empfang geladen (vor der Annahme). joinRoom bleibt der
    /// Annahme vorbehalten - ein veralteter Session-Id aus dem Pre-Warm
    /// führte zu 404s beim joinCall und zum Session-Mismatch am MCU
    /// (keine Medien). Nur verwenden, wenn frisch (<25 s).
    private var prewarmedSettings: (token: String, settings: SignalingSettings, at: Date)?

    func consumePrewarmedSettings(for token: String) -> SignalingSettings? {
        guard let pre = prewarmedSettings, pre.token == token else { return nil }
        prewarmedSettings = nil
        guard Date().timeIntervalSince(pre.at) < 25 else { return nil }
        CallDebugLog.log("LinkVoIPManager", "pre-warmed settings consumed (\(String(format: "%.1f", Date().timeIntervalSince(pre.at)))s old)")
        return pre.settings
    }

    private func prewarmSettings(for token: String) {
        prewarmedSettings = nil
        Task { [weak self] in
            guard let self, let account = LinkAccount.active() else { return }
            let api = LinkOcsApi(account: account)
            guard let settings = await api.getSignalingSettings(token: token) else { return }
            self.prewarmedSettings = (token, settings, Date())
            CallDebugLog.log("LinkVoIPManager", "pre-warmed settings ready for \(token.prefix(8))")
        }
    }

    /// true, solange ein eingehender Anruf über CallKit klingelt - der
    /// In-App-Fullscreen muss dann NICHT zusätzlich erscheinen (Dedup).
    var hasRingingCall: Bool {
        pendingIncomingCall != nil || !activeCalls.isEmpty
    }

    /// Run 04.10. (Fix: kein Audio bei Annahme vom Sperrbildschirm): true,
    /// solange CallKit die Audio-Session hält (zwischen didActivate und
    /// didDeactivate). CallSession konfiguriert dann NUR und aktiviert NICHT
    /// selbst - sonst scheitert setActive(true) ("Session activation failed"),
    /// weil CallKit die Session noch nicht aktiviert hat.
    static var callKitAudioSessionActive = false

    /// Starts an outgoing call; the session stays alive independently of the
    /// call view controller so the UI can be re-attached later.
    func startOutgoingCall(account: LinkAccount, token: String, title: String, withVideo: Bool, callbacks: CallSessionCallbacks?) {
        endActiveCall()
        let session = CallSession(account: account, token: token, callbacks: callbacks, withVideo: withVideo)
        activeSession = session
        activeCallStartedAt = Date()
        activeCallInfo = (token, title, withVideo)
        session.start()
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
    }

    /// Meldet einen ausgehenden Call an CallKit (Talk-Standard: System-
    /// Integration, Hintergrund-Audio). AKTUELL DEAKTIVIERT: Der Report
    /// ohne `connectedAt` kann die Audio-Session dauerhaft blockieren
    /// (kein Ton in beide Richtungen) - erst nach sauberem Medien-Handshake
    /// wieder aktivieren.
    func reportOutgoingCall(token: String, title: String, withVideo: Bool) {
        guard Self.reportOutgoingToCallKit else {
            CallDebugLog.log("LinkVoIPManager", "outgoing CallKit report disabled (flag off)")
            return
        }
        let uuid = UUID()
        activeCalls[uuid] = token
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: title)
        update.hasVideo = withVideo
        provider.reportOutgoingCall(with: uuid, startedConnectingAt: nil)
        CallDebugLog.log("LinkVoIPManager", "outgoing call reported to CallKit token=\(token)")
    }

    private static let reportOutgoingToCallKit = false

    /// Starts an INCOMING call session (after the user accepted): same
    /// lifecycle as outgoing calls so banners and CallKit stay in sync.
    /// Der Berechtigungs-Flow läuft vor dem Session-Start (einmalig, Dialoge
    /// nur beim ersten Mal); ohne Kamera-Recht startet der Video-Call
    /// audio-only.
    @discardableResult
    func startIncomingCall(account: LinkAccount, token: String, title: String, withVideo: Bool) -> CallSession? {
        // Nur EINE Call-Session gleichzeitig (Parallele-Session-Schutz).
        endActiveCall()
        // Session erst nach der Berechtigungs-Prüfung anlegen, damit ein
        // abgelehnter Kamera-Zugriff gar nicht erst einen Video-Track
        // erzeugt (audio-only statt kaputtem Capture).
        let session = CallSession(account: account, token: token, callbacks: nil, withVideo: withVideo, silent: false)
        activeSession = session
        activeCallStartedAt = Date()
        activeCallInfo = (token, title, withVideo)
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
        Task {
            let allowPrompt = UIApplication.shared.applicationState == .active
            let audioOk = await CallPermissions.ensureAudio(allowPrompt: allowPrompt)
            CallDebugLog.log("LinkVoIPManager", "incoming call: microphone granted=\(audioOk)")
            if audioOk, withVideo {
                let cameraOk = await CallPermissions.ensureCamera(allowPrompt: allowPrompt)
                CallDebugLog.log("LinkVoIPManager", "incoming call: camera granted=\(cameraOk)")
                if cameraOk {
                    session.start()
                    return
                }
                // Kamera verweigert: Call ohne Video weiterführen.
                session.startAudioOnly()
                return
            }
            session.start()
        }
        return session
    }

    /// Adopts a session started by a call view controller so the call keeps
    /// running while the user switches to the chat.
    func takeOverCall(_ session: CallSession, token: String, title: String, withVideo: Bool) {
        activeSession = session
        activeCallStartedAt = Date()
        activeCallInfo = (token, title, withVideo)
        session.callbacks = nil
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
    }

    /// Called when the session reports it ended - clears the active state so
    /// banners disappear everywhere.
    func callSessionDidEnd(_ session: CallSession) {
        guard activeSession === session else { return }
        activeSession = nil
        activeCallStartedAt = nil
        activeCallInfo = nil
        // Den CallKit-System-Call mitbeenden: Sonst bleibt der
        // iOS-Fullscreen-Call nach dem App-Auflegen sichtbar.
        if let uuid = activeCallUUID {
            activeCallUUID = nil
            provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
        }
        NotificationCenter.default.post(name: .linkCallStateChanged, object: nil)
    }

    /// Ends the active call from any surface (banner, CarPlay, ...).
    /// Run 13.12.: idempotent - `CallSession.hangup()` verlaeuft sich im
    /// `endedOnce`-Guard, der zweite Aufruf ist ein No-op. Dadurch koennen
    /// der call_ended-Systemnachricht-Pfad (LinkViewModel) und der neue
    /// Participants-Flag-Watchdog (LinkCallViewController) parallel
    /// feuern, ohne dass doppelt aufgelegt wird. `onEnded()` entlaesst
    /// das Call-UI wie beim regulären Hangup-Pfad (dismiss).
    func endActiveCall() {
        activeSession?.hangup()
    }

    /// Läuft für den Raum gerade ein Call (für "call_ended_everyone")?
    func hasActiveCall(for token: String) -> Bool {
        guard let session = activeSession, !session.hasEnded else { return false }
        return session.token == token
    }

    /// The call was ended from inside the app (hangup button): close the
    /// matching CallKit transaction so no dead call remains.
    func callEndedByApp() {
        for uuid in activeCalls.keys {
            provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
        }
        activeCalls.removeAll()
        if let uuid = activeCallUUID {
            activeCallUUID = nil
            provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
        }
    }

#if DEBUG
    /// Simulates an incoming Talk call for UI testing (CallKit cannot show
    /// incoming calls in the iOS simulator, so the app presents its own
    /// full-screen accept/decline overlay instead).
    func simulateIncomingCall(token: String, title: String, hasVideo: Bool) {
        CallDebugLog.log("LinkVoIPManager", "simulated incoming call token=\(token) title=\(title) video=\(hasVideo)")
        NotificationCenter.default.post(
            name: .linkSimulateIncomingCall,
            object: nil,
            userInfo: ["token": token, "title": title, "hasVideo": hasVideo]
        )
    }
#endif

    // MARK: - Push-v2 VoIP registration

    private func subscribeVoipToken() {
        let tokenPreview = voipToken.isEmpty ? "empty" : "len \(voipToken.count)"
        guard !voipToken.isEmpty else {
            nkLog(tag: global.logTagPN, emoji: .error, message: "Link VoIP registration skipped: no PushKit token (\(tokenPreview))")
            SouveraLog.write("PushVoip", "registration skipped: no PushKit token")
            return
        }
        let proxyServerUrl = NCBrandOptions.shared.pushNotificationServerProxy
        // TALK-STANDARD (wie talk-ios NCKeyChainController.pushTokenSHA512):
        // Hash des KOMBINIERTEN Tokens ("normal voip") - genau der String,
        // den wir am Proxy als pushToken registrieren. Sonst kennt der
        // Proxy das Gerät nicht ("unknown device" -> Zeile wird gelöscht)
        // und der Call-Push kommt nie an.
        let combinedPushToken = SouveraPushRegistrar.combinedToken(
            normal: NCPreferences().deviceTokenPushNotification,
            voip: voipToken
        )
        guard !proxyServerUrl.isEmpty,
              let pushTokenHash = NCEndToEndEncryption.shared().createSHA512(combinedPushToken) else {
            nkLog(tag: global.logTagPN, emoji: .error, message: "Link VoIP registration skipped: no proxy URL or token hash")
            return
        }

        Task {
            // Vault-Seeding (VoIP-Kanal): gespeicherte Registrierungen aus
            // Builds ohne Vault in den Keychain-Vault übernehmen.
            let tblAccountsForSeed = await NCManageDatabase.shared.getAllTableAccountAsync()
            for tbl in tblAccountsForSeed {
                if let id = UserDefaults.standard.string(forKey: Self.voipDeviceIdentifierKey(tbl.account)),
                   let sig = UserDefaults.standard.string(forKey: Self.voipDeviceSignatureKey(tbl.account)),
                   let pk = UserDefaults.standard.string(forKey: Self.voipDevicePublicKeyKey(tbl.account)) {
                    SouveraPushCredentialVault.record(deviceIdentifier: id,
                                                      signature: sig,
                                                      publicKey: pk,
                                                      account: tbl.account,
                                                      channel: "voip")
                }
            }
            // Token-Hygiene: hat der VoIP-Token gewechselt (Reinstall),
            // werden die alten Registrierungen VOR der neuen abgemeldet -
            // keine Geräte-Leichen.
            let previousVoipToken = UserDefaults.standard.string(forKey: Self.voipTokenKey)
            if let previousVoipToken, previousVoipToken != voipToken {
                let tblAccounts = await NCManageDatabase.shared.getAllTableAccountAsync()
                for tblAccount in tblAccounts
                where UserDefaults.standard.string(forKey: Self.voipDeviceIdentifierKey(tblAccount.account)) != nil {
                    await Self.unregisterVoipPush(baseUrl: tblAccount.urlBase, username: tblAccount.user, account: tblAccount.account)
                }
            }
            UserDefaults.standard.set(voipToken, forKey: Self.voipTokenKey)
            await reconcileVoipForActiveAccount(
                proxyServerUrl: proxyServerUrl,
                pushTokenHash: pushTokenHash,
                combinedPushToken: combinedPushToken
            )
        }
    }

    /// Multi-Account (Variante 1): VoIP/Talk-Push nur für den AKTIVEN Account.
    /// Meldet die VoIP-Geräte aller anderen Accounts ab und registriert den
    /// aktiven - sonst kollidiert das gemeinsame kombinierte Token am Proxy
    /// (409) und Call-Push bleibt aus.
    private func reconcileVoipForActiveAccount(proxyServerUrl: String, pushTokenHash: String, combinedPushToken: String) async {
        // In-Flight-Dedupe (PushKit feuert teils doppelt) + keine parallelen
        // Läufe mit dem Normal-Kanal-Reconcile.
        guard await NCPushNotification.shared.tryEnterVoipFlight() else {
            SouveraLog.write("PushVoip", "reconcile skipped: already running")
            return
        }
        await reconcileVoipForActiveAccountLocked(proxyServerUrl: proxyServerUrl,
                                                  pushTokenHash: pushTokenHash,
                                                  combinedPushToken: combinedPushToken)
        await NCPushNotification.shared.exitVoipFlight()
    }

    private func reconcileVoipForActiveAccountLocked(proxyServerUrl: String, pushTokenHash: String, combinedPushToken: String) async {
        guard let activeTbl = await NCManageDatabase.shared.getActiveTableAccountAsync() else { return }
        let active = activeTbl.account
        // MULTI-ACCOUNT: Inaktive Accounts werden NICHT mehr abgemeldet -
        // der Proxy erlaubt mehrere Zeilen pro Push-Token. Beide Accounts
        // behalten Call-Push dauerhaft.
        // Aktiven Account registrieren (nur bei aktivem Link/Talk-Toggle).
        guard SouveraPushToggles.linkTalkEnabled(account: active) else { return }
        // Churn-Schutz: bereits erfolgreich mit DEMSELben Token registriert?
        // Dann keine erneute Server+Proxy-Registrierung (nur bei
        // Zustandsänderung: Account neu, Token-Wechsel, Logout/Merker weg).
        // Skip nur bei unverändertem Token UND unverändertem App-Build -
        // nach einem Update einmal vollständig neu registrieren (heilt
        // ggf. serverseitig gelöschte Gerätezeilen).
        if UserDefaults.standard.string(forKey: Self.voipRegStateKey(active))
            == "\(pushTokenHash)|\(SouveraBuildInfo.buildNumber)" {
            SouveraLog.write("PushVoip", "reconcile skipped for \(active): already registered (state unchanged)")
            return
        }
        // 429-Cooldown (gemeinsamer Merker mit dem Normal-Kanal).
        if NCPushNotification.registrationThrottleActive(active) {
            SouveraLog.write("PushVoip", "reconcile skipped for \(active): rate-limit cooldown active")
            return
        }
        guard let publicKeyData = NCPreferences().getPushNotificationPublicKey(account: active),
              let devicePublicKey = String(data: publicKeyData, encoding: .utf8) else {
            nkLog(tag: global.logTagPN, emoji: .error, message: "Link VoIP: no device public key for \(activeTbl.urlBase); regular push must register first")
            return
        }
        nkLog(tag: global.logTagPN, emoji: .start, message: "Registering Link VoIP push for \(activeTbl.urlBase) via proxy \(proxyServerUrl)")
        // KANAL-TRENNUNG mit ZWEI Servertoken: Die Server-Tabelle dedupliziert
        // Gerätezeilen pro (Benutzer, Session-Token). Diese Registrierung
        // läuft daher über die MAIL-Credential Y (zweites NC-Login, eigener
        // Token) - sonst würde sie die Normal-Push-Zeile überschreiben.
        let talkUserAgent = "Mozilla/5.0 (iOS) Nextcloud-Talk v21.0.0 (Souvera Workspace)"
        let registration = await Self.registerTalkDevice(
            account: active,
            baseUrl: activeTbl.urlBase,
            username: activeTbl.user,
            pushTokenHash: pushTokenHash,
            devicePublicKey: devicePublicKey,
            proxyServerUrl: proxyServerUrl,
            talkUserAgent: talkUserAgent
        )
        guard let registration,
              let deviceIdentifier = registration.deviceIdentifier,
              let signature = registration.signature,
              let subscribingPublicKey = registration.publicKey else {
            nkLog(tag: global.logTagPN, emoji: .error, message: "Link VoIP Nextcloud registration FAILED for \(activeTbl.urlBase)")
            UserDefaults.standard.set("failed NC \(Date())", forKey: "SouveraPushRegStatusVoip")
            SouveraLog.write("PushVoip", "NC registration FAILED \(activeTbl.urlBase)")
            return
        }
        nkLog(tag: global.logTagPN, emoji: .success, message: "Link VoIP Nextcloud registration OK for \(activeTbl.urlBase) (proxyServer=\(proxyServerUrl))")
        SouveraLog.write("PushVoip", "NC registration OK \(activeTbl.urlBase) (via mail credential)")
        // KANAL-GUARD: Liefert der Server für den Talk-Kanal DENSELBEN
        // deviceIdentifier wie der Normal-Kanal, würde der Proxy-POST die
        // Normal-Zeile mit dem kombinierten Token überschreiben (Mail-Push
        // tot). Dann Talk hier bewusst NICHT am Proxy registrieren.
        if deviceIdentifier == NCPreferences().getPushNotificationDeviceIdentifier(account: active) {
            SouveraLog.write("PushVoip", "TALK proxy registration ABORTED: server identifier COLLIDES with normal identifier (deviceId=\(deviceIdentifier)) - combined token would overwrite the normal row")
            UserDefaults.standard.set("failed identifier collision \(Date())", forKey: "SouveraPushRegStatusVoip")
            return
        }
        // Für die Abmeldung beim Logout/Account-Wechsel die Gerätedaten pro
        // Account merken.
        UserDefaults.standard.set(deviceIdentifier, forKey: Self.voipDeviceIdentifierKey(active))
        UserDefaults.standard.set(signature, forKey: Self.voipDeviceSignatureKey(active))
        UserDefaults.standard.set(subscribingPublicKey, forKey: Self.voipDevicePublicKeyKey(active))

        // Tolerante Registrierung: 2xx = Erfolg (Proxy antwortet mit leerem Body).
        let proxyOk = await SouveraPushRegistrar.registerAtProxy(proxyServerUrl: proxyServerUrl,
                                                                 pushToken: combinedPushToken,
                                                                 deviceIdentifier: deviceIdentifier,
                                                                 signature: signature,
                                                                 publicKey: subscribingPublicKey,
                                                                 account: active,
                                                                 channel: "voip")
        if proxyOk {
            nkLog(tag: global.logTagPN, emoji: .success, message: "Link VoIP proxy registration OK at \(proxyServerUrl)")
            UserDefaults.standard.set("ok \(Date())", forKey: "SouveraPushRegStatusVoip")
            // Churn-Merker: komplette Re-Registrierung nur bei Änderung.
            UserDefaults.standard.set("\(pushTokenHash)|\(SouveraBuildInfo.buildNumber)",
                                     forKey: Self.voipRegStateKey(active))
            SouveraLog.write("PushVoip", "proxy registration OK \(proxyServerUrl)")
        } else {
            nkLog(tag: global.logTagPN, emoji: .error, message: "Link VoIP proxy registration FAILED at \(proxyServerUrl)")
            UserDefaults.standard.set("failed proxy \(Date())", forKey: "SouveraPushRegStatusVoip")
            SouveraLog.write("PushVoip", "proxy registration FAILED \(proxyServerUrl)")
        }
    }

    private static let voipTokenKey = "souvera_voip_token"
    private static func voipRegStateKey(_ account: String) -> String { "souvera_voip_reg_state_" + account }
    private static func voipDeviceIdentifierKey(_ account: String) -> String { "souvera_voip_device_identifier_" + account }
    private static func voipDeviceSignatureKey(_ account: String) -> String { "souvera_voip_device_signature_" + account }
    private static func voipDevicePublicKeyKey(_ account: String) -> String { "souvera_voip_device_public_key_" + account }

    /// Logout-Cleanup: Talk-Gerät am Proxy UND am Server abmelden
    /// (Talk-Muster unsubscribeAccount) - keine toten Zeilen mehr.
    static func unregisterVoipPush(baseUrl: String, username: String, account: String) async {
        let defaults = UserDefaults.standard
        // Churn-Merker ungültig machen (Re-Registrierung erforderlich).
        defaults.removeObject(forKey: Self.voipRegStateKey(account))
        let identifier = defaults.string(forKey: voipDeviceIdentifierKey(account))
        let signature = defaults.string(forKey: voipDeviceSignatureKey(account))
        let publicKey = defaults.string(forKey: voipDevicePublicKeyKey(account))
        let proxy = NCBrandOptions.shared.pushNotificationServerProxy
        if let identifier, let signature, let publicKey, !proxy.isEmpty {
            let ok = await SouveraPushRegistrar.unregisterAtProxy(proxyServerUrl: proxy,
                                                                  deviceIdentifier: identifier,
                                                                  signature: signature,
                                                                  publicKey: publicKey,
                                                                  channel: "voip")
            if !ok {
                // DELETE mit dem aktuellen Key fehlgeschlagen: Vault-Einträge
                // dieses Geräts (historische Keys) ebenfalls versuchen - so
                // verschwinden auch Alt-Zeilen beim Logout.
                for entry in SouveraPushCredentialVault.all() where entry.deviceIdentifier == identifier {
                    _ = await SouveraPushRegistrar.unregisterAtProxy(proxyServerUrl: proxy,
                                                                     deviceIdentifier: entry.deviceIdentifier,
                                                                     signature: entry.signature,
                                                                     publicKey: entry.publicKey,
                                                                     channel: entry.channel)
                }
            }
        }
        // NC-Zeile (Talk, Token Y) entfernen - best effort.
        let manager = SouveraMailCredentialManager()
        if let mailAccount = await manager.ensureCombinedCredential(account: account) {
            await unregisterTalkDeviceOcs(baseUrl: baseUrl,
                                          username: username,
                                          ncPassword: mailAccount.mailPassword)
        }
        defaults.removeObject(forKey: voipDeviceIdentifierKey(account))
        defaults.removeObject(forKey: voipDeviceSignatureKey(account))
        defaults.removeObject(forKey: voipDevicePublicKeyKey(account))
        SouveraLog.write("PushVoip", "voip push unregistered for \(account)")
    }

    /// Eigener OCS-DELETE `ocs/v2.php/apps/notifications/api/v2/push` mit
    /// der übergebenen NC-Credential (Y).
    private static func unregisterTalkDeviceOcs(baseUrl: String,
                                                username: String,
                                                ncPassword: String) async {
        let root = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/ocs/v2.php/apps/notifications/api/v2/push") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        let raw = "\(username):\(ncPassword)"
        req.setValue("Basic \(Data(raw.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        req.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        req.setValue("Mozilla/5.0 (iOS) Nextcloud-Talk v21.0.0 (Souvera Workspace)", forHTTPHeaderField: "User-Agent")
        let result = try? await URLSession.shared.data(for: req)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? -1
        SouveraLog.write("PushVoip", "NC talk-device unregister http \(status)")
    }

    /// Registriert das Talk/VoIP-Gerät am Nextcloud-Server mit der
    /// MAIL-Credential (Y): eigener Session-Token -> EIGENE Gerätezeile mit
    /// apptype=talk. Ohne Mail-Credential: Fallback auf die normale
    /// NextcloudKit-Session (Zeile bleibt dann nextcloud - Mail/Chat-Push
    /// bleibt funktionsfähig, Call-Push fehlt).
    private static func registerTalkDevice(
        account: String,
        baseUrl: String,
        username: String,
        pushTokenHash: String,
        devicePublicKey: String,
        proxyServerUrl: String,
        talkUserAgent: String
    ) async -> (deviceIdentifier: String?, signature: String?, publicKey: String?)? {
        let manager = SouveraMailCredentialManager()
        var mailAccount = await manager.ensureCombinedCredential()
        if let mailAccount {
            let attempt = await registerTalkDeviceOcs(
                account: account,
                baseUrl: baseUrl,
                username: username,
                ncPassword: mailAccount.mailPassword,
                pushTokenHash: pushTokenHash,
                devicePublicKey: devicePublicKey,
                proxyServerUrl: proxyServerUrl,
                talkUserAgent: talkUserAgent
            )
            if let attempt { return attempt }
            // 401/Fehler: Credential prüfen/erneuern und EINMAL wiederholen.
            SouveraLog.write("PushVoip", "NC registration with mail credential failed - validating/renewing")
            if let renewed = await manager.renewCredential(), renewed.mailPassword != mailAccount.mailPassword {
                if let retry = await registerTalkDeviceOcs(
                    account: account,
                    baseUrl: baseUrl,
                    username: username,
                    ncPassword: renewed.mailPassword,
                    pushTokenHash: pushTokenHash,
                    devicePublicKey: devicePublicKey,
                    proxyServerUrl: proxyServerUrl,
                    talkUserAgent: talkUserAgent
                ) {
                    return retry
                }
            }
            SouveraLog.write("PushVoip", "NC registration via mail credential unavailable - falling back to NextcloudKit session (WARNUNG: nutzt Session X -> gleicher deviceIdentifier wie der Normal-Kanal, der Kollisions-Guard bricht den Proxy-POST ggf. ab)")
        }
        // Fallback: bisheriger Weg über die NextcloudKit-Session (X).
        let responsePN = await NextcloudKit.shared.subscribingPushNotificationAsync(serverUrl: baseUrl,
                                                                                    pushTokenHash: pushTokenHash,
                                                                                    devicePublicKey: devicePublicKey,
                                                                                    proxyServerUrl: proxyServerUrl,
                                                                                    account: account,
                                                                                    options: NKRequestOptions(customUserAgent: talkUserAgent))
        guard responsePN.error == .success else { return nil }
        return (responsePN.deviceIdentifier, responsePN.signature, responsePN.publicKey)
    }

    /// Eigener OCS-POST `ocs/v2.php/apps/notifications/api/v2/push` mit
    /// Talk-User-Agent und der übergebenen NC-Credential (Y).
    private static func registerTalkDeviceOcs(
        account: String,
        baseUrl: String,
        username: String,
        ncPassword: String,
        pushTokenHash: String,
        devicePublicKey: String,
        proxyServerUrl: String,
        talkUserAgent: String
    ) async -> (deviceIdentifier: String?, signature: String?, publicKey: String?)? {
        let root = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/ocs/v2.php/apps/notifications/api/v2/push") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        let raw = "\(username):\(ncPassword)"
        req.setValue("Basic \(Data(raw.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        req.setValue(talkUserAgent, forHTTPHeaderField: "User-Agent")

        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let params = [
            "pushTokenHash": pushTokenHash,
            "devicePublicKey": devicePublicKey,
            "proxyServer": proxyServerUrl
        ]
        let form = params
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        req.httpBody = form.data(using: .utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            SouveraLog.write("PushVoip", "NC talk-device registration http \(status)")
            // 429 = NC-Server-Rate-Limit: gemeinsamen Cooldown setzen.
            if status == 429 {
                NCPushNotification.markRegistrationThrottled(account)
            }
            guard (200..<300).contains(status),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ocs = json["ocs"] as? [String: Any],
                  let ocsData = ocs["data"] as? [String: Any] else { return nil }
            return (
                ocsData["deviceIdentifier"] as? String,
                ocsData["signature"] as? String,
                ocsData["publicKey"] as? String
            )
        } catch {
            SouveraLog.write("PushVoip", "NC talk-device registration failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Incoming call → CallKit

    /// Talk-Muster (maxRingingTime): unbeantwortete Push-Calls nach
    /// 45 s automatisch beenden - sonst klingelt das Gerät ewig.
    private var ringingTimeoutTimer: Timer?
    /// CallKit-UUID des aktuell laufenden (angenommenen) Calls - beim
    /// App-seitigen Auflegen wird der System-Call damit beendet.
    private var activeCallUUID: UUID?
    /// Run 25.09.: Beobachtet waehrend des Klingelns die Teilnehmer - wird
    /// der Call auf einem ANDEREN Geraet angenommen, endet die Klingel-UI
    /// hier automatisch ("answered elsewhere").
    private let ringingWatcher = LinkRingingWatcher()

    private func reportIncomingCall(roomToken: String, displayName: String, hasVideo: Bool, completion: @escaping () -> Void) {
        let uuid = UUID()
        activeCalls[uuid] = roomToken
        // Run 19.09. (Feedback): Der Fallback-Call (leerer Token) darf den
        // echten Token NICHT überschreiben - die Annahme braucht ihn.
        if !roomToken.isEmpty || pendingIncomingCall == nil {
            pendingIncomingCall = (roomToken, displayName, hasVideo)
        }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: displayName)
        update.hasVideo = hasVideo
        update.localizedCallerName = displayName
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            if let error {
                nkLog(tag: self?.global.logTagPN ?? NCGlobal.shared.logTagPN, emoji: .error, message: "Link CallKit report failed: \(error.localizedDescription)")
            } else {
                CallDebugLog.log("LinkVoIPManager", "reportNewIncomingCall OK (\(uuid.uuidString.prefix(8)))")
                self?.startRingingTimeout(for: uuid)
                // Run 25.09.: Klingeln auf "anderswo angenommen" beobachten.
                if !roomToken.isEmpty, let account = LinkAccount.active() {
                    DispatchQueue.main.async {
                        self?.ringingWatcher.start(account: account, token: roomToken) { [weak self] in
                            self?.endRingingAnsweredElsewhere()
                        }
                    }
                }
            }
            completion()
        }
    }

    private func startRingingTimeout(for uuid: UUID) {
        activeCallUUID = uuid
        DispatchQueue.main.async {
            self.ringingTimeoutTimer?.invalidate()
            self.ringingTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in
                guard let self, self.pendingIncomingCall != nil else { return }
                // Run 19.09. (Feedback: gejointer Call wurde gekillt): Der
                // Timeout darf die Session des Nutzers NICHT beenden - er
                // gilt nur, wenn (noch) keine Session läuft.
                if let session = self.activeSession, !session.hasEnded {
                    CallDebugLog.log("LinkVoIPManager", "ringing timeout skipped (session active)")
                    return
                }
                CallDebugLog.log("LinkVoIPManager", "ringing timeout - ending unanswered call")
                self.ringingWatcher.stop()
                self.pendingIncomingCall = nil
                self.activeCalls[uuid] = nil
                self.provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
                NotificationCenter.default.post(name: .linkEndCall, object: nil)
            }
        }
    }

    private func cancelRingingTimeout() {
        ringingTimeoutTimer?.invalidate()
        ringingTimeoutTimer = nil
        ringingWatcher.stop()
    }

    /// Run 25.09.: Der Call wurde auf einem ANDEREN Geraet angenommen -
    /// CallKit-Call hier sauber beenden (System-Grund "answeredElsewhere",
    /// iOS zeigt das passend an) und die In-App-Klingel-UI schliessen.
    private func endRingingAnsweredElsewhere() {
        guard (activeSession?.hasEnded ?? true) else {
            // Eigene Session laeuft bereits (hier angenommen) - nichts tun.
            CallDebugLog.log("LinkVoIPManager", "answered-elsewhere ignored (session active)")
            return
        }
        DispatchQueue.main.async {
            guard self.pendingIncomingCall != nil else { return }
            CallDebugLog.log("LinkVoIPManager", "ringing dismissed: answered on another device")
            self.cancelRingingTimeout()
            if let uuid = self.activeCallUUID {
                self.provider.reportCall(with: uuid, endedAt: Date(), reason: .answeredElsewhere)
                self.activeCalls[uuid] = nil
            }
            if let fallback = self.fallbackCallUUID {
                self.provider.reportCall(with: fallback, endedAt: Date(), reason: .answeredElsewhere)
                self.activeCalls[fallback] = nil
                self.fallbackCallUUID = nil
            }
            self.pendingIncomingCall = nil
            self.activeCallUUID = nil
            NotificationCenter.default.post(name: .linkEndCall, object: nil)
        }
    }

    /// Decrypts a VoIP payload with the account device private key and pulls out the call info.
    private func decryptCallPayload(_ payload: [AnyHashable: Any]) -> (roomToken: String, displayName: String, hasVideo: Bool)? {
        guard let message = payload["subject"] as? String else { return nil }
        for tblAccount in NCManageDatabase.shared.getAllTableAccount() {
            guard let privateKey = NCPreferences().getPushNotificationPrivateKey(account: tblAccount.account),
                  let decrypted = NCPushNotificationEncryption.shared().decryptPushNotification(message, withDevicePrivateKey: privateKey),
                  let data = decrypted.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            // Für die Feld-Verifikation mit einem echten Anruf: komplettes
            // entschlüsseltes JSON loggen (keine Secrets).
            CallDebugLog.log("LinkVoIPManager", "decrypted call push: \(decrypted)")
            let rich = json["subjectRichParameters"] as? [String: Any]
            let callRich = rich?["call"] as? [String: Any]
            // Talk liefert den Raum-Token in objectId; aeltere/andere
            // Feldnamen werden toleriert.
            let roomToken = (json["objectId"] as? String)
                ?? (callRich?["id"] as? String)
                ?? (json["id"] as? String)
                ?? (json["nid"].map { "\($0)" } ?? "")
            let displayName = (callRich?["name"] as? String)
                ?? (json["subject"] as? String)
                ?? NSLocalizedString("_link_incoming_call_", comment: "")
            let type = (json["type"] as? String) ?? ""
            let hasVideo = type.contains("video")
            return (roomToken, displayName, hasVideo)
        }
        return nil
    }
}

// MARK: - PKPushRegistryDelegate

extension LinkVoIPManager: PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        voipToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        nkLog(tag: global.logTagPN, emoji: .success, message: "PushKit VoIP token received, length \(voipToken.count)")
        subscribeVoipToken()
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        nkLog(tag: global.logTagPN, emoji: .info, message: "PushKit VoIP token invalidated")
        voipToken = ""
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { completion(); return }
        // iOS REQUIRES reporting a call for every VoIP push, else the app is killed. Always report.
        if let call = decryptCallPayload(payload.dictionaryPayload) {
            // P68g: Settings VOR der Annahme vorwärmen (joinRoom bleibt
            // der Annahme vorbehalten - Session-Frische ist kritisch).
            prewarmSettings(for: call.roomToken)
            // Run 19.09. (Feedback: Anruf angenommen, aber Call startet
            // nicht): EIN CallKit-Call pro Talk-Raum - wiederkehrende
            // Pushes für denselben Raum aktualisieren den bestehenden
            // Call, statt neue UUIDs zu stapeln (6 Calls für EINEN
            // Anruf im Log d12qaaa3xf).
            if let existing = activeCalls.first(where: { $0.value == call.roomToken }) {
                pendingIncomingCall = (call.roomToken, call.displayName, call.hasVideo)
                completion()
                return
            }
            // Run 19.09.: Läuft noch ein Fallback-Call (leerer Token),
            // wird er beendet und der echte gemeldet.
            if let fallback = fallbackCallUUID, activeCalls[fallback] != nil {
                provider.reportCall(with: fallback, endedAt: Date(), reason: .remoteEnded)
                activeCalls[fallback] = nil
                fallbackCallUUID = nil
            }
            reportIncomingCall(roomToken: call.roomToken, displayName: call.displayName, hasVideo: call.hasVideo, completion: completion)
        } else {
            // Run 19.09.: Fallback-Call (leerer Token, iOS-Pflicht-Report
            // wenn die Entschlüsselung noch nicht fertig ist) - DER
            // pendingIncomingCall-Token darf hier NICHT überschrieben
            // werden (sonst geht der echte Token verloren).
            reportIncomingCall(roomToken: "", displayName: NSLocalizedString("_link_incoming_call_", comment: ""), hasVideo: true, completion: completion)
            fallbackCallUUID = activeCalls.first(where: { $0.value.isEmpty })?.key
        }
    }
}

// MARK: - CXProviderDelegate

extension LinkVoIPManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        activeCalls.removeAll()
        Self.callKitAudioSessionActive = false
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        cancelRingingTimeout()
        // Run 04.10. (Fix: kein Audio bei CallKit-Annahme): Ab jetzt hält
        // CallKit die Audio-Session - der gleich startende Session-Start darf
        // daher NICHT selbst setActive(true) versuchen (das scheiterte:
        // "Session activation failed"). Aktiviert wird in didActivate bzw.
        // im Fallback beim Präsentieren der UI.
        Self.callKitAudioSessionActive = true
        // Run 16.09. (Crash-/Suspend-Fix): Background-Assertion vom Answer
        // bis zum abgeschlossenen Signaling-Join — sonst suspendiert iOS
        // die App beim Antworten aus Sperrbildschirm/Banner, bevor der
        // Call-Join fertig ist (Log d09qaaa3o0: kein Join nach didActivate).
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "link-call-answer")
        defer {
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        }
        // Run 19.09. (Feedback: Call startet nicht nach Annahme): Wenn der
        // angenommene Call der Fallback-Call (leerer Token) ist, den
        // letzten bekannten echten Token aus pendingIncomingCall nutzen.
        var roomToken = activeCalls[action.callUUID] ?? ""
        if roomToken.isEmpty, let pending = pendingIncomingCall, !pending.token.isEmpty {
            roomToken = pending.token
        }
        activeCalls[action.callUUID] = nil
        if roomToken.isEmpty { fallbackCallUUID = nil }
        // CallKit-UUID behalten: Der System-Call läuft weiter und wird
        // beim App-seitigen Auflegen via reportCall beendet.
        activeCallUUID = action.callUUID
        action.fulfill()
        if !roomToken.isEmpty {
            let pending = pendingIncomingCall
            pendingIncomingCall = nil
            // Session ZENTRAL hier starten - funktioniert auch bei
            // gesperrtem Gerät/Hintergrund (keine UI-Abhängigkeit). Der
            // AppDelegate-Observer präsentiert danach nur noch die UI.
            if let account = LinkAccount.active() {
                _ = startIncomingCall(
                    account: account,
                    token: roomToken,
                    title: pending?.title ?? "",
                    withVideo: pending?.hasVideo ?? false
                )
            }
            NotificationCenter.default.post(
                name: .linkAnswerCall,
                object: nil,
                userInfo: [
                    "token": roomToken,
                    "title": pending?.title ?? "",
                    "hasVideo": pending?.hasVideo ?? false
                ]
            )
        }
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        // System-Mute mit der Session synchronisieren - sonst flappt der
        // Mute-Button der System-UI und Mute wirkt aus der System-UI nicht.
        activeSession?.setMuted(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        cancelRingingTimeout()
        activeCalls[action.callUUID] = nil
        pendingIncomingCall = nil
        activeCallUUID = nil
        action.fulfill()
        // Auflegen beendet die aktive Session IMMER - auch wenn die
        // Call-UI nie präsentiert werden konnte (gesperrtes Gerät).
        endActiveCall()
        NotificationCenter.default.post(name: .linkEndCall, object: nil)
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // Run 04.10. (Fix: kein Audio bei CallKit-Annahme): CallKit hält die
        // Session - WebRTC MUSS sie adoptieren, sonst läuft die Audio-Unit
        // nicht (genau das war der stumme Lock-Screen-Call). Danach nur noch
        // konfigurieren + Audio freigeben (kein eigenes setActive).
        Self.callKitAudioSessionActive = true
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        CallDebugLog.log("LinkVoIPManager", "CallKit didActivate audioSession - adopted by WebRTC")
        CallSession.activateCallAudioSession()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Self.callKitAudioSessionActive = false
        // Run 04.10.: WebRTC über die Deaktivierung informieren (CallKit-
        // Integration) + Audio-Unit stoppen.
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
        CallDebugLog.log("LinkVoIPManager", "CallKit didDeactivate audioSession")
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        session.isAudioEnabled = false
        try? session.setActive(false)
        session.unlockForConfiguration()
        // P68e: "In Souvera öffnen"/Video im System-Fullscreen -> genau hier
        // in den App-Call-Vollscreen übergehen (Guard im Presenter greift
        // nur bei noch laufender Session - beim Auflegen passiert nichts).
        presentCallUIIfNeeded()
    }

    /// Run 04.10. (Fallback): Hat CallKit die Session nie aktiviert (z. B.
    /// Annahme vom Sperrbildschirm, didActivate blieb aus), beim Präsentieren
    /// der UI nachholen - damit hilft der Wechsel in die App.
    private func ensureCallKitAudioActiveIfNeeded() {
        guard activeCallUUID != nil, !Self.callKitAudioSessionActive else { return }
        Self.callKitAudioSessionActive = true
        RTCAudioSession.sharedInstance().audioSessionDidActivate(AVAudioSession.sharedInstance())
        CallSession.activateCallAudioSession()
        CallDebugLog.log("LinkVoIPManager", "CallKit audio session adopted (fallback on app active)")
    }
}

extension Notification.Name {
    static let linkAnswerCall = Notification.Name("linkAnswerCall")
    static let linkEndCall = Notification.Name("linkEndCall")
    /// Die Call-UI wurde beendet: SwiftUI muss die fullScreenCover-Items
    /// leeren, sonst bleibt ein weisser Cover zurück.
    static let linkCallUIClose = Notification.Name("linkCallUIClose")
    /// Räume wurden außerhalb des Link-Tabs geändert (z. B. Kalender-Channel).
    static let linkRoomsChanged = Notification.Name("linkRoomsChanged")
    /// Simulierter eingehender Anruf (DEBUG, Simulator).
    static let linkSimulateIncomingCall = Notification.Name("linkSimulateIncomingCall")
}
