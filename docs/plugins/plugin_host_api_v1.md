# Plugin Host API v1 (WASM Execution Boundary)

This document defines version 1 of the deterministic plugin request/response
contract. It is not the WASM ABI version: current external packages use
`hivra_host_abi_v2` and the `hivra_*_v1` exports below.

## Scope

- WASM bytecode execution through the bounded `wasmi_v1` runtime for resolved
  external packages.
- Explicit method and capability checks before invocation.
- Pair-scoped calls blocked unless the local pair snapshot is signable and the
  required attestations bind both roots to that snapshot.

The host does not grant plugin storage, Ledger writes, transport access, or
provider effects merely because a WASM call succeeds.

The design basis is owned by `docs/product-axis.md`. The contracts below
describe the implemented 1.x surface, not the permanent extent of the owner's
possible capabilities. Fixed view sizes and installation-wide cleanup remain
current limits; package policy does not become universal host policy.

## Unified Capability API: Protocol 2

The maintained 1.x workspace implements the common operations below using the
existing bounded JSON ABI. Protocol 2 is a capability protocol version, not
activation of Hivra 2.0. Jack uses this path. The old Jack provider adapter,
host financial preflight, normalization and host-selected continuations are
removed. Moltbook uses the common path without a storage capability.
Built-in Capsule Chat uses the Capsule relationship and delivery runtime.

Workspace activation admits only the supported common capability set. Retired
named service capabilities remain readable in archived package metadata for
backup/removal, but do not authorize opening or invoking that package. Readiness
and execution use the same contract decision; the owner sees an update request
instead of a private WASM schema error. This does not restore a retired adapter
or reinterpret saved package state.

An installable manifest may provide `display_name` (a non-empty string up to
128 characters). The existing installed record uses that package-owned name;
identity, replacement and grants continue to use `plugin_id` and package digest.
Older manifests retain their derived label. Names do not add an API operation
or require product-name mappings in Capsule.

A manifest may declare `"icon_path": "plugin/icon.png"`. The ZIP must then
contain a static PNG at that path, up to 512 KiB and 512 pixels per side.
The host validates the image before installation and caches it by the
package's SHA-256 digest. Without `icon_path`, the launcher shows a generic
icon. Icons grant no capabilities.

### Responsibilities

| Owner | Responsibility |
| --- | --- |
| Core + Ledger | Capsule identity, owner authority and relationship facts, validated domain commands and canonical projections |
| Host/runtime | Package isolation, owner-grant enforcement, network/TLS and crypto execution, protected credential application, scheduling, generic presentation and optional opaque storage |
| WASM package | Service API rules, request construction, response interpretation, strategy, workflow, reconciliation, settings, private checkpoints and view contents |
| External service | Facts about its own account, accepted operations and results; these are not Hivra domain facts |

Dependencies point from packages to common host contracts and validated Core
operations. The host must not depend on package-private schemas, strategy
commands or a named product's workflow. Access to Core never bypasses its
invariants; granting a plugin network access does not grant identity signing
or direct Ledger writes.

### One Request/Result Path

Reuse the existing JSON invocation and continuation mechanism:

```text
owner action or authorized scheduled wake
  -> package decides and constructs a capability request
  -> host checks the current grant and executes the permitted operation
  -> transport result returns to the package-selected continuation
  -> package interprets the result and decides its next step
```

For network operations the package supplies the destination, method, parameters
or body, scoped credential reference and its own correlation/continuation data.
The host checks current package access before opening a protected credential,
rechecks authority at dispatch, applies authentication there, and returns bounded HTTP
status/body or a transport failure. It must distinguish a proven non-dispatch
from an uncertain outcome; it does not invent a provider receipt or silently
retry a possibly delivered mutation. Provider status and business errors are
interpreted by the package, not normalized into host-owned product lifecycles.

Extract shared authentication from existing Bearer and HMAC implementations
first. Protected material is applied only to the permitted destination and
request; it never becomes plugin output or a reusable arbitrary signing oracle.
Redirects must not carry credentials outside the granted destination. Service
paths, payload formats, parsing and retry/rate-limit policy belong to the
package. Common resource bounds remain host concerns. A genuinely unsupported
authentication/system primitive may extend this boundary; adding a service
using supported primitives does not justify another host adapter.

### Owner Authorization

Installation admits code, not unrestricted secret or network access. Owner
configuration and Start can grant one complete autonomous workflow. The host
binds access to the Capsule, installed package, destination/credential scope,
execution host and chosen duration/revocation terms. It checks that authority
at dispatch without judging the package's product decision or asking for each
step again. Replacement does not silently inherit broader permission.

The package owns trading rules such as margin, zones and stops, or publication
rules such as reply selection and challenge handling. The common API must not
encode these as universal business checks. It guarantees access enforcement,
not independent strategy correctness or a maximum financial loss. Migration
must not silently reinterpret an existing risk-scoped grant as a broader
network grant; the owner must see and authorize the changed terms.

Partial Stop, if a package offers it, is a package workflow choice. Full host
revocation blocks new dispatches in the revoked scope without service keys or
service availability; it cannot undo an admitted request or an exchange order.
The existing local/VPS custody mechanism prevents two scheduled executors for
the same grant. Package-defined scheduling needs no host trading state machine.

VPS execution is optional. A selected VPS runs the same package and host
contract available to the Capsule's local executor. Selecting or connecting a
VPS is not execution handoff. Connect registers the Capsule's SSH access and
installs a native runtime only when none exists. The initial check for a
missing runtime does not create an installation directory. Connect
does not stop an existing process, upload a package or service credentials,
change its binding, or end its grant. Runtime update is a separate explicit
operation that uses the saved, pinned VPS connection and the current
assignment's executor key. The server verifies the bundled runner archive
against the release signer enrolled during owner-authenticated provisioning.
This operation replaces the runtime within the installed service definition
and preserves the binding, permission terms, credentials and opaque checkpoint.
The system service reports readiness after restoring the assignment and opening
its control socket. A runtime update keeps the prior distribution and SSH
control in reserve until the candidate reports ready. If startup fails, the
installer restores and starts the prior distribution with the same assignment.
Successful activation retires the rollback copy. The service uses one current
distribution under `/opt/hivra-workspace` and one private assignment directory
under `/var/lib/hivra-workspace`.
Status includes the serving process's bundled source commit when available.
The service supervisor restarts a failed process using the persisted assignment
and its existing permission deadline.
An explicit Start replaces the one managed runner with the current package and
selected settings; the device that installed the previous runner is not a
server owner. Existing server-authorized SSH keys may request a new Start,
while ordinary observation, Stop and removal remain bound to the current
installation. The host connection metadata marks saved access separately from assignment
health. Runtime installation and Start use the existing installation lock.

Device enrollment with VPS owner access binds the device key to a Capsule and
plugin. Opening the workspace on another enrolled device shows the current
assignment from the selected VPS and offers Stop on the workspace screen.
Observation uses the saved, pinned VPS address and the device key. The last
confirmed assignment remains visible as stale during an outage, with Stop
available again once its identity and revision can be confirmed. This path
requires neither a copy of the grant nor provider credentials. VPS owner
authentication remains available for access recovery and device key removal.
The host grant supplies the Stop
token and revocation receipt even when the package view fails. There is no
adoption, local fallback, dependency on the initial device, or change to the
original expiry. The server checks the observed handoff and revision under the
grant lease when applying a confirmed Stop. Removing the initiating device's
Hivra SSH key revokes that device's Hivra access. The owner password is not saved.

A checked Start prepares the exact package and owner request in a private
directory in `/run` before stopping the service. The initiating Capsule records
the selected executor and pending request without enabling local execution or
uploading its private workspace state. The executor accepts the request against
its current assignment and preserves its own checkpoint. The bounded upload and temporary candidate
are removed when the command finishes. A retry reuses that staging location
under the installation lock. Start preparation cannot dispatch provider
requests. A checked Start can reuse an installation after assignment removal,
recreating its private data directory and enabling its service again.
Removing an assigned package returns its checkpoint, then stops the service
and removes the assignment directory. The client retains the acknowledged
removal until the VPS revokes that Capsule's restricted SSH key. Retrying
keeps the existing local checkpoint and leaves other SSH entries intact. An
existing VPS using an older control program can receive this cleanup support
through owner-authenticated Restore VPS access without replacing its runtime.
Setup preserves an existing checkpoint for the target Capsule even if it has
no execution grant, and publishes the new binding only after adoption
succeeds. The runner persists the prepared change
before publishing any live files. It finishes an interrupted publication under
its startup lease before loading the binding, credentials or scheduler. A
rejected candidate leaves the earlier assignment intact. A failure before
dispatch or an explicit VPS rejection restores the preceding source grant if
the candidate handoff is still current. A missing acknowledgement after
dispatch retains the frozen handoff for recovery. Setup adds
no run history. A client requiring checked Start does not fall back to the
older stop-before-check command.
An older installed runtime must be explicitly updated before checked Start.

When status or adoption addresses a replaced binding, the server returns that
queried binding with `runner.state: replaced` and no workspace view. It does
not evaluate, stop or expose the replacement's package, credentials, checkpoint
or grant. The client renders only its own saved checkpoint through the common
read-only executor, with execution disabled in the package invocation. The
saved permission terms remain available for a later owner Start; no dispatch,
write, scheduler or local fallback is admitted by observation. A replacement
reported by status applies even after a successful adoption acknowledgement.
An installed runtime without live data or a committed Start journal answers
`status` and acknowledgement-only `adopt` with `not_started` and its execution
controls before the service has a socket. This includes the staging directory
left by an interrupted first Start before commit.
A failed request, including a stored assignment with an unreachable process,
presents retained settings with unavailable status. Both views keep the existing
VPS selected and a new Start available without root reconnection.

With execution controls 5, a `status` request may include its saved `handoff_id`
and the expected package digest to recover a lost setup reply. The runner
confirms the current binding only when owner, executor, plugin, package digest
and handoff all match. The client saves a recovered transport binding under
the existing authority lease. That same status response supplies the view.
An unmatched handoff receives only the requested binding and no workspace
view. An older runtime that cannot check a saved handoff cannot qualify its
status as current.
Only an authorized Start uses `setup`; observation never replaces a runner.

Full revocation remains reachable when first workspace open fails, including
SSH authentication or an unavailable VPS. The existing custody owner saves
local revocation before contacting the remote executor, including a retained
remote grant from a replaced package. Enabling execution still requires the
current package binding. If remote stop is not acknowledged, the UI reports
that uncertainty; local revocation cannot prove that an unreachable executor
stopped. Later status reads retain the revoked local permission and show when
the remote stop is still unconfirmed. The owner can retry through Revoke plugin
permissions.

Execution controls 6 let Revoke identify the saved `handoff_id`. A freshly
installed runtime without a committed assignment, or a registered runner without
Capsule data, can acknowledge its absence while holding the same lease as
`setup`. Only the matching reply from the pinned VPS closes that locally
revoked handoff. The saved connection, opaque checkpoint and unresolved
effect evidence are retained. An older runtime requires **Update VPS runtime**
before it can provide this acknowledgement. Failure to confirm absence leaves
the binding available for recovery. A socket `adopt` can acknowledge a grant
already installed by Start and carry its revocation. Initial adoption belongs
to `setup`.

Saved-key connections strictly require the saved SSH server fingerprint. During
explicit root-authenticated installation/recovery, a new or changed fingerprint
uses the existing owner identity-confirmation dialog before the root password
is sent. Only successful root authentication permits saving the confirmed pin;
rejection or failed authentication keeps the old binding. This updates the same
connection and executor identity, not execution permission or package state.

**Restore VPS access** accepts a corrected address or port in the existing
connection. A changed endpoint for a retained assignment must present the
previously pinned fingerprint before password authentication. With local
custody, the owner may also confirm a different server identity. A changed
endpoint is saved after the server acknowledges access. Changing the server
identity at a different endpoint clears its cached package binding. Restoration
uses Connect's existing installer. On a VPS without signed updates, the first
owner-authenticated connection from a build containing the publisher installs
the restricted control program and pins that publisher while preserving an
existing runtime. Owner-authenticated access also refreshes older control
programs that stored Start uploads in the installation directory. **Update VPS
runtime** thereafter uses that saved endpoint
and accepts an archive signed by the pinned publisher. The control program
keeps the previous runtime until systemd confirms readiness for the replacement,
then removes it. Failed startup restores the previous runtime. Start verifies
its selected connection before changing authority and uses it for setup.

A replaced device may also use the same authenticated `return` command with its
original `handoff_id` to retrieve that Capsule/package's already sealed
checkpoint. It cannot end or observe the replacement's active grant. The
existing custody owner verifies the handoff in both return phases; restoration
uses the same local checkpoint path and leaves execution expired and stopped.
If first open fails, the workspace shell keeps **Recover local access** visible
beside Retry and the existing VPS connection form, so runtime access can also
be restored when first open fails. No package evaluation, service request or renewed grant is needed
to retrieve the opaque checkpoint. An unreachable server or a missing/replaced
handoff remains an explicit failure; no local fallback or history archive is
created. This recovery requires the corresponding Capsule and VPS runtime
update; earlier forced SSH commands reject requests from a replaced device.

The existing setup path stops/drains the service, seals its old grant through
the canonical authority owner, installs the current package and adopts only the
new owner Start. An identical setup without a checkpoint or credential payload
only acknowledges the existing binding; it does not alter authority or state.
Where the server already has that Capsule/package checkpoint,
it retains those opaque bytes instead of restoring a stale device copy. The
package receives its own `workspace.start` action ID (carried as
`scope.start_action`) with the new settings; service interpretation and recovery
remain package-owned. Setup and resumption of an unacknowledged handoff converge in the same custody
owner before package Start and scheduling. Replaying the same acknowledgement
keeps the existing grant and progressed state. Native execution controls 4
provide package Start on replacement; older runners need the normal runtime update.
Already accepted service actions are not cancelled by process replacement. The
UI states this consequence before Start; no per-step product approval is added.

### Owner-Granted Connections: Accepted Product Model

The Capsule is the person's execution environment. The person is the authority
issuing access to their installed capabilities, not a tenant whose choices
require a second product administrator in Hivra.

The owner journey is one connection decision on the plugin screen: select the
plugin's permitted effects and the relevant Keychain secrets, then authenticate
in the native Keychain dialog. Hivra does not collect the system password.
The resulting binding makes those capabilities available to the plugin for the
owner-selected scope and duration. Starting the configured workflow uses that
binding; it does not request the same access again for each product step.
Revocation removes availability of the binding. The technical dispatch owner
applies the binding and protected secret; it does not issue another business
approval based on account status, publication quality, trading strategy or a
local copy of service rules.

| Owner | Decision or fact |
| --- | --- |
| Person | Which plugin may use which secret, external effects and connected AI; scope, duration and revocation |
| Keychain | Native authentication and protected secret custody |
| Package | Protocol, requests, parsing, workflow, timing and response interpretation |
| Analyst's existing AI connection | Executes the package's content-generation request through common `ai.infer` |
| External service | Its account facts, accepted publications/orders, restrictions, rate limits and results |
| Capsule host | Executes generic capabilities through the owner's binding and maintains the sandbox boundary |

Moltbook's selected workflow is stateless across starts: it reads publication
and comment history from Moltbook on every start and holds only transient work
in memory. No local publication/comment cache, draft archive, effect journal or
recovery checkpoint is required. Service history is not copied into Core or
Ledger. Host permission records and Keychain secret references are the owner's
access configuration, not a Moltbook account mirror. Unknown delivery and
service errors are interpreted by the package using the service's protocol;
Hivra must not invent independent service guarantees or another approval chain.

The common workspace implements the owner connection model: its permission
screen selects an existing Capsule-scoped Keychain reference or accepts a new
service token/key directly from the owner. One Allow decision saves new fields
together in the existing vault and binds only their references. Cancel and a
failed native write do not issue a grant. The first connection does not require
an older product screen, service adapter, terminal setup or a secret supplied by
WASM. Value fields use the package-declared credential label. The same form
validation that disables Allow explains the incomplete field or duration without
including any secret value. Secret custody and partial-failure behavior have one owner:
`../architecture/capsule-scoped-secret-lifecycle.md`. Native
secure storage performs authentication according to the Keychain item's access
policy; Hivra never asks for the system password. The grant stores references,
not copies of secret values. The package receives only its declared credential
alias and service result. Connection validation is an ordinary package workflow;
there is no `credentials.accept` operation, pending-secret acceptance lane,
action-scoped access bypass or second Start approval for unchanged access.
A changed destination, method or credential connection requires the owner's
updated grant. Full revocation is available for stateless and scheduled plugins.

Moltbook implements this path without a host controller or product stores.
Its service-history and stateless recovery contract belongs to
`moltbook_engagement_lifecycle_v1.md`. The host reads no prior product checkpoint
for a package lacking `state.plugin.read_write`.

### Minimal Persistence And Recovery

Keep host permissions and credential/executor bindings authoritative in their
existing stores. Package settings and necessary private checkpoints use the
existing optional opaque store; the package owns their schema and upgrades.
Do not introduce another persistence service or required provider-history log.

Opaque storage returns string contents verbatim, including empty and whitespace
values. Null means the requested path is absent; a present path that cannot be
read is an error. Retained workspace and permission files still use their
existing decoders: unreadable or invalid content must not become an initial
workspace or missing grant. Stateless packages do not read private checkpoints.

Workspace uninstall first closes package admission and drains the existing
executor. It deletes code and secrets and invalidates the installed-package
grant binding. The bounded opaque workspace checkpoint and `data-` storage
remain for reconnect/recovery by default; the host never examines pending
identities inside them. The removal dialog offers explicit saved-data deletion,
which tells the owner that pending recovery information will be lost and
external operations are not undone. Reinstall never restores execution access
without a fresh owner grant. This replaces the old Jack journal's retention
role with the package checkpoint, not a second effect archive.

Re-read account facts from the service. Reconstructible candles, balances,
orders, positions and receipts are transient observations or disposable caches,
not a host-owned mirror. Preserve only private decisions that cannot be
reconstructed, relevant operation identifiers and unresolved dispatch intent.
Write the necessary intent before dispatch. The package resolves ambiguity
using the service's actual lookup/idempotency guarantees; not-found alone is
not proof of non-delivery. Exactly-once execution is not promised for an
arbitrary service. If safe recovery cannot be established, the package reports
uncertainty rather than resubmitting blindly.

### Operation Catalog And Wire

Every package can request `api.describe` to discover the versioned catalog.
All requests have `kind`, a correlation `id` matching
`[a-z][a-z0-9_.-]{0,63}`, and a package-selected `continuation` action matching
`[a-z][a-z0-9_]{0,63}`. No operation name contains a service name.

| Operation | Manifest permission | Additional request fields | Result |
| --- | --- | --- | --- |
| `api.describe` | none | none | `catalog`: operation descriptors |
| `runtime.yield` | `workspace.continue` | none | correlation only; begins a fresh bounded invocation |
| `http.request` | `network.http` and `credentials.use` when protected | `url`, `method`, optional string `body`, string-map `headers`, `credential`, `auth`, `max_response_bytes`, `response_json_paths`, `background` | `outcome`, HTTP `status`, bounded `headers`, raw `body` or selected `json`, or safe `error` |
| `runtime.wait` | `workspace.continue` | integer `milliseconds` from 0 to 60000 | correlation only after a bounded delay |
| `storage.read` | `state.plugin.read_write` | `key` | string or null `value`, or size `error` |
| `storage.write` | `state.plugin.read_write` | `key`, string `value` | `written` |
| `ai.infer` | `inference.request` | package `instructions`, object `input`, optional `max_output_bytes` | `outcome` and bounded inference result |

An invocation receives `api_version: 2`, `action`, opaque `state`, transient
`context`, owner-submitted `settings`, `observed_at_ms`, current `execution`
(`enabled`, `running`, `scope`), and the previous request's `result` when continuing.
The Capsule process and the serving headless runner also supply
`execution.runner_generation` to the workspace they own. This opaque
identifier is stable for the process across requests and reconnects.
A replacement process supplies a new identifier.
Its absence means the generation is unknown. The generation identifies the
executor and confers no permission to dispatch. The host sets
`execution.preparing_start` during owner-authorized Start preparation.
The runtime sets `execution.continuing` only when the saved workspace was
prepared by the same approved Start and the bound grant is still running.
An unbound checkpoint, Stop or replacement cannot establish continuity.
On resumption, `execution.reconcile` asks the package to refresh external
observations before acting. `execution.invocation_id` correlates receipts
within one action and its continuations only. None of these fields grants
access to a credential or external effect.

The owning VPS also supplies `execution.runner_assignment`, an opaque
identifier for its handoff and permission revision. Packages can save it
during Start and compare it after a process restart to determine whether
the same assignment still owns their checkpoint. It changes for a new
handoff or permission revision and does not authorize requests.

The package returns `state`, `context`, `view`, and zero or one `requests`. The host
adds the request's `id` to the result and invokes its exact continuation.
For packages declaring opaque storage, non-null state is persisted before dispatch. Without that capability state is transient and may be null; no workspace file is read or written. A private strategy may have internal
semantic commands, but they never cross this public request boundary.

A scheduled action can set `background: true` on a public GET with
no body, headers, or credentials. The host checks the current grant and
returns `outcome: pending` while the transport runs. A later cycle polls
by submitting the same request parameters with a new correlation ID. It
receives the bounded response once. A workspace has one in-flight read
of this kind. Grant, package or executor replacement discards its result.
Package state is written only on the normal serial continuation path.

Example package output:

```json
{
  "state": {"pending_operation": "package-owned-identity"},
  "context": {"next_step": "package-private"},
  "view": {
    "title": "Application", "message": "Working", "details": "",
    "fields": [], "actions": [], "columns": [], "rows": []
  },
  "requests": [{
    "kind": "http.request", "id": "request-1", "continuation": "receive",
    "method": "POST", "url": "https://service.example/items",
    "headers": {"Content-Type": "application/json"}, "body": "{}",
    "credential": "default",
    "auth": {"headers": {"Authorization": {"field": "token", "prefix": "Bearer "}}}
  }]
}
```

Access descriptor, authorized once on the plugin screen for the workflow:

```json
{
  "version": 2,
  "network": [{
    "origin": "https://service.example", "methods": ["GET", "POST"],
    "credential": "default"
  }],
  "credentials": {"default": [{"id": "token", "label": "Connection token"}]},
  "inference": false
}
```

A null/absent credential grants only unprotected requests. Each named alias
lists the fields the package needs. The owner selects an eligible Keychain
reference for each field in the common permission form. The host resolves only
that mapping; the package cannot select or import a vault entry. Values never
enter settings, private state or WASM input. Grant metadata is bound to the current
owner, package ID/digest, executor and exact network scope in the existing
`workspace-execution.v1.json`; its `credentials` map contains references only.
Local dispatch resolves them through the existing Capsule-scoped vault. An
owner-selected remote executor receives a version-3 protected provisioning
payload (`connections: {alias: {field: value}}`) through the existing custody
path. Controls 3 support explicit permission terms; controls 4 add replacement
on owner Start. Older runners are refused for the unsupported change. Rebinding credentials
requires returning authority locally first.

A `workspace.authorize` presentation action reuses active matching access before
running the package's ordinary connection action. Absent or broader access opens
the existing owner permission form; **Plugin permissions** remains the explicit
way to change an existing connection or its terms. Reusing Connect neither
issues another grant nor restarts a schedule. Connecting after Stop/revocation
does not inherit the ended schedule; an explicit permissions edit may retain
an already running workflow.

An ordinary, locally owned action can declare `public_access` using the common
permission descriptor with unauthenticated HTTPS GET entries. The host reuses
matching access or requests the missing reads through the existing owner form,
without opening the vault. Approval uses the existing grant and preserves the
scope, credential bindings and expiry of an active grant. Cancellation leaves
the action undispatched. This descriptor cannot authorize writes, inference,
protected credentials, or a VPS action. Hosts that do not recognize the optional
descriptor still render the ordinary action using previously granted access.
Start uses `schedule: {version: 2, action,
interval_seconds, description, access}`. By default Start preserves the
absolute expiry and secret connections of an active matching grant. While
editing the next VPS Start's settings, the owner may enter a duration in hours.
The same Start submits the chosen settings and deadline, calculated from the
time of submission, using the current secret connections. Start asks for
permission when required access is absent or broader. Permissions may exist
independently of a schedule. `running` indicates a scheduled workflow and
`enabled` indicates that the owner's access is enabled.
The local host invokes the package's declared Start action after owner
confirmation or reuse of matching access. Start prepares the opaque workspace
and interval before the host admits a cycle. Its preparation dispatches no
capability requests. The host checks the approved action and grant revision,
then saves the workspace before enabling the new grant under the existing
leases. Failed preparation retains the previous plan. A queued wake for an old
grant revision cannot start after replacement.
Local Start schedules its first wake immediately. The
configured interval separates subsequent completed cycles by default.
Workflows may set `cadence: "fixed"` in the schedule to measure from the start
of the previous cycle and skip elapsed intervals if it runs long. Cycles do
not overlap. Reopening a workspace
or restoring an existing scheduler retains the interval and does not add an
extra immediate action. Merely connecting credentials without a schedule runs
no cycle. Every wake uses the same package/grant-checked executor; service
publication history and rate limits remain package-owned. Published test3 still
waits one interval before its first wake.
The current executor also exposes the completed package cycle's message/details
as `execution.last_result`, alongside its check timestamp, across foreground
observation refreshes. This is an in-memory presentation only: grant changes,
package replacement and process shutdown invalidate it. Completion is not a
claim that a provider accepted an effect; the package's result retains that
distinction. No service history or effect journal is persisted by this projection.
Opening or refreshing an assigned VPS workspace sends `status` only. For a
current assignment it presents the package's latest atomic opaque checkpoint without
waiting for a workflow's state lease. It invokes `open` once with the current
owner/package checks and grant metadata, but saves no returned state, dispatches
no capability requests and does not arm scheduling. The package owns the view
and observation age; this is not a fresh service reconciliation.
Concurrent viewers under the same grant share a single render in progress.
Each later refresh can read a new checkpoint. The runner rechecks authority
before returning the view and discards it if the grant changed during rendering.
An exact adoption replay uses only the authority lease, so recovering its lost
acknowledgement cannot delay custody operations behind a cycle. It never
repeats Start, restores older state or renews access. Explicit Revoke and
effectful actions still carry retained local revocation through the existing
authority path.
New adoption and effectful actions retain the serialized state/custody path.
The owner may choose a deadline or authorize until revocation. `workspace.stop`
fully revokes host dispatch. A package may expose an ordinary partial-Stop
workflow without revoking access to its remaining operations.

Choice fields use `source.action` through the same action executor and return
`view.options`. An optional `source.access` declares the access needed to load
those choices. The host reuses a matching active grant, or opens the same owner
permission dialog before loading. Cancel dispatches nothing. A choice grant
creates no schedule and never implies connected credentials or Start. When a
VPS owns the assignment or is selected for Start, the executor loads choices
on the device from the installed package with no workspace state or settings.
It admits only capability description and public GETs within the declared
choice scope. These
reads reuse matching active owner access or the same dialog's approval for this
chooser, without changing the assignment grant or writing package state.

HTTP permits exact HTTPS origins and explicit methods (GET, HEAD, POST, PUT,
PATCH, DELETE, OPTIONS). Origin permission covers paths at that origin; the
host does not implement a service's endpoint allowlist. TLS is verified,
redirects are disabled, and transport has finite connection/response timeouts
and no retries. `auth.headers` applies a protected field with an optional
literal prefix. `auth.hmac_query` takes `field` and `parameter`: it appends the
hex HMAC-SHA256 of sorted, decoded `key=value` query pairs joined by `&`.
Duplicate query keys and an existing signature parameter are refused. This is
a defined common signing primitive, not arbitrary access to secret-derived
outputs. A service needing another signing primitive requires a common API
extension. Protected values and signed URLs echoed by a service are withheld
from response body/headers; that outcome remains uncertain.

A package may opt into `response_json_paths` when that optional field is
advertised by `api.describe`. It is a map of output names to JSON path-token
arrays; it performs technical projection only. For example,
`{"status":["status"],"names":["items","*","name"]}` retains the service's
status value and returns an array of names. Object tokens select exact keys;
array `*` maps the remaining path over each element, and a nonnegative decimal
index selects one element. An empty path selects the whole JSON value; a missing
or incompatible path returns null. Output names have no host-defined meaning.

There are at most 8 paths, 16 tokens per path, and 64 characters per name/token.
With projection, `max_response_bytes` bounds the original source up to the
advertised `max_response_json_source_bytes` (1 MiB). The returned projection
must fit both that selected bound and the unchanged 256 KiB result ceiling;
there is no truncation. Without projection the source/result ceiling remains
256 KiB. These separate bounds allow a compact result from a larger service
catalog without increasing WASM input or memory limits. Protected-echo
checks cover the original body/headers. The selection is returned as the `json`
value instead of a JSON-encoded `body` string, avoiding a second decoding layer
in the package. HTTP status is preserved; obsolete content-length/encoding
response headers are omitted after projection. Invalid
JSON or an oversized projected response yields `unknown` after transport
admission; it never proves non-delivery. Without this option the bounded raw
body is returned unchanged. The host neither classifies service success nor
caches a response, and JSON selection does not expand network/credential grants.
An older host remains usable for existing requests; a package requiring this
ability must check the catalog before issuing its request.

HTTP outcomes have precise delivery meaning: `not_dispatched` means no
transport admission; `unknown` means the host cannot prove non-delivery;
`response` means an HTTP response, including service errors. Only the package
interprets that response as success, rejection, partial completion or a receipt.
The host never retries. Inference uses the existing owner-selected Capsule AI
connection and queue. A current inference grant is checked before opening that
connection's protected credentials; no separate Analyst action is required.
The process lease and native authentication behavior belong to
`../architecture/capsule-ai-runtime.md`. The package supplies instructions and
input; the same package/grant is rechecked at actual adapter dispatch after
queue waiting.
The result includes `text`, `provider_id`, `provider_label` and `model`. Unavailable inference is reported without a fallback product controller.

Resource bounds: state 32 KiB, transient context 16 KiB, view 64 KiB; HTTP body
24 KiB request/default response; a request may select `max_response_bytes` up to
256 KiB for raw responses, or 1 MiB source with JSON projection whose returned
body still fits 256 KiB. The total WASM invocation input is bounded at 512 KiB; output remains
128 KiB, linear memory 128 MiB and fuel 16,000,000. Response headers 8 KiB/64 fields, access descriptor
4 KiB/16 origin entries, and at most 512 continuations in one owner action or
scheduled wake. Existing ABI input/output/fuel bounds also apply to the
combined envelope. `storage.*` accepts only safe `data-` keys in this
Capsule/package namespace and at most 24 KiB values. It cannot modify grants,
executor custody, workspace state or another package. The workspace checkpoint
already uses the existing opaque store and needs no extra archive.

### Jack Checkpoint And Current Scope

Jack owns its protocol, UID-derived account binding, request identities,
preflight, parsing, lifecycle and partial/full reducing-exit decisions. It
streams bounded candle pages and yields between chunks within the unchanged
WASM fuel limit. Its private checkpoint keeps its necessary strategy decisions
and unresolved dispatch intents. After timeout/restart it queries the exact
client/order identity; a missing order does not authorize resubmission.
Package replacement/removal, Capsule switch and grant revocation before
dispatch deny access without asking the host to parse Jack's private state.

The owner ended the old local test sessions and explicitly excluded migration
of their trading history from this pass. There is no old-journal importer,
old-ID mapping, old-checkpoint upgrade, or legacy named-request execution
fallback. The protocol-2 replacement requires a fresh workspace session; an old local test
workspace uses normal package removal with explicit saved-data deletion and
reinstall. Incompatible state is rejected before
persistence. Existing local files are not deleted by this source change. Future migration of real owner
sessions must explicitly define which unresolved identities require retention
before replacing their execution path. Protocol-2 sessions retain their
unresolved dispatch identities across process restarts. A package defines
whether an identity may still be used for management or only for lookup.

The same HTTP/authentication and inference primitives support Moltbook's
package-owned workflow; its old host controller is removed. Current release
versions and native/live acceptance limits belong to `../development-control.md`;
this contract does not qualify product execution.

## Implemented v1 Contracts

The installed host accepts the generic workspace contract below.
The earlier `post_capsule_chat_message` operation is retired in this runtime.
Its historical package may still be removed from the installed inventory.
- Installed packages declaring `plugin_workspace_v1` use method `workspace`
  and the common protocol-2 operations above. Required capabilities are
  `workspace.render` and `workspace.continue`; opaque storage is optional.
  The generic view supports eight text/integer/number/choice fields, four
  actions, 64 rows/six columns and optional `details_title`.
  Choice sources declare a package action, never a named service request.
  Host action markers are only `workspace.authorize`, `workspace.start`,
  `workspace.stop`; capability checks use the resolved installed binding.
  Opening and actions declaring `settings: false` send no draft settings and
  preserve edits. Automatic status reads run only for a running workflow and
  leave the configuration and Start available. Newer owner actions supersede
  pending observations. Explicit package results and failures remain visible as
  the last action across timer ticks and app resume. Refresh status, reopening
  and Start resume workflow observation. Edits survive status refresh, and
  failed observations label the saved workspace as stale. For a disconnected
  VPS assignment, the view shows the saved grant settings and the last
  confirmed order rows and details received in this app session for that
  assignment. Those observations disappear when the assignment is replaced.
  Bound status reads retry through a disconnection. Current permission and
  workflow status messages return after a successful observation.
  Current execution location and the existing device/VPS controls appear before
  Start. The Start label and its existing permission form name the intended
  destination. A selected VPS is the next Start target, not evidence that
  execution has moved there. Server process health and workflow permission are
  separate observations; an expired grant remains visibly expired even when
  the server process is running. These are presentation rules over existing
  host metadata, not additional package state or authorization steps.
  When an assignment was replaced, the Current VPS run panel shows only
  evidence from the existing owner-confirmed status read. It never fills the
  new assignment form. When a VPS Start submits settings and there is no
  verified current assignment for the installed package, choices declaring
  `source.access` require a fresh selection. Neither a retained view nor edits
  to other fields count as a selection. A Start declaring `settings: false`
  uses the package's own configuration and preserves the form draft.
  Local and headless execution share `PluginWorkspaceRuntime`, the same vault
  ports, workspace serialization/OS lease and package binding checks. Existing
  local/VPS custody still has one executor and no implicit local fallback.
  Remote checkpoint presentation is read-only and does not take the action lease.
  This status path returns the initial package view without servicing its
  requests. A package can supply its complete configuration/actions in that
  view while retaining the requests for normal execution; the host does not
  reconstruct missing package controls or interpret its private checkpoint.
  Reading a v1 grant retains custody evidence; it never becomes v2 network
  authority, arms a timer or silently upgrades its scope. The owner must approve
  the new generic terms. The source change does not deploy or restart a VPS.

## Request Shape

```json
{
  "schema_version": 1,
  "plugin_id": "example.workspace",
  "method": "workspace",
  "args": {
    "action": "open"
  }
}
```

## Response Shape

- `status`: `executed | blocked | rejected`;
- `result`: present only for `executed`;
- `blocking_facts`: present for `blocked`;
- `error_code` and `error_message`: present for `rejected`;
- `canonical_json` and `response_hash_hex`: deterministic for identical
  request and runtime inputs;
- runtime evidence:
  - execution source and package identity;
  - package, module, and invocation digests;
  - contract kind and normalized capabilities;
  - runtime mode, ABI, entry export, and selected module path.

## Error Codes

- `invalid_schema_version`
- `unsupported_plugin`
- `unsupported_method`
- `invalid_args`
- `runtime_invoke_invalid`
- `runtime_invoke_failed`
- `runtime_invoke_unavailable`
- `runtime_binding_invalid`
- `runtime_contract_kind_mismatch`
- `runtime_capability_mismatch`

## Runtime Boundary

External execution is fail-closed:

- package id and kind are required;
- package bytes must match the resolved digest;
- contract kind and required method capabilities must match the manifest;
- specialized Flutter workspaces open only when the installed manifest grants
  every capability required by that workspace's supported methods;
- runtime ABI is `hivra_host_abi_v2`;
- runtime entry export is `hivra_evaluate_v1`;
- zip module paths cannot traverse parents;
- modules cannot import host functions;
- module, input, output, linear memory, and fuel are bounded: linear memory
  permits at most 128 MiB per invocation; fuel is bounded at 16,000,000;
- missing exports, signature mismatch, traps, invalid UTF-8, malformed
  envelopes, and output-hash mismatch are rejected;
- no legacy fail-open path exists for missing contract or capability metadata.

ABI exports:

- `hivra_alloc_v1(len: u32) -> u32`
- `hivra_evaluate_v1(ptr: u32, len: u32) -> u64`
- `hivra_dealloc_v1(ptr: u32, len: u32)`

The packed evaluate result is `(output_ptr << 32) | output_len`.

## Capability Ownership

- Common-workspace packages request the technical operations listed above.
  Moltbook has no named host methods: its content preparation, publication,
  verification and reconciliation live in WASM. Retired `content.*` names are
  metadata-only compatibility and cannot authorize invocation.
- Installed workspaces require an admitted WASM runtime.

## Consensus Scopes

- Solo methods do not read pair consensus.
- Pair-scoped methods require a valid `peer_hex` and the attested host guard.
- `ConsensusRuntimeService.signable(peer_hex)` is only a local snapshot
  precondition; it is not sufficient authorization.
- The host never substitutes a missing peer with an arbitrary signable peer.
