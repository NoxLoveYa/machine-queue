# History

Superseded designs move here with a "superseded by" link.

## The journal import `-Seed` (v0.1 rounds 5-9, removed in Q9s)

Superseded by [needs.md](needs.md#the-store) (learned sizes come from real runs; `-Seed` is planned for v0.2). `mq job -History -Needs -Seed` imported the finished attempts of the job journal as samples (memory only, no cores) so a new store had history on day one: one locked write, the newest `Window` attempts of each command oldest first, a second import adding nothing; it skipped attempts the runner measured, dated more than a day ahead of the seeding clock or older than `MaxAgeDays` (printing the reasons), dropped a peak above 2 x the machine's memory, ranked the entries it made last in the cut, and counted the samples whose entry survived the cut. After rounds 6-8 found that it overwrote live data (a journal dated ahead took the window, a far-future attempt lifted the ceiling for the other commands, an older sibling replaced live runs in the family window), its rule was that a seed fills only an entry the store has no usable sample for. It still produced release-blocking findings in rounds 5-9, so v0.1 ships without it: `Add-NeedSamples` has no seed branch, `Limit-NeedEntries` no ranking-last group.

## The needs writer's fallback (before round 4)

Superseded by [needs.md](needs.md#the-store) ("Cost" and "Writing"). Before the fix of that round every write threw in the fast serializer (a PSObject wrapper in the model) and fell back to
`ConvertTo-Json`: 200-460 ms under the lock in a fresh process, and samples were lost with about 8 writers at once.
