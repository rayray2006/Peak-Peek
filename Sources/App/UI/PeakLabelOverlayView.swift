import UIKit
import simd

/// User-facing peak/lake label density, cycled from the action menu
/// (All → Sparse → Saved → None). Sparse thins by SCREEN-space separation, so
/// zooming in reveals everything again; Saved shows only bookmarked (orange)
/// and climbed (green) peaks, names always on; None hides the overlay (the
/// selected peak's direction marker stays).
enum LabelDensity: Int, CaseIterable {
    case all, sparse, saved, none

    var title: String {
        switch self {
        case .all: return "All"
        case .sparse: return "Sparse"
        case .saved: return "Saved"
        case .none: return "None"
        }
    }

    var next: LabelDensity {
        LabelDensity(rawValue: (rawValue + 1) % Self.allCases.count) ?? .all
    }
}

/// Screen-space peak labels drawn over the live Metal terrain view.
///
/// Each anchor carries the peak's ENU **direction** from the eye (precomputed once
/// per viewpoint: snapped to the DEM summit, with the renderer's curvature +
/// exaggeration folded in). Every frame `project(...)` is called with the SAME
/// camera basis the renderer used that frame, and it inverts the renderer's ray
/// formula so each label lands exactly on the rendered summit and tracks it as you
/// look around. (Structure adapted from PeakPeek's AR3D label overlay; projection
/// is PeakPeek's own.)
final class PeakLabelOverlayView: UIView {

    struct Anchor {
        let peak: Peak
        /// Unnormalized ENU direction from the eye to the (DEM-snapped) summit,
        /// already including heightScale + curvature drop.
        let direction: SIMD3<Float>
        let distanceMeters: Double
        /// Water feature (lake/reservoir): blue dot + tinted name instead of the
        /// summit red. Same declutter/tap behavior as peaks.
        var isWater: Bool = false
        /// A user-saved custom spot (`loc_…`): yellow dot, anchored at its exact
        /// coordinate (no summit snap), and forced through the declutter so your
        /// saved places always show when you look their way.
        var isSavedSpot: Bool = false
        /// TRUE-summit direction for the camera (AR) modes: anchored at the
        /// catalog elevation with NO silhouette clamp. The DEM (and the drawn
        /// crest the clamp pins to) loses sharp spire tops, so against the
        /// LIVE camera the standard anchor sits below the real rock. nil for
        /// water/ring anchors — their drawn position is the honest one.
        var directionTrue: SIMD3<Float>? = nil
    }

    /// Camera (AR) modes: project `directionTrue` where present, so dots sit
    /// on the real summits rather than the rendered DEM crest.
    var usesTrueSummits = false

    /// Visible (non-occluded) anchors for the current viewpoint. Set off-main, then
    /// assigned on main; projection reads it each frame.
    var anchors: [Anchor] = [] {
        didSet { rebuildPool() }
    }

    /// Currently selected peak (highlighted with a white outline).
    var selectedPeakID: String?

    /// Labels pinned open by taps: their name capsules stay up at any zoom.
    /// The highlight ring stays reserved for `selectedPeakID` alone.
    var pinnedPeakIDs: Set<String> = []

    /// A searched/selected peak shown as an accent-colored DIRECTION marker when it is not already
    /// an on-screen label (off to the side, behind the camera, or occluded). Points
    /// toward the peak on the horizon and carries its distance.
    struct Target {
        let id: String
        let name: String
        let direction: SIMD3<Float>   // ENU direction from the eye (az/el/dist)
        let distanceText: String
    }
    var target: Target? { didSet { if target == nil { hideTarget() } } }

    /// Screen rects + summit points of the labels shown in the last `project(...)`,
    /// for tap hit-testing.
    private var hitTargets: [(peak: Peak, rect: CGRect, summit: CGPoint)] = []

    /// The peak whose label (capsule or summit dot) is at `point`, if any.
    func peak(at point: CGPoint) -> Peak? {
        for t in hitTargets.reversed() where t.rect.contains(point) { return t.peak }
        // Fall back to the nearest summit dot within a small radius.
        var best: (peak: Peak, d: CGFloat)?
        for t in hitTargets {
            let d = hypot(t.summit.x - point.x, t.summit.y - point.y)
            if d < 30, d < (best?.d ?? .infinity) { best = (t.peak, d) }
        }
        return best?.peak
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.masksToBounds = false
        setupTarget()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    // MARK: - Layer pool

    private final class Node {
        let leader = CAShapeLayer()
        let dot = CAShapeLayer()
        let capsule = CALayer()
        let nameText = CATextLayer()
        let elevText = CATextLayer()
        var width: CGFloat = 0
        /// The raw strings, kept so the cased (attributed) text can be
        /// re-baked when tier/tint/theme changes.
        var nameString = ""
        var elevString = ""
        /// The feature this node is currently configured for — lets a pool
        /// rebuild keep the node (and its finished layers) when the same
        /// feature is back in the new anchor set. nil = never configured.
        var configuredID: String?
        /// Cache key of the currently baked text style — (theme generation,
        /// emphasized, tint). Re-baking happens only on a mismatch, never
        /// per frame.
        var styleKey = -1
        /// Whether any of this node's layers may be showing. project() runs
        /// every frame over a pool of thousands, nearly all of it off screen:
        /// this lets it skip the three layer writes for a node already hidden.
        var isShowing = true
        /// The projection pass that last drew this node (see `frameStamp`).
        var shownStamp = 0

        func setHidden(_ hidden: Bool) {
            if hidden && !isShowing { return }
            isShowing = !hidden
            leader.isHidden = hidden
            dot.isHidden = hidden
            capsule.isHidden = hidden
        }
    }
    private var pool: [Node] = []
    /// Bumped once per project() pass; a node whose stamp matches was drawn
    /// in it (replaces a per-frame Set of shown indices).
    private var frameStamp = 0

    /// Template label anatomy: Space Grotesk name over a mono elevation, both
    /// floating bare (no pill) above a 1 px leader and a white-ringed ink dot.
    /// The SELECTED (primary) label reads 13/semibold at full strength; the
    /// rest sit back at 12/medium, 75% — exactly the mock's two tiers.
    private static let nameFont = PPFont.grotesk(13, .semibold)
    private static let elevFont = PPFont.plexMono(10)
    private static let nameFontSecondary = PPFont.grotesk(12, .medium)
    private static let elevFontSecondary = PPFont.plexMono(9)
    private static let nameHeight: CGFloat = 17
    private static let elevHeight: CGFloat = 13
    /// The pill's internal padding around the two stacked text lines.
    private static let vPad: CGFloat = 5
    /// pad + name + 1 pt gap + elevation + pad.
    private static let capsuleHeight: CGFloat = 5 + 17 + 1 + 13 + 5
    private static let hPad: CGFloat = 9
    /// Quiet little points on the terrain; the selected one scales up and
    /// gains its ring, so small stays legible. 2.0 (was 2.5): at 2.5 the dot
    /// covered the very summit it marked — especially over the live camera.
    private static let dotRadius: CGFloat = 2.0
    private static let tierLeaderHeights: [CGFloat] = [30, 74, 118]
    /// Water-feature styling: lake-blue dot + name tint (fixed, both themes).
    private static let waterFill = TopoStyle.waterBlue.cgColor
    private static let waterTint = TopoStyle.waterBlue
    /// Pass/saddle dots: light green (fixed, both themes); the name stays ink.
    private static let saddleFill = TopoStyle.saddleGreen.cgColor
    /// User saved-spot dots: a bright yellow (fixed, both themes) — distinct from
    /// the gold "bookmarked" wash, so your dropped places read at a glance.
    private static let savedSpotFill = UIColor(red: 1.0, green: 0.85, blue: 0.10, alpha: 1).cgColor
    /// Saved-mode tints, matching the info-card badges: climbed = green,
    /// bookmarked = gold (climbed wins when a peak is somehow both).
    private static let climbedFill = TopoStyle.visibleGreen.cgColor
    private static let climbedTint = TopoStyle.visibleGreen
    private static let bookmarkFill = TopoStyle.savedGold.cgColor
    private static let bookmarkTint = UIColor(red: 0.72, green: 0.52, blue: 0.05, alpha: 1)

    /// Which fill a label's text carries (part of the style cache key).
    private enum LabelTint: Int { case plain, climbed, bookmarked, water }

    // MARK: - Day/night theme

    /// TopoStyle's dynamic ink/paper resolved for THIS view's traits — after
    /// sunset the scene flips to dark and every label inverts: white text +
    /// dots with dark rings.
    private var inkResolved: UIColor { TopoStyle.ink.resolvedColor(with: traitCollection) }
    private var paperResolved: UIColor { TopoStyle.paper.resolvedColor(with: traitCollection) }

    /// Bumped when the day/night theme flips: label text carries baked-in
    /// (attributed) colors, so a generation mismatch forces a re-bake.
    private var themeGeneration = 1

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard previous?.userInterfaceStyle != traitCollection.userInterfaceStyle else { return }
        themeGeneration += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for n in pool { applyThemeColors(to: n) }
        applyTargetThemeColors()
        CATransaction.commit()
        setNeedsLayout()   // project() re-resolves + re-bakes the label text
    }

    private func fillText(_ text: String, font: UIFont, fill: UIColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: fill,
        ])
    }

    /// The node colors that don't get re-assigned every frame in project().
    private func applyThemeColors(to n: Node) {
        n.leader.strokeColor = inkResolved.withAlphaComponent(0.55).cgColor
        n.dot.strokeColor = paperResolved.cgColor
        // The label pill: paper behind ink text (inverting with the theme),
        // edged with the same hairline the info card wears.
        n.capsule.backgroundColor = paperResolved.withAlphaComponent(0.92).cgColor
        n.capsule.borderColor = inkResolved.withAlphaComponent(0.12).cgColor
        n.capsule.borderWidth = 1
    }

    /// How many leading anchors have configured pool nodes. `project(...)` draws
    /// only below this — a node still holding the PREVIOUS viewpoint's text must
    /// never be shown for the new anchor at the same index.
    private var configuredCount = 0
    /// Invalidates an in-flight chunked build when `anchors` changes again.
    private var poolGeneration = 0

    /// `-labelWatch <needle>` extends into the overlay: logs whether a watched
    /// feature's anchor ARRIVED here and how the declutter judged it — the
    /// missing half of the anchor-build chain when a dot silently no-shows.
    private static let watchNeedle: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-labelWatch"), i + 1 < args.count else { return nil }
        return args[i + 1].lowercased()
    }()

    /// Measured text widths per feature id (+ the elevation string they were
    /// measured for, so a units flip re-measures). The two NSString.size calls
    /// are what made node configuration expensive enough to need chunking —
    /// and the far-ring top-up reassigns a ~99%-identical anchor set about a
    /// second after EVERY load, so without this cache the re-stream blanked
    /// and re-grew all the dots (the post-load flash). With it, a same-scene
    /// rebuild reconfigures in one synchronous pass — no flash; a genuinely
    /// new location still streams in chunks.
    private var measuredCache: [String: (nameW: CGFloat, elevString: String, elevW: CGFloat)] = [:]

    private func rebuildPool() {
        if let needle = Self.watchNeedle {
            for a in anchors where a.peak.name.lowercased().contains(needle) {
                NSLog("labelWatch %@: OVERLAY anchored (water=%d, dist=%.0f m)",
                      a.peak.name, a.isWater ? 1 : 0, a.distanceMeters)
            }
        }
        // Configuring a node measures two strings and touches five layers; doing
        // all ~600 anchors in one synchronous pass stalled the main thread — a
        // visible hitch right as the freshly loaded view became interactive.
        // Build TIME-BUDGETED chunks: cache-hit rebuilds finish synchronously,
        // cold ones yield to the runloop and stream in over a few frames.
        poolGeneration &+= 1
        configuredCount = 0
        // Precompute the angular-declutter inputs (parallel to `anchors`).
        unitDirs = anchors.map { simd_normalize($0.direction) }
        anchorAz = anchors.map { atan2($0.direction.x, $0.direction.y) }
        // Re-key surviving nodes to their NEW index before configuring: a
        // ~99%-identical reassignment (the ring top-up ~1 s after a move)
        // then reconfigures as string-compare no-ops and completes
        // synchronously — the dots never leave the screen. Without this the
        // reset above blanked every dot for the few frames the pool took to
        // stream back in ("labels flash right after the location swap").
        if !pool.isEmpty {
            var byID: [String: Node] = [:]
            var spare: [Node] = []
            for n in pool {
                if let id = n.configuredID, byID[id] == nil { byID[id] = n }
                else { spare.append(n) }
            }
            var newPool: [Node] = []
            newPool.reserveCapacity(max(pool.count, anchors.count))
            for a in anchors {
                if let n = byID.removeValue(forKey: a.peak.id) {
                    newPool.append(n)
                } else if let n = spare.popLast() {
                    n.configuredID = nil
                    newPool.append(n)
                } else {
                    newPool.append(makeNode())
                }
            }
            // Unmatched leftovers park at the tail (hidden just below).
            newPool.append(contentsOf: byID.values)
            newPool.append(contentsOf: spare)
            pool = newPool
            if Self.watchNeedle != nil {
                let reused = zip(anchors, pool)
                    .filter { $0.0.peak.id == $0.1.configuredID }.count
                NSLog("labelWatch pool rebuild: %d anchors, %d nodes reused in place",
                      anchors.count, reused)
            }
        }
        if pool.count > anchors.count {
            for i in anchors.count..<pool.count { pool[i].setHidden(true) }
        }
        // Unbounded growth guard (teleporting around the world all session).
        if measuredCache.count > 60_000 { measuredCache.removeAll(keepingCapacity: true) }
        configureNodes(from: 0, generation: poolGeneration)
    }

    private func configureNodes(from start: Int, generation: Int) {
        guard generation == poolGeneration else { return }   // superseded mid-build
        let scale = UIScreen.main.scale
        // ~6 ms budget: cache-hit passes configure thousands well inside it
        // (layer property sets only); measurement-heavy passes yield and
        // continue next tick. Check every 32 nodes; always make SOME progress.
        let deadline = CACurrentMediaTime() + 0.006
        var i = start
        while i < anchors.count {
            if i > start, i % 32 == 0, CACurrentMediaTime() > deadline { break }
            if pool.count <= i { pool.append(makeNode()) }
            let a = anchors[i]
            let node = pool[i]
            let displayName = a.peak.displayName
            let elev = a.peak.elevationMeters > 0 ? UnitText.elevation(meters: a.peak.elevationMeters) : ""
            // Node already configured for this exact feature (id-keyed reuse
            // in rebuildPool): everything below would be a no-op — its text,
            // frames and width are the strings' pure function. Skip.
            if node.configuredID == a.peak.id,
               node.nameString == displayName, node.elevString == elev {
                i += 1
                continue
            }
            let nameW: CGFloat
            let elevW: CGFloat
            if let m = measuredCache[a.peak.id], m.elevString == elev {
                nameW = m.nameW
                elevW = m.elevW
            } else {
                nameW = ceil((displayName as NSString)
                    .size(withAttributes: [.font: Self.nameFont]).width)
                elevW = elev.isEmpty ? 0 : ceil((elev as NSString)
                    .size(withAttributes: [.font: Self.elevFont]).width)
                measuredCache[a.peak.id] = (nameW, elev, elevW)
            }

            // Both lines centered over the leader: the container is as wide as
            // the longer of the two.
            node.width = max(nameW, elevW) + Self.hPad * 2
            node.capsule.bounds = CGRect(x: 0, y: 0, width: node.width, height: Self.capsuleHeight)

            node.nameString = displayName
            node.nameText.contentsScale = scale
            node.nameText.frame = CGRect(x: (node.width - nameW - 1) / 2, y: Self.vPad,
                                         width: nameW + 1, height: Self.nameHeight)

            node.elevString = elev
            node.elevText.contentsScale = scale
            node.elevText.isHidden = elev.isEmpty
            node.elevText.frame = CGRect(x: (node.width - elevW - 1) / 2,
                                         y: Self.vPad + Self.nameHeight + 1,
                                         width: elevW + 1, height: Self.elevHeight)
            node.styleKey = -1       // bake the text styles on first projection
            node.configuredID = a.peak.id
            i += 1
        }
        configuredCount = i
        if i < anchors.count {
            DispatchQueue.main.async { [weak self] in
                self?.configureNodes(from: i, generation: generation)
            }
        } else {
            setNeedsLayout()
        }
    }

    private func makeNode() -> Node {
        let n = Node()
        // Layered by role, not by node order: all dots < all leaders < all capsules,
        // so a busy summit field never draws its dots OVER a neighbor's name pill.
        n.dot.zPosition = 1
        n.leader.zPosition = 2
        n.capsule.zPosition = 3
        n.leader.lineWidth = 1
        n.leader.fillColor = nil
        n.dot.fillColor = inkResolved.cgColor
        // Quiet dot: no ring until the peak is selected (see project()).
        n.dot.lineWidth = 0
        // The selection halo's shape is constant; project() only fades it.
        n.dot.shadowRadius = 4
        n.dot.shadowOffset = .zero
        n.dot.path = UIBezierPath(ovalIn: CGRect(x: -Self.dotRadius, y: -Self.dotRadius,
                                                 width: Self.dotRadius * 2, height: Self.dotRadius * 2)).cgPath
        // The label is a small paper pill above the leader — guaranteed
        // contrast over rock, forest and snow.
        n.capsule.cornerRadius = 9
        n.capsule.anchorPoint = CGPoint(x: 0.5, y: 1)   // bottom-centre sits on the leader top
        n.nameText.alignmentMode = .center
        n.elevText.alignmentMode = .center
        applyThemeColors(to: n)   // leader stroke + pill fill/border + dot ring color
        n.capsule.addSublayer(n.nameText)
        n.capsule.addSublayer(n.elevText)
        layer.addSublayer(n.leader)
        layer.addSublayer(n.capsule)
        layer.addSublayer(n.dot)
        n.setHidden(true)
        return n
    }

    // MARK: - Per-frame projection

    /// User-facing label density (Labels menu item). The declutter spacing is
    /// zoom-scaled ANGULAR separation (see `recomputeSelection`), so `.sparse`
    /// shows only well-separated features at 1× — zooming spreads the world
    /// across more pixels and everything reappears. Panning never changes it.
    /// `.none` hides dots and capsules entirely; the selected peak keeps its
    /// direction marker so search/selection still works.
    var density: LabelDensity = .all {
        didSet { if density != oldValue { setNeedsLayout() } }
    }

    /// Saved-list membership for the `.saved` density: only these anchors show,
    /// dot + name tinted green (climbed) / orange (bookmarked). Pushed from the
    /// peak-list store whenever it changes.
    var climbedIDs: Set<String> = [] { didSet { savedListsStamp &+= 1 } }
    var bookmarkedIDs: Set<String> = [] { didSet { savedListsStamp &+= 1 } }
    /// Bumped when the saved lists change so the stable selection recomputes.
    private var savedListsStamp = 0

    /// (dot spacing pt, capsule x-spacing pt, capsule budget)
    /// Dot spacing at `.all` is 9.5 pt — barely past the ~9 pt dot diameter, so
    /// dots may just touch but never merge. It was 13 pt, which silently dropped
    /// genuinely visible peaks in crowded scenes (standing on a summit compresses
    /// every mountain into a thin band near the horizon): the info card said
    /// "Visible" while the declutter contest had eaten the label.
    private var densityKnobs: (dot: CGFloat, capX: CGFloat, capMax: Int) {
        switch density {
        case .all, .saved: return (9.5, 46, 60)
        case .sparse: return (48, 130, 24)
        case .none: return (0, 0, 0)
        }
    }

    // MARK: - Stable (pan-independent) selection

    /// WHICH anchors are labeled is decided here, in WORLD space, over the full
    /// 360° — a greedy priority contest spaced by ANGULAR separation (the
    /// screen-point knobs divided by the current pixels-per-radian). Panning
    /// merely culls this stable set to the screen, so labels never blink in and
    /// out as you look around; only zoom (which rescales the angular spacing),
    /// density, selection or new anchors re-run the contest.
    private struct StableSelection {
        var dots: [Int] = []
        var capsules = Set<Int>()
        var tierFor: [Int: Int] = [:]
        // Inputs this selection was computed for (its cache key):
        var pixelsPerRadian: CGFloat = -1
        var capsulesOn = false
        var densityRaw = -1
        var configured = -1
        var generation = -1
        var selectedID: String?
        var savedStamp = -1
    }
    private var selection = StableSelection()
    /// Unit direction + azimuth per anchor (parallel to `anchors`).
    private var unitDirs: [SIMD3<Float>] = []
    private var anchorAz: [Float] = []
    /// Per-anchor angular CLEARANCE: distance to the nearest HIGHER-priority
    /// anchor in the current contest (∞ for the top dog), capped at ~4.6°
    /// (beyond every spacing knob). A dot shows iff clearance ≥ the zoom-
    /// scaled spacing — a fixed per-anchor threshold, so zooming in only ADDS
    /// dots and zooming out only removes them. The old greedy re-ran from
    /// scratch per zoom step: a newly admitted mid-priority dot could EVICT a
    /// lower-priority neighbour that was already showing — dots visibly
    /// vanished while zooming IN.
    private var dotClearance: [Float] = []
    /// The contest's priority order, rebuilt with `dotClearance` (same key).
    private var contestOrder: [Int] = []
    /// Cache key for `dotClearance` (recomputed when the contest's membership
    /// changes — never on zoom alone).
    private var clearanceKey: (gen: Int, configured: Int, density: Int, saved: Int) = (-1, -1, -1, -1)

    private func selectionIsCurrent(pixelsPerRadian: CGFloat, capsulesOn: Bool) -> Bool {
        selection.generation == poolGeneration
            && selection.configured == configuredCount
            && selection.densityRaw == density.rawValue
            && selection.capsulesOn == capsulesOn
            && selection.selectedID == selectedPeakID
            && selection.savedStamp == savedListsStamp
            // Re-run on a ≥3% zoom change, not continuously while pinching.
            && abs(pixelsPerRadian - selection.pixelsPerRadian) <= selection.pixelsPerRadian * 0.03
    }

    private func recomputeSelection(pixelsPerRadian: CGFloat, capsulesOn: Bool) {
        var sel = StableSelection()
        sel.pixelsPerRadian = pixelsPerRadian
        sel.capsulesOn = capsulesOn
        sel.densityRaw = density.rawValue
        sel.configured = configuredCount
        sel.generation = poolGeneration
        sel.selectedID = selectedPeakID
        sel.savedStamp = savedListsStamp
        defer { selection = sel }
        let knobs = densityKnobs
        guard density != .none, configuredCount > 0, pixelsPerRadian > 1 else { return }
        let angDot = Float(knobs.dot / pixelsPerRadian)
        let angCap = Float(knobs.capX / pixelsPerRadian)

        func azDelta(_ a: Float, _ b: Float) -> Float {
            let d = abs(a - b)
            return d > .pi ? 2 * .pi - d : d
        }

        // Refresh the contest order and the clearances when the CONTEST
        // changes (new anchors, density flip, saved-list edits) — never on
        // zoom alone, which is what calls this ~25 times per pinch. Chord ≈
        // angle at these sizes; the azimuth early-out (wider than the 4.6°
        // clearance cap) skips the vector math for almost every pair.
        let key = (poolGeneration, configuredCount, density.rawValue, savedListsStamp)
        if clearanceKey != key || dotClearance.count != anchors.count {
            clearanceKey = key
            // Only anchors with configured pool nodes contest (the chunked
            // build streams them in over a few frames; `configured` in the
            // cache key grows the set with them).
            var fresh = (0..<configuredCount).filter { i in
                guard density == .saved else { return true }
                let id = anchors[i].peak.id
                return climbedIDs.contains(id) || bookmarkedIDs.contains(id)
            }
            // Deterministic order (index tie-break), so equal priorities can't
            // reshuffle the outcome between recomputes.
            fresh.sort {
                let pa = anchors[$0].peak.priority, pb = anchors[$1].peak.priority
                return pa == pb ? $0 < $1 : pa > pb
            }
            contestOrder = fresh
            let order = fresh
            dotClearance = [Float](repeating: .greatestFiniteMagnitude, count: anchors.count)
            for (oi, i) in order.enumerated() {
                let az = anchorAz[i], dir = unitDirs[i]
                var cmin = Float.greatestFiniteMagnitude
                for oj in 0..<oi {
                    let j = order[oj]
                    if azDelta(az, anchorAz[j]) >= 0.105 { continue }   // 6° window
                    cmin = min(cmin, simd_distance(dir, unitDirs[j]))
                }
                dotClearance[i] = cmin
            }
        }
        let order = contestOrder

        // Dots: monotone hierarchical culling — show every anchor whose fixed
        // clearance beats the zoom-scaled spacing; the SELECTED peak always
        // survives. (Suppression counts hidden higher-priority anchors too;
        // that slight extra sparseness in dense chains is the price of dots
        // never blinking while you zoom.) `order` is priority-sorted, so
        // sel.dots stays priority-ordered for the capsule stage below.
        for i in order where dotClearance[i] >= angDot
            || anchors[i].peak.id == selectedPeakID
            || anchors[i].isSavedSpot {          // your saved spots never declutter away
            sel.dots.append(i)
        }
        if let needle = Self.watchNeedle {
            for i in order where anchors[i].peak.name.lowercased().contains(needle) {
                NSLog("labelWatch %@: DECLUTTER %@ (clearance %.4f vs spacing %.4f rad)",
                      anchors[i].peak.name,
                      sel.dots.contains(i) ? "kept" : "dropped",
                      dotClearance[i], angDot)
            }
        }
        // The selected peak contests the capsule stage first, so its name
        // always survives that fight too.
        if let selID = selectedPeakID,
           let pos = sel.dots.firstIndex(where: { anchors[$0].peak.id == selID }) {
            sel.dots.insert(sel.dots.remove(at: pos), at: 0)
        }

        guard capsulesOn else { return }
        // Capsules: horizontal (azimuth) spacing among the kept dots; the old
        // per-screen budget scales to the whole circle (~5 screens at 1×).
        var caps: [Int] = []
        for i in sel.dots where caps.allSatisfy({ azDelta(anchorAz[i], anchorAz[$0]) >= angCap }) {
            caps.append(i)
            if caps.count >= knobs.capMax * 5 { break }
        }
        sel.capsules = Set(caps)

        // Stagger stem heights in azimuth order — stable while panning.
        let angTier = Float(132 / pixelsPerRadian)
        var lastAz = [Float](repeating: -.greatestFiniteMagnitude,
                             count: Self.tierLeaderHeights.count)
        for i in caps.sorted(by: { anchorAz[$0] < anchorAz[$1] }) {
            let az = anchorAz[i]
            var tier = -1
            for t in lastAz.indices where az - lastAz[t] >= angTier { tier = t; break }
            if tier < 0 { tier = lastAz.indices.min { lastAz[$0] < lastAz[$1] } ?? 0 }
            lastAz[tier] = az
            sel.tierFor[i] = tier
        }
    }

    /// Project anchors with the current camera basis (the exact vectors the renderer
    /// used this frame) and lay out them. Dots show by default; capsule labels open
    /// by TAP only (selected or pinned). Cheap — call every frame.
    func project(forward: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>,
                 tanHalfFovY: Float, aspect: Float, zoom: Float) {
        let W = bounds.width, H = bounds.height
        guard W > 1, H > 1 else { hideAll(); return }
        // Still run (to place the search direction marker) even with no visible peaks.
        guard !anchors.isEmpty || target != nil else { hideAll(); return }

        // Device roll about the view axis: the terrain self-levels from the gyro, so
        // when the phone is tilted/held landscape the screen-fixed pills look sideways
        // and float off to the side. Build the gravity-up direction ON SCREEN and (a)
        // rotate each pill by the roll so its TEXT stays upright, (b) offset the pill +
        // draw the stem along gravity-up so it sits ABOVE the summit, not to the side.
        // worldUp=(0,0,1) ⇒ its NDC comps are (right.z, up.z); NDC→UIKit flips y, so the
        // on-screen gravity-up unit is (right.z, -up.z)/‖·‖. Level ⇒ (0,-1) (screen-up).
        let gLen = max(1e-4, hypot(CGFloat(right.z), CGFloat(up.z)))
        let sinRoll = CGFloat(right.z) / gLen, cosRoll = CGFloat(up.z) / gLen
        let gUpX = sinRoll, gUpY = -cosRoll        // gravity-up on screen (UIKit coords)
        let rollT = CATransform3DMakeRotation(atan2(sinRoll, cosRoll), 0, 0, 1)

        // Pixels-per-radian at screen centre (isotropic there:
        // 0.5·W/(aspect·tanHalfFovY) == 0.5·H/tanHalfFovY) — converts the
        // screen-point density knobs into the angular spacings the stable
        // selection uses. Panning doesn't change it, so the set holds still.
        let pxPerRad = 0.5 * H / CGFloat(tanHalfFovY)
        // Names open by TAP alone (selected/pinned) — the ambient zoom-in
        // reveal is gone: pinching magnifies the terrain without pills
        // sprouting over it. (The capsule contest below stays for the day the
        // ambient reveal returns; with capsulesOn pinned false it never runs.)
        let capsulesOn = false
        if !selectionIsCurrent(pixelsPerRadian: pxPerRad, capsulesOn: capsulesOn) {
            recomputeSelection(pixelsPerRadian: pxPerRad, capsulesOn: capsulesOn)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameStamp &+= 1
        // Resolve the theme colours once per pass, not three times per dot.
        let inkCG = inkResolved.cgColor
        let paperCG = paperResolved.cgColor
        var capsuleShownIDs = Set<String>()
        hitTargets.removeAll(keepingCapacity: true)
        for i in selection.dots {
            let a = anchors[i]
            let d = usesTrueSummits ? (a.directionTrue ?? a.direction) : a.direction
            let f = simd_dot(d, forward)
            if f <= 0 { continue }                       // behind the camera
            let r = simd_dot(d, right), u = simd_dot(d, up)
            let ndcX = (r / f) / (aspect * tanHalfFovY)
            let ndcY = (u / f) / tanHalfFovY
            if abs(ndcX) > 1.25 || ndcY < -1.25 || ndcY > 1.7 { continue }
            let point = CGPoint(x: (CGFloat(ndcX) + 1) * 0.5 * W,
                                y: (1 - CGFloat(ndcY)) * 0.5 * H)

            let node = pool[i]
            node.shownStamp = frameStamp
            node.isShowing = true
            let peak = a.peak
            // Saved mode tints by list membership (climbed wins over bookmark).
            let isClimbed = density == .saved && climbedIDs.contains(peak.id)
            let isBookmarked = density == .saved && !isClimbed && bookmarkedIDs.contains(peak.id)
            let selected = peak.id == selectedPeakID
            // The SELECTED feature's dot grows and carries a halo ring the
            // whole time it's on screen (it used to stay plain until the summit
            // left the screen and the direction marker took over).
            node.dot.fillColor = a.isSavedSpot ? Self.savedSpotFill
                : isClimbed ? Self.climbedFill
                : isBookmarked ? Self.bookmarkFill
                : a.isWater ? Self.waterFill
                : peak.isSaddle ? Self.saddleFill : inkCG
            node.dot.strokeColor = paperCG
            // The ring is the SELECTION mark — everything else is a bare dot.
            // Pinned-but-unselected labels announce themselves via their open
            // capsule, not the dot.
            node.dot.lineWidth = selected ? 1.5 : 0
            node.dot.transform = selected
                ? CATransform3DMakeScale(1.4, 1.4, 1) : CATransform3DIdentity
            node.dot.shadowColor = inkCG
            node.dot.shadowOpacity = selected ? 0.28 : 0
            // Two template tiers: the selected (primary) label at 13/semibold
            // full strength, everything else at 12/medium, 75%. The cased
            // (attributed) text re-bakes only when tier/tint/theme changes,
            // never per frame.
            let tint: LabelTint = isClimbed ? .climbed
                : isBookmarked ? .bookmarked
                : a.isWater ? .water : .plain
            let key = (themeGeneration << 3) | (selected ? 4 : 0) | tint.rawValue
            if node.styleKey != key {
                node.styleKey = key
                let nameFill: UIColor = switch tint {
                case .climbed: Self.climbedTint
                case .bookmarked: Self.bookmarkTint
                case .water: Self.waterTint
                case .plain: inkResolved
                }
                let nameFont = selected ? Self.nameFont : Self.nameFontSecondary
                let elevFont = selected ? Self.elevFont : Self.elevFontSecondary
                node.nameText.string = fillText(node.nameString, font: nameFont, fill: nameFill)
                node.elevText.string = fillText(
                    node.elevString, font: elevFont,
                    fill: inkResolved.withAlphaComponent(0.6))
            }
            node.capsule.opacity = selected ? 1 : 0.75
            node.leader.opacity = selected ? 1 : 0.75
            node.dot.position = point
            node.dot.isHidden = false
            // Capsule membership comes from the stable set, so it can't change
            // while panning. The SELECTED peak always gets one — but only while
            // its summit is on the true screen; once it leaves, it hands off to
            // the centered direction marker (arrow-to-side) below, instead of
            // leaving a label stuck against the edge with a bent stem.
            var wantsCapsule = selection.capsules.contains(i) || selected
                || pinnedPeakIDs.contains(peak.id)
            // Stacking among open labels: the SELECTED (last-tapped) capsule
            // rides above every other, pinned ones above the ambient zoom-in
            // capsules — a fresh tap can't come up buried under neighbours.
            // Fractional steps stay below the direction marker's 4–6 band.
            node.capsule.zPosition = selected ? 3.9
                : pinnedPeakIDs.contains(peak.id) ? 3.5 : 3
            if selected,
               !(point.x >= 0 && point.x <= W && point.y >= 0 && point.y <= H) {
                wantsCapsule = false
            }
            if wantsCapsule {
                // Pill floats STRAIGHT along GRAVITY-up from the summit (so it stays
                // "above" the peak however the phone is rolled). The leader is a straight
                // stem — we deliberately DON'T clamp the pill's X to the screen, so it
                // never bends to hug an edge.
                let leaderH = Self.tierLeaderHeights[selection.tierFor[i] ?? 0]
                let pcx = point.x + gUpX * leaderH
                let pcy = point.y + gUpY * leaderH
                let path = CGMutablePath()
                path.move(to: CGPoint(x: point.x + gUpX * Self.dotRadius,
                                      y: point.y + gUpY * Self.dotRadius))
                path.addLine(to: CGPoint(x: pcx, y: pcy))
                node.leader.path = path
                node.leader.isHidden = false
                node.capsule.position = CGPoint(x: pcx, y: pcy)
                node.capsule.transform = rollT          // keep text gravity-upright
                node.capsule.isHidden = false
                // (Text colors are baked into the cased attributed strings —
                // see the styleKey block above.)
                capsuleShownIDs.insert(peak.id)
                hitTargets.append((peak, node.capsule.frame.insetBy(dx: -6, dy: -6), point))
            } else {
                node.leader.isHidden = true
                node.capsule.isHidden = true
                hitTargets.append((peak, .null, point))   // dot is still tappable
            }
        }
        for n in pool where n.isShowing && n.shownStamp != frameStamp { n.setHidden(true) }

        // Search target: show the accent direction marker only when the selected peak
        // ISN'T already drawn as an on-screen capsule above.
        if let t = target, !capsuleShownIDs.contains(t.id) {
            layoutTarget(t, forward: forward, right: right, up: up,
                         tanHalfFovY: tanHalfFovY, aspect: aspect,
                         roll: rollT, gUpX: gUpX, gUpY: gUpY, W: W, H: H)
        } else {
            hideTarget()
        }
        CATransaction.commit()
    }

    private func hideAll() {
        hitTargets.removeAll(keepingCapacity: true)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for n in pool { n.setHidden(true) }
        hideTarget()
        CATransaction.commit()
    }

    // MARK: - Search direction marker

    private let targetCapsule = CALayer()
    private let targetText = CATextLayer()
    private let targetDot = CAShapeLayer()
    private let targetLeader = CAShapeLayer()
    /// Off-screen cue: a small, quiet chevron pinned to the physical left/right edge,
    /// pointing the way to turn. No name/distance — just "over there". A faint dark
    /// disc keeps it legible over snow without shouting.
    private let targetArrow = CAShapeLayer()
    private let targetArrowBG = CALayer()
    private static let arrowSize: CGFloat = 24
    private static let arrowMargin: CGFloat = 22

    /// The themed colors of the direction marker — applied at setup and again
    /// when the day/night theme flips. Same paper-pill language as the labels,
    /// so the edge handoff reads as the SAME label sliding, not a style swap.
    private func applyTargetThemeColors() {
        targetCapsule.backgroundColor = paperResolved.withAlphaComponent(0.95).cgColor
        targetCapsule.borderColor = inkResolved.withAlphaComponent(0.12).cgColor
        targetCapsule.borderWidth = 1
        targetText.foregroundColor = inkResolved.cgColor
        targetDot.fillColor = inkResolved.cgColor
        targetDot.strokeColor = paperResolved.cgColor
        targetLeader.strokeColor = inkResolved.withAlphaComponent(0.85).cgColor
        targetArrowBG.backgroundColor = paperResolved.withAlphaComponent(0.95).cgColor
        targetArrowBG.borderColor = inkResolved.withAlphaComponent(0.12).cgColor
        targetArrow.strokeColor = inkResolved.cgColor
    }

    private func setupTarget() {
        // The direction marker is the one ink pill in the overlay — the
        // template's ink-card language pointing at what you searched for.
        targetCapsule.cornerRadius = 27 / 2
        targetCapsule.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        targetText.alignmentMode = .center
        targetText.contentsScale = UIScreen.main.scale
        targetText.font = Self.nameFont
        targetText.fontSize = Self.nameFont.pointSize
        targetCapsule.addSublayer(targetText)
        targetDot.lineWidth = 1.5
        targetDot.path = UIBezierPath(ovalIn: CGRect(x: -3, y: -3, width: 6, height: 6)).cgPath
        targetLeader.lineWidth = 1.5
        targetLeader.fillColor = nil

        let a = Self.arrowSize
        targetArrowBG.bounds = CGRect(x: -a / 2, y: -a / 2, width: a, height: a)
        targetArrowBG.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        targetArrowBG.cornerRadius = a / 2
        targetArrowBG.borderWidth = 1
        // Chevron pointing +x (screen-right); rotated per-frame toward the peak.
        targetArrow.bounds = CGRect(x: -a / 2, y: -a / 2, width: a, height: a)
        targetArrow.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        let chev = CGMutablePath()
        chev.move(to: CGPoint(x: -3, y: -5.5))
        chev.addLine(to: CGPoint(x: 3, y: 0))
        chev.addLine(to: CGPoint(x: -3, y: 5.5))
        targetArrow.path = chev
        targetArrow.fillColor = nil
        targetArrow.lineWidth = 2
        applyTargetThemeColors()
        targetArrow.lineCap = .round
        targetArrow.lineJoin = .round

        // Above every pooled dot/leader/capsule (which use zPositions 1–3).
        targetLeader.zPosition = 4
        targetDot.zPosition = 4
        targetCapsule.zPosition = 5
        targetArrowBG.zPosition = 5
        targetArrow.zPosition = 6
        layer.addSublayer(targetLeader)
        layer.addSublayer(targetDot)
        layer.addSublayer(targetCapsule)
        layer.addSublayer(targetArrowBG)
        layer.addSublayer(targetArrow)
        hideTarget()
    }

    private func hideTarget() {
        targetCapsule.isHidden = true
        targetDot.isHidden = true
        targetLeader.isHidden = true
        targetArrow.isHidden = true
        targetArrowBG.isHidden = true
    }

    /// What the direction marker's pill currently reads.
    private var lastTargetString: String?

    private func setTargetText(_ string: String) {
        // Called every frame the marker is up; the text only changes with the
        // target. Re-setting it re-measured and re-rendered the pill each time.
        guard string != lastTargetString else { return }
        lastTargetString = string
        let pillHeight: CGFloat = 27
        let pad: CGFloat = 11
        targetText.string = string
        let tw = ceil((string as NSString).size(withAttributes: [.font: Self.nameFont]).width)
        targetCapsule.bounds = CGRect(x: 0, y: 0, width: tw + 2 * pad, height: pillHeight)
        targetText.frame = CGRect(x: pad, y: (pillHeight - 18) / 2, width: tw + 1, height: 18)
    }

    /// Place the accent direction marker for `t`: a dot on the horizon in the peak's
    /// direction + a capsule (name · distance), or, when the peak is off to the side or
    /// behind, a chevroned capsule clamped to the nearest screen edge.
    private func layoutTarget(_ t: Target, forward: SIMD3<Float>, right: SIMD3<Float>,
                              up: SIMD3<Float>, tanHalfFovY: Float, aspect: Float,
                              roll: CATransform3D, gUpX: CGFloat, gUpY: CGFloat,
                              W: CGFloat, H: CGFloat) {
        targetCapsule.transform = roll
        let d = t.direction
        let f = simd_dot(d, forward)
        if f > 0 {
            let ndcX = CGFloat((simd_dot(d, right) / f) / (aspect * tanHalfFovY))
            let ndcY = CGFloat((simd_dot(d, up) / f) / tanHalfFovY)
            let px = (ndcX + 1) * 0.5 * W
            let py = (1 - ndcY) * 0.5 * H
            // Gate/clamp in the GRAVITY frame, not raw overlay axes. The overlay
            // lives in the device-portrait frame (counter-rotated with the
            // render), so in landscape its X axis runs VERTICALLY on the
            // physical screen — the old `abs(ndcX) <= 1` gate + Y-only clamp
            // treated a peak off the SIDE of a landscape screen as "on screen"
            // and slid its dot along an edge instead of handing off to the
            // centered chevron. Project the offset from screen centre onto
            // gravity-right/-up and use the window's half-extents along those
            // axes: identical to the old behavior in portrait, correct rolled.
            let gRX = -gUpY, gRY = gUpX                        // gravity-right on screen
            let vx = px - W * 0.5, vy = py - H * 0.5
            let a = vx * gRX + vy * gRY                        // offset along gravity-right
            let b = vx * gUpX + vy * gUpY                      // offset along gravity-up
            let eR = abs(gRX) * W * 0.5 + abs(gRY) * H * 0.5   // visible half-extents
            let eU = abs(gUpX) * W * 0.5 + abs(gUpY) * H * 0.5
            if abs(a) <= eR {
                setTargetText("\(t.name)  ·  \(t.distanceText)")
                let bc = min(max(b, -(eU - 30)), eU - 30)      // pin the dot on screen vertically
                let qx = W * 0.5 + a * gRX + bc * gUpX
                let qy = H * 0.5 + a * gRY + bc * gUpY
                let lift: CGFloat = 34
                let cx = qx + gUpX * lift                      // straight stem, no edge-clamp
                let cy = qy + gUpY * lift
                let path = CGMutablePath()
                path.move(to: CGPoint(x: qx + gUpX * 4, y: qy + gUpY * 4))
                path.addLine(to: CGPoint(x: cx, y: cy))
                targetLeader.path = path
                targetDot.position = CGPoint(x: qx, y: qy)
                targetCapsule.position = CGPoint(x: cx, y: cy)
                targetDot.isHidden = false; targetLeader.isHidden = false; targetCapsule.isHidden = false
                targetArrow.isHidden = true; targetArrowBG.isHidden = true
                return
            }
        }
        // Off screen (to the side or behind): no name/distance — just a chevron pinned
        // to the physical left/right edge, pointing the way to turn.
        //
        // "Left/right" is PHYSICAL, so decide and place in the gravity frame, not the
        // raw camera/overlay axes — otherwise a peak off the side of a LANDSCAPE screen
        // (where the overlay's X runs vertically on the device) gets the wrong edge.
        // Screen gravity-right (UIKit) is (cosRoll, sinRoll) = (-gUpY, gUpX); the world
        // axis that projects onto it is right·cosRoll − up·sinRoll, which stays valid
        // even when the peak is behind the camera.
        let gRX = -gUpY, gRY = gUpX
        let physRightWorld = right * Float(gRX) - up * Float(gRY)
        let toRight = simd_dot(d, physRightWorld) >= 0
        let sign: CGFloat = toRight ? 1 : -1
        // Distance from screen centre to the edge along the (signed) gravity-right axis.
        let ex = abs(gRX) > 1e-4 ? (W * 0.5) / abs(gRX) : .greatestFiniteMagnitude
        let ey = abs(gRY) > 1e-4 ? (H * 0.5) / abs(gRY) : .greatestFiniteMagnitude
        let edge = min(ex, ey) - Self.arrowMargin
        let cx = W * 0.5 + sign * gRX * edge
        let cy = H * 0.5 + sign * gRY * edge
        let angle = atan2(sign * gRY, sign * gRX)      // chevron points toward the peak
        targetArrowBG.position = CGPoint(x: cx, y: cy)
        targetArrow.position = CGPoint(x: cx, y: cy)
        targetArrow.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        targetArrowBG.isHidden = false; targetArrow.isHidden = false
        targetCapsule.isHidden = true; targetDot.isHidden = true; targetLeader.isHidden = true
    }
}
