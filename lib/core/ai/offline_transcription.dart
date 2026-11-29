import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../models/content_document.dart';

class OfflineTranscriptionException implements Exception {
  OfflineTranscriptionException(this.message);

  final String message;

  @override
  String toString() => message;
}

enum OfflineAsrEngine { automatic, whisper }

class OfflineModelManager {
  const OfflineModelManager();

  static const Map<String, int> modelSizes = {
    'en': 70898967,
    'zh': 68292271,
    'ja': 72114806,
    'whisper': 103609903,
  };

  static const _voskModels = <String, ({String name, String url, int size})>{
    'en': (
      name: 'vosk-model-small-en-us-0.15',
      url: 'https://alphacephei.com/vosk/models/vosk-model-small-en-us-0.15.zip',
      size: 41205931,
    ),
    'zh': (
      name: 'vosk-model-small-cn-0.22',
      url: 'https://alphacephei.com/vosk/models/vosk-model-small-cn-0.22.zip',
      size: 43898754,
    ),
  };

  static const _moonshineBase =
      'https://huggingface.co/csukuangfj2/sherpa-onnx-moonshine-tiny-ja-quantized-2026-02-27/resolve/main';
  static const _moonshineFiles = <({String name, int size})>[
    (name: 'encoder_model.ort', size: 13238184),
    (name: 'decoder_model_merged.ort', size: 58327272),
    (name: 'tokens.txt', size: 549350),
  ];

  static const _whisperBase =
      'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main';
  static const _whisperFiles = <({String name, int size})>[
    (name: 'tiny-encoder.int8.onnx', size: 12937772),
    (name: 'tiny-decoder.int8.onnx', size: 89855401),
    (name: 'tiny-tokens.txt', size: 816730),
  ];

  Future<Directory> _modelsRoot() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/models');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<String> ensureVoskModel(
    String language, {
    void Function(String message, double? progress)? onProgress,
  }) async {
    final description = _voskModels[language];
    if (description == null) {
      throw OfflineTranscriptionException('Vosk 暂不支持该语言');
    }
    final root = await _modelsRoot();
    final target = Directory('${root.path}/vosk/${description.name}');
    if (await Directory('${target.path}/conf').exists()) {
      return target.path;
    }
    final temp = await getTemporaryDirectory();
    final zip = File('${temp.path}/${description.name}.zip');
    onProgress?.call('下载 ${description.name}（${_mb(description.size)}）…', 0);
    await _download(
      Uri.parse(description.url),
      zip,
      onProgress: (received, total) => onProgress?.call(
        '下载 ${description.name}…',
        total > 0 ? received / total : null,
      ),
    );
    onProgress?.call('解压模型…', null);
    final bytes = await zip.readAsBytes();
    await compute(_unzipModel, {
      'bytes': bytes,
      'target': '${root.path}/vosk',
    });
    if (await zip.exists()) {
      await zip.delete();
    }
    if (!await Directory('${target.path}/conf').exists()) {
      throw OfflineTranscriptionException('Vosk 模型解压失败');
    }
    return target.path;
  }

  Future<Directory> ensureMoonshineJa({
    void Function(String message, double? progress)? onProgress,
  }) async {
    final root = await _modelsRoot();
    final target = Directory('${root.path}/moonshine-tiny-ja');
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    final total = _moonshineFiles.fold<int>(0, (sum, file) => sum + file.size);
    var baseReceived = 0;
    for (final file in _moonshineFiles) {
      final destination = File('${target.path}/${file.name}');
      final existing = await destination.exists() ? await destination.length() : 0;
      if (existing == file.size) {
        baseReceived += file.size;
        continue;
      }
      final currentBase = baseReceived;
      await _download(
        Uri.parse('$_moonshineBase/${file.name}'),
        destination,
        onProgress: (received, size) => onProgress?.call(
          '下载 Moonshine ${file.name}…',
          total > 0 ? (currentBase + received) / total : null,
        ),
      );
      baseReceived += file.size;
    }
    return target;
  }

  Future<bool> isVoskModelReady(String language) async {
    final description = _voskModels[language];
    if (description == null) {
      return false;
    }
    final root = await _modelsRoot();
    return Directory('${root.path}/vosk/${description.name}/conf').exists();
  }

  Future<bool> isMoonshineReady() async {
    final root = await _modelsRoot();
    final dir = Directory('${root.path}/moonshine-tiny-ja');
    for (final file in _moonshineFiles) {
      final current = File('${dir.path}/${file.name}');
      if (!await current.exists() || await current.length() != file.size) {
        return false;
      }
    }
    return true;
  }

  Future<int> storedBytes(String language) async {
    final root = await _modelsRoot();
    if (language == 'whisper') {
      return _directoryBytes(Directory('${root.path}/whisper-tiny-int8'));
    }
    if (language == 'ja') {
      return _directoryBytes(Directory('${root.path}/moonshine-tiny-ja'));
    }
    final description = _voskModels[language];
    if (description == null) {
      return 0;
    }
    return _directoryBytes(Directory('${root.path}/vosk/${description.name}'));
  }

  Future<void> deleteVoskModel(String language) async {
    final description = _voskModels[language];
    if (description == null) {
      return;
    }
    final root = await _modelsRoot();
    final dir = Directory('${root.path}/vosk/${description.name}');
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<void> deleteMoonshineModel() async {
    final root = await _modelsRoot();
    final dir = Directory('${root.path}/moonshine-tiny-ja');
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<int> _directoryBytes(Directory dir) async {
    if (!await dir.exists()) {
      return 0;
    }
    var total = 0;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  Future<Directory> ensureWhisperTiny({
    void Function(String message, double? progress)? onProgress,
  }) async {
    final root = await _modelsRoot();
    final target = Directory('${root.path}/whisper-tiny-int8');
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    final total = _whisperFiles.fold<int>(0, (sum, file) => sum + file.size);
    var baseReceived = 0;
    for (final file in _whisperFiles) {
      final destination = File('${target.path}/${file.name}');
      final existing = await destination.exists() ? await destination.length() : 0;
      if (existing == file.size) {
        baseReceived += file.size;
        continue;
      }
      final currentBase = baseReceived;
      await _download(
        Uri.parse('$_whisperBase/${file.name}'),
        destination,
        onProgress: (received, size) => onProgress?.call(
          '下载 Whisper ${file.name}…',
          total > 0 ? (currentBase + received) / total : null,
        ),
      );
      baseReceived += file.size;
    }
    return target;
  }

  Future<bool> isWhisperReady() async {
    final root = await _modelsRoot();
    final dir = Directory('${root.path}/whisper-tiny-int8');
    for (final file in _whisperFiles) {
      final current = File('${dir.path}/${file.name}');
      if (!await current.exists() || await current.length() != file.size) {
        return false;
      }
    }
    return true;
  }

  Future<void> deleteWhisperModel() async {
    final root = await _modelsRoot();
    final dir = Directory('${root.path}/whisper-tiny-int8');
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<void> _download(
    Uri uri,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', uri);
      request.headers['User-Agent'] =
          'LangLearn/0.15 (personal language learning app)';
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw OfflineTranscriptionException(
          '模型下载失败 HTTP ${response.statusCode}',
        );
      }
      final total = response.contentLength ?? 0;
      var received = 0;
      final sink = destination.openWrite();
      try {
        await for (final chunk in response.stream) {
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
      } finally {
        await sink.close();
      }
      if (total > 0 && received != total) {
        throw OfflineTranscriptionException('模型下载不完整');
      }
    } finally {
      client.close();
    }
  }

  static String _mb(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(0)}MB';
}

void _unzipModel(Map<String, dynamic> args) {
  final bytes = args['bytes'] as List<int>;
  final target = args['target'] as String;
  final archive = ZipDecoder().decodeBytes(bytes);
  for (final file in archive) {
    if (!file.isFile) {
      continue;
    }
    final name = file.name.replaceAll('\\', '/');
    if (name.contains('..') || name.startsWith('/')) {
      continue;
    }
    final output = File('$target/$name');
    output.parent.createSync(recursive: true);
    output.writeAsBytesSync(file.content as List<int>);
  }
}

class OfflineTranscriptionService {
  const OfflineTranscriptionService();

  static const _channel = MethodChannel('langlearn/offline_asr');
  static const _models = OfflineModelManager();
  static Future<void>? _sherpaInitialization;

  Future<String> decodeToWav(String inputPath) async {
    final temp = await getTemporaryDirectory();
    final wav = File(
      '${temp.path}/decode_${DateTime.now().millisecondsSinceEpoch}.wav',
    );
    await _channel.invokeMethod<String>('decodeToWav', {
      'inputPath': inputPath,
      'outputPath': wav.path,
    });
    return wav.path;
  }

  Future<ContentDocument> transcribe({
    required String mediaPath,
    required String language,
    required String title,
    OfflineAsrEngine engine = OfflineAsrEngine.automatic,
    void Function(String message, double? progress)? onProgress,
  }) async {
    final file = File(mediaPath);
    if (!await file.exists()) {
      throw OfflineTranscriptionException('媒体文件不存在');
    }
    final temp = await getTemporaryDirectory();
    final wav = File(
      '${temp.path}/offline_asr_${DateTime.now().millisecondsSinceEpoch}.wav',
    );
    String modelPath;
    Directory? moonshinePath;
    Directory? whisperPath;
    var engineName = 'Vosk';
    if (engine == OfflineAsrEngine.whisper) {
      whisperPath = await _models.ensureWhisperTiny(onProgress: onProgress);
      modelPath = whisperPath.path;
      engineName = 'Whisper Tiny';
    } else if (language == 'en' || language == 'zh') {
      modelPath = await _models.ensureVoskModel(language, onProgress: onProgress);
    } else if (language == 'ja') {
      moonshinePath = await _models.ensureMoonshineJa(onProgress: onProgress);
      modelPath = moonshinePath.path;
      engineName = 'Moonshine';
    } else {
      throw OfflineTranscriptionException('离线识别暂只支持英语、中文、日语');
    }
    try {
      onProgress?.call('提取音频…', null);
      await _channel.invokeMethod<String>('decodeToWav', {
        'inputPath': mediaPath,
        'outputPath': wav.path,
      });
      onProgress?.call('语音识别中…', null);
      final segments = whisperPath != null
          ? await _transcribeWhisper(whisperPath, wav.path, language)
          : language == 'ja'
          ? await _transcribeMoonshine(moonshinePath!, wav.path)
          : await _transcribeVosk(modelPath, wav.path, language);
      if (segments.isEmpty) {
        throw OfflineTranscriptionException('没有识别到语音内容');
      }
      return ContentDocument(
        meta: ContentMeta(
          title: title,
          source: '离线听写 · $engineName',
          language: language,
          durationMs: segments.last.endMs,
        ),
        segments: segments,
      );
    } finally {
      if (await wav.exists()) {
        await wav.delete();
      }
    }
  }

  Future<List<ContentSegment>> _transcribeVosk(
    String modelPath,
    String wavPath,
    String language,
  ) async {
    final rawResults = await _channel.invokeListMethod<String>(
      'voskTranscribe',
      {'modelPath': modelPath, 'wavPath': wavPath},
    );
    if (rawResults == null) {
      return const [];
    }
    final segments = <ContentSegment>[];
    for (final raw in rawResults) {
      Map<dynamic, dynamic>? decoded;
      try {
        final value = jsonDecode(raw);
        if (value is Map) {
          decoded = value;
        }
      } catch (_) {
        continue;
      }
      if (decoded == null) {
        continue;
      }
      final words = decoded['result'];
      if (words is List && words.isNotEmpty) {
        final starts = <double>[];
        final ends = <double>[];
        final pieces = <String>[];
        for (final word in words.whereType<Map>()) {
          final start = (word['start'] as num?)?.toDouble();
          final end = (word['end'] as num?)?.toDouble();
          final text = (word['word'] as String? ?? '').trim();
          if (start == null || end == null || text.isEmpty) {
            continue;
          }
          starts.add(start);
          ends.add(end);
          pieces.add(text);
        }
        if (pieces.isEmpty) {
          continue;
        }
        final text = language == 'zh' ? pieces.join() : pieces.join(' ');
        segments.add(
          ContentSegment(
            index: segments.length,
            startMs: (starts.first * 1000).round(),
            endMs: (ends.last * 1000).round(),
            text: text,
          ),
        );
      } else {
        final text = (decoded['text'] as String? ?? '').trim();
        if (text.isEmpty) {
          continue;
        }
        final start = segments.isEmpty ? 0 : segments.last.endMs;
        segments.add(
          ContentSegment(
            index: segments.length,
            startMs: start,
            endMs: start + 3000,
            text: text,
          ),
        );
      }
    }
    return segments;
  }

  Future<List<ContentSegment>> _transcribeMoonshine(
    Directory modelDir,
    String wavPath,
  ) async {
    await (_sherpaInitialization ??= sherpa.initBindingsAsync());
    final recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          moonshine: sherpa.OfflineMoonshineModelConfig(
            encoder: '${modelDir.path}/encoder_model.ort',
            mergedDecoder: '${modelDir.path}/decoder_model_merged.ort',
          ),
          tokens: '${modelDir.path}/tokens.txt',
          numThreads: 2,
          debug: false,
        ),
      ),
    );
    try {
      final wave = sherpa.readWave(wavPath);
      const chunkSeconds = 20;
      final chunkSize = wave.sampleRate * chunkSeconds;
      final segments = <ContentSegment>[];
      var offset = 0;
      while (offset < wave.samples.length) {
        final end = (offset + chunkSize).clamp(0, wave.samples.length);
        final stream = recognizer.createStream();
        try {
          stream.acceptWaveform(
            samples: Float32List.sublistView(wave.samples, offset, end),
            sampleRate: wave.sampleRate,
          );
          recognizer.decode(stream);
          final text = recognizer.getResult(stream).text.trim();
          if (text.isNotEmpty) {
            _appendJapaneseSegments(
              segments,
              text,
              (offset / wave.sampleRate * 1000).round(),
              (end / wave.sampleRate * 1000).round(),
            );
          }
        } finally {
          stream.free();
        }
        offset = end;
      }
      return segments;
    } finally {
      recognizer.free();
    }
  }

  Future<List<ContentSegment>> _transcribeWhisper(
    Directory modelDir,
    String wavPath,
    String language,
  ) async {
    await (_sherpaInitialization ??= sherpa.initBindingsAsync());
    final recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          whisper: sherpa.OfflineWhisperModelConfig(
            encoder: '${modelDir.path}/tiny-encoder.int8.onnx',
            decoder: '${modelDir.path}/tiny-decoder.int8.onnx',
            language: language,
            task: 'transcribe',
          ),
          tokens: '${modelDir.path}/tiny-tokens.txt',
          numThreads: 1,
          debug: false,
        ),
      ),
    );
    try {
      final wave = sherpa.readWave(wavPath);
      const chunkSeconds = 20;
      final chunkSize = wave.sampleRate * chunkSeconds;
      final segments = <ContentSegment>[];
      var offset = 0;
      while (offset < wave.samples.length) {
        final end = (offset + chunkSize).clamp(0, wave.samples.length);
        final stream = recognizer.createStream();
        try {
          stream.acceptWaveform(
            samples: Float32List.sublistView(wave.samples, offset, end),
            sampleRate: wave.sampleRate,
          );
          recognizer.decode(stream);
          final text = recognizer.getResult(stream).text.trim();
          if (text.isNotEmpty) {
            _appendTextSegments(
              segments,
              text,
              (offset / wave.sampleRate * 1000).round(),
              (end / wave.sampleRate * 1000).round(),
            );
          }
        } finally {
          stream.free();
        }
        offset = end;
      }
      return segments;
    } finally {
      recognizer.free();
    }
  }

  void _appendJapaneseSegments(
    List<ContentSegment> segments,
    String text,
    int startMs,
    int endMs,
  ) {
    _appendTextSegments(segments, text, startMs, endMs);
  }

  void _appendTextSegments(
    List<ContentSegment> segments,
    String text,
    int startMs,
    int endMs,
  ) {
    final sentences = text
        .split(RegExp(r'(?<=[。！？!?])'))
        .map((sentence) => sentence.trim())
        .where((sentence) => sentence.isNotEmpty)
        .toList();
    if (sentences.length <= 1) {
      segments.add(
        ContentSegment(
          index: segments.length,
          startMs: startMs,
          endMs: endMs,
          text: text,
        ),
      );
      return;
    }
    final totalChars = sentences.fold<int>(0, (sum, s) => sum + s.length);
    var cursor = startMs;
    for (final sentence in sentences) {
      final duration = totalChars == 0
          ? (endMs - startMs) ~/ sentences.length
          : ((endMs - startMs) * sentence.length / totalChars).round();
      final sentenceEnd = (cursor + duration).clamp(cursor, endMs);
      segments.add(
        ContentSegment(
          index: segments.length,
          startMs: cursor,
          endMs: sentenceEnd,
          text: sentence,
        ),
      );
      cursor = sentenceEnd;
    }
  }
}
