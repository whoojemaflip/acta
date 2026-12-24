# Event signatures and historical backfill

**Status — implemented for the next release.** See the
[operator guide](event_integrity.md) for usage and the final v1 format.
This document records the design and acceptance criteria.

An operator should be able to restore a SQLite database from Litestream
and verify the recorded events using trusted public keys alone. Keep the
feature in Acta, opt in at boot, and leave `Acta.emit` and event classes
unchanged. Each stream is an independent ledger. Unstreamed events get
individual signatures.

## What verification establishes

For a stream identified by `(stream_type, stream_key)`, check every signature
in sequence from 1. Each event commits to the **complete stored signature
string** of its immediate predecessor. Only sequence 1 and unstreamed events
use a null predecessor. Never substitute null for a missing predecessor.

| Question | Evidence needed |
| --- | --- |
| Does event 42 match what was signed? | Row 42, the signature from row 41 in that stream, and a trusted public key |
| Is the surviving stream internally consistent? | All its rows in sequence order, including the first |
| Did the stream previously extend beyond 42? | An independently retained later head or copy |
| Was an entire stream or an unstreamed event deleted? | An independent inventory or archive |

An attacker with signing access can produce valid signatures. Backfill
attests to the history accepted at migration time. It cannot establish
the original contents or signing time. The one-column design deliberately
makes no distinction between a backfilled signature and one made at emit.
Keep a dated record of the cutover and trusted public keys outside production.

## 1. Add the schema and boot configuration

- Add nullable `t.text :signature` in
  [the shared schema](../lib/acta/adapters/base.rb). No hash columns or
  separate ledger table. For upgrades, provide a migration generator
  using the install generator's database selection. Guard the addition
  with `column_exists?` because the original install migration calls
  `Acta::Schema.install` from the installed gem when replayed on a fresh DB.
  Never drop signatures automatically on rollback.
- Wire [the Railtie](../lib/acta/railtie.rb) to a shared configuration
  object usable outside Rails. With no integrity settings, keep the
  existing read and write paths working even before the migration.
  With signing configured, validate the key at boot and check the column
  on the active database before writing. Keep migration commands usable.

```ruby
# Configuration in config/application.rb
config.acta.signing_key = Rails.application.credentials.acta.fetch(:signing_key)
```

Derive the current public key automatically. Accept additional trusted
public keys through `config.acta.verification_keys` for rotation and offline
verification. A public-key-only configuration allows verification and
rejects emission. Reject explicit missing or malformed key settings.
Keep secrets out of logs. Use separate keys for independent stores that
must reject each other's events.

**Acceptance** — exercise new installs, upgrades, migration replay, an
unmigrated app with signing disabled, public-only verification, and
misconfigured writers. No failure may silently downgrade a signed write.

## 2. Specify one signing format and freeze test fixtures

Implement the codec, key lookup and signer under `lib/acta/integrity/`.
Share them across live writes, backfill and verification.

- Store `v1.<key_id>.<signature>`. Version 1 uses Ed25519 via Ruby
  OpenSSL, a SHA-256 fingerprint of the public key's DER SubjectPublicKeyInfo
  as lowercase hex, and unpadded base64url signature bytes. Validate the
  format strictly. Only select keys from the trusted local set. Fail on
  unknown versions or keys. Use [RFC 8032 test vectors](https://www.rfc-editor.org/rfc/rfc8032.html#section-7.1)
  to check provider support across the CI matrix before freezing v1.
- Sign one deterministically encoded array. Include a fixed Acta domain
  label, format version, key ID, event fields and predecessor as separate
  elements. Never concatenate variable-length strings. Exclude the current
  signature and database-generated `id`. Never mutate the domain event.

```text
["acta.event", "v1", key_id,
 uuid, event_type, event_version, stream_type, stream_key, stream_sequence,
 payload, actor_type, actor_id, source, metadata, occurred_at, recorded_at,
 populated_event_columns, predecessor_signature_or_null]
```

Always encode `populated_event_columns` as an object, including `{}` when
empty. Sort registered names and omit only SQL NULL values. See the
[event store hooks](extension_hooks_plan.md) for schema evolution.

Use the serialized payload once, including ciphertext. Work from persisted
values before upcasting, constant lookup or decryption. Normalize the
pre-insert values to the same database types, timestamp precision and UTC
representation used on reload. Specify deterministic JSON object ordering,
numeric precision, UTF-8, array order and null handling. Evaluate
[RFC 8785](https://www.rfc-editor.org/rfc/rfc8785.html) against existing
payloads, especially large integer IDs. Reject lossy conversions. Freeze
exact bytes in fixtures before implementing the write path.

**Acceptance** — the same logical values produce identical signed bytes
before insertion and after reload on SQLite and PostgreSQL. Cover nested
JSON, reordered keys, timestamps, UUIDs, numeric stream keys, encrypted
attributes and null metadata. A key rotation continues the previous chain
without changing any historical signature.

## 3. Implement verification and transactional appends

Expose `Acta.verify_stream!(type:, key:)` and `Acta.verify!` over raw
`Acta::Record` rows. Share a single-step verifier internally. Report the
first failure with record ID, UUID, sequence and reason through an
`Acta::IntegrityError`. Omit payloads, actor metadata and key material.

1. For each stream, require a complete identity and contiguous sequences
   starting at 1. Verify each row before carrying its signature forward.
   Verify unstreamed rows independently. Flag partially populated stream
   fields for review, including legacy rows with a type but no key.
2. In [the emit transaction](../lib/acta.rb), serialize once. For a
   streamed append, fetch the head and its predecessor in descending
   sequence order. Use the existing [PostgreSQL advisory lock](../lib/acta/adapters/postgres.rb)
   before reading. On [SQLite](../lib/acta/adapters/sqlite.rb), keep the
   read and insert in the same transaction and retain unique sequence
   enforcement. Always use the current `Acta::Record` connection.
3. Check `if_version` against that same head. Verify the head using its
   predecessor's signature, or null for sequence 1. Refuse missing,
   unsigned or invalid links. This bounded check does not verify the
   earlier history. For an empty stream assign sequence 1.
4. Sign using the new sequence and head signature, then insert the signed
   row before projections run. For an unstreamed emit skip the head query.
   Roll back on failure and dispatch no handlers or reactors. After a
   write conflict, recompute from a fresh head on any retry.

**Acceptance** — cover interleaved streams, concurrent writers, stale
`if_version`, transaction rollback, projection failures and tampered
heads. Full verification must reject edits, skipped or repeated sequences,
invalid headers, missing signatures and moved rows. Include a test showing
that a valid truncated prefix still verifies locally.

## 4. Ship the backfill and verification Rake tasks

Register `lib/acta/tasks/integrity.rake` through the
[Railtie task hook](https://guides.rubyonrails.org/plugins.html#rake-tasks).
Both tasks depend on `:environment` and delegate to testable services.
Operate on the selected events database only. Repeat per shard using the
host's routing context.

| Command | Behaviour |
| --- | --- |
| `bin/rails acta:integrity:backfill DRY_RUN=1` | Validate the proposed baseline and report counts without writes |
| `bin/rails acta:integrity:backfill` | Preflight, sign eligible unsigned rows in batches, then verify the entire store |
| `bin/rails acta:integrity:verify` | Run strict read-only verification, including unstreamed rows |

### Backfill algorithm

1. Pause all writers for the entire operation, including workers. Run one
   operator-controlled task per database. Require the column, a working
   signing key and any historical verification keys. Never run on boot.
2. Preflight the whole store before changing anything. Traverse streamed
   rows by stream identity and sequence, then unstreamed rows by ID.
   Use explicit keyset pagination with a stable tie-breaker. Carry the
   last sequence and signature across batch boundaries. Avoid loading an
   entire stream or relying on an implicit primary-key batch order.
3. Check identities, sequence continuity, canonical encoding and all
   existing signatures. Allow a verified signed prefix followed by an
   unsigned suffix per stream. Reject a signed row after an unsigned gap,
   a malformed non-null signature, an unknown key or an invalid chain.
   A fully signed store verifies and performs zero updates.
4. Repeat the traversal in bounded transactions. Verify and preserve
   existing signatures byte for byte. Sign only SQL `NULL` values using
   the immediately preceding signature, including one just backfilled.
   Update only `signature` with a conditional write matching the row ID
   and `signature IS NULL`. Require exactly one affected row. Bypass
   callbacks, timestamps, upcasters, projections and reactor dispatch.
5. Roll back the current batch on error. Exit nonzero and report the
   failing row and committed counts. Rerun from the beginning to verify
   committed prefixes and resume. After success, run strict verification
   and report scanned, newly signed and previously verified counts.

**Operator boundary** — with one nullable column, an unsigned tail or
unstreamed row could be legacy data or a removed signature. The task
cannot tell which. Use backfill only for initial adoption or resuming that
same paused migration. After cutover, investigate missing signatures
against independent evidence. Never use backfill as automatic repair.

**Acceptance** — test task discovery, dry run, empty stores, mixed
streams, a stream spanning batches, interrupted runs, no-op reruns,
invalid existing signatures and a failed conditional update. Compare
all non-signature fields before and after. Assert zero subscriber calls.

## 5. Rehearse rollout and recovery

1. Rehearse on an isolated [Litestream restore](https://litestream.io/reference/restore/).
   Measure duration and disk use. Keep the original backup and public
   keys independently accessible.
2. Deploy the nullable migration with signing disabled. Pause writers,
   take a fresh backup, configure the signing key, run the dry run and
   inspect the counts. Resolve anomalies before accepting the baseline.
3. Backfill and verify each database. Restart all writers with the same
   configuration. Verify again after the first real append. On failure
   keep writers paused and diagnose or resume. Preserve the signature
   column and keys during a rollback.
4. Verify a subsequent restored copy using only trusted public keys.
   For a verified `Acta.rebuild!`, run strict verification **before**
   projection truncation and replay the same stable snapshot with writers
   paused. Test that a verification failure leaves projections untouched.
   Keep normal reads unchanged for this release.

Run the existing Ruby and Rails CI matrix with both adapters, including
the PostgreSQL concurrency specs. Add a cookbook example and document
rotation, recovery and the trust boundary before release.

### Follow-up work

Plan independent archival of signed rows and stream heads separately.
Preserve global replay order there because `Acta.rebuild!` uses database
IDs and v1 authenticates only per-stream ordering. Keep archive retention
and deletion authority outside the Rails process. Coordinate any future
append-only database controls with the one-time signature update.
