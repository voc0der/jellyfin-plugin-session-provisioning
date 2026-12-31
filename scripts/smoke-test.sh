#!/usr/bin/env bash
# End-to-end security smoke test for the Session Provisioning plugin.
#
# Builds the plugin, installs it into a disposable Jellyfin container, provisions
# test users/tokens, then runs the full authorization matrix and the post-mint
# verification (token works, session is visible, revocation kills it, no token in
# logs).
#
# The provisioning secret is generated fresh on each run and never written to the
# repository. Nothing here should ever be pointed at a production server.
#
# Usage: scripts/smoke-test.sh [--keep]
#   --keep   leave the container running afterwards for manual poking

set -euo pipefail

JELLYFIN_VERSION="${JELLYFIN_VERSION:-12.4.0}"
# The packages are 12.4.0 where the image is 12.4; only a patch release has a third number.
JELLYFIN_IMAGE="jellyfin/jellyfin:${JELLYFIN_VERSION%.0}"
CONTAINER="${CONTAINER:-jf-sp-smoke}"
PORT="${PORT:-8096}"
JF="http://localhost:${PORT}"
PLUGIN_GUID="8d4bcbe8-ddd2-4c3a-ba8f-a7b500943e6b"
PLUGIN_DIR_NAME="Session Provisioning_1.0.0.0"
WEBHOOK_ID="71552a5a5c5c4350a2aeebe451a30173"
WEBHOOK_URL="https://repo.jellyfin.org/files/plugin/webhook/webhook_22.0.0.0.zip"
WEBHOOK_SHA256="05d2cc60a3c702163bd4cdb87828f23f2597c449a497dd84de05954163631259"
KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RL_LIMIT=$(grep -oE 'DefaultPermitLimit = [0-9]+' "$(dirname "${BASH_SOURCE[0]}")/../Security/MintRateLimiter.cs" | grep -oE '[0-9]+')
WORK="$(mktemp -d)"
PASS=0
FAIL=0

cleanup() {
    rm -rf "$WORK"
    if [ "$KEEP" -eq 0 ]; then
        docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    else
        echo "Container '$CONTAINER' left running at $JF"
    fi
}
trap cleanup EXIT

check() { # label expected actual
    if [ -z "$3" ]; then
        # An empty result means the check itself failed to run -- a broken assertion,
        # not a passing one. Never let that read as success.
        printf '  \033[31mFAIL\033[0m  %-52s produced no result (assertion broken)\n' "$1"
        FAIL=$((FAIL + 1))
        return
    fi
    if [ "$2" = "$3" ]; then
        printf '  \033[32mPASS\033[0m  %-52s %s\n' "$1" "$3"
        PASS=$((PASS + 1))
    else
        printf '  \033[31mFAIL\033[0m  %-52s expected %s, got %s\n' "$1" "$2" "$3"
        FAIL=$((FAIL + 1))
    fi
}

jq_get() { python3 -c "import json,sys; print(json.load(sys.stdin)$1)"; }

wait_for_http() { # seconds
    local deadline=$((SECONDS + ${1:-90}))
    while [ "$SECONDS" -lt "$deadline" ]; do
        curl -sf -m 2 "$JF/System/Info/Public" >/dev/null 2>&1 && return 0
        sleep 1
    done
    echo "timed out waiting for $JF" >&2
    return 1
}

wait_for_log() { # pattern seconds
    local deadline=$((SECONDS + ${2:-90}))
    local logs
    while [ "$SECONDS" -lt "$deadline" ]; do
        logs="$(docker logs "$CONTAINER" 2>&1)"
        grep -q "$1" <<<"$logs" && return 0
        sleep 1
    done
    return 1
}

# Reads the whole log before searching it. Piped straight into grep -q, docker is cut off at
# the first match, and pipefail turns that into "not found" once the log is long enough.
logged() { # pattern -> yes or no
    local logs
    logs="$(docker logs "$CONTAINER" 2>&1)"
    grep -q "$1" <<<"$logs" && echo yes || echo no
}

echo "==> Building plugin"
dotnet build -c Release "$REPO_ROOT/Jellyfin.Plugin.SessionProvisioning.csproj" | tail -1

echo "==> Generating provisioning secret"
SECRET="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
HASH="$(printf '%s' "$SECRET" | sha256sum | cut -d' ' -f1)"

echo "==> Starting disposable Jellyfin ${JELLYFIN_VERSION}"
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
HASH_PATH=/run/secrets/sp-hash
docker run -d --name "$CONTAINER" -p "${PORT}:8096" \
    -e "SESSION_PROVISIONING_SECRET_HASH_FILE=${HASH_PATH}" \
    "$JELLYFIN_IMAGE" >/dev/null

wait_for_http

echo "==> Installing secret hash file"
printf '%s\n' "$HASH" > "$WORK/sp-hash"
docker exec "$CONTAINER" mkdir -p "$(dirname "$HASH_PATH")"
docker cp "$WORK/sp-hash" "$CONTAINER:$HASH_PATH"

echo "==> Installing plugin"
# docker cp rather than a bind mount: in sandboxed environments the daemon may
# resolve host paths in a different namespace, silently mounting an empty dir.
mkdir -p "$WORK/$PLUGIN_DIR_NAME"
cp "$REPO_ROOT/bin/Release/net10.0/Jellyfin.Plugin.SessionProvisioning.dll" "$WORK/$PLUGIN_DIR_NAME/"
# Ship the meta.json the build generated, not a hand-written copy: a second copy is
# a second thing to drift.
cp "$REPO_ROOT/bin/Release/net10.0/meta.json" "$WORK/$PLUGIN_DIR_NAME/"
docker cp "$WORK/$PLUGIN_DIR_NAME" "$CONTAINER:/config/plugins/$PLUGIN_DIR_NAME"

echo "==> Installing the Webhook plugin"
curl -sSfL --retry 5 --retry-all-errors -o "$WORK/webhook.zip" "$WEBHOOK_URL"
echo "$WEBHOOK_SHA256  $WORK/webhook.zip" | sha256sum -c --quiet
python3 -m zipfile -e "$WORK/webhook.zip" "$WORK/Webhook_22.0.0.0"
docker cp "$WORK/Webhook_22.0.0.0" "$CONTAINER:/config/plugins/Webhook_22.0.0.0"
# stop/start rather than restart: with restart, the first readiness probe can be
# answered by the old process that is still shutting down.
docker stop "$CONTAINER" >/dev/null
docker start "$CONTAINER" >/dev/null
wait_for_http

LOADED=$(wait_for_log "Loaded plugin: Session Provisioning" 30 && echo yes || echo no)
check "plugin loads on ${JELLYFIN_VERSION}" "yes" "$LOADED"
# The dashboard reports the ASSEMBLY version; meta.json carries the manifest version.
# Both now come from Directory.Build.props, so this asserts the generation works.
MANIFEST_VERSION=$(grep -oP '(?<=<Version>)[^<]+' "$REPO_ROOT/Directory.Build.props" | head -1)
check "assembly version matches the manifest" "$MANIFEST_VERSION" \
    "$(docker logs "$CONTAINER" 2>&1 | grep -o "Loaded plugin: Session Provisioning [0-9.]*" | tail -1 | awk '{print $NF}')"

echo "==> Preparing fixtures"
CLIENT_AUTH='MediaBrowser Client="smoketest", Device="smoketest", DeviceId="smoketest-runner", Version="1.0.0"'
ah() { echo "Authorization: MediaBrowser Token=\"$1\", Client=\"smoketest\", Device=\"smoketest\", DeviceId=\"smoketest-runner\", Version=\"1.0.0\""; }

# Kestrel answers /System/Info/Public before the rest of the pipeline is ready, so
# the first wizard calls need retries rather than a bare request.
RETRY=(--retry 10 --retry-delay 1 --retry-all-errors)
curl -s "${RETRY[@]}" -X POST "$JF/Startup/Configuration" -H 'Content-Type: application/json' \
    -d '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}' >/dev/null
curl -s "${RETRY[@]}" "$JF/Startup/User" >/dev/null
curl -s "${RETRY[@]}" -X POST "$JF/Startup/User" -H 'Content-Type: application/json' \
    -d '{"Name":"spadmin","Password":"sp-admin-pw-1234"}' >/dev/null
curl -s "${RETRY[@]}" -X POST "$JF/Startup/RemoteAccess" -H 'Content-Type: application/json' \
    -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null
curl -s "${RETRY[@]}" -X POST "$JF/Startup/Complete" >/dev/null

ADMIN_JSON=$(curl -s "${RETRY[@]}" -X POST "$JF/Users/AuthenticateByName" -H "Authorization: $CLIENT_AUTH" \
    -H 'Content-Type: application/json' -d '{"Username":"spadmin","Pw":"sp-admin-pw-1234"}')
ADMIN_TOKEN=$(echo "$ADMIN_JSON" | jq_get '["AccessToken"]')

BOB_ID=$(curl -s -X POST "$JF/Users/New" -H "$(ah "$ADMIN_TOKEN")" -H 'Content-Type: application/json' \
    -d '{"Name":"bob","Password":"bob-pw-1234"}' | jq_get '["Id"]')
BOB_TOKEN=$(curl -s "${RETRY[@]}" -X POST "$JF/Users/AuthenticateByName" -H "Authorization: $CLIENT_AUTH" \
    -H 'Content-Type: application/json' -d '{"Username":"bob","Pw":"bob-pw-1234"}' | jq_get '["AccessToken"]')

ALICE_ID=$(curl -s -X POST "$JF/Users/New" -H "$(ah "$ADMIN_TOKEN")" -H 'Content-Type: application/json' \
    -d '{"Name":"alice","Password":"alice-pw-1234"}' | jq_get '["Id"]')
ALICE_POLICY=$(curl -s "$JF/Users/$ALICE_ID" -H "$(ah "$ADMIN_TOKEN")" \
    | python3 -c 'import json,sys; p=json.load(sys.stdin)["Policy"]; p["IsAdministrator"]=True; print(json.dumps(p))')
curl -s -X POST "$JF/Users/$ALICE_ID/Policy" -H "$(ah "$ADMIN_TOKEN")" \
    -H 'Content-Type: application/json' -d "$ALICE_POLICY" >/dev/null

curl -s -X POST "$JF/Auth/Keys?app=provisioner" -H "$(ah "$ADMIN_TOKEN")" >/dev/null
API_KEY=$(curl -s "$JF/Auth/Keys" -H "$(ah "$ADMIN_TOKEN")" | jq_get '["Items"][0]["AccessToken"]')

# Keeps what Webhook posts to it, one body to a line. It runs in Jellyfin's container, where
# Jellyfin can reach it from wherever this script is running.
cat > "$WORK/receiver.pl" <<'PERL'
use strict;
use warnings;
use IO::Socket::INET;

my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 9100, Listen => 5, ReuseAddr => 1) or die $!;
open my $received, '>>', '/tmp/received' or die $!;
$received->autoflush(1);
while (1) {
  my $sender = $server->accept or next;
  my $length = 0;
  while (my $header = <$sender>) {
    last if $header =~ /^\r?\n$/;
    $length = $1 if $header =~ /^content-length:\s*(\d+)/i;
  }

  read $sender, my $body, $length;
  $body =~ s/\r?\n/ /g;
  print $received "$body\n";
  print $sender "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n";
  close $sender;
}
PERL
docker cp "$WORK/receiver.pl" "$CONTAINER:/tmp/receiver.pl"
docker exec -d "$CONTAINER" perl /tmp/receiver.pl
# Everything there is in an alert, and not what one template makes of it.
curl -s "${RETRY[@]}" -X POST "$JF/Plugins/$WEBHOOK_ID/Configuration" -H "$(ah "$ADMIN_TOKEN")" -H 'Content-Type: application/json' \
    -d '{"ServerUrl":"","GenericOptions":[{"NotificationTypes":["Generic"],"WebhookName":"smoke","WebhookUri":"http://127.0.0.1:9100","SendAllProperties":true,"EnableWebhook":true,"Headers":[],"Fields":[]}]}' >/dev/null

alerts() { docker exec "$CONTAINER" sh -c 'cat /tmp/received 2>/dev/null || true'; }
alert_count() { # expected -> how many there are, once there are as many, or after 15 seconds
    local deadline=$((SECONDS + 15)) count
    while :; do
        count=$(alerts | wc -l)
        { [ "$count" -ge "$1" ] || [ "$SECONDS" -ge "$deadline" ]; } && break
        sleep 1
    done
    printf '%s' "$count"
}

mint() { # auth-header secret body -> prints status code, body in $WORK/last.json
    local args=(-s -o "$WORK/last.json" -w '%{http_code}' -X POST "$JF/SessionProvisioning/Mint" -H 'Content-Type: application/json')
    [ -n "$1" ] && args+=(-H "$1")
    [ -n "$2" ] && args+=(-H "X-Session-Provisioning-Secret: $2")
    args+=(-d "$3")

    # Deliberately not curl --retry: that treats 429 as a transient error and retries
    # it away, which would hide exactly the rate-limiting behaviour under test. Retry
    # only when there was no HTTP response at all (server still coming up).
    local status attempt=0
    while :; do
        status=$(curl "${args[@]}" || true)
        [ "$status" != "000" ] && [ "$status" != "503" ] && break
        attempt=$((attempt + 1))
        [ "$attempt" -ge 10 ] && break
        sleep 1
    done
    printf '%s' "$status"
}
tokenauth() { echo "Authorization: MediaBrowser Token=\"$1\""; }
body() { echo "{\"userId\":\"$1\",\"deviceId\":\"$2\",\"deviceName\":\"${3-Living Room MPV Shim}\",\"appVersion\":\"${4-3.0.0}\"}"; }

# Baseline BEFORE any rejection runs. Captured afterwards, a device created by a
# request that was supposed to fail would already be inside the baseline, and the
# later "three successes added three devices" assertion would still pass.
DEVICES_BEFORE=$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" | jq_get '["Items"].__len__()')

echo "==> Authorization matrix"
check "anonymous, no secret"                "401" "$(mint "" "" "$(body "$BOB_ID" dev-x)")"
check "anonymous, valid secret"             "401" "$(mint "" "$SECRET" "$(body "$BOB_ID" dev-x)")"
check "ordinary user, valid secret"         "403" "$(mint "$(ah "$BOB_TOKEN")" "$SECRET" "$(body "$BOB_ID" dev-x)")"
check "admin, no secret"                    "403" "$(mint "$(ah "$ADMIN_TOKEN")" "" "$(body "$BOB_ID" dev-x)")"
check "admin, wrong secret"                 "403" "$(mint "$(ah "$ADMIN_TOKEN")" "wrong-secret" "$(body "$BOB_ID" dev-x)")"
check "admin, secret prefix"                "403" "$(mint "$(ah "$ADMIN_TOKEN")" "${SECRET:0:20}" "$(body "$BOB_ID" dev-x)")"
check "api key, no secret"                  "403" "$(mint "Authorization: MediaBrowser Token=\"$API_KEY\"" "" "$(body "$BOB_ID" dev-x)")"
check "admin, valid secret, unknown user"   "404" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body 11111111111111111111111111111111 dev-x)")"

echo "==> Negative input"
check "empty device id"                     "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" '')")"
check "overlong device id"                  "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" "$(printf 'd%.0s' $(seq 1 200))")")"
check "device id with spaces"               "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" 'dev id')")"
check "empty device name"                   "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" dev-x '')")"
check "overlong device name"                "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" dev-x "$(printf 'n%.0s' $(seq 1 200))")")"
check "newline in device name"              "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" '{"userId":"'"$BOB_ID"'","deviceId":"dev-x","deviceName":"living\nroom","appVersion":"3.0.0"}')"
check "empty target guid"                   "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body 00000000-0000-0000-0000-000000000000 dev-x)")"
check "malformed guid"                      "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body not-a-guid dev-x)")"
check "missing app version"                 "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" dev-x 'Device' '')")"
check "empty body"                          "400" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" '{}')"

check "rejections created no devices"        "$DEVICES_BEFORE" \
    "$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" | jq_get '["Items"].__len__()')"

echo "==> Successful provisioning"
check "admin, valid secret, normal user"    "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-livingroom-1)")"
MINTED_TOKEN=$(jq_get '["AccessToken"]' < "$WORK/last.json")
check "admin, valid secret, admin user"     "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$ALICE_ID" alice-laptop-1)")"
ALICE_TOKEN=$(jq_get '["AccessToken"]' < "$WORK/last.json")
check "api key, valid secret, normal user"  "200" "$(mint "Authorization: MediaBrowser Token=\"$API_KEY\"" "$SECRET" "$(body "$BOB_ID" bob-kitchen-1)")"

DEVICES_AFTER=$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" | jq_get '["Items"].__len__()')
check "failures minted nothing (3 new devices)" "3" "$((DEVICES_AFTER - DEVICES_BEFORE))"

echo "==> The Webhook plugin is told about each session"
check "its settings page offers the event"  "yes" \
    "$(curl -s "$JF/web/ConfigurationPage?name=Webhook.js" -H "$(ah "$ADMIN_TOKEN")" | grep -q '"Generic": "Plugin Alerts"' && echo yes || echo no)"
# None for the rejections above.
check "one alert for each session"          "3" "$(alert_count 3)"
check "it says whose session, and where"    "bob on Living Room MPV Shim" \
    "$(alerts | python3 -c 'import json,sys; print(next((a["NotificationUsername"] + " on " + a["DeviceName"] for a in map(json.loads, sys.stdin) if a["DeviceId"]=="bob-livingroom-1"), "missing"))')"
check "it says who asked"                   "spadmin, the API key provisioner" \
    "$(alerts | python3 -c 'import json,sys; a={x["DeviceId"]: x["RequestedBy"] for x in map(json.loads, sys.stdin)}; print(a.get("bob-livingroom-1"), a.get("bob-kitchen-1"), sep=", ")')"
check "no token or secret in the alerts"    "0" "$(alerts | grep -cF -e "$MINTED_TOKEN" -e "$ALICE_TOKEN" -e "$ADMIN_TOKEN" -e "$API_KEY" -e "$SECRET" -e "$HASH" || true)"

echo "==> Minted session behaves like a normal session"
ME=$(curl -s "$JF/Users/Me" -H "$(tokenauth "$MINTED_TOKEN")")
check "token identifies target user"        "bob" "$(echo "$ME" | jq_get '["Name"]')"
check "token carries target permissions"    "False" "$(echo "$ME" | jq_get '["Policy"]["IsAdministrator"]')"
check "admin target keeps admin rights"     "True" "$(curl -s "$JF/Users/Me" -H "$(tokenauth "$ALICE_TOKEN")" | jq_get '["Policy"]["IsAdministrator"]')"
check "device visible to admin"             "Living Room MPV Shim" \
    "$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" | python3 -c 'import json,sys; print(next((d["Name"] for d in json.load(sys.stdin)["Items"] if d["Id"]=="bob-livingroom-1"), "missing"))')"
check "app identity is plugin-controlled"   "Jellyfin MPV Shim" \
    "$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" | python3 -c 'import json,sys; print(next((d["AppName"] for d in json.load(sys.stdin)["Items"] if d["Id"]=="bob-livingroom-1"), "missing"))')"

echo "==> Re-minting the same device rotates rather than accumulates"
check "re-mint same user+device"            "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-livingroom-1)")"
REMINTED_TOKEN=$(jq_get '["AccessToken"]' < "$WORK/last.json")
check "new token differs"                   "different" "$([ "$REMINTED_TOKEN" != "$MINTED_TOKEN" ] && echo different || echo same)"
check "old token no longer authenticates"   "401" "$(curl -s -o /dev/null -w '%{http_code}' "$JF/Users/Me" -H "$(tokenauth "$MINTED_TOKEN")")"
check "replacement token actually works"    "200" "$(curl -s -o /dev/null -w '%{http_code}' "$JF/Users/Me" -H "$(tokenauth "$REMINTED_TOKEN")")"
check "device count unchanged by re-mint"   "$DEVICES_AFTER" "$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" | jq_get '["Items"].__len__()')"

echo "==> Concurrent mints for the same device"
# Jellyfin's GetAuthorizationToken reads the matching devices, logs them out, then
# creates a new one, with no lock. Racing calls each delete the old set and add their
# own row: before the plugin serialized minting, eight simultaneous requests produced
# four device rows, four simultaneously valid tokens, and a 500.
cat > "$WORK/race-request.sh" <<REQ
#!/usr/bin/env bash
curl -s -o "$WORK/race-\$1.json" -w '%{http_code}\n' -X POST "$JF/SessionProvisioning/Mint" \\
    -H $(printf %q "$(ah "$ADMIN_TOKEN")") \\
    -H $(printf %q "X-Session-Provisioning-Secret: $SECRET") \\
    -H 'Content-Type: application/json' \\
    -d $(printf %q "$(body "$BOB_ID" race-device-1)")
REQ
chmod +x "$WORK/race-request.sh"
seq 1 8 | xargs -P 8 -I{} "$WORK/race-request.sh" {} > "$WORK/race-status.txt" 2>/dev/null || true
check "all 8 concurrent mints succeeded"    "8" "$(grep -c '^200' "$WORK/race-status.txt" || true)"
check "one device row, not one per request" "1" \
    "$(curl -s "$JF/Devices" -H "$(ah "$ADMIN_TOKEN")" \
        | python3 -c "import json,sys; print(sum(1 for d in json.load(sys.stdin)['Items'] if d['Id']=='race-device-1'))")"

RACE_VALID=0
for f in "$WORK"/race-*.json; do
    RACE_TOKEN=$(python3 -c "
import json
try:
    print(json.load(open('$f')).get('AccessToken', ''))
except Exception:
    print('')" 2>/dev/null || true)
    [ -z "$RACE_TOKEN" ] && continue
    [ "$(curl -s -o /dev/null -w '%{http_code}' "$JF/Users/Me" -H "$(tokenauth "$RACE_TOKEN")")" = "200" ] \
        && RACE_VALID=$((RACE_VALID + 1))
done
check "only the newest token survives"      "1" "$RACE_VALID"
check "race caused no unhandled errors"     "0" \
    "$(docker logs "$CONTAINER" 2>&1 | grep -c 'ExceptionMiddleware.*SessionProvisioning' || true)"

echo "==> Revocation through normal Jellyfin mechanisms"
curl -s -X DELETE "$JF/Devices?id=bob-livingroom-1" -H "$(ah "$ADMIN_TOKEN")" >/dev/null
check "revoked token stops working"         "401" "$(curl -s -o /dev/null -w '%{http_code}' "$JF/Users/Me" -H "$(tokenauth "$REMINTED_TOKEN")")"

echo "==> Secrets stay out of the logs"
# Positive control first. "The secret never appears in the logs" only means something
# if the search would have found it. The canary deviceId deliberately starts with '-',
# the exact shape that made grep parse the pattern as an option and report nothing --
# a leaked secret would then have been reported as absent.
CANARY="-canary-${RANDOM}${RANDOM}"
check "canary mint accepted"                "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" "$CANARY")")"
LOGS=$(docker logs "$CONTAINER" 2>&1)
CANARY_HITS=$(echo "$LOGS" | grep -cF -- "$CANARY" || true)
check "log search can find a planted string" "yes" \
    "$([ "${CANARY_HITS:-0}" -ge 1 ] && echo yes || echo no)"
# The plugin must never log a token. Jellyfin itself does log the token it is
# invalidating, in SessionManager.Logout ("Logging out access token {0}"), which our
# revoke and re-mint paths both trigger -- so assert that every occurrence comes from
# that upstream line and none from plugin activity.
TOKEN_HITS=$(echo "$LOGS" | grep -cF -- "$REMINTED_TOKEN" || true)
TOKEN_UPSTREAM=$(echo "$LOGS" | grep -F -- "$REMINTED_TOKEN" | grep -c "Logging out access token" || true)
# Require at least one occurrence as well as agreement: 0 == 0 would otherwise pass
# for a token that never existed, saying nothing about where tokens can appear.
check "upstream logout did log the token"   "yes" "$([ "${TOKEN_HITS:-0}" -ge 1 ] && echo yes || echo no)"
check "token only logged by upstream logout" "$TOKEN_HITS" "$TOKEN_UPSTREAM"
check "token not logged before revocation"  "0" "$(echo "$LOGS" | grep -F -- "$REMINTED_TOKEN" | grep -vc "Logging out access token" || true)"
check "provisioning secret never logged"    "0" "$(echo "$LOGS" | grep -cF -- "$SECRET" || true)"
check "secret hash never logged"            "0" "$(echo "$LOGS" | grep -cF -- "$HASH" || true)"
check "audit line present"                  "yes" \
    "$(logged "Session provisioning succeeded user=")"

echo "==> Jellyfin's own refusals map to 409"
# Cap the target user at one session, then mint twice for different devices. Jellyfin
# raises MediaBrowser.Controller.Net.SecurityException, which must surface as 409 --
# catching System.Security.SecurityException instead let it escape to Jellyfin's
# ExceptionMiddleware, which answered 403 and looked exactly like a bad secret.
CAP_USER=$(curl -s "${RETRY[@]}" -X POST "$JF/Users/New" -H "$(ah "$ADMIN_TOKEN")" -H 'Content-Type: application/json' \
    -d '{"Name":"capped","Password":"capped-pw-1234"}' | jq_get '["Id"]')
CAP_POLICY=$(curl -s "$JF/Users/$CAP_USER" -H "$(ah "$ADMIN_TOKEN")" \
    | python3 -c 'import json,sys; p=json.load(sys.stdin)["Policy"]; p["MaxActiveSessions"]=1; print(json.dumps(p))')
curl -s "${RETRY[@]}" -X POST "$JF/Users/$CAP_USER/Policy" -H "$(ah "$ADMIN_TOKEN")" \
    -H 'Content-Type: application/json' -d "$CAP_POLICY" >/dev/null
check "first session within cap"            "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$CAP_USER" capped-dev-1)")"
cp "$WORK/last.json" "$WORK/capped-first.json"
check "session cap exceeded -> 409"         "409" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$CAP_USER" capped-dev-2)")"

# Rotation is NOT unconditional: AuthenticateNewSessionInternal checks
# MaxActiveSessions before GetAuthorizationToken replaces the device token, so a user
# at their cap cannot re-mint even their own existing device. The old token survives.
CAPPED_TOKEN=$(jq_get '["AccessToken"]' < "$WORK/capped-first.json" 2>/dev/null || echo "")
check "re-mint of same device at cap -> 409" "409" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$CAP_USER" capped-dev-1)")"
check "old token survives a refused re-mint" "200" \
    "$(curl -s -o /dev/null -w '%{http_code}' "$JF/Users/Me" -H "$(tokenauth "$CAPPED_TOKEN")")"

# Only now: Jellyfin logs a device out as soon as its user may no longer use it, which would
# end the token checked above.
DEV_POLICY=$(curl -s "$JF/Users/$CAP_USER" -H "$(ah "$ADMIN_TOKEN")" \
    | python3 -c 'import json,sys; p=json.load(sys.stdin)["Policy"]; p["MaxActiveSessions"]=0; p["EnableAllDevices"]=False; p["EnabledDevices"]=["some-other-device"]; print(json.dumps(p))')
curl -s "${RETRY[@]}" -X POST "$JF/Users/$CAP_USER/Policy" -H "$(ah "$ADMIN_TOKEN")" \
    -H 'Content-Type: application/json' -d "$DEV_POLICY" >/dev/null
check "device restriction -> 409"           "409" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$CAP_USER" capped-dev-3)")"
check "409 logged by the plugin, not the middleware" "yes" \
    "$(logged "Session provisioning refused by Jellyfin")"

echo "==> Unicode device names"
check "emoji device name accepted"          "200" \
    "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" '{"userId":"'"$BOB_ID"'","deviceId":"emoji-dev","deviceName":"Living Room \ud83d\udcfa","appVersion":"3.0.0"}')"
check "bidi override still rejected"        "400" \
    "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" '{"userId":"'"$BOB_ID"'","deviceId":"bidi-dev","deviceName":"Living \u202eRoom","appVersion":"3.0.0"}')"

echo "==> Lifecycle: secret availability"
# The hash is re-read per request, so removing the file must disable minting with no
# restart, and restoring it must bring the capability straight back.
docker exec "$CONTAINER" rm -f "$HASH_PATH"
check "hash file removed -> mint refused"   "403" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-1)")"
docker cp "$WORK/sp-hash" "$CONTAINER:$HASH_PATH"
check "hash file restored -> mint works"    "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-1)")"
docker exec "$CONTAINER" sh -c "printf 'not-a-valid-hash\n' > $HASH_PATH"
check "malformed hash -> mint refused"      "403" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-1)")"
docker cp "$WORK/sp-hash" "$CONTAINER:$HASH_PATH"

echo "==> Lifecycle: plugin disabled"
PLUGIN_VERSION=1.0.0.0
curl -s "${RETRY[@]}" -X POST "$JF/Plugins/$PLUGIN_GUID/$PLUGIN_VERSION/Disable" -H "$(ah "$ADMIN_TOKEN")" >/dev/null
# Jellyfin registers plugin controllers once at startup, so the route is still mapped
# here. The plugin's own lifecycle gate is what must refuse.
check "disabled pre-restart -> mint refused"  "404" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-2)")"

docker stop "$CONTAINER" >/dev/null && docker start "$CONTAINER" >/dev/null
wait_for_http
check "disabled post-restart -> route gone"   "404" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-2)")"
check "disabled plugin assembly not loaded"  "yes" \
    "$(logged "Skipping disabled plugin .* of Session Provisioning")"

curl -s "${RETRY[@]}" -X POST "$JF/Plugins/$PLUGIN_GUID/$PLUGIN_VERSION/Enable" -H "$(ah "$ADMIN_TOKEN")" >/dev/null
docker stop "$CONTAINER" >/dev/null && docker start "$CONTAINER" >/dev/null
wait_for_http
check "re-enabled -> mint works again"      "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-3)")"

echo "==> Rate limiting"
# Wrong-secret requests are cheap and mint nothing, so they are the safe way to fill
# the window. The limiter sits ahead of the secret check precisely so that this kind
# of flood is bounded.
#
# Fire them in parallel: sent one at a time, filling a 120-permit window can take
# longer than the window itself on a server that is still running startup tasks, and
# the permits replenish underneath the test.
# A generated request script keeps the quoting sane; curl config files need every
# embedded quote escaped, and the JSON body is full of them.
cat > "$WORK/rl-request.sh" <<REQ
#!/usr/bin/env bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$JF/SessionProvisioning/Mint" \\
    -H $(printf %q "$(ah "$ADMIN_TOKEN")") \\
    -H 'X-Session-Provisioning-Secret: wrong-secret' \\
    -H 'Content-Type: application/json' \\
    -d $(printf %q "$(body "$BOB_ID" rl-probe)")
REQ
chmod +x "$WORK/rl-request.sh"
seq 1 $((RL_LIMIT + 20)) | xargs -P 8 -I{} "$WORK/rl-request.sh" > "$WORK/rl-status.txt" 2>/dev/null || true
check "flood is rate limited"               "yes" \
    "$([ "$(grep -c '^429' "$WORK/rl-status.txt" || true)" -gt 0 ] && echo yes || echo no)"
check "flood was not blocked wholesale"     "yes" \
    "$([ "$(grep -c '^403' "$WORK/rl-status.txt" || true)" -gt 0 ] && echo yes || echo no)"

# A correct secret must not bypass the limiter, and the refusal must say how long to wait.
curl -s -D "$WORK/rl-headers.txt" -o /dev/null -w '%{http_code}' -X POST "$JF/SessionProvisioning/Mint" \
    -H "$(ah "$ADMIN_TOKEN")" -H "X-Session-Provisioning-Secret: $SECRET" \
    -H 'Content-Type: application/json' -d "$(body "$BOB_ID" rl-probe-2)" > "$WORK/rl-valid.txt"
check "valid secret does not bypass limiter" "429" "$(cat "$WORK/rl-valid.txt")"
check "429 carries Retry-After"             "yes" \
    "$(grep -qi '^retry-after:' "$WORK/rl-headers.txt" && echo yes || echo no)"

docker stop "$CONTAINER" >/dev/null && docker start "$CONTAINER" >/dev/null
wait_for_http
check "restart clears the window"           "200" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" rl-after-restart)")"

echo "==> Lifecycle: plugin removed"
docker exec "$CONTAINER" rm -rf "/config/plugins/$PLUGIN_DIR_NAME"
docker stop "$CONTAINER" >/dev/null && docker start "$CONTAINER" >/dev/null
wait_for_http
check "plugin removed -> route gone"        "404" "$(mint "$(ah "$ADMIN_TOKEN")" "$SECRET" "$(body "$BOB_ID" bob-lifecycle-4)")"

echo
echo "==> $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
