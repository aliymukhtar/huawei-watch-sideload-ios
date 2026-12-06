import AVFoundation
import MediaPlayer
import SwiftUI

// Apple Music controller for Huawei watches:
// - Drives the watch's built-in Music screen (service 0x25) via WatchFeature.ownsMusicScreen
// - Uses MediaPlayer (MPMediaLibrary + MPMusicPlayerController.systemMusicPlayer), which works
//   with both free and paid Apple IDs using only NSAppleMusicUsageDescription (no paid MusicKit entitlement needed)
// - Exposes P2P (0x34) message handlers for watch-side playlist/track browsing once a watch app is installed
@MainActor
final class AppleMusicFeature: NSObject, WatchFeature, ObservableObject {
    private weak var host: WatchFeatureHost?
    private let player = MPMusicPlayerController.systemMusicPlayer

    // Ready for future unified watch app package (also handles any package sending "music_*" messages)
    var watchPackages: [String] { [] }
    var ownsMusicScreen: Bool { true }

    @Published private(set) var authStatus: MPMediaLibraryAuthorizationStatus = MPMediaLibrary.authorizationStatus()
    @Published private(set) var playlists: [MPMediaPlaylist] = []
    @Published private(set) var nowPlayingTitle: String = "Not Playing"
    @Published private(set) var nowPlayingArtist: String = "Apple Music"
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var shuffleEnabled: Bool = false
    @Published private(set) var repeatMode: MPMusicRepeatMode = .none
    @Published private(set) var volumePercent: Int = 50

    private var observers: [NSObjectProtocol] = []
    private var volumeObservation: NSKeyValueObservation?
    private lazy var volumeView: MPVolumeView = {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.isHidden = true
        return view
    }()

    override init() {
        super.init()
        setupObservers()
        refreshState()
        if authStatus == .authorized {
            loadPlaylists()
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        volumeObservation?.invalidate()
    }

    func attach(to host: WatchFeatureHost) {
        self.host = host
    }

    func watchPaired() {
        refreshState()
        pushNowPlayingToWatch()
    }

    func connectionLost() {}

    func musicScreenOpened() {
        refreshState()
        pushNowPlayingToWatch()
    }

    func musicButton(_ button: MusicControl.Button?, volume: Int?) {
        if let volume {
            let clamped = max(0, min(15, volume))
            setSystemVolume(Float(clamped) / 15.0)
            volumePercent = clamped * 100 / 15
            pushNowPlayingToWatch()
            return
        }
        guard let button else { return }
        switch button {
        case .play:
            player.play()
        case .pause:
            player.pause()
        case .next:
            player.skipToNextItem()
        case .previous:
            player.skipToPreviousItem()
        case .volumeUp:
            adjustVolume(by: 1.0 / 15.0)
        case .volumeDown:
            adjustVolume(by: -1.0 / 15.0)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            self.refreshState()
            self.pushNowPlayingToWatch()
        }
    }

    // P2P (0x34) handler for watch-side Apple Music playlist & track browser
    func handle(_ message: [String: Any], from package: String) async -> Bool {
        guard let type = message["t"] as? String, type.hasPrefix("music_") else { return false }
        guard let bridge = host?.bridge(for: package) else { return true }

        switch type {
        case "music_status":
            refreshState()
            bridge.send([
                "t": "music_status",
                "title": nowPlayingTitle,
                "artist": nowPlayingArtist,
                "playing": isPlaying,
                "vol": volumePercent,
                "shuffle": shuffleEnabled,
                "repeat": repeatMode.rawValue
            ])
            return true

        case "music_playlists":
            if authStatus == .authorized && playlists.isEmpty { loadPlaylists() }
            let offset = message["offset"] as? Int ?? 0
            let limit = min(10, message["limit"] as? Int ?? 8)
            let slice = Array(playlists.dropFirst(offset).prefix(limit))
            let items: [[String: Any]] = slice.enumerated().map { idx, pl in
                [
                    "i": offset + idx,
                    "n": String((pl.name ?? "Playlist").prefix(28)),
                    "c": pl.count
                ]
            }
            bridge.send([
                "t": "music_playlists",
                "total": playlists.count,
                "offset": offset,
                "items": items
            ])
            return true

        case "music_play_playlist":
            if let index = message["i"] as? Int, playlists.indices.contains(index) {
                playPlaylist(playlists[index])
                bridge.send(["t": "music_ack", "ok": true, "n": playlists[index].name ?? "Playlist"])
            } else {
                bridge.send(["t": "music_ack", "ok": false])
            }
            return true

        case "music_cmd":
            if let cmd = message["cmd"] as? String {
                switch cmd {
                case "play": player.play()
                case "pause": player.pause()
                case "toggle": isPlaying ? player.pause() : player.play()
                case "next": player.skipToNextItem()
                case "prev": player.skipToPreviousItem()
                case "shuffle": toggleShuffle()
                case "repeat": cycleRepeat()
                default: break
                }
                try? await Task.sleep(for: .milliseconds(200))
                refreshState()
                pushNowPlayingToWatch()
            }
            return true

        default:
            return false
        }
    }

    func requestAuthorization() {
        MPMediaLibrary.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.authStatus = status
                if status == .authorized {
                    self.loadPlaylists()
                    self.host?.log(.success, "Apple Music library authorized (\(self.playlists.count) playlists)")
                } else {
                    self.host?.log(.error, "Apple Music library authorization denied (\(status.rawValue))")
                }
            }
        }
    }

    func loadPlaylists() {
        let query = MPMediaQuery.playlists()
        let found = (query.collections as? [MPMediaPlaylist]) ?? []
        playlists = found.filter { $0.count > 0 }
    }

    func playPlaylist(_ playlist: MPMediaPlaylist) {
        player.setQueue(with: playlist)
        player.play()
        host?.log(.info, "Apple Music: playing playlist '\(playlist.name ?? "Playlist")'")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            self.refreshState()
            self.pushNowPlayingToWatch()
        }
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
        } else {
            player.play()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            self.refreshState()
            self.pushNowPlayingToWatch()
        }
    }

    func nextTrack() {
        player.skipToNextItem()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            self.refreshState()
            self.pushNowPlayingToWatch()
        }
    }

    func previousTrack() {
        player.skipToPreviousItem()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            self.refreshState()
            self.pushNowPlayingToWatch()
        }
    }

    func toggleShuffle() {
        player.shuffleMode = (player.shuffleMode == .off) ? .songs : .off
        refreshState()
    }

    func cycleRepeat() {
        switch player.repeatMode {
        case .none, .default: player.repeatMode = .all
        case .all: player.repeatMode = .one
        case .one: player.repeatMode = .none
        @unknown default: player.repeatMode = .none
        }
        refreshState()
    }

    func pushNowPlayingToWatch() {
        guard let host, host.isPaired else { return }
        host.showOnMusicScreen(top: nowPlayingArtist, main: nowPlayingTitle, playing: isPlaying, volumePercent: volumePercent)
    }

    func refreshState() {
        if let item = player.nowPlayingItem {
            nowPlayingTitle = item.title ?? "Unknown Track"
            nowPlayingArtist = item.artist ?? item.albumTitle ?? "Apple Music"
        } else {
            nowPlayingTitle = "Not Playing"
            nowPlayingArtist = "Apple Music"
        }
        isPlaying = (player.playbackState == .playing)
        shuffleEnabled = (player.shuffleMode != .off && player.shuffleMode != .default)
        repeatMode = player.repeatMode
        volumePercent = Int((AVAudioSession.sharedInstance().outputVolume * 100).rounded())
    }

    private func setupObservers() {
        player.beginGeneratingPlaybackNotifications()
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            .MPMusicPlayerControllerNowPlayingItemDidChange,
            .MPMusicPlayerControllerPlaybackStateDidChange
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshState()
                    self?.pushNowPlayingToWatch()
                }
            }
            observers.append(obs)
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(true, options: [])
        volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let vol = change.newValue else { return }
            Task { @MainActor in
                self?.volumePercent = Int((vol * 100).rounded())
                self?.pushNowPlayingToWatch()
            }
        }
    }

    private func adjustVolume(by delta: Float) {
        let current = AVAudioSession.sharedInstance().outputVolume
        setSystemVolume(max(0, min(1, current + delta)))
    }

    private func setSystemVolume(_ value: Float) {
        if let slider = volumeView.subviews.first(where: { $0 is UISlider }) as? UISlider {
            slider.value = value
        }
    }

    func sections() -> AnyView {
        AnyView(AppleMusicSectionView(feature: self))
    }
}

private struct AppleMusicSectionView: View {
    @ObservedObject var feature: AppleMusicFeature

    var body: some View {
        Section("Apple Music Controller") {
            VStack(alignment: .leading, spacing: 4) {
                Text(feature.nowPlayingTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text(feature.nowPlayingArtist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 16) {
                Button { feature.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                }
                .buttonStyle(.bordered)

                Button { feature.togglePlayPause() } label: {
                    Image(systemName: feature.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)

                Button { feature.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                }
                .buttonStyle(.bordered)

                Spacer()

                Button { feature.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .foregroundStyle(feature.shuffleEnabled ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)

                Button { feature.cycleRepeat() } label: {
                    Image(systemName: feature.repeatMode == .one ? "repeat.1" : "repeat")
                        .foregroundStyle(feature.repeatMode == .none ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
            }

            Button("Sync Now Playing to Watch") {
                feature.refreshState()
                feature.pushNowPlayingToWatch()
            }

            if feature.authStatus != .authorized {
                Button("Authorize Apple Music Library") {
                    feature.requestAuthorization()
                }
            } else {
                HStack {
                    Text("Playlists (\(feature.playlists.count))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { feature.loadPlaylists() }
                        .font(.caption)
                }
                ForEach(feature.playlists.prefix(15), id: \.persistentID) { playlist in
                    Button {
                        feature.playPlaylist(playlist)
                    } label: {
                        HStack {
                            Text(playlist.name ?? "Playlist")
                                .lineLimit(1)
                            Spacer()
                            Text("\(playlist.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
