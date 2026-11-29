import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../models/content_document.dart';

class GeneratedSubtitleCache {
  const GeneratedSubtitleCache();

  Future<Directory> _directory() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/subtitle_cache');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String keyFor(String identity) =>
      sha1.convert(utf8.encode(identity)).toString();

  Future<ContentDocument?> load(String identity) async {
    final dir = await _directory();
    final file = File('${dir.path}/${keyFor(identity)}.json');
    if (!await file.exists()) {
      return null;
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      return ContentDocument.fromJson((decoded as Map).cast<String, dynamic>());
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String identity, ContentDocument document) async {
    final dir = await _directory();
    final file = File('${dir.path}/${keyFor(identity)}.json');
    await file.writeAsString(jsonEncode(document.toJson()));
  }

  Future<void> delete(String identity) async {
    final dir = await _directory();
    final file = File('${dir.path}/${keyFor(identity)}.json');
    if (await file.exists()) {
      await file.delete();
    }
  }
}
