import 'dart:io';
import 'dart:ui' show Rect;

/// 압축하면서 영상에 굽는 편집. 적용 순서: 원본 방향 맞춤 → 뒤집기 → 회전 → 자르기 →
/// 색 행렬 → 덧그림 → 크기 맞춤.
///
/// iOS(Core Image)·Android(Media3, 편집이 있을 때만) 모두 적용한다.
class VideoEdit {
  const VideoEdit({
    this.rotationDegrees = 0,
    this.flipHorizontal = false,
    this.cropRect,
    this.colorMatrix,
    this.overlayPath,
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
      };
}
