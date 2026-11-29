import 'package:flutter_test/flutter_test.dart';
import 'package:langlearn/core/reading/pdf_text_extractor.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

void main() {
  test('extracts text from a generated PDF', () {
    final document = PdfDocument();
    final page = document.pages.add();
    page.graphics.drawString(
      'Hello PDF reading test',
      PdfStandardFont(PdfFontFamily.helvetica, 16),
    );
    final bytes = document.saveSync();
    document.dispose();

    final text = extractPdfText(bytes);
    expect(text, contains('Hello PDF reading test'));
  });
}
