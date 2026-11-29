import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/content_document.dart';
import 'transcription_credentials.dart';

class IflytekTranscriptionException implements Exception {
  IflytekTranscriptionException(this.message);

  final String message;

  @override
  String toString() => message;
}

class IflytekTranscriptionService {
  const IflytekTranscriptionService();

  static const _host = 'iat-api.xfyun.cn';
  static const _path = '/v2/iat';
  static const _chunkSeconds = 50;

  Future<ContentDocument> transcribe({
    required String wavPath,
    required String language,
    required String title,
    required IflytekCredentials credentials,
  }) async {
    if (!credentials.isConfigured) {
      throw IflytekTranscriptionException('请先在设置中填写讯飞 AppID / APIKey / APISecret');
    }
    final langCode = switch (language) {
      'zh' => 'zh_cn',
      'en' => 'en_us',
      _ => throw IflytekTranscriptionException('讯飞听写暂只支持中文和英语'),
    };
    final file = File(wavPath);
    if (!await file.exists()) {
      throw IflytekTranscriptionException('音频文件不存在');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length <= 44) {
      throw IflytekTranscriptionException('音频数据为空');
    }
    final pcm = bytes.sublist(44);
    const bytesPerSecond = 16000 * 2;
    final chunkBytes = _chunkSeconds * bytesPerSecond;
    final segments = <ContentSegment>[];
    var offset = 0;
    while (offset < pcm.length) {
      final end = min(offset + chunkBytes, pcm.length);
      final chunk = pcm.sublist(offset, end);
      final text = await _recognizeChunk(
        pcm: chunk,
        credentials: credentials,
        language: langCode,
      );
      final startMs = (offset / bytesPerSecond * 1000).round();
      final endMs = (end / bytesPerSecond * 1000).round();
      _appendSegments(segments, text, startMs, endMs);
      offset = end;
    }
    if (segments.isEmpty) {
      throw IflytekTranscriptionException('没有识别到语音内容');
    }
    return ContentDocument(
      meta: ContentMeta(
        title: title,
        source: '在线听写 · 讯飞',
        language: language,
        durationMs: segments.last.endMs,
      ),
      segments: segments,
    );
  }

  Future<String> _recognizeChunk({
    required List<int> pcm,
    required IflytekCredentials credentials,
    required String language,
  }) async {
    final uri = _buildUrl(credentials);
    final channel = WebSocketChannel.connect(uri);
    final completer = Completer<String>();
    final buffer = StringBuffer();
    var finished = false;
    late StreamSubscription<dynamic> subscription;
    subscription = channel.stream.listen(
      (event) {
        try {
          final decoded = jsonDecode(event.toString());
          if (decoded is! Map) {
            return;
          }
          final code = (decoded['code'] as num?)?.toInt() ?? -1;
          if (code != 0) {
            final message = decoded['message'] as String? ?? '讯飞返回错误 $code';
            if (!completer.isCompleted) {
              completer.completeError(IflytekTranscriptionException(message));
            }
            return;
          }
          final data = decoded['data'];
          if (data is Map) {
            final result = data['result'];
            if (result is Map) {
              final words = result['ws'];
              if (words is List) {
                for (final wordGroup in words) {
                  if (wordGroup is! Map) {
                    continue;
                  }
                  final candidates = wordGroup['cw'];
                  if (candidates is List && candidates.isNotEmpty) {
                    final first = candidates.first;
                    if (first is Map) {
                      buffer.write(first['w']?.toString() ?? '');
                    }
                  }
                }
              }
            }
            if ((data['status'] as num?)?.toInt() == 2) {
              finished = true;
              if (!completer.isCompleted) {
                completer.complete(buffer.toString().trim());
              }
            }
          }
        } catch (error) {
          if (!completer.isCompleted) {
            completer.completeError(error);
          }
        }
      },
      onError: (Object error) {
        if (!completer.isCompleted) {
          completer.completeError(error);
        }
      },
      onDone: () {
        if (!finished && !completer.isCompleted) {
          completer.complete(buffer.toString().trim());
        }
      },
      cancelOnError: true,
    );

    try {
      await channel.ready.timeout(const Duration(seconds: 15));
      var offset = 0;
      var first = true;
      const chunkSize = 3200;
      while (offset < pcm.length) {
        final end = min(offset + chunkSize, pcm.length);
        final isLast = end >= pcm.length;
        final frame = <String, dynamic>{
          'data': {
            'status': isLast ? 2 : (first ? 0 : 1),
            'format': 'audio/L16;rate=16000',
            'encoding': 'raw',
            'audio': base64Encode(pcm.sublist(offset, end)),
          },
        };
        if (first) {
          frame['common'] = {'app_id': credentials.appId.trim()};
          frame['business'] = {
            'language': language,
            'domain': 'iat',
            'vad_eos': 10000,
          };
          first = false;
        }
        channel.sink.add(jsonEncode(frame));
        offset = end;
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      final result = await completer.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () => throw IflytekTranscriptionException('讯飞听写超时'),
      );
      return result;
    } finally {
      await subscription.cancel();
      await channel.sink.close();
    }
  }

  Uri _buildUrl(IflytekCredentials credentials) {
    final date = HttpDate.format(DateTime.now().toUtc());
    final signatureOrigin = 'host: $_host\ndate: $date\nGET $_path HTTP/1.1';
    final signature = base64Encode(
      Hmac(sha256, utf8.encode(credentials.apiSecret.trim()))
          .convert(utf8.encode(signatureOrigin))
          .bytes,
    );
    final authorizationOrigin =
        'api_key="${credentials.apiKey.trim()}", algorithm="hmac-sha256", '
        'headers="host date request-line", signature="$signature"';
    final authorization = base64Encode(utf8.encode(authorizationOrigin));
    return Uri(
      scheme: 'wss',
      host: _host,
      path: _path,
      queryParameters: {
        'authorization': authorization,
        'date': date,
        'host': _host,
      },
    );
  }

  void _appendSegments(
    List<ContentSegment> segments,
    String text,
    int startMs,
    int endMs,
  ) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      return;
    }
    final sentences = trimmed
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
          text: trimmed,
        ),
      );
      return;
    }
    final totalChars = sentences.fold<int>(0, (sum, s) => sum + s.length);
    var cursor = startMs;
    for (var i = 0; i < sentences.length; i++) {
      final sentence = sentences[i];
      final isLast = i == sentences.length - 1;
      final duration = isLast || totalChars == 0
          ? endMs - cursor
          : ((endMs - startMs) * sentence.length / totalChars).round();
      final itemEnd = isLast
          ? max(cursor, endMs)
          : (cursor + duration).clamp(cursor, endMs);
      segments.add(
        ContentSegment(
          index: segments.length,
          startMs: cursor,
          endMs: itemEnd,
          text: sentence,
        ),
      );
      cursor = itemEnd;
    }
  }
}
