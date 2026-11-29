import '../models/content_document.dart';

enum SubtitleSegmentation { original, mergeShort, punctuation, smart, ai }

class SegmentationOptions {
  const SegmentationOptions({
    required this.mode,
    this.maxChars = 60,
    this.gapMs = 700,
  });

  final SubtitleSegmentation mode;
  final int maxChars;
  final int gapMs;
}

ContentDocument resegmentDocument(
  ContentDocument document,
  SegmentationOptions options,
) {
  if (options.mode == SubtitleSegmentation.original) {
    return document;
  }
  var segments = document.segments;
  if (options.mode == SubtitleSegmentation.mergeShort ||
      options.mode == SubtitleSegmentation.smart ||
      options.mode == SubtitleSegmentation.ai) {
    segments = _mergeShort(
      segments,
      language: document.meta.language,
      maxChars: options.maxChars,
      gapMs: options.gapMs,
    );
  }
  if (options.mode == SubtitleSegmentation.punctuation ||
      options.mode == SubtitleSegmentation.smart ||
      options.mode == SubtitleSegmentation.ai) {
    segments = _splitSentences(segments, language: document.meta.language);
  }
  return document.copyWith(segments: _reindex(segments));
}

List<ContentSegment> _mergeShort(
  List<ContentSegment> input, {
  required String language,
  required int maxChars,
  required int gapMs,
}) {
  final result = <ContentSegment>[];
  for (final segment in input) {
    final text = segment.text.trim();
    if (text.isEmpty) {
      continue;
    }
    if (result.isEmpty) {
      result.add(segment);
      continue;
    }
    final previous = result.last;
    final gap = segment.startMs - previous.endMs;
    final mergedText = _joinText(
      previous.text,
      text,
      language: language,
    );
    final canMerge =
        gap <= gapMs &&
        mergedText.length <= maxChars &&
        !_endsSentence(previous.text);
    if (canMerge) {
      result[result.length - 1] = ContentSegment(
        index: previous.index,
        startMs: previous.startMs,
        endMs: segment.endMs,
        text: mergedText,
      );
    } else {
      result.add(segment);
    }
  }
  return result;
}

List<ContentSegment> _splitSentences(
  List<ContentSegment> input, {
  required String language,
}) {
  final result = <ContentSegment>[];
  for (final segment in input) {
    final parts = _splitText(segment.text);
    if (parts.length <= 1) {
      result.add(
        ContentSegment(
          index: result.length,
          startMs: segment.startMs,
          endMs: segment.endMs < segment.startMs
              ? segment.startMs
              : segment.endMs,
          text: segment.text.trim(),
        ),
      );
      continue;
    }
    final totalChars = parts.fold<int>(0, (sum, part) => sum + part.length);
    final duration = (segment.endMs - segment.startMs).clamp(0, 1 << 62);
    var cursor = segment.startMs;
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      final isLast = i == parts.length - 1;
      final length = part.length;
      final partDuration = isLast || totalChars == 0
          ? segment.endMs - cursor
          : (duration * length / totalChars).round();
      final end = isLast
          ? (segment.endMs < cursor ? cursor : segment.endMs)
          : (cursor + partDuration).clamp(cursor, segment.endMs);
      result.add(
        ContentSegment(
          index: result.length,
          startMs: cursor,
          endMs: end,
          text: part,
        ),
      );
      cursor = end;
    }
  }
  return result;
}

List<String> _splitText(String text) {
  final normalized = text.replaceAll('\r', '').trim();
  if (normalized.isEmpty) {
    return const [];
  }
  final parts = <String>[];
  final buffer = StringBuffer();
  var index = 0;
  while (index < normalized.length) {
    final char = normalized[index];
    buffer.write(char);
    final isCjkStop = '。！？!?…'.contains(char);
    final isLatinStop =
        (char == '.' || char == '!' || char == '?') &&
        (index + 1 >= normalized.length ||
            normalized[index + 1].trim().isEmpty ||
            normalized[index + 1] == '\n');
    if (isCjkStop || isLatinStop) {
      final sentence = buffer.toString().trim();
      if (sentence.isNotEmpty) {
        parts.add(sentence);
      }
      buffer.clear();
      while (index + 1 < normalized.length &&
          normalized[index + 1].trim().isEmpty) {
        index++;
      }
    }
    index++;
  }
  final tail = buffer.toString().trim();
  if (tail.isNotEmpty) {
    parts.add(tail);
  }
  return parts.isEmpty ? [normalized] : parts;
}

String _joinText(String left, String right, {required String language}) {
  final needsSpace = !const {'ja', 'zh', 'th'}.contains(language);
  final leftText = left.trim();
  final rightText = right.trim();
  if (leftText.isEmpty) {
    return rightText;
  }
  if (rightText.isEmpty) {
    return leftText;
  }
  return needsSpace ? '$leftText $rightText' : '$leftText$rightText';
}

bool _endsSentence(String text) {
  final trimmed = text.trimRight();
  if (trimmed.isEmpty) {
    return false;
  }
  return '。！？!?….'.contains(trimmed[trimmed.length - 1]);
}

List<ContentSegment> _reindex(List<ContentSegment> segments) {
  return [
    for (var i = 0; i < segments.length; i++)
      ContentSegment(
        index: i,
        startMs: segments[i].startMs,
        endMs: segments[i].endMs,
        text: segments[i].text,
      ),
  ];
}
