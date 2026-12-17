# Accepted facts and transactional imports

**Keep the direct edge index for bounded exploration.** Use the accepted view when a caller needs the decision, typed value, qualifiers and selected evidence. A single authorized location lookup is inexpensive here. Calling it once for each peer becomes expensive. The set-based experiment justifies investigating batched reads in the companion.

The [K12 assessment](https://neomule.com/nodes/59066) changes only optional benchmark code. It adds no gem dependencies, public methods or production migration.

## Reproduce

Run from the pglpg root with Ruby 4, the development bundle and a local, durable PostgreSQL 18 server on the `/tmp` socket. Three empty databases are required. Use fresh names for every run. Each script refuses existing tables or an existing output directory and leaves its database available for inspection. The full data set needs space for indexes, WAL and query plans.

Only `views.rb` requires the public [Statements](https://github.com/valamonai/pglpg-statements) and [Knowledge](https://github.com/valamonai/pglpg-knowledge) source snapshots. Set `STATEMENTS` and `KNOWLEDGE` to local checkout paths. Start with empty pin directories.

```bash
set -eu
set -o pipefail
bundle install
mkdir -p tmp/pins/{statements,knowledge}
git -C "$STATEMENTS" archive aba3250db98e584cc04b8e056ff12e3061324778 | tar -xf - -C tmp/pins/statements
git -C "$KNOWLEDGE" archive 62967df0ea1f8590a6c38366335fbeea6ae2af81 | tar -xf - -C tmp/pins/knowledge
suffix="$(date +%s)"
for driver in writes views reads
do
  export K12_DATABASE="k12_${driver}_${suffix}_test"
  export K12_TRIALS=20
  if [ "$driver" = reads ]; then export K12_TRIALS=60; fi
  createdb -h /tmp "$K12_DATABASE"
  bundle exec ruby "bench/companions/k12/$driver.rb"
done
```

Each `tmp/bench/<database>/` directory contains timings, SQL counts, commits, throughputs, PostgreSQL settings, Ruby dependencies, table sizes, memory samples and plans. Each operation gets two warmups. P95 uses nearest rank. Timed operations exclude input preparation, verification, plan capture and writing files. Throughput is the reciprocal of the mean time in the measured calls. Rails query caching is off, buffers are warm and there is no forced cache eviction. RSS snapshots cover the entire Ruby process before and after a group. These are observations rather than peak or per-call memory costs. Allocations include the harness and warmups.

`EXPLAIN (ANALYZE, BUFFERS)` replays captured statements with their binds. The view driver deduplicates SQL shapes for one complete lookup. The read driver records the physical neighborhood and each statement of the derived two-hop and hub expansions. Write plans replay the node and edge operations separately inside rolled-back transactions with valid endpoints. Measured imports commit. Counts exclude cached, schema and transaction-control events and include explicit timeout and planning settings.

## Three different read workloads

**Direct and derived paths.** The [graph-v1 fixture](../README.md) starts with 811,000 nodes and 1,330,000 edges. The driver adds 80,000 question pointers, a restricted replacement, a pending location, hidden intermediates and a 266-member hub. Each accepted location has one decisive assertion, one supplying revision and one pinned citation. Each direct edge reflects the corresponding visibility predicates. A subject has at most one location here, so source ID gives the same order as stored edge ID. Verify that assumption before interpreting the results for a different graph.

The direct control uses `match` and `neighborhood`. The derived path joins the effective decision to its subject, claim, object, supporting citation, version, document, assertion and revision. It checks both clearance and project on every participating graph element. The reverse query starts at the object. A repeatable-read transaction covers all levels and the induced edge query. Joins use a fixed order for this fixture. These SQL probes return IDs and depths. The physical control also builds typed graph elements. The probes do not reconstruct full Knowledge objects or implement arbitrary host policies.

The oracle enumerates each complete authorized star independently. Five grant combinations cover both projects, project-only and clearance-only restrictions, both restrictions and no grant. Tests check minimum depths, duplicate visits, all three directions, depths 1–3, hidden or absent seeds, hidden claims, decisions, edges and documents, superseded decisions, pending candidates and independent exact overflow flags. Full caps and zero edge budgets are included. Node selection uses depth then ID. Only edges between selected nodes affect edge overflow. This fixture cannot establish parity for multigraphs, arbitrary mixed predicates, temporal qualifiers or unrelated policies.

**Public Knowledge API.** A separate tournament example starts with a match and a property. It calls `views(...).accepted`, finds candidate matches sharing a venue by graph pattern and verifies each peer in the same snapshot. There is one pending and one superseded candidate per group in addition to the stated size. The host uses the public example's project and clearance rules. Every accepted result must retain its evidence. The reverse scan has a checked upper bound of 102 candidates. The bounded variant selects 49 matches including the seed plus the venue, with one extra authorized match to probe overflow. This star has at most 49 induced edges in the bounded result. The full scan measures all peers separately. Neither measurement includes HTTP or rendering.

## Import experiment

The single-write control calls the public trusted writer once per node and once per edge. The prototype sends two parameterized inserts for the same group, one for revisions and one for their eight links to existing targets. Both use one transaction per group. The prototype is specific to a closed schema with integer keys, a single directed type and one simple policy. It checks grants per row, locks visible endpoints, checks labels and persisted counts, relies on database uniqueness and reconciles every edge sequence against its actual endpoints.

The drivers reject unauthorized writers, duplicate keys, wrong endpoint types, hidden or missing targets and exercise rollback inside an enclosing transaction. Two concurrent writers use shared targets while a reader loads 25 rows. A second test races identical keys. Exactly one writer must commit. Lock polls sample the three backends at roughly 2 ms intervals, so a short wait can escape observation. Very short collision runs are correctness probes.

## Local observations

Measured at `7aa9056f4058f42a3a1fe4642d944366cd076f64` on Apple M5 Pro with 24 GiB RAM, Ruby 4.0.6, Active Record 8.1.4.1 and PostgreSQL 18.6. All times below are milliseconds. See the K12 task attachment for raw samples, plans and memory data. These measurements are specific to the fixtures and a local socket.

| Graph fixture, 60 samples | Direct P95 | Derived P95 | Direct / derived calls per second |
| --- | ---: | ---: | ---: |
| Full access, one location | 0.35 | 1.51 | 3322 / 705 |
| Full access, two hops | 1.15 | 8.73 | 1062 / 117 |
| Full access, two hops through the hub | 3.12 | 13.03 | 402 / 81 |
| Limited access, one location | 0.37 | 1.50 | 3218 / 701 |
| Limited access, two hops | 1.09 | 8.63 | 1175 / 133 |
| Limited access, two hops through the hub | 2.94 | 12.93 | 405 / 82 |

All 280 neighborhood cases matched the oracle. With a 50-node and 100-edge cap, the two-hop operations met the 500 ms P95 target. The full-access SQL prototype issued six statements for two hops, including transaction settings. In the 60-sample two-hop groups the process RSS went from 66.9 to 67.1 MiB for the direct calls and from 67.1 to 68.7 MiB for the derived calls.

| Public Knowledge calls, 20 samples | Median | P95 | SQL calls |
| --- | ---: | ---: | ---: |
| One accepted fact | 5.34 | 5.58 | 72 |
| Two hops, 10 matches | 61.19 | 62.02 | 837 |
| Two hops, 25 matches | 139.38 | 141.67 | 1917 |
| Two hops, 50 matches | 272.71 | 280.79 | 3717 |
| Two hops, 100 matches | 534.42 | **543.92** | 7317 |
| 50-node cap, 50 matches | 272.71 | 280.47 | 3717 |
| 50-node cap, 100 matches | 277.17 | 290.98 | 3717 |

The capped runs met the target. The uncapped 100-match scan missed it. Repeated verification of each subject adds 72 SQL calls per match here. Reducing round trips deserves investigation before any change to graph semantics.

| Revisions per commit, 20 samples | Single P95 | Batch P95 | SQL per commit | Revisions/s, single / batch |
| --- | ---: | ---: | ---: | ---: |
| 1 | 2.02 | 0.56 | 9 / 2 | 576 / 2275 |
| 10 | 16.48 | 1.44 | 90 / 2 | 671 / 8740 |
| 100 | 148.40 | 7.99 | 900 / 2 | 697 / 13550 |

The 100-revision groups allocated 3.02 million versus 0.20 million Ruby objects across the respective measurement windows. Process RSS ended at 65.8 and 66.4 MiB. All 45,648 committed links reconciled. With a concurrent reader, two writers each committed 20 distinct groups of ten at a combined 1,162 versus 9,799 revisions/s. No waits appeared in 126 and 15 polls respectively. Identical-key races produced one winner and one rejection per mode. The single-write race had waits in five of six polls. The batch race ended after one poll, too soon to infer an absence of contention.

## Decision

Keep the synchronous direct projection for exploration, with separate ownership for independently curated edges. Retain the effective decision as the authority. Rebuild and compare the projection after authorization or evidence changes. Require full visibility, ordering and overflow parity on representative data before considering removal.

Test a multi-subject accepted-fact reader in Knowledge first. It must resolve the globally effective decision before viewer filtering, preserve qualifiers and source checks, and never serve an older answer in place of a hidden replacement. An investigation of generic transactional batches in core is justified by the import results. The prototype does not cover general codecs, generated keys, arbitrary host hooks, temporal types, symmetric edges or stable retry results. A public contract requires its own review. Keep companion concepts outside the core library.
