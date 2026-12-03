import Foundation
import AVFoundation
import CoreMedia

struct LPError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// 增强好的画面 + 原视频的声音 → 成品 MP4
enum VideoCore {

    static func frame(of asset: AVAsset, at seconds: Double, maxSize: CGSize = .zero) async throws -> CGImage {
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        if maxSize != .zero { g.maximumSize = maxSize }
        return try await g.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    /// video：增强器写出的只有画面的片段（时间从 0 开始）
    /// audioFrom / audioStart：从原视频的哪个时间开始取声音
    static func mux(video: URL, audioFrom: AVAsset?, audioStart: Double, to out: URL,
                    progress: @escaping @Sendable (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: out)
        let va = AVURLAsset(url: video, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let vt = try await va.loadTracks(withMediaType: .video).first else { throw LPError("增强后的文件里没有画面") }
        let (vRange, transform) = try await vt.load(.timeRange, .preferredTransform)

        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw LPError("无法创建视频轨道")
        }
        try cv.insertTimeRange(vRange, of: vt, at: .zero)
        cv.preferredTransform = transform

        if let src = audioFrom, let at = try await src.loadTracks(withMediaType: .audio).first {
            let aRange = try await at.load(.timeRange)
            let clipStart = CMTime(seconds: audioStart, preferredTimescale: 60_000)
            let clipRange = CMTimeRange(start: clipStart, duration: vRange.duration)
            let overlap = CMTimeRangeGetIntersection(aRange, otherRange: clipRange)
            if overlap.duration > .zero {
                guard let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw LPError("无法创建音频轨道")
                }
                try ca.insertTimeRange(overlap, of: at, at: CMTimeSubtract(overlap.start, clipStart))
            }
        }

        // 画面已经是成品编码，直接封装；声音不是 MP4 能装的格式时退回到重新编码
        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        var lastError: Error?
        for preset in presets {
            guard let ex = AVAssetExportSession(asset: comp, presetName: preset) else { continue }
            guard ex.supportedFileTypes.contains(.mp4) else { continue }
            let watch = Task {
                for await st in ex.states(updateInterval: 0.2) {
                    if case .exporting(let p) = st { progress(p.fractionCompleted) }
                }
            }
            do {
                try await ex.export(to: out, as: .mp4)
                watch.cancel()
                return
            } catch {
                watch.cancel()
                lastError = error
                try? FileManager.default.removeItem(at: out)
            }
        }
        throw LPError("封装 MP4 失败：\(lastError?.localizedDescription ?? "不支持的格式")")
    }
}
