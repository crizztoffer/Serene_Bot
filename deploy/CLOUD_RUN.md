# Run Serene_Bot on Cloud Run with IPv4

This deployment uses one **Cloud Run instance (Preview)** in Oregon, with
1 shared vCPU, 512 MiB memory, automatic restarts, and a public HTTPS endpoint.
It supports the existing Discord connection and the website's WebSockets in
the same process. It does not use a Compute Engine VM.

A Cloud Run **instance** is a separate resource type from a Cloud Run
**service**. Use the beta run instances commands below. Copying the audio
project's request-based service settings would let this bot stop when idle.

## Cost and runtime limits

At the listed Tier 1 instance rates checked on December 15, 2026, running
1 vCPU and 512 MiB for 30 days costs approximately $3.20 for CPU and memory:
2,592,000 seconds x ($0.00000027 + 0.5 x $0.00000193).
This is an estimate, not a spending cap. Internet traffic, builds, container
image storage, API calls, and separately hosted databases can add charges.
There is no separately reserved VM IPv4 address in this configuration.

The CPU is shared: its continuous baseline is 6.25% of one vCPU, with bursts.
Monitor actual memory and CPU use before relying on 512 MiB for a busy server.
Instances restart after approximately seven days, and also during updates.
Games, WebSocket connections, and online-session timers held in memory can
reset during those restarts. MySQL data remains on the existing database host.

## Quick start for serene-bot-517807

Open an authenticated Google Cloud Shell and run:

~~~bash
git clone --branch codex/cloudrun-ipv4 https://github.com/crizztoffer/Serene_Bot.git Serene_Bot_cloudrun
cd Serene_Bot_cloudrun
bash deploy/cloudrun.sh serene-bot-517807
~~~

The script checks CLI support, enables the required APIs, builds the image,
then asks for the Railway settings in the terminal. Tokens and passwords use
hidden prompts. It uses a private temporary settings file outside the build
context, removes that file on exit, and creates the same instance described
below. If an instance already exists, it stops rather than overwriting it.
Stop the old Railway bot first if it is still running.

The script requires interactive terminal input; do not pipe it to bash or
source it. Its HTTP check confirms the web endpoint only. Verify Discord and
database-backed commands afterwards. The steps below document each operation
if you prefer to run them individually.

## 1. Open Cloud Shell and select the project

Use an existing Google Cloud project with billing enabled. Set the project ID
below; this is not the project display name.

~~~bash
SERENE_PROJECT="YOUR_PROJECT_ID"
SERENE_REGION="us-west1"
SERENE_INSTANCE="serene-bot"
SERENE_REPOSITORY="serene-bot"
SERENE_RUNTIME_ACCOUNT="serene-bot-runtime"
gcloud config set project "$SERENE_PROJECT"
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com iam.googleapis.com --project "$SERENE_PROJECT"
~~~

Use a current Google Cloud CLI with beta run instances available. If it is
missing, update the CLI using Google's instructions before proceeding.
The commands require permission to build images, create Artifact Registry
repositories and service accounts, and deploy Cloud Run instances.

Clone this branch until it is merged:

~~~bash
git clone --branch codex/cloudrun-ipv4 https://github.com/crizztoffer/Serene_Bot.git
cd Serene_Bot
~~~

## 2. Transfer the Railway variables

~~~bash
cp deploy/cloudrun.env.example.yaml cloudrun.env.yaml
chmod 600 cloudrun.env.yaml
nano cloudrun.env.yaml
~~~

Replace the placeholders with the Serene_Bot Railway service's values.
Copy any additional variables your deployment uses. Leave PORT out: Cloud Run
sets it from the container port. Preserve YAML quoting when values contain
special characters. The local settings file is excluded from Git, the Docker
build context, and the Cloud Build upload.

DB_HOST must point to a MySQL server reachable from Cloud Run, with the
existing serene_users database and tables. A Railway internal hostname
cannot be used from Google Cloud. If the database host requires a fixed
source IP allowlist, default Cloud Run outbound IPv4 will not satisfy it:
pause and resolve that requirement before deploying. A fixed egress IP
requires additional networking and costs that are not included above.

SERENE_AI_URL must point to a working AI backend for /serene talk.
The repository's default points to Railway; migrating this bot does not
restore an offline AI service or move its pgvector database.

## 3. Create the image repository and runtime identity

Run these once. If either resource already exists, reuse it instead of
repeating its create command.

~~~bash
gcloud artifacts repositories create "$SERENE_REPOSITORY" --repository-format=docker --location="$SERENE_REGION" --project="$SERENE_PROJECT"
gcloud iam service-accounts create "$SERENE_RUNTIME_ACCOUNT" --display-name="Serene Bot runtime" --project="$SERENE_PROJECT"
~~~

The runtime identity needs no project-wide roles for the bot's current
external MySQL connection and API-key-based integrations. Cloud Build's
build identity separately needs permission to push to this image repository.
If the build reports an IAM error, grant the missing access to the specific
build identity named in the error, then retry.

## 4. Build and pin the container image

~~~bash
SERENE_IMAGE_BASE="$SERENE_REGION-docker.pkg.dev/$SERENE_PROJECT/$SERENE_REPOSITORY/serene-bot"
SERENE_IMAGE="$SERENE_IMAGE_BASE:$(git rev-parse --short=12 HEAD)"
gcloud builds submit . --tag="$SERENE_IMAGE" --project="$SERENE_PROJECT"
SERENE_DIGEST="$(gcloud artifacts docker images describe "$SERENE_IMAGE" --project="$SERENE_PROJECT" --format='value(image_summary.digest)')"
~~~

Continue only when the build succeeds and SERENE_DIGEST contains a
sha256: digest. Deploying that digest keeps automatic restarts on the same
image, even if someone later replaces the image tag.

## 5. Create the continuously running instance

This starts a billable instance. The public endpoint is needed for the
existing website integration. It retains the bot's application-level
BOT_ENTRY authentication; Google IAM will not require website visitors
to sign in to Google.

Before creating it, stop any other deployment running the same Discord bot
token. There should be one active copy so rewards and actions are not
duplicated. If Railway is still active, stop that service before this step.

~~~bash
gcloud beta run instances create "$SERENE_INSTANCE" \
  --project="$SERENE_PROJECT" \
  --region="$SERENE_REGION" \
  --image="$SERENE_IMAGE_BASE@$SERENE_DIGEST" \
  --service-account="$SERENE_RUNTIME_ACCOUNT@$SERENE_PROJECT.iam.gserviceaccount.com" \
  --cpu=1 \
  --memory=512Mi \
  --port=8080 \
  --restart-policy=always \
  --ingress=all \
  --public \
  --env-vars-file=cloudrun.env.yaml
gcloud beta run instances describe "$SERENE_INSTANCE" --project="$SERENE_PROJECT" --region="$SERENE_REGION"
~~~

Use normal Cloud Run internet egress. No VPC connector, Cloud NAT gateway,
or static IP is required for ordinary IPv4 connections to Discord.
Default outbound addresses can change.

The existing bot starts its HTTP server after Discord initialization, command
sync, and its initial database work. Check startup logs if the container
does not open port 8080 in time; do not assume an unhealthy deployment is live.

## 6. Verify and connect the website

This deployment creates a standalone Cloud Run instance (Preview). Use Cloud
Shell's instance commands to inspect it; the Console Overview landing page is
not a list of these deployed instances.

For serene-bot-517807, view the resource and recent logs with:

~~~bash
gcloud beta run instances list --project=serene-bot-517807 --region=us-west1
gcloud beta run instances logs read serene-bot --project=serene-bot-517807 --region=us-west1 --limit=50
~~~

Use the HTTPS URL printed during creation or by the launch script. Its format
is https://INSTANCE_NAME-PROJECT_NUMBER.REGION.run.app. Open /healthz on that
URL; this bot returns JSON containing "ok": true when its web server is up.
Use /healthz for this check rather than expecting a dashboard at the root URL.

Check that Discord reports the bot online. A successful HTTP health check
does not verify the database or every cog. There is no need to recreate an
instance merely because the Console Overview page shows deployment buttons.

Test a command that reads MySQL, /serene talk if configured, a game, and a
website chat/WebSocket connection. Also confirm the bot keeps working after
a period without website visits.

Update the website's bot API URL and WebSocket URLs to the Cloud Run endpoint,
using https:// and wss:// respectively. If your site uses sbot.serenekeks.com,
first verify its existing DNS/proxy setup before changing it; do not point
it at a changing Cloud Run outbound IP. Test with the default run.app URL
before arranging custom-domain routing.

## Stop the instance

This stops the running bot and its compute use. Stored container images and
other resources can continue to incur storage charges.

~~~bash
gcloud beta run instances stop "$SERENE_INSTANCE" --project="$SERENE_PROJECT" --region="$SERENE_REGION"
~~~

To resume it, use the same command with start instead of stop.
For later releases, build a new image and update the instance using its new
digest. An update restarts the container, so schedule it between active games.

## References

- [Cloud Run instances](https://docs.cloud.google.com/run/docs/instances/create-and-manage-instances)
- [Instance CPU sharing](https://docs.cloud.google.com/run/docs/configuring/instances/cpu)
- [Instance restart policies](https://docs.cloud.google.com/run/docs/configuring/instances/restart-policy)
- [Cloud Run pricing](https://cloud.google.com/run/pricing)
- [Cloud Run instance CLI flags](https://docs.cloud.google.com/sdk/gcloud/reference/beta/run/instances/create)
