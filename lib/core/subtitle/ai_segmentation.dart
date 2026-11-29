import 'dart:convert';
import 'dart:math';

import '../ai/ai_client.dart';
import '../ai/ai_settings.dart';
import '../ai/chunk_cache.dart';
import '../language/languages.dart';
import '../models/content_document.dart';

class AiSentenceSegmenter {
  const AiSentenceSegmenter();

  static const _cache = AiChunkCache();
  static const _promptVersion = 'segmentation-v1';

  Future<List<ContentSegment>?> segment({
    required AiConfig config,
    required ContentDocument document,
    void Function(int completed, int total)? onProgress,
  }) async {
    if (!config.isConfigured || document.segments.isEmpty) {
      return null;
    }
    final chunks = _planChunks(
      document.segments,
      maxSegments: 20,
      maxChars: 1400,
    );
    final client = AiClient(config);
    final output = <ContentSegment>[];
    var completed = 0;
    Object? lastError;
    await _runChunks(chunks, 2, (chunk, _) async {
      try {
        final segmented = await _segmentChunk(
          client: client,
          chunk: chunk,
          language: document.meta.language,
        );
        output.addAll(segmented);
      } catch (error) {
        lastError = error;
      }
      completed++;
      onProgress?.call(completed, chunks.length);
    });
    if (lastError != null || output.isEmpty) {
      return null;
    }
    output.sort((a, b) {
      final byTime = a.startMs.compareTo(b.startMs);
      return byTime != 0 ? byTime : a.index.compareTo(b.index);
    });
    return [
      for (var i = 0; i < output.length; i++)
        ContentSegment(
          index: i,
          startMs: output[i].startMs,
          endMs: output[i].endMs,
          text: output[i].text,
        ),
    ];
  }

  List<List<ContentSegment>> _planChunks(
    List<ContentSegment> segments, {
    required int maxSegments,
    required int maxChars,
  }) {
    final chunks = <List<ContentSegment>>[];
    var current = <ContentSegment>[];
    var chars = 0;
    for (final segment in segments) {
      final length = segment.text.length;
      if (current.isNotEmpty &&
          (current.length >= maxSegments || chars + length > maxChars)) {
        chunks.add(current);
        current = [];
        chars = 0;
      }
      current.add(segment);
      chars += length;
    }
    if (current.isNotEmpty) {
      chunks.add(current);
    }
    return chunks;
  }

  Future<List<ContentSegment>> _segmentChunk({
    required AiClient client,
    required List<ContentSegment> chunk,
    required String language,
  }) async {
    final payload = jsonEncode(
      chunk.map((segment) => {'index': segment.index, 'text': segment.text}).toList(),
    );
    final cacheKey = _cache.keyFor(
      'sentence|$_promptVersion',
      language,
      payload,
    );
    String? raw = await _cache.read(cacheKey);
    if (raw == null) {
      raw = await client.chat(
        messages: _messages(chunk, language),
        maxTokens: 2200,
      );
      await _cache.write(cacheKey, raw);
    }
    return _parseChunk(raw, chunk);
  }

  List<Map<String, String>> _messages(
    List<ContentSegment> chunk,
    String language,
  ) {
    final payload = chunk
        .map((segment) => {'index': segment.index, 'text': segment.text})
        .toList();
    return [
      {
        'role': 'system',
        'content':
            'You are a subtitle sentence segmenter for language learners. '
            'Source language: ${readingLanguageFor(language).label} ($language). '
            'Input is a list of subtitle cues with index and text. Combine cues and '
            'split long cues into natural complete sentences, but DO NOT translate, '
            'paraphrase, reorder, or add new content. Preserve the original words. '
            'Return ONLY JSON: {"sentences":[{"text":"sentence text",'
            '"startIndex":0,"endIndex":1}]}. startIndex and endIndex are cue indices, '
            'inclusive. If one cue contains multiple sentences, return multiple '
            'entries with the same startIndex and endIndex. Every input cue index must '
            'be covered exactly once in order. Do not wrap JSON in code fences.',
      },
      {'role': 'user', 'content': payload.toString()},
    ];
  }

  List<ContentSegment> _parseChunk(
    String raw,
    List<ContentSegment> chunk,
  ) {
    var text = raw.trim();
    if (text.startsWith('```')) {
      final newline = text.indexOf('\n');
      if (newline >= 0) {
        text = text.substring(newline + 1);
      }
      if (text.endsWith('```')) {
        text = text.substring(0, text.length - 3);
      }
    }
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) {
      throw const FormatException('AI 分句没有返回 JSON');
    }
    final decoded = jsonDecode(text.substring(start, end + 1));
    if (decoded is! Map || decoded['sentences'] is! List) {
      throw const FormatException('AI 分句 JSON 缺少 sentences');
    }
    final byIndex = {for (final segment in chunk) segment.index: segment};
    final rawSentences = (decoded['sentences'] as List)
        .whereType<Map>()
        .toList();
    if (rawSentences.isEmpty) {
      throw const FormatException('AI 分句为空');
    }
    final parsed = <({String text, int startIndex, int endIndex})>[];
    for (final item in rawSentences) {
      final sentence = (item['text'] as String? ?? '').trim();
      final startIndex = (item['startIndex'] as num?)?.toInt();
      final endIndex = (item['endIndex'] as num?)?.toInt();
      if (sentence.isEmpty ||
          startIndex == null ||
          endIndex == null ||
          startIndex > endIndex ||
          byIndex[startIndex] == null ||
          byIndex[endIndex] == null) {
        throw const FormatException('AI 分句返回了无效索引');
      }
      parsed.add((text: sentence, startIndex: startIndex, endIndex: endIndex));
    }
    // Validate that every cue is covered in order.
    final expected = chunk.map((segment) => segment.index).toList();
    final covered = <int>{};
    var lastEnd = -1;
    for (final sentence in parsed) {
      if (sentence.startIndex < lastEnd) {
        throw const FormatException('AI 分句顺序错误');
      }
      for (var i = sentence.startIndex; i <= sentence.endIndex; i++) {
        if (byIndex[i] != null) {
          covered.add(i);
        }
      }
      lastEnd = sentence.endIndex;
    }
    if (covered.length != expected.length) {
      throw const FormatException('AI 分句没有覆盖全部字幕');
    }
    final result = <ContentSegment>[];
    final groups = <String, List<({String text, int startIndex, int endIndex})>>{};
    for (final sentence in parsed) {
      final key = '${sentence.startIndex}-${sentence.endIndex}';
      groups.putIfAbsent(key, () => []).add(sentence);
    }
    for (final entry in groups.entries) {
      final group = entry.value;
      final first = byIndex[group.first.startIndex]!;
      final last = byIndex[group.first.endIndex]!;
      final startMs = first.startMs;
      final endMs = last.endMs;
      final totalChars = group.fold<int>(0, (sum, item) => sum + item.text.length);
      var cursor = startMs;
      for (var i = 0; i < group.length; i++) {
        final item = group[i];
        final isLast = i == group.length - 1;
        final duration = isLast || totalChars == 0
            ? endMs - cursor
            : ((endMs - startMs) * item.text.length / totalChars).round();
        final itemEnd = isLast
            ? max(cursor, endMs)
            : (cursor + duration).clamp(cursor, endMs);
        result.add(
          ContentSegment(
            index: result.length,
            startMs: cursor,
            endMs: itemEnd,
            text: item.text,
          ),
        );
        cursor = itemEnd;
      }
    }
    return result;
  }

  Future<void> _runChunks(
    List<List<ContentSegment>> chunks,
    int limit,
    Future<void> Function(List<ContentSegment> chunk, int index) task,
  ) async {
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next;
        if (index >= chunks.length) {
          return;
        }
        next++;
        await task(chunks[index], index);
      }
    }

    await Future.wait(
      List.generate(limit.clamp(1, chunks.length), (_) => worker()),
    );
  }
}
