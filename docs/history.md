# History

Superseded designs move here with a "superseded by" link.

## The needs writer's fallback (before round 4)

Superseded by [needs.md](needs.md#the-store) ("Cost" and "Writing"). Before the fix of that round every write threw in the fast serializer (a PSObject wrapper in the model) and fell back to
`ConvertTo-Json`: 200-460 ms under the lock in a fresh process, and samples were lost with about 8 writers at once.
