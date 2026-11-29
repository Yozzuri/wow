import 'package:syncfusion_flutter_pdf/pdf.dart';

/// Extracts plain text from a PDF. Scanned PDFs without a text layer return
/// an empty string.
String extractPdfText(List<int> bytes) {
  final document = PdfDocument(inputBytes: bytes);
  try {
    final extractor = PdfTextExtractor(document);
    final buffer = StringBuffer();
    final pageCount = document.pages.count;
    for (var i = 0; i < pageCount; i++) {
      final pageText = extractor
          .extractText(startPageIndex: i, endPageIndex: i)
          .trim();
      if (pageText.isEmpty) {
        continue;
      }
      if (buffer.isNotEmpty) {
        buffer.write('\n\n');
      }
      buffer.write(pageText);
    }
    return buffer.toString().trim();
  } finally {
    document.dispose();
  }
}
