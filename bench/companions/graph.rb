# frozen_string_literal: true

# Optional full-size graph baseline. Generates synthetic data in an empty
# dedicated local database and commits writes. Refuses to reuse tables.
require "pglpg"
require "pg"
require_relative "metrics"
require_relative "../support/plan"
require_relative "fixture"

$stdout.sync = true
database = ENV.fetch("K00_DATABASE")
abort "Expected a dedicated local K00 database" unless database.match?(/\Ak00_[a-z0-9_]+_test\z/)
ActiveRecord::Base.establish_connection(adapter: "postgresql", host: "/tmp", database: database)
db = ActiveRecord::Base.connection
raise "Wrong database" unless db.current_database == database && db.select_value("SELECT inet_server_addr()").nil?
abort "Use a fresh database" unless db.tables.empty?
out = ENV.fetch("K00_OUT")
trials = Integer(ENV.fetch("K00_TRIALS", "60"))
raise unless trials.between?(1, 1000)
graph = CompanionBench::Fixture.graph

metrics = CompanionBench::Metrics.new(out, {
  seed: 4, fixture: "graph-v1", host: "standalone", max_nodes: 50, max_edges: 100,
  access: "synthetic clearance and project predicates on each hop",
  counts: { nodes: 811_000, edges: 1_330_000, questions: 80_000 }
})
CompanionBench::Fixture.load!(graph, db)
metrics.storage([graph.storage.nodes_table, graph.storage.edges_table])
ctx = graph.for(viewer: BenchVisibility::Viewer.new(4, [1, 2]))
limited = graph.for(viewer: BenchVisibility::Viewer.new(3, [1]))
ref = ->(id) { graph.ref(:node, id) }
hot = lambda do |context|
  context.match.node(:c, ref: ref[161001]).in(:ASSERTS, :a, :Assertion)
         .in(:STATES, :r, :ReportRevision).return(:r)
end
matching = (1..50_000).select do |i|
  i <= 45_000 ? (i - 1) % 10_000 == 0 && i != 10_001 : i.odd?
end
raise "Wrong count" unless hot[ctx].count == matching.length
visible = matching.count { |i| i % 5 != 0 && i % 7 != 0 }
raise "Project or clearance leak" unless hot[limited].count == visible

random = Random.new(4)
ids = Array.new(trials + 4) { random.rand(2..10_000) }
settings = { count: trials, warmup: 4, prepare: ->(i) { ids.fetch(i) } }
direct = lambda do |i|
  ctx.match.node(:i, ref: ref[i]).out(:OCCURRED_AT, :l, :Location).return(:l).to_a.fetch(0)[:l].ref
end
via = lambda do |i|
  ctx.match.node(:d, ref: ref[651002 + 8 * (i - 1)]).out(:ACCEPTS, :c, :Claim)
     .out(:OBJECT, :l, :Location).return(:l).to_a.fetch(0)[:l].ref
end
ids.uniq.each do |i|
  raise "Incorrect location" unless direct[i] == ref[10001 + (i - 1) % 1000] && direct[i] == via[i]
end
metrics.measure("direct_location", **settings, &direct)
metrics.measure("location_known_resolution", **settings, &via)
metrics.measure("trace_document", **settings) do |i|
  result = ctx.match.node(:c, ref: ref[161001 + 9 * (i - 1)]).in(:SUPPORTS, :a, :Citation)
              .out(:CITES, :v, :MaterialVersion).out(:VERSION_OF, :d, :Document).return(:d).to_a
  raise "Wrong document" unless result.fetch(0)[:d].ref == ref[61000 + i]
end
metrics.measure("hot_reports", count: trials, warmup: 4) do
  raise unless hot[limited].limit(25).to_a.size == 25
end

# A single location connects ten incidents. A physical shortcut is one
# logical fact in this baseline. Do not infer projected traversal speed.
explore = lambda do |i|
  ctx.neighborhood(from: ref[i], via: [:OCCURRED_AT], direction: :both, max_depth: 2,
                   max_nodes: 50, max_edges: 100)
end
statement, = Plan.capture { explore[1] }
File.write(File.join(out, "two_hops.plan.json"), JSON.pretty_generate(Plan.explain(db, statement)))
metrics.measure("two_hops_direct", **settings, budget: 500) do |i|
  result = explore[i]
  raise "Unexpected neighborhood" unless result.nodes.size == 11 && result.edges.size == 10 &&
    !result.nodes_truncated? && !result.edges_truncated?
end
# One actual commit per revision. The assertion-node layout is the control
# for the future keyed-edge comparison.
writer = ctx.trusted_writer
metrics.measure("revision_eight_claims", count: trials, warmup: 4) do
  db.transaction do
    report = ctx.insert_node(:ReportRevision)
    8.times do |offset|
      assertion = ctx.insert_node(:Assertion)
      writer.upsert_edge(:STATES, from: report, to: assertion)
      writer.upsert_edge(:ASSERTS, from: assertion, to: ref[161010 + offset])
    end
  end
end
