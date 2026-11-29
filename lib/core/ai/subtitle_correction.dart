import 'dart:convert';
import 'dart:math';

import '../language/languages.dart';
import '../models/content_document.dart';
import 'ai_client.dart';
import 'ai_settings.dart';

class SubtitleCorrectionService {
  const SubtitleCorrectionService();

  Future<ContentDocument> correct({
    required AiConfig config,
    required ContentDocument document,
    void Function(int completed, int total)? onProgress,
  }) async {
    final segments = document.segments;
    if (segments.isEmpty) {
      return document;
    }
    final chunks = <List<ContentSegment>>[];
    var current = <ContentSegment>[];
    var chars = 0;
    for (final segment in segments) {
      if (current.isNotEmpty && (current.length >= 5 || chars + segment.text.length > 700)) {
        chunks.add(current);
        current = [];
        chars = 0;
      }
      current.add(segment);
      chars += segment.text.length;
    }
    if (current.isNotEmpty) {
      chunks.add(current);
    }
    final client = AiClient(config);
    final corrections = <int, ({String text, String note})>{};
    var completed = 0;
    await runCorrectChunks(chunks, 2, (chunk, _) async {
      try {
        final raw = await client.chat(
          messages: _messages(chunk, document.meta.language),
          maxTokens: 1600,
        );
        corrections.addAll(_parseCorrections(raw, chunk));
      } catch (_) {
        // Ignore a failed correction chunk; subtitles stay unchanged.
      }
      completed++;
      onProgress?.call(completed, chunks.length);
    });
    if (corrections.isEmpty) {
      return document;
    }
    // Be conservative: only apply high-confidence, limited corrections.
    final maxEdits = max(1, (segments.length * 0.12).ceil()).clamp(1, 12);
    final selected = corrections.entries
        .where((entry) => entry.value.text.trim().isNotEmpty)
        .take(maxEdits)
        .toList();
    final changedIndexes = {for (final entry in selected) entry.key};
    final updated = <ContentSegment>[];
    for (final segment in segments) {
      final correction = corrections[segment.index];
      if (correction == null || !changedIndexes.contains(segment.index)) {
        updated.add(segment);
        continue;
      }
      updated.add(
        ContentSegment(
          index: segment.index,
          startMs: segment.startMs,
          endMs: segment.endMs,
          text: correction.text,
          originalText: segment.text,
          correctionNote: correction.note,
        ),
      );
    }
    return document.copyWith(segments: updated);
  }

  Future<void> runCorrectChunks(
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
            'You are an ASR transcript proofreader. Source language: '
            '${readingLanguageFor(language).label} ($language). '
            'Correct ONLY obvious speech-recognition errors (wrong word, homophone, '
            'missing particle, garbled name). Do NOT paraphrase, translate or style-edit. '
            'If unsure, leave the sentence unchanged. Return ONLY JSON: '
            '{"segments":[{"index":0,"original":"...","corrected":"...",'
            '"changed":true,"reason":"short Chinese reason","confidence":0.0}]}. '
            'Keep every index exactly once. Maximum one correction per sentence. '
            'Confidence must be between 0 and 1; use >=0.85 only for clear errors.',
      },
      {'role': 'user', 'content': jsonEncode(payload)},
    ];
  }

  Map<int, ({String text, String note})> _parseCorrections(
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
      return {};
    }
    try {
      final decoded = jsonDecode(text.substring(start, end + 1));
      if (decoded is! Map || decoded['segments'] is! List) {
        return {};
      }
      final byIndex = {for (final segment in chunk) segment.index: segment};
      final result = <int, ({String text, String note})>{};
      for (final item in decoded['segments'] as List) {
        if (item is! Map) {
          continue;
        }
        final index = item['index'];
        final corrected = (item['corrected'] as String?)?.trim();
        final original = (item['original'] as String?)?.trim();
        final confidence = (item['confidence'] as num?)?.toDouble() ?? 0;
        final changed = item['changed'] as bool? ?? false;
        if (index is! num ||
            corrected == null ||
            corrected.isEmpty ||
            !changed ||
            confidence < 0.85) {
          continue;
        }
        final segment = byIndex[index.toInt()];
        if (segment == null) {
          continue;
        }
        if (original != null && original.isNotEmpty && original != segment.text) {
          continue;
        }
        if (corrected == segment.text) {
          continue;
        }
        result[index.toInt()] = (
          text: corrected,
          note: (item['reason'] as String? ?? '').trim(),
        );
      }
      return result;
    } catch (_) {
      return {};
    }
  }
}
