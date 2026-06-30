import AppKit
import AVFoundation
import AVKit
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
if lower.contains("neteasemusic") { activeBundleID = "com.netease.163music" }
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
    @Published var volume: Double = 0.5           // 0.0–1.0
    @Published var sources: [AudioSource] = []
    @Published var activeBundleID: String = ""
    @Published var selectedBundleID: String = ""  // user's chosen source
    @Published var lockedBundleID: String = UserDefaults.standard.string(forKey: "music.lockedBundleID") ?? "" {
        didSet { UserDefaults.standard.set(lockedBundleID, forKey: "music.lockedBundleID") }
    }

    private var timer: Timer?
    private var isSwitching = false  // prevents refresh during source switch

    var selectedSource: AudioSource? { sources.first { $0.bundleID == selectedBundleID } }
    var showLikeButton: Bool {
        let target = effectiveBundleID.isEmpty ? activeBundleID : effectiveBundleID
        if target == "com.apple.Music" { return isAppleFileTrack }
        return target == "com.netease.163music"
    }
    @Published var isAppleFileTrack: Bool = false

    var effectiveBundleID: String { lockedBundleID.isEmpty ? selectedBundleID : lockedBundleID }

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
        // 面板收起时 3 秒轮询一次，展开时 0.5 秒 — 节省电量
        let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let panelOpen = NSApp.windows.contains { $0.isVisible && $0.frame.height > 60 }
            if !panelOpen {
                if Int(Date().timeIntervalSince1970) % 3 != 0 { return }
            }
            self.refresh()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
    }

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
        queryAppleMusicSnapshot { [weak self] appleSnapshot in
            guard let self else { return }
            var didApplyMediaRemote = false

            if let appleSnapshot, appleSnapshot.isPlaying, self.prefersAppleMusic {
                self.applyNowPlaying(json: [:], appleSnapshot: appleSnapshot)
            }

            MediaRemote.getNowPlayingInfo { [weak self] json in
                didApplyMediaRemote = true
                self?.applyNowPlaying(json: json, appleSnapshot: appleSnapshot)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard !didApplyMediaRemote, let self else { return }
                self.applyNowPlaying(json: [:], appleSnapshot: appleSnapshot)
            }
        }
    }

    private func applyNowPlaying(json: [String: Any], appleSnapshot: AppleMusicSnapshot?) {
        updateSources(from: json)

        var newActive = json["activeBundleID"] as? String ?? ""
        var incomingTitle = json["title"] as? String ?? ""
        var incomingArtist = json["artist"] as? String ?? ""
        var incomingArtwork: NSImage?
        let mediaRemoteRate = json["rate"] as? Double ?? 0
        var incomingIsPlaying = mediaRemoteRate > 0 || (json["isPlaying"] as? Bool ?? false)

        if let b64 = json["artwork"] as? String, let data = Data(base64Encoded: b64) {
            incomingArtwork = NSImage(data: data)
        }

        // 暂停时也保留歌曲信息，只有 stopped 才清空
        if let appleSnapshot, prefersAppleMusic, !appleSnapshot.title.isEmpty {
            newActive = "com.apple.Music"
            incomingTitle = appleSnapshot.title
            incomingArtist = appleSnapshot.artist
            incomingIsPlaying = appleSnapshot.isPlaying
            if !appleSnapshot.artworkPath.isEmpty,
               let fileImage = NSImage(contentsOfFile: appleSnapshot.artworkPath) {
                incomingArtwork = fileImage
            }
        }

        activeBundleID = newActive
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
            isPlaying = false
            return
        }

        let trackChanged = incomingTitle != title || incomingArtist != artist
        title = incomingTitle
        artist = incomingArtist
        isPlaying = incomingIsPlaying

        if let img = incomingArtwork {
            artwork = img
            itunesFetchKey = "skip"  // 已有封面，阻止飞行中的 iTunes 请求覆盖
        } else if trackChanged {
            artwork = nil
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
            volume = snap.volume
        } else if let pos = json["position"] as? Double, let dur = json["duration"] as? Double {
            playbackPosition = pos
            trackDuration = dur
        }

        if selectedBundleID.isEmpty || !sources.contains(where: { $0.bundleID == selectedBundleID }) || newActive == "com.apple.Music" {
            selectedBundleID = newActive
        }

        let activeSource = effectiveBundleID.isEmpty ? activeBundleID : effectiveBundleID
        if activeSource == "com.netease.163music" || activeSource == "com.apple.Music" {
            if trackChanged { refreshLikeState() }
        } else {
            isLiked = false
        }

        refreshShuffleRepeatState()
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

        sources = Self.preferredSourceIDs.compactMap { byID[$0] }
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
            return stateName & "\t" & trackName & "\t" & artistName & "\t" & artPath & "\t" & (pos as text) & "\t" & (dur as text) & "\t" & (vol as text)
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
                    volume: parts.count >= 7 ? (Double(parts[6]) ?? 50) / 100.0 : 0.5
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
        let target = effectiveBundleID.isEmpty ? activeBundleID : effectiveBundleID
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
        let target = effectiveBundleID.isEmpty ? activeBundleID : effectiveBundleID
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
        let target = effectiveBundleID.isEmpty ? activeBundleID : effectiveBundleID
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
        let target = effectiveBundleID.isEmpty ? activeBundleID : effectiveBundleID
        if target == "com.apple.Music" {
            runOsascript("tell application \"Music\" to set player position to \(position)")
            playbackPosition = position
        }
    }

    func setVolume(_ v: Double) {
        let pct = Int(v * 100)
        runOsascript("set volume output volume \(pct)")
        volume = v
    }

    private func ensureActiveSource(then work: @escaping () -> Void) {
        let target = effectiveBundleID
        if !target.isEmpty && target != activeBundleID {
            MediaRemote.activateApp(bundleID: target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        } else {
            work()
        }
    }

    func togglePlayPause() {
        ensureActiveSource {
            MediaRemote.sendCommand(MediaRemote.cmdTogglePlayPause)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
        }
    }
    func nextTrack() {
        ensureActiveSource {
            MediaRemote.sendCommand(MediaRemote.cmdNextTrack)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.refresh() }
        }
    }
    func previousTrack() {
        ensureActiveSource {
            MediaRemote.sendCommand(MediaRemote.cmdPreviousTrack)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.refresh() }
        }
    }
    func toggleShuffle() {
        let target = effectiveBundleID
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
        let target = effectiveBundleID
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

enum NookTab { case files, music, pinned, recent }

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
    static let expandedWidth: CGFloat = 720
    static let expandedHeight: CGFloat = 272
    static let expandedContentWidth: CGFloat = 660
    static let expandedContentHeight: CGFloat = 254
    static let minExpandedScale: CGFloat = 0.84
    static let fullSizeScreenWidth: CGFloat = 1760
}

struct NookPanelMetrics: Equatable {
    let scale: CGFloat
    let topContentInset: CGFloat
    let rawContentHeight: CGFloat   // pre-scale frame height (grows with menu bar)
    let expandedWidth: CGFloat
    let expandedHeight: CGFloat
    let expandedContentWidth: CGFloat
    let expandedContentHeight: CGFloat

    static let standard = NookPanelMetrics(scale: 1, topContentInset: 16)

    init(scale: CGFloat, topContentInset: CGFloat) {
        self.scale = scale
        self.topContentInset = topContentInset
        let extraTop = max(0, topContentInset - 16)
        self.rawContentHeight = NookLayout.expandedContentHeight + extraTop
        self.expandedWidth = NookLayout.expandedWidth * scale
        self.expandedHeight = (NookLayout.expandedHeight + extraTop) * scale
        self.expandedContentWidth = NookLayout.expandedContentWidth * scale
        self.expandedContentHeight = (NookLayout.expandedContentHeight + extraTop) * scale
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
        let installedAppPath = "/Applications/ynotch.app"
        let programArguments: [String]
        if FileManager.default.fileExists(atPath: installedAppPath) {
            programArguments = ["/usr/bin/open", installedAppPath]
        } else {
            programArguments = [bundledExecPath]
        }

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
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["load", plistURL.path]
            try? p.run(); p.waitUntilExit()
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["unload", plistURL.path]
            try? p.run(); p.waitUntilExit()
            try? FileManager.default.removeItem(at: plistURL)
        }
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

// MARK: - NookModel

final class NookModel: ObservableObject {
    @Published var expandedPanelID: UUID?
    @Published var stagedFiles: [URL] = []
    @Published var pinnedPanelID: UUID?
    @Published var panelMetrics: [UUID: NookPanelMetrics] = [:]
    let settings: AppSettings
    let musicPlayer = MusicPlayerModel()
    let recentFiles = RecentFilesModel()
    let finderFavorites = FinderFavoritesModel()
    var resizeHandler: ((UUID, Bool) -> Void)?
    var makePanelKeyHandler: ((UUID) -> Void)?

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

    func setExpanded(_ expanded: Bool, for panelID: UUID) {
        if expanded {
            expandedPanelID = panelID
        } else if expandedPanelID == panelID {
            expandedPanelID = nil
        }
        resizeHandler?(panelID, isExpanded(panelID))
    }

    func togglePinned(for panelID: UUID) {
        if pinnedPanelID == panelID {
            pinnedPanelID = nil
        } else {
            pinnedPanelID = panelID
            expandedPanelID = panelID
        }
        resizeHandler?(panelID, isExpanded(panelID))
    }

    func collapse(_ panelID: UUID) {
        if pinnedPanelID == panelID {
            pinnedPanelID = nil
        }
        if expandedPanelID == panelID {
            expandedPanelID = nil
        }
        resizeHandler?(panelID, false)
    }

    func addFiles(urls: [URL], from panelID: UUID? = nil) {
        guard !urls.isEmpty else { return }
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
        stagedFiles.removeAll { $0 == url }
    }

    func clearAll() {
        stagedFiles.removeAll()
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
    private var hoverTimer: Timer?
    private var frameTimers: [UUID: Timer] = [:]
    private var collapseWork: [UUID: DispatchWorkItem] = [:]
    private var settingsWindow: NSWindow?
    private var manualRevealUntil: Date = .distantPast

    private func compactSizeForScreen(_ screen: NSScreen) -> NSSize {
        NSSize(width: NookLayout.compactWidth, height: NookLayout.compactHeight)
    }

    private func panelMetrics(for screen: NSScreen) -> NookPanelMetrics {
        let rawScale = screen.frame.width / NookLayout.fullSizeScreenWidth
        let scale = min(1, max(NookLayout.minExpandedScale, rawScale))
        // menuBarHeight = 菜单栏+刘海占用高度，确保 tab 栏显示在其下方
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        let topContentInset: CGFloat = screen.safeAreaInsets.top > 0
            ? max(16, menuBarHeight - CGFloat(NookLayout.topOverlap) + 6)
            : 8
        return NookPanelMetrics(scale: scale, topContentInset: topContentInset)
    }

    // Compact notch: attached to the physical top edge with only the bottom corners rounded.
    private func compactFrame(on screen: NSScreen) -> NSRect {
        let sf = screen.frame
        let totalW = NookLayout.compactTotalWidth
        return NSRect(
            x: sf.midX - totalW / 2,
            y: sf.maxY - NookLayout.compactHeight + NookLayout.topOverlap,
            width: totalW,
            height: NookLayout.compactHeight
        )
    }

    // Expanded panel: sits just below menu bar, centered
    private func expandedFrame(on screen: NSScreen) -> NSRect {
        let sf = screen.frame
        let metrics = panelMetrics(for: screen)
        return NSRect(
            x: sf.midX - metrics.expandedWidth / 2,
            y: sf.maxY - metrics.expandedHeight,
            width: metrics.expandedWidth,
            height: metrics.expandedHeight + NookLayout.topOverlap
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

    private func topAnchoredFrame(size: NSSize, on screen: NSScreen) -> NSRect {
        // kept for compatibility — routes to correct function
        if size.width <= NookLayout.compactWidth + 10 {
            return compactFrame(on: screen)
        }
        return expandedFrame(on: screen)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        createPanels()
        observeSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.revealMainPanel()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        revealMainPanel()
        return true
    }

    private func revealMainPanel() {
        guard let entry = panels.first, let screen = entry.screen else { return }
        manualRevealUntil = Date().addingTimeInterval(3)
        collapseWork[entry.id]?.cancel()
        collapseWork[entry.id] = nil
        NSApp.activate(ignoringOtherApps: true)
        entry.panel.orderFrontRegardless()
        model.setExpanded(true, for: entry.id)
        resizePanel(entry.panel, id: entry.id, to: expandedFrame(on: screen), on: screen, expanded: true, duration: 0.18)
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
            let frame = expanded ? self.expandedFrame(on: screen) : self.compactFrame(on: screen)
            let strength = self.settings.animationStrength
            let duration: TimeInterval
            switch strength {
            case .off:
                duration = 0
            case .gentle:
                duration = expanded ? 0.22 : 0.16
            case .standard:
                duration = expanded ? 0.31 : 0.21
            }
            self.resizePanel(entry.panel, id: panelID, to: frame, on: screen, expanded: expanded, duration: duration)
        }

        model.makePanelKeyHandler = { [weak self] panelID in
            guard let self,
                  let entry = self.panels.first(where: { $0.id == panelID }) else { return }
            NSApp.activate(ignoringOtherApps: true)
            entry.panel.makeKeyAndOrderFront(nil)
        }

        startHoverPolling()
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

    private func startHoverPolling() {
        hoverTimer?.invalidate()
        // 收起时 80ms 轮询，展开时 32ms — 大幅降低 CPU 占用
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.032, repeats: true) { [weak self] _ in
            guard let self else { return }
            // 所有面板都收起时降到 80ms 轮询节省电量
            let anyExpanded = self.model.expandedPanelID != nil
            if !anyExpanded {
                // 跳过 ~60% 的 tick，等效 ~80ms 间隔
                if Int(Date().timeIntervalSince1970 * 1000) % 3 != 0 { return }
            }
            let mouse = NSEvent.mouseLocation
            for entry in self.panels {
                guard let screen = entry.screen else { continue }

                let compactZone  = self.compactFrame(on: screen)
                let expandedZone = self.expandedFrame(on: screen).insetBy(dx: -20, dy: -16)

                let currentlyExpanded = self.model.isExpanded(entry.id)
                let inZone = currentlyExpanded
                    ? expandedZone.contains(mouse)
                    : compactZone.contains(mouse)
                let shouldExpand = self.model.isPinned(entry.id) || inZone

                if shouldExpand && !currentlyExpanded {
                    self.collapseWork[entry.id]?.cancel()
                    self.collapseWork[entry.id] = nil
                    self.model.setExpanded(true, for: entry.id)
                } else if !shouldExpand && currentlyExpanded {
                    if Date() < self.manualRevealUntil { return }
                    // 拖拽进行中，完全不收起
                    if DragState.shared.isDragging { return }
                    guard NSEvent.pressedMouseButtons == 0 else { return }
                    guard self.collapseWork[entry.id] == nil else { return }
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.collapseWork[entry.id] = nil
                        if DragState.shared.isDragging { return }
                        let m2 = NSEvent.mouseLocation
                        let zone = self.expandedFrame(on: screen).insetBy(dx: -20, dy: -16)
                        if !zone.contains(m2) && NSEvent.pressedMouseButtons == 0 {
                            self.model.setExpanded(false, for: entry.id)
                        }
                    }
                    self.collapseWork[entry.id] = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
                }
            }
        }
        if let t = hoverTimer { RunLoop.main.add(t, forMode: .common) }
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
            return expanded ? .easeInOut(duration: 0.22) : .easeInOut(duration: 0.16)
        case .standard:
            return expanded ? .easeInOut(duration: 0.31) : .easeInOut(duration: 0.21)
        }
    }

    static func contentReveal(expanded: Bool, strength: AnimationStrength) -> Animation? {
        switch strength {
        case .off:
            return nil
        case .gentle:
            return expanded ? .easeOut(duration: 0.13).delay(0.04) : .easeInOut(duration: 0.14)
        case .standard:
            return expanded ? .easeOut(duration: 0.17).delay(0.06) : .easeInOut(duration: 0.17)
        }
    }

    static func compact(expanded: Bool, strength: AnimationStrength) -> Animation? {
        switch strength {
        case .off:
            return nil
        case .gentle:
            return expanded ? .easeOut(duration: 0.055) : .easeInOut(duration: 0.13)
        case .standard:
            return expanded ? .easeOut(duration: 0.065) : .easeInOut(duration: 0.16)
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
            ExpandedNook(model: model, panelID: panelID)
                .opacity(isExpanded ? 1 : 0)
                .allowsHitTesting(isExpanded)
                .animation(Anim.contentReveal(expanded: isExpanded, strength: animationStrength), value: isExpanded)
                .onChange(of: isExpanded) { expanded in
                    if expanded { model.recentFiles.refreshRecent() }
                }

            CompactNook(model: model, panelID: panelID)
                .opacity(isExpanded ? 0 : 1)
                .allowsHitTesting(!isExpanded)
                .animation(Anim.compact(expanded: isExpanded, strength: animationStrength), value: isExpanded)
        }
        .frame(
            width: isExpanded ? metrics.expandedWidth : NookLayout.compactTotalWidth,
            height: isExpanded ? metrics.expandedHeight : NookLayout.compactHeight,
            alignment: .top
        )
        .onTapGesture {
            // 拖拽结束时不触发 tap 收起
            guard !DragState.shared.isDragging else { return }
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
    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(
            cornerRadii: .init(topLeading: 0, bottomLeading: 22, bottomTrailing: 22, topTrailing: 0),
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

    var body: some View {
        let s = NookLayout.compactShoulderSize
        ZStack(alignment: .top) {
            // Top strip — pixel-seals the screen edge across full panel width
            Rectangle()
                .fill(Color.black)
                .frame(height: 5)
                .frame(maxWidth: .infinity)

            // Left concave shoulder
            ShoulderArc(side: .left)
                .fill(Color.black)
                .frame(width: s, height: s)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Right concave shoulder
            ShoulderArc(side: .right)
                .fill(Color.black)
                .frame(width: s, height: s)
                .frame(maxWidth: .infinity, alignment: .trailing)

            // Notch body — centered, constrained to compactWidth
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
        .frame(maxWidth: .infinity)
        .frame(height: NookLayout.compactHeight)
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

struct MusicWaveIndicator: View {
    var isPlaying: Bool
    // 5 bars, each with its own frequency and phase offset
    private let bars: [(freq: Double, phase: Double)] = [
        (3.1, 0.0), (4.3, 1.1), (2.7, 2.3), (3.8, 0.7), (4.9, 1.8)
    ]
    var body: some View {
        TimelineView(.animation(minimumInterval: 1/60, paused: !isPlaying)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<bars.count, id: \.self) { i in
                    let b = bars[i]
                    let norm = sin(t * b.freq + b.phase) * 0.5 + 0.5  // 0…1
                    let h: CGFloat = isPlaying ? (2.5 + norm * 5.0) : 2.5  // 2.5–7.5px
                    Capsule()
                        .fill(i % 2 == 0 ? Color(red: 0.72, green: 0.45, blue: 1.0).opacity(0.9) : Color.white.opacity(0.85))
                        .frame(width: 1.8, height: h)
                        .animation(Anim.micro, value: isPlaying)
                }
            }
        }
        .frame(height: 8)  // hard cap — notch is 12px, safe margin
    }
}

struct CompactGlassCapsule: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        TimelineView(.animation) { timeline in
            let seconds = timeline.date.timeIntervalSinceReferenceDate
            let angle = settings.flowBorderEnabled
                ? Angle.degrees(seconds.truncatingRemainder(dividingBy: 3.2) / 3.2 * 360)
                : .degrees(0)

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
                        case .recent: return (tabW + tabGap) * 3
                        }
                    }())
                    .animation(Anim.micro, value: activeTab)

                HStack(spacing: tabGap) {
                    tabButton(icon: "tray.and.arrow.down", label: "文件", tab: .files)
                    tabButton(icon: "music.note", label: "音乐", tab: .music)
                    tabButton(icon: "star.fill", label: "收藏", tab: .pinned)
                    tabButton(icon: "clock", label: "最近", tab: .recent)
                    Spacer()
                }
            }

            if activeTab == .files {
                DropShelf(model: model, panelID: panelID)
            } else if activeTab == .music {
                MusicPlayerView(player: model.musicPlayer)
            } else if activeTab == .pinned {
                PinnedView(favModel: model.finderFavorites)
            } else {
                RecentView(model: model.recentFiles)
            }

            Divider().background(.white.opacity(0.08))
            SystemStatsBar()
        }
        .padding(.horizontal, 20)
        .padding(.top, metrics.topContentInset)
        .padding(.bottom, 10)
        .frame(width: NookLayout.expandedContentWidth, height: metrics.rawContentHeight)
        .clipped()
        .background {
            LiquidPanelShape()
                .environmentObject(model.settings)
        }
        .scaleEffect(metrics.scale, anchor: .top)
        .frame(width: metrics.expandedContentWidth, height: metrics.expandedContentHeight)
        .onAppear { model.recentFiles.refreshRecent() }
        .onChange(of: activeTab) { tab in
            if tab == .recent { model.recentFiles.refreshRecent() }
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
        HStack(alignment: .center, spacing: 16) {
            albumArtView
                .onTapGesture {
                    let bid = player.effectiveBundleID
                    if !bid.isEmpty { MediaRemote.activateApp(bundleID: bid) }
                }
                .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(player.title.isEmpty ? "未在播放" : player.title)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(player.artist.isEmpty
                             ? (player.title.isEmpty ? "打开音乐 App 开始播放" : "—")
                             : player.artist)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(player.title.isEmpty ? 0.28 : 0.44))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    if player.showLikeButton {
                        Button { player.toggleLike() } label: {
                            Image(systemName: player.isLiked ? "heart.fill" : "heart")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(player.isLiked ? Color.red : .white.opacity(0.42))
                                .frame(width: 26, height: 26)
                                .background(.white.opacity(0.055), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                    }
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

                Spacer()

                PlaybackControlTray(player: player, accent: accent)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.06), .white.opacity(0.035)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(.white.opacity(0.11), lineWidth: 0.7)
                }
        }
        .onChange(of: player.artwork) { img in
            withAnimation(.easeInOut(duration: 0.6)) {
                accent = img?.dominantColor() ?? defaultAccent
            }
        }
    }

    @ViewBuilder
    private var albumArtView: some View {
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
                .frame(width: 118, height: 118)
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
            .frame(width: 92, height: 92)
            .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
            .blur(radius: 18)
            .opacity(player.isPlaying ? 0.54 : 0.34)
            .offset(y: 9)
            .scaleEffect(player.isPlaying && artPulse ? 1.18 : 1.08)

            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.black.opacity(0.24))
                .frame(width: 88, height: 18)
                .blur(radius: 10)
                .offset(y: 48)

            Group {
                if let img = player.artwork {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    AlbumPlaceholder(isIdle: player.title.isEmpty)
                }
            }
            .frame(width: 88, height: 88)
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
        .frame(width: 108, height: 104)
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

    var body: some View {
        HStack(spacing: 0) {
            VolumeBtn(volume: player.volume) { player.setVolume($0) }
            Spacer()
            SmallBtn(systemName: "shuffle", tint: player.isShuffle ? accent : nil) { player.toggleShuffle() }
            Spacer()
            SmallBtn(systemName: "backward.fill") { player.previousTrack() }
            Spacer()
            PlayBtn(isPlaying: player.isPlaying, accent: accent) { player.togglePlayPause() }
            Spacer()
            SmallBtn(systemName: "forward.fill") { player.nextTrack() }
            Spacer()
            SmallBtn(systemName: player.repeatMode == 1 ? "repeat.1" : "repeat", tint: player.repeatMode > 0 ? accent : nil) { player.toggleRepeat() }
        }
        .frame(height: 38)
        .padding(.horizontal, 4)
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
                .frame(width: 24, height: 24)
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
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { tl in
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

struct VolumeBtn: View {
    let volume: Double
    let onSet: (Double) -> Void
    @State private var expanded = false

    private var icon: String {
        if volume <= 0 { return "speaker.slash.fill" }
        if volume < 0.4 { return "speaker.fill" }
        if volume < 0.7 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(Anim.micro) { expanded.toggle() }
            } label: {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(expanded ? .white : .white.opacity(0.55))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
            if expanded {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.10)).frame(height: 2.5)
                        Capsule().fill(.white.opacity(0.52))
                            .frame(width: geo.size.width * volume, height: 2.5)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                        onSet(max(0, min(1, v.location.x / geo.size.width)))
                    })
                }
                .frame(width: 54, height: 18)
                .transition(.opacity.combined(with: .move(edge: .leading)))
            }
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

    func toggle(urls: [URL], at index: Int) {
        if let p = process, p.isRunning { p.terminate(); process = nil; return }
        if let w = previewWindow {
            (w.contentView as? AVPlayerView)?.player?.pause()
            previewWindow = nil
            w.orderOut(nil)  // hide without triggering app-terminate logic
            return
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                    Text("文件暂存")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
                Spacer()
                ZStack {
                    Capsule()
                        .fill(model.stagedFiles.isEmpty ? .white.opacity(0.12) : Color.purple.opacity(0.5))
                    Text("\(model.stagedFiles.count)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(model.stagedFiles.isEmpty ? .white.opacity(0.55) : .white)
                }
                .frame(width: 30, height: 20)
            }
            .padding(.bottom, 10)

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
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.stagedFiles, id: \.self) { url in
                            FilePill(model: model, url: url, isSelected: selectedFile == url) {
                                if selectedFile == url {
                                    selectedFile = nil
                                } else {
                                    selectedFile = url
                                    model.makePanelKeyHandler?(panelID)
                                }
                            }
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
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 49,
                      let sel = self.selectedFile,
                      self.model.expandedPanelID != nil else { return event }
                let idx = self.model.stagedFiles.firstIndex(of: sel) ?? 0
                // Defer to next run loop — calling window.close() inside a key event handler is unsafe
                DispatchQueue.main.async {
                    QuickLookController.shared.toggle(urls: self.model.stagedFiles, at: idx)
                }
                return nil  // consume — Finder 收不到
            }
        }
        .onDisappear {
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        }
    }
}

struct FilePill: View {
    @ObservedObject var model: NookModel
    let url: URL
    let isSelected: Bool
    let onTap: () -> Void
    private var isImage: Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }
    private var isMovie: Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .audiovisualContent)
    }

    var body: some View {
        Button {
            onTap()
        } label: {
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

                Text(url.lastPathComponent)
                    .lineLimit(1)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 66)
            }
            .animation(Anim.micro, value: isSelected)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.85))
        .onDrag {
            fileDragProvider(for: url)
        }
        .contextMenu {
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
            Divider()
            Button("从暂存中移除") {
                model.remove(url)
            }
            Button("清空全部") {
                model.clearAll()
            }
        }
    }

    private func fileDragProvider(for url: URL) -> NSItemProvider {
        let provider = NSItemProvider()
        let fileURLData = url.absoluteString.data(using: .utf8) ?? Data()

        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.fileURL.identifier,
            visibility: .all
        ) { completion in
            completion(fileURLData, nil)
            return nil
        }

        provider.registerFileRepresentation(
            forTypeIdentifier: contentTypeIdentifier(for: url),
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(url, true, nil)
            return nil
        }

        provider.suggestedName = url.lastPathComponent
        return provider
    }

    private func contentTypeIdentifier(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.data.identifier
    }
}

struct PanelContextMenu: View {
    @ObservedObject var model: NookModel
    let panelID: UUID

    var body: some View {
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

    init() { refresh(); startTimer() }

    var isVisible = false {
        didSet { if isVisible && oldValue == false { refresh() } }
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard self?.isVisible == true else { return }
            self?.refresh()
        }
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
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
    @StateObject private var stats = SystemStatsModel()

    var body: some View {
        HStack(spacing: 0) {
            let _ = { stats.isVisible = true }()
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
            Spacer()
        }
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

    private func videoThumbnail(for url: URL) -> NSImage? {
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

    var body: some View {
        TimelineView(.animation) { timeline in
            let seconds = timeline.date.timeIntervalSinceReferenceDate
            let angle = settings.flowBorderEnabled
                ? Angle.degrees(seconds.truncatingRemainder(dividingBy: 3.2) / 3.2 * 360)
                : .degrees(0)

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

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
