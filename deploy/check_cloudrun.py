#!/usr/bin/env python3
"""Read-only Cloud Run/Cloud SQL inventory; never print secret values.

Run in an authenticated Google Cloud Shell:
    python3 deploy/check_cloudrun.py
No API enablement, configuration changes, or database queries are performed.
"""

import argparse
import json
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request


def read_json(url, token):
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        return {"read_error": {"http_status": error.code}}
    except (urllib.error.URLError, TimeoutError, ValueError):
        return {"read_error": {"reason": "network_or_response_error"}}


def list_resources(url, key, token):
    items = []
    page_token = None
    while True:
        page_url = url
        if page_token:
            page_url += "?" + urllib.parse.urlencode({"pageToken": page_token})
        result = read_json(page_url, token)
        if "read_error" in result:
            return items, result["read_error"]
        items.extend(result.get(key, []))
        page_token = result.get("nextPageToken")
        if not page_token:
            return items, None


def env_summary(env):
    result = {}
    for item in env:
        name = item.get("name", "")
        value = item.get("value", "")
        secret = bool(item.get("valueSource"))
        info = {"source": "secret_reference" if secret else "literal", "configured": secret or bool(value)}
        if "${{" in value:
            info["unresolved_railway_reference"] = True
        if name == "SERENE_AI_URL":
            info["points_to_railway"] = None if secret else ".up.railway.app" in value or ".railway.internal" in value
        if name in ("DATABASE_URL", "DB_HOST"):
            info["railway_private_hostname"] = None if secret else ".railway.internal" in value
        result[name] = info
    return result


def summarize_run(resource, kind, bot_name):
    template = resource.get("template", {}) if kind == "service" else resource
    containers = []
    warnings = []
    for container in template.get("containers", []):
        env = env_summary(container.get("env", []))
        resources = container.get("resources", {})
        containers.append({
            "name": container.get("name"),
            "image": container.get("image"),
            "ports": container.get("ports", []),
            "resources": {key: resources[key] for key in ("limits", "cpuIdle", "startupCpuBoost") if key in resources},
            "environment": env,
        })
        if any(value.get("unresolved_railway_reference") for value in env.values()):
            warnings.append("Railway variable templates are still present; Google Cloud does not resolve them.")
        if env.get("SERENE_AI_URL", {}).get("points_to_railway"):
            warnings.append("SERENE_AI_URL still points to Railway.")
        if resource.get("name", "").rsplit("/", 1)[-1] == bot_name:
            missing = [name for name in ("BOT_TOKEN", "BOT_ENTRY", "DB_HOST", "DB_USER", "DB_PASSWORD") if not env.get(name, {}).get("configured")]
            if missing:
                warnings.append("Missing bot configuration: " + ", ".join(missing))
            if kind == "service" and resources.get("cpuIdle", True):
                warnings.append("CPU is request-based by default; background Discord/game tasks need instance-based CPU allocation.")
    name = resource.get("name", "")
    if kind == "service" and name.rsplit("/", 1)[-1] == bot_name:
        scaling = resource.get("scaling", {})
        revision_scaling = template.get("scaling", {})
        manual = scaling.get("scalingMode") == "MANUAL"
        minimum = scaling.get("manualInstanceCount", 0) if manual else max(scaling.get("minInstanceCount", 0), revision_scaling.get("minInstanceCount", 0))
        maximum = scaling.get("manualInstanceCount", 0) if manual else scaling.get("maxInstanceCount") or revision_scaling.get("maxInstanceCount")
        if minimum < 1:
            warnings.append("Bot can scale to zero; an outbound Discord connection does not start a stopped service.")
        if maximum != 1:
            warnings.append("A singleton bot is not enforced by the visible scaling settings.")
    return {
        "kind": kind,
        "name": name,
        "urls": resource.get("urls") or ([resource["uri"]] if resource.get("uri") else []),
        "ingress": resource.get("ingress"),
        "defaultUriDisabled": resource.get("defaultUriDisabled", False),
        "invokerIamDisabled": resource.get("invokerIamDisabled"),
        "serviceScaling": resource.get("scaling", {}),
        "revisionScaling": template.get("scaling", {}) if kind == "service" else None,
        "timeout": template.get("timeout"),
        "concurrency": template.get("maxInstanceRequestConcurrency"),
        "restartPolicy": resource.get("restartPolicy"),
        "runtimeServiceAccount": template.get("serviceAccount"),
        "cloudSqlConnections": [instance for volume in template.get("volumes", []) for instance in volume.get("cloudSqlInstance", {}).get("instances", [])],
        "conditions": [{key: condition[key] for key in ("type", "state", "reason") if key in condition} for condition in resource.get("conditions", [])],
        "containers": containers,
        "warnings": warnings,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", default="serene-bot-517807")
    parser.add_argument("--region", default="us-west1")
    parser.add_argument("--bot-name", default="serene-bot")
    args = parser.parse_args()
    try:
        auth = subprocess.run(["gcloud", "auth", "print-access-token"], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        print("Could not obtain a Google Cloud access token. Run this in authenticated Cloud Shell.", file=sys.stderr)
        return 1
    token = auth.stdout.strip()
    if auth.returncode or not token:
        print("Google Cloud authentication failed. No configuration was read or changed.", file=sys.stderr)
        return 1
    base = f"https://run.googleapis.com/v2/projects/{urllib.parse.quote(args.project, safe='')}/locations/{urllib.parse.quote(args.region, safe='')}"
    output = {"project": args.project, "region": args.region, "read_only": True, "secret_values_included": False, "runtime_and_database_functionality_tested": False, "run_resources": [], "read_errors": {}}
    for kind, key in (("service", "services"), ("instance", "instances")):
        items, error = list_resources(f"{base}/{key}", key, token)
        output["run_resources"].extend(summarize_run(item, kind, args.bot_name) for item in items)
        if error:
            output["read_errors"][key] = error
    sql_url = f"https://sqladmin.googleapis.com/sql/v1beta4/projects/{urllib.parse.quote(args.project, safe='')}/instances"
    items, error = list_resources(sql_url, "items", token)
    output["cloud_sql"] = [{
        "name": item.get("name"), "region": item.get("region"), "databaseVersion": item.get("databaseVersion"),
        "state": item.get("state"), "tier": item.get("settings", {}).get("tier"),
        "dataDiskSizeGb": item.get("settings", {}).get("dataDiskSizeGb"),
    } for item in items]
    if error:
        output["read_errors"]["cloud_sql"] = error
    bot_copies = [item for item in output["run_resources"] if item["name"].rsplit("/", 1)[-1] == args.bot_name]
    if len(bot_copies) > 1:
        output["warning"] = "Both a service and a standalone instance have the bot name. Check for duplicate Discord processes before changing either."
    print(json.dumps(output, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
