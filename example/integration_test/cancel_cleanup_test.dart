import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_compress/video_compress.dart';

/// Cancelled or failed compressions must not leave output files behind.
///
/// The example app does not declare what this needs, so run it from an app that
/// depends on this plugin and `path_provider`, with `integration_test` as a dev
/// dependency. Put an H.264 mp4 of at least 10 seconds (1080p) at
/// `assets/source.mp4`, list it under `flutter/assets`, then run:
/// `flutter test integration_test/cancel_cleanup_test.dart -d <id>`
const _asset = 'assets/source.mp4';
const _outputDirectory = 'video_compress';
const _bitrate = 3000000;
const _shortSide = 720;
const _earlyProgress = 5.0;
const _lateProgress = 98.0;
const _lateAttempts = 5;
const _corruptedBytes = 200000;
const _corruptedSeed = 7;
const _settle = Duration(seconds: 2);

/// A hung codec must fail the test instead of blocking the run.
const _compressLimit = Duration(seconds: 45);
const _testLimit = Timeout(Duration(seconds: 60));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late File source;

  Future<Directory> outputs() async {
    final base = Platform.isAndroid
        ? (await getExternalStorageDirectory())!
        : Directory.systemTemp;
    return Directory('${base.path}/$_outputDirectory');
  }

  Future<List<String>> leftovers() async {
    await Future<void>.delayed(_settle);
    final directory = await outputs();
    if (!directory.existsSync()) return const [];
    return [
      for (final entry in directory.listSync())
        if (entry is File && !entry.path.endsWith('.jpg'))
          '${entry.uri.pathSegments.last} (${entry.lengthSync()} bytes)',
    ];
  }

  setUp(() async {
    final directory = await outputs();
    if (directory.existsSync()) directory.deleteSync(recursive: true);
    directory.createSync(recursive: true);
    final data = await rootBundle.load(_asset);
    source = File('${Directory.systemTemp.path}/source.mp4')
      ..writeAsBytesSync(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  });

  /// Compresses [path] and cancels once progress reaches [cancelAt].
  Future<(MediaInfo?, double)> compress(
    String path, {
    double? cancelAt,
    int? targetBitrate,
    VideoEdit? edit,
  }) async {
    var reached = 0.0;
    var cancelled = false;
    VideoCompress.compressProgress$.subscribe((progress) {
      reached = max(reached, progress);
      if (cancelAt != null && !cancelled && progress >= cancelAt) {
        cancelled = true;
        VideoCompress.cancelCompression();
      }
    });
    try {
      final info = await VideoCompress.compressVideo(
        path,
        quality: VideoQuality.Res1280x720Quality,
        includeAudio: true,
        targetBitrate: targetBitrate,
        maxShortSide: targetBitrate == null ? null : _shortSide,
        edit: edit,
      ).timeout(_compressLimit, onTimeout: () {
        VideoCompress.cancelCompression();
        throw TimeoutException('compressVideo did not answer', _compressLimit);
      });
      return (info, reached);
    } finally {
      VideoCompress.compressProgress$.subscribe(null);
    }
  }

  testWidgets('a finished compression keeps its output', (_) async {
    final (info, _) = await compress(source.path, targetBitrate: _bitrate);
    expect(info?.isCancel, isNot(true));
    expect(info!.file!.lengthSync(), greaterThan(0));
    expect(await leftovers(), hasLength(1));
  }, timeout: _testLimit);

  testWidgets('cancel during a bitrate compression leaves nothing', (_) async {
    final (_, reached) = await compress(source.path,
        cancelAt: _earlyProgress, targetBitrate: _bitrate);
    expect(reached, greaterThanOrEqualTo(_earlyProgress));
    expect(await leftovers(), isEmpty);
  }, timeout: _testLimit);

  testWidgets('cancel during a preset compression leaves nothing', (_) async {
    final (_, reached) =
        await compress(source.path, cancelAt: _earlyProgress);
    expect(reached, greaterThanOrEqualTo(_earlyProgress));
    expect(await leftovers(), isEmpty);
  }, timeout: _testLimit);

  testWidgets('cancel near the end never leaves a cancelled output', (_) async {
    for (var attempt = 0; attempt < _lateAttempts; attempt++) {
      final (info, _) = await compress(source.path,
          cancelAt: _lateProgress, targetBitrate: _bitrate);
      final kept = info != null && info.isCancel != true;
      final files = await leftovers();
      debugPrintSynchronously(
          'LATE attempt=$attempt kept=$kept files=${files.length}');
      expect(files, hasLength(kept ? 1 : 0));
      for (final entry in (await outputs()).listSync()) {
        entry.deleteSync();
      }
    }
  }, timeout: _testLimit);

  testWidgets('cancel during an edited compression leaves nothing', (_) async {
    if (!VideoEdit.supported) return;
    await compress(source.path,
        cancelAt: _earlyProgress,
        targetBitrate: _bitrate,
        edit: const VideoEdit(rotationDegrees: 90));
    expect(await leftovers(), isEmpty);
  }, timeout: _testLimit);

  testWidgets('a compression that fails midway leaves nothing', (_) async {
    final bytes = source.readAsBytesSync();
    final random = Random(_corruptedSeed);
    final start = bytes.length ~/ 2;
    for (var i = 0; i < _corruptedBytes; i++) {
      bytes[start + i] = random.nextInt(256);
    }
    final broken = File('${Directory.systemTemp.path}/broken.mp4')
      ..writeAsBytesSync(bytes);
    final (info, reached) =
        await compress(broken.path, targetBitrate: _bitrate);
    final files = await leftovers();
    debugPrintSynchronously('BROKEN result=${info == null ? 'none' : 'output'} '
        'progress=$reached files=$files');
    expect(files, hasLength(info == null ? 0 : 1));
  }, timeout: _testLimit);
}
