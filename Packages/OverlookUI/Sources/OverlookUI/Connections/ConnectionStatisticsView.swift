import SwiftUI
import OverlookStreaming

struct ConnectionStatisticsView: View {
    @Environment(WebRTCManager.self) private var webRTCManager
    let isRenderingPaused: Bool
    @State private var showStatistics = false

    private var shouldPollStats: Bool {
        showStatistics && !isRenderingPaused
    }

    var body: some View {
        VStack(spacing: 12) {
            if let size = webRTCManager.videoSize {
                statistic("Resolution", "\(Int(size.width)) × \(Int(size.height))")
            }
            if let fps = webRTCManager.inboundFps {
                statistic("Frame rate", "\(Int(fps.rounded())) fps")
            }
            statistic("Latency", "\(webRTCManager.latency) ms")
            Divider()
            DisclosureGroup(isExpanded: $showStatistics) {
                VStack(spacing: 8) {
                    if let codec = webRTCManager.inboundVideoCodec {
                        let reading = webRTCManager.inboundVideoDecoder.flatMap { $0.isEmpty ? nil : "\(codec) · \($0)" } ?? codec
                        statistic("Codec", reading)
                    }
                    if let path = (webRTCManager.videoView as? MetalVideoView)?.renderPath {
                        statistic("Metal input", path)
                    }
                    metric("Video bitrate", webRTCManager.inboundVideoKbps, "kbps")
                    metric("Playout delay", webRTCManager.inboundVideoPlayoutDelayMs)
                    metric("Jitter", webRTCManager.inboundVideoJitterMs)
                    metric("Decode time", webRTCManager.inboundVideoDecodeMs)
                    metric("Packets lost", webRTCManager.inboundVideoPacketsLost, "")
                    metric("Round trip (ICE)", webRTCManager.iceCurrentRoundTripTimeMs)
                    if [webRTCManager.inboundAudioKbps, webRTCManager.inboundAudioPlayoutDelayMs,
                        webRTCManager.inboundAudioJitterMs, webRTCManager.inboundAudioPacketsLost,
                        webRTCManager.audioIceCurrentRoundTripTimeMs].contains(where: { $0 != nil }) {
                        Divider()
                        metric("Audio bitrate", webRTCManager.inboundAudioKbps, "kbps")
                        metric("Audio playout delay", webRTCManager.inboundAudioPlayoutDelayMs)
                        metric("Audio jitter", webRTCManager.inboundAudioJitterMs)
                        metric("Audio packets lost", webRTCManager.inboundAudioPacketsLost, "")
                        metric("Audio round trip", webRTCManager.audioIceCurrentRoundTripTimeMs)
                    }
                }
                .padding(.top, 8).font(.callout)
            } label: {
                Text("Stream details")
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation { showStatistics.toggle() }
                    }
            }
        }
        .monospacedDigit()
        .onChange(of: shouldPollStats, initial: true) { _, enabled in
            webRTCManager.setStatsPollingEnabled(enabled)
        }
        .onDisappear {
            webRTCManager.setStatsPollingEnabled(false)
        }
    }

    @ViewBuilder private func metric(_ title: String, _ value: Int?, _ unit: String = "ms") -> some View {
        if let value { statistic(title, unit.isEmpty ? String(value) : "\(value) \(unit)") }
    }

    private func statistic(_ label: String, _ reading: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(reading)
        }
    }
}
