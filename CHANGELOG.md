# Changelog

## [Unreleased]

### Added
- **Window move, resize and event-driven wait tools**: `vnc_move_window` (target `window_id` or `title`/`class`/`pid`, required `x`/`y`), `vnc_resize_window` (same selectors, required `w`/`h`), and `vnc_wait_for_window` (selector plus `timeout_ms` 1-60000, default 10000). They call the WinMCP agent `move_window`/`resize_window`/`wait_for_window` commands, reject empty selectors and `window_id` combined with title/class/pid locally, are capability-gated on the advertised command list, return the agent's actual `desktop.windows.v1` snapshot (wait includes `waited_ms`), and feed structured agent errors into `isError` results (including inside `vnc_batch`). The standalone tool deadline for `vnc_wait_for_window` scales with `timeout_ms` plus a 10 s margin and the helper wait deadline uses `timeout_ms + 3 s` (plus a 6 s pre-send capability-probe allowance when the cache is cold); inside `vnc_batch` the wait timeout is clamped to the remaining shared batch deadline (1 s safety margin) and waits with less than 1 s remaining are rejected before sending, so batch window waits return cleanly before the server hard timeout. All three tools are allowed batch steps. Advertised tool count is now 47. Requires WinMCP with the matching window operations commands.

## [0.18.0] - 2026-12-27

### Added
- **Batch/macro tool (`vnc_batch`)**: executes up to 32 ordered steps of existing tools plus bounded `wait_ms` (0-10000 ms) steps in one call. Each step is `{tool|action, arguments?}` or `{wait_ms}`; all steps are validated before the first action runs, unknown fields/tools, nested `vnc_batch` and `vnc_calibrate` are rejected, `stop_on_error` defaults true, and a step may omit `endpoint` to inherit the top-level endpoint. Steps share one overall deadline and cancellation; waits are interruptible. The response is a JSON summary text item with per-step statuses and bounded summaries followed by at most 4 images (8 MiB total base64 cap) with omitted-image counts. Advertised tool count is now 44. Tests cover validation and bounds, 32-step boundary and UTF-8 summary truncation, click/wait/type/key/screenshot workflow, endpoint inheritance/override, malformed-later-step no side effects, stop/continue behavior, structured helper/clipboard/upload errors, image count and byte caps, cancellation/deadline waits and schema count.

### Fixed
- **Structured tool error results**: batchable tool failure paths now return `isError: true` (structured helper `status:"error"` JSON, missing local upload/download files, command/shell timeouts, invalid browser/UI/process arguments and other batchable error paths), so `vnc_batch` classifies step status and `stop_on_error` from structured results instead of text-prefix heuristics. Successful user-controlled text such as clipboard contents beginning with `ERROR:` or `Invalid ` stays a successful result.

### Changed
- **Cursor highlight pointer beacon**: default screenshots now draw an oversized cyan pointer arrow over the composited or RFB pointer with the arrow tip on the hotspot. The beacon has a black outline, white outer rim, soft drop shadow and soft radial cyan glow behind it, replacing the cyan ring/ticks locator that read like the yellow click marker ring. The WinMCP agent and RFB backends share the same arrow geometry, thresholds and glow falloff. Added `doc/cursor-gallery/gallery.html` with a sanitized demo desktop background and interactive scale/shadow previews of the pointer options, with the selected Cyan Beacon design marked. Cursor-highlight tests cover arrow fill, outline, rim, glow, visible-shape draw order, live framebuffer purity, hidden-shape suppression and byte-exact preservation of untouched low-depth RGB565/RGB332 pixels.

## [0.17.0] - 2026-12-26

### Added
- **Agent capture stream burst path**: `vnc_capture_burst` now uses a bounded WinMCP protocol 2 binary-channel capture stream when the agent advertises feature `stream` alongside `binary_channel` + native `raw_frame`. `HelperConnection.streamStart`/`streamGet`/`streamStop` manage the single process-wide latest-frame worker (`stream_start`/`stream_get`/`stream_stop` binary commands; stream frames use type 4 with a 24-byte width/height/format/sequence/timestamp header); the burst loop consumes latest frames at its tick schedule with the same region/scale/quality/payload-cap logic, stops the stream on every exit path, and falls back to per-tick `captureFrame` (or the existing RFB incremental path) when the feature is absent or stream start is rejected. Shared `desktop.features.v1` fixtures include feature `stream`; helper and tool tests cover stream start/get/stop framing, burst stream capture, and rejected-stream fallback.
- **Indexed multi-monitor screenshot resources**: `desktop://{endpoint}/monitor/{n}/screenshot` now requests `screenshot` with a `monitor` index when the WinMCP agent advertises native `multi_monitor` (gated in helper dispatch; protocol 2 only), so monitor selection happens natively without virtual-desktop region cropping. Older agents without the capability keep the legacy region-based capture path. Shared `desktop.features.v1` fixtures include native `multi_monitor`; added resource test verifying the indexed request, metadata, and fallback compatibility.
- **Click confirmation uses agent raw frames**: after an agent-confirmed click, click confirmation prefers the WinMCP protocol 2 binary raw-frame backend (`binary_channel` feature + native `raw_frame`, `cursor=1` with highlight) and encodes the returned RGB888 frame with the shared JPEG encoder. Older agents without the raw backend keep the legacy agent `screenshot` capture path (including its cursor-specific rejection retry), and agent-confirmed clicks still never open an RFB connection for optional confirmation. Added tool test covering the raw click-confirmation request, image content, and absence of legacy screenshot calls.
- **Agent desktop capture backend for annotated tools**: `vnc_probe`, `vnc_grid`, `vnc_calibrate` (start and refine rounds), and `vnc_capture_burst` now capture through a shared frame backend that prefers the WinMCP protocol 2 binary channel (`binary_channel` feature + native `raw_frame` capability) and falls back to RFB when the endpoint has VNC enabled. `HelperConnection.captureRawFrame` lazily connects/authenticates the dedicated binary channel, sends `{"command":"capture_raw"}` frames with strict raw-header/length/dimension validation (handshake frame bound capped at the protocol 32 MiB maximum and binary error JSON capped at 256 KiB), returns owned RGB888 frames or agent rejection messages, and reconnects once on connection failure; binary framing/read deadlines use the existing cancellation/abort checks (a zero deadline selects a bounded one-minute default budget). `image.zig` adds RGB888-native snapshot/probe/grid/labeled-marker encoders so agent frames bypass RFB framebuffer conversion, and `encodeJpegRgb` validates buffer length against the frame dimensions. Calibration coordinate resolution (`currentDims`) follows the same backend selection as capture, using agent `screen_info` primary monitor geometry whenever the agent advertises the raw-frame backend and RFB handshake dimensions only for the actual RFB fallback; calibration refine rejects resolution changes. Burst tracks per-frame snapshot dimensions, rejects mid-burst resolution changes instead of encoding mismatched buffers, and switches remaining ticks to the RFB delta path on a mid-burst fallback. Updated `tests/fixtures/desktop.features.v1.json`/README with `binary_channel` and `raw_frame`. Helper and tool tests cover binary handshake/capture/rejection/channel reuse/reconnect, capability gating (`binary_channel` + `raw_frame`), rejection without RFB fallback, binary preference over configured RFB, RFB fallback (including the incremental burst path counters), dual endpoint calibration status/clear/calibrated coordinates at agent dimensions, calibration refine raw capture and resolution-change rejection, burst resolution-change rejection, calibration cursor mode, and agent-only `screen_info` geometry; the test build compiles `stb_impl.c` with the same UBSan exemption as production so JPEG encoder tests exercise real output.
- **WinMCP cooperative request cancellation**: when validated protocol 2 capabilities advertise `cancel`, helper mux calls that time out or are cancelled after the request frame was fully written send a best-effort one-way `{"cancel":<id>}` frame after retiring the pending id (serialized on the mux writer with a bounded 500 ms wait; a partial cancel write shuts the stream down instead of risking framing desync). Agents without the feature receive no cancel frames, late replies for retired ids remain ignored, and other concurrent requests keep the stream. `enableMuxWithCancel` records the negotiated feature from the capability cache. Tests cover cancel frame emission on timeout, framing/stream usability after cancel, and omission when the feature is absent; the WinMCP side implements cooperative cancellation for `run_command`/`powershell_exec` and dispatch-level early cancellation.
- **Browser MCP resources**: read-only views under `desktop://{endpoint}/browser/...` backed by the WinMCP agent's Marionette and devtools commands: Marionette session state, viewport and element PNG screenshots, element queries and text, devtools state/tabs, console capture, network list/detail (by `seq` or `resource_id`), and live DOM queries. JSON resources use a `desktop.browser.v1` envelope (`backend`, `view`, `endpoint`, `captured_at`, agent `data`) and screenshots return `image/png`. All browser resources are capability-gated on advertised `browser_*`/`rdp_*` commands, reject unknown/duplicate/malformed query parameters with Invalid argument, bound query sizes, and use a `timeout_ms + 10 s` read deadline capped at 60 s. `desktop://{endpoint}/features` now reports `resources.schemas` including `desktop.browser.v1` and `resources.browser` marionette/devtools flags.
- **Browser resource templates** in `resources/templates/list` and static browser resources in `resources/list` for WinMCP-configured endpoints.
- **Feature resource subscription metadata**: `desktop://{endpoint}/features` now reads the WinMCP protocol 2 capability `notifications.events` array into `resources.subscription_events` (empty for legacy or VNC-only endpoints) instead of always reporting an empty list.
- **MCP 2026-07-28 stateless era and resource subscriptions**: requests carrying `_meta["io.modelcontextprotocol/protocolVersion"]` are validated per request; `server/discover` reports supported versions/capabilities/instructions/server info; stateless results include `resultType: "complete"` and `_meta["io.modelcontextprotocol/serverInfo"]` (list/read/discover results also include `ttlMs: 0` and `cacheScope: "private"`); unsupported versions return `-32022` with supported/requested data and removed methods return `-32601`. `subscriptions/listen` acknowledges honored resource URI subsets, forwards coalesced `notifications/resources/updated` invalidations with a 100 ms interval and bounded queues, handles client cancellation, and closes gracefully on shutdown with a completion result and stdio `notifications/cancelled`. Legacy `initialize` clients retain `resources.subscribe: false` and unchanged result shapes.
- **WinMCP event forwarding**: accepted subscription endpoints are probed for protocol 2 notifications support and receive a connection-scoped `subscribe_events` update for the union of active resource event kinds (`"events":[]` clears the subscription when none remain). Helper mux event lines route off the helper reader thread; unexpected helper stream loss invalidates subscribed URIs for that endpoint; a new listen re-probes and re-subscribes. Notification writes use a bounded output queue and writer thread so slow stdout consumers do not block tool dispatch or helper I/O; responses/notifications preserve wire ordering.
- **Shared desktop resource conformance fixtures**: added canonical `tests/fixtures/ui.v1.json`, `desktop.features.v1.json` and `desktop.features.v1.legacy.json` payloads plus a handoff README and Zig conformance tests covering neutral UI vocabulary, unique pre-order node ids, bounds, pagination/revision metadata, always-present transport features, cross-field resource/browser flags from advertised features/commands, command families, subscription event kinds and resource limits for MacMCP, NixMCP and LinMCP reuse. Tests load fixtures from the repository root or relative to the source file and the unit-test run uses the build root as its working directory.

### Changed
- **Agent-only resource gating and template advertisement**: VNC-only endpoints now return the explicit Resource unsupported error for agent-only resources (windows, window detail/screenshots, monitor screenshots, UI trees and browser views) instead of Resource unavailable, and `resources/templates/list` only advertises agent-only templates when at least one configured endpoint enables WinMCP (screenshot/clipboard templates require a VNC or WinMCP endpoint). Agent resource reads continue to avoid opening RFB connections.
- **Read-only browser tools moved to resources**: `vnc_browser_find`, `vnc_browser_text`, `vnc_browser_screenshot`, `vnc_browser_state`, `vnc_browser_console`, `vnc_browser_network` and `vnc_browser_dom` are no longer advertised in `tools/list` (43 tools remain advertised; four browser tools stay tools). Their `tools/call` names remain accepted as compatibility aliases. Tool descriptions and initialize instructions point to `desktop://{endpoint}/browser/...` resources. Initialize instructions map every former read-only tool name to its replacement resource path, and every static resource and template description names the former tool it replaces so agents can discover the alternatives directly.
- **Consolidated Marionette browser actions**: `vnc_browser_navigate`, `vnc_browser_click`, `vnc_browser_type` and `vnc_browser_reset` are folded into `vnc_browser` with `action=navigate|click|type|reset`. The advertised browser tool surface is now four tools: `vnc_browser`, `vnc_browser_eval`, `vnc_browser_devtools_eval` and `vnc_browser_devtools`.
- **MCP image resources carry their own MIME type**: resource reads preserve `image/png` for browser screenshots and `image/jpeg` for desktop captures instead of hardcoding `image/jpeg`.

### Fixed
- **RFB `vnc_screenshot` returned invalid MCP content**: RFB screenshot metadata was previously built in a temporary buffer released before MCP serialization; stale/non-UTF-8 text was serialized as a JSON array of byte values (`[170,...]`) instead of a string, causing MCP clients to reject the result (`invalid_union on content[0]`). `formatRfbScreenshotMeta` returns owned text, and `imageContentWithMeta` now copies metadata into result-owned memory across all image-returning tools.
- **RFB-only clicks falsely reported an unacknowledged marker**: `vnc_click` invoked the WinMCP `click_marker` helper path even when no helper was configured; the helper call failed pre-send and the response still reported `marker request was not acknowledged` on an otherwise successful click and confirmation capture. Marker requests are now sent only when a helper is configured; RFB-only clicks report `Click completed` and return the confirmation capture with the cursor highlight ring when available. Tool and README wording now distinguish the agent yellow marker from the RFB cursor highlight.

### Tests
- Added helper mux tests for typed cancel frame emission on timeout (exact `{"cancel":<id>}` line, late stale reply ignored, concurrent fast and subsequent requests remain usable on one connection) and for omitting cancel frames without the negotiated feature.
- Added unit coverage for subscription state coalescing/interval/backpressure, needed-event-mask/URI matching consistency, URI target parsing/capability gating, legacy notification-event exclusion, and a scripted stdio/MCP test covering stateless discover, validation/errors, subscription acknowledgement/filtering, helper event routing/coalesced notifications and cancellation mask updates (including notification-shaped cancellations with partial `_meta`). Verified end-to-end against a scripted WinMCP mux agent including graceful closure, slow-consumer output backpressure and helper disconnect stale invalidation, and added a writer stop/start ownership test for the output queue.
- Added scripted coverage for browser resource listing/templates, all Marionette and devtools views and queries, canonical query validation, handle/id path validation, capability gating, agent error mapping, `desktop.browser.v1` envelopes, PNG resource MIME, browser feature flags, the 43-tool schema surface and `vnc_browser` action dispatch. Existing desktop resource tests were updated for the added browser resources and templates.
- Added `imageContentWithMeta` metadata ownership regression (overwrites the source buffer before serializing and asserts the JSON text remains a string) and an RFB-only click test asserting no marker request is reported.

## [0.16.0] - 2026-12-26

### Added
- **Per-endpoint protocol configuration**: endpoints accept an authoritative `protocols` object for VNC and WinMCP settings, including WinMCP-only endpoints that refuse RFB calls with `VncNotConfigured`. Legacy `port`/`helper_port` fields remain supported; password paths must be absolute with no NUL, and a configured but unreadable or empty WinMCP credential fails closed with `AuthFailed` instead of connecting unauthenticated.
- **Agent-first scroll, clipboard, paste, and click confirmation**: pointer scroll, clipboard set/paste, and click confirmation prefer the WinMCP agent when its capabilities allow, with RFB fallback and bounded deadlines across helper and RFB transports. Stateful RFB input calls release tracked keys/buttons on failure or cancellation; click confirmation accepts agent captures and reports marker acknowledgement boundaries.
- **Endpoint-aware desktop MCP resources**: `desktop://{endpoint}` and its screenshot, monitor screenshot, windows, UI tree, and clipboard resources expose live endpoint state and require negotiated WinMCP capabilities for agent-backed fields. RFB clipboard reads return the last observed `ServerCutText` observation, invalidating unrepresentable or oversized updates, and malformed/framed replies fail closed.
- **WinMCP capability negotiation and gating**: protocol 2 capability probes are validated, cached per live helper stream generation, serialized per endpoint, rechecked before target dispatch, and refreshed per composite resource read; commands and native features (`screenshot`, OCR, cursor composition) are gated with explicit unsupported-command/native or probe-phase errors while legacy agents keep compatible fallbacks.
- **WinMCP protocol 2 request multiplexing** — when validated capabilities advertise both `request_ids` and `concurrent_requests`, the persistent helper connection enables a per-stream reader and dispatches concurrent tool calls with positive `id`s (bounded to 16 in flight, serialized writes, out-of-order response matching, strict echoed-id/envelope validation with duplicate-field rejection, echoed `id` stripped before existing tool processing). The call's cancellation/deadline remains effective through the first successful frame byte; after that a fixed 30-second transport write budget completes or retires the frame independently of the owning call so a cancelled writer cannot corrupt or tear down the shared stream. When a tool call times out while its mux frame write is still in progress, MCP reports the unknown-delivery warning immediately (verify before retrying) without waiting for the frame writer. The reader scans incoming bytes incrementally (linear time for fragmented large replies), releases exceptional high-water buffer capacity after a large reply while preserving a trailing partial frame, applies the 32 MiB cap consistently to raw bytes before LF including segmented CRLF, retires only the owning pending id on timeout/cancel, discards late replies for retired ids, shuts the peer socket down immediately on terminal reader failure with refcounted final close, and attributes `ResponseTooLarge` to the parsed id when possible. Ids are never reused within a stream. Protocol 1 and protocol 2 featureless agents keep the serialized no-id legacy path. Cancellation of the agent-side command and asynchronous notifications remain planned follow-ups (documented in `doc/AGENT_PROTOCOL.md`).

### Tests
- Scripted helper and MCP tests cover out-of-order protocol 2 multiplexing, legacy protocol 1/featureless v2 no-id fallback, timeout retirement keeping the shared stream usable while dropping stale replies, per-call cancellation isolation with a late stale response, deterministic cancellation before first-byte readiness and mid-frame cancellation between frame stages, MCP-level stalled mux frame timeout reporting unknown delivery immediately, terminal reader failure closing the peer socket, strict malformed/duplicate echoed-id rejection, segmented CRLF/exact-cap response framing, and linear scanning of fragmented large replies with receive-buffer high-water release.

## [0.15.0] - 2026-12-13

### Added
- **Mouse cursor rendering via the cursor pseudo-encoding**: the RFB client now decodes cursor rectangles: cursor pixels followed by a per-pixel validity bitmask (per rfbproto; a zero-sized rect hides the pointer). Per rfbproto and RFC 6143 7.8.1 the rect x,y is the cursor hotspot (xhot/yhot), the offset within the shape that sits on the pointer, not a desktop position. This encoding carries no screen position, so the client places the shape so the hotspot lands on its pointer position estimate: recorded only after an RFB pointer command (`vnc_move_mouse`, `vnc_click`, `vnc_drag`, `vnc_scroll`) has reached the server, and refreshed by a helper-driven move, click or drag in the same coordinate space only when WinMCP replies with status ok (the reply echoes the requested coordinates, so it stays an estimate); an explicit rejection or unusable reply commits nothing and the rejection is surfaced, while an unreachable helper falls back to an RFB pointer event. The -239 encoding is requested lazily (the handshake offers Raw only, and -239 is added after the first successful RFB pointer command): servers such as LibVNCServer stop drawing the cursor into Raw pixels once they see -239, so requesting it before a position estimate exists would lose the server-rendered pointer from captures; while it is not requested, read-only sessions and the first frames after a connect or reconnect keep showing the server-drawn pointer. With no estimate the shape is not drawn, there is nothing to anchor the hotspot to. Trade-off: once the client has commanded a pointer, a cursor moved by a human at the console is painted at the last commanded position because the encoding carries no position; before the first command the server-rendered cursor shows as-is. Compositing happens on a per-call copy of the framebuffer (`vnc_screenshot`, the screenshot resource, `vnc_probe`, `vnc_grid`, `vnc_capture_burst`, click confirmation), so the live framebuffer stays pure server state and composited pixels never leak into screen content or incremental-update coverage. Masked-in pixels are copied byte-for-byte, so low-depth formats (RGB565, RGB332) keep exact colors instead of an 8-bit round trip. Cursor rects are bounded before allocation (dimension > 512 or payload > 1 MiB drops the connection; the pool reconnects on next use), and `Client.disconnect()` is now idempotent so a mid-stream drop plus pool eviction cannot double-close the socket. Calibration captures stay cursor-free on purpose: the pointer would pollute marker measurement.
  - Field survey (2026-12-11, all registered endpoints): win11-dev's TightVNC-class server sends no cursor updates even when requested (that target needs agent-side compositing, tracked separately); the three endpoints that do send shapes (krfb, freebsd-desktop, Haiku) report hotspot metadata, which under the corrected reading is anchored to the commanded pointer position instead of being treated as a fabricated screen position.
- **Browser debugging over the devtools protocol (requires WinMCP >= 0.9.0)**: five tools on top of the agent's new `rdp_*` commands, which attach to the Firefox/Bloom devtools server (`--start-debugger-server`, default port 6000) alongside Marionette.
  - `vnc_browser_console`: captured console messages, uncaught errors and promise rejections with stacks, and page lifecycle events, read incrementally by `since` with level, source and text filters.
  - `vnc_browser_network`: captured requests (status, MIME, sizes, timings, security). With `seq` it returns one request's headers, cookies, post data, timings, security info and response body (`body_max`).
  - `vnc_browser_dom`: CSS queries of the live DOM with unique selector, XPath and optional outerHTML.
  - `vnc_browser_devtools_eval`: console-evaluator JS that awaits promises and reports exceptions and rejections.
  - `vnc_browser_devtools`: connection, tab and navigation control (`state`, `tabs`, `select_tab`, `navigate`, `back`, `forward`, `reload`, `clear`, `disconnect`), plus `enable_profile` to write the required devtools prefs into a profile.

### Fixed
- **Oversized agent responses desynced the helper stream**: a response over 4 MB was cut off and returned as complete, leaving its tail in the socket to be read as the next call's response. A response ended by EOF before its newline was also returned as success, and the read loop's error paths freed the buffer twice. Responses now have a 32 MB cap. Exceeding it fails the call with a clear message, drops the connection and is not retried. EOF mid-line is a connection failure.
- **Memory leaked on every tool call (#25)**: tool results and agent reply buffers were never freed, and `tools/list` leaked its tailored descriptions. Each call now runs in a per-call arena that is released after the response is sent. A worker detached after the 45 s safety timeout owns its context instead of writing into freed memory. A handshake-only session now reports no leaks at shutdown.
- **Apple Remote Desktop (RFB 3.889) compatibility**: the 3-digit minor version no longer overflows the version parser, and ARD's big-endian pixel data is decoded correctly despite its little-endian pixel format advertisement.
- **`vnc_calibrate` crash on `action=commit`**: the pending solution was owned by the freed per-call arena, so committing it (or the no-room refine path) ran a use-after-free/double-free in the allocator. The solution is now allocated from the global allocator, `calResetPendingP` is the sole owner of the residuals, and the refine path ranks residuals before freeing them. Two lifecycle regression tests cover submit+commit across arena teardown and refine residual reads.
- **The R6 timeout cancelled every session, not the timed-out call**: the safety timeout shut down all pooled helper sockets, so one stuck call dropped other sessions' connections, and a worker detached after the timeout could outlive the pools and registry it was still using. Each call now tracks the connections it acquires and the timeout shuts down exactly those; the worker unwinds through its own error paths. Detached workers are counted: shutdown waits for them and, if one refuses to stop, leaks the shared state instead of freeing it under the worker. Pooled entries are heap-allocated behind a mutex, so pointers handed to a worker survive a rehash or a concurrent reconnect.
- **A delivered command could be replayed after a lost reply**: a connection failure while reading the response (EOF mid-reply, send failure) counted as "never delivered" and was retried on a fresh connection, re-running commands that may already have executed — a second click, a second kill. Retry now happens only when the request never reached the socket; read timeout, send failure, EOF mid-reply and oversized replies all mean the command may have run, and the result says so ("verify its effect before retrying") instead of blaming an unavailable agent.
- **Pooled sockets kept a previous call's read timeout**: SO_RCVTIMEO was overridden only when a caller passed a custom timeout, so a long devtools call left its deadline on the pooled socket and a later default call inherited it. The effective timeout (the caller's, or 30 s) is now applied to every request.
- **`vnc_browser_dom` deadline ignored the match count**: the agent issues one selector request per matched node (selectors default on), but the transport budget was a flat 12 requests, so `all=true` queries died mid-stream. The budget now scales with the schema's own limit (base 6, +1 for the items fetch, +2 per node with selectors, +2 for outerHTML), bounded by the 900 s transport cap.
- **`vnc_calibrate` kept a stale, committable solution across resubmit and refine**: overwriting the stored solution leaked the previous residuals, and a refine round left the superseded fit committable while the new markers were being measured. Overwrites release the old residuals, a refine round invalidates the stored solution until the next submit re-solves, and all calibration actions are serialized by a mutex (the pending state is process-global).

### Tests
- Loopback fake-server tests: the handshake asserts `SetEncodings` offers Raw only and that -239 arrives in a second `SetEncodings` after the first pointer command; a negotiation regression check asserts the first capture without input keeps a server-embedded cursor and requests no -239 before any position exists; cursor tests cover hotspot-anchored stamping at the commanded pointer position (including a shape arriving with no commanded position not being painted), right/bottom and left/top edge clipping, mask-gated stamping into the composited copy, wholesale shape replacement, the pristine live framebuffer, hide-on-zero-size, byte-exact RGB565 and RGB332 stamping, and the payload-budget disconnect.
- Helper and devtools tests: oversized agent reply cap and mid-line EOF failure against a fake agent; the devtools plan table mapping each tool to its `rdp_*` command; deadline scaling from `timeout_ms` and request count, including the dom budget's match-count scaling.
- Cancellation and lifecycle tests: request-scoped shutdown (a cancelled call's sockets are shut down while another call's connection keeps serving); detached-worker quiescence blocking teardown until the worker finishes; a half-reply agent proving a delivered request is never replayed; calibrate resubmit replacing the stored solution and refine invalidating it.

## [0.14.1] - 2026-09-27

### Changed
- **Compact tool definitions** — tightened tool and parameter descriptions and dropped ones that only restate the parameter name, cutting `tools/list` from ~10.1k to ~8.2k tokens. Each tool definition stays self-contained (e.g. every `endpoint` param states the default-endpoint fallback). Parameter names, types, and required lists are unchanged.

## [0.14.0] - 2026-09-26

### Added
- **`vnc_shell` named sessions + cross-client concurrency (requires WinMCP ≥ 0.8.0)** — `session` (default `"default"`) selects an independent persistent PowerShell process: concurrent clients on different names never block each other. `wait_ms` grants a bounded queue behind a busy holder; without it a busy session fails fast with a `session_busy` error naming the holder (client ip:port), how long it has held, and a preview of what it is running — no more whole-loop hangs from a long script in another IDE window.
- **`vnc_shell_state` tool** — reports every PowerShell session the agent owns (name, pid, uptime, exec_count, cwd; busy sessions add holder/held_ms/script_preview). Never blocks behind a running script.

### Fixed
- **Stale first frame in `vnc_capture_burst` (and possibly the RFB `vnc_screenshot` fallback)** — burst ticks and screenshot flush-loop kqueue timeouts could retire a tool call with a server-owed response to an incremental `FramebufferUpdateRequest` still in flight. RFB has no request/response correlation, so the next call's non-incremental baseline blindly consumed that straggler delta: `receiveUpdate()` returned with a partially-stale framebuffer and frame 1 of the burst showed the screen as of the previous call. The client now keeps a FIFO of outstanding requests and treats a received update as a complete frame only when it answers a non-incremental request or its rects cover the whole framebuffer. New `Client.syncFullFrame()` drives all baselines (burst + `screenshot()`), consuming stragglers first; a bounded `Client.drainInflight()` at the end of burst/screenshot returns the pooled connection quiescent for the next call.
- **All-black burst/screenshot frames from a cold VNC server** — a TightVNC-class server answers a new or long-idle client with a blank frame until its desktop poll cycle catches up; `vnc_screenshot` rode out the cold period through its long multi-request exchange but the burst's single quick baseline did not, so bursts could return all-black frames for a live desktop. New `Client.syncSettledFrame()` re-syncs (3 retries, 300 ms settle) whenever the baseline decodes all-black, used by both the burst baseline and `screenshot()`; if the frame is still black the burst response carries a WARNING line instead of presenting it as truth.

### Tests
- First real unit tests in the repo: a loopback-TCP fake-server regression test proving `syncFullFrame()` skips a stale straggler delta before the baseline (fails against the old pattern, which returns the stale frame), plus a `drainInflight()` coverage test. `main.zig` now pulls tests in via `refAllDeclsRecursive` (lazy analysis otherwise discovers zero tests in imported files), and the build `test` step links libcrypto like the exe module.

## [0.13.0] - 2026-09-24

### Added
- **Structured browser tools over the agent's shared long-lived Marionette session (requires WinMCP ≥ 0.7.0)** — `vnc_browser_navigate` (load a URL in the current tab; returns final url/title), `vnc_browser_find` (CSS selector default, plus `xpath`/`id`/`tag` strategies; `all=true` returns up to 64 handles instead of erroring on no match), `vnc_browser_click` / `vnc_browser_type` / `vnc_browser_text` (operate on handles from find), `vnc_browser_screenshot` (viewport PNG, or element PNG when a handle is passed), `vnc_browser_reset` (tear the session down; next op re-establishes), `vnc_browser_state` (alive, port, context, ages, cmd count, url/title probes). Element handles are session-scoped and round-trip across calls — multi-step find → click/type workflows no longer need hand-written JS. Handles die on navigation, on session re-establish (browser restart, 60-min idle reap, reset, mid-command reconnect — flagged via `session_established`), or DOM removal; reuse then errors with Marionette's own `stale element reference`. `vnc_browser_eval` stays the JS escape hatch: Marionette accepts only one client connection, so while the shared session is alive the agent transparently multiplexes eval onto it (fresh sandbox per script, envelope unchanged); with no shared session it uses its own per-call connection as before.

## [0.12.0] - 2026-09-24

### Added
- **`vnc_browser_eval` tool (requires WinMCP ≥ 0.6.0)** — evaluates JavaScript in the target's Firefox/Bloom browser over the Marionette remote agent (`localhost:2828`). Attaches to the browser the user is actually running (real profile, live state) — the Phase 8 path from `doc/browser-control-decision.md`. `context="content"` (default) targets the current tab; `context="chrome"` runs browser-privileged JS. Response: `error` (Marionette error object or null), `value` (script result as JSON), `elapsed_ms`. Per-call Marionette session (connect → NewSession → optional SetContext chrome → ExecuteScript), so no dangling browser state.
- **`vnc_shell` tool (requires WinMCP ≥ 0.6.0)** — `shell="powershell"` (default) runs `script` in the agent's persistent PowerShell session: `$variables`, `Set-Location`, and imported modules survive across calls, and PowerShell pipelines/quoting are never mangled by `cmd.exe` parsing. `shell="cmd"` routes to the stateless `run_command` path, which remains the escape hatch. Response data: merged `output`, `exit_code` (`$LASTEXITCODE` at end of script — sticky within a session, null only before any native command has run), `elapsed_ms`, `timed_out`, `session_restarted`. Tool deadline scales with `timeout_ms` (clamped 1000–600000) the same way `vnc_run_command` does.

### Docs
- **`doc/browser-control-decision.md`** — records the browser-control choice: direct Marionette client in C over the Firefox/Bloom remote agent (`:2828`) first; issue #15 (geckodriver/chromedriver REST proxy) kept open as the Chrome-capable fallback. Includes the source-verified correction that geckodriver contributes no input fidelity of its own (all click/action machinery lives in the browser's Marionette server) and that `navigator.webdriver` is true under both paths at runtime.

## [0.11.0] - 2026-09-23

### Added
- **`vnc_ui_click_element` / `vnc_ui_element_text` disambiguation (requires WinMCP ≥ 0.5.2)** — name matching is exact by default; new `match` ("exact"|"substring") and `index` params. Multiple matches without `index` now fail closed: no click happens and the response returns `matches` plus `candidates` with bounding rectangles; retry with `index` or aim `vnc_click` at a candidate rect. Drop: the stale "partial name matching may activate the WRONG element" instructions warning, replaced by the ambiguity rules.
- **`vnc_capture_burst` tool (#21)** — captures 1–30 frames at a fixed interval (50–5000 ms) in a single call for transient UI states (toasts, hover highlights, auto-dismissing dialogs) that outrun a screenshot round trip. RFB-efficient: one non-incremental baseline frame, then incremental update requests; between ticks the interval wait pumps arriving deltas via kqueue instead of blind sleeping. Frames are region-snapshotted (`region_*` params, framebuffer pixels) and uniformly downscaled (`scale`, default 0.5) at tick time — the framebuffer mutates in place — and JPEG-encoded afterwards; quality is automatically degraded if the response payload cap (6 MB raw JPEG) is exceeded. Response carries per-frame timestamps in ms from burst start. Validated live against freebsd-desktop: 200–500 ms pacing holds per-tick; an Applications-menu dropdown state was captured across consecutive frames mid-burst.

### Fixed
- **Agent DXGI screenshot re-enabled** — `vnc_screenshot` and the `vnc://screenshot` resource again prefer the WinMCP agent's DXGI capture (real pixels verified on a healthy console session; the earlier black frames were session-state-dependent, not a code defect). New guard: a suspiciously small JPEG payload (<32KB decoded ≈ all-black frame) is rejected and the call falls back to the RFB framebuffer, so a black frame can never be returned. Agent-path responses are tagged "(WinMCP agent DXGI capture)".
- Removed stale "frame may be up to 500ms stale" warning from the `vnc_screenshot` tool description — superseded by the kqueue-based adaptive capture (converges to a stable frame), matching the instructions rewrite in 0.5.0.

## [0.10.0] - 2026-09-21

### Added
- **`vnc_calibrate` tool (#23)** — per-(client, endpoint, resolution) coordinate calibration. A calibration round places numbered markers at known framebuffer positions (`action=start`); the agent reports where each marker appears in the image *as displayed to it* (`action=submit`); a least-squares transform (fb = a·obs + b per axis) is solved with RMSE reported; above 4px a refine round places additional markers near the worst outliers (up to 5 rounds); `action=commit` persists to `~/.config/vnc-mcp/calibration.json` (atomic tmp+rename), `status`/`clear` inspect and delete. Records are valid indefinitely until re-calibrated.
- **Calibration identity from `clientInfo`** — the server now reads `params.clientInfo` at `initialize` and keys calibrations as `sha256(client_name | endpoint_id | WxH)[:16]`. `clientInfo.version` is never hashed, so client updates do not invalidate records. Generic or missing identities cannot save calibrations. Raw handshakes are logged to `~/.config/vnc-mcp/client-log.jsonl` (one line per process) as the empirical record of which names each agent sends.
- **`coordinate_space` parameter** on `vnc_click`, `vnc_drag`, `vnc_move_mouse`, `vnc_scroll`, `vnc_probe` — `"framebuffer"` (default, unchanged behavior) or `"calibrated"`, which maps image-space coordinates to framebuffer pixels via the saved record. Missing or resolution-stale records are a hard error naming `vnc_calibrate` — never a silent wrong click.
- **Calibration status notes in responses** — `vnc_screenshot`, `vnc_probe`, `vnc_grid`, and `vnc_click` responses carry a `Calibration:` line reflecting the requesting client's state (ACTIVE/STALE/ABSENT) for that endpoint and resolution.
- **Client-conditioned tool descriptions** — `tools/list` now appends a calibration clause to the spatial tools' descriptions based on the requesting client's calibration state (schema is no longer served as a static blob).
- **Client-conditioned `instructions`** — clients with saved calibrations receive instructions that drop the pre-calibration coordinate workarounds in favor of the calibrated-space contract.
- **Upload byte verification (#22)** — `vnc_upload_file` compares the agent's reported byte count to the local file size and fails loudly on mismatch instead of reporting success for truncated files.

### Fixed
- **Helper connect hangs (~75s) when the agent is down** — `connect()` now uses non-blocking connect + kqueue `EVFILT_WRITE` with a 5s timeout instead of blocking on the kernel SYN retransmit chain. Agent-down helper calls now fail over to RFB input in ~5s instead of freezing the MCP session.

### Changed
- The `initialize` instructions now state explicitly that clicks are inaccurate until calibration is done (uncalibrated clients).

## [0.9.1] - 2026-08-08

### Fixed
- **Server crash on helper re-authentication (#20)** — `HelperConnection` stored the caller's password slice by reference while `callHelperWithTimeout` freed it on return; re-authenticating after an idle-dropped helper connection read freed memory and segfaulted (`VncAuth.encrypt` `@memcpy`), killing the server (`transport error: transport closed` client-side). `HelperConnection` now owns a duped copy, freed by a new `deinit()`.

## [0.7.0] - 2026-05-17

### Added
- **Agent-first screenshot (Phase 6)** — `vnc_screenshot` now prefers the WinMCP agent's native DXGI Desktop Duplication capture when available, falling back to VNC framebuffer when the agent is unreachable or has no native DLL. DXGI screenshots are faster (no VNC protocol overhead) and capture the desktop directly. Resolution metadata is obtained from the agent's `screen_info` command when the screenshot returns full-screen dimensions.
- **Native OCR** — `vnc_ocr_region` now works via the WinMCP agent's native WinRT `Windows.Media.Ocr` implementation. No longer stubbed.

### Removed
- **Helper source code** — the `helper/` and `installer/` directories have been removed. The WinMCP agent is now a separate project at [winmcp/winmcp](https://pacyworld.dev/winmcp/winmcp) with its own build system, CI, and releases.
- **`zig build helper` step** — the MCP server build no longer cross-compiles the Windows agent. Use the [WinMCP releases](https://pacyworld.dev/winmcp/winmcp/releases) instead.
- **NSIS installer from release workflow** — releases now only contain the MCP server binary. The WinMCP installer is published from its own repository.

## [0.6.0] - 2026-05-16

### Added
- **SendInput backend switch (Phase 4)** — `vnc_click`, `vnc_key_press`, `vnc_type_text`, `vnc_move_mouse`, and `vnc_drag` now prefer the WinMCP agent's native `SendInput` commands when available, falling back to VNC RFB events when the agent is unreachable. Provides more reliable input injection with full Unicode support.
- **MCP resources support** — `resources/list` and `resources/read` protocol methods implemented. `vnc://screenshot` exposed as a resource returning full-resolution JPEG with resolution metadata.
- **`vnc_click` coordinate provenance parameters** — new `used_full_resolution` (bool) and `coordinate_source_resolution` (string) parameters. Cognitive forcing functions that make the agent declare its coordinate basis before clicking.
- **DXGI screenshot sync** — helper agent gains native DXGI Desktop Duplication screenshot via `winmcp-native.dll` (Phase 3).
- **Native DLL scaffold sync** — helper agent loads `winmcp-native.dll` at startup via `LoadLibrary`/`GetProcAddress` with graceful degradation if absent (Phase 2).

### Changed
- **Helper agent rebranded to WinMCP** — all helper source files, binary, installer, and internal identifiers renamed from `vnc-helper` to `winmcp`. Output binary is now `winmcp.exe`. Install directory is `Program Files\WinMCP`. Registry key, firewall rule, mutex, and window classes all updated.
- **PowerShell scripts removed** — `vnc-uia.ps1` deleted (replaced by native COM in v0.5.0-rc3). `vnc-ocr.ps1` deleted (stub returns error pending native DLL, see #14). Installer no longer ships PS1 files.
- **OCR tool stubbed** — `vnc_ocr_region` returns an error until the native DLL OCR is implemented (#14).
- **MCP tool names unchanged** — all `vnc_*` tool names preserved for backward compatibility.
- **Agent protocol v1.1** — documents native input commands (`mouse_click`, `mouse_move`, `mouse_drag`, `key_press`, `type_text`).

## [0.5.0] - 2026-05-13

### Added
- **`vnc_registry_read` tool** — read any Windows registry value (REG_SZ, REG_DWORD, REG_QWORD, REG_BINARY, REG_MULTI_SZ, REG_EXPAND_SZ). Returns typed data with automatic formatting.
- **`vnc_registry_write` tool** — write registry values (REG_SZ, REG_DWORD, REG_EXPAND_SZ). Creates keys if they don't exist.
- **`vnc_registry_list` tool** — enumerate subkeys and values under a registry key with types and sizes.
- **`vnc_list_processes` tool** — list all running processes with name, PID, parent PID, and thread count via `CreateToolhelp32Snapshot`.
- **`vnc_kill_process` tool** — terminate a process by PID or executable name (case-insensitive name matching).
- **`vnc_list_services` tool** — list all Windows services with service name, display name, and current status.
- **`vnc_service_control` tool** — start, stop, or restart a Windows service by name. Handles already-running/already-stopped states gracefully.

### Changed
- **34 total MCP tools** (was 27).
- **Native UI Automation (#10)** — rewrote all 3 UIA tools (`vnc_ui_tree`, `vnc_ui_element_text`, `vnc_ui_click_element`) in native C using COM `IUIAutomation` interfaces. Eliminates 1–2s PowerShell startup latency. Fixes `$Pid` variable collision crash, empty text return, and non-working menu clicks. `vnc-uia.ps1` is no longer required at runtime.
- **Agent instructions rewritten** — clearer coordinate scaling guidance (CRITICAL section), grid/probe promoted as primary targeting method, `ui_click_element` reliability warning added, stale screenshot warning removed (fixed by kqueue P3). Condensed from 12 rules to 10, reduced from ~870 to ~590 tokens.

### Fixed
- **`vnc_ui_tree` crash** — PowerShell's read-only `$Pid` variable collided with the script parameter. Now uses native COM, no variable conflicts.
- **`vnc_ui_element_text` empty data** — Win32 Edit controls return empty BSTR from ValuePattern. Now falls through to TextPattern, then Name property.
- **`vnc_ui_click_element` no effect** — InvokePattern now fires correctly via direct COM calls. Menus, buttons, checkboxes, dropdowns all work.

## [0.4.0] - 2026-05-13

### Added
- **`vnc_grid` tool** — overlay a labeled coordinate grid (columns A–P, rows 1–12) on a screenshot and return center pixel coordinates for every cell. Dramatically reduces the number of tool calls needed to target UI elements.
- **`vnc_manage_window` tool** — minimize, maximize, restore, or close a window by title, class name, or PID. Completes the window management suite alongside `vnc_set_active_window`.
- **Tool call timeout (R6)** — all tool executions are wrapped in a 45-second deadline. If a tool stalls (e.g., dead VNC connection), the MCP server returns an error instead of hanging the IDE indefinitely.
- **5×7 bitmap font** — built-in pixel font (A–Z, 0–9) for server-side text rendering on screenshots at configurable scale.
- **Agent instruction #11** — guidance for using `vnc_grid` in the coordinate discovery workflow.

### Changed
- **Marker contrast (#16)** — probe and click markers now render with a 2px black outline before the yellow fill. Markers are clearly visible on both light and dark backgrounds.
- **Version string** — server now correctly reports its version (was stuck at 0.1.0).

### Fixed
- Grid labels use outlined text (white on black) for readability against any background.

## [0.3.0] - 2026-05-13

### Added
- **`vnc_probe` tool** — place a yellow marker at specific coordinates on a screenshot without clicking or interacting with the remote desktop. Server-side rendering only.
- **Resolution metadata** — screenshots include "Resolution: WxH pixels" text content, giving AI agents the actual pixel dimensions for accurate coordinate computation.
- **Agent instructions #9–#10** — one-axis-at-a-time coordinate refinement; honest probe evaluation before clicking.

### Changed
- Screenshot tool description updated to warn about staleness and recommend helper tools.
- Instructions explicitly prohibit visual coordinate estimation from scaled screenshots.

## [0.2.0] - 2026-05-13

### Added
- **`vnc_set_active_window` tool** — activate/focus a window by title substring, class name, or PID. Uses `AttachThreadInput` trick to bypass Windows foreground lock.
- **`vnc_helper_clipboard_get` / `vnc_helper_clipboard_set` tools** — read/write Windows clipboard via Win32 API (CF_UNICODETEXT) for full Unicode support.
- **Single-instance enforcement** — named mutex prevents duplicate helper agent processes.

### Fixed
- **Download trailing byte (#13)** — `calcSizeUpperBound` returned 1–2 extra bytes; now computes exact size from base64 padding.
- **Paste reliability (#3)** — mitigated by new helper-based clipboard tools that bypass VNC protocol limitations.
- **Focus steal (#11)** — `AttachThreadInput` workaround for `SetForegroundWindow` failures.

## [0.1.0] - 2026-05-13

### Added
- **Stale screenshot fix** — kqueue-based adaptive capture replaces blind 500ms sleep. Converges to fresh frames via incremental update requests.
- **Click marker auto-destroy** — fixed thread affinity bug (PostMessage to GUI thread for timer-based window lifecycle).
- **Stale helper socket detection (R3)** — kqueue `EVFILT_READ` with zero-timeout for instant EV_EOF detection on dead connections.

### Fixed
- Click marker windows weren't destroyed after timeout (thread affinity).
- Helper socket hang on restart (30s SO_RCVTIMEO replaced by kqueue probe).

## [0.1.0-alpha] - 2026-05-12

### Added
- Initial release: 21 MCP tools (9 VNC + 7 helper + 3 UI Automation + OCR + clipboard_get).
- Pure Zig RFB client with DES authentication.
- Windows helper agent (C, cross-compiled) with system tray, on-screen overlay, persistent connections.
- VNC tools: screenshot, click, drag, move_mouse, key_press, type_text, clipboard_set/get, paste_text, list_endpoints.
- Helper tools: cursor_position, window_list, active_window, run_command, screen_info, upload_file, download_file.
- UI Automation: ui_tree, ui_element_text, ui_click_element (via PowerShell).
- OCR: ocr_region (via PowerShell Windows.Media.Ocr).
- Visual click confirmation with yellow marker overlay.
- NSIS installer with firewall rule and startup registration.
- Forgejo Actions CI/CD pipeline.
