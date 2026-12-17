# Companion graph baseline

Use this optional workload to compare ways of representing statements and their provenance. It keeps assertions as nodes. One statement may appear in many source revisions. A resolution selects a claim, while a citation links a claim to a specific version of a source. The fixture includes both a direct location edge and the path through the selected claim.

This experiment runs independently of the library's CI benchmark. It uses only synthetic data and the public graph API for timed operations. It adds no runtime dependency or new library API.

See the [accepted-fact and transactional import comparison](k12/README.md) for complete resolution discovery, bounded two-hop checks and measurements with the public Knowledge API.

## Run

Use PostgreSQL 18 or later, Ruby 4 and a local PostgreSQL socket in `/tmp`. The database must have no tables. The driver checks its name, connection, durability settings and emptiness. Each run commits fixture data and new revisions. Choose a fresh name for each run.

```sh
bundle install
export K00_DATABASE="k00_graph_$(date +%s)_test"
export K00_OUT="tmp/bench/$K00_DATABASE"
createdb -h /tmp "$K00_DATABASE" &&
  bundle exec ruby bench/companions/graph.rb
```

The driver leaves the database available for inspection. It never drops a database. Allow room for indexes, WAL and temporary query files. Record the PostgreSQL host, storage configuration and any competing workloads when comparing environments.

## Fixture and checks

| Data | Count |
| --- | ---: |
| Incidents | 10,000 |
| Locations | 1,000 |
| Report revisions | 50,000 |
| Claims across 80,000 subject and property pairs | 90,000 |
| Assertions | 400,000 |
| Documents and versions | 50,000 each |
| Resolutions and citations | 80,000 each |
| Total nodes | 811,000 |
| Total edges | 1,330,000 |

Setup uses set-based inserts and analyzes both tables. The driver checks cardinality before recording samples. Every fifth report requires clearance 4. Every seventh belongs to project 2. Those restrictions also apply on the corresponding source edges. The high-fan-out claim has 2,504 matching reports for an unrestricted viewer. A second count derives the expected subset for the project 1 viewer at clearance 3. These synthetic predicates exercise filtering without modeling a production authorization policy.

Random incident selection uses seed 4. The two location reads share identical IDs and validate the expected location. The indirect lookup starts with the effective resolution ID already supplied. Any end-to-end comparison must separately measure decision discovery and viewer authorization. The two-hop control follows stored location relationships in both directions with a cap of 50 nodes and 100 edges. Each answer must include eleven nodes and ten edges without truncation.

## Measurements

`K00_TRIALS` defaults to 60 samples per operation after four warm-ups. Each sample uses a monotonic clock and thread-local SQL accounting. The graph driver checks returned values and exercises committed writes of one revision, eight assertions and sixteen links to existing claims. Setup, plan capture and file output are outside the sample interval. Shared buffers stay warm. The driver makes no cold-cache or production latency claim.

- `results.json` contains revision, lockfile checksum, gem versions, host details, PostgreSQL settings, relation and index sizes before timed writes, raw samples, median, nearest-rank P95 and throughput. Total relation sizes already include indexes.
- `two_hops.plan.json` captures the actual bounded query with its binds using the existing plan helper.
- SQL counts exclude cached, schema and transaction notifications. Commit counts include read-only transactions. Throughput is the reciprocal of mean measured service time for the worker. Exclude preparation intervals when interpreting this statistic.
- A failed result check raises and stops the process. A missed provisional budget remains visible in the output. The 500 ms two-hop target is a starting point for future comparisons.

Use the same counts, viewer policies, projection semantics, warm-up and sample sizes when testing another representation. Include the size and update cost of any new supporting tables. Keep application request timings and graph microbenchmarks separate.
