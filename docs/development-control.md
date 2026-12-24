# Hivra Development Control

Status date: 2026-11-19

This file is the Hivra control plane. It owns current decisions, development
rules, the selected product outcome, and the integration boundary. Detailed
history belongs in Git, pull requests, release signoff rows, and focused
evidence records. The project map in `docs/README.md` routes tasks to those
owners; historical results never reopen a retired path.

## Development Rules

### 1. Model the owner journey before choosing a mechanism

Apply the Person-First design basis in `product-axis.md`. For a substantial
decision, first identify the object, observed behavior, states and transitions,
invariants, authority and responsibility boundaries. Separate necessary
constraints from restrictions inherited from the present application. Different
local histories are not automatically a conflict requiring synchronization.

State the capability the person gains and what remains theirs when an executor
is replaced. Trace the complete input-to-effect path, its canonical owner,
existing tests, compatibility paths and contract owner. Classify a restriction
as a Core invariant, delegated permission, external/provider constraint,
resource bound, owner preference or current implementation limit. Require a
concrete failure case before preserving or adding it as a host rule.

Derive the smallest mechanism from that model. For nontrivial choices compare
at least two materially different mechanisms when credible alternatives exist;
do not invent alternatives for a form. Challenge the mechanism with replacement,
different local contexts and partial failure. Define an observable prediction
and the smallest experiment that could disprove it.

Then check current upstream documentation and implementations against the
derived requirements, including ownership, compatibility, runtime cost and
licence. Reuse or adapt a suitable library without importing its account,
tenancy, lifecycle or coordination assumptions. Record checked links/version
and the brief decision in the existing PR or review, proportional to the change.
This does not authorize a dependency upgrade or change Ledger authority.

If the change adds an owner, reducer, DTO, lifecycle, gate or document, first
redesign it to reuse or replace an existing one. Keep this reasoning compact;
routine fixes do not require a new model document, questionnaire or approval
stage. A counterexample changes the model, not merely the error message.

### 2. Keep one truth lane and one effect lane

- The Ledger owns historical domain facts.
- Canonical projections own current state.
- The App Shell renders projections and sends explicit intents.
- WASM owns product behavior and service protocol/response interpretation.
- The host enforces the owner's access grants and supplies shared technical
  execution and optional opaque persistence.
- Service observations are not a second host-owned account truth. The target
  contract and implemented v1 exceptions belong to `plugins/plugin_host_api_v1.md`.

Different inputs that produce the same state change or external effect converge
before execution. A replacement removes or seals the path it supersedes in the
same bounded change.

### 3. Preserve package replacement

An installed package must remain replaceable without rebuilding Capsule. Host
contracts may expose capabilities and opaque state, but the host must not read
private package fields or implement a temporary strategy fallback. Package,
grant, Capsule, restart, and removal changes must be covered where they affect
the lifecycle.

### 4. Work in one bounded product outcome

Name one user-visible outcome, who owns it and what must be preserved.
Describe the starting state, the action and how the person can verify the
result. Do not split one journey into status-only passes, release candidates,
or speculative framework work. V2 remains design-only until an explicit
migration unit is activated.

Define relevant failure, restart and replacement behavior before implementation.
Iterate with focused tests; validate the finished scope through required gates
and its exact packaged journey. Reopen accepted work for a concrete defect,
changed behavior or missing evidence required by the declared matrix.

### 5. Use the validation ladder in order

1. Focused unit/widget or package tests for the changed semantics.
2. `flutter analyze` and the relevant Rust/package checks.
3. `tools/review/review_all.sh` and the matching security/architecture gates.
4. A clean exact packaged artifact from the guarded release path.
5. [Manual smoke](checklists/manual-smoke.md) for each changed workflow,
   including restart and failure recovery when the change affects persistence,
   credentials, or external effects.
6. Publish the exact macOS ZIP and Android APK only after both pass manual
   smoke and receive signoff.

Tests prove semantics; they do not prove product acceptance. Never call a
build a release candidate before its source, runner, artifact digest, and smoke
evidence are bound together.

Android packaged validation follows `checklists/release-android.md`, which owns
the local macOS emulator environment and evidence requirements.

Required runtimes: Apple Silicon macOS in the current account with isolated test
Capsules, and local macOS Android Emulator. Physical Android adds evidence.
Native Intel and a separate clean macOS account/machine are optional, not release
prerequisites or automatic debts; expanding the matrix needs explicit approval.
Record untested environments. Universal binary checks, data isolation, recovery
and channel-specific signing/signoff requirements remain mandatory.

Reuse one isolated acceptance profile per runtime instead of accumulating
Capsules, preview applications and emulator definitions for successive passes.
Fixture-only packages belong in tests, never in the owner's working profile or
the product catalog. A clean-install/recovery case may use disposable userdata;
remove that data and its test credentials through the normal lifecycle after
the check, once no unresolved effects remain. Retain digest-bound results and
necessary release artifacts, not duplicate app bundles, generated backup payloads
or standalone preview projects. Cleanup belongs to the same acceptance journey.

### 6. Upgrade dependencies and tooling as one controlled unit

An upgrade must record the previous and new versions, why the change is needed,
the supported platform matrix, generated-file deltas, focused compatibility
tests, full gates, and an exact packaged smoke. Update
`toolchains/hivra-baseline.conf` and `docs/platform-toolchain-evolution.md`
together.
Do not upgrade a dependency, Flutter, Xcode, Rust, or Android stack as drive-by
cleanup. If the canonical CI runner was built for a different source tree,
packaging stops until a matching runner is available.

### 7. Maintain documentation by status, not chronology

- Current decisions go in this file.
- Permanent laws go in `product-axis.md`.
- Maintained protocol behavior goes in `specification.md`.
- Capability and architecture boundaries go in their focused contract.
- Procedures go in `checklists/`.
- Results go in evidence/signoff records.
- Historical implementation detail stays in Git or an explicitly historical
  evidence document.

Do not duplicate a fact in multiple current documents. When a contract changes,
update its owner and the routing entry in `docs/README.md` in the same pass.

### 8. Stop conditions are explicit

For timed acceptance, verify that the task is running before starting the
clock. Report a failed prerequisite immediately.

Stop and report a concrete blocker when the exact package cannot be built,
Keychain or signing identity is unavailable, the matching runner is missing,
the artifact differs from the smoke artifact, or the required user journey is
not observable. Do not bypass a gate, substitute a build-tree binary, mutate a
Capsule by hand, or infer success from a provider request without a receipt.

### 9. Definition of done

A pass is complete only when it reports the product outcome, added and removed
owners/paths, validation evidence, remaining risk, and required manual smoke.
No commit, push, tag, release, VPS mutation, or external effect is implied by a
green repository gate.

Closing a runtime architectural debt additionally requires showing that the
capability survives a relevant executor/package/provider replacement without
moving ownership or rewriting unrelated host behavior. A repaired reference
application or passing fixture alone closes only the stated defect. Label
implemented behavior, tested evidence, design requirements and known limits
separately; neither target prose nor accepted 1.x limitations prove completion.

## Current State

Hivra 1.x is the maintained runtime: Core, Ledger, FFI, the bounded WASM host
and one Flutter App Shell. V2 remains design-only. Read Git for source and
branch state; published artifacts and their signoff belong to
[release evidence](checklists/release-manual-signoff-log.md).

- Chat is built into Capsule and scoped to its existing Core relationships.
  The header opens the conversation list and a relationship can open the same
  screen for its peer. The runtime uses the existing Pair Consensus check,
  encrypted timeline and Nostr delivery. When the Capsule main screen is visible,
  newly stored messages show an Open Chat notice without message text. The unread
  badge remains available after the notice closes. The legacy Chat package is retired
  in this runtime. Its catalog entry remains available to older clients.
- Moltbook and Jack are installed packages developed in `hivra-plugins`. They
  use the common protocol-2 workspace and can change independently within its
  ABI, capability policy and catalog trust root. Web and Opsnex are outside
  the Capsule release input. The [Plugin Host API](plugins/plugin_host_api_v1.md)
  owns the installed package boundary.
- ZIP-with-manifest is the installable package format. Legacy raw modules
  remain removable but cannot bind or execute; no OS/process isolation is
  claimed. The macOS runner admits one running Hivra bundle instance.
- Capsule selection bounds delayed Keychain activation to 30 seconds; late
  completion remains owned by the original activation. Capsule-scoped secret
  stores remain authoritative, and AI unlock is process-scoped.
- Moltbook is accepted for v1. Its host product screen, publication journal and
  local product stores are removed. It reads service history and uses Analyst
  inference under owner grants; its stateless recovery limits belong to the
  [Moltbook lifecycle](plugins/moltbook_engagement_lifecycle_v1.md).
- Jack 0.2.7 is delivered through signed Discovery without rebuilding Capsule.
  One live managed entry, full TP fill and final flat position are confirmed.
  Reentry, restart during ambiguous delivery or an open position, and
  continuous operation remain unqualified.
  Automatic stop restoration/amendment remain excluded. Old local test-session
  migration was excluded; new protocol-2 sessions retain unresolved intent in
  the existing opaque store. The accepted fresh-Start behavior below is
  delivered by the package; no host runtime change is required.

## Selected Product Outcome

Continue a 24-hour VPS run after the initiating device is offline. The owner
can inspect and stop the actual run from another configured Capsule and can
explicitly Start a replacement there, including a Capsule with retained
workspace state but no execution grant. A rejected Start leaves the previous
assignment intact. Prior service orders are not canceled or adopted by Hivra.
The working VPS and live accounts are outside this repair's tests. The
implemented contract belongs to [Plugin Host API](plugins/plugin_host_api_v1.md).

Connection, assignment and service health are separate observations. Connect
prepares SSH access and bootstraps a missing native runtime; it does not install
a package, transfer exchange credentials, stop a current process or alter its
binding/grant. The existing explicit runtime-update action remains separate
and retains the current assignment's data and permission terms. Only an
explicit owner Start enters the existing setup/adoption path to replace the
managed package and assignment. There is one replacement owner. The VPS
checks the candidate before service replacement; recovery uses the same
status and Stop commands through owner-authenticated SSH. No service,
persistent schema, or history archive is added.

After replacement, a prior connection can observe only that its own binding
is no longer current. It cannot obtain the replacement's view, keys, state or
grant, and ordinary requests stay bound to the current assignment. The common
read-only executor renders this Capsule's retained opaque checkpoint without
network/AI requests, credential access, writes or scheduling. That presentation
keeps the saved VPS selected for a new Start and preserves matching permission
terms; it is not a local execution fallback or current exchange evidence.
Package-specific strategy and state interpretation remain in the package.

The server returns `replaced` through the existing status/adoption response.
Transport failure is separately unavailable; old runtimes without this response
cannot establish the precise reason. Both outcomes retain the new Start and
clearly label the saved view. Definitive replacement status requires the new
server source; a running older executor is not updated implicitly by Connect.
Retry and cold opening repeat the same observation without changing custody.
A new Start reuses matching owner access and the existing connection, freezes
the selected settings, and performs one replacement. Already accepted service
actions remain at the service for the owner to manage.

The generic execution-location UI and Jack 0.2.8 initial-view correction already
have exact Mac/Samsung and canonical-package evidence in
`workspace_execution_clarity_20261119` of the existing acceptance record below.
The later device-change check confirmed the next defect: Connect replaced the
Mac assignment before Start; after the owner started Samsung's MNT assignment,
Mac opening failed with a generic VPS error and no Start. This repair preserves
that evidence and adds source/fixture qualification before requesting exact
artifacts. Native validation must retain the current MNT process, use the
existing Capsules, avoid financial Start/Stop, and distinguish the older live
runtime's unavailable response from the new explicit replaced response.

Source qualification passes 912 Flutter tests, analysis and review gates.
The existing headless fixture also passes with the canonical Jack 0.2.8 WASM
and a separately built native process, using synthetic service responses and
temporary data. Installer tests execute Connect, first bootstrap and explicit
runtime update in isolation and verify assignment preservation. Exact `de5b26c`
ZIP/APK qualification retains three Mac and two Samsung Capsule heads. Mac
reopening, Retry, cold restart and return preserve its saved ACH settings,
VPS selection and available Start without root reconnection. Samsung opens its
current MNT assignment; the first cold-reopen observation was unavailable, then
Retry restored the same VPS view without root reconnection or a new grant. Its
older Jack 0.2.7 has a minimal retained view on that failure; the cause of the
failed observation is unconfirmed. No financial controls were exercised and
the live process remains PID 217894 with no restarts. Live Connect/replacement
and the new server's precise `replaced` response remain outside native signoff;
updating that running executor is explicitly excluded from this repair.

### Qualified Capsule Removal Seed Scope

Delete one canonical Capsule without unlocking unrelated Capsules. The owner
confirms removal in the existing selector, retains every other Capsule and
returns to the selector. The removal contract belongs to
[Specification](specification.md).

The persistence owner reuses its public-index reconciliation predicate to seal
private alias discovery once every entry is `root_owner`. Deletion no longer
selects a replacement identity. Derived transport aliases and the mixed
legacy-index scan remain; that compatibility path is needed only while identity
reconciliation is pending. Verified secret cleanup still precedes file removal.
The existing authentication policy, caches and native keystore adapter remain.

Source regressions cover active/inactive deletion, unavailable unrelated seeds,
an absent selected seed, derived transport aliases, legacy alias recovery and
cleanup failure/retry. All 900 Flutter tests, 114 FFI tests, analysis and review
gates pass. One persistence owner and one deletion path remain; no production
files or runtime entities were added.

Exact `bc2ff77` ZIP/APK qualification passed on Apple Silicon macOS and physical
Samsung. One authorized disposable identity was recovered, opened, cold-started
and removed through the ordinary interface. Mac deletion required one Keychain
request, reported by the owner. Post-deletion cold launches retain exactly
three working Mac Capsules and two Samsung Capsules with their original Core
heads; the test identity does not reappear. All 50 pre-deletion working Mac
files are byte-identical, ten existing card values are unchanged, and only the
test card was removed. Deletion leaves the Mac active selection empty. Samsung
also reopened retained history and showed only its two working cards.

Both test copies, scoped secrets and internal backups were removed; no external
test backup was created. Evidence belongs to
`capsule_removal_seed_scope_20261119` in the existing acceptance record below.
This qualifies healthy canonical-index removal in the tested account, not a
fixed prompt count for every macOS environment. Legacy alias and native fault
cases retain source-test evidence. PR #457 is merged in main `4d123a5`; main CI
`44504520187` passed, and its completed branch was removed.

### Qualified Core Recovery And Chat Readiness

Recover Core history containing a relationship on macOS and Samsung, then
reacquire operational pair evidence through the ordinary interface without
sending Chat content. Keep the accepted Core-only export and separate seed
custody: restore into an absent destination, preserve working Capsules and
do not resume delegated effects.

Native preparation reproduced a missing entry point: choosing a Chat contact
does not request verification; only Send reaches the existing attestation
exchange. An attestation-only receive also leaves the open Chat readiness
unchanged. Selection must request the same exchange owner, and the existing
passive-receive listener must refresh that projection when evidence arrives.
The selected conversation must show that readiness on compact screens where
the contact sidebar is hidden; reuse the same attested contact projection.
Keep Send's current guard, the signed pair model, response cooldown and one
exchange/store/transport path. Add no service, permission, background loop,
schema, backup payload or message-send path. Late selection completion must
not update a different selected peer or Capsule.

Automated Core-history and peer-exchange recovery checks pass independently.
Six widget checks cover the missing selection trigger, retry after failure,
attestation-only readiness, asynchronous Capsule boundary and compact-screen
status transitions. Native Core-only import preserved the exact Ledger v9,
five starters and one relationship on macOS and Samsung. Contact selection
reacquired two-root evidence without Chat content. Exact `b5e466c` ZIP/APK
qualification passed on both devices: the recovered conversation displays
`Ready to chat`, retains readiness across an actual process restart and returns
to the same Capsule. The Mac Ledger remains byte-identical; both working
Samsung Core heads are unchanged. All 892 Flutter tests, 114 FFI tests, analysis,
review gates and CI pass. Evidence belongs to the
core_recovery_relationship_qualification_20261118 entry in the existing acceptance
record below.

The two owner-authorized temporary test identities, their local seed records,
test cards and encrypted backup were removed after qualification. Cleanup
survived cold restart: three working Mac Capsules and two working Samsung
Capsules remain. All 18 checked working Mac Capsule files and the original
saved-card file are unchanged. No Chat content, trading action, renewed effect
grant or VPS change occurred. This outcome is complete; no next outcome is
selected by this qualification.

### Qualified Pair-Evidence Read Preservation

Retain saved pair evidence and automatic-response checkpoints when their file
is unavailable. An existing empty or whitespace-only file must not become a
new writable store that silently releases a previously cooling response.
Missing storage may still initialize on first use, valid empty snapshots may
accept evidence, and the existing schema-v1 migration remains supported.
Read/validation failure preserves bytes and permits ordinary retry after the
same source becomes usable; it creates no repair or evidence archive.

The [delivery lifecycle](architecture/transport-delivery-lifecycle.md) owns the
response contract. Keep `ConsensusAttestationStore` as the single snapshot
validator, mutation queue and response-reservation owner. Remove only the
empty-to-missing conversion in `CapsuleFileStore`; its existing pinned Dart
3.13.3 [file reader](https://api.dart.dev/dart-io/File/readAsString.html) returns
the original string. Rechecking file existence inside the store would add a
second filesystem admission path instead of letting the existing validator
classify the original contents. One changed file owner remains one; snapshot
and response ownership remain unchanged. Two empty-store initialization paths
(missing and blank) become one (missing). Production code shrinks by one line.
No file, service, API, schema, permission, storage or runtime entity is added.
Core-only recovery may still lose operational evidence and require peer
reconnection; this repair does not move it into Ledger or Capsule backups.

Two regressions reproduced early response permission after a blank-file merge.
All 90 focused and 885 Flutter tests, analysis and formatting pass. Four added
cases cover empty/whitespace input, valid empty snapshots, real invalid UTF-8,
byte preservation, queued failure/retry and restored cooldown after reopening.
Existing migration, signature guard, response exchange, Capsule isolation and
Core-only recovery checks remain covered. Exact `4e778f6` Mac ZIP and physical
Samsung APK acceptance passed: existing relationships and Chat readiness, cold
process restart and return to the same Capsule. Mac retained four ready contacts
and one requiring verification; Samsung retained both ready contacts. Mac's
three Ledger/state, pair-evidence/checkpoint, Chat timeline and outbox files
remain byte-identical, and recovery exports contain the same history. Samsung
retained both Capsule history heads, its original install time and signer;
installed bytes match the packaged APK. Exact artifacts and native receipts
belong to `pair_evidence_read_preservation_20261118` in the existing acceptance
record below. Unavailable-file refusal and retry use temporary fixtures only;
working files, keys and relationships were not fault-injected. No new Capsule,
grant, message send, Jack action or VPS mutation occurred.

### Qualified Stored-History Candidate Fallback

Use the available usable history when indexed Capsule activation or refresh
encounters malformed JSON or invalid UTF-8 in the other local copy. One bad
input must not prevent the existing Core import from validating the remaining
candidate. Read-only selection retains source bytes; a refresh may publish only
after successful Core import. Both unusable candidates still refuse activation.
Filesystem, seed and unrelated runtime failures remain failures; no new repair,
archive, migration or identity-recovery workflow is selected.

The [storage contract](specification.md) owns this boundary. Reuse
`CapsuleRuntimeBootstrapService` and `CapsuleFileStore`; consolidate the two
read/decode preparation paths into one private candidate reader. Decode the
existing file bytes explicitly so content errors remain distinct from I/O
errors. This follows the pinned Dart 3.13.3 implementation and existing
[byte reader](https://api.dart.dev/dart-io/File/readAsBytes.html) /
[strict decoder](https://api.dart.dev/dart-convert/Utf8Codec/decode.html), rather
than matching exception prose or making all file reads tolerant. Normal
snapshot writes and runtime exports remain strict. Two changed host owners
remain two; duplicate candidate preparation paths shrink from two to one.
No file, service, DTO, API, store, permission or runtime entity is added.

Six regressions fail on the preceding source. All 120 focused and 866 Flutter
tests, analysis and repository review gates pass. Production code adds 15 lines.
Qualification covers real temporary UTF-8 faults, malformed-input fallback,
preserved source bytes, Core rejection, read failure/retry and refusal to
overwrite an invalid current history or publish a malformed runtime export.
Working Capsule files and seeds were not fault-injected.

On 18 November, exact fd85cf1 Mac ZIP/Samsung APK acceptance passed: open the
existing primary, switch to the secondary, cold process restart, reopen the
secondary and return to the primary. The three Mac and two Samsung identities
and history heads remain unchanged (opened Ledger v121/v71 and v17/v12).
All three Mac Ledger and state files remain byte-identical; refreshed recovery
envelopes contain the same history. Exact bytes, process replacement and native
receipts are recorded under `bootstrap_candidate_fallback_20261118` in the
existing acceptance record. Healthy native activation qualifies that journey;
malformed-input and storage-failure behavior retains isolated fixture evidence.
Fallback cannot reconstruct unavailable events. No new Capsule, grant, message,
Jack opening, trading command, VPS change or release occurred.

### Qualified Stored-History Admission

Refuse normal Capsule activation or snapshot refresh without usable stored
history. Missing/blank Ledger files and incompatible owner histories could
produce an empty bootstrap; the old fallback also ignored a failed import.
The owner must retain the existing files, seed and index, receive an unsuccessful
activation, and retry the same Capsule after local history becomes usable.
An explicit seed-only Recovery remains the separate choice to restore identity.

The [storage contract](specification.md) owns the boundary. Reuse the existing
bootstrap candidate selection and Core import, retaining verified-backup
fallback and history-length checks. Remove empty-candidate success, the ignored
legacy import result and the conditional exemption that let refresh publish
without an import. Two bootstrap/persistence owners remain two; three success
bypasses become zero. No file, service, DTO, API, store, permission, migration
or runtime entity is introduced. No history reconstruction, new archive or V2
mechanism is selected.

Seven regressions fail on the prior source. They cover selected/legacy startup,
absent/blank histories, incompatible owners, byte-preserved files/index/seeds,
reopening the same store and retry after a readable history is restored. All 91
focused tests and all 855 Flutter tests and analysis pass, including the
unchanged explicit Recovery and selector journeys. Production code shrinks by
13 lines. Exact `c9c28c8` ZIP/APK acceptance passed on Mac and physical Samsung:
open the existing primary, switch to the existing secondary, cold process
restart, reopen the secondary and return to the primary. Both runtimes retained
their Capsule inventories, network, Starter/relationship counts and Ledger
heads (Mac v121/v71, Samsung v17/v12). All installed Mac ZIP entries and the
installed Android APK matched their packaged bytes; Samsung retained its
original installation time and signer. Seven of nine Mac baseline files were
unchanged, including every Ledger and metadata file. Two rewritten recovery
envelopes still contained the same history as their primary Ledgers. The first
Mac seed wait timed out; normal retry after owner Keychain approval opened the
same Capsule. Cold reopen needed no further prompt. Temporary installer copies
were removed. Invalid-history refusal and repair/retry remain source-test
evidence; no working files were corrupted, new Capsule/plugin grant/message
created, Jack opened, trade started or VPS changed during acceptance.

### Qualified Opaque Package Storage Preservation

Keep package storage values distinct from absence or read failure. Empty and
whitespace strings are valid opaque `data-` values and must survive reopening
and package replacement. A retained but invalid workspace must fail through
the existing decoder before package evaluation or dispatch, retain its bytes
and authority, and allow retry after the file becomes readable and valid.

The [common API contract](plugins/plugin_host_api_v1.md) owns this boundary.
Reuse `PluginWorkspaceRuntime` and `CapsuleFileStore.readPluginState`; remove
the preliminary existence check and lossy empty-value normalization. Only
`PathNotFoundException` means absence. Package interpretation remains in the
package, and retained workspace/authority decoding remains in the executor.
Two host owners and one storage-read path remain before/after, with no new API,
file, service, schema, store, permission or runtime entity.

Five regressions reproduce the defect on the previous source: opaque values
lost across runtime/package replacement, a retained empty or whitespace
workspace treated as a new invocation, and an unreadable path treated as missing.
All 85 focused and 849 Flutter tests and analysis pass. Qualification uses only
existing temporary-file/workspace fixtures, preserves pending data and authority
through failure/retry, and exercises the existing replacement/removal checks.
The production change is two net lines. Exact ZIP/APK acceptance from `d1419ca`
passed on Mac and physical Samsung: existing Chat and Jack open and return to
the same Capsule, with cold process restart and Jack reopening. Mac retained
its saved connection and grant deadline; Samsung retained MNT/all, 1 USDT/20%,
with new entries still off. The three/two Capsule inventories, three installed
packages per device and Ledger hashes remained unchanged. The installed Mac
bundle matches all ZIP entries and the installed APK matches its packaged hash.
Read-failure injection remains temporary-file evidence; no working file was
corrupted or new grant, Start, message, trade or VPS update requested.

### Qualified Core Projection Preservation

Preserve existing Capsule metadata when refreshing the derived Core projection.
The tolerant read used for recovery returned null for both absence and failure;
the update path then wrote a projection-only file over unreadable metadata.
Only a confirmed missing path may initialize an empty metadata map. A read or
parse failure must preserve the existing bytes, allow retry, and leave the
authoritative Ledger/backup generation independent of this optional cache.

The [Ledger persistence contract](architecture/continuous-ledger-protocol-v5.md)
owns this boundary. Open/restart and normal snapshot save already converge in
`CapsuleFileStore.writeCoreProjection`; keep that owner and ordered writer.
Use the pinned Dart `PathNotFoundException` rather than another mode, schema,
service or fallback. Core remains the interpreter and the file store remains
the publication owner: two owners and one projection-write path before/after.
No new file, API, store, Capsule, permission or runtime entity is introduced.

Five regressions reproduced destructive replacement for empty, malformed,
non-map and invalid UTF-8 state, including the Ledger/backup save journey.
Qualification uses temporary files in the existing tests, a reopened store,
genuine absence, and successful retry after metadata becomes readable. Working
Capsules, seeds, plugins, trading and VPS are outside fault injection. All 76
focused and 844 Flutter tests, analysis and repository review gates pass. The
production change is six net lines; the existing tolerant recovery read is
unchanged. Exact ZIP/APK acceptance from `8734137` passed on Mac and physical
Samsung: existing Capsules open, switch, survive a cold restart and return with
the same identity, network, relationship counts and Ledger hashes. Mac retains
three Capsules (the opened Ledgers are v121/v71); Samsung retains two (v17/v12).
The installed Mac bundle matches every ZIP entry and the installed APK matches
the packaged SHA-256. No working metadata was corrupted, new permission issued,
message sent, plugin action started or VPS changed during this acceptance.

### Qualified Remote Workspace Presentation

Reopen an assigned VPS workspace while its autonomous cycle is awaiting a
service response. The owner must receive the package's retained presentation
and current grant metadata without waiting for the effect workflow to finish.
Reading status must not dispatch package requests, write private state, repeat
Start or claim fresh exchange reconciliation. A failed read remains unavailable.

The [common API contract](plugins/plugin_host_api_v1.md) owns the behavior.
Reuse the existing workspace invocation, atomic checkpoint and authority lease:
`status` renders once outside the action lease, while an exact adoption replay
acknowledges through authority alone. New adoption and ordinary actions retain
their serialized custody/effect path. Owner, package and capability checks,
Stop/revocation propagation and unresolved effect evidence remain binding.
Package workflow and generic runtime remain two owners, with one effect lane;
no new service, file, command, schema, persistent cache or plugin-specific rule.

Qualification covers blocked-cycle status and adoption replay, unchanged opaque
state/evidence, source revocation during a blocked request, package replacement,
removal, owner switching, cold runtime presentation and status before adoption.
Restoring either old queue dependency makes the blocked-cycle regression time
out; the repaired executor completes it while the response remains pending.
All 63 workspace tests, 838 Flutter tests, analysis and repository review gates
pass. Green CI `44149849429` built the exact runner used for the owner-authorized
runtime-only VPS update. All 14 data files were byte-identical across the swap;
grant revision 5 and the existing MNT-USDT/all assignment were retained.
Server status took 0.418 seconds after startup and 0.654 seconds while an HTTPS
request was in flight. Native Jack reopened and returned to the same Capsule
before the cycle completed; a later status still had no completed-cycle result
and returned in 0.932 seconds without an observation error.

The existing Mac Capsule 1.0.6/build 100060029 was neither rebuilt nor
reinstalled. No new permission or Keychain prompt was needed; owner Ledger/state
hashes remained unchanged. This qualifies remote presentation, not fresh
exchange reconciliation or a completed trade. No new Capsule, strategy change,
website/VPN change or financial Start was introduced. Results belong to
`workspace_status_read_20261117` in the existing acceptance record below.

### Qualified Bounded Native Package Import

Keep native package import responsive before the existing package-size check.
The Add package screen buffered the entire selected file before inspection;
Discovery checksum verification did the same before preflight. An oversized
selection or download could therefore exhaust the Dart heap before rejection.
Remove those two eager buffers through the existing file-copy and hash-stream
APIs, without changing the 8 MiB package limit, archive rules, trust order,
execution retirement, grants, registry transaction or retained state.

The [package lifecycle](architecture/plugin-package-lifecycle.md) owns the I/O
ordering. Four existing owners remain four; whole-file buffering paths before
workspace preflight shrink from two to zero. The implementation changes two
production lines and adds no file, service, DTO, schema, API, store, permission
or runtime entity. Supported native pickers already return file-backed inputs.
The existing durable registry writer remains the publication boundary.

Source checks cover complete multi-chunk archive digests, tampering at the
archive tail before retirement, the retained size rejection before ZIP parsing,
and the existing picker/workspace/registry journeys. Source validation passed:
135 focused tests, all 832 Flutter tests, analysis and review gates.

Exact source `837b5ad` passed CI and packaged Mac/Samsung acceptance in existing
Capsules: native import, 9 MiB size rejection before installation, official
Chat replacement and signed Discovery update, retained cache, cold restart
and return. Owner Ledger, Chat history and workspace-state files remained
unchanged; temporary inputs were removed. The earlier Mac window-observation
failure cleared after the owner rebooted and reconnected Computer Use. Results
and artifact digests belong to `plugin_input_streaming_20261117` in the existing
acceptance record below. Native peak memory and an actual OOM were not measured;
this qualifies the bounded installation journey and removal of the two eager
Dart buffers, not a measured total-process memory ceiling.

### Qualified Discovery Candidate Rejection

Reject an invalid Discovery update before ending the installed package's
existing workflow. A corrupt archive, wrong plugin/version or mismatched legacy
filename version must leave execution, grants, credentials, opaque state and
the current registration alone. This closes a concrete installation defect;
it does not implement unavailable-VPS replacement or change custody, removal,
reconnection or authority inheritance.

The [package lifecycle](architecture/plugin-package-lifecycle.md) owns the
changed ordering. Four existing owners remain four; two source handoff paths
converge into one. Shared version resolution removes the registry-only helpers.
Production code shrinks by seven lines; no file, service, DTO, runtime operation,
schema, store or permanent archive is added. Later retirement/write failures
remain visible and never silently resume an ended autonomous workflow.

Six initial temporary-storage regressions reproduced premature retirement for
local and HTTP archives with invalid structure, plugin identity or version.
Qualification also covers legacy filename mismatch, source-file replacement
during retirement and retry after an unavailable old executor. Source tests
use an in-process HTTP server and synthetic packages; working Capsules, secrets
and remote executors are untouched. The earlier metadata-only rollback test is
replaced by these execution/registry-preservation checks. All 829 Flutter tests,
analyze and repository review gates pass. Exact `9564317` Mac ZIP and Samsung APK
qualified updating Chat 0.2.2 to 0.2.3 through signed Discovery, opening,
cold process restart, reopening and return to the same existing
Capsule. Mac retained 75 messages and Samsung 24, both with their unchanged
100 MB budgets. All three Mac and both Samsung identities retained their full
Ledger heads. The installed binaries matched their packaged artifacts. No new
Capsule, message, access grant, Jack action or VPS operation was introduced.
The initial Mac seed wait timed out; an ordinary retry after owner Keychain
approval opened the same Capsule, and cold reopen needed no further prompt.
Native acceptance uses healthy owner data; rejected candidates and retirement
failures remain source-test evidence. Artifact-bound results belong to
`discovery_update_validation_20261117` in the existing acceptance record below.

### Qualified Jack Fresh Start

An explicit Jack Start ends the previous assignment and applies the selected
settings without waiting for its exchange orders or positions to complete.
Earlier orders remain at the exchange for the owner to manage outside Hivra.
In the qualified 0.2.7 package, ordinary restart and Stop new entries recovered
the current assignment. A fresh Start left earlier active and parked plans with
the owner. The current restart boundary belongs to the
[trading brief](plugins/trading-plugin-mvp.md).

Jack 0.2.7 resets current-run strategy state through the existing
package Start action and retains the connected account, dispatch-identity map
and last-trade locator. Ending an assignment does not claim its trade closed.
Retained identities still prevent replay; they do not authorize continued
management. Fresh cycles reacquire market/account evidence. The workspace and
grant explain the consequence before Start. Remove the prior Start-through-
recovery path and its running-flag/request-discard workarounds. Host authority
and package workflow keep two owners and one Start custody path; no host
runtime change, API, schema, store, archive or runtime entity is added.

Two regressions failed before the repair. All 103 Jack tests, the complete
plugin review and 57 existing workspace-boundary tests passed; Flutter analyze
passed. The built WASM passed same-instrument replacement with an outstanding
position/reducing exit, changed settings, a further instrument change, retained
dispatch identities, acknowledgement replay, refusal of old-device control and
revocation after invalid Start through the unchanged headless custody owner.
No effect was dispatched. The same existing probe also retained partial exit
fills and reacquired a confirmed full trade result without enlarging sandbox
bounds. All provider evidence was synthetic in one temporary runtime, removed
after the check; these probes did not touch working Capsules or the VPS.

Separately, the canonical 0.2.7 package passed in-place replacement of 0.2.6,
opening, retained MNT settings, cold restart and return to the same existing
Samsung Capsule. Both existing identities and full Ledger heads were retained,
along with the same three installed packages. The owner-approved local cycle
was stopped and its permission revoked before replacement; the new package did
not inherit execution authority or restart it. No Capsule rebuild, new grant,
financial Start, explicit order cancellation/position closure or VPS operation
was requested in this Samsung acceptance. Earlier Mac native Start evidence is
retained separately. A later read-only provider check matched the checkpoint's
entry, profit-exit and position identities to full entry/exit fills, fees and
the final absence of the managed position and open orders. The unfilled stop
was cancelled. This confirms a live entry-to-TP/closure; reentry and restart
during an open position remain unqualified. Canonical bytes, native receipts
and integration state belong to the existing source-bound acceptance evidence.
Discovery set `v0.2.14-plugins` binds the same accepted Jack 0.2.7 ZIP and the
unchanged Chat/Moltbook packages under the existing catalog trust root.

### Qualified Ledger Snapshot Preservation

Preserve the exported Capsule owner and latest durable Ledger generation when
normal foreground and worker saves overlap or finish after a Capsule switch.
A save carries its Ledger, owner and derived projection before asynchronous
storage; it must not select its destination from a later active native context.
The existing version/hash comparison and complete Ledger/backup/projection write
must be ordered together so a delayed older save cannot replace newer history.

Foreground saves converge on the existing owner-targeted snapshot writer. Reuse
the backup-import publication queue for the whole persistence operation, across
service instances, and release it after failure so retry remains possible.
Remove the foreground-only directory selection, duplicate stale comparison and
write-time identity reconciliation. Refresh only the producing owner's index
heartbeat; do not switch the active Capsule. Publication retains one owner,
normal read/compare/publish paths shrink from two to one, and the existing queue
remains one. The physical file writer is unchanged. No new service, schema,
store, runtime API, archive or runtime entity is introduced. Birth, deletion,
identity migration, native Ledger validation, backup formats and recovery
fallback retain their existing scope.

Three synthetic-storage regressions reproduced a cross-Capsule overwrite and
rollback from three retained events to two through both save inputs. Source
qualification also covers independent service instances, backup-write failure,
same-generation retry, stale/equal-history behavior, ownerless exports and
legacy identity metadata. All 96 focused and 820 full Flutter tests, analyze
and review gates passed. The repair removes one net production line in existing
files, including its existing-factory test injection. Exact `6195ef8` Mac ZIP
and Samsung APK passed in-place update, normal refresh, switching between two
existing Capsules, cold process restart, reopening the second Capsule and return
to the original Capsule. All three Mac and two Samsung identities retained their
Ledger versions and full authenticated heads. Installed Mac bundle files and
the public Samsung APK matched the packaged artifacts. Seven of ten Mac
baseline files were byte-identical, including all three projections and the
package registry. Normal publication rewrote two recovery envelopes and the
second Capsule's Ledger JSON; every primary/recovery Ledger pair matched, and
Core reopened the same authenticated histories. Backup export timestamps are
not a history identity. The first Mac seed request outlasted its wait; ordinary
retry opened the same Capsule after owner Keychain approval. The second seed
was approved on Mac; cold reopen then required no further prompt.

Native acceptance uses healthy existing data; failure and interleaving evidence
remains in temporary synthetic source tests. No Capsule, message, package
replacement, permission, trading action, release or VPS mutation was created.
Jack was not opened. Seed records and working files were not fault-injected.
Merge and release remain separate owner choices.

### Qualified Deferred-Chat Inbox Preservation

Preserve Chat messages awaiting peer confirmation when their existing deferred
inbox cannot be read or saved. A missing file and a valid empty inbox remain
empty; existing blank bytes, malformed or unsupported snapshots, incomplete
record sets, duplicate identities and wrong-Capsule records must not become a
partial or empty writable queue. Validate the whole snapshot in the existing
deferred-inbox owner before projection or replacement. The existing receive
result must report a safe failure without disclosing file contents and must
leave adapter events unacknowledged until the durable handoff succeeds.

Retry uses the same receive path after storage recovers. If the timeline was
already committed before a deferred-inbox write failed, replay must retain its
stable message identities without duplicating content. The existing item cap,
first-seen expiry, schema and Core-only backup exclusion are unchanged; this is
not an archive, new retention guarantee or new delivery protocol. File access,
deferred-inbox parsing and Chat receive retain their three existing owners and
one handoff path. Remove the lossy empty/partial-read fallback instead of adding
a repair store, controller, API, permission or runtime entity.

Twelve regressions failed before the repair. All 81 focused and 813 full Flutter
tests, analyze and repository review gates passed, including retained limit/
expiry and replay after a committed timeline followed by a failed deferred
write. The repair adds 25 production lines in existing files and introduces no
runtime owner or write path. Source fault checks use temporary synthetic files
only. Exact `bc24dd6` Mac ZIP and Samsung APK passed in-place update, existing
Chat open, retained-history inspection, cache-budget inspection/Cancel, cold
process restart and return to the same Capsule. Repeated reads retained 75
messages on Mac and 24 messages / 100 MB on Samsung without changing either
budget. The three Mac and two Samsung identities, Ledger versions/hashes and
installed packages remained present. All 18 Mac baseline file hashes remained
unchanged. Installed Mac bundle files and the public Samsung APK matched the
packaged artifacts. The initial Mac Keychain handoff outlasted its wait; ordinary
retry opened the same Capsule, and cold reopen needed no further prompt.
Samsung used authorized visible ADB input, not private-file extraction. No new
Capsule, message, permission, trading action, publication or VPS mutation
occurred. Healthy native reads do not qualify injected corruption on owner
files or new end-to-end delivery; failure and retry evidence remains in the
source regressions. PR #442 is merged with green CI main. Release remains a
separate owner choice.

### Qualified Selected-Backup Restore Preservation

Preserve existing Capsule data and avoid partial publication when restoring any
supported backup format. Import Backup and phrase Recovery with a selected file
must converge on the existing atomic import owner, including encrypted v2,
plaintext v1 and raw-Ledger compatibility inputs. The seed and the native
read-only Ledger validator are required before any import writes; asking for
the matching phrase precedes publication rather than repairing authority after
legacy data has already been written. Existing Capsules are never overwritten
or merged with a snapshot. Wrong identity, invalid Ledger or unavailable secure
storage must leave existing data intact; failed staging rolls back and the same
import can retry.

Reuse the existing v3 staging, index/seed rollback and package admission path;
remove the direct legacy snapshot writer and phrase-recovery fallback instead
of adding guards to each path. Backup publication retains one persistence owner
and shrinks from two paths to one. The codec remains the format owner; no new
schema, store, API, controller, permission or runtime entity is introduced.
Core-only export scope and separate seed custody remain unchanged. Seed-only
identity recovery and existing read-only full-state v3 compatibility are outside
this repair and retain their existing behavior.

Source regressions use temporary synthetic files and fake secure storage only;
no installed Capsule, seed, backup, message, trading session or VPS is mutated.
Nine regressions reproduced the legacy overwrite, missing native validation and
partial-publication failures before the repair. All 108 focused and 799 full
Flutter tests, analyze and repository review gates passed; the existing native
Ledger-validator regression also passed without changing active runtime state.
Exact `287e911` Mac ZIP and Samsung APK passed cancellation, refusal to replace
an existing Capsule, preserved data, cold process restart and return. The owner
then authorized one disposable test identity for actual fresh-target restore.
Its native v3 Core export was 9,370 bytes. After confirmed deletion on Mac,
Import Backup restored the same identity, full Ledger hash, version 6, six
events and five starters; the displayed starter IDs matched. Importing that file
on Samsung, where the test identity did not exist, produced the same state.
Both restored copies passed cold process restart. Native deletion then removed
the test identity and its seed on both devices; both digest-matched temporary
backup copies were removed. Final cold launches showed only the original three Mac
and two Samsung Capsules with their original Ledger versions/hashes. All 18
Mac baseline file hashes remained unchanged. The earlier refusal smoke retained
installed packages; its temporary Samsung Core export went to recoverable
Trash, which was not purged. No new permission, message, trading action or VPS
mutation occurred. This qualifies fresh-target native v3 Core restore for the
tested Genesis history and preservation of existing data; it does not qualify
every legacy format natively or full long-term User Lifetime recovery.

### Qualified Retained-Chat Read Preservation

Preserve the retained Chat window when its existing encrypted timeline is blank.
The shared file owner distinguishes a missing timeline from existing empty or
whitespace bytes. The existing timeline owner rejects those bytes rather than
initializing an empty history: budget changes and incoming/outgoing durable
updates cannot replace the source, and ingress is not acknowledged before a
successful durable handoff. Restoring a valid source allows the same owner to
retry and recover its saved budget, completed messages and unresolved sends.

Missing files and authenticated empty timelines remain valid. The owner-selected
byte budget, completed-message eviction, encryption, Core-only backup scope and
read markers are unchanged. File access and encrypted timeline retention keep
their two existing owners and one durable timeline-write path; no new API,
schema, store, retry controller or runtime entity is introduced. All 55 focused
Chat tests, 782 Flutter tests, analyze and review gates passed. Four regressions
failed before the repair. Fault tests use temporary synthetic files only.
Exact `c1835c5` Mac ZIP and Samsung APK passed in-place update, existing Chat
open, saved-budget inspection/Cancel, cold process restart and return to the
same Capsule. Repeated reads retained 75 messages / 100 MB on Mac and
24 messages / 100 MB on Samsung. All 18 Mac baseline file hashes and both
visible Samsung Ledger hashes were retained. Samsung mirror touch injection
was unavailable; after one owner navigation step, visible UI taps/swipes used
the previously requested ADB fallback. No private Android files were extracted
or changed. Working history was not fault-injected; native acceptance covers
healthy reads/restart, not injected corruption or end-to-end delivery. No new
Capsules, messages, permissions, publications, trading or VPS mutations occurred.

### Qualified Delivery-Outbox Preservation

Preserve delivery recovery evidence when the existing outbox is unreadable.
`CapsuleFileStore` distinguishes a missing file from existing blank bytes;
`DeliveryOutboxStore` rejects an invalid or unsupported schema, incomplete
record set, duplicate identity or wrong-Capsule record before migration or
mutation. Failed reads/rewrite cannot become an empty queue or erase prior
publication evidence. Valid legacy schemas retain the existing quarantine and
receipt semantics. The same delivery lifecycle stops a failed scheduled pump,
handles its error once and releases it for a later ordinary retry; it does not
dispatch from an unreadable source or add another retry controller.

The Ledger remains authoritative; the existing outbox remains a local delivery
recovery index, not a service archive or guaranteed end-to-end queue. No new
schema, store, API, runtime owner or repair workflow is introduced. File access,
outbox parsing/mutation and delivery scheduling retain their three existing
owners and one canonical delivery path. All 57 focused store/lifecycle/invitation
and inspection tests, 778 Flutter tests, analyze and review gates passed.
Source fault tests use temporary files and synthetic records only. Exact
`bd10b05` Mac ZIP and Samsung APK passed healthy local inspection, cold process
restart, repeated outbox reads and return to the same existing Capsule. Counts
remained 38 records / 37 published / 0 pending on Mac and 5 / 5 / 0 on Samsung.
Mac baseline file hashes and both visible Samsung Ledger hashes were retained.
Diagnosis made no AI provider call; no new permissions or outgoing messages
were issued. Working owner files were not fault-injected: malformed source and
failed rewrites are qualified by source tests only. Live sends,
invitations/revocations, new Capsules, trading, publications and VPS mutations
remain excluded; this does not qualify end-to-end delivery.

### Qualified Recovery-Seed Migration Preservation

Preserve recovery seeds through failed legacy plaintext migration. Capsule
selection and bootstrap retain the existing `CapsuleSeedStore` migration path:
validate every source entry before writing, refuse conflicting secure seeds,
reuse identical stored entries, and delete the source only after all entries
are confirmed in secure storage. A differing visible legacy copy retains both
sources and blocks completion instead of silently deleting the other copy.
Unreadable data or failed native reads,
writes/read-back block activation with the existing retryable error instead
of deleting the source or reporting a missing seed. Retry may reuse verified
partial writes; it introduces no repair service, new plaintext fallback,
credential prompt, schema, API or persistence owner. Key derivation, Core,
Ledger and backup scope are unchanged. Migration source bytes and the secure
destination remain separate until successful verification.

All 87 focused seed/bootstrap/backup/selector/recovery tests, 757 Flutter tests,
analyze and review gates passed. Regression tests use temporary files and
synthetic secure storage only; working owner seed records are not fault-injected.
The existing migration owner/path remains 1/1, with no additional runtime files
or entities. Exact `d3a171c` Mac ZIP and Samsung APK passed existing-Capsule
open, cold process restart and return. Mac returned through the selector
without another unlock after restart; all three Ledger files, card/name files,
package registry and recovery bytes retained their baseline hashes. Samsung
retained both Ledger versions/hashes, its signer and original install time;
Jack open/return required no renewed permission or Start. Installed bundle/APK
bytes matched their packaged artifacts. The first Mac activation elapsed during
the owner Keychain handoff; ordinary retry opened the same Capsule without a
second prompt. Results belong to `seed_migration_preservation_20261112` in the
existing acceptance record. Healthy native open does not qualify injected
migration failure: malformed legacy sources and native storage faults retain
source-test evidence only. No new Capsule, trading, publication or VPS mutation
was used. These are unpublished test artifacts, not a release qualification.

### Qualified Plugin-Credential Read Preservation

Preserve plugin credentials when native storage returns an unreadable vault.
Only a missing Keychain entry starts an empty vault; an existing empty or
whitespace-only value follows the existing malformed-JSON failure path. Every
picker, reference resolution, connection save and cleanup retains the same
`CapsuleScopedSecretVault` owner. A failed read must neither overwrite native
storage nor cache an empty replacement, so retry can read a restored valid
record without restarting the application. No new store, permission, prompt,
repair, migration, API or runtime owner is introduced.

Source regressions use synthetic storage only and cover blank/malformed data,
rejected mutations, unchanged bytes, retry and existing package-removal failure
retention. All 73 focused vault/workspace tests, 740 Flutter tests, analyze and
review gates passed. Exact `e4afbd1` Mac ZIP and Samsung APK qualified saved
reference pickers, cancellation without renewed access, cold process restart
and return to the same Capsule. Mac retained all three Ledger files, card/name
files, package registry and recovery bytes; Samsung retained both Ledger
versions/hashes, its signer and original install time. Installed bytes matched
the packaged artifacts. Existing Moltbook reference metadata remained readable;
no credential values were extracted and no Allow or Start was used. Results
belong to `secret_vault_read_preservation_20261112` in the existing acceptance
record. Working Keychain records were not fault-injected: corruption/retry
remains source-test evidence, not native failure qualification. Trading,
publications and VPS changes were excluded.

### Qualified Saved-Card Read Recovery

Make saved-card loading failures visible and retryable in Settings. Initial
summary, opening and post-mutation refresh use one existing list read; the
separate raw-entry count methods are removed. Loading is not zero, and a thrown
read failure is unavailable information, not an empty address book. Tapping
the existing list retries the same reader; a successful empty read alone shows
zero cards. Raw exceptions and file contents are not disclosed.

Unavailable optional contact names must not hide readable cards: the dialog
shows Capsule addresses and a clear names-unavailable notice. Reopening reads
names again. The canonical card and name stores retain their existing parsing,
write protection and lifecycle; the legacy non-object card-root read fallback
is unchanged. No repair, schema, storage, host API or runtime owner is added.
Source checks cover parser/I/O failure, repeated failure, recovery to populated
and empty lists, deferred completion after disposal and optional-name recovery
at phone/desktop widths. All 40 focused tests, 736 Flutter tests, analyze and
review gates passed. Exact `3585315` Mac ZIP and Samsung APK qualified repeated
read/open/close, cold process restart and return in the existing Capsules.
Counts stayed 10/2 and names remained unchanged. Mac retained the card and
name-file hashes, Ledgers and Jack recovery bytes; Samsung retained both Ledger
hashes, its signer and original installation time. Installed bytes matched the
packaged artifacts. These unpublished test artifacts use the guard-permitted
`v1.0.6-test1` build number for an in-place Android update; no release was made.
Artifact-bound results belong to `contact_list_retry_20261111` in the existing
acceptance record. Working files were not fault-injected: failure/retry and
optional-name failure/recovery remain widget-test evidence. No new Capsule or
contact, data mutation, message, trading or VPS mutation was used.

### Qualified Contact-Name Preservation

Keep owner-local contact names intact when a rename fails or overlaps another
rename. `CapsuleContactLabelStore` remains the only name owner and write path;
its existing Capsule file and atomic writer are retained. The whole mutation
is serialized per file across store instances. Missing data may start empty;
an existing empty, malformed or unsupported file is not permission to replace
the saved names. Read-only presentation retains its best-effort fallback.
This is local restart retention, not a new archive, backup, repair or migration.

The existing name dialog must show a safe save failure, keep the entered name
and allow retry without claiming a successful rename. A committed card removal
still completes if its optional local-name cleanup fails; the names file is
retained and that cleanup failure is disclosed. Core, card identity, provider
protocols, secrets and Ledger do not change. Source qualification uses temporary
file faults, two simultaneous store instances and phone/desktop widget journeys;
20 focused tests, all 730 Flutter tests, analyze and review gates passed.
Exact `50cc1a7` Mac ZIP and Samsung APK qualified saving the current value,
cancelling a changed draft, reopening the original value, cold process restart
and return to the same Capsule. Mac retained all three name-file hashes, the
card inventory, Ledgers and Jack recovery bytes. Samsung retained both card
labels and Ledger v17/v12 hashes; its existing empty name stayed unset. Card
counts remained 10/2. Installed bytes matched the packaged artifacts, and
Samsung retained its signer and original install time. Artifact-bound results
belong to `contact_label_preservation_20261111` in the existing acceptance record.
Working data was not fault-injected: corrupt-file failure/retry and optional
name-cleanup failure remain source-test evidence. No new Capsule, contact,
message, trading Start or VPS mutation was used.

### Qualified Contact-Card Preservation

Preserve an existing contact-card file when it contains syntactically valid
JSON with a non-object root. Explicit import, key synchronization and cleanup
must not reinterpret unreadable saved data as an empty writable address book.
`CapsuleAddressService` enforces this inside its existing per-file mutation
queue before the action or atomic write. Read-only fallback for non-object
roots remains unchanged, and optional routing metadata must not block Core
activation. There is no new store, repair path, backup, schema or migration.

Source regressions cover malformed JSON, array/null/scalar roots, every card
mutation entry point, unchanged bytes and successful concurrent operations
after an external repair. Working owner data is not fault-injected. Exact
`e18d09b` Mac ZIP and Samsung APK qualified existing-card reimport, unchanged
card counts (10/2), cold restart and return to the same Capsule. Mac upgraded
an existing v1 own card with its signed Share-card output and repeated
that import; Samsung reimported its existing signed card. Ledger v121/v17 and
Mac recovery-file hashes remained unchanged. Artifact digests and bounded
acceptance are recorded in the existing `acceptance.json` under
`contact_card_preservation_20261111`; native corrupt-file recovery is not claimed.
No new Capsule, contact, relationship, message, trading Start or VPS mutation
was used.

### Qualified Plugins Inventory Recovery

Make Plugins recover visibly from an unreadable local package inventory. A
failed registry read is unavailable information, not an empty installation.
The screen must end loading, show a safe retry action, and avoid offering
package mutations or activation until the canonical registry can be read.
Retry reuses that registry; no screen repair, alternate inventory, new store,
service or provider policy is introduced. Working owner files must not be
corrupted to exercise the failure.

Widget regressions reproduce malformed-file and filesystem failures at phone
and desktop widths, repeated failure, successful retry and package activation.
All 713 Flutter tests, analyze and review gates passed. Exact ZIP/APK from
`c8a079b` qualified healthy inventory, published-catalog loading and Jack
open/return on Mac and Samsung. Mac's three Ledgers, recovery files and package
registry were unchanged; Samsung retained its original install time, both
Capsule Ledger hashes and three package versions. The installed APK digest
matched the packaged artifact. These checks introduced no new Capsule, grant,
trading Start or VPS mutation. Native owner files were not fault-injected;
malformed-file and I/O failure/retry remain widget and registry-test evidence.
Artifact-bound results belong to `plugin_inventory_retry_20261111` in the
existing acceptance record below.

### Qualified Local Package Removal

Remove the existing local Jack package on Mac through Plugins → Remove without
contacting a previously selected VPS. A saved connection is a transport choice,
not an execution assignment. Keep the existing registry, secret cleanup and
opaque recovery retention; an assigned VPS still requires authenticated return,
and malformed execution controls still fail closed. No manual data cleanup,
new Capsule, trading Start or VPS mutation is part of this acceptance.

Source regressions reproduce the failure with a replaced local grant and an
unavailable saved server, and cover retained remote authority and corrupt grant
data. The exact 475620b Mac ZIP qualified native removal, absence after a cold
restart, Discovery reinstall and Jack open/return in the same existing Capsule.
All three Ledgers, Jack's three recovery files and the other package records
remained unchanged. No new access, Start, manual cleanup or VPS mutation was
performed. Artifact-bound evidence is in the existing acceptance record below.

### Qualified Jack Market-History Result

Make Jack read all selected timeframes for a contract listed inside its bounded
600-candle window. Existing Mac and Samsung 0.2.4 both reject MNT's leading daily
pages: the service has 459 contiguous daily candles including the current one,
not 600. Its matching contract reports launch time 1754539200000; the first daily
candle starts at 1754524800000. The first 96-candle page from that listing candle
is complete. A missing pre-listing candle is not an internal service gap.

The package owns the adjustment. A short leading page may trigger one public
contract read; only unique matching-symbol launch evidence inside the requested
window can move its start. Re-read through the same bounded page path and retain
all gap, closed-candle, current-quote and zone first-known coverage checks. Missing
or contradictory launch evidence still fails. Blindly skipping empty pages is
rejected because it could hide unavailable history. No host operation, provider
adapter, persistent listing cache, strategy change or new Capsule is needed.

Qualification requires listing/gap/restart regressions, the canonical replacement
WASM, complete fresh native reads on Mac/Samsung, preserved pending-order identity,
return and restart. Initial native reproduction retained Ledger v121/v13, left
both schedules off and restored MNT 1m through successful read-only refreshes.
Listing qualification requires no Start, exchange mutation or VPS update.
Canonical 0.2.6 passes
102 package tests, both repository CIs and the existing actual-WASM replacement
probe. Mac completed two fresh native all-frame reads, the second after a cold
process restart with saved access and the same selection. Each reached
`complete=true`; every required frame had a newer quote observation and its
last closed candle matched that observation. The original MNT 1m read also
completed. Capsule and host production code were not changed or rebuilt.
Samsung's canonical 0.2.6 replacement retained the pending MNT order and saved
one-hour access. Its first all-frame read ended visibly with `100410`; after a
pause and cold process restart, the same native action finished without error
and returned a fresh quote. Fresh Open orders returned the same four IDs.
On 11 November, two more native all-frame reads completed without a visible
error, including one after another cold restart. Saved access, the selection,
Capsule and Ledger v13 survived. The second read reconciled the same 220.16 MNT
entry as closed by SL: average entry 0.4542, exit 0.4556, trading PnL -0.308224
USDT and signed fees -0.070151 USDT, yielding -0.378375 USDT excluding funding.
Matched fills and flat position/order evidence confirmed that result; a fresh
open-order read retained the unrelated BUY/LONG trigger order without adoption
or cancellation. The initial `100410` remains in the evidence; these successful
repeats establish the bounded native read journey, not continuous rate stability.
Android acceptance used native UI results; individual raw frame timestamps were
not inspected. The final MNT 1m read recovered after one visible unavailable
service response, then returned a fresh quote and the same confirmed SL result.
Return preserved Ledger v13 and three packages, with the automatic cycle off.
No Start or exchange mutation was used for these checks.

A separate unsigned GET sequence reproduced `100410` on request 22 at roughly
1.2-second dispatch spacing; the host, credentials and WASM were absent. A slower
constant alone still met a later rejection. The repaired package reuses its
existing transient retry count and wait requests: rejected pages keep their
exact offset, cooldown increases and remaining candle reads slow down. The two
retries remain bounded across the action; mutation requests gain no retry. The
same public paging algorithm completed all six frames in 50 requests, including
two real rate rejections followed by successful reads of those exact pages.
Moving this service policy into a host throttle is rejected. Enlarging candle
responses is unnecessary and would change the proven sandbox/input budget.
A persistent provider refusal still ends visibly rather than fabricating data
or retrying indefinitely. Results belong to `jack_market_history_20261108` and
its `rate_recovery` section in the existing acceptance record.

The completed-trade accounting repair uses the observed service fill shape;
Capsule production code is unchanged. Its existing actual-WASM probe covers
partial/full reducing fills, reopen and executor replacement/removal. Mac
replacement and fresh reads confirmed its retained MNT SL; Samsung's later
0.2.6 read above also exercised closed-trade arithmetic and flat reconciliation.
These retained trades do not qualify new-cycle TP, closure/reentry or restart
during a managed trade. Earlier results belong to
`jack_completed_trade_20261105.fill_response_repair_20261108` in the existing
acceptance record.

The owner separately pressed Start on Samsung on 11 November with MNT-USDT 1m,
1 USDT / 20%, using the existing one-hour permission. A local cycle completed
with no eligible entry and no order sent; the following cycle reported an
unavailable service response without blind resubmission. After permission expiry
the native workspace showed inactive permissions and automatic cycle off.
This qualifies local Start/expiry observation, not a new trade or continuous
operation. Results belong to `rate_recovery.samsung_026.owner_start_20261111`
under `jack_market_history_20261108` in the same acceptance record.

Owner Start/device replacement is accepted on the exact main-equivalent
Mac/Samsung artifacts for MNT-USDT 1m, 1 USDT / 20%. Each owner Start replaced
the managed process, ended the prior executor and completed package cycles;
Samsung continued with its app process stopped, then reopened saved access and
returned to the same Capsule without root setup. The pre-existing MNT position
and its orders were unchanged. Results belong to
`vps_start_replacement_20261105.current_main_start_acceptance_20261108` in the
existing acceptance record. Failed/stale Start retains source/real-WASM evidence;
no working owner data was fault-injected. This does not qualify a new entry fill
or completed trade.

Stopped recovery after server-identity/device replacement is merged in PR #427
and accepted on exact Mac/Samsung artifacts with the same source tree as main
`cdee304`. Owner-verified root repair, saved-key cold reopen, sealed-checkpoint
return, failed-open local revocation and unavailable-network controls passed;
Samsung reopened the saved VPS after the owner restored VPN. Permissions stayed
revoked and opaque checkpoints were retained. Results belong to
`vps_start_replacement_20261105.stopped_recovery_20261107.identity_recovery.android_offline_revocation_20261107`
in the existing acceptance record below. This closes stopped recovery, not
financial Start or Jack's completed-trade journey.

The canonical Moltbook 0.8.6 package and Capsule `5673149` APK are installed in
the same Samsung Capsule, with Ledger v13 and saved credentials retained.
Owner Start completed a cycle at 15:22:07 MSK on 2026-11-08: all five recent
GitHub source commits were already represented in verified service posts, so
the package sent no duplicate. Independent public reads confirmed those source
matches. Schedule state, last result and Run/Stop controls were visible before
configuration and survived workspace return/reopen. The owner-authorized local
schedule remains enabled; the app must stay open. Results belong to
`owner_grant_reuse_20261107.moltbook_samsung_start_20261108.source_repair` in the
existing acceptance record. This qualifies the repaired Samsung cycle and
presentation, not a new 0.8.6 publication/challenge or native injected gateway
failure; those paths retain regression-test evidence. No new Capsule, API,
store, Jack action or VPS mutation was introduced.

The registry corruption repair is merged and accepted for source faults and
exact Mac/Samsung healthy-inventory smoke in `registry_corruption_20261107` of
the existing acceptance record below. Owner data was not fault-injected.

The import form, Cloudflare Account ID form and bounded owner-connection reuse
journeys are accepted on their recorded artifacts. The existing acceptance
record below owns the results: `card_import_layout_20261107`,
`cloudflare_account_form_20261107` and
`owner_grant_reuse_20261107.current_main_qualification`. The last covers cold
Mac/Samsung launch, saved access, repeated Connect, AI preparation without
sending and return. These results do not qualify destructive removal or Jack's
remote/trading journey; a clean `main` does not close those debts.

## Runtime Work Still Awaiting Acceptance

The common API contract owns behavior; the existing acceptance record owns
artifact-bound results. Source tests, fixtures and earlier packaged runs do not
qualify changed bytes. Accepted bounded journeys do not close unrelated runtime
work.

| Bounded outcome | Source behavior / remaining acceptance |
| --- | --- |
| Preserve private files when native secret cleanup fails | The existing removal path cleans secrets before files. Fault-injected module tests cover both retention choices, non-executable pending state and retry with a reopened registry; native Keychain failure is not exercised on working owner data. Healthy canonical-index deletion without unlocking unrelated Capsules is qualified in the selected outcome above; native failure retention remains source-test evidence. |
| Use one peer address and retain concurrent card updates | Chat and pair-attestation exchange share the address owner; persistence delegates card writes and cleanup. Source tests cover precedence, concurrent mutation, reopen and corrupt-file behavior. Exact e265681 Mac/Samsung smoke qualified existing-card reimport, one Mac-to-Samsung message, cold process restart and return. Real contact/Capsule deletion and new invitation were excluded on owner data; those cases retain source-test evidence. Results: `address_consolidation_20261107` in the existing acceptance record below. |
| Show Jack's actual completed trade and continue | Package-owned last-trade locator and pre-dispatch recovery use the common API. Native Mac and Samsung reads reconstructed their retained MNT SL results; Samsung 0.2.6 also retired the filled entry after complete flat evidence. Replacement, cold restart and return passed without rebuilding Capsule. Live new-cycle TP/closure/reentry and restart during a managed trade remain open; historical SL reconciliation does not qualify them. |

These source repairs are not qualified by the published test3 artifacts.
Moltbook's independent Discovery update on Mac and Samsung qualified package
replacement/open/return without rebuilding Capsule; exact 0.8.4 live writes
were not repeated. Earlier authorized publication evidence is package-specific,
and generated prose remains model-dependent. General host/package convergence
is still open.

The original Discovery delivery qualified install/open/return and restart on
its recorded Mac/Samsung bytes. It did not qualify full trading outcomes,
continuous operation or later host changes. Market-history qualification does
not establish a completed live trade; a successful 1m read alone does not
qualify every supported timeframe.
Native Intel, a separate macOS account, long-term migration and complete User
Lifetime qualification remain unconfirmed. They do not expand the required
runtime matrix defined above.

## Retained Product Decisions

These accepted scopes remain binding when selecting later work; contracts own
their protocol details and evidence owns the tested runtime limits.

| Decision | Retained scope | Contract |
| --- | --- | --- |
| Core-only backup | Authenticated Ledger and Capsule type/network metadata; seed custody stays separate. Application content, operational pair attestations, queues, contact labels, packages and checkpoints may be lost on recovery. Reinstall/reconnect and reacquire peer evidence; no renewed effect authority. Application size/corruption/removal cannot block Core export. Legacy full-state v3 is read-only import compatibility. | [Specification](specification.md) |
| Chat retention | Owner-configured completed-message window, default 100 MB across conversations. Evict oldest completed content; retain pending/ambiguous delivery evidence, Core and Ledger. Keep the local window across restart/replacement; Core-only backup does not transfer it. No full-history synchronization or recovery of evicted content. | [Delivery lifecycle](architecture/transport-delivery-lifecycle.md) |
| Analyst disclosure | Show actual local observations and an exact redacted outbound preview. Missing evidence stays unavailable; edits/refreshed evidence invalidate preview. Preview needs no provider key. Acceptance covers truthful disclosure, not general diagnostic coverage or model-answer quality. | [AI runtime](architecture/capsule-ai-runtime.md) |
| Replaceable inference | Supported protocols share one transport. Owners may change endpoints/models or reconnect without rebuilding Capsule; a new protocol can require a host extension. Saved connections and model weights stay outside Core. | [AI runtime](architecture/capsule-ai-runtime.md) |
| Package/host boundary | Owner settings and Start may grant the autonomous workflow; dispatch checks package, scope, current authority and sandbox. Host does not repeat strategy/editorial policy. A mandatory service-history archive and per-step approvals are not API requirements. | [Plugin Host API](plugins/plugin_host_api_v1.md) |

## Evidence Index

Use the row matching the changed journey. Historical evidence remains bound to
its source, artifact and scope; it is not a new permission or completion claim.

| Journey | Existing evidence owner |
| --- | --- |
| Releases and exact packaged signoff | [Manual signoff](checklists/release-manual-signoff-log.md) |
| Capsule/Jack/Discovery and later owner-grant acceptance | `/Volumes/Dev/projects/hivra-artifacts/jack-capsule-acceptance-20261103/acceptance.json`; Jack completed-trade observations use its `jack_completed_trade_20261105` section |
| Moltbook candidate, publication and independent 0.8.4 Discovery delivery | `/Volumes/Dev/projects/hivra-artifacts/jack-capsule-acceptance-20261103/moltbook-smoke-20261104/plugin-candidate.json` |
| Earlier Moltbook read/prepare and owner connections | `/Volumes/Dev/projects/hivra-artifacts/moltbook-live-read-prepare-20261101`; `/Volumes/Dev/projects/hivra-artifacts/owner-connection-20261101` |
| Core backup | `/Volumes/Dev/projects/hivra-artifacts/core-backup-20261102/acceptance.json`; does not qualify physical-device peer-evidence reacquisition |
| Chat retention | `/Volumes/Dev/projects/hivra-artifacts/chat-retention-20261102/acceptance.json` |
| Analyst disclosure | `/Volumes/Dev/projects/hivra-artifacts/analyst-evidence-20261102/acceptance.json` |
| Inference connection/change/restart/removal | `/Volumes/Dev/projects/hivra-artifacts/inference-connections-20261102/native-acceptance.json` |

## Deferred Product Work

These entries record accepted product boundaries for future selection, not
implemented guarantees or permission to begin every item. Carry the selected
entry's required retention, permitted eviction/re-entry and non-goals into its
existing contract, tests and acceptance; do not expand them implicitly.

- Package replacement through reconnection: installing a replacement must not
  require preserving the old package's credentials or complete private state.
  Host-held connection secrets may remain scoped in secure storage, or the
  owner may supply them again when the new package reconnects. Reacquire
  provider-verifiable orders, positions or publication state through the same
  adapter/effect owners; do not require a duplicate permanent service archive.
  Non-reconstructible owner data follows an explicit retention choice. Keep
  the minimal identity/evidence needed to reconcile unresolved sends and avoid
  duplicates. Separate package installation/UI availability from resuming a
  remote executor: old authority must not silently transfer or create two
  authorized financial executors. Acceptance covers replacement, reconnect,
  provider-state recovery and restart, including an unavailable old VPS;
  mandatory whole-checkpoint migration and automatic authority renewal are
  not acceptance requirements. Current 1.x behavior remains unchanged pending
  the selected implementation and its compatibility checks.
- New Chat UX and Moltbook engagement features remain outside the selected
  package-replacement outcome; they do not reopen the Capsule release scope.
- Jack live closure/reentry and continuous VPS evidence remain experimental
  follow-up, not a second v1 development stream.
- Flutter host/plugin convergence, measured 1.x compatibility boundaries,
  crypto-agility, and Trust Layer issue `#7` remain retained architectural
  debt. Select them only when they block the selected product journey or close
  a concrete security/correctness defect.
- Reassess owner/capability boundaries before closing the retained host debt:
  installation-wide package/version and deletion scope, same-owner context
  recovery, reference-specific workspace/provider bindings, host editorial and
  local-budget policy, and UI-bound execution lifetime are current limits to
  evaluate, not permanent Person-First requirements. Select one bounded owner
  journey before implementation. Analyst's truthful disclosure repair is complete;
  broader useful technical coverage remains separate from privacy and coarse
  error categorization.

## Authority

1. `product-axis.md`: permanent laws and target runtime shape.
2. `specification.md`: maintained 1.x protocol.
3. Focused contracts: capability semantics.
4. This file: current state and the single selected product outcome.
5. `roadmap.md`: milestone/debt index; Git, pull requests, releases, tests,
   and evidence logs retain history.

## Integration Boundary

`main` changes only through a pull request with required `review-gates`.
Repository validation does not authorize a tag, Release, packaged smoke, VPS
mutation, or external effect.
