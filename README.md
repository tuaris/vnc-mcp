# VNC MCP Server

A high-performance VNC remote desktop control server for the [Model Context Protocol](https://modelcontextprotocol.io/), with optional [WinMCP](https://pacyworld.dev/winmcp/winmcp) agent support for extended Windows capabilities.

Built in **Zig**. The MCP server runs on FreeBSD or Linux and communicates with any standard VNC server over the RFB protocol. The [WinMCP agent](https://pacyworld.dev/winmcp/winmcp) runs as a system tray app on Windows, providing OS-level features that VNC alone cannot offer.

## Features

- **47 MCP tools**: screen capture, mouse/keyboard input, clipboard, file transfer, UI automation, window management (including move, resize and event-driven wait), process/service management, registry, command execution, persistent PowerShell sessions, batch/macro workflows, and four browser tools (Marionette actions/eval and devtools control/eval)
- **Batch/macro tool**: `vnc_batch` executes up to 32 ordered steps of existing tools plus `wait_ms` waits in one call with optional `stop_on_error: false`, a shared overall deadline, upfront step validation, rejection of nested `vnc_batch`/`vnc_calibrate`, per-step JSON summaries, and at most 4 returned images (8 MiB total base64 cap)
- **Read-only browser MCP resources**: session state, viewport and element PNG screenshots, element handles/text, devtools state/tabs, captured console and network data, request detail, and live DOM queries under `desktop://{endpoint}/browser/...`
- **MCP 2026-07-28 discovery and resource subscriptions**: stateless per-request `_meta` validation, `server/discover`, `subscriptions/listen` acknowledgements, coalesced dirty-URI invalidation notifications from WinMCP protocol 2 events, bounded output queue for slow consumers, and legacy handshake compatibility
- **Agent capture backend for annotated tools**: `vnc_probe`, `vnc_grid`, `vnc_calibrate`, `vnc_capture_burst` and agent click confirmation prefer raw RGB888 frames via the WinMCP protocol 2 binary channel (`binary_channel` feature + native `raw_frame`) and fall back to RFB or the legacy agent screenshot path; burst uses the agent's bounded latest-frame capture stream (`stream` feature + `stream_start`/`stream_get`/`stream_stop`) when advertised with per-tick capture fallback, except on `virtual_desktop` agents where it skips the primary-only stream for stitched per-tick raw captures; coordinate resolution for agent-only endpoints uses `screen_info` geometry (virtual-desktop union dimensions when advertised); monitor screenshot resources use indexed agent capture (`multi_monitor` native capability) with legacy region-crop fallback, or RFB `ExtendedDesktopSize` screen cropping for VNC-only endpoints and fallback
- **WinMCP virtual desktop capture and coordinate translation**: when a protocol 2 WinMCP agent advertises native `virtual_desktop` (WinMCP DLL 0.10+), full-desktop screenshots, screenshot resources, annotated raw captures and click confirmation request the stitched all-monitor virtual desktop (`screenshot`/`capture_raw` with `"virtual_desktop":1`; JSON requests are gated in helper dispatch and raw requests in raw-frame capability prep). Screenshot metadata reports the capture origin (`origin_x`/`origin_y`), calibration tracks the virtual-desktop dimensions, and pointer tools translate framebuffer image coordinates by the virtual-desktop origin for agent input while RFB fallback keeps framebuffer coordinates. Legacy/capability-absent agents keep primary-only requests; monitor/window/region captures never combine the selector; advertised but malformed bounds fail closed without sending input.
- **RFB desktop size and screen layout**: RFB connections advertise `ExtendedDesktopSize` (-308) and legacy `DesktopSize` (-223); the client parses screen layouts (id, position, dimensions, flags), resizes and invalidates the framebuffer on size changes, keeps pixels across layout-only changes, ignores denied `SetDesktopSize` replies with their undefined fields consumed, and follows layout-only replies to non-incremental requests with an incremental pixel request. `vnc_screen_info` falls back to the RFB layout (`source:"rfb"`, `extended_desktop_size`, width/height, monitors with id/x/y/w/h/primary/flags) on VNC-only or helper-failed endpoints, and `desktop://{endpoint}/monitor/{n}/screenshot` crops the requested screen from the framebuffer
- **Agent-first fallback boundary**: pointer/keyboard input, clipboard/paste, screenshot, dimensions, and clipboard/screenshot resources route their RFB fallback selection through `DesktopBackend`; agent-only endpoints report structured errors with `no VNC fallback is configured for this endpoint` instead of surfacing raw acquisition errors or creating RFB pool entries, while dual-protocol endpoints keep the existing RFB fallback and deadline/cancellation behavior
- **Coordinate calibration** — `vnc_calibrate` measures how your IDE displays screenshots (scaled/cropped) once, saves the transform per (client, endpoint, resolution), and `coordinate_space="calibrated"` then lets you read click coordinates straight off returned images
- **Visual click confirmation**: clicks return a confirmation screenshot when capture succeeds; WinMCP agent clicks request a yellow marker ring at the click point, while RFB-only endpoints return the cursor highlight pointer beacon when available
- **Cursor visibility**: screenshots default to an oversized cyan pointer beacon (black outline, white outer rim, soft drop shadow and soft cyan glow) drawn over the cursor with the arrow tip on the pointer hotspot plus position, hotspot, shape class and size metadata when the source provides it (WinMCP `cursor_highlight` or RFB cursor pseudo-encoding/pointer estimate); disable with `cursor_highlight=false`. See [doc/cursor-gallery/gallery.html](doc/cursor-gallery/gallery.html) for the pointer option gallery
- **Compressed RFB encodings**: RFB connections prefer Tight, ZRLE and Zlib ahead of Raw (`SetEncodings`), decode persistent zlib streams across rectangles, ZRLE tile subencodings (raw/solid/packed palette/plain RLE/palette RLE with 3-byte CPIXEL packing), and Tight Fill/Copy/Palette/Gradient filters with four resettable zlib streams; palette entries preserve raw native pixel values for non-888 formats, compressed decoding state is freed on disconnect, and malformed compressed payloads retire the stream
- **Coordinate grid** — `vnc_grid` overlays a labeled grid (A1–P12) and returns center coordinates for every cell
- **Coordinate verification** — `vnc_probe` places a marker on a screenshot without interacting with the desktop
- **Resolution metadata** — screenshots include pixel dimensions so AI agents can compute coordinates accurately
- **DES authentication** — both VNC and helper connections use challenge-response auth (reads password from VNC server registry)
- **On-screen indicator** — translucent overlay pill shows when an MCP client is connected
- **Persistent connections** — connection pools for both VNC and helper, with automatic reconnection
- **WinMCP capability negotiation and gating** — probes each endpoint with capability protocol 2, validates and caches the response bound to the live helper stream generation (re-probing after reconnect, re-checking the expected generation under the helper transaction lock before target dispatch, and binding invalid reply compatibility fallback or timeout retries to the generation that produced them), serializes probes per endpoint, performs one fresh probe per composite resource read within the resource deadline (marking stale-generation fields and `generation_stale:true` if the connection changes mid-read), falls back cleanly for minimal legacy agents, gates commands and native features (`screenshot`, OCR, cursor composition), and reports clear unsupported-command/native-capability or probe-phase errors. When validated protocol 2 capabilities advertise both `request_ids` and `concurrent_requests`, the persistent helper stream switches to multiplexed requests with positive ids (bounded to 16 in flight), strict echoed-id/envelope validation, out-of-order response matching, and server-id stripping. Once a request frame starts, a fixed transport write budget completes it independently of that call's cancellation/deadline so the shared stream cannot be left with a partial line; per-request timeout or cancellation retires only that pending id so other in-flight calls keep the shared socket, late replies for retired ids are discarded, terminal reader failure shuts the peer socket down immediately, and protocol 1 or featureless agents keep the serialized no-id transport. When validated protocol 2 capabilities advertise the `cancel` feature, a timed-out or cancelled multiplexed request sends a best-effort one-way `{"cancel":<id>}` frame after retirement (bounded writer wait; a partial cancel write tears down the stream to preserve framing), while agents without the feature are unchanged. Asynchronous notifications and resource subscriptions are available from protocol 2 agents; non-cooperative commands still finish normally and their late replies are ignored.
- **Tool call timeout** — 45-second safety net prevents IDE hangs if a tool call stalls
- **Multi-endpoint** — manage multiple remote desktops from a single MCP server instance
- **CI/CD** — Forgejo Actions builds and releases the MCP server on tag push

### VNC Tools (pure RFB protocol, no helper needed)

| Tool | Description |
|------|-------------|
| `vnc_screenshot` | Capture screen as JPEG with resolution metadata. Optional quality, delay and `cursor_highlight` (default true: oversized cyan pointer beacon with black outline, white rim, soft drop shadow and soft cyan glow plus cursor position/shape metadata when known; set false for a natural cursor-only capture). WinMCP agents advertising `virtual_desktop` capture the stitched virtual desktop and report its origin. |
| `vnc_capture_burst` | Capture a rapid frame sequence (1–30 frames, 50–5000 ms apart) in one call for transient UI states. Optional region crop, downscale, quality; per-frame timestamps included. |
| `vnc_batch` | Execute up to 32 ordered steps of existing tools plus wait steps in one call. Steps are `{tool\|action, arguments?}` or `{wait_ms}`; top-level `endpoint` is inherited when a step omits it, `stop_on_error` defaults true, and nested `vnc_batch`/`vnc_calibrate` are rejected. Returns a JSON step summary plus at most 4 images (8 MiB total base64 cap). |
| `vnc_probe` | Place a yellow marker at coordinates on a screenshot *without* clicking or moving the mouse. |
| `vnc_grid` | Overlay a labeled coordinate grid (A1–P12) on a screenshot with cell center coordinates. |
| `vnc_click` | Click at (x,y) with visual confirmation screenshot. Left/right/middle, double-click. Prefers the WinMCP agent (SendInput click, click marker, DXGI confirmation capture with cursor) and falls back to RFB. |
| `vnc_drag` | Click-and-drag from (x1,y1) to (x2,y2) with interpolated movement. |
| `vnc_move_mouse` | Move cursor without clicking. |
| `vnc_key_press` | Press key or combo (`ctrl+c`, `alt+F4`, `shift+a`). X11 keysym names. |
| `vnc_type_text` | Type a string via direct Unicode keysym events. |
| `vnc_clipboard_set` | Set remote clipboard. Prefers the WinMCP agent (Unicode CF_UNICODETEXT) and falls back to VNC ClientCutText (Latin-1). |
| `vnc_clipboard_get` | Read remote clipboard. Prefers the WinMCP agent's current Unicode clipboard text and falls back to VNC ServerCutText. |
| `vnc_paste_text` | Set clipboard + Ctrl+V. Prefers the WinMCP agent's serialized `paste_text` (Unicode, held-modifier guard) and falls back to RFB. |
| `vnc_list_endpoints` | List registered VNC endpoints with connection status. |
| `vnc_screen_info` | Get monitor layout, resolution, and DPI from the WinMCP agent (including `virtual_desktop` union bounds when advertised); VNC-only/fallback endpoints return the RFB screen layout (`source:"rfb"`, `extended_desktop_size`, width/height, monitor id/coordinates/dimensions/flags). |
| `vnc_calibrate` | One-time per (client, endpoint, resolution): place numbered markers, report where they appear in your view, save the pixel transform to disk. |

### Coordinate calibration

IDEs downscale screenshot images, so coordinates estimated from them land far from the real framebuffer pixel. `vnc_calibrate` fixes this empirically:

1. `action="start"` — places 9 numbered markers at known framebuffer positions and returns an annotated screenshot.
2. Report where each marker's magenta dot appears **in the image as displayed to you**: `action="submit"` with `samples:[{"id":"M1","x":..,"y":..}, ...]`.
3. The server solves fb = a·obs + b per axis (RMSE reported; >4px spawns a refine round with extra markers) and `action="commit"` saves the record to `~/.config/vnc-mcp/calibration.json`.

Records are keyed `sha256(clientInfo.name | endpoint_id | WxH)` — stable across sessions and client updates (version is never hashed). Then pass `coordinate_space="calibrated"` on the coordinate tools (`vnc_click`, `vnc_drag`, `vnc_move_mouse`, `vnc_scroll`, `vnc_probe`) and copy target coordinates straight off the images you see. Every spatial tool response carries a `Calibration:` status line for the endpoint you are using.

### Helper Tools (require WinMCP agent on target)

| Tool | Description |
|------|-------------|
| `vnc_cursor_position` | Get current mouse cursor position (virtual-screen coordinates; subtract the screenshot capture origin to convert to framebuffer image pixels). |
| `vnc_window_list` | List all visible windows with titles, positions, sizes, and PIDs. |
| `vnc_active_window` | Get the focused window's title, class, position, size, and PID. |
| `vnc_set_active_window` | Activate a window by title substring, class name, or PID. |
| `vnc_manage_window` | Minimize, maximize, restore, or close a window by title, class, or PID. |
| `vnc_move_window` | Move a visible restored window by `window_id` or title/class/pid to `x`/`y`; returns the actual window snapshot. |
| `vnc_resize_window` | Resize a visible restored window by `window_id` or title/class/pid to `w`/`h`; returns the actual window snapshot. |
| `vnc_wait_for_window` | Wait event-driven (agent WinEvent hooks) for a matching window to appear, with `timeout_ms` (default 10000, max 60000). |
| `vnc_run_command` | Execute a command via `cmd.exe /c`, return stdout/stderr/exit code. Configurable timeout. |
| `vnc_shell` | Execute a script in a **persistent PowerShell session** on the agent (state, cwd, and modules survive across calls; no cmd.exe quoting problems), or pass `shell="cmd"` for the stateless run_command path. Returns merged output, exit code, elapsed ms, and `timed_out`/`session_restarted` flags. |
| `vnc_upload_file` | Transfer a local file to the remote filesystem (max 10MB, base64 over TCP). |
| `vnc_download_file` | Retrieve a file from the remote filesystem to local disk (max 10MB). |
| `vnc_helper_clipboard_get` | Read Windows clipboard via Win32 API (full Unicode, CF_UNICODETEXT). |
| `vnc_helper_clipboard_set` | Set Windows clipboard via Win32 API (full Unicode). Use with `vnc_key_press` Ctrl+V to paste. |
| `vnc_ocr_region` | OCR a screen region using WinRT Windows.Media.Ocr via the native DLL. |
| `vnc_ui_tree` | Get the accessibility tree of the foreground window (or by PID). Configurable depth. |
| `vnc_ui_element_text` | Read text/value from a UI element by name or automation ID. Exact name match by default (`match="substring"` for partial); multi-match enumerates candidates with bounding rects, select via `index`. |
| `vnc_ui_click_element` | Invoke the default action on a UI element (click button, toggle checkbox, etc.). Fails closed on name ambiguity — lists candidates with rects instead of activating the wrong one (`index` selects). |
| `vnc_registry_read` | Read a Windows registry value (REG_SZ, REG_DWORD, REG_QWORD, REG_BINARY, etc.). |
| `vnc_registry_write` | Write a registry value. Creates keys if needed. |
| `vnc_registry_list` | Enumerate subkeys and values under a registry key. |
| `vnc_list_processes` | List running processes with name, PID, parent PID, thread count. |
| `vnc_kill_process` | Terminate a process by PID or executable name. |
| `vnc_list_services` | List all Windows services with status. |
| `vnc_service_control` | Start, stop, or restart a Windows service. |

### Browser control (requires WinMCP agent)

Action tools remain tools; read-only browser views are MCP resources listed in the next section.

| Tool | Description |
|------|-------------|
| `vnc_browser_eval` | Evaluate JavaScript in the target's Firefox/Bloom browser via Marionette. Attaches to the browser the user is actually running. `context="content"` (default) for the current tab, `context="chrome"` for browser-privileged JS. |
| `vnc_browser` | Marionette actions via `action`: `navigate` (URL in the current tab; returns final url/title and `session_established`; element handles go stale), `click` (trusted in-DOM click on an element handle from `browser/elements`), `type` (focus an element handle and type plain text; no special keys), `reset` (tear down the shared session; all handles die; next op re-establishes). |
| `vnc_browser_devtools_eval` | Evaluate an expression with the devtools console evaluator (awaits promises; console helpers available). Works while Marionette is attached. |
| `vnc_browser_devtools` | Devtools connection control: `select_tab`, `navigate`, `back`, `forward`, `reload`, `clear`, `disconnect`, `enable_profile`; `state` and `tabs` remain compatibility actions and are also available as resources. |

The `browser/console`, `browser/network`, `browser/dom`, `browser/devtools` and `browser/tabs`
resources plus `vnc_browser_devtools*` tools need WinMCP 0.9.0 or later and a browser running its
devtools server: profile prefs `devtools.debugger.remote-enabled`,
`devtools.chrome.enabled`, `devtools.debugger.prompt-connection=false` (written by
`vnc_browser_devtools action=enable_profile`) and the launch flag
`--start-debugger-server 6000`. The server listens on 127.0.0.1 only. Capture starts with the
first devtools call or resource read and follows navigations.

All browser tools and resources attach to an already-running Firefox/Bloom on the endpoint; they
do not launch a browser. Start the browser on the target first (for example through `vnc_shell`) with
`-marionette` for the Marionette views/tools and `--start-debugger-server 6000` (plus the profile
prefs above) for the devtools views/tools. The `browser/marionette` resource reports `alive:false`
until such a browser is running and attached.

The former read-only browser tools (`vnc_browser_find`, `vnc_browser_text`,
`vnc_browser_screenshot`, `vnc_browser_state`, `vnc_browser_console`, `vnc_browser_network`,
`vnc_browser_dom`) are no longer advertised in `tools/list`; their read-only views are the browser
resources below. `tools/call` still accepts those legacy names for existing clients. The
initialize instructions and every resource/template description name the former tool so clients
can map directly:

| Former tool | Resource alternative |
|---|---|
| `vnc_browser_state` | `desktop://{endpoint}/browser/marionette` |
| `vnc_browser_screenshot` | `desktop://{endpoint}/browser/marionette/screenshot` or `desktop://{endpoint}/browser/elements/{handle}/screenshot` |
| `vnc_browser_find` | `desktop://{endpoint}/browser/elements?value=...` |
| `vnc_browser_text` | `desktop://{endpoint}/browser/elements/{handle}/text` |
| `vnc_browser_console` | `desktop://{endpoint}/browser/console` |
| `vnc_browser_network` | `desktop://{endpoint}/browser/network` (list), `desktop://{endpoint}/browser/network/{seq}` (detail), or `desktop://{endpoint}/browser/network/resource/{resource_id}` (detail by resource id) |
| `vnc_browser_dom` | `desktop://{endpoint}/browser/dom?selector=...` |

## MCP Resources

Read-only MCP resources expose endpoint state and desktop views without a tool call:

| Resource / template | Content |
|---------------------|---------|
| `vnc://screenshot` (alias), `vnc://screenshot/{endpoint}` | JPEG screenshot; WinMCP agent DXGI capture when available, RFB fallback |
| `desktop://{endpoint}` | Composite JSON: endpoint/protocol configuration, VNC connection state, freshly probed WinMCP capabilities (protocol 2 own-session state/interactive/locked, integrity, monitors/completeness, logical DPI/provenance, command families when advertised), screen info, cursor position, and active window when available |
| `desktop://{endpoint}/features` | Normalized `desktop.features.v1` capability map: endpoint protocols, transport/agent negotiation, session/integrity, monitors/DPI, native/commands/command families, server resource support flags (`ui.v1`, `desktop.browser.v1`, stable ids, UI snapshot, window capture, browser Marionette/devtools, subscriptions, advertised subscription event names) and resource limits; legacy protocol 1 and VNC-only endpoints return valid envelopes, unsupported capabilities are reported in `errors` |
| `desktop://{endpoint}/screenshot` | JPEG desktop screenshot; same agent-first/RFB fallback as `vnc_screenshot` (stitched virtual desktop with reported origin when advertised), with cursor highlight and metadata |
| `desktop://{endpoint}/monitor/{n}/screenshot` | JPEG crop of zero-based monitor `n`: indexed WinMCP agent capture (with legacy region crop) or RFB `ExtendedDesktopSize` screen crop from the framebuffer; single-screen/implicit RFB endpoints expose monitor 0 as the whole framebuffer |
| `desktop://{endpoint}/windows` | JSON window list from the WinMCP agent: normalized `desktop.windows.v1` (`schema`, `revision`, `active_window_id`, per-window `window_id`/`states` when the agent advertises `window_identity_v1`), or a `desktop.windows.v0` wrapper around the legacy list (no stable ids) |
| `desktop://{endpoint}/windows/{window_id}` | Single window detail from a `desktop.windows.v1` agent (title, class, bounds, pid, foreground, window_id, revision, states); legacy agents return Resource unavailable/unsupported, unknown ids return Resource not found |
| `desktop://{endpoint}/windows/{window_id}/screenshot` | JPEG capture of the window's current bounds with cursor highlight/metadata where supported; requires WinMCP protocol 2 `window_capture`. Agent-only; unknown/unsupported windows return explicit resource errors |
| `desktop://{endpoint}/windows/{window_id}/ui-tree` | Bounded `ui.v1` accessibility tree page for one window (requires WinMCP `ui_snapshot_v1` and a valid `window_id`). Supports `?depth=0..16` (default 4), `?limit=1..2048` (default 256), `?cursor=...` continuation, and `?include=actions,states,hints,provenance` field filtering; response adds `endpoint` and preserves the agent revision/page metadata |
| `desktop://{endpoint}/windows/{window_id}/ui-tree/{node_id}` | Bounded `ui.v1` subtree rooted at `node_id`; same query parameters and limits. Unknown node/window ids return Resource not found, stale cached revisions return `stale_revision` |
| `desktop://{endpoint}/ui-tree` | On `ui_snapshot_v1` agents, returns the active/foreground window's `ui.v1` page with `depth` default 4, `limit` default 256 and cursor/include handling. On legacy agents, falls back to the legacy `ui_tree` snapshot with default depth 3 and accepts `?depth=1..10`; pagination/include/out-of-range depth return unsupported on legacy. Unknown, duplicate or malformed query parameters return Invalid argument |
| `desktop://{endpoint}/clipboard` | Plain-text desktop clipboard; WinMCP agent with RFB fallback |
| `desktop://{endpoint}/browser/marionette` | JSON `desktop.browser.v1` envelope around WinMCP `browser_state`: shared Marionette session alive/port/context/ages/count and current tab URL/title. No query parameters |
| `desktop://{endpoint}/browser/marionette/screenshot` | PNG viewport screenshot from WinMCP `browser_screenshot`, with metadata text. Optional `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/elements` | JSON element query (`view:"element_query"`) over WinMCP `browser_find`; requires `value`, optional `using=css|xpath|id|tag`, `all=true|false`, `port`, `timeout_ms`. Returns session-scoped element handles for action tools |
| `desktop://{endpoint}/browser/elements/{handle}/text` | JSON rendered text of one element handle (`view:"element_text"`), from WinMCP `browser_text`. Optional `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/elements/{handle}/screenshot` | PNG screenshot of one element handle, from WinMCP `browser_screenshot`. Optional `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/devtools` | JSON `desktop.browser.v1` envelope around WinMCP `rdp_state`: attachment, current tab and capture buffers. Optional `connect=true|false` (default true; false reports without attaching), `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/tabs` | JSON open tab list from WinMCP `rdp_tabs`. Optional `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/console` | JSON captured console/error/document/target entries from WinMCP `rdp_console`. Optional `since` (>=0), `limit` (1-2000), `level`, `source`, `text`, `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/network` | JSON captured network request summaries from WinMCP `rdp_network`. Optional `since` (>=0), `limit` (1-1000), `url`, `method`, `failed=true|false`, `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/network/{seq}` | JSON request detail from WinMCP `rdp_network_detail` by `seq`. Optional `body=true|false`, `body_max` (0-8388608), `port`, `timeout_ms` |
| `desktop://{endpoint}/browser/network/resource/{resource_id}` | JSON request detail by devtools `resource_id` (safe integer decimal). Same optional parameters as `/network/{seq}` |
| `desktop://{endpoint}/browser/dom` | Read-only live DOM query from WinMCP `rdp_dom_query`; requires `selector`, optional `all=true|false`, `limit` (1-200), `selectors=true|false`, `html=true|false`, `html_max` (1024-8388608), `port`, `timeout_ms` |

`resources/list` is built from the configured endpoints and enabled protocols: WinMCP-only views
are not listed for VNC-only endpoints, and protocol-less endpoints only list composite state.
Endpoint IDs must be non-empty, NUL-free, and unique; IDs are percent-encoded in resource URIs
(RFC 3986 unreserved bytes unchanged, reserved bytes such as `/`, quotes, spaces, and `%`
encoded with uppercase hex), so listed URIs round-trip exactly. Named reads accept only the
canonical encoding (unreserved bytes literal, uppercase percent escapes for other bytes);
equivalent noncanonical forms such as `%61` or lowercase hex are `Resource not found`.
Resource query parameters use fixed ASCII names (`depth`, `limit`, `cursor`, `include`);
duplicate or unknown names return Invalid argument. Tree resources validate all four names
(`depth` 0-16, `limit` 1-2048, `cursor` <= 2048 bytes, `include` comma list of
`actions,states,hints,provenance`); legacy `/ui-tree` fallback narrows depth to 1-10 and rejects
pagination/include requests. Continuation cursors are opaque and passed through unchanged; on
`ui_snapshot_v1` agents a cursor omitted depth/limit inherit the cursor-bound values, and an evicted
or mismatched snapshot reports `stale_revision`.
Resources that require a WinMCP command absent from the endpoint's negotiated capabilities
report `Resource unavailable: endpoint capabilities do not advertise the required WinMCP
command`; VNC-only endpoints return Resource unsupported for agent-only views (windows, window
screenshots, UI trees and browser views) instead of reporting unavailable; monitor screenshots
are served for VNC endpoints through RFB screen layout cropping. The composite resource marks gated fields with `"error":"unsupported"`. `/features` reports the
agent's advertised notification event names in `resources.subscription_events` (empty when the
protocol 1 or VNC-only endpoint does not advertise them).
`resources/templates/list` advertises the parameterized template forms supported by the configured
endpoints: agent-only templates are omitted when no endpoint enables WinMCP, and
screenshot/monitor/clipboard templates are omitted when no endpoint enables VNC or WinMCP. Each desktop resource read
shares a 10-second deadline across helper/screenshot steps; browser resources use a per-read
deadline of `timeout_ms + 10 s` (capped at 60 s), with `timeout_ms` accepted in 1000-50000 ms and
backend defaults of 30 s for Marionette and 15 s for devtools.
Browser resources are listed only for WinMCP-configured endpoints and require the matching
advertised WinMCP command (`browser_*` or `rdp_*`); missing commands return Resource unavailable
with the capability-gating message, and VNC-only endpoints return Resource unsupported. JSON
browser resources wrap the agent payload as `{"schema":"desktop.browser.v1","backend":"marionette"|"devtools","view":...,"endpoint":...,"captured_at":...,"data":{...}}`.
Browser query names are fixed ASCII names; unknown or duplicate names, bad booleans (only
`true`/`false`), out-of-range integers or invalid percent encoding return Invalid argument.
Element handles require canonical percent encoding, valid UTF-8, and no control bytes; `seq`
and `resource_id` are strict decimal integers. Malformed path segments return Resource not
found. Agent command errors "no such element", "Unable to locate element" and "stale element
reference" map to Resource not found; malformed successful reply shapes map to Resource
unavailable.
In composite state, per-field helper errors are normalized to `{"error":"unavailable"}`
(transport/connect failure), `{"error":"deadline expired"}`, `{"error":"rejected"}` (non-ok
helper envelope), or `{"error":"invalid reply"}` (malformed JSON or wrong payload shape).
Companion views validate their expected envelopes and return `Resource unavailable` on rejection
or malformed data: `/windows` requires a `data.windows` array and `/ui-tree` validates the
documented root node fields (`name`, `controlType`, `automationId`, `className`, `isEnabled`,
`x`, `y`, `w`, `h`, optional `children` array of valid nodes). RFB clipboard reads are
last-observed rather than an on-demand fetch: queued server messages are drained across
framebuffer updates so newer complete `ServerCutText` observations supersede the cache,
including follow-up observations queued with the first one, and a healthy connection that
already has an observation returns it (including an observed empty clipboard converted from
classic Latin-1 to UTF-8). A newer observation larger than 4 MiB or unallocatable invalidates
the cached value and returns `Resource unavailable` until a later supported observation arrives.
Only when no observation is known does the read wait up to the shared deadline for the first
complete clipboard frame; no observation or a transport/framing failure returns
`Resource unavailable`. RFB framing errors (unknown message type or unsupported rectangle
encoding) retire the pooled stream instead of returning it to the pool.

### Shared schema fixtures for cross-platform agents

Canonical `ui.v1` and `desktop.features.v1` payloads and the neutral
vocabulary/conformance contract live under `tests/fixtures/` and are validated
by `src/conformance.zig`. MacMCP, NixMCP and LinMCP reuse these fixtures
unchanged (platform differences are capability values, opaque ids, geometry,
and `provenance.source`). The contract covers neutral roles/states/actions/
hints, framebuffer bounds, page cursor/depth/limit bounds, monotonic
revisions, feature resource support flags, subscription event kinds and
resource limits.

### MCP 2026-07-28 resource subscriptions

The server supports both the legacy `initialize` handshake and the stateless MCP 2026-07-28 era.
Requests carrying `_meta["io.modelcontextprotocol/protocolVersion"]` are validated per request
(protocol version `2026-07-28`, required `clientCapabilities`, optional `clientInfo`);
unsupported versions return JSON-RPC `-32022` with `supported`/`requested` data, and removed
methods (`initialize`, `ping`, `logging/setLevel`, `resources/subscribe`,
`resources/unsubscribe`) return `-32601`. Stateless results include `resultType: "complete"` and
`_meta["io.modelcontextprotocol/serverInfo"]`, while list/read/discover results also include
`ttlMs: 0` and `cacheScope: "private"`.

`server/discover` is implemented for stateless clients and reports supported versions,
capabilities (including `resources.subscribe` when a WinMCP endpoint is configured), instructions
and server identity. `subscriptions/listen` opens a long-lived stdio notification stream:
the server sends `notifications/subscriptions/acknowledged` first (carrying
`io.modelcontextprotocol/subscriptionId` equal to the listen request id and the honored filter
subset), forwards coalesced `notifications/resources/updated` invalidations (with the same
subscription id) for accepted URIs, ends a client-cancelled stream on
`notifications/cancelled` without a response, and on server shutdown sends the graceful
`resultType: "complete"` completion result followed by a `notifications/cancelled` notification
on stdio. Legacy handshake clients keep `initialize` with `resources.subscribe: false` and no
subscription notifications.

Supported subscription targets are `desktop://{endpoint}/features`, `/windows`,
`/windows/{window_id}`, `/windows/{window_id}/ui-tree` (including node subtrees), `/ui-tree`,
`/clipboard`, `/screenshot`, `/monitor/{n}/screenshot`, `/windows/{window_id}/screenshot` and the
`vnc://screenshot` aliases. Unsupported, malformed URI strings, VNC-only or capability-unsupported URIs are
omitted from the acknowledgement filter instead of failing the whole stream; non-string
`resourceSubscriptions` entries or more than 64 entries fail the request with `-32602`, and at most
32 active subscriptions are accepted. Each accepted endpoint is probed for WinMCP protocol 2
notifications support and the agent receives a connection-scoped `subscribe_events` update for the
union of active resource event kinds (`"events":[]` clears the subscription when no kinds remain).
Dirty URIs are deduplicated per subscription, coalesced with a 100 ms minimum interval and bounded
per subscription; helper event lines are routed off the helper reader thread into a bounded output
queue so a slow stdout consumer does not block tool dispatch or helper I/O. Losing a helper
stream invalidates all subscribed URIs for that endpoint (`stale` invalidation), and a new
`subscriptions/listen` re-probes and re-subscribes. Coalesced notifications are invalidation
signals only; they never carry screenshot frames. A single coalesced update is sent for each
dirty URI even if the agent emitted many events inside the window.

## Architecture

```
┌─────────────────────────────┐     ┌─────────────────────────────┐
│  FreeBSD / Linux Host       │     │  Windows Desktop            │
│                             │     │                             │
│  ┌───────────────────────┐  │     │  ┌───────────────────────┐  │
│  │  vnc-mcp-server       │  │ RFB │  │  VNC Server            │  │
│  │  (Zig, MCP stdio)     │──┼─────┼──│  (port 5900)           │  │
│  │                       │  │     │  └───────────────────────┘  │
│  │  Connection pools:    │  │     │                             │
│  │  • VNC (per endpoint) │  │ TCP │  ┌───────────────────────┐  │
│  │  • Helper (per endpt) │──┼─────┼──│  winmcp.exe            │  │
│  └───────────────────────┘  │     │  │  (system tray, Win32)  │  │
│                             │     │  │  port 9800 (default)   │  │
│  AI IDE ◄── MCP stdio ──►  │     │  └───────────────────────┘  │
└─────────────────────────────┘     └─────────────────────────────┘
```

UI Automation uses native COM (`IUIAutomation`) for <100ms latency. OCR uses WinRT `Windows.Media.Ocr` via the native DLL.

## Building

Requires **Zig 0.15.x** and **OpenSSL** (libcrypto).

```sh
zig build -Doptimize=ReleaseSafe
```

Outputs:
- `zig-out/bin/vnc-mcp-server` — MCP server binary (~4MB)

The WinMCP agent is built and released from its [own repository](https://pacyworld.dev/winmcp/winmcp).

## Configuration

### MCP Server

Create `~/.config/vnc-mcp/endpoints.json`:

```json
{
  "endpoints": [
    {
      "id": "win11-dev",
      "description": "Windows 11 development VM",
      "host": "192.168.1.195",
      "protocols": {
        "vnc": { "port": 5900 },
        "winmcp": { "port": 9800 }
      },
      "password_file": "/home/user/.vnc-password",
      "default": true
    }
  ]
}
```

Legacy flat configuration is still accepted: `port` (VNC, default 5900),
`helper_port` (WinMCP, default 0/disabled), and `password_file` used by both.

- `protocols` — when present, it is authoritative; top-level `port` and `helper_port`
  are ignored. Each protocol object may set `port` and an optional `password_file`.
  A protocol object without `port` defaults to 5900 (VNC) or 9800 (WinMCP).
  Explicit `port: 0` or omitting the protocol disables that transport. An endpoint
  with only `protocols.winmcp` is valid and refuses RFB calls with
  `VncNotConfigured`. An empty `{}` or unknown-only `protocols` object enables
  neither transport; `protocols: null` is treated as absent and selects legacy
  mode. Unknown protocol entries are ignored.
- `password_file` — top-level fallback password path. A non-empty per-protocol
  `password_file` overrides it; an empty per-protocol `password_file` inherits the
  top-level value. Password paths must be absolute and contain no NUL. For WinMCP,
  a configured password file must be readable and have a non-empty first line;
  otherwise helper calls fail closed with `AuthFailed` rather than connecting
  unauthenticated. Omit the path for an intentionally passwordless endpoint.
- Legacy endpoints: an explicit `port: 0` disables VNC; `helper_port: 0` or omitted
  disables WinMCP.
- `helper_port` — legacy WinMCP port (0 or omit to disable helper tools) and only
  applies when no `protocols` object is present.
- `default` — this endpoint is used when tools are called without an explicit `endpoint` parameter

Override the config path with `VNC_MCP_CONFIG=/path/to/config.json`.

Add to your MCP client config (Windsurf, VS Code, Claude Desktop, etc.):

```json
{
  "mcpServers": {
    "vnc": {
      "command": "/path/to/vnc-mcp-server",
      "args": []
    }
  }
}
```

### WinMCP Agent

The WinMCP agent is a separate project: **[winmcp/winmcp](https://pacyworld.dev/winmcp/winmcp)**

Download the installer from the [WinMCP releases page](https://pacyworld.dev/winmcp/winmcp/releases). See the WinMCP README for installation and configuration.

## Security

- VNC connections use standard RFB DES challenge-response authentication
- Helper agent authenticates every TCP connection with the same VNC DES protocol
- No command execution without a successful auth handshake
- Constant-time password comparison prevents timing attacks
- Helper reads password from the VNC server's registry keys — no separate password config needed
- `vnc_run_command` passes commands to `cmd.exe /c` (same security model as RDP or SSH)
- The on-screen indicator makes remote control sessions visible to the desktop user

## Dependencies

**MCP server:**
- Zig 0.15.x (build only)
- OpenSSL libcrypto (DES for VNC auth)
- zlib (RFB Zlib/ZRLE/Tight decompression)
- stb_image_write.h (bundled, JPEG encoding)

## CI/CD

Forgejo Actions workflows on [pacyworld.dev](https://pacyworld.dev/pacyworld/vnc-mcp-server):

- **CI** (`ci.yml`) — builds MCP server on every push to master
- **Release** (`release.yml`) — on tag push (`v*`): builds the MCP server binary and uploads it to a Forgejo release

Release artifact:
- `vnc-mcp-server-freebsd-amd64` — MCP server binary

The WinMCP agent is built and released from its [own repository](https://pacyworld.dev/winmcp/winmcp).

## License

BSD 2-Clause — Copyright (c) 2026, The Daniel Morante Company, Inc.
