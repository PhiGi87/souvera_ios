// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// Run 25.10. (Geknicktes Call-Erlebnis): Posen-Verwaltung um die Falz.
//
// Run 27.10. (DOKUMENTIERTE ABWEICHUNG von der System-Container-Präferenz):
// Die erste Implementierung nutzte UIArrangementViewController (Apple,
// iOS 27.1, Overlay-Arrangement). In DREI unabhängigen Crash-Logs warf
// sein SwiftUI-Hosting-Interna beim Umhängen unserer Container eine
// Auto-Layout-Exception (SIGABRT in -[UIView _postMovedFromSuperview:] /
// _addChildViewController-Hierarchie-Check), und die Slot-Platzierung
// ergab einen schwarzen Screen mit geklemmten Controls. Der Container
// ist nicht mit unserem Content kombinierbar (RTC-Video-Views + SwiftUI-
// Chat-Host, frame-basierte Flat-Mode-Pflege). Daher verwaltet dieser
// Controller die Posen jetzt selbst mit expliziten Frames - plain UIKit,
// keine Constraints an den umgehängten Containern selbst, kein fremdes
// Container-Interna-Layout. Die Posen-Matrix folgt weiterhin Apples
// UIOverlayArrangement-Spezifikation (developer.apple.com/documentation/
// uikit/uioverlayarrangement-swift.struct):
// - Geknickt hochkant (Tent): Secondary/Video OBEN, Primary/Controls UNTEN
// - Geknickt quer (Buch):    Secondary/Call LEADING, Primary/Chat TRAILING

import UIKit

/// Dünner Host-VC fuer eine umgezogene Container-View.
final class CallPartHostViewController: UIViewController {
    private var contentView: UIView?

    init(contentView: UIView) {
        self.contentView = contentView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() { view = contentView ?? UIView() }

    /// Nimmt die Container-View auf (Re-Parenting beim Posen-Wechsel).
    func setContent(_ newContent: UIView) {
        contentView = newContent
        if isViewLoaded { view = newContent }
    }
}

/// Posen des geknickten Call-Erlebnisses (dateibweit, damit Referenzen
/// ohne Availability-Erboundsicht moeglich sind).
enum FoldedCallPose {
    case portraitFolded
    case bookFolded
}

@available(iOS 27.1, *)
protocol CallFoldedArranging: AnyObject {
    func apply(pose: FoldedCallPose)
    var currentPose: FoldedCallPose? { get }
}

@available(iOS 27.1, *)
final class CallFoldedArrangementController: UIViewController, CallFoldedArranging {

    private(set) var currentPose: FoldedCallPose?

    private let tilesContentView: UIView
    private let chromeContentView: UIView
    private let chatContentView: UIView
    /// Composite der Buech-Haelfte: Video oben, Controls darunter.
    private let composite = UIView()

    /// Self-View-Container wird im geknickten Hochformat von der Control-
    /// Hälfte gehalten (Nutzer-Entscheidung) - der Call-Owner benachrichtigt.
    var onSelfViewToChrome: () -> Void = {}
    /// Rueckweg - im Buch-Modus gehoert die Eigenansicht zur Video-Seite.
    var onSelfViewToTiles: () -> Void = {}
    /// Run 27.10.: Nach JEDEM Posen-Layout (synchron, frische Frames) -
    /// der Owner positioniert die Eigenansicht und layoutet die Kacheln
    /// mit den ENDGUELTIGEN Container-Bounds (keine stale Bounds mehr,
    /// kein async-Timing).
    var onPoseLayout: () -> Void = {}

    init(tilesContentView: UIView,
         chromeContentView: UIView,
         chatContentView: UIView,
         onSelfViewToChrome: @escaping () -> Void,
         onSelfViewToTiles: @escaping () -> Void) {
        self.tilesContentView = tilesContentView
        self.chromeContentView = chromeContentView
        self.chatContentView = chatContentView
        self.onSelfViewToChrome = onSelfViewToChrome
        self.onSelfViewToTiles = onSelfViewToTiles
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        composite.backgroundColor = .black
    }

    /// Run 13.12. (Crash-Fix, Build 202612131300): Pending-Merker des
    /// verzoegerten Posen-Layouts (zugleich Dedup - maximal eine geplante
    /// Ausfuehrung).
    private var pendingPoseLayout = false

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Run 13.12. (Crash-Fix, Build 202612131300, Crash-Report SIGABRT
        // place() im Layout-Pass): Auch dieser Pfad lief synchron
        // viewDidLayoutSubviews -> layoutForCurrentPose -> place() - Re-
        // Parenting und layoutIfNeeded mitten im aktiven Layout-Durchlauf
        // (gleiche UIKit-Abort-Bedingung wie beim Owner). Das Posen-Layout
        // laeuft daher ebenfalls erst im naechsten Main-Runloop; dort ist
        // kein Layout-Pass aktiv. Stale Bounds sind ausgeschlossen:
        // layoutForCurrentPose liest view.bounds und die Falz-Region ERST
        // im Dispatch-Zeitpunkt. Der Merker-Skip (lastPoseName/lastBand/
        // lastLayoutBounds) macht den verzoegerten Durchlauf bei
        // unveraenderter Geometrie zum No-op; isPerformingPoseLayout
        // bleibt das Re-Entrancy-Sicherheitsnetz (view.layoutIfNeeded()
        // kann synchron viewDidLayoutSubviews ausloesen, das plant dann
        // nur noch den naechsten verzoegerten Durchlauf).
        if !pendingPoseLayout {
            pendingPoseLayout = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingPoseLayout = false
                self.layoutForCurrentPose()
            }
        }
    }

    /// Wendet die Platzierung fuer die Pose an. Run 13.12. (Churn-Fix,
    /// Log evnuaabflo): apply mit GLEICHER Pose und GLEICHER Band-Geometrie
    /// ist ein No-op (Merker lastPoseName/lastBand) - kein Selbst-View-
    /// Umhaengen, kein layoutForCurrentPose, kein Log. Vorher lief bei
    /// jedem Besitz-Durchlauf die volle Kette und fuetterte den
    /// ~400-ms-Layout-Loop ("gesamte App stuerzt ab beim oefteren Drehen").
    /// Nur der Selbst-View-Callback ist an einen echten Posen-WECHSEL
    /// gebunden; eine veraenderte Band-Geometrie bei gleicher Pose läuft
    /// ueber layoutForCurrentPose (dessen Merker die veraenderte Geometrie
    /// erzwingt), ohne die Eigenansicht umzuhaengen.
    /// Run 13.12. (Crash-Fix, Build 202612131300): Aufgerufen wird apply
    /// NUR NOCH aus dem verzoegerten Kontext (applyFoldedStateIfNeeded im
    /// Main-Runloop-Dispatch) - nie mehr synchron aus dem Layout-Pass.
    func apply(pose: FoldedCallPose) {
        let band = divisionBand(vertical: pose == .bookFolded)
        if pose == currentPose, band == lastBand, view.bounds == lastLayoutBounds {
            return
        }
        let poseChanged = pose != currentPose
        currentPose = pose
        let poseName = pose == .portraitFolded ? "portraitFolded" : "bookFolded"
        if poseChanged {
            CallDebugLog.log("Fold", "apply \(poseName)")
            switch pose {
            case .portraitFolded:
                onSelfViewToChrome()
            case .bookFolded:
                onSelfViewToTiles()
            }
        }
        layoutForCurrentPose()
    }

    // MARK: - Geometrie

    // Run 13.12. (Churn-Fix): Merker des zuletzt VERBINDLICH angelegten
    // Posen-Layouts. layoutForCurrentPose bricht ab, wenn Pose, Band und
    // Bounds unveraendert sind - Frames muessen dann bereits stimmen (sie
    // werden nur hier gesetzt; der Flat-Teardown ist ein Wechsel zurueck
    // und baut das Arrangement eh ab).
    private var lastPoseName: String?
    private var lastBand = CGRect.zero
    private var lastLayoutBounds = CGRect.zero
    /// Re-Entrancy-Guard: view.layoutIfNeeded() im Layout-Durchlauf kann
    /// synchron viewDidLayoutSubviews (und damit layoutForCurrentPose
    /// rekursiv) ausloesen - der Merker-Skip fängt das ab, das Flag ist
    /// das Sicherheitsnetz darunter.
    private var isPerformingPoseLayout = false

    private func place(_ subview: UIView, in parent: UIView) {
        // Run 14.12. (Crash-Fix, Build 202612131613): Hierarchie-Zyklen sind
        // unrepairable - parent darf weder die subview selbst sein noch IN ihr
        // liegen (sonst Abort im addSubview). In dem Fall kontrolliert
        // abbrechen statt UIKit-Assertion.
        guard subview !== parent, !parent.isDescendant(of: subview) else {
            CallDebugLog.log("Fold", "place() verweigert (Zyklus): "
                                 + String(describing: type(of: subview)))
            return
        }
        // Run 13.12. (Crash-Fix defensiv, Build 202612131300, Crash-Report
        // SIGABRT place() im Layout-Pass): VOR dem Re-Parenting verwaiste
        // Constraints deaktivieren - Constraints, die subview mit seiner
        // ALTEN Superview verbinden (z. B. die Flat-Pins aus
        // pinFlatCallContainers), wuerden beim Umhaengen in der Layout-
        // Engine Constraint-Assertions ausloesen. NSLayoutConstraint-
        // Semantik: Constraints liegen beim naechstgelegenen gemeinsamen
        // Vorfahren - Querverweise subview->AlteSuperview in deren
        // .constraints, die inverse Richtung in subview.constraints. Beide
        // Seiten werden deaktiviert (isActive = false entfernt die
        // installierte Constraint zuverlaessig).
        if let oldSuperview = subview.superview, oldSuperview !== parent {
            for constraint in subview.constraints + oldSuperview.constraints
            where (constraint.firstItem as? UIView === subview
                   && constraint.secondItem as? UIView === oldSuperview)
                || (constraint.firstItem as? UIView === oldSuperview
                    && constraint.secondItem as? UIView === subview) {
                constraint.isActive = false
            }
        }
        if subview.superview !== parent {
            // Run 14.12.: Explizites Entfernen vor dem Umhaengen -
            // haengt die View aus der alten Hierarchie aus, BEVOR sie in
            // die neue eingehaengt wird (eindeutige Reihenfolge: Constraints
            // weg -> Superview weg -> dran).
            subview.removeFromSuperview()
            parent.addSubview(subview)
        }
        // Run 13.12. (Fix "bookFolded: ZERO-Frames", Build 202612051402,
        // Log evnuaabflo): Der Flat-Teardown (pinFlatCallContainers im
        // Call-VC) pinnt tiles/chrome mit NSLayoutConstraint und schaltet
        // translatesAutoresizingMaskIntoConstraints auf false. Nach dem
        // Re-Parenting in den Falz-Container sind diese Constraints
        // verwaist, aber Auto Layout "verwaltet" die Container wegen
        // translates=false weiter - jeder Layout-Durchlauf (auch der
        // eigene view.layoutIfNeeded() unten im layoutForCurrentPose!)
        // rechnete die manuell gesetzten Frames sofort auf .zero bzw.
        // Degenerates zurueck (tilesFrame=(0,0,0,0), chromeFrame=(0,0,32,0))
        // und die linke Haelfte blieb schwarz. Der Falz-Modus ist
        // Frame-basiert (dokumentierte Abweichung, Kopf-Kommentar): die
        // Container werden hier explizit wieder auf Frame-/Autoresizing-
        // Verwaltung (true) gestellt, solange sie im Falz leben.
        if !subview.translatesAutoresizingMaskIntoConstraints {
            subview.translatesAutoresizingMaskIntoConstraints = true
        }
    }

    /// Falz-Band in View-Koordinaten. Run 27.10.: Explizit nach AKTIVER
    /// Division-Region filtern (Apples Query kann inaktive Regionen
    /// liefern - vgl. SouveraFoldSupport) und degenerierte Frames
    /// verwerfen; ohne verlaessliche Falz dient eine synthetische
    /// Halbierung als Fallback.
    private func divisionBand(vertical: Bool) -> CGRect {
        let bounds = view.bounds
        if #available(iOS 27.1, *) {
            let regions = view.reservedRegions(kind: .division)
            if let frame = regions.first(where: { $0.isActive })?.frame {
                let isVerticalBand = frame.height > frame.width
                if isVerticalBand == vertical {
                    let plausible = vertical
                        ? frame.minX > 0 && frame.maxX < bounds.width * 0.95
                        : frame.minY > 0 && frame.maxY < bounds.height * 0.95
                    if plausible { return frame }
                }
            }
        }
        return vertical
            ? CGRect(x: bounds.midX - 12, y: 0, width: 24, height: bounds.height)
            : CGRect(x: 0, y: bounds.midY - 12, width: bounds.width, height: 24)
    }

    private func layoutForCurrentPose() {
        guard let pose = currentPose else { return }
        // Run 13.12. (Churn-Fix): Re-Entrancy-Schutz - layoutIfNeeded()
        // unten kann synchron viewDidLayoutSubviews ausloesen; ohne Guard
        // lief der Durchlauf in sich selbst (Teil des ~400-ms-Loops).
        guard !isPerformingPoseLayout else { return }
        // Run 27.10. (Fix "schwarzer Screen beim Drehen/Knicken"): Ein
        // verzoegerter Layout-Durchlauf nach dem Teardown darf die Container
        // NICHT mehr aus der Call-View in die abgetrennte Hierarchie
        // zurueckholen.
        guard view.window != nil, view.superview != nil else { return }
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let band = divisionBand(vertical: pose == .bookFolded)
        // Run 13.12. (Churn-Fix, Log evnuaabflo): Gleiche Pose + gleiches
        // Band + gleiche Bounds = bereits verbindlich angelegt - Frames
        // muessen stimmen, also KEIN setFrame, KEIN layoutIfNeeded, KEIN
        // onPoseLayout. Genau diese Wiederholung war der Loop: jeder
        // Durchlauf loeste den naechsten aus (PoseLayout-Detail alle
        // ~400 ms bis 12:18:20+ ohne Ende).
        let poseName = pose == .portraitFolded ? "portraitFolded" : "bookFolded"
        if poseName == lastPoseName, band == lastBand, bounds == lastLayoutBounds {
            return
        }
        isPerformingPoseLayout = true
        defer { isPerformingPoseLayout = false }
        lastPoseName = poseName
        lastBand = band
        lastLayoutBounds = bounds
        // Run 13.12.: Das je Pose VERWENDETE Band ist oben berechnet - das
        // fold-frames-Log zeigt genau diese Geometrie.
        switch pose {
        case .portraitFolded:
            // Tent-Falte (horizontales Band): Video oben, Controls unten.
            place(tilesContentView, in: view)
            place(chromeContentView, in: view)
            if chatContentView.superview !== nil { chatContentView.removeFromSuperview() }
            if composite.superview !== nil { composite.removeFromSuperview() }
            tilesContentView.frame = CGRect(x: 0, y: 0,
                                            width: bounds.width,
                                            height: max(0, band.minY))
            chromeContentView.frame = CGRect(x: 0, y: band.maxY,
                                             width: bounds.width,
                                             height: max(0, bounds.height - band.maxY))
        case .bookFolded:
            // Buch-Falte (vertikales Band): Call-Composite links (minus
            // Band), Chat rechts.
            place(tilesContentView, in: composite)
            place(chromeContentView, in: composite)
            place(composite, in: view)
            place(chatContentView, in: view)
            let leftWidth = max(0, band.minX)
            let rightWidth = max(0, bounds.width - band.maxX)
            composite.frame = CGRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
            chatContentView.frame = CGRect(x: band.maxX, y: 0,
                                           width: rightWidth, height: bounds.height)
            // Innerhalb des Composites: Video oben (65 %), Controls unten.
            let videoHeight = max(0, composite.bounds.height * 0.65)
            tilesContentView.frame = CGRect(x: 0, y: 0,
                                            width: leftWidth, height: videoHeight)
            chromeContentView.frame = CGRect(x: 0, y: videoHeight,
                                             width: leftWidth,
                                             height: max(0, composite.bounds.height - videoHeight))
        }
        // Run 13.12. (Diagnose, Log evnuaabflo): fold-frames VOR dem
        // erzwungenen Layout - so zeigt der Log direkt die berechnete
        // Geometrie je Pose. Da der Gesamtdurchlauf oben nur bei echter
        // Geometrie-Aenderung laeuft, erscheint der Log nur je Aenderung
        // (kein Spam mehr).
        CallDebugLog.log("Fold", "fold-frames pose=\(poseName) band=\(band) "
                              + "tiles=\(tilesContentView.frame) chrome=\(chromeContentView.frame) "
                              + "chat=\(chatContentView.frame) composite=\(composite.frame)")
        // Run 05.12. (Fix "halber Screen schwarz beim Drehen", Build
        // 202612041956): Die Container-Frames muessen FINAL sein, BEVOR
        // onPoseLayout die Kacheln platziert - ohne erzwungenen Layout-
        // Durchlauf las der Owner (handleFoldedPoseLayout/layoutTiles)
        // stale bzw. .zero Bounds und die Landscape-Haelfte blieb schwarz.
        // Run 13.12.: Zusaetzlich layoutIfNeeded auf den HOST-Views - der
        // Root ist nach reinen Frame-Zuweisungen ggf. "clean" und wuerde
        // den Subbaum nicht verbindlich durchrechnen; die Hosts selbst
        // erzwingen ihre Layout-Subtraeve (Kachel-Host, Controls, Chat).
        // Run 13.12. (Crash-Bezug, Crash-Report 202612131300 SIGABRT
        // place() im Layout-Pass): Das layoutIfNeeded bleibt legitim,
        // weil KEIN Pfad mehr von viewDidLayoutSubviews synchron hierher
        // laeuft - beide Einstiege (Owner: applyFoldedStateIfNeeded,
        // Controller: viewDidLayoutSubviews) planen den Durchlauf auf den
        // naechsten Main-Runloop, wo kein aktiver Layout-Pass mutiert
        // wird. Der isPerformingPoseLayout-Guard oben fangt die einzige
        // verbleibende Re-Entrancy-Quelle ab (layoutIfNeeded -> sync
        // viewDidLayoutSubviews -> geplanter, nicht synchroner Durchlauf).
        composite.layoutIfNeeded()
        tilesContentView.layoutIfNeeded()
        chromeContentView.layoutIfNeeded()
        if chatContentView.superview != nil { chatContentView.layoutIfNeeded() }
        view.layoutIfNeeded()
        onPoseLayout()
    }
}
