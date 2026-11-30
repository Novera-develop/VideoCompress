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

        guard reader.startReading(), writer.startWriting() else { throw TranscodeError.setup }
        writer.startSession(atSourceTime: timeRange.start)

        let group = DispatchGroup()
        let durationSeconds = max(timeRange.duration.seconds, Double.leastNonzeroMagnitude)
        var lastProgressAt: CFTimeInterval = 0
        let appendVideo: (CMSampleBuffer) -> Bool
        if let edit = edit, let adaptor = adaptor {
            appendVideo = { buffer in self.appendEdited(buffer, edit: edit, adaptor: adaptor, size: size) }
        } else {
            appendVideo = { buffer in videoInput.append(buffer) }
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
            if self.isCancelled || reader.status == .failed || writer.status == .failed {
                reader.cancelReading()
                writer.cancelWriting()
                self.cleanUpOutput()
                completion(false, self.isCancelled)
                return
            }
            writer.finishWriting {
                let succeeded = writer.status == .completed
                if !succeeded { self.cleanUpOutput() }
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
                guard let buffer = output.copyNextSampleBuffer() else { return finish() }
                onBuffer?(buffer)
                if !append(buffer) { return finish() }
            }
            // 입력이 준비되지 않은 채 깨어나도 취소·실패면 여기서 끝낸다.
            if self.isCancelled || writer.status == .failed { finish() }
        }
    }

    /// 편집을 적용한 프레임을 어댑터 풀 버퍼에 그려 같은 시각으로 넣는다.
    private func appendEdited(_ buffer: CMSampleBuffer, edit: EditPipeline,
                              adaptor: AVAssetWriterInputPixelBufferAdaptor, size: CGSize) -> Bool {
        guard let source = CMSampleBufferGetImageBuffer(buffer),
              let pool = adaptor.pixelBufferPool else { return false }
        var target: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == kCVReturnSuccess,
              let output = target else { return false }
        let elapsed = CMSampleBufferGetPresentationTimeStamp(buffer).seconds - timeRange.start.seconds
        let edited = edit.apply(CIImage(cvPixelBuffer: source), outputSize: size,
                                elapsedSeconds: max(elapsed, 0))
        ciContext.render(edited, to: output, bounds: CGRect(origin: .zero, size: size),
                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return adaptor.append(output, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(buffer))
    }

    private func cleanUpOutput() {
        try? FileManager.default.removeItem(at: outputURL)
    }

    private enum TranscodeError: Error {
        case setup
        case cancelled
    }
}
