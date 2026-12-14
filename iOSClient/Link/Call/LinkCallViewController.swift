// SPDX-FileCopyrightText: 2026 Souvera / Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// In-call UI for "Link": full-screen remote video with a local self-view and mute/video/hangup
// controls. Driven by CallSession. Mirrors android link/call/CallActivity.

import UIKit
import SwiftUI
import AVFoundation
import WebRTC

final class LinkCallViewController: UIViewController, CallSessionCallbacks {
    private let account: LinkAccount
    private let token: String
    private let title_: String

    private var session: CallSession?
    private let localView = RTCMTLVideoView()
    private var localTrack: RTCVideoTrack?

    /// Kachel eines Remote-Streams; Key = session|roomType. BIS ZUM
    /// ERSTEN gerenderten Frame zeigt sie ein Avatar-Overlay (Initialen +
    /// Name, talk-web-Stil) - keine schwarzen/leeren Kacheln mehr, wenn
    /// eine Kamera aus ist oder ein Stream (z. B. Screenshare) noch keine
    /// Frames liefert (Run-Feedback 12.09.).
    private final class StreamTile: NSObject, RTCVideoViewDelegate {
        let container = UIView()
        let videoView = RTCMTLVideoView()
        let session: String
        let roomType: String
        var track: RTCVideoTrack?
        private var hasRenderedFrame = false
        /// Run 25.09.: Video stumm/aus -> das Avatar-Overlay darf NICHT
        /// durch den 10-s-Fallback verschwinden (es kommt nie ein Frame).
        /// Run 04.10. (Fix: schwarzer Screen statt Avatar nach App-Wechsel):
        /// Kacheln starten ALS STUMM - das Avatar-Overlay bleibt stehen, bis
        /// ein explizites `unmute`-Signaling kommt. Der 10-s-Fallback
        /// blendete sonst das Overlay aus (hasRenderedFrame bleibt bei
        /// audio-only Gegnern leer) und hinterliess Schwarz.
        var isVideoMuted = true
        /// Run 04.12. (Feedback Build 202611251237): Mikrofon-Zustand der
        /// Remote-Session - steuert den Mic-Slash-Indikator unten rechts
        /// auf der Kachel (gleiche Optik-Familie wie das Avatar-Overlay).
        var isAudioMuted = false { didSet { updateMicIndicator() } }
        private let micIndicator = UIImageView()
        private let overlay = UIView()
        private let overlayAvatar = UILabel()
        private let overlayAvatarImage = UIImageView()
        // Run 04.10. (Feedback: Name doppelt): Der Overlay-Name unten links
        // entfaellt - der Name steht genau EINMAL oben mittig (attachNameLabel).

        init(session: String, roomType: String) {
            self.session = session
            self.roomType = roomType
            container.backgroundColor = .black
            container.layer.cornerRadius = 10
            container.clipsToBounds = true
            // Screenshare IMMER komplett sichtbar (Fit statt Fill) -
            // quer wie hochkant; Kamera bleibt AspectFill (Run 12.09.).
            videoView.videoContentMode = roomType == "screen" ? .scaleAspectFit : .scaleAspectFill
            // Run 21.11. (Diagnose-Härtung Mini-Kachel-Drag): Subviews ohne
            // eigenen Recognizer duerfen Touches nicht schlucken - sonst
            // feuert der Pan-Recognizer am Container nie ("Es passiert
            // nichts"). Der Renderer ist reine Anzeige.
            videoView.isUserInteractionEnabled = false
            videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoView.frame = container.bounds
            container.addSubview(videoView)
            super.init()
            videoView.delegate = self
            buildOverlay()
        }

        /// Avatar-Overlay (Kreis + Name unten links, wie talk-web).
        private func buildOverlay() {
            overlay.backgroundColor = UIColor(white: 0.13, alpha: 1)
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.frame = container.bounds
            // Run 21.11.: Das Overlay liegt vollflaechig ueber der Kachel -
            // mit default isUserInteractionEnabled = true war es der
            // Haupt-Touch-Kaeschlucker des Mini-Kachel-Pans.
            overlay.isUserInteractionEnabled = false
            overlayAvatar.textAlignment = .center
            overlayAvatar.textColor = .white
            overlayAvatar.font = .systemFont(ofSize: 30, weight: .medium)
            // Run 25.09.: neutraler Kreis als Fallback bis das Server-
            // Avatar-Bild geladen ist (keine geratene Farbe).
            overlayAvatar.backgroundColor = UIColor(white: 0.25, alpha: 1)
            overlayAvatar.isUserInteractionEnabled = false
            overlayAvatar.translatesAutoresizingMaskIntoConstraints = false
            overlayAvatarImage.contentMode = .scaleAspectFill
            overlayAvatarImage.clipsToBounds = true
            overlayAvatarImage.isHidden = true
            overlayAvatarImage.isUserInteractionEnabled = false
            overlayAvatarImage.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(overlayAvatar)
            overlay.addSubview(overlayAvatarImage)
            container.addSubview(overlay)
            // Run 04.12.: Mic-Slash-Indikator (dezent unten rechts) - setzt
            // sich vom Video-Mute-Avatar ab, ist aber im selben Stil
            // (kleines, halbtransparentes Icon auf dunklem Grund).
            micIndicator.image = UIImage(systemName: "mic.slash")
            micIndicator.tintColor = UIColor(white: 1.0, alpha: 0.85)
            micIndicator.contentMode = .center
            micIndicator.backgroundColor = UIColor(white: 0.0, alpha: 0.45)
            micIndicator.layer.cornerRadius = 10
            micIndicator.isHidden = true
            micIndicator.isUserInteractionEnabled = false
            micIndicator.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(micIndicator)
            NSLayoutConstraint.activate([
                micIndicator.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
                micIndicator.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
                micIndicator.widthAnchor.constraint(equalToConstant: 22),
                micIndicator.heightAnchor.constraint(equalToConstant: 22)
            ])
            NSLayoutConstraint.activate([
                overlayAvatar.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                overlayAvatar.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
                overlayAvatar.widthAnchor.constraint(equalToConstant: 110),
                overlayAvatar.heightAnchor.constraint(equalToConstant: 110),
                overlayAvatarImage.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                overlayAvatarImage.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
                overlayAvatarImage.widthAnchor.constraint(equalToConstant: 110),
                overlayAvatarImage.heightAnchor.constraint(equalToConstant: 110)
            ])
        }

        /// Run 25.09.: Zuletzt bekannter Name der Kachel - ein Re-Offer
        /// (Video an/aus) durfte die Identitaet nicht mit "?" leeren,
        /// nur weil der Teilnehmer-Poll die Session noch nicht kennt.
        private(set) var currentName: String = ""

        func setOverlayIdentity(initials: String, name: String) {
            guard !name.isEmpty, !LinkCallViewController.isDeletedUserName(name) else { return }
            currentName = name
            overlayAvatar.text = initials.uppercased()
            overlayAvatar.textColor = .white
            overlayAvatar.layer.cornerRadius = 55
            overlayAvatar.clipsToBounds = true
            overlayAvatarImage.layer.cornerRadius = 55
            overlayAvatarImage.clipsToBounds = true
            // Der Name steht oben mittig (attachNameLabel) - hier nur Avatar.
        }

        /// Run 25.09.: Server-Avatar (wie die Raumliste) - ersetzt die
        /// Initialen, sobald geladen; nil laesst den neutralen Kreis.
        func setAvatarImage(_ image: UIImage?) {
            overlayAvatarImage.image = image
            overlayAvatarImage.isHidden = (image == nil)
            overlayAvatar.isHidden = (image != nil)
        }

        /// Run 04.12.: Mic-Indikator gemäß isAudioMuted zeigen/verstecken.
        /// Aufruf erfolgt auf dem Main-Thread (Callbacks des VCs) und über
        /// den didSet-Observer. bringSubviewToFront haelt das Icon auch
        /// ueber dem Avatar-Overlay sichtbar (Rotation haengt das Overlay
        /// sonst nach vorn).
        private func updateMicIndicator() {
            let wasHidden = micIndicator.isHidden
            micIndicator.isHidden = !isAudioMuted
            // Run 05.12. (Fix "Mic-Icons unsichtbar", Build 202612041956):
            // bringSubviewToFront JEDES Mal - showOverlay() haengt das
            // Avatar-Overlay per bringSubviewToFront WIEDER nach vorn, das
            // Mic-Icon lag danach unter dem Overlay und war unsichtbar
            // (alle Kacheln im Feedback-Screenshot zeigen das Overlay).
            // Beim nicht gemuteten Icon ist der Aufruf harmlos (hidden).
            container.bringSubviewToFront(micIndicator)
            // Run 05.12. (Diagnose): Sichtbarkeitswechsel kurz loggen - nur
            // bei Aenderung, sonst flutet der didSet-Observer das Log.
            if wasHidden != micIndicator.isHidden {
                CallDebugLog.log("CallVC", "mic-indicator session=\(session.prefix(10)) -> \(isAudioMuted ? "visible" : "hidden")")
            }
        }

        private var overlayFallbackTask: Task<Void, Never>?

        func showOverlay() {
            hasRenderedFrame = false
            overlay.isHidden = false
            // Run 04.10. (Fix: schwarzer Screen statt Avatar nach App-Wechsel):
            // Overlay IMMER vor das Video legen - sonst kann ein schwarzer,
            // noch nicht rendernder VideoView den Avatar verdecken.
            container.bringSubviewToFront(overlay)
            // Run 05.12. (Fix "Mic-Icons unsichtbar"): Das nach vorn
            // geholte Overlay haengte das Mic-Icon hinten an - bei
            // gemutetem Mikrofon sofort wieder ueber das Overlay legen.
            if isAudioMuted { container.bringSubviewToFront(micIndicator) }
            // Fallback: feuert didChangeVideoSize nicht, verschwindet das
            // Overlay spaetestens nach 10s - echtes Video bleibt nie
            // verdeckt (Run 12.09.).
            overlayFallbackTask?.cancel()
            overlayFallbackTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.hasRenderedFrame else { return }
                    // Run 25.09.: bei stummem/ausgeschaltetem Video bleibt
                    // das Avatar-Overlay stehen (es kommt nie ein Frame).
                    guard !self.isVideoMuted else {
                        CallDebugLog.log("CallVC", "overlay fallback kept (video muted)")
                        return
                    }
                    self.overlay.isHidden = true
                    CallDebugLog.log("CallVC", "overlay fallback hidden (no frame within 10s)")
                }
            }
        }

        func hideOverlayIfRendering() {
            if hasRenderedFrame { overlay.isHidden = true }
        }

        /// talk-web-Proxy: didChangeVideoSize feuert, sobald der Stream
        /// seine erste Groesse liefert (erste Frames) - der
        /// nextcloud-WebRTC-Fork hat kein RTCVideoView/didRenderFrame
        /// (talk-ios nutzt exakt diesen Delegaten).
        @objc func videoView(_ videoView: any RTCVideoRenderer, didChangeVideoSize size: CGSize) {
            DispatchQueue.main.async {
                guard !self.hasRenderedFrame else { return }
                self.hasRenderedFrame = true
                self.overlayFallbackTask?.cancel()
                self.overlay.isHidden = true
            }
        }
    }

    private var tiles: [String: StreamTile] = [:]
    /// Namen der Call-Teilnehmer (aus demParticipants-Endpunkt, alle mit
    /// inCall != 0) - Grundlage fuer Audio-Platzhalter-Kacheln.
    /// Teilnehmer im Call OHNE die eigene Person (Session-Bezug fuer
    /// Kachel-Namen und Platzhalter-Zaehlung - die eigene Session in der
    /// Liste liess die Platzhalter kippen, Run-Feedback 11.09.).
    private var callParticipants: [LinkOcsApi.LinkCallParticipant] = []
    /// Session->Name aus dem nickChanged-Signaling (hat Vorrang vor dem
    /// Teilnehmer-Poll).
    private var sessionNames: [String: String] = [:]
    /// Aktuell platzierte Platzhalter-Kacheln (wird je Layout neu aufgebaut).
    private var placeholderTiles: [UIView] = []
    /// Run 25.09.: Platzhalter-Avatarbilder je Session (fuer das
    /// nachtraegliche Einsetzen des Server-Avatars).
    private var placeholderAvatarImages: [String: UIImageView] = [:]
    /// Manuell fokussierte Kachel (Tap auf eine kleine Kachel).
    private var manualFocusKey: String?
    /// Vom aktiven Sprecher fokussierte Kachel.
    private var speakerFocusKey: String?
    /// Zuletzt angezeigte Fokus-Kachel.
    private var lastFocusedKey: String?

    /// Layout-Modus: Raster (Standard) oder Fokus/Speaker.
    private enum CallLayoutMode {
        case raster, focus
    }
    private var layoutMode: CallLayoutMode = .raster
    /// Eigenansicht nur bei aktivem Video (Kamera an + Track vorhanden).
    private var shouldShowLocalView: Bool { isVideoOn && localTrack != nil }
    /// Container für das lokale Bild, damit es im Raster als Kachel
    /// eingereiht werden kann.
    private lazy var localContainer: UIView = {
        let c = UIView()
        c.backgroundColor = .black
        c.layer.cornerRadius = 10
        c.clipsToBounds = true
        return c
    }()
    private var localViewPanOrigin: CGPoint = .zero
    /// Run 13.11.: Läuft gerade ein Drag auf der Eigenansicht? Analog zu
    /// `miniPanOrigins` (Registry der aktiven Mini-Kachel-Drags) sorgt das
    /// Flag dafür, dass Layout-Pässe die Kachel während des Ziehens in
    /// Ruhe lassen (kein Frame-Override mehr mitten im Drag).
    private var localPanActive = false

    // Run 05.11.: Mini-Kacheln mit Ecken-Snap im Screenshare.
    private enum TileCorner { case topLeft, topRight, bottomLeft, bottomRight }
    /// Ecke der Kamera-Kachel des Teilenden (Mini-Kachel über dem Share).
    private var sharerMiniCorner: TileCorner = .bottomLeft
    /// Ecke der schwebenden Eigenansicht (Screenshare + Fokus).
    private var localCorner: TileCorner = .bottomLeft
    // Run 21.11.: miniPanKeys-Set entfernt - attachMiniGestures ist jetzt
    // idempotent (bestehenden Pan entfernen, neu anhaengen), damit ein
    // ersetzter/neuer Container den Drag nicht verliert.
    /// Gemerkter Frame-Origin pro Pan-Gesture (Key = Kachel-Key).
    private var miniPanOrigins: [String: CGPoint] = [:]
    /// Run 04.12. (Feedback Build 202612041237): Persistierte Ruheposition
    /// pro Mini-Kachel (Key = Kachel-Key). layoutScreenShareMinis läuft in
    /// JEDEM Layout-Durchlauf und hat den Frame früher aus
    /// `sharerMiniCorner` neu abgeleitet - ein vor dem Snap abgebrochener
    /// bzw. vom Layout-Pass überlaufener Drag wurde damit auf die Default-
    /// Ecke zurückgeworfen ("kann nicht verschieben"). Nun wendet das
    /// Layout die zuletzt gesetzte Position (geclampt) an.
    private var miniTileRestOrigins: [String: CGPoint] = [:]
    /// Run 04.12.: Persistierter Pinch-Scale pro Mini-Kachel
    /// (0.5 ... 1.25 des Default-Maßes aus miniTileSize).
    private var miniTileScales: [String: CGFloat] = [:]
    private static let miniTileScaleRange: ClosedRange<CGFloat> = 0.5...1.25
    /// Run 21.11. (Diagnose): Dedupe-Signatur des letzten Mini-Layout-
    /// Logs - layoutScreenShareMinis laeuft pro Layout-Durchlauf, ohne
    /// Dedupe wuerde jede identische Ausgabe das Log fluten.
    private var lastMiniLayoutSignature: String = ""
    /// Läuft gerade ein Screenshare (irgendeine Kachel vom Typ "screen")?
    private var isScreenshareActive: Bool {
        tiles.values.contains { $0.roomType == "screen" }
    }

    private var isMuted = false
    private var isVideoOn: Bool

    private var attachedSession: CallSession?
    private var isSpeakerOn = false
    private let silent: Bool
    /// Run 25.10.: geteiltes Link-ViewModel fuer den interaktiven Chatraum
    /// im geknickten Buch-Modus (nil = ohne Chatpanel).
    private let chatViewModel: LinkViewModel?

    init(account: LinkAccount, token: String, title: String, withVideo: Bool = true, silent: Bool = false, session: CallSession? = nil, chatViewModel: LinkViewModel? = nil) {
        self.account = account
        self.token = token
        self.title_ = title
        self.isVideoOn = withVideo
        self.silent = silent
        self.attachedSession = session
        self.chatViewModel = chatViewModel
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        // P68e: Der App-Vollscreen ist (ab jetzt) präsentiert - das
        // LinkView-Banner ("Zum Anruf wechseln") bleibt damit aus.
        LinkVoIPManager.shared.noteCallUIPresented()
        view.backgroundColor = .black
        setupVideoViews()
        setupControls()
        setupInfoLabel()

        if let attached = attachedSession {
            self.session = attached
            attached.reattach(callbacks: self)
            applyInitialControlStates()
        } else if let active = LinkVoIPManager.shared.activeSession,
                  active.token == token,
                  !active.hasEnded {
            // P68c: Läuft bereits eine Session zu DIESEM Raum (z. B. über
            // CallKit angenommen und nun "In Souvera öffnen"/Video bzw.
            // "Teilnehmen" getippt), wird sie ÜBERNOMMEN statt beendet.
            // Der alte Fallback killte den laufenden Call (endActiveCall)
            // und startete eine frische Session - Audio fiel aus, Video-
            // Zustand ging verloren, der Anruf kam nur "verspätet" an.
            self.session = active
            active.reattach(callbacks: self)
            applyInitialControlStates()
            CallDebugLog.log("CallVC", "took over active session token=\(token.prefix(8)) (no restart)")
        } else {
            // Nur EINE Call-Session gleichzeitig: eine noch laufende Session
            // sauber beenden, bevor eine neue startet (sonst entstehen
            // parallele eigene Sessions im Raum -> MCU-Chaos, kein Medien-
            // Fluss, "Gelöschter Benutzer"-Geister).
            LinkVoIPManager.shared.endActiveCall()
            CallDebugLog.log("CallVC", "no active session - starting fresh call token=\(token.prefix(8))")
            let session = CallSession(account: account, token: token, callbacks: self, withVideo: isVideoOn, silent: silent)
            self.session = session
            // Shared State registrieren: endActiveCall/leaveCall/Fullscreen-
            // Guard gelten damit auch für diese (bisher private) Session -
            // das verhindert "Gelöschter Benutzer"-Geister und den
            // Incoming-Fullscreen über dem eigenen Call.
            LinkVoIPManager.shared.noteSessionStarted(session, token: token, title: title_, withVideo: isVideoOn)
            applyMuteStateOnly()
            // Berechtigungs-Flow VOR dem Call-Start; die Dialoge erscheinen
            // nur beim allerersten Mal (Talk-Standard). Ohne Mikrofon kein
            // Call; ohne Kamera läuft der Video-Call audio-only weiter.
            Task {
                let audioOk = await CallPermissions.ensureAudio(allowPrompt: UIApplication.shared.applicationState == .active)
                if !audioOk {
                    CallDebugLog.log("CallVC", "microphone denied - aborting call")
                    await MainActor.run { self.showPermissionDeniedHint() }
                    return
                }
                if isVideoOn {
                    let cameraOk = await CallPermissions.ensureCamera()
                    CallDebugLog.log("CallVC", "camera permission granted=\(cameraOk)")
                    if !cameraOk {
                        await MainActor.run {
                            self.isVideoOn = false
                            self.videoButton?.setImage(UIImage(systemName: "video.slash.fill"), for: .normal)
                            self.infoLabel.text = NSLocalizedString("_link_camera_denied_", comment: "")
                        }
                    }
                }
                if session.hasEnded { return }
                // Erst jetzt Video einschalten (Kamera-Rechte liegen vor):
                // erzeugt den Track lazy bzw. bleibt bei Audio-only aus.
                session.setVideoEnabled(isVideoOn)
                session.start()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(externalEnd), name: .linkEndCall, object: nil)
        loadParticipants()
        // Display während des Calls wach halten (kein Sperrbildschirm, bis
        // aufgelegt wird) - Apple-Standard für Call-UIs.
        UIApplication.shared.isIdleTimerDisabled = true
        participantRefreshTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.loadParticipants()
        }
    }

    /// Initiale Button-Zustände für re-attached Sessions (Rückkehr aus dem
    /// Chat): der tatsächliche Session-Zustand gewinnt - ein im Call
    /// aktiviertes/deaktiviertes Video oder Mute wird NICHT zurückgesetzt.
    private func applyInitialControlStates() {
        if let session {
            isVideoOn = session.isVideoEnabled
            videoButton?.setImage(UIImage(systemName: isVideoOn ? "video.fill" : "video.slash.fill"), for: .normal)
            isMuted = session.isMutedLocally
            muteButton?.setImage(UIImage(systemName: isMuted ? "mic.slash.fill" : "mic.fill"), for: .normal)
        }
    }

    /// Nur der Mute-Zustand (frische Sessions: der Video-Zustand folgt nach
    /// dem Berechtigungs-Flow).
    private func applyMuteStateOnly() {
        videoButton?.setImage(UIImage(systemName: isVideoOn ? "video.fill" : "video.slash.fill"), for: .normal)
        // "Stiller Anruf" (silent) wirkt nur auf die Teilnehmer-Benachrichtigung.
        // Das Mikrofon ist beim Start immer aktiv - kein erzwungenes Mute.
    }

    private func showPermissionDeniedHint() {
        let alert = UIAlertController(
            title: NSLocalizedString("_link_mic_denied_", comment: ""),
            message: NSLocalizedString("_link_mic_denied_hint_", comment: ""),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("_ok_", comment: ""), style: .default) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        present(alert, animated: true)
    }

    // MARK: - Participants

    /// Hinweiszeile (z. B. Kamera verweigert) - KEINE Teilnehmernamen mehr:
    /// die stehen jetzt AN den Kacheln (Run-Feedback 11.09.).
    private let infoLabel = UILabel()

    private func setupInfoLabel() {
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        infoLabel.textColor = .white
        infoLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
        infoLabel.numberOfLines = 0
        infoLabel.textAlignment = .center
        chromeContentView.addSubview(infoLabel)
        NSLayoutConstraint.activate([
            infoLabel.topAnchor.constraint(equalTo: chromeContentView.safeAreaLayoutGuide.topAnchor, constant: 8),
            infoLabel.leadingAnchor.constraint(equalTo: chromeContentView.leadingAnchor, constant: 16),
            infoLabel.trailingAnchor.constraint(equalTo: chromeContentView.trailingAnchor, constant: -16)
        ])
    }

    private var participantRefreshTimer: Timer?

    // MARK: - Geknicktes Call-Erlebnis (Run 25.10.)
    /// Container fuer Video-Kacheln + Self-View (flach/Buch) bzw. nur
    /// Video (geknickt hoch: Self wandert in die Control-Haelfte).
    private let tilesContentView = UIView()
    /// Container fuer Info-Zeile + Control-Leiste (+ Self im geknickten
    /// Hochformat).
    private let chromeContentView = UIView()
    // Run 14.12. (Feedback Build 202612132023, Log evs2aabfmy): Bei >2
    // Teilnehmern waren die Raster-Kacheln zu groß. Das Raster erlaubt
    // jetzt max. 3 Spalten und beliebig viele Zeilen; uebersteigt der
    // Rasterblock die verfuegbare Hoehe, wird er SCROLLBAR. Die Kachel-
    // Container leben im Raster-Modus in einem UIScrollView (lazy, liegt
    // in tilesContentView); Fokus-/Screenshare-Pfade haengen die Container
    // wieder direkt in tilesContentView zurueck (detachRasterScroll).
    private var tilesScrollView: UIScrollView?
    private var tilesScrollContentView: UIView?
    /// Run 14.12. (Churn-Schutz): Signatur des letzten Raster-Layouts -
    /// identische Eingaben (Groesse, Safe-Areas, Kachelanzahl) fuehren zu
    /// KEINEM erneuten Durchlauf (Crash-Geschichte: Layout-/Log-Churn).
    private var lastRasterLayoutSignature: String?
    private var foldedArrangement: UIViewController?
    private var chatHostController: UIHostingController<LinkChatView>?
    private var isFoldedLayoutActive = false

    private func loadParticipants() {
        Task {
            let api = LinkOcsApi(account: account)
            // Run 13.12. (Feedback Build 202612051402, Log evoeaabflt):
            // Roh-Variante mit ok-Flag - der Call-Ende-Watchdog unten muss
            // zwischen "Transport-/Decode-Fehler" (ok=false -> KEINE
            // Watchdog-Bestätigung) und einer echten Antwort unterscheiden,
            // sonst würden zwei fehlgeschlagene Polls einen lebenden Call
            // beenden. Ohne inCall-Filter: der Watchdog sieht, dass die
            // eigene Session auf 0 gefallen ist.
            let result = await api.callParticipantsRaw(token: token)
            guard result.ok else {
                CallDebugLog.log("CallVC", "callParticipants: fetch failed - watchdog strike not evaluated")
                return
            }
            let participants = result.participants
                .filter { $0.inCall != 0 }
                .filter { $0.userId != account.username }
            // Run 05.10. (Diagnose): Namen je Session loggen - Quelle für
            // unerklärliche Kachel-Namen ("Gelöschter Benutzer") finden.
            CallDebugLog.log("CallVC", "callParticipants: \(participants.map { "\($0.sessionId.prefix(10))|\($0.displayName.prefix(20))" }.joined(separator: " "))")
            await MainActor.run {
                // ZUERST der Watchdog (unabhaengig davon, ob sich die
                // Kachel-Liste geaendert hat), dann die bestehende
                // Kachel-/Mic-Logik.
                evaluateCallEndWatchdog(rawParticipants: result.participants)
                if participants != callParticipants {
                    callParticipants = participants
                    // Run 04.12. (Feedback Build 202612041237): Mic-Mute-
                    // Indikator je Kachel aus den inCall-Bitflags der OCS-
                    // Antwort (Polling alle 10 s). Talk-Flags: Bit 1 = Audio
                    // verfuegbar - fehlt das Bit, ist das Mikrofon gemutet.
                    // Die Signaling mute/unmute-Paare tragen den Zustand
                    // sichtbar nicht (periodische Backend-Replays), deshalb
                    // war die Anzeige bisher nie zu sehen. Mapping wie bei
                    // den Kachel-Namen: OCS-SessionId == Signaling-SessionId
                    // (Präfix), Kachel-Key = sessionId|video.
                    for participant in participants {
                        let key = Self.key(session: participant.sessionId, roomType: "video")
                        guard let tile = tiles[key] else { continue }
                        let muted = (participant.inCall & 2) == 0
                        if tile.isAudioMuted != muted {
                            CallDebugLog.log("CallVC", "mic muted session=\(participant.sessionId.prefix(10)) -> \(muted)")
                            tile.isAudioMuted = muted
                        }
                    }
                    updateTileNameLabels()
                    layoutTiles()
                    // Run 25.09.: Server-Avatare nachziehen (Kacheln + Platzhalter).
                    refreshAvatars()
                }
            }
        }
    }

    // MARK: - Run 13.12.: Call-Ende-Watchdog ueber die Teilnehmer-Flags

    /// Aufeinanderfolgende Bestätigungen (2 Polls = ~20 s) gegen Flackern -
    /// bewusst NICHT ueber Minuten (das war der Bug).
    private var callEndWatchdogStrikes = 0
    /// Armierung: der Watchdog zaehlt erst, wenn die eigene Session
    /// mindestens einmal mit inCall != 0 in der Teilnehmerliste gesehen
    /// wurde. Sonst koennte die Join-Latenz (eigenes inCall noch nicht am
    /// Server gesetzt) einen frisch gestarteten Call killen.
    private var callEndWatchdogArmed = false

    /// Run 13.12. (Feedback Build 202612051402, Log evoeaabflt): Der
    /// Chat-Poll (getMessages) starb nach dem Call-Ende (13:30:56) - die
    /// call_ended_everyone-Systemnachricht lief NIE in die bestehende
    /// Behandlung im LinkViewModel und die App blieb im Call-UI mit toter
    /// Medienverbindung. Der Teilnehmer-Poll (alle 10 s) lief WEITER und
    /// zeigt das Ende zuverlaessig ueber die inCall-Bitflags: die Antwort
    /// 13:31:11 traegt `"inCall":0` (niemand mehr im Call). Diese zweite,
    /// unabhaengige Ende-Erkennung haengt direkt am Poll, der nachweislich
    /// weiterlaeuft - auch wenn der Chat-Poll tot ist.
    ///
    /// Dedupe mit dem call_ended-Systemnachricht-Pfad: `endActiveCall`
    /// ruft `CallSession.hangup()` auf, das ueber den `endedOnce`-Guard
    /// idempotent ist - wer zuerst kommt (Systemnachricht ODER Watchdog)
    /// beendet den Call, der zweite Aufruf ist ein No-op. `onEnded()`
    /// entlaesst das Call-UI wie beim regulären Hangup-Pfad
    /// (`closeCallUI` -> dismiss).
    private func evaluateCallEndWatchdog(rawParticipants: [LinkOcsApi.LinkCallParticipant]) {
        guard LinkVoIPManager.shared.hasActiveCall(for: token) else {
            callEndWatchdogStrikes = 0
            return
        }
        // Eigene Session erkennen: OCS-SessionId == Signaling-SessionId
        // (gleiches Mapping wie bei den Kacheln, Praefix-Fallback fuer
        // Servervarianten); Fallback ueber die eigene userId (deckt
        // Reconnects ab, bei denen die Signaling-Session-Id wechselt).
        let ownSessionId = session?.ownSessionId ?? ""
        let ownEntry = rawParticipants.first { participant in
            (!ownSessionId.isEmpty
                && (participant.sessionId == ownSessionId
                    || participant.sessionId.hasPrefix(ownSessionId)
                    || ownSessionId.hasPrefix(participant.sessionId)))
                || (!account.username.isEmpty && participant.userId == account.username)
        }
        if (ownEntry?.inCall ?? 0) != 0 {
            // Eigene Session (noch) aktiv im Call: armieren und Strikes
            // zuruecksetzen.
            callEndWatchdogArmed = true
            callEndWatchdogStrikes = 0
            return
        }
        guard callEndWatchdogArmed else {
            CallDebugLog.log("CallVC", "call-end watchdog: own session not seen inCall yet - not armed, no strike")
            return
        }
        callEndWatchdogStrikes += 1
        if callEndWatchdogStrikes >= 2 {
            callEndWatchdogStrikes = 0
            CallDebugLog.log("CallVC", "call-end watchdog: own session no longer in participants (inCall flags) - ending call")
            LinkVoIPManager.shared.endActiveCall()
        } else {
            CallDebugLog.log("CallVC", "call-end watchdog: own session no longer in participants (inCall flags) - strike \(callEndWatchdogStrikes)/2")
        }
    }

    /// Sessions, die bereits eine Kachel haben (video ODER screen).
    private var tiledSessions: Set<String> {
        Set(tiles.keys.compactMap { $0.components(separatedBy: "|").first })
    }

    /// Audio-Teilnehmer ohne eigene Kachel: statische Platzhalter, damit
    /// Raster/Fokus bei >2 Teilnehmern alle zeigt.
    private var audioOnlyParticipants: [LinkOcsApi.LinkCallParticipant] {
        // Run 14.12. (Fix "2x derselbe Teilnehmer beim Screenshare",
        // Crash-Log 202612131613): Prefix-toleranter Abgleich - die MCU
        // spiegelt/kuerzt Session-IDs (vgl. ownSessionId-Vergleich unten,
        // Zeile ~568). Der EXAKTE Vergleich liess einen Teilnehmer mit
        // eigener Kachel als "audio-only" durchrutschen: Platzhalter-Kachel
        // (Initialen+Name+Mic) UND Kamera-Kachel = 2 Kacheln derselben
        // Person. Gleiches Match-Regel-Werk wie beim Own-Session-Vergleich.
        let tiled = tiledSessions
        return callParticipants.filter { participant in
            !tiled.contains(where: { tileSession in
                tileSession == participant.sessionId
                    || tileSession.hasPrefix(participant.sessionId)
                    || participant.sessionId.hasPrefix(tileSession)
            })
        }
    }

    // MARK: - Run 25.09.: Server-Avatare (1:1 wie die Raumliste)

    private static var avatarCache: [String: UIImage] = [:]
    private var avatarTasks: Set<String> = []

    private func participantUserId(forSession session: String) -> String {
        callParticipants.first(where: { $0.sessionId == session })?.userId ?? ""
    }

    /// Laedt (einmalig) das Server-Avatar-Bild eines Users und ruft `apply`
    /// auf dem Main-Thread auf. Cache + In-Flight-Dedupe.
    private func ensureAvatar(forUserId userId: String, apply: @escaping (UIImage?) -> Void) {
        guard !userId.isEmpty else { apply(nil); return }
        if let cached = Self.avatarCache[userId] { apply(cached); return }
        guard !avatarTasks.contains(userId) else { return }
        avatarTasks.insert(userId)
        Task { @MainActor in
            let api = LinkOcsApi(account: account)
            let url = api.userAvatarURL(actorId: userId, size: 128)
            let image = await api.fetchImage(url: url).flatMap { UIImage(data: $0) }
            self.avatarTasks.remove(userId)
            if let image { Self.avatarCache[userId] = image }
            apply(image)
            if image == nil {
                CallDebugLog.log("CallVC", "avatar fetch failed user=\(userId.prefix(12))")
            }
        }
    }

    /// Avatare fuer alle Kacheln + Platzhalter nachziehen.
    private func refreshAvatars() {
        for (key, tile) in tiles {
            guard let session = key.components(separatedBy: "|").first else { continue }
            let userId = participantUserId(forSession: session)
            ensureAvatar(forUserId: userId) { [weak tile] image in
                guard let tile else { return }
                tile.setAvatarImage(image)
            }
        }
        for (session, imageView) in placeholderAvatarImages {
            let userId = participantUserId(forSession: session)
            ensureAvatar(forUserId: userId) { [weak imageView] image in
                guard let imageView, let image else { return }
                imageView.image = image
                imageView.isHidden = false
            }
        }
    }

    private func makePlaceholderTile(participant: LinkOcsApi.LinkCallParticipant) -> UIView {
        // Stil wie die Avatar-Kreise der Raum-UEbersicht: farbiger Kreis
        // mit Initialen, Name darunter (Run-Feedback 11.09.).
        let container = UIView()
        container.backgroundColor = UIColor(white: 0.15, alpha: 1)
        container.layer.cornerRadius = 10
        container.clipsToBounds = true

        let name = participant.displayName
        let initials = name.split(separator: " ").prefix(2)
            .compactMap { $0.first.map(String.init) }
            .joined()
        let avatar = UILabel()
        avatar.text = String(initials.prefix(2)).uppercased()
        avatar.textColor = .white
        avatar.font = .systemFont(ofSize: 18, weight: .semibold)
        avatar.textAlignment = .center
        // Run 25.09.: neutraler Kreis als Fallback; das ECHTE Server-Avatar
        // (wie die Raumliste) wird nachgeladen und darueber gelegt.
        avatar.backgroundColor = UIColor(white: 0.25, alpha: 1)
        avatar.layer.cornerRadius = 26
        avatar.clipsToBounds = true
        avatar.translatesAutoresizingMaskIntoConstraints = false
        let avatarImage = UIImageView()
        avatarImage.contentMode = .scaleAspectFill
        avatarImage.isHidden = true
        avatarImage.layer.cornerRadius = 26
        avatarImage.clipsToBounds = true
        avatarImage.translatesAutoresizingMaskIntoConstraints = false
        let label = UILabel()
        label.text = name
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        let mic = UIImageView(image: UIImage(systemName: "mic.fill"))
        mic.tintColor = .white
        mic.contentMode = .scaleAspectFit
        mic.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(avatar)
        container.addSubview(avatarImage)
        container.addSubview(label)
        container.addSubview(mic)
        placeholderAvatarImages[participant.sessionId] = avatarImage
        NSLayoutConstraint.activate([
            avatar.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            avatar.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -14),
            avatar.widthAnchor.constraint(equalToConstant: 52),
            avatar.heightAnchor.constraint(equalToConstant: 52),
            avatarImage.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            avatarImage.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            avatarImage.widthAnchor.constraint(equalToConstant: 52),
            avatarImage.heightAnchor.constraint(equalToConstant: 52),
            label.topAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 6),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            mic.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            mic.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            mic.widthAnchor.constraint(equalToConstant: 14),
            mic.heightAnchor.constraint(equalToConstant: 14)
        ])
        return container
    }

    /// Name-Label an EINER Kachel (tag 4711 = austauschbar).
    /// Run 04.10.: Namen gelöschter Nutzer/Geister nie anzeigen.
    static func isDeletedUserName(_ name: String) -> Bool {
        let deleted = ["Deleted user", "Gelöschter Benutzer", "Gelöschte Benutzerin",
                       "Deleted user (Guest)", "Gelöschter Benutzer (Gast)"]
        return deleted.contains(name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func attachNameLabel(to container: UIView, name: String) {
        // Run 25.09.: Leer (Poll kennt die Session noch nicht) -> das
        // bestehende Label BEHALTEN statt es zu entfernen.
        // Run 04.10.: Gelöschter-Benutzer-Namen nie anzeigen (Geister).
        guard !name.isEmpty, !Self.isDeletedUserName(name) else { return }
        container.viewWithTag(4711)?.removeFromSuperview()
        let label = UILabel()
        label.tag = 4711
        label.text = name
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .caption1)
        label.shadowColor = .black
        label.shadowOffset = CGSize(width: 0, height: 1)
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        // Run 21.11.: Label ist reine Anzeige - kein Touch-Schlucken
        // (wuerde sonst den Mini-Kachel-Pan am Container blockieren).
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6)
        ])
    }

    /// Namen aller Video-Kacheln auffrischen (session -> Name; nickChanged
    /// hat Vorrang vor dem Teilnehmer-Poll).
    private func updateTileNameLabels() {
        var names = Dictionary(uniqueKeysWithValues: callParticipants.map { ($0.sessionId, $0.displayName) })
        for (session, nick) in sessionNames {
            names[session] = nick
        }
        for (key, tile) in tiles {
            guard let session = key.components(separatedBy: "|").first else { continue }
            attachNameLabel(to: tile.container, name: names[session] ?? "")
        }
    }

    /// Platzhalter-Kacheln aus dem View nehmen (vor jedem Layout).
    private func clearPlaceholderTiles() {
        placeholderTiles.forEach { $0.removeFromSuperview() }
        placeholderTiles.removeAll()
        placeholderAvatarImages.removeAll()
    }

    private func setupVideoViews() {
        // Run 26.10. (Fix "Abort beim Call-Start"): Die Container muessen
        // VOR setupControls() in der View-Hierarchie liegen - der Control-
        // Stack wird an view.safeAreaLayoutGuide verankert. Ohne gemeinsamen
        // Vorfahren wirft NSLayoutConstraint.activate eine Exception (Abort).
        // Flacher Modus: frames in viewDidLayoutSubviews. Geknickter Modus:
        // der Arrangement-Controller re-parented beide Container (addSubview
        // entfernt sie implizit aus der View).
        view.addSubview(tilesContentView)
        view.addSubview(chromeContentView)
        localView.videoContentMode = .scaleAspectFill
        localView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        localView.frame = localContainer.bounds
        localContainer.addSubview(localView)
        tilesContentView.addSubview(localContainer)

        // Kamera-Wechsel als kleiner Overlay-Button IN der Eigenansicht
        // (unten rechts) - die untere Leiste bleibt für Mute/Video/Speaker/
        // Auflegen frei.
        let camButton = UIButton(type: .system)
        camButton.setImage(UIImage(systemName: "camera.rotate"), for: .normal)
        camButton.tintColor = .white
        camButton.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        camButton.layer.cornerRadius = 18
        camButton.translatesAutoresizingMaskIntoConstraints = false
        camButton.addTarget(self, action: #selector(switchCamera), for: .touchUpInside)
        camButton.isHidden = true
        switchCameraButton = camButton
        localContainer.addSubview(camButton)
        NSLayoutConstraint.activate([
            camButton.trailingAnchor.constraint(equalTo: localContainer.trailingAnchor, constant: -4),
            camButton.bottomAnchor.constraint(equalTo: localContainer.bottomAnchor, constant: -4),
            camButton.widthAnchor.constraint(equalToConstant: 36),
            camButton.heightAnchor.constraint(equalToConstant: 36)
        ])

        let pan = UIPanGestureRecognizer(target: self, action: #selector(localViewPanned(_:)))
        localContainer.addGestureRecognizer(pan)
        localContainer.isUserInteractionEnabled = true
    }

    @objc private func localViewPanned(_ gesture: UIPanGestureRecognizer) {
        // Run 14.12.: Die Eigenansicht ist jetzt in ALLEN Layouts ein
        // Floating-Overlay (Raster: kein Scroll-Inhalt mehr) - ziehen ist
        // daher ueberall erlaubt AUSSER im geknickten Hochformat, dort
        // positioniert sie handleFoldedPoseLayout in der Control-Haelfte.
        guard !isFoldedPortrait else { return }
        switch gesture.state {
        case .began:
            // Run 13.11.: Flag setzen, damit layoutTiles/layoutScreenShareMinis
            // den Frame während des Ziehens nicht mehr überschreiben.
            localPanActive = true
            localViewPanOrigin = localContainer.frame.origin
        case .changed:
            let t = gesture.translation(in: view)
            var f = localContainer.frame
            f.origin = CGPoint(x: localViewPanOrigin.x + t.x, y: localViewPanOrigin.y + t.y)
            localContainer.frame = f
        case .ended, .cancelled:
            localPanActive = false
            snapLocalViewToCorner()
        default:
            break
        }
    }

    /// Schnappt die Eigenansicht in die nächstgelegene Ecke (Run 05.11.:
    /// über cornerFrame mit tileLayoutBounds/Safe-Areas statt harter
    /// view.bounds - funktioniert dadurch auch gefaltet und im Screenshare).
    private func snapLocalViewToCorner() {
        let size = localContainer.frame.size
        let bounds = tileLayoutBounds
        let safeTop = tileLayoutSafeTop
        let safeBottom = tileLayoutSafeBottom
        localCorner = nearestCorner(
            for: localContainer.frame.origin,
            size: size,
            bounds: bounds,
            safeTop: safeTop,
            safeBottom: safeBottom,
            bottomReserve: 120
        )
        let target = cornerFrame(
            corner: localCorner,
            size: size,
            bounds: bounds,
            safeTop: safeTop,
            safeBottom: safeBottom,
            bottomReserve: 120
        )
        UIView.animate(withDuration: 0.2) {
            self.localContainer.frame = target
        }
    }

    /// Run 13.12. (Crash-Fix, Build 202612131300): Pending-Merker der
    /// verzoegerten Fold-Zustands-Anwendung. `true` heisst: im naechsten
    /// Main-Runloop laeuft `applyFoldedStateIfNeeded()` - der gleiche
    /// Merker dient als Dedup (maximal EINE geplante Ausfuehrung, mehrere
    /// Layout-Paesse in Folge addieren sich nicht).
    private var pendingFoldState = false

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Run 13.12. (Crash-Fix, Build 202612131300, Crash-Report SIGABRT
        // Thread 0): Der Crash-Stack lief
        //   viewDidLayoutSubviews -> applyFoldedStateIfNeeded -> apply(pose:)
        //   -> layoutForCurrentPose -> place()
        // - also Re-Parenting, translates-Umschaltung und layoutIfNeeded
        // MITTEN im aktiven Layout-Durchlauf. Das ist eine bekannte UIKit-
        // Abort-Bedingung (Layout-Engine-Mutation innerhalb eines Layout-
        // Passes) und traf besonders beim wiederholten Drehen (jeder Pass
        // triggerte). Die Anwendung des Fold-Zustands laeuft daher NUR
        // NOCH AUF DEN NAECHSTEN MAIN-RUNLOOP verschoben: dort ist kein
        // Layout-Pass aktiv und die Mutationen sind frei.
        // Stale Bounds sind ausgeschlossen: applyFoldedStateIfNeeded,
        // detectFoldedPose, apply(pose:) und layoutForCurrentPose lesen
        // Bounds, Falz-Region und Orientierung ALLE ERST IM DISPATCH-
        // ZEITPUNKT erneut - es wird kein Zwischenwert aus dem Layout-Pass
        // durchgereicht.
        // Run 14.12. (Crash-Fix, Build 202612131613): waehrend eine
        // Posen-Anwendung laeuft (isApplyingFoldState), wird NICHT erneut
        // geplant - der Attach der Chat-View im Posen-Layout kann einen
        // synchronen Layout-Durchlauf ausloesen, der hier wieder ankommen
        // wuerde (doppelte apply/place-Kette im Crash-Report, SIGABRT im
        // aktiven Layout-Pass). Der laufende Durchlauf bewertet den
        // Zustand ohnehin selbst; danach greift das normale Scheduling.
        if !pendingFoldState, !isApplyingFoldState {
            pendingFoldState = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingFoldState = false
                self.applyFoldedStateIfNeeded()
            }
        }
        // Run 14.12.: Flat-Frame-Sync nur, wenn die Container wirklich in
        // der Call-View leben (isFoldedTileSpace) - im Falz gehoert die
        // Frame-Verwaltung dem Arrangement-Controller.
        if !isFoldedTileSpace {
            // Run 04.12. (Log etjqaabe7n): Flat-Modus - Rotation im flachen
            // Call. Die Constraint-Pins aus pinFlatCallContainers() sind
            // die verbindliche Verankerung; der manuelle Frame-Sync dient
            // als Sicherheitsnetz fuer den Zustand VOR dem ersten Teardown
            // (translatesAutoresizingMaskIntoConstraints = true).
            // Run 05.12. (Feedback Build 202612041956): Der Frame-Sync
            // laeuft NUR, wenn die Container nicht gepinnt sind - mit
            // aktiven Pins (translatesAutoresizingMaskIntoConstraints
            // == false) wuerde das manuelle Frame-Setzen gegen Auto Layout
            // kaempfen. Ohne Pins (Constraint-System noch nicht aktiv)
            // synchronisiert der Frame die Container mit view.bounds.
            let pinsActive = tilesContentView.superview === view
                && !tilesContentView.translatesAutoresizingMaskIntoConstraints
            if !pinsActive {
                tilesContentView.frame = view.bounds
                chromeContentView.frame = view.bounds
            }
        }
        // Run 13.12. (Churn-Fix, Log evnuaabflo): layoutTiles nur bei
        // ECHTER Aenderung der Layout-Eingaben. Vorher lief es in JEDEM
        // Layout-Durchlauf: setFrame der Kacheln markierte dirty, der
        // naechste Durchlauf lief erneut - eine sich selbst fuetternde
        // Kette (viewDidLayoutSubviews -> layoutTiles -> setFrames ->
        // layoutSubviews), zudem fuetterte der Sprecher-Poll (1 s) und
        // das Signaling staendig neue Pases. Explizite Aenderungen (Kachel
        // dazu/weg, Layout-Toggle, Teilnehmer-Poll, Video-Toggle) rufen
        // layoutTiles direkt auf - der Guard spart nur die redundanten
        // Wiederholungspases.
        let layoutSignature = "\(view.bounds.size)|\(isFoldedLayoutActive)|\(isFoldedPortrait)|\(layoutMode == .raster)|\(tiles.count)|\(shouldShowLocalView)"
        if layoutSignature != lastLayoutTilesSignature {
            lastLayoutTilesSignature = layoutSignature
            layoutTiles()
        }
    }

    /// Run 13.12. (Churn-Fix): Signatur der zuletzt via viewDidLayoutSubviews
    /// angelegten Kacheln - nil = noch nie gelaufen (erster Durchlauf).
    private var lastLayoutTilesSignature: String?

    // MARK: - Geknicktes Call-Erlebnis (eigene Falz-Verwaltung)

    /// Run 14.12. (Feedback Build 202612132023, Log evs2aabfmy): Falt-
    /// Erkennung ueber die HIERARCHIE statt nur ueber das Flag. Der harte
    /// Log-Beweis: `fold-frames pose=book` zeigte korrekte Geometrie
    /// (tiles=455.5 pt breit, Chat rechts), ABER die Kacheln lagen ueber
    /// die volle View-Breite verteilt - es gab Layout-Paes, in denen
    /// tilesContentView bereits im Falz-Controller lag (composite),
    /// isFoldedLayoutActive aber noch false war (Posen-Streak: eine neue
    /// Pose wird erst nach 2x Erkennung angewendet, s. applyFoldedState-
    /// IfNeeded). In diesen Fenstern lieferte tileLayoutBounds view.bounds
    /// (volle Breite) und layoutRaster verteilte die Kacheln ueber die
    /// Chat-Zone. Quelle ist jetzt EINE zentrale Eigenschaft: solange
    /// tilesContentView nicht mehr direkt in der Call-View haengt, ist
    /// der Kachel-Raum zwingend tilesContentView.bounds (Composite-Flaeche).
    private var isFoldedTileSpace: Bool {
        isFoldedLayoutActive || tilesContentView.superview !== view
    }

    /// Im geknickten Zustand leben die Kacheln im oberen Arrangement-Slot -
    /// die Layout-Mathematik rechnet mit dessen Bounds (nicht view.bounds).
    private var tileLayoutBounds: CGRect {
        isFoldedTileSpace ? tilesContentView.bounds : view.bounds
    }
    /// Run 27.10.: Im gefalteten Zustand aus der FENSTERLAGE des Containers
    /// abgeleitete Insets statt der (ggf. veralteten/vollflaechigen)
    /// Container-Safe-Areas - im Buch-Modus liegt z. B. keine Statusleiste
    /// ueber dem Video, obwohl die Container-Insets noch Portrait-Hoehe
    /// melden. EffektiverInset = Fenster-Inset, das UEBER dem Container
    /// (bzw. unter ihm) tatsaechlich liegt.
    private var tileLayoutSafeTop: CGFloat {
        if !isFoldedTileSpace { return view.safeAreaInsets.top }
        guard let window = view.window else { return 0 }
        let frameInWindow = tilesContentView.convert(tilesContentView.bounds, to: window)
        return max(0, window.safeAreaInsets.top - frameInWindow.minY)
    }
    private var tileLayoutSafeBottom: CGFloat {
        if !isFoldedTileSpace { return view.safeAreaInsets.bottom }
        guard let window = view.window else { return 0 }
        let frameInWindow = tilesContentView.convert(tilesContentView.bounds, to: window)
        return max(0, window.safeAreaInsets.bottom - (window.bounds.height - frameInWindow.maxY))
    }
    /// Geknickt hoch: die Eigenansicht lebt in der Control-Haelfte.
    private var isFoldedPortrait: Bool {
        guard isFoldedLayoutActive, #available(iOS 27.1, *) else { return false }
        return (foldedArrangement as? CallFoldedArranging)?.currentPose == FoldedCallPose.portraitFolded
    }

    /// Posen-Erkennung: aktive Falz (Division-Region) + Interface-Orientierung.
    private func detectFoldedPose() -> FoldedCallPose? {
        guard #available(iOS 27.1, *) else { return nil }
        // Run 27.10. (Fix "schwarzer Screen beim Drehen/Knicken"): Nur
        // AKTIVE Division-Regionen zaehlen - die Query kann inaktive/stale
        // Regionen liefern (vgl. SouveraFoldSupport). Ohne Filter blieb
        // das Falz-Arrangement beim Rotieren/Entfalten aktiv und verdeckte
        // den flachen Screen.
        guard let band = view.reservedRegions(kind: .division).first(where: { $0.isActive }) else {
            if lastFoldDiagnostic != "flat" {
                lastFoldDiagnostic = "flat"
                CallDebugLog.log("Fold", "flat (keine aktive Division-Region)")
            }
            return nil
        }
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
        let pose: FoldedCallPose = orientation.isPortrait ? .portraitFolded : .bookFolded
        if lastFoldDiagnostic != "\(pose)" {
            lastFoldDiagnostic = "\(pose)"
            CallDebugLog.log("Fold", "Pose erkannt: \(pose) band=\(band.frame)")
        }
        return pose
    }

    /// Run 27.10.: Dedupe-Marker fuer die Fold-Diagnose (Log nur bei Wechsel).
    private var lastFoldDiagnostic = ""

    /// Run 13.12. (Churn-Fix): Aufeinanderfolgende Durchlaeufe ohne aktive
    /// Falz-Region - der Teardown erfolgt erst ab 2 (s. Teardown-Kommentar
    /// in applyFoldedStateIfNeeded).
    private var flatDetectionStreak = 0

    /// Run 05.12.: tilesContentView-Bounds des letzten Posen-Layouts -
    /// Aenderung bedeutet "neue Geometrie nach Rotation", dann muessen
    /// die Landscape-Frames SOFORT gesetzt werden (nicht erst im
    /// Sicherheitsnetz fuer .zero-Frames).
    private var lastPoseTilesBounds: CGRect = .zero

    /// Schaltet zwischen flacher Darstellung (wie heute) und der geknickten
    /// Anordnung um. Run 27.10.: CallFoldedArrangementController verwaltet
    /// die Posen selbst mit expliziten Frames (dokumentierte Abweichung,
    /// Begruendung im Controller-Kopf).
    /// Run 14.12. (Crash-Fix, Build 202612131613): Re-Entrancy-Sperre. Der
    /// Attach/Re-Parent einer View im Posen-Layout (v. a. die SwiftUI-Chat-
    /// View) kann einen synchronen Layout-Durchlauf ausloesen, der ueber
    /// viewDidLayoutSubviews wieder hier her fuehrt - im Crash-Report lief
    /// die komplette apply/place-Kette verschachtelt IN SICH (SIGABRT in
    /// place() im aktiven Layout-Pass). Eine verschachtelte Anwendung ist
    /// damit ausgeschlossen.
    private var isApplyingFoldState = false
    /// Run 14.12.: Posen-Kandidat + Bestaetigungs-Streak. Eine NEUE Pose
    /// wird erst angewendet, wenn sie 2x hintereinander erkannt wurde -
    /// die Rotation flapperte zwischen Posen (flat/portraitFolded/
    /// bookFolded in Folgepaessen) und jede Aenderung lief ueber
    /// apply/layoutForCurrentPose/place mit Re-Parenting. Dieselbe Pose wie
    /// die aktuell angewendete laeuft sofort durch (die Geometrie-Merker im
    /// Controller entscheiden ueber den No-op).
    private var poseCandidate: FoldedCallPose?
    private var poseCandidateStreak = 0
    /// Run 14.12.: Bestaetigungs-Durchlauf fuer den Posen-Streak planen
    /// (dedupliziert) - ohne ihn wuerde nach der ersten Erkennung kein
    /// weiterer Layout-Pass garantiert folgen (z. B. ruhiges Ankicken ohne
    /// Geometrie-Aenderung) und die Pose wuerde nie angewendet.
    private var pendingPoseConfirmation = false
    private func schedulePoseConfirmation() {
        // Bewusst OHNE isApplyingFoldState-Guard: diese Methode wird IM
        // gelockten applyFoldedStateIfNeeded gerufen; der async-Block laeuft
        // erst im naechsten Runloop, wenn die Sperre wieder offen ist.
        guard !pendingPoseConfirmation else { return }
        pendingPoseConfirmation = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingPoseConfirmation = false
            self.applyFoldedStateIfNeeded()
        }
    }

    private func applyFoldedStateIfNeeded() {
        guard !isApplyingFoldState else { return }
        isApplyingFoldState = true
        defer { isApplyingFoldState = false }
        let pose = detectFoldedPose()
        guard pose != nil || isFoldedLayoutActive else { return }

        // Run 14.12. (Crash-Fix): Posen-WECHSEL erst nach 2x gleicher
        // Erkennung anwenden (Flicker-Daempfung, s. poseCandidate). Die
        // Bestaetigung kommt ueber schedulePoseConfirmation (naechster
        // Main-Runloop) oder den naechsten Layout-Pass.
        if #available(iOS 27.1, *) {
            let appliedPose = (foldedArrangement as? CallFoldedArranging)?.currentPose
            if let pose, pose != appliedPose {
                if poseCandidate != pose {
                    poseCandidate = pose
                    poseCandidateStreak = 1
                    schedulePoseConfirmation()
                    return
                }
                poseCandidateStreak += 1
                if poseCandidateStreak < 2 {
                    schedulePoseConfirmation()
                    return
                }
            } else {
                poseCandidate = nil
                poseCandidateStreak = 0
            }
        } else {
            poseCandidate = nil
            poseCandidateStreak = 0
        }


        if let pose, foldedArrangement == nil, #available(iOS 27.1, *) {
            guard let chatViewModel else { return }
            let chatView = LinkChatView(viewModel: chatViewModel, token: token, title: title_)
            let chatHost = UIHostingController(rootView: chatView)
            // Run 13.12. (Rebuild-Hygiene): Der Chat-Host ist ein echtes
            // Child-VC des Call-VCs (addChild/didMove) und wird beim
            // Teardown auch wieder entfernt. Bisher wurde bei JEDEM Rebuild
            // ein neuer UIHostingController erzeugt und der alte nie
            // abgemeldet - bei Posen-Flackern ("Arrangement erzeugt/abgebaut"
            // wiederholt im Log) stapelten sich die SwiftUI-Hosts (Leak +
            // zusaetzliche Layout-Quellen).
            addChild(chatHost)
            chatHostController = chatHost
            // Run 14.12. (Crash-Fix, Build 202612131613): Die SwiftUI-Hosting-
            // View wird NUR EINMAL in einen plain UIKit-Wrapper gehaengt und
            // danach NIE wieder umgehaengt. Das Posen-Layout bewegt
            // ausschliesslich den Wrapper. Vorher wurde die Hosting-View bei
            // jedem Posen-Wechsel re-parented - ihr Attach loeste einen
            // synchronen SwiftUI-Layout-Durchlauf aus, der ueber
            // viewDidLayoutSubviews in die Posen-Verwaltung re-entrierte
            // (doppelte place()-Kette im Crash-Report) und im aktiven
            // Layout-Pass abortete (SIGABRT).
            let chatWrapper = UIView()
            chatHost.view.translatesAutoresizingMaskIntoConstraints = false
            chatWrapper.addSubview(chatHost.view)
            NSLayoutConstraint.activate([
                chatHost.view.topAnchor.constraint(equalTo: chatWrapper.topAnchor),
                chatHost.view.bottomAnchor.constraint(equalTo: chatWrapper.bottomAnchor),
                chatHost.view.leadingAnchor.constraint(equalTo: chatWrapper.leadingAnchor),
                chatHost.view.trailingAnchor.constraint(equalTo: chatWrapper.trailingAnchor)
            ])
            let arrangement = CallFoldedArrangementController(
                tilesContentView: tilesContentView,
                chromeContentView: chromeContentView,
                chatContentView: chatWrapper,
                onSelfViewToChrome: { [weak self] in
                    // Self-View-Kachel in die Control-Haelfte (Nutzer-Entscheidung).
                    // Run 04.12. (Feedback Build 202611251237): Reparenting
                    // OHNE Animationsblock - removeFromSuperview/addSubview
                    // innerhalb der Rotationsanimation liess die Kachel
                    // "wegklappen". performWithoutAnimation + sofortiges
                    // layoutIfNeeded haelt das Umhängen atomar und flimmerfrei.
                    guard let self else { return }
                    UIView.performWithoutAnimation {
                        self.localContainer.removeFromSuperview()
                        self.chromeContentView.addSubview(self.localContainer)
                        self.chromeContentView.layoutIfNeeded()
                    }
                },
                onSelfViewToTiles: { [weak self] in
                    // Rueckweg (Buch-Modus): Eigenansicht zurueck zur Video-Seite.
                    // Run 04.12.: dito ohne Animationsblock.
                    guard let self else { return }
                    UIView.performWithoutAnimation {
                        self.localContainer.removeFromSuperview()
                        self.tilesContentView.addSubview(self.localContainer)
                        self.layoutTiles()
                        self.tilesContentView.layoutIfNeeded()
                    }
                }
            )
            foldedArrangement = arrangement
            // Run 04.12.: Beim (Re-)Aufbau des Arrangements die Flat-Pins
            // deaktivieren - der Pose-Layout-Code des Controllers setzt
            // Frames; aktive Kanten-Constraints wuerden dazwischenfunken
            // (schneller Wechsel flat->folded->flat bliebe sonst ohne
            // konsistenten Zustand).
            NSLayoutConstraint.deactivate(flatContainerPins)
            // Run 27.10.: Nach jedem Posen-Layout mit ENDGUELTIGEN Bounds
            // nachziehen (Eigenansicht + Kacheln).
            arrangement.onPoseLayout = { [weak self] in
                self?.handleFoldedPoseLayout()
            }
            CallDebugLog.log("Fold", "Arrangement erzeugt")
            addChild(arrangement)
            view.addSubview(arrangement.view)
            // Run 27.10.: Die Root-View des Controllers uebernimmt die Flaeche
            // des Call-VCs (Frame-basiert, kein Autoresizing-Konflikt).
            arrangement.view.frame = view.bounds
            arrangement.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            arrangement.didMove(toParent: self)
            chatHost.didMove(toParent: self)
            isFoldedLayoutActive = true
        }

        if let pose, #available(iOS 27.1, *), let arrangement = foldedArrangement as? CallFoldedArranging {
            arrangement.apply(pose: pose)
            // Run 27.10.: Die Eigenansicht wird IM Pose-Layout-Callback
            // positioniert (onPoseLayout) - dort sind die Container-Frames
            // bereits endgueltig. Der fruehere async-Block las mit null/
            // stale Bounds -> Self-View geklemmt an (0,0).
            return
        }

        // Zurueck zu flach: Container zurueck in die eigene View.
        // Run 13.12. (Churn-Fix): ENTRELLT - der Teardown erst nach zwei
        // hintereinander "flach"-erkannten Durchlaeufen. Der Query
        // reservedRegions(kind: .division) flackerte im Churn-Szenario
        // zwischen aktiv/inaktiv; jeder Flip loeste "Arrangement erzeugt/
        // abgebaut" inkl. Re-Parenting und Constraint-Deaktivierung aus -
        // der teuerste Teil des Loops. Ein einzelner verlorener Query-Wert
        // kostet jetzt max. einen Durchlauf Verzoegerung statt eines
        // kompletten Rebuilds.
        if pose == nil {
            flatDetectionStreak += 1
        } else {
            flatDetectionStreak = 0
        }
        if pose == nil, flatDetectionStreak >= 2, let arrangement = foldedArrangement {
            CallDebugLog.log("Fold", "Arrangement abgebaut")
            // Run 13.12. (Rebuild-Hygiene): Callback vor dem Abbau abklemmen
            // - onPoseLayout darf nach willMove/removeFromParent keinen
            // veralteten Durchlauf mehr anstossen.
            if #available(iOS 27.1, *) {
                (arrangement as? CallFoldedArrangementController)?.onPoseLayout = {}
            }
            arrangement.willMove(toParent: nil)
            arrangement.view.removeFromSuperview()
            arrangement.removeFromParent()
            foldedArrangement = nil
            // Run 13.12. (Rebuild-Hygiene): Chat-Host als Child-VC sauber
            // entfernen (s. Kommentar beim Aufbau).
            if let chatHost = chatHostController {
                chatHost.willMove(toParent: nil)
                chatHost.removeFromParent()
                chatHostController = nil
            }
            isFoldedLayoutActive = false
            // Run 04.12. (Feedback Build 202612041237, Log etjqaabe7n):
            // "Beim Drehen hoch/quer ist das Display schwarz" - im Flat-Fall
            // wurden die Container nur wieder ADDIERT, aber nicht mehr
            // VERBINDLICH an die View gepinnt: sie hingen mit dem alten
            // (Halb-Arrangement-)Frame bzw. .zero weiter und der gesamte
            // Kachelbereich (inkl. Eigenansicht) blieb schwarz. Fix: beide
            // Container per NSLayoutConstraint auf ALLE Kanten der view
            // pinnen - Constraints ueberleben jede weitere Rotation, ohne
            // dass ein Frame-Code nachziehen muss.
            pinFlatCallContainers()
            // Run 14.12.: Button-Bar zurueck auf den flachen Abstand
            // (12 pt ueber dem unteren Rand).
            applyControlBarSpacing(folded: false)
            // Self-View zurueck in die Video-Seite.
            if localContainer.superview !== tilesContentView {
                localContainer.removeFromSuperview()
                tilesContentView.addSubview(localContainer)
            }
            layoutTiles()
            // Run 04.12.: Nach dem Teardown die Avatar-Overlays der Kacheln
            // ohne laufendes Video erneut zeigen (gleiche Bug-Klasse wie
            // viewDidAppear - sonst bleibt die Eigenansicht-/Remote-Kachel
            // auch nach der Frame-Reparatur schwarz).
            for (_, tile) in tiles where tile.isVideoMuted {
                tile.showOverlay()
            }
        }
    }

    /// Aktive Kanten-Pins der Container im Flat-Modus (Commit 04.12.).
    /// Wird beim erneuten Aufbau des Arrangements deaktiviert, damit die
    /// Pose-Frames des Controllers nicht mit den Constraints kaempfen.
    private var flatContainerPins: [NSLayoutConstraint] = []

    /// Run 04.12. (Log etjqaabe7n): Pinned beide Container nach dem Flat-
    /// Teardown mit NSLayoutConstraint-Pins auf alle vier Kanten der
    /// Call-View. Apple-Referenz: NSLayoutConstraint / "Auto Layout Guide"
    /// - Constraints an die Superview sind das System-API, um Ansichten
    /// rotationsfest an den Rand zu heften (Autoresizing allein haette
    /// hier den stale Frame aus der Falz-Haelfte als Basis genutzt).
    private func pinFlatCallContainers() {
        if tilesContentView.superview !== view { view.addSubview(tilesContentView) }
        if chromeContentView.superview !== view { view.addSubview(chromeContentView) }
        tilesContentView.translatesAutoresizingMaskIntoConstraints = false
        chromeContentView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.deactivate(flatContainerPins)
        flatContainerPins = [
            tilesContentView.topAnchor.constraint(equalTo: view.topAnchor),
            tilesContentView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            tilesContentView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tilesContentView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chromeContentView.topAnchor.constraint(equalTo: view.topAnchor),
            chromeContentView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            chromeContentView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chromeContentView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ]
        NSLayoutConstraint.activate(flatContainerPins)
        view.layoutIfNeeded()
        CallDebugLog.log("Fold", "teardown containers frame=tiles:\(tilesContentView.frame) "
                               + "chrome:\(chromeContentView.frame) view=\(view.bounds)")
    }

    /// Fullscreen-Call rotiert mit der Display-Orientierung (Hochkant/
    /// Landscape), unabhängig von der SwiftUI-Host-Umgebung.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        [.portrait, .landscapeLeft, .landscapeRight]
    }

    override var shouldAutorotate: Bool { true }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        clearPlaceholderTiles()
        // P68e: Vollscreen verlassen (Call beendet/verlassen) - Banner
        // wieder erlauben, Presenter kann erneut präsentieren.
        LinkVoIPManager.shared.noteCallUIDismissed()
    }

    /// Run 04.10. (Fix: schwarzer Screen statt Avatar nach App-Wechsel):
    /// Beim Re-Attach für alle Remote-Kacheln ohne laufendes Video das
    /// Avatar-Overlay erneut zeigen (der 10-s-Fallback hatte es evtl.
    /// ausgeblendet, während die App im Hintergrund war).
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        for (_, tile) in tiles where tile.isVideoMuted {
            tile.showOverlay()
        }
    }

    /// Layout-Dispatcher: Raster (Standard) oder Fokus/Speaker.
    /// Run 27.10.: Wird vom Falz-Controller nach JEDEM Posen-Layout
    /// aufgerufen - die Container-Frames sind final, alle Bounds frisch.
    private func handleFoldedPoseLayout() {
        guard isFoldedLayoutActive else { return }
        // Run 14.12.: Button-Bar knapp in der Control-Flaeche (8 pt).
        applyControlBarSpacing(folded: true)
        let posePortrait = isFoldedPortrait
        // Run 05.12./13.12.: boundsChanged/poseChanged steuern die
        // Reparatur und die Overlay-Auffrischung - beides nur bei echter
        // Geometrie-/Posen-Aenderung, nicht in jedem Durchlauf.
        let boundsChanged = tilesContentView.bounds != lastPoseTilesBounds
        let poseChanged = posePortrait != lastPoseWasPortrait
        if posePortrait {
            // Run 27.10. (Fix "Eigenansicht viel zu klein"): Statt einer
            // festen 180x135-Kachel wird der Bereich oberhalb der Controls
            // moeglichst weitgehend ausgenutzt (4:3, eingepasst, zentriert).
            let bounds = chromeContentView.bounds
            let inset: CGFloat = 16
            let controlsReserve: CGFloat = 120
            let maxW = max(120, bounds.width - inset * 2)
            let maxH = max(90, bounds.height - controlsReserve - inset * 2)
            let aspect: CGFloat = 4.0 / 3.0
            var tileWidth = maxW
            var tileHeight = tileWidth / aspect
            if tileHeight > maxH {
                tileHeight = maxH
                tileWidth = tileHeight * aspect
            }
            localContainer.frame = CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight)
            localContainer.center = CGPoint(x: bounds.midX,
                                            y: max(0, (bounds.height - controlsReserve) / 2))
        } else {
            // Run 04.12. (Feedback Build 202611251237): LANDSCAPE-Pose -
            // die Eigenansicht lebt hier in tilesContentView; layoutTiles()
            // platziert sie (Raster: place(localContainer), Fokus:
            // layoutLocalFloating). Sicherheitsnetz fuer den Fall, dass ein
            // frisch umgehängter Container noch nie einen Frame bekam
            // (stale .zero nach der Rotation): kompakte 180x135-Kachel
            // unten rechts statt unsichtbarer Null-Frame.
            // Run 05.12. (Fix "linke Haelfte komplett schwarz", Build
            // 202612041956): Nicht nur bei .zero-Frames sofort setzen -
            // auch wenn sich die tilesContentView-Bounds seit dem letzten
            // Pass geaendert haben (Rotation), bekommt die Eigenansicht
            // hier direkt einen verifizierten Frame. layoutTiles() laeuft
            // am Ende dieses Passes und platziert die Kacheln mit den
            // frischen Bounds (layoutRaster/layoutFocus).
            if localContainer.superview === tilesContentView,
               (localContainer.frame.size == .zero || boundsChanged) {
                CallDebugLog.log("Fold", "PoseLayout Landscape-Reparatur zeroFrame=\(localContainer.frame.size == .zero) boundsChanged=\(boundsChanged)")
                localContainer.frame = cornerFrame(
                    corner: localCorner,
                    size: CGSize(width: 180, height: 135),
                    bounds: tilesContentView.bounds,
                    safeTop: tilesContentView.safeAreaInsets.top,
                    safeBottom: tilesContentView.safeAreaInsets.bottom,
                    bottomReserve: 120
                )
            }
        }
        // Run 05.12. (Diagnose Build 202612041956, "linke Haelfte komplett
        // schwarz im Landscape"): Pose, Superview der Eigenansicht, deren
        // Frames und der Frame des Arrangement-Roots. Run 13.12. (Churn-
        // Fix): Nur noch bei AENDERUNG - der Log lief alle ~400 ms im
        // Endlos-Kreis (12:18:06 bis 12:18:20+ ohne Ende) und war zugleich
        // das Symptom des Layout-Loops.
        let localSuper: String
        if localContainer.superview === chromeContentView { localSuper = "chrome" }
        else if localContainer.superview === tilesContentView { localSuper = "tiles" }
        else {
            // Run 05.12.: Closure-Braces in String-Interpolation brechen den
            // Parser (Consecutive statements) - Typ-Name daher vorab bauen.
            let type = localContainer.superview.map { String(describing: type(of: $0)) } ?? "nil"
            localSuper = "other(\(type))"
        }
        let arrangementFrame = (foldedArrangement as? UIViewController)?.view.frame ?? .zero
        let detailSignature = "pose=\(posePortrait ? "portraitFolded" : "bookFolded") "
            + "localSuper=\(localSuper) local=\(localContainer.frame) "
            + "tilesFrame=\(tilesContentView.frame) tilesBounds=\(tilesContentView.bounds) "
            + "chromeFrame=\(chromeContentView.frame) arrangement=\(arrangementFrame)"
        if detailSignature != lastPoseDetailSignature {
            lastPoseDetailSignature = detailSignature
            CallDebugLog.log("Fold", "PoseLayout-Detail \(detailSignature)")
        }
        layoutTiles()
        // Run 04.12.: Rotation verliert die Avatar-Overlays der Kacheln
        // ohne laufendes Video - nach JEDEM Posen-Layout die Overlays
        // erneut zeigen. Run 13.12. (Churn-Fix): NUR bei echter Geometrie-/
        // Posen-Aenderung. showOverlay erzeugt pro Kachel einen neuen
        // 10-s-Fallback-Task - bei jedem Durchlauf waren das fuenf neue
        // Tasks alle ~400 ms (Task-Churn als weiterer Loop-Treiber).
        if boundsChanged || poseChanged {
            for (_, tile) in tiles where tile.isVideoMuted {
                tile.showOverlay()
            }
        }
        // Run 05.12.: Bounds dieses Passes als Referenz merken - der
        // naechste Posen-Wechsel erkennt daraus eine Geometrie-Aenderung.
        lastPoseTilesBounds = tilesContentView.bounds
        lastPoseWasPortrait = posePortrait
    }

    /// Run 13.12. (Churn-Fix): Signatur des letzten PoseLayout-Detail-Logs
    /// (nur bei Aenderung loggen) und Posen-Merker fuer die Overlay-Loop.
    private var lastPoseDetailSignature = ""
    private var lastPoseWasPortrait = false

    private func layoutTiles() {
        // Run 27.10. (Fix "nichts ausser Controls im geknickten Hochformat"):
        // Die Eigenansicht bleibt SICHTBAR - im Hochformat lebt sie laut
        // Nutzer-Entscheidung in der Control-Haelfte (Position setzt
        // handleFoldedPoseLayout). layoutTiles platziert sie nicht mit
        // (Raster/Fokus zaehlen sie via isFoldedPortrait nicht), versteckt
        // sie aber auch nicht mehr.
        localContainer.isHidden = !shouldShowLocalView
        // Run 13.12. (Fix "linke Haelfte schwarz - kein Screensharing", Log
        // evnuaabflo): Kachel-Container werden in der Call-View ERZEUGT
        // (onRemoteVideo, Index 0) und lagen im gefalteten Zustand UNTER dem
        // opaken Falz-Controller - Remote-Kacheln und Screenshare waren im
        // Falz unsichtbar, egal wie korrekt die Container-Frames waren.
        // Im Falz gehoeren sie in tilesContentView (liegt IM Falz-Controller);
        // die Mini-Kacheln bleiben bewusst in chromeContentView (Run 23.11).
        // Run 14.12.: Guard ueber die Hierarchie (isFoldedTileSpace), nicht
        // nur ueber das Flag - im Flag-Lag-Fenster (Posen-Streak) haengen
        // die Kachel-Container sonst WEITER in der Call-View, unter dem
        // (opaquen) Composite, und die Raster-Frames liefen in den
        // falschen Raum (Log evs2aabfmy: Kacheln ueber die Chat-Zone).
        if isFoldedTileSpace {
            for tile in tiles.values
            where tile.container.superview !== tilesContentView
                && tile.container.superview !== chromeContentView {
                tilesContentView.addSubview(tile.container)
            }
        }
        // Screen-Share bleibt immer groß/vorn (Inhalte lesbar).
        if let screenKey = tiles.keys.sorted().first(where: { tiles[$0]?.roomType == "screen" }),
           let screenTile = tiles[screenKey] {
            // Run 14.12.: Screenshare-Pfad laeuft NICHT im Raster-Scroll -
            // die Kachel-Container kehren in tilesContentView zurueck und
            // der ScrollView wird stillgelegt (sonst wuerde die transparente
            // ScrollView ueber dem Share Touches fuer Zoom/Pan abfangen).
            detachRasterScroll()
            // Run 05.11.: Der Share bleibt groß/vorn. NUR die Kamera-Kachel
            // des Teilenden erscheint zusätzlich als ziehbare Mini-Kachel -
            // alle übrigen Kacheln sind im Screenshare ausgeblendet.
            let session = screenKey.components(separatedBy: "|").first ?? ""
            let sharerKey = Self.key(session: session, roomType: "video")
            // Run 13.12. (Zoom-/Pan-Feature): Verankerung der Screen-Kachel
            // nach Pose - im FLACHEN Modus IN die Chrome-Ebene (Index 0,
            // unter den Controls): chrome liegt fullscreen ueber den Kacheln
            // und verschluckt alle Touches; als Chrome-Subview erreicht die
            // Kachel den Hit-Test und ihre Gestures feuern (Chrome-Space ==
            // View-Space, chrome.frame == view.bounds). Im FALZ ueberdeckt
            // chrome nur die Control-Haelfte - die Kachel gehoert in
            // tilesContentView (Rueckweg aus dem Flat-Chrome, sonst liefe
            // der Share nur im 35%-Control-Streifen).
            // Run 14.12.: Host je Raum ueber die zentrale Hierarchie-
            // Erkennung (isFoldedTileSpace) statt Flag - sonst hing der
            // Share im Flag-Lag-Fenster im Flat-Chrome mit vollen
            // view.bounds-Frames.
            if !isFoldedTileSpace {
                if screenTile.container.superview !== chromeContentView {
                    chromeContentView.insertSubview(screenTile.container, at: 0)
                }
            } else if screenTile.container.superview !== tilesContentView {
                tilesContentView.addSubview(screenTile.container)
            }
            // LANDSCAPE: Screenshare ist DIE einzige Ansicht - Vollbild,
            // kein Strip (Run-Feedback 12.09.) + Mini-Kacheln.
            if tileLayoutBounds.width > tileLayoutBounds.height {
                for key in tiles.keys where key != screenKey && key != sharerKey {
                    tiles[key]?.container.isHidden = true
                }
                screenTile.container.frame = tileLayoutBounds
                screenTile.container.layer.cornerRadius = 0
                // Run 13.12.: Zoom/Pan-Gestures an der Screen-Kachel selbst
                // (idempotent) + gespeicherten Zustand erneut anwenden -
                // Rotation/Layout-Pases verlieren den Zoom nicht.
                attachShareZoomGestures(to: screenTile.container, key: screenKey)
                applyShareZoom(key: screenKey, container: screenTile.container)
                clearPlaceholderTiles()
                layoutScreenShareMinis(sharerKey: sharerKey)
                return
            }
            // HOCHKANT: Share im Fokus-Layout, danach Kacheln verstecken und
            // die Mini-Kacheln (Teilender + Eigenansicht) darüberlegen.
            layoutFocus()
            for key in tiles.keys where key != screenKey && key != sharerKey {
                tiles[key]?.container.isHidden = true
            }
            layoutScreenShareMinis(sharerKey: sharerKey)
            return
        }
        // Run 23.11.: Screenshare-Ende erkannt (kein screen-Key mehr) -
        // Mini-Kacheln zurueck in tilesContentView haengen, BEVOR
        // layoutRaster/layoutFocus ihre Frames setzen.
        returnMinisToTilesContentView()
        // Layout-Modus IMMER respektieren - auch bei nur einer Video-Kachel.
        // Vorher zwang tiles.count == 1 den Fokus: Teilnehmer OHNE Video
        // (nur Audio) erscheinen als Platzhalter-Kacheln, damit der
        // Raster/Fokus-Wechsel bei >2 Teilnehmern sichtbar wirkt
        // (Run-Feedback 11.09.: "kann nicht zur anderen Ansicht wechseln").
        if layoutMode == .raster {
            layoutRaster()
        } else {
            // Run 14.12.: Fokus-Modus setzt Vollflaechen-Frames im
            // tilesContentView-Space - Scroll-Infrastruktur stilllegen.
            detachRasterScroll()
            layoutFocus()
        }
    }

    // MARK: - Scrollbares Kachel-Raster (Run 14.12., Feedback Build
    // 202612132023, Log evs2aabfmy)

    /// Lazy Scroll-Infrastruktur fuer das Kachel-Raster: ein UIScrollView
    /// fuellt tilesContentView aus (Frame + Autoresizing, KEINE Constraints
    /// - frames-basiert wie der Rest des Kachel-Layouts, kein Konflikt mit
    /// dem Posen-Layout des Falz-Controllers), im Inneren liegt ein plain
    /// ContentView als Host der Raster-Kacheln. Apple-Referenz:
    /// UIScrollView ("Displaying scrollable content").
    private func ensureRasterScrollViews() -> (scroll: UIScrollView, content: UIView)? {
        if let scroll = tilesScrollView, let content = tilesScrollContentView {
            scroll.frame = tilesContentView.bounds
            return (scroll, content)
        }
        guard tilesContentView.bounds.width > 0, tilesContentView.bounds.height > 0 else { return nil }
        let scroll = UIScrollView()
        scroll.frame = tilesContentView.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.backgroundColor = .clear
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.translatesAutoresizingMaskIntoConstraints = true
        let content = UIView()
        content.translatesAutoresizingMaskIntoConstraints = true
        scroll.addSubview(content)
        tilesContentView.addSubview(scroll)
        tilesScrollView = scroll
        tilesScrollContentView = content
        // Die Eigenansicht bleibt Overlay (kein Scroll-Inhalt) und MUSS
        // ueber dem ScrollView liegen, sonst faengt der Scroll ihre
        // Pan-/Tap-Gesten ab.
        if localContainer.superview === tilesContentView {
            tilesContentView.bringSubviewToFront(localContainer)
        }
        CallDebugLog.log("CallVC", "raster scroll infrastructure attached bounds=\(tilesContentView.bounds)")
        return (scroll, content)
    }

    /// Haengt eine Raster-Kachel idempotent in den Scroll-Content (der
    /// eigentliche Host im Raster-Modus).
    private func hostTileInRasterScroll(_ container: UIView) {
        guard let hosts = ensureRasterScrollViews() else { return }
        hosts.scroll.isHidden = false
        if container.superview !== hosts.content {
            hosts.content.addSubview(container)
        }
    }

    /// Rueckweg aus dem Raster (Fokus/Screenshare): alle Kachel-Container
    /// aus dem Scroll-Content zurueck in tilesContentView haengen (dort
    /// setzen layoutFocus/layoutScreenShareMinis ihre Vollflaechen-Frames)
    /// und den ScrollView stilllegen - er ist transparent, wuerde aber mit
    /// aktivem Inhalt ueber Fokus-/Share-Kacheln liegen und Touches
    /// abfangen. Deaktiviert auch die Raster-Signatur, damit der naechste
    /// Raster-Durchlauf verbindlich neu anlegt.
    private func detachRasterScroll() {
        guard let scroll = tilesScrollView, let content = tilesScrollContentView else { return }
        for container in content.subviews {
            tilesContentView.addSubview(container)
        }
        scroll.isHidden = true
        scroll.isScrollEnabled = false
        scroll.contentSize = tilesContentView.bounds.size
        lastRasterLayoutSignature = nil
    }

    // MARK: - Mini-Kacheln im Screenshare (Run 05.11.)

    /// Platziert die ziehbaren Mini-Kacheln über dem Screenshare: die
    /// Kamera-Kachel des Teilenden (falls vorhanden) und die Eigenansicht.
    private func layoutScreenShareMinis(sharerKey: String) {
        // Run 23.11. (log-verifiziert): "mini pan attached" 3x, aber KEIN
        // "mini pan BEGAN" - chromeContentView (transparente Controls-Ebene)
        // liegt als fullscreen-Subview UEBER tilesContentView und fängt im
        // Hit-Test alle Touches im Kachelbereich (Transparenz zaehlt nicht).
        // Fix: Die Mini-Kacheln werden waehrend des Screenshares als
        // Subviews VON chromeContentView gehängt - dort liegen sie ueber
        // bzw. IN der Chrome-Ebene und erhalten Touches. Frames werden mit
        // view.bounds/view.safeAreaInsets gerechnet, denn
        // chrome.frame == view.bounds => Chrome-Space == View-Space.
        // (NICHT tileLayoutBounds - im Falz-Modus ist das der
        // Arrangement-Slot mit anderem Ursprung!)
        // Run 14.12. (Fix "2x derselbe Teilnehmer"/"große Kachel muss im
        // Hochkant weg", Crash-Log 202612131613): Mini-Host je Modus -
        // - Flat: chromeContentView (Controls-Ebene, Chrome-Space ==
        //   View-Space) - wie bisher.
        // - bookFolded: tilesContentView (Video-Flaeche der linken Haelfte;
        //   Chrome ist dort nur der Control-Streifen, die Mini-Kachel lief
        //   sonst mit view.bounds-Frames in den CHATRAUM). Space =
        //   tileLayoutBounds/tileLayoutSafe*.
        // - Hochkant (flat UND portraitFolded): KEINE Sharer-Mini-Kachel -
        //   der Teilende ist dort bereits als normale Kachel im Strip/
        //   Fokus sichtbar; die große Kachel neben dem Share war das
        //   Duplikat desselben Teilnehmers.
        let landscapeLayout = tileLayoutBounds.width > tileLayoutBounds.height
        // Run 14.12.: Mini-Host/Bounds/Safe-Areas ueber die zentrale
        // Hierarchie-Erkennung (isFoldedTileSpace) - im Flag-Lag-Fenster
        // liefen die Mini-Frames sonst in view.bounds-Space, waehrend der
        // Host bereits in der Composite-Haelfte lag.
        let foldedMiniSpace = isFoldedTileSpace
        let miniHost: UIView = foldedMiniSpace ? tilesContentView : chromeContentView
        let miniBounds = foldedMiniSpace ? tileLayoutBounds : view.bounds
        let miniSafeTop = foldedMiniSpace ? tileLayoutSafeTop : view.safeAreaInsets.top
        let miniSafeBottom = foldedMiniSpace ? tileLayoutSafeBottom : view.safeAreaInsets.bottom
        let miniSize = miniTileSize(bounds: miniBounds.size)
        if let sharerTile = tiles[sharerKey] {
            if !landscapeLayout {
                // Run 14.12.: Hochkant KEINE Mini-Behandlung - die Kachel
                // bleibt normale Strip-Kachel (layoutFocus hat den Frame
                // bereits im tileLayoutBounds-Space gesetzt). Zurueck in den
                // Kachel-Container: falls sie zuvor als Mini im Chrome hing
                // (Landscape-Phase), wuerde sie im portraitFolded sonst im
                // Control-Streifen haengen. Sie als große Mini-Kachel ueber
                // den Share zu legen war das gemeldete Duplikat (NEBEN der
                // Strip-Kachel desselben Teilnehmers).
                if sharerTile.container.superview !== tilesContentView {
                    tilesContentView.addSubview(sharerTile.container)
                }
            } else {
                sharerTile.container.isHidden = false
                sharerTile.container.layer.cornerRadius = 10
                // Run 23.11.: Idempotent umhängen (Ziel-Host je Modus).
                if sharerTile.container.superview !== miniHost {
                    miniHost.addSubview(sharerTile.container)
                }
                miniHost.bringSubviewToFront(sharerTile.container)
                // Run 13.11.: Aktiven Drag respektieren - solange die Kachel
                // gezogen wird (Eintrag in miniPanOrigins), darf kein Layout-
                // Pass den Frame aus der gemerkten Ecke überschreiben (das
                // brach früher mitten im Ziehen die Position).
                if miniPanOrigins[sharerKey] == nil {
                    // Run 04.12.: Persistierte Drag-Position UND Pinch-Scale
                    // anwenden statt zur Default-Ecke zurückzuwerfen (ursache
                    // des "kann nicht verschieben"-Feedbacks: jeder Layout-
                    // Pass setzte den Frame neu aus sharerMiniCorner). Der
                    // gemerkte Origin wird an die aktuellen Bounds geclampt,
                    // damit eine Rotation die Kachel nicht aus dem Screen
                    // schiebt.
                    let scale = (miniTileScales[sharerKey] ?? 1).clamped(to: Self.miniTileScaleRange)
                    let size = CGSize(width: miniSize.width * scale,
                                      height: miniSize.height * scale)
                    let origin: CGPoint
                    if let rest = miniTileRestOrigins[sharerKey] {
                        origin = clampedMiniOrigin(rest, size: size,
                                                   bounds: miniBounds,
                                                   safeTop: miniSafeTop,
                                                   safeBottom: miniSafeBottom)
                    } else {
                        // Run 14.12.: bottomReserve im Falz 0 - der Controls-
                        // Streifen liegt in chromeContentView, nicht im
                        // Mini-Host (tileLayoutSafeBottom deckt den Rest ab).
                        origin = cornerFrame(corner: sharerMiniCorner,
                                             size: size,
                                             bounds: miniBounds,
                                             safeTop: miniSafeTop,
                                             safeBottom: miniSafeBottom,
                                             bottomReserve: foldedMiniSpace ? 0 : 120).origin
                    }
                    sharerTile.container.frame = CGRect(origin: origin, size: size)
                }
                attachMiniGestures(to: sharerTile.container, key: sharerKey)
            }
        }
        // Run 21.11. (Diagnose): Ein Log pro Aufruf - aber nur, wenn sich
        // etwas veraendert hat (Dedupe), sonst flutet jeder Layout-Pass
        // das CallDebugLog mit identischen Zeilen.
        // Run 14.12.: Eigenansicht nur im FLACHEN Modus als Mini-Kachel.
        // Im Falz verwalten die Posen-Callbacks die Eigenansicht
        // (portraitFolded => Control-Haelfte via onSelfViewToChrome,
        // bookFolded => Video-Seite via onSelfViewToTiles) - der Mini-Pfad
        // haengte sie bisher im bookFolded WIDERSPRUECHLICH nach
        // chromeContentView um (Kachel "wanderte" in den Control-Streifen).
        let localShown = shouldShowLocalView && !isFoldedTileSpace
        let miniActive = tileLayoutBounds.width > tileLayoutBounds.height
        let signature = "sharerKey=\(sharerKey) mini=\(miniActive ? "on" : "off (hochkant)") " +
            "sharerFrame=\(tiles[sharerKey]?.container.frame ?? .zero) " +
            "localFrame=\(localShown ? localContainer.frame : .zero) " +
            "dragActive=\(miniPanOrigins[sharerKey] != nil)"
        if signature != lastMiniLayoutSignature {
            lastMiniLayoutSignature = signature
            CallDebugLog.log("CallVC", "screen share minis: \(signature)")
        }
        // Eigenansicht als zweite Mini-Kachel (nur flach; im gefalteten
        // Hochformat lebt sie in der Control-Hälfte, im Buch-Modus auf der
        // Video-Seite). Run 14.12.: Raum-Entscheidung ueber isFoldedTile-
        // Space - im Flag-Lag-Fenster duerfte sie NICHT mit view.bounds-
        // Frames in den (Chat-)Chrome-Raum geliefert werden.
        if shouldShowLocalView && !isFoldedTileSpace {
            localContainer.isHidden = false
            // Run 23.11.: Auch die Eigenansicht während des Screenshares in
            // chromeContentView hängen (nach der Sharer-Kachel => liegt
            // oben), sonst fängt Chrome wieder alle Touches ab.
            if localContainer.superview !== chromeContentView {
                chromeContentView.addSubview(localContainer)
            }
            chromeContentView.bringSubviewToFront(localContainer)
            // Run 13.11.: Dasselbe Muster wie bei den Mini-Kacheln - während
            // eines aktiven Eigenansicht-Drags (localPanActive) bleibt der
            // Frame unangetastet.
            if !localPanActive {
                // Run 05.12.: Persistierten Pinch-Scale anwenden - sonst
                // wirft der naechste Layout-Pass die verkleinerte/
                // vergroesserte Eigenansicht auf die Default-Groesse zurueck.
                let localScale = (miniTileScales[Self.localMiniKey] ?? 1).clamped(to: Self.miniTileScaleRange)
                localContainer.frame = cornerFrame(
                    corner: localCorner,
                    size: CGSize(width: 180 * localScale, height: 135 * localScale),
                    bounds: view.bounds,
                    safeTop: view.safeAreaInsets.top,
                    safeBottom: view.safeAreaInsets.bottom,
                    bottomReserve: 120
                )
            }
            // Run 05.12. (Fix "Mini-Kachel-Gesten im Landscape"): Auch die
            // Eigenansicht-Mini-Kachel braucht Pinch + Doppel-Tap - bisher
            // hatte sie NUR den Pan aus setupVideoViews, in keiner
            // Orientierung. Der Pan bleibt der bestehende localViewPanned
            // (withPan: false, kein doppelter Recognizer); Key ist
            // localMiniKey, da localContainer nicht in `tiles` lebt.
            attachMiniGestures(to: localContainer, key: Self.localMiniKey, withPan: false)
        }
    }

    /// Run 23.11.: Rückkehr nach Screenshare-Ende - alle Kacheln, die
    /// während des Screenshares in chromeContentView gehängt wurden
    /// (Sharer-Mini-Kachel), wieder idempotent in tilesContentView
    /// umhängen. Wird SICHER VOR layoutRaster/layoutFocus aufgerufen
    /// (an den Nicht-Screenshare-Einstiegen von layoutTiles), damit die
    /// Layout-Pässe die Frames im richtigen Container setzen.
    private func returnMinisToTilesContentView() {
        for tile in tiles.values where tile.container.superview === chromeContentView {
            // Reihenfolge in tilesContentView egal - layoutTiles
            // positioniert die Kacheln ohnehin neu.
            tilesContentView.addSubview(tile.container)
        }
        // Eigenansicht: zurueck in tilesContentView NUR wenn nicht im
        // gefalteten Hochformat - dort lebt sie legitim in
        // chromeContentView (Chrome ist dort aktiv, und als Chrome-Subview
        // funktioniert der Touch der Eigenansicht).
        if localContainer.superview === chromeContentView && !isFoldedPortrait {
            tilesContentView.addSubview(localContainer)
        }
    }

    /// Größe einer Mini-Kachel: 160 pt Breite (1.4-Höhe wie im Raster),
    /// proportional geschrumpft, wenn 40 % der Höhe bzw. 50 % der Breite
    /// unterschritten würden.
    private func miniTileSize(bounds: CGSize) -> CGSize {
        let aspect: CGFloat = 1.4
        var width: CGFloat = 160
        var height = width * aspect
        if height > bounds.height * 0.4 {
            height = bounds.height * 0.4
            width = height / aspect
        }
        if width > bounds.width * 0.5 {
            width = bounds.width * 0.5
            height = width * aspect
        }
        return CGSize(width: max(60, width), height: max(84, height))
    }

    /// Frame einer Ecke: 16 pt Innenabstand, oben unter der Safe-Area,
    /// unten oberhalb des Control-Bereichs (bottomReserve).
    private func cornerFrame(corner: TileCorner, size: CGSize, bounds: CGRect,
                             safeTop: CGFloat, safeBottom: CGFloat,
                             bottomReserve: CGFloat) -> CGRect {
        let inset: CGFloat = 16
        let minX = inset
        let maxX = max(0, bounds.width - size.width - inset)
        let minY = safeTop + inset
        let maxY = max(0, bounds.height - safeBottom - bottomReserve - inset - size.height)
        let x: CGFloat
        let y: CGFloat
        switch corner {
        case .topLeft: x = minX; y = minY
        case .topRight: x = maxX; y = minY
        case .bottomLeft: x = minX; y = maxY
        case .bottomRight: x = maxX; y = maxY
        }
        return CGRect(origin: CGPoint(x: max(0, x), y: max(0, y)), size: size)
    }

    /// Nächstgelegene Ecke anhand des Kachel-Zentrums.
    private func nearestCorner(for origin: CGPoint, size: CGSize, bounds: CGRect,
                               safeTop: CGFloat, safeBottom: CGFloat,
                               bottomReserve: CGFloat) -> TileCorner {
        let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let midX = bounds.width / 2
        let midY = (safeTop + bounds.height - safeBottom - bottomReserve) / 2
        let right = center.x > midX
        let bottom = center.y > midY
        switch (right, bottom) {
        case (false, false): return .topLeft
        case (true, false): return .topRight
        case (false, true): return .bottomLeft
        case (true, true): return .bottomRight
        }
    }

    /// Gestures fuer eine Mini-Kachel attachen: Pan (Verschieben), Pinch
    /// und Doppel-Tap (Verkleinern/Groesse, Run 04.12.).
    /// Run 21.11. (Attach-Robustheit): Idempotent statt Set-Guard - falls
    /// eine Kachel (z. B. nach Re-Offer/Neuerzeugung in onRemoteVideo)
    /// einen NEUEN Container bekommt, wuerde der alte Set-Eintrag den
    /// Attach am neuen Container blockieren und der Drag waere tot. Jetzt:
    /// bestehende Gestures mit gleichem Namen entfernen und frisch
    /// anhaengen. Alle drei koexistieren auf demselben Container (Run
    /// 04.12.): der Pinch startet erst ab 2 Fingern, der Pan bleibt
    /// Ein-Finger, der Doppel-Tap erfordert 2 Taps - kein Konflikt.
    private func attachMiniGestures(to view: UIView, key: String, withPan: Bool = true) {
        view.gestureRecognizers?
            .filter { $0.name == key && ($0 is UIPanGestureRecognizer || $0 is UIPinchGestureRecognizer || $0 is UITapGestureRecognizer) }
            .forEach { view.removeGestureRecognizer($0) }
        if withPan {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(miniTilePanned(_:)))
            pan.name = key
            view.addGestureRecognizer(pan)
        }
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(miniTilePinched(_:)))
        pinch.name = key
        view.addGestureRecognizer(pinch)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(miniTileDoubleTapped(_:)))
        doubleTap.name = key
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        view.isUserInteractionEnabled = true
        // Run 05.12. (Diagnose): Attach inkl. Set-Kombination loggen - so
        // ist im Log erkennbar, wenn eine Mini-Kachel-Instanz (neuer
        // Container nach Re-Offer/Layoutwechsel) OHNE Gestures bleibt.
        CallDebugLog.log("CallVC", "mini gestures attached key=\(key) (pan=\(withPan ? "ja" : "nein")/pinch/doubletap)")
    }

    /// Run 05.12.: Key der Eigenansicht-Mini-Kachel im Screenshare - sie
    /// lebt NICHT in `tiles`, braucht aber dieselben Pinch-/Doppel-Tap-
    /// Gestures wie die Sharer-Mini-Kachel (der Pan bleibt der bestehende
    /// localViewPanned aus setupVideoViews).
    private static let localMiniKey = "local-mini"

    /// Run 04.12.: Pinch-Scale einer Mini-Kachel merken (0.5...1.25) und
    /// sofort anwenden - der naechste Layout-Pass uebernimmt den Wert aus
    /// miniTileScales, hier geht es nur um die unmittelbare Rueckmeldung.
    @objc private func miniTilePinched(_ gesture: UIPinchGestureRecognizer) {
        guard let key = gesture.name else { return }
        // Run 05.12.: Auch die Eigenansicht-Mini-Kachel bedienen - sie ist
        // nicht in `tiles` registriert und fiel vorher durch den Guard.
        let isLocal = key == Self.localMiniKey
        guard isLocal || tiles[key] != nil else { return }
        let current = (miniTileScales[key] ?? 1).clamped(to: Self.miniTileScaleRange)
        let next = (current * gesture.scale).clamped(to: Self.miniTileScaleRange)
        gesture.scale = 1 // inkrementell - Basis ist der gemerkte Scale
        guard next != current else { return }
        miniTileScales[key] = next
        // Run 05.12. (Fix "Pinch/Verkleinern geht quer nicht", Build
        // 202612041956): Die neue Groesse SOFORT anwenden - der alte Code
        // liess frame.size unveraendert und der sichtbare Effekt wartete
        // auf den naechsten Layout-Pass. Hochkant kamen die staendig (Knick-
        // Bewegungen feuern viewDidLayoutSubviews), im ruhenden Landscape
        // NIE - deshalb "hochkant ok, quer nichts".
        let base = isLocal
            ? CGSize(width: 180, height: 135)
            : miniTileSize(bounds: view.bounds.size)
        let size = CGSize(width: base.width * next, height: base.height * next)
        if let tile = tiles[key] {
            let clampedOrigin = clampedMiniOrigin(tile.container.frame.origin, size: size,
                                                  bounds: view.bounds,
                                                  safeTop: view.safeAreaInsets.top,
                                                  safeBottom: view.safeAreaInsets.bottom)
            tile.container.frame = CGRect(origin: clampedOrigin, size: size)
        } else if isLocal {
            let clampedOrigin = clampedMiniOrigin(localContainer.frame.origin, size: size,
                                                  bounds: view.bounds,
                                                  safeTop: view.safeAreaInsets.top,
                                                  safeBottom: view.safeAreaInsets.bottom)
            localContainer.frame = CGRect(origin: clampedOrigin, size: size)
        }
        if gesture.state == .ended || gesture.state == .cancelled {
            CallDebugLog.log("CallVC", "mini pinch ENDED key=\(key) scale=\(next)")
        }
    }

    /// Run 04.12.: Doppel-Tap schaltet zwischen klein (0.6) und Default
    /// (1.0) - Fallback fuer den Fall, dass der Pinch auf dem kleinen
    /// Element mit zwei Fingern unpraktisch ist.
    @objc private func miniTileDoubleTapped(_ gesture: UITapGestureRecognizer) {
        guard let key = gesture.name else { return }
        // Run 05.12.: Auch die Eigenansicht-Mini-Kachel bedienen (s. miniTilePinched).
        let isLocal = key == Self.localMiniKey
        guard isLocal || tiles[key] != nil else { return }
        let current = (miniTileScales[key] ?? 1).clamped(to: Self.miniTileScaleRange)
        let next: CGFloat = current < 0.95 ? 1.0 : 0.6
        miniTileScales[key] = next
        // Skalierten Frame sofort setzen; der naechste Layout-Pass
        // bestaetigt die Groesse aus miniTileScales.
        let base = isLocal
            ? CGSize(width: 180, height: 135)
            : miniTileSize(bounds: view.bounds.size)
        let size = CGSize(width: base.width * next, height: base.height * next)
        if let tile = tiles[key] {
            let origin = clampedMiniOrigin(tile.container.frame.origin, size: size,
                                           bounds: view.bounds,
                                           safeTop: view.safeAreaInsets.top,
                                           safeBottom: view.safeAreaInsets.bottom)
            UIView.animate(withDuration: 0.2) {
                tile.container.frame = CGRect(origin: origin, size: size)
            }
        } else if isLocal {
            let origin = clampedMiniOrigin(localContainer.frame.origin, size: size,
                                           bounds: view.bounds,
                                           safeTop: view.safeAreaInsets.top,
                                           safeBottom: view.safeAreaInsets.bottom)
            UIView.animate(withDuration: 0.2) {
                self.localContainer.frame = CGRect(origin: origin, size: size)
            }
        }
        CallDebugLog.log("CallVC", "mini double-tap key=\(key) scale=\(next)")
    }

    /// Run 04.12.: Origin einer Mini-Kachel an die Screen-Bounds clampen
    /// (Safe-Area oben, Control-Reserve unten) - verhindert nach Rotation
    /// eine Lage außerhalb des sichtbaren Bereichs.
    private func clampedMiniOrigin(_ origin: CGPoint, size: CGSize, bounds: CGRect,
                                   safeTop: CGFloat, safeBottom: CGFloat) -> CGPoint {
        let inset: CGFloat = 16
        let bottomReserve: CGFloat = 120
        let maxX = max(0, bounds.width - size.width - inset)
        let maxY = max(0, bounds.height - safeTop - safeBottom - bottomReserve - size.height)
        return CGPoint(x: min(max(origin.x, 0), maxX),
                       y: min(max(origin.y, safeTop), maxY))
    }

    /// Ziehen einer Mini-Kachel mit Snap in die nächstgelegene Ecke.
    @objc private func miniTilePanned(_ gesture: UIPanGestureRecognizer) {
        guard let key = gesture.name,
              let tile = tiles[key] else { return }
        let bounds = view.bounds
        let safeTop = view.safeAreaInsets.top
        let safeBottom = view.safeAreaInsets.bottom
        switch gesture.state {
        case .began:
            miniPanOrigins[key] = tile.container.frame.origin
            // Run 21.11. (Diagnose): began/ended sind die Kernsignale -
            // fehlt BEGAN, wird der Touch schon vorher geschluckt
            // (Hit-Test/Subview-Problem); fehlt nur ENDED, bricht der
            // Drag mitten drin ab.
            CallDebugLog.log("CallVC", "mini pan BEGAN key=\(key) frame=\(tile.container.frame)")
        case .changed:
            guard let origin = miniPanOrigins[key] else { return }
            // Run 23.11.: Translation zurueck auf view - die Mini-Kacheln
            // leben jetzt in chromeContentView (frame == view.bounds =>
            // Chrome-Space == View-Space), damit sind Frames und
            // translation konsistent im selben Raum.
            let t = gesture.translation(in: view)
            let size = tile.container.frame.size
            let inset: CGFloat = 16
            let x = min(max(origin.x + t.x, 0),
                        max(0, bounds.width - size.width - inset))
            let y = min(max(origin.y + t.y, safeTop),
                        max(0, bounds.height - safeBottom - 120 - size.height))
            tile.container.frame.origin = CGPoint(x: x, y: y)
        case .ended, .cancelled:
            miniPanOrigins[key] = nil
            let size = tile.container.frame.size
            sharerMiniCorner = nearestCorner(
                for: tile.container.frame.origin,
                size: size,
                bounds: bounds,
                safeTop: safeTop,
                safeBottom: safeBottom,
                bottomReserve: 120
            )
            // Run 13.11.: Snap-Race entschärfen - das Ziel wird SOFORT als
            // Modell-Frame gesetzt (ein neuer .began während der 0.2-s-
            // Animation liest damit die korrekte Ziel-Ecke als Drag-Basis),
            // während visuell von der letzten dargestellten Position zur
            // Ecke animiert wird.
            let target = cornerFrame(
                corner: sharerMiniCorner,
                size: size,
                bounds: bounds,
                safeTop: safeTop,
                safeBottom: safeBottom,
                bottomReserve: 120
            )
            let visual = tile.container.layer.presentation()?.frame ?? tile.container.frame
            tile.container.frame = target
            tile.container.frame = visual
            UIView.animate(withDuration: 0.2) {
                tile.container.frame = target
            }
            // Run 04.12.: Zielposition persistieren - layoutScreenShareMinis
            // wendet sie in jedem Layout-Pass (geclampt) an, statt den
            // Frame aus der Default-Ecke neu abzuleiten (Drag-Override).
            miniTileRestOrigins[key] = target.origin
            // Run 21.11. (Diagnose): Ende inkl. angesnappter Ecke.
            CallDebugLog.log("CallVC", "mini pan ENDED key=\(key) corner=\(sharerMiniCorner)")
        default:
            break
        }
    }

    // MARK: - Screenshare zoomen/verschieben (Run 13.12.)

    /// Zoom-/Pan-Zustand je Screen-Key (Key = session|screen): Scale
    /// (1x ... 4x) und Offset des transform-basierten Zooms. Reset bei
    /// Screen-Ende (onScreenShareEnded) und per Doppel-Tap.
    private var shareZoomScales: [String: CGFloat] = [:]
    private var shareZoomOffsets: [String: CGPoint] = [:]
    /// Basis-Offset des laufenden Pan-Gestures (nil = kein Drag aktiv).
    private var sharePanBaseOffsets: [String: CGPoint] = [:]
    private static let shareZoomRange: ClosedRange<CGFloat> = 1.0...4.0
    private static let shareZoomGesturePrefix = "shareZoom-"
    /// Run 13.12. (Diagnose): Dedupe-Signatur des Zoom-Logs - nur bei
    /// Aenderung loggen, sonst flutet jeder Layout-Pass das Log.
    private var lastShareZoomSignature = ""

    /// Gestures fuer die Screen-Share-Kachel (Vollbild im Landscape-Pfad
    /// von layoutTiles): Pinch 1x-4x, Ein-Finger-Pan, Doppel-Tap-Reset.
    /// HIERARCHIE VERIFIZIERT (Run 13.12.): Die Mini-Kacheln (Teilender +
    /// Eigenansicht) liegen waehrend des Screenshares in chromeContentView
    /// (layoutScreenShareMinis) - getrennte Views von der Screen-Kachel,
    /// keine Recognizer-Konflikte in beide Richtungen. Die Screen-Kachel
    /// selbst wird pose-abhaengig verankert (flach: Chrome-Subview, Falz:
    /// tilesContentView, s. layoutTiles) und ist dort voll hit-testbar.
    /// Die Renderer-Subview der Kachel ist reine Anzeige
    /// (isUserInteractionEnabled = false), das Avatar-Overlay ebenfalls -
    /// die Kachel-Container-View erhaelt alle Touches. Der bestehende
    /// Ein-Tap (tileTapped, manueller Fokus) bleibt unberuehrt und ist im
    /// Landscape harmlos: der Share ist dort bereits Fokus. Idempotent wie
    /// attachMiniGestures (bestehende Recognizer mit gleichem Namen
    /// entfernen, frisch anhaengen).
    private func attachShareZoomGestures(to container: UIView, key: String) {
        let gestureName = Self.shareZoomGesturePrefix + key
        container.gestureRecognizers?
            .filter { $0.name == gestureName && ($0 is UIPanGestureRecognizer || $0 is UIPinchGestureRecognizer || $0 is UITapGestureRecognizer) }
            .forEach { container.removeGestureRecognizer($0) }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(shareTilePanned(_:)))
        pan.name = gestureName
        // Ein-Finger-Pan: max. 1 Touch, damit der 2-Finger-Pinch sauber
        // durchkommt (kein recognizer-kaempfen um dieselben Finger).
        pan.maximumNumberOfTouches = 1
        container.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(shareTilePinched(_:)))
        pinch.name = gestureName
        container.addGestureRecognizer(pinch)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(shareTileDoubleTapped(_:)))
        doubleTap.name = gestureName
        doubleTap.numberOfTapsRequired = 2
        container.addGestureRecognizer(doubleTap)
        container.isUserInteractionEnabled = true
    }

    @objc private func shareTilePinched(_ gesture: UIPinchGestureRecognizer) {
        guard let key = shareZoomKey(of: gesture), let container = gesture.view else { return }
        let current = (shareZoomScales[key] ?? 1).clamped(to: Self.shareZoomRange)
        let next = (current * gesture.scale).clamped(to: Self.shareZoomRange)
        gesture.scale = 1 // inkrementell - Basis ist der gemerkte Scale
        guard next != current else { return }
        shareZoomScales[key] = next
        applyShareZoom(key: key, container: container)
    }

    @objc private func shareTilePanned(_ gesture: UIPanGestureRecognizer) {
        guard let key = shareZoomKey(of: gesture), let container = gesture.view else { return }
        switch gesture.state {
        case .began:
            sharePanBaseOffsets[key] = shareZoomOffsets[key] ?? .zero
        case .changed:
            guard let base = sharePanBaseOffsets[key] else { return }
            let t = gesture.translation(in: container)
            applyShareZoom(key: key, container: container,
                           proposedOffset: CGPoint(x: base.x + t.x, y: base.y + t.y))
        case .ended, .cancelled:
            sharePanBaseOffsets[key] = nil
        default:
            break
        }
    }

    /// Doppel-Tap: Reset auf 1x, zentriert.
    @objc private func shareTileDoubleTapped(_ gesture: UITapGestureRecognizer) {
        guard let key = shareZoomKey(of: gesture), let container = gesture.view else { return }
        shareZoomScales[key] = 1
        shareZoomOffsets[key] = .zero
        sharePanBaseOffsets[key] = nil
        applyShareZoom(key: key, container: container, animated: true)
        CallDebugLog.log("CallVC", "share zoom reset key=\(key.prefix(16))")
    }

    private func shareZoomKey(of gesture: UIGestureRecognizer) -> String? {
        guard let name = gesture.name, name.hasPrefix(Self.shareZoomGesturePrefix) else { return nil }
        return String(name.dropFirst(Self.shareZoomGesturePrefix.count))
    }

    /// Offset so clampen, dass der gezoomte Share die Kachel weiterhin
    /// voll ueberdeckt (keine schwarzen Raender): bei Scale s bleibt der
    /// Offset in +-(s-1)/2 der jeweiligen Kante. Bei Scale 1 ist der
    /// Offset zwingend 0 - das Share bleibt also immer sichtbar.
    private func clampedShareOffset(_ offset: CGPoint, scale: CGFloat, size: CGSize) -> CGPoint {
        let maxX = max(0, (scale - 1) * size.width / 2)
        let maxY = max(0, (scale - 1) * size.height / 2)
        return CGPoint(x: min(max(offset.x, -maxX), maxX),
                       y: min(max(offset.y, -maxY), maxY))
    }

    /// Zustand auf die Kachel anwenden: Transform (Translation im
    /// Kachel-Space + Scale um den Mittenpunkt) auf den videoView. Der
    /// Container clippt (clipsToBounds) den Ueberstand sauber ab; der
    /// Zustand bleibt je Screen-Key erhalten und wird bei jedem Layout-
    /// Durchlauf (Rotation) erneut angewendet.
    private func applyShareZoom(key: String, container: UIView, animated: Bool = false, proposedOffset: CGPoint? = nil) {
        guard let tile = tiles[key], tile.roomType == "screen" else { return }
        let scale = (shareZoomScales[key] ?? 1).clamped(to: Self.shareZoomRange)
        let offset = clampedShareOffset(proposedOffset ?? (shareZoomOffsets[key] ?? .zero),
                                        scale: scale,
                                        size: container.bounds.size)
        shareZoomOffsets[key] = offset
        let transform = CGAffineTransform(translationX: offset.x, y: offset.y)
            .scaledBy(x: scale, y: scale)
        let applyTransform = { tile.videoView.transform = transform }
        if animated {
            UIView.animate(withDuration: 0.2, animations: applyTransform)
        } else {
            applyTransform()
        }
        // Run 13.12. (Diagnose): Log nur bei Aenderung.
        let session = key.components(separatedBy: "|").first ?? ""
        let signature = "session=\(session.prefix(10)) scale=\(scale) offset=\(offset)"
        if signature != lastShareZoomSignature {
            lastShareZoomSignature = signature
            CallDebugLog.log("CallVC", "share zoom \(signature)")
        }
    }

    /// Raster: alle Kacheln (remote + Eigenansicht) gleich groß.
    private func layoutRaster() {
        // Run 05.11.: Versteckte Kacheln (z. B. nach Screenshare-Ende)
        // wieder sichtbar machen.
        for tile in tiles.values { tile.container.isHidden = false }
        let width = tileLayoutBounds.width
        let height = tileLayoutBounds.height
        let safeTop = tileLayoutSafeTop
        let safeBottom = tileLayoutSafeBottom

        // Run 14.12.: Die Eigenansicht ist KEINE Raster-Kachel mehr - sie
        // bleibt Overlay in tilesContentView (Platzierung via
        // layoutLocalFloating). Zur Kachelanzahl zaehhlen Remote-Kacheln
        // UND Audio-Platzhalter.
        let remoteKeys = tiles.keys.sorted()
        let totalTiles = remoteKeys.count + audioOnlyParticipants.count

        // Run 14.12. (Churn-Schutz): identische Layout-Eingaben -> kein
        // erneuter Durchlauf (Crash-Geschichte: Layout-/Log-Churn durch
        // sich selbst fuetternde Layout-Ketten).
        let signature = "raster w=\(width) h=\(height) st=\(safeTop) sb=\(safeBottom) n=\(totalTiles)"
        if signature == lastRasterLayoutSignature { return }

        guard totalTiles > 0 else {
            // Run 14.12.: Keine Kacheln mehr (alle Remote-Videos entfernt) -
            // Scroll-Infrastruktur stilllegen, sonst blieben Ghost-Kacheln
            // im Scroll-Content sichtbar.
            detachRasterScroll()
            clearPlaceholderTiles()
            lastRasterLayoutSignature = signature
            return
        }

        // Run 14.12. (Feedback Build 202612132023): MAX. 3 Kacheln pro
        // Zeile - 1 Kachel -> 1 Spalte, 2 -> 2, ab 3 -> 3 Spalten. Mehrere
        // Zeilen sind erlaubt; uebersteigt der Rasterblock die Hoehe, wird
        // gescrollt (statt alles schrumpfen zu lassen - die Kacheln blieben
        // sonst riesig bzw. wurden mikroskopisch klein).
        let columns = min(3, max(1, totalTiles))
        let rows = max(1, Int(ceil(Double(totalTiles) / Double(columns))))

        let gap: CGFloat = 8
        let margin: CGFloat = 8
        let availableWidth = width - margin * 2 - gap * CGFloat(columns - 1)
        let tileWidth = availableWidth / CGFloat(columns)
        // Kachel-Hoehe: 16:9-Proportion, geklemmt an die je Zeile
        // verfuegbare Hoehe - Kacheln werden dadurch nie riesig, auch bei
        // wenigen Teilnehmern in breiten (Falz-)Flaechen.
        let availableHeight = height - safeTop - safeBottom - margin * 2
        let perRowHeight = max(0, (availableHeight - gap * CGFloat(rows - 1)) / CGFloat(rows))
        let tileHeight = max(60, min(perRowHeight, tileWidth * 0.75))

        // Scroll: Content-Hoehe = Block + Ränder + Safe-Areas. Nur wenn
        // der Block die verfuegbare Hoehe uebersteigt, wird gescrollt.
        let blockHeight = tileHeight * CGFloat(rows) + gap * CGFloat(max(rows - 1, 0))
        let contentHeight = safeTop + margin + blockHeight + margin + safeBottom
        let scrollEnabled = contentHeight > height + 0.5

        guard let hosts = ensureRasterScrollViews() else { return }
        // Signatur erst nach gesicherter Infrastruktur merken - schlaegt
        // ensureRasterScrollViews fehl (Bounds .zero), darf der naechste
        // Durchlauf nicht uebersprungen werden.
        lastRasterLayoutSignature = signature
        hosts.scroll.isHidden = false
        hosts.scroll.isScrollEnabled = scrollEnabled
        hosts.scroll.contentSize = CGSize(width: width, height: max(height, contentHeight))
        hosts.content.frame = CGRect(x: 0, y: 0, width: width, height: max(height, contentHeight))

        let originX = margin
        let originY = safeTop + margin

        clearPlaceholderTiles()

        var index = 0
        var x = originX
        var y = originY

        func place(_ container: UIView) {
            container.layer.cornerRadius = 10
            container.layer.borderWidth = 1.5
            container.layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
            container.frame = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)
            hostTileInRasterScroll(container)
            index += 1
            if index % columns == 0 {
                x = originX
                y += tileHeight + gap
            } else {
                x += tileWidth + gap
            }
        }

        for key in remoteKeys {
            guard let tile = tiles[key] else { continue }
            place(tile.container)
        }
        // Statische Platzhalter-Kacheln fuer Audio-Teilnehmer (ohne
        // Video-Track): Initiale + Name, Mic-Icon (Run-Entscheid 11.09.).
        for participant in audioOnlyParticipants {
            let placeholder = makePlaceholderTile(participant: participant)
            // Run 14.12.: Auch die Platzhalter leben im Scroll-Content
            // (Raster-Host), nicht mehr direkt in tilesContentView.
            placeholderTiles.append(placeholder)
            place(placeholder)
        }
        // Run 14.12.: Eigenansicht als Floating-Overlay UEBER dem Scroll
        // (bleibt beim Scrollen an ihrer Ecke, wie im Fokus-Modus).
        if shouldShowLocalView && !isFoldedPortrait {
            layoutLocalFloating()
        }
        // Run 14.12.: Diagnose-Log nur bei Änderung (Churn-Schutz) - zeigt
        // den Layout-Raum und das Scroll-Verhalten. Falz-Beweis: space
        // "tiles(composite)" + bounds<=455.5 pt im bookFolded (Kacheln
        // innerhalb der linken Haelfte, Chat rechts frei).
        CallDebugLog.log("CallVC", "raster-layout space=\(isFoldedTileSpace ? "tiles(composite)" : "view") "
            + "cols=\(columns) rows=\(rows) tiles=\(totalTiles) "
            + "bounds=\(width)x\(height) safeTop=\(safeTop) safeBottom=\(safeBottom) "
            + "tile=\(tileWidth)x\(tileHeight) scroll=\(scrollEnabled)")
    }

    /// Fokus/Speaker: große Fokus-Kachel + kleine Kacheln unten.
    private func layoutFocus() {
        // Run 05.11.: Versteckte Kacheln (z. B. nach Screenshare-Ende)
        // wieder sichtbar machen.
        for tile in tiles.values { tile.container.isHidden = false }
        let width = tileLayoutBounds.width
        let height = tileLayoutBounds.height
        let safeTop = tileLayoutSafeTop
        let safeBottom = tileLayoutSafeBottom

        let focusKey = resolveFocusKey()
        guard let focusKey, let focusTile = tiles[focusKey] else {
            layoutRaster()
            return
        }

        let stripKeys = tiles.keys
            .filter { $0 != focusKey && tiles[$0]?.roomType != "screen" }
            .sorted()

        focusTile.container.layer.cornerRadius = stripKeys.isEmpty ? 0 : 12
        focusTile.container.layer.borderWidth = 0

        if stripKeys.isEmpty {
            // 1:1: Fokus füllt den gesamten Bildschirm.
            focusTile.container.frame = CGRect(x: 0, y: 0, width: width, height: height)
        } else {
            let tileWidth: CGFloat = 96
            let tileHeight: CGFloat = 136
            let gap: CGFloat = 8
            let controlsHeight: CGFloat = 92
            // Klarer Abstand zwischen der großen Fokus-/Speaker-Kachel und den
            // darunter liegenden Mini-Kacheln (vorher überlappten sie fast).
            let stripSpacing: CGFloat = 24
            let stripTopY = height - safeBottom - controlsHeight - tileHeight - gap
            let focusHeight = max(height * 0.4, min(height * 0.66, stripTopY - safeTop - stripSpacing))
            focusTile.container.frame = CGRect(x: 0, y: safeTop, width: width, height: focusHeight)

            var x: CGFloat = 12
            for key in stripKeys {
                guard let tile = tiles[key] else { continue }
                tile.container.layer.cornerRadius = 10
                tile.container.layer.borderWidth = 1.5
                tile.container.layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
                tile.container.frame = CGRect(
                    x: x,
                    y: stripTopY,
                    width: tileWidth,
                    height: tileHeight
                )
                x += tileWidth + gap
            }
            // Audio-Teilnehmer als Platzhalter IM STRIP (sichtbar in beiden
            // Modi - vorher verschwanden sie beim Fokus-Wechsel, Run-
            // Feedback 11.09.).
            clearPlaceholderTiles()
            for participant in audioOnlyParticipants {
                let placeholder = makePlaceholderTile(participant: participant)
                // Run 27.10.: In den TILE-Container statt in die Call-View -
            // im gefalteten Zustand lag die Call-View UNTER dem (opaquen)
            // Falz-Controller und die Platzhalter waren unsichtbar.
            tilesContentView.insertSubview(placeholder, at: 0)
                placeholderTiles.append(placeholder)
                placeholder.layer.cornerRadius = 10
                placeholder.layer.borderWidth = 1.5
                placeholder.layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
                placeholder.frame = CGRect(
                    x: x,
                    y: stripTopY,
                    width: tileWidth,
                    height: tileHeight
                )
                x += tileWidth + gap
            }
        }
        lastFocusedKey = focusKey
        layoutLocalFloating()
    }

    /// Eigenansicht als kleines Floating-Tile (oben rechts).
    private func layoutLocalFloating() {
        // Run 13.12.: Im gefalteten Hochformat lebt die Eigenansicht in der
        // Control-Haelfte (Position setzt handleFoldedPoseLayout) - hier
        // NICHT ueberschreiben (der Frame wuerde sonst in falschem Space
        // berechnet).
        if isFoldedPortrait { return }
        let size = CGSize(width: 110, height: 160)
        localContainer.layer.cornerRadius = 8
        localContainer.layer.borderWidth = 0
        // Position aus dem TILE-Container ableiten (tileLayoutBounds/
        // tileLayoutSafeTop), nicht aus view.bounds. Im bookFolded-Pose
        // lebt die Eigenansicht in tilesContentView (Halb-Breite minus
        // Band) - der view.bounds-basierte Frame lag bei x=825 VOLLIG
        // ausserhalb des 455-pt-Containers (Log evnuaabflo:
        // local=(825,16,110,160) bei tilesFrame 455 pt breit). Im flachen
        // Modus ist tileLayoutBounds == view.bounds - dort aendert sich
        // nichts.
        let bounds = tileLayoutBounds
        localContainer.frame = CGRect(
            x: bounds.width - size.width - 16,
            y: tileLayoutSafeTop + 16,
            width: size.width,
            height: size.height
        )
        // Run 13.12.: Die Kachel-Container leben jetzt in tilesContentView
        // (Z-Order nach der Eigenansicht) - im Fokus-Layout muss die
        // Eigenansicht VOR der Vollbild-Fokus-Kachel bleiben.
        if localContainer.superview === tilesContentView {
            tilesContentView.bringSubviewToFront(localContainer)
        }
    }

    /// Vorrang: Screen-Share > aktiver Sprecher > manueller Fokus > zuletzt
    /// fokussierte Kachel > erste Kachel.
    private func resolveFocusKey() -> String? {
        if let screenKey = tiles.keys.sorted().first(where: { tiles[$0]?.roomType == "screen" }) {
            return screenKey
        }
        if let speaker = speakerFocusKey, tiles[speaker] != nil {
            return speaker
        }
        if let manual = manualFocusKey, tiles[manual] != nil {
            return manual
        }
        if let last = lastFocusedKey, tiles[last] != nil {
            return last
        }
        return tiles.keys.sorted().first
    }

    private static func key(session: String, roomType: String) -> String {
        "\(session)|\(roomType)"
    }

    private func setupControls() {
        // Run 14.12. (Feedback Build 202612132023, Screenshot 2): Die
        // halbtransparenten Einzel-Buttons waren ueber hellem Screenshare-
        // Content kaum erkennbar. Ersetzt durch eine kompakte, OPAKE
        // schwebende Button-Bar knapp ueber dem unteren Rand (minimale
        // Distanz). Die bestehenden Buttons (Icons, Actions, State-Setter
        // in toggleMute/toggleVideo/toggleSpeaker) werden unveraendert in
        // den Stack der Bar uebernommen - keine Doppel-Buttons.
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .equalSpacing
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false

        let bar = UIView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        // Opaquer dunkler Grund (alpha 0.92) - der Inhalt hinter der Bar
        // (heller Screenshare) bleibt ohne Einfluss auf die Erkennbarkeit.
        bar.backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        bar.layer.cornerRadius = 28
        bar.layer.shadowColor = UIColor.black.cgColor
        bar.layer.shadowOpacity = 0.35
        bar.layer.shadowRadius = 8
        bar.layer.shadowOffset = CGSize(width: 0, height: 3)
        bar.addSubview(stack)
        chromeContentView.addSubview(bar)
        controlBar = bar
        // Run 14.12.: Abstand je Pose - flach 12 pt ueber dem unteren Rand,
        // im Falz 8 pt innerhalb der Control-Flaeche (Konstante wird in
        // handleFoldedStatePfad/Teardown gesetzt, NICHT im Layout-Pass).
        controlBarBottomConstraint = bar.bottomAnchor.constraint(
            equalTo: chromeContentView.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            // Bar-Breite intrinsisch (5 Buttons je 56 pt + Spacing), zentriert.
            bar.centerXAnchor.constraint(equalTo: chromeContentView.centerXAnchor),
            controlBarBottomConstraint!
        ])

        muteButton = controlButton(systemName: "mic.fill", action: #selector(toggleMute))
        videoButton = controlButton(systemName: "video.slash.fill", action: #selector(toggleVideo))
        speakerButton = controlButton(systemName: "speaker.wave.2.fill", action: #selector(toggleSpeaker))
        hangupButton = controlButton(systemName: "phone.down.fill", tint: .systemRed, action: #selector(hangup))
        let moreButton = moreMenuButton()

        // Kern-Buttons + "…"-Menü (Layout/Chat) in EINER Reihe; Kamera-Wechsel
        // liegt in der Eigenansicht. So bleiben Mute UND Auflegen sichtbar.
        stack.addArrangedSubview(muteButton!)
        stack.addArrangedSubview(videoButton!)
        stack.addArrangedSubview(speakerButton!)
        stack.addArrangedSubview(moreButton)
        stack.addArrangedSubview(hangupButton!)
    }

    /// "…"-Menü (Layout-Toggle + Chat) als Button in der unteren Leiste.
    private func moreMenuButton() -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.tintColor = .white
        button.backgroundColor = UIColor.white.withAlphaComponent(0.15)
        button.layer.cornerRadius = 28
        button.widthAnchor.constraint(equalToConstant: 56).isActive = true
        button.heightAnchor.constraint(equalToConstant: 56).isActive = true

        let layoutAction = UIAction(
            title: NSLocalizedString("_link_call_toggle_layout_", comment: ""),
            image: UIImage(systemName: layoutMode == .raster ? "square.grid.2x2" : "person.crop.rectangle")
        ) { [weak self] _ in self?.toggleLayout() }
        let chatAction = UIAction(
            title: NSLocalizedString("_link_call_chat_", comment: ""),
            image: UIImage(systemName: "bubble.left.and.bubble.right.fill")
        ) { [weak self] _ in self?.openChat() }
        button.menu = UIMenu(options: .displayInline, children: [layoutAction, chatAction])
        button.showsMenuAsPrimaryAction = true
        return button
    }

    private var muteButton: UIButton?
    private var videoButton: UIButton?
    private var speakerButton: UIButton?
    private var switchCameraButton: UIButton?
    private var hangupButton: UIButton?
    // Run 14.12.: Opaque schwebende Button-Bar (s. setupControls) + der
    // Bottom-Abstand-Constraint, dessen Konstante je Pose umgeschaltet
    // wird (flach 12 pt / Falz 8 pt) - ohne Layout-Pass-Mutation, nur in
    // den Posen-/Teardown-Pfaeden.
    private var controlBar: UIView?
    private var controlBarBottomConstraint: NSLayoutConstraint?

    /// Run 14.12.: Bar-Abstand an die Pose anpassen (Dedupe: nur bei
    /// echter Aenderung, setConstant wuerde sonst jeden Durchlauf dirty
    /// machen - Crash-Geschichte Layout-Churn).
    private func applyControlBarSpacing(folded: Bool) {
        let target: CGFloat = folded ? -8 : -12
        guard let constraint = controlBarBottomConstraint, constraint.constant != target else { return }
        constraint.constant = target
    }

    private func controlButton(systemName: String, tint: UIColor = .white, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: systemName), for: .normal)
        button.tintColor = tint
        button.backgroundColor = UIColor.white.withAlphaComponent(0.15)
        button.layer.cornerRadius = 28
        button.widthAnchor.constraint(equalToConstant: 56).isActive = true
        button.heightAnchor.constraint(equalToConstant: 56).isActive = true
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    @objc private func toggleMute() {
        isMuted.toggle()
        session?.setMuted(isMuted)
        muteButton?.setImage(UIImage(systemName: isMuted ? "mic.slash.fill" : "mic.fill"), for: .normal)
        CallDebugLog.log("CallVC", "mute \(isMuted ? "on" : "off")")
    }

    @objc private func toggleVideo() {
        isVideoOn.toggle()
        session?.setVideoEnabled(isVideoOn)
        videoButton?.setImage(UIImage(systemName: isVideoOn ? "video.fill" : "video.slash.fill"), for: .normal)
        switchCameraButton?.isHidden = !isVideoOn
        // Run 13.12. (Churn-Fix): layoutTiles läuft nicht mehr in jedem
        // Layout-Durchlauf (Signature-Guard) - der Video-Toggle muss die
        // Eigenansicht-Sichtbarkeit (shouldShowLocalView) daher selbst
        // anstoßen statt auf den nächsten (evtl. nie kommenden) Durchlauf
        // zu warten.
        layoutTiles()
        CallDebugLog.log("CallVC", "video \(isVideoOn ? "on" : "off")")
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // Run 25.10.: Kamera-Rotation folgt der Display-Orientierung -
        // feuert verlaesslich nach Rotation UND Faltwechseln auf dem Duo
        // (das UIDevice-Notification-Race ist damit entschärft).
        session?.updateVideoOrientation()
    }

    @objc private func switchCamera() {
        session?.switchCamera()
        // Run 13.12.: Schoenspiegel der Eigenansicht an die neue
        // Kameraposition anpassen (Front gespiegelt, Rueck ungespiegelt).
        updateLocalPreviewMirroring()
        CallDebugLog.log("CallVC", "switch camera")
    }

    @objc private func toggleLayout() {
        layoutMode = (layoutMode == .raster) ? .focus : .raster
        CallDebugLog.log("CallVC", "layout \(layoutMode == .raster ? "raster" : "focus")")
        layoutTiles()
    }

    @objc private func toggleSpeaker() {
        isSpeakerOn.toggle()
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.lockForConfiguration()
        do {
            try audioSession.setCategory(.playAndRecord, with: [.allowBluetooth, .allowBluetoothA2DP])
            // Talk-Standard: Hörmuschel = voiceChat, Lautsprecher = videoChat.
            try audioSession.setMode(isSpeakerOn ? .videoChat : .voiceChat)
            try audioSession.setActive(true)
            try audioSession.overrideOutputAudioPort(isSpeakerOn ? .speaker : .none)
            // Run 04.10.: Manual-Audio - Unit nach dem Routenwechsel offen halten.
            audioSession.isAudioEnabled = true
        } catch {
            CallDebugLog.log("CallVC", "audio route error \(error.localizedDescription)")
        }
        audioSession.unlockForConfiguration()
        speakerButton?.setImage(UIImage(systemName: isSpeakerOn ? "speaker.wave.3.fill" : "speaker.fill"), for: .normal)
        CallDebugLog.log("CallVC", "speaker \(isSpeakerOn ? "on" : "off")")
    }

    /// Hands the running call over to the shared manager and opens the chat.
    @objc private func openChat() {
        guard let session else { return }
        LinkVoIPManager.shared.takeOverCall(session, token: token, title: title_, withVideo: isVideoOn)
        NotificationCenter.default.post(name: .openLinkRoom, object: ["token": token, "title": title_])
        dismiss(animated: true)
    }

    @objc private func hangup() {
        session?.hangup()
    }

    @objc private func externalEnd() {
        session?.hangup()
    }

    private func closeCallUI() {
        guard !isBeingDismissed else { return }
        NotificationCenter.default.post(name: .linkCallUIClose, object: nil)
        dismiss(animated: true)
    }

    // MARK: - CallSessionCallbacks

    /// Run 13.12. (Feedback Build 202612131300): Lokale Eigenansicht
    /// horizontal spiegeln (Schoenspiegel, talk-web/FaceTime-Konvention).
    /// Der Wire-Stream ist seit dem Entspiegeln in WebRtcClient
    /// (applyCaptureRotation) ungespiegelt - ohne Flip wirkte das
    /// Selbstbild fuer den Nutzer seitenverkehrt. Die Transform greift
    /// NUR an der lokalen Wiedergabe (localView rendert den eigenen
    /// Track) und NUR bei Frontkamera; Remote-Kacheln bleiben
    /// unberuehrt (deren Zoom-Transform ist an tile.videoView, nicht
    /// an localView). Zustand via CallSession.isUsingFrontCamera
    /// (Poll nach Setup/Kamera-Wechsel - der Kamera-Tausch ist ein
    /// expliziter Nutzer-Tap, kein Hintergrund-Ereignis).
    private func updateLocalPreviewMirroring() {
        let mirrored = session?.isUsingFrontCamera ?? true
        localView.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    func onVideoPermissionDenied() {
        DispatchQueue.main.async {
            self.videoButton?.setImage(UIImage(systemName: "video.slash.fill"), for: .normal)
            self.infoLabel.text = NSLocalizedString("_link_camera_denied_", comment: "")
        }
    }

    func onLocalVideo(track: RTCVideoTrack) {
        DispatchQueue.main.async {
            self.localTrack = track
            if !self.isVideoOn {
                track.isEnabled = false
            } else {
                track.add(self.localView)
                self.switchCameraButton?.isHidden = false
            }
            // Run 13.12.: Schoenspiegel der Eigenansicht initial setzen
            // (Frontkamera) bzw. zuruecksetzen (Rueckkamera).
            self.updateLocalPreviewMirroring()
            // Eigenansicht einblenden, sobald der lokale Track da ist: Der
            // erste layoutTiles()-Durchlauf lief noch mit localTrack == nil
            // (Track wird lazy erst nach dem Publisher-Handshake erzeugt)
            // und hatte die Eigenansicht deshalb versteckt.
            self.layoutTiles()
        }
    }

    func onRemoteVideo(session: String, roomType: String, track: RTCVideoTrack) {
        DispatchQueue.main.async {
            let key = Self.key(session: session, roomType: roomType)
            let tile: StreamTile
            if let existing = self.tiles[key] {
                tile = existing
            } else {
                tile = StreamTile(session: session, roomType: roomType)
                let tap = UITapGestureRecognizer(target: self, action: #selector(self.tileTapped(_:)))
                tile.container.addGestureRecognizer(tap)
                tile.container.isUserInteractionEnabled = true
                self.tiles[key] = tile
                self.view.insertSubview(tile.container, at: 0)
            }
            tile.track = track
            track.add(tile.videoView)
            // Overlay-Identitaet (Avatar + Name): nickChanged-Signaling hat
            // Vorrang, sonst Teilnehmer-Poll.
            var names = Dictionary(uniqueKeysWithValues: self.callParticipants.map { ($0.sessionId, $0.displayName) })
            for (session2, nick) in self.sessionNames {
                names[session2] = nick
            }
            // Run 25.09.: Unbekannter Name -> den zuletzt bekannten der
            // Kachel behalten (kein "?"-Rueckschritt beim Re-Offer).
            let name = names[session] ?? tile.currentName
            // Run 05.10. (Diagnose): aufgeloesten Namen + Quelle loggen.
            CallDebugLog.log("CallVC", "tile \(key.prefix(14)) name='\(name.prefix(24))' poll=\(names[session] != nil) nick=\(self.sessionNames[session] != nil)")
            if name.isEmpty {
                CallDebugLog.log("CallVC", "remote tile \(key.prefix(14)) name unknown - identity kept")
            }
            let initials = name.split(separator: " ").prefix(2)
                .compactMap { $0.first.map(String.init) }
                .joined()
            tile.setOverlayIdentity(initials: initials.isEmpty ? "?" : initials,
                                    name: name)
            // Run 25.09.: Video aus/stumm -> Overlay bleibt stehen; Server-
            // Avatar nachladen (1:1 wie die Raumliste).
            tile.isVideoMuted = !track.isEnabled
            let userId = self.participantUserId(forSession: session)
            self.ensureAvatar(forUserId: userId) { [weak tile] image in
                tile?.setAvatarImage(image)
            }
            tile.showOverlay()
            CallDebugLog.log("CallVC", "remote tile added \(key.prefix(14))")
            self.attachNameLabel(to: tile.container, name: name)
            self.layoutTiles()
        }
    }

    func onRemoteVideoMuted(session: String, roomType: String, muted: Bool) {
        DispatchQueue.main.async {
            let key = Self.key(session: session, roomType: roomType)
            guard let tile = self.tiles[key] else { return }
            // Run 25.09.: Mute-Zustand merken - bei stumm/aus darf der
            // 10-s-Fallback das Avatar-Overlay nicht ausblenden.
            tile.isVideoMuted = muted
            if muted {
                tile.showOverlay()
            } else {
                tile.hideOverlayIfRendering()
            }
        }
    }

    /// Run 04.12.: Mikrofon-Zustand einer Remote-Session auf die Kachel
    /// durchreichen - Mic-Slash unten rechts. Bei Entfernen der Kachel
    /// (onRemoteVideoRemoved/onScreenShareEnded) faellt der Indikator mit
    /// dem Container weg - kein Ghost-Icon.
    func onRemoteAudioMuted(session: String, roomType: String, muted: Bool) {
        DispatchQueue.main.async {
            // Run 05.12. (Diagnose Build 202612041956): Bisher gab es hier
            // KEINEN Log - unklar blieb, ob tiles[key] matcht oder leer
            // ist. Key-Berechnung VOR dem Setzen loggen (tileFound), nach
            // dem Setzen den Resultatszustand.
            let key = Self.key(session: session, roomType: roomType)
            let tileFound = self.tiles[key] != nil
            CallDebugLog.log("CallVC", "mic-cb session=\(session.prefix(10)) roomType=\(roomType) muted=\(muted) tileFound=\(tileFound) key=\(key.prefix(16))")
            self.tiles[key]?.isAudioMuted = muted
            if tileFound, let tile = self.tiles[key] {
                CallDebugLog.log("CallVC", "mic-cb applied session=\(session.prefix(10)) isAudioMuted=\(tile.isAudioMuted)")
            }
        }
    }

    func onRemoteIceStateChanged(session: String, roomType: String, connected: Bool) {
        DispatchQueue.main.async {
            guard roomType == "video" else { return }
            let key = Self.key(session: session, roomType: roomType)
            guard let tile = self.tiles[key] else { return }
            if connected {
                tile.hideOverlayIfRendering()
            } else {
                tile.showOverlay()
            }
        }
    }

    func onScreenShareEnded(session: String, roomType: String) {
        DispatchQueue.main.async {
            let key = Self.key(session: session, roomType: roomType)
            guard let tile = self.tiles.removeValue(forKey: key) else { return }
            CallDebugLog.log("CallVC", "remote tile removed (unshareScreen) \(key.prefix(14))")
            // Run 13.12.: Zoom-/Pan-Zustand der Kachel verwerfen (Reset bei
            // Screen-Ende) - eine neue Share-Kachel startet bei 1x zentriert.
            self.shareZoomScales[key] = nil
            self.shareZoomOffsets[key] = nil
            self.sharePanBaseOffsets[key] = nil
            tile.container.removeFromSuperview()
            self.layoutTiles()
        }
    }

    func onSessionNick(session: String, name: String) {
        DispatchQueue.main.async {
            // Session->Name AUS DEM SIGNALING (sofort statt 10s-Poll);
            // behebt die "?"-Kreise bei Eigen-Test-Sessions (Run 12.09.).
            // Run 04.10.: Gelöschter-Benutzer-Namen ignorieren (Geister).
            // Run 05.10. (Diagnose): empfangenen Namen loggen - der String
            // "Gelöschter Benutzer" war im Log nicht auffindbar.
            CallDebugLog.log("CallVC", "nick from=\(session.prefix(8)) name='\(name.prefix(24))'")
            guard !Self.isDeletedUserName(name) else {
                CallDebugLog.log("CallVC", "nick SUPPRESSED (deleted user name) from=\(session.prefix(8))")
                return
            }
            let changed = self.sessionNames[session] != name
            self.sessionNames[session] = name
            guard changed else { return }
            self.updateTileNameLabels()
            for roomType in ["video", "screen"] {
                guard let tile = self.tiles[Self.key(session: session, roomType: roomType)] else { continue }
                let initials = name.split(separator: " ").prefix(2)
                    .compactMap { $0.first.map(String.init) }
                    .joined()
                tile.setOverlayIdentity(initials: initials.isEmpty ? "?" : initials,
                                        name: name)
                if let label = tile.container.viewWithTag(4711) as? UILabel {
                    label.text = name
                }
            }
        }
    }

    func onRemoteVideoRemoved(session: String, roomType: String) {
        DispatchQueue.main.async {
            let key = Self.key(session: session, roomType: roomType)
            self.tiles.removeValue(forKey: key)?.container.removeFromSuperview()
            if self.manualFocusKey == key { self.manualFocusKey = nil }
            if self.speakerFocusKey == key { self.speakerFocusKey = nil }
            if self.lastFocusedKey == key { self.lastFocusedKey = nil }
            CallDebugLog.log("CallVC", "remote tile removed \(key.prefix(14))")
            self.layoutTiles()
        }
    }

    func onActiveSpeaker(session: String, roomType: String) {
        DispatchQueue.main.async {
            self.speakerFocusKey = Self.key(session: session, roomType: roomType)
            self.layoutTiles()
        }
    }

    @objc private func tileTapped(_ gesture: UITapGestureRecognizer) {
        guard let container = gesture.view,
              let tile = self.tiles.values.first(where: { $0.container === container }) else { return }
        let key = Self.key(session: tile.session, roomType: tile.roomType)
        manualFocusKey = key
        CallDebugLog.log("CallVC", "manual focus \(key.prefix(14))")
        layoutTiles()
    }

    func onEnded() {
        DispatchQueue.main.async {
            self.closeCallUI()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        participantRefreshTimer?.invalidate()
        participantRefreshTimer = nil
        UIApplication.shared.isIdleTimerDisabled = false
        // Safety net: never leave the call audio session active.
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.lockForConfiguration()
        try? audioSession.setActive(false)
        audioSession.unlockForConfiguration()
    }
}

/// Run 04.12.: Clamp-Helfer fuer den Mini-Kachel-Scale (0.5...1.25 des
/// Default-Maßes) - als CGFloat-Extension, damit ihn die Gesture-Handler
/// direkt auf Skalarwerten nutzen koennen.
private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
