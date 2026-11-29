import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/video/local_video_library.dart';

class LocalVideoLibrarySheet extends StatefulWidget {
  const LocalVideoLibrarySheet({
    super.key,
    required this.entries,
    required this.onPickFile,
  });

  final List<LocalVideoEntry> entries;
  final Future<void> Function() onPickFile;

  @override
  State<LocalVideoLibrarySheet> createState() =>
      _LocalVideoLibrarySheetState();
}

class _LocalVideoLibrarySheetState extends State<LocalVideoLibrarySheet> {
  static const _store = LocalVideoLibraryStore();

  late List<LocalVideoEntry> _entries = widget.entries;

  Future<void> _toggle(LocalVideoEntry entry) async {
    await _store.toggleFavorite(entry);
    final entries = await _store.list();
    if (mounted) {
      setState(() => _entries = entries);
    }
  }

  Future<void> _delete(LocalVideoEntry entry) async {
    await _store.remove(entry);
    final entries = await _store.list();
    if (mounted) {
      setState(() => _entries = entries);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final favorites = _entries.where((entry) => entry.favorite).toList();
    final recents = _entries;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('本地视频库', style: theme.textTheme.titleMedium),
                const Spacer(),
                TextButton.icon(
                  onPressed: () async {
                    Navigator.of(context).pop();
                    await widget.onPickFile();
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('选择视频'),
                ),
              ],
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  if (favorites.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text('收藏', style: theme.textTheme.labelLarge),
                    ...favorites.map(_buildEntry),
                  ],
                  const SizedBox(height: 8),
                  Text('最近观看', style: theme.textTheme.labelLarge),
                  if (recents.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Text('还没有观看记录'),
                    )
                  else
                    ...recents.map(_buildEntry),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEntry(LocalVideoEntry entry) {
    final theme = Theme.of(context);
    final progress = entry.durationMs > 0
        ? (entry.lastPositionMs / entry.durationMs).clamp(0.0, 1.0)
        : 0.0;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        entry.favorite ? Icons.star : Icons.movie_outlined,
        color: entry.favorite ? theme.colorScheme.primary : null,
      ),
      title: Text(
        entry.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            entry.durationMs > 0
                ? '${_formatMs(entry.lastPositionMs)} / ${_formatMs(entry.durationMs)}'
                : entry.path,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          if (progress > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: LinearProgressIndicator(value: progress, minHeight: 2),
            ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: entry.favorite ? '取消收藏' : '收藏',
            onPressed: () => _toggle(entry),
            icon: Icon(entry.favorite ? Icons.star : Icons.star_border),
          ),
          IconButton(
            tooltip: '移除记录',
            onPressed: () => _delete(entry),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      onTap: () async {
        if (!await File(entry.path).exists()) {
          if (!mounted) {
            return;
          }
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('视频文件已不存在')),
          );
          return;
        }
        if (mounted) {
          Navigator.of(context).pop(entry);
        }
      },
    );
  }

  static String _formatMs(int ms) {
    final duration = Duration(milliseconds: ms);
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}
