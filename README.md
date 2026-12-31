<p align="center">
  <img src="icon.png" alt="jellyfin-plugin-session-provisioning icon" width="180" />
</p>

# Session Provisioning

<p align="center">
  <a href="https://github.com/voc0der/jellyfin-plugin-session-provisioning">
    <img src="https://img.shields.io/badge/since-08%2F21%2F2026-2563EB?style=flat-square&logo=github&logoColor=white" alt="Since" />
  </a>
  <a href="https://github.com/voc0der/jellyfin-plugin-session-provisioning/releases/latest">
    <img src="https://img.shields.io/github/v/release/voc0der/jellyfin-plugin-session-provisioning?label=&style=flat-square&logo=github" alt="Release" />
  </a>
  <a href="https://github.com/voc0der/jellyfin-plugin-session-provisioning/blob/main/manifest.json">
    <img src="https://img.shields.io/badge/jellyfin-12.4%2B-AA5CC3?style=flat-square&logo=jellyfin" alt="Jellyfin Version" />
  </a>
  <a href="https://github.com/voc0der/jellyfin-plugin-session-provisioning/tree/main/tests">
    <img src="https://img.shields.io/badge/coverage-100%25-brightgreen?style=flat-square&logo=dotnet" alt="Coverage" />
  </a>
  <a href="https://github.com/voc0der/jellyfin-plugin-session-provisioning/actions/workflows/codeql.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/voc0der/jellyfin-plugin-session-provisioning/codeql.yml?branch=main&label=codeql&style=flat-square&logo=githubactions" alt="CodeQL" />
  </a>
  <a href="https://github.com/voc0der/jellyfin-plugin-session-provisioning/issues">
    <img src="https://img.shields.io/github/issues/voc0der/jellyfin-plugin-session-provisioning?color=DAA520&style=flat-square&logo=github" alt="Issues" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/voc0der/jellyfin-plugin-session-provisioning?label=&color=97CA00&style=flat-square&logo=opensourceinitiative" alt="License" />
  </a>
</p>

Ship a Jellyfin client that is already signed in. An administrator asks the server for a session on behalf of an existing user and gets back that user's normal access token.

Jellyfin issues the session, lists it beside every other client, and revokes it the usual way. The plugin only asks.

## Installation

Requires Jellyfin 12.4.0 or later. Add this repository under **Dashboard > Plugins > Repositories**, install **Session Provisioning** from the catalog, and restart.

```
https://raw.githubusercontent.com/voc0der/jellyfin-plugin-session-provisioning/main/manifest.json
```

> [!NOTE]
> Full repository of this author's plugins: [voc0der/jellyfin-plugins](https://github.com/voc0der/jellyfin-plugins).

### Manual

1. Download the ZIP from the [releases page](https://github.com/voc0der/jellyfin-plugin-session-provisioning/releases)
2. Extract it into `<jellyfin-data>/plugins/`
3. Restart Jellyfin

#### Building from source

```bash
./build.sh
```

Runs the tests and writes the archive to `artifacts/`.

## Setup

This plugin is stateless and does not use a settings page. To provision, generate a secret and its SHA256 hash on a trusted machine:

```bash
SECRET="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
HASH="$(printf '%s' "$SECRET" | sha256sum | awk '{print $1}')"
printf 'Provisioning secret (keep for client): %s\n' "$SECRET"
printf 'Provisioning hash   (give Jellyfin):  %s\n' "$HASH"
```

Give the hash to Jellyfin, keep the secret for whatever does your provisioning:

```yaml
services:
  jellyfin:
    environment:
      SESSION_PROVISIONING_SECRET_HASH_FILE: /run/secrets/sp-hash
    volumes:
      - ./sp-hash:/run/secrets/sp-hash:ro
```

Until a valid hash is configured, the endpoint mints nothing. `SESSION_PROVISIONING_SECRET_HASH` passes the hash directly if you would rather not mount a file.

Block `/SessionProvisioning/*` at your public reverse proxy. Nothing outside your network should reach it.

## Usage

```bash
curl -X POST "$JELLYFIN_URL/SessionProvisioning/Mint" \
  -H "Authorization: MediaBrowser Token=\"$JELLYFIN_API_KEY\"" \
  -H "X-Session-Provisioning-Secret: $SECRET" \
  -H 'Content-Type: application/json' \
  -d '{
        "userId": "24a848abe3474a4a90d863fb808eca9c",
        "deviceId": "living-room-mpv-shim-0f2a",
        "deviceName": "Living Room MPV Shim",
        "appVersion": "3.0.0"
      }'
```

```json
{
  "userId": "24a848abe3474a4a90d863fb808eca9c",
  "deviceId": "living-room-mpv-shim-0f2a",
  "deviceName": "Living Room MPV Shim",
  "accessToken": "..."
}
```

The token comes back once. It is an ordinary session token carrying that user or administrator's own permissions.

Tokens are tied to a `deviceId`. Re-minting for the same ID replaces the existing token. Manage or revoke devices via the dashboard.

## Notifications

With Jellyfin's [Webhook](https://github.com/jellyfin/jellyfin-plugin-webhook) plugin installed, each session this plugin provisions can be sent to you. Open **Dashboard > Plugins > Webhook**, add a destination, and tick **Plugin Alerts** among its notification types. For a service that takes JSON, such as Apprise, use a Generic destination with the request header `Content-Type: application/json` and this template:

```handlebars
{"title": "{{{Name}}}", "body": "{{{Description}}}", "type": "info"}
```

> **Session provisioned**<br>
> bob is now signed in on Living Room MPV Shim (Jellyfin MPV Shim 3.0.0). Requested by the API key provisioner at 192.168.1.5.

- Every mint is sent, including one that replaces the token of the same device. Refused requests are not.
- The token is never part of a message.
- Templates can also use `NotificationUsername`, `UserId`, `DeviceName`, `DeviceId`, `ClientName`, `RemoteEndPoint` (the address), `RequestedBy`, `ServerName`, `ServerId`, `ServerVersion`, `Timestamp`, `UtcTimestamp` and `Level`. `NotificationType` is `SessionProvisioned`. Other plugins, such as [Lockdown](https://github.com/voc0der/jellyfin-plugin-lockdown), send their own events under Plugin Alerts as well.
- Webhook's Authentication Success is sent for these sessions too, as for any sign-in.

## Good to know

- **Two credentials are required, always.** Jellyfin administrator authorization *and* the provisioning secret.
- **Turning it off:** remove the hash and the next request is refused, no restart needed. Disabling the plugin refuses immediately too.
- **Rate limited** to 120 requests a minute, and one mint runs at a time.
- If the target user is at their session limit, minting is refused and their existing token keeps working. Revoke the old device first.

## Documentation

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) covers the design and the Jellyfin behaviour it depends on, verified against 10.11.11 with the package-level surface re-checked on 12.0.0. [docs/SECURITY.md](docs/SECURITY.md) covers the threat model and the invariants. [docs/TESTING.md](docs/TESTING.md) covers reproducing any of it.