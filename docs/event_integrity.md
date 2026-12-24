# Sign and verify events

Acta can sign each event as part of the existing write transaction.
A failed signature aborts the write. Enabling signing leaves the
`Acta.emit` API, payloads and normal reads unchanged.

Use this feature to check the contents of a restored event store.
A valid signature means a holder of the private key signed those values.
Anyone controlling the signing process may still produce new valid
signatures. Preserve an independent backup and trusted public keys.

## Prepare a key

Generate a dedicated Ed25519 key pair on a trusted machine. Use new
filenames and a separate pair for each independent trust boundary.

```sh
umask 077
openssl genpkey -algorithm ED25519 -out acta-private.pem
openssl pkey -in acta-private.pem -pubout -out acta-public.pem
```

Keep the private PEM in a secret store such as Rails credentials under
`acta.signing_key`. Retain the public PEM outside production. Keep both
files out of source control. The signing key must be an unencrypted PEM
when passed to Acta. Avoid putting it on the command line.

## New applications

The install migration includes a nullable text column named `signature`.
Set the key in the application class before boot.

```ruby
# config/application.rb
config.acta.signing_key = Rails.application.credentials.acta.fetch(:signing_key)
```

For a non-Rails process call `Acta.configure_integrity(signing_key: private_pem)`
during startup. Leave the settings absent to keep signing disabled. Acta
rejects an explicitly empty or invalid key. Make the same settings available
to every writer, including worker processes. Direct SQL and writes to
`Acta::Record` bypass `Acta.emit` and will not sign events automatically.

## Existing databases

1. Rehearse on an isolated copy. For SQLite, a [Litestream restore](https://litestream.io/reference/restore/)
   is a good way to measure time and disk usage. Keep a separate backup.
2. Upgrade Acta with signing disabled. Generate and apply the additive
   migration. Use `--database=catalog` on the generator if the events
   database has its own migration path.

   ```sh
   bin/rails generate acta:integrity
   bin/rails db:migrate
   ```

3. Pause **all writers**, including jobs, and take a fresh backup. Keep
   writers paused through the final verification. Configure the private key
   for the task and all writers. Run one backfill per events database, with
   the host's normal routing context set for each shard.
4. Check the dry run counts against your expected history.

   ```sh
   bin/rails acta:integrity:backfill DRY_RUN=1
   ```

5. If you accept that baseline, run the write pass and verify it.

   ```sh
   bin/rails acta:integrity:backfill
   bin/rails acta:integrity:verify
   ```

6. Record the cutover date, counts and public key independently. Restart
   writers with signing enabled. Verify again after the first new append.
   Preserve the column and keys if you roll back the application.

Backfill preflights the entire database, then updates only null signature
fields in batches of 500 and verifies the result. Events are read in stream
sequence order. Existing signatures must verify, and the task rejects
sequence gaps, incomplete stream identities and signed rows following
unsigned rows in the same stream. It never calls subscribers or upcasters.

A failure exits nonzero. Check the failing row and committed counts.
An interrupted write rolls back the current batch. Resume with the same
command while writers remain paused. Previously committed rows are verified
and skipped. A fully signed database gets zero updates.

**Backfill is for adoption only.** A missing signature on the last event
or on an unstreamed row looks like legacy data. Running backfill after
cutover could legitimize a change. Investigate unexpected unsigned rows
against independent evidence. Historical signatures attest only to the
values accepted during migration.

## Verify and recover

For a restored copy, provide a trusted array of public PEMs **without**
setting a signing key. This mode refuses to emit events or backfill.
Verification needs neither the original event classes nor decryption keys.

```ruby
# Verification-only process, outside Rails
require "acta"
ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: "restored.sqlite3")
Acta.configure_integrity(verification_keys: [ File.read("acta-public.pem") ])
Acta.verify! # => { scanned: 1200, verified: 1200, unsigned: 0 }
```

In Rails, set `config.acta.verification_keys` to the same array and run
`bin/rails acta:integrity:verify`. To rotate, deploy the new private key
and include the old public keys in `verification_keys`. Keep the old
public keys as long as you retain their events. Never re-sign old events
during rotation.

- `Acta.verify_stream!(type: :book, key: "42")` checks one stream.
- `Acta.verify!` checks all streams and unstreamed events. Both return
  counts and raise `Acta::IntegrityError` on a failed check. Zero rows
  means there was nothing to verify.
- `Acta.rebuild!(verify: true)` verifies before clearing projections and
  replays the same snapshot. Pause writers for the rebuild. Run outside
  any existing PostgreSQL transaction unless its isolation level is
  repeatable read or serializable. Replay still needs the usual classes
  and any necessary decryption keys. Ordinary `rebuild!` remains unchanged.

## What the signatures cover

Version 1 stores `v1.<key_id>.<signature>`. The ID is the lowercase SHA-256
hex fingerprint of the public key's DER SubjectPublicKeyInfo. The signature
is unpadded base64url Ed25519 output. The [signed field order](event_integrity_plan.md#2-specify-one-signing-format-and-freeze-test-fixtures)
includes the version and key ID, stream identity and position, event
metadata, actor, timestamps, serialized payload, populated
[registered event columns](extension_hooks_plan.md) and the full prior
signature string. Configure the same column names when verifying a restore. The first event in each stream and every unstreamed
event use a null predecessor.

The input is compact UTF-8 JSON. Acta sorts object keys recursively,
preserves array order and integer precision, normalizes decimal notation
by numeric value and writes UTC timestamps with six fractional digits.
Encrypted attributes are signed as stored ciphertext. Append checks the
current head against its predecessor and does not rescan earlier history.

A full check detects internal gaps and changed signed values. A valid
prefix can still verify after deletion of its tail. A whole stream or
unstreamed event can disappear without leaving a local trace. The generated
row ID and global replay order are outside the signature. Compare against
independently retained history to establish completeness and replay order.
