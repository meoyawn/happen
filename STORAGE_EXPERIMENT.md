Storage experiment: pi, November 3, 2026.

Happen base: `4c090a10766065c2991763f62f950fbdae2c6472`. Reference checkout: `/Users/meoyawn/Developer/github/pi`, pinned at `35dfa757378bd7a8570670e99c2687bdd1039a06`.

Entries contain Pi model messages; tasks are complete replacement records; documents have versioned base/delta revisions. Each tool has pending admission, a separately committed execute checkpoint before invocation, and a terminal result. Nested-call documents retire with their parent. Assistant entries retain reasoning signatures and provider tool IDs. The native writer accepts ordered logical batches in one SQL transaction and publishes receipts after COMMIT.

The implementation is in [durable.dart](packages/storage/lib/src/durable.dart) and
[native_adapter.dart](packages/storage/lib/src/native_adapter.dart). It replaces the previous Happen event tables and UI projections.
The physical layout is one `history.sqlite` per session, with WAL, `synchronous=NORMAL`, foreign keys enabled and a 512 KiB cache.
Small CLI configuration, pending-input routing state and code-mode KV values share that database.

Provider-neutral model items live in EntryRecord.data.happenItems, with happenSeq for compaction-window selection. These reconstruction payloads are included in measured database sizes and reported separately.

37 tests pass in [packages/storage/test/architecture](packages/storage/test/architecture), including four
common CLI contracts. The native tests adapt `packages/durable/src/testing/storage-conformance.ts`. They exercise real on-disk SQLite, independent readers,
transaction rollback, close/reopen, ordering and the backend's durability boundary.
This is a selected contract port, not a line-for-line translation of every upstream test.

The full Pi scheduler, concurrent group-commit scheduling, tool plugins and prompt-section renderer are outside this CLI port. Live-document changes use a valid root-replacement Chord delta rather than reproducing upstream field-by-field delta granularity. Token accounting is retained; monetary usage costs are zero when Happen provides no price. Server websocket and desktop conversation integration are outside these experiments.

After the correctness gate, the existing CLI runs with `--telemetry --provider openai --model gpt-6.1-terra --reasoning max`.
Chrome runs headless in an isolated profile. A real captured request tape is then replayed using
[tool/storage_benchmark.dart](tool/storage_benchmark.dart) through the storage owner and packages/telemetry.
Each replay uses a fresh session database and checks exact model context after close/reopen.

Local artifacts and the shared comparison are under
`/Users/meoyawn/Developer/happen/.local/storage-architectures/`.
