import AppKit
import AVFoundation
import AVKit
import Darwin
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

extension Color {
    init(hex: String) {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var rgb: UInt64 = 0
        Scanner(string: h).scanHexInt64(&rgb)
        self.init(
            red:   Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >>  8) & 0xFF) / 255,
            blue:  Double( rgb        & 0xFF) / 255
        )
    }
}

private enum SingleInstanceLock {
    private static let lockPath = "/tmp/com.ynotch.app.lock"
    private static var lockFD: Int32 = -1
    static let revealNotification = Notification.Name("com.ynotch.app.reveal")

    static func acquire() -> Bool {
        guard lockFD == -1 else { return true }
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return true }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(fd)
            DistributedNotificationCenter.default().post(name: revealNotification, object: nil)
            return false
        }

        lockFD = fd
        ftruncate(fd, 0)
        let pid = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = pid.withCString { Darwin.write(fd, $0, strlen($0)) }
        return true
    }
}

// MARK: - MediaRemote via swift -e subprocess (macOS 26 requires Apple-signed process)

struct AudioSource: Identifiable, Equatable {
    var id: String { bundleID }
    let bundleID: String
    let displayName: String
    var isNeteaseMusic: Bool { bundleID == "com.netease.163music" }
    var icon: String {
        switch bundleID {
        case "com.apple.Music": return "music.note"
        case "com.netease.163music": return "music.note"
        case "com.spotify.client": return "music.note.list"
        case let b where b.contains("vivaldi") || b.contains("chrome") || b.contains("safari") || b.contains("firefox") || b.contains("arc"): return "globe"
        default: return "speaker.wave.2"
        }
    }
    var shortName: String {
        switch bundleID {
        case "com.apple.Music": return "Apple Music"
        case "com.netease.163music": return "网易云"
        case "com.spotify.client": return "Spotify"
        case let b where b.contains("vivaldi"): return "Vivaldi"
        case let b where b.contains("chrome"): return "Chrome"
        case let b where b.contains("safari"): return "Safari"
        case let b where b.contains("firefox"): return "Firefox"
        case let b where b.contains("arc"): return "Arc"
        default: return displayName
        }
    }
}

private enum MediaRemote {
    // On macOS 26+, MRMediaRemoteGetNowPlayingInfo is restricted to Apple-signed processes.
    // We spawn `swift -e` (which IS Apple-signed) as a subprocess to query it.
    private static let queryCode = """
import Foundation
let lib = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
typealias InfoFn = @convention(c) (DispatchQueue, @escaping ([String: Any]) -> Void) -> Void
typealias PlayFn = @convention(c) (DispatchQueue, @escaping (Bool) -> Void) -> Void
typealias GetClients = @convention(c) (DispatchQueue, @escaping ([AnyObject]) -> Void) -> Void
typealias GetPID = @convention(c) (DispatchQueue, @escaping (pid_t) -> Void) -> Void
let infoFn = unsafeBitCast(dlsym(lib, "MRMediaRemoteGetNowPlayingInfo"), to: InfoFn.self)
let playFn = unsafeBitCast(dlsym(lib, "MRMediaRemoteGetNowPlayingApplicationIsPlaying"), to: PlayFn.self)
let getClientsFn = unsafeBitCast(dlsym(lib, "MRMediaRemoteGetNowPlayingClients"), to: GetClients.self)
let getPIDFn = unsafeBitCast(dlsym(lib, "MRMediaRemoteGetNowPlayingApplicationPID"), to: GetPID.self)
let group = DispatchGroup()
var info: [String: Any] = [:]
var isPlaying = false
var clients: [[String:String]] = []
var activePID: pid_t = 0
group.enter(); infoFn(.global()) { i in info = i; group.leave() }
group.enter(); playFn(.global()) { v in isPlaying = v; group.leave() }
group.enter(); getClientsFn(.global()) { cs in
    clients = cs.compactMap { c in
        guard let bid = c.perform(NSSelectorFromString("bundleIdentifier"))?.takeUnretainedValue() as? String,
              let name = c.perform(NSSelectorFromString("displayName"))?.takeUnretainedValue() as? String
        else { return nil }
        let lowerBid = bid.lowercased()
        if lowerBid.contains("quicklook") || lowerBid == "com.apple.finder" { return nil }
        return ["bundleID": bid, "name": name]
    }
    group.leave()
}
group.enter(); getPIDFn(.global()) { pid in activePID = pid; group.leave() }
group.wait()
// Find active source bundle ID from PID
var activeBundleID = ""
let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps")
p.arguments = ["-p", "\\(activePID)", "-o", "args="]
let pipe2 = Pipe(); p.standardOutput = pipe2
try? p.run(); p.waitUntilExit()
let appPath = String(data: pipe2.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
let lower = appPath.lowercased()

// Resolve the real owning app's bundle identifier directly from its .app path (the PID
// MediaRemote hands back is often a helper/renderer process buried inside the app bundle,
// e.g. ".../Microsoft Edge Helper (Renderer).app/..."). This works for ANY app — any
// browser, any player — without needing a hardcoded name list, which previously caused
// unlisted browsers (Edge, Brave, Opera, etc.) to silently fall back to whatever client
// happened to be first in the list (often wrongly showing/controlling Apple Music instead
// of the browser that's actually playing).
var resolvedBundleID: String? = nil
if let appRange = appPath.range(of: ".app/") {
    let bundlePath = String(appPath[..<appRange.upperBound].dropLast())
    resolvedBundleID = Bundle(path: bundlePath)?.bundleIdentifier
}

// QuickLook's video preview (Finder space bar preview) and Finder itself register a
// MediaRemote "now playing" session that macOS often fails to tear down once the
// preview window is closed. Treat these as "nothing playing" instead of letting the
// stale title/artwork fight with the real player for the active slot.
let isStaleQuickLookSource = resolvedBundleID?.lowercased().contains("quicklook") ?? false
    || resolvedBundleID == "com.apple.finder"
    || lower.contains("quicklookd")
    || lower.contains("quicklookuiservice")
    || lower.contains("/finder.app")
if isStaleQuickLookSource {
    info = [:]
    isPlaying = false
} else if let rb = resolvedBundleID, !rb.isEmpty {
    activeBundleID = rb
} else if lower.contains("neteasemusic") { activeBundleID = "com.netease.163music" }
else if lower.contains("spotify") && !lower.contains("helper") { activeBundleID = "com.spotify.client" }
else if lower.contains("/music.app") || lower.hasSuffix("/music") { activeBundleID = "com.apple.Music" }
else {
    let matched = clients.first { d in
        guard let bid = (d["bundleID"] ?? "").lowercased() as String?, !bid.isEmpty else { return false }
        return lower.contains("vivaldi") && bid.contains("vivaldi")
            || lower.contains("chrome") && bid.contains("chrome")
            || lower.contains("safari") && bid.contains("safari")
            || lower.contains("firefox") && bid.contains("firefox")
            || lower.contains("arc") && bid.contains("arc")
    }
    activeBundleID = matched?["bundleID"] ?? clients.first?["bundleID"] ?? ""
}
var out: [String: Any] = [
    "title":    info["kMRMediaRemoteNowPlayingInfoTitle"]  as? String ?? "",
    "artist":   info["kMRMediaRemoteNowPlayingInfoArtist"] as? String ?? "",
    "rate":     info["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? Double ?? 0.0,
    "isPlaying": isPlaying,
    "rating":   info["kMRMediaRemoteNowPlayingInfoUserRating"] as? Double ?? -1.0,
    "sources":  clients,
    "activeBundleID": activeBundleID
]
if let d = info["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data { out["artwork"] = d.base64EncodedString() }
if let j = try? JSONSerialization.data(withJSONObject: out), let s = String(data: j, encoding: .utf8) { print(s) }
"""
    private static var currentTask: Process?
    private static var isQuerying = false

    static func getNowPlayingInfo(completion: @escaping ([String: Any]) -> Void) {
        // 上次查询还未结束则跳过，防止进程堆积
        guard !isQuerying else { return }
        isQuerying = true

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        task.arguments = ["-e", queryCode]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        task.terminationHandler = { _ in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                isQuerying = false
                currentTask = nil
                guard let str = String(data: data, encoding: .utf8), !str.isEmpty,
                      let jsonData = str.data(using: .utf8),
                      let json = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any]
                else { completion([:]); return }
                completion(json)
            }
        }
        do {
            currentTask = task
            try task.run()
            // 超过8秒还未完成则强制终止，防止卡死
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                if task.isRunning { task.terminate() }
            }
        } catch {
            isQuerying = false
            currentTask = nil
            DispatchQueue.main.async { completion([:]) }
        }
    }

    static func activateApp(bundleID: String) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return }
        app.activate(options: .activateIgnoringOtherApps)
    }

    private static let mrHandle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW
    )
    private static func symbol<T>(_ name: String) -> T? {
        guard let h = mrHandle, let ptr = dlsym(h, name) else { return nil }
        return unsafeBitCast(ptr, to: T.self)
    }

    static func sendCommand(_ command: UInt32) {
        typealias Fn = @convention(c) (UInt32, AnyObject?) -> Bool
        guard let fn: Fn = symbol("MRMediaRemoteSendCommand") else { return }
        _ = fn(command, nil)
    }

    static let cmdTogglePlayPause: UInt32 = 2
    static let cmdNextTrack: UInt32 = 4
    static let cmdPreviousTrack: UInt32 = 5
    static let cmdToggleShuffle: UInt32 = 14
    static let cmdToggleRepeat: UInt32 = 19
    static let cmdLike: UInt32 = 32
}

// Coalesces rapid-fire calls (e.g. every tick of a slider drag) down to roughly one per
// `interval`, while still guaranteeing a trailing call fires with whatever was last requested —
// otherwise the last few pixels of a drag would never actually get applied.
final class Throttler {
    private var lastFireAt: Date = .distantPast
    private var pending: DispatchWorkItem?

    func run(interval: TimeInterval = 0.08, action: @escaping () -> Void) {
        pending?.cancel()
        let now = Date()
        let elapsed = now.timeIntervalSince(lastFireAt)
        if elapsed >= interval {
            lastFireAt = now
            action()
        } else {
            let work = DispatchWorkItem(block: action)
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (interval - elapsed)) { [weak self] in
                self?.lastFireAt = Date()
                work.perform()
            }
        }
    }
}

// MARK: - MusicPlayerModel

final class MusicPlayerModel: ObservableObject {
    private struct AppleMusicSnapshot {
        let title: String
        let artist: String
        let isPlaying: Bool
        let artworkPath: String
        let position: Double
        let duration: Double
        let volume: Double
        let appVolume: Double  // Music.app's own "sound volume" — independent of system output volume
    }

    private static let preferredSourceIDs = ["com.apple.Music", "com.netease.163music"]
    private static let preferredSourceNames = [
        "com.apple.Music": "Apple Music",
        "com.netease.163music": "网易云音乐"
    ]

    @Published var title: String = ""
    @Published var artist: String = ""
    @Published var artwork: NSImage? = nil
    @Published var isPlaying: Bool = false
    @Published var isLiked: Bool = false
    @Published var isShuffle: Bool = false
    @Published var repeatMode: Int = 0  // 0=off, 1=one, 2=all
    @Published var playbackPosition: Double = 0   // seconds
    @Published var trackDuration: Double = 0      // seconds
    @Published var volume: Double = 0.5           // 0.0–1.0 (system output volume)
    @Published var appleMusicVolume: Double = 1.0 // 0.0–1.0 (Music.app's own "sound volume")
    @Published var sources: [AudioSource] = []
    @Published var activeBundleID: String = ""
    @Published var selectedBundleID: String = ""  // user's chosen source
    @Published var lockedBundleID: String = UserDefaults.standard.string(forKey: "music.lockedBundleID") ?? "" {
        didSet { UserDefaults.standard.set(lockedBundleID, forKey: "music.lockedBundleID") }
    }

    private var timer: Timer?
    private var isSwitching = false  // prevents refresh during source switch
    private var lastRefreshAt: Date = .distantPast
    private var pendingPlayState: Bool?
    private var pendingPlayStateUntil: Date = .distantPast
    private var pendingTrackChangeUntil: Date = .distantPast
    private var suppressedTrackKey: String = ""
    private var primaryHoldBundleID: String = ""
    private var primaryHoldUntil: Date = .distantPast
    private var lastShuffleRepeatRefreshAt: Date = .distantPast

    // Set by NookModel. Expensive media subprocess polling is only responsive while the
    // expanded music UI is actually visible; compact/background state can update lazily.
    var isInterfaceActive = false

    var selectedSource: AudioSource? { sources.first { $0.bundleID == selectedBundleID } }
    var showLikeButton: Bool {
        let target = controlBundleID
        if target == "com.apple.Music" { return isAppleFileTrack }
        return target == "com.netease.163music"
    }
    @Published var isAppleFileTrack: Bool = false

    var effectiveBundleID: String { lockedBundleID.isEmpty ? selectedBundleID : lockedBundleID }
    var controlBundleID: String { lockedBundleID.isEmpty ? activeBundleID : lockedBundleID }

    private var prefersAppleMusic: Bool {
        lockedBundleID.isEmpty || lockedBundleID == "com.apple.Music"
    }

    func toggleLock(for bundleID: String) {
        if lockedBundleID == bundleID {
            lockedBundleID = ""
        } else {
            lockedBundleID = bundleID
            selectedBundleID = bundleID
        }
    }

    init() {
        // A one-second scheduler plus Timer tolerance avoids waking the app four times per
        // second merely to discover that no refresh is due. The progress UI interpolates
        // locally, so a one-second media snapshot remains visually smooth while open.
        let t = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard Date() >= self.suppressAutoRefreshUntil else { return }
            let minInterval: TimeInterval = self.isInterfaceActive ? 1.0 : 10.0
            guard Date().timeIntervalSince(self.lastRefreshAt) >= minInterval else { return }
            self.lastRefreshAt = Date()
            self.refresh()
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
    }

    // Blocks the periodic background poll from racing with a button press's own confirm
    // refreshes, which could otherwise land out of order and flicker the displayed track.
    private var suppressAutoRefreshUntil: Date = .distantPast

    // Dragging a slider fires onChanged many times a second; spawning a fresh osascript
    // subprocess for every single one queues them up faster than they can finish, so the
    // actual volume visibly lags behind the thumb. Throttle the real command to roughly one
    // per 80ms, but always schedule a trailing call so the final value still lands even if the
    // drag stops mid-window.
    private let systemVolumeThrottle = Throttler()
    private let appleMusicVolumeThrottle = Throttler()

    func selectSource(_ source: AudioSource) {
        guard source.bundleID != activeBundleID else {
            selectedBundleID = source.bundleID
            return
        }
        selectedBundleID = source.bundleID
        isSwitching = true
        // Activate target app to make it the MediaRemote source
        MediaRemote.activateApp(bundleID: source.bundleID)
        // After 0.8s, refresh to get new source info
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.isSwitching = false
            self?.refresh()
        }
    }

    func refresh() {
        guard !isSwitching else { return }
        var didApplyMediaRemote = false
        MediaRemote.getNowPlayingInfo { [weak self] json in
            guard let self else { return }
            didApplyMediaRemote = true
            self.queryAppleMusicSnapshot { [weak self] appleSnapshot in
                self?.applyNowPlaying(json: json, appleSnapshot: appleSnapshot)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard !didApplyMediaRemote, let self else { return }
            self.queryAppleMusicSnapshot { [weak self] appleSnapshot in
                guard let self else { return }
                self.applyNowPlaying(json: [:], appleSnapshot: appleSnapshot)
            }
        }
    }

    private func applyNowPlaying(json: [String: Any], appleSnapshot: AppleMusicSnapshot?) {
        updateSources(from: json)
        // Keep the mixer's Apple Music slider in sync regardless of whether Apple Music is
        // the currently displayed/primary source — the whole point is being able to adjust
        // it while something else (NetEase, etc.) is the one shown up top.
        if let appleSnapshot, appleMusicVolume != appleSnapshot.appVolume {
            appleMusicVolume = appleSnapshot.appVolume
        }

        var newActive = json["activeBundleID"] as? String ?? ""
        var incomingTitle = json["title"] as? String ?? ""
        var incomingArtist = json["artist"] as? String ?? ""
        var incomingArtwork: NSImage?
        let mediaRemoteRate = json["rate"] as? Double ?? 0
        var incomingIsPlaying = mediaRemoteRate > 0 || (json["isPlaying"] as? Bool ?? false)

        if let b64 = json["artwork"] as? String, let data = Data(base64Encoded: b64) {
            incomingArtwork = NSImage(data: data)
        }

        // Only Apple Music and NetEase are ever displayed/controlled. MediaRemote's bundle
        // resolution can legitimately point at any app (a browser, a video app, etc.) — treat
        // anything else as if nothing came in at all, rather than showing/controlling it.
        if !newActive.isEmpty && !Self.preferredSourceIDs.contains(newActive) {
            newActive = ""
            incomingTitle = ""
            incomingArtist = ""
            incomingArtwork = nil
            incomingIsPlaying = false
        }

        // Apple Music exposes richer progress/artwork through AppleScript, but it should not
        // override another active MediaRemote source such as NetEase.
        if let appleSnapshot {
            let shouldUseAppleSnapshot =
                lockedBundleID == "com.apple.Music"
                || (lockedBundleID.isEmpty
                    && prefersAppleMusic
                    && !appleSnapshot.title.isEmpty
                    && (newActive.isEmpty || newActive == "com.apple.Music" || incomingTitle.isEmpty))
            if shouldUseAppleSnapshot {
                newActive = "com.apple.Music"
                incomingTitle = appleSnapshot.title
                incomingArtist = appleSnapshot.artist
                incomingIsPlaying = appleSnapshot.isPlaying
                if !appleSnapshot.artworkPath.isEmpty,
                   let fileImage = NSImage(contentsOfFile: appleSnapshot.artworkPath) {
                    incomingArtwork = fileImage
                }
            }
        }
        if shouldKeepHeldPrimary(incomingBundleID: newActive) {
            activeBundleID = primaryHoldBundleID
            selectedBundleID = primaryHoldBundleID
            isPlaying = resolvedPlaybackState(from: false)
            return
        }

        // A different, non-playing source should never steal the display from whatever is
        // actually still playing elsewhere (e.g. Apple Music's stale paused snapshot
        // shouldn't override NetEase while NetEase is genuinely playing).
        if !incomingIsPlaying, isPlaying, !activeBundleID.isEmpty, newActive != activeBundleID {
            return
        }

        if activeBundleID != newActive { activeBundleID = newActive }
        updatePrimaryHoldAfterApply(bundleID: newActive, isPlaying: incomingIsPlaying)
        let hasIncomingTrack = !incomingTitle.isEmpty || !incomingArtist.isEmpty
        let hasDisplayedTrack = !title.isEmpty || !artist.isEmpty || artwork != nil

        // When locked, only update display if the system is reporting the locked source.
        let locked = lockedBundleID
        if !locked.isEmpty && newActive != locked {
            if hasDisplayedTrack {
                if selectedBundleID.isEmpty || !sources.contains(where: { $0.bundleID == selectedBundleID }) {
                    selectedBundleID = locked
                }
                return
            }

            if hasIncomingTrack {
                lockedBundleID = ""
                selectedBundleID = newActive
            } else {
                selectedBundleID = locked
                return
            }
        }

        // 只有收到有效歌名才更新，空歌名时保留上一首信息（暂停/切换瞬间）
        guard !incomingTitle.isEmpty else {
            if let pending = pendingPlayState, Date() < pendingPlayStateUntil {
                isPlaying = pending
            } else {
                pendingPlayState = nil
                isPlaying = false
            }
            return
        }

        let incomingTrackKey = "\(incomingTitle)|\(incomingArtist)"
        if Date() < pendingTrackChangeUntil && incomingTrackKey == suppressedTrackKey {
            isPlaying = resolvedPlaybackState(from: incomingIsPlaying)
            return
        }
        if Date() >= pendingTrackChangeUntil {
            pendingTrackChangeUntil = .distantPast
            suppressedTrackKey = ""
        }

        let trackChanged = incomingTitle != title || incomingArtist != artist
        if title != incomingTitle { title = incomingTitle }
        if artist != incomingArtist { artist = incomingArtist }
        let resolvedIsPlaying = resolvedPlaybackState(from: incomingIsPlaying)
        if isPlaying != resolvedIsPlaying { isPlaying = resolvedIsPlaying }

        if let img = incomingArtwork, trackChanged || artwork == nil {
            artwork = img
            itunesFetchKey = "skip"  // 已有封面，阻止飞行中的 iTunes 请求覆盖
        } else if trackChanged {
            itunesFetchKey = ""
            if !incomingTitle.isEmpty {
                fetchArtworkFromItunes(title: incomingTitle, artist: incomingArtist)
            }
        }
        // 同一首歌无新封面 → 保留已有封面，不闪不重置

        if let snap = appleSnapshot, newActive == "com.apple.Music" {
            if snap.duration > 0 {
                playbackPosition = snap.position
                trackDuration = snap.duration
            }
            if volume != snap.volume { volume = snap.volume }
        } else if let pos = json["position"] as? Double, let dur = json["duration"] as? Double {
            playbackPosition = pos
            trackDuration = dur
        }

        if !newActive.isEmpty && lockedBundleID.isEmpty && incomingIsPlaying {
            selectedBundleID = newActive
        } else if selectedBundleID.isEmpty || !sources.contains(where: { $0.bundleID == selectedBundleID }) || newActive == "com.apple.Music" {
            selectedBundleID = newActive
        }

        let activeSource = controlBundleID
        if activeSource == "com.netease.163music" || activeSource == "com.apple.Music" {
            if trackChanged { refreshLikeState() }
        } else {
            isLiked = false
        }

        // Shuffle/repeat changes rarely and controls already request an explicit refresh.
        // Do not launch another osascript process for every now-playing snapshot.
        if trackChanged || Date().timeIntervalSince(lastShuffleRepeatRefreshAt) >= 10 {
            refreshShuffleRepeatState()
        }
    }

    private func updateSources(from json: [String: Any]) {
        let rawSources = (json["sources"] as? [[String: String]]) ?? []
        var byID: [String: AudioSource] = [:]

        for d in rawSources {
            guard let bid = d["bundleID"],
                  Self.preferredSourceIDs.contains(bid)
            else { continue }
            let name = Self.preferredSourceNames[bid] ?? d["name"] ?? bid
            byID[bid] = AudioSource(bundleID: bid, displayName: name)
        }

        for bid in Self.preferredSourceIDs where NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty == false {
            byID[bid] = AudioSource(bundleID: bid, displayName: Self.preferredSourceNames[bid] ?? bid)
        }

        let updatedSources = Self.preferredSourceIDs.compactMap { byID[$0] }
        if sources != updatedSources { sources = updatedSources }
    }

    private var itunesFetchKey: String = ""

    private func fetchArtworkFromItunes(title: String, artist: String) {
        let key = "\(title)|\(artist)"
        guard key != itunesFetchKey else { return }
        itunesFetchKey = key

        let query = "\(title) \(artist)"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(query)&entity=song&limit=1") else { return }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]],
                  let first = results.first,
                  let artURLStr = first["artworkUrl100"] as? String else { return }

            // 100x100 → 500x500
            let hiResStr = artURLStr.replacingOccurrences(of: "100x100", with: "500x500")
            guard let imgURL = URL(string: hiResStr) else { return }

            URLSession.shared.dataTask(with: imgURL) { [weak self] imgData, _, _ in
                guard let self, let imgData, let img = NSImage(data: imgData) else { return }
                DispatchQueue.main.async {
                    // 确保歌曲没有切换，且未被 MediaRemote 封面取代
                    if "\(self.title)|\(self.artist)" == key && self.itunesFetchKey == key {
                        self.artwork = img
                    }
                }
            }.resume()
        }.resume()
    }

    private var isQueryingApple = false

    private func queryAppleMusicSnapshot(completion: @escaping (AppleMusicSnapshot?) -> Void) {
        guard !isQueryingApple else { completion(nil); return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty == false else {
            completion(nil)
            return
        }

        let script = """
        set artPath to "/tmp/ynotch_apple_music_artwork"
        tell application "Music"
            if player state is stopped then return ""
            set trackName to name of current track
            set artistName to artist of current track
            set stateName to player state as text
            try
                if (count of artworks of current track) > 0 then
                    set rawData to data of artwork 1 of current track
                    set fileRef to open for access POSIX file artPath with write permission
                    set eof of fileRef to 0
                    write rawData to fileRef
                    close access fileRef
                else
                    set artPath to ""
                end if
            on error
                try
                    close access POSIX file artPath
                end try
                set artPath to ""
            end try
            set pos to player position
            set dur to 0
            try
                set dur to duration of current track
            end try
            set vol to output volume of (get volume settings)
            set appVol to sound volume
            return stateName & "\t" & trackName & "\t" & artistName & "\t" & artPath & "\t" & (pos as text) & "\t" & (dur as text) & "\t" & (vol as text) & "\t" & (appVol as text)
        end tell
        """

        isQueryingApple = true
        runOsascript(script) { [weak self] result in
            self?.isQueryingApple = false
            let parts = result.components(separatedBy: "\t")
            guard parts.count >= 3, !parts[1].isEmpty else {
                completion(nil)
                return
            }

            completion(
                AppleMusicSnapshot(
                    title: parts[1],
                    artist: parts[2],
                    isPlaying: parts[0] == "playing",
                    artworkPath: parts.count >= 4 ? parts[3] : "",
                    position: parts.count >= 6 ? Double(parts[4]) ?? 0 : 0,
                    duration: parts.count >= 6 ? Double(parts[5]) ?? 0 : 0,
                    volume: parts.count >= 7 ? (Double(parts[6]) ?? 50) / 100.0 : 0.5,
                    appVolume: parts.count >= 8 ? (Double(parts[7]) ?? 100) / 100.0 : 1.0
                )
            )
        }
    }


    private func runOsascript(_ appleScript: String, completion: ((String) -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", appleScript]
            let pipe = Pipe()
            let errPipe = Pipe()
            task.standardOutput = pipe
            task.standardError = errPipe
            do {
                try task.run()
                task.waitUntilExit()
            } catch {
                DispatchQueue.main.async { completion?("") }
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let resultStr = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async { completion?(resultStr) }
        }
    }

    func toggleLike() {
        let target = controlBundleID
        if target == "com.apple.Music" {
            let script = """
            tell application "Music"
                set t to current track
                if class of t is not file track then return "unsupported"
                if loved of t then
                    set loved of t to false
                    return "false"
                else
                    set loved of t to true
                    return "true"
                end if
            end tell
            """
            runOsascript(script) { result in
                DispatchQueue.main.async {
                    if result == "unsupported" { return }
                    self.isLiked = (result == "true")
                }
            }
        } else {
            let script = """
            tell application "System Events"
                tell process "NeteaseMusic"
                    tell menu bar 1
                        tell menu "控制"
                            set itemNames to name of every menu item
                            if "取消喜欢" is in itemNames then
                                click menu item "取消喜欢"
                            else if "喜欢歌曲" is in itemNames then
                                click menu item "喜欢歌曲"
                            end if
                        end tell
                    end tell
                end tell
            end tell
            """
            runOsascript(script)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshLikeState() }
        }
    }

    func refreshLikeState() {
        let target = controlBundleID
        if target == "com.apple.Music" {
            let script = """
            tell application "Music"
                set t to current track
                if class of t is not file track then return "unsupported"
                if loved of t then return "true"
                return "false"
            end tell
            """
            runOsascript(script) { result in
                DispatchQueue.main.async {
                    if result == "unsupported" {
                        self.isAppleFileTrack = false
                        self.isLiked = false
                    } else {
                        self.isAppleFileTrack = true
                        self.isLiked = (result == "true")
                    }
                }
            }
        } else {
            let script = """
            tell application "System Events"
                tell process "NeteaseMusic"
                    tell menu bar 1
                        tell menu "控制"
                            set itemNames to name of every menu item
                            if "取消喜欢" is in itemNames then
                                return "liked"
                            else if "喜欢歌曲" is in itemNames then
                                return "not_liked"
                            else
                                return "unknown"
                            end if
                        end tell
                    end tell
                end tell
            end tell
            """
            runOsascript(script) { result in
                DispatchQueue.main.async { self.isLiked = (result == "liked") }
            }
        }
    }

    func refreshShuffleRepeatState() {
        lastShuffleRepeatRefreshAt = Date()
        let target = controlBundleID
        if target == "com.apple.Music" {
            runOsascript("""
            tell application "Music"
                set s to shuffle enabled
                set r to song repeat
                if r is off then
                    return (s as text) & ",0"
                else if r is one then
                    return (s as text) & ",1"
                else
                    return (s as text) & ",2"
                end if
            end tell
            """) { [weak self] result in
                let parts = result.components(separatedBy: ",")
                guard parts.count == 2, let self else { return }
                self.isShuffle = parts[0] == "true"
                self.repeatMode = Int(parts[1]) ?? 0
            }
        } else {
            // NetEase: no easy state query, leave unchanged
        }
    }

    func seek(to position: Double) {
        let target = controlBundleID
        if target == "com.apple.Music" {
            runOsascript("tell application \"Music\" to set player position to \(position)")
            playbackPosition = position
        }
    }

    func setVolume(_ v: Double) {
        volume = v  // instant slider feedback, independent of the throttled command below
        systemVolumeThrottle.run { [weak self] in
            self?.runOsascript("set volume output volume \(Int(v * 100))")
        }
    }

    func setAppleMusicVolume(_ v: Double) {
        appleMusicVolume = v  // instant slider feedback, independent of the throttled command below
        appleMusicVolumeThrottle.run { [weak self] in
            self?.runOsascript("tell application \"Music\" to set sound volume to \(Int(v * 100))")
        }
    }

    private func resolvedPlaybackState(from incoming: Bool) -> Bool {
        guard let pending = pendingPlayState else { return incoming }
        if incoming == pending || Date() >= pendingPlayStateUntil {
            pendingPlayState = nil
            return incoming
        }
        return pending
    }

    private func holdPrimarySource(_ bundleID: String, duration: TimeInterval) {
        guard !bundleID.isEmpty else { return }
        primaryHoldBundleID = bundleID
        primaryHoldUntil = Date().addingTimeInterval(duration)
    }

    private func shouldKeepHeldPrimary(incomingBundleID: String) -> Bool {
        guard Date() < primaryHoldUntil,
              !primaryHoldBundleID.isEmpty,
              primaryHoldBundleID != "com.apple.Music",
              activeBundleID == primaryHoldBundleID,
              incomingBundleID == "com.apple.Music",
              !title.isEmpty else {
            return false
        }
        return true
    }

    private func updatePrimaryHoldAfterApply(bundleID: String, isPlaying: Bool) {
        if Date() >= primaryHoldUntil {
            primaryHoldBundleID = ""
            primaryHoldUntil = .distantPast
        }

        if !bundleID.isEmpty, bundleID != "com.apple.Music", isPlaying {
            holdPrimarySource(bundleID, duration: 12)
        } else if bundleID == "com.apple.Music", Date() >= primaryHoldUntil {
            primaryHoldBundleID = ""
        }
    }

    private func ensureActiveSource(then work: @escaping () -> Void) {
        // MRMediaRemoteSendCommand is NOT app-targeted — it always goes to whatever macOS's
        // own NowPlaying arbitration currently considers active, which can still be a browser
        // genuinely producing audio even while our card displays Apple Music (activeBundleID
        // reflects what we chose to *show*, not necessarily who macOS thinks owns NowPlaying
        // right now). Previously this skipped activateApp whenever target == activeBundleID,
        // assuming "already active, no need" — but that assumption is exactly what lets the
        // command silently land on the wrong app. Always (re)activate the target first.
        let target = controlBundleID
        guard !target.isEmpty else {
            work()
            return
        }
        MediaRemote.activateApp(bundleID: target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func beginPendingTrackChange() {
        suppressedTrackKey = "\(title)|\(artist)"
        pendingTrackChangeUntil = Date().addingTimeInterval(2.2)
        suppressAutoRefreshUntil = Date().addingTimeInterval(2.9)
    }

    private func scheduleTrackChangeRefreshes() {
        for delay in [0.08, 0.16, 0.28, 0.45, 0.70, 1.05, 1.55, 2.10] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.refresh() }
        }
    }

    func togglePlayPause() {
        let targetState = !isPlaying
        let targetBundleID = controlBundleID
        if !targetState, !targetBundleID.isEmpty, targetBundleID != "com.apple.Music" {
            holdPrimarySource(targetBundleID, duration: 18)
        } else if targetBundleID == "com.apple.Music" {
            primaryHoldBundleID = ""
            primaryHoldUntil = .distantPast
        }
        pendingPlayState = targetState
        pendingPlayStateUntil = Date().addingTimeInterval(1.4)
        isPlaying = targetState
        suppressAutoRefreshUntil = Date().addingTimeInterval(1.9)
        let scheduleConfirms = {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { self.refresh() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { self.refresh() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) { self.refresh() }
        }
        if targetBundleID == "com.apple.Music" {
            // AppleScript addresses Music.app directly by name — unlike
            // MRMediaRemoteSendCommand (system-wide, routed to whatever macOS's own
            // NowPlaying arbitration currently favors, e.g. a browser that's actually
            // producing audio), this can never land on the wrong app.
            runOsascript("tell application \"Music\" to playpause")
            scheduleConfirms()
        } else {
            ensureActiveSource {
                MediaRemote.sendCommand(MediaRemote.cmdTogglePlayPause)
                scheduleConfirms()
            }
        }
    }

    func nextTrack() {
        beginPendingTrackChange()
        if controlBundleID == "com.apple.Music" {
            runOsascript("tell application \"Music\" to next track")
            scheduleTrackChangeRefreshes()
        } else {
            ensureActiveSource {
                MediaRemote.sendCommand(MediaRemote.cmdNextTrack)
                self.scheduleTrackChangeRefreshes()
            }
        }
    }
    func previousTrack() {
        beginPendingTrackChange()
        if controlBundleID == "com.apple.Music" {
            runOsascript("tell application \"Music\" to previous track")
            scheduleTrackChangeRefreshes()
        } else {
            ensureActiveSource {
                MediaRemote.sendCommand(MediaRemote.cmdPreviousTrack)
                self.scheduleTrackChangeRefreshes()
            }
        }
    }
    func toggleShuffle() {
        let target = controlBundleID
        if target == "com.apple.Music" || (target.isEmpty && activeBundleID == "com.apple.Music") {
            runOsascript("""
            tell application "Music"
                set shuffle enabled to not shuffle enabled
            end tell
            """)
        } else if target == "com.netease.163music" || (target.isEmpty && activeBundleID == "com.netease.163music") {
            runOsascript("""
            tell application "System Events"
                tell process "NeteaseMusic"
                    tell menu bar 1
                        tell menu "控制"
                            set itemNames to name of every menu item
                            if "随机播放" is in itemNames then
                                click menu item "随机播放"
                            else if "顺序播放" is in itemNames then
                                click menu item "顺序播放"
                            end if
                        end tell
                    end tell
                end tell
            end tell
            """) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.refreshShuffleRepeatState() }
            }
        } else {
            ensureActiveSource { MediaRemote.sendCommand(MediaRemote.cmdToggleShuffle) }
        }
    }

    func toggleRepeat() {
        let target = controlBundleID
        if target == "com.apple.Music" || (target.isEmpty && activeBundleID == "com.apple.Music") {
            runOsascript("""
            tell application "Music"
                if song repeat is off then
                    set song repeat to one
                else if song repeat is one then
                    set song repeat to all
                else
                    set song repeat to off
                end if
            end tell
            """) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.refreshShuffleRepeatState() }
            }
        } else if target == "com.netease.163music" || (target.isEmpty && activeBundleID == "com.netease.163music") {
            runOsascript("""
            tell application "System Events"
                tell process "NeteaseMusic"
                    tell menu bar 1
                        tell menu "控制"
                            set itemNames to name of every menu item
                            if "单曲循环" is in itemNames then
                                click menu item "单曲循环"
                            else if "列表循环" is in itemNames then
                                click menu item "列表循环"
                            else if "顺序播放" is in itemNames then
                                click menu item "顺序播放"
                            end if
                        end tell
                    end tell
                end tell
            end tell
            """)
        } else {
            ensureActiveSource { MediaRemote.sendCommand(MediaRemote.cmdToggleRepeat) }
        }
    }
}

// MARK: -

enum NookTab { case files, music, pinned, recent, links, linkGroups }

enum DisplayMode: String {
    case all
    case main
}

enum AnimationStrength: String {
    case off
    case gentle
    case standard
}

private enum NookLayout {
    static let compactWidth: CGFloat = 188
    static let compactHeight: CGFloat = 12
    static let topOverlap: CGFloat = 4
    static let compactCornerRadius: CGFloat = 16
    static let compactSideBow: CGFloat = 1.4
    static let compactShoulderSize: CGFloat = 12   // concave shoulder arc radius
    static var compactTotalWidth: CGFloat { compactWidth + compactShoulderSize * 2 }
    static let notchedCompactWidth: CGFloat = 268
    static let notchedCompactHeight: CGFloat = 34
    static let expandedWidth: CGFloat = 720
    static let expandedHeight: CGFloat = 272
    static let expandedContentWidth: CGFloat = 660
    static let expandedContentHeight: CGFloat = 254
    // The music tab is now a single card (~158pt) — much shorter than even the file-list
    // tab's now-trimmed default, so it gets its own smaller budget instead of leaving a big
    // empty gap below the card. Keeps the same 18pt chrome/content delta as the defaults above.
    static let musicExpandedHeight: CGFloat = 285
    static let musicExpandedContentHeight: CGFloat = 267
    static let expandedNotchClearance: CGFloat = 28
    // Was 58 — that shrank the "stay expanded" hover zone so much it excluded the whole bottom
    // stats bar, which used to be non-interactive. Now that it holds a clickable dark/light
    // toggle, hovering over that button fell outside the zone and collapsed the panel out from
    // under the cursor. Trimmed down to just the panel's outer shadow margin instead.
    static let expandedHoverBottomTrim: CGFloat = 10
    static let minExpandedScale: CGFloat = 0.84
    static let fullSizeScreenWidth: CGFloat = 1760
}

struct NookPanelMetrics: Equatable {
    let scale: CGFloat
    let hasPhysicalNotch: Bool
    let topContentInset: CGFloat
    let compactWidth: CGFloat
    let compactHeight: CGFloat
    let compactTotalWidth: CGFloat
    let rawContentHeight: CGFloat   // pre-scale frame height (grows with menu bar)
    let expandedWidth: CGFloat
    let expandedHeight: CGFloat
    let expandedContentWidth: CGFloat
    let expandedContentHeight: CGFloat

    static let standard = NookPanelMetrics(scale: 1, hasPhysicalNotch: false, topContentInset: 16)

    init(
        scale: CGFloat,
        hasPhysicalNotch: Bool,
        topContentInset: CGFloat,
        baseExpandedHeight: CGFloat = NookLayout.expandedHeight,
        baseExpandedContentHeight: CGFloat = NookLayout.expandedContentHeight
    ) {
        self.scale = scale
        self.hasPhysicalNotch = hasPhysicalNotch
        self.topContentInset = topContentInset
        self.compactWidth = hasPhysicalNotch ? NookLayout.notchedCompactWidth : NookLayout.compactWidth
        self.compactHeight = hasPhysicalNotch ? NookLayout.notchedCompactHeight : NookLayout.compactHeight
        self.compactTotalWidth = hasPhysicalNotch ? NookLayout.notchedCompactWidth : NookLayout.compactTotalWidth
        let extraTop = max(0, topContentInset - 16)
        self.rawContentHeight = baseExpandedContentHeight + extraTop
        self.expandedWidth = NookLayout.expandedWidth * scale
        self.expandedHeight = (baseExpandedHeight + extraTop) * scale
        self.expandedContentWidth = NookLayout.expandedContentWidth * scale
        self.expandedContentHeight = (baseExpandedContentHeight + extraTop) * scale
    }
}

final class AppSettings: ObservableObject {
    @Published var displayModeRaw: String {
        didSet { UserDefaults.standard.set(displayModeRaw, forKey: "settings.displayMode") }
    }
    @Published var verticalOffset: Double {
        didSet { UserDefaults.standard.set(verticalOffset, forKey: "settings.verticalOffset") }
    }
    @Published var flowBorderEnabled: Bool {
        didSet { UserDefaults.standard.set(flowBorderEnabled, forKey: "settings.flowBorderEnabled") }
    }
    @Published var animationStrengthRaw: String {
        didSet { UserDefaults.standard.set(animationStrengthRaw, forKey: "settings.animationStrength") }
    }
    @Published var maxItems: Int {
        didSet { UserDefaults.standard.set(maxItems, forKey: "settings.maxItems") }
    }
    @Published var clearOnQuit: Bool {
        didSet { UserDefaults.standard.set(clearOnQuit, forKey: "settings.clearOnQuit") }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            UserDefaults.standard.set(launchAtLogin, forKey: "settings.launchAtLogin")
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    func applyLaunchAtLogin(_ enable: Bool) {
        let plistName = "com.ynotch.launcher"
        let launchAgentsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
        let plistURL = launchAgentsDir.appendingPathComponent("\(plistName).plist")
        let bundledExecPath = Bundle.main.executablePath
            ?? ProcessInfo.processInfo.arguments[0]
        let currentBundleURL = Bundle.main.bundleURL
        let installedAppPaths = ["/Applications/ynotch.app", "/Applications/NotchShelf.app"]
        let programArguments: [String]
        if currentBundleURL.pathExtension == "app" {
            programArguments = ["/usr/bin/open", currentBundleURL.path]
        } else if let installedAppPath = installedAppPaths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            programArguments = ["/usr/bin/open", installedAppPath]
        } else {
            programArguments = [bundledExecPath]
        }
        let launchDomain = "gui/\(getuid())"

        if enable {
            try? FileManager.default.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": plistName,
                "ProgramArguments": programArguments,
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
            runLaunchctl(["bootout", launchDomain, plistURL.path])
            runLaunchctl(["bootstrap", launchDomain, plistURL.path])
        } else {
            runLaunchctl(["bootout", launchDomain, plistURL.path])
            try? FileManager.default.removeItem(at: plistURL)
        }
    }

    private func runLaunchctl(_ arguments: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = arguments
        try? p.run()
        p.waitUntilExit()
    }

    init() {
        let defaults = UserDefaults.standard
        self.displayModeRaw = defaults.string(forKey: "settings.displayMode") ?? DisplayMode.main.rawValue
        self.verticalOffset = defaults.object(forKey: "settings.verticalOffset") as? Double ?? 0
        self.flowBorderEnabled = defaults.object(forKey: "settings.flowBorderEnabled") as? Bool ?? true
        self.animationStrengthRaw = defaults.string(forKey: "settings.animationStrength") ?? AnimationStrength.standard.rawValue
        let storedMaxItems = defaults.object(forKey: "settings.maxItems") as? Int
        self.maxItems = storedMaxItems ?? 24
        self.clearOnQuit = defaults.object(forKey: "settings.clearOnQuit") as? Bool ?? false
        let storedLaunch = defaults.object(forKey: "settings.launchAtLogin") as? Bool
        self.launchAtLogin = storedLaunch ?? true
        // 首次启动时自动注册开机启动
        if storedLaunch == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.applyLaunchAtLogin(true)
            }
        }
    }

    var displayMode: DisplayMode {
        DisplayMode(rawValue: displayModeRaw) ?? .all
    }

    var animationStrength: AnimationStrength {
        AnimationStrength(rawValue: animationStrengthRaw) ?? .standard
    }

    var animationDuration: Double {
        switch animationStrength {
        case .off: return 0
        case .gentle: return 0.14
        case .standard: return 0.24
        }
    }
}

// MARK: - RecentFilesModel

final class RecentFilesModel: ObservableObject {
    @Published var pinnedFiles: [URL] = []
    @Published var recentFiles: [URL] = []

    private let pinnedKey = "recentFiles.pinned"

    init() {
        loadPinned()
        startRecentQuery()
    }

    func loadPinned() {
        let paths = UserDefaults.standard.stringArray(forKey: pinnedKey) ?? []
        pinnedFiles = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func savePinned() {
        UserDefaults.standard.set(pinnedFiles.map(\.path), forKey: pinnedKey)
    }

    func pin(_ url: URL) {
        guard !pinnedFiles.contains(url) else { return }
        pinnedFiles.insert(url, at: 0)
        if pinnedFiles.count > 5 { pinnedFiles = Array(pinnedFiles.prefix(5)) }
        savePinned()
    }

    func unpin(_ url: URL) {
        pinnedFiles.removeAll { $0 == url }
        savePinned()
    }

    func startRecentQuery() {
        refreshRecent()
    }

    func refreshRecent() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let urls = Self.fetchRecentByLastUsed(limit: 5)
            DispatchQueue.main.async { self?.recentFiles = urls }
        }
    }

    private static func fetchRecentByLastUsed(limit: Int) -> [URL] {
        // Step1: mdfind 拿候选路径（7天内打开过的非文件夹文件）
        let find = Process()
        find.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        find.arguments = ["-onlyin", NSHomeDirectory(),
                          "kMDItemLastUsedDate > $time.now(-604800) && kMDItemContentType != 'public.folder'"]
        let findPipe = Pipe()
        find.standardOutput = findPipe
        find.standardError = Pipe()
        try? find.run(); find.waitUntilExit()
        let out = String(data: findPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let fm = FileManager.default
        // 先过滤存在的文件，保证 paths 和 mdls 输出行数严格对应
        let paths = out.components(separatedBy: "\n")
            .filter { !$0.isEmpty && fm.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return [] }

        // Step2: 用 mdls 批量读取 kMDItemLastUsedDate（一次调用，不加 -raw）
        // 输出格式：每行 "kMDItemLastUsedDate = 2026-06-29 19:58:16 +0000"，顺序与 paths 一致
        let mdls = Process()
        mdls.executableURL = URL(fileURLWithPath: "/usr/bin/mdls")
        mdls.arguments = ["-name", "kMDItemLastUsedDate"] + paths
        let mdlsPipe = Pipe()
        mdls.standardOutput = mdlsPipe
        mdls.standardError = Pipe()
        try? mdls.run(); mdls.waitUntilExit()
        let datesOut = String(data: mdlsPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        // 每行格式：kMDItemLastUsedDate = 2026-06-29 19:58:16 +0000
        let dateLines = datesOut.components(separatedBy: "\n").filter { $0.contains("kMDItemLastUsedDate") }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        var pairs: [(URL, Date)] = []
        for (i, path) in paths.enumerated() {
            guard i < dateLines.count else { break }
            let line = dateLines[i]
            guard let eqRange = line.range(of: "= "),
                  !line.contains("(null)") else { continue }
            let ds = String(line[eqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let date = fmt.date(from: ds) else { continue }
            pairs.append((URL(fileURLWithPath: path), date))
        }
        return pairs.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }
}

// MARK: - DragState（全局拖拽锁）

final class DragState {
    static let shared = DragState()
    var isDragging = false
    private var resetWork: DispatchWorkItem?

    func begin() {
        isDragging = true
        resetWork?.cancel()
        // 保底：3秒后自动解锁，防止 onDrop 没触发导致永远锁住
        let w = DispatchWorkItem { [weak self] in self?.isDragging = false }
        resetWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    func end() {
        resetWork?.cancel()
        // 松开后给 200ms 缓冲，让面板有时间感知鼠标回到区域内
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.isDragging = false
        }
    }
}

// MARK: - MenuTrackingState（右键菜单打开期间禁止面板收起）

// SwiftUI's .contextMenu opens a plain NSMenu that is neither a sheet nor a child window of
// the panel, so none of the existing "don't collapse" guards (isKeyWindow / attachedSheet /
// childWindows) catch it. While the menu is tracking, moving the mouse down through its items
// naturally leaves the panel's hover zone, so the hover-poll timer (which keeps firing even
// during menu tracking, since it's scheduled on .common run loop modes) was collapsing the
// panel out from under an open menu. NSMenu.didBeginTrackingNotification/didEndTrackingNotification
// are posted globally for any menu, regardless of what created it — the same reliable,
// notification-driven approach already used for DragState instead of polling heuristics.
final class MenuTrackingState {
    static let shared = MenuTrackingState()
    var isMenuOpen = false
}

// NookRootView has a catch-all .onTapGesture that toggles the panel expanded/collapsed on any
// click not otherwise consumed — meant for tapping empty background, or the compact pill itself.
// SwiftUI Buttons normally swallow a click before it bubbles up to that ancestor gesture. FilePill
// no longer uses a Button (a raw NSView driving native drag-and-drop replaced it, see
// FileDragSourceView) and that native view doesn't signal SwiftUI's gesture system that the click
// was handled, so every pill tap was also toggling the whole panel closed. This flag lets
// FileDragSourceView explicitly suppress the very next root-level tap it would otherwise leak into.
final class PillInteractionState {
    static let shared = PillInteractionState()
    var suppressNextRootTap = false
}

// MARK: - NookModel

final class NookModel: ObservableObject {
    @Published var expandedPanelID: UUID?
    @Published var stagedFiles: [URL] = []
    @Published var pinnedPanelID: UUID?
    @Published var panelMetrics: [UUID: NookPanelMetrics] = [:]
    @Published var isSelectingFiles = false
    let settings: AppSettings
    let musicPlayer = MusicPlayerModel()
    let recentFiles = RecentFilesModel()
    let finderFavorites = FinderFavoritesModel()
    let quickLinks = QuickLinksModel()
    var resizeHandler: ((UUID, Bool) -> Void)?
    var makePanelKeyHandler: ((UUID) -> Void)?
    var tabChangeHandler: ((UUID, NookTab) -> Void)?
    private var activeTabByPanel: [UUID: NookTab] = [:]

    init(settings: AppSettings) {
        self.settings = settings
    }

    func isExpanded(_ panelID: UUID) -> Bool {
        expandedPanelID == panelID || pinnedPanelID == panelID
    }

    func isPinned(_ panelID: UUID) -> Bool {
        pinnedPanelID == panelID
    }

    func metrics(for panelID: UUID) -> NookPanelMetrics {
        panelMetrics[panelID] ?? .standard
    }

    func activeTab(for panelID: UUID) -> NookTab {
        activeTabByPanel[panelID] ?? .files
    }

    func setActiveTab(_ tab: NookTab, for panelID: UUID) {
        guard activeTabByPanel[panelID] != tab else { return }
        activeTabByPanel[panelID] = tab
        updateMusicPollingState()
        tabChangeHandler?(panelID, tab)
    }

    func setExpanded(_ expanded: Bool, for panelID: UUID) {
        if expanded {
            expandedPanelID = panelID
        } else if expandedPanelID == panelID {
            expandedPanelID = nil
        }
        updateMusicPollingState()
        resizeHandler?(panelID, isExpanded(panelID))
    }

    func togglePinned(for panelID: UUID) {
        if pinnedPanelID == panelID {
            pinnedPanelID = nil
        } else {
            pinnedPanelID = panelID
            expandedPanelID = panelID
        }
        updateMusicPollingState()
        resizeHandler?(panelID, isExpanded(panelID))
    }

    func collapse(_ panelID: UUID) {
        if pinnedPanelID == panelID {
            pinnedPanelID = nil
        }
        if expandedPanelID == panelID {
            expandedPanelID = nil
        }
        updateMusicPollingState()
        resizeHandler?(panelID, false)
    }

    private func updateMusicPollingState() {
        let visiblePanelID = pinnedPanelID ?? expandedPanelID
        musicPlayer.isInterfaceActive = visiblePanelID.map { activeTab(for: $0) == .music } ?? false
    }

    func addFiles(urls: [URL], from panelID: UUID? = nil) {
        guard !urls.isEmpty else { return }
        snapshotForUndo()
        for url in urls where !stagedFiles.contains(url) {
            stagedFiles.append(url)
        }
        if stagedFiles.count > settings.maxItems {
            stagedFiles = Array(stagedFiles.suffix(settings.maxItems))
        }
        if let panelID {
            setExpanded(true, for: panelID)
        }
    }

    func addFiles(from providers: [NSItemProvider], panelID: UUID? = nil) -> Bool {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = item as? URL
                }

                guard let url else { return }
                DispatchQueue.main.async {
                    self.addFiles(urls: [url], from: panelID)
                }
            }
        }
        return true
    }

    func remove(_ url: URL) {
        snapshotForUndo()
        stagedFiles.removeAll { $0 == url }
    }

    func remove(urls: Set<URL>) {
        snapshotForUndo()
        stagedFiles.removeAll { urls.contains($0) }
    }

    func clearAll() {
        guard !stagedFiles.isEmpty else { return }
        snapshotForUndo()
        stagedFiles.removeAll()
    }

    private var stagedFilesUndoStack: [[URL]] = []
    private var stagedFilesRedoStack: [[URL]] = []
    private let stagedFilesUndoDepth = 20

    private func snapshotForUndo() {
        stagedFilesUndoStack.append(stagedFiles)
        if stagedFilesUndoStack.count > stagedFilesUndoDepth {
            stagedFilesUndoStack.removeFirst()
        }
        stagedFilesRedoStack.removeAll()
    }

    var canUndoStagedFiles: Bool { !stagedFilesUndoStack.isEmpty }
    var canRedoStagedFiles: Bool { !stagedFilesRedoStack.isEmpty }

    func undoStagedFiles() {
        guard let previous = stagedFilesUndoStack.popLast() else { return }
        stagedFilesRedoStack.append(stagedFiles)
        stagedFiles = previous
    }

    func redoStagedFiles() {
        guard let next = stagedFilesRedoStack.popLast() else { return }
        stagedFilesUndoStack.append(stagedFiles)
        stagedFiles = next
    }

    func copyFile(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
    }

    func copyPath(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.path, forType: .string)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openContainingFolder() {
        guard let firstURL = stagedFiles.first else { return }
        NSWorkspace.shared.open(firstURL.deletingLastPathComponent())
    }

    func quit() {
        NSApp.terminate(nil)
    }

    func restart() {
        // Spawn a detached helper that waits for this process to fully exit (releasing the
        // single-instance lock) before relaunching the same executable, then terminate.
        guard let executablePath = Bundle.main.executablePath else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; open -n \"\(executablePath)\""]
        try? task.run()
        NSApp.terminate(nil)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private struct ScreenPanel {
        let id: UUID
        weak var screen: NSScreen?
        let panel: NSPanel
    }

    private let settings = AppSettings()
    private lazy var model = NookModel(settings: settings)
    private var panels: [ScreenPanel] = []
    private var hoverSafetyTimer: Timer?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var frameTimers: [UUID: Timer] = [:]
    private var collapseWork: [UUID: DispatchWorkItem] = [:]
    private var settingsWindow: NSWindow?
    private var manualRevealUntil: Date = .distantPast

    private func compactSizeForScreen(_ screen: NSScreen) -> NSSize {
        let metrics = panelMetrics(for: screen)
        return NSSize(width: metrics.compactTotalWidth, height: metrics.compactHeight)
    }

    private func panelMetrics(for screen: NSScreen, activeTab: NookTab = .files) -> NookPanelMetrics {
        let rawScale = screen.frame.width / NookLayout.fullSizeScreenWidth
        let scale = min(1, max(NookLayout.minExpandedScale, rawScale))
        let hasPhysicalNotch = hasPhysicalNotch(on: screen)
        // menuBarHeight includes the notched menu bar area; only built-in notch displays need extra clearance.
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        let topContentInset: CGFloat = hasPhysicalNotch
            ? max(16, menuBarHeight + NookLayout.expandedNotchClearance)
            : 8
        if activeTab == .music {
            return NookPanelMetrics(
                scale: scale,
                hasPhysicalNotch: hasPhysicalNotch,
                topContentInset: topContentInset,
                baseExpandedHeight: NookLayout.musicExpandedHeight,
                baseExpandedContentHeight: NookLayout.musicExpandedContentHeight
            )
        }
        return NookPanelMetrics(scale: scale, hasPhysicalNotch: hasPhysicalNotch, topContentInset: topContentInset)
    }

    private func hasPhysicalNotch(on screen: NSScreen) -> Bool {
        let screenName = screen.localizedName.lowercased()
        let isBuiltInDisplay = screenName.contains("built-in") || screenName.contains("built in")
        return isBuiltInDisplay && screen.safeAreaInsets.top > 0
    }

    // Compact notch: attached to the physical top edge with only the bottom corners rounded.
    private func compactFrame(on screen: NSScreen) -> NSRect {
        let sf = screen.frame
        let metrics = panelMetrics(for: screen)
        let y = metrics.hasPhysicalNotch
            ? sf.maxY - metrics.compactHeight
            : sf.maxY - metrics.compactHeight + NookLayout.topOverlap
        return NSRect(
            x: sf.midX - metrics.compactTotalWidth / 2,
            y: y,
            width: metrics.compactTotalWidth,
            height: metrics.compactHeight
        )
    }

    private func compactHoverZone(on screen: NSScreen) -> NSRect {
        let frame = compactFrame(on: screen)
        let metrics = panelMetrics(for: screen)
        return metrics.hasPhysicalNotch
            ? frame.insetBy(dx: -12, dy: -10)
            : frame.insetBy(dx: -8, dy: -6)
    }

    // Expanded panel stays anchored near the notch for stable tab switching.
    private func expandedFrame(on screen: NSScreen, panelID: UUID) -> NSRect {
        let sf = screen.frame
        let metrics = panelMetrics(for: screen, activeTab: model.activeTab(for: panelID))
        return NSRect(
            x: sf.midX - metrics.expandedWidth / 2,
            y: sf.maxY - metrics.expandedHeight,
            width: metrics.expandedWidth,
            height: metrics.expandedHeight
        )
    }

    private func expandedHoverZone(on screen: NSScreen) -> NSRect {
        let sf = screen.frame
        let metrics = panelMetrics(for: screen)
        let bottomTrim = NookLayout.expandedHoverBottomTrim * metrics.scale
        let height = max(1, metrics.expandedContentHeight - bottomTrim)
        return NSRect(
            x: sf.midX - metrics.expandedContentWidth / 2,
            y: sf.maxY - height,
            width: metrics.expandedContentWidth,
            height: height
        )
    }

    private func resizePanel(_ panel: NSPanel, id panelID: UUID, to target: NSRect, on screen: NSScreen, expanded: Bool, duration: TimeInterval) {
        frameTimers[panelID]?.invalidate()
        frameTimers[panelID] = nil

        guard duration > 0 else {
            panel.setFrame(target, display: true)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.allowsImplicitAnimation = true
            context.timingFunction = expanded
                ? CAMediaTimingFunction(controlPoints: 0.20, 0.86, 0.20, 1.0)
                : CAMediaTimingFunction(controlPoints: 0.32, 0.0, 0.18, 1.0)
            panel.animator().setFrame(target, display: true)
        } completionHandler: { [weak self, weak panel] in
            panel?.setFrame(target, display: true)
            self?.frameTimers[panelID] = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleRevealNotification),
            name: SingleInstanceLock.revealNotification,
            object: nil
        )
        createPanels()
        observeSettings()
        observeScreenChanges()
        observeMenuTracking()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.revealMainPanel()
        }
    }

    private func observeMenuTracking() {
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { _ in
            MenuTrackingState.shared.isMenuOpen = true
        }
        NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { _ in
            MenuTrackingState.shared.isMenuOpen = false
        }
    }

    // Each panel holds a `weak var screen: NSScreen?`. macOS invalidates and rebuilds its
    // entire NSScreen.screens array on essentially any display reconfiguration — connecting or
    // disconnecting an external monitor, resolution change, arrangement change — even for a
    // screen that didn't itself change. Without this observer, that weak reference silently
    // goes nil, every `guard let screen = entry.screen else { ... }` check starts skipping that
    // panel, and it stops responding to hover/clicks — while no panel is ever created for a
    // newly connected display either, since nothing re-runs createPanels().
    private func observeScreenChanges() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleScreenParametersChanged() {
        createPanels()
    }

    // 无主菜单栏的 accessory app 默认不会响应 Cmd+C/V/X/A —— 需要一个（即使不可见的）
    // Edit 菜单来让系统把这些按键等价物路由给文本框的 first responder。
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        revealMainPanel()
        return true
    }

    @objc private func handleRevealNotification() {
        revealMainPanel()
    }

    private func revealMainPanel() {
        guard let entry = panels.first, let screen = entry.screen else { return }
        manualRevealUntil = Date().addingTimeInterval(3)
        collapseWork[entry.id]?.cancel()
        collapseWork[entry.id] = nil
        NSApp.activate(ignoringOtherApps: true)
        entry.panel.orderFrontRegardless()
        model.setExpanded(true, for: entry.id)
        resizePanel(entry.panel, id: entry.id, to: expandedFrame(on: screen, panelID: entry.id), on: screen, expanded: true, duration: 0.18)
    }

    private func createPanels() {
        panels.forEach { $0.panel.close() }
        panels.removeAll()
        model.panelMetrics.removeAll()

        for screen in activeScreens() {
            createPanel(on: screen)
        }

        model.resizeHandler = { [weak self] panelID, expanded in
            guard let self,
                  let entry = self.panels.first(where: { $0.id == panelID }),
                  let screen = entry.screen
            else { return }
            let frame = expanded ? self.expandedFrame(on: screen, panelID: panelID) : self.compactFrame(on: screen)
            let strength = self.settings.animationStrength
            var duration: TimeInterval
            switch strength {
            case .off:
                duration = 0
            case .gentle:
                duration = expanded ? 0.15 : 0.13
            case .standard:
                duration = expanded ? 0.19 : 0.16
            }
            self.resizePanel(entry.panel, id: panelID, to: frame, on: screen, expanded: expanded, duration: duration)
        }

        // Re-sizes an already-expanded panel in place when its active tab changes (e.g.
        // switching to the much-shorter music tab), rather than only on expand/collapse.
        model.tabChangeHandler = { [weak self] panelID, tab in
            guard let self,
                  let entry = self.panels.first(where: { $0.id == panelID }),
                  let screen = entry.screen,
                  self.model.isExpanded(panelID)
            else { return }
            self.model.panelMetrics[panelID] = self.panelMetrics(for: screen, activeTab: tab)
            let duration: TimeInterval = self.settings.animationStrength == .off ? 0 : 0.18
            self.resizePanel(entry.panel, id: panelID, to: self.expandedFrame(on: screen, panelID: panelID), on: screen, expanded: true, duration: duration)
        }

        model.makePanelKeyHandler = { [weak self] panelID in
            guard let self,
                  let entry = self.panels.first(where: { $0.id == panelID }) else { return }
            NSApp.activate(ignoringOtherApps: true)
            entry.panel.makeKeyAndOrderFront(nil)
        }

        startHoverMonitoring()
    }

    private func activeScreens() -> [NSScreen] {
        switch settings.displayMode {
        case .all:
            return NSScreen.screens
        case .main:
            return [NSScreen.main ?? NSScreen.screens.first].compactMap { $0 }
        }
    }

    private func observeSettings() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
    }

    @objc private func settingsDidChange() {
        model.stagedFiles = Array(model.stagedFiles.suffix(settings.maxItems))
        model.expandedPanelID = nil
        model.pinnedPanelID = nil
        createPanels()
    }

    fileprivate func showSettings() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 470),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "ynotch 设置"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: SettingsView(settings: settings, model: model))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
    }

    func applicationWillTerminate(_ notification: Notification) {
        if settings.clearOnQuit {
            model.clearAll()
        }
    }

    private func createPanel(on screen: NSScreen) {
        let panelID = UUID()
        model.panelMetrics[panelID] = panelMetrics(for: screen)
        let panel = NSPanel(
            contentRect: compactFrame(on: screen),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = false
        panel.isMovable = false
        panel.acceptsMouseMovedEvents = true
        let hostingView = TrackingHostingView(
            rootView: NookRootView(model: model, panelID: panelID),
            hoverHandler: { _ in },
            dropHandler: { [weak model] urls in model?.addFiles(urls: urls, from: panelID) }
        )
        panel.contentView = hostingView
        panel.orderFrontRegardless()
        panels.append(ScreenPanel(id: panelID, screen: screen, panel: panel))
    }

    private func startHoverMonitoring() {
        hoverSafetyTimer?.invalidate()
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }

        // Mouse movement is already delivered by WindowServer. React to those events instead
        // of polling the cursor 60 times a second while it is completely stationary.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.updateHoverState() }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] event in
            self?.updateHoverState()
            return event
        }

        // A low-frequency safety pass handles edge cases such as a drag/menu ending without a
        // final mouse-move event. Timer tolerance lets macOS coalesce this wake-up.
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateHoverState()
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        hoverSafetyTimer = timer
        updateHoverState()
    }

    private func updateHoverState() {
        let mouse = NSEvent.mouseLocation
        for entry in panels {
                guard let screen = entry.screen else { continue }

                let compactZone = self.compactHoverZone(on: screen)
                let expandedZone = self.model.isExpanded(entry.id)
                    ? entry.panel.frame.insetBy(dx: -10, dy: -10)
                    : self.expandedHoverZone(on: screen)

                let currentlyExpanded = self.model.isExpanded(entry.id)
                let inZone = currentlyExpanded
                    ? (expandedZone.contains(mouse) || compactZone.contains(mouse))
                    : compactZone.contains(mouse)
                // 热键/dock 触发的"手动展开"（revealMainPanel）之后，鼠标往往还停在别的 App 上，
                // 不给几秒缓冲期的话，展开的下一帧就会因为"鼠标不在区域内"被判定收起——
                // 这段时间内先别收，等用户把鼠标移过来。
                let inManualRevealGrace = Date() < manualRevealUntil
                let shouldExpand = model.isPinned(entry.id) || inZone || inManualRevealGrace

                if shouldExpand && !currentlyExpanded {
                    collapseWork[entry.id]?.cancel()
                    collapseWork[entry.id] = nil
                    model.setExpanded(true, for: entry.id)
                } else if !shouldExpand && currentlyExpanded {
                    // 拖拽进行中，完全不收起
                    if DragState.shared.isDragging { return }
                    // 右键菜单打开期间，完全不收起（鼠标移到菜单项上必然离开悬停区域）
                    if MenuTrackingState.shared.isMenuOpen { return }
                    // 批量删除多选模式下，完全不收起
                    if model.isSelectingFiles { return }
                    guard NSEvent.pressedMouseButtons == 0 else { return }
                    // 面板上弹出的 sheet（如"新建分组"）常常渲染在悬停区域之外，
                    // 鼠标移进去编辑时不应该被判定为"移出面板"而收起。
                    if entry.panel.isKeyWindow { return }
                    if entry.panel.attachedSheet != nil { return }
                    if entry.panel.childWindows?.contains(where: { $0.isKeyWindow }) == true { return }
                    collapseWork[entry.id]?.cancel()
                    collapseWork[entry.id] = nil
                    model.setExpanded(false, for: entry.id)
                }
            }
    }
}

final class TrackingHostingView<Content: View>: NSHostingView<Content> {
    private let hoverHandler: (Bool) -> Void
    private let dropHandler: ([URL]) -> Void

    override var isOpaque: Bool { false }

    required init(rootView: Content) {
        self.hoverHandler = { _ in }
        self.dropHandler = { _ in }
        super.init(rootView: rootView)
        configureTransparentLayer()
        sizingOptions = []
        registerForDraggedTypes([.fileURL])
    }

    init(
        rootView: Content,
        hoverHandler: @escaping (Bool) -> Void,
        dropHandler: @escaping ([URL]) -> Void = { _ in }
    ) {
        self.hoverHandler = hoverHandler
        self.dropHandler = dropHandler
        super.init(rootView: rootView)
        configureTransparentLayer()
        sizingOptions = []
        registerForDraggedTypes([.fileURL])
    }

    @MainActor @preconcurrency required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = CGColor.clear
        layer?.masksToBounds = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    private func configureTransparentLayer() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        layer?.cornerRadius = 0
        layer?.masksToBounds = false
        updateLayerMask()
    }

    override func layout() {
        super.layout()
        updateLayerMask()
    }

    private func updateLayerMask() {
        guard let layer else { return }
        guard bounds.height <= NookLayout.compactHeight + 4 else {
            layer.mask = nil
            return
        }

        let s = NookLayout.compactShoulderSize
        let mask = CAShapeLayer()
        mask.frame = bounds

        // Notch body rect (centered, offset by shoulder size on each side)
        let notchRect = CGRect(x: s, y: bounds.minY,
                               width: bounds.width - 2 * s, height: bounds.height)
        let combined = CGMutablePath()
        combined.addPath(CompactNotchPath.cgPath(in: notchRect))

        // Left concave shoulder
        combined.move(to: CGPoint(x: bounds.minX, y: bounds.minY))
        combined.addLine(to: CGPoint(x: bounds.minX + s, y: bounds.minY))
        combined.addQuadCurve(
            to: CGPoint(x: bounds.minX, y: bounds.minY + s),
            control: CGPoint(x: bounds.minX + s, y: bounds.minY + s)
        )
        combined.closeSubpath()

        // Right concave shoulder
        combined.move(to: CGPoint(x: bounds.maxX, y: bounds.minY))
        combined.addLine(to: CGPoint(x: bounds.maxX - s, y: bounds.minY))
        combined.addQuadCurve(
            to: CGPoint(x: bounds.maxX, y: bounds.minY + s),
            control: CGPoint(x: bounds.maxX - s, y: bounds.minY + s)
        )
        combined.closeSubpath()

        mask.path = combined
        layer.mask = mask
    }

    override func mouseEntered(with event: NSEvent) {
        hoverHandler(true)
    }

    override func mouseExited(with event: NSEvent) {
        hoverHandler(false)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(from: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(from: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let droppedURLs = urls(from: sender.draggingPasteboard)
        guard !droppedURLs.isEmpty else { return false }
        dropHandler(droppedURLs)
        return true
    }

    private func urls(from pasteboard: NSPasteboard) -> [URL] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            return urls
        }

        return pasteboard.pasteboardItems?.compactMap { item in
            guard let string = item.string(forType: .fileURL) else { return nil }
            return URL(string: string)
        } ?? []
    }
}

// MARK: - Shared animation vocabulary
enum Anim {
    static let micro = Animation.easeOut(duration: 0.16)

    static func panel(expanded: Bool, strength: AnimationStrength) -> Animation? {
        switch strength {
        case .off:
            return nil
        case .gentle:
            return expanded ? .easeOut(duration: 0.15) : .easeInOut(duration: 0.13)
        case .standard:
            return expanded ? .easeOut(duration: 0.19) : .easeInOut(duration: 0.16)
        }
    }

    static func contentReveal(expanded: Bool, strength: AnimationStrength) -> Animation? {
        switch strength {
        case .off:
            return nil
        case .gentle:
            return expanded ? .easeOut(duration: 0.10).delay(0.02) : .easeInOut(duration: 0.11)
        case .standard:
            return expanded ? .easeOut(duration: 0.12).delay(0.025) : .easeInOut(duration: 0.13)
        }
    }

    static func compact(expanded: Bool, strength: AnimationStrength) -> Animation? {
        switch strength {
        case .off:
            return nil
        case .gentle:
            return expanded ? .easeOut(duration: 0.04) : .easeInOut(duration: 0.11)
        case .standard:
            return expanded ? .easeOut(duration: 0.05) : .easeInOut(duration: 0.13)
        }
    }
}

struct NookRootView: View {
    @ObservedObject var model: NookModel
    let panelID: UUID

    private var isExpanded: Bool {
        model.isExpanded(panelID)
    }

    private var animationStrength: AnimationStrength {
        model.settings.animationStrength
    }

    private var metrics: NookPanelMetrics {
        model.metrics(for: panelID)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ExpandedNook(model: model, panelID: panelID, isActive: isExpanded)
                .opacity(isExpanded ? 1 : 0)
                .allowsHitTesting(isExpanded)
                .animation(Anim.contentReveal(expanded: isExpanded, strength: animationStrength), value: isExpanded)
                .onChange(of: isExpanded) { expanded in
                    if expanded {
                        model.recentFiles.refreshRecent()
                    } else {
                        // Whatever caused the collapse — hovering away, an explicit close, or a
                        // successful drag-out — reopening later should start from the plain view,
                        // not resume whatever selection state was left over from before.
                        model.isSelectingFiles = false
                    }
                }

            CompactNook(model: model, panelID: panelID)
                .opacity(isExpanded ? 0 : 1)
                .allowsHitTesting(!isExpanded)
                .animation(Anim.compact(expanded: isExpanded, strength: animationStrength), value: isExpanded)
        }
        .frame(
            width: isExpanded ? metrics.expandedWidth : metrics.compactTotalWidth,
            height: isExpanded ? metrics.expandedHeight : metrics.compactHeight,
            alignment: .top
        )
        .onTapGesture {
            // 拖拽结束时不触发 tap 收起
            guard !DragState.shared.isDragging else { return }
            // 点击文件卡片（原生拖拽视图）时不应该冒泡到这里把面板收起。消费掉这个标记而不是
            // 只读它——如果靠一个固定延时来复位标记，这里的手势识别和那个延时谁先谁后没有
            // 保证，很容易复位得太早导致这次判断又扑了个空。
            if PillInteractionState.shared.suppressNextRootTap {
                PillInteractionState.shared.suppressNextRootTap = false
                return
            }
            model.setExpanded(!isExpanded, for: panelID)
        }
        .contextMenu {
            PanelContextMenu(model: model, panelID: panelID)
        }
    }
}

private enum CompactNotchPath {
    // Bezier approximation constant for a quarter-circle arc
    private static let k: CGFloat = 0.552

    private static func makePoints(in rect: CGRect) -> (r: CGFloat, bow: CGFloat, left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) {
        let r   = min(NookLayout.compactCornerRadius, rect.height * 0.98)
        let bow = NookLayout.compactSideBow
        return (r, bow, rect.minX, rect.maxX, rect.minY, rect.maxY)
    }

    static func path(in rect: CGRect) -> Path {
        let (r, bow, left, right, top, bottom) = makePoints(in: rect)
        let k = Self.k

        var p = Path()
        p.move(to: CGPoint(x: left, y: top))
        p.addLine(to: CGPoint(x: right, y: top))
        // Right corner — smooth quarter-arc with subtle outward bow on the side
        p.addCurve(
            to: CGPoint(x: right - r, y: bottom),
            control1: CGPoint(x: right + bow, y: bottom - r * (1 - k)),
            control2: CGPoint(x: right - r * (1 - k), y: bottom)
        )
        p.addLine(to: CGPoint(x: left + r, y: bottom))
        // Left corner — mirror
        p.addCurve(
            to: CGPoint(x: left, y: top),
            control1: CGPoint(x: left + r * (1 - k), y: bottom),
            control2: CGPoint(x: left - bow, y: bottom - r * (1 - k))
        )
        p.closeSubpath()
        return p
    }

    static func cgPath(in rect: CGRect) -> CGPath {
        let (r, bow, left, right, top, bottom) = makePoints(in: rect)
        let k = Self.k

        let m = CGMutablePath()
        m.move(to: CGPoint(x: left, y: top))
        m.addLine(to: CGPoint(x: right, y: top))
        m.addCurve(
            to: CGPoint(x: right - r, y: bottom),
            control1: CGPoint(x: right + bow, y: bottom - r * (1 - k)),
            control2: CGPoint(x: right - r * (1 - k), y: bottom)
        )
        m.addLine(to: CGPoint(x: left + r, y: bottom))
        m.addCurve(
            to: CGPoint(x: left, y: top),
            control1: CGPoint(x: left + r * (1 - k), y: bottom),
            control2: CGPoint(x: left - bow, y: bottom - r * (1 - k))
        )
        m.closeSubpath()
        return m
    }
}

struct CompactNotchShape: Shape {
    func path(in rect: CGRect) -> Path {
        CompactNotchPath.path(in: rect)
    }
}

// Concave shoulder arc — mirrors the screen carving around the notch corners
private enum ShoulderSide { case left, right }
private struct ShoulderArc: Shape {
    let side: ShoulderSide
    func path(in rect: CGRect) -> Path {
        var p = Path()
        switch side {
        case .left:
            // top-left → top-right (along screen edge) → concave arc → bottom-left
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addQuadCurve(
                to: CGPoint(x: rect.minX, y: rect.maxY),
                control: CGPoint(x: rect.maxX, y: rect.maxY)
            )
        case .right:
            // top-right → top-left (along screen edge) → concave arc → bottom-right
            p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.maxY),
                control: CGPoint(x: rect.minX, y: rect.maxY)
            )
        }
        p.closeSubpath()
        return p
    }
}

struct DrawerPanelShape: Shape {
    // Floating card on all four sides — previously the top corners were squared off (0 radius)
    // to sit flush against the menu bar like a drawer; now it's fully rounded to read as a
    // card floating just below the menu bar instead.
    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: 64, style: .continuous).path(in: rect)
    }
}

struct NotchedCompactIslandShape: Shape {
    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(
            cornerRadii: .init(topLeading: 0, bottomLeading: 20, bottomTrailing: 20, topTrailing: 0),
            style: .continuous
        ).path(in: rect)
    }
}

struct CompactNook: View {
    @ObservedObject var model: NookModel
    let panelID: UUID
    @ObservedObject private var player: MusicPlayerModel
    @State private var accent: Color = defaultAccent

    init(model: NookModel, panelID: UUID) {
        self.model = model
        self.panelID = panelID
        self._player = ObservedObject(wrappedValue: model.musicPlayer)
    }

    private var metrics: NookPanelMetrics {
        model.metrics(for: panelID)
    }

    var body: some View {
        Group {
            if metrics.hasPhysicalNotch {
                notchedIsland
            } else {
                legacyCompactNotch
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: metrics.compactHeight)
        .onAppear { accent = player.artwork?.dominantColor() ?? defaultAccent }
        .onChange(of: player.artwork) { img in
            withAnimation(.easeInOut(duration: 0.45)) {
                accent = img?.dominantColor() ?? defaultAccent
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
            model.addFiles(from: providers, panelID: panelID)
        }
        .contextMenu {
            PanelContextMenu(model: model, panelID: panelID)
        }
    }

    private var legacyCompactNotch: some View {
        let s = NookLayout.compactShoulderSize
        return ZStack(alignment: .top) {
            Rectangle()
                .fill(Color.black)
                .frame(height: 5)
                .frame(maxWidth: .infinity)

            ShoulderArc(side: .left)
                .fill(Color.black)
                .frame(width: s, height: s)
                .frame(maxWidth: .infinity, alignment: .leading)

            ShoulderArc(side: .right)
                .fill(Color.black)
                .frame(width: s, height: s)
                .frame(maxWidth: .infinity, alignment: .trailing)

            CompactNotchShape()
                .fill(Color.black)
                .overlay(alignment: .bottom) {
                    CompactNotchShape()
                        .stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.055), .white.opacity(0.014), .clear],
                                startPoint: .bottomLeading,
                                endPoint: .topTrailing
                            ),
                            lineWidth: 0.45
                        )
                }
                .overlay(alignment: .bottom) {
                    ZStack {
                        Capsule()
                            .fill(.white.opacity(0.035))
                            .frame(width: 54, height: 0.6)
                            .offset(y: -0.35)

                        CompactEdgeProgress(
                            progress: player.trackDuration > 0 ? player.playbackPosition / player.trackDuration : 0,
                            isPlaying: player.isPlaying,
                            accent: accent
                        )
                        .frame(height: NookLayout.compactHeight)
                    }
                }
                .overlay(alignment: .center) {
                    MusicWaveIndicator(isPlaying: player.isPlaying)
                        .opacity(player.isPlaying ? 1 : 0)
                        .animation(Anim.micro, value: player.isPlaying)
                }
                .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 5)
                .frame(width: NookLayout.compactWidth)
        }
    }

    private var notchedIsland: some View {
        ZStack {
            NotchedCompactIslandShape()
                .fill(Color.black)
                .overlay(alignment: .bottom) {
                    NotchedCompactIslandShape()
                        .stroke(.white.opacity(0.10), lineWidth: 0.55)
                        .mask(
                            LinearGradient(
                                colors: [.clear, .white.opacity(0.85), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                }
                .shadow(color: .black.opacity(0.22), radius: 3, x: 0, y: 2)

            HStack(spacing: 0) {
                notchedLeadingAccessory
                    .frame(width: 96, alignment: .leading)
                    .padding(.leading, 12)

                Spacer(minLength: 0)

                NotchedMusicWaveAccessory(isPlaying: player.isPlaying, accent: accent)
                    .frame(width: 70, height: 24, alignment: .trailing)
                    .padding(.trailing, 14)
            }
            .padding(.top, 1)
        }
        .frame(width: metrics.compactTotalWidth, height: metrics.compactHeight)
    }

    @ViewBuilder
    private var notchedLeadingAccessory: some View {
        if let artwork = player.artwork {
            Image(nsImage: artwork)
                .resizable()
                .scaledToFill()
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(.white.opacity(0.18), lineWidth: 0.7)
                }
        } else {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.72))
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

struct CompactBottomEdgeShape: Shape {
    func path(in rect: CGRect) -> Path {
        let r = min(NookLayout.compactCornerRadius, rect.height * 0.98)
        let y = rect.maxY - 0.75

        var p = Path()
        p.move(to: CGPoint(x: rect.minX + r * 0.72, y: y - 1.8))
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + r + 4, y: y),
            control: CGPoint(x: rect.minX + r * 0.78, y: y)
        )
        p.addLine(to: CGPoint(x: rect.maxX - r - 4, y: y))
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - r * 0.72, y: y - 1.8),
            control: CGPoint(x: rect.maxX - r * 0.78, y: y)
        )
        return p
    }
}

struct CompactEdgeProgress: View {
    let progress: Double
    let isPlaying: Bool
    let accent: Color

    var body: some View {
        let clamped = max(0, min(progress, 1))

        ZStack {
            CompactBottomEdgeShape()
                .stroke(
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.045), .white.opacity(0.025), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    style: StrokeStyle(lineWidth: 0.75, lineCap: .round, lineJoin: .round)
                )

            if isPlaying && clamped > 0 {
                CompactBottomEdgeShape()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        LinearGradient(
                            colors: [.clear, accent.opacity(0.42), .white.opacity(0.22), accent.opacity(0.36)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round)
                    )
                    .blur(radius: 0.28)
                    .shadow(color: accent.opacity(0.48), radius: 2.6, x: 0, y: 0)

                CompactBottomEdgeShape()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        LinearGradient(
                            colors: [
                                accent.opacity(0.62),
                                .white.opacity(0.88),
                                Color(red: 0.82, green: 0.94, blue: 1.0).opacity(0.64),
                                accent.opacity(0.50)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 0.68, lineCap: .round, lineJoin: .round)
                    )
            }
        }
    }
}

struct CompactNowPlayingGlow: View {
    let accent: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1/30)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let x = 0.5 + sin(t * 0.9) * 0.22
            LinearGradient(
                colors: [
                    .clear,
                    accent.opacity(0.05),
                    accent.opacity(0.11),
                    .white.opacity(0.028),
                    .clear
                ],
                startPoint: UnitPoint(x: x - 0.42, y: 1),
                endPoint: UnitPoint(x: x + 0.42, y: 0)
            )
            .opacity(0.9)
        }
    }
}

struct CompactProgressLine: View {
    let progress: Double
    let isPlaying: Bool
    let accent: Color

    var body: some View {
        GeometryReader { geo in
            let clamped = max(0, min(progress, 1))
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(.white.opacity(isPlaying ? 0.055 : 0.035))
                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [accent.opacity(0.86), .white.opacity(0.78), accent.opacity(0.72)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(geo.size.width * clamped, isPlaying ? 10 : 0))
                    .shadow(color: accent.opacity(isPlaying ? 0.75 : 0.2), radius: 3)
            }
        }
        .frame(height: 1.2)
    }
}

// SwiftUI TimelineView/repeatForever rebuilds the complete bar hierarchy every frame on
// macOS. A layer-backed view keeps the same waveform motion in Core Animation, so the app's
// main thread can sleep while WindowServer composites it.
private struct CoreAnimationWave: NSViewRepresentable {
    struct Bar: Equatable {
        let base: CGFloat
        let peak: CGFloat
        let duration: Double
        let delay: Double
    }

    let bars: [Bar]
    let colors: [[NSColor]]
    let barWidth: CGFloat
    let spacing: CGFloat
    let bottomAligned: Bool
    let isPlaying: Bool

    func makeNSView(context: Context) -> WaveView {
        WaveView()
    }

    func updateNSView(_ view: WaveView, context: Context) {
        view.configure(
            bars: bars,
            colors: colors,
            barWidth: barWidth,
            spacing: spacing,
            bottomAligned: bottomAligned,
            isPlaying: isPlaying
        )
    }

    final class WaveView: NSView {
        private var barLayers: [CAGradientLayer] = []
        private var bars: [Bar] = []
        private var colors: [[NSColor]] = []
        private var barWidth: CGFloat = 0
        private var spacing: CGFloat = 0
        private var bottomAligned = false
        private var isPlaying = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = CALayer()
            layer?.masksToBounds = false
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            layoutBars(restartAnimations: false)
        }

        func configure(
            bars: [Bar], colors: [[NSColor]], barWidth: CGFloat, spacing: CGFloat,
            bottomAligned: Bool, isPlaying: Bool
        ) {
            let geometryChanged = self.bars != bars || self.barWidth != barWidth
                || self.spacing != spacing || self.bottomAligned != bottomAligned
            let playStateChanged = self.isPlaying != isPlaying
            self.bars = bars
            self.colors = colors
            self.barWidth = barWidth
            self.spacing = spacing
            self.bottomAligned = bottomAligned
            self.isPlaying = isPlaying

            if barLayers.count != bars.count {
                barLayers.forEach { $0.removeFromSuperlayer() }
                barLayers = bars.map { _ in
                    let gradient = CAGradientLayer()
                    gradient.startPoint = CGPoint(x: 0.5, y: 1)
                    gradient.endPoint = CGPoint(x: 0.5, y: 0)
                    layer?.addSublayer(gradient)
                    return gradient
                }
            }
            layoutBars(restartAnimations: geometryChanged || playStateChanged)
        }

        private func layoutBars(restartAnimations: Bool) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            let totalWidth = CGFloat(bars.count) * barWidth + CGFloat(max(0, bars.count - 1)) * spacing
            var x = (bounds.width - totalWidth) / 2

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (index, spec) in bars.enumerated() {
                let bar = barLayers[index]
                let palette = colors.indices.contains(index) ? colors[index] : [.white]
                bar.colors = palette.map(\.cgColor)
                bar.cornerRadius = barWidth / 2
                bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: spec.peak)
                bar.anchorPoint = CGPoint(x: 0.5, y: bottomAligned ? 1 : 0.5)
                bar.position = CGPoint(
                    x: x + barWidth / 2,
                    y: bottomAligned ? bounds.maxY : bounds.midY
                )
                bar.shadowColor = palette.first?.cgColor
                bar.shadowOpacity = isPlaying ? 0.28 : 0.08
                bar.shadowRadius = isPlaying ? 2 : 0.5
                x += barWidth + spacing

                guard restartAnimations else { continue }
                bar.removeAnimation(forKey: "wave")
                if isPlaying {
                    let animation = CABasicAnimation(keyPath: "transform.scale.y")
                    animation.fromValue = max(0.05, spec.base / spec.peak)
                    animation.toValue = 1
                    animation.duration = spec.duration
                    animation.beginTime = CACurrentMediaTime() + spec.delay
                    animation.autoreverses = true
                    animation.repeatCount = .infinity
                    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    animation.fillMode = .both
                    animation.isRemovedOnCompletion = false
                    bar.transform = CATransform3DIdentity
                    bar.add(animation, forKey: "wave")
                } else {
                    bar.transform = CATransform3DMakeScale(1, max(0.05, spec.base / spec.peak), 1)
                }
            }
            CATransaction.commit()
        }
    }
}

struct MusicWaveIndicator: View {
    var isPlaying: Bool
    // 5 bars, each with its own frequency and phase offset
    private let bars: [(freq: Double, phase: Double)] = [
        (3.1, 0.0), (4.3, 1.1), (2.7, 2.3), (3.8, 0.7), (4.9, 1.8)
    ]
    var body: some View {
        CoreAnimationWave(
            bars: bars.map { .init(base: 2.5, peak: 7.5, duration: .pi / $0.freq, delay: $0.phase / $0.freq) },
            colors: bars.indices.map { $0.isMultiple(of: 2)
                ? [NSColor(red: 0.72, green: 0.45, blue: 1, alpha: 0.9)]
                : [NSColor.white.withAlphaComponent(0.85)]
            },
            barWidth: 1.8,
            spacing: 1.5,
            bottomAligned: true,
            isPlaying: isPlaying
        )
        .frame(height: 8)  // hard cap — notch is 12px, safe margin
    }
}

struct NotchedMusicWaveAccessory: View {
    let isPlaying: Bool
    let accent: Color

    private let bars: [(freq: Double, phase: Double, base: CGFloat, amp: CGFloat)] = [
        (2.7, 0.2, 5.0, 8.0),
        (3.9, 1.4, 7.0, 11.0),
        (3.2, 2.6, 4.0, 9.0),
        (4.7, 0.8, 8.0, 12.0),
        (2.4, 2.1, 6.0, 13.0),
        (4.2, 3.0, 5.0, 10.0),
        (3.5, 1.0, 7.0, 11.0),
        (5.1, 2.0, 4.0, 8.0),
        (2.9, 3.4, 6.0, 9.0)
    ]

    var body: some View {
        CoreAnimationWave(
            bars: bars.map {
                .init(base: max(3, $0.base * 0.55), peak: $0.base + $0.amp,
                      duration: .pi / $0.freq, delay: $0.phase / $0.freq)
            },
            colors: bars.indices.map { index in
                [
                    NSColor(accent).withAlphaComponent(index.isMultiple(of: 2) ? 0.95 : 0.62),
                    NSColor.white.withAlphaComponent(index.isMultiple(of: 3) ? 0.90 : 0.58)
                ]
            },
            barWidth: 3,
            spacing: 2.4,
            bottomAligned: false,
            isPlaying: isPlaying
        )
        .frame(height: 22)
        .padding(.horizontal, 7)
        .background(
            Capsule(style: .continuous)
                .fill(.white.opacity(isPlaying ? 0.075 : 0.045))
        )
        .overlay {
            Capsule(style: .continuous)
                .stroke(.white.opacity(isPlaying ? 0.16 : 0.08), lineWidth: 0.7)
        }
        .opacity(isPlaying ? 1 : 0.72)
    }
}

struct CompactGlassCapsule: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        if settings.flowBorderEnabled {
            TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { timeline in
                capsule(angle: animatedAngle(for: timeline.date))
            }
        } else {
            capsule(angle: .degrees(0))
        }
    }

    private func animatedAngle(for date: Date) -> Angle {
        let seconds = date.timeIntervalSinceReferenceDate
        return .degrees(seconds.truncatingRemainder(dividingBy: 3.2) / 3.2 * 360)
    }

    private func capsule(angle: Angle) -> some View {
        Capsule(style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay {
                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                .black.opacity(0.78),
                                .black.opacity(0.58),
                                .white.opacity(0.10)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
            .overlay {
                Capsule(style: .continuous)
                    .stroke(.black.opacity(0.36), lineWidth: 1)
            }
            .overlay {
                Capsule(style: .continuous)
                    .stroke(
                        AngularGradient(
                            colors: compactBorderColors,
                            center: .center,
                            angle: angle
                        ),
                        lineWidth: 1.5
                    )
            }
            .overlay(alignment: .top) {
                Capsule(style: .continuous)
                    .stroke(.white.opacity(0.24), lineWidth: 0.8)
                    .padding(1)
            }
    }

    private var compactBorderColors: [Color] {
        if settings.flowBorderEnabled {
            return [
                .clear,
                .cyan.opacity(0.14),
                .blue.opacity(0.54),
                .white.opacity(0.84),
                .purple.opacity(0.72),
                .cyan.opacity(0.18),
                .clear
            ]
        }

        return [.white.opacity(0.20), .cyan.opacity(0.22), .purple.opacity(0.20), .white.opacity(0.20)]
    }
}

struct ExpandedNook: View {
    @ObservedObject var model: NookModel
    let panelID: UUID
    let isActive: Bool
    @State private var activeTab: NookTab = .files

    private let tabW: CGFloat = 78
    private let tabH: CGFloat = 28
    private let tabGap: CGFloat = 8

    private var metrics: NookPanelMetrics {
        model.metrics(for: panelID)
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .leading) {
                // Sliding capsule — same size always, just moves
                Capsule()
                    .fill(.white.opacity(0.16))
                    .overlay(Capsule().stroke(.white.opacity(0.28), lineWidth: 0.8))
                    .frame(width: tabW, height: tabH)
                    .offset(x: {
                        switch activeTab {
                        case .files:  return 0
                        case .music:  return tabW + tabGap
                        case .pinned: return (tabW + tabGap) * 2
                        case .linkGroups: return (tabW + tabGap) * 3
                        case .links: return (tabW + tabGap) * 4
                        case .recent: return (tabW + tabGap) * 5
                        }
                    }())
                    .animation(Anim.micro, value: activeTab)

                HStack(spacing: tabGap) {
                    tabButton(icon: "tray.and.arrow.down", label: "文件", tab: .files)
                    tabButton(icon: "music.note", label: "音乐", tab: .music)
                    tabButton(icon: "star.fill", label: "收藏", tab: .pinned)
                    tabButton(icon: "square.stack.3d.up.fill", label: "分组", tab: .linkGroups)
                    tabButton(icon: "link", label: "链接", tab: .links)
                    tabButton(icon: "clock", label: "最近", tab: .recent)
                    Spacer()
                }
            }

            Group {
                if activeTab == .files {
                    DropShelf(model: model, panelID: panelID)
                } else if activeTab == .music {
                    MusicPlayerView(player: model.musicPlayer)
                } else if activeTab == .pinned {
                    PinnedView(favModel: model.finderFavorites)
                } else if activeTab == .recent {
                    RecentView(model: model.recentFiles)
                } else if activeTab == .links {
                    QuickLinksView(model: model.quickLinks)
                } else {
                    LinkGroupsView(model: model.quickLinks)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Divider().background(.white.opacity(0.08))
            SystemStatsBar(isVisible: isActive)
                .frame(height: 26)
        }
        .padding(.horizontal, 20)
        .padding(.top, metrics.topContentInset)
        .padding(.bottom, 10)
        .frame(width: NookLayout.expandedContentWidth, height: metrics.rawContentHeight)
        .clipped()
        .background {
            LiquidPanelShape(isActive: isActive)
                .environmentObject(model.settings)
        }
        .scaleEffect(metrics.scale, anchor: .top)
        .frame(width: metrics.expandedContentWidth, height: metrics.expandedContentHeight)
        .onAppear {
            model.recentFiles.refreshRecent()
            model.setActiveTab(activeTab, for: panelID)
        }
        .onChange(of: activeTab) { tab in
            if tab == .recent { model.recentFiles.refreshRecent() }
            model.setActiveTab(tab, for: panelID)
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
            model.addFiles(from: providers, panelID: panelID)
        }
        .contextMenu {
            PanelContextMenu(model: model, panelID: panelID)
        }
    }

    @ViewBuilder
    private func tabButton(icon: String, label: String, tab: NookTab) -> some View {
        Button { withAnimation(Anim.micro) { activeTab = tab } } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 13, height: 13)
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(activeTab == tab ? .white : .white.opacity(0.38))
            .frame(width: tabW, height: tabH)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(Anim.micro, value: activeTab)
    }
}

// MARK: - Dominant color extraction from album art
extension NSImage {
    func dominantColor() -> Color {
        let size = CGSize(width: 20, height: 20)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return .white }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, n: CGFloat = 0
        for x in 0..<Int(size.width) {
            for y in 0..<Int(size.height) {
                if let c = rep.colorAt(x: x, y: y) {
                    r += c.redComponent; g += c.greenComponent; b += c.blueComponent; n += 1
                }
            }
        }
        guard n > 0 else { return .white }
        let avg = NSColor(red: r/n, green: g/n, blue: b/n, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
        avg.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
        return Color(NSColor(hue: h, saturation: min(s * 1.6 + 0.25, 1), brightness: max(br, 0.72), alpha: 1))
    }
}

private let defaultAccent = Color(NSColor(hue: 0.62, saturation: 0.55, brightness: 0.88, alpha: 1))

struct MusicPlayerView: View {
    @ObservedObject var player: MusicPlayerModel
    @State private var accent: Color = defaultAccent
    @State private var artPulse = false

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                mainCard
                    .frame(height: min(155, geo.size.height))
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                Spacer(minLength: 24)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: player.artwork) { img in
            withAnimation(.easeInOut(duration: 0.6)) {
                accent = img?.dominantColor() ?? defaultAccent
            }
        }
    }

    private var mainCard: some View {
        HStack(alignment: .center, spacing: 12) {
            albumArtView(size: 80, glowSize: 110)
                .onTapGesture {
                    let bid = player.controlBundleID
                    if !bid.isEmpty { MediaRemote.activateApp(bundleID: bid) }
                }
                .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }

            VStack(alignment: .leading, spacing: 6) {
                Spacer().frame(height: 10)
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.title.isEmpty ? "未在播放" : player.title)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .contentTransition(.identity)
                            .transaction { $0.animation = nil }
                        Text(player.artist.isEmpty
                             ? (player.title.isEmpty ? "打开音乐 App 开始播放" : "—")
                             : player.artist)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(player.title.isEmpty ? 0.28 : 0.58))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .contentTransition(.identity)
                            .transaction { $0.animation = nil }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transaction { $0.animation = nil }
                    Button { player.toggleLock(for: "com.apple.Music") } label: {
                        Image(systemName: player.lockedBundleID == "com.apple.Music" ? "lock.fill" : "lock.open")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(player.lockedBundleID == "com.apple.Music" ? accent : .white.opacity(0.42))
                            .frame(width: 22, height: 22)
                            .background(.white.opacity(player.lockedBundleID == "com.apple.Music" ? 0.1 : 0.055), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(player.lockedBundleID == "com.apple.Music" ? "已锁定只显示 Apple Music，不会被其它来源切换" : "锁定只显示 Apple Music，不被网易云等来源切换")
                    .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                    .transaction { $0.animation = nil }
                    Button { player.toggleLike() } label: {
                        Image(systemName: player.isLiked ? "heart.fill" : "heart")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(player.isLiked ? Color.red : .white.opacity(0.42))
                            .frame(width: 22, height: 22)
                            .background(.white.opacity(player.showLikeButton ? 0.055 : 0), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .opacity(player.showLikeButton ? 1 : 0)
                    .disabled(!player.showLikeButton)
                    .onHover { inside in if inside && player.showLikeButton { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                    .transaction { $0.animation = nil }
                }

                if player.trackDuration > 0 {
                    ProgressBar(
                        position: player.playbackPosition,
                        duration: player.trackDuration,
                        isPlaying: player.isPlaying,
                        accent: accent
                    ) { player.seek(to: $0) }
                } else {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(.white.opacity(0.08))
                        .frame(height: 4)
                }

                Spacer(minLength: 4)

                PlaybackControlTray(player: player, accent: accent)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // Flat fill instead of a top-leading-to-bottom-trailing gradient — the old gradient's
            // brighter corner landed right under the title, making it read as a separate lighter
            // box instead of one uniform card. Larger continuous ("squircle") radius plus a soft
            // diagonal glass-style highlight stroke instead of a flat one line, for a more
            // deliberate, premium-looking curve.
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .fill(.white.opacity(0.10))
                .overlay {
                    RoundedRectangle(cornerRadius: 32, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.28), .white.opacity(0.08), .white.opacity(0.16)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                }
                .shadow(color: .black.opacity(0.45), radius: 10, x: 0, y: 5)
        }
    }

    @ViewBuilder
    private func albumArtView(size: CGFloat, glowSize: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(
                    RadialGradient(
                        colors: [
                            accent.opacity(player.isPlaying ? 0.34 : 0.18),
                            accent.opacity(0.08),
                            .clear
                        ],
                        center: .center,
                        startRadius: 8,
                        endRadius: 72
                    )
                )
                .frame(width: glowSize, height: glowSize)
                .blur(radius: 9)
                .scaleEffect(player.isPlaying && artPulse ? 1.08 : 0.98)
                .opacity(player.title.isEmpty ? 0.25 : 1)

            Group {
                if let img = player.artwork {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    Rectangle().fill(accent)
                }
            }
            .frame(width: size + 4, height: size + 4)
            .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
            .blur(radius: 18)
            .opacity(player.isPlaying ? 0.54 : 0.34)
            .offset(y: 9)
            .scaleEffect(player.isPlaying && artPulse ? 1.18 : 1.08)

            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.black.opacity(0.24))
                .frame(width: size, height: 18)
                .blur(radius: 10)
                .offset(y: size * 0.55)

            Group {
                if let img = player.artwork {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    AlbumPlaceholder(isIdle: player.title.isEmpty)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.34), .white.opacity(0.06), accent.opacity(0.30)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.9
                    )
            }
            .overlay(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.22), .clear],
                            startPoint: .topLeading,
                            endPoint: .center
                        )
                    )
                    .blendMode(.screen)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) {
                if player.isPlaying {
                    MusicWaveIndicator(isPlaying: player.isPlaying)
                        .padding(7)
                        .background(.black.opacity(0.34), in: Capsule(style: .continuous))
                        .overlay(Capsule(style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.6))
                        .padding(6)
                        .transition(.opacity)
                }
            }
            .scaleEffect(player.isPlaying && artPulse ? 1.015 : 1)
            .shadow(color: accent.opacity(player.isPlaying ? 0.38 : 0.18), radius: player.isPlaying ? 16 : 10, x: 0, y: 8)
            .shadow(color: .black.opacity(0.34), radius: 12, x: 0, y: 7)
        }
        .frame(width: glowSize, height: glowSize * 0.96)
        .onAppear { updateArtPulse() }
        .onChange(of: player.isPlaying) { _ in updateArtPulse() }
    }

    private func updateArtPulse() {
        if player.isPlaying {
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                artPulse = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.25)) {
                artPulse = false
            }
        }
    }
}

struct AlbumPlaceholder: View {
    let isIdle: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: "#211632"),
                    Color(hex: "#33204D"),
                    Color(hex: "#132D4A")
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Circle()
                .stroke(.white.opacity(0.06), lineWidth: 10)
                .frame(width: 56, height: 56)
                .offset(x: 18, y: -18)
            Image(systemName: isIdle ? "headphones" : "music.note")
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
                .shadow(color: .black.opacity(0.30), radius: 6, y: 2)
        }
    }
}

struct PlaybackControlTray: View {
    @ObservedObject var player: MusicPlayerModel
    var accent: Color = defaultAccent
    @State private var volumeExpanded = false

    private var hasAppleMusic: Bool {
        player.sources.contains { $0.bundleID == "com.apple.Music" }
    }

    private var volumeIcon: String {
        let level = player.volume
        if level <= 0 { return "speaker.slash.fill" }
        if level < 0.4 { return "speaker.fill" }
        if level < 0.7 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(Anim.micro) { volumeExpanded.toggle() }
            } label: {
                Image(systemName: volumeIcon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(volumeExpanded ? .white : .white.opacity(0.55))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }

            // The mixer takes over the whole row (replacing the other controls) instead of
            // floating on top of them — an overlay here would only ever visually collide with
            // shuffle/back/play/forward/repeat, since none of them move out of the way for it.
            if volumeExpanded {
                Spacer(minLength: 14)
                mixerRow(label: "系统", level: player.volume) { player.setVolume($0) }
                if hasAppleMusic {
                    Spacer(minLength: 16)
                    mixerRow(label: "Apple Music", level: player.appleMusicVolume) { player.setAppleMusicVolume($0) }
                }
            } else {
                Spacer(minLength: 8)
                SmallBtn(systemName: "shuffle", tint: player.isShuffle ? accent : nil) { player.toggleShuffle() }
                Spacer(minLength: 8)
                SmallBtn(systemName: "backward.fill") { player.previousTrack() }
                Spacer(minLength: 8)
                PlayBtn(isPlaying: player.isPlaying, accent: accent) { player.togglePlayPause() }
                Spacer(minLength: 8)
                SmallBtn(systemName: "forward.fill") { player.nextTrack() }
                Spacer(minLength: 8)
                SmallBtn(systemName: player.repeatMode == 1 ? "repeat.1" : "repeat", tint: player.repeatMode > 0 ? accent : nil) { player.toggleRepeat() }
            }
        }
        .frame(height: 38)
        .padding(.horizontal, 2)
    }

    private func mixerRow(label: String, level: Double, onSet: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
                .fixedSize()
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.14)).frame(height: 6)
                    Capsule().fill(.white.opacity(0.7))
                        .frame(width: max(0, geo.size.width * level), height: 6)
                    Circle().fill(.white)
                        .frame(width: 14, height: 14)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: min(max(geo.size.width * level - 7, 0), geo.size.width - 14))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    onSet(max(0, min(1, v.location.x / geo.size.width)))
                })
            }
            .frame(minHeight: 20)
        }
    }
}

struct MusicBtn: View {
    let systemName: String
    var size: CGFloat = 14
    var large: Bool = false
    var tint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint ?? .white.opacity(0.85))
                .frame(width: large ? 40 : 30, height: large ? 40 : 30)
                .background(.white.opacity(large ? 0.18 : 0.10), in: Circle())
                .overlay { Circle().stroke(.white.opacity(large ? 0.25 : 0.15), lineWidth: 1) }
        }
        .buttonStyle(.plain)
    }
}

// Secondary control button — no background circle, just icon
struct SmallBtn: View {
    let systemName: String
    var tint: Color? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint ?? .white.opacity(0.75))
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}

// Primary play/pause button
struct PlayBtn: View {
    let isPlaying: Bool
    var accent: Color = defaultAccent
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 36, height: 36)
                .background(accent, in: Circle())
                .shadow(color: accent.opacity(0.55), radius: 10, x: 0, y: 3)
                .id(isPlaying ? "pause" : "play")
                // Force a hard, instant swap — no implicit crossfade/symbol-replace effect
                // that could make the tap look like it "flashes" before settling.
                .contentTransition(.identity)
                .transaction { $0.animation = nil }
                .frame(width: 50, height: 50)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}

struct ProgressBar: View {
    let position: Double
    let duration: Double
    let isPlaying: Bool
    var accent: Color = defaultAccent
    let onSeek: (Double) -> Void

    @State private var anchorPos: Double = 0
    @State private var anchorDate: Date = .now
    @State private var lastSeekTime: Date = .distantPast
    @State private var isDragging = false
    @State private var dragPos: Double = 0
    @State private var isHovering = false

    private func timeStr(_ s: Double) -> String {
        let t = Int(max(0, s))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    private func livePos(at date: Date) -> Double {
        if isDragging { return dragPos }
        guard isPlaying, duration > 0 else { return anchorPos }
        return min(anchorPos + date.timeIntervalSince(anchorDate), duration)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying && !isDragging)) { tl in
            let pos = livePos(at: tl.date)
            let progress = duration > 0 ? min(pos / duration, 1.0) : 0
            let thumbSize: CGFloat = (isDragging || isHovering) ? 11 : 8

            HStack(alignment: .center, spacing: 8) {
                Text(timeStr(pos))
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.42))
                    .frame(width: 30, alignment: .leading)

                GeometryReader { geo in
                    let thumbX = geo.size.width * progress
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.white.opacity(isHovering || isDragging ? 0.17 : 0.11))
                            .frame(height: 4)
                        Capsule()
                            .fill(accent)
                            .frame(width: max(thumbX, 0), height: 4)
                            .shadow(color: accent.opacity(isDragging ? 0.62 : 0.38), radius: isDragging ? 6 : 3)
                        Circle()
                            .fill(.white)
                            .frame(width: thumbSize, height: thumbSize)
                            .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
                            .offset(x: min(max(thumbX - thumbSize / 2, 0), max(geo.size.width - thumbSize, 0)))
                    }
                    .frame(height: 16)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                isDragging = true
                                dragPos = max(0, min(v.location.x / geo.size.width, 1)) * duration
                            }
                            .onEnded { v in
                                let seekPos = max(0, min(v.location.x / geo.size.width, 1)) * duration
                                dragPos = seekPos
                                anchorPos = seekPos
                                anchorDate = .now
                                lastSeekTime = .now
                                isDragging = false
                                onSeek(seekPos)
                            }
                    )
                    .onHover { inside in
                        isHovering = inside
                        if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                    }
                }
                .frame(height: 16)

                Text(timeStr(duration))
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.42))
                    .frame(width: 30, alignment: .trailing)
            }
        }
        .onAppear {
            anchorPos = position
            anchorDate = .now
        }
        .onChange(of: position) { newPos in
            guard !isDragging, Date().timeIntervalSince(lastSeekTime) > 1.0 else { return }
            // 只有外部跳转（>3秒偏差）才重新锚定，小抖动完全忽略
            let predicted = livePos(at: .now)
            if abs(newPos - predicted) > 3.0 {
                anchorPos = newPos
                anchorDate = .now
            }
        }
        .onChange(of: isPlaying) { _ in
            // 播放/暂停时捕获当前位置作为新锚点
            anchorPos = min(max(livePos(at: .now), 0), max(duration, 0))
            anchorDate = .now
        }
        .onChange(of: duration) { _ in
            anchorPos = min(anchorPos, max(duration, 0))
        }
    }
}

struct SpaceKeyHandler: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> SpaceKeyNSView {
        let v = SpaceKeyNSView(); v.action = action; return v
    }
    func updateNSView(_ v: SpaceKeyNSView, context: Context) { v.action = action }
}

class SpaceKeyNSView: NSView {
    var action: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { action?() } else { super.keyDown(with: event) }
    }
}

struct ScrollWheelReader: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void
    func makeNSView(context: Context) -> ScrollWheelNSView {
        let v = ScrollWheelNSView(); v.onScroll = onScroll; return v
    }
    func updateNSView(_ v: ScrollWheelNSView, context: Context) { v.onScroll = onScroll }
}

class ScrollWheelNSView: NSView {
    var onScroll: ((CGFloat) -> Void)?
    override func scrollWheel(with event: NSEvent) {
        onScroll?(event.deltaY)
    }
}

final class QuickLookController: NSObject {
    static let shared = QuickLookController()
    private var process: Process? = nil
    private var previewWindow: NSWindow? = nil

    private static let videoExts: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv", "wmv", "flv", "webm", "m2v", "mpg", "mpeg"]
    private static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp", "svg"]

    // The panel auto-collapses once a preview opens (it would otherwise sit on top of / obscure
    // it), but the spacebar handler that closes the preview again is gated on the panel still
    // being "expanded" — without this, collapsing it would silently break the second spacebar
    // press that's supposed to dismiss the preview.
    var isPreviewShowing: Bool {
        (process?.isRunning ?? false) || previewWindow != nil
    }

    /// Returns whether this call opened a preview (true) or closed one (false), so callers can
    /// e.g. collapse an obscuring panel only when a preview is actually appearing.
    @discardableResult
    func toggle(urls: [URL], at index: Int) -> Bool {
        if let p = process, p.isRunning { p.terminate(); process = nil; return false }
        if let w = previewWindow {
            (w.contentView as? AVPlayerView)?.player?.pause()
            previewWindow = nil
            w.orderOut(nil)  // hide without triggering app-terminate logic
            return false
        }

        let url = urls[index]
        let ext = url.pathExtension.lowercased()

        if Self.videoExts.contains(ext) {
            showVideoPreview(url: url)
        } else if Self.imageExts.contains(ext) {
            showImagePreview(url: url)
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
            p.arguments = ["-p", url.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { [weak self] proc in
                DispatchQueue.main.async { if self?.process === proc { self?.process = nil } }
            }
            try? p.run()
            process = p
        }
        return true
    }

    private func makePreviewWindow(title: String, size: NSSize) -> NSWindow {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let maxW = screen.visibleFrame.width * 0.85
        let maxH = screen.visibleFrame.height * 0.85
        let scale = min(maxW / size.width, maxH / size.height, 1.0)
        let w = max(size.width * scale, 400)
        let h = max(size.height * scale, 300)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        win.title = title
        win.center()
        win.level = .floating
        win.delegate = self
        return win
    }

    private func showVideoPreview(url: URL) {
        // Get natural video size synchronously before opening window
        let asset = AVURLAsset(url: url)
        var videoSize = NSSize(width: 1280, height: 720)
        if let track = asset.tracks(withMediaType: .video).first {
            let nat = track.naturalSize.applying(track.preferredTransform)
            let w = abs(nat.width), h = abs(nat.height)
            if w > 0 && h > 0 { videoSize = NSSize(width: w, height: h) }
        }

        let player = AVPlayer(url: url)
        let playerView = AVPlayerView()
        playerView.player = player
        playerView.controlsStyle = .inline

        let win = makePreviewWindow(title: url.lastPathComponent, size: videoSize)
        win.contentView = playerView
        win.makeKeyAndOrderFront(nil)
        previewWindow = win
        player.play()
    }

    private func showImagePreview(url: URL) {
        guard let img = NSImage(contentsOf: url) else {
            // fallback to qlmanage for unreadable images
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
            p.arguments = ["-p", url.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run(); process = p; return
        }
        let rep = img.representations.first
        let imgSize = NSSize(
            width: CGFloat(rep?.pixelsWide ?? Int(img.size.width)),
            height: CGFloat(rep?.pixelsHigh ?? Int(img.size.height))
        )
        let win = makePreviewWindow(title: url.lastPathComponent, size: imgSize)
        let iv = NSImageView(frame: win.contentView!.bounds)
        iv.image = img
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.autoresizingMask = [.width, .height]
        win.contentView?.addSubview(iv)
        win.makeKeyAndOrderFront(nil)
        previewWindow = win
    }
}

extension QuickLookController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === previewWindow else { return }
        (w.contentView as? AVPlayerView)?.player?.pause()
        previewWindow = nil
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // User clicked the close button — clean up properly
        (sender.contentView as? AVPlayerView)?.player?.pause()
        previewWindow = nil
        return true
    }
}

struct DropShelf: View {
    @ObservedObject var model: NookModel
    let panelID: UUID
    @State private var selectedFile: URL? = nil
    @State private var keyMonitor: Any? = nil
    @State private var selectedURLs: Set<URL> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                    Text("文件暂存")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
                Spacer()
                if model.isSelectingFiles {
                    Button(selectedURLs.count == model.stagedFiles.count ? "取消全选" : "全选") {
                        toggleSelectAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                    Button {
                        deleteSelected()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selectedURLs.isEmpty ? .white.opacity(0.25) : .red.opacity(0.85))
                    .disabled(selectedURLs.isEmpty)

                    Button("取消") {
                        exitSelecting()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                } else {
                    ZStack {
                        Capsule()
                            .fill(model.stagedFiles.isEmpty ? .white.opacity(0.12) : Color.purple.opacity(0.5))
                        Text("\(model.stagedFiles.count)")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(model.stagedFiles.isEmpty ? .white.opacity(0.55) : .white)
                    }
                    .frame(width: 30, height: 20)

                    Button {
                        model.undoStagedFiles()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.canUndoStagedFiles ? .white.opacity(0.55) : .white.opacity(0.18))
                    .disabled(!model.canUndoStagedFiles)
                    .help("撤回")

                    Button {
                        model.redoStagedFiles()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.canRedoStagedFiles ? .white.opacity(0.55) : .white.opacity(0.18))
                    .disabled(!model.canRedoStagedFiles)
                    .help("重做")

                    Button {
                        model.clearAll()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.stagedFiles.isEmpty ? .white.opacity(0.18) : .white.opacity(0.55))
                    .disabled(model.stagedFiles.isEmpty)
                    .help("清空全部")

                    Button {
                        model.isSelectingFiles = true
                    } label: {
                        Image(systemName: "checklist")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.55))
                    .disabled(model.stagedFiles.isEmpty)
                    .help("批量选择")
                }
            }
            .padding(.bottom, 10)
            .animation(Anim.micro, value: model.isSelectingFiles)

            // Divider
            Rectangle()
                .fill(.white.opacity(0.07))
                .frame(height: 0.5)

            if model.stagedFiles.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(RadialGradient(
                                colors: [.purple.opacity(0.3), .purple.opacity(0.05)],
                                center: .center, startRadius: 0, endRadius: 34))
                            .frame(width: 64, height: 64)
                        Circle()
                            .stroke(.purple.opacity(0.4), lineWidth: 1)
                            .frame(width: 64, height: 64)
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.purple)
                    }
                    VStack(spacing: 4) {
                        Text("拖文件到这里")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Text("支持图片、视频、文档")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.35))
                    }
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                Spacer(minLength: 0)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.stagedFiles, id: \.self) { url in
                            FilePill(
                                model: model,
                                url: url,
                                isSelected: model.isSelectingFiles ? selectedURLs.contains(url) : selectedFile == url,
                                isSelecting: model.isSelectingFiles,
                                multiDragURLs: (model.isSelectingFiles && selectedURLs.contains(url) && selectedURLs.count > 1) ? Array(selectedURLs) : nil,
                                onDragSucceeded: { model.setExpanded(false, for: panelID) },
                                onTap: { cmdHeld in tapSelect(url, cmdHeld: cmdHeld) }
                            )
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 6)
                }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.28)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 24)
                    .allowsHitTesting(false)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 49,
                      let sel = self.selectedFile,
                      (self.model.expandedPanelID != nil || QuickLookController.shared.isPreviewShowing)
                else { return event }
                let idx = self.model.stagedFiles.firstIndex(of: sel) ?? 0
                // Defer to next run loop — calling window.close() inside a key event handler is unsafe
                DispatchQueue.main.async {
                    let opened = QuickLookController.shared.toggle(urls: self.model.stagedFiles, at: idx)
                    // The expanded panel sits on top of / obscures the preview otherwise —
                    // collapse it only when a preview actually opened, not when this same
                    // spacebar press just closed one.
                    if opened {
                        self.model.setExpanded(false, for: self.panelID)
                    }
                }
                return nil  // consume — Finder 收不到
            }
        }
        .onDisappear {
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        }
        .onChange(of: model.isSelectingFiles) { isSelecting in
            if !isSelecting { selectedURLs.removeAll() }
        }
    }

    private func tapSelect(_ url: URL, cmdHeld: Bool = false) {
        // Cmd+click starts (or extends) a multi-selection Finder-style, even without having
        // explicitly entered "批量选择" mode first via the checklist icon or context menu.
        if model.isSelectingFiles || cmdHeld {
            if !model.isSelectingFiles {
                model.isSelectingFiles = true
            }
            if selectedURLs.contains(url) {
                selectedURLs.remove(url)
            } else {
                selectedURLs.insert(url)
            }
            return
        }
        if selectedFile == url {
            selectedFile = nil
        } else {
            selectedFile = url
            model.makePanelKeyHandler?(panelID)
        }
    }

    private func toggleSelectAll() {
        if selectedURLs.count == model.stagedFiles.count {
            selectedURLs.removeAll()
        } else {
            selectedURLs = Set(model.stagedFiles)
        }
    }

    private func deleteSelected() {
        model.remove(urls: selectedURLs)
        selectedURLs.removeAll()
        if model.stagedFiles.isEmpty { model.isSelectingFiles = false }
    }

    private func exitSelecting() {
        model.isSelectingFiles = false
        selectedURLs.removeAll()
    }
}

// NSHostingView already conforms to NSDraggingSource itself (for its own .onDrag machinery),
// and that conformance is `public`, not `open`, so it can't be overridden from here — hence the
// separate plain-NSObject delegate below rather than making the view itself the drag source.
private final class DragSourceDelegate: NSObject, NSDraggingSource {
    var onDragEnded: ((NSDragOperation) -> Void)?

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragEnded?(operation)
    }
}

// SwiftUI's .onDrag is built around iOS's long-press-then-drag pattern: on macOS it only
// recognizes a drag after a brief hold, which felt laggy and frequently dropped the gesture
// entirely instead of landing in the target app. Finder/Photos-style dragging starts the moment
// the mouse moves a few points while held, with zero recognition delay — that requires driving
// beginDraggingSession ourselves from mouseDragged instead of going through .onDrag.
final class FileDragSourceView<Content: View>: NSHostingView<Content> {
    var url: URL?
    // Bool param is whether Cmd was held — Finder-style Cmd+click multi-select.
    var onTap: ((Bool) -> Void)?
    // When the pill being dragged is part of an active multi-selection, drag every selected
    // file together instead of just the one under the cursor — matches Finder's behavior.
    var multiDragURLs: [URL]?
    // Called only when the drag actually lands somewhere (operation != []) — not on a drag
    // that gets cancelled/snapped back, so an aborted drag doesn't collapse the panel out
    // from under you.
    var onDragSucceeded: (() -> Void)?
    private var mouseDownLocation: NSPoint?
    private var didStartDrag = false
    private let dragSourceDelegate = DragSourceDelegate()

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = convert(event.locationInWindow, from: nil)
        didStartDrag = false
        // Set as early as possible, not in mouseUp: an isolated repro proved the ancestor
        // SwiftUI .onTapGesture this view sits inside can fire BEFORE this view's own mouseUp
        // handler finishes running (child mouseDown -> ancestor tap fires -> child mouseUp),
        // so setting the suppression flag in mouseUp was always too late — the ancestor had
        // already read it as false by then.
        PillInteractionState.shared.suppressNextRootTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            PillInteractionState.shared.suppressNextRootTap = false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let start = mouseDownLocation, let url else { return }
        let current = convert(event.locationInWindow, from: nil)
        let dx = current.x - start.x
        let dy = current.y - start.y
        // A plain click has a few points of jitter (especially on trackpads), and if that
        // jitter alone crossed the threshold it would kick off a real drag session with nowhere
        // to go — releasing immediately after produces exactly the "snaps back" flicker this was
        // mistaken for a collapse bug. 6pt gives clicks enough slack while still starting real
        // drags with no perceptible delay.
        guard (dx * dx + dy * dy) > 36 else { return }
        didStartDrag = true

        let urls = (multiDragURLs?.count ?? 0) > 1 ? multiDragURLs! : [url]
        let items: [NSDraggingItem] = urls.enumerated().map { index, itemURL in
            let item = NSDraggingItem(pasteboardWriter: itemURL as NSURL)
            // Small stagger per item so a multi-file drag visibly reads as "several files",
            // not one image with duplicates hidden directly underneath it.
            let offset: CGFloat = CGFloat(index) * 10
            item.setDraggingFrame(bounds.offsetBy(dx: offset, dy: -offset), contents: dragPreviewImage(for: itemURL))
            return item
        }
        dragSourceDelegate.onDragEnded = { [weak self] operation in
            guard operation != [] else { return }
            self?.onDragSucceeded?()
        }
        beginDraggingSession(with: items, event: event, source: dragSourceDelegate)
    }

    override func mouseUp(with event: NSEvent) {
        if !didStartDrag {
            onTap?(event.modifierFlags.contains(.command))
        }
        mouseDownLocation = nil
        didStartDrag = false
    }
}

struct FileDragSource<Content: View>: NSViewRepresentable {
    let url: URL
    var multiDragURLs: [URL]? = nil
    var onDragSucceeded: (() -> Void)? = nil
    let onTap: (Bool) -> Void
    let content: () -> Content

    func makeNSView(context: Context) -> FileDragSourceView<Content> {
        let view = FileDragSourceView(rootView: content())
        view.url = url
        view.multiDragURLs = multiDragURLs
        view.onDragSucceeded = onDragSucceeded
        view.onTap = onTap
        return view
    }

    func updateNSView(_ nsView: FileDragSourceView<Content>, context: Context) {
        nsView.rootView = content()
        nsView.url = url
        nsView.multiDragURLs = multiDragURLs
        nsView.onDragSucceeded = onDragSucceeded
        nsView.onTap = onTap
    }
}

struct FilePill: View {
    @ObservedObject var model: NookModel
    let url: URL
    let isSelected: Bool
    var isSelecting: Bool = false
    var multiDragURLs: [URL]? = nil
    var onDragSucceeded: (() -> Void)? = nil
    let onTap: (Bool) -> Void
    private var isImage: Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }
    private var isMovie: Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .audiovisualContent)
    }

    var body: some View {
        FileDragSource(url: url, multiDragURLs: multiDragURLs, onDragSucceeded: onDragSucceeded, onTap: onTap) {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(0.08))
                    FilePreview(url: url, kind: isImage ? .image : (isMovie ? .movie : .file))
                }
                .frame(width: 66, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(isSelected ? .white.opacity(0.85) : .white.opacity(0.15), lineWidth: isSelected ? 2 : 0.8)
                }
                .overlay(alignment: .topTrailing) {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, isSelected ? Color.purple : .white.opacity(0.25))
                            .background(Circle().fill(.black.opacity(0.35)).padding(-1))
                            .padding(4)
                    }
                }

                Text(url.lastPathComponent)
                    .lineLimit(1)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 66)
            }
            .animation(Anim.micro, value: isSelected)
            .foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: 66)
        .fixedSize(horizontal: false, vertical: true)
        .contextMenu {
            Button("批量选择") {
                model.isSelectingFiles = true
            }
            Divider()
            Button("从暂存中移除") {
                model.remove(url)
            }
            Button("清空全部") {
                model.clearAll()
            }
            Divider()
            Button("收藏到最近") {
                model.recentFiles.pin(url)
            }
            Divider()
            Button("复制文件") {
                model.copyFile(url)
            }
            Button("复制文件路径") {
                model.copyPath(url)
            }
            Button("在 Finder 中显示") {
                model.revealInFinder(url)
            }
        }
    }

}

struct PanelContextMenu: View {
    @ObservedObject var model: NookModel
    let panelID: UUID

    var body: some View {
        Button("批量选择") {
            model.setActiveTab(.files, for: panelID)
            model.isSelectingFiles = true
        }
        .disabled(model.stagedFiles.isEmpty)
        Button("清空全部") {
            model.clearAll()
        }
        Button("打开所在文件夹") {
            model.openContainingFolder()
        }
        .disabled(model.stagedFiles.isEmpty)
        Button(model.isPinned(panelID) ? "取消固定面板" : "固定面板") {
            model.togglePinned(for: panelID)
        }
        Divider()
        Button("收起") {
            model.collapse(panelID)
        }
        Button("设置...") {
            (NSApp.delegate as? AppDelegate)?.showSettings()
        }
        Button("重启 ynotch") {
            model.restart()
        }
        Button("退出 ynotch") {
            model.quit()
        }
    }
}

// MARK: - SystemStatsModel

final class SystemStatsModel: ObservableObject {
    @Published var cpuPercent: Double = 0
    @Published var memUsedGB: Double = 0
    @Published var memTotalGB: Double = 0
    @Published var batteryPercent: Int = -1   // -1 = 无电池
    @Published var isCharging: Bool = false

    private var timer: Timer?
    private var prevCPU: (user: UInt32, sys: UInt32, idle: UInt32, nice: UInt32) = (0,0,0,0)

    init() {}

    var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            if isVisible {
                refresh()
                startTimer()
            } else {
                timer?.invalidate()
                timer = nil
            }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        if let t = timer {
            t.tolerance = 0.5
            RunLoop.main.add(t, forMode: .common)
        }
    }

    private func refresh() {
        updateCPU()
        updateMemory()
        updateBattery()
    }

    private func updateCPU() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let user = info.cpu_ticks.0; let sys  = info.cpu_ticks.1
        let idle = info.cpu_ticks.2; let nice = info.cpu_ticks.3
        let du = user &- prevCPU.user; let ds = sys  &- prevCPU.sys
        let di = idle &- prevCPU.idle; let dn = nice &- prevCPU.nice
        let total = du &+ ds &+ di &+ dn
        if total > 0 {
            DispatchQueue.main.async { self.cpuPercent = Double(du + ds + dn) / Double(total) * 100 }
        }
        prevCPU = (user, sys, idle, nice)
    }

    private func updateMemory() {
        var vmStat = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmStat) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let pageSize = Double(vm_kernel_page_size)
        let used = Double(vmStat.active_count + vmStat.wire_count + vmStat.compressor_page_count) * pageSize
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        DispatchQueue.main.async {
            self.memUsedGB  = used  / 1_073_741_824
            self.memTotalGB = total / 1_073_741_824
        }
    }

    private func updateBattery() {
        DispatchQueue.global(qos: .background).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            task.arguments = ["-g", "batt"]
            let pipe = Pipe()
            task.standardOutput = pipe; task.standardError = Pipe()
            try? task.run(); task.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            // 解析 "83%; charging" 或 "83%; discharging"
            if let match = out.range(of: #"(\d+)%"#, options: .regularExpression) {
                let pct = Int(out[match].dropLast()) ?? -1
                let charging = out.contains("charging") && !out.contains("discharging")
                DispatchQueue.main.async { self.batteryPercent = pct; self.isCharging = charging }
            }
        }
    }
}

// MARK: - SystemStatsBar

struct SystemStatsBar: View {
    let isVisible: Bool
    @StateObject private var stats = SystemStatsModel()
    @State private var isDarkMode = isSystemInDarkMode

    var body: some View {
        HStack(spacing: 8) {
            Spacer()
            HStack(spacing: 0) {
                statItem(icon: "cpu", label: String(format: "%.0f%%", stats.cpuPercent), color: cpuColor)
                divider
                statItem(icon: "memorychip", label: String(format: "%.1f/%.0fG", stats.memUsedGB, stats.memTotalGB), color: memColor)
                if stats.batteryPercent >= 0 {
                    divider
                    statItem(icon: batteryIcon, label: "\(stats.batteryPercent)%", color: batteryColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.white.opacity(0.07), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.10), lineWidth: 0.5))

            // One-tap system-wide Dark/Light Mode toggle — no need to open System Settings.
            Button {
                isDarkMode.toggle()
                toggleSystemAppearance()
            } label: {
                Image(systemName: isDarkMode ? "moon.fill" : "sun.max.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isDarkMode ? Color(red: 0.6, green: 0.6, blue: 1.0) : .orange)
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.07), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.10), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(isDarkMode ? "切换到浅色模式" : "切换到深色模式")
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))) { _ in
                isDarkMode = isSystemInDarkMode
            }

            Spacer()
        }
        .onAppear { stats.isVisible = isVisible }
        .onChange(of: isVisible) { visible in stats.isVisible = visible }
        .padding(.top, 4)
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.15))
            .frame(width: 0.5, height: 12)
            .padding(.horizontal, 10)
    }

    private var cpuColor: Color {
        stats.cpuPercent > 80 ? .red : stats.cpuPercent > 50 ? .orange : Color(red: 0.4, green: 0.9, blue: 0.55)
    }
    private var memColor: Color {
        let ratio = stats.memTotalGB > 0 ? stats.memUsedGB / stats.memTotalGB : 0
        return ratio > 0.85 ? .red : ratio > 0.65 ? .orange : Color(red: 0.4, green: 0.9, blue: 0.55)
    }
    private var batteryColor: Color {
        if stats.isCharging { return Color(red: 0.4, green: 0.9, blue: 0.55) }
        return stats.batteryPercent < 20 ? .red : stats.batteryPercent < 40 ? .orange : .white.opacity(0.55)
    }
    private var batteryIcon: String {
        if stats.isCharging { return "battery.100.bolt" }
        if stats.batteryPercent > 75 { return "battery.100" }
        if stats.batteryPercent > 50 { return "battery.75" }
        if stats.batteryPercent > 25 { return "battery.50" }
        return "battery.25"
    }

    @ViewBuilder
    private func statItem(icon: String, label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.80))
        }
    }
}

// MARK: - FinderFavoritesModel

final class FinderFavoritesModel: ObservableObject {
    @Published var favorites: [FinderFavoriteItem] = []

    private let orderKey = "finderFavorites.order"

    struct FinderFavoriteItem: Identifiable {
        let id: String   // url.path 作为稳定 id
        let url: URL
        let name: String
        let icon: NSImage
    }

    init() { refresh() }

    func refresh() {
        let fm = FileManager.default
        let ws = NSWorkspace.shared
        var items: [FinderFavoriteItem] = []

        // 主目录
        let home = fm.homeDirectoryForCurrentUser
        items.append(FinderFavoriteItem(id: home.path, url: home, name: home.lastPathComponent, icon: ws.icon(forFile: home.path)))

        // 标准文件夹
        let standardDirs: [(FileManager.SearchPathDirectory, String)] = [
            (.desktopDirectory, "桌面"),
            (.documentDirectory, "文稿"),
            (.downloadsDirectory, "下载"),
            (.applicationDirectory, "应用程序"),
        ]
        for (dir, label) in standardDirs {
            if let url = fm.urls(for: dir, in: .userDomainMask).first,
               fm.fileExists(atPath: url.path) {
                items.append(FinderFavoriteItem(id: url.path, url: url, name: label, icon: ws.icon(forFile: url.path)))
            }
        }

        // 外置磁盘 / 挂载卷
        let keys: [URLResourceKey] = [.volumeNameKey]
        if let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) {
            for vol in volumes where vol.path != "/" {
                let volName = (try? vol.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? vol.lastPathComponent
                items.append(FinderFavoriteItem(id: vol.path, url: vol, name: volName, icon: ws.icon(forFile: vol.path)))
            }
        }

        // 应用保存的排序
        let savedOrder = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        if !savedOrder.isEmpty {
            let dict = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            var ordered: [FinderFavoriteItem] = savedOrder.compactMap { dict[$0] }
            let known = Set(savedOrder)
            ordered += items.filter { !known.contains($0.id) }
            favorites = ordered
        } else {
            favorites = items
        }
    }

    func move(from source: IndexSet, to destination: Int) {
        favorites.move(fromOffsets: source, toOffset: destination)
        UserDefaults.standard.set(favorites.map(\.id), forKey: orderKey)
        // 保底：立即落盘，避免应用在写入还没同步到磁盘前就被终止导致顺序丢失
        UserDefaults.standard.synchronize()
    }
}

// MARK: - QuickLinksModel

final class QuickLinksModel: ObservableObject {
    struct QuickLink: Identifiable, Codable, Equatable {
        var id: UUID = UUID()
        var name: String
        var urlString: String
        var browserBundleID: String?   // nil = 系统默认浏览器
        var opensInSmallWindow: Bool = false

        // 自定义解码：老数据可能没有某些字段，缺失时按默认值处理，
        // 避免新增字段导致整条记录（乃至整个数组）解码失败、数据"看起来消失"。
        enum CodingKeys: String, CodingKey {
            case id, name, urlString, browserBundleID, opensInSmallWindow
        }

        init(id: UUID = UUID(), name: String, urlString: String, browserBundleID: String? = nil, opensInSmallWindow: Bool = false) {
            self.id = id
            self.name = name
            self.urlString = urlString
            self.browserBundleID = browserBundleID
            self.opensInSmallWindow = opensInSmallWindow
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            urlString = try c.decode(String.self, forKey: .urlString)
            browserBundleID = try c.decodeIfPresent(String.self, forKey: .browserBundleID)
            opensInSmallWindow = try c.decodeIfPresent(Bool.self, forKey: .opensInSmallWindow) ?? false
        }
    }

    // 分组和"链接" tab 是完全独立的两份数据：分组自带自己的链接列表，
    // 不引用/共享 QuickLinksModel.links，删一边不会影响另一边。
    struct LinkGroup: Identifiable, Codable, Equatable {
        var id: UUID = UUID()
        var name: String
        var links: [QuickLink] = []

        enum CodingKeys: String, CodingKey {
            case id, name, links
        }

        init(id: UUID = UUID(), name: String, links: [QuickLink] = []) {
            self.id = id
            self.name = name
            self.links = links
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            links = try c.decodeIfPresent([QuickLink].self, forKey: .links) ?? []
        }
    }

    struct BrowserOption: Identifiable {
        var id: String { bundleID }
        let bundleID: String
        let name: String
        let icon: NSImage
    }

    @Published var links: [QuickLink] = []       // "链接" tab 独立数据
    @Published var groups: [LinkGroup] = []       // "分组" tab 独立数据（组内自带链接）

    private let storageKey = "quickLinks.items"
    private let groupsKey = "quickLinks.groups"

    init() { load() }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([QuickLink].self, from: data) {
            links = decoded
        }
        if let data = UserDefaults.standard.data(forKey: groupsKey),
           let decoded = try? JSONDecoder().decode([LinkGroup].self, from: data) {
            groups = decoded
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(links) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    private func saveGroups() {
        guard let data = try? JSONEncoder().encode(groups) else { return }
        UserDefaults.standard.set(data, forKey: groupsKey)
    }

    private func normalizedURL(_ urlString: String) -> String? {
        var normalized = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        if !normalized.lowercased().hasPrefix("http://") && !normalized.lowercased().hasPrefix("https://") {
            normalized = "https://" + normalized
        }
        return normalized
    }

    // MARK: "链接" tab（平铺列表）

    func add(name: String, urlString: String, browserBundleID: String?, opensInSmallWindow: Bool = false) {
        guard let normalized = normalizedURL(urlString) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        links.append(QuickLink(name: trimmedName.isEmpty ? normalized : trimmedName, urlString: normalized, browserBundleID: browserBundleID, opensInSmallWindow: opensInSmallWindow))
        save()
    }

    func update(_ id: UUID, name: String, urlString: String, browserBundleID: String?, opensInSmallWindow: Bool) {
        guard let idx = links.firstIndex(where: { $0.id == id }), let normalized = normalizedURL(urlString) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        links[idx].name = trimmedName.isEmpty ? normalized : trimmedName
        links[idx].urlString = normalized
        links[idx].browserBundleID = browserBundleID
        links[idx].opensInSmallWindow = opensInSmallWindow
        save()
    }

    func setBrowser(for id: UUID, bundleID: String?) {
        guard let idx = links.firstIndex(where: { $0.id == id }) else { return }
        links[idx].browserBundleID = bundleID
        save()
    }

    func setSmallWindow(for id: UUID, enabled: Bool) {
        guard let idx = links.firstIndex(where: { $0.id == id }) else { return }
        links[idx].opensInSmallWindow = enabled
        save()
    }

    func remove(_ link: QuickLink) {
        links.removeAll { $0.id == link.id }
        save()
    }

    func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        links.removeAll { ids.contains($0.id) }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        links.move(fromOffsets: source, toOffset: destination)
        save()
    }

    // MARK: "分组" tab（组内自带独立链接列表）

    @discardableResult
    func addGroup(name: String) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let group = LinkGroup(name: trimmed)
        groups.append(group)
        saveGroups()
        return group.id
    }

    func renameGroup(_ id: UUID, to name: String) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        groups[idx].name = trimmed
        saveGroups()
    }

    func removeGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        saveGroups()
    }

    func addLink(toGroup groupID: UUID, name: String, urlString: String, browserBundleID: String?, opensInSmallWindow: Bool = false) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }), let normalized = normalizedURL(urlString) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        groups[gIdx].links.append(QuickLink(name: trimmedName.isEmpty ? normalized : trimmedName, urlString: normalized, browserBundleID: browserBundleID, opensInSmallWindow: opensInSmallWindow))
        saveGroups()
    }

    func updateLink(inGroup groupID: UUID, linkID: UUID, name: String, urlString: String, browserBundleID: String?, opensInSmallWindow: Bool) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }),
              let lIdx = groups[gIdx].links.firstIndex(where: { $0.id == linkID }),
              let normalized = normalizedURL(urlString) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        groups[gIdx].links[lIdx].name = trimmedName.isEmpty ? normalized : trimmedName
        groups[gIdx].links[lIdx].urlString = normalized
        groups[gIdx].links[lIdx].browserBundleID = browserBundleID
        groups[gIdx].links[lIdx].opensInSmallWindow = opensInSmallWindow
        saveGroups()
    }

    func setBrowser(inGroup groupID: UUID, linkID: UUID, bundleID: String?) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }),
              let lIdx = groups[gIdx].links.firstIndex(where: { $0.id == linkID }) else { return }
        groups[gIdx].links[lIdx].browserBundleID = bundleID
        saveGroups()
    }

    func setSmallWindow(inGroup groupID: UUID, linkID: UUID, enabled: Bool) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }),
              let lIdx = groups[gIdx].links.firstIndex(where: { $0.id == linkID }) else { return }
        groups[gIdx].links[lIdx].opensInSmallWindow = enabled
        saveGroups()
    }

    func removeLink(fromGroup groupID: UUID, linkID: UUID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[gIdx].links.removeAll { $0.id == linkID }
        saveGroups()
    }

    func moveLink(inGroup groupID: UUID, fromID: UUID, toID: UUID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }),
              let fromIdx = groups[gIdx].links.firstIndex(where: { $0.id == fromID }),
              let toIdx = groups[gIdx].links.firstIndex(where: { $0.id == toID }),
              fromIdx != toIdx else { return }
        groups[gIdx].links.move(fromOffsets: IndexSet(integer: fromIdx), toOffset: toIdx > fromIdx ? toIdx + 1 : toIdx)
        saveGroups()
    }

    func openGroup(_ groupID: UUID) {
        guard let group = groups.first(where: { $0.id == groupID }) else { return }
        for link in group.links { open(link) }
    }

    // MARK: 两边共用的打开逻辑

    func open(_ link: QuickLink) {
        guard let url = URL(string: link.urlString) else { return }
        if link.opensInSmallWindow {
            openInSmallWindow(url, browserBundleID: link.browserBundleID)
            return
        }
        if let bundleID = link.browserBundleID,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // Chromium 系浏览器（Vivaldi/Chrome/Edge/Brave）支持命令行 --new-window --window-size
    // 来打开一个较小的普通窗口；Safari 没有对应命令行参数，改用 AppleScript 设置新窗口的 bounds。
    private static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi", "com.brave.Browser", "com.operasoftware.Opera"
    ]

    private func openInSmallWindow(_ url: URL, browserBundleID: String?) {
        let bundleID = browserBundleID ?? defaultBrowserBundleID()
        guard let bundleID, let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            NSWorkspace.shared.open(url)
            return
        }

        if bundleID == "com.apple.Safari" {
            openSafariSmallWindow(url)
        } else if Self.chromiumBundleIDs.contains(bundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.arguments = ["--new-window", "--window-size=960,720", url.absoluteString]
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
        } else {
            // 未知浏览器不支持小窗口，退回普通打开
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func openSafariSmallWindow(_ url: URL) {
        let escaped = url.absoluteString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Safari"
            activate
            set newDoc to make new document with properties {URL:"\(escaped)"}
            set bounds of front window to {200, 150, 1160, 850}
        end tell
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        try? task.run()
    }

    private func defaultBrowserBundleID() -> String? {
        let testURL = URL(string: "https://www.apple.com")!
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: testURL) else { return nil }
        return Bundle(url: appURL)?.bundleIdentifier
    }

    // 系统中所有能打开网页的应用，用作浏览器选择列表
    func installedBrowsers() -> [BrowserOption] {
        let testURL = URL(string: "https://www.apple.com")!
        let appURLs = NSWorkspace.shared.urlsForApplications(toOpen: testURL)
        var seen = Set<String>()
        var result: [BrowserOption] = []
        for appURL in appURLs {
            guard let bundleID = Bundle(url: appURL)?.bundleIdentifier, !seen.contains(bundleID) else { continue }
            seen.insert(bundleID)
            var name = FileManager.default.displayName(atPath: appURL.path)
            if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
            result.append(BrowserOption(bundleID: bundleID, name: name, icon: NSWorkspace.shared.icon(forFile: appURL.path)))
        }
        return result
    }

    func browserName(for bundleID: String?) -> String {
        guard let bundleID else { return "默认浏览器" }
        if let match = installedBrowsers().first(where: { $0.bundleID == bundleID }) {
            return match.name
        }
        return bundleID
    }
}

// MARK: - PinnedView（收藏 tab）

struct PinnedView: View {
    @ObservedObject var favModel: FinderFavoritesModel
    @State private var dragging: String?        // 正在拖拽的 item.id
    @State private var dragTargetId: String?    // 悬停目标

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(favModel.favorites.enumerated()), id: \.element.id) { idx, item in
                    favRow(item: item, index: idx)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.easeInOut(duration: 0.2), value: favModel.favorites.map(\.id))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { favModel.refresh() }
    }

    @ViewBuilder
    private func favRow(item: FinderFavoritesModel.FinderFavoriteItem, index: Int) -> some View {
        let isDragging = dragging == item.id
        let isTarget  = dragTargetId == item.id

        Button {
            if dragging == nil { NSWorkspace.shared.open(item.url) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.25))
                Image(nsImage: item.icon)
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(item.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(isDragging ? 0.3 : 0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isTarget ? .white.opacity(0.14) : .white.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isTarget ? Color.white.opacity(0.4) : Color.clear, lineWidth: 1)
            )
            .scaleEffect(isDragging ? 0.96 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
        .contextMenu {
            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            }
        }
        // 拖拽源
        .onDrag {
            dragging = item.id
            DragState.shared.begin()
            return NSItemProvider(object: item.id as NSString)
        }
        // 拖拽目标
        .onDrop(of: [.text], isTargeted: Binding(
            get: { dragTargetId == item.id },
            set: { v in dragTargetId = v ? item.id : (dragTargetId == item.id ? nil : dragTargetId) }
        )) { providers in
            guard let fromId = dragging,
                  let fromIdx = favModel.favorites.firstIndex(where: { $0.id == fromId }),
                  let toIdx   = favModel.favorites.firstIndex(where: { $0.id == item.id }),
                  fromIdx != toIdx else {
                dragging = nil; dragTargetId = nil; return false
            }
            favModel.move(from: IndexSet(integer: fromIdx), to: toIdx > fromIdx ? toIdx + 1 : toIdx)
            dragging = nil; dragTargetId = nil
            DragState.shared.end()
            return true
        }
    }
}

// MARK: - RecentView（最近 tab）

struct RecentView: View {
    @ObservedObject var model: RecentFilesModel

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                if model.recentFiles.isEmpty {
                    Text("暂无最近文件")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.3))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else {
                    ForEach(Array(model.recentFiles.prefix(5)), id: \.self) { url in
                        fileRow(url: url, model: model)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}

// MARK: - 共用文件行

@ViewBuilder
func fileRow(url: URL, model: RecentFilesModel) -> some View {
    let isPinned = model.pinnedFiles.contains(url)
    Button {
        NSWorkspace.shared.open(url)
    } label: {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .frame(width: 22, height: 22)
            Text(url.lastPathComponent)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .padding(.bottom, 2)
    .contextMenu {
        if isPinned {
            Button("取消收藏") { model.unpin(url) }
        } else {
            Button("收藏") { model.pin(url) }
        }
        Divider()
        Button("在 Finder 中显示") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        Button("复制路径") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        }
    }
    .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
}

// MARK: - QuickLinksView（链接 tab）

struct QuickLinksView: View {
    @ObservedObject var model: QuickLinksModel
    @State private var showingAdd = false
    @State private var editingLinkID: UUID?
    @State private var dragging: UUID?
    @State private var dragTargetId: UUID?
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                if !model.links.isEmpty {
                    HStack {
                        Spacer()
                        Button(isSelecting ? "取消" : "多选删除") {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .buttonStyle(.plain)
                        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                    }
                }

                if model.links.isEmpty {
                    Text("暂无快捷链接")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.3))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else if isSelecting {
                    ForEach(model.links) { link in
                        selectableRow(link)
                    }
                } else {
                    ForEach(model.links) { link in
                        QuickLinkRow(
                            model: model, link: link,
                            editingLinkID: $editingLinkID, dragging: $dragging, dragTargetId: $dragTargetId,
                            onOpen: { model.open(link) },
                            onSetBrowser: { model.setBrowser(for: link.id, bundleID: $0) },
                            onToggleSmallWindow: { model.setSmallWindow(for: link.id, enabled: !link.opensInSmallWindow) },
                            onDelete: { model.remove(link) },
                            onSave: { name, urlString, browserID, small in
                                model.update(link.id, name: name, urlString: urlString, browserBundleID: browserID, opensInSmallWindow: small)
                            },
                            onReorder: { fromID in
                                guard let fromIdx = model.links.firstIndex(where: { $0.id == fromID }),
                                      let toIdx = model.links.firstIndex(where: { $0.id == link.id }) else { return }
                                model.move(from: IndexSet(integer: fromIdx), to: toIdx > fromIdx ? toIdx + 1 : toIdx)
                            }
                        )
                    }
                }

                if isSelecting {
                    HStack(spacing: 10) {
                        Button {
                            model.remove(ids: selectedIDs)
                            selectedIDs.removeAll()
                            isSelecting = false
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                Text("删除选中（\(selectedIDs.count)）")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(selectedIDs.isEmpty ? .white.opacity(0.3) : .red.opacity(0.85))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedIDs.isEmpty)
                        .onHover { inside in if inside && !selectedIDs.isEmpty { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                        Spacer()
                    }
                } else {
                    Button {
                        showingAdd = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 14))
                            Text("添加快捷链接")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                        }
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                    .popover(isPresented: $showingAdd) {
                        QuickLinkFormView(
                            isPresented: $showingAdd,
                            title: "添加快捷链接",
                            installedBrowsers: model.installedBrowsers(),
                            onSave: { name, urlString, browserID, small in
                                model.add(name: name, urlString: urlString, browserBundleID: browserID, opensInSmallWindow: small)
                            }
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func selectableRow(_ link: QuickLinksModel.QuickLink) -> some View {
        let isChecked = selectedIDs.contains(link.id)
        Button {
            if isChecked { selectedIDs.remove(link.id) } else { selectedIDs.insert(link.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isChecked ? .white.opacity(0.9) : .white.opacity(0.3))
                Image(systemName: "link")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 20, height: 20)
                Text(link.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isChecked ? .white.opacity(0.12) : .white.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}

// MARK: - QuickLinkRow（单个链接行，供"链接"和"分组" tab 共用）

struct QuickLinkRow: View {
    @ObservedObject var model: QuickLinksModel
    let link: QuickLinksModel.QuickLink
    var isCompact: Bool = false
    @Binding var editingLinkID: UUID?
    @Binding var dragging: UUID?
    @Binding var dragTargetId: UUID?
    var onOpen: () -> Void
    var onSetBrowser: (String?) -> Void
    var onToggleSmallWindow: () -> Void
    var onDelete: () -> Void
    var onSave: (_ name: String, _ urlString: String, _ browserBundleID: String?, _ opensInSmallWindow: Bool) -> Void
    var onReorder: (_ fromID: UUID) -> Void

    var body: some View {
        let isDragging = dragging == link.id
        let isTarget = dragTargetId == link.id

        Button {
            if dragging == nil { onOpen() }
        } label: {
            if isCompact {
                HStack(spacing: 7) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.22))
                    Image(systemName: "link")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 15, height: 18)
                    Text(link.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(isDragging ? 0.3 : 0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    Spacer(minLength: 6)
                    Text(model.browserName(for: link.browserBundleID) + (link.opensInSmallWindow ? " · 小窗口" : ""))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.35))
                        .lineLimit(1)
                }
                .frame(height: 26)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isTarget ? .white.opacity(0.13) : .white.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(isTarget ? Color.white.opacity(0.38) : Color.clear, lineWidth: 1)
                )
                .scaleEffect(isDragging ? 0.98 : 1.0)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.25))
                    Image(systemName: "link")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 20, height: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(link.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(isDragging ? 0.3 : 0.88))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(model.browserName(for: link.browserBundleID) + (link.opensInSmallWindow ? " · 小窗口" : ""))
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.35))
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isTarget ? .white.opacity(0.14) : .white.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isTarget ? Color.white.opacity(0.4) : Color.clear, lineWidth: 1)
                )
                .scaleEffect(isDragging ? 0.96 : 1.0)
            }
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
        .popover(isPresented: Binding(
            get: { editingLinkID == link.id },
            set: { v in if !v { editingLinkID = nil } }
        )) {
            QuickLinkFormView(
                isPresented: Binding(
                    get: { editingLinkID == link.id },
                    set: { v in if !v { editingLinkID = nil } }
                ),
                title: "编辑快捷链接",
                initialName: link.name,
                initialURLString: link.urlString,
                initialBrowserID: link.browserBundleID,
                initialSmallWindow: link.opensInSmallWindow,
                installedBrowsers: model.installedBrowsers(),
                onSave: onSave
            )
        }
        .contextMenu {
            Button("编辑") { editingLinkID = link.id }
            Button("复制网址") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.urlString, forType: .string)
            }
            Menu("更改打开方式") {
                Button("系统默认浏览器") { onSetBrowser(nil) }
                ForEach(model.installedBrowsers()) { browser in
                    Button(browser.name) { onSetBrowser(browser.bundleID) }
                }
            }
            Button {
                onToggleSmallWindow()
            } label: {
                if link.opensInSmallWindow {
                    Label("取消小窗口打开", systemImage: "checkmark.square")
                } else {
                    Label("以小窗口打开", systemImage: "square")
                }
            }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .onDrag {
            dragging = link.id
            DragState.shared.begin()
            return NSItemProvider(object: link.id.uuidString as NSString)
        }
        .onDrop(of: [.text], isTargeted: Binding(
            get: { dragTargetId == link.id },
            set: { v in dragTargetId = v ? link.id : (dragTargetId == link.id ? nil : dragTargetId) }
        )) { providers in
            guard let fromId = dragging, fromId != link.id else {
                dragging = nil; dragTargetId = nil; return false
            }
            onReorder(fromId)
            dragging = nil; dragTargetId = nil
            DragState.shared.end()
            return true
        }
    }
}

// MARK: - LinkGroupsView（分组 tab）

struct LinkGroupsView: View {
    @ObservedObject var model: QuickLinksModel
    @State private var showingAddGroup = false
    @State private var renamingGroupID: UUID?
    @State private var addingLinkToGroupID: UUID?
    @State private var editingLinkID: UUID?
    @State private var dragging: UUID?
    @State private var dragTargetId: UUID?
    @State private var expandedGroupIDs: Set<UUID> = []

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 5) {
                if model.groups.isEmpty {
                    Text("暂无分组")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.3))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else {
                    ForEach(model.groups) { group in
                        groupRow(group)
                    }
                }

                Button {
                    showingAddGroup = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 14))
                        Text("新建分组")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                    }
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                .popover(isPresented: $showingAddGroup) {
                    AddGroupView(model: model, isPresented: $showingAddGroup)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func groupRow(_ group: QuickLinksModel.LinkGroup) -> some View {
        let groupLinks = group.links
        let isExpanded = expandedGroupIDs.contains(group.id)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Button {
                    toggleGroup(group.id)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.42))
                            .rotationEffect(isExpanded ? .degrees(90) : .degrees(0))
                        Image(systemName: "folder.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.5))
                        Text(group.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                Text("\(groupLinks.count)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(Capsule().fill(.white.opacity(0.08)))
                Spacer()
                Button {
                    model.openGroup(group.id)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 10, weight: .medium))
                        Text("打开 \(groupLinks.count)")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(groupLinks.isEmpty ? 0.3 : 0.85))
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(Capsule().fill(.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .disabled(groupLinks.isEmpty)
                .onHover { inside in if inside && !groupLinks.isEmpty { NSCursor.pointingHand.push() } else { NSCursor.pop() } }

                Menu {
                    Button(isExpanded ? "收起分组" : "展开分组") { toggleGroup(group.id) }
                    Button("添加链接") {
                        expandedGroupIDs.insert(group.id)
                        addingLinkToGroupID = group.id
                    }
                    Button("重命名分组") { renamingGroupID = group.id }
                    Divider()
                    Button("删除分组", role: .destructive) { model.removeGroup(group.id) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.white.opacity(0.45))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .popover(isPresented: Binding(
                    get: { renamingGroupID == group.id },
                    set: { v in if !v { renamingGroupID = nil } }
                )) {
                    RenameGroupView(model: model, groupID: group.id, isPresented: Binding(
                        get: { renamingGroupID == group.id },
                        set: { v in if !v { renamingGroupID = nil } }
                    ))
                }
            }

            if isExpanded {
                if groupLinks.isEmpty {
                    Text("空分组，点下面加一条链接")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.3))
                        .padding(.leading, 28)
                } else {
                    ForEach(groupLinks) { link in
                        QuickLinkRow(
                            model: model, link: link, isCompact: true,
                            editingLinkID: $editingLinkID, dragging: $dragging, dragTargetId: $dragTargetId,
                            onOpen: { model.open(link) },
                            onSetBrowser: { model.setBrowser(inGroup: group.id, linkID: link.id, bundleID: $0) },
                            onToggleSmallWindow: { model.setSmallWindow(inGroup: group.id, linkID: link.id, enabled: !link.opensInSmallWindow) },
                            onDelete: { model.removeLink(fromGroup: group.id, linkID: link.id) },
                            onSave: { name, urlString, browserID, small in
                                model.updateLink(inGroup: group.id, linkID: link.id, name: name, urlString: urlString, browserBundleID: browserID, opensInSmallWindow: small)
                            },
                            onReorder: { fromID in
                                model.moveLink(inGroup: group.id, fromID: fromID, toID: link.id)
                            }
                        )
                    }
                }

                Button {
                    addingLinkToGroupID = group.id
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 11))
                        Text("添加")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.4))
                    .padding(.leading, 29)
                }
                .buttonStyle(.plain)
                .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
            }
        }
        .padding(.bottom, 4)
        .animation(Anim.micro, value: isExpanded)
        .popover(isPresented: Binding(
            get: { addingLinkToGroupID == group.id },
            set: { v in if !v { addingLinkToGroupID = nil } }
        )) {
            QuickLinkFormView(
                isPresented: Binding(
                    get: { addingLinkToGroupID == group.id },
                    set: { v in if !v { addingLinkToGroupID = nil } }
                ),
                title: "添加链接到「\(group.name)」",
                installedBrowsers: model.installedBrowsers(),
                onSave: { name, urlString, browserID, small in
                    model.addLink(toGroup: group.id, name: name, urlString: urlString, browserBundleID: browserID, opensInSmallWindow: small)
                }
            )
        }
    }

    private func toggleGroup(_ id: UUID) {
        if expandedGroupIDs.contains(id) {
            expandedGroupIDs.remove(id)
        } else {
            expandedGroupIDs.insert(id)
        }
    }
}

// 通用的"添加/编辑链接"表单 —— 通过 onSave 闭包决定写到哪份数据（平铺列表 or 某个分组），
// 不直接持有 QuickLinksModel 的写操作，方便"链接"和"分组" tab 复用同一个 UI。
struct QuickLinkFormView: View {
    @Binding var isPresented: Bool
    var title: String
    var installedBrowsers: [QuickLinksModel.BrowserOption]
    var onSave: (_ name: String, _ urlString: String, _ browserBundleID: String?, _ opensInSmallWindow: Bool) -> Void

    @State private var name: String
    @State private var urlString: String
    @State private var selectedBrowserID: String?
    @State private var opensInSmallWindow: Bool

    init(
        isPresented: Binding<Bool>,
        title: String,
        initialName: String = "",
        initialURLString: String = "",
        initialBrowserID: String? = nil,
        initialSmallWindow: Bool = false,
        installedBrowsers: [QuickLinksModel.BrowserOption],
        onSave: @escaping (_ name: String, _ urlString: String, _ browserBundleID: String?, _ opensInSmallWindow: Bool) -> Void
    ) {
        self._isPresented = isPresented
        self.title = title
        self.installedBrowsers = installedBrowsers
        self.onSave = onSave
        self._name = State(initialValue: initialName)
        self._urlString = State(initialValue: initialURLString)
        self._selectedBrowserID = State(initialValue: initialBrowserID)
        self._opensInSmallWindow = State(initialValue: initialSmallWindow)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))

            TextField("名称（可选）", text: $name)
                .textFieldStyle(.roundedBorder)
            TextField("网址，如 zhihu.com", text: $urlString)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)

            Picker("打开方式", selection: $selectedBrowserID) {
                Text("系统默认浏览器").tag(String?.none)
                ForEach(installedBrowsers) { browser in
                    Text(browser.name).tag(String?.some(browser.bundleID))
                }
            }

            Toggle("以小窗口打开", isOn: $opensInSmallWindow)
                .toggleStyle(.checkbox)

            HStack {
                Spacer()
                Button("取消") { isPresented = false }
                Button("保存", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(urlString.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    private func submit() {
        guard !urlString.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        onSave(name, urlString, selectedBrowserID, opensInSmallWindow)
        isPresented = false
    }
}

struct AddGroupView: View {
    struct LinkDraft: Identifiable {
        let id = UUID()
        var name: String = ""
        var urlString: String = ""
    }

    @ObservedObject var model: QuickLinksModel
    @Binding var isPresented: Bool
    @State private var groupName: String = ""
    @State private var linkDrafts: [LinkDraft] = [LinkDraft()]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("新建分组")
                .font(.system(size: 14, weight: .semibold))

            TextField("分组名称，如 Trading", text: $groupName)
                .textFieldStyle(.roundedBorder)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("组内链接（可选，之后也能加）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                ForEach($linkDrafts) { $draft in
                    HStack(spacing: 6) {
                        TextField("名称", text: $draft.name)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 76)
                        TextField("网址，如 tradingview.com", text: $draft.urlString)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            removeDraft(draft.id)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(linkDrafts.count <= 1)
                    }
                }

                Button {
                    linkDrafts.append(LinkDraft())
                } label: {
                    Label("添加一行", systemImage: "plus.circle.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
            }

            HStack {
                Spacer()
                Button("取消") { isPresented = false }
                Button("创建", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(groupName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func removeDraft(_ id: UUID) {
        guard linkDrafts.count > 1 else { return }
        linkDrafts.removeAll { $0.id == id }
    }

    private func submit() {
        guard let groupID = model.addGroup(name: groupName) else { return }
        for draft in linkDrafts {
            let url = draft.urlString.trimmingCharacters(in: .whitespaces)
            guard !url.isEmpty else { continue }
            model.addLink(toGroup: groupID, name: draft.name, urlString: url, browserBundleID: nil)
        }
        isPresented = false
    }
}

struct RenameGroupView: View {
    @ObservedObject var model: QuickLinksModel
    let groupID: UUID
    @Binding var isPresented: Bool
    @State private var name: String = ""
    @State private var didLoadInitialValue = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("重命名分组")
                .font(.system(size: 14, weight: .semibold))
            TextField("分组名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
            HStack {
                Spacer()
                Button("取消") { isPresented = false }
                Button("保存", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 240)
        .onAppear {
            guard !didLoadInitialValue else { return }
            didLoadInitialValue = true
            name = model.groups.first(where: { $0.id == groupID })?.name ?? ""
        }
    }

    private func submit() {
        model.renameGroup(groupID, to: name)
        isPresented = false
    }
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var model: NookModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("ynotch 设置")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Text("\(model.stagedFiles.count) 个暂存文件")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.12), in: Capsule())
            }

            GroupBox("显示") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("显示器", selection: $settings.displayModeRaw) {
                        Text("全部显示器").tag(DisplayMode.all.rawValue)
                        Text("只主屏").tag(DisplayMode.main.rawValue)
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("垂直位置")
                            Spacer()
                            Text("\(Int(settings.verticalOffset))")
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.verticalOffset, in: -30...30, step: 1)
                    }

                    Toggle("流动边框", isOn: $settings.flowBorderEnabled)

                    Picker("动画强度", selection: $settings.animationStrengthRaw) {
                        Text("关闭").tag(AnimationStrength.off.rawValue)
                        Text("轻柔").tag(AnimationStrength.gentle.rawValue)
                        Text("标准").tag(AnimationStrength.standard.rawValue)
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.vertical, 4)
            }

            GroupBox("暂存") {
                VStack(alignment: .leading, spacing: 12) {
                    Stepper("最大暂存数量：\(settings.maxItems)", value: $settings.maxItems, in: 1...48, step: 1)
                    Toggle("退出时清空暂存", isOn: $settings.clearOnQuit)
                    Button("立即清空全部") {
                        model.clearAll()
                    }
                    .disabled(model.stagedFiles.isEmpty)
                }
                .padding(.vertical, 4)
            }

            GroupBox("应用") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("开机启动", isOn: $settings.launchAtLogin)
                    Text("开启后每次开机自动启动 ynotch。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Spacer()

            HStack {
                Button("重置位置") {
                    settings.verticalOffset = 12
                }
                Spacer()
                Button("退出 ynotch", role: .destructive) {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: [.command])
            }
        }
        .padding(20)
        .frame(width: 430, height: 470)
        .background(.ultraThinMaterial)
    }
}

func videoThumbnail(for url: URL) -> NSImage? {
    let asset = AVURLAsset(url: url)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 220, height: 160)

    let time = CMTime(seconds: 1, preferredTimescale: 600)
    if let cgImage = try? generator.copyCGImage(at: time, actualTime: nil) {
        return NSImage(cgImage: cgImage, size: .zero)
    }

    if let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) {
        return NSImage(cgImage: cgImage, size: .zero)
    }

    return nil
}

// Drag ghost image for a staged file — mirrors what FilePreview shows in the tray (an actual
// photo/video-frame thumbnail) instead of a generic document icon, so what you see under the
// cursor while dragging matches what you were looking at in the tray.
func dragPreviewImage(for url: URL) -> NSImage {
    if let type = UTType(filenameExtension: url.pathExtension) {
        if type.conforms(to: .image), let image = NSImage(contentsOf: url) {
            return image
        }
        if (type.conforms(to: .movie) || type.conforms(to: .audiovisualContent)),
           let image = videoThumbnail(for: url) {
            return image
        }
    }
    return NSWorkspace.shared.icon(forFile: url.path)
}

// Whether the system (not this panel, which stays dark regardless) is currently in Dark Mode.
var isSystemInDarkMode: Bool {
    NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
}

// One-click system-wide Dark/Light Mode toggle, in place of digging into System Settings.
func toggleSystemAppearance() {
    let script = """
    tell application "System Events"
        tell appearance preferences
            set dark mode to not dark mode
        end tell
    end tell
    """
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        try? task.run()
    }
}

struct FilePreview: View {
    enum Kind {
        case image
        case movie
        case file
    }

    let url: URL
    let kind: Kind

    var body: some View {
        ZStack {
            previewContent

            if kind == .movie {
                Image(systemName: "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.black.opacity(0.46), in: Circle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var previewContent: some View {
        switch kind {
        case .image:
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                fallbackIcon
            }
        case .movie:
            if let image = videoThumbnail(for: url) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                fallbackIcon
            }
        case .file:
            fallbackIcon
        }
    }

    private var fallbackIcon: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
            .resizable()
            .scaledToFit()
            .padding(8)
    }
}

struct RoundIcon: View {
    let systemName: String
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
                Image(systemName: systemName)
                    .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.black.opacity(0.62))
                .frame(width: 38, height: 38)
                .background(.white.opacity(0.52), in: Circle())
                .overlay {
                    Circle().stroke(.white.opacity(0.62), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.10), radius: 10, y: 5)
        }
        .buttonStyle(.plain)
    }
}

struct LiquidPanelShape: View {
    @EnvironmentObject var settings: AppSettings
    let isActive: Bool

    var body: some View {
        if settings.flowBorderEnabled && isActive {
            TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { timeline in
                panel(angle: animatedAngle(for: timeline.date))
            }
        } else {
            panel(angle: .degrees(0))
        }
    }

    private func animatedAngle(for date: Date) -> Angle {
        let seconds = date.timeIntervalSinceReferenceDate
        return .degrees(seconds.truncatingRemainder(dividingBy: 3.2) / 3.2 * 360)
    }

    private func panel(angle: Angle) -> some View {
        DrawerPanelShape()
            .fill(Color.black.opacity(0.92))
            .overlay {
                LinearGradient(
                    colors: [
                        .white.opacity(0.055),
                        .clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .clipShape(DrawerPanelShape())
            }
            .overlay {
                DrawerPanelShape()
                    .stroke(.white.opacity(0.07), lineWidth: 0.6)
            }
            .overlay {
                DrawerPanelShape()
                    .stroke(
                        AngularGradient(
                            colors: panelBorderColors,
                            center: .center,
                            angle: angle
                        ),
                        lineWidth: 0.65
                    )
            }
            .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 8)
    }

    private var panelBorderColors: [Color] {
        if settings.flowBorderEnabled {
            return [
                .clear,
                .clear,
                .cyan.opacity(0.10),
                .blue.opacity(0.34),
                .white.opacity(0.18),
                .purple.opacity(0.38),
                .cyan.opacity(0.12),
                .clear,
                .clear
            ]
        }

        return [.white.opacity(0.05), .white.opacity(0.09), .white.opacity(0.07), .white.opacity(0.05)]
    }
}

guard SingleInstanceLock.acquire() else {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
