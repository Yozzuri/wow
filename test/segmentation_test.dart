import 'package:flutter_test/flutter_test.dart';
import 'package:langlearn/core/models/content_document.dart';
import 'package:langlearn/core/subtitle/segmentation.dart';

ContentSegment seg(int index, int start, int end, String text) =>
    ContentSegment(index: index, startMs: start, endMs: end, text: text);

ContentDocument doc(List<ContentSegment> segments) => ContentDocument(
  meta: const ContentMeta(title: 'test', language: 'en'),
  segments: segments,
);

void main() {
  test('merges short cues and splits sentences', () {
    final original = doc([
      seg(0, 0, 1000, 'Hello'),
      seg(1, 1000, 2000, 'world.'),
      seg(2, 2200, 3500, 'This is'),
      seg(3, 3500, 5000, 'a test.'),
    ]);
    final merged = resegmentDocument(
      original,
      const SegmentationOptions(mode: SubtitleSegmentation.mergeShort),
    );
    expect(merged.segments.length, 2);
    expect(merged.segments.first.text, 'Hello world.');
    expect(merged.segments.first.startMs, 0);
    expect(merged.segments.first.endMs, 2000);

    final split = resegmentDocument(
      merged,
      const SegmentationOptions(mode: SubtitleSegmentation.punctuation),
    );
    expect(split.segments.length, 2);
    expect(split.segments.first.text, 'Hello world.');
    expect(split.segments.last.text, 'This is a test.');
  });

  test('smart mode keeps original when no punctuation or gaps', () {
    final original = doc([seg(0, 0, 1000, 'Hello world')]);
    final result = resegmentDocument(
      original,
      const SegmentationOptions(mode: SubtitleSegmentation.smart),
    );
    expect(result.segments.single.text, 'Hello world');
  });
}
