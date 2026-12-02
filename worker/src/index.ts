interface Env {
  GEMINI_API_KEY: string;
  APP_ORIGIN: string;
}

const MODELS = ['gemini-3.5-flash-lite', 'gemini-4-hydrogen'];
const MAX_BODY_BYTES = 32_000;
const MAX_PROMPT_CHARS = 24_000;
const RATE_WINDOW_MS = 60_000;
const MAX_REQUESTS_PER_IP = 20;
const requestBuckets = new Map<string, { count: number; startsAt: number }>();

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const origin = request.headers.get('Origin') ?? '';
    const isLocalOrigin = /^http:\/\/(localhost|127\.0\.0\.1):\d+$/.test(origin);
    const corsOrigin = origin === env.APP_ORIGIN || isLocalOrigin ? origin : '';

    if (request.method === 'OPTIONS') {
      if (!corsOrigin) return json({ error: 'Origin is not allowed.' }, 403);
      return new Response(null, {
        status: 204,
        headers: corsHeaders(corsOrigin),
      });
    }
    if (request.method !== 'POST') {
      return json({ error: 'Use POST for AI requests.' }, 405, corsOrigin);
    }
    if (!corsOrigin) return json({ error: 'Origin is not allowed.' }, 403);
    if (!env.GEMINI_API_KEY) {
      return json({ error: 'The AI Studio API key is not configured.' }, 503, corsOrigin);
    }
    const clientIp = request.headers.get('CF-Connecting-IP') ?? 'unknown';
    if (!allowRequest(clientIp)) {
      return json({ error: 'Too many AI requests. Please wait a minute and try again.' }, 429, corsOrigin);
    }

    const contentLength = Number(request.headers.get('Content-Length') ?? 0);
    if (contentLength > MAX_BODY_BYTES) {
      return json({ error: 'The request is too large.' }, 413, corsOrigin);
    }

    const rawBody = await request.text();
    if (new TextEncoder().encode(rawBody).byteLength > MAX_BODY_BYTES) {
      return json({ error: 'The request is too large.' }, 413, corsOrigin);
    }
    let input: {
      systemInstruction?: unknown;
      generationConfig?: { temperature?: unknown; maxOutputTokens?: unknown };
      contents?: Array<{ role?: unknown; text?: unknown }>;
    };
    try {
      const parsed: unknown = JSON.parse(rawBody);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return json({ error: 'The request body must be a JSON object.' }, 400, corsOrigin);
      }
      input = parsed as typeof input;
    } catch {
      return json({ error: 'The request body must be valid JSON.' }, 400, corsOrigin);
    }

    const systemInstruction = boundedText(input.systemInstruction, 10_000);
    const contents = normalizeContents(input.contents);
    if (!systemInstruction || !contents.length) {
      return json({ error: 'A system instruction and message are required.' }, 400, corsOrigin);
    }
    const totalChars = systemInstruction.length + contents.reduce((sum, item) => sum + item.parts[0].text.length, 0);
    if (totalChars > MAX_PROMPT_CHARS) {
      return json({ error: 'The prompt is too large. Start a new conversation and try again.' }, 413, corsOrigin);
    }

    const generationConfig = input.generationConfig ?? {};
    const temperature = clampNumber(generationConfig.temperature, 0.4, 0, 1);
    const maxOutputTokens = clampNumber(generationConfig.maxOutputTokens, 500, 1, 800);

    let lastStatus = 502;
    for (const model of MODELS) {
      let upstream: Response;
      try {
        upstream = await fetch(
          `https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`,
          {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'x-goog-api-key': env.GEMINI_API_KEY,
            },
            body: JSON.stringify({
              systemInstruction: { parts: [{ text: systemInstruction }] },
              generationConfig: { temperature, maxOutputTokens },
              contents,
            }),
            signal: AbortSignal.timeout(40_000),
          },
        );
      } catch {
        return json({ error: 'Could not connect to Google AI Studio.' }, 502, corsOrigin);
      }

      if (upstream.ok) {
        const result = await upstream.json() as {
          candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
        };
        const text = result.candidates?.[0]?.content?.parts
          ?.map((part) => part.text ?? '')
          .join('')
          .trim();
        if (text) return json({ text }, 200, corsOrigin);
        return json({ error: 'Google AI Studio returned an empty response.' }, 502, corsOrigin);
      }

      lastStatus = upstream.status;
      if (![429, 500, 502, 503, 504].includes(upstream.status)) break;
    }

    if (lastStatus === 429) {
      return json({ error: 'The free AI Studio request limit has been reached. Please try again later.' }, 429, corsOrigin);
    }
    if ([500, 502, 503, 504].includes(lastStatus)) {
      return json({ error: 'Google AI Studio is temporarily unavailable. Please try again shortly.' }, 503, corsOrigin);
    }
    if (lastStatus === 400 || lastStatus === 403) {
      return json({ error: 'The AI Studio API key or model configuration needs attention.' }, 502, corsOrigin);
    }
    return json({ error: `Google AI Studio request failed (${lastStatus}).` }, 502, corsOrigin);
  },
};

function normalizeContents(input: unknown): Array<{ role: 'user' | 'model'; parts: [{ text: string }] }> {
  if (!Array.isArray(input)) return [];
  return input.slice(-20).flatMap((entry) => {
    if (!entry || typeof entry !== 'object') return [];
    const item = entry as { role?: unknown; text?: unknown };
    const text = boundedText(item.text, 8_000);
    if (!text) return [];
    const role = item.role === 'model' || item.role === 'assistant' ? 'model' : 'user';
    return [{ role, parts: [{ text }] }];
  });
}

function boundedText(value: unknown, maxChars: number): string {
  return typeof value === 'string' ? value.trim().slice(0, maxChars) : '';
}

function allowRequest(ip: string): boolean {
  const now = Date.now();
  const current = requestBuckets.get(ip);
  if (!current || now - current.startsAt >= RATE_WINDOW_MS) {
    requestBuckets.set(ip, { count: 1, startsAt: now });
    return true;
  }
  if (current.count >= MAX_REQUESTS_PER_IP) return false;
  current.count += 1;
  return true;
}

function clampNumber(value: unknown, fallback: number, min: number, max: number): number {
  const number = typeof value === 'number' ? value : fallback;
  return Math.min(max, Math.max(min, number));
}

function corsHeaders(origin: string): Headers {
  return new Headers({
    'Access-Control-Allow-Origin': origin,
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type',
    'Access-Control-Max-Age': '86400',
    'Vary': 'Origin',
  });
}

function json(value: unknown, status = 200, origin = ''): Response {
  const headers = corsHeaders(origin);
  headers.set('Content-Type', 'application/json; charset=utf-8');
  headers.set('Cache-Control', 'no-store');
  return new Response(JSON.stringify(value), { status, headers });
}
