import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

class LocalVideoEntry {
  const LocalVideoEntry({
    required this.id,
    required this.path,
    required this.originalPath,
    required this.name,
    required this.durationMs,
    required this.lastPositionMs,
    required this.favorite,
    required this.lastOpenedAt,
  });

  final String id;
  final String path;
  final String originalPath;
  final String name;
  final int durationMs;
  final int lastPositionMs;
  final bool favorite;
  final DateTime lastOpenedAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'path': path,
    'originalPath': originalPath,
    'name': name,
    'durationMs': durationMs,
    'lastPositionMs': lastPositionMs,
    'favorite': favorite,
    'lastOpenedAt': lastOpenedAt.toIso8601String(),
  };

  factory LocalVideoEntry.fromJson(Map<String, dynamic> json) =>
      LocalVideoEntry(
        id: json['id'] as String? ?? '',
        path: json['path'] as String? ?? '',
        originalPath: json['originalPath'] as String? ?? '',
        name: json['name'] as String? ?? '',
        durationMs: json['durationMs'] as int? ?? 0,
        lastPositionMs: json['lastPositionMs'] as int? ?? 0,
        favorite: json['favorite'] as bool? ?? false,
        lastOpenedAt:
            DateTime.tryParse(json['lastOpenedAt'] as String? ?? '') ??
            DateTime.now(),
      );

  LocalVideoEntry copyWith({
    String? path,
    String? name,
    int? durationMs,
    int? lastPositionMs,
    bool? favorite,
    DateTime? lastOpenedAt,
  }) => LocalVideoEntry(
    id: id,
    path: path ?? this.path,
    originalPath: originalPath,
    name: name ?? this.name,
    durationMs: durationMs ?? this.durationMs,
    lastPositionMs: lastPositionMs ?? this.lastPositionMs,
    favorite: favorite ?? this.favorite,
    lastOpenedAt: lastOpenedAt ?? this.lastOpenedAt,
  );
}

class LocalVideoLibraryStore {
  const LocalVideoLibraryStore();

  Future<File> _file() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/video_library');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return File('${dir.path}/entries.json');
  }

  Future<Directory> _copyDirectory() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/video_library/videos');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<List<LocalVideoEntry>> list() async {
    final file = await _file();
    if (!await file.exists()) {
      return [];
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) {
        return [];
      }
      final entries = decoded
          .whereType<Map>()
          .map((e) => LocalVideoEntry.fromJson(e.cast<String, dynamic>()))
          .toList();
      entries.sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
      return entries;
    } catch (_) {
      return [];
    }
  }

  Future<void> _save(List<LocalVideoEntry> entries) async {
    final file = await _file();
    await file.writeAsString(
      jsonEncode(entries.map((entry) => entry.toJson()).toList()),
    );
  }

  String _idFor(String path) =>
      sha1.convert(utf8.encode(path)).toString();

  Future<LocalVideoEntry> recordOpen({
    required String path,
    required String name,
    required int durationMs,
  }) async {
    final entries = await list();
    final id = _idFor(path);
    final index = entries.indexWhere(
      (entry) => entry.id == id || entry.originalPath == path || entry.path == path,
    );
    if (index >= 0) {
      final updated = entries[index].copyWith(
        name: name,
        durationMs: durationMs,
        lastOpenedAt: DateTime.now(),
      );
      entries[index] = updated;
      await _save(entries);
      return updated;
    }
    final entry = LocalVideoEntry(
      id: id,
      path: path,
      originalPath: path,
      name: name,
      durationMs: durationMs,
      lastPositionMs: 0,
      favorite: false,
      lastOpenedAt: DateTime.now(),
    );
    entries.add(entry);
    await _save(entries);
    return entry;
  }

  Future<void> saveProgress(String id, int positionMs, int durationMs) async {
    final entries = await list();
    final index = entries.indexWhere((entry) => entry.id == id);
    if (index < 0) {
      return;
    }
    final safePosition = durationMs > 0 && positionMs > durationMs - 2000
        ? 0
        : positionMs.clamp(0, durationMs > 0 ? durationMs : positionMs);
    entries[index] = entries[index].copyWith(
      lastPositionMs: safePosition,
      durationMs: durationMs,
    );
    await _save(entries);
  }

  Future<LocalVideoEntry> toggleFavorite(LocalVideoEntry entry) async {
    final entries = await list();
    final index = entries.indexWhere((item) => item.id == entry.id);
    if (index < 0) {
      return entry;
    }
    var updated = entries[index];
    if (updated.favorite) {
      if (updated.path != updated.originalPath) {
        final copied = File(updated.path);
        if (await copied.exists()) {
          await copied.delete();
        }
      }
      updated = updated.copyWith(
        favorite: false,
        path: updated.originalPath,
      );
    } else {
      final source = File(updated.path);
      if (await source.exists()) {
        final dir = await _copyDirectory();
        final ext = updated.path.contains('.')
            ? updated.path.substring(updated.path.lastIndexOf('.'))
            : '';
        final destination = File('${dir.path}/${updated.id}$ext');
        if (!await destination.exists()) {
          await source.copy(destination.path);
        }
        updated = updated.copyWith(favorite: true, path: destination.path);
      } else {
        updated = updated.copyWith(favorite: true);
      }
    }
    entries[index] = updated;
    await _save(entries);
    return updated;
  }

  Future<void> remove(LocalVideoEntry entry) async {
    final entries = await list();
    final index = entries.indexWhere((item) => item.id == entry.id);
    if (index < 0) {
      return;
    }
    if (entry.favorite && entry.path != entry.originalPath) {
      final copied = File(entry.path);
      if (await copied.exists()) {
        await copied.delete();
      }
    }
    entries.removeAt(index);
    await _save(entries);
  }
}
