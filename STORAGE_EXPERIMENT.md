Storage experiment: codex, November 3, 2026.

Happen base: `4c090a10766065c2991763f62f950fbdae2c6472`. Reference checkout: `/Users/meoyawn/Developer/github/codex`, pinned at `f05aa41da6d063cd820dbad207d1cfabae594ff2`.

Each canonical RolloutLine occupies one SQLite row with its serialized byte offset and ordinal. Canonical COMMIT precedes a separate eager materialization transaction. Projection failure preserves canonical success; later catch-up retries bounded suffixes of at most 256 records or 1 MiB. Paginated persistence filters transient events before writing. Completed TurnItems retain their native PascalCase tags; projected ThreadItems use the public lower-camel tags. MCP history results are capped at 64 KiB before persistence.

The implementation is in [codex_native.dart](packages/storage/lib/src/codex_native.dart) and
[native_adapter.dart](packages/storage/lib/src/native_adapter.dart). It replaces the previous Happen event tables and UI projections.
The physical layout is one `history.sqlite` per session, with WAL, `synchronous=NORMAL`, foreign keys enabled and a 512 KiB cache.
Small CLI configuration, pending-input routing state and code-mode KV values share that database.

The SQLite translation adds happen_context and happen_seq columns beside each native rollout record. Transient routing state joins the next retained record transaction and does not create empty canonical commits. These reconstruction payloads are included in measured database sizes and reported separately.

22 tests pass in [packages/storage/test/architecture](packages/storage/test/architecture), including four
common CLI contracts. The native tests adapt `codex-rs/rollout/src/{recorder_tests.rs,policy_tests.rs}; codex-rs/thread-store/src/local/{thread_history_materialization_tests.rs,thread_history/read_tests.rs}`. They exercise real on-disk SQLite, independent readers,
transaction rollback, close/reopen, ordering and the backend's durability boundary.
This is a selected contract port, not a line-for-line translation of every upstream test.

The paginated recorder, exercised TurnItem variants and thread-history materializer are ported. Legacy-history mode, command execution payloads, extensions, attached threads, full fork/archive management and all upstream ThreadItem variants are outside this CLI port. Server websocket and desktop conversation integration are outside these experiments.

After the correctness gate, the existing CLI runs with `--telemetry --provider openai --model gpt-6.1-terra --reasoning max`.
Chrome runs headless in an isolated profile. A real captured request tape is then replayed using
[tool/storage_benchmark.dart](tool/storage_benchmark.dart) through the storage owner and packages/telemetry.
Each replay uses a fresh session database and checks exact model context after close/reopen.

Local artifacts and the shared comparison are under
`/Users/meoyawn/Developer/happen/.local/storage-architectures/`.
