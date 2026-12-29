import Flutter
import AVFoundation

public class SwiftVideoCompressPlugin: NSObject, FlutterPlugin {
    private let channelName = "video_compress"
    private var exporter: AVAssetExportSession? = nil
    private var bitrateTranscoder: BitrateTranscoder? = nil
    private var stopCommand = false
    private let channel: FlutterMethodChannel
    private let avController = AvController()
    
    init(channel: FlutterMethodChannel) {
        self.channel = channel
    }
    
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "video_compress", binaryMessenger: registrar.messenger())
        let instance = SwiftVideoCompressPlugin(channel: channel)
        registrar.addMethodCallDelegate(instance, channel: channel)
    }
    
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? Dictionary<String, Any>
        switch call.method {
        case "getByteThumbnail":
            let path = args!["path"] as! String
            let quality = args!["quality"] as! NSNumber
            let position = args!["position"] as! NSNumber
            getByteThumbnail(path, quality, position, result)
        case "getFileThumbnail":
            let path = args!["path"] as! String
            let quality = args!["quality"] as! NSNumber
            let position = args!["position"] as! NSNumber
            getFileThumbnail(path, quality, position, result)
        case "getMediaInfo":
            let path = args!["path"] as! String
            getMediaInfo(path, result)
        case "compressVideo":
            let path = args!["path"] as! String
            let quality = args!["quality"] as! NSNumber
            let deleteOrigin = args!["deleteOrigin"] as! Bool
            let startTime = args!["startTime"] as? Double
            let duration = args!["duration"] as? Double
            let includeAudio = args!["includeAudio"] as? Bool
            let frameRate = args!["frameRate"] as? Int
            let targetBitrate = args!["targetBitrate"] as? Int
            let maxShortSide = args!["maxShortSide"] as? Int
            let edit = VideoEditSpec(args!["edit"] as? [String: Any])
            compressVideo(path, quality, deleteOrigin, startTime, duration, includeAudio,
                          frameRate, targetBitrate, maxShortSide, edit, result)
        case "cancelCompression":
            cancelCompression(result)
        case "deleteAllCache":
            Utility.deleteFile(Utility.basePath(), clear: true)
            result(true)
        case "setLogLevel":
            result(true)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
    
    private func getBitMap(_ path: String,_ quality: NSNumber,_ position: NSNumber,_ result: FlutterResult)-> Data?  {
        let url = Utility.getPathUrl(path)
        let asset = avController.getVideoAsset(url)
        guard let track = avController.getTrack(asset) else { return nil }
        
        let assetImgGenerate = AVAssetImageGenerator(asset: asset)
        assetImgGenerate.appliesPreferredTrackTransform = true
        
        let timeScale = CMTimeScale(track.nominalFrameRate)
        let time = CMTimeMakeWithSeconds(Float64(truncating: position),preferredTimescale: timeScale)
        guard let img = try? assetImgGenerate.copyCGImage(at:time, actualTime: nil) else {
            return nil
        }
        let thumbnail = UIImage(cgImage: img)
        let compressionQuality = CGFloat(0.01 * Double(truncating: quality))
        return thumbnail.jpegData(compressionQuality: compressionQuality)
    }
    
    private func getByteThumbnail(_ path: String,_ quality: NSNumber,_ position: NSNumber,_ result: @escaping FlutterResult) {
        // 백그라운드에서 처리하고 항상 result()를 호출 (nil 포함)
        DispatchQueue.global(qos: .userInitiated).async {
            let bitmap = self.getBitMap(path, quality, position, result)
            DispatchQueue.main.async {
                result(bitmap)  // nil이어도 반드시 호출
            }
        }
    }
    
    private func getFileThumbnail(_ path: String,_ quality: NSNumber,_ position: NSNumber,_ result: FlutterResult) {
        let fileName = Utility.getFileName(path)
        let url = Utility.getPathUrl("\(Utility.basePath())/\(fileName).jpg")
        Utility.deleteFile(path)
        if let bitmap = getBitMap(path,quality,position,result) {
            guard (try? bitmap.write(to: url)) != nil else {
                return result(FlutterError(code: channelName,message: "getFileThumbnail error",details: "getFileThumbnail error"))
            }
            result(Utility.excludeFileProtocol(url.absoluteString))
        }
    }
    
    private static let videoCodecKey = "videoCodec"
    private static let audioCodecKey = "audioCodec"
    private static let bitrateKey = "bitrate"
    private static let bitsPerByte = 8.0

    private static func codec(_ tracks: [AVAssetTrack]) -> String? {
        var subtype: FourCharCode?
        for track in tracks {
            guard let formats = track.formatDescriptions as? [CMFormatDescription],
                  !formats.isEmpty else { return nil }
            for format in formats {
                let value = CMFormatDescriptionGetMediaSubType(format)
                if let previous = subtype, previous != value { return nil }
                subtype = value
            }
        }
        guard let code = subtype else { return nil }
        return withUnsafeBytes(of: code.bigEndian) {
            String(bytes: $0, encoding: .ascii)?.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func averageBitrate(_ url: URL, seconds: Double) -> Int? {
        guard seconds.isFinite, seconds > 0,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0 else { return nil }
        return Int(exactly: (Double(size) * bitsPerByte / seconds).rounded())
    }

    public func getMediaInfoJson(_ path: String)->[String : Any?] {
        let url = Utility.getPathUrl(path)
        let asset = avController.getVideoAsset(url)
        guard let track = avController.getTrack(asset) else { return [:] }
        
        let audioTracks = asset.tracks(withMediaType: .audio)
        let audioCodec = Self.codec(audioTracks)
        let videoCodec = audioTracks.isEmpty || audioCodec != nil
            ? Self.codec(asset.tracks(withMediaType: .video)) : nil
        let orientation = avController.getVideoOrientation(track)
        
        let title = avController.getMetaDataByTag(asset,key: "title")
        let author = avController.getMetaDataByTag(asset,key: "author")
        
        let duration = asset.duration.seconds * 1000
        let filesize = track.totalSampleDataLength
        
        let size = track.naturalSize.applying(track.preferredTransform)
        
        let width = abs(size.width)
        let height = abs(size.height)
        
        let dictionary = [
            Self.videoCodecKey: videoCodec,
            Self.audioCodecKey: audioCodec,
            Self.bitrateKey: Self.averageBitrate(url, seconds: asset.duration.seconds),
            "path":Utility.excludeFileProtocol(path),
            "title":title,
            "author":author,
            "width":width,
            "height":height,
            "duration":duration,
            "filesize":filesize,
            "orientation":orientation
            ] as [String : Any?]
        return dictionary
    }
    
    private func getMediaInfo(_ path: String,_ result: FlutterResult) {
        let json = getMediaInfoJson(path)
        let string = Utility.keyValueToJson(json)
        result(string)
    }
    
    
    private static let progressMethod = "updateProgress"
    private var lastProgress: Double?
    private var lastProgressAt: CFTimeInterval = 0

    private func reportProgress(_ percent: Double, completed: Bool = false) {
        let now = CACurrentMediaTime()
        guard !stopCommand, percent != lastProgress else { return }
        guard completed || (percent < BitrateTranscoder.progressScale &&
            (lastProgress == nil || now - lastProgressAt >= BitrateTranscoder.progressInterval)) else { return }
        lastProgress = percent
        lastProgressAt = now
        channel.invokeMethod(Self.progressMethod, arguments: "\(percent)")
    }

    @objc private func updateProgress(timer: Timer) {
        let asset = timer.userInfo as! AVAssetExportSession
        guard timer.isValid, asset === exporter else { return }
        reportProgress(Double(asset.progress) * BitrateTranscoder.progressScale)
    }

    private func getExportPreset(_ quality: NSNumber)->String {
        switch(quality) {
        case 1:
            return AVAssetExportPresetLowQuality    
        case 2:
            return AVAssetExportPresetMediumQuality
        case 3:
            return AVAssetExportPresetHighestQuality
        case 4:
            return AVAssetExportPreset640x480
        case 5:
            return AVAssetExportPreset960x540
        case 6:
            return AVAssetExportPreset1280x720
        case 7:
            return AVAssetExportPreset1920x1080
        default:
            return AVAssetExportPresetMediumQuality
        }
    }
    
    private func compressVideo(_ path: String,_ quality: NSNumber,_ deleteOrigin: Bool,_ startTime: Double?,
                               _ duration: Double?,_ includeAudio: Bool?,_ frameRate: Int?,
                               _ targetBitrate: Int?,_ maxShortSide: Int?,
                               _ edit: VideoEditSpec?,
                               _ result: @escaping FlutterResult) {
        lastProgress = nil
        let sourceVideoUrl = Utility.getPathUrl(path)
        let sourceVideoType = "mp4"
        
        let sourceVideoAsset = avController.getVideoAsset(sourceVideoUrl)
        guard let sourceVideoTrack = avController.getTrack(sourceVideoAsset) else {
            // track을 가져올 수 없는 경우 (ProRes, Log 등 최신 포맷, 트랙 읽기 10초 초과)
            return fail(result, "no video track (unsupported or load timeout)")
        }

        let uuid = NSUUID()
        let compressionUrl =
        Utility.getPathUrl("\(Utility.basePath())/\(Utility.getFileName(path))\(uuid.uuidString).\(sourceVideoType)")

        // 시작·길이를 원본 길이 안으로 맞춘 구간(비트레이트·프리셋 경로 공통).
        let timeRange = PresetComposition.timeRange(asset: sourceVideoAsset,
                                                    startTime: startTime, duration: duration)
        
        let isIncludeAudio = includeAudio != nil ? includeAudio! : true
        // 편집(자르기·회전·색·덧그림). 아무것도 안 바꾸면 지금 경로 그대로.
        let pipeline: EditPipeline? = edit.flatMap { spec in
            spec.isIdentity ? nil : EditPipeline(spec: spec, naturalSize: sourceVideoTrack.naturalSize,
                                                 preferredTransform: sourceVideoTrack.preferredTransform)
        }

        if let targetBitrate = targetBitrate, BitrateTranscoder.supports(sourceVideoTrack) {
            compressWithBitrate(path, sourceVideoAsset, sourceVideoTrack, compressionUrl, targetBitrate,
                                maxShortSide ?? SwiftVideoCompressPlugin.defaultMaxShortSide,
                                timeRange, isIncludeAudio, pipeline, deleteOrigin, result)
            return
        }

        // 프리셋 경로(HDR 등): 구간·소리를 자산에 담는다. exporter.timeRange 는 다시 주지 않는다
        // (예전엔 소리 있으면 구간 무시, 소리 없으면 시작을 두 번 적용).
        let session = PresetComposition.make(asset: sourceVideoAsset, videoTrack: sourceVideoTrack,
                                             timeRange: timeRange, includeAudio: isIncludeAudio)
        
        let exporter = AVAssetExportSession(asset: session, presetName: getExportPreset(quality))!
        
        exporter.outputURL = compressionUrl
        exporter.outputFileType = AVFileType.mp4
        exporter.shouldOptimizeForNetworkUse = true
        
        if let pipeline = pipeline {
            exporter.videoComposition = pipeline.videoComposition(for: session, frameRate: frameRate)
        } else if frameRate != nil {
            let videoComposition = AVMutableVideoComposition(propertiesOf: session)
            videoComposition.frameDuration = CMTimeMake(value: 1, timescale: Int32(frameRate!))
            exporter.videoComposition = videoComposition
        }
        
        Utility.deleteFile(compressionUrl.absoluteString)
        
        let timer = Timer.scheduledTimer(timeInterval: BitrateTranscoder.progressInterval, target: self, selector: #selector(self.updateProgress),
                                         userInfo: exporter, repeats: true)
        
        exporter.exportAsynchronously(completionHandler: {
            timer.invalidate()
            if !self.stopCommand && exporter.status != .completed {
                Utility.removeOutput(compressionUrl)
                return self.fail(result, "preset status=\(exporter.status.rawValue) "
                                 + "\(exporter.error.map { "\(($0 as NSError).domain)#\(($0 as NSError).code) \($0.localizedDescription)" } ?? "nil")")
            }
            if(self.stopCommand) {
                self.stopCommand = false
                // 끝난 뒤에 취소가 들어왔어도 결과는 넘기지 않으므로 지운다.
                Utility.removeOutput(compressionUrl)
                var json = self.getMediaInfoJson(path)
                json["isCancel"] = true
                let jsonString = Utility.keyValueToJson(json)
                return result(jsonString)
            }
            if deleteOrigin {
                let fileManager = FileManager.default
                do {
                    if fileManager.fileExists(atPath: path) {
                        try fileManager.removeItem(atPath: path)
                    }
                    self.exporter = nil
                    self.stopCommand = false
                }
                catch let error as NSError {
                    print(error)
                }
            }
            var json = self.getMediaInfoJson(Utility.excludeEncoding(compressionUrl.path))
            json["isCancel"] = false
            let jsonString = Utility.keyValueToJson(json)
            DispatchQueue.main.async {
                self.reportProgress(BitrateTranscoder.progressScale, completed: true)
                result(jsonString)
            }
        })
        self.exporter = exporter
    }
    
    private static let defaultMaxShortSide = 720

    /// 목표 비트레이트 재인코딩. 결과·취소 JSON 형식은 프리셋 경로와 같다.
    private func compressWithBitrate(_ path: String,_ asset: AVAsset,_ track: AVAssetTrack,
                                     _ outputUrl: URL,_ bitrate: Int,_ maxShortSide: Int,
                                     _ timeRange: CMTimeRange,_ includeAudio: Bool,
                                     _ edit: EditPipeline?,
                                     _ deleteOrigin: Bool,_ result: @escaping FlutterResult) {
        Utility.deleteFile(outputUrl.absoluteString)
        let transcoder = BitrateTranscoder(asset: asset, videoTrack: track, outputURL: outputUrl,
                                           bitrate: bitrate, maxShortSide: maxShortSide,
                                           timeRange: timeRange, includeAudio: includeAudio, edit: edit)
        bitrateTranscoder = transcoder
        DispatchQueue.global(qos: .userInitiated).async {
            transcoder.start(progress: { progress in
                DispatchQueue.main.async {
                    if self.bitrateTranscoder === transcoder {
                        self.reportProgress(progress)
                    }
                }
            }, completion: { succeeded, cancelled in
                DispatchQueue.main.async {
                    self.bitrateTranscoder = nil
                    if cancelled || self.stopCommand {
                        self.stopCommand = false
                        // 마무리 중에 취소하면 완성된 결과가 남는다 — 넘기지 않으므로 지운다.
                        Utility.removeOutput(outputUrl)
                        var json = self.getMediaInfoJson(path)
                        json["isCancel"] = true
                        return result(Utility.keyValueToJson(json))
                    }
                    guard succeeded else {
                        return self.fail(result, "bitrate \(transcoder.failureReason ?? "unknown")")
                    }
                    if transcoder.skippedFrameCount > 0 {
                        NSLog("[VideoCompress] compressed with %d frames without image buffer skipped",
                              transcoder.skippedFrameCount)
                    }
                    if deleteOrigin {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                    var json = self.getMediaInfoJson(Utility.excludeEncoding(outputUrl.path))
                    json["isCancel"] = false
                    json["skippedFrames"] = transcoder.skippedFrameCount
                    self.reportProgress(BitrateTranscoder.progressScale, completed: true)
                    result(Utility.keyValueToJson(json))
                }
            })
        }
    }

    /// 압축 실패: 까닭을 기기 로그에 남기고 Dart 에는 오류로 넘긴다(Dart 는 null 로 받는다).
    private func fail(_ result: FlutterResult, _ reason: String) {
        NSLog("[VideoCompress] compress failed: %@", reason)
        result(FlutterError(code: "compress_failed", message: reason, details: nil))
    }

    private func cancelCompression(_ result: FlutterResult) {
        stopCommand = true
        exporter?.cancelExport()
        bitrateTranscoder?.cancel()
        result("")
    }
    
}
