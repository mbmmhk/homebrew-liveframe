import AVFoundation
import Foundation

@main
struct LiveFrameExport {
    static func main() async {
        do {
            try await export(Array(CommandLine.arguments.dropFirst()))
        } catch {
            report("导出失败：\(error.localizedDescription)")
            exit(EXIT_FAILURE)
        }
    }

    private static func export(_ args: [String]) async throws {
        guard args.count == 3 || (args.count == 4 && args[3] == "--iphone-look") else {
            throw LPError("需要输入路径、临时 MOV 路径和临时 MP4 路径，可选 --iphone-look")
        }
        let source = AVURLAsset(url: URL(fileURLWithPath: args[0]),
                                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await source.loadTracks(withMediaType: .video).first else {
            throw LPError("输入文件里没有视频轨道")
        }
        let range = try await track.load(.timeRange)
        guard range.start.seconds.isFinite, range.end.seconds.isFinite, range.duration.seconds > 0 else {
            throw LPError("无法读取视频时长")
        }

        let video = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[2])
        var lastPercent = -1
        try LPEnhancer.enhanceAsset(source, start: range.start.seconds, end: range.end.seconds,
                                    superRes: true, fps60: true, look: args.count == 4,
                                    hevc: true, outURL: video, progress: { fraction, stage in
            let percent = Int(fraction * 100)
            if percent != lastPercent {
                report("\(percent)%  \(stage)")
                lastPercent = percent
            }
        }, shouldCancel: nil)

        report("正在封装 MP4…")
        try await VideoCore.mux(video: video, audioFrom: source, audioStart: range.start.seconds,
                                to: output, progress: { _ in })
    }

    private static func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
