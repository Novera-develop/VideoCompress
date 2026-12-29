import 'dart:io';

class MediaInfo {
  static const _videoCodec = 'videoCodec';
  static const _audioCodec = 'audioCodec';
  static const _bitrate = 'bitrate';

  String? videoCodec;
  String? audioCodec;
  int? bitrate;
  String? path;
  String? title;
  String? author;
  int? width;
  int? height;

  /// [Android] API level 17
  int? orientation;

  /// bytes
  int? filesize; // filesize
  /// milliseconds
  double? duration;
  bool? isCancel;
  File? file;

  MediaInfo({
    required this.path,
    this.title,
    this.author,
    this.width,
    this.height,
    this.orientation,
    this.filesize,
    this.duration,
    this.isCancel,
    this.file,
    this.videoCodec,
    this.audioCodec,
    this.bitrate,
  });

  MediaInfo.fromJson(Map<String, dynamic> json) {
    if (json[_videoCodec] is String) videoCodec = json[_videoCodec];
    if (json[_audioCodec] is String) audioCodec = json[_audioCodec];
    if (json[_bitrate] is int) bitrate = json[_bitrate];
    path = json['path'];
    title = json['title'];
    author = json['author'];
    width = json['width'];
    height = json['height'];
    orientation = json['orientation'];
    filesize = json['filesize'];
    duration = double.tryParse('${json['duration']}');
    isCancel = json['isCancel'];
    file = File(path!);
  }

  Map<String, dynamic> toJson() {
    final data = <String, dynamic>{};
    if (videoCodec != null) data[_videoCodec] = videoCodec;
    if (audioCodec != null) data[_audioCodec] = audioCodec;
    if (bitrate != null) data[_bitrate] = bitrate;
    data['path'] = path;
    data['title'] = title;
    data['author'] = author;
    data['width'] = width;
    data['height'] = height;
    if (orientation != null) {
      data['orientation'] = orientation;
    }
    data['filesize'] = filesize;
    data['duration'] = duration;
    if (isCancel != null) {
      data['isCancel'] = isCancel;
    }
    data['file'] = File(path!).toString();
    return data;
  }
}
