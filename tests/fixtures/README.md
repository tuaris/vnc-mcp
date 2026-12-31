# Shared desktop resource schema fixtures

These fixtures are the conformance-verification examples for the M3 desktop
resource contract. MacMCP, NixMCP and LinMCP must reuse them unchanged as
their reference payloads; platform differences are limited to capability
values, opaque ids, geometry/names, `provenance.source`, and optional
source-specific provenance details.

Files:

- `ui.v1.json`: canonical `ui.v1` accessibility/automation tree page with
  pre-order nodes, neutral roles/states/actions/hints, physical framebuffer
  bounds, page cursor metadata and `winmcp.uia` provenance.
- `desktop.features.v1.json`: canonical modern protocol 2 WinMCP endpoint
  feature resource (`desktop.features.v1`), including advertised resource
  support flags, subscription event kinds and limits.
- `desktop.features.v1.legacy.json`: canonical protocol 1 legacy endpoint
  envelope; legacy entries include `transport.features: []`, keep
  `agent.legacy: true`, omit protocol 2 session/monitor fields and advertise
  no stable ids, UI snapshot, window capture, browser support or
  subscriptions.

Conformance contract (enforced by `src/conformance.zig` tests in VncMcp):

- `ui.v1` trees include `schema`, `endpoint`, opaque `window_id`, non-negative
  `revision` (monotonic per window/source across snapshots; consumers
  invalidate on change), RFC 3339 `captured_at` (optional
  `settled_at`/`settle_ms` and page `hints`), `order: "preorder"`, `root_id`,
  `nodes`, `page` (`cursor`,
  `next_cursor`, `limit` 1..2048, `depth` 0..16, `truncated`) and page
  `provenance` (`source` in `winmcp.uia`, `macmcp.ax`, `atspi`,
  `kumikokit`; `source_version`, `agent_version`).
- Every node has an opaque unique `id`, nullable `parent_id` referencing an
  earlier pre-order node, one of the neutral roles (`button`, `checkbox`,
  `combo_box`, `dialog`, `document`, `group`, `image`, `link`, `list`,
  `list_item`, `menu`, `menu_item`, `pane`, `radio`, `scroll_bar`, `slider`,
  `spinner`, `tab`, `tab_list`, `table`, `text`, `text_field`, `tree`,
  `tree_item`, `window`, `unknown`), a `name`, optional
  `description`/`value`/`text_selection`, framebuffer `bounds`, neutral
  `states`, `actions` (`id`, nullable `tool`, `capability`, `hints`),
  neutral `hints` (`sensitive`, `untrusted`, `destructive`,
  `requires_confirmation`) and optional source-specific `provenance`.
- `desktop.features.v1` includes `schema`, RFC 3339 `captured_at`,
  `stale_generation`, `endpoint`, `transport` (negotiated `protocol`, auth
  metadata and an always-present `features` array; legacy endpoints report
  `features: []`), `agent` (`version`, `legacy`), `native`, `commands`,
  `command_families`, `resources` (schemas, stable ids, UI snapshot, window
  capture, browser flags, subscriptions and advertised subscription event
  kinds) and `limits` (256/2048 page bounds, 4/16 depth bounds, 10 s read
  deadline, 100 ms notification coalescing, 64 coalesced queue entries).
- Resource flags mirror the advertised features (`stable_window_ids` from
  `window_identity_v1`; `ui_snapshot` from `ui_snapshot_v1`;
  `window_capture` from `window_capture`; `subscriptions` from
  `notifications`; `cancel` advertises one-way request cancellation frames and
  `binary_channel` advertises the dedicated binary raw-frame channel and
  `stream` advertises the bounded latest-frame capture stream on that channel
  without changing resource flags; native `raw_frame` advertises the agent's raw RGB888
  capture export used by the server's probe/grid/calibrate/burst backend,
  `multi_monitor` advertises indexed per-monitor capture for monitor screenshot
  resources and `virtual_desktop` advertises stitched all-monitor screenshot
  and raw capture with union bounds), and browser flags mirror advertised commands
  (`browser.marionette` from any `browser_*` command, `browser.devtools`
  from any `rdp_*` command). Every modern command appears in exactly one
  `command_families` entry. Legacy endpoints advertise no protocol 2
  resource flags or subscription events.
- Subscription event kinds are `windows_changed`, `clipboard_changed`,
  `display_changed`, `session_changed` and `ui_changed`.

Agents should include these JSON files directly in their conformance suite
(or vendor them byte-for-byte) and assert that their emitted resource payloads
parse against the same allowed vocabularies and bounds. VncMcp owns the
canonical copies until a shared library/repository is extracted when
MacMCP implementation begins.
