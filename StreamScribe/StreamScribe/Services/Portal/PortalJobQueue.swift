import Foundation
import Combine
import UniformTypeIdentifiers

// MARK: - StreamScribe Web Portal — job queue + API
//
// THE ONE RULE THIS FILE IS BUILT AROUND: StreamScribe has exactly one
// TranscriptionEngine, and it runs one session at a time (shared singletons,
// VoiceprintService resets on every start(), one GPU). So web users don't get
// their own sessions — they get a FIFO QUEUE that feeds the one engine, exactly
// as if someone were sitting at the Mac pasting links and pressing Start.
//
// Dispatching a job reproduces the Mac's own paste → probe → Start sequence:
//   1. Mirror the job's input into the Mac's URL field (ContentView observes
//      `macURLMirror`), so the Mac UI always shows what it's working on and its
//      probe cache matches the field. The sidebar's onChange kicks the probe;
//      if the window is closed we kick it ourselves.
//   2. Wait for the probe to settle. This matters: start() reuses the cached
//      probe duration and title from whatever was probed last, so starting a
//      job without probing it first would inherit the previous URL's duration
//      (and could misclassify live vs static).
//   3. Apply the job's settings (PortalSettingsApplier), start(), confirm the
//      engine actually took the session, and restore the Mac's settings when
//      the session ends.
//
// While the engine still holds a job's session — during the run AND after it
// finishes, until another session starts — the job is "live": its snapshot
// follows the engine, and speaker renames / pins from the web go straight to the
// engine (so the Mac sees them too). After that the snapshot is frozen and web
// edits apply to the snapshot only.

struct PortalIdentity {
    let email: String
    /// A browser on this Mac itself (not through Cloudflare).
    let isLocal: Bool
    /// Someone using a job's public share link (/s/<token>), not signed in.
    var isShareLink: Bool = false
    /// An agent using an API key (Settings → Agent API); `email` is "agent: <name>".
    var agentKeyID: UUID? = nil

    static let shareLink = PortalIdentity(email: "share link", isLocal: false, isShareLink: true)
}

@MainActor
final class PortalJobQueue: ObservableObject {
    static let shared = PortalJobQueue()

    // MARK: Settings keys

    static let enabledKey = "portal.enabled"
    static let portKey = "portal.port"
    static let pausedKey = "portal.queuePaused"
    static let adminEmailsKey = "portal.adminEmails"
    static let retentionDaysKey = "portal.retentionDays"
    static let pendingRestoreKey = "portal.pendingRestore"

    static let defaultPort: Int = 8795
    static let defaultRetentionDays: Int = 30
    /// Media downloads (the web "Download media" box) are large; kept briefly.
    static let downloadRetentionDaysKey = "portal.downloadRetentionDays"
    static let defaultDownloadRetentionDays: Int = 7
    static let maxConcurrentDownloads = 2
    static let maxUploadBytes: Int64 = 10 * 1024 * 1024 * 1024   // 10 GB
    /// Browser upload chunk. Well under Cloudflare's 100 MB request-body cap.
    static let uploadChunkBytes: Int = 16 * 1024 * 1024
    static let uploadExtensions: [String] = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "oga", "opus", "wma", "aif", "aiff", "caf",
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "mpg", "mpeg", "ts", "mts", "3gp", "wmv", "flv",
    ]

    // MARK: Published (drives the Mac's Settings section / sidebar)

    @Published private(set) var serverState: PortalServerState = .stopped
    /// True while a job is between "picked from the queue" and "engine confirmed
    /// it started" ON THE MAC WINDOW'S ENGINE. The Mac's Start button and URL
    /// field are disabled during this window. Headless engines never set it.
    @Published private(set) var isDispatching = false
    /// ContentView copies this into the Mac's URL field (primary engine only).
    @Published private(set) var macURLMirror: String?
    @Published private(set) var summary: String = "No jobs"
    /// Engines currently holding a portal job (for Settings).
    @Published private(set) var runningCount = 0
    @Published var isPaused: Bool = UserDefaults.standard.bool(forKey: PortalJobQueue.pausedKey) {
        didSet {
            UserDefaults.standard.set(isPaused, forKey: Self.pausedKey)
            refreshSummary()
            if !isPaused { pump() }
        }
    }

    // MARK: Engine slots
    //
    // CONCURRENT SESSIONS (2026-10-02). The portal runs jobs on a small pool
    // of TranscriptionEngines. Slot 0 is the PRIMARY: the engine the Mac
    // window shows, so a job on it appears in the Mac UI exactly as before
    // and a session started on the Mac occupies it. Extra slots are
    // HEADLESS engines created on demand up to `capacity` (Settings → Web
    // Portal → Jobs at once, default 1); their sessions are visible only in
    // the portal. Every piece of per-session state that used to be global
    // (media cache, settings snapshot, voiceprint identities, proxy
    // rotation) is now per engine, which is what makes this safe.

    static let capacityKey = "portal.maxConcurrentJobs"
    static let maxCapacity = 4

    /// Jobs allowed at once, from Settings (1…maxCapacity).
    var capacity: Int {
        let stored = UserDefaults.standard.integer(forKey: Self.capacityKey)
        return min(Self.maxCapacity, max(1, stored == 0 ? 1 : stored))
    }

    final class EngineSlot {
        let index: Int
        let engine: TranscriptionEngine
        var isPrimary: Bool { index == 0 }
        var activeJobID: UUID?            // on the engine now
        var attachedJobID: UUID?          // engine still holds its session
        var dispatchingJobID: UUID?
        var cancelDuringDispatch: Set<UUID> = []
        var restoreItems: [PortalRestoreItem] = []
        var cancellables = Set<AnyCancellable>()
        var isDispatching: Bool { dispatchingJobID != nil }
        /// Busy = dispatching, holding a job, or running a session that
        /// started elsewhere (the Mac).
        var isBusy: Bool { isDispatching || activeJobID != nil || engine.state.isActive }
        init(index: Int, engine: TranscriptionEngine) {
            self.index = index
            self.engine = engine
        }
    }

    // MARK: State

    private var slots: [EngineSlot] = []
    private var primary: EngineSlot? { slots.first }
    private let server = PortalServer()
    private var cancellables = Set<AnyCancellable>()
    private(set) var jobs: [PortalJob] = []            // oldest first
    private var indexes: [UUID: PortalTranscriptIndex] = [:]
    private var uploads: [UUID: PortalUploadSession] = [:]
    private var pendingSaves: Set<UUID> = []
    private var sleepActivity: NSObjectProtocol?
    private var retentionTimer: Timer?
    private var didLoad = false
    private var modelCache: (at: Date, models: [String: [PortalOptionDTO]])?
    /// Bumped whenever a job's media is set, so a conversion that finishes
    /// after a newer file was chosen (the video landing mid-remux) is dropped
    /// instead of reverting the job to audio and deleting the video.
    private var mediaGeneration: [UUID: Int] = [:]
    private var probeCache: [String: (at: Date, result: PortalProbeDTO)] = [:]
    private var probesInFlight: [String: Task<PortalProbeDTO, Never>] = [:]

    /// Media downloads requested from the web (see "MARK: - Media downloads").
    @Published private(set) var downloads: [PortalMediaDownload] = []
    private final class ActiveDownload {
        var service: VideoDownloadService?
        var cancellable: AnyCancellable?
        var cancelRequested = false
    }
    private var activeDownloads: [UUID: ActiveDownload] = [:]
    private var downloadsSaveScheduled = false
    /// At most this many link checks run at once (each is a yt-dlp or ffmpeg
    /// process). Every one is a request from the Mini's IP — the same IP a
    /// running YouTube job depends on — so they are kept few and cached.
    private static let maxConcurrentProbes = 2
    private static let probeCacheSeconds: TimeInterval = 600
    /// Changes every launch; tells browsers to discard diff state.
    let epoch = UUID().uuidString

    private init() {}

    // MARK: - Lifecycle

    /// Called from the app's WindowGroup `.task` with the Mac window's engine.
    /// Idempotent.
    func attach(engine: TranscriptionEngine) {
        if primary?.engine === engine && didLoad { return }

        if !didLoad {
            didLoad = true
            restorePendingSettingsFromLastLaunch()
            loadJobs()
            loadDownloads()
            cleanupStaleUploads()
            applyRetention()
            retentionTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
                Task { @MainActor in PortalJobQueue.shared.applyRetention() }
            }
            ModelDownloadManager.shared.$statuses
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.modelCache = nil }
                .store(in: &cancellables)
        }

        // (Re)install the primary slot. Headless slots, if any, are kept.
        if let existing = primary {
            existing.cancellables.removeAll()
            slots[0] = EngineSlot(index: 0, engine: engine)
        } else {
            slots.append(EngineSlot(index: 0, engine: engine))
        }
        observe(slots[0])

        applyServerSetting()
        refreshSummary()
        pump()
    }

    private func observe(_ slot: EngineSlot) {
        let engine = slot.engine
        slot.cancellables.removeAll()
        engine.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak slot] _ in if let slot { self?.handleEngineState(slot) } }
            .store(in: &slot.cancellables)
        engine.$segments
            .throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self, weak slot] _ in if let slot { self?.syncAttached(slot) } }
            .store(in: &slot.cancellables)
        Publishers.Merge4(
            engine.$speakerNames.map { _ in () },
            engine.$pinnedQuotes.map { _ in () },
            engine.$detectedTitle.map { _ in () },
            engine.voiceprints.$identifications.map { _ in () })
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self, weak slot] _ in if let slot { self?.syncAttached(slot) } }
            .store(in: &slot.cancellables)
        engine.$sessionStartedAt
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak slot] _ in if let slot { self?.checkAttachment(slot) } }
            .store(in: &slot.cancellables)
        // Static sessions download the video separately; when it lands after
        // the transcript finished, upgrade the job's audio-only snapshot.
        engine.$playbackMediaURL
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak slot] url in if let slot { self?.handlePlaybackMediaChange(url, slot) } }
            .store(in: &slot.cancellables)
    }

    /// Start or stop the HTTP server to match Settings. Safe to call repeatedly.
    func applyServerSetting() {
        let d = UserDefaults.standard
        let enabled = d.bool(forKey: Self.enabledKey)
        let storedPort = d.integer(forKey: Self.portKey)
        let port = (1024...65535).contains(storedPort) ? storedPort : Self.defaultPort

        server.stop()
        if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
        guard enabled else {
            serverState = .stopped
            return
        }
        server.start(port: UInt16(port), handler: { request in
            await PortalJobQueue.shared.handle(request)
        }, onState: { state in
            PortalJobQueue.shared.serverState = state
        })
        // A server that sleeps is a server that's down, and App Nap throttles
        // timers in apps with no visible window. Hold an activity for as long
        // as the portal is on.
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "StreamScribe web portal is serving requests")
    }

    /// Settings changed the capacity: start waiting jobs, or let surplus idle
    /// headless engines go (a busy one finishes its job first).
    func capacityChanged() {
        trimIdleSlots()
        pump()
    }

    // MARK: - Slots

    private func slot(for job: PortalJob) -> EngineSlot? {
        guard let i = job.slotIndex, i < slots.count else { return nil }
        return slots[i]
    }

    /// A free engine for the next job: the primary when it's free (so the Mac
    /// shows the job), else a free headless engine, else a new headless
    /// engine if capacity allows. nil = everything is busy.
    private func freeSlot() -> EngineSlot? {
        if let p = primary, !p.isBusy { return p }
        // Only slots within the current capacity take new work, so lowering
        // the setting actually lowers concurrency (an idle-but-attached slot
        // above it isn't trimmed yet, but must not be fed either).
        if let free = slots.dropFirst().first(where: { $0.index < capacity && !$0.isBusy }) { return free }
        guard slots.count < capacity, primary != nil else { return nil }
        let slot = EngineSlot(index: slots.count, engine: TranscriptionEngine())
        slots.append(slot)
        observe(slot)
        print("[Portal] Added headless engine #\(slot.index) (capacity \(capacity)).")
        return slot
    }

    /// Drop idle headless engines beyond capacity, highest index first, so
    /// their models are released. Never the primary; never a busy slot or one
    /// still holding a finished transcript that the web is editing live.
    private func trimIdleSlots() {
        while slots.count > capacity, let last = slots.last, !last.isPrimary,
              !last.isBusy, last.attachedJobID == nil {
            last.cancellables.removeAll()
            last.engine.mediaCache.clear()   // its job's media is already snapshotted
            slots.removeLast()
            print("[Portal] Released idle headless engine #\(last.index).")
        }
    }

    // MARK: - Queue runner

    func pump() {
        guard !isPaused, primary != nil else { return }
        // Jobs behind one that can't start yet still start when a slot is free:
        // the queue is FIFO per slot, not strictly global.
        for job in jobs where job.status == .queued {
            guard let slot = freeSlot() else { break }
            // Claim the slot synchronously so a second pump() in the same
            // run-loop turn can't dispatch a second job to it.
            slot.dispatchingJobID = job.id
            if slot.isPrimary { isDispatching = true }
            refreshSummary()
            let id = job.id
            Task { await self.dispatch(id, on: slot) }
        }
    }

    private func dispatch(_ id: UUID, on slot: EngineSlot) async {
        await runDispatch(id, on: slot)
        slot.dispatchingJobID = nil
        slot.cancelDuringDispatch.remove(id)
        if slot.isPrimary { isDispatching = false }
        refreshSummary()
        // Processes the new session's current state if the job started, or
        // pumps the next job if it didn't. (A pump() inside runDispatch would
        // be a no-op: the slot is still dispatching there.)
        handleEngineState(slot)
    }

    private func runDispatch(_ id: UUID, on slot: EngineSlot) async {
        let engine = slot.engine
        guard var job = job(id), job.status == .queued else { return }

        // Final sync of the previous transcript before the engine lets go of it.
        syncAttached(slot)
        slot.attachedJobID = nil

        job.status = .preparing
        job.message = "Checking source…"
        job.startedAt = Date()
        job.slotIndex = slot.index
        update(job, saveNow: true)

        // 1. Probe. On the primary engine, mirror the link into the Mac's URL
        //    field and let the sidebar's onChange kick the probe (so the Mac
        //    shows what it's working on); headless engines probe directly.
        let input = job.input
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var probeKicked = false
        if slot.isPrimary {
            let generationBefore = engine.probeGeneration
            macURLMirror = input
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if engine.probeGeneration != generationBefore && engine.lastProbeInput == trimmed {
                    probeKicked = true
                    break
                }
            }
        }
        if !probeKicked { engine.beginProbe(for: input) }

        // 2. Let the probe settle (yt-dlp probes take up to ~15 s).
        let deadline = Date().addingTimeInterval(45)
        while engine.probeStatus == .probing && Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if slot.cancelDuringDispatch.contains(id) { break }
        }
        if slot.cancelDuringDispatch.remove(id) != nil {
            markCancelledBeforeStart(id)
            return
        }

        // If a session started on the Mac while we were probing, go back in line.
        if engine.state.isActive {
            requeue(id, message: "Waiting for a session started on the Mac to finish")
            return
        }

        // 3. Apply settings and start.
        let resolvedStatic: Bool?
        switch engine.probeStatus {
        case .finite: resolvedStatic = true
        case .live: resolvedStatic = false
        default: resolvedStatic = nil
        }
        slot.restoreItems = PortalSettingsApplier.apply(job.settings, resolvedStatic: resolvedStatic, engine: engine)

        if var j = self.job(id) {
            j.message = "Starting…"
            update(j)
        }
        let generationBeforeStart = engine.sessionGeneration
        await engine.start(urlString: input)

        // 4. Reconcile: did the engine take THIS session?
        guard engine.sessionGeneration != generationBeforeStart else {
            // start() returned at its `guard !state.isActive` — something else
            // got the engine first.
            restoreSettings(slot)
            if slot.cancelDuringDispatch.remove(id) != nil {
                // Stop was pressed while we were starting: honour it rather
                // than quietly putting the job back in line.
                markCancelledBeforeStart(id)
                return
            }
            requeue(id, message: "Waiting for a session started on the Mac to finish")
            return
        }
        if case .error(let message) = engine.state {
            // Early validation failure inside start() (bad URL, missing file…).
            // No snapshot: start() returns before resetting the transcript, so
            // the engine still holds the PREVIOUS session's segments.
            restoreSettings(slot)
            if var j = self.job(id) {
                j.status = .failed
                j.message = message
                j.finishedAt = Date()
                update(j, saveNow: true)
            }
            return
        }

        if var j = self.job(id) {
            j.engineSession = engine.sessionGeneration
            j.status = .preparing
            update(j)
        }
        slot.activeJobID = id
        slot.attachedJobID = id
        print("[Portal] Job \(id.uuidString.prefix(8)) started on engine #\(slot.index): \(job.displaySource)")

        // Stop pressed while start() was still running: honour it now that
        // there is a session to stop. (stopJob already recorded stoppedBy.)
        if slot.cancelDuringDispatch.remove(id) != nil {
            engine.stop()
        }
    }

    private func markCancelledBeforeStart(_ id: UUID) {
        guard var j = job(id) else { return }
        j.status = .cancelled
        j.message = "Cancelled before it started"
        j.finishedAt = Date()
        j.slotIndex = nil
        update(j, saveNow: true)
    }

    private func requeue(_ id: UUID, message: String) {
        guard var j = job(id) else { return }
        j.status = .queued
        j.message = message
        j.startedAt = nil
        j.slotIndex = nil
        update(j, saveNow: true)
        // pump() runs again when the engine goes idle (state sink).
    }

    // MARK: - Engine observation

    private func handleEngineState(_ slot: EngineSlot) {
        defer { refreshSummary() }
        guard !slot.isDispatching else { return }

        guard let id = slot.activeJobID, var job = job(id) else {
            pump()
            return
        }
        switch slot.engine.state {
        case .preparing(let label):
            job.status = .preparing
            job.message = label
            update(job)
        case .streaming:
            job.status = .running
            job.message = nil
            update(job)
        case .finishing:
            job.status = .finishing
            job.message = "Finishing up"
            update(job)
        case .finalizing(let label):
            job.status = .finishing
            job.message = label
            update(job)
        case .idle:
            finishActive(slot, error: nil)
        case .error(let message):
            finishActive(slot, error: message)
        }
    }

    private func finishActive(_ slot: EngineSlot, error: String?) {
        guard let id = slot.activeJobID else { return }
        syncAttached(slot)   // final transcript while the token still matches
        slot.activeJobID = nil
        restoreSettings(slot)
        guard var job = job(id) else { pump(); return }
        job.finishedAt = Date()
        if let error {
            job.status = .failed
            job.message = error
        } else {
            job.status = .completed
            if let who = job.stoppedBy {
                job.message = "Stopped by \(who)"
            } else if job.segments.isEmpty {
                job.message = "Finished — no speech was transcribed"
            } else {
                job.message = nil
            }
        }
        update(job, saveNow: true)
        print("[Portal] Job \(id.uuidString.prefix(8)) \(job.status.rawValue) on engine #\(slot.index) (\(job.segments.count) segments).")
        if job.isUpload {
            prepareUploadMedia(id)
        } else {
            snapshotEngineMedia(id)
        }
        trimIdleSlots()
        pump()
    }

    /// A new session (from anyone) replaces the engine's transcript → detach.
    /// Triggered by `$sessionStartedAt`, but decided by `sessionGeneration`:
    /// sessionStartedAt goes nil at every session END, which must not detach
    /// (the finished transcript is still on the Mac and still editable).
    private func checkAttachment(_ slot: EngineSlot) {
        guard let id = slot.attachedJobID, let job = job(id) else { return }
        if slot.engine.sessionGeneration != job.engineSession {
            slot.attachedJobID = nil
            saveNow(id)
            trimIdleSlots()
        }
    }

    private func isAttached(_ job: PortalJob) -> Bool {
        guard let slot = slot(for: job), slot.attachedJobID == job.id, let token = job.engineSession else { return false }
        return slot.engine.sessionGeneration == token
    }

    /// The engine still holding this job's session, if any.
    private func attachedEngine(_ job: PortalJob) -> TranscriptionEngine? {
        isAttached(job) ? slot(for: job)?.engine : nil
    }

    /// Copy the engine's transcript, names and pins into the attached job.
    private func syncAttached(_ slot: EngineSlot) {
        let engine = slot.engine
        guard let id = slot.attachedJobID, var job = job(id) else { return }
        guard isAttached(job) else {
            slot.attachedJobID = nil
            return
        }

        // Word timings are dropped from the snapshot: the portal and exporters
        // don't use them and they are most of the bytes on disk.
        let segments = engine.segments.map { seg -> TranscriptSegment in
            var copy = seg
            copy.words = nil
            return copy
        }
        var index = indexFor(job)
        let segmentsChanged = index.update(segments)

        var voiceprint: [String: String] = [:]
        var seen = Set<String>()
        for seg in segments {
            guard let label = seg.speaker, seen.insert(label).inserted else { continue }
            let info = engine.voiceprints.displayInfo(forClusterId: label)
            if info.isIdentified { voiceprint[label] = info.name }
        }
        let names = engine.speakerNames
        let pins = engine.pinnedQuotes
        let title = engine.detectedTitle ?? job.title
        let metaChanged = names != job.speakerNames || voiceprint != job.voiceprintNames
            || pins != job.pins || title != job.title
        if metaChanged { index.bumpMeta() }
        indexes[id] = index

        guard segmentsChanged || metaChanged || job.processedSeconds != engine.processedDurationSeconds else { return }
        job.segments = segments
        job.speakerNames = names
        job.voiceprintNames = voiceprint
        job.pins = pins
        job.title = title
        job.durationSeconds = engine.totalDurationSeconds
        job.processedSeconds = engine.processedDurationSeconds
        job.resolvedMode = engine.resolvedSessionMode.rawValue
        update(job)
    }

    /// Sync whichever slot holds this job (used before exports/transcripts).
    func syncIfAttached(_ job: PortalJob) {
        if let slot = slot(for: job), isAttached(job) { syncAttached(slot) }
    }

    // MARK: - Settings restore

    private func restoreSettings(_ slot: EngineSlot) {
        slot.engine.portalEngineChoiceActive = false
        // start() consumes the overrides; if it never ran (requeue, early
        // failure) they must not carry into a session someone starts on the Mac.
        slot.engine.nextSessionOverrides = nil
        guard !slot.restoreItems.isEmpty else { return }
        PortalSettingsApplier.restore(slot.restoreItems, engine: slot.engine)
        slot.restoreItems = []
    }

    /// Older builds applied some per-job settings by rewriting UserDefaults
    /// and saved a restore list in case the app quit mid-job. Those settings
    /// are now per-session overrides, so there is nothing to restore; put
    /// back whatever an older build left behind, then drop the key.
    private func restorePendingSettingsFromLastLaunch() {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: Self.pendingRestoreKey),
              let items = try? JSONDecoder().decode([PortalRestoreItem].self, from: data) else { return }
        for item in items.reversed() {
            let key: String
            let isBool: Bool
            if item.key.hasPrefix("ud.bool:") { key = String(item.key.dropFirst(8)); isBool = true }
            else if item.key.hasPrefix("ud.int:") { key = String(item.key.dropFirst(7)); isBool = false }
            else { continue }
            if let before = item.before {
                if isBool { d.set(before == "true", forKey: key) } else { d.set(Int(before) ?? 0, forKey: key) }
            } else {
                d.removeObject(forKey: key)
            }
        }
        print("[Portal] Restored \(items.count) setting(s) left over from an older build's interrupted job.")
        d.removeObject(forKey: Self.pendingRestoreKey)
    }

    // MARK: - Job storage

    func job(_ id: UUID) -> PortalJob? { jobs.first { $0.id == id } }

    func update(_ job: PortalJob, saveNow now: Bool = false) {
        if let i = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[i] = job
        } else {
            jobs.append(job)
        }
        if now { saveNow(job.id) } else { scheduleSave(job.id) }
        refreshSummary()
    }

    private func indexFor(_ job: PortalJob) -> PortalTranscriptIndex {
        if let existing = indexes[job.id] { return existing }
        var fresh = PortalTranscriptIndex()
        fresh.update(job.segments)
        fresh.bumpMeta()
        indexes[job.id] = fresh
        return fresh
    }

    static var rootDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("StreamScribe").appendingPathComponent("Portal")
    }
    private static var jobsDirectory: URL { rootDirectory.appendingPathComponent("jobs") }
    private static var uploadsDirectory: URL { rootDirectory.appendingPathComponent("uploads") }
    private static var mediaDirectory: URL { rootDirectory.appendingPathComponent("media") }
    private static var clipsDirectory: URL { rootDirectory.appendingPathComponent("clips") }
    private static var downloadsDirectory: URL { rootDirectory.appendingPathComponent("downloads") }
    private static var downloadsFile: URL { rootDirectory.appendingPathComponent("downloads.json") }
    private static func downloadFolder(_ id: UUID) -> URL { downloadsDirectory.appendingPathComponent(id.uuidString) }
    private static func mediaFolder(_ id: UUID) -> URL { mediaDirectory.appendingPathComponent(id.uuidString) }

    private static func jobFile(_ id: UUID) -> URL {
        jobsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        d.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }

    private func saveNow(_ id: UUID) {
        pendingSaves.remove(id)
        guard let job = job(id) else { return }
        do {
            try FileManager.default.createDirectory(at: Self.jobsDirectory, withIntermediateDirectories: true)
            let data = try Self.makeEncoder().encode(job)
            try data.write(to: Self.jobFile(id), options: .atomic)
        } catch {
            print("[Portal] Could not save job \(id.uuidString.prefix(8)): \(error.localizedDescription)")
        }
    }

    /// Coalesced save — a running job updates twice a second; disk gets it
    /// every 15 s (and immediately on every status change).
    private func scheduleSave(_ id: UUID) {
        guard pendingSaves.insert(id).inserted else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, self.pendingSaves.contains(id) else { return }
            self.saveNow(id)
        }
    }

    private func loadJobs() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: Self.jobsDirectory, includingPropertiesForKeys: nil) else { return }
        let decoder = Self.makeDecoder()
        var loaded: [PortalJob] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  var job = try? decoder.decode(PortalJob.self, from: data) else {
                print("[Portal] Skipping unreadable job file \(file.lastPathComponent)")
                continue
            }
            if job.status.isOnEngine {
                job.status = .interrupted
                job.message = "StreamScribe quit while this job was running. The transcript up to that point is kept."
                job.finishedAt = job.finishedAt ?? Date()
            }
            loaded.append(job)
        }
        jobs = loaded.sorted { $0.createdAt < $1.createdAt }
        for job in jobs where job.status == .interrupted { saveNow(job.id) }
        // A media conversion cut off by a quit: uploads can be redone from
        // the upload; a URL job's source cache is gone, so it has no player.
        for job in jobs where job.mediaState == "preparing" {
            if job.isUpload {
                prepareUploadMedia(job.id)
            } else if let path = job.mediaPath, FileManager.default.fileExists(atPath: path) {
                var j = job
                j.mediaState = "ready"
                update(j, saveNow: true)
            } else {
                // The remux works from a copy in the job's own folder, which
                // survives a quit — redo it rather than giving up.
                let folder = Self.mediaFolder(job.id)
                let source = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
                    .first { $0.lastPathComponent.hasPrefix("session-source.") }
                if let source {
                    convertMedia(job.id, input: source, output: folder.appendingPathComponent("session.mp4"),
                                 transcode: false, deleteInputAfter: true)
                } else {
                    markMediaUnavailable(job.id)
                }
            }
        }
        print("[Portal] Loaded \(jobs.count) job(s); \(jobs.filter { $0.status == .queued }.count) queued.")
    }

    private func deleteJobFiles(_ job: PortalJob) {
        let fm = FileManager.default
        try? fm.removeItem(at: Self.jobFile(job.id))
        try? fm.removeItem(at: Self.mediaFolder(job.id))
        if let dir = job.uploadDirectory,
           !jobs.contains(where: { $0.id != job.id && $0.uploadDirectory == dir }) {
            try? fm.removeItem(at: URL(fileURLWithPath: dir))
        }
    }

    private func applyRetention() {
        cleanupOldClips()
        applyDownloadRetention()
        let d = UserDefaults.standard
        let days = d.object(forKey: Self.retentionDaysKey) == nil
            ? Self.defaultRetentionDays : d.integer(forKey: Self.retentionDaysKey)
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let expired = jobs.filter {
            $0.status.isTerminal && ($0.finishedAt ?? $0.createdAt) < cutoff && !isAttached($0)
        }
        guard !expired.isEmpty else { return }
        for job in expired {
            jobs.removeAll { $0.id == job.id }
            indexes[job.id] = nil
            deleteJobFiles(job)
        }
        print("[Portal] Retention: removed \(expired.count) job(s) older than \(days) day(s).")
        refreshSummary()
    }

    /// Upload folders no job refers to, older than a day, are abandoned uploads.
    private func cleanupStaleUploads() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: Self.uploadsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let referenced = Set(jobs.compactMap { $0.uploadDirectory })
        let cutoff = Date().addingTimeInterval(-86_400)
        for dir in dirs where !referenced.contains(dir.path) {
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? fm.removeItem(at: dir) }
        }
    }

    private func refreshSummary() {
        let queued = jobs.filter { $0.status == .queued }.count
        var parts: [String] = []
        let running = slots.compactMap { $0.activeJobID ?? $0.dispatchingJobID }.compactMap { job($0) }
        runningCount = running.count
        if running.count == 1, let job = running.first {
            parts.append("Running: \(job.title ?? job.displaySource)")
        } else if running.count > 1 {
            parts.append("Running \(running.count) jobs")
        }
        if queued > 0 { parts.append("\(queued) queued") }
        if isPaused { parts.append("queue paused") }
        let text = parts.isEmpty ? "Idle — \(jobs.count) job(s) on file" : parts.joined(separator: " · ")
        if text != summary { summary = text }
    }

    // MARK: - Media downloads
    //
    // The web form of the Mac sidebar's "Download Video…": the Mini fetches the
    // link's media with the same VideoDownloadService (yt-dlp / ffmpeg, same
    // cookies, proxy and TLS settings, audio-only → mp3), keeps the file in
    // Portal/downloads/<id>/ and the browser then fetches it from there. Each
    // download gets its own service instance, so web downloads never block or
    // show up in the Mac window's download row. Up to maxConcurrentDownloads
    // run at once; the rest queue. Files are swept after a few days.

    private func download(_ id: UUID) -> PortalMediaDownload? { downloads.first { $0.id == id } }

    private func updateDownload(_ dl: PortalMediaDownload, save: Bool = true) {
        if let i = downloads.firstIndex(where: { $0.id == dl.id }) { downloads[i] = dl } else { downloads.append(dl) }
        if save { saveDownloads() }
    }

    private func downloadDTO(_ dl: PortalMediaDownload, _ who: PortalIdentity) -> PortalMediaDownloadDTO {
        PortalMediaDownloadDTO(
            id: dl.id.uuidString, url: dl.url, title: dl.title, status: dl.status.rawValue,
            progress: dl.progress, message: dl.message,
            fileName: dl.filePath.map { URL(fileURLWithPath: $0).lastPathComponent },
            sizeBytes: dl.sizeBytes, submittedBy: dl.submittedBy, createdAt: dl.createdAt,
            finishedAt: dl.finishedAt, canManage: isAdmin(who) || dl.submittedBy == who.email)
    }

    private func createDownload(_ request: PortalHTTPRequest, _ who: PortalIdentity) async -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalCreateDownloadBody.self) else {
            return .error(400, "Expected {\"url\": \"https://…\"}")
        }
        let checked = Self.validateSubmittedURL(body.url)
        guard let url = checked.url else { return .error(422, checked.problem ?? "Invalid link") }
        // Same link already queued or in progress for anyone → hand that one back.
        if let existing = downloads.first(where: { $0.url == url.absoluteString && $0.status.isActive }) {
            return .dto(downloadDTO(existing, who))
        }
        let active = downloads.filter { $0.status.isActive }.count
        guard active < 20 else { return .error(429, "Too many downloads are waiting; try again in a few minutes") }
        let dl = PortalMediaDownload(url: url.absoluteString, submittedBy: who.email)
        updateDownload(dl)
        print("[Portal] Download requested by \(who.email): \(url.absoluteString)")
        pumpDownloads()
        return .dto(downloadDTO(download(dl.id) ?? dl, who), status: 201)
    }

    private func pumpDownloads() {
        let running = downloads.filter { $0.status == .resolving || $0.status == .downloading }.count
        var free = Self.maxConcurrentDownloads - running
        for dl in downloads where dl.status == .queued && free > 0 {
            free -= 1
            runDownload(dl.id)
        }
    }

    private func runDownload(_ id: UUID) {
        guard var dl = download(id), dl.status == .queued else { return }
        let active = ActiveDownload()
        activeDownloads[id] = active
        dl.status = .resolving
        dl.startedAt = Date()
        dl.message = "Checking the link…"
        updateDownload(dl)
        let urlString = dl.url

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let url = URL(string: urlString) else { self.finishDownload(id, failed: "Invalid link"); return }

            // Title for the filename and the live-vs-recording verdict, from the
            // same cached check the form uses. A live stream never ends, so it
            // can't be downloaded — the Mac hides its button for those too.
            let probe = await self.probeResult(for: url, allowBusy: false)
            guard let current = self.download(id), current.status == .resolving else { return }
            if active.cancelRequested { self.finishDownload(id, cancelled: true); return }
            if probe.kind == "live" {
                self.finishDownload(id, failed: "This is a live stream, so there's no file to download yet. Transcribe it instead, or try again once the broadcast has ended.")
                return
            }
            var titled = current
            titled.title = probe.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            if titled.title?.isEmpty == true { titled.title = nil }
            titled.message = "Starting download…"
            self.updateDownload(titled, save: false)

            // Portal/player pages → direct media, as the Mac's button does.
            let resolved = await TranscriptionEngine.resolvedMediaURL(for: url) ?? url
            guard let again = self.download(id), again.status == .resolving else { return }
            if active.cancelRequested { self.finishDownload(id, cancelled: true); return }

            let folder = Self.downloadFolder(id)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                self.finishDownload(id, failed: "Couldn't create the download folder: \(error.localizedDescription)")
                return
            }
            let base = Self.safeFilename(titled.title ?? "Video")
            let dest = folder.appendingPathComponent(base + ".mp4")

            let service = VideoDownloadService()
            active.service = service
            var started = again
            started.status = .downloading
            started.progress = 0
            self.updateDownload(started)
            // The service publishes progress/status; mirror them into the
            // record (progress isn't saved to disk — status changes are).
            active.cancellable = service.objectWillChange
                .throttle(for: .milliseconds(400), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak self] _ in self?.mirrorDownload(id) }
            service.downloadVideo(from: resolved, to: dest)
        }
    }

    private func mirrorDownload(_ id: UUID) {
        guard let active = activeDownloads[id], let service = active.service, var dl = download(id) else { return }
        if service.isDownloading {
            guard dl.status == .downloading else { return }
            let changed = dl.progress != service.progress || dl.message != service.statusText
            dl.progress = service.progress
            dl.message = service.statusText
            if changed { updateDownload(dl, save: false) }
            return
        }
        // Finished one way or another. (objectWillChange fires before the
        // change lands; the main-queue hop above means we read the final state.)
        guard dl.status == .downloading else { return }
        if let saved = service.savedURL {
            finishDownload(id, saved: saved)
        } else if active.cancelRequested || service.statusText == "Cancelled" {
            finishDownload(id, cancelled: true)
        } else {
            finishDownload(id, failed: service.lastError ?? "The download failed")
        }
    }

    private func finishDownload(_ id: UUID, saved: URL? = nil, failed: String? = nil, cancelled: Bool = false) {
        guard var dl = download(id), dl.status.isActive else { return }
        activeDownloads[id] = nil
        dl.finishedAt = Date()
        if let saved {
            dl.status = .completed
            dl.progress = 1
            dl.filePath = saved.path
            dl.sizeBytes = (try? FileManager.default.attributesOfItem(atPath: saved.path))?[.size] as? Int64
            dl.message = nil
            print("[Portal] Download ready: \(saved.lastPathComponent)")
        } else if cancelled {
            dl.status = .cancelled
            dl.message = "Cancelled"
            try? FileManager.default.removeItem(at: Self.downloadFolder(id))
        } else {
            dl.status = .failed
            dl.message = Self.friendlyDownloadError(failed ?? "The download failed")
            try? FileManager.default.removeItem(at: Self.downloadFolder(id))
            print("[Portal] Download failed: \(failed ?? "?")")
        }
        updateDownload(dl)
        pumpDownloads()
    }

    /// yt-dlp's stderr dump is pages long; keep the line that says why.
    private static func friendlyDownloadError(_ raw: String) -> String {
        let lines = raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if let err = lines.last(where: { $0.hasPrefix("ERROR:") }) {
            return String(err.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces)
        }
        let flat = raw.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 300 ? String(flat.prefix(300)) + "…" : flat
    }

    private func cancelDownload(_ dl: PortalMediaDownload, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard isAdmin(who) || dl.submittedBy == who.email else { return .error(403, "You can only cancel your own downloads") }
        guard dl.status.isActive else { return .dto(downloadDTO(dl, who)) }
        if let active = activeDownloads[dl.id] {
            active.cancelRequested = true
            if let service = active.service, service.isDownloading {
                service.cancel()   // the service's finish lands in mirrorDownload
            } else {
                // .resolving: runDownload checks cancelRequested after each
                // await; the link check can take a while, so say so meanwhile.
                var waiting = dl
                waiting.message = "Cancelling…"
                updateDownload(waiting, save: false)
            }
        } else {
            finishDownload(dl.id, cancelled: true)   // still queued
        }
        return .dto(downloadDTO(download(dl.id) ?? dl, who))
    }

    private func deleteDownload(_ dl: PortalMediaDownload, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard isAdmin(who) || dl.submittedBy == who.email else { return .error(403, "You can only remove your own downloads") }
        guard !dl.status.isActive else { return .error(409, "Cancel the download first") }
        downloads.removeAll { $0.id == dl.id }
        try? FileManager.default.removeItem(at: Self.downloadFolder(dl.id))
        saveDownloads()
        return .ok()
    }

    private func downloadFileResponse(_ dl: PortalMediaDownload, _ request: PortalHTTPRequest) -> PortalHTTPResponse {
        guard dl.status == .completed, let path = dl.filePath else {
            return .error(404, "That download isn't ready")
        }
        let url = URL(fileURLWithPath: path)
        // Only ever serve from the downloads folder, whatever the saved record says.
        guard url.standardizedFileURL.path.hasPrefix(Self.downloadsDirectory.standardizedFileURL.path + "/") else {
            return .error(404, "That download isn't available")
        }
        return .file(url, contentType: Self.mimeType(for: url), rangeHeader: request.header("range"),
                     downloadName: url.lastPathComponent)
    }

    private func loadDownloads() {
        guard let data = try? Data(contentsOf: Self.downloadsFile),
              var loaded = try? Self.makeDecoder().decode([PortalMediaDownload].self, from: data) else { return }
        for i in loaded.indices where loaded[i].status.isActive {
            loaded[i].status = .failed
            loaded[i].message = "StreamScribe quit while this was downloading. Request it again."
            loaded[i].finishedAt = loaded[i].finishedAt ?? Date()
            try? FileManager.default.removeItem(at: Self.downloadFolder(loaded[i].id))
        }
        // A file removed by hand → don't offer a dead link.
        for i in loaded.indices where loaded[i].status == .completed {
            if let p = loaded[i].filePath, !FileManager.default.fileExists(atPath: p) {
                loaded[i].status = .failed
                loaded[i].message = "The file is no longer on the Mac Mini."
                loaded[i].filePath = nil
            }
        }
        downloads = loaded.sorted { $0.createdAt < $1.createdAt }
        saveDownloads()
    }

    /// Coalesced whole-list save (the list is small; progress isn't saved).
    private func saveDownloads() {
        guard !downloadsSaveScheduled else { return }
        downloadsSaveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.downloadsSaveScheduled = false
            do {
                try FileManager.default.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
                let data = try Self.makeEncoder().encode(self.downloads)
                try data.write(to: Self.downloadsFile, options: .atomic)
            } catch {
                print("[Portal] Could not save downloads list: \(error.localizedDescription)")
            }
        }
    }

    private func applyDownloadRetention() {
        let d = UserDefaults.standard
        let days = d.object(forKey: Self.downloadRetentionDaysKey) == nil
            ? Self.defaultDownloadRetentionDays : d.integer(forKey: Self.downloadRetentionDaysKey)
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let expired = downloads.filter { !$0.status.isActive && ($0.finishedAt ?? $0.createdAt) < cutoff }
        guard !expired.isEmpty else { return }
        for dl in expired {
            downloads.removeAll { $0.id == dl.id }
            try? FileManager.default.removeItem(at: Self.downloadFolder(dl.id))
        }
        saveDownloads()
        print("[Portal] Retention: removed \(expired.count) download(s) older than \(days) day(s).")
    }

    // MARK: - Public share links
    //
    // /s/<token> serves the portal page in share mode; everything it calls is
    // under /s/<token>/api/… so ONE Cloudflare Access app on "/s/*" with a
    // Bypass policy opens exactly these paths and nothing else. The token is
    // the only credential, so the router below is a whitelist: the shared
    // job's transcript, recording, clips and exports, and the same edits a
    // signed-in colleague who doesn't own the job could make. No job list, no
    // other jobs, no queue, no stop/retry/delete, no sentence deletion.

    private var shareClipsInFlight = 0

    private func sharedJob(_ token: String) -> PortalJob? {
        // Tokens are 43 base64url characters; reject anything else outright.
        guard token.count == 43,
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return jobs.first { $0.shareToken == token }
    }

    private func handleShared(_ request: PortalHTTPRequest) async -> PortalHTTPResponse {
        let c = request.pathComponents
        let method = request.method
        guard c.count >= 2 else { return .error(404, "Not found") }
        let rest = Array(c.dropFirst(2))
        // The page itself is static: serve it for any token and let it ask
        // /api/status, so a turned-off link shows a friendly message.
        if method == "GET" && (rest.isEmpty || rest == ["index.html"]) {
            return .html(PortalPage.html)
        }
        guard let job = sharedJob(c[1]) else {
            return .error(404, "This share link has been turned off or doesn't exist.")
        }
        guard rest.first == "api" else { return .error(404, "Not found") }
        if method == "POST" && request.header("x-streamscribe-portal") != "1" {
            return .error(403, "Missing portal request header")
        }
        let r = Array(rest.dropFirst())
        if method == "GET" && r == ["status"] {
            return .dto(shareStatusDTO(job))
        }
        guard r.count >= 2, r[0] == "jobs", UUID(uuidString: r[1]) == job.id else {
            return .error(404, "Not found")
        }
        let action = r.count >= 3 ? r[2] : ""
        let allowed: Bool
        switch (method, action) {
        case ("GET", ""), ("GET", "transcript"), ("GET", "export"), ("GET", "media"), ("HEAD", "media"),
             ("GET", "clip"), ("GET", "identities"),
             ("POST", "speakers"), ("POST", "segments"), ("POST", "pins"):
            allowed = true
        default:
            allowed = false
        }
        guard allowed else { return .error(403, "That isn't available through a share link") }
        // View-only links: every POST on the whitelist is an edit.
        if method == "POST" && !job.shareAllowsEdits {
            return .error(403, "This link is view-only")
        }
        if method == "POST" {
            // Edits through a link have no signed-in name; keep a trail.
            let ip = request.header("cf-connecting-ip") ?? "local"
            // Fixed vocabulary only — the decoded path could carry a newline.
            let sub = r.count >= 4 && ["identify", "reassign", "text", "delete", "restore"].contains(r[3]) ? "/" + r[3] : ""
            print("[Portal] Share-link edit \(action)\(sub) on job \(job.id.uuidString.prefix(8)) from \(ip.filter { !$0.isNewline }).")
        }
        if action == "clip" {
            // Each clip runs ffmpeg; cap what people who aren't signed in can start.
            guard shareClipsInFlight < 5 else {
                return .error(429, "Other clips are being prepared — try again in a moment")
            }
            shareClipsInFlight += 1
            defer { shareClipsInFlight -= 1 }
            return await handleJob(job, r, method, request, .shareLink)
        }
        return await handleJob(job, r, method, request, .shareLink)
    }

    /// Job notes for a public viewer: no names ("Stopped by …") and no raw
    /// error text (local paths, tool output).
    static func publicMessage(_ job: PortalJob) -> String? {
        switch job.status {
        case .failed: return "This transcript couldn't be completed."
        case .interrupted: return "Transcription was interrupted. The transcript up to that point is kept."
        case .completed where job.segments.isEmpty: return "Finished — no speech was transcribed."
        default: return nil
        }
    }

    private func shareStatusDTO(_ job: PortalJob) -> PortalShareStatusDTO {
        PortalShareStatusDTO(
            shared: true,
            jobId: job.id.uuidString,
            options: .init(exportFormats: Self.exportFormatOptions,
                           speakerPlacements: Self.speakerPlacementOptions),
            defaults: .init(export: Self.macExportOptionsDTO()),
            epoch: epoch)
    }

    /// 256 bits from the system CSPRNG, base64url without padding (43 chars).
    private static func makeShareToken() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Anyone signed in can share a transcript (and turn the link off) — but
    /// never someone who is only holding a share link. Asking again returns
    /// the existing link rather than replacing it.
    private func canShare(_ who: PortalIdentity) -> Bool { !who.isShareLink }

    /// Creates the link, or — when one exists — changes what it allows.
    /// Body {"canEdit": true|false}; a new link without one is view-only.
    private func createShareLink(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard canShare(who) else { return .error(403, "Share links can't create other share links") }
        var wanted: Bool? = nil
        if !request.body.isEmpty {
            guard let body = request.decodeBody(PortalShareBody.self) else {
                return .error(400, "Expected {\"canEdit\": true|false}")
            }
            wanted = body.canEdit
        }
        let j = setShareLink(job.id, canEdit: wanted, by: who) ?? job
        return .dto(jobDTO(j, who))
    }

    /// Creates the job's share link if it has none (view-only unless
    /// `canEdit`), or changes what an existing one allows. Shared by the
    /// portal and the agent API; callers check `canShare` first.
    func setShareLink(_ id: UUID, canEdit wanted: Bool?, by who: PortalIdentity) -> PortalJob? {
        guard var j = self.job(id) else { return nil }
        if j.shareToken == nil {
            j.shareToken = Self.makeShareToken()
            j.sharedBy = who.email
            j.sharedAt = Date()
            j.shareCanEdit = wanted ?? false
            update(j, saveNow: true)
            print("[Portal] Share link (\(j.shareAllowsEdits ? "can edit" : "view only")) created for job \(j.id.uuidString.prefix(8)) by \(who.email).")
        } else if let wanted, wanted != j.shareAllowsEdits {
            j.shareCanEdit = wanted
            update(j, saveNow: true)
            print("[Portal] Share link for job \(j.id.uuidString.prefix(8)) set to \(wanted ? "can edit" : "view only") by \(who.email).")
        }
        return j
    }

    private func removeShareLink(_ job: PortalJob, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard canShare(who) else { return .error(403, "Share links can't be turned off from the link itself") }
        var j = self.job(job.id) ?? job
        if j.shareToken != nil {
            j.shareToken = nil
            j.sharedBy = nil
            j.sharedAt = nil
            j.shareCanEdit = nil
            update(j, saveNow: true)
            print("[Portal] Share link turned off for job \(j.id.uuidString.prefix(8)) by \(who.email).")
        }
        return .dto(jobDTO(j, who))
    }

    // MARK: - Identity

    private func identity(for request: PortalHTTPRequest) -> PortalIdentity? {
        if let email = request.header("cf-access-authenticated-user-email")?
            .trimmingCharacters(in: .whitespaces), !email.isEmpty {
            return PortalIdentity(email: email.lowercased(), isLocal: false)
        }
        // Came through Cloudflare (or any reverse proxy) but WITHOUT an Access
        // identity → the hostname isn't protected by an Access policy. Fail
        // closed rather than serve an open transcription server.
        if request.header("cf-connecting-ip") != nil || request.header("cf-ray") != nil
            || request.header("x-forwarded-for") != nil {
            return nil
        }
        // The listener is loopback-only, so this is a browser on the Mac itself
        // — but only if it ASKED for this Mac by name. A page on another site
        // that DNS-rebinds its own hostname to 127.0.0.1 arrives with that
        // hostname in Host, and must not be treated as the local admin.
        guard Self.isLoopbackHost(request.header("host")) else { return nil }
        return PortalIdentity(email: "local", isLocal: true)
    }

    /// "." / ".." segments or backslashes anywhere in the decoded path.
    static func unsafePathProblem(_ path: String) -> String? {
        if path.contains("\\") { return "Backslashes aren't allowed in paths" }
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) where segment == "." || segment == ".." {
            return "Relative path segments aren't allowed"
        }
        return nil
    }

    /// Host header names this Mac's loopback interface (any port).
    static func isLoopbackHost(_ header: String?) -> Bool {
        guard var host = header?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return false }
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private func adminEmails() -> Set<String> {
        let raw = UserDefaults.standard.string(forKey: Self.adminEmailsKey) ?? ""
        return Set(raw.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty })
    }

    private func isAdmin(_ who: PortalIdentity) -> Bool {
        guard !who.isShareLink else { return false }
        return who.isLocal || adminEmails().contains(who.email)
    }

    /// PRIVATE BY DEFAULT (2026-12-02). A signed-in person sees and can
    /// open only the transcripts they submitted; admins (Settings → Web
    /// Portal, and the portal on the Mini itself) see everyone's, for
    /// troubleshooting. Every route that reads or changes a job goes
    /// through this, and a job you can't view answers exactly like one
    /// that doesn't exist. Share links and agent keys don't come through
    /// here — each has its own route confined to its own job(s). Internal
    /// person-to-person sharing, when it's built, is one more clause here.
    private func canView(_ job: PortalJob, _ who: PortalIdentity) -> Bool {
        guard !who.isShareLink else { return false }
        return isAdmin(who) || job.submittedBy == who.email
    }

    private func canView(_ dl: PortalMediaDownload, _ who: PortalIdentity) -> Bool {
        guard !who.isShareLink else { return false }
        return isAdmin(who) || dl.submittedBy == who.email
    }

    private func canManage(_ job: PortalJob, _ who: PortalIdentity) -> Bool {
        guard !who.isShareLink else { return false }
        return isAdmin(who) || job.submittedBy == who.email
    }

    // MARK: - HTTP routing

    func handle(_ request: PortalHTTPRequest) async -> PortalHTTPResponse {
        // PATH CONFUSION GUARD. Cloudflare decides Access vs. Bypass on the
        // NORMALIZED path (dot segments removed, backslashes turned into
        // slashes), but we receive the raw one. "/api/jobs/x/../../agent/y"
        // is a bypassed /api/agent/y to Cloudflare and an Access-protected
        // /api/jobs/… route here. Nothing legitimate sends such paths, so
        // refuse them outright rather than try to normalize the same way.
        if let problem = Self.unsafePathProblem(request.path) {
            return .error(400, problem)
        }
        // Public share links come first: Cloudflare Access is set to BYPASS
        // /s/*, so these requests arrive with no signed-in identity. They are
        // authorised by the token alone and confined to that one job.
        if request.pathComponents.first == "s" {
            return await handleShared(request)
        }
        // Agents: Cloudflare Access is bypassed for /api/agent/* too; an API
        // key authorises them, confined to the jobs that key created.
        if request.pathComponents.count >= 2, request.pathComponents[0] == "api",
           request.pathComponents[1] == "agent" {
            return await handleAgent(request)
        }
        guard let who = identity(for: request) else {
            return .error(403, "This portal must be reached through Cloudflare Access. The hostname is not protected by an Access policy.")
        }
        let c = request.pathComponents
        let method = request.method

        if method == "GET" && (c.isEmpty || c == ["index.html"]) {
            return .html(PortalPage.html)
        }
        if method == "GET" && c == ["healthz"] {
            return .json(["ok": "true"])
        }
        guard c.first == "api" else { return .error(404, "Not found") }

        // CSRF guard: browsers won't attach a custom header cross-site without a
        // CORS preflight, which this server never approves.
        if method == "POST" && request.header("x-streamscribe-portal") != "1" {
            return .error(403, "Missing portal request header")
        }

        let r = Array(c.dropFirst())
        switch (method, r.count) {
        case ("GET", 1) where r[0] == "status":
            return .dto(statusDTO(who))
        case ("GET", 1) where r[0] == "jobs":
            return .dto(jobs.reversed().filter { canView($0, who) }.map { jobDTO($0, who) })
        case ("POST", 1) where r[0] == "jobs":
            return createURLJob(request, who)
        case ("POST", 2) where r[0] == "queue" && r[1] == "pause":
            guard isAdmin(who) else { return .error(403, "Only portal admins can pause the queue") }
            guard let body = request.decodeBody(PortalPauseBody.self) else { return .error(400, "Expected {\"paused\": true|false}") }
            isPaused = body.paused
            return .dto(statusDTO(who))
        case ("POST", 1) where r[0] == "uploads":
            return createUpload(request, who)
        case ("POST", 1) where r[0] == "probe":
            return await probeLink(request)
        case ("POST", 2) where r[0] == "models" && r[1] == "download":
            return startModelDownload(request, who)
        case ("GET", 1) where r[0] == "downloads":
            return .dto(downloads.reversed().filter { canView($0, who) }.map { downloadDTO($0, who) })
        case ("POST", 1) where r[0] == "downloads":
            return await createDownload(request, who)
        case ("GET", 3) where r[0] == "downloads" && r[2] == "file", ("HEAD", 3) where r[0] == "downloads" && r[2] == "file":
            guard let id = UUID(uuidString: r[1]), let dl = download(id), canView(dl, who) else { return .error(404, "Unknown download") }
            return downloadFileResponse(dl, request)
        case ("POST", 3) where r[0] == "downloads":
            guard let id = UUID(uuidString: r[1]), let dl = download(id), canView(dl, who) else { return .error(404, "Unknown download") }
            switch r[2] {
            case "cancel": return cancelDownload(dl, who)
            case "delete": return deleteDownload(dl, who)
            default: return .error(404, "Not found")
            }
        case ("POST", 3) where r[0] == "uploads":
            guard let id = UUID(uuidString: r[1]) else { return .error(404, "Unknown upload") }
            switch r[2] {
            case "chunk": return receiveChunk(id, request, who)
            case "finish": return finishUpload(id, request, who)
            case "abort": return abortUpload(id, who)
            default: return .error(404, "Not found")
            }
        default:
            break
        }

        // /api/jobs/{id}/…
        guard r.count >= 2, r[0] == "jobs", let id = UUID(uuidString: r[1]), let job = job(id),
              canView(job, who) else {
            return .error(404, "Not found")
        }
        return await handleJob(job, r, method, request, who)
    }

    /// Routes under /api/jobs/{id}/… — `r` is the path after /api.
    private func handleJob(_ job: PortalJob, _ r: [String], _ method: String,
                           _ request: PortalHTTPRequest, _ who: PortalIdentity) async -> PortalHTTPResponse {
        let action = r.count >= 3 ? r[2] : ""
        switch (method, action) {
        case ("GET", ""):
            return .dto(jobDTO(job, who))
        case ("GET", "transcript"):
            let since = Int(request.query["since"] ?? "") ?? 0
            return transcriptResponse(job, since: since, clientEpoch: request.query["epoch"] ?? "", who: who)
        case ("GET", "export"):
            return exportResponse(job, request)
        case ("GET", "media"), ("HEAD", "media"):
            return mediaResponse(job, request)
        case ("GET", "clip"):
            return await clipResponse(job, request)
        case ("POST", "stop"):
            return stopJob(job, who)
        case ("POST", "retry"):
            return retryJob(job, who)
        case ("POST", "delete"):
            return deleteJob(job, who)
        case ("POST", "share") where r.count == 3:
            return createShareLink(job, request, who)
        case ("POST", "share") where r.count == 4 && r[3] == "delete":
            return removeShareLink(job, who)
        case ("POST", "speakers") where r.count == 3:
            return renameSpeaker(job, request, who)
        case ("POST", "speakers") where r.count == 4 && r[3] == "identify":
            return identifySpeaker(job, request, who)
        case ("GET", "identities"):
            return .dto(identitiesDTO(job, who))
        case ("POST", "segments") where r.count == 4:
            switch r[3] {
            case "reassign": return reassignSegments(job, request, who)
            case "text": return editSegmentText(job, request, who)
            case "delete": return deleteSegments(job, request, who)
            case "restore": return restoreSegments(job, request, who)
            default: return .error(404, "Not found")
            }
        case ("POST", "pins") where r.count == 3:
            return addPin(job, request, who)
        case ("POST", "pins") where r.count == 5 && r[4] == "delete":
            guard let pinID = UUID(uuidString: r[3]) else { return .error(404, "Unknown pin") }
            return removePin(job, pinID, who)
        default:
            return .error(404, "Not found")
        }
    }

    // MARK: - Endpoints: status / jobs

    private func statusDTO(_ who: PortalIdentity) -> PortalStatusDTO {
        // "engine" in the status payload describes the Mac window's engine;
        // concurrent headless jobs are reported in `running`.
        let engine = primary?.engine
        let state = engine?.state ?? .idle
        let busyWithMac = state.isActive && primary?.activeJobID == nil && !isDispatching
        let d = UserDefaults.standard
        let allRunning = slots.compactMap { $0.activeJobID ?? $0.dispatchingJobID }
        // Other people's running jobs count toward "busy" but aren't named:
        // no ids, and no title of a job this person can't open.
        let runningIDs = allRunning.filter { id in job(id).map { canView($0, who) } ?? false }.map(\.uuidString)
        let primaryJob = (primary?.activeJobID ?? primary?.dispatchingJobID).flatMap { job($0) }
        let mayNameTitle = primaryJob.map { canView($0, who) } ?? isAdmin(who)

        let languages = TranscriptionEngine.availableLanguages.map {
            PortalOptionDTO(id: $0.code ?? "auto", label: $0.name)
        }
        return PortalStatusDTO(
            me: .init(email: who.email, isLocal: who.isLocal, isAdmin: isAdmin(who)),
            engine: .init(
                label: state.displayLabel,
                active: state.isActive,
                busyWithMacSession: busyWithMac,
                title: mayNameTitle ? engine?.detectedTitle : nil,
                activeJobId: runningIDs.first),
            queue: .init(paused: isPaused, queued: jobs.filter { $0.status == .queued }.count,
                         running: runningIDs, runningCount: allRunning.count, capacity: capacity),
            options: .init(
                modes: [.init(id: "auto", label: "Auto (detect live vs. recording)"),
                        .init(id: "live", label: "Live"),
                        .init(id: "static", label: "Recording (whole-file, best speaker labels)")],
                engines: [.init(id: "auto", label: "Auto"),
                          .init(id: "whisperKit", label: "WhisperKit"),
                          .init(id: "parakeet", label: "Parakeet"),
                          .init(id: "canary", label: "Canary")],
                // Short names, as in the Mac sidebar's compact labels.
                diarizers: [.init(id: "fluidAudio", label: "FluidAudio"),
                            .init(id: "speakerKit", label: "SpeakerKit"),
                            .init(id: "sortformer", label: "Sortformer"),
                            .init(id: "off", label: "Off")],
                languages: languages,
                exportFormats: Self.exportFormatOptions,
                models: downloadedModels(),
                downloads: downloadStates(),
                speakerPlacements: Self.speakerPlacementOptions,
                uploadExtensions: Self.uploadExtensions,
                maxUploadBytes: Self.maxUploadBytes,
                chunkBytes: Self.uploadChunkBytes),
            defaults: .init(
                mode: engine?.sessionMode.rawValue ?? "auto",
                // Always Auto: the Mac's own engine field shows whatever the
                // per-mode default last picked, which isn't a choice anyone made.
                engine: "auto",
                models: [
                    "whisperKit": engine?.whisperModelName ?? TranscriptionEngine.defaultWhisperModel,
                    "parakeet": engine?.parakeetModelName ?? TranscriptionEngine.defaultParakeetModel,
                ],
                export: Self.macExportOptionsDTO(),
                diarization: engine.map { PortalJobSettings.id(for: $0.diarizationEngine) } ?? "fluidAudio",
                language: engine?.selectedLanguageCode ?? "auto",
                expectedSpeakers: TranscriptionEngine.expectedSpeakerCount,
                liveFromStart: AudioStreamExtractor.liveFromStartEnabled,
                cleanup: d.bool(forKey: TranscriptCleanupService.enabledKey)),
            epoch: epoch)
    }

    // MARK: - Link check (probe before submitting)

    /// Check a pasted link the way the Mac's URL field does — live vs
    /// recording, duration, title, or why it can't be read — WITHOUT using
    /// the engine's probe. That probe is a single shared slot (beginProbe
    /// cancels the previous one, and start() reuses its cached duration),
    /// so web users checking links would cancel the Mac's own probe or the
    /// one the dispatcher runs just before starting a job.
    /// `TranscriptionEngine.probeForPortal` runs the same resolution and
    /// per-source strategy with no shared state, so any number can overlap
    /// with each other and with a running session. Identical links share
    /// one in-flight check and a 10-minute cache.
    private func probeLink(_ request: PortalHTTPRequest) async -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalProbeBody.self) else {
            return .error(400, "Expected {\"url\": \"https://…\"}")
        }
        let checked = Self.validateSubmittedURL(body.url)
        guard let url = checked.url else { return .error(422, checked.problem ?? "Invalid link") }
        return .dto(await probeResult(for: url, allowBusy: true))
    }

    /// Cached / shared link check. With `allowBusy` the caller gets a "busy"
    /// answer (and retries) when the page-probe cap is reached; without it
    /// the check runs regardless — used by media downloads, which wait anyway.
    private func probeResult(for url: URL, allowBusy: Bool) async -> PortalProbeDTO {
        let key = url.absoluteString
        if let cached = probeCache[key], Date().timeIntervalSince(cached.at) < Self.probeCacheSeconds {
            return cached.result
        }
        if let running = probesInFlight[key] {
            return await running.value
        }
        if allowBusy && probesInFlight.count >= Self.maxConcurrentProbes {
            return PortalProbeDTO(url: key, kind: "busy", durationSeconds: nil, title: nil,
                                  source: nil, message: "Other links are being checked; retrying shortly.")
        }

        let task = Task { () -> PortalProbeDTO in
            let result = await TranscriptionEngine.probeForPortal(url: url)
            switch result.kind {
            case .recording(let seconds):
                return PortalProbeDTO(url: key, kind: "recording", durationSeconds: seconds, title: result.title,
                                      source: result.source.rawValue, message: nil)
            case .live:
                return PortalProbeDTO(url: key, kind: "live", durationSeconds: nil, title: result.title,
                                      source: result.source.rawValue, message: nil)
            case .failed(let reason):
                return PortalProbeDTO(url: key, kind: "failed", durationSeconds: nil, title: result.title,
                                      source: result.source.rawValue, message: reason)
            }
        }
        probesInFlight[key] = task
        let dto = await task.value
        probesInFlight[key] = nil
        // Failures aren't cached: they're often transient (network, a stream
        // that hasn't started yet), and a retry should actually retry.
        if dto.kind != "failed" {
            probeCache[key] = (Date(), dto)
            if probeCache.count > 200 {
                let cutoff = Date().addingTimeInterval(-Self.probeCacheSeconds)
                probeCache = probeCache.filter { $0.value.at > cutoff }
            }
        }
        print("[Portal] Link check \(dto.kind)\(dto.durationSeconds.map { String(format: " %.0fs", $0) } ?? ""): \(key)")
        return dto
    }

    // MARK: - Model availability

    /// Models on the Mini's disk, per engine. The portal only offers these:
    /// starting a job on a missing model would try to download it mid-job
    /// (and on the managed fleet, HuggingFace isn't reachable at all).
    /// Cached for a minute — the probes walk the model folders, and
    /// /api/status is polled every few seconds by every open page.
    private func downloadedModels(forceRefresh: Bool = false) -> [String: [PortalOptionDTO]] {
        if !forceRefresh, let cache = modelCache, Date().timeIntervalSince(cache.at) < 60 {
            return cache.models
        }
        let whisper = TranscriptionEngine.availableWhisperModels
            .filter { WhisperKitBackend.isModelCached(modelName: $0) }
            .map { PortalOptionDTO(id: $0, label: TranscriptionEngine.displayName(forWhisperModel: $0)) }
        let parakeet = TranscriptionEngine.availableParakeetModels
            .filter { ParakeetBackend.isModelCached(modelRepo: $0) }
            .map { PortalOptionDTO(id: $0, label: TranscriptionEngine.displayName(forParakeetModel: $0)) }
        let canary = CanaryBackend.isModelCached()
            ? [PortalOptionDTO(id: "canary-1b-v2", label: "Canary 1B v2 (int4)")]
            : []
        let models = ["whisperKit": whisper, "parakeet": parakeet, "canary": canary]
        modelCache = (Date(), models)
        return models
    }

    // MARK: - Model downloads

    /// The model a portal download fetches for each engine: the Mini's
    /// currently selected model (what Auto would use), or Canary's only one.
    private func downloadTarget(_ engineID: String) -> (key: ModelDownloadManager.ModelKey, model: String, label: String)? {
        switch engineID {
        case "whisperKit":
            let name = primary?.engine.whisperModelName ?? TranscriptionEngine.defaultWhisperModel
            return (.whisper(modelName: name), name, TranscriptionEngine.displayName(forWhisperModel: name))
        case "parakeet":
            let repo = primary?.engine.parakeetModelName ?? TranscriptionEngine.defaultParakeetModel
            return (.parakeet(modelRepo: repo), repo, TranscriptionEngine.displayName(forParakeetModel: repo))
        case "canary":
            // Size from the R2 object's Content-Length (532,228,379 bytes).
            return (.canary, "canary-1b-v2", "Canary 1B v2 (int4) — about 530 MB download")
        default:
            return nil
        }
    }

    private func downloadStates() -> [String: PortalDownloadDTO] {
        var out: [String: PortalDownloadDTO] = [:]
        for id in ["whisperKit", "parakeet", "canary"] {
            guard let target = downloadTarget(id) else { continue }
            let status = ModelDownloadManager.shared.statuses[target.key] ?? .unknown
            let state: String
            var progress: Double? = nil
            var message: String? = nil
            switch status {
            case .downloading(_, let p):
                state = "downloading"
                progress = p.map { max(0, min(1, $0)) }
            case .loading:
                state = "loading"
            case .error(let m):
                state = "error"
                message = m
            default:
                state = "idle"
            }
            out[id] = PortalDownloadDTO(model: target.model, label: target.label, state: state,
                                        progress: progress, message: message)
        }
        return out
    }

    /// Download an engine's model to the Mini, through the same
    /// ModelDownloadManager path as the Mac sidebar's Download buttons (R2
    /// mirror first). Admins only: it's a large download on the Mini's
    /// connection, which a running YouTube job also depends on.
    private func startModelDownload(_ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard isAdmin(who) else { return .error(403, "Only portal admins can download models to the Mac Mini") }
        guard let body = request.decodeBody(PortalDownloadBody.self),
              let target = downloadTarget(body.engine) else {
            return .error(400, "Expected {\"engine\": \"whisperKit\" | \"parakeet\" | \"canary\"}")
        }
        let manager = ModelDownloadManager.shared
        print("[Portal] \(who.email) started a download of \(target.label).")
        Task {
            switch target.key {
            case .whisper(let name): await manager.downloadWhisperModel(name: name)
            case .parakeet(let repo): await manager.downloadParakeetModel(repo: repo)
            case .canary: await manager.downloadCanaryModel()
            default: break
            }
            PortalJobQueue.shared.modelCache = nil
        }
        return .dto(statusDTO(who))
    }

    /// Refuse a job whose engine or model isn't on the Mini. "auto" always
    /// passes: it uses the Mini's current model for whichever engine it picks.
    func modelProblem(_ settings: PortalJobSettings) -> String? {
        guard settings.engine != "auto" else { return nil }
        let models = downloadedModels(forceRefresh: true)[settings.engine] ?? []
        let engineName: String
        switch settings.engine {
        case "whisperKit": engineName = "WhisperKit"
        case "parakeet": engineName = "Parakeet"
        case "canary": engineName = "Canary"
        default: engineName = settings.engine
        }
        if models.isEmpty {
            return "\(engineName) isn't downloaded on the Mac Mini. Pick another engine, or download it in StreamScribe on the Mini."
        }
        if settings.engine != "canary", let model = settings.model, !model.isEmpty,
           !models.contains(where: { $0.id == model }) {
            return "That \(engineName) model isn't downloaded on the Mac Mini."
        }
        return nil
    }

    private func jobDTO(_ job: PortalJob, _ who: PortalIdentity) -> PortalJobDTO {
        var position: Int? = nil
        if job.status == .queued {
            position = (jobs.filter { $0.status == .queued }.firstIndex { $0.id == job.id } ?? 0) + 1
        }
        return PortalJobDTO(
            id: job.id.uuidString,
            title: job.title,
            source: job.displaySource,
            isUpload: job.isUpload,
            status: job.status.rawValue,
            message: who.isShareLink ? Self.publicMessage(job) : job.message,
            // Internal email addresses stay internal.
            submittedBy: who.isShareLink ? "" : job.submittedBy,
            createdAt: job.createdAt,
            startedAt: job.startedAt,
            finishedAt: job.finishedAt,
            mode: job.resolvedMode,
            durationSeconds: job.durationSeconds,
            processedSeconds: job.processedSeconds,
            segmentCount: job.segments.count,
            queuePosition: position,
            canManage: canManage(job, who),
            live: isAttached(job),
            media: job.mediaState,
            mediaVersion: job.mediaState == "ready" ? Self.mediaVersion(job) : nil,
            shared: job.shareToken != nil,
            shareToken: canShare(who) ? job.shareToken : nil,
            shareCanEdit: job.shareToken == nil ? nil : job.shareAllowsEdits,
            settings: job.settings)
    }

    /// Identifies the file currently behind /media. A link job's player first
    /// serves the audio-only session snapshot and is switched to the video
    /// when that download lands (setMedia), under the same URL — a browser
    /// mid-playback must know the bytes changed, or its next Range request
    /// reads a different file and fails. Size + mtime, so it survives relaunch.
    private static func mediaVersion(_ job: PortalJob) -> String? {
        guard let path = job.mediaPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return "\(size)-\(mtime)"
    }

    private func createURLJob(_ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalCreateJobBody.self) else {
            return .error(400, "Expected {\"url\": \"https://…\"}")
        }
        let settings = body.settings ?? PortalJobSettings()
        if let problem = settings.validationError() ?? modelProblem(settings) { return .error(422, problem) }
        let checked = Self.validateSubmittedURL(body.url)
        guard let url = checked.url else { return .error(422, checked.problem ?? "Invalid link") }
        let job = PortalJob(input: url.absoluteString, displaySource: url.absoluteString,
                            isUpload: false, uploadDirectory: nil,
                            settings: settings, submittedBy: who.email)
        update(job, saveNow: true)
        print("[Portal] \(who.email) queued \(url.absoluteString)")
        pump()
        return .dto(jobDTO(job, who), status: 201)
    }

    /// Only http(s) links. Local paths and file:// are refused outright — the
    /// engine happily opens absolute paths, which must never be reachable from
    /// the web. The loopback / link-local host check is a best-effort string
    /// match (numeric forms, DNS names and redirects can still point home); it
    /// only matters to signed-in users, and the engine only ever GETs media.
    static func validateSubmittedURL(_ raw: String) -> (url: URL?, problem: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, "Paste a link to transcribe") }
        guard trimmed.count <= 4096 else { return (nil, "That link is too long") }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return (nil, "Enter a full web link starting with https:// (to transcribe a file, use Upload)")
        }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if bare == "localhost" || bare.hasSuffix(".localhost") || bare == "0.0.0.0" || bare == "::1"
            || bare.hasPrefix("127.") || bare.hasPrefix("169.254.") {
            return (nil, "Links to this machine aren't allowed")
        }
        return (url, nil)
    }

    // MARK: - Endpoints: job actions

    func stopJob(_ job: PortalJob, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard canManage(job, who) else { return .error(403, "Only the person who submitted this job (or an admin) can stop it") }
        var j = job
        switch job.status {
        case .queued:
            j.status = .cancelled
            j.message = "Cancelled by \(who.email)"
            j.finishedAt = Date()
            update(j, saveNow: true)
        case .preparing, .running, .finishing:
            j.stoppedBy = who.email
            update(j)
            if let slot = slot(for: job) {
                if slot.dispatchingJobID == job.id {
                    slot.cancelDuringDispatch.insert(job.id)
                } else if slot.activeJobID == job.id, !slot.engine.isStopping {
                    print("[Portal] Stop requested by \(who.email) for job \(job.id.uuidString.prefix(8)).")
                    slot.engine.stop()
                }
            }
        default:
            return .error(409, "This job has already finished")
        }
        return .dto(jobDTO(self.job(job.id) ?? j, who))
    }

    private func retryJob(_ job: PortalJob, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard job.status.isTerminal else { return .error(409, "This job hasn't finished yet") }
        if job.isUpload && !FileManager.default.fileExists(atPath: job.input) {
            return .error(410, "The uploaded file is no longer on the Mac Mini — upload it again")
        }
        // Both jobs reference the same upload folder; deleteJobFiles only
        // removes a folder once no remaining job refers to it.
        var fresh = PortalJob(input: job.input, displaySource: job.displaySource, isUpload: job.isUpload,
                              uploadDirectory: job.uploadDirectory, settings: job.settings,
                              submittedBy: who.email)
        fresh.title = job.title
        update(fresh, saveNow: true)
        pump()
        return .dto(jobDTO(fresh, who), status: 201)
    }

    private func deleteJob(_ job: PortalJob, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard canManage(job, who) else { return .error(403, "Only the person who submitted this job (or an admin) can delete it") }
        guard job.status.isTerminal || job.status == .queued else {
            return .error(409, "Stop the job before deleting it")
        }
        jobs.removeAll { $0.id == job.id }
        indexes[job.id] = nil
        pendingSaves.remove(job.id)
        if let slot = slot(for: job), slot.attachedJobID == job.id { slot.attachedJobID = nil }
        deleteJobFiles(job)
        refreshSummary()
        return .ok()
    }

    private func renameSpeaker(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalRenameBody.self), !body.label.isEmpty else {
            return .error(400, "Expected {\"label\": \"Speaker 1\", \"name\": \"…\"}")
        }
        let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 120 else { return .error(422, "Name is too long") }
        guard job.segments.contains(where: { $0.speaker == body.label }) else {
            return .error(404, "No speaker '\(body.label)' in this transcript")
        }
        if let engine = attachedEngine(job) {
            if name.isEmpty {
                engine.speakerNames.removeValue(forKey: body.label)
            } else {
                engine.speakerNames[body.label] = name
            }
            syncIfAttached(job)
        } else {
            var j = job
            if name.isEmpty { j.speakerNames.removeValue(forKey: body.label) } else { j.speakerNames[body.label] = name }
            var index = indexFor(j)
            index.bumpMeta()
            indexes[j.id] = index
            update(j, saveNow: true)
        }
        return .ok()
    }

    private func addPin(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalPinBody.self), let segID = UUID(uuidString: body.segmentId) else {
            return .error(400, "Expected {\"segmentId\": \"…\"}")
        }
        if let engine = attachedEngine(job) {
            guard let seg = engine.segments.first(where: { $0.id == segID }) else { return .error(404, "Segment not found") }
            engine.pinSelection(text: seg.text, speaker: seg.speaker, start: seg.start, end: seg.end, sourceSegmentID: seg.id)
            syncIfAttached(job)
        } else {
            guard let seg = job.segments.first(where: { $0.id == segID }) else { return .error(404, "Segment not found") }
            var j = job
            if !j.pins.contains(where: { $0.sourceSegmentID == seg.id && $0.text == seg.text }) {
                j.pins.append(PinnedQuote(text: seg.text, speaker: seg.speaker, start: seg.start,
                                          end: seg.end, sourceSegmentID: seg.id))
                var index = indexFor(j)
                index.bumpMeta()
                indexes[j.id] = index
                update(j, saveNow: true)
            }
        }
        return .ok()
    }

    private func removePin(_ job: PortalJob, _ pinID: UUID, _ who: PortalIdentity) -> PortalHTTPResponse {
        if let engine = attachedEngine(job) {
            engine.unpin(pinID)
            syncIfAttached(job)
        } else {
            var j = job
            j.pins.removeAll { $0.id == pinID }
            var index = indexFor(j)
            index.bumpMeta()
            indexes[j.id] = index
            update(j, saveNow: true)
        }
        return .ok()
    }

    // MARK: - Endpoints: speaker identity + transcript edits
    //
    // Same two-way model as renames and pins: while the engine still holds the
    // session the edit goes to the engine (the Mac window shows it at once and
    // the next sync copies it back into the job); afterwards it is applied to
    // the saved snapshot. Each path mirrors the engine's own edit method so a
    // transcript edited from the web ends up the same as one edited on the Mac.

    /// Apply `edit` to the saved transcript and republish it to pollers.
    /// `meta` says the speaker list or pins may have changed too.
    private func editSnapshot(_ job: PortalJob, meta: Bool = true, _ edit: (inout PortalJob) -> Void) {
        var j = self.job(job.id) ?? job
        edit(&j)
        var index = indexFor(j)
        index.update(j.segments)
        if meta { index.bumpMeta() }
        indexes[j.id] = index
        update(j, saveNow: true)
    }

    /// Parse and bound a request's segment ids (nil = bad request).
    private static func segmentIDs(_ raw: [String]) -> Set<UUID>? {
        guard !raw.isEmpty, raw.count <= 5_000 else { return nil }
        var ids = Set<UUID>()
        for s in raw {
            guard let id = UUID(uuidString: s) else { return nil }
            ids.insert(id)
        }
        return ids
    }

    /// The freshest copy of the job for validating an edit: pull the engine's
    /// latest segments first when it still holds the session, so a speaker
    /// or sentence that appeared since the last throttled sync is known.
    private func latest(_ job: PortalJob) -> PortalJob {
        syncIfAttached(job)
        return self.job(job.id) ?? job
    }

    /// Same numbering rule as `TranscriptionEngine.nextUnusedMachineLabel`.
    private static func nextUnusedMachineLabel(in segments: [TranscriptSegment]) -> String {
        var maxN = 0
        for seg in segments {
            if let label = seg.speaker, label.hasPrefix("Speaker "),
               let n = Int(label.dropFirst("Speaker ".count)) {
                maxN = max(maxN, n)
            }
        }
        return "Speaker \(maxN + 1)"
    }

    private func identitiesDTO(_ job: PortalJob, _ who: PortalIdentity) -> PortalIdentitiesDTO {
        var session = Set(job.voiceprintNames.values)
        // (Session history keeps names whose identity was cleared — not for a
        // share viewer, who should only see who is in the transcript now.)
        if let engine = attachedEngine(job), !who.isShareLink {
            session.formUnion(engine.voiceprints.sessionSpeakerHistory)
        }
        // A share link gets the names already in this transcript, not the
        // whole enrolled catalog; typing any other name still works.
        if who.isShareLink {
            return PortalIdentitiesDTO(session: session.sorted(), library: [], libraryLoaded: true)
        }
        let library = VoiceprintLibrary.shared
        // Templates served from the on-disk cache leave loadState at .idle.
        var loaded = !library.templates.isEmpty
        if case .loaded = library.loadState { loaded = true }
        var groups = library.categorizedTemplates.map { group in
            var seen = Set<String>()
            return PortalIdentitiesDTO.Group(name: group.name,
                                             names: group.templates.map(\.name).filter { seen.insert($0).inserted })
        }
        if groups.isEmpty && !library.templates.isEmpty {
            groups = [PortalIdentitiesDTO.Group(name: "All", names: library.allTemplateNames)]
        }
        return PortalIdentitiesDTO(session: session.sorted(), library: groups, libraryLoaded: loaded)
    }

    /// Identify a whole speaker as a stored identity (or clear it). Mirrors the
    /// Mac's Speakers panel: identity sits on the cluster, so every segment of
    /// that speaker — past and future this session — takes the name.
    private func identifySpeaker(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalIdentifyBody.self), !body.label.isEmpty else {
            return .error(400, "Expected {\"label\": \"Speaker 1\", \"name\": \"…\"}")
        }
        let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 120 else { return .error(422, "Name is too long") }
        guard latest(job).segments.contains(where: { $0.speaker == body.label }) else {
            return .error(404, "No speaker '\(body.label)' in this transcript")
        }
        if let engine = attachedEngine(job) {
            if name.isEmpty {
                engine.voiceprints.clearIdentification(clusterId: body.label)
            } else {
                engine.voiceprints.setManualIdentification(clusterId: body.label, name: name)
            }
            syncIfAttached(job)
        } else {
            editSnapshot(job) { j in
                if name.isEmpty { j.voiceprintNames.removeValue(forKey: body.label) }
                else { j.voiceprintNames[body.label] = name }
            }
        }
        return .ok()
    }

    /// Move segments to an existing speaker or a new one, optionally naming
    /// the target — the web form of the Mac's "Reassign Selection To" menu and
    /// "Identify These Segments…" (which is a split into a new speaker + name).
    private func reassignSegments(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalReassignBody.self), let ids = Self.segmentIDs(body.segmentIds) else {
            return .error(400, "Expected {\"segmentIds\": [\"…\"], \"speaker\": \"Speaker 2\"} or {\"segmentIds\": […], \"newSpeaker\": true}")
        }
        let name = body.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard name.count <= 120 else { return .error(422, "Name is too long") }
        let wantsNew = body.newSpeaker == true
        let target = body.speaker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard wantsNew || !target.isEmpty else { return .error(400, "Choose a speaker or ask for a new one") }
        guard target.count <= 60 else { return .error(422, "Speaker label is too long") }
        let current = latest(job)
        guard ids.isSubset(of: Set(current.segments.map(\.id))) else {
            return .error(404, "Some of those sentences no longer exist")
        }
        if !wantsNew && !current.segments.contains(where: { $0.speaker == target }) {
            return .error(404, "No speaker '\(target)' in this transcript")
        }

        if let engine = attachedEngine(job) {
            let label = wantsNew ? engine.nextUnusedMachineLabel : target
            engine.reassignSpeaker(segmentIDs: ids, to: label)
            if !name.isEmpty { engine.voiceprints.setManualIdentification(clusterId: label, name: name) }
            syncIfAttached(job)
        } else {
            editSnapshot(job) { j in
                let label = wantsNew ? Self.nextUnusedMachineLabel(in: j.segments) : target
                for i in j.segments.indices where ids.contains(j.segments[i].id) {
                    j.segments[i].speaker = label
                }
                // Pins snapshot the speaker they were taken from; keep them in step.
                for i in j.pins.indices {
                    if let sid = j.pins[i].sourceSegmentID, ids.contains(sid) { j.pins[i].speaker = label }
                }
                if !name.isEmpty { j.voiceprintNames[label] = name }
            }
        }
        return .ok()
    }

    /// Replace a segment's text. Verbatim ASR text is kept in `rawText` the
    /// first time, word timings are dropped and the segment is marked as a
    /// human edit so cleanup and refinement leave it alone — exactly what the
    /// engine does. Empty text deletes the segment.
    private func editSegmentText(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalSegmentTextBody.self), let id = UUID(uuidString: body.segmentId) else {
            return .error(400, "Expected {\"segmentId\": \"…\", \"text\": \"…\"}")
        }
        let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 20_000 else { return .error(422, "Text is too long") }
        guard latest(job).segments.contains(where: { $0.id == id }) else { return .error(404, "Sentence not found") }
        if let engine = attachedEngine(job) {
            engine.updateSegmentText(id: id, newText: text)
            syncIfAttached(job)
        } else {
            editSnapshot(job, meta: text.isEmpty) { j in
                guard let idx = j.segments.firstIndex(where: { $0.id == id }) else { return }
                if text.isEmpty {
                    j.segments.remove(at: idx)
                    return
                }
                var seg = j.segments[idx]
                if seg.rawText == nil { seg.rawText = seg.text }
                seg.text = text
                seg.words = nil
                seg.userEdited = true
                j.segments[idx] = seg
            }
        }
        return .ok()
    }

    /// Remove whole segments. Pins keep their own text and fall back to
    /// time-based jumping, as on the Mac.
    private func deleteSegments(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalSegmentIDsBody.self), let ids = Self.segmentIDs(body.segmentIds) else {
            return .error(400, "Expected {\"segmentIds\": [\"…\"]}")
        }
        // Open to everyone who can edit (including share links): restricting
        // deletion while allowing text edits protected nothing (2026-10-15).
        guard ids.isSubset(of: Set(latest(job).segments.map(\.id))) else {
            return .error(404, "Some of those sentences no longer exist")
        }
        if let engine = attachedEngine(job) {
            engine.deleteSegments(ids: ids)
            syncIfAttached(job)
        } else {
            editSnapshot(job) { j in j.segments.removeAll { ids.contains($0.id) } }
        }
        return .ok()
    }

    /// Put the verbatim ASR text back on segments that cleanup, refinement or
    /// an edit rewrote. Marked as a human edit so the next cleanup pass
    /// doesn't undo the restore (engine semantics).
    private func restoreSegments(_ job: PortalJob, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalSegmentIDsBody.self), let ids = Self.segmentIDs(body.segmentIds) else {
            return .error(400, "Expected {\"segmentIds\": [\"…\"]}")
        }
        guard ids.isSubset(of: Set(latest(job).segments.map(\.id))) else {
            return .error(404, "Some of those sentences no longer exist")
        }
        if let engine = attachedEngine(job) {
            engine.restoreVerbatim(ids: ids)
            syncIfAttached(job)
        } else {
            editSnapshot(job, meta: false) { j in
                for i in j.segments.indices where ids.contains(j.segments[i].id) {
                    guard let raw = j.segments[i].rawText, !raw.isEmpty else { continue }
                    j.segments[i].text = raw
                    j.segments[i].rawText = nil
                    j.segments[i].needsReview = nil
                    j.segments[i].userEdited = true
                }
            }
        }
        return .ok()
    }

    // MARK: - Endpoints: transcript + export

    private func transcriptResponse(_ job: PortalJob, since: Int, clientEpoch: String,
                                    who: PortalIdentity) -> PortalHTTPResponse {
        syncIfAttached(job)
        let current = self.job(job.id) ?? job
        let index = indexFor(current)
        let full = clientEpoch != epoch || since <= 0 || since > index.rev

        let segments: [PortalSegmentDTO] = current.segments.compactMap { seg in
            guard full || index.revision(of: seg.id) > since else { return nil }
            return PortalSegmentDTO(id: seg.id.uuidString, start: seg.start, end: seg.end, text: seg.text,
                                    speaker: seg.speaker, review: seg.needsReview ?? false,
                                    edited: seg.userEdited ?? false, restorable: seg.portalRestorable)
        }
        let order: [String]? = (full || index.orderRev > since) ? current.segments.map { $0.id.uuidString } : nil

        var speakers: [PortalSpeakerDTO]? = nil
        var pins: [PortalPinDTO]? = nil
        // The speaker list is derived from the segments (new labels, counts),
        // so it rides along with ANY segment change, not only renames/pins —
        // otherwise a speaker first seen mid-session never reaches the page.
        if full || index.metaRev > since || !segments.isEmpty || order != nil {
            var counts: [String: Int] = [:]
            var ordered: [String] = []
            for seg in current.segments {
                guard let label = seg.speaker else { continue }
                if counts[label] == nil { ordered.append(label) }
                counts[label, default: 0] += 1
            }
            speakers = ordered.map { label in
                let renamed = current.speakerNames[label]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let source: String
                if let renamed, !renamed.isEmpty { source = "rename" }
                else if current.voiceprintNames[label] != nil { source = "voiceprint" }
                else { source = "machine" }
                return PortalSpeakerDTO(label: label, name: current.displayName(for: label) ?? label,
                                        source: source, count: counts[label] ?? 0,
                                        identity: current.voiceprintNames[label])
            }
            pins = current.pins.map {
                PortalPinDTO(id: $0.id.uuidString, text: $0.text, speaker: $0.speaker, start: $0.start,
                             end: $0.end, segmentId: $0.sourceSegmentID?.uuidString,
                             keyword: who.isShareLink ? nil : $0.matchedKeyword)
            }
        }
        return .dto(PortalTranscriptDTO(epoch: epoch, rev: index.rev, full: full, job: jobDTO(current, who),
                                         order: order, segments: segments, speakers: speakers, pins: pins))
    }

    static var exportFormatOptions: [PortalOptionDTO] {
        let formats: [TranscriptFormat] = [.docx, .plainText, .markdown, .rtf, .srt, .vtt, .json]
        return formats.map { PortalOptionDTO(id: $0.fileExtension, label: $0.rawValue) }
    }

    static var speakerPlacementOptions: [PortalOptionDTO] {
        SpeakerPlacement.allCases.map { PortalOptionDTO(id: $0.rawValue, label: $0.displayName) }
    }

    static func macExportOptionsDTO() -> PortalExportOptionsDTO {
        let o = macExportOptions()
        return PortalExportOptionsDTO(timestamps: o.includeTimestamps, bold: o.speakerLabelsBold,
                                      placement: o.speakerPlacement.rawValue, title: o.includeTitle,
                                      source: o.includeSource, generated: o.includeGenerated)
    }

    /// The Mac's Settings → Transcript Export values (same defaults as ContentView).
    static func macExportOptions() -> ExportOptions {
        let d = UserDefaults.standard
        func pref(_ key: String, _ fallback: Bool) -> Bool {
            d.object(forKey: key) == nil ? fallback : d.bool(forKey: key)
        }
        return ExportOptions(
            includeTimestamps: pref("export.includeTimestamps", true),
            speakerLabelsBold: pref("export.speakerLabelsBold", true),
            speakerPlacement: SpeakerPlacement(rawValue: d.string(forKey: "export.speakerPlacement") ?? "") ?? .above,
            includeTitle: pref("export.includeTitle", true),
            includeSource: pref("export.includeSource", true),
            includeGenerated: pref("export.includeGenerated", true))
    }

    /// Export options for one download: the Mac's settings, overridden by any
    /// the browser sent (?ts=&bold=&placement=&title=&source=&generated=).
    static func exportOptions(from query: [String: String]) -> ExportOptions {
        var o = macExportOptions()
        func flag(_ key: String) -> Bool? {
            guard let v = query[key]?.lowercased() else { return nil }
            if ["1", "true", "yes", "on"].contains(v) { return true }
            if ["0", "false", "no", "off"].contains(v) { return false }
            return nil
        }
        if let v = flag("ts") { o.includeTimestamps = v }
        if let v = flag("bold") { o.speakerLabelsBold = v }
        if let p = query["placement"].flatMap(SpeakerPlacement.init(rawValue:)) { o.speakerPlacement = p }
        if let v = flag("title") { o.includeTitle = v }
        if let v = flag("source") { o.includeSource = v }
        if let v = flag("generated") { o.includeGenerated = v }
        return o
    }

    func exportResponse(_ job: PortalJob, _ request: PortalHTTPRequest) -> PortalHTTPResponse {
        let id = request.query["format"] ?? "docx"
        syncIfAttached(job)
        let current = self.job(job.id) ?? job
        guard let format = TranscriptFormat.allCases.first(where: { $0.fileExtension == id.lowercased() }) else {
            return .error(400, "Unknown export format '\(id)'")
        }
        guard !current.segments.isEmpty else { return .error(409, "There's no transcript to export yet") }

        // Same resolution the Mac's export uses: rename → voiceprint → label.
        let segments = current.segments.map { seg -> TranscriptSegment in
            var copy = seg
            if let name = current.displayName(for: seg.speaker) { copy.speaker = name }
            return copy
        }
        let options = Self.exportOptions(from: request.query)

        let data: Data?
        if format.isBinary {
            data = TranscriptExporter.renderData(segments, as: format, sourceURL: current.displaySource,
                                                 title: current.title, speakerNames: current.speakerNames,
                                                 options: options)
        } else {
            data = Data(TranscriptExporter.render(segments, as: format, sourceURL: current.displaySource,
                                                  title: current.title, speakerNames: current.speakerNames,
                                                  options: options).utf8)
        }
        guard let data else { return .error(500, "The \(format.rawValue) exporter didn't produce a file") }

        let fallback = current.isUpload ? (current.displaySource as NSString).deletingPathExtension : "transcript"
        let base = Self.safeFilename(current.title ?? fallback)
        let stamp = Self.fileStamp.string(from: current.finishedAt ?? current.createdAt)
        let mime = format.contentType.preferredMIMEType ?? "application/octet-stream"
        return .attachment(data, filename: "\(base) \(stamp).\(format.fileExtension)", contentType: mime)
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Callers strip a file extension themselves when there is one — titles
    /// like "U.S. Senate Banking Hearing" must keep their periods.
    static func safeFilename(_ raw: String) -> String {
        var name = raw
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        name = name.components(separatedBy: bad).joined(separator: " ")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if name.count > 100 { name = String(name.prefix(100)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? "transcript" : name
    }

    // MARK: - Playback media (web player + clips)
    //
    // The Mac's media cache is wiped at every Start, so a finished job's media
    // is copied into Portal/media/<job id>/ — an APFS clone, so instant and
    // no extra disk until either copy changes. Everything served to browsers
    // is MP4 (H.264/AAC, the same settings the Mac's video cache uses) or
    // MP3/M4A, which every browser plays.

    /// Upload formats browsers play as-is. (WAV is excluded on purpose: clips
    /// are stream copies into MP4, which can't hold PCM.)
    private static let browserReadyExtensions: Set<String> = ["mp4", "m4a", "mp3", "aac"]

    private func handlePlaybackMediaChange(_ url: URL?, _ slot: EngineSlot) {
        guard let url, MediaCacheManager.isVideoCacheFile(url),
              let id = slot.attachedJobID, let job = job(id), job.status.isTerminal, !job.isUpload else { return }
        snapshotEngineMedia(id)
    }

    /// Copy the Mac's playback file for a finished URL job into the job's
    /// folder. session-video.mp4 is used as-is; the session's own cache
    /// (current.mp4, written progressively by the transcription pipe) is
    /// remuxed to a regular faststart MP4 so browsers can seek in it.
    private func snapshotEngineMedia(_ id: UUID) {
        guard var job = job(id), let engine = slot(for: job)?.engine else { return }
        let fm = FileManager.default
        guard let src = engine.playbackMediaURL, src.isFileURL, fm.fileExists(atPath: src.path) else {
            if job.mediaPath == nil {
                job.mediaState = "unavailable"
                update(job, saveNow: true)
            }
            return
        }
        let isVideoCache = MediaCacheManager.isVideoCacheFile(src)
        let folder = Self.mediaFolder(id)
        let clone = folder.appendingPathComponent((isVideoCache ? "video" : "session") + "-source." + (src.pathExtension.isEmpty ? "mp4" : src.pathExtension))
        // Already have the video (the engine re-publishes the same URL at
        // finalize): nothing to do. The audio-only snapshot never short-
        // circuits this, so the video always replaces it when it lands.
        if isVideoCache, job.mediaPath == clone.path, job.mediaState == "ready" { return }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: clone.path) { try fm.removeItem(at: clone) }
            try fm.copyItem(at: src, to: clone)   // APFS: a clone, effectively instant
        } catch {
            print("[Portal] Couldn't copy playback media for job \(id.uuidString.prefix(8)): \(error.localizedDescription)")
            if job.mediaPath == nil {
                job.mediaState = "unavailable"
                update(job, saveNow: true)
            }
            return
        }
        if isVideoCache {
            setMedia(id, to: clone)
        } else {
            if job.mediaPath == nil {
                job.mediaState = "preparing"
                update(job, saveNow: true)
            }
            let out = folder.appendingPathComponent("session.mp4")
            convertMedia(id, input: clone, output: out, transcode: false, deleteInputAfter: true)
        }
    }

    /// Uploads: browser-ready formats are served straight from the upload;
    /// MOV/M4V are remuxed (no re-encode); anything else is converted once.
    private func prepareUploadMedia(_ id: UUID) {
        guard var job = job(id), job.isUpload else { return }
        let input = URL(fileURLWithPath: job.input)
        guard FileManager.default.fileExists(atPath: input.path) else {
            job.mediaState = "unavailable"
            update(job, saveNow: true)
            return
        }
        let ext = input.pathExtension.lowercased()
        if Self.browserReadyExtensions.contains(ext) {
            setMedia(id, to: input)
            return
        }
        job.mediaState = "preparing"
        update(job, saveNow: true)
        let out = Self.mediaFolder(id).appendingPathComponent("upload.mp4")
        try? FileManager.default.createDirectory(at: Self.mediaFolder(id), withIntermediateDirectories: true)
        convertMedia(id, input: input, output: out, transcode: !["mov", "m4v"].contains(ext), deleteInputAfter: false)
    }

    private func setMedia(_ id: UUID, to url: URL) {
        mediaGeneration[id, default: 0] += 1
        guard var job = job(id) else { return }
        let old = job.mediaPath
        job.mediaPath = url.path
        job.mediaState = "ready"
        update(job, saveNow: true)
        // Drop a superseded copy (e.g. the audio-only snapshot once the video
        // lands) — but never anything outside this job's media folder.
        if let old, old != url.path, old.hasPrefix(Self.mediaFolder(id).path) {
            try? FileManager.default.removeItem(atPath: old)
        }
    }

    /// Remux (stream copy) or transcode `input` into a faststart MP4 off the
    /// main thread. A failed remux falls back to a transcode; a failed
    /// transcode leaves the job without a player rather than retrying forever.
    private func convertMedia(_ id: UUID, input: URL, output: URL, transcode: Bool, deleteInputAfter: Bool) {
        guard let ffmpeg = ToolManager.shared.ffmpegPath else {
            print("[Portal] ffmpeg unavailable — no web player for job \(id.uuidString.prefix(8)).")
            if deleteInputAfter { setMedia(id, to: input) } else { markMediaUnavailable(id) }
            return
        }
        let generation = mediaGeneration[id, default: 0]
        Task {
            var ok = await Self.runFFmpeg(ffmpeg, Self.mediaArguments(input: input, output: output, transcode: transcode))
            if !ok && !transcode && self.mediaGeneration[id, default: 0] == generation {
                print("[Portal] Remux failed for job \(id.uuidString.prefix(8)); converting instead.")
                ok = await Self.runFFmpeg(ffmpeg, Self.mediaArguments(input: input, output: output, transcode: true))
            }
            guard self.mediaGeneration[id, default: 0] == generation else {
                // Superseded while converting (e.g. the video arrived).
                try? FileManager.default.removeItem(at: output)
                if deleteInputAfter { try? FileManager.default.removeItem(at: input) }
                return
            }
            if ok {
                if deleteInputAfter { try? FileManager.default.removeItem(at: input) }
                self.setMedia(id, to: output)
                print("[Portal] Web player media ready for job \(id.uuidString.prefix(8)).")
            } else if deleteInputAfter {
                // Keep the untouched copy: some browsers will still play it.
                self.setMedia(id, to: input)
            } else {
                self.markMediaUnavailable(id)
            }
        }
    }

    private func markMediaUnavailable(_ id: UUID) {
        guard var job = job(id) else { return }
        job.mediaState = "unavailable"
        update(job, saveNow: true)
    }

    /// `0:V` (capital) skips cover-art pictures, as everywhere else in the app.
    private static func mediaArguments(input: URL, output: URL, transcode: Bool) -> [String] {
        var args = ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "error", "-y",
                    "-i", input.path, "-map", "0:V:0?", "-map", "0:a:0?"]
        if transcode {
            // -a53cc 0: captioned sources corrupt the encode otherwise (see
            // AudioStreamExtractor's cache arguments).
            args += ["-c:v", "h264_videotoolbox", "-b:v", "1500k", "-pix_fmt", "yuv420p", "-a53cc", "0",
                     "-c:a", "aac", "-b:a", "128k"]
        } else {
            args += ["-c", "copy"]
        }
        args += ["-movflags", "+faststart", output.path]
        return args
    }

    /// Run ffmpeg to completion. stderr is discarded (kept short by
    /// -loglevel error anyway) so a long conversion can't fill a pipe and hang.
    private nonisolated static func runFFmpeg(_ ffmpeg: String, _ args: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.terminationHandler = { p in
                let out = args.last.map { URL(fileURLWithPath: $0) }
                let size = out.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.int64Value ?? 0
                continuation.resume(returning: p.terminationStatus == 0 && size > 0)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(returning: false)
            }
        }
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "aac": return "audio/aac"
        case "wav": return "audio/wav"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        default: return "application/octet-stream"
        }
    }

    private func mediaResponse(_ job: PortalJob, _ request: PortalHTTPRequest) -> PortalHTTPResponse {
        guard job.mediaState == "ready", let path = job.mediaPath else {
            return .error(404, "Playback isn't available for this transcript")
        }
        let url = URL(fileURLWithPath: path)
        // ?download=1: the whole recording as a file, named after the transcript.
        if request.query["download"] == "1" {
            let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
            return .file(url, contentType: Self.mimeType(for: url), rangeHeader: request.header("range"),
                         downloadName: Self.safeFilename(job.title ?? "recording") + "." + ext)
        }
        return .file(url, contentType: Self.mimeType(for: url), rangeHeader: request.header("range"))
    }

    /// A downloadable clip of the job's media. Clips are kept in
    /// Portal/clips and swept after an hour.
    private func clipResponse(_ job: PortalJob, _ request: PortalHTTPRequest) async -> PortalHTTPResponse {
        guard job.mediaState == "ready", let path = job.mediaPath else {
            return .error(404, "Playback isn't available for this transcript")
        }
        guard let start = Double(request.query["start"] ?? ""), let end = Double(request.query["end"] ?? ""),
              start.isFinite, end.isFinite, start >= 0, end > start else {
            return .error(400, "Expected ?start=&end= in seconds")
        }
        guard end - start <= 15 * 60 else { return .error(422, "Clips can be up to 15 minutes long") }
        guard let ffmpeg = ToolManager.shared.ffmpegPath else {
            return .error(503, "ffmpeg isn't available on the Mac Mini")
        }
        cleanupOldClips()
        // Same cut as the Mac's ClipExporter.exportSpan (stream copy, so it
        // snaps to the keyframe before `start`), plus the -map pair used
        // everywhere else: an MP3/M4A upload's cover art is an image stream
        // that "-c copy" into MP4 would reject. Written straight to
        // Portal/clips rather than the Mini's ~/Movies.
        let dest = Self.clipsDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try? FileManager.default.createDirectory(at: Self.clipsDirectory, withIntermediateDirectories: true)
        let args = ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "error", "-y",
                    "-ss", String(format: "%.2f", start), "-i", path,
                    "-t", String(format: "%.2f", end - start),
                    "-map", "0:V:0?", "-map", "0:a:0?", "-c", "copy",
                    "-movflags", "+faststart", dest.path]
        guard await Self.runFFmpeg(ffmpeg, args) else {
            try? FileManager.default.removeItem(at: dest)
            return .error(500, "The clip couldn't be cut from this recording")
        }
        func stamp(_ t: Double) -> String {
            let s = Int(t)
            return s >= 3600 ? String(format: "%dh%02dm%02ds", s / 3600, (s % 3600) / 60, s % 60)
                             : String(format: "%dm%02ds", s / 60, s % 60)
        }
        let base = Self.safeFilename(job.title ?? "transcript")
        return .file(dest, contentType: "video/mp4", rangeHeader: nil,
                     downloadName: "\(base) clip \(stamp(start))–\(stamp(end)).mp4")
    }

    private func cleanupOldClips() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: Self.clipsDirectory,
                                                      includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for f in files {
            let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? fm.removeItem(at: f) }
        }
    }

    // MARK: - Endpoints: uploads (chunked, resumable)

    private func createUpload(_ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let body = request.decodeBody(PortalCreateUploadBody.self) else {
            return .error(400, "Expected {\"filename\": \"…\", \"size\": 123}")
        }
        guard body.size > 0 else { return .error(422, "That file is empty") }
        if let settings = body.settings,
           let problem = settings.validationError() ?? modelProblem(settings) {
            return .error(422, problem)
        }
        guard body.size <= Self.maxUploadBytes else {
            return .error(413, "Files up to \(Self.maxUploadBytes / (1024 * 1024 * 1024)) GB are supported")
        }
        let original = (body.filename as NSString).lastPathComponent
        let ext = (original as NSString).pathExtension.lowercased()
        guard Self.uploadExtensions.contains(ext) else {
            return .error(415, "Unsupported file type '.\(ext)'. Upload an audio or video file.")
        }
        // Keep 2 GB free beyond the file itself so the engine's caches still fit.
        if let free = Self.freeDiskBytes(), free < body.size + 2 * 1024 * 1024 * 1024 {
            return .error(507, "The Mac Mini doesn't have enough free disk space for this file")
        }

        let id = UUID()
        let dir = Self.uploadsDirectory.appendingPathComponent(id.uuidString)
        let fileURL = dir.appendingPathComponent(Self.safeFilename((original as NSString).deletingPathExtension) + "." + ext)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            return .error(500, "Couldn't prepare the upload: \(error.localizedDescription)")
        }
        uploads[id] = PortalUploadSession(id: id, owner: who.email, originalName: original, directory: dir,
                                          fileURL: fileURL, size: body.size, received: 0, createdAt: Date())
        return .json(["uploadId": id.uuidString, "chunkBytes": String(Self.uploadChunkBytes)], status: 201)
    }

    private func receiveChunk(_ id: UUID, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard var session = uploads[id], session.owner == who.email else { return .error(404, "Unknown upload") }
        guard let offset = Int64(request.query["offset"] ?? "") else { return .error(400, "Missing ?offset=") }
        let length = Int64(request.body.count)
        guard length > 0 else { return .error(400, "Empty chunk") }

        // Idempotent retries: a chunk we already have is acknowledged, not re-written.
        if offset + length <= session.received {
            return .json(["received": String(session.received)])
        }
        guard offset == session.received else {
            return .json(["error": "Out-of-order chunk", "received": String(session.received)], status: 409)
        }
        guard session.received + length <= session.size else {
            return .error(413, "More data than the declared file size")
        }
        do {
            let handle = try FileHandle(forWritingTo: session.fileURL)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: request.body)
        } catch {
            return .error(500, "Couldn't write the upload: \(error.localizedDescription)")
        }
        session.received += length
        uploads[id] = session
        return .json(["received": String(session.received)])
    }

    private func finishUpload(_ id: UUID, _ request: PortalHTTPRequest, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let session = uploads[id], session.owner == who.email else { return .error(404, "Unknown upload") }
        guard session.received == session.size else {
            return .json(["error": "Upload incomplete", "received": String(session.received)], status: 409)
        }
        let settings = request.decodeBody(PortalFinishUploadBody.self)?.settings ?? PortalJobSettings()
        if let problem = settings.validationError() ?? modelProblem(settings) { return .error(422, problem) }
        uploads[id] = nil

        var job = PortalJob(input: session.fileURL.path, displaySource: session.originalName, isUpload: true,
                            uploadDirectory: session.directory.path, settings: settings, submittedBy: who.email)
        job.title = (session.originalName as NSString).deletingPathExtension
        update(job, saveNow: true)
        print("[Portal] \(who.email) uploaded \(session.originalName) (\(session.size) bytes)")
        pump()
        return .dto(jobDTO(job, who), status: 201)
    }

    private func abortUpload(_ id: UUID, _ who: PortalIdentity) -> PortalHTTPResponse {
        guard let session = uploads[id], session.owner == who.email else { return .ok() }
        uploads[id] = nil
        try? FileManager.default.removeItem(at: session.directory)
        return .ok()
    }

    private static func freeDiskBytes() -> Int64? {
        let url = rootDirectory.deletingLastPathComponent()
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

// MARK: - Main-actor JSON helpers
//
// With SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, the portal's model and DTO
// types have MainActor-isolated Codable conformances. These extensions are
// MainActor-isolated too (default isolation), so encoding and decoding
// happen where those conformances are valid — not inside the nonisolated
// HTTP layer.

extension PortalHTTPResponse {
    static func dto<T: Encodable>(_ value: T, status: Int = 200) -> PortalHTTPResponse {
        do {
            return .jsonData(try PortalHTTPResponse.makeEncoder().encode(value), status: status)
        } catch {
            print("[Portal] JSON encode failed: \(error)")
            return .error(500, "Internal encoding error")
        }
    }
}

extension PortalHTTPRequest {
    /// Decode the body as JSON into `T`. nil on an empty or malformed body.
    func decodeBody<T: Decodable>(_ type: T.Type) -> T? {
        guard !body.isEmpty else { return nil }
        return try? JSONDecoder().decode(T.self, from: body)
    }
}
