# Google AI Studio setup for the live prototype

Pathfinder's Skill Gap and Career Guide agents can use the Gemini Developer API from Google AI Studio through a small Cloudflare Worker. Firebase Hosting continues to serve the Flutter app. The Gemini API key stays in the Worker secret store and is not included in the browser build or GitHub source.

## One-time account setup

1. In [Google AI Studio](https://aistudio.google.com/app/apikey), create a Gemini API key for a project with Gemini API access. Keep the key private; do not paste it into source files, issues, or chat.
2. Create a free Cloudflare account and enable a `workers.dev` subdomain under **Workers & Pages**.
3. In Cloudflare, create an API token that can edit Workers for the account. Copy the account ID from the Cloudflare account overview.
4. In the GitHub repository, open **Settings → Secrets and variables → Actions → New repository secret**. Add these four secrets:

   | Secret | Value |
   | --- | --- |
   | `CLOUDFLARE_API_TOKEN` | The Cloudflare API token with Workers edit permission |
   | `CLOUDFLARE_ACCOUNT_ID` | The Cloudflare account ID |
   | `CLOUDFLARE_WORKERS_SUBDOMAIN` | The part before `.workers.dev` in your enabled workers.dev domain |
   | `GEMINI_API_KEY` | The key created in Google AI Studio |

5. Run **Actions → Deploy Firebase Hosting → Run workflow**. The workflow deploys `worker/` as `pathfinder-ai-proxy`, stores the Gemini key as a Cloudflare Worker secret, builds the Flutter app with the Worker URL, and deploys the live site to Firebase Hosting.

The workflow keeps the current Firebase AI Logic route when these four secrets are absent, so adding the code does not interrupt the existing live prototype. Once configured, the AI Studio Worker becomes the route for both agents. Later pushes redeploy both the Worker and Hosting site.

## Free-tier limits

The proxy uses Gemini 3.5 Flash-Lite first, then Gemini 4 Hydrogen if the first model is overloaded or rate-limited. Both currently have a free tier, but model-specific quotas and availability can change. Requests that hit those limits return a short retry message. Check the AI Studio dashboard for the current project limits. The proxy applies basic per-IP rate limiting and caps request size, history length, and output tokens, and only allows the production Pathfinder origin plus local development origins.

Google's free API tier may use submitted prompts and responses to improve its products. Avoid entering sensitive personal information in this prototype; see the current [Gemini API pricing and data-use terms](https://ai.google.dev/gemini-api/docs/pricing).
