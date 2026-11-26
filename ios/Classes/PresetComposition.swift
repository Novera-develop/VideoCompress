import AVFoundation

/// 프리셋(AVAssetExportSession) 경로에 넘길 자산을 만든다.
///
/// 목표 비트레이트 경로를 못 타는 영상(HDR 등)이 이 경로로 온다. 비트레이트 경로와
/// 같게 [timeRange] 구간만 0초부터 담고, [includeAudio] 가 false 면 소리를 뺀다.
/// 구간은 이 자산에 이미 반영돼 있으므로 내보낼 때 `timeRange` 를 다시 주지 않는다.
enum PresetComposition {
    /// 자르기가 필요한지와 관계없이 쓸 수 있다. 원본 전체·소리 포함이면 원본을 그대로
    /// 돌려준다(메타데이터·트랙 구성을 바꾸지 않음).
    static func make(asset: AVAsset, videoTrack: AVAssetTrack,
                     timeRange: CMTimeRange, includeAudio: Bool) -> AVAsset {
        let full = CMTimeRange(start: .zero, duration: asset.duration)
        if includeAudio && CMTimeRangeEqual(timeRange, full) {
            return asset
        }
        let composition = AVMutableComposition()
        if let track = composition.addMutableTrack(withMediaType: .video,
                                                    preferredTrackID: kCMPersistentTrackID_Invalid) {
            track.preferredTransform = videoTrack.preferredTransform
            try? track.insertTimeRange(timeRange, of: videoTrack, at: .zero)
        }
        if includeAudio {
            for audio in asset.tracks(withMediaType: .audio) {
                guard let track = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try? track.insertTimeRange(timeRange, of: audio, at: .zero)
            }
        }
        return composition
    }

    /// [startTime]·[duration](초)을 원본 길이 안으로 맞춘 구간. 시작이 끝을 넘으면 끝에서
    /// 0 길이가 되지 않게 원본 전체를 쓴다(예전과 같은 안전한 쪽).
    static func timeRange(asset: AVAsset, startTime: Double?, duration: Double?) -> CMTimeRange {
        let timescale = asset.duration.timescale
        let length = asset.duration.seconds
        var start = max(0, startTime ?? 0)
        if start >= length { start = 0 }
        let remaining = length - start
        let wanted = duration ?? remaining
        let clipped = wanted > 0 ? min(wanted, remaining) : remaining
        return CMTimeRange(start: CMTimeMakeWithSeconds(start, preferredTimescale: timescale),
                           duration: CMTimeMakeWithSeconds(clipped, preferredTimescale: timescale))
    }
}
