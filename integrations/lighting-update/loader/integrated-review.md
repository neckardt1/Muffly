# Integrated remote + QR and owner-authorized compatible updater

The installed predecessor is exact Manual e62a719. The remote Iroh and public-key
QR product changes are independently reviewed and merged at
778b1e309c45023eb844092b802ad3c00bc5926f. The fixed bootstrap migrates once from
that predecessor, including remote/QR and the updater; neither code merge nor
signing enables real hardware.

## Scope

- Exact original immutable code/manager verified; copy only code and apply
  exact remote/QR overlay. Retain original code/manager for pre-exposure
  code rollback. Current controller/grants/pairings/schedules are never
  replaced by an update. A root-only FileVault snapshot is taken once, after
  idle/stop, for separately reviewed manual disaster recovery only.
- Enrollment remains LAN-only and locked. Approved operational peers may use
  authenticated Iroh relay/discovery after explicit local physical consent
  and per-phone remote opt-in; QR approval requires canonical key and TTY.
- Release channels manual-remote-v3 / lighting-v3 keep old channels separate.
  Only observations.js and scheduler.js are eligible. The owner authorizes
  exact tested green main under fixed repository/workflow/signature policy,
  not an invented independent human/App reviewer. Arbitrary approved JS has
  full Lighting UID controller, fabric, grant and device authority; there
  is no language-level confinement. Root never executes release JS. Changes
  to privilege, native/loader/transport/enrollment/auth/storage schemas,
  verifier/trust and runtime require separately reviewed offline work.
- Held or pending receipt: emergency stop first, then a narrowly permitted
  stopped-state revoke with both jobs/processes absent, no generation and
  durable stop fence. No receipt alteration or re-enable during revoke.

## Exact gate sequence

1. Independently review exact operational patch, workflow and immutable packet
   pins. Owner explicitly approves the green-tested-main trust boundary
   before signing workflow merge. No routine per-release owner prompts.
2. Approved exact merge on main triggers first actual signed release. Confirm
   genuine Muffly provenance and full public pinned verifier acceptance,
   record exact source SHA and canonical layer hash. No forged reviewer,
   test signer or substitute provider proof.
3. Actual hosted disposable system-domain run 52664255200 / 163048093361 passed
   core commit, failed-trial rollback and withdrawal; actual mapped manager,
   supervisor and worker, credentials, KeepAlive restart, durable pending
   recovery, queued synthetic mutation fence, and cleanup. This does not
   claim real Mini administrator installation, OS reboot or physical hardware.
4. Give one independently digest-checked administrator command with exact
   packet, manifest, first signed source SHA and layer hash. The bootstrap
   verifies protected runtime, provisions the separate disabled verifier UID,
   repeats the restricted signed release proof and local smoke, checks idle
   before and after stop and creates a root-private local snapshot. Old
   manager cannot atomically drain concurrent manual commands; avoid phone
   commands during this ceremony. Retain current controller state. Explicit
   stopped publication and separate physical enable consent after migration.
5. Nick tests his chosen physical light and the phone's remote path separately;
   no agent test lamp command. Confirm existing phone grants and saved schedule
   preserved, outsider/revoked rejection, and no public enrollment window.

See bootstrap-readme.md and the release profile README for exact local
maintenance/recovery contract. No test pin or synthetic fixture may be
installed on the real Mini.
