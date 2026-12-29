import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_compress/video_compress.dart';

const _input = '/input.mp4';
const _output = '/output.mp4';
const _compress = 'compressVideo';
const _cancel = 'cancelCompression';
const _progress = 'updateProgress';
const _channel = MethodChannel('video_compress');
const _rate = 3000000;
const _info = 'getMediaInfo';
const _videoKey = 'videoCodec';
const _audioKey = 'audioCodec';
const _rateKey = 'bitrate';
const _avc = 'video/avc';
const _aac = 'audio/mp4a-latm';
const _silentAvc = 'avc1';
const _side = 1080;
const _start = 2;
const _tail = 3;
const _fps = 24;
const _duration = 500;
const _result = {
  'path': _output,
  'duration': _duration,
  'isCancel': false,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final progress = <double>[];

  setUp(() {
    VideoCompress.compressProgress$.subscribe(progress.add);
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return jsonEncode(_result);
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    VideoCompress.compressProgress$.subscribe(null);
    calls.clear();
    progress.clear();
  });

  test('한 번의 정보 요청으로 영상과 음성 코덱, 전체 평균 비트레이트를 읽는다', () async {
    const metadata = {..._result, _videoKey: _avc, _audioKey: _aac, _rateKey: _rate};
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return jsonEncode(metadata);
    });
    final info = await VideoCompress.getMediaInfo(_input);
    expect(calls.single.method, _info);
    expect(info.videoCodec, _avc);
    expect(info.audioCodec, _aac);
    expect(info.bitrate, _rate);
    expect(info.toJson(), containsPair(_rateKey, _rate));
    expect(info.toJson(), containsPair(_videoKey, _avc));
    expect(info.toJson(), containsPair(_audioKey, _aac));
  });

  test('무음과 이전 응답에서 없는 정보는 null로 남는다', () async {
    final silent = MediaInfo.fromJson({..._result, _videoKey: _silentAvc});
    expect(silent.videoCodec, _silentAvc);
    expect(silent.audioCodec, isNull);
    final legacy = await VideoCompress.getMediaInfo(_input);
    expect(legacy.videoCodec, isNull);
    expect(legacy.audioCodec, isNull);
    expect(legacy.bitrate, isNull);
  });

  test('화면 편집 없이 목표 비트레이트와 구간, 음소거, 프레임 수를 전달한다', () async {
    final info = await VideoCompress.compressVideo(
      _input,
      targetBitrate: _rate,
      maxShortSide: _side,
      startTime: _start,
      duration: _tail,
      includeAudio: false,
      frameRate: _fps,
    );
    expect(calls.single.method, _compress);
    expect(calls.single.arguments, {
      'path': _input,
      'quality': VideoQuality.DefaultQuality.index,
      'deleteOrigin': false,
      'startTime': _start,
      'duration': _tail,
      'includeAudio': false,
      'frameRate': _fps,
      'targetBitrate': _rate,
      'maxShortSide': _side,
    });
    expect(info?.file?.path, _output);
    expect(info?.duration, _duration);
    expect(info?.isCancel, isFalse);
  });

  test('프리셋 호출에는 목표 비트레이트와 화면 편집을 넣지 않는다', () async {
    const quality = VideoQuality.HighestQuality;
    const defaultFps = 30;
    await VideoCompress.compressVideo(_input, quality: quality);
    final args = calls.single.arguments as Map;
    expect(args['quality'], quality.index);
    expect(args['frameRate'], defaultFps);
    expect(args['targetBitrate'], isNull);
    expect(args.containsKey('edit'), isFalse);
  });

  test('화면 편집 값은 비트레이트와 함께 전달한다', () async {
    const edit = VideoEdit(flipHorizontal: true);
    await VideoCompress.compressVideo(_input, targetBitrate: _rate, edit: edit);
    expect(calls.single.arguments['edit'], edit.toMap());
    expect(calls.single.arguments['targetBitrate'], _rate);
  });

  test('연타를 막고 취소한 압축이 응답하는 즉시 다음 압축을 받는다', () async {
    final pending = Completer<String?>();
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      if (call.method == _cancel) return false;
      if (!pending.isCompleted) return pending.future;
      return jsonEncode(_result);
    });
    final first = VideoCompress.compressVideo(_input, targetBitrate: _rate);
    expect(await VideoCompress.compressVideo(_input), isNull);
    expect(VideoCompress.isCompressing, isTrue);
    await VideoCompress.cancelCompression();
    expect(VideoCompress.isCompressing, isTrue);
    pending.complete(null);
    expect(await first, isNull);
    expect(VideoCompress.isCompressing, isFalse);
    final next = await VideoCompress.compressVideo(_input, targetBitrate: _rate);
    expect(next?.path, _output);
    expect(calls.map((call) => call.method), [_compress, _cancel, _compress]);
    expect(VideoCompress.lastCompressError, isNull);
  });

  test('실패 뒤 같은 인자로 다시 압축할 수 있다', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return calls.length == 1 ? null : jsonEncode(_result);
    });
    expect(await VideoCompress.compressVideo(_input, targetBitrate: _rate), isNull);
    expect(VideoCompress.isCompressing, isFalse);
    expect(VideoCompress.lastCompressError, isNotNull);
    final next = await VideoCompress.compressVideo(_input, targetBitrate: _rate);
    expect(next?.isCancel, isFalse);
    expect(calls.first.arguments, calls.last.arguments);
    expect(VideoCompress.lastCompressError, isNull);
  });

  test('압축 중 앱을 내리고 구독을 해제하면 늦은 알림은 무시하고 결과는 받는다', () async {
    final pending = Completer<String?>();
    final binding = TestWidgetsFlutterBinding.instance;
    messenger.setMockMethodCallHandler(_channel, (call) => pending.future);
    final request = VideoCompress.compressVideo(_input, targetBitrate: _rate);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    try {
      VideoCompress.compressProgress$.subscribe(null);
      const late = MethodCall(_progress, 75.0);
      final data = _channel.codec.encodeMethodCall(late);
      await messenger.handlePlatformMessage(_channel.name, data, null);
      expect(progress, isEmpty);
      expect(VideoCompress.isCompressing, isTrue);
    } finally {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      pending.complete(jsonEncode(_result));
    }
    expect((await request)?.path, _output);
    expect(VideoCompress.isCompressing, isFalse);
  });

  test('Android 숫자와 iOS 문자열 진행 알림을 모두 전달한다', () async {
    const values = [12.5, '100.0'];
    for (final value in values) {
      final data = _channel.codec.encodeMethodCall(MethodCall(_progress, value));
      await messenger.handlePlatformMessage(_channel.name, data, null);
    }
    expect(progress, [12.5, 100.0]);
  });

  test('미디어 정보, 썸네일, 캐시 삭제의 반환 형식을 유지한다', () async {
    const info = 'getMediaInfo';
    const thumbnail = 'getByteThumbnail';
    const file = 'getFileThumbnail';
    const clear = 'deleteAllCache';
    final bytes = Uint8List.fromList([1, 2]);
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        info => jsonEncode(_result),
        thumbnail => bytes,
        file => _output,
        clear => true,
        _ => fail(call.method),
      };
    });
    expect((await VideoCompress.getMediaInfo(_input)).duration, _duration);
    expect(await VideoCompress.getByteThumbnail(_input), bytes);
    expect((await VideoCompress.getFileThumbnail(_input)).path, _output);
    expect(await VideoCompress.deleteAllCache(), isTrue);
    expect(calls.map((call) => call.method), [info, thumbnail, file, clear]);
  });
}
