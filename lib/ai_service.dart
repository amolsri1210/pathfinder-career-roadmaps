import 'dart:async';

import 'package:firebase_ai/firebase_ai.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_core/firebase_core.dart';

import 'ai_config.dart';

/// The shared Firebase AI request path used by every Pathfinder agent.
///
/// A single response avoids leaving the chat UI stuck when a streaming
/// connection never emits its first chunk. App Check is checked before each
/// request, and every network operation has a firm deadline.
abstract final class PathfinderAiService {
  static const _appCheckTimeout = Duration(seconds: 15);
  static const _generationTimeout = Duration(seconds: 40);
  static const _fallbackModels = <String>[
    'gemini-3.5-flash-lite',
    'gemini-4-hydrogen',
  ];
  static String _activeModel = pathfinderAiModel;

  static Future<void> _ensureReady() async {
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
      throw StateError(
        'Firebase App Check did not return a token. Verify the production '
        'reCAPTCHA Enterprise site key and Firebase App Check registration.',
      );
    }
  }

  static GenerativeModel _model({
    required String modelName,
    required String systemInstruction,
    required GenerationConfig generationConfig,
  }) => FirebaseAI.googleAI().generativeModel(
    model: modelName,
    generationConfig: generationConfig,
    systemInstruction: Content.system(systemInstruction),
  );

  static Future<String> generateText({
    required String prompt,
    required String systemInstruction,
    required GenerationConfig generationConfig,
  }) async {
    await _ensureReady();
    return _withModelFallback((modelName) async {
      final response = await _model(
        modelName: modelName,
        systemInstruction: systemInstruction,
        generationConfig: generationConfig,
      ).generateContent([Content.text(prompt)]).timeout(_generationTimeout);
      return _requireText(response.text);
    });
  }

  static Future<String> generateChatText({
    required String systemInstruction,
    required GenerationConfig generationConfig,
    required List<Content> history,
    required Content message,
  }) async {
    await _ensureReady();
    return _withModelFallback((modelName) async {
      final chat = _model(
        modelName: modelName,
        systemInstruction: systemInstruction,
        generationConfig: generationConfig,
      ).startChat(history: history);
      final response = await chat
          .sendMessage(message)
          .timeout(_generationTimeout);
      return _requireText(response.text);
    });
  }

  static String _requireText(String? responseText) {
    final text = responseText?.trim();
    if (text == null || text.isEmpty) {
      throw StateError('Firebase AI Logic returned an empty response.');
    }
    return text;
  }

  static Future<String> _withModelFallback(
    Future<String> Function(String modelName) request,
  ) async {
    final modelNames = <String>[
      _activeModel,
      ..._fallbackModels.where((model) => model != _activeModel),
    ];
    Object? lastError;
    for (var index = 0; index < modelNames.length; index++) {
      final modelName = modelNames[index];
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final response = await request(modelName);
          _activeModel = modelName;
          return response;
        } catch (error) {
          lastError = error;
          final hasFallback = index + 1 < modelNames.length;
          if (!_shouldTryFallback(error)) rethrow;
          if (attempt == 0 && _isRateLimited(error)) {
            await Future<void>.delayed(const Duration(seconds: 2));
            continue;
          }
          if (!hasFallback) rethrow;
          break;
        }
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

  static bool _isRateLimited(Object error) {
    final detail = error.toString().toLowerCase();
    return RegExp(r'\b(429|resource exhausted)\b').hasMatch(detail);
  }

  static String explainFailure(Object error) {
    final detail = error.toString();
    final normalized = detail.toLowerCase();
    if (error is TimeoutException) {
      return 'Firebase AI timed out on all available models. Please try again shortly.';
    }
    if (normalized.contains('app check') ||
        normalized.contains('appcheck') ||
        normalized.contains('did not return a token')) {
      return 'Firebase App Check could not verify this app. Check the web '
          'reCAPTCHA Enterprise site key and App Check registration.';
    }
    if (normalized.contains('quota') || normalized.contains('429')) {
      return 'Firebase AI is rate-limited on all available models. Please try again later; if this continues, review the Firebase project’s Gemini API quota.';
    }
    if (normalized.contains('high demand') ||
        normalized.contains('overloaded') ||
        RegExp(r'\b(500|502|503|504)\b').hasMatch(normalized)) {
      return 'Firebase AI is temporarily overloaded on all available models. Please try again shortly.';
    }
    if (normalized.contains('not found') ||
        normalized.contains('model') && normalized.contains('404')) {
      return 'The configured Firebase AI model is unavailable. Check the '
          'PATHFINDER_AI_MODEL build setting.';
    }
    if (normalized.contains('firebase ai logic') ||
        normalized.contains('service api not enabled')) {
      return 'Firebase AI Logic is not enabled for this Firebase project.';
    }
    return 'Firebase AI request failed: $detail';
  }
}
