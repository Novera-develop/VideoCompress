import AVFoundation
import CoreImage
import ImageIO

/// 영상 위에서 되풀이해 움직이는 덧그림 하나(KIT-1130-1). 장면마다 투명 PNG 한 장.
struct VideoEditMotionSpec {
    let framePaths: [String]
    /// 장면마다 머무는 시간(ms).
    let durationsMs: [Int]
    /// 자른 화면 기준 0~1(왼쪽 위 기준).
    let rect: CGRect
    /// 보이는 구간(결과 영상 기준 ms, 끝은 포함하지 않음). nil 이면 처음부터·끝까지.
    let startMs: Int?
    let endMs: Int?
    /// 구간 처음·끝에서 서서히 나타나고 사라지는 시간(ms). 0 이면 바로.
    let fadeMs: Int

    init?(_ map: [String: Any]) {
        guard let paths = map["framePaths"] as? [String],
              let durations = (map["durationsMs"] as? [NSNumber])?.map({ $0.intValue }),
              !paths.isEmpty, paths.count == durations.count,
              let left = (map["left"] as? NSNumber)?.doubleValue,
              let top = (map["top"] as? NSNumber)?.doubleValue,
              let width = (map["width"] as? NSNumber)?.doubleValue,
              let height = (map["height"] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        framePaths = paths
        durationsMs = durations.map { max($0, 1) }
        rect = CGRect(x: left, y: top, width: width, height: height)
        startMs = (map["startMs"] as? NSNumber)?.intValue
        endMs = (map["endMs"] as? NSNumber)?.intValue
        fadeMs = max((map["fadeMs"] as? NSNumber)?.intValue ?? 0, 0)
    }
}

/// 앱이 넘긴 동영상 편집 값(채널 `edit` 맵). 좌표·순서 계약은 KIT-1127-2 api.md:
/// 방향 맞춤 → 뒤집기 → 회전 → 자르기 → 색 행렬 → 덧그림 → 움직이는 덧그림 → 크기 맞춤.
struct VideoEditSpec {
    /// 시계 방향 각도. 90 배수가 아니면 회전한 그림을 덮는 상자가 자르기 기준.
    let rotationDegrees: Double
    let flipHorizontal: Bool
    /// 0~1 정규화(왼쪽 위 기준), 회전·뒤집기를 적용한 화면 기준.
    let cropRect: CGRect?
    /// 4x5 행 우선 20개, Flutter ColorFilter.matrix 와 같은 형식(더하는 값 0~255).
    let colorMatrix: [CGFloat]?
    /// 투명 PNG. 자른 화면 전체에 늘려 얹는다.
    let overlayPath: String?
    /// 움직이는 덧그림들(멈춘 덧그림 위에 순서대로).
    let motions: [VideoEditMotionSpec]

    static let colorMatrixCount = 20

    init?(_ map: [String: Any]?) {
        guard let map = map else { return nil }
        rotationDegrees = (map["rotationDegrees"] as? NSNumber)?.doubleValue ?? 0
        flipHorizontal = map["flipHorizontal"] as? Bool ?? false
        if let rect = map["cropRect"] as? [String: Any],
           let left = (rect["left"] as? NSNumber)?.doubleValue,
           let top = (rect["top"] as? NSNumber)?.doubleValue,
           let width = (rect["width"] as? NSNumber)?.doubleValue,
           let height = (rect["height"] as? NSNumber)?.doubleValue,
           width > 0, height > 0 {
            cropRect = CGRect(x: left, y: top, width: width, height: height)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        } else {
            cropRect = nil
        }
        if let values = map["colorMatrix"] as? [NSNumber], values.count == VideoEditSpec.colorMatrixCount {
            colorMatrix = values.map { CGFloat($0.doubleValue) }
        } else {
            colorMatrix = nil
        }
        let path = map["overlayPath"] as? String
        overlayPath = (path?.isEmpty ?? true) ? nil : path
        motions = (map["motions"] as? [[String: Any]] ?? []).compactMap { VideoEditMotionSpec($0) }
    }

    /// 아무것도 바꾸지 않으면 편집 없는 경로를 그대로 탄다.
    var isIdentity: Bool {
        let fullCrop = cropRect == nil || cropRect == CGRect(x: 0, y: 0, width: 1, height: 1)
        let noRotation = rotationDegrees.truncatingRemainder(dividingBy: 360) == 0
        return fullCrop && noRotation && !flipHorizontal && colorMatrix == nil && overlayPath == nil
            && motions.isEmpty
    }
}

/// 한 프레임에 편집을 적용한다. 비트레이트·프리셋(HDR) 두 경로가 같이 쓴다.
final class EditPipeline {
    private static let degreesToRadians = Double.pi / 180
    private static let fullTurn = 360.0
    private static let rightAngle = 90.0
    private static let colorScale: CGFloat = 255

    private let spec: VideoEditSpec
    private let orientation: CGImagePropertyOrientation
    private let overlay: CIImage?
    private let motions: [MotionOverlay]

    /// 편집한 화면 크기(자른 뒤, 크기 맞춤 전).
    let editedSize: CGSize

    init(spec: VideoEditSpec, naturalSize: CGSize, preferredTransform: CGAffineTransform) {
        self.spec = spec
        orientation = EditPipeline.orientation(of: preferredTransform)
        if let path = spec.overlayPath {
            overlay = CIImage(contentsOf: URL(fileURLWithPath: path))
        } else {
            overlay = nil
        }
        motions = spec.motions.compactMap { MotionOverlay($0) }
        let probe = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: naturalSize))
        editedSize = EditPipeline.cropped(EditPipeline.rotated(EditPipeline.flipped(
            EditPipeline.normalized(probe.oriented(orientation)), spec.flipHorizontal),
            spec.rotationDegrees), spec.cropRect).extent.size
    }

    /// [source] 는 트랙 원본 프레임(방향 정보 적용 전). [sourceIsOriented] 가 true 면
    /// 방향 맞춤을 건너뛴다. [elapsedSeconds] 는 결과 영상의 처음부터 흐른 시간(움직이는
    /// 덧그림의 장면을 고른다). 결과는 원점 (0,0), 크기 [outputSize].
    func apply(_ source: CIImage, outputSize: CGSize, sourceIsOriented: Bool = false,
               elapsedSeconds: Double = 0) -> CIImage {
        var image = EditPipeline.normalized(sourceIsOriented ? source : source.oriented(orientation))
        image = EditPipeline.flipped(image, spec.flipHorizontal)
        image = EditPipeline.rotated(image, spec.rotationDegrees)
        image = EditPipeline.cropped(image, spec.cropRect)
        if let matrix = spec.colorMatrix {
            image = EditPipeline.colorMatrixed(image, matrix)
        }
        let size = image.extent.size
        if let overlay = overlay, overlay.extent.width > 0, overlay.extent.height > 0 {
            let fitted = EditPipeline.normalized(overlay).transformed(by: CGAffineTransform(
                scaleX: size.width / overlay.extent.width, y: size.height / overlay.extent.height))
            image = fitted.composited(over: image)
        }
        for motion in motions {
            if let frame = motion.frame(at: elapsedSeconds, in: size) {
                image = frame.composited(over: image)
            }
        }
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: outputSize.width / max(size.width, 1), y: outputSize.height / max(size.height, 1)))
        return scaled.cropped(to: CGRect(origin: .zero, size: outputSize))
    }

    /// 프리셋(HDR) 경로용 영상 합성. [asset] 은 PresetComposition 이 만든 자산(구간 반영).
    /// 출력 크기 = 편집한 화면(짝수), 크기 맞춤은 프리셋이 한다.
    func videoComposition(for asset: AVAsset, frameRate: Int?) -> AVVideoComposition {
        let size = EditPipeline.evenSize(editedSize)
        let composition = AVMutableVideoComposition(asset: asset) { request in
            // 프리셋 경로의 자산은 보낼 구간만 담아 0 에서 시작한다.
            let edited = self.apply(request.sourceImage, outputSize: size,
                                    sourceIsOriented: EditPipeline.compositionSourceIsOriented,
                                    elapsedSeconds: max(request.compositionTime.seconds, 0))
            request.finish(with: edited, context: nil)
        }
        composition.renderSize = size
        if let frameRate = frameRate, frameRate > 0 {
            composition.frameDuration = CMTimeMake(value: 1, timescale: Int32(frameRate))
        }
        return composition
    }

    /// applyingCIFiltersWithHandler 의 sourceImage 가 이미 방향 맞춤된 상태인지(하네스로 확인).
    static let compositionSourceIsOriented = true

    private static let evenAlignment = 2

    static func evenSize(_ size: CGSize) -> CGSize {
        func even(_ value: CGFloat) -> CGFloat {
            let rounded = Int(value.rounded())
            return CGFloat(max(rounded - rounded % evenAlignment, evenAlignment))
        }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    // MARK: - 단계

    private static func normalized(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x,
                                                y: -image.extent.origin.y))
    }

    private static func flipped(_ image: CIImage, _ flip: Bool) -> CIImage {
        guard flip else { return image }
        return normalized(image.transformed(by: CGAffineTransform(scaleX: -1, y: 1)))
    }

    /// 시계 방향 회전. Core Image 는 y 가 위로 커지므로 각도 부호를 바꾼다.
    private static func rotated(_ image: CIImage, _ degrees: Double) -> CIImage {
        let turn = degrees.truncatingRemainder(dividingBy: fullTurn)
        guard turn != 0 else { return image }
        let radians = CGFloat(-turn * degreesToRadians)
        let center = CGPoint(x: image.extent.midX, y: image.extent.midY)
        let transform = CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: radians)
            .translatedBy(x: -center.x, y: -center.y)
        var rotated = image.transformed(by: transform)
        if turn.truncatingRemainder(dividingBy: rightAngle) == 0 {
            // 90 배수는 픽셀 경계에 맞춘다(반올림 오차로 1px 테두리가 생기지 않게).
            rotated = rotated.cropped(to: rotated.extent.integral)
        }
        return normalized(rotated)
    }

    /// 정규화 자르기(왼쪽 위 기준)를 Core Image 좌표(왼쪽 아래 기준)로 바꿔 자른다.
    private static func cropped(_ image: CIImage, _ rect: CGRect?) -> CIImage {
        guard let rect = rect else { return image }
        let width = image.extent.width
        let height = image.extent.height
        let target = CGRect(x: rect.minX * width,
                            y: (1 - rect.maxY) * height,
                            width: rect.width * width,
                            height: rect.height * height).integral
        return normalized(image.cropped(to: target))
    }

    /// Flutter ColorFilter.matrix 와 같게 감마(sRGB) 공간에서 곱한다.
    private static func colorMatrixed(_ image: CIImage, _ m: [CGFloat]) -> CIImage {
        let gamma = image.applyingFilter("CILinearToSRGBToneCurve")
        let mixed = gamma.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: m[0], y: m[1], z: m[2], w: m[3]),
            "inputGVector": CIVector(x: m[5], y: m[6], z: m[7], w: m[8]),
            "inputBVector": CIVector(x: m[10], y: m[11], z: m[12], w: m[13]),
            "inputAVector": CIVector(x: m[15], y: m[16], z: m[17], w: m[18]),
            "inputBiasVector": CIVector(x: m[4] / colorScale, y: m[9] / colorScale,
                                        z: m[14] / colorScale, w: m[19] / colorScale),
        ])
        return mixed.applyingFilter("CISRGBToneCurveToLinear").cropped(to: image.extent)
    }

    /// 트랙 preferredTransform → 사진 방향. 아이폰 세로 영상은 .right.
    private static func orientation(of t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a, t.b, t.c, t.d) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        case (-1, 0, 0, 1): return .upMirrored
        case (1, 0, 0, -1): return .downMirrored
        case (0, 1, 1, 0): return .leftMirrored
        case (0, -1, -1, 0): return .rightMirrored
        default: return .up
        }
    }
}

/// 되풀이해 움직이는 덧그림. 장면 그림은 처음에 한 번 읽어 둔다.
private final class MotionOverlay {
    private static let msPerSecond = 1000.0

    private let frames: [CIImage]
    private let durationsMs: [Int]
    private let totalMs: Int
    private let rect: CGRect
    private let startMs: Int?
    private let endMs: Int?
    private let fadeMs: Int

    init?(_ spec: VideoEditMotionSpec) {
        var loaded: [CIImage] = []
        var durations: [Int] = []
        for (path, duration) in zip(spec.framePaths, spec.durationsMs) {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            loaded.append(CIImage(cgImage: image))
            durations.append(duration)
        }
        guard !loaded.isEmpty else { return nil }
        frames = loaded
        durationsMs = durations
        totalMs = max(durations.reduce(0, +), 1)
        rect = spec.rect
        startMs = spec.startMs
        endMs = spec.endMs
        fadeMs = spec.fadeMs
    }

    /// 구간 처음·끝에서의 불투명도(0~1).
    private func alpha(at elapsedMs: Int) -> CGFloat {
        guard fadeMs > 0 else { return 1 }
        var value: CGFloat = 1
        if let startMs = startMs {
            value = min(value, CGFloat(elapsedMs - startMs) / CGFloat(fadeMs))
        }
        if let endMs = endMs {
            value = min(value, CGFloat(endMs - elapsedMs) / CGFloat(fadeMs))
        }
        return max(0, min(1, value))
    }

    /// [elapsedSeconds] 에 보일 장면을 [size](자른 화면) 안의 제자리에 놓은 그림. 보이는
    /// 구간 밖이면 nil. 장면은 구간이 시작한 때부터 센다.
    /// Core Image 는 아래가 원점이라 위 기준 자리를 뒤집어 놓는다.
    func frame(at elapsedSeconds: Double, in size: CGSize) -> CIImage? {
        let elapsedMs = Int((elapsedSeconds * MotionOverlay.msPerSecond).rounded(.down))
        if let startMs = startMs, elapsedMs < startMs { return nil }
        if let endMs = endMs, elapsedMs >= endMs { return nil }
        var rest = (elapsedMs - (startMs ?? 0)) % totalMs
        if rest < 0 { rest += totalMs }
        var index = frames.count - 1
        for (i, duration) in durationsMs.enumerated() {
            rest -= duration
            if rest < 0 { index = i; break }
        }
        let frame = frames[index]
        let extent = frame.extent
        let target = CGRect(x: rect.minX * size.width,
                            y: (1 - rect.maxY) * size.height,
                            width: rect.width * size.width,
                            height: rect.height * size.height)
        let placed = frame
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: target.width / max(extent.width, 1),
                                               y: target.height / max(extent.height, 1)))
            .transformed(by: CGAffineTransform(translationX: target.minX, y: target.minY))
        let opacity = alpha(at: elapsedMs)
        if opacity >= 1 { return placed }
        // 미리 곱한 색이라 네 채널을 같은 비율로 줄인다.
        return placed.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: opacity, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: opacity, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: opacity, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
        ])
    }
}
