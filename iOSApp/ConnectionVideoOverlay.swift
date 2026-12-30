// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import PhotosUI
import SwiftUI

/// V1.9.22: settings subpage for connection-success video cast to the vehicle dashboard.
/// The video is decoded frame-by-frame into the casting pipeline; nothing plays on the phone screen.
struct ConnectionVideoSettingsView: View {
    @ObservedObject var controller: DashboardController
    let onDone: () -> Void

    @State private var pickedItem: PhotosPickerItem?
    @State private var isImporting = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("连接成功投屏视频") {
                Toggle(isOn: $controller.connectionVideoEnabled) {
                    SettingsLabel(
                        title: "连接成功时投屏视频",
                        subtitle: "每次车机投屏连接成功（或投屏在线时车辆蓝牙 / 控制器 / BMS 连上），把相册视频全屏投到车机画面播放一次，播完自动切回仪表；手机不弹窗",
                        icon: "film",
                        tint: DS.accent
                    )
                }
                .toggleStyle(.switch)

                Toggle(isOn: $controller.connectionVideoSoundEnabled) {
                    SettingsLabel(
                        title: "同步播放视频声音",
                        subtitle: !controller.connectionVideoAvailable
                            ? "画面投到车机，视频原声由手机扬声器同步外放"
                            : (controller.connectionVideoHasAudioTrack
                                ? "已检测到有效声音 · 画面投车机，声音强制由手机扬声器同步外放"
                                : "当前视频无音轨或音轨为静音，导入有声视频后才会有声音"),
                        icon: "speaker.wave.2",
                        tint: controller.connectionVideoHasAudioTrack ? DS.green : DS.accent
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
                            Text("视频会复制到 App 私有目录持久保存，重启后仍可投屏，不会上传网络；画面投车机，声音按上方开关由手机同步外放")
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
                        Button("投屏试播") { controller.playConnectionVideoNow() }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(DS.accent)
                    }
                    Button("删除已导入视频", role: .destructive) {
                        controller.removeConnectionVideo()
                    }
                    .font(.footnote)
                } else {
                    Text("尚未导入视频；开启开关后需先选择一段视频才会投屏")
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
        .navigationTitle("连接成功投屏视频")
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
