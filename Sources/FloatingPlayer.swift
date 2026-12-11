//
//  FloatingPlayer.swift
//  VideoSnifferBrowser
//
//  悬浮窗自定义播放器（v1.5.0）：自定义播放器打开时，地址栏胶囊右侧出现
//  播放按钮，点一下（或直接点网页视频）视频以悬浮窗形式弹出播放；
//  播放器挂在 BrowserViewModel 上、不绑标签，切换页面/标签都继续播，
//  点左上角 × 关闭。悬浮窗可拖动，控件：上方 下载/画中画/投屏/播放速度，
//  下方左 暂停/播放、中间进度条、右 全屏；点视频中间显示/隐藏控件，
//  3 秒不操作自动隐藏。
//
//  限制（如实说明）：DRM/加密流播不了；投屏（AirPlay）取决于同一网络下
//  有没有可用设备；画中画小窗能否切后台持续出声取决于宿主授予的
//  backgroundAudio 能力与宿主音频会话（与菜单里的网页画中画同理）。
//

import SwiftUI
import Foundation
import UIKit
import AVKit
import AVFoundation

// MARK: - 控制器（挂在 ViewModel 上，跨页面/标签持续播放）

@MainActor
final class FloatingPlayerController: NSObject, ObservableObject {

    /// 悬浮窗是否在显示（关闭后 false，播放停止）。
    @Published private(set) var isActive = false
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    /// 当前播放速度（0.5/0.75/1.0/1.25/1.5/2.0）。
    @Published private(set) var rate: Float = 1.0
    /// 窗内短提示（如“已加入下载”），几秒后自动消失。
    @Published var toastMessage: String?
    /// 拖动位置（相对默认锚点的偏移；切标签不重置，窗还在原地）。
    @Published var offset: CGSize = .zero

    /// 播放器本体（复用同一个实例换 item，图层/画中画控制器不失效）。
    private(set) var player: AVPlayer?
    private var request: CustomPlayerRequest?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var pipController: AVPictureInPictureController?
    private var toastTask: Task<Void, Never>?

    /// 悬浮窗的 AVPlayerLayer（视图创建后回填，画中画要用）。
    weak var playerLayer: AVPlayerLayer?

    // MARK: 播放控制

    /// 开始播放一个视频（已有悬浮窗在播则直接换掉当前视频）。
    func play(request: CustomPlayerRequest) {
        self.request = request
        var headers: [String: String] = [:]
        if let referer = request.referer {
            headers["Referer"] = referer
        }
        if let cookieHeader = request.cookieHeader {
            headers["Cookie"] = cookieHeader
        }
        if let userAgent = request.userAgent {
            headers["User-Agent"] = userAgent
        }
        // AVURLAssetHTTPHeaderFieldsKey 在 SDK 里没有公开的 Swift 常量，
        // 只能用字符串字面量（AVFoundation 按名字读这个 key）。
        let asset = AVURLAsset(
            url: request.url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
        )
        let item = AVPlayerItem(asset: asset)
        let player = ensurePlayer()
        player.replaceCurrentItem(with: item)
        player.defaultRate = rate
        currentTime = 0
        duration = 0
        isActive = true
        player.play()
        isPlaying = true
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let target = max(0, seconds)
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
            toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)
        )
        currentTime = target
    }

    /// 改播放速度。暂停时只记 defaultRate，不会把视频带起来播；
    /// 播放中立即生效（play() 也按 defaultRate 恢复速度）。
    func setRate(_ newRate: Float) {
        rate = newRate
        guard let player else { return }
        player.defaultRate = newRate
        if isPlaying {
            player.rate = newRate
        }
    }

    /// 关闭悬浮窗：停播、清 item、关画中画。
    func close() {
        if let pipController, pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        isPlaying = false
        isActive = false
        request = nil
        currentTime = 0
        duration = 0
        toastMessage = nil
    }

    // MARK: 窗内功能按钮

    /// 下载当前视频（走既有 DownloadManager，带页面标题/Referer/Cookie）。
    func downloadCurrent() {
        guard let request else { return }
        let video = Sniffer.detectByURL(
            request.url,
            page: request.sourcePage,
            pageTitle: request.title
        ) ?? SniffedVideo(
            url: request.url,
            kind: request.url.pathExtension.lowercased() == "m3u8" ? .m3u8 : .other,
            mimeType: nil,
            sourcePage: request.sourcePage,
            foundAt: Date(),
            sizeHint: nil,
            pageTitle: request.title,
            displayTitle: request.title.isEmpty ? nil : request.title
        )
        DownloadManager.shared.download(
            video,
            pageTitle: request.title,
            referer: request.sourcePage,
            cookies: request.cookies
        )
        showToast("已加入下载，可在“文件”里看进度")
    }

    /// 画中画：把悬浮窗视频切到系统小窗。
    func startPictureInPicture() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let playerLayer else {
            showToast("当前环境不支持画中画")
            return
        }
        if pipController == nil || pipController?.playerLayer !== playerLayer {
            pipController = AVPictureInPictureController(playerLayer: playerLayer)
        }
        guard let pipController else {
            showToast("画中画启动失败")
            return
        }
        if !pipController.isPictureInPictureActive {
            pipController.startPictureInPicture()
        }
    }

    private func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    // MARK: 内部

    private func ensurePlayer() -> AVPlayer {
        if let player { return player }
        let player = AVPlayer()
        player.allowsExternalPlayback = true // 投屏（AirPlay）
        self.player = player

        // 进度/时长刷新（0.5 秒一次，够进度条用）。
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.currentTime = time.seconds.isFinite ? max(0, time.seconds) : 0
                if let itemDuration = self.player?.currentItem?.duration.seconds,
                   itemDuration.isFinite, itemDuration > 0 {
                    self.duration = itemDuration
                }
            }
        }
        // 播放状态同步（全屏/画中画里暂停了，窗内按钮图标也要跟上）。
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.isPlaying = playing
            }
        }
        // 播完停在最后一帧，按钮变回播放。
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self, self.isActive,
                      let item = notification.object as? AVPlayerItem,
                      item === self.player?.currentItem else { return }
                self.isPlaying = false
                if self.duration > 0 { self.currentTime = self.duration }
            }
        }
        return player
    }
}

// MARK: - 悬浮窗视图（根视图 overlay，切页面/标签都在）

struct FloatingPlayerView: View {
    @ObservedObject var controller: FloatingPlayerController

    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var dragStartOffset: CGSize?
    @State private var showFullscreen = false

    private static let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        GeometryReader { geo in
            if controller.isActive {
                let width = min(geo.size.width * 0.72, 520)
                let height = width * 9 / 16
                playerWindow
                    .frame(width: width, height: height)
                    .position(
                        x: geo.size.width / 2 + controller.offset.width,
                        y: geo.size.height * 0.32 + controller.offset.height
                    )
                    .gesture(dragGesture(in: geo.size))
            }
        }
        .fullScreenCover(isPresented: $showFullscreen, onDismiss: {
            // 全屏回来控件先显示，3 秒后照常自动隐藏。
            showControlsAndScheduleHide()
        }) {
            ZStack(alignment: .topLeading) {
                FullscreenPlayerView(player: controller.player)
                    .ignoresSafeArea()
                Button(action: { showFullscreen = false }) {
                    Image(systemName: "xmark")
                        .font(.headline.bold())
                        .foregroundColor(.white)
                        .padding(10)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Circle())
                }
                .padding(.leading, 16)
                .padding(.top, 8)
                .accessibilityLabel("退出全屏")
            }
            .background(Color.black.ignoresSafeArea())
        }
        .onChange(of: controller.isActive) { active in
            if active {
                showControlsAndScheduleHide()
            } else {
                hideTask?.cancel()
            }
        }
    }

    // MARK: 窗体

    private var playerWindow: some View {
        ZStack {
            PlayerLayerView(player: controller.player) { layer in
                controller.playerLayer = layer
            }
            // 点视频中间显示/隐藏控件（控件层在上面，按钮区域不穿透到这里）。
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { toggleControls() }

            if controlsVisible {
                controlsOverlay
                    .transition(.opacity)
            }

            if let toast = controller.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Capsule())
                        .padding(.bottom, 44)
                }
                .allowsHitTesting(false)
            }
        }
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 14, x: 0, y: 6)
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
    }

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            // 上方：左关闭；右 下载 / 画中画 / 投屏 / 播放速度
            HStack(spacing: 18) {
                controlButton("xmark", label: "关闭悬浮窗") {
                    controller.close()
                }
                Spacer()
                controlButton("arrow.down.to.line", label: "下载视频") {
                    controller.downloadCurrent()
                }
                controlButton("pip.enter", label: "画中画") {
                    controller.startPictureInPicture()
                }
                RoutePickerView()
                    .frame(width: 26, height: 26)
                    .accessibilityLabel("投屏")
                speedMenu
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                LinearGradient(
                    colors: [Color.black.opacity(0.55), Color.clear],
                    startPoint: .top, endPoint: .bottom
                )
            )

            Spacer()

            // 下方：左暂停/播放，中间进度条+时间，右全屏
            HStack(spacing: 10) {
                controlButton(controller.isPlaying ? "pause.fill" : "play.fill",
                              label: controller.isPlaying ? "暂停" : "播放") {
                    controller.togglePlayPause()
                }
                Text(timeText(isScrubbing ? scrubValue : controller.currentTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white)
                Slider(
                    value: Binding(
                        get: { isScrubbing ? scrubValue : min(controller.currentTime, max(controller.duration, 1)) },
                        set: { scrubValue = $0 }
                    ),
                    in: 0...max(controller.duration, 1)
                ) { editing in
                    if editing {
                        isScrubbing = true
                        scrubValue = controller.currentTime
                        hideTask?.cancel() // 拖进度时不隐藏控件
                    } else {
                        isScrubbing = false
                        controller.seek(to: scrubValue)
                        scheduleHide()
                    }
                }
                .tint(.white)
                Text(controller.duration > 0 ? timeText(controller.duration) : "--:--")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white)
                controlButton("arrow.up.left.and.arrow.down.right", label: "全屏") {
                    showFullscreen = true
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.55)],
                    startPoint: .top, endPoint: .bottom
                )
            )
        }
    }

    private func controlButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: {
            action()
            scheduleHide()
        }) {
            Image(systemName: systemImage)
                .font(.body.bold())
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private var speedMenu: some View {
        Menu {
            ForEach(Self.speeds, id: \.self) { speed in
                Button(action: {
                    controller.setRate(speed)
                    scheduleHide()
                }) {
                    if speed == controller.rate {
                        Label(speedText(speed) + "X", systemImage: "checkmark")
                    } else {
                        Text(speedText(speed) + "X")
                    }
                }
            }
        } label: {
            Text(speedText(controller.rate) + "X")
                .font(.caption.bold())
                .foregroundColor(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.white.opacity(0.8), lineWidth: 1)
                )
        }
        .accessibilityLabel("播放速度")
    }

    // MARK: 控件显隐（点中间切换；3 秒不操作自动隐藏）

    private func toggleControls() {
        if controlsVisible {
            hideTask?.cancel()
            controlsVisible = false
        } else {
            showControlsAndScheduleHide()
        }
    }

    private func showControlsAndScheduleHide() {
        controlsVisible = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, !isScrubbing else { return }
            controlsVisible = false
        }
    }

    // MARK: 拖动移位（钳在屏幕内大半个窗可见）

    private func dragGesture(in containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                if dragStartOffset == nil {
                    dragStartOffset = controller.offset
                }
                guard let start = dragStartOffset else { return }
                let rawX = start.width + value.translation.width
                let rawY = start.height + value.translation.height
                // 窗中心默认在 (宽/2, 高*0.32)；偏移钳制保证窗不被拖出屏幕找不回。
                let minX = -containerSize.width / 2 + 70
                let maxX = containerSize.width / 2 - 70
                let minY = -containerSize.height * 0.32 + 70
                let maxY = containerSize.height * 0.68 - 70
                controller.offset = CGSize(
                    width: min(max(rawX, minX), maxX),
                    height: min(max(rawY, minY), maxY)
                )
            }
            .onEnded { _ in
                dragStartOffset = nil
                scheduleHide()
            }
    }

    // MARK: 文案

    private func timeText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func speedText(_ speed: Float) -> String {
        speed == 1.0 ? "1.0" : String(format: "%g", speed)
    }
}

// MARK: - UIKit 桥接（播放图层 / 投屏按钮 / 全屏播放器）

/// AVPlayerLayer 宿主视图。
private final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer?
    let onLayer: (AVPlayerLayer) -> Void

    func makeUIView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = player
        onLayer(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        onLayer(uiView.playerLayer)
    }
}

/// 投屏（AirPlay）按钮：系统路由选择器，点开选可用设备。
private struct RoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// 全屏：系统播放器接管同一个 AVPlayer，退出后回到悬浮窗继续播。
private struct FullscreenPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let viewController = AVPlayerViewController()
        viewController.player = player
        viewController.showsPlaybackControls = true
        return viewController
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
