import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:video_player/video_player.dart';

import '../../core/ai/ai_settings.dart';
import '../../core/appearance/appearance_settings.dart';
import '../../core/ai/iflytek_transcription.dart';
import '../../core/ai/offline_transcription.dart';
import '../../core/ai/subtitle_analyzer.dart';
import '../../core/ai/transcription_credentials.dart';
import '../../core/ai/subtitle_correction.dart';
import '../../core/subtitle/ai_segmentation.dart';
import '../../core/subtitle/generated_subtitle_cache.dart';
import '../../core/video/local_video_library.dart';
import '../../core/models/content_document.dart';
import '../../core/ai/transcription_service.dart';
import '../../core/net/platform_http.dart';
import '../../core/video/online_video.dart';
import '../../core/video/online_video_settings.dart';
import '../../core/reading/reading_book.dart';
import '../../core/storage/content_store.dart';
import '../../core/subtitle/segmentation.dart';
import '../../core/subtitle/subtitle_parser.dart';
import '../../core/vocab/vocab_store.dart';
import '../common/interactive_line.dart';
import '../common/segment_notes.dart';
import '../common/word_explanation_sheet.dart';
import 'local_video_library_sheet.dart';
import 'online_video_sheet.dart';

class VideoScreen extends ConsumerStatefulWidget {
  const VideoScreen({super.key});

  @override
  ConsumerState<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends ConsumerState<VideoScreen>
    with WidgetsBindingObserver {
  VideoPlayerController? _controller;
  ContentDocument? _document;
  ContentDocument? _baseDocument;
  ContentDocument? _originalDocument;
  String? _videoName;
  String? _localVideoPath;
  String? _subtitleName;
  bool _busy = false;
  bool _analyzing = false;
  int _analysisCompleted = 0;
  int _analysisTotal = 0;
  int _analysisFailed = 0;
  bool _notesExpanded = false;
  bool _transcribing = false;
  Uri? _audioUrl;
  Map<String, String> _onlineHeaders = const {};
  double _speed = 1.0;
  String _language = 'en';
  SubtitleSegmentation _segmentationMode = SubtitleSegmentation.ai;
  int _segmentationMaxChars = 60;
  int _segmentationGapMs = 700;
  static const _libraryStore = LocalVideoLibraryStore();
  static const _generatedCache = GeneratedSubtitleCache();
  LocalVideoEntry? _libraryEntry;
  String? _mediaCacheKey;
  Timer? _progressTimer;
  bool _correcting = false;
  bool _aiSegmenting = false;
  String? _inlineMessage;
  double? _inlineProgress;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _progressTimer?.cancel();
    _saveProgress();
    _controller?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _saveProgress();
    }
  }

  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveProgress();
    });
  }

  void _saveProgress() {
    final entry = _libraryEntry;
    final controller = _controller;
    if (entry == null || controller == null || !controller.value.isInitialized) {
      return;
    }
    final position = controller.value.position.inMilliseconds;
    final duration = controller.value.duration.inMilliseconds;
    unawaited(_libraryStore.saveProgress(entry.id, position, duration));
    _libraryEntry = entry.copyWith(
      lastPositionMs: position,
      durationMs: duration,
    );
  }

  Future<String> _identityForPath(String path, String name, int durationMs) async {
    final file = File(path);
    final size = await file.exists() ? await file.length() : 0;
    return 'local|$name|$size|$durationMs';
  }

  Future<void> _loadGeneratedCache(String identity) async {
    final cached = await _generatedCache.load(identity);
    if (cached == null || !mounted) {
      return;
    }
    setState(() {
      _mediaCacheKey = identity;
      _originalDocument = cached;
      _baseDocument = cached;
      _document = cached;
      _subtitleName = '已缓存的听写字幕';
      _language = cached.meta.language;
      _notesExpanded = false;
    });
    _showMessage('已载入上次生成的字幕缓存');
  }

  Future<void> _saveGeneratedCache() async {
    final key = _mediaCacheKey;
    final document = _document;
    if (key == null || document == null) {
      return;
    }
    await _generatedCache.save(key, document);
  }

  Future<void> _addLocalVideoToLibrary(
    String path,
    String name,
    int durationMs,
  ) async {
    final entry = await _libraryStore.recordOpen(
      path: path,
      name: name,
      durationMs: durationMs,
    );
    if (!mounted) {
      return;
    }
    _libraryEntry = entry;
    _startProgressTimer();
    final identity = await _identityForPath(path, name, durationMs);
    if (!mounted) {
      return;
    }
    _mediaCacheKey = identity;
    await _loadGeneratedCache(identity);
  }

  Future<void> _openLibraryEntry(LocalVideoEntry entry) async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    VideoPlayerController? next;
    try {
      next = VideoPlayerController.file(File(entry.path));
      await next.initialize();
      await _controller?.dispose();
      await next.setLooping(false);
      await next.setPlaybackSpeed(_speed);
      if (entry.lastPositionMs > 0) {
        await next.seekTo(Duration(milliseconds: entry.lastPositionMs));
      }
      await next.play();
      if (!mounted) {
        await next.dispose();
        return;
      }
      final updatedEntry = await _libraryStore.recordOpen(
        path: entry.path,
        name: entry.name,
        durationMs: next.value.duration.inMilliseconds,
      );
      setState(() {
        _controller = next;
        _videoName = entry.name;
        _localVideoPath = entry.path;
        _document = null;
        _baseDocument = null;
        _originalDocument = null;
        _subtitleName = null;
        _notesExpanded = false;
        _audioUrl = null;
        _onlineHeaders = const {};
        _libraryEntry = updatedEntry;
      });
      _startProgressTimer();
      final identity = await _identityForPath(
        entry.path,
        entry.name,
        next.value.duration.inMilliseconds,
      );
      if (mounted) {
        _mediaCacheKey = identity;
        await _loadGeneratedCache(identity);
      }
    } catch (error) {
      await next?.dispose();
      if (mounted) {
        _showMessage('无法播放：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _openVideoLibrary() async {
    final entries = await _libraryStore.list();
    if (!mounted) {
      return;
    }
    final entry = await showModalBottomSheet<LocalVideoEntry>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => LocalVideoLibrarySheet(
        entries: entries,
        onPickFile: _pickVideo,
      ),
    );
    if (entry != null) {
      await _openLibraryEntry(entry);
    }
  }

  Future<void> _pickVideo() async {
    final result = await FilePicker.pickFiles(type: FileType.video);
    final file = (result != null && result.files.isNotEmpty)
        ? result.files.first
        : null;
    if (file == null || file.path == null) {
      return;
    }
    setState(() => _busy = true);
    VideoPlayerController? next;
    try {
      next = VideoPlayerController.file(File(file.path!));
      await next.initialize();
      await _controller?.dispose();
      await next.setLooping(false);
      await next.setPlaybackSpeed(_speed);
      await next.play();
      if (!mounted) {
        await next.dispose();
        return;
      }
      setState(() {
        _controller = next;
        _videoName = file.name;
        _localVideoPath = file.path;
        _document = null;
        _baseDocument = null;
        _originalDocument = null;
        _subtitleName = null;
        _notesExpanded = false;
        _audioUrl = null;
        _onlineHeaders = const {};
      });
      await _addLocalVideoToLibrary(
        file.path!,
        file.name,
        next.value.duration.inMilliseconds,
      );
      final entry = _libraryEntry;
      if (entry != null &&
          entry.lastPositionMs > 0 &&
          next.value.isInitialized) {
        await next.seekTo(Duration(milliseconds: entry.lastPositionMs));
      }
    } catch (error) {
      await next?.dispose();
      if (mounted) {
        _showMessage('无法播放该视频：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _openOnlineVideo() async {
    final result = await showOnlineVideoSheet(context, language: _language);
    if (result == null || !mounted) {
      return;
    }
    _saveProgress();
    _progressTimer?.cancel();
    _libraryEntry = null;
    setState(() => _busy = true);
    VideoPlayerController? next;
    final cacheFirst = ref.read(onlineVideoSettingsProvider).cacheBeforePlay;
    try {
      if (cacheFirst) {
        if (mounted) {
          _showMessage('正在缓存视频到本地…');
        }
        final file = await _cacheOnlineVideo(result);
        next = VideoPlayerController.file(file);
        await next.initialize();
      } else {
        try {
          next = VideoPlayerController.networkUrl(
            result.mediaUrl,
            httpHeaders: result.headers,
          );
          await next.initialize();
        } catch (_) {
          await next?.dispose();
          next = null;
          if (mounted) {
            _showMessage('在线播放失败，正在缓存到本地后重试…');
          }
          final file = await _cacheOnlineVideo(result);
          next = VideoPlayerController.file(file);
          await next.initialize();
        }
      }
      await _controller?.dispose();
      await next.setLooping(false);
      await next.setPlaybackSpeed(_speed);
      await next.play();
      if (!mounted) {
        await next.dispose();
        return;
      }
      setState(() {
        _controller = next;
        _videoName = result.title;
        _localVideoPath = null;
        _document = result.document;
        _baseDocument = result.document;
        _subtitleName = result.subtitleLabel;
        _notesExpanded = false;
        _audioUrl = result.audioUrl ?? result.mediaUrl;
        _onlineHeaders = result.headers;
        if (result.document != null) {
          _language = result.document!.meta.language;
        }
      });
      final onlineDuration = next.value.duration.inMilliseconds;
      _mediaCacheKey = 'online|${result.title}|$onlineDuration';
      if (result.document == null) {
        await _loadGeneratedCache(_mediaCacheKey!);
        if (mounted && _document == null) {
          _showMessage('视频已开始播放，但没有找到在线字幕，可以手动导入字幕文件');
        }
      } else {
        await _saveGeneratedCache();
      }
    } catch (error) {
      await next?.dispose();
      if (mounted) {
        _showMessage('无法播放在线视频（${result.mediaUrl.host}）：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<({String language, bool whisper})?> _chooseOfflineLanguage() {
    var language = const {'en', 'zh', 'ja'}.contains(_language)
        ? _language
        : 'en';
    var whisper = false;
    return showDialog<({String language, bool whisper})>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('离线字幕识别'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in const [
                ('en', '英语 · Vosk'),
                ('zh', '中文 · Vosk'),
                ('ja', '日语 · Moonshine'),
              ])
                RadioListTile<String>(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: item.$1,
                  groupValue: language,
                  title: Text(item.$2),
                  onChanged: (value) {
                    if (value != null) {
                      setDialogState(() => language = value);
                    }
                  },
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Whisper Tiny'),
                subtitle: const Text('英/中/日 · 首次约 99MB'),
                value: whisper,
                onChanged: (value) => setDialogState(() => whisper = value),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(
                (language: language, whisper: whisper),
              ),
              child: const Text('开始'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _transcribeOffline() async {
    if (_transcribing) {
      return;
    }
    final choice = await _chooseOfflineLanguage();
    if (choice == null || !mounted) {
      return;
    }
    final language = choice.language;
    File? downloadedAudio;
    setState(() {
      _transcribing = true;
      _inlineMessage = '准备中…';
      _inlineProgress = null;
    });
    try {
      String inputPath;
      String? localPath = _localVideoPath;
      if (localPath != null && await File(localPath).exists()) {
        inputPath = localPath;
      } else {
        final audio = _audioUrl;
        if (audio == null) {
          throw OfflineTranscriptionException('没有可用的视频或音频文件');
        }
        final temp = await getTemporaryDirectory();
        final dir = Directory('${temp.path}/transcribe');
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        final ext = audio.path.toLowerCase().endsWith('.mp3')
            ? 'mp3'
            : audio.path.toLowerCase().endsWith('.webm')
            ? 'webm'
            : 'm4a';
        downloadedAudio = File(
          '${dir.path}/offline_${DateTime.now().millisecondsSinceEpoch}.$ext',
        );
        if (mounted) {
          setState(() => _inlineMessage = '下载音频…');
        }
        await PlatformHttp.download(
          audio,
          downloadedAudio.path,
          headers: _onlineHeaders,
        );
        inputPath = downloadedAudio.path;
        localPath = null;
      }
      final document = await const OfflineTranscriptionService().transcribe(
        mediaPath: inputPath,
        language: language,
        title: _videoName ?? '视频',
        engine: choice.whisper
            ? OfflineAsrEngine.whisper
            : OfflineAsrEngine.automatic,
        onProgress: (message, value) {
          if (mounted) {
            setState(() {
              _inlineMessage = message;
              _inlineProgress = value;
            });
          }
        },
      );
      if (!mounted) {
        return;
      }
      final segmented = _segmentDocument(document);
      final duration = _controller?.value.duration.inMilliseconds ?? 0;
      final identity = localPath != null
          ? await _identityForPath(
              localPath,
              _videoName ?? '',
              duration,
            )
          : 'online|${_videoName ?? ''}|$duration';
      setState(() {
        _mediaCacheKey = identity;
        _originalDocument = segmented;
        _baseDocument = segmented;
        _document = segmented;
        _subtitleName =
            '离线听写 · ${document.meta.source?.replaceFirst('离线听写 · ', '') ?? ''}';
        _language = document.meta.language;
        _notesExpanded = false;
        _inlineMessage = '整理字幕…';
      });
      await _saveGeneratedCache();
      _showMessage('离线识别完成，共 ${segmented.segments.length} 句');
      unawaited(_processGeneratedSubtitles(document, segmented));
    } catch (error) {
      _showMessage('离线识别失败：$error');
    } finally {
      if (downloadedAudio != null && await downloadedAudio.exists()) {
        await downloadedAudio.delete();
      }
      if (mounted) {
        setState(() {
          _transcribing = false;
          _inlineMessage = null;
          _inlineProgress = null;
        });
      }
    }
  }

  Future<void> _maybeCorrectSubtitles(ContentDocument document) async {
    final config = await ref.read(aiConfigProvider.future);
    if (!config.isConfigured || !mounted) {
      return;
    }
    setState(() {
      _correcting = true;
      _inlineMessage = 'AI 纠错中…';
      _inlineProgress = null;
    });
    try {
      final corrected = await const SubtitleCorrectionService().correct(
        config: config,
        document: document,
        onProgress: (completed, total) {
          if (mounted) {
            setState(() {
              _inlineMessage = 'AI 纠错 $completed/$total';
              _inlineProgress = total > 0 ? completed / total : null;
            });
          }
        },
      );
      if (!mounted) {
        return;
      }
      final changed = corrected.segments.where((s) => s.isCorrected).length;
      setState(() {
        _originalDocument = corrected;
        _baseDocument = corrected;
        _document = corrected;
      });
      await _saveGeneratedCache();
      if (changed > 0) {
        _showMessage('AI 修正 $changed 处，可在对应字幕上撤销');
      } else {
        _showMessage('AI 未发现需要修正的明显错误');
      }
    } catch (error) {
      _showMessage('AI 纠错失败：$error');
    } finally {
      if (mounted) {
        setState(() {
          _correcting = false;
          _inlineMessage = null;
          _inlineProgress = null;
        });
      }
    }
  }

  Future<void> _undoCorrection(ContentSegment segment) async {
    final original = segment.originalText;
    if (original == null) {
      return;
    }
    ContentSegment restore(ContentSegment current) {
      if (current.index != segment.index) {
        return current;
      }
      return ContentSegment(
        index: current.index,
        startMs: current.startMs,
        endMs: current.endMs,
        text: original,
      );
    }

    ContentDocument? restoreDoc(ContentDocument? document) {
      if (document == null) {
        return null;
      }
      return document.copyWith(
        segments: document.segments.map(restore).toList(),
      );
    }

    setState(() {
      _document = restoreDoc(_document);
      _baseDocument = restoreDoc(_baseDocument);
      _originalDocument = restoreDoc(_originalDocument);
    });
    await _saveGeneratedCache();
    _showMessage('已撤销该句的 AI 修正');
  }

  Future<void> _transcribeOnline() async {
    final audio = _audioUrl;
    if (audio == null || _transcribing) {
      return;
    }
    setState(() {
      _transcribing = true;
      _inlineMessage = '正在识别语音…';
      _inlineProgress = null;
    });
    File? audioFile;
    File? wavFile;
    try {
      final onlineSettings = ref.read(onlineVideoSettingsProvider);
      final provider = onlineSettings.transcriptionProvider;
      AiConfig? config;
      IflytekCredentials? iflytek;
      if (provider == 'iflytek') {
        iflytek = await ref.read(transcriptionCredentialsStoreProvider).load();
        if (!iflytek.isConfigured) {
          _showMessage('请先在设置中填写讯飞 AppID / APIKey / APISecret');
          return;
        }
        if (_language == 'ja') {
          _showMessage('讯飞听写暂不支持日语');
          return;
        }
      } else {
        config = await ref.read(aiConfigProvider.future);
        if (config == null || !config.isConfigured) {
          _showMessage('请先在设置中配置 AI 接口');
          return;
        }
      }
      final temp = await getTemporaryDirectory();
      final dir = Directory('${temp.path}/transcribe');
      await dir.create(recursive: true);
      final path = audio.path.toLowerCase();
      final extension = path.endsWith('.m4a') || path.endsWith('.m4s')
          ? 'm4a'
          : path.endsWith('.mp3')
          ? 'mp3'
          : path.endsWith('.webm')
          ? 'webm'
          : 'mp4';
      audioFile = File(
        '${dir.path}/audio_${DateTime.now().millisecondsSinceEpoch}.$extension',
      );
      _showMessage('正在下载音频…');
      await PlatformHttp.download(
        audio,
        audioFile.path,
        headers: _onlineHeaders,
      );
      ContentDocument document;
      String sourceLabel;
      if (provider == 'iflytek') {
        _inlineMessage = '解码音频…';
        wavFile = File(
          await const OfflineTranscriptionService().decodeToWav(audioFile.path),
        );
        _inlineMessage = '讯飞听写中…';
        document = await const IflytekTranscriptionService().transcribe(
          wavPath: wavFile.path,
          language: _language,
          title: _videoName ?? '在线视频',
          credentials: iflytek!,
        );
        sourceLabel = '讯飞';
      } else {
        final size = await audioFile.length();
        if (size > TranscriptionService.maxBytes) {
          _showMessage('音频超过 25MB，暂时无法一次转写');
          return;
        }
        final model = onlineSettings.transcriptionModel;
        _inlineMessage = '识别中（$model）…';
        document = await const TranscriptionService().transcribe(
          config: config!,
          filePath: audioFile.path,
          language: _language,
          title: _videoName ?? '在线视频',
          model: model,
        );
        sourceLabel = model;
      }
      if (!mounted) {
        return;
      }
      final segmented = _segmentDocument(document);
      setState(() {
        _originalDocument = document;
        _baseDocument = segmented;
        _document = segmented;
        _subtitleName = 'AI 听写 · $sourceLabel';
        _language = document.meta.language;
        _notesExpanded = false;
      });
      await _saveGeneratedCache();
      _showMessage('字幕听写完成，共 ${segmented.segments.length} 句');
      unawaited(_processGeneratedSubtitles(document, segmented));
    } catch (error) {
      if (mounted) {
        _showMessage('语音识别失败：$error');
      }
    } finally {
      if (audioFile != null && await audioFile.exists()) {
        await audioFile.delete();
      }
      if (wavFile != null && await wavFile.exists()) {
        await wavFile.delete();
      }
      if (mounted) {
        setState(() {
          _transcribing = false;
          _inlineMessage = null;
          _inlineProgress = null;
        });
      }
    }
  }

  Future<File> _cacheOnlineVideo(OnlineVideoResult result) async {
    final temp = await getTemporaryDirectory();
    final dir = Directory('${temp.path}/online_video');
    await dir.create(recursive: true);
    final key = sha1.convert(utf8.encode(result.mediaUrl.toString())).toString();
    final file = File('${dir.path}/$key.mp4');
    if (await file.exists() && await file.length() > 1024) {
      return file;
    }
    if (await file.exists()) {
      await file.delete();
    }
    final cutoff = DateTime.now().subtract(const Duration(days: 2));
    await for (final entity in dir.list()) {
      if (entity is File) {
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) {
          await entity.delete();
        }
      }
    }
    await PlatformHttp.download(
      result.mediaUrl,
      file.path,
      headers: result.headers,
    );
    return file;
  }

  ContentDocument _segmentDocument(ContentDocument original) {
    return resegmentDocument(
      original,
      SegmentationOptions(
        mode: _segmentationMode,
        maxChars: _segmentationMaxChars,
        gapMs: _segmentationGapMs,
      ),
    );
  }

  Future<ContentDocument?> _tryAiSegmentation(
    ContentDocument original, {
    bool silent = false,
  }) async {
    if (_aiSegmenting) {
      return null;
    }
    final config = await ref.read(aiConfigProvider.future);
    if (!config.isConfigured) {
      if (!silent) {
        _showMessage('请先在设置中配置 AI 接口');
      }
      return null;
    }
    if (!mounted) {
      return null;
    }
    setState(() {
      _aiSegmenting = true;
      _inlineMessage = 'AI 正在分句…';
      _inlineProgress = null;
    });
    try {
      final segments = await const AiSentenceSegmenter().segment(
        config: config,
        document: original,
        onProgress: (completed, total) {
          if (mounted) {
            setState(() {
              _inlineMessage = 'AI 分句 $completed/$total';
              _inlineProgress = total > 0 ? completed / total : null;
            });
          }
        },
      );
      if (segments == null) {
        if (!silent) {
          _showMessage('AI 分句失败，已改用本地分句');
        }
        return null;
      }
      final segmented = original.copyWith(segments: segments);
      if (!mounted) {
        return null;
      }
      setState(() {
        _originalDocument = original;
        _baseDocument = segmented;
        _document = segmented;
        _notesExpanded = false;
      });
      await _saveGeneratedCache();
      _showMessage('AI 分句完成，共 ${segments.length} 句');
      return segmented;
    } catch (error) {
      if (!silent) {
        _showMessage('AI 分句失败：$error');
      }
      return null;
    } finally {
      if (mounted) {
        setState(() {
          _aiSegmenting = false;
          _inlineMessage = null;
          _inlineProgress = null;
        });
      }
    }
  }

  Future<void> _autoSegmentImported(ContentDocument original) async {
    final ai = await _tryAiSegmentation(original, silent: true);
    if (ai == null) {
      return;
    }
    final cached = await const ContentStore().loadAnalysis(ai);
    if (cached != null && mounted) {
      setState(() => _document = cached);
    }
  }

  Future<void> _processGeneratedSubtitles(
    ContentDocument original,
    ContentDocument local,
  ) async {
    var document = local;
    if (_segmentationMode == SubtitleSegmentation.ai) {
      final ai = await _tryAiSegmentation(original, silent: true);
      if (ai != null) {
        document = ai;
      }
    }
    await _maybeCorrectSubtitles(document);
  }

  Future<void> _showSegmentationOptions() async {
    final original = _originalDocument;
    if (original == null) {
      return;
    }
    var mode = _segmentationMode;
    var maxChars = _segmentationMaxChars;
    var gapMs = _segmentationGapMs;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) {
          final preview = resegmentDocument(
            original,
            SegmentationOptions(mode: mode, maxChars: maxChars, gapMs: gapMs),
          );
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('分句方式', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    '当前预览：${preview.segments.length} 句',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  for (final option in SubtitleSegmentation.values)
                    RadioListTile<SubtitleSegmentation>(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: option,
                      groupValue: mode,
                      title: Text(_segmentationLabel(option)),
                      onChanged: (value) {
                        if (value != null) {
                          setSheetState(() => mode = value);
                        }
                      },
                    ),
                  if (mode != SubtitleSegmentation.original) ...[
                    const SizedBox(height: 8),
                    Text('合并后单句最多 $maxChars 字'),
                    Slider(
                      value: maxChars.toDouble(),
                      min: 30,
                      max: 120,
                      divisions: 18,
                      label: '$maxChars',
                      onChanged: (value) =>
                          setSheetState(() => maxChars = value.round()),
                    ),
                    Text('短句合并间隔 ${gapMs}ms'),
                    Slider(
                      value: gapMs.toDouble(),
                      min: 0,
                      max: 1500,
                      divisions: 15,
                      label: '$gapMs',
                      onChanged: (value) =>
                          setSheetState(() => gapMs = value.round()),
                    ),
                  ],
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () async {
                        Navigator.of(context).pop();
                        await _applySegmentation(mode, maxChars, gapMs);
                      },
                      child: const Text('应用分句'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _applySegmentation(
    SubtitleSegmentation mode,
    int maxChars,
    int gapMs,
  ) async {
    final original = _originalDocument;
    if (original == null) {
      return;
    }
    setState(() {
      _segmentationMode = mode;
      _segmentationMaxChars = maxChars;
      _segmentationGapMs = gapMs;
    });
    if (mode == SubtitleSegmentation.ai) {
      final ai = await _tryAiSegmentation(original);
      if (ai == null) {
        final fallback = resegmentDocument(
          original,
          const SegmentationOptions(mode: SubtitleSegmentation.smart),
        );
        if (!mounted) {
          return;
        }
        setState(() {
          _baseDocument = fallback;
          _document = fallback;
          _notesExpanded = false;
        });
      } else {
        final cached = await const ContentStore().loadAnalysis(ai);
        if (cached != null && mounted) {
          setState(() => _document = cached);
        }
      }
      return;
    }
    final segmented = _segmentDocument(original);
    final cached = await const ContentStore().loadAnalysis(segmented);
    if (!mounted) {
      return;
    }
    setState(() {
      _baseDocument = segmented;
      _document = cached ?? segmented;
      _notesExpanded = false;
    });
    _showMessage(
      cached == null
          ? '已分为 ${segmented.segments.length} 句，请重新 AI 解析'
          : '已分为 ${segmented.segments.length} 句，已载入缓存',
    );
  }

  static String _segmentationLabel(SubtitleSegmentation mode) {
    return switch (mode) {
      SubtitleSegmentation.original => '保留原字幕分句',
      SubtitleSegmentation.mergeShort => '合并短句',
      SubtitleSegmentation.punctuation => '按标点分句',
      SubtitleSegmentation.smart => '智能：先合并再分句',
      SubtitleSegmentation.ai => 'AI 智能分句',
    };
  }

  Future<void> _pickSubtitle() async {
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['srt', 'vtt', 'ass', 'ssa', 'lrc', 'txt'],
      withData: true,
    );
    final file = (result != null && result.files.isNotEmpty)
        ? result.files.first
        : null;
    if (file == null) {
      return;
    }
    setState(() => _busy = true);
    try {
      final bytes = file.bytes ?? await File(file.path!).readAsBytes();
      final raw = String.fromCharCodes(bytes);
      final text = _decodeUtf8(bytes, fallback: raw);
      final parsed = SubtitleParser.parse(text, fileName: file.name);
      if (parsed.segments.isEmpty) {
        _showMessage('没有解析到字幕内容');
        return;
      }
      final title = _stripExtension(_videoName ?? '未命名视频');
      final detected = detectLanguage(text);
      final document = ContentDocument(
        meta: ContentMeta(
          title: title,
          source: _videoName,
          language: detected,
          durationMs: _controller?.value.duration.inMilliseconds,
        ),
        segments: parsed.segments,
      );
      final segmented = _segmentDocument(document);
      setState(() {
        _language = detected;
        _originalDocument = document;
        _baseDocument = segmented;
        _document = segmented;
        _notesExpanded = false;
        _subtitleName = '${file.name} · ${parsed.format.toUpperCase()}';
      });
      if (_segmentationMode == SubtitleSegmentation.ai) {
        _showMessage(
          '已载入 ${segmented.segments.length} 句 · ${readingLanguageFor(detected).label}，AI 分句中…',
        );
        unawaited(_autoSegmentImported(document));
      } else {
        final cached = await const ContentStore().loadAnalysis(segmented);
        if (!mounted) {
          return;
        }
        if (cached != null) {
          setState(() => _document = cached);
          _showMessage(
            '已载入 ${cached.segments.length} 句 · ${readingLanguageFor(detected).label}（含 AI 缓存）',
          );
        } else {
          _showMessage(
            '已载入 ${segmented.segments.length} 句 · 识别为 ${readingLanguageFor(detected).label}',
          );
        }
      }
    } catch (error) {
      _showMessage('字幕解析失败：$error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  static String _decodeUtf8(List<int> bytes, {required String fallback}) {
    try {
      return const Utf8Decoder(allowMalformed: true).convert(bytes);
    } catch (_) {
      return fallback;
    }
  }

  static String _stripExtension(String name) {
    final index = name.lastIndexOf('.');
    return index > 0 ? name.substring(0, index) : name;
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  ContentToken? _tokenFor(String word, String sentence) {
    final document = _document;
    if (document == null) {
      return null;
    }
    for (final segment in document.segments) {
      if (segment.text != sentence) {
        continue;
      }
      for (final candidate in segment.tokens) {
        if (candidate.surface.toLowerCase() == word.toLowerCase()) {
          return candidate;
        }
      }
    }
    return null;
  }

  void _showWord(String word, String sentence) {
    showWordExplanation(
      context,
      word: word,
      sentence: sentence,
      language: _document?.meta.language ?? 'en',
      token: _tokenFor(word, sentence),
      sourceTitle: _document?.meta.title,
    );
  }

  void _showPhrase(ContentPhrase phrase, ContentSegment segment) {
    final meaning = [phrase.meaning, phrase.usage]
        .where((value) => value != null && value.isNotEmpty)
        .join(' · ');
    showWordExplanation(
      context,
      word: phrase.text,
      sentence: segment.text,
      language: _document?.meta.language ?? 'en',
      token: ContentToken(
        surface: phrase.text,
        lemma: phrase.text,
        pos: 'phrase',
        meaning: meaning.isEmpty ? null : meaning,
      ),
      sourceTitle: _document?.meta.title,
    );
  }

  Future<void> _toggleNotes() async {
    final document = _document;
    if (document == null) {
      return;
    }
    if (_notesExpanded) {
      setState(() => _notesExpanded = false);
      return;
    }
    if (!document.hasRichAnalysis) {
      await _analyzeSubtitle();
    }
    if (!mounted) {
      return;
    }
    if (_document?.hasRichAnalysis ?? false) {
      setState(() => _notesExpanded = true);
    }
  }

  void _showGrammar(ContentSegment segment) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        final theme = Theme.of(context);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('语法点', style: theme.textTheme.titleLarge),
                const SizedBox(height: 4),
                Text(
                  segment.text,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                for (final note in segment.grammar) ...[
                  Text(note.pattern, style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  Text(note.explanation, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 12),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _analyzeSubtitle() async {
    final document = _document;
    if (document == null || _analyzing) {
      return;
    }
    final config = await ref.read(aiConfigProvider.future);
    if (!config.isConfigured) {
      _showMessage('请先在「设置」页配置 AI 接口');
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _analyzing = true;
      _analysisCompleted = 0;
      _analysisTotal = 0;
      _analysisFailed = 0;
    });
    try {
      final segments = await const SubtitleAnalyzer().analyze(
        config: config,
        document: document,
        onBatch: (batch, completed, total, failed) {
          if (!mounted) {
            return;
          }
          setState(() {
            _analysisCompleted = completed;
            _analysisTotal = total;
            _analysisFailed = failed;
            if (batch.isNotEmpty && _document != null) {
              _document = applyAnalysis(_document!, batch);
            }
          });
        },
      );
      final enriched = document.copyWith(segments: segments);
      await const ContentStore().saveAnalysis(enriched);
      if (!mounted) {
        return;
      }
      setState(() {
        _document = enriched;
        _notesExpanded = true;
      });
      await _saveGeneratedCache();
      _showMessage(
        _analysisFailed > 0
            ? '解析完成 ${_analysisTotal - _analysisFailed}/$_analysisTotal，失败 $_analysisFailed 块'
            : '解析完成，已保存 JSON 缓存',
      );
    } catch (error) {
      _showMessage('解析失败：$error');
    } finally {
      if (mounted) {
        setState(() => _analyzing = false);
      }
    }
  }

  Future<void> _extractVocab() async {
    final document = _document;
    if (document == null) {
      return;
    }
    final added = await ref.read(vocabStoreProvider).addFromDocument(document);
    if (added > 0) {
      ref.read(vocabVersionProvider.notifier).state++;
    }
    _showMessage(added > 0 ? '已添加 $added 个生词' : '没有新的生词可添加');
  }

  Future<void> _changeSpeed(double speed) async {
    setState(() => _speed = speed);
    await _controller?.setPlaybackSpeed(speed);
  }

  Future<void> _changeLanguage(String code) async {
    final original = _originalDocument ?? _baseDocument;
    if (original == null || original.meta.language == code) {
      setState(() => _language = code);
      return;
    }
    final updatedOriginal = original.copyWith(
      meta: original.meta.copyWith(language: code),
    );
    final updatedBase = _segmentDocument(updatedOriginal);
    final cached = await const ContentStore().loadAnalysis(updatedBase);
    if (!mounted) {
      return;
    }
    setState(() {
      _language = code;
      _originalDocument = updatedOriginal;
      _baseDocument = updatedBase;
      _document = cached ?? updatedBase;
      if (cached == null) {
        _notesExpanded = false;
      }
    });
    _showMessage(
      cached == null
          ? '字幕语言已设为 ${readingLanguageFor(code).label}，重新展开即可用该语言解析'
          : '已切换为 ${readingLanguageFor(code).label} 并载入缓存',
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final appearance = ref.watch(appearanceProvider);
    final extremeGlass = appearance.glassEnabled &&
        appearance.glassQuality == GlassQualityLevel.extreme;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _videoName == null ? '视频学习' : _stripExtension(_videoName!),
        ),
        actions: [
          PopupMenuButton<String>(
            tooltip: '更多',
            enabled: _document != null && !_analyzing,
            onSelected: (value) {
              if (value == 'analyze') {
                _analyzeSubtitle();
              } else if (value == 'vocab') {
                _extractVocab();
              }
            },
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'analyze',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.auto_awesome),
                  title: Text('AI 解析字幕'),
                ),
              ),
              PopupMenuItem(
                value: 'vocab',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.style_outlined),
                  title: Text('提取生词到生词本'),
                ),
              ),
            ],
          ),
          IconButton(
            tooltip: '本地视频库',
            onPressed: _busy ? null : _openVideoLibrary,
            icon: const Icon(Icons.video_library_outlined),
          ),
          IconButton(
            tooltip: '在线视频（实验性）',
            onPressed: _busy ? null : _openOnlineVideo,
            icon: const Icon(Icons.public),
          ),
          IconButton(
            tooltip: '载入外挂字幕',
            onPressed: _busy ? null : _pickSubtitle,
            icon: const Icon(Icons.subtitles_outlined),
          ),
          IconButton(
            tooltip: '选择视频',
            onPressed: _busy ? null : _pickVideo,
            icon: const Icon(Icons.video_file_outlined),
          ),
        ],
      ),
      body: controller == null
          ? _EmptyState(
              onPickVideo: _busy ? null : _pickVideo,
              onOnlineVideo: _busy ? null : _openOnlineVideo,
            )
          : Column(
              children: [
                _VideoStage(
                  controller: controller,
                  speed: _speed,
                  onSpeedChanged: _changeSpeed,
                ),
                if (_document == null)
                  Expanded(
                    child: _NoSubtitleHint(
                      onPickSubtitle: _busy ? null : _pickSubtitle,
                      onTranscribe: _audioUrl == null || _transcribing
                          ? null
                          : _transcribeOnline,
                      onOfflineTranscribe: _transcribing
                          ? null
                          : _transcribeOffline,
                      transcribing: _transcribing,
                      progressMessage: _inlineMessage,
                      progressValue: _inlineProgress,
                    ),
                  )
                else ...[
                  if (_correcting || _aiSegmenting)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          LinearProgressIndicator(value: _inlineProgress),
                          const SizedBox(height: 4),
                          Text(
                            _inlineMessage ?? 'AI 处理中…',
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                        ],
                      ),
                    ),
                  _SubtitleHeader(
                    title: _subtitleName ?? '字幕',
                    count: _document!.segments.length,
                    language: _language,
                    onLanguageChanged: _changeLanguage,
                    analyzing: _analyzing,
                    analysisCompleted: _analysisCompleted,
                    analysisTotal: _analysisTotal,
                    analysisFailed: _analysisFailed,
                    notesExpanded: _notesExpanded,
                    onToggleNotes: _toggleNotes,
                    onResegment: _showSegmentationOptions,
                    onAnalyze: _analyzeSubtitle,
                    onExtract: _extractVocab,
                  ),
                  Expanded(
                    child: extremeGlass
                        ? GlassContainer(
                            quality: GlassQuality.premium,
                            margin: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                            child: _ScrollingSubtitles(
                              controller: controller,
                              document: _document!,
                              notesExpanded: _notesExpanded,
                              onWordTap: _showWord,
                              onGrammarTap: _showGrammar,
                              onPhraseTap: _showPhrase,
                              onUndoCorrection: _undoCorrection,
                            ),
                          )
                        : _ScrollingSubtitles(
                            controller: controller,
                            document: _document!,
                            notesExpanded: _notesExpanded,
                            onWordTap: _showWord,
                            onGrammarTap: _showGrammar,
                            onPhraseTap: _showPhrase,
                            onUndoCorrection: _undoCorrection,
                          ),
                  ),
                ],
              ],
            ),
      floatingActionButton: _busy
          ? const FloatingActionButton(
              onPressed: null,
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : null,
    );
  }
}

class _VideoStage extends StatelessWidget {
  const _VideoStage({
    required this.controller,
    required this.speed,
    required this.onSpeedChanged,
  });

  final VideoPlayerController controller;
  final double speed;
  final ValueChanged<double> onSpeedChanged;

  static const _speeds = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final durationMs = value.duration.inMilliseconds;
        final positionMs = durationMs > 0
            ? value.position.inMilliseconds.clamp(0, durationMs)
            : 0;
        final aspect = value.aspectRatio > 0 ? value.aspectRatio : 16 / 9;
        return AspectRatio(
          aspectRatio: aspect.clamp(1.15, 2.4),
          child: Stack(
            fit: StackFit.expand,
            children: [
              const ColoredBox(color: Colors.black),
              Center(
                child: AspectRatio(
                  aspectRatio: aspect,
                  child: VideoPlayer(controller),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 24, 8, 4),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Color(0xCC000000)],
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          activeTrackColor: Colors.white,
                          inactiveTrackColor: Colors.white24,
                          thumbColor: Colors.white,
                          overlayColor: Colors.white24,
                        ),
                        child: Slider(
                          value: positionMs.toDouble().clamp(
                            0,
                            durationMs > 0 ? durationMs.toDouble() : 1,
                          ),
                          max: durationMs > 0 ? durationMs.toDouble() : 1,
                          onChanged: durationMs > 0
                              ? (next) => controller.seekTo(
                                  Duration(milliseconds: next.toInt()),
                                )
                              : null,
                        ),
                      ),
                      Row(
                        children: [
                          IconButton(
                            color: Colors.white,
                            onPressed: () => value.isPlaying
                                ? controller.pause()
                                : controller.play(),
                            icon: Icon(
                              value.isPlaying
                                  ? Icons.pause
                                  : Icons.play_arrow,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '${_formatMs(positionMs)} / ${_formatMs(durationMs)}',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                          const Spacer(),
                          PopupMenuButton<double>(
                            initialValue: speed,
                            tooltip: '播放速度',
                            onSelected: onSpeedChanged,
                            itemBuilder: (context) => [
                              for (final item in _speeds)
                                PopupMenuItem(
                                  value: item,
                                  child: Text(
                                    item == 1.0
                                        ? '1.0x（正常）'
                                        : '${item}x',
                                  ),
                                ),
                            ],
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.speed,
                                    color: Colors.white,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '${speed}x',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SubtitleHeader extends StatelessWidget {
  const _SubtitleHeader({
    required this.title,
    required this.count,
    required this.language,
    required this.onLanguageChanged,
    required this.analyzing,
    required this.analysisCompleted,
    required this.analysisTotal,
    required this.analysisFailed,
    required this.notesExpanded,
    required this.onToggleNotes,
    required this.onResegment,
    required this.onAnalyze,
    required this.onExtract,
  });

  final String title;
  final int count;
  final String language;
  final ValueChanged<String> onLanguageChanged;
  final bool analyzing;
  final int analysisCompleted;
  final int analysisTotal;
  final int analysisFailed;
  final bool notesExpanded;
  final VoidCallback onToggleNotes;
  final VoidCallback onResegment;
  final VoidCallback onAnalyze;
  final VoidCallback onExtract;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('字幕 · $count 条', style: theme.textTheme.titleSmall),
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (analyzing)
                  Text(
                    'AI 解析 $analysisCompleted/$analysisTotal'
                    '${analysisFailed > 0 ? ' · 失败 $analysisFailed' : ''}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                PopupMenuButton<String>(
                  tooltip: '字幕语言',
                  initialValue: language,
                  onSelected: onLanguageChanged,
                  itemBuilder: (context) => [
                    for (final item in readingLanguages)
                      PopupMenuItem(
                        value: item.code,
                        child: Text(item.label),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.translate,
                          size: 14,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          readingLanguageFor(language).label,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        Icon(
                          Icons.arrow_drop_down,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '分句方式',
            onPressed: onResegment,
            icon: const Icon(Icons.segment),
          ),
          IconButton(
            tooltip: notesExpanded ? '收起语法与短语' : '展开语法与短语',
            onPressed: onToggleNotes,
            icon: Icon(
              notesExpanded ? Icons.unfold_less : Icons.unfold_more,
            ),
          ),
          IconButton(
            tooltip: '提取生词',
            onPressed: onExtract,
            icon: const Icon(Icons.style_outlined),
          ),
          if (analyzing)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else
            IconButton(
              tooltip: 'AI 解析字幕',
              onPressed: onAnalyze,
              icon: const Icon(Icons.auto_awesome),
            ),
        ],
      ),
    );
  }
}

class _ScrollingSubtitles extends StatefulWidget {
  const _ScrollingSubtitles({
    required this.controller,
    required this.document,
    required this.notesExpanded,
    required this.onWordTap,
    required this.onGrammarTap,
    required this.onPhraseTap,
    required this.onUndoCorrection,
  });

  final VideoPlayerController controller;
  final ContentDocument document;
  final bool notesExpanded;
  final void Function(String word, String sentence) onWordTap;
  final void Function(ContentSegment segment) onGrammarTap;
  final void Function(ContentPhrase phrase, ContentSegment segment) onPhraseTap;
  final void Function(ContentSegment segment) onUndoCorrection;

  @override
  State<_ScrollingSubtitles> createState() => _ScrollingSubtitlesState();
}

class _ScrollingSubtitlesState extends State<_ScrollingSubtitles> {
  final ItemScrollController _scrollController = ItemScrollController();
  int _activeIndex = -1;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onTick);
    _onTick();
  }

  @override
  void didUpdateWidget(covariant _ScrollingSubtitles oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTick);
      widget.controller.addListener(_onTick);
    }
    _onTick();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTick);
    super.dispose();
  }

  void _onTick() {
    final position = widget.controller.value.position.inMilliseconds;
    final segment = widget.document.segmentAt(position);
    final segments = widget.document.segments;
    final index = segment?.index ??
        (segments.isNotEmpty && position > segments.last.endMs
            ? segments.last.index
            : -1);
    if (index == _activeIndex) {
      return;
    }
    if (mounted) {
      setState(() => _activeIndex = index);
    } else {
      _activeIndex = index;
    }
    if (index >= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scrollController.isAttached) {
          return;
        }
        _scrollController.scrollTo(
          index: index,
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
          alignment: 0.28,
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ScrollablePositionedList.builder(
      itemScrollController: _scrollController,
      itemCount: widget.document.segments.length,
      padding: const EdgeInsets.symmetric(vertical: 16),
      itemBuilder: (context, index) {
        final segment = widget.document.segments[index];
        final isActive = index == _activeIndex;
        if (!isActive) {
          return InkWell(
            onTap: () => widget.controller.seekTo(
              Duration(milliseconds: segment.startMs),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
              child: Text(
                segment.text.replaceAll('\n', ' '),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant.withValues(
                    alpha: 0.62,
                  ),
                  height: 1.4,
                ),
              ),
            ),
          );
        }
        return Container(
          margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
          decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(12),
            border: Border(
              left: BorderSide(
                color: theme.colorScheme.primary,
                width: 3,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InteractiveLine(
                text: segment.text,
                translation: segment.translation,
                onWordTap: widget.onWordTap,
                textAlign: TextAlign.left,
                language: widget.document.meta.language,
                baseStyle: TextStyle(
                  color: theme.colorScheme.onPrimaryContainer,
                  fontSize: 17,
                  height: 1.4,
                  fontWeight: FontWeight.w600,
                ),
                wordStyle: TextStyle(
                  color: theme.colorScheme.onPrimaryContainer,
                  fontSize: 17,
                  height: 1.4,
                  fontWeight: FontWeight.w700,
                  decoration: TextDecoration.underline,
                  decorationColor: theme.colorScheme.primary,
                  decorationStyle: TextDecorationStyle.dotted,
                ),
                translationStyle: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onPrimaryContainer.withValues(
                    alpha: 0.8,
                  ),
                ),
              ),
              if (segment.isCorrected) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Tooltip(
                      message: segment.correctionNote ?? 'AI 修正',
                      child: ActionChip(
                        avatar: const Icon(Icons.auto_fix_high, size: 16),
                        label: const Text('AI 修正'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => widget.onUndoCorrection(segment),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () => widget.onUndoCorrection(segment),
                      child: const Text('撤销'),
                    ),
                  ],
                ),
              ],
              if (widget.notesExpanded) ...[
                const SizedBox(height: 8),
                SegmentNotes(
                  segment: segment,
                  textColor: theme.colorScheme.onPrimaryContainer.withValues(
                    alpha: 0.9,
                  ),
                  onPhraseTap: (phrase) =>
                      widget.onPhraseTap(phrase, segment),
                ),
              ] else if (segment.grammar.isNotEmpty) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ActionChip(
                    avatar: const Icon(Icons.psychology_outlined, size: 16),
                    label: Text('语法 · ${segment.grammar.length}'),
                    onPressed: () => widget.onGrammarTap(segment),
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _NoSubtitleHint extends StatelessWidget {
  const _NoSubtitleHint({
    required this.onPickSubtitle,
    this.onTranscribe,
    this.onOfflineTranscribe,
    this.transcribing = false,
    this.progressMessage,
    this.progressValue,
  });

  final VoidCallback? onPickSubtitle;
  final VoidCallback? onTranscribe;
  final VoidCallback? onOfflineTranscribe;
  final bool transcribing;
  final String? progressMessage;
  final double? progressValue;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.subtitles_outlined,
              size: 48,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 12),
            Text('载入外挂字幕开始学习', style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              '支持 SRT / VTT / ASS / LRC，字幕会以滚动列表跟随播放进度。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onPickSubtitle,
              icon: const Icon(Icons.subtitles_outlined),
              label: const Text('载入字幕'),
            ),
            if (onTranscribe != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: transcribing ? null : onTranscribe,
                icon: transcribing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.graphic_eq),
                label: Text(transcribing ? '正在识别语音…' : 'AI 听写字幕'),
              ),
            ],
            if (onOfflineTranscribe != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: transcribing ? null : onOfflineTranscribe,
                icon: const Icon(Icons.offline_bolt_outlined),
                label: const Text('离线字幕识别'),
              ),
            ],
            if (progressMessage != null) ...[
              const SizedBox(height: 12),
              SizedBox(
                width: 260,
                child: LinearProgressIndicator(value: progressValue),
              ),
              const SizedBox(height: 6),
              Text(
                progressMessage!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _formatMs(int ms) {
  final duration = Duration(milliseconds: ms);
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (duration.inHours > 0) {
    return '${duration.inHours}:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onPickVideo, required this.onOnlineVideo});

  final VoidCallback? onPickVideo;
  final VoidCallback? onOnlineVideo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.movie_filter_outlined,
              size: 72,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text('从本地选择视频', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              '视频在上方播放，字幕以滚动列表跟随，支持点词查询、倍速与 AI 解析。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: onPickVideo,
              icon: const Icon(Icons.video_file_outlined),
              label: const Text('选择视频'),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: onOnlineVideo,
              icon: const Icon(Icons.public),
              label: const Text('在线视频（实验性）'),
            ),
          ],
        ),
      ),
    );
  }
}
