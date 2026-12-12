# Plugin Package Lifecycle v1

Status: normative application-platform contract

## Ownership

`WasmPluginRegistryService` is the sole lifecycle owner for the local plugin
registry and its managed `.wasm` and `.zip` package files. Source catalogs may
download packages and validate catalog metadata, but they do not mutate the
registry or implement rollback. Screens and plugin runtime modules call the
same registry owner.

Plugin registration is application-platform state. It is isolated from the
Capsule Core ledger and does not create domain facts.

## Canonical Transaction

Every load, install, update, and remove operation enters one process-wide
serialized lifecycle:

```text
intent
  -> registry lifecycle lock
  -> read and repair current registry
  -> stage package and run package preflight
  -> run optional source-catalog metadata validation
  -> atomically commit registry.json (removal first records pending cleanup)
  -> remove superseded or unregistered files
  -> result
```

The atomic registry replacement is the commit point. Cleanup after that point
is recovery work and cannot roll back or invalidate the committed record.

## Install And Update

- Native file-picker staging uses the file-backed selection's copy operation;
  catalog SHA-256 verification consumes the staged file as a stream. Neither
  operation buffers the whole unadmitted archive in Dart before package
  preflight. Package bounds and digest validation precede registry publication.
- The existing registry is read before a candidate package is staged.
- Preflight inspects the staged bytes that would become active.
- Source-catalog identity, version, and package-kind validation runs before the
  registry commit.
- Source installation copies or downloads one temporary candidate, checks its
  checksum, inspects the package and matches its catalog metadata. Local and
  HTTP inputs use the same validation. The existing package preflight
  result resolves manifest or legacy filename versions for both this check and
  registry admission; the registry validates its own staged copy before commit.
- A failed preflight, validation, or registry write removes only the staged
  candidate and preserves the previous active record and package.
- An update atomically replaces the active record for the same `plugin_id`.
  Superseded package deletion occurs only after the new registry is durable.
- A successful install cancels local scheduling for the superseded package.
  The previous VPS grant keeps its original package binding. Opening the new
  version reads the status and last completed cycle of that assignment using
  the existing authenticated status request. A failed read shows stale data.
  A confirmed replacement has its own status and exposes no cycle results from
  the new assignment.
  The installed package declares the next Start form. When replacing a VPS
  assignment, compatible fields start with the owner's last confirmed settings
  for this Capsule, even if the previous VPS is offline. New or incompatible
  fields keep the new package's defaults. These are editable values, not a
  transfer of access or execution authority: only the owner's confirmed Start
  applies them to the replacement.

## Remove

- An assigned VPS requires an authenticated return and runner-removal
  acknowledgement before deregistration. A saved VPS connection alone does not
  assign execution: removing a local package does not contact or uninstall that
  server. Invalid execution controls still block removal; they are not evidence
  that remote authority has ended.
- Before cleanup, removal atomically marks the existing registry record as
  `removalPending`. This host-owned status denies runtime binding and replacement;
  it is not plugin-private state and does not create a second registry.
- With admission closed, the application module stops scheduling, drains admitted
  actions and clears Capsule-scoped secrets before deleting private files. A
  native secret cleanup failure leaves private files intact for retry, including
  when saved-data deletion was selected. Common-workspace checkpoints and
  `data-` storage are retained by default; the owner may explicitly select saved-
  data deletion, accepting loss of pending recovery information. Other private
  plugin files are cleared. Cleanup runs outside the registry mutation lock so
  final action checks can finish. Concurrent requests for the same removal share
  one in-process operation. The ended execution grant and legacy opaque
  `external_effects.v1.json` bytes remain retained for custody/compatibility;
  they are not an active common-HTTP effect controller.
- Only successful cleanup removes the registry record and then its package file.
  A cleanup or final registry-write failure retains the non-executable pending
  record. After restart, the installed-package card offers **Retry removal**;
  retry uses the same removal path and skips completed VPS retirement.
- Pending cleanup survives missing package bytes and cannot be bypassed by
  installation or legacy full-state archive recovery. New Core-only backup
  export/recovery does not load packages or depend on completed removals; its
  scope is defined in `../specification.md`.
- The UI displays pending cleanup and a safe failure; it does not report success
  before the module completes or display raw provider/Keychain exceptions.

## Recovery

Every serialized load repairs the managed directory:

- active records whose package is missing are removed through an atomic registry
  rewrite; pending-removal records retain their cleanup obligation;
- duplicate `plugin_id` records retain one active package;
- unreferenced `.wasm`, `.zip`, and atomic temporary files are deleted;
- an empty inventory can start with a confirmed absent registry. A non-regular
  registry path, failed read or malformed inventory stops repair, binding and
  mutation. The complete inventory, including all record and file identities,
  is validated before file reconciliation. The registry and managed files
  remain available for recovery.

This recovery is idempotent. Package or temporary-file cleanup may be retried
after restart without changing the committed registry result.

The Plugins screen treats a failed inventory read as unavailable, never as an
empty registry. It ends loading and offers retry through the same registry.
Package actions and activation remain unavailable until reading succeeds;
refreshing the public catalog does not establish the local installed inventory.
Raw registry errors and file content are not displayed or logged by this path.

A lost VPS return acknowledgement can outlive a package update. The host may
read an old grant for authenticated retirement or a new authorized Start;
ordinary package actions still require the current grant. If the server rebound
an ended grant to new package bytes, accepting its return also requires the
original handoff identity and the stored immutable checkpoint digest. Opaque
workspace state and effect evidence are restored without interpreting
plugin-private fields, and the local grant remains ended.

## Failure Invariants

| Failure point | Durable result |
| --- | --- |
| Before package staging | Previous registry and packages remain unchanged |
| During staging or preflight | Candidate is absent or recoverable as an orphan; previous registration remains active |
| Catalog metadata rejection | Candidate is removed; previous active version remains active |
| Source candidate fails checksum, package or catalog validation | Previous registration, execution, grants, secrets and saved state are preserved |
| Registry commit failure | Previous registry and packages remain active |
| Interruption after install/update commit | New record and package are active; superseded package may remain as a recoverable orphan |
| Removal intent cannot be committed | Previous active record and package remain; cleanup has not started |
| Cleanup fails or is interrupted | Pending record denies execution and remains available for retry after restart |
| Final removal commit fails | Cleaned record remains pending and can be retried idempotently |
| Interruption after final remove commit | Record stays removed; old package may remain as a recoverable orphan |

## Architecture Constraints

- No plugin package lifecycle writes the Core ledger.
- No source catalog, screen, or runtime service owns a parallel registry path.
- Package DTOs remain the existing `WasmPluginRecord`; this lifecycle adds no
  shadow registry or transaction DTO.
- Plugin implementation source and release artifacts remain owned by the
  `hivra-plugins` repository.
