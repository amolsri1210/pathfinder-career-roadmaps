/// Shared Firebase AI Logic model used by all Pathfinder AI agents.
///
/// Override at build time with `--dart-define=PATHFINDER_AI_MODEL=...` when
/// changing models so every agent moves together.
const pathfinderAiModel = String.fromEnvironment(
  'PATHFINDER_AI_MODEL',
  defaultValue: 'gemini-3.7-flash',
);
