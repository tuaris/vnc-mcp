# Agent Protocol Specification

Version: 1.1 (v0.3.0)

## Overview

The VNC MCP Server communicates with a remote agent (the "helper") over a
persistent TCP connection using a simple newline-delimited JSON protocol.
The agent runs on the target machine and provides native OS API access that
the MCP server cannot obtain through VNC alone.

This document specifies the wire protocol, authentication handshake, and
all supported commands with their request/response formats.

## Transport

- **Protocol:** TCP
- **Default port:** 9800
- **Framing:** Newline-delimited JSON (each message is a single line
  terminated by `\n`)
- **Encoding:** UTF-8
- **Connection model:** Persistent — multiple request/response pairs per
  connection. The MCP server reuses the connection across tool calls.
- **Concurrency:** Legacy connections (protocol 1 or protocol 2 without the
  multiplexing features) serialize requests with a mutex and the agent
  processes one request at a time per connection. Protocol 2 connections
  whose validated capabilities advertise `request_ids` and
  `concurrent_requests` multiplex up to 16 in-flight id-carrying requests on
  one stream with out-of-order replies matched by id.
- **Max request size:** 16 MiB per LF-delimited frame (WinMCP agent
  `MAX_REQUEST_BYTES` limit, raw bytes including LF)
- **Max response size:** 32 MiB accepted by the MCP server helper transport;
  per-command advertised limits (for example `rdp_network_detail` `body_max`)
  are lower

## Authentication

Authentication is **optional** and uses VNC DES challenge-response
(RFC 6143 Section 7.2.2). It occurs immediately after TCP connection,
before any JSON messages.

### Handshake

```
Agent                           MCP Server
  |                                 |
  |--- 16-byte challenge --------->|
  |                                 |  (DES-encrypt challenge with password)
  |<-- 16-byte response -----------|
  |                                 |
  |--- 4-byte result (BE u32) ---->|
  |    0x00000000 = OK              |
  |    0x00000001 = Failed          |
```

The password is sourced from:
- **Agent side:** VNC server registry key (TightVNC, RealVNC, TigerVNC)
  or a plaintext password file (`-password-file` flag)
- **MCP server side:** `password_file` field in the endpoint configuration

If no password is configured on the agent, authentication is skipped
entirely — the connection proceeds directly to the JSON command phase.

### DES Key Convention

VNC DES uses LSB-first bit ordering (the d3des convention). The password
is truncated or zero-padded to exactly 8 bytes. No bit reversal is
applied — the raw password bytes are used as the DES key.

## Request Format

Every request is a JSON object with a `"command"` field:

```json
{"command": "command_name", ...parameters}
```

### Protocol 2 request ids and concurrent requests

A protocol 2 agent advertises `request_ids` and `concurrent_requests` in the
capabilities `features` array. The MCP server enables its multiplexed helper
transport only after validating a protocol 2 capabilities response that
contains both features on the live stream generation; other agents keep the
legacy serialized transport with no `id` fields.

```json
{"id":7,"command":"cursor_position"}
{"id":8,"command":"run_command","cmd":"dir"}
```

- A multiplexed request carries a positive signed 32-bit integer `"id"`
  (`1..2147483647`) unique among in-flight requests on that connection; the
  server issues ids incrementally and waits when 16 pending requests are
  already in flight. An id is never reused on a multiplexed stream; when the
  id space is exhausted the stream is retired and a reconnect renegotiates.
- Requests with `"id"` execute concurrently and replies may arrive out of
  order. Every reply, including errors, echoes the id as the first field:
  `{"id":7,"status":"ok","data":{...}}`. The server strips the echoed id and
  passes the remaining object to existing reply handling unchanged.
- The echoed id/envelope is validated before resolving a pending slot: the id
  must be a strict JSON positive integer with no leading zero, unique among
  top-level fields, and the reply must contain a string `status` field.
  Malformed ids (such as `01`), duplicate top-level `id` fields, malformed
  JSON, or missing ids drop the multiplexed stream and fail pending requests
  (a completed complete-line reply over the 32 MiB cap attributes
  `ResponseTooLarge` to its parsed id when possible; other waiters fail
  ambiguously).
- Responses are written under a per-connection send lock so concurrent
  frames never interleave. The owning call's cancellation and deadline remain
  in force until the first byte is successfully written; a cancellation or
  expiry while backpressured before that first byte returns without sending
  anything. Once the first byte is written, completing the id
  prefix/body/newline uses a fixed 30-second transport write budget
  independent of that call's cancellation or deadline so a partial frame can
  never be left on the shared stream; if the frame still cannot be completed,
  the stream is retired. If the MCP call times out while such a started frame
  is still being completed, MCP reports an unknown-delivery warning
  immediately (the request may still reach the target; verify before
  retrying) rather than discarding the worker outcome behind a generic
  timeout. Response lines are scanned incrementally as bytes arrive so a
  large fragmented reply is read in linear time, and the 32 MiB line cap
  counts raw bytes before LF consistently whether the terminator is `\n` or
  segmented `\r\n`. Consuming a large reply releases exceptional receive
  buffer capacity back to a modest reusable size while preserving any small
  trailing partial frame.
- Per-request timeout or cancellation retires only that pending id after a
  frame has been sent; other concurrent requests keep the shared socket. A
  late reply for a retired id is discarded. When the agent advertises the
  protocol 2 `cancel` feature, the server sends a best-effort one-way
  `{"cancel":<id>}` frame after retiring the id (bounded writer wait; a
  partial cancel write retires the stream to preserve framing); agents without
  the feature receive no cancel frame and may still finish an orphaned command.
  The server ignores any late response for the retired id.
- On any terminal reader failure (missing/malformed id, malformed envelope,
  oversized line, read error/EOF) the socket is shut down immediately so the
  peer observes EOF, pending waiters are woken, and the final descriptor close
  remains reference-counted with the multiplex session.
- Duplicate in-flight ids are rejected by the agent (closing the connection
  after an error); excess in-flight requests, out-of-memory, worker budget,
  and worker spawn failures return id-echoed errors.

### Protocol 2 extension summary

- **Command cancellation:** advertised by the agent's `cancel` feature; the
  server emits the one-way `{"cancel":<id>}` frame for retired timed-out or
  cancelled multiplexed requests, and the agent applies cooperative
  cancellation where implemented (see the WinMCP agent protocol for supported
  commands and error shapes). Protocol 1 and featureless protocol 2 agents
  receive no cancel frames.
- **Asynchronous notifications:** agents that advertise `notifications` emit
  connection-scoped `desktop.event.v1` lines for `subscribe_events`
  subscriptions; two-way helper connections route these off the reader thread.
  Runtime resource subscriptions are documented in the README and the desktop
  resource model.
- **Binary raw frames:** agents that advertise feature `binary_channel` and
  native capability `raw_frame` accept a dedicated authenticated binary
  channel (`{"command":"binary_channel","version":1}` handshake then 16-byte
  `WBM1` framed `capture_raw` requests returning RGB888 frames). VncMcp uses it
  for `vnc_probe`, `vnc_grid`, `vnc_calibrate`, `vnc_capture_burst` and
  agent-confirmed click confirmation capture with RFB or legacy agent
  screenshot fallback; the full wire format is in the WinMCP agent protocol
  specification.
- **Capture stream:** agents that advertise feature `stream` (with
  `binary_channel` and native `raw_frame`) accept `stream_start`,
  `stream_get`, and `stream_stop` binary-channel commands. One bounded
  latest-frame worker captures raw RGB888 frames at the requested fps
  (drop-oldest single-frame cache) and returns type 4 stream frames carrying a
  24-byte width/height/format/sequence/timestamp header; VncMcp
  `vnc_capture_burst` consumes this stream on agent endpoints and falls back
  to per-tick capture when the feature is absent or start is rejected.
- **Indexed multi-monitor capture:** protocol 2 agents that advertise native
  `multi_monitor` accept `screenshot` with a zero-based `monitor` index
  matching the `screen_info` monitors array. VncMcp gates the indexed request
  on validated protocol 2 + `multi_monitor` capabilities for
  `desktop://{endpoint}/monitor/{n}/screenshot` and falls back to the legacy
  virtual-desktop region crop for protocol 1, no-capabilities legacy, or
  capability-absent agents. VNC-only and fallback endpoints serve the same
  resource from the RFB framebuffer using `ExtendedDesktopSize` screen
  rectangles (implicit whole-framebuffer monitor 0 when the server sends no
  layout), and `vnc_screen_info` reports the RFB layout on those endpoints.
- **Virtual desktop stitching:** protocol 2 agents that advertise native
  `virtual_desktop` accept strict `virtual_desktop:1` on full-desktop JSON
  `screenshot` and binary `capture_raw` requests (never combined with
  `monitor` or `window_id`), report actual width/height plus
  `virtual_desktop:true`, `origin_x` and `origin_y` in JSON replies, and
  include union bounds in `screen_info.data.virtual_desktop`. VncMcp requests
  the stitched capture for full-desktop screenshots/resources, annotated
  probe/grid/calibrate/burst frames and click confirmation when advertised,
  keeps legacy primary requests for older agents, reports the origin in
  screenshot metadata, uses the union bounds for calibration dimensions,
  skips the primary-only capture stream for virtual-desktop bursts, and
  translates framebuffer pointer image coordinates by the virtual-desktop
  origin for agent input (RFB fallback keeps framebuffer coordinates;
  advertised but missing/malformed bounds fail closed).

## Response Format

Every response is a JSON object with a `"status"` field:

**Success:**
```json
{"status": "ok", "data": { ...result }}
```

**Error:**
```json
{"status": "error", "message": "Human-readable error description"}
```

---

## Capability negotiation

Before the first non-capability command for an endpoint, the MCP server
sends a capability probe requesting protocol 2:

```json
{"command":"capabilities","protocol":2}
```

The response is parsed and validated, including the legacy `version`,
`protocol`, `native`, `commands` fields and, for protocol 2, the extended
fields (`protocol_min`, `auth_modes`, `features`, `session`, `integrity`,
`monitors`, `monitors_complete`, `dpi`, `dpi_known`, and `command_families`).
The protocol 2 session object requires an id (`-1` or non-negative), a WTS
session state enum (`active`, `connected`, `connect_query`, `shadow`,
`disconnected`, `idle`, `listen`, `reset`, `down`, `init`, `unknown`),
`interactive` boolean, and an explicit lock enum (`locked`, `unlocked`,
`unknown`). The validated response is cached per endpoint. An explicit
`Unknown command: capabilities` error is cached as unsupported for older
agents; malformed or rejected responses are not trusted or cached. Minimal
protocol 1 responses without `commands` or `native` lists continue without
gating; when a legacy protocol 1 response includes either list, it gates the
same way. Capability entries are bound to the helper stream generation and
re-probed after reconnect before gating. Each gated command dispatch also
verifies the live stream generation again under the helper transaction lock
before writing the target; if the connection changed or went stale, the
server releases the transaction, renegotiates capabilities within the same
deadline, re-evaluates gating, and only then writes the target command. A
target whose delivery is uncertain is never replayed. Capability probes are
serialized per endpoint connection, not across unrelated endpoints. The
composite resource performs one fresh protocol 2 probe per read within its
resource deadline so displayed session/monitor state stays current; if the
connection changes mid-read, fields from the stale generation are marked
unavailable (`{"error":"stale generation"}`) and `generation_stale:true` is
set instead of mixing snapshots.

When a valid response is available, advertised support gates requests:
commands absent from `commands` fail with a clear unsupported error (or fall
back to RFB for agent-first tools), and native capabilities gate
`screenshot`, `ocr_region`, and cursor composition. The composite
`desktop://{endpoint}` resource requests protocol 2 capabilities and exposes
the negotiated snapshot (including session lock state, integrity, monitor
layout, DPI, and command families) alongside the live desktop fields.

Transport failures during the capability probe are reported as probe-phase
pre-send failures for the requested command (the target command was not sent
and remains eligible for RFB fallback where configured); ambiguous-delivery
handling applies only after the target command itself may have been written.
An invalid capability response is not cached: an ungated compatibility
fallback may proceed only on the same stream generation that returned it,
and a replacement stream must renegotiate first. On a legacy connection a
soft probe read timeout retires the stream and renegotiates on the next
generation; on a multiplexed stream it retires only the pending probe id so
other in-flight calls keep the shared socket, and the next call re-probes
when the cache entry is missing or stale. If negotiation does not complete
within the bounded attempts and original deadline, the target is reported
unsent as a pre-send failure.

## Commands

### Cursor & Input

#### cursor_position

Get the current mouse cursor position.

**Request:**
```json
{"command": "cursor_position"}
```

**Response:**
```json
{"status": "ok", "data": {"x": 500, "y": 300}}
```

#### click_marker

Display a temporary visual marker at the specified coordinates.
The marker is a yellow ring rendered as a transparent overlay window.
It auto-destroys after the specified duration.

**Request:**
```json
{"command": "click_marker", "x": 500, "y": 300, "duration": 2000}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| x | int | yes | | X coordinate |
| y | int | yes | | Y coordinate |
| duration | int | no | 2000 | Display duration in milliseconds |

**Response:**
```json
{"status": "ok", "data": {"x": 500, "y": 300}}
```

---

### Window Management

#### window_list

List all visible top-level windows.

**Request:**
```json
{"command": "window_list"}
```

**Response:**
```json
{"status": "ok", "data": {"windows": [
  {"title": "Untitled - Notepad", "class": "Notepad",
   "x": 100, "y": 200, "w": 800, "h": 600, "pid": 1234}
]}}
```

#### active_window

Get the currently focused/foreground window.

**Request:**
```json
{"command": "active_window"}
```

**Response:**
```json
{"status": "ok", "data": {"title": "Untitled - Notepad", "class": "Notepad",
  "x": 100, "y": 200, "w": 800, "h": 600, "pid": 1234}}
```

#### set_active_window

Bring a window to the foreground by title, class, or PID.
Uses `AttachThreadInput` to bypass the Windows foreground lock.

**Request:**
```json
{"command": "set_active_window", "title": "Notepad"}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| title | string | no | Window title substring (partial match) |
| class | string | no | Window class name (exact match) |
| pid | int | no | Process ID |

At least one of `title`, `class`, or `pid` must be specified.

**Response:**
```json
{"status": "ok", "data": {"title": "Untitled - Notepad", "class": "Notepad",
  "x": 100, "y": 200, "w": 800, "h": 600, "pid": 1234}}
```

#### manage_window

Minimize, maximize, restore, or close a window.

**Request:**
```json
{"command": "manage_window", "action": "minimize", "title": "Notepad"}
```

| Field | Type | Required | Values |
|-------|------|----------|--------|
| action | string | yes | `minimize`, `maximize`, `restore`, `close` |
| title | string | no | Window title substring |
| class | string | no | Window class name |
| pid | int | no | Process ID |

**Response:**
```json
{"status": "ok", "data": {"action": "minimize",
  "title": "Untitled - Notepad", "class": "Notepad", "pid": 1234}}
```

---

### Clipboard

#### clipboard_get

Read the current Windows clipboard text (CF_UNICODETEXT via Win32 API).

**Request:**
```json
{"command": "clipboard_get"}
```

**Response:**
```json
{"status": "ok", "data": {"text": "clipboard contents"}}
```

#### clipboard_set

Set the Windows clipboard text.

**Request:**
```json
{"command": "clipboard_set", "text": "text to place on clipboard"}
```

**Response:**
```json
{"status": "ok", "data": {"length": 28}}
```

---

### Command Execution

#### run_command

Execute a command via `cmd.exe /c` and return stdout, stderr, and exit
code. Uses `PeekNamedPipe` for non-blocking reads to handle child
processes that inherit pipe handles.

**Request:**
```json
{"command": "run_command", "cmd": "dir C:\\", "timeout": 30000}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| cmd | string | yes | | Command passed to `cmd.exe /c` |
| timeout | int | no | 30000 | Max wait in milliseconds |

**Response:**
```json
{"status": "ok", "data": {
  "stdout": "...", "stderr": "...", "exit_code": 0}}
```

> **JSON string caveat (all commands):** the agent's flat parser decodes the
> common escapes `\" \\ \n \r \t \/` but does NOT decode `\uXXXX`
> sequences — the backslash is dropped and the rest passes through raw
> (e.g. `$h\u00e9llo` becomes the literal text `$hu00e9llo`). Correct
> clients send raw UTF-8 for non-ASCII (the MCP server does); authors of
> other clients should disable ASCII escaping (`ensure_ascii=False` style).
> Emitting `\u00XX` escapes for control characters (< 0x20) is still
> required and correct.

#### powershell_exec

Run a script in the agent-owned persistent PowerShell session
(`powershell.exe -NoProfile -NoLogo -NonInteractive -Command -`, spawned
lazily on first use). State (variables, modules, working directory)
persists across calls. stdout and stderr are merged into one stream,
preserving ordering. End-of-output is synchronized with a sentinel line
carrying `$LASTEXITCODE`.

**Request:**
```json
{"command": "powershell_exec", "script": "Get-Location", "timeout_ms": 60000}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| script | string | yes | | Raw PowerShell; multi-line welcome; no shell quoting involved |
| timeout_ms | int | no | 60000 | Max wait, clamped 1000–600000 |

**Response:**
```json
{"status": "ok", "data": {
  "output": "C:\\\r\n", "exit_code": null,
  "elapsed_ms": 1480, "timed_out": false, "session_restarted": false}}
```

- `exit_code` is `$LASTEXITCODE` captured at end of script. PowerShell keeps
  it sticky within the session: once any native command has run, later
  pure-cmdlet calls report that same code. It is `null` only before the
  first native command in the session's lifetime.
- `timed_out: true` — the child was killed; it respawns lazily on the next
  call. `output` holds whatever was captured before the deadline.
- `session_restarted: true` — the previous session was dead and a new one
  was spawned for this call; prior state is gone.

-NonInteractive makes interactive prompts (`Read-Host`) fail fast instead
of hanging the session.

#### powershell_reset

Kill and respawn the persistent session (after hangs, poisoned state,
module conflicts).

**Request:** `{"command": "powershell_reset"}`

**Response:** `{"status": "ok", "data": {"restarted": true, "old_pid": 123, "pid": 456}}`

#### powershell_state

Session liveness and statistics.

**Request:** `{"command": "powershell_state"}`

**Response:**
```json
{"status": "ok", "data": {
  "alive": true, "pid": 456, "uptime_ms": 38120,
  "exec_count": 7, "cwd": "C:\\"}}
```

---

### Browser Control

#### browser_eval

Evaluate JavaScript in the machine's Firefox/Bloom browser through the
built-in Marionette remote agent (localhost:2828). The connection attaches
to the browser the user is actually running — real profile, logged-in
sessions, the same window visible over VNC. Each call runs a self-contained
session: connect → `WebDriver:NewSession` → optional
`Marionette:SetContext chrome` → `WebDriver:ExecuteScript` → disconnect.

The browser must run with its remote agent enabled (launch flag
`-marionette`, or pref `marionette.enabled=true`); Bloom dev profiles
default on. Known limitation: the DANE cert-verify path (socket process)
does not fire under Marionette — use interactive launches for TLS/DANE
checks.

**Request:**
```json
{"command": "browser_eval", "script": "return document.title",
 "context": "content", "timeout_ms": 30000, "port": 2828}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| script | string | yes | | JS function body (W3C ExecuteScript semantics) — an explicit `return` yields the value |
| context | string | no | `"content"` | `"content"` = current tab DOM; `"chrome"` = browser-privileged JS (`Services`, `ChromeUtils`) |
| timeout_ms | int | no | 30000 | Clamped 1000–120000 |
| port | int | no | 2828 | Marionette port |

**Response:**
```json
{"status": "ok", "data": {
  "error": null, "value": "Example Domain",
  "context": "content", "elapsed_ms": 142}}
```

On script failure `error` is the Marionette error object
(`{"error": "...", "message": "...", "stacktrace": "..."}`) and `value` is
null; the outer status stays "ok" (the transport worked).

---

### Screen

#### screen_info

Get display resolution, DPI, and monitor information.

**Request:**
```json
{"command": "screen_info"}
```

**Response:**
```json
{"status": "ok", "data": {
  "width": 1918, "height": 968, "dpi": 96, "scale_percent": 100}}
```

---

### File Transfer

#### file_upload

Write a base64-encoded file to a path on the agent machine.
Maximum file size: 10 MB.

**Request:**
```json
{"command": "file_upload", "path": "C:\\tmp\\file.txt",
 "content": "SGVsbG8gV29ybGQ="}
```

**Response:**
```json
{"status": "ok", "data": {"path": "C:\\tmp\\file.txt", "bytes": 11}}
```

#### file_download

Read a file from the agent machine and return its contents as base64.
Maximum file size: 10 MB.

**Request:**
```json
{"command": "file_download", "path": "C:\\tmp\\file.txt"}
```

**Response:**
```json
{"status": "ok", "data": {"path": "C:\\tmp\\file.txt",
 "content": "SGVsbG8gV29ybGQ=", "bytes": 11}}
```

---

### Registry

#### registry_read

Read a Windows registry value. Supports REG_SZ, REG_DWORD, REG_QWORD,
REG_BINARY, REG_MULTI_SZ, and REG_EXPAND_SZ.

**Request:**
```json
{"command": "registry_read", "key": "HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion",
 "value": "ProductName"}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| key | string | yes | Registry key path (HKLM, HKCU, HKCR, HKU, HKCC) |
| value | string | no | Value name (omit for default value) |

**Response:**
```json
{"status": "ok", "data": {"key": "...", "value": "ProductName",
 "type": "REG_SZ", "data": "Windows 11 Pro"}}
```

#### registry_write

Write a registry value. Creates the key if it does not exist.

**Request:**
```json
{"command": "registry_write", "key": "HKCU\\SOFTWARE\\MyApp",
 "value": "Setting1", "type": "REG_SZ", "data": "hello"}
```

| Field | Type | Required | Values |
|-------|------|----------|--------|
| key | string | yes | Registry key path |
| value | string | no | Value name |
| type | string | no | `REG_SZ` (default), `REG_DWORD`, `REG_EXPAND_SZ` |
| data | string/int | yes | Value data |

**Response:**
```json
{"status": "ok", "data": {"key": "...", "value": "Setting1", "type": "REG_SZ"}}
```

#### registry_list

Enumerate subkeys and values under a registry key.

**Request:**
```json
{"command": "registry_list", "key": "HKLM\\SOFTWARE\\Microsoft"}
```

**Response:**
```json
{"status": "ok", "data": {"key": "...",
  "subkeys": ["DirectX", "Windows"],
  "values": [
    {"name": "InstallDate", "type": "REG_DWORD", "size": 4}
  ]}}
```

---

### Process Management

#### process_list

List all running processes.

**Request:**
```json
{"command": "process_list"}
```

**Response:**
```json
{"status": "ok", "data": {"processes": [
  {"name": "notepad.exe", "pid": 1234, "ppid": 5678, "threads": 4}
]}}
```

#### process_kill

Terminate a process by PID or executable name.

**Request:**
```json
{"command": "process_kill", "pid": 1234}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| pid | int | no | Process ID to terminate |
| name | string | no | Executable name (case-insensitive, first match) |

**Response:**
```json
{"status": "ok", "data": {"pid": 1234, "name": "notepad.exe"}}
```

---

### Service Management

#### service_list

List all Windows services.

**Request:**
```json
{"command": "service_list"}
```

**Response:**
```json
{"status": "ok", "data": {"services": [
  {"name": "wuauserv", "display_name": "Windows Update",
   "status": "running"}
]}}
```

Status values: `running`, `stopped`, `start_pending`, `stop_pending`,
`continue_pending`, `pause_pending`, `paused`.

#### service_control

Start, stop, or restart a Windows service.

**Request:**
```json
{"command": "service_control", "name": "wuauserv", "action": "restart"}
```

| Field | Type | Required | Values |
|-------|------|----------|--------|
| name | string | yes | Service name (not display name) |
| action | string | yes | `start`, `stop`, `restart` |

**Response:**
```json
{"status": "ok", "data": {"name": "wuauserv", "action": "restart",
 "status": "running"}}
```

---

### OCR

#### ocr_region

Capture a screen region and recognize text using Windows.Media.Ocr.
Currently implemented via PowerShell (vnc-ocr.ps1); native WinRT
implementation planned.

**Request:**
```json
{"command": "ocr_region", "x": 100, "y": 200, "w": 400, "h": 50,
 "lang": "en-US"}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| x | int | yes | | Left edge of capture region |
| y | int | yes | | Top edge of capture region |
| w | int | yes | | Width (1–4096) |
| h | int | yes | | Height (1–4096) |
| lang | string | no | system | BCP 47 language tag |

**Response:**
```json
{"status": "ok", "data": {"text": "Recognized text here"}}
```

---

### UI Automation

All UI Automation commands use the COM `IUIAutomation` interface directly.
Searches are performed against the desktop root element using
`TreeScope_Descendants`.

#### ui_tree

Get the accessibility tree of the foreground window (or a specific
process). Uses the Control View walker.

**Request:**
```json
{"command": "ui_tree", "depth": 3, "pid": 0}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| depth | int | no | 3 | Max tree depth (1–10) |
| pid | int | no | 0 | Process ID (0 = foreground window) |

**Response:**
```json
{"status": "ok", "data": {
  "name": "Untitled - Notepad",
  "controlType": "Window",
  "automationId": "",
  "className": "Notepad",
  "isEnabled": true,
  "x": 100, "y": 200, "w": 800, "h": 600,
  "children": [ ... ]
}}
```

Each node contains: `name`, `controlType`, `automationId`, `className`,
`isEnabled`, `x`, `y`, `w`, `h`, and optionally `children`.

Control type values: `Button`, `CheckBox`, `ComboBox`, `Edit`,
`ListItem`, `MenuItem`, `RadioButton`, `Text`, `TreeItem`, `Window`,
`Pane`, `TitleBar`, `MenuBar`, `Menu`, `Tab`, `TabItem`, `Group`,
`List`, `DataGrid`, `Document`, `ToolBar`, `ToolTip`, `Tree`,
`ScrollBar`, `Slider`, `StatusBar`, `ProgressBar`, `Hyperlink`,
`Image`, `Header`, `HeaderItem`, `Table`, `Separator`, `SplitButton`,
`Spinner`, `Thumb`, `Custom`, `SemanticZoom`, `AppBar`, `Calendar`,
`DataItem`, `Unknown`.

#### ui_element_text

Find an element and return its text content. Tries ValuePattern, then
TextPattern (DocumentRange), then falls back to the Name property.

**Request:**
```json
{"command": "ui_element_text", "name": "Text Editor",
 "automation_id": "", "control_type": "Edit"}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| name | string | no | Element name (exact match by default; see `match`) |
| automation_id | string | no | Automation ID (exact match) |
| control_type | string | no | Control type filter |
| match | string | no | `"exact"` (default, full-string name match) or `"substring"` (case-insensitive partial name match) |
| index | int | no | With multiple matches, select the index-th candidate (0-based) |

At least one of `name` or `automation_id` must be specified.

**Response:**
```json
{"status": "ok", "data": {
  "text": "Hello world",
  "element": { "name": "...", "controlType": "Edit", ... }
}}
```

**Ambiguous match (no index given):** nothing is read; the response
enumerates candidates with bounding rectangles and returns `"text": null`.
Retry with `index` or narrow via `control_type`/`automation_id`:
```json
{"status": "ok", "data": {
  "reason": "ambiguous", "matches": 2,
  "candidates": [ {"index": 0, "element": {...}}, ... ],
  "text": null
}}
```

#### ui_click_element

Find an element and invoke its default action. Tries patterns in order:

1. **InvokePattern** — buttons, links, menu items
2. **TogglePattern** — checkboxes
3. **SelectionItemPattern** — radio buttons, list items
4. **ExpandCollapsePattern** — dropdowns, tree items (toggles state)
5. **SetFocus** — fallback if no interaction pattern available

**Request:**
```json
{"command": "ui_click_element", "name": "File",
 "control_type": "MenuItem"}
```

Parameters are the same as `ui_element_text`, including `match` and `index`.

**Response:**
```json
{"status": "ok", "data": {
  "action": "invoked",
  "element": { "name": "File", "controlType": "MenuItem", ... }
}}
```

**Ambiguous match (no index given):** fails closed — nothing is activated;
the response is the candidates enumeration as in `ui_element_text` plus
`"action": "none"`.

Action values: `invoked`, `toggled`, `selected`, `expanded`,
`collapsed`, `focused`, `none`.

---

## Connection Lifecycle

1. **TCP connect** to agent on configured port
2. **Authentication** (if password configured): challenge-response
3. **Command loop**: send request JSON + `\n`, read response JSON + `\n`
4. **Disconnect**: close TCP socket

The MCP server maintains a persistent connection with:
- **kqueue-based liveness check** (EV_EOF detection) before each request
- **Auto-reconnect** on connection failure (one retry with fresh connection)
- **30-second SO_RCVTIMEO** on the socket to prevent indefinite blocking
- **Mutex serialization** — one request in flight at a time

The agent accepts multiple concurrent TCP connections but processes
requests sequentially per connection. The agent maintains a system tray
icon and connection status overlay.

### Native Input

All native input commands use the Win32 `SendInput` API for direct,
reliable input injection. The MCP server prefers these over VNC RFB
input events when the agent is available.

#### mouse_click

Click at screen coordinates using `SendInput`.

**Request:**
```json
{"command": "mouse_click", "x": 500, "y": 300, "button": "left", "double": 0}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| x | int | yes | | X screen coordinate |
| y | int | yes | | Y screen coordinate |
| button | string | no | `left` | `left`, `right`, or `middle` |
| double | int | no | 0 | Non-zero for double-click |

**Response:**
```json
{"status": "ok", "data": {"x": 500, "y": 300, "button": "left", "double": false}}
```

#### mouse_move

Move the cursor to screen coordinates using `SetCursorPos`.

**Request:**
```json
{"command": "mouse_move", "x": 500, "y": 300}
```

**Response:**
```json
{"status": "ok", "data": {"x": 500, "y": 300}}
```

#### mouse_drag

Click-drag from one position to another with smooth interpolation.

**Request:**
```json
{"command": "mouse_drag", "x1": 100, "y1": 200, "x2": 500, "y2": 300}
```

**Response:**
```json
{"status": "ok", "data": {"x1": 100, "y1": 200, "x2": 500, "y2": 300}}
```

#### key_press

Press a key or key combination via `SendInput` with virtual key codes.
Supports modifier combos like `ctrl+c`, `alt+F4`, `shift+a`.

**Request:**
```json
{"command": "key_press", "keys": "ctrl+c"}
```

Named keys: `ctrl`, `alt`, `shift`, `win`, `return`, `enter`, `tab`,
`escape`, `space`, `backspace`, `delete`, `insert`, `home`, `end`,
`pageup`, `pagedown`, `up`, `down`, `left`, `right`, `f1`–`f12`,
`capslock`, `numlock`, `printscreen`, `pause`, `apps`.

Single characters (`a`–`z`, `0`–`9`, symbols) are resolved via
`VkKeyScanA` with automatic shift detection.

**Response:**
```json
{"status": "ok", "data": {"keys": "ctrl+c"}}
```

#### type_text

Type a string using `SendInput` with `KEYEVENTF_UNICODE`. Full Unicode
support (CJK, emoji, special characters) — works with any keyboard
layout.

**Request:**
```json
{"command": "type_text", "text": "Hello world"}
```

**Response:**
```json
{"status": "ok", "data": {"length": 11}}
```

---

### Screenshot (DXGI)

#### screenshot

Capture the desktop (or a region) using DXGI Desktop Duplication.
Requires `winmcp-native.dll` to be loaded.

**Request:**
```json
{"command": "screenshot", "x": 0, "y": 0, "w": 0, "h": 0, "quality": 75}
```

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| x | int | no | 0 | Left edge of capture region |
| y | int | no | 0 | Top edge of capture region |
| w | int | no | 0 | Width (0 = full screen) |
| h | int | no | 0 | Height (0 = full screen) |
| quality | int | no | 75 | JPEG quality (1–100) |

**Response:**
```json
{"status": "ok", "data": {"width": 1920, "height": 1080,
 "jpeg_bytes": 123456, "content": "base64..."}}
```
