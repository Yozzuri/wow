import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:video_player/video_player.dart';

import '../../core/ai/ai_settings.dart';
import '../../core/ai/offline_transcription.dart';
import '../../core/ai/subtitle_analyzer.dart';
import '../../core/models/content_document.dart';
import '../../core/ai/transcription_service.dart';
import '../../core/net/platform_http.dart';
import '../../core/video/online_video.dart';
import '../../core/video/online_video_settings.dart';
import '../../core/reading/reading_book.dart';
import '../../core/storage/content_store.dart';
import '../../core/subtitle/subtitle_parser.dart';
import '../../core/vocab/vocab_store.dart';
import '../common/interactive_line.dart';
import '../common/segment_notes.dart';
import '../common/word_explanation_sheet.dart';
import 'online_video_sheet.dart';

class VideoScreen extends ConsumerStatefulWidget {
  const VideoScreen({super.key});

  @override
  ConsumerState<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends ConsumerState<VideoScreen> {
  VideoPlayerController? _controller;
  ContentDocument? _document;
  ContentDocument? _baseDocument;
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

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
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
        _subtitleName = null;
        _notesExpanded = false;
        _audioUrl = null;
        _onlineHeaders = const {};
      });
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
      if (result.document == null) {
        _showMessage('视频已开始播放，但没有找到在线字幕，可以手动导入字幕文件');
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

  Future<String?> _chooseOfflineLanguage() {
    return showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('离线字幕识别'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('en'),
            child: const ListTile(
              leading: Icon(Icons.translate),
              title: Text('英语 · Vosk'),
              subtitle: Text('首次需下载约 40MB 模型'),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('zh'),
            child: const ListTile(
              leading: Icon(Icons.translate),
              title: Text('中文 · Vosk'),
              subtitle: Text('首次需下载约 42MB 模型'),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('ja'),
            child: const ListTile(
              leading: Icon(Icons.translate),
              title: Text('日语 · Moonshine Tiny'),
              subtitle: Text('首次需下载约 69MB 模型'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _transcribeOffline() async {
    if (_transcribing) {
      return;
    }
    final language = await _chooseOfflineLanguage();
    if (language == null || !mounted) {
      return;
    }
    final progress = ValueNotifier<({String message, double? value})>(
      (message: '准备中…', value: null),
    );
    var dialogOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('离线字幕识别'),
        content: ValueListenableBuilder<({String message, double? value})>(
          valueListenable: progress,
          builder: (context, info, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(info.message),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: info.value),
            ],
          ),
        ),
      ),
    ).ignore();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    File? downloadedAudio;
    setState(() => _transcribing = true);
    try {
      String inputPath;
      final localPath = _localVideoPath;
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
        progress.value = (message: '下载音频…', value: null);
        await PlatformHttp.download(
          audio,
          downloadedAudio.path,
          headers: _onlineHeaders,
        );
        inputPath = downloadedAudio.path;
      }
      final document = await const OfflineTranscriptionService().transcribe(
        mediaPath: inputPath,
        language: language,
        title: _videoName ?? '视频',
        onProgress: (message, value) =>
            progress.value = (message: message, value: value),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _document = document;
        _baseDocument = document;
        _subtitleName =
            '离线听写 · ${document.meta.source?.replaceFirst('离线听写 · ', '') ?? ''}';
        _language = document.meta.language;
        _notesExpanded = false;
      });
      _showMessage('离线识别完成，共 ${document.segments.length} 句');
    } catch (error) {
      _showMessage('离线识别失败：$error');
    } finally {
      if (dialogOpen && mounted) {
        dialogOpen = false;
        Navigator.of(context, rootNavigator: true).pop();
      }
      if (downloadedAudio != null && await downloadedAudio.exists()) {
        await downloadedAudio.delete();
      }
      progress.dispose();
      if (mounted) {
        setState(() => _transcribing = false);
      }
    }
  }

  Future<void> _transcribeOnline() async {
    final audio = _audioUrl;
    if (audio == null || _transcribing) {
      return;
    }
    setState(() => _transcribing = true);
    File? audioFile;
    try {
      final config = await ref.read(aiConfigProvider.future);
      if (!config.isConfigured) {
        _showMessage('请先在设置中配置 AI 接口');
        return;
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
      final size = await audioFile.length();
      if (size > TranscriptionService.maxBytes) {
        _showMessage('音频超过 25MB，暂时无法一次转写');
        return;
      }
      final model = ref.read(onlineVideoSettingsProvider).transcriptionModel;
      _showMessage('正在识别语音（$model）…');
      final document = await const TranscriptionService().transcribe(
        config: config,
        filePath: audioFile.path,
        language: _language,
        title: _videoName ?? '在线视频',
        model: model,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _document = document;
        _baseDocument = document;
        _subtitleName = 'AI 听写 · $model';
        _language = document.meta.language;
        _notesExpanded = false;
      });
      _showMessage('字幕听写完成，共 ${document.segments.length} 句');
    } catch (error) {
      if (mounted) {
        _showMessage('语音识别失败：$error');
      }
    } finally {
      if (audioFile != null && await audioFile.exists()) {
        await audioFile.delete();
      }
      if (mounted) {
        setState(() => _transcribing = false);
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
      setState(() {
        _language = detected;
        _baseDocument = document;
        _document = document;
        _notesExpanded = false;
        _subtitleName = '${file.name} · ${parsed.format.toUpperCase()}';
      });
      final cached = await const ContentStore().loadAnalysis(document);
      if (!mounted) {
        return;
      }
      if (cached != null) {
        setState(() => _document = cached);
        _showMessage(
          '已载入 ${cached.segments.length} 条字幕 · ${readingLanguageFor(detected).label}（含 AI 缓存）',
        );
      } else {
        _showMessage(
          '已载入 ${parsed.segments.length} 条字幕 · 识别为 ${readingLanguageFor(detected).label}',
        );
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
    final base = _baseDocument;
    if (base == null || base.meta.language == code) {
      setState(() => _language = code);
      return;
    }
    final updatedBase = base.copyWith(
      meta: base.meta.copyWith(language: code),
    );
    final cached = await const ContentStore().loadAnalysis(updatedBase);
    if (!mounted) {
      return;
    }
    setState(() {
      _language = code;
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
                    ),
                  )
                else ...[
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
                    onAnalyze: _analyzeSubtitle,
                    onExtract: _extractVocab,
                  ),
                  Expanded(
                    child: _ScrollingSubtitles(
                      controller: controller,
                      document: _document!,
                      notesExpanded: _notesExpanded,
                      onWordTap: _showWord,
                      onGrammarTap: _showGrammar,
                      onPhraseTap: _showPhrase,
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
  });

  final VideoPlayerController controller;
  final ContentDocument document;
  final bool notesExpanded;
  final void Function(String word, String sentence) onWordTap;
  final void Function(ContentSegment segment) onGrammarTap;
  final void Function(ContentPhrase phrase, ContentSegment segment) onPhraseTap;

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
  });

  final VoidCallback? onPickSubtitle;
  final VoidCallback? onTranscribe;
  final VoidCallback? onOfflineTranscribe;
  final bool transcribing;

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
