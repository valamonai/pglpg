# frozen_string_literal: true

require_relative "experiment"
require_relative "../fixture"
require_relative "paths"

module K12
  class Reads
    LIMITS = { direction: :both, max_depth: 2, max_nodes: 50, max_edges: 100 }.freeze

    def initialize(graph, clearance, projects)
      @context = graph.for(viewer: BenchVisibility::Viewer.new(clearance, projects))
      @paths = Paths.new(@context)
      @clearance = clearance
      @projects = projects
    end

    def ref(seed) = @context.graph.ref(:node, seed)

    def direct_location(seed)
      @context.match.node(:origin, ref: ref(seed)).out(:OCCURRED_AT, :venue, :Location)
              .return(:venue).to_a.map { _1[:venue].id }
    end

    def direct(seed, **options)
      value = @context.neighborhood(from: ref(seed), via: [:OCCURRED_AT], **options)
      [value.nodes.map { |n, depth| [n.id, depth] }, value.edges.map { |e| [e.source.id, e.target.id] },
       value.nodes_truncated?, value.edges_truncated?]
    end

    # An independent small oracle for this star fixture. It computes the
    # complete authorized component before considering either result cap.
    def oracle(seed, direction:, max_depth:, max_nodes:, max_edges:)
      hidden = @clearance < 4
      return [[], [], false, false] unless @projects.include?(1) && seed.between?(1, 11_000)
      return [[], [], false, false] if hidden && [9, 10_011].include?(seed)

      site = if seed > 10_000
               seed
             elsif seed.between?(7001, 7256)
               11_000
             else
               10_001 + (seed - 1) % 1000
             end
      members = (0...10).map { site - 10_000 + _1 * 1000 }.reject { _1.between?(7001, 7256) }
      members.concat((7001..7256).to_a) if site == 11_000
      members.reject! do |i|
        i == 13 || (!@projects.include?(2) && (i % 7).zero?) ||
          (hidden && (site == 10_011 || (i % 5).zero? || [2, 3, 4, 6, 9].include?(i)))
      end
      nodes = [[seed, 0]]
      if seed == site
        nodes.concat(members.sort.map { [_1, 1] }) unless direction == :out
      elsif direction != :in && members.include?(seed)
        nodes << [site, 1]
        nodes.concat((members - [seed]).sort.map { [_1, 2] }) if direction == :both && max_depth >= 2
      end
      chosen = nodes.take(max_nodes)
      present = chosen.map(&:first)
      edges = present.include?(site) ? (members & present).sort.map { [_1, site] } : []
      [chosen, edges.take(max_edges), nodes.size > max_nodes, edges.size > max_edges]
    end

    def validate
      count = 0
      check = lambda do |id, **overrides|
        options = LIMITS.merge(overrides)
        expected = oracle(id, **options)
        control = direct(id, **options)
        derived = @paths.explore(id, **options)
        unless expected == control && control == derived
          raise "Parity failed #{[id, options, @clearance, @projects, expected, control, derived].inspect}"
        end
        count += 1
      end
      [1, 2, 3, 4, 5, 6, 7, 9, 11, 13, 7010, 10_011, 999_999_999].each do |id|
        check.call(id)
        raise "Location mismatch" unless direct_location(id) == @paths.location(id)
      end
      [321, 10_321, 7001, 11_000].product(%i[in out both], [1, 2, 3]).each do |id, direction, depth|
        check.call(id, direction:, max_depth: depth)
      end
      # The unrestricted 321 component has exactly 11 nodes and 10 edges.
      [[1, 0], [2, 0], [10, 9], [10, 8], [11, 9], [11, 10], [12, 11]].each do |nodes, edges|
        check.call(321, max_nodes: nodes, max_edges: edges)
      end
      count
    end

    def measure(run, name)
      random = Random.new(4)
      ids = Array.new(run.samples + 2) { random.rand(300..6999) }
      options = { prepare: ->(i) { ids.fetch(i) } }
      ids.uniq.each do |id|
        full = oracle(id, **LIMITS)
        raise unless direct(id, **LIMITS) == full && @paths.explore(id, **LIMITS) == full
        raise unless direct_location(id) == @paths.location(id)
      end
      run.measure("#{name}_direct_lookup", **options) { direct_location(_1) }
      run.measure("#{name}_derived_lookup", **options) { @paths.location(_1) }
      run.measure("#{name}_direct_two", budget: 500, **options) { direct(_1, **LIMITS) }
      run.measure("#{name}_derived_two", budget: 500, **options) { @paths.explore(_1, **LIMITS) }
      run.measure("#{name}_direct_hub", budget: 500) { direct(7001, **LIMITS) }
      run.measure("#{name}_derived_hub", budget: 500) { @paths.explore(7001, **LIMITS) }
      if name == "full"
        run.plans("direct_two") { direct(321, **LIMITS) }
        run.plans("derived_two", anchored: true) { @paths.explore(321, **LIMITS) }
        run.plans("derived_hub", anchored: true) { @paths.explore(7001, **LIMITS) }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  run = K12::Experiment.new(fixture: "graph-v1 plus effective pointers and a hub", seed: 4, limits: K12::Reads::LIMITS)
  graph = CompanionBench::Fixture.graph
  CompanionBench::Fixture.load!(graph, run.db)
  K12.prepare(run.db)
  run.metrics.storage(run.db.tables)
  ActiveRecord::Base.uncached do
    matrix = { "full" => [4, [1, 2]], "limited" => [3, [1]], "clearance" => [3, [1, 2]],
               "project" => [4, [1]], "denied" => [4, []] }
    readers = matrix.transform_values { |args| K12::Reads.new(graph, *args) }
    results = readers.transform_values(&:validate)
    run.record("parity", { grants: matrix, cases: results })
    puts "Parity #{results.inspect}"
    %w[full limited].each { |name| readers.fetch(name).measure(run, name) }
  end
end
