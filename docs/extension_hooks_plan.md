# Extending the Acta event store

Acta 0.5.0 provides three optional hooks. Configure them during boot.
Applications own the event table migrations and indexes. Acta still
assigns stream sequences, signs rows and dispatches events.

```ruby
# config/initializers/acta.rb
Rails.application.config.to_prepare do
  Acta.event_record_base = ApplicationRecord
end

Acta.event_column :tenant_id
Acta.event_column :workspace_id
Acta.event_column(:schema_version) { 1 }

# Example for a host using activerecord-tenanted
Acta.around_task do |_operation, task|
  tenant = ENV.fetch("ARTENANT")
  raise ArgumentError, "Unknown tenant" unless ApplicationRecord.tenants.include?(tenant)

  ApplicationRecord.with_tenant(tenant) { task.call }
end
```

Only the base class assignment belongs inside `to_prepare`. Register
columns and the task wrapper once. Refer to reloadable classes inside
the blocks so they resolve at execution time.

## Share a connection with the application

By default `Acta::Record` inherits from `Acta::EventsRecord`, which inherits
from `ActiveRecord::Base`. Set `Acta.event_record_base` to an abstract
application record class before querying the event store. Acta rebuilds
its two record classes on that base so they inherit the application's
connection routing. This lets a projection and its event share the same
transaction on the same tenant database.

Reading `Acta.event_record_base` returns the configured parent.
Reassigning the same class is safe. Replace calls to the deprecated
`Acta.set_events_record_parent!(ApplicationRecord)` with
`Acta.event_record_base = ApplicationRecord`.

## Populate event columns

Create columns and indexes in a host migration before deploying the
registration. For example, to filter events by workspace, add a nullable
string and index to the events table.

```ruby
add_column :events, :workspace_id, :string
add_index :events, :workspace_id
```

`Acta.event_column :workspace_id` copies the serialized payload's
`"workspace_id"` value, or nil if absent. An explicit block can instead
return a constant or derive a value from the read-only serialized payload.

```ruby
Acta.event_column(:organisation_id) do |payload|
  payload["organisation_id"] || payload["company_id"]
end
```

- Register lowercase names using letters, digits and underscores, starting
  with a letter. Duplicate names and Acta-owned columns are rejected.
  Registration closes on first write or integrity scan. Schema validation
  uses the active database, so boot and migration tasks need no tenant.
- Return a String for string or text columns, an Integer for integer
  columns, and true or false for booleans. A nullable column accepts nil.
  A missing value is written as NULL. Supply an explicit extractor for
  a constant value, even if the database defines a default.
- Each extractor runs once per emit attempt, inside the transaction before
  insertion. An exception rolls back the write before dispatch. Keep blocks
  free of external side effects. Encrypted attributes are serialized as
  ciphertext. Avoid modifying event rows with callbacks or triggers.
- Verification, signature backfill and replay never rerun these extractors.
  [Upcasters](upcasters.md) transform historical events in memory. A physical
  column addition alone requires no change to the event version.

## Evolve a signed store

With [integrity enabled](event_integrity.md), v1 includes one sorted JSON
object containing the names and values of populated registered columns.
Only SQL NULL is omitted. False, zero and empty text are signed. The object
is empty when no registered values are present. The signature envelope
stays `v1.<key_id>.<signature>`. Applications do not store column lists
in the envelope or add a second signature column.

A row signing `{"tenant_id":"acme"}` still produces that object after
adding a nullable `workspace_id` with no non-null default. A later row can
sign `{"tenant_id":"acme","workspace_id":"engineering"}`. Filling in the
older row's NULL, changing a value or clearing a signed column will fail
verification.

1. Before first signing, finish historical corrections and register existing
   populated columns. Backfill signs their stored values as they stand.
2. After signing, add new columns as nullable with no non-null default on
   every tenant database. Preserve old names, types and registrations.
   Registering a previously populated field changes the historical input.
3. Deploy the same registry to every reader, verifier and writer before
   populating the new field. Retain it with the trusted configuration used
   for restores. A standalone verifier can register the same names without
   application extractors. A column that was always NULL is indistinguishable
   from an absent one.
4. To retire a nullable column, keep it registered and return nil on future
   writes. Use projections for data that needs ongoing correction.

The final v1 input differs from the pre-release prototype. Its signatures
are incompatible. Do not mix prototype and final signatures in a store.

## Wrap integrity tasks

`Acta.around_task` receives an operation symbol and a callable. The two
built-in operations are `:verify` and `:backfill`, including dry runs.
The wrapper runs after Rails initialization and before the first Acta
schema or connection lookup by the task. Call `task.call` synchronously
and exactly once. Setup, operation and cleanup failures propagate. Success
is printed only after the wrapper returns.

```sh
ARTENANT=example bin/rails acta:integrity:backfill DRY_RUN=1
ARTENANT=example bin/rails acta:integrity:backfill
ARTENANT=example bin/rails acta:integrity:verify
```

Follow the [offline cutover procedure](event_integrity.md) and pause all
writers before backfill. Select each tenant explicitly. The final verification
inside backfill uses the same wrapper invocation. Direct Ruby calls, including
`Acta.verify!` and `Acta.rebuild!`, continue to use the caller's context.
