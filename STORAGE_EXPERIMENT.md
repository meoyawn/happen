Storage experiment: opencode, November 3, 2026.

Happen base: `4c090a10766065c2991763f62f950fbdae2c6472`. Reference checkout: `/Users/meoyawn/Developer/github/opencode`, pinned at `3ba597f7769e19cc3b5f67e3d6667e7b6318f6a3`.

The bus uses BEGIN IMMEDIATE, an aggregate sequence, synchronous projection, then COMMIT before notifications. Event-payload retention defaults to false, as in the source. New messages retain content inline; existing normalized session_part rows remain supported and update by ordinal diff. Tool input, call and result are separate bus publications. Explicit publishAll batches share one transaction.

The implementation is in [opencode_native.dart](packages/storage/lib/src/opencode_native.dart) and
[native_adapter.dart](packages/storage/lib/src/native_adapter.dart). It replaces the previous Happen event tables and UI projections.
The physical layout is one `history.sqlite` per session, with WAL, `synchronous=NORMAL`, foreign keys enabled and a 512 KiB cache.
Small CLI configuration, pending-input routing state and code-mode KV values share that database.

Exact provider-neutral context segments live in session_message.data.metadata.happenSegments. Instruction catalogs without an existing message event get a synthetic native context message. These reconstruction payloads are included in measured database sizes and reported separately.

20 tests pass in [packages/storage/test/architecture](packages/storage/test/architecture), including four
common CLI contracts. The native tests adapt `packages/core/test/{bus.test.ts,bus-unpersisted.test.ts,session-projector.test.ts}`. They exercise real on-disk SQLite, independent readers,
transaction rollback, close/reopen, ordering and the backend's durability boundary.
This is a selected contract port, not a line-for-line translation of every upstream test.

The event bus and text/tool projection paths are ported. Experimental media-blob storage, fork/revert UI flows, instruction-file management, distributed bus replication and the complete upstream projector are outside this CLI port. Server websocket and desktop conversation integration are outside these experiments.

After the correctness gate, the existing CLI runs with `--telemetry --provider openai --model gpt-6.1-terra --reasoning max`.
Chrome runs headless in an isolated profile. A real captured request tape is then replayed using
[tool/storage_benchmark.dart](tool/storage_benchmark.dart) through the storage owner and packages/telemetry.
Each replay uses a fresh session database and checks exact model context after close/reopen.

Local artifacts and the shared comparison are under
`/Users/meoyawn/Developer/happen/.local/storage-architectures/`.
