Storage architecture experiment, November 3, 2026.

Codex had the lowest total append time on the identical captured workload: 132.19 ms, compared with 235.16 ms for OpenCode and 265.60 ms for Pi. These are medians of seven measured replays. All 79 adapted tests pass, with each backend gated before its accepted measurements; all three accepted CLI runs opened and closed ten websites successfully. The ports cover selected CLI storage contracts; complete upstream parity is not claimed.

Three isolated worktrees replace packages/storage for CLI execution and resume. Every variant keeps one session history.sqlite, WAL, synchronous=NORMAL, foreign keys enabled, busy_timeout=0 and a 512 KiB SQLite cache. Server websocket and desktop conversation code have no changes in the experiment commits.

| Architecture | Worktree / implementation commit | Reference commit | Adapted tests passed |
|---|---|---|---:|
| Pi Durable | [experiment/storage-pi](/Users/meoyawn/Developer/happen-storage-pi/STORAGE_EXPERIMENT.md) / `ae6dd58c39c62ea88e98ff36487faa31d4e2092e` | `35dfa757378bd7a8570670e99c2687bdd1039a06` | 37 |
| OpenCode | [experiment/storage-opencode](/Users/meoyawn/Developer/happen-storage-opencode/STORAGE_EXPERIMENT.md) / `f08a02e23614ce47296ddef3db07725457101d7c` | `3ba597f7769e19cc3b5f67e3d6667e7b6318f6a3` | 20 |
| Codex | [experiment/storage-codex](/Users/meoyawn/Developer/happen-storage-codex/STORAGE_EXPERIMENT.md) / `9a97d44719aac9c0d754d2db1438ec50adabdc0e` | `f05aa41da6d063cd820dbad207d1cfabae594ff2` | 22 |

All branches start at Happen `4c090a10766065c2991763f62f950fbdae2c6472`. No dirty files from the active main checkout were copied into them. Environment: Dart 3.13.7, macOS arm64, Apple M1 Pro, SQLite 3.54.1. Chrome DevTools MCP checkout: `8d009e854f8aa55b1ec31628e836d4d4731b8ec8`.

Each backend passed its adapted contract tests before its accepted measurements; the final total is 79 tests. The tests use on-disk SQLite, independent readers, SQL abort triggers, commit receipts, paging and close/reopen. Pi adapts the durable storage-conformance suite; OpenCode adapts bus, bus-unpersisted and session-projector contracts; Codex adapts recorder, persistence-policy, materialization and incremental-read contracts. Four shared CLI contracts check exact context/configuration/KV retention, invalid-batch atomicity, durable tool boundaries and compaction. Static analysis exited 0 in every worktree; informational lints remain. Isolated Dart VM hot reloads succeeded.

Source comparison and regression checks corrected missing Pi reasoning signatures/provider tool IDs, Codex canonical `AgentMessage.content[].type = Text`, Codex filtered events causing empty commits, MCP result truncation, and OpenCode failed-step projection. Regression assertions were observed failing before their fixes.

Each accepted live run used the existing CLI with `exec --provider openai --model gpt-6.1-terra --reasoning max --json --telemetry`. Chrome used a headless isolated profile. The identical prompt opened ten new background tabs sequentially with a 20-second timeout, listed them, closed only those tabs in reverse order, and verified the original tab remained. The URLs were example.com, example.org, wikipedia.org, mozilla.org, chromium.org, dart.dev, iana.org, sqlite.org, rfc-editor.org and w3.org.

| Accepted live run | Opens / closes | Navigation errors | CLI wall seconds | Storage append ms | Append p95 ms | Explicit COMMITs | Session KiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| [Pi Durable live-4](/Users/meoyawn/Developer/happen/.local/storage-architectures/pi/live-4/data/telemetry/01a1a1d9-ec39-74eb-8605-01df335f5598-f160c554cb9665031358487e0e4eaf01.json) | 10 / 10 | 0 | 342.52 | 332.14 | 5.17 | 182 | 420 |
| [OpenCode live-3](/Users/meoyawn/Developer/happen/.local/storage-architectures/opencode/live-3/data/telemetry/01a1a1d6-d61b-70d0-a190-bd9e452fe37c-f06fd6899ba34b822aded4def9ab41dd.json) | 10 / 10 | 0 | 172.17 | 343.14 | 7.29 | 243 | 436 |
| [Codex live-4](/Users/meoyawn/Developer/happen/.local/storage-architectures/codex/live-4/data/telemetry/01a1a1e5-f9e5-753d-9538-34777c3efdc7-d225b5d938846131ccce7e10499f13a9.json) | 10 / 10 | 0 | 231.54 | 136.36 | 2.26 | 160 | 408 |

Live wall time includes provider reasoning and web navigation, so it does not rank storage. Append processing took under 0.35 seconds in each accepted live run. The storage comparison below replays exactly the same real request stream captured from Pi live-4 through each storage isolate owner and packages/telemetry. Every run starts a fresh Dart VM and session database. One excluded process warmup per variant warms filesystem caches; it does not warm the next VM’s JIT. Seven measured runs per variant execute sequentially in rotated order. Native timestamps and envelope IDs are generated during replay. The stored model records, host calls and arguments come from the same captured inputs.

| Same captured workload; median of 7 | Append total ms (range) | Per-run append p95 ms | Context-read total ms | SQL API ms | Explicit COMMITs | Session KiB |
|---|---:|---:|---:|---:|---:|---:|
| Pi Durable | 265.60 (254.65–288.21) | 4.08 | 2.68 | 135.25 | 182 | 420 |
| OpenCode | 235.16 (228.66–242.15) | 3.85 | 3.53 | 122.30 | 241 | 436 |
| Codex | 132.19 (127.47–145.04) | 2.42 | 4.09 | 69.59 | 160 | 400 |

The tape contains 146 owner requests; method counts are `{"metadata":12,"append":103,"tool_runtime.start":1,"session.prepare":1,"context":1,"kv.get":1,"append_batch":27}`. Every measured replay restored 63 identical model items after close/reopen. Read totals include the captured context request and two additional context snapshots for close/reopen validation. All 21 measured traces have zero storage errors, zero rollbacks and zero unclosed storage spans.

Tape SHA-256: `74d85612ece8ab12ae23063211c78ad5741f9f1f1cd52fc9aa3319cb51f078f8`. Model-context SHA-256: `51302fa3762392622f7120be3f26d0acdde47cd73f5943ef319122a08ba1115f`.

“Append” is the inclusive `storage.commit` span, including JSON conversion, adapter state and nested native SQL/projection. Context latency is the storage owner’s `storage.context` handler. SQL API time sums history.sqlite spans, including row decoding; it overlaps the append/read numbers and must not be added to them. COMMITs are observed explicit SQL COMMIT statements, excluding implicit SQLite DDL/KV autocommits; SQL span counts are not statement counts because schema setup can execute multiple statements in one span. The p95 column is the median of seven per-run p95s. Final database sizes include indexes, freelist and adaptation payloads. Telemetry databases are separate diagnostics and excluded. No physical disk-write or fsync count is claimed. Live CLI export precedes server shutdown; deterministic replay export follows storage close and reopen validation.

| Native persisted shape on the common tape | Rows | Exact context reconstruction JSON bytes | Explicit COMMITs per append: number of appends |
|---|---|---:|---|
| Pi Durable | entries=54, tasks=48, documents=26, document_revisions=2 | 55614 | `{"1":83,"2":48}` |
| OpenCode | event=0, event_sequence=1, session_message=32, session_part=0 | 55614 | `{"1":79,"2":27,"6":2,"5":4,"4":19}` |
| Codex | rollout_lines=100, thread_turns=1, thread_items=34, thread_history_projection_state=1 | 55614 | `{"2":79,"0":50,"1":2}` |

Pi retains its pre-execution and post-execution boundaries: pending admission, separately committed execute checkpoint, then terminal result. Both enclosing exec tools and nested host calls are real Pi tool tasks. OpenCode uses the upstream default with payload retention off: durable sequence plus synchronous inline message projection, with notifications after COMMIT. Codex filters transient events, commits canonical rollout rows, then commits its rebuildable thread-history projection separately. A projection error never rolls canonical history back.

The provider-neutral reconstruction payloads are application adaptation overhead retained by every implementation: Pi EntryRecord.data.happenItems, OpenCode message metadata.happenSegments, and Codex rollout_lines.happen_context/happen_seq. They preserve the existing CLI’s exact model input without retaining the old Happen source-event log or conversation projection.

These are selected CLI storage contract ports, not complete source-equivalent implementations of all upstream storage features. Pi does not reproduce concurrent scheduler batching or the precise field-by-field live-document delta granularity. OpenCode media blobs, fork/revert flows and the complete projector are not ported. Codex supports the exercised paginated TurnItems, rather than every extension/command item or legacy-history mode. The native tests are adapted contract groups, not every upstream test case. The measurements rank these concrete ports with their adaptation overhead; they do not establish an intrinsic product-wide performance ranking.

Excluded artifacts remain available: early loose prototypes and pi/live-1; pi/live-2 with Flutter navigation timeout; pi/live-3 before the native Pi signature/ID correction; opencode/live-2 with the earlier Flutter workload; codex/live-3 with Dart navigation timeout and a failed close of the missing tab. The accepted comparison uses only the live runs and replay-v3-* directories above.

Evidence: [correctness gate](/Users/meoyawn/Developer/happen/.local/storage-architectures/correctness-v2.json), [replay manifest](/Users/meoyawn/Developer/happen/.local/storage-architectures/replays-v3.json), [measurements and per-query breakdowns](/Users/meoyawn/Developer/happen/.local/storage-architectures/results-v3.json), [identical request tape](/Users/meoyawn/Developer/happen/.local/storage-architectures/pi/live-4/capture/01a1a1d9-ec39-74eb-8605-01df335f5598.jsonl), [analysis script](/Users/meoyawn/Developer/happen/.local/storage-architectures/analysis.dart), [rotated replay runner](/Users/meoyawn/Developer/happen/.local/storage-architectures/replay_v3.dart), [CLI driver](/Users/meoyawn/Developer/happen/.local/storage-architectures/live.dart). Raw provider transcripts, capture tapes, databases and credentials remain local; credentials are not committed.

Every experiment branch also contains the measurement aggregates, replay manifest, correctness gate and reference pins under `storage-experiment/`, alongside this report. These committed aggregates contain no credentials or raw provider reasoning.

Reproduce the correctness gate in each worktree with `dart test packages/storage/test/architecture` and `dart analyze packages/storage packages/cli tool/storage_benchmark.dart tool/storage_correctness_replay.dart`. Replay in each worktree with `dart run tool/storage_benchmark.dart TAPE SESSION_ID FRESH_OUTPUT_DIRECTORY`. The local comparison runner is `dart run .local/storage-architectures/replay_v3.dart`; it refuses to reuse existing output directories or continue after a source hash changes.
