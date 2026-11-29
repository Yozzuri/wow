import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class IflytekCredentials {
  const IflytekCredentials({
    this.appId = '',
    this.apiKey = '',
    this.apiSecret = '',
  });

  final String appId;
  final String apiKey;
  final String apiSecret;

  bool get isConfigured =>
      appId.trim().isNotEmpty &&
      apiKey.trim().isNotEmpty &&
      apiSecret.trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
    'appId': appId,
    'apiKey': apiKey,
    'apiSecret': apiSecret,
  };

  factory IflytekCredentials.fromJson(Map<String, dynamic> json) =>
      IflytekCredentials(
        appId: json['appId'] as String? ?? '',
        apiKey: json['apiKey'] as String? ?? '',
        apiSecret: json['apiSecret'] as String? ?? '',
      );
}

class TranscriptionCredentialsStore {
  const TranscriptionCredentialsStore();

  static const _key = 'iflytek_credentials_v1';
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  Future<IflytekCredentials> load() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) {
      return const IflytekCredentials();
    }
    try {
      return IflytekCredentials.fromJson(
        (jsonDecode(raw) as Map).cast<String, dynamic>(),
      );
    } catch (_) {
      return const IflytekCredentials();
    }
  }

  Future<void> save(IflytekCredentials credentials) => _storage.write(
    key: _key,
    value: jsonEncode(credentials.toJson()),
  );
}

final transcriptionCredentialsStoreProvider =
    Provider<TranscriptionCredentialsStore>(
      (ref) => const TranscriptionCredentialsStore(),
    );
