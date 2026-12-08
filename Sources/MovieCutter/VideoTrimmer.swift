import AVFoundation
import Foundation
import os.log

/// 動画のトリミング処理をまとめたユーティリティ。
/// 速度重視のため再エンコードせず、パススルー（ストリームコピー）でカットする。
enum VideoTrimmer {

    enum TrimError: LocalizedError {
        case noExportSession
        case exportFailed(String)
        case invalidRange

        var errorDescription: String? {
            switch self {
            case .noExportSession:
                return "エクスポートセッションを作成できませんでした。"
            case .exportFailed(let message):
                return "書き出しに失敗しました: \(message)"
            case .invalidRange:
                return "開始位置は終了位置より前にしてください。"
            }
        }
    }

    /// 拡張子から出力コンテナ種別を推定する。
    static func fileType(for url: URL) -> AVFileType {
        switch url.pathExtension.lowercased() {
        case "mov": return .mov
        case "m4v": return .m4v
        case "mp4": return .mp4
        default: return .mp4
        }
    }

    /// 元動画のパスから「1文字だけ足した」書き出し先URLを作る。
    /// 例: movie.mp4 -> movie_.mp4 （衝突する場合は "_" を足して回避）
    static func outputURL(for sourceURL: URL) -> URL {
        let dir = sourceURL.deletingLastPathComponent()
        let ext = sourceURL.pathExtension
        let base = sourceURL.deletingPathExtension().lastPathComponent

        var suffix = "_"
        var candidate = dir.appendingPathComponent(base + suffix).appendingPathExtension(ext)
        while FileManager.default.fileExists(atPath: candidate.path) {
            suffix += "_"
            candidate = dir.appendingPathComponent(base + suffix).appendingPathExtension(ext)
        }
        return candidate
    }

    /// 複数の時間範囲 (秒・昇順) を順につないで、再エンコードなしで書き出す。
    /// 範囲の切れ目はキーフレームにしておくこと (間のフレームを作り直さないので、キーフレーム以外から始めると映像が崩れる)
    static func export(sourceURL: URL, ranges: [(start: Double, end: Double)], outputURL: URL) async throws {
        guard !ranges.isEmpty, ranges.allSatisfy({ $0.end > $0.start }) else { throw TrimError.invalidRange }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        // 出力が 4GB を超えると AVAssetExportSession のパススルーは -16364 で失敗する
        // （MP4/MOV マルチプレクサの 32bit 制限）。ffmpeg の stream copy は 64bit
        // atom を書けるため 4GB 超でも切り出せる。ffmpeg があれば優先して使う。
        //
        // 書き出し中は同じフォルダの隠しファイル (先頭に .、拡張子はそのまま) に書き、書き終えてから本来の名前に変える。
        // フォルダを見ているアプリ (DownloadsShelf など) は名前が付いた時に 1 度だけ読むので、直接書くと
        // 書き始めの中途半端な大きさ・壊れたサムネイルを拾ったまま残ってしまうため
        let partURL = outputURL.deletingLastPathComponent().appendingPathComponent("." + outputURL.lastPathComponent)
        try? FileManager.default.removeItem(at: partURL)
        do {
            if let ffmpeg = ffmpegPath() {
                try await runFFmpeg(ffmpeg, source: sourceURL, ranges: ranges, output: partURL)
            } else {
                try await runAVExport(source: sourceURL, ranges: ranges, output: partURL)
            }
            try FileManager.default.moveItem(at: partURL, to: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: partURL)
            throw error
        }
    }

    // MARK: - ffmpeg（4GB 超対応・再エンコードなし）

    /// よくあるインストール先から ffmpeg を探す。
    /// GUI アプリは PATH が最小限なので絶対パスで探す必要がある。
    private static func ffmpegPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",  // Apple Silicon Homebrew
            "/usr/local/bin/ffmpeg",     // Intel Homebrew
            "/opt/local/bin/ffmpeg",     // MacPorts
            "/usr/bin/ffmpeg",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// ffmpeg で範囲を stream copy で切り出す。範囲が複数なら、範囲ごとに一時ファイルへ切り出してから concat でつなぐ。
    /// (1 回で同じファイルの複数範囲を concat の inpoint / outpoint で取ると、B フレームのある動画でつなぎ目のフレームが
    /// 重複・欠落した。2 段にすると書き込みが倍になるが、再エンコードなしなので 1.4GB で 1.3 秒程度)
    private static func runFFmpeg(_ ffmpeg: String, source: URL, ranges: [(start: Double, end: Double)], output: URL) async throws {
        if ranges.count == 1 {
            try await runFFmpeg(ffmpeg, arguments: cutArguments(source: source, range: ranges[0], output: output))
            return
        }

        // 一時ファイルは出力と同じフォルダの隠しファイル (output はすでに隠しファイル名)
        let dir = output.deletingLastPathComponent()
        let parts = ranges.indices.map { dir.appendingPathComponent(output.deletingPathExtension().lastPathComponent + ".part\($0)." + output.pathExtension) }
        let listURL = FileManager.default.temporaryDirectory.appendingPathComponent("moviecutter-concat-\(UUID().uuidString).txt")
        defer {
            for part in parts { try? FileManager.default.removeItem(at: part) }
            try? FileManager.default.removeItem(at: listURL)
        }

        for (range, part) in zip(ranges, parts) {
            try await runFFmpeg(ffmpeg, arguments: cutArguments(source: source, range: range, output: part))
        }
        let list = parts.map { "file '" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'\n" }.joined()
        try list.write(to: listURL, atomically: true, encoding: .utf8)
        try await runFFmpeg(ffmpeg, arguments: [
            "-y", "-f", "concat", "-safe", "0", "-i", listURL.path,
            "-map", "0:v?", "-map", "0:a?", "-c", "copy",
            output.path,
        ])
    }

    /// 1 つの範囲を stream copy で切り出す ffmpeg の引数。
    private static func cutArguments(source: URL, range: (start: Double, end: Double), output: URL) -> [String] {
        [
            "-y",
            "-ss", String(format: "%.6f", range.start),   // 入力側シーク（キーフレーム精度・高速）
            "-i", source.path,
            "-t", String(format: "%.6f", range.end - range.start),
            "-map", "0:v?", "-map", "0:a?",          // 映像・音声のみ（あれば）コピー
            "-c", "copy",                            // 再エンコードなし
            "-avoid_negative_ts", "make_zero",
            output.path,
        ]
    }

    /// ffmpeg を 1 回実行する。
    private static func runFFmpeg(_ ffmpeg: String, arguments: [String]) async throws {
        // 進捗ログ（stderr）でパイプが詰まらないよう、一時ファイルへ流す。
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("moviecutter-ffmpeg-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = arguments
        proc.standardError = logHandle
        proc.standardOutput = logHandle

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            proc.terminationHandler = { p in
                try? logHandle.close()
                if p.terminationStatus == 0 {
                    try? FileManager.default.removeItem(at: logURL)
                    cont.resume()
                } else {
                    let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                    try? FileManager.default.removeItem(at: logURL)
                    let tail = String(log.suffix(800))
                    os_log("ffmpeg failed code=%d: %{public}@", log: Self.logger, type: .error,
                           Int(p.terminationStatus), tail)
                    cont.resume(throwing: TrimError.exportFailed("ffmpeg 失敗 (code \(p.terminationStatus))\n\(tail)"))
                }
            }
            do {
                try proc.run()
            } catch {
                try? logHandle.close()
                try? FileManager.default.removeItem(at: logURL)
                cont.resume(throwing: error)
            }
        }
    }

    // MARK: - AVAssetExportSession（ffmpeg 不在時のフォールバック・4GB 未満のみ）

    private static func runAVExport(source: URL, ranges: [(start: Double, end: Double)], output: URL) async throws {
        let asset = AVURLAsset(url: source)
        let timescale: CMTimeScale = 600
        func timeRange(_ r: (start: Double, end: Double)) -> CMTimeRange {
            CMTimeRange(start: CMTime(seconds: r.start, preferredTimescale: timescale),
                        end: CMTime(seconds: r.end, preferredTimescale: timescale))
        }

        // 範囲が複数なら、各範囲を順に並べた合成を作って丸ごと書き出す (これもパススルーで再エンコードなし)
        let exportAsset: AVAsset
        if ranges.count == 1 {
            exportAsset = asset
        } else {
            let composition = AVMutableComposition()
            var cursor = CMTime.zero
            for r in ranges {
                let range = timeRange(r)
                try await composition.insertTimeRange(range, of: asset, at: cursor)
                cursor = cursor + range.duration
            }
            exportAsset = composition
        }

        guard let exportSession = AVAssetExportSession(
            asset: exportAsset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw TrimError.noExportSession
        }

        exportSession.outputURL = output
        exportSession.outputFileType = fileType(for: output)
        if ranges.count == 1 {
            exportSession.timeRange = timeRange(ranges[0])
        }

        await exportSession.export()

        switch exportSession.status {
        case .completed:
            return
        case .failed, .cancelled:
            let detail = describe(exportSession.error)
            os_log("AVExport failed: %{public}@ | %{public}@",
                   log: Self.logger, type: .error, output.path, detail)
            // 4GB 超が原因のことが多い旨を添える
            throw TrimError.exportFailed("\(detail)\n（出力が 4GB を超える場合は ffmpeg のインストールが必要です）")
        default:
            throw TrimError.exportFailed("予期しない状態: \(exportSession.status.rawValue)")
        }
    }

    private static let logger = OSLog(subsystem: "com.example.MovieCutter", category: "export")

    /// NSError をドメイン・コード・下位エラーまで含めて読める文字列にする。
    private static func describe(_ error: Error?) -> String {
        guard let ns = error as NSError? else { return "不明なエラー" }
        var parts = ["\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"]
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("← \(underlying.domain) \(underlying.code): \(underlying.localizedDescription)")
        }
        return parts.joined(separator: " ")
    }

    /// 動画の長さ（秒）を取得する。
    static func duration(of url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0 }
        return CMTimeGetSeconds(duration)
    }

    /// 動画のキーフレーム（同期サンプル）の表示時刻（秒）を昇順で取得する。
    /// 圧縮サンプルの属性だけを読むためデコードは行わず、比較的高速。
    static func keyframeTimes(of url: URL) async -> [Double] {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else {
            return []
        }

        // outputSettings: nil で圧縮サンプルのまま読み出す（デコードなし）
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return [] }   // 全サンプルを読むので、途中で止められるように
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if isSyncSample(sample), pts.isValid {
                times.append(CMTimeGetSeconds(pts))
            }
        }
        reader.cancelReading()

        // 昇順に並べ、ごく近接した重複（1ms 未満）を除去する。
        var result: [Double] = []
        for time in times.sorted() where result.last.map({ time - $0 > 0.001 }) ?? true {
            result.append(time)
        }
        return result
    }

    /// サンプルがキーフレーム（同期サンプル）かどうか。
    /// 属性配列が無い、または NotSync が無い場合はキーフレーム扱い。
    private static func isSyncSample(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]],
              let first = attachments.first,
              let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool else {
            return true
        }
        return !notSync
    }

    /// 指定した時刻に最も近いキーフレーム時刻を返す。キーフレームが無ければ time をそのまま返す。
    static func nearestKeyframe(to time: Double, in keyframes: [Double]) -> Double {
        guard !keyframes.isEmpty else { return time }
        return keyframes.min(by: { abs($0 - time) < abs($1 - time) }) ?? time
    }
}
