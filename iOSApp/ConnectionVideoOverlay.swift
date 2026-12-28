import AVFoundation
import PhotosUI
import SwiftUI

/// V1.9.21: full-screen video playback triggered on a connection success edge.
/// Uses AVPlayerLayer directly (no AVKit sheet) so it can cover the whole device screen,
/// respect the app's shared AVAudioSession, and be dismissed by tap or on playback end.
struct ConnectionVideoOverlay: View {
    let url: URL
    let onFinish: () -> Void

    @State private var player: AVPlayer?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                ConnectionVideoPlayerLayerView(player: player)
                    .ignoresSafeArea()
            }
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "hand.tap")
                    Text("点击任意位置跳过")
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.82))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.45), in: Capsule())
                .padding(.bottom, 28)
            }
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { onFinish() }
        .onAppear {
            let item = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: item)
            newPlayer.appliesMediaSelectionCriteriaAutomatically = true
            player = newPlayer
            AudioSessionCoordinator.shared.setVideoActive(true)
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { _ in
                onFinish()
            }
            newPlayer.play()
        }
        .onDisappear {
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
            player?.pause()
            player = nil
            AudioSessionCoordinator.shared.setVideoActive(false)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { player?.play() }
        }
    }
}

private final class ConnectionVideoPlayerContainerView: UIView {
    let playerLayer = AVPlayerLayer()

    init(player: AVPlayer) {
        super.init(frame: .zero)
        backgroundColor = .black
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

private struct ConnectionVideoPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> ConnectionVideoPlayerContainerView {
        ConnectionVideoPlayerContainerView(player: player)
    }

    func updateUIView(_ uiView: ConnectionVideoPlayerContainerView, context: Context) {
        uiView.playerLayer.player = player
        uiView.playerLayer.frame = uiView.bounds
    }
}

/// V1.9.21: settings subpage for the connection-success video feature.
struct ConnectionVideoSettingsView: View {
    @ObservedObject var controller: DashboardController
    let onDone: () -> Void

    @State private var pickedItem: PhotosPickerItem?
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var showPreview = false

    var body: some View {
        Form {
            Section("连接成功全屏视频") {
                Toggle(isOn: $controller.connectionVideoEnabled) {
                    SettingsLabel(
                        title: "连接成功时播放视频",
                        subtitle: "每次车辆蓝牙 / 控制器 / BMS / 投屏心跳连上时，全屏播放一次已导入的相册视频；多次连接自动去重，点击画面可跳过",
                        icon: "film",
                        tint: DS.accent
                    )
                }
                .toggleStyle(.switch)
            }

            Section("视频来源（手机相册）") {
                PhotosPicker(selection: $pickedItem, matching: .videos, photoLibrary: .shared()) {
                    HStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .foregroundStyle(DS.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(controller.connectionVideoAvailable ? "重新从相册选择视频" : "从相册导入视频")
                                .font(.subheadline.weight(.semibold))
                            Text("视频会复制到 App 私有目录持久保存，重启后仍可播放，不会上传网络")
                                .font(.caption)
                                .foregroundStyle(DS.textSecondary)
                        }
                    }
                }
                .disabled(isImporting)

                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView().tint(DS.accent)
                        Text("正在导入视频…").font(.footnote).foregroundStyle(DS.textSecondary)
                    }
                } else if let name = controller.connectionVideoFileName {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(DS.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(name).font(.subheadline.weight(.medium))
                            Text(controller.connectionVideoFileSizeDescription)
                                .font(.caption).foregroundStyle(DS.textSecondary)
                        }
                        Spacer()
                        Button("试播") { showPreview = true }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(DS.accent)
                    }
                    Button("删除已导入视频", role: .destructive) {
                        controller.removeConnectionVideo()
                    }
                    .font(.footnote)
                } else {
                    Text("尚未导入视频；开启开关后需先选择一段视频才会播放")
                        .font(.caption)
                        .foregroundStyle(DS.textSecondary)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("连接成功视频")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成", action: onDone)
            }
        }
        .onChange(of: pickedItem) { newItem in
            guard let newItem else { return }
            Task { await handlePickedVideo(newItem) }
        }
        .fullScreenCover(isPresented: $showPreview) {
            if let url = controller.connectionVideoFileURL {
                ConnectionVideoOverlay(url: url) { showPreview = false }
            }
        }
    }

    private func handlePickedVideo(_ item: PhotosPickerItem) async {
        isImporting = true
        errorMessage = nil
        defer {
            isImporting = false
            pickedItem = nil
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self), !data.isEmpty else {
                errorMessage = "无法读取所选视频，请换一段视频重试"
                return
            }
            try controller.importConnectionVideo(data: data)
        } catch {
            errorMessage = "导入视频失败：\(error.localizedDescription)"
        }
    }
}
