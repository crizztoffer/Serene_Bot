#!/usr/bin/env bash
# Run from an authenticated Google Cloud Shell, not with "source".
set +x
set -euo pipefail
umask 077

if [[ "$#" -ne 1 ]]; then
    printf 'Usage: bash deploy/cloudrun.sh GOOGLE_CLOUD_PROJECT_ID\n' >&2
    exit 2
fi

SERENE_PROJECT="$1"
SERENE_REGION="us-west1"
SERENE_INSTANCE="serene-bot"
SERENE_REPOSITORY="serene-bot"
SERENE_ACCOUNT="serene-bot-runtime"
SERENE_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
SERENE_ENV_FILE=""

if [[ ! "$SERENE_PROJECT" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
    printf 'Invalid Google Cloud project ID.\n' >&2
    exit 2
fi

cleanup() {
    if [[ -n "$SERENE_ENV_FILE" ]]; then
        rm -f -- "$SERENE_ENV_FILE"
    fi
    unset BOT_TOKEN DB_HOST DB_USER DB_PASSWORD BOT_ENTRY
    unset TENOR_API_KEY GEMINI_API_KEY SERENE_AI_URL GAME_WEB_URL GAME_WEBHOOK_URL
}
trap cleanup EXIT

for SERENE_TOOL in gcloud git python3 curl; do
    if ! command -v "$SERENE_TOOL" >/dev/null 2>&1; then
        printf 'Missing %s. Run this from Google Cloud Shell.\n' "$SERENE_TOOL" >&2
        exit 1
    fi
done

# Check that this preview resource is available before changing the project.
if ! gcloud beta run instances create --help >/dev/null 2>&1; then
    printf 'This Google Cloud CLI does not support Cloud Run instances.\n' >&2
    printf 'Update the CLI first; do not substitute a standard Cloud Run service.\n' >&2
    exit 1
fi

SERENE_ACTIVE_ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)')"
if [[ -z "$SERENE_ACTIVE_ACCOUNT" ]]; then
    printf 'Sign in to Google Cloud Shell before running this script.\n' >&2
    exit 1
fi

SERENE_PROJECT_NUMBER="$(gcloud projects describe "$SERENE_PROJECT" --format='value(projectNumber)')"
if [[ ! "$SERENE_PROJECT_NUMBER" =~ ^[0-9]+$ ]]; then
    printf 'Could not resolve the Google Cloud project number. No resources were created.\n' >&2
    exit 1
fi

printf 'Target: %s / %s / %s\n' "$SERENE_PROJECT" "$SERENE_REGION" "$SERENE_INSTANCE"
printf 'Configuration: one Cloud Run instance (Preview), 1 shared vCPU, 512 MiB.\n'
printf 'Estimated CPU and memory: about $3.20 per 30 days, plus other usage.\n'

gcloud services enable run.googleapis.com cloudbuild.googleapis.com \
    artifactregistry.googleapis.com iam.googleapis.com --project="$SERENE_PROJECT"

if gcloud beta run instances describe "$SERENE_INSTANCE" \
    --region="$SERENE_REGION" --project="$SERENE_PROJECT" >/dev/null 2>&1; then
    printf 'An instance named %s already exists. Inspect it before updating it.\n' "$SERENE_INSTANCE" >&2
    exit 1
fi

if ! gcloud artifacts repositories describe "$SERENE_REPOSITORY" \
    --location="$SERENE_REGION" --project="$SERENE_PROJECT" >/dev/null 2>&1; then
    gcloud artifacts repositories create "$SERENE_REPOSITORY" \
        --repository-format=docker --location="$SERENE_REGION" --project="$SERENE_PROJECT"
fi

SERENE_ACCOUNT_EMAIL="$SERENE_ACCOUNT@$SERENE_PROJECT.iam.gserviceaccount.com"
if ! gcloud iam service-accounts describe "$SERENE_ACCOUNT_EMAIL" \
    --project="$SERENE_PROJECT" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$SERENE_ACCOUNT" \
        --display-name="Serene Bot runtime" --project="$SERENE_PROJECT"
fi

SERENE_IMAGE_BASE="$SERENE_REGION-docker.pkg.dev/$SERENE_PROJECT/$SERENE_REPOSITORY/serene-bot"
SERENE_VERSION="$(git -C "$SERENE_ROOT" rev-parse --short=12 HEAD)-$(date -u +%Y%m%d%H%M%S)"
SERENE_IMAGE="$SERENE_IMAGE_BASE:$SERENE_VERSION"
gcloud builds submit "$SERENE_ROOT" --tag="$SERENE_IMAGE" --project="$SERENE_PROJECT"

SERENE_DIGEST="$(gcloud artifacts docker images describe "$SERENE_IMAGE" \
    --project="$SERENE_PROJECT" --format='value(image_summary.digest)')"
if [[ ! "$SERENE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    printf 'Could not read the built image digest. No bot instance was created.\n' >&2
    exit 1
fi

read_setting() {
    local setting_name="$1" prompt="$2" required="$3" visibility="$4" input=""
    while true; do
        if [[ "$visibility" == "secret" ]]; then
            IFS= read -r -s -p "$prompt: " input
            printf '\n'
        else
            IFS= read -r -p "$prompt: " input
        fi
        if [[ "$required" != "required" || -n "$input" ]]; then
            printf -v "$setting_name" '%s' "$input"
            return
        fi
        printf 'This setting is required.\n' >&2
    done
}

printf '\nCopy these values from the Serene_Bot service in Railway.\n'
printf 'Passwords and tokens will not be displayed. Optional settings can be left blank.\n'
read_setting BOT_TOKEN "Discord BOT_TOKEN" required secret
read_setting DB_HOST "MySQL DB_HOST (externally reachable)" required plain
read_setting DB_USER "MySQL DB_USER" required plain
read_setting DB_PASSWORD "MySQL DB_PASSWORD" required secret
read_setting BOT_ENTRY "Website BOT_ENTRY" required secret
read_setting TENOR_API_KEY "TENOR_API_KEY (optional)" optional secret
read_setting GEMINI_API_KEY "GEMINI_API_KEY (optional)" optional secret
read_setting SERENE_AI_URL "SERENE_AI_URL (optional working AI backend URL)" optional plain
read_setting GAME_WEB_URL "GAME_WEB_URL (Enter to use the serenekeks.com default)" optional plain
read_setting GAME_WEBHOOK_URL "GAME_WEBHOOK_URL (Enter to use the serenekeks.com default)" optional plain

case "$DB_HOST" in
    *railway.internal|*railway.internal.)
        printf 'A Railway internal database hostname cannot be used from Cloud Run.\n' >&2
        exit 1
        ;;
esac

export BOT_TOKEN DB_HOST DB_USER DB_PASSWORD BOT_ENTRY
export TENOR_API_KEY GEMINI_API_KEY SERENE_AI_URL GAME_WEB_URL GAME_WEBHOOK_URL
SERENE_ENV_FILE="$(mktemp --suffix=.yaml /tmp/serene-cloudrun.XXXXXXXX)"
python3 - "$SERENE_ENV_FILE" <<'PY'
import json
import os
import re
import sys
names = [
    "BOT_TOKEN", "DB_HOST", "DB_USER", "DB_PASSWORD", "BOT_ENTRY",
    "TENOR_API_KEY", "GEMINI_API_KEY", "SERENE_AI_URL",
    "GAME_WEB_URL", "GAME_WEBHOOK_URL",
]
settings = {name: os.environ[name] for name in names if os.environ.get(name)}
token = settings.get("BOT_TOKEN", "").strip()
if not re.fullmatch(r"[A-Za-z0-9_.-]+", token):
    raise SystemExit(
        "BOT_TOKEN contains unexpected characters. Copy only the token value "
        "(without its name or quotes) and try again. No bot instance was created."
    )
settings["BOT_TOKEN"] = token
with open(sys.argv[1], "w", encoding="utf-8") as stream:
    json.dump(settings, stream, indent=2)
    stream.write("\n")
PY
unset BOT_TOKEN DB_HOST DB_USER DB_PASSWORD BOT_ENTRY
unset TENOR_API_KEY GEMINI_API_KEY SERENE_AI_URL GAME_WEB_URL GAME_WEBHOOK_URL

gcloud beta run instances create "$SERENE_INSTANCE" \
    --project="$SERENE_PROJECT" \
    --region="$SERENE_REGION" \
    --image="$SERENE_IMAGE_BASE@$SERENE_DIGEST" \
    --service-account="$SERENE_ACCOUNT_EMAIL" \
    --cpu=1 \
    --memory=512Mi \
    --port=8080 \
    --restart-policy=always \
    --ingress=all \
    --public \
    --env-vars-file="$SERENE_ENV_FILE" \
    --format='value(name)'

# Instance default URLs are deterministic; they are not returned in a service "uri" field.
SERENE_URL="https://$SERENE_INSTANCE-$SERENE_PROJECT_NUMBER.$SERENE_REGION.run.app"

printf '\nCloud Run instance created.\n'
printf 'Bot endpoint: %s\n' "$SERENE_URL"
printf 'Health endpoint: %s/healthz\n' "$SERENE_URL"
printf '\nView the deployed instance:\n'
printf 'gcloud beta run instances list --project=%s --region=%s\n' "$SERENE_PROJECT" "$SERENE_REGION"
printf '\nRead its logs:\n'
printf 'gcloud beta run instances logs read %s --project=%s --region=%s --limit=50\n' \
    "$SERENE_INSTANCE" "$SERENE_PROJECT" "$SERENE_REGION"
printf '\n'

if curl --fail --silent --show-error --max-time 20 --output /dev/null "$SERENE_URL/healthz"; then
    printf 'HTTP health check passed.\n'
else
    printf 'The instance exists, but its HTTP health check failed. Read the logs using the command above.\n' >&2
    exit 1
fi
printf 'Next verify Discord, a database-backed command, and your website WebSockets.\n'
