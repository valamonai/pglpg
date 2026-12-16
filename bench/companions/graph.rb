# frozen_string_literal: true

# Optional full-size graph baseline. Generates synthetic data in an empty
# dedicated local database and commits writes. Refuses to reuse tables.
require "pglpg"
require "pg"
require_relative "metrics"
require_relative "../support/plan"

module BenchVisibility
  Viewer = Data.define(:clearance, :projects)
  def self.node(table, viewer)
    table[:clearance].lteq(viewer.clearance).and(table[:project].in(viewer.projects))
  end

  def self.edge(table, viewer) = node(table, viewer)
  def self.authorize?(request) = request.viewer.clearance == 4 && request.viewer.projects == [1, 2]
end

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
graph = Pglpg::Graph.define("k00", visibility: BenchVisibility, write_policy: BenchVisibility,
                            trusted_writer_allowed: ->(ctx) { ctx.viewer.clearance == 4 && ctx.viewer.projects == [1, 2] }) do
  column :clearance, :integer, null: false, default: 1
  column :project, :integer, null: false, default: 1
  node :Incident
  node :Location do
    property :name, :string, required: true
  end
  node :Claim do
    # Map from an existing unique claims row, never from free-form wording.
    property :claim_id, :integer, required: true
    key :claim_id
    property :predicate, :string, required: true
    property :count_value, :integer
  end
  node :ReportRevision
  node :Assertion
  node :Document
  node :MaterialVersion
  node :Citation do
    # Synthetic locator to make the output legible. Keep protected text
    # in the authorized citation record in a real deployment.
    property :locator, :string
  end
  node :Resolution

  edge :OCCURRED_AT, from: :Incident, to: :Location, unique: :pair
  edge :HAS_CLAIM, from: :Incident, to: :Claim, unique: :pair
  edge :OBJECT, from: :Claim, to: :Location, unique: :pair
  edge :STATES, from: :ReportRevision, to: :Assertion, unique: :pair
  edge :ASSERTS, from: :Assertion, to: :Claim, unique: :pair
  edge :PROVIDES, from: :ReportRevision, to: :MaterialVersion, unique: :pair
  edge :VERSION_OF, from: :MaterialVersion, to: :Document, unique: :pair
  edge :CITES, from: :Citation, to: :MaterialVersion, unique: :pair
  edge :SUPPORTS, from: :Citation, to: :Claim, unique: :pair
  edge :CONTRADICTS, from: :Citation, to: :Claim, unique: :pair
  edge :USES, from: :Resolution, to: :Citation, unique: :pair
  edge :ACCEPTS, from: :Resolution, to: :Claim, unique: :pair
end

metrics = CompanionBench::Metrics.new(out, {
  seed: 4, fixture: "graph-v1", host: "standalone", max_nodes: 50, max_edges: 100,
  access: "synthetic clearance and project predicates on each hop",
  counts: { nodes: 811_000, edges: 1_330_000, questions: 80_000 }
})
n = graph.storage.nodes_table
e = graph.storage.edges_table
db.transaction do
  graph.storage.create!
  nodes = lambda do |kind, base, total, props = "'{}'::jsonb"|
    db.execute("INSERT INTO #{n} (id,key_label,labels,properties,clearance,project) OVERRIDING SYSTEM VALUE
      SELECT #{base}+i,'#{kind}', ARRAY['#{kind}'], #{props},
        CASE WHEN '#{kind}'='ReportRevision' AND i%5=0 THEN 4 ELSE 1 END,
        CASE WHEN '#{kind}'='ReportRevision' AND i%7=0 THEN 2 ELSE 1 END FROM generate_series(1,#{total}) i")
  end
  nodes.call("Incident", 0, 10000)
  nodes.call("Location", 10000, 1000, "jsonb_build_object('name','Place '||i)")
  nodes.call("ReportRevision", 11000, 50000)
  nodes.call("Document", 61000, 50000)
  nodes.call("MaterialVersion", 111000, 50000)
  # Nine candidates per incident for eight questions, including 5 vs 3 injured.
  nodes.call("Claim", 161000, 90000, <<~SQL)
    jsonb_build_object('claim_id', i,'predicate', CASE (i-1)%9
      WHEN 0 THEN 'INJURED_COUNT' WHEN 8 THEN 'INJURED_COUNT'
      WHEN 1 THEN 'OCCURRED_AT' ELSE 'COUNT_'||((i-1)%9) END)
      || CASE WHEN (i-1)%9 = 1 THEN '{}'::jsonb ELSE
        jsonb_build_object('count_value', CASE WHEN (i-1)%9=8 THEN 3 ELSE 5 END) END
  SQL
  nodes.call("Assertion", 251000, 400000)
  nodes.call("Resolution", 651000, 80000)
  nodes.call("Citation", 731000, 80000, "jsonb_build_object('locator','page '||((i-1)%8+1))")
  db.execute("ALTER TABLE #{n} ALTER COLUMN id RESTART WITH 811001")
  puts "Loaded nodes"
  edges = lambda do |name, total, a, b|
    db.execute("INSERT INTO #{e} (type,source_id,target_id,clearance,project)
      SELECT '#{name}',#{a},#{b},CASE WHEN '#{name}'='STATES' AND ((i-1)/8+1)%5=0 THEN 4 ELSE 1 END,
      CASE WHEN '#{name}'='STATES' AND ((i-1)/8+1)%7=0 THEN 2 ELSE 1 END FROM generate_series(1,#{total}) i")
  end
  edges.call("HAS_CLAIM", 90000, "1+(i-1)/9", "161000+i")
  edges.call("OBJECT", 10000, "161002+(i-1)*9", "10001+(i-1)%1000")
  edges.call("OCCURRED_AT", 10000, "i", "10001+(i-1)%1000")
  edges.call("PROVIDES", 50000, "11000+i", "111000+i")
  edges.call("VERSION_OF", 50000, "111000+i", "61000+i")
  edges.call("STATES", 400000, "11001+(i-1)/8", "251000+i")
  puts "Loaded report links"
  # Reports 45,001–50,000 all describe incident 1. The other incidents
  # have four or five reports. All values except injury count agree.
  edges.call("ASSERTS", 400000, "251000+i", <<~SQL)
    161001 + CASE WHEN i>360000 THEN 0 ELSE (((i-1)/8)%10000)*9 END +
    CASE WHEN (i-1)%8=0 AND (i BETWEEN 80001 AND 160000 OR (i>360000 AND (i-1)/8%2=1))
      THEN 8 ELSE (i-1)%8 END
  SQL
  choice = "161001+((i-1)/8)*9+(i-1)%8"
  edges.call("ACCEPTS", 80000, "651000+i",choice)
  edges.call("USES", 80000, "651000+i", "731000+i")
  edges.call("SUPPORTS", 80000, "731000+i",choice)
  edges.call("CITES", 80000, "731000+i", "111001+(i-1)/8")
  [n, e].each do |table|
    db.execute("ANALYZE #{table}")
    puts "#{db.select_value("SELECT count(*) FROM #{table}")} rows, #{db.select_value("SELECT pg_size_pretty(pg_total_relation_size('#{table}'))")} incl. indexes"
  end
  raise "Fixture mismatch" unless [n, e].map { |t| db.select_value("SELECT count(*) FROM #{t}") } == [811_000, 1_330_000]
end
metrics.storage([n, e])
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
