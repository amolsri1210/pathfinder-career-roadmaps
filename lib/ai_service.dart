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
  static const _generationTimeout = Duration(seconds: 60);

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
    required String systemInstruction,
    required GenerationConfig generationConfig,
  }) => FirebaseAI.googleAI().generativeModel(
    model: pathfinderAiModel,
    generationConfig: generationConfig,
    systemInstruction: Content.system(systemInstruction),
  );

  static Future<String> generateText({
    required String prompt,
    required String systemInstruction,
    required GenerationConfig generationConfig,
  }) async {
    await _ensureReady();
    final response = await _model(
      systemInstruction: systemInstruction,
      generationConfig: generationConfig,
    ).generateContent([Content.text(prompt)]).timeout(_generationTimeout);
    final text = response.text?.trim();
    if (text == null || text.isEmpty) {
      throw StateError('Firebase AI Logic returned an empty response.');
    }
    return text;
  }

  static Future<String> sendChatMessage(
    ChatSession chat,
    Content message,
  ) async {
    await _ensureReady();
    final response = await chat
        .sendMessage(message)
        .timeout(_generationTimeout);
    final text = response.text?.trim();
    if (text == null || text.isEmpty) {
      throw StateError('Firebase AI Logic returned an empty response.');
    }
    return text;
  }

  static String explainFailure(Object error) {
    final detail = error.toString();
    final normalized = detail.toLowerCase();
    if (error is TimeoutException) {
      return 'Firebase AI timed out. Please try again.';
    }
    if (normalized.contains('app check') ||
        normalized.contains('appcheck') ||
        normalized.contains('did not return a token')) {
      return 'Firebase App Check could not verify this app. Check the web '
          'reCAPTCHA Enterprise site key and App Check registration.';
    }
    if (normalized.contains('quota') || normalized.contains('429')) {
      return 'Firebase AI quota is temporarily exhausted. Please try again later.';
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
