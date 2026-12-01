import AVFoundation
import CoreImage

/// 평균 비트레이트를 지정하는 H.264 재인코딩.
/// AVAssetExportSession 프리셋은 비트레이트를 정할 수 없어 같은 해상도라도 결과
/// 파일이 커지고 업로드가 길어진다 — AVAssetReader/AVAssetWriter 로 직접 인코딩한다.
final class BitrateTranscoder {
    private static let wideMajor: CGFloat = 16
    private static let wideMinor: CGFloat = 9
    private static let evenAlignment = 2
    private static let keyFrameIntervalSeconds: Float = 2
    private static let defaultFrameRate: Float = 30
    private static let audioBitrate = 128_000
    private static let maxAudioChannels: UInt32 = 2
    private static let defaultAudioSampleRate: Double = 44_100
    private static let maxAudioSampleRate: Double = 48_000
    private static let pcmBitDepth = 16
    private static let progressScale = 100.0
    private static let progressInterval: CFTimeInterval = 0.1
    private static let watchdogInterval: DispatchTimeInterval = .milliseconds(250)

    private let asset: AVAsset
    private let videoTrack: AVAssetTrack
    private let outputURL: URL
    private let bitrate: Int
    private let maxShortSide: CGFloat
    private let timeRange: CMTimeRange
    private let includeAudio: Bool

    private let lock = NSLock()
    private var cancelled = false

    /// 실패했을 때 그 까닭(기기 로그·Dart 오류로 넘긴다). 처음 적힌 것만 남긴다.
    private var failure: String?
    /// 넣은 영상 장면 수와 마지막 장면 시각(초) — 어디서 멈췄는지 알린다.
    private var appendedFrames = 0
    private var lastFrameSeconds = 0.0
    /// 영상 장면을 넣다가 실패했는지. writer 가 실패 상태가 아니어도 앞부분만 담긴 영상을
    /// 성공으로 보내지 않게 실패로 다룬다.
    private var appendFailed = false
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?

    /// 편집(자르기·회전·색·덧그림). 있으면 방향을 픽셀에 굽고 프레임마다 Core Image 로 그린다.
    private let edit: EditPipeline?
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])

    init(asset: AVAsset, videoTrack: AVAssetTrack, outputURL: URL, bitrate: Int,
         maxShortSide: Int, timeRange: CMTimeRange, includeAudio: Bool,
         edit: EditPipeline? = nil) {
        self.edit = edit
        self.asset = asset
        self.videoTrack = videoTrack
        self.outputURL = outputURL
        self.bitrate = bitrate
        self.maxShortSide = CGFloat(maxShortSide)
        self.timeRange = timeRange
        self.includeAudio = includeAudio
    }

    /// HDR 원본은 8bit 변환 시 색이 바랠 수 있어 프리셋 경로로 둔다.
    static func supports(_ track: AVAssetTrack) -> Bool {
        if #available(iOS 14.0, *) {
            return !track.hasMediaCharacteristic(.containsHDRVideo)
        }
        return true
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// 실패 까닭(성공·취소면 nil).
    var failureReason: String? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    private func fail(_ reason: String) {
        lock.lock()
        if failure == nil {
            failure = "\(reason) frames=\(appendedFrames) at=\(String(format: "%.2f", lastFrameSeconds))s"
        }
        lock.unlock()
    }

    private static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "nil" }
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError)
            .map { " underlying=\($0.domain)#\($0.code)" } ?? ""
        return "\(error.domain)#\(error.code) \(error.localizedDescription)\(underlying)"
    }

    private func statusText(_ reader: AVAssetReader, _ writer: AVAssetWriter) -> String {
        "reader=\(reader.status.rawValue) \(BitrateTranscoder.describe(reader.error)) "
            + "writer=\(writer.status.rawValue) \(BitrateTranscoder.describe(writer.error))"
    }

    /// 취소는 플래그만 세운다. reader/writer 취소는 pump 가 모두 끝난 뒤 완료
    /// 경로에서 한 번만 한다 — append 와 cancelWriting 을 동시에 부르면 안 된다.
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// [completion] 은 (성공 여부, 취소 여부) 로 임의 스레드에서 한 번 호출된다.
    func start(progress: @escaping (Double) -> Void,
               completion: @escaping (Bool, Bool) -> Void) {
        do {
            try run(progress: progress, completion: completion)
        } catch {
            if !isCancelled { fail("setup \(error)") }
            cleanUpOutput()
            completion(false, isCancelled)
        }
    }

    private func outputSize() -> CGSize {
        let natural = edit?.editedSize ?? videoTrack.naturalSize
        let width = abs(natural.width)
        let height = abs(natural.height)
        let shortSide = min(width, height)
        let longSide = max(width, height)
        guard shortSide > 0 else { return natural }
        let maxLongSide = maxShortSide * BitrateTranscoder.wideMajor / BitrateTranscoder.wideMinor
        let scale = min(1, maxShortSide / shortSide, maxLongSide / longSide)
        return CGSize(width: BitrateTranscoder.even(width * scale),
                      height: BitrateTranscoder.even(height * scale))
    }

    private static func even(_ value: CGFloat) -> CGFloat {
        let rounded = Int(value.rounded())
        let aligned = rounded - rounded % evenAlignment
        return CGFloat(max(aligned, evenAlignment))
    }

    private func run(progress: @escaping (Double) -> Void,
                     completion: @escaping (Bool, Bool) -> Void) throws {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let pixelFormat = edit == nil ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw TranscodeError.setup }
        reader.add(videoOutput)

        let size = outputSize()
        let frameRate = videoTrack.nominalFrameRate > 0 ? videoTrack.nominalFrameRate : BitrateTranscoder.defaultFrameRate
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: Int(frameRate * BitrateTranscoder.keyFrameIntervalSeconds),
                AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = false
        // 편집이 있으면 방향을 픽셀에 구워 넣으므로 재생 회전 정보는 비운다.
        videoInput.transform = edit == nil ? videoTrack.preferredTransform : .identity
        guard writer.canAdd(videoInput) else { throw TranscodeError.setup }
        writer.add(videoInput)
        let adaptor = edit == nil ? nil : AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: size.width,
                kCVPixelBufferHeightKey as String: size.height,
            ])

        var audioPair: (AVAssetReaderTrackOutput, AVAssetWriterInput)?
        if includeAudio, let audioTrack = asset.tracks(withMediaType: .audio).first {
            audioPair = makeAudioPair(audioTrack, reader: reader, writer: writer)
        }

        lock.lock()
        self.reader = reader
        self.writer = writer
        let cancelledBeforeStart = cancelled
        lock.unlock()
        if cancelledBeforeStart { throw TranscodeError.cancelled }

        guard reader.startReading(), writer.startWriting() else {
            fail("start \(statusText(reader, writer))")
            throw TranscodeError.setup
        }
        writer.startSession(atSourceTime: timeRange.start)

        let group = DispatchGroup()
        let durationSeconds = max(timeRange.duration.seconds, Double.leastNonzeroMagnitude)
        var lastProgressAt: CFTimeInterval = 0
        let appendVideo: (CMSampleBuffer) -> Bool
        let appendFrame: (CMSampleBuffer) -> Bool
        if let edit = edit, let adaptor = adaptor {
            appendFrame = { buffer in self.appendEdited(buffer, edit: edit, adaptor: adaptor, size: size) }
        } else {
            appendFrame = { buffer in
                if videoInput.append(buffer) { return true }
                self.fail("append \(BitrateTranscoder.describe(writer.error))")
                return false
            }
        }
        appendVideo = { buffer in
            let appended = appendFrame(buffer)
            self.lock.lock()
            if appended {
                self.appendedFrames += 1
                self.lastFrameSeconds = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            } else {
                self.appendFailed = true
            }
            self.lock.unlock()
            return appended
        }
        pump(videoOutput, into: videoInput, writer: writer, label: "video", group: group,
             append: appendVideo) { buffer in
            let elapsed = CMSampleBufferGetPresentationTimeStamp(buffer).seconds - self.timeRange.start.seconds
            let now = CACurrentMediaTime()
            if now - lastProgressAt >= BitrateTranscoder.progressInterval {
                lastProgressAt = now
                progress(min(max(elapsed / durationSeconds, 0), 1) * BitrateTranscoder.progressScale)
            }
        }
        if let audio = audioPair {
            pump(audio.0, into: audio.1, writer: writer, label: "audio", group: group,
                 append: { buffer in audio.1.append(buffer) }, onBuffer: nil)
        }

        group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
            if self.isCancelled || reader.status == .failed || writer.status == .failed
                || self.didAppendFail || self.wroteNoFrame {
                if !self.isCancelled { self.fail("pump \(self.statusText(reader, writer))") }
                reader.cancelReading()
                writer.cancelWriting()
                self.cleanUpOutput()
                completion(false, self.isCancelled)
                return
            }
            writer.finishWriting {
                let succeeded = writer.status == .completed
                if !succeeded {
                    self.fail("finish \(self.statusText(reader, writer))")
                    self.cleanUpOutput()
                }
                completion(succeeded, self.isCancelled)
            }
        }
    }

    private func makeAudioPair(_ track: AVAssetTrack, reader: AVAssetReader,
                               writer: AVAssetWriter) -> (AVAssetReaderTrackOutput, AVAssetWriterInput)? {
        var channels = BitrateTranscoder.maxAudioChannels
        var sampleRate = BitrateTranscoder.defaultAudioSampleRate
        if let description = track.formatDescriptions.first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description as! CMFormatDescription)?.pointee {
            if asbd.mChannelsPerFrame > 0 { channels = min(asbd.mChannelsPerFrame, BitrateTranscoder.maxAudioChannels) }
            if asbd.mSampleRate > 0 { sampleRate = min(asbd.mSampleRate, BitrateTranscoder.maxAudioSampleRate) }
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVNumberOfChannelsKey: channels,
            AVSampleRateKey: sampleRate,
            AVLinearPCMBitDepthKey: BitrateTranscoder.pcmBitDepth,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: channels,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: BitrateTranscoder.audioBitrate,
        ])
        input.expectsMediaDataInRealTime = false
        guard reader.canAdd(output), writer.canAdd(input) else { return nil }
        reader.add(output)
        writer.add(input)
        return (output, input)
    }

    /// 출력이 끝나거나 취소·실패하면 입력을 닫고 group 을 한 번만 떠난다.
    /// append·markAsFinished 는 이 입력의 큐에서만 부른다.
    private func pump(_ output: AVAssetReaderTrackOutput, into input: AVAssetWriterInput,
                      writer: AVAssetWriter, label: String, group: DispatchGroup,
                      append: @escaping (CMSampleBuffer) -> Bool,
                      onBuffer: ((CMSampleBuffer) -> Void)?) {
        group.enter()
        let queue = DispatchQueue(label: "video_compress.bitrate.\(label)")
        var finished = false
        // readiness 콜백이 다시 오지 않아도(입력 미준비 중 writer 실패·취소) 같은
        // 큐에서 주기적으로 확인해 반드시 한 번 끝낸다.
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        func finish() {
            guard !finished else { return }
            finished = true
            watchdog.cancel()
            input.markAsFinished()
            group.leave()
        }
        watchdog.schedule(deadline: .now() + BitrateTranscoder.watchdogInterval,
                          repeating: BitrateTranscoder.watchdogInterval)
        watchdog.setEventHandler {
            if self.isCancelled || writer.status == .failed { finish() }
        }
        watchdog.resume()
        input.requestMediaDataWhenReady(on: queue) {
            guard !finished else { return }
            while input.isReadyForMoreMediaData {
                if self.isCancelled { return finish() }
                // 장면마다 바로 놓아준다. 한 번 깨어난 동안 여러 장면을 넣는데, 풀어 주지 않으면
                // Core Image 가 잡은 원본 장면 버퍼가 쌓여 디코더 버퍼가 바닥나고 그 뒤 장면이
                // 그림 없이 온다(기기에서만, BEM-1130-4 perf-1201 B).
                let next: Bool = autoreleasepool {
                    guard let buffer = output.copyNextSampleBuffer() else { return false }
                    onBuffer?(buffer)
                    return append(buffer)
                }
                if !next { return finish() }
            }
            // 입력이 준비되지 않은 채 깨어나도 취소·실패면 여기서 끝낸다.
            if self.isCancelled || writer.status == .failed { finish() }
        }
    }

    /// 편집을 적용한 프레임을 어댑터 풀 버퍼에 그려 같은 시각으로 넣는다.
    private func appendEdited(_ buffer: CMSampleBuffer, edit: EditPipeline,
                              adaptor: AVAssetWriterInputPixelBufferAdaptor, size: CGSize) -> Bool {
        guard let source = CMSampleBufferGetImageBuffer(buffer) else {
            if CMSampleBufferGetNumSamples(buffer) > 0 && consecutiveSkips() >= BitrateTranscoder.maxConsecutiveSkips {
                // 그림 없는 장면이 이어지면 멈춘 영상을 보내지 않고 실패로 돌린다(앱이 다시 한다).
                fail("edit no image buffer x\(BitrateTranscoder.maxConsecutiveSkips)")
                return false
            }
            // 그림 없이 오는 장면(디코더가 내놓지 못한 장면·표시하지 않는 장면)은 건너뛴다.
            // 편집 없는 경로는 이런 장면을 writer 에 그대로 넘겨 문제가 없었다. 예전엔 여기서
            // 압축 전체를 실패로 끝내 같은 영상이 계속 실패했다(BEM-1130-4, 기기 기록
            // `edit no image buffer frames=177 at=2.93s`). 앞 장면이 그 시간만큼 이어진다.
            noteSkipped(buffer)
            return true
        }
        guard let pool = adaptor.pixelBufferPool else {
            fail("edit no pixel buffer pool writer=\(BitrateTranscoder.describe(writer?.error))")
            return false
        }
        var target: CVPixelBuffer?
        let created = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target)
        guard created == kCVReturnSuccess, let output = target else {
            fail("edit pixel buffer \(created)")
            return false
        }
        let elapsed = CMSampleBufferGetPresentationTimeStamp(buffer).seconds - timeRange.start.seconds
        let edited = edit.apply(CIImage(cvPixelBuffer: source), outputSize: size,
                                elapsedSeconds: max(elapsed, 0))
        // 그리기가 끝날 때까지 기다린다: 원본 장면 버퍼를 바로 돌려주고, 다 그려지지 않은
        // 버퍼를 인코더에 넘기지 않는다.
        let destination = CIRenderDestination(pixelBuffer: output)
        destination.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        do {
            try ciContext.startTask(toRender: edited, from: CGRect(origin: .zero, size: size),
                                    to: destination, at: .zero).waitUntilCompleted()
        } catch {
            fail("edit render \(BitrateTranscoder.describe(error))")
            return false
        }
        if adaptor.append(output, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(buffer)) {
            lock.lock()
            skippedInRow = 0
            lock.unlock()
            return true
        }
        fail("edit append \(BitrateTranscoder.describe(writer?.error))")
        return false
    }

    /// 그림 없이 와서 건너뛴 장면 수(처음 하나는 기기 로그에 모양을 남긴다).
    private var skippedFrames = 0

    var skippedFrameCount: Int {
        lock.lock(); defer { lock.unlock() }
        return skippedFrames
    }

    /// 마지막으로 그림 있는 장면을 넣은 뒤 이어서 건너뛴 장면 수.
    private var skippedInRow = 0
    private static let maxConsecutiveSkips = 30

    private func consecutiveSkips() -> Int {
        lock.lock(); defer { lock.unlock() }
        return skippedInRow
    }

    private func noteSkipped(_ buffer: CMSampleBuffer) {
        lock.lock()
        skippedFrames += 1
        skippedInRow += 1
        let first = skippedFrames == 1
        lock.unlock()
        guard first else { return }
        NSLog("[VideoCompress] skipped frame without image buffer pts=%.3f samples=%d ready=%d attachments=%@",
              CMSampleBufferGetPresentationTimeStamp(buffer).seconds,
              CMSampleBufferGetNumSamples(buffer),
              CMSampleBufferDataIsReady(buffer) ? 1 : 0,
              String(describing: CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)))
    }

    private var didAppendFail: Bool {
        lock.lock(); defer { lock.unlock() }
        return appendFailed
    }

    /// 넣은 장면이 하나도 없는지(모두 그림 없이 왔다).
    private var wroteNoFrame: Bool {
        lock.lock(); defer { lock.unlock() }
        return appendedFrames <= skippedFrames
    }

    /// 결과 파일과, 쓰다 만 임시 파일(`<이름>.sb-…`)까지 지운다.
    private func cleanUpOutput() {
        let manager = FileManager.default
        try? manager.removeItem(at: outputURL)
        let directory = outputURL.deletingLastPathComponent()
        let prefix = outputURL.lastPathComponent
        let names = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private enum TranscodeError: Error {
        case setup
        case cancelled
    }
}
