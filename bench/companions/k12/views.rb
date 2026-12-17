# frozen_string_literal: true

# Run separately with the two pinned public companion sources on disk.
require_relative "experiment"
%w[statements knowledge].each do |gem|
  $LOAD_PATH.unshift(File.expand_path("tmp/pins/#{gem}/lib"))
end
require_relative "../../../tmp/pins/knowledge/examples/views"

module K12
  class Tournament < ViewExample::Fixture
    # Many matches share one host, graph and reader. The examples normally
    # construct a new host for every match.
    attr_writer :match

    def seed(size)
      @venue = venue("Hall #{size}")
      @expected = []
      (size + 2).times do |i|
        self.match = context.insert_node(:Match)
        key = "match-#{size}-#{i}"
        item = report(key, property: :played_at, value: @venue, level: i % 5 == 4 ? 3 : 1)
        next if i == 1 # candidate awaiting a decision

        accept(support(item, "register-#{key}"))
        if i == 2
          correction = report("fixed-#{key}", property: :played_at, value: venue("Other #{size}"))
          accept(support(correction, "notice-#{key}"), action: :replace, reason: "Corrected venue")
        else
          @expected << match
        end
      end
      self.match = @expected.first
    end

    def venue_for(subject)
      accepted = session.views(subject:, property: :played_at).accepted
      return if accepted.empty?

      fact = accepted.sole
      raise "Incomplete evidence" unless fact.citations.one? && fact.assertions.one? && fact.resolution
      fact.value
    end

    def two_hops(cap: nil)
      ViewExample::Database.transaction(isolation: :repeatable_read) do
        site = venue_for(match)
        # The fixture has at most 102 reverse candidates. Fail on a possible
        # cap rather than treating a partial reverse scan as complete.
        rows = context.match.node(:venue, ref: site).in(:OBJECT_Venue, :c)
                      .out(:SUBJECT_Match, :m).return(:m).limit(103).to_a
        raise "Unbounded reverse fan-out" unless rows.size == @expected.size + 2 && rows.size < 103

        neighbors = []
        rows.map { |row| row.fetch(:m).ref }.uniq.sort_by(&:id).each do |ref|
          neighbors << ref if ref == match || venue_for(ref) == site
          break if cap && neighbors.size >= cap # include venue in the budget, one extra match probes overflow
        end
        cap ? [site, neighbors.take(cap - 1), neighbors.size >= cap] : [site, neighbors]
      end
    end

    def measure(run, size)
      seed(size)
      if size == 10
        run.plans("accepted", connection: ViewExample::Database.lease_connection, unique: true) { venue_for(match) }
        run.measure("accepted", verify: ->(x) { raise unless x == @venue }) { venue_for(match) }
      end
      if size >= 50
        bounded = [@venue, @expected.take(49), true]
        run.measure("views_bounded_#{size}", budget: 500, verify: ->(x) { raise unless x == bounded }) { two_hops(cap: 50) }
      end
      expected = [@venue, @expected]
      run.measure("views_two_hops_#{size}", budget: 500, verify: ->(x) { raise unless x == expected }) { two_hops }
    end
  end
end

run = K12::Experiment.new(fixture: "shared venue, 2 additional candidates per group",
                          statements: "aba3250db98e584cc04b8e056ff12e3061324778",
                          knowledge: "62967df0ea1f8590a6c38366335fbeea6ae2af81")
database = ViewExample::Database
database.establish_connection(adapter: "postgresql", host: "/tmp", database: run.db.current_database)
DecisionExample.create!(graph: ViewExample::Graph)
database.uncached do
  [10, 25, 50, 100].each { |size| K12::Tournament.new.measure(run, size) }
end
run.metrics.storage(run.db.tables)
