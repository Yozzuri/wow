import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../language/languages.dart';
import 'ai_client.dart';
import 'ai_settings.dart';

enum WordFormKind { lemma, inflected, independent }

class WordSense {
  const WordSense({required this.pos, required this.meaning});
  final String pos;
  final String meaning;
  Map<String, dynamic> toJson() => {'pos': pos, 'meaning': meaning};
  factory WordSense.fromJson(Map<String, dynamic> json) => WordSense(
    pos: _firstString(
      json['pos'] ?? json['partOfSpeech'] ?? json['part_of_speech'],
    ),
    meaning: _joinStrings(
      json['meaning'] ?? json['definition'] ?? json['gloss'],
    ),
  );
}

class WordFormInfo {
  const WordFormInfo({required this.label, required this.value});
  final String label;
  final String value;
  Map<String, dynamic> toJson() => {'label': label, 'value': value};
  factory WordFormInfo.fromJson(Map<String, dynamic> json) => WordFormInfo(
    label: _firstString(json['label']),
    value: _joinStrings(json['value']),
  );
}

class WordAnalysis {
  const WordAnalysis({
    required this.surface,
    required this.lemma,
    this.kind = WordFormKind.lemma,
    this.surfaceReading,
    this.lemmaReading,
    this.relation = '',
    this.senses = const [],
    this.forms = const [],
    this.inflectionChanged = false,
    this.inflectionSummary = '',
    this.inflectionExplanation = '',
    this.lemmaSentence,
    this.usage = '',
    this.examples = const [],
    this.detailMarkdown = '',
    this.parseFailed = false,
  });

  final String surface;
  final String lemma;
  final WordFormKind kind;
  final String? surfaceReading;
  final String? lemmaReading;
  final String relation;
  final List<WordSense> senses;
  final List<WordFormInfo> forms;
  final bool inflectionChanged;
  final String inflectionSummary;
  final String inflectionExplanation;
  final String? lemmaSentence;
  final String usage;
  final List<String> examples;
  final String detailMarkdown;
  final bool parseFailed;

  String? get reading => surfaceReading ?? lemmaReading;
  bool get isIndependent => kind == WordFormKind.independent;
  bool get isInflected => kind == WordFormKind.inflected;

  String get meaningSummary => senses
      .map(
        (sense) =>
            sense.pos.isEmpty ? sense.meaning : '${sense.pos} ${sense.meaning}',
      )
      .where((text) => text.trim().isNotEmpty)
      .join('；');

  String get meaning => meaningSummary;

  String? get pos {
    for (final sense in senses) {
      if (sense.pos.trim().isNotEmpty) return sense.pos.trim();
    }
    return null;
  }

  String get inflectionMarkdown {
    if (!inflectionChanged) return '';
    final buffer = StringBuffer('> **变形说明**');
    if (inflectionSummary.trim().isNotEmpty) {
      buffer.write('\n> ${inflectionSummary.trim()}');
    }
    if (inflectionExplanation.trim().isNotEmpty) {
      buffer.write('\n> ${inflectionExplanation.trim()}');
    }
    return buffer.toString();
  }
}

class WordAnalysisCache {
  const WordAnalysisCache();
  static const int _version = 2;
  static const Duration _ttl = Duration(days: 30);

  Future<Directory> _directory() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/word_cache');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  String _hash(String value) => sha1.convert(utf8.encode(value)).toString();
  String _sentenceHash(String sentence) => _hash(sentence.trim());

  Future<Map<String, dynamic>?> _read(String name) async {
    final dir = await _directory();
    final file = File('${dir.path}/$name.json');
    if (!await file.exists()) return null;
    final stat = await file.stat();
    if (DateTime.now().difference(stat.modified) > _ttl) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      return (decoded as Map).cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  Future<void> _write(String name, Map<String, dynamic> data) async {
    final dir = await _directory();
    final file = File('${dir.path}/$name.json');
    await file.writeAsString(
      jsonEncode({
        ...data,
        'version': _version,
        'cachedAt': DateTime.now().toIso8601String(),
      }),
    );
  }

  String _formKey(String language, String surface) =>
      'form_${_hash('$_version|$language|$surface')}';
  String _dictKey(String language, String lemma) =>
      'dict_${_hash('$_version|$language|$lemma')}';
  String _contextKey(
    String language,
    String surface,
    String lemma,
    String sentence,
  ) =>
      'ctx_${_hash('$_version|$language|$surface|$lemma|${_sentenceHash(sentence)}')}';

  Future<String?> _lemmaFor(String language, String surface) async {
    final form = await _read(_formKey(language, surface));
    return form?['lemma'] as String?;
  }

  Future<WordAnalysis?> load({
    required String language,
    required String surface,
    required String sentence,
    String? lemmaHint,
  }) async {
    final form = await _read(_formKey(language, surface));
    final cachedLemma = form?['lemma'] as String?;
    final lemma = (cachedLemma != null && cachedLemma.trim().isNotEmpty)
        ? cachedLemma.trim()
        : (lemmaHint != null && lemmaHint.trim().isNotEmpty)
        ? lemmaHint.trim()
        : null;
    if (lemma == null || lemma.isEmpty) return null;
    final dict = await _read(_dictKey(language, lemma));
    final context = await _read(
      _contextKey(language, surface, lemma, sentence),
    );
    if (dict == null || context == null) return null;
    return _assemble(surface, lemma, form ?? const {}, dict, context);
  }

  WordAnalysis _assemble(
    String surface,
    String lemma,
    Map<String, dynamic> form,
    Map<String, dynamic> dict,
    Map<String, dynamic> context,
  ) {
    final kindName = form['kind'] as String? ?? 'lemma';
    final kind = WordFormKind.values.firstWhere(
      (value) => value.name == kindName,
      orElse: () => WordFormKind.lemma,
    );
    return WordAnalysis(
      surface: surface,
      lemma: lemma,
      kind: kind,
      surfaceReading: form['surfaceReading'] as String?,
      lemmaReading: dict['lemmaReading'] as String?,
      relation: form['relation'] as String? ?? '',
      senses:
          (dict['senses'] as List?)
              ?.whereType<Map>()
              .map((item) => WordSense.fromJson(item.cast<String, dynamic>()))
              .where((sense) => sense.meaning.isNotEmpty)
              .toList() ??
          const [],
      forms:
          (dict['forms'] as List?)
              ?.whereType<Map>()
              .map(
                (item) => WordFormInfo.fromJson(item.cast<String, dynamic>()),
              )
              .where((item) => item.value.isNotEmpty)
              .toList() ??
          const [],
      inflectionChanged: context['changed'] as bool? ?? false,
      inflectionSummary: context['summary'] as String? ?? '',
      inflectionExplanation: context['explanation'] as String? ?? '',
      lemmaSentence: context['lemmaSentence'] as String?,
      usage: dict['usage'] as String? ?? '',
      examples:
          (dict['examples'] as List?)?.whereType<String>().toList() ?? const [],
      detailMarkdown: dict['detail'] as String? ?? '',
    );
  }

  Future<void> save(
    WordAnalysis analysis,
    String language,
    String sentence,
  ) async {
    await _write(_formKey(language, analysis.surface), {
      'kind': analysis.kind.name,
      'lemma': analysis.lemma,
      'surfaceReading': analysis.surfaceReading,
      'relation': analysis.relation,
    });
    await _write(_dictKey(language, analysis.lemma), {
      'lemmaReading': analysis.lemmaReading,
      'senses': analysis.senses.map((sense) => sense.toJson()).toList(),
      'usage': analysis.usage,
      'examples': analysis.examples,
      'forms': analysis.forms.map((form) => form.toJson()).toList(),
      'detail': analysis.detailMarkdown,
    });
    await _write(
      _contextKey(language, analysis.surface, analysis.lemma, sentence),
      {
        'changed': analysis.inflectionChanged,
        'summary': analysis.inflectionSummary,
        'explanation': analysis.inflectionExplanation,
        'lemmaSentence': analysis.lemmaSentence,
      },
    );
  }

  Future<void> clear({
    required String language,
    required String surface,
    required String sentence,
    String? lemmaHint,
  }) async {
    final dir = await _directory();
    final lemma = (lemmaHint != null && lemmaHint.trim().isNotEmpty)
        ? lemmaHint.trim()
        : await _lemmaFor(language, surface);
    final files = <File>[
      File('${dir.path}/${_formKey(language, surface)}.json'),
    ];
    if (lemma != null && lemma.isNotEmpty) {
      files.add(
        File(
          '${dir.path}/${_contextKey(language, surface, lemma, sentence)}.json',
        ),
      );
    }
    for (final file in files) {
      if (await file.exists()) await file.delete();
    }
  }
}

class WordAnalyzer {
  const WordAnalyzer();
  static const WordAnalysisCache _cache = WordAnalysisCache();

  Future<WordAnalysis> analyze({
    required AiConfig config,
    required String word,
    required String sentence,
    required String language,
    String? lemmaHint,
    bool force = false,
  }) async {
    if (!force) {
      final cached = await _cache.load(
        language: language,
        surface: word,
        sentence: sentence,
        lemmaHint: lemmaHint,
      );
      if (cached != null) return cached;
    } else {
      await _cache.clear(
        language: language,
        surface: word,
        sentence: sentence,
        lemmaHint: lemmaHint,
      );
    }
    final client = AiClient(config);
    final raw = await client.chat(
      messages: _messages(word, sentence, language, lemmaHint),
      maxTokens: config.maxOutputTokens,
    );
    var analysis = parseWordAnalysis(
      raw,
      surface: word,
      sentence: sentence,
      lemmaHint: lemmaHint,
    );
    if (analysis.parseFailed) {
      try {
        final retryRaw = await client.chat(
          messages: _retryMessages(word, sentence, language, lemmaHint),
          maxTokens: config.maxOutputTokens,
        );
        final retry = parseWordAnalysis(
          retryRaw,
          surface: word,
          sentence: sentence,
          lemmaHint: lemmaHint,
        );
        if (!retry.parseFailed) {
          analysis = retry;
        }
      } catch (_) {
        // Keep the local fallback below.
      }
    }
    if (!analysis.parseFailed) {
      await _cache.save(analysis, language, sentence);
    }
    return analysis;
  }

  List<Map<String, String>> _messages(
    String word,
    String sentence,
    String language,
    String? lemmaHint,
  ) {
    return [
      {
        'role': 'system',
        'content':
            'You are a compact multilingual dictionary. Answer in Chinese. '
            'Target language: ${readingLanguageFor(language).label} ($language). '
            'Return ONLY one JSON object, no markdown fences, with keys: '
            'classification (lemma|inflected|independent), lemma, surfaceReading, '
            'lemmaReading, relation, senses (array of {pos, meaning}), usage, '
            'examples (string array), forms (array of {label, value}), '
            'inflection ({changed, summary, explanation}), lemmaSentence, detail. '
            'Be concise: at most 2 senses, 4 forms, 2 examples; keep usage/detail short. '
            'classification: lemma for dictionary form, inflected for tense/number/case/'
            'politeness, independent for a word that became its own lexical item. '
            'Use Japanese kana for Japanese readings and IPA for English. '
            'Omit fields you are unsure about; never invent forms.',
      },
      {
        'role': 'user',
        'content': jsonEncode({
          'word': word,
          'sentence': sentence,
          if (lemmaHint != null && lemmaHint.isNotEmpty) 'lemmaHint': lemmaHint,
        }),
      },
    ];
  }

  List<Map<String, String>> _retryMessages(
    String word,
    String sentence,
    String language,
    String? lemmaHint,
  ) {
    return [
      {
        'role': 'system',
        'content':
            'Return ONLY compact JSON, no markdown. Target language: '
            '${readingLanguageFor(language).label}. Keys: lemma, surfaceReading, '
            'senses (max 2 {pos, meaning}), inflection ({changed, summary, '
            'explanation}), lemmaSentence. No other keys, no explanation text.',
      },
      {
        'role': 'user',
        'content': jsonEncode({
          'word': word,
          'sentence': sentence,
          if (lemmaHint != null && lemmaHint.isNotEmpty) 'lemmaHint': lemmaHint,
        }),
      },
    ];
  }
}

const String _fence = '\u0060\u0060\u0060';

WordAnalysis parseWordAnalysis(
  String raw, {
  required String surface,
  required String sentence,
  String? lemmaHint,
}) {
  final text = raw.replaceAll('\uFEFF', '').trim();
  for (final candidate in _jsonCandidates(text)) {
    final repaired = _escapeControlCharsInStrings(candidate)
        .replaceAllMapped(RegExp(r',\s*([}\]])'), (match) => match.group(1)!);
    try {
      final decoded = jsonDecode(repaired);
      Map<String, dynamic>? map;
      if (decoded is Map) {
        map = decoded.cast<String, dynamic>();
      } else if (decoded is List &&
          decoded.isNotEmpty &&
          decoded.first is Map) {
        map = (decoded.first as Map).cast<String, dynamic>();
      }
      if (map == null) {
        continue;
      }
      final analysis = _analysisFromMap(map, surface, sentence, lemmaHint);
      if (analysis != null) {
        return analysis;
      }
    } catch (_) {
      // Try the next balanced JSON candidate.
    }
  }
  return _fallback(raw, surface, sentence, lemmaHint);
}

WordAnalysis? _analysisFromMap(
  Map<String, dynamic> map,
  String surface,
  String sentence,
  String? lemmaHint,
) {
  final rawLemma = _firstString(map['lemma']);
  final kindName = _firstString(map['classification']).toLowerCase();
  var kind = switch (kindName) {
    'independent' => WordFormKind.independent,
    'inflected' => WordFormKind.inflected,
    'lemma' => WordFormKind.lemma,
    _ =>
      (rawLemma.isNotEmpty && rawLemma != surface)
          ? WordFormKind.inflected
          : WordFormKind.lemma,
  };
  var lemma = rawLemma.isEmpty ? (lemmaHint ?? surface) : rawLemma;
  if (kind == WordFormKind.independent) {
    lemma = surface;
  }
  if (kind == WordFormKind.lemma && lemma != surface) {
    kind = WordFormKind.inflected;
  }
  final senses = _parseSenses(map);
  final legacyMeaning = _legacyMeaning(map);
  final detail = _joinStrings(map['detail']);
  final usage = _joinStrings(map['usage']);
  if (senses.isEmpty &&
      legacyMeaning.isEmpty &&
      detail.isEmpty &&
      usage.isEmpty &&
      rawLemma.isEmpty) {
    return null;
  }
  final forms = _parseForms(map);
  final inflection = map['inflection'] is Map
      ? (map['inflection'] as Map).cast<String, dynamic>()
      : const <String, dynamic>{};
  final changed = kind == WordFormKind.inflected;
  final examples = _stringList(map['examples']);
  return WordAnalysis(
    surface: surface,
    lemma: lemma,
    kind: kind,
    surfaceReading: _nullableString(map['surfaceReading'] ?? map['reading']),
    lemmaReading: _nullableString(map['lemmaReading']),
    relation: _joinStrings(map['relation']),
    senses: senses.isEmpty
        ? [
            WordSense(
              pos: (map['pos'] as String? ?? '').trim(),
              meaning: legacyMeaning,
            ),
          ]
        : senses,
    forms: forms,
    inflectionChanged: changed,
    inflectionSummary: changed
        ? _firstString(inflection['summary'], fallback: '$surface → $lemma')
        : '',
    inflectionExplanation: changed
        ? _joinStrings(inflection['explanation'])
        : '',
    lemmaSentence: _nullableString(map['lemmaSentence']),
    usage: usage,
    examples: examples,
    detailMarkdown: detail,
  );
}

Iterable<String> _jsonCandidates(String text) sync* {
  final cleaned = text.replaceAll(RegExp(_fence + r'[a-zA-Z]*'), '');
  var index = 0;
  while (index < cleaned.length) {
    if (cleaned[index] != '{') {
      index++;
      continue;
    }
    final start = index;
    var depth = 0;
    var inString = false;
    var escape = false;
    var closed = false;
    for (; index < cleaned.length; index++) {
      final char = cleaned[index];
      if (inString) {
        if (escape) {
          escape = false;
          continue;
        }
        if (char == '\\') {
          escape = true;
          continue;
        }
        if (char == '"') {
          inString = false;
        }
        continue;
      }
      if (char == '"') {
        inString = true;
        continue;
      }
      if (char == '{') {
        depth++;
      } else if (char == '}') {
        depth--;
        if (depth == 0) {
          index++;
          closed = true;
          break;
        }
      }
    }
    if (closed) {
      yield cleaned.substring(start, index);
    }
  }
}

String _escapeControlCharsInStrings(String input) {
  final buffer = StringBuffer();
  var inString = false;
  var escape = false;
  for (var i = 0; i < input.length; i++) {
    final char = input[i];
    if (inString) {
      if (escape) {
        buffer.write(char);
        escape = false;
        continue;
      }
      if (char == '\\') {
        buffer.write(char);
        escape = true;
        continue;
      }
      if (char == '"') {
        inString = false;
        buffer.write(char);
        continue;
      }
      if (char == '\n') {
        buffer.write('\\n');
        continue;
      }
      if (char == '\r') {
        buffer.write('\\r');
        continue;
      }
      if (char == '\t') {
        buffer.write('\\t');
        continue;
      }
      if (char.codeUnitAt(0) < 0x20) {
        continue;
      }
      buffer.write(char);
      continue;
    }
    if (char == '"') {
      inString = true;
    }
    buffer.write(char);
  }
  return buffer.toString();
}

List<WordSense> _parseSenses(Map<String, dynamic> map) {
  final raw = map['senses'] ??
      map['meanings'] ??
      map['definitions'] ??
      map['sense'];
  final senses = <WordSense>[];
  if (raw is List) {
    for (final item in raw) {
      if (item is Map) {
        final sense = WordSense.fromJson(item.cast<String, dynamic>());
        if (sense.meaning.isNotEmpty) senses.add(sense);
      } else if (item is String && item.trim().isNotEmpty) {
        senses.add(WordSense(pos: '', meaning: item.trim()));
      }
    }
  } else if (raw is Map) {
    final sense = WordSense.fromJson(raw.cast<String, dynamic>());
    if (sense.meaning.isNotEmpty) senses.add(sense);
  } else if (raw is String && raw.trim().isNotEmpty) {
    senses.add(WordSense(pos: '', meaning: raw.trim()));
  }
  return senses;
}

String _legacyMeaning(Map<String, dynamic> map) {
  return _joinStrings(map['meaning'] ?? map['definition'] ?? map['gloss']);
}

String _firstString(Object? value, {String fallback = ''}) {
  if (value is String) {
    final text = value.trim();
    return text.isEmpty ? fallback : text;
  }
  if (value is List) {
    for (final item in value) {
      if (item is String && item.trim().isNotEmpty) {
        return item.trim();
      }
    }
  }
  return fallback;
}

String? _nullableString(Object? value) {
  final text = _firstString(value);
  return text.isEmpty ? null : text;
}

String _joinStrings(Object? value) {
  if (value is String) return value.trim();
  if (value is List) {
    return value
        .whereType<String>()
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .join('；');
  }
  return '';
}

List<String> _stringList(Object? value) {
  if (value is List) {
    return value
        .whereType<String>()
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList();
  }
  if (value is String && value.trim().isNotEmpty) {
    return [value.trim()];
  }
  return const [];
}

List<WordFormInfo> _parseForms(Map<String, dynamic> map) {
  final raw = map['forms'];
  final forms = <WordFormInfo>[];
  if (raw is List) {
    for (final item in raw) {
      if (item is Map) {
        final form = WordFormInfo.fromJson(item.cast<String, dynamic>());
        if (form.value.isNotEmpty) forms.add(form);
      } else if (item is String && item.trim().isNotEmpty) {
        forms.add(WordFormInfo(label: '', value: item.trim()));
      }
    }
  }
  return forms;
}

WordAnalysis _fallback(
  String raw,
  String surface,
  String sentence,
  String? lemmaHint,
) {
  final lemma = (lemmaHint != null && lemmaHint.trim().isNotEmpty)
      ? lemmaHint.trim()
      : surface;
  final changed = lemma != surface;
  return WordAnalysis(
    surface: surface,
    lemma: lemma,
    kind: changed ? WordFormKind.inflected : WordFormKind.lemma,
    inflectionChanged: changed,
    inflectionSummary: changed ? '$surface → $lemma' : '',
    lemmaSentence: _replaceWord(sentence, surface, lemma),
    parseFailed: true,
  );
}

String _replaceWord(String sentence, String surface, String lemma) {
  if (surface == lemma) return sentence;
  final index = sentence.indexOf(surface);
  if (index < 0) return sentence;
  return sentence.replaceRange(index, index + surface.length, lemma);
}
