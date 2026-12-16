# History

Superseded designs move here with a "superseded by" link.

## The seed's "newer runs" check (rounds 6-8)

Superseded by [needs.md](needs.md#the-store) ("A seed fills only commands and families the store has never learned") and [scheduler.md](scheduler.md) (`mq job -History -Needs -Seed`). The seed compared each
attempt with the dates of the exact entry's samples: it skipped an attempt that ended at or before a store sample ("the store has newer runs of this command"), ignored a store sample more than a day after the
later of the journal's newest attempt and the seeding clock (a store sample from a clock that stepped), skipped a sample of the same peak that ended within 5 s of it, and checked only the exact entry. Each round
found a new way it overwrote live data: a far-future attempt raised the ceiling for every other command of the batch, a journal dated ahead took the window and every reader skipped it, and an older attempt of a sibling
command replaced live runs in the family window. Now no date of a stored sample is read: a seed adds a sample only to an entry the store has no usable sample for.

## The needs writer's fallback (before round 4)

Superseded by [needs.md](needs.md#the-store) ("Cost" and "Writing"). Before the fix of that round every write threw in the fast serializer (a PSObject wrapper in the model) and fell back to
`ConvertTo-Json`: 200-460 ms under the lock in a fresh process, and samples were lost with about 8 writers at once.
