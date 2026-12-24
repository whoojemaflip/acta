# Acta cookbook

Concrete walkthroughs for the shapes Acta apps actually take. The
main [README](../README.md) documents primitives in isolation; this
folder shows how they compose for specific scenarios, with
end-to-end code and the trade-offs that come with each choice.

## Patterns

- [**Event-driven pub/sub**](event_driven_pub_sub.md) — the simplest
  useful Acta shape. One domain event, multiple independent
  subscribers, no event sourcing. AR records remain the source of
  truth; the events table is a free audit log. Compares against AR
  callbacks and `ActiveSupport::Notifications`.
- [**Schema evolution with upcasters**](upcasters.md) — transform
  old-shape events into the current shape at replay time so
  `Acta.rebuild!` stays faithful across migrations. Covers renames,
  fan-outs, drops, stateful context, and the mid-deploy reactor
  edge case.
- [**Event store hooks**](extension_hooks_plan.md) — share the application's
  connection pool, populate and sign additional event columns, and wrap
  maintenance tasks in a tenant context.
- [**Event signatures and historical backfill**](event_integrity.md) —
  upgrade an existing database, sign events, rotate keys and verify a
  restored copy independently.

## Patterns coming later

Recipes will land here when these are written or implemented:

- **Event-sourced aggregates** — projections as the AR view of the
  log; `Acta.rebuild!` as the source-of-truth recovery path. The
  primitive is already documented in the README, but a worked
  example of a full aggregate (command + event + projection +
  replay determinism spec) earns its own page.
- **Process managers (saga)** — coordinating multi-step workflows
  where one event triggers a wait-then-act sequence. Primitive
  tracked in [#27](https://github.com/whoojemaflip/acta/issues/27).
