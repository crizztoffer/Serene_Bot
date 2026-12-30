# Railway to Google Cloud: integration audit

Audited 2026-12-30 against `main` commit `437280cd841afcf9885d967609274a6055b44103`.
The user confirms Discord works. The separate AI repository was audited at `main` commit `c928b6985b63e440a4069f89acab4dcc5786cd44`. The live Google Cloud configuration has not been read: the console returns HTTP 403 in the available browser. The old PostgreSQL data, actual schema/version and current deployed settings still need verification.

## Components and connections

| Component | Evidence | Google Cloud requirement |
| --- | --- | --- |
| Discord bot and website HTTP/WebSockets | `bot.py`, `cogs/chat_main.py`, game mechanics cogs | One active bot process, continuous CPU, public HTTPS/WSS routing to port `$PORT` (8080 by default). |
| Existing MySQL database | `aiomysql.connect`, `DB_HOST`, `DB_USER`, `DB_PASSWORD`; database name `serene_users` | Keep this database and its records. Verify Cloud Run connectivity and the host's remote-connection policy. PostgreSQL does not replace it. |
| AI HTTP server, Railway service `serene_ai` | `cogs/talking/talk.py`; `serene_ai/app.py` | Separate Cloud Run service. It uses local MiniLM embeddings, `gpt-4.1-nano` classification and `gpt-4.1-mini` generation. Start tests with 1 vCPU/2 GiB, request-based CPU, min 0/max 1, concurrency 1; measure memory/cold starts. |
| PostgreSQL with pgvector | Railway screenshot shows a persistent volume; AI has `DATABASE_URL` | Persistent PostgreSQL supporting the `vector` extension, with its existing data migrated. It must not use a Cloud Run container's ephemeral filesystem as its database volume. |
| `serenekeks.com` PHP backend and assets | PHP, image, font and sound URL references throughout the cogs | Preserve the existing website. These dependencies are outside the bot container. |
| `sbot.serenekeks.com` | `bot.py` documents `/admin_ws`; user confirms Railway domain | Configure HTTPS custom-domain routing/proxy to the correct new bot endpoint and preserve every HTTP/WebSocket path. Change DNS after endpoint testing. |

## Exact AI interface currently used by the bot

`/serene talk` sends `POST ${SERENE_AI_URL}/debug-generate` with JSON `{"input":"<display name>: <text>"}`. It expects HTTP 200 and a JSON `response` field, with a 45-second total timeout. This caller sends no API key, bearer token or Google identity token. The AI source confirms `/embed`, `/generate` and `/debug-generate` have no application authentication. `/add-fragment`, `/add-fragments` and `/update-prompt` require an `x-api-key` header matching `API_KEY`. A Google IAM-private API would need a corresponding bot authentication change.

The AI classifies the input, reads up to eight random rows of the chosen `style_type` from `style_fragments`, reads the latest active row in `prompt_config`, and generates a reply. It currently does not use vector similarity search for `/talk`. Both the examples and active prompt must be preserved. `all-MiniLM-L6-v2` produces 384-dimensional vectors for embedding/insertion; the source contains no table-creation migrations.

The uploaded `SERENE_AI_URL` points to Railway. Change it to the verified new AI endpoint after deployment. The uploaded AI `DATABASE_URL` contains Railway `${{...}}` references. Google Cloud will not interpolate them: use the actual new connection configuration, with TLS or a Cloud SQL connector as appropriate for the AI's database driver.

`POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD` and `PGDATA` configure the old database container; they are not settings to add to the bot. `OPENAI_API_KEY` belongs to the AI service. Its public MiniLM model can be bundled in the image without an `HF_TOKEN` at runtime. `CONVERTER_SECRET` is present in the uploaded bot settings but is not referenced anywhere in this bot repository.

`hail` and `roast` call the existing PHP service, while story/Jeopardy use Gemini independently. They are not all routed through pgvector. The hardcoded Gemini model's availability needs a separate provider check before testing those features.

## Bot startup finding and prepared fix

`cogs/chat_main.py:66` registers `/chat_ws` during cog loading, then `bot.py` registers the same GET path in `start_web_server`. Reproducing both registrations with aiohttp raises `RuntimeError: Added route will never be executed, method HEAD is already registered`. Because this happens before `runner.setup()`, Discord can remain connected while the HTTP server fails to bind.

The prepared change retains the ChatMain route and registers the bot.py fallback only when the cog has not registered it. Verify `/healthz` AND a WebSocket connection after deploying the change. The health endpoint alone reports process responsiveness; it does not test MySQL, PostgreSQL or the AI.

Other pre-existing behavior to account for: `on_ready` repeats initialization on reconnect, and the web server is started only after command synchronization and member/database work. A robust follow-up should make initialization idempotent and keep startup within Cloud Run's probe window. Do not assume login proves website readiness.

## Cloud Run configuration to verify

For a Cloud Run **service**, use instance-based CPU allocation, keep one instance warm, and constrain scaling to one active bot process. Use one Python worker and one active traffic revision. Rolling deployments can still overlap; strict singleton operation requires coordination or a controlled stop/start. The game timers, rewards and in-memory WebSocket registries are unsuitable for multiple uncoordinated copies.

For website WebSockets on a Cloud Run service, keep end-to-end HTTP/2 disabled, set the request timeout to 3600 seconds, and make clients reconnect. Google imposes a maximum 60-minute HTTP/WebSocket request duration on services. This affects inbound website sockets, not the outbound Discord gateway connection in the same way. Game code has a short disconnect grace period, so exercise reconnect behavior with two clients.

The AI source's original Dockerfile hardcodes port 8000. Configure an unchanged image for that port, or use the prepared AI patch, which honors `$PORT` (8080 by default), packages the same model during the image build, installs CPU-only PyTorch, and adds `/healthz`. The model otherwise downloads during a cold start, competing with the bot's 45-second timeout. The proposed 2 GiB memory setting and cold-start performance require live measurement.

The earlier low-cost estimate applies to a standalone Cloud Run **instance** with shared CPU, not an always-on Cloud Run **service** created by the GitHub deployment flow. They are different resource types with different pricing. Check which resource is currently running before changing settings or deploying another copy. Cloud SQL adds a separate bill; choose its size after checking the AI source and old database size.

## Read-only live configuration check

Run `python3 deploy/check_cloudrun.py` in authenticated Cloud Shell. It lists services and standalone instances in `us-west1`, relevant scaling/CPU settings, environment-variable names/presence, and Cloud SQL instance metadata. It hides credential values and does not enable APIs, create resources, deploy code, connect to databases or modify settings. A denied API is reported as a read error, not evidence that the resource is absent.

## Remaining migration sequence

1. The AI source audit is complete. Verify the old PostgreSQL database is accessible or obtain its backup; its two application tables and data are required. The prepared AI patch includes Cloud Run instructions and read-only SQL for source/destination comparison.
2. Read the current Cloud Run configuration with the helper. Confirm a single active bot deployment, HTTP/WebSocket readiness and existing MySQL access.
3. Obtain a consistent export of the Railway PostgreSQL data and inventory PostgreSQL/pgvector versions, extension list, database size and table counts. Do not create an empty replacement and assume existing memory will reappear.
4. Select and price persistent PostgreSQL. Cloud SQL supports pgvector; match the supported versions and restore data/schema/indexes. Verify counts, active prompt and embedding dimensions before cutover. For Cloud SQL over IPv4, attach the instance to the AI service, grant its runtime identity Cloud SQL Client, and supply asyncpg with a Secret Manager connection URI using the mounted `/cloudsql/PROJECT:REGION:INSTANCE` socket. The application itself does not create tables.
5. Deploy the actual AI service with its required credentials and new database configuration. Test health, database reads and `/debug-generate` with the same contract/authentication used by the bot; include the bot's 45-second timeout.
6. Point the bot's `SERENE_AI_URL` to that tested endpoint. Preserve the MySQL settings and existing website authentication (`BOT_ENTRY`).
7. Verify the new bot URL directly, then route `sbot.serenekeks.com` to it. Test website admin actions, chat, game-list updates, two-player games, reconnects, a database-backed Discord command and AI retrieval. Keep Railway's data until the replacement is verified.

## Primary documentation

- Cloud Run services and standalone instances: https://docs.cloud.google.com/run/docs/resource-model
- CPU allocation: https://docs.cloud.google.com/run/docs/configuring/billing-settings
- WebSocket timeout/reconnect requirements: https://docs.cloud.google.com/run/docs/triggering/websockets
- Custom domains: https://docs.cloud.google.com/run/docs/mapping-custom-domains
- AI source: https://github.com/crizztoffer/serene_ai/blob/main/app.py
- MiniLM embeddings: https://huggingface.co/sentence-transformers/all-MiniLM-L6-v2
- Cloud SQL PostgreSQL extensions, including pgvector: https://docs.cloud.google.com/sql/docs/postgres/extensions
- Pricing: https://cloud.google.com/run/pricing and https://cloud.google.com/sql/pricing
