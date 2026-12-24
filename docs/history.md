# History

Superseded designs move here, each with a "superseded by" link.

## The journal import `-Seed`

Superseded by [needs.md](needs.md#the-store): learned sizes come from real runs. `mq job -History -Needs -Seed` was meant
to import the finished attempts of the job journal as samples, so a new store had history on day one. It is not in
0.2.0: `-Seed` is refused with exit 2.

The rules of that design, for a later one: one locked write; the newest `Window` attempts of each command, oldest first;
a seed fills only the entries the store has no usable sample for; an attempt the runner measured, one dated more than a
day ahead of the seeding clock, and one older than `MaxAgeDays` are skipped with the reason printed; a peak over twice
the machine's memory is dropped; seeded entries rank last in the cut. The first design overwrote live data (a journal
dated ahead took the window, a far-future attempt lifted the ceiling for other commands, an older sibling replaced live
runs in the family window). That is why a seed fills only what the store lacks.

## The needs writer's fallback

Superseded by [needs.md](needs.md#the-store). Before the writer was fixed, every write threw in the fast serializer (a
PSObject wrapper in the model) and fell back to `ConvertTo-Json`: 200-460 ms under the lock in a fresh process, and
samples were lost with about 8 writers at once.
