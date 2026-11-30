import 'dart:io';
import 'dart:ui' show Rect;

/// 영상 위에서 되풀이해 움직이는 덧그림 하나(움직이는 스티커).
///
/// [framePaths] 는 장면마다 한 장인 투명 PNG 파일이고(크기·회전은 이미 입힌 그림),
/// [durationsMs] 는 장면마다 머무는 시간이다. 한 바퀴가 끝나면 처음부터 되풀이한다.
/// [rect] 는 자른 화면 기준 0~1(왼쪽 위 기준)의 자리로, 장면 그림을 그 칸에 늘려 얹는다.
///
/// [startMs]·[endMs] 를 주면 결과 영상의 그 구간(처음부터 흐른 시간, 끝은 포함하지 않음)
/// 에서만 보인다. 장면이 한 장이면 그 구간 동안 멈춘 그림으로 보인다.
class VideoEditMotion {
  const VideoEditMotion({
    required this.framePaths,
    required this.durationsMs,
    required this.rect,
    this.startMs,
    this.endMs,
    this.fadeMs = 0,
  }) : assert(framePaths.length == durationsMs.length);

  final List<String> framePaths;
  final List<int> durationsMs;
  final Rect rect;

  /// 보이기 시작하는 시각과 사라지는 시각(결과 영상 기준 ms). null 이면 처음부터·끝까지.
  final int? startMs;
  final int? endMs;

  /// 구간의 처음과 끝에서 서서히 나타나고 사라지는 시간(ms). 0 이면 바로 바뀐다.
  /// [startMs] 가 없으면 처음에는, [endMs] 가 없으면 끝에는 걸지 않는다.
  final int fadeMs;

  Map<String, dynamic> toMap() => {
        'framePaths': framePaths,
        'durationsMs': durationsMs,
        'left': rect.left,
        'top': rect.top,
        'width': rect.width,
        'height': rect.height,
        if (startMs != null) 'startMs': startMs,
        if (endMs != null) 'endMs': endMs,
        if (fadeMs > 0) 'fadeMs': fadeMs,
      };
}

/// 압축하면서 영상에 굽는 편집. 적용 순서: 원본 방향 맞춤 → 뒤집기 → 회전 → 자르기 →
/// 색 행렬 → 덧그림 → 움직이는 덧그림 → 크기 맞춤.
///
/// iOS(Core Image)·Android(Media3, 편집이 있을 때만) 모두 적용한다.
class VideoEdit {
  const VideoEdit({
    this.rotationDegrees = 0,
    this.flipHorizontal = false,
    this.cropRect,
    this.colorMatrix,
    this.overlayPath,
    this.motions = const [],
  }) : assert(colorMatrix == null || colorMatrix.length == colorMatrixLength);

  /// 시계 방향 각도. 90 배수가 아니면 회전한 그림을 덮는 상자가 자르기 기준이고,
  /// 빈 모서리가 보이지 않게 [cropRect] 로 잘라 내는 것은 부르는 쪽 몫.
  final double rotationDegrees;

  /// 좌우 뒤집기(회전 전에 적용).
  final bool flipHorizontal;

  /// 0~1 정규화(왼쪽 위 기준), 뒤집기·회전을 적용한 화면 기준. null 이면 전체.
  final Rect? cropRect;

  /// 4x5 행 우선 20개. Flutter `ColorFilter.matrix` 와 같은 형식(더하는 값 0~255).
  final List<double>? colorMatrix;

  /// 투명 PNG 파일 경로. 자른 화면 전체에 늘려 얹는다(비율을 자른 화면과 맞출 것).
  final String? overlayPath;

  /// 움직이는 덧그림들. 멈춘 덧그림([overlayPath]) 위에 적힌 순서대로 얹는다.
  final List<VideoEditMotion> motions;

  static const int colorMatrixLength = 20;

  /// 편집을 실제로 굽는 플랫폼인지.
  static bool get supported => Platform.isIOS || Platform.isAndroid;

  Map<String, dynamic> toMap() => {
        'rotationDegrees': rotationDegrees,
        'flipHorizontal': flipHorizontal,
        if (cropRect != null)
          'cropRect': {
            'left': cropRect!.left,
            'top': cropRect!.top,
            'width': cropRect!.width,
            'height': cropRect!.height,
          },
        if (colorMatrix != null) 'colorMatrix': colorMatrix,
        if (overlayPath != null) 'overlayPath': overlayPath,
        if (motions.isNotEmpty)
          'motions': [for (final motion in motions) motion.toMap()],
      };
}
