# Changelog

All notable changes to Acta are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Public API stability begins at v1.0.0. Versions prior to that may make
breaking changes as the API settles through real-world consumer integration.

## [Unreleased]

## [0.5.0] — 2026-12-24

- Populate application-owned event columns with `Acta.event_column`.
  The v1 signature includes all populated registered columns. This revises
  the unreleased prototype format. Prototype signatures are incompatible.
- Add `Acta.around_task` for tenant-aware integrity tasks and
  `Acta.event_record_base=` for shared connection routing. Deprecate
  `Acta.set_events_record_parent!` in favour of the new setter.
- Add opt-in Ed25519 signatures, independent stream chains, public-key
  verification and `Acta.rebuild!(verify: true)`. Existing installations
  can use the [migration and offline backfill tasks](docs/event_integrity.md).
- Check `if_version` against the stream position used for insertion,
  inside the PostgreSQL stream lock or SQLite transaction.
- Add Ruby 4.0 to the test matrix for Rails 7.2, 8.0 and 8.1.

## [0.4.0] — 2026-07-17

Promotes `0.4.0.alpha.1` to stable with no code changes. The alpha's
headline feature — `Acta::Upcaster`, replay-time event transformation
for evolving schemas — held up through Scaff dogfooding; see the
`0.4.0.alpha.1` entry below for the full details. Also rolls up the
unreleased `0.3.1` (`Acta::EventsRecord` abstract base for connection
routing) and `0.3.2` (`Acta.set_events_record_parent!` for pool
sharing) changes, which shipped in the alpha but never as standalone
gems.

## [0.4.0.alpha.1] — 2026-05-22

Prerelease intended for Scaff dogfooding against real prod tenant
data ahead of the Workspaces schema migration. Promote to `0.4.0`
once integration is green.

### Added

- `Acta::Upcaster` — replay-time event transformation for apps whose
  schemas evolve. Apps declare `upcasts(event_type, from:, to:) { ... }`
  blocks on a module that `include Acta::Upcaster`, register it with
  `Acta.register_upcaster(Klass)`, and bump the relevant
  `Acta::Event.event_version`. On every read path
  (`Acta.rebuild!`, `ReactorJob#perform`, the events admin, test
  fixtures) the pipeline walks records pre-hydration through any
  matching upcasters, so projections see the latest shape without
  the stored rows ever being mutated.
- Supported transform shapes: 1-to-1 chaining across N versions,
  1-to-many fan-out (each branch chains independently),
  drop-on-replay (`nil` / `[]`), explicit `context.fail_replay!`,
  and `Acta::Upcaster::NO_OP` as a terminal pass-through. Stateful
  transforms read/write a per-replay `Acta::Upcaster::Context`.
- `Acta::EventsQuery#all` / `#each` now iterate the scope through
  the upcaster pipeline with a single shared `Context` across the
  full pass, matching `Acta.rebuild!` semantics. Single-record
  lookups (`find_by_uuid`, `first`, `last`) deliberately use a
  fresh context — there's no prior history to seed it with — and
  may produce incomplete output for stateful upcasters. The web
  admin shows raw stored rows, sidestepping the question.
  `docs/upcasters.md` carries the read-surface table.
- `Acta::ReplayHaltedByUpcaster`, `Acta::UpcasterRegistryError`,
  `Acta::FutureSchemaVersion` for the corresponding failure modes.
- Testing helpers `Acta::Testing::DSL#acta_seed_event` (insert a
  row at an arbitrary `event_version`, bypassing `Acta.emit`) and
  `#acta_replay(events:, upcasters:)` (seed + register + rebuild
  in one call).
- `docs/upcasters.md` cookbook entry covering renames, fan-outs,
  drops, stateful context, the mid-deploy reactor edge case, and
  test patterns.

No schema migration: the existing `event_version` column carries
upcaster fence semantics. Apps without upcasters see no behavior
change — the pipeline is a one-method-call identity pass.

## [0.3.2] — 2026-05-11

### Added

- `Acta.set_events_record_parent!(klass)` lets a host re-parent
  `Acta::EventsRecord` (and therefore `Acta::Record`) onto a
  custom abstract base. The use case is per-tenant SQLite
  sharding: when the host's tenant-scoped abstract class and
  `Acta::EventsRecord` are independent, Rails 8 multi-DB gives
  them separate connection pools, which trips SQLite write
  contention on cross-pool transactions to the same file. Sharing
  the pool by sharing the parent class fixes this.
  Backwards-compatible — apps that don't call the new method
  see no change.

## [0.3.1] — 2026-05-11

### Added

- `Acta::EventsRecord` abstract base. `Acta::Record` now inherits
  from it so hosts can call `connects_to` (database/role or shards)
  on `Acta::EventsRecord` to route the events table to a specific
  connection. Calling `connects_to` directly on `Acta::Record` was
  rejected by ActiveRecord because the class is concrete (has
  `table_name = "events"` set); the abstract intermediate is the
  idiomatic Rails seam. Backwards-compatible — existing apps that
  don't reopen `EventsRecord` see no change.

## [0.3.0] — 2026-04-28

### Added

- Reactor `queue_as` macro and `Acta.reactor_queue` global default for
  pinning the ActiveJob queue async reactors land on. Per-class
  declarations beat the global default; with neither set, ActiveJob's
  `:default` queue is used. `sync!` reactors are unaffected. Closes #38.

- `Acta::Testing.projection_writes_helper!(config)` adds a
  `with_projection_writes` block helper to every RSpec example. Forwards
  to `Acta::Projection.applying!` so blocks under it pass the
  `acta_managed!` write guard — useful for fixtures, factories, and
  one-off setup. Closes #33.

- README now covers per-emit atomicity, what `applying!` actually does
  (write-path safety net, *not* transaction control), and `rebuild!`
  partial-failure behavior. Closes #34.

### Changed

- Custom AM type classes consolidated under `Acta::Types::*`.
  `Acta::ModelType` → `Acta::Types::Model`,
  `Acta::ArrayType` → `Acta::Types::Array`. The `:encrypted_string`
  type was already there as `Acta::Types::EncryptedString`. The
  user-facing API (`attribute :foo, Class`, `attribute :foo,
  array_of: ...`, `attribute :foo, :encrypted_string`) is unchanged
  — these classes are internal and never appeared in user code,
  README, or specs. Breaking only for someone constructing them
  directly via `Acta::ModelType.new(...)`.

- Lowered Ruby/Rails compat floor: `ruby >= 3.2`, `rails >= 7.2`
  (was 3.4 / 8.1). CI now exercises Ruby 3.2/3.3/3.4 × Rails
  7.2/8.0/8.1. The prior floor reflected "latest at the time" rather
  than actual API requirements; full spec suite passes against all
  three Rails versions. Closes #37.

### Fixed

- Install generator now honors `--database=foo` and writes the migration
  to the target database's `migrations_paths` (typically
  `db/foo_migrate/`) instead of the default `db/migrate/`. Matches AR's
  built-in migration generator behavior. Closes #29.

## [0.2.0] — 2026-04-27

### Added

- `Acta::Projection.truncates(*ar_classes)` — class macro for declaring
  the AR classes a projection owns. Used both as the default `truncate!`
  target list (`delete_all` on each in declared order) and as input to
  `Acta.rebuild!`'s cross-projection ordering: projections whose tables
  are FK-referenced by another projection's tables now run first, so
  children are deleted before their parents — independent of registration
  order. Cycles raise `Acta::TruncateOrderError`. Projections without
  `truncates` declarations keep their existing registration-order
  behavior. The truncate phase runs inside `Projection.applying!`, so
  `acta_managed!` models truncate cleanly. Closes #3.

- `acta_managed!` AR class macro — opt-in safety net for projection-owned
  models. Once an AR model becomes a projection, writes from anywhere
  other than the projection bypass the event log and break
  `Acta.rebuild!` determinism. `acta_managed!` gates every AR write path
  (save / update / destroy / update_columns / update_all / delete_all /
  insert_all / upsert_all) on `Acta::Projection.applying?` and raises
  `Acta::ProjectionWriteError` (or warns, with `on_violation: :warn`)
  when violated. `Acta::Projection.applying! { … }` is the public escape
  hatch for fixtures, migrations, and intentional backfills. Closes #6.

- `Acta::Testing.default_actor!(config, **attrs)` — RSpec configuration
  helper that sets `Acta::Current.actor` before every example and resets
  it after, eliminating the per-spec boilerplate and the easy-to-forget
  `Acta::MissingActor` errors that come with it. Defaults to a
  `system / rspec / test` actor; override any attribute. Closes #8.
- `Acta::Testing::DSL#with_actor(**attrs) { … }` — block-scoped actor
  override for individual examples that need to attribute emissions to
  a specific user. Restores the previous actor when the block returns
  (or raises).

- `Acta::Railtie` — auto-loads projection / handler / reactor classes at boot
  so they self-register before the first emit, even in Rails dev mode where
  Zeitwerk would otherwise lazy-load them on first reference. Without this,
  a projection that nothing has touched yet stays unsubscribed: the emit
  succeeds, the event row is written, and the projection silently never runs.
  Configurable via `config.acta.{projection,handler,reactor}_paths`; defaults
  to `app/projections`, `app/handlers`, `app/reactors`. Set a path list to
  `[]` to opt out. Closes #7.

### Changed

- **Breaking: command DSL collapses around streams, concurrency, and
  emit declarations.**
  - Removed `Acta::Command.stream` macro. Commands no longer declare or
    inherit stream identity — events are the only thing that carries
    stream config.
  - Removed `Acta::Command.on_concurrent_write` macro and the
    capture-at-instantiation / assert-at-emit machinery on Command
    instances.
  - Removed `Acta::Command.emits` macro and `emitted_event_class(es)`.
    The framework no longer asks commands to declare what they emit;
    `def call` is the only source of truth. The "primary event" concept
    that came with single-arg `emits` was a fiction once commands could
    legitimately emit zero, one, or many events.
  - `Acta::Command.call` now returns the command instance (was: the
    return value of the user's `#call` method). Read events back via
    `cmd.emitted_events` — an array of every event emitted during the
    invocation, in order. Idempotent commands return an instance with
    an empty array.
  - Renamed `Acta.emit(event, expected_sequence: N)` keyword to
    `if_version: N`.
  - Renamed `Acta::ConcurrencyConflict` → `Acta::VersionConflict`. Its
    `expected_sequence` / `actual_sequence` readers are now
    `expected_version` / `actual_version`.

  `Acta::Command` now has four moving parts: `param`, `validates`,
  `call`, `emit`. Apps that need optimistic locking write it explicitly
  using the new public primitive:
  ```ruby
  version = Acta.version_of(stream_type: :order, stream_key: order_id)
  emit OrderRenamed.new(...), if_version: version
  ```
  Two lines, fully visible, no macro magic. Most commands need none of
  this and lose nothing.

- `Acta.register_projection` is now idempotent — registering the same
  projection class twice is a no-op instead of double-dispatching events.

### Added

- `Acta.version_of(stream_type:, stream_key:)` — public class method
  returning the current high-water mark for a stream (0 for fresh
  streams). Pair with `Acta.emit(..., if_version:)` for optimistic
  locking.

- Per-attribute payload encryption via `attribute :token, :encrypted_string`.
  Backed by `ActiveRecord::Encryption` — same primary/deterministic/derivation
  keys as Rails AR-encrypted columns, same key-rotation model (append a new
  primary, keep old keys for decryption). In-memory event values stay
  plaintext (`event.token` returns the secret); only the serialized payload
  written to `events.payload` is ciphertext. Resolves the issue where events
  carrying OAuth tokens / API keys would defeat AR encryption on the
  projection's columns by leaving cleartext copies in the audit log. Closes #1.
- `Acta::Event.from_acta_record(envelope:, payload:)` — internal hydration
  hook that routes payload values through `type.deserialize` before
  construction. Used by `EventsQuery` to decrypt `:encrypted_string`
  attributes on read; existing types are unaffected.
- Acta::Web masks encrypted payload leaves as `********` in both the
  row preview and the pretty-JSON detail block. Detection is
  envelope-based (`ActiveRecord::Encryption.encryptor.encrypted?`), so
  any AR-encrypted ciphertext in the payload is masked regardless of
  whether the event class declares `:encrypted_string` — including
  historical events written before the attribute was opted in.

## [0.1.1]

### Added

- `Acta::Command` — new `emits EventClass` class-method DSL. The command
  inherits `stream_type` and `stream_key_attribute` from the declared
  event class, eliminating the duplicate `stream :order, key: :order_id`
  declaration in the common case where a command emits a single event
  for its aggregate. Explicit `stream` on the command still works and
  takes precedence when both are given (useful when the command operates
  on a different aggregate than its emitted event, or doesn't emit an
  Acta event at all).

## [0.1.0]

Feature-complete per the initial implementation plan (M0–M10). Next step
is real-world consumer integration to validate the API before cutting
v1.0.0.

### Core primitives

- `Acta::Event` — ActiveModel-backed event classes with typed payloads,
  validate-on-init, uuid / occurred_at / recorded_at / actor envelope.
- `Acta::Handler` — base primitive with the `on EventClass` DSL and
  auto-registration via Rails eager loading.
- `Acta::Projection < Acta::Handler` — sync + transactional + replayable.
  Raises `ProjectionError` on failure, rolling back the emit. Tracks
  subclasses for `Acta.rebuild!`.
- `Acta::Reactor < Acta::Handler` — after-commit + async via ActiveJob
  (default) or `sync!` opt-in. Skipped during replay.
- `Acta::Command < Acta::Model` — param validation, `stream` declaration,
  `on_concurrent_write :raise` / `:ignore` optimistic-concurrency DSL.
  Raises `InvalidCommand` on param validation failure.
- `Acta::Actor` value object — type, id, source, metadata.
- `Acta::Current` — `ActiveSupport::CurrentAttributes` with an `actor`
  attribute, propagates through ActiveJob.

### Payload shape

- `Acta::Model` base class — `ActiveModel::Attributes` + `ActiveModel::Model`
  + JSON round-trip with schema-drift tolerance.
- Class-typed attributes: `attribute :location, GeoPoint` wraps the class
  in `Acta::ModelType` automatically.
- Array attributes: `attribute :tags, array_of: Tag` wraps the element
  type in `Acta::ArrayType`.
- `Acta::Serializable` concern — opt-in for AR classes to participate as
  payload types with `acta_serialize only:` / `except:` control.
- Nested models and AR classes compose; arrays of either work.

### Storage

- Single events table with identity, stream, payload (JSON/jsonb), actor,
  source, metadata, and dual time columns (`occurred_at` + `recorded_at`).
- Indexes: uuid unique, stream-identity partial unique, event_type,
  actor, source, occurred_at.
- `rails g acta:install` generator for the migration.
- Adapter seam: `Acta::Adapters::SQLite` (default) and
  `Acta::Adapters::Postgres`.
- SQLite: single-writer sequencing with unique-constraint backstop.
- Postgres: `pg_advisory_xact_lock(hashtext(...))` per stream; `uuid` and
  `jsonb` native column types.

### Testing

- `Acta::Testing.test_mode { }` — inline reactors for the block.
- RSpec matchers: `emit(EventClass).with(attrs)`, `emit_events([...])`,
  `emit_any_events`.
- `Acta::Testing::DSL` — given_events / when_command / when_event /
  then_emitted / then_emitted_nothing_else.
- `ensure_replay_deterministic { snapshot }` — catches Time.current,
  rand, and other non-deterministic projection patterns.

### Observability

- ActiveSupport::Notifications:
  - `acta.event_emitted` — `{ event, event_type }`
  - `acta.projection_applied` — `{ event, projection_class }`
  - `acta.reactor_invoked` — `{ event, reactor_class, sync: true }`
  - `acta.reactor_enqueued` — `{ event, reactor_class }`

### Errors

- `Acta::Error` (StandardError)
  - `InvalidEvent` (carries event)
  - `InvalidCommand < CommandError` (carries command)
  - `ConcurrencyConflict` (stream identity, expected/actual sequence)
  - `ProjectionError` (event, projection_class, original)
  - `MissingActor`, `ConfigurationError`, `AdapterError`
  - `UnknownEventType`, `ReplayError`
