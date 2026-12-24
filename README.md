# Native macOS iMessage & SMS Relay Daemon (`crapple-relay`) `v0.3.0`

A high-performance, bidirectional native daemon for macOS 12 (Monterey) through macOS 26 (Tahoe). It loads Apple's private `IMCore`, `IMFoundation`, and `IMSharedUtilities` frameworks at runtime to provide a headless HTTP REST API and real-time webhook bridge for iMessage and SMS.

> **Support status:** developed and run on macOS 12.7. Support for macOS 13–26 is written defensively against known API changes but **has not been confirmed on real hardware yet**. See [Testing on Newer macOS Versions](#7-testing-on-newer-macos-versions).

This daemon acts as an agnostic middleware layer: it can connect to **any** gateway, bot, or bridge (such as a Signal bridge, Matrix puppeting bridge, Telegram/Discord bot, automated alerting system, or custom CRM).

---

## Table of Contents
1. [Capabilities: What This Can and Cannot Do](#1-capabilities-what-this-can-and-cannot-do)
2. [System Protections & Security Implications](#2-system-protections--security-implications)
3. [Build Requirements & Procedures](#3-build-requirements--procedures)
4. [Gateway Route Contract & API Reference](#4-gateway-route-contract--api-reference)
   - [Inbound Webhook (Relay → Gateway)](#inbound-webhook-relay--gateway)
   - [Outbound Send (Gateway → Relay)](#outbound-send-gateway--relay)
   - [Outbound Tapback Reactions (Gateway → Relay)](#outbound-tapback-reactions-gateway--relay)
   - [Diagnostics & Management Endpoints](#diagnostics--management-endpoints)
5. [Networking Requirements & Topologies](#5-networking-requirements--topologies)
6. [Daemon Deployment with launchd](#6-daemon-deployment-with-launchd)
7. [Testing on Newer macOS Versions](#7-testing-on-newer-macos-versions)

---

## 1. Capabilities: What This Can and Cannot Do

### What It CAN Do
- **Headless Native Bridge:** Runs 24/7 as a background daemon (`launchd`). The macOS `Messages.app` GUI does **not** need to be open or running.
- **Direct Framework Integration:** Loads macOS private frameworks at runtime (`IMCore.framework`, `IMFoundation.framework`, `IMSharedUtilities.framework`) and communicates with `imagent` over Mach XPC.
- **Outbound Message Sending (`POST /send`):**
  - Plain text messages.
  - Multi-line messages with Unicode/emojis.
  - Media attachments (photos, videos, audio clips, PDFs, arbitrary documents) via base64 payloads.
  - Combined text + attachment messages (pictures with captions).
- **Outbound Tapback Reactions (`POST /react`):**
  - Sends all standard iMessage Tapbacks: **Love**, **Like**, **Dislike**, **Laugh**, **Emphasize**, and **Question**.
  - Supports removal of existing Tapbacks.
  - Automatic recipient and chat resolution from message GUIDs via SQLite `chat.db` queries.
  - Generates backward-compatibility fallback strings for non-iMessage recipients (e.g. `Loved “...”`).
- **Real-Time Inbound Webhooks (`POST /receive-imessage`) with Persistent Retry Queue:**
  - Pushes incoming messages and media to your gateway listener in real-time.
  - Dual observation architecture: combines `IMChat` notification center events with a high-frequency SQLite WAL observer on `~/Library/Messages/chat.db` for 100% capture reliability.
  - **Persistent Outbox & Backoff Retry:** Tracks `last_delivered_rowid` in `~/.crapple_relay_state.json`. If the gateway or VPS is down or undergoing an outage, messages are never dropped; they are queued and retried automatically in strict FIFO order with exponential backoff (3s to 30s) until HTTP 200/2xx confirmation is received.
  - Automatic base64 encoding and MIME detection of incoming media attachments.
- **Remote Daemon Restart (`POST /restart`):**
  - Allows the remote gateway or administrator to request a clean service restart over HTTP.
  - Returns HTTP 200 JSON, flushes the socket, and triggers a clean process restart managed by `launchd`'s `KeepAlive`.
- **Security & Logging:**
  - Enforces Bearer token authentication on all inbound REST endpoints.
  - Native system logging via Apple Unified Logging (`os_log`) and POSIX `syslog(3)` without creating disk log clutter.

### What It CANNOT Do
- **Cannot Run on Linux or Windows:** Apple's iMessage protocol relies on proprietary Apple Push Notification service (APNs), hardware-backed keys, and the Identity Services (`identityservicesd`) daemon. It **must** execute on a physical Mac or macOS VM running macOS 12 or later.
- **Cannot Run in a Pre-Login / Locked FileVault State:** The daemon requires an unlocked user session because macOS encrypts the user Keychain and `~/Library/Messages/chat.db` at rest until the user logs into macOS.
- **Cannot Bypass Apple ID / Carrier Requirements:** 
  - To send/receive iMessages, an active Apple ID must be logged into iMessage on the Mac.
  - To send/receive green-bubble SMS messages, an iPhone on the same Apple ID must have **Text Message Forwarding** enabled for this Mac.
- **Cannot Edit or Unsend Messages:** Message editing and unsending are features introduced in iOS 16 / macOS 13 (Ventura). The relay does not send edits or retractions on any version. On macOS 13+ it does report them, if they happened before the message was delivered to the webhook (`is_edited`, `is_retracted`).

---

## 2. System Protections & Security Implications

To interact with private Apple messaging frameworks and access the SQLite message database, macOS system protections must be configured accordingly.

### 1. System Integrity Protection (SIP) & Apple Mobile File Integrity (AMFI)
Apple restricts private entitlements (such as `com.apple.private.imcore.imstatusagent`) to first-party binaries signed by Apple. An ad-hoc or self-signed binary attempting to claim these entitlements will be terminated by the kernel (`AMFI`) unless protections are adjusted.

- **Requirement on macOS 12:** SIP disabled (`csrutil disable` in Recovery Mode), or AMFI told to permit ad-hoc private entitlements (boot argument `amfi_get_out_of_my_way=1`).
- **Requirement on macOS 13 and later:** **both** of them. This applies above all to Apple Silicon:
  1. *Apple Silicon only:* start up in Recovery, open **Startup Security Utility**, and choose **Reduced Security**.
  2. In Recovery's Terminal, run `csrutil disable`.
  3. Restart into macOS, then run:
     ```bash
     sudo nvram boot-args="amfi_get_out_of_my_way=1"
     ```
     This replaces any existing `boot-args`; check them first with `nvram boot-args`.
  4. Restart again.

  If the relay exits at once with `Killed: 9`, AMFI is still rejecting its entitlements.
- **Security Implications:**
  - Disabling SIP permits processes with root or user privileges to modify protected system files and load unsigned kernel extensions.
  - Relaxing AMFI allows any local binary to claim privileged private entitlements.
  - **Mitigation:** Run the daemon on a dedicated Mac or isolated virtual machine. Do not expose the HTTP port to the public internet; bind strictly to `localhost` or an encrypted private overlay network (Tailscale/WireGuard), and use a strong Bearer token.

### 2. Transparency, Consent, and Control (TCC / Full Disk Access)
macOS sandbox rules protect user message history stored at `~/Library/Messages/chat.db`.

- **Requirement:** 
  - The compiled binary (`imessage-relay`) or the parent execution context (e.g., Terminal or launchd wrapper) must be granted **Full Disk Access** under:
    - macOS 13+: `System Settings` → `Privacy & Security` → `Full Disk Access`
    - macOS 12: `System Preferences` → `Security & Privacy` → `Privacy` → `Full Disk Access`
  - Rebuilding changes the ad-hoc signature, so macOS may ask for the grant again. Remove and re-add the binary if access stops working after a build.
  - Until access is granted the relay logs an error and waits. It then starts from the newest message rather than replaying your history.
- **Security Implications:**
  - Any binary with Full Disk Access can read all user databases (Mail, Safari history, Messages, Calendar).

### 3. Local Network Privacy (macOS 15+)
macOS 15 (Sequoia) asks before a program may contact other devices on the local network. If webhooks to a LAN gateway fail with "No route to host" or time out, allow the relay (or your terminal) under `System Settings` → `Privacy & Security` → `Local Network`. A gateway on `127.0.0.1` is not affected.

---

## 3. Build Requirements & Procedures

### Prerequisites
- macOS 12 (Monterey) through 26 (Tahoe) on Intel (`x86_64`) or Apple Silicon (`arm64`).
- Xcode Command Line Tools installed:
  ```bash
  xcode-select --install
  ```

### Entitlements File (`entitlements.plist`)
The binary requires private entitlements to connect to `imagent`:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.private.imcore.imessage</key>
    <true/>
    <key>com.apple.imagent</key>
    <true/>
    <key>com.apple.private.imcore.imchat</key>
    <true/>
    <key>com.apple.private.imcore.spi.database-access</key>
    <true/>
    <key>com.apple.private.imcore.imdpersistence.database-access</key>
    <true/>
    <key>com.apple.private.imcore.imtranscoderagent</key>
    <true/>
    <key>com.apple.security.network.client</key>
    <true/>
    <key>com.apple.security.network.server</key>
    <true/>
    <key>com.apple.private.tcc.allow</key>
    <array>
        <string>kTCCServiceAddressBook</string>
        <string>kTCCServiceSystemPolicyAllFiles</string>
    </array>
</dict>
</plist>
```

### Build Script (`build.sh`)
Compile and sign the binary using the provided build script:
```bash
./build.sh
```

Under the hood, this executes:
```bash
# 1. Compile. IMCore and friends are loaded with dlopen() at runtime, so no
#    private framework stubs are needed from the SDK.
clang -fobjc-arc \
      -fno-modules \
      -O2 \
      -Wall \
      -Wno-deprecated-declarations \
      -mmacosx-version-min=12.0 \
      -framework Foundation \
      -lsqlite3 \
      -I. \
      Sources/*.m \
      Sources/*.c \
      main.m \
      -o imessage-relay

# 2. Ad-hoc codesign with private entitlements
codesign -s - --force --entitlements entitlements.plist imessage-relay
```

---

## 4. Gateway Route Contract & API Reference

All requests between the gateway and the relay daemon use **JSON** and are authenticated via HTTP Bearer token.

### Authentication Header
```http
Authorization: Bearer <YOUR_AUTH_TOKEN>
Content-Type: application/json
```

---

### Inbound Webhook (Relay → Gateway)
When an external contact sends an iMessage or SMS to the Mac, the relay daemon immediately dispatches an HTTP POST request to the configured gateway webhook URL.

- **Method:** `POST`
- **Default URL:** `http://<GATEWAY_HOST>:<PORT>/receive-imessage`
- **Payload Schema:**

  **1-on-1 Message:**
  ```json
  {
    "sender": "+15551234567",
    "group_chat_id": "",
    "correspondent": "+15551234567",
    "from": "+15551234567",
    "participant": "+15551234567",
    "participants": [
      "+15551234567"
    ],
    "is_group": false,
    "chat_identifier": "+15551234567",
    "chat_guid": "iMessage;-;+15551234567",
    "group_name": "",
    "message": "Hello from external contact!",
    "attachment_base64": "",
    "attachment_mime": "",
    "attachment_name": ""
  }
  ```

  **Group Chat Message:**
  ```json
  {
    "sender": "chat123456789012345678",
    "group_chat_id": "chat123456789012345678",
    "correspondent": "friend@example.com",
    "from": "friend@example.com",
    "participant": "friend@example.com",
    "participants": [
      "+15555550101",
      "+15555550102",
      "friend@example.com",
      "+15555550103"
    ],
    "is_group": true,
    "chat_identifier": "chat123456789012345678",
    "chat_guid": "iMessage;+;chat123456789012345678",
    "group_name": "Weekend Plans",
    "message": "See you all on Saturday!",
    "attachment_base64": "",
    "attachment_mime": "",
    "attachment_name": ""
  }
  ```

- **Field Definitions:**
  | Field | Type | Description |
  |---|---|---|
  | `sender` | string | Conversation routing identifier. For 1-on-1 chats, this is the remote sender handle (`+1...` or email). For group chats, this is the group ID (`chat...`), routing directly into the group conversation and ensuring replies target the group without requiring artificial prefixes. |
  | `group_chat_id` | string | Canonical group ID (`chat...`) for multi-party chats, or empty string `""` for 1-on-1 chats. |
  | `correspondent` | string | The individual author/contact handle who sent the message within the chat. |
  | `from` | string | Alias for `correspondent`. |
  | `participant` | string | Alias for `correspondent`. |
  | `participants` | array | Array of all member handles in the conversation roster, including contacts who have not yet spoken in the thread. |
  | `is_group` | boolean | Explicit boolean flag: `true` for group chats, `false` for direct 1-on-1 chats. |
  | `chat_identifier` | string | Canonical conversation identifier (`chat...` or phone/email). |
  | `chat_guid` | string | IMCore chat GUID (`iMessage;+;chat...` for groups, `iMessage;-;...` for 1-on-1). The prefix can also be `SMS`, `RCS`, or, on macOS 26, `any`. |
  | `group_name` | string | Display name of the group if set, or `""` if unnamed. |
  | `message` | string | Plain-text body. If the message contains only media, this will be an empty string `""` (`\uFFFC` placeholders are automatically stripped). |
  | `attachment_base64` | string | Base64-encoded binary string if media is present, or `""` if text-only. |
  | `attachment_mime` | string | MIME type (e.g. `image/jpeg`, `image/png`, `video/mp4`, `video/quicktime`). |
  | `attachment_name` | string | Original filename (e.g. `photo.jpg`, `IMG_1234.mov`). |

  These fields are present **only when they apply**. Ordinary messages carry exactly the fields above.

  | Field | Type | Description |
  |---|---|---|
  | `associated_message_type` | integer | The message refers to another one, e.g. `2000`–`2005` for Tapbacks and `3000`–`3005` for their removal. |
  | `associated_message_guid` | string | GUID of that other message (e.g. `p:0/E2B0...`). |
  | `is_edited` | boolean | `true` if the message had been edited when it was delivered (macOS 13+). |
  | `is_retracted` | boolean | `true` if the message had been unsent when it was delivered (macOS 13+). |
- **Expected Gateway Response:** HTTP `200 OK`.

---

### Outbound Send (Gateway → Relay)
Dispatches an outbound text message or media attachment to a contact.

- **Method:** `POST`
- **URL:** `http://<RELAY_HOST>:<PORT>/send` (or `/api/send`)
- **Accepted Request Keys (Supports standard and webhook-mirror keys):**
  - **Recipient:** `"recipient"`, `"to"`, `"sender"`, or `"destination"`.
  - **Chat GUID:** `"chat_guid"` or `"chat_identifier"` (optional alternative to recipient).
  - **Text Body:** `"text"`, `"body"`, `"message"`, or `"content"`.
  - **Attachment:** `"base64_data"`, `"attachment_base64"`, or `"data"`.
  - **MIME Type:** `"mime_type"` or `"attachment_mime"`.
  - **Filename:** `"filename"` or `"attachment_name"`.

#### Example 1: Send Text Message
```bash
curl -X POST http://<RELAY_HOST>:5569/send \
     -H "Authorization: Bearer <TOKEN>" \
     -H "Content-Type: application/json" \
     -d '{
       "recipient": "+15551234567",
       "message": "Hello from gateway!"
     }'
```

#### Example 2: Send Image or Video with Caption
```bash
curl -X POST http://<RELAY_HOST>:5569/send \
     -H "Authorization: Bearer <TOKEN>" \
     -H "Content-Type: application/json" \
     -d '{
       "recipient": "+15551234567",
       "message": "Check out this image!",
       "filename": "photo.jpg",
       "mime_type": "image/jpeg",
       "base64_data": "/9j/4AAQSkZJRgABAQEASABIAAD..."
     }'
```

#### Success Response (`200 OK`)
```json
{
  "status": "success",
  "message_guid": "E2B0D71A-8B22-4C22-BE9D-D4D70FF0A734",
  "recipient": "+15551234567",
  "chat_identifier": "+15551234567",
  "chat_guid": "iMessage;-;+15551234567",
  "timestamp": 1792174821.018,
  "transfer_guid": "7AD5E400-3170-4E38-9605-CD4E0410178B"
}
```

---

### Outbound Tapback Reactions (Gateway → Relay)
Sends a reaction to an existing message or removes a previously sent reaction.

- **Method:** `POST`
- **URL:** `http://<RELAY_HOST>:<PORT>/react` (or `/api/react`)
- **Payload Schema:**
  ```json
  {
    "original_message_guid": "E2B0D71A-8B22-4C22-BE9D-D4D70FF0A734",
    "tapback_type": "Love",
    "recipient": "+15551234567"
  }
  ```
- **Field Definitions:**
  | Field | Type | Required | Description |
  |---|---|---|---|
  | `original_message_guid` | string | **Yes** | GUID of target message (accepts raw UUID `"E2B0..."` or part GUID `"p:0/E2B0..."`). |
  | `tapback_type` | string / integer | **Yes** | Case-insensitive reaction name or integer code (see table below). |
  | `recipient` | string | Optional | Destination handle. If omitted, the daemon automatically looks up the recipient in `chat.db`. |
  | `remove` | boolean | Optional | Set to `true` to remove an existing reaction. |

#### Supported Tapback Types
| String Value (Case-Insensitive) | Add Code | Remove Code / String |
|---|---|---|
| `"Love"`, `"Heart"`, `"Loved"` | `2000` | `3000` / `"Remove Love"` |
| `"Like"`, `"ThumbsUp"`, `"Liked"` | `2001` | `3001` / `"Remove Like"` |
| `"Dislike"`, `"ThumbsDown"`, `"Disliked"` | `2002` | `3002` / `"Remove Dislike"` |
| `"Laugh"`, `"Haha"`, `"Laughed"` | `2003` | `3003` / `"Remove Laugh"` |
| `"Emphasize"`, `"Exclamation"`, `"!"` | `2004` | `3004` / `"Remove Emphasize"` |
| `"Question"`, `"QuestionMark"`, `"?"` | `2005` | `3005` / `"Remove Question"` |

#### Success Response (`200 OK`)
```json
{
  "status": "success",
  "message_guid": "00980C3A-6D40-4457-B304-52C58C462082",
  "original_message_guid": "E2B0D71A-8B22-4C22-BE9D-D4D70FF0A734",
  "associated_message_guid": "p:0/E2B0D71A-8B22-4C22-BE9D-D4D70FF0A734",
  "tapback_type": "Love",
  "tapback_code": 2000,
  "is_removal": 0,
  "recipient": "+15551234567",
  "backward_compatibility_text": "Loved “Hello from gateway!”",
  "timestamp": 1792174821.018
}
```

`message_guid` can be `null` on macOS 13+ when the reaction goes through IMCore's own acknowledgment method, which does not always report one.

---

### Diagnostics & Management Endpoints

| Method | Endpoint | Description |
|---|---|---|
| `GET` / `POST` | `/status`, `/ping` | Returns daemon health, ping status, relay version (`v0.3.0-<commit>`), macOS version, active Apple ID / iMessage account status, delivery queue status, listener IDs. |
| `GET` | `/chats` | Returns all known chat conversations, identifiers, and participants. |
| `GET` | `/accounts` | Lists registered accounts (iMessage and SMS) and connection state. |
| `GET` | `/help` | Lists available endpoints, service metadata, and relay version. |
| `POST` / `GET` | `/restart`, `/api/restart` | Requests a graceful restart of the daemon process; `launchd` immediately respawns it. |
| `POST`| `/retry-webhook` | Drains pending retry queue with backoff reset; if queue is empty, replays the newest incoming message from `chat.db`. Optionally accepts `{"since_rowid": N}` to rewind cursor. |
| `POST`| `/test-webhook` | Dispatches a synthetic test payload to verify gateway connectivity. |

#### Example: Daemon Status / Ping (`GET /status` or `GET /ping`)
```json
{
  "status": "online",
  "ping": "pong",
  "daemon_name": "crapple-relay",
  "version": "v0.3.0-ed5e6447",
  "relay_version": "v0.3.0-ed5e6447",
  "Relay version": "v0.3.0-ed5e6447",
  "os_version": "macOS 12.7.6 (Build 21H1320)",
  "commit": "ed5e6447fd9db80dd4d9e0583c2bfd641928abd6",
  "git_commit": "ed5e6447fd9db80dd4d9e0583c2bfd641928abd6",
  "message": "Relay is online. Relay version: v0.3.0-ed5e6447 (macOS 12.7.6 (Build 21H1320))",
  "incoming_observer_active": true,
  "delivery_queue": {
    "last_delivered_rowid": 43,
    "pending_count": 0,
    "consecutive_failures": 0,
    "in_flight": false,
    "next_retry_in_seconds": 0,
    "state_file": "/Users/you/.crapple_relay_state.json"
  },
  "daemon_connected": true,
  "listener_id": "crapple-relay-listener",
  "security": {
    "bound_host": "127.0.0.1",
    "incoming_port": 5569,
    "auth_type": "Bearer Token"
  },
  "outgoing_webhook": {
    "url": "http://127.0.0.1:5569/receive-imessage",
    "default_port": 5569,
    "auth_configured": 1
  },
  "imessage_account": {
    "login": "E:user@example.com",
    "service": "iMessage",
    "connected": true,
    "uniqueID": "00000000-0000-0000-0000-000000000000"
  },
  "active_accounts_count": 2,
  "total_chats": 6
}
```

#### Remote Restart Request (`POST /restart`)
```bash
curl -X POST -H "Authorization: Bearer <TOKEN>" \
     http://127.0.0.1:5569/restart
```
**Response:**
```json
{
  "status": "restarting",
  "message": "Relay daemon is restarting cleanly via launchd KeepAlive...",
  "version": "v0.3.0-ed5e6447",
  "relay_version": "v0.3.0-ed5e6447",
  "commit": "ed5e6447fd9db80dd4d9e0583c2bfd641928abd6",
  "timestamp": "2026-10-21T07:02:16-05:00"
}
```
The server sends HTTP 200, cleanly flushes and closes the client connection, and calls `exit(0)`. Because the service is managed by `launchd` with `<key>KeepAlive</key><true/>`, macOS immediately restarts the daemon.

---

## 5. Networking Requirements & Topologies

The daemon is network-agnostic. It can bind to any IPv4 address using `--host <IP>` or the `RELAY_HOST` environment variable. Without either, it uses a Tailscale address (`100.64.0.0/10`) if the Mac has one, otherwise `127.0.0.1`. Other private networks, such as Nebula or WireGuard on `10.x`, need an explicit setting.

### Topology Options

#### Option A: Single-Node / Localhost (Same Mac)
If your gateway (e.g. Signal bridge, Matrix puppeting daemon, Python script, or Node.js server) runs on the same physical Mac as the relay:
- **Relay Configuration:**
  - Bind to loopback: `--host 127.0.0.1 --port 5569`
  - Webhook URL: `http://127.0.0.1:<GATEWAY_PORT>/receive-imessage`
- **Security:** Complete network isolation. No external ports are exposed.

#### Option B: Tailscale / WireGuard Private Mesh (Multi-Node)
If your gateway runs on a remote server or VPS:
- Install [Tailscale](https://tailscale.com) or WireGuard on both the Mac and the gateway server.
- The Mac receives an encrypted mesh IP (e.g. `100.x.y.z`).
- **Relay Configuration:**
  - Bind to Tailscale IP: `--host 100.x.y.z --port 5569`
  - Webhook URL: `http://100.a.b.c:<GATEWAY_PORT>/receive-imessage`
- **Security:** End-to-end encrypted wire traffic over NAT traversal; no public router port forwarding required.

#### Option C: Reverse Proxy with TLS (Nginx / Caddy / Cloudflare Tunnel)
If exposing across environments:
- Place the relay behind a local reverse proxy handling TLS termination and mutual TLS (mTLS).
- Keep the relay bound to `127.0.0.1`.

---

## 6. Daemon Deployment with launchd

On macOS, background daemons that require access to the user's Keychain and `chat.db` should be deployed as a **LaunchAgent** in `~/Library/LaunchAgents/`.

### LaunchAgent Configuration (`com.crapple.imessage-relay.plist`)
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.crapple.imessage-relay</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/local/bin/imessage-relay</string>
        <string>--port</string>
        <string>5569</string>
    </array>
    <key>WorkingDirectory</key>
    <string>/usr/local/var/imessage-relay</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>RELAY_AUTH_TOKEN</key>
        <string>your-secure-token-here</string>
        <key>WEBHOOK_URL</key>
        <string>http://127.0.0.1:5569/receive-imessage</string>
        <key>WEBHOOK_AUTH_TOKEN</key>
        <string>your-secure-token-here</string>
    </dict>
</dict>
</plist>
```

### Installation Commands
```bash
# 1. Copy plist to LaunchAgents
cp com.crapple.imessage-relay.plist ~/Library/LaunchAgents/

# 2. Edit the copy: set RELAY_AUTH_TOKEN, WEBHOOK_URL and WEBHOOK_AUTH_TOKEN.
#    The relay refuses to start without RELAY_AUTH_TOKEN.

# 3. Load and start service
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.crapple.imessage-relay.plist
#    Legacy equivalent:
#    launchctl load -w ~/Library/LaunchAgents/com.crapple.imessage-relay.plist

# 4. Verify running status
launchctl list | grep imessage-relay
```

### Unloading / Stopping
```bash
launchctl bootout gui/$(id -u)/com.crapple.imessage-relay
# Legacy equivalent:
# launchctl unload ~/Library/LaunchAgents/com.crapple.imessage-relay.plist
```

### Viewing Logs
The daemon logs directly to macOS Unified Logging and POSIX syslog. View logs in real-time without creating disk clutter:
```bash
/usr/bin/log stream --predicate 'process == "imessage-relay"'
```
Or filter specifically for daemon events:
```bash
/usr/bin/log stream --predicate 'subsystem == "com.crapple.imessage-relay"'
```

---

## 7. Testing on Newer macOS Versions

If you have a Mac on macOS 13 or later, a diagnostic report from it is the most useful thing you can contribute. Set up SIP, AMFI and Full Disk Access as described in [section 2](#2-system-protections--security-implications), then run:

```bash
./build.sh && ./imessage-relay --probe > probe.json
```

`--probe` (or `--diagnose`) finishes within about 25 seconds and exits with status `0`. It sends no messages, starts no HTTP server, and does not touch `~/.crapple_relay_state.json`. It reports:

| Section | Contents |
|---|---|
| `os_version`, `arch` | macOS version and build, `arm64` or `x86_64` |
| `imcore` | Whether each private framework loaded, and which classes, symbols and selectors exist |
| `chat_db` | Whether the database is readable, the `message` table's columns, and how many recent rows decoded |
| `daemon` | Whether `imagent` accepted the connection, and the account services found (e.g. `iMessage`, `SMS`, `RCS`) |

The report contains counts and lengths only: no message text, phone numbers, email addresses, or account IDs. Still, look through `probe.json` before you share it.

Reading the result:
- **No report and `Killed: 9`:** AMFI rejected the entitlements. Check `csrutil status` and `nvram boot-args`.
- **`chat_db.readable` is `false`:** grant Full Disk Access to the terminal you ran it from.
- **`daemon.status` is `timed_out` or `not_connected`:** `imagent` refused the connection. Incoming messages can still work, since they are read from `chat.db`; `/send` and `/react` cannot.
- **A selector is `false`:** this matters only if every alternative for the same job is `false` too.
