import 'package:flutter/material.dart';

import '../../core/ai/offline_transcription.dart';

class OfflineModelsSection extends StatefulWidget {
  const OfflineModelsSection({super.key});

  @override
  State<OfflineModelsSection> createState() => _OfflineModelsSectionState();
}

class _OfflineStatus {
  const _OfflineStatus({
    required this.ready,
    required this.bytes,
    this.downloading = false,
    this.progress,
    this.message,
  });

  final bool ready;
  final int bytes;
  final bool downloading;
  final double? progress;
  final String? message;

  _OfflineStatus copyWith({
    bool? ready,
    int? bytes,
    bool? downloading,
    double? progress,
    String? message,
  }) => _OfflineStatus(
    ready: ready ?? this.ready,
    bytes: bytes ?? this.bytes,
    downloading: downloading ?? this.downloading,
    progress: progress,
    message: message,
  );
}

class _OfflineModelsSectionState extends State<OfflineModelsSection> {
  static const _manager = OfflineModelManager();

  static const _models = <({String code, String title, String engine})>[
    (code: 'en', title: '英语', engine: 'Vosk small en-us'),
    (code: 'zh', title: '中文', engine: 'Vosk small cn'),
    (code: 'ja', title: '日语', engine: 'Moonshine Tiny JA'),
    (code: 'whisper', title: 'Whisper Tiny', engine: '英/中/日 int8'),
  ];

  final Map<String, _OfflineStatus> _statuses = {
    for (final model in _models)
      model.code: const _OfflineStatus(ready: false, bytes: 0),
  };
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final next = <String, _OfflineStatus>{};
    for (final model in _models) {
      final ready = model.code == 'whisper'
          ? await _manager.isWhisperReady()
          : model.code == 'ja'
          ? await _manager.isMoonshineReady()
          : await _manager.isVoskModelReady(model.code);
      final bytes = await _manager.storedBytes(model.code);
      next[model.code] = _OfflineStatus(ready: ready, bytes: bytes);
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _statuses
        ..clear()
        ..addAll(next);
      _loading = false;
    });
  }

  Future<void> _download(String code) async {
    final current = _statuses[code];
    if (current?.downloading == true) {
      return;
    }
    setState(() {
      _statuses[code] = (current ?? const _OfflineStatus(ready: false, bytes: 0))
          .copyWith(
            downloading: true,
            progress: 0,
            message: '准备下载…',
          );
    });
    try {
      if (code == 'whisper') {
        await _manager.ensureWhisperTiny(
          onProgress: (message, progress) {
            if (!mounted) {
              return;
            }
            setState(() {
              _statuses[code] = _statuses[code]!.copyWith(
                progress: progress,
                message: message,
              );
            });
          },
        );
      } else if (code == 'ja') {
        await _manager.ensureMoonshineJa(
          onProgress: (message, progress) {
            if (!mounted) {
              return;
            }
            setState(() {
              _statuses[code] = _statuses[code]!.copyWith(
                progress: progress,
                message: message,
              );
            });
          },
        );
      } else {
        await _manager.ensureVoskModel(
          code,
          onProgress: (message, progress) {
            if (!mounted) {
              return;
            }
            setState(() {
              _statuses[code] = _statuses[code]!.copyWith(
                progress: progress,
                message: message,
              );
            });
          },
        );
      }
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('离线模型已下载完成')));
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _statuses[code] = _statuses[code]!.copyWith(
            downloading: false,
            message: '下载失败',
          );
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('下载失败：$error')));
      }
    }
  }

  Future<void> _delete(String code) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除离线模型'),
        content: const Text('删除后需要重新联网下载才能离线识别。继续吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      return;
    }
    if (code == 'whisper') {
      await _manager.deleteWhisperModel();
    } else if (code == 'ja') {
      await _manager.deleteMoonshineModel();
    } else {
      await _manager.deleteVoskModel(code);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('离线字幕模型', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        const SizedBox(height: 8),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator()),
          )
        else
          for (final model in _models) ...[
            _buildModelTile(model.code, model.title, model.engine),
            const Divider(height: 1),
          ],
      ],
    );
  }

  Widget _buildModelTile(String code, String title, String engine) {
    final theme = Theme.of(context);
    final status = _statuses[code] ?? const _OfflineStatus(ready: false, bytes: 0);
    final targetBytes = OfflineModelManager.modelSizes[code] ?? 0;
    final sizeLabel = _mb(status.ready ? status.bytes : targetBytes);
    final subtitle = status.downloading
        ? (status.message ?? '下载中…')
        : status.ready
        ? '已下载 · $sizeLabel · $engine'
        : '未下载 · $sizeLabel · $engine';
    return Column(
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            status.ready ? Icons.offline_bolt : Icons.cloud_download_outlined,
            color: status.ready
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurfaceVariant,
          ),
          title: Text(title),
          subtitle: Text(subtitle),
          trailing: status.downloading
              ? SizedBox(
                  width: 72,
                  child: Text(
                    status.progress == null
                        ? '…'
                        : '${(status.progress! * 100).round()}%',
                    textAlign: TextAlign.end,
                  ),
                )
              : status.ready
              ? IconButton(
                  tooltip: '删除模型',
                  onPressed: () => _delete(code),
                  icon: const Icon(Icons.delete_outline),
                )
              : FilledButton.tonal(
                  onPressed: () => _download(code),
                  child: const Text('下载'),
                ),
        ),
        if (status.downloading)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: LinearProgressIndicator(value: status.progress),
          ),
      ],
    );
  }

  static String _mb(int bytes) {
    if (bytes <= 0) {
      return '0MB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB';
  }
}
