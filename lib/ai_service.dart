import 'dart:async';
import 'dart:convert';

import 'package:firebase_ai/firebase_ai.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:http/http.dart' as http;

import 'ai_config.dart';

const _pathfinderAiEndpoint = String.fromEnvironment('PATHFINDER_AI_ENDPOINT');

/// Shared client for the Pathfinder AI agents.
///
/// Requests use the server-side proxy in `worker/` when configured. The Gemini
/// API key stays server-side; Firebase AI Logic remains a transition fallback.
abstract final class PathfinderAiService {
  static const _requestTimeout = Duration(seconds: 45);
  static const _appCheckTimeout = Duration(seconds: 15);
  static const _fallbackModels = <String>[
    'gemini-3.5-flash-lite',
    'gemini-4-hydrogen',
  ];
  static final _client = http.Client();
  static String _activeModel = pathfinderAiModel;

  static Future<String> generateText({
    required String prompt,
    required String systemInstruction,
    required double temperature,
    required int maxOutputTokens,
  }) async => _pathfinderAiEndpoint.isNotEmpty
      ? _generate(
          systemInstruction: systemInstruction,
          temperature: temperature,
          maxOutputTokens: maxOutputTokens,
          contents: [
            {'role': 'user', 'text': prompt},
          ],
        )
      : _generateFirebase(
          prompt: prompt,
          systemInstruction: systemInstruction,
          generationConfig: GenerationConfig(
            temperature: temperature,
            maxOutputTokens: maxOutputTokens,
          ),
        );

  static Future<String> generateChatText({
    required String systemInstruction,
    required double temperature,
    required int maxOutputTokens,
    required List<({String role, String text})> history,
    required String message,
  }) async => _pathfinderAiEndpoint.isNotEmpty
      ? _generate(
          systemInstruction: systemInstruction,
          temperature: temperature,
          maxOutputTokens: maxOutputTokens,
          contents: [
            ...history.map((item) => {'role': item.role, 'text': item.text}),
            {'role': 'user', 'text': message},
          ],
        )
      : _generateFirebaseChat(
          systemInstruction: systemInstruction,
          generationConfig: GenerationConfig(
            temperature: temperature,
            maxOutputTokens: maxOutputTokens,
          ),
          history: history
              .map(
                (item) => item.role == 'model'
                    ? Content.model([TextPart(item.text)])
                    : Content.text(item.text),
              )
              .toList(),
          message: Content.text(message),
        );

  static GenerativeModel _firebaseModel({
    required String modelName,
    required String systemInstruction,
    required GenerationConfig generationConfig,
  }) => FirebaseAI.googleAI().generativeModel(
    model: modelName,
    generationConfig: generationConfig,
    systemInstruction: Content.system(systemInstruction),
  );

  static Future<void> _ensureFirebaseReady() async {
    if (Firebase.apps.isEmpty) {
      throw StateError('Firebase is not configured for this build.');
    }
    var token = await FirebaseAppCheck.instance.getToken().timeout(
      _appCheckTimeout,
    );
    token ??= await FirebaseAppCheck.instance
        .getToken(true)
        .timeout(_appCheckTimeout);
    if (token == null || token.isEmpty) {
      throw StateError('Firebase App Check did not return a token.');
    }
  }

  static Future<String> _generateFirebase({
    required String prompt,
    required String systemInstruction,
    required GenerationConfig generationConfig,
  }) async {
    await _ensureFirebaseReady();
    return _withFirebaseFallback((model) async {
      final response = await _firebaseModel(
        modelName: model,
        systemInstruction: systemInstruction,
        generationConfig: generationConfig,
      ).generateContent([Content.text(prompt)]).timeout(_requestTimeout);
      return _requireText(response.text);
    });
  }

  static Future<String> _generateFirebaseChat({
    required String systemInstruction,
    required GenerationConfig generationConfig,
    required List<Content> history,
    required Content message,
  }) async {
    await _ensureFirebaseReady();
    return _withFirebaseFallback((model) async {
      final response =
          await _firebaseModel(
                modelName: model,
                systemInstruction: systemInstruction,
                generationConfig: generationConfig,
              )
              .startChat(history: history)
              .sendMessage(message)
              .timeout(_requestTimeout);
      return _requireText(response.text);
    });
  }

  static Future<String> _withFirebaseFallback(
    Future<String> Function(String model) request,
  ) async {
    final models = <String>[
      _activeModel,
      ..._fallbackModels.where((model) => model != _activeModel),
    ];
    Object? lastError;
    for (var index = 0; index < models.length; index++) {
      try {
        final answer = await request(models[index]);
        _activeModel = models[index];
        return answer;
      } catch (error) {
        lastError = error;
        if (!_shouldTryFallback(error) || index == models.length - 1) rethrow;
      }
    }
    throw lastError ?? StateError('Firebase AI could not generate a response.');
  }

  static bool _shouldTryFallback(Object error) {
    if (error is TimeoutException) return true;
    final detail = error.toString().toLowerCase();
    return RegExp(r'\b(404|429|500|502|503|504)\b').hasMatch(detail) ||
        detail.contains('high demand') ||
        detail.contains('overloaded') ||
        detail.contains('temporarily unavailable') ||
        detail.contains('not found');
  }

  static String _requireText(String? value) {
    final text = value?.trim();
    if (text == null || text.isEmpty)
      throw StateError('AI returned an empty response.');
    return text;
  }

  static Future<String> _generate({
    required String systemInstruction,
    required double temperature,
    required int maxOutputTokens,
    required List<Map<String, String>> contents,
  }) async {
    final endpoint = Uri.tryParse(_pathfinderAiEndpoint);
    if (endpoint == null || !endpoint.hasScheme || !endpoint.hasAuthority) {
      throw StateError(
        'AI Studio is not connected yet. Add the Cloudflare and AI Studio '
        'GitHub Actions secrets, then redeploy the prototype.',
      );
    }

    final response = await _client
        .post(
          endpoint,
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'systemInstruction': systemInstruction,
            'generationConfig': {
              'temperature': temperature,
              'maxOutputTokens': maxOutputTokens.clamp(1, 800),
            },
            'contents': contents,
          }),
        )
        .timeout(_requestTimeout);

    Map<String, dynamic> body;
    try {
      body = jsonDecode(response.body) as Map<String, dynamic>;
    } on FormatException {
      throw StateError('The AI service returned an invalid response.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = body['error']?.toString();
      throw StateError(
        message?.isNotEmpty == true
            ? message!
            : 'AI Studio request failed (${response.statusCode}).',
      );
    }

    final text = body['text']?.toString().trim();
    if (text == null || text.isEmpty) {
      throw StateError('AI Studio returned an empty response.');
    }
    return text;
  }

  static String explainFailure(Object error) {
    if (error is TimeoutException) {
      return 'AI Studio took too long to respond. Please try again shortly.';
    }
    final detail = error.toString();
    final normalized = detail.toLowerCase();
    if (normalized.contains('429') || normalized.contains('rate limit')) {
      return 'The free AI Studio request limit has been reached. Please try again later.';
    }
    if (normalized.contains('not connected yet')) {
      return 'AI Studio is not connected yet. The prototype owner needs to finish the free proxy setup.';
    }
    if (normalized.contains('failed host lookup') ||
        normalized.contains('clientexception')) {
      return 'Could not reach the AI service. Please check your connection and try again.';
    }
    if (normalized.contains('app check') || normalized.contains('appcheck')) {
      return 'Firebase App Check could not verify this app. Please refresh and try again.';
    }
    if (normalized.contains('quota') || normalized.contains('resource exhausted')) {
      return 'The current Gemini free quota is temporarily exhausted. Please try again later.';
    }
    return 'AI request failed: $detail';
  }
}
