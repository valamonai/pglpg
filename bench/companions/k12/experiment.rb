# frozen_string_literal: true

require "pglpg"
require "pg"
require_relative "../metrics"
require_relative "../../support/plan"

module K12
  # The measurements use committed transactions and instrument only the
  # caller's thread. Collect process memory outside the timing interval.
  class Experiment
    attr_reader :db, :directory, :metrics, :samples

    def initialize(metadata)
      $stdout.sync = true
      database = ENV.fetch("K12_DATABASE")
      abort "Use a dedicated local test database" unless /\Ak12_[a-z0-9_]+_test\z/.match?(database)
      ActiveRecord::Base.establish_connection(adapter: "postgresql", host: "/tmp", database:, pool: 6)
      @db = ActiveRecord::Base.lease_connection
      abort "Wrong database" unless db.current_database == database && db.select_value("SELECT inet_server_addr()").nil?
      abort "Use a fresh database" unless db.tables.empty?
      @samples = Integer(ENV.fetch("K12_TRIALS", "20"))
      raise "Invalid sample count" unless samples.between?(1, 200)
      @directory = File.join("tmp/bench", database)
      abort "Choose a fresh output directory" if File.exist?(directory)
      @metrics = CompanionBench::Metrics.new(directory, metadata.merge(orm_cache: false))
      @memory = {}
    end

    def record(name, data)
      File.write(File.join(directory, "#{name}.json"), JSON.pretty_generate(data))
    end

    def rss
      Integer(Open3.capture2("ps", "-o", "rss=", "-p", Process.pid.to_s).first.strip)
    end

    def measure(name, **options, &block)
      before = rss
      objects = GC.stat(:total_allocated_objects)
      metrics.measure(name, count: samples, warmup: 2, **options, &block)
      allocated = GC.stat(:total_allocated_objects) - objects
      @memory[name] = { rss_before_kib: before, rss_after_kib: rss, allocated_objects_with_harness: allocated }
      record("memory", @memory)
    end

    # Capture actual binds. Explain write plans inside a rolled-back transaction
    # in execution order so dependent rows exist for foreign key checks.
    def plans(name, connection: db, unique: false, anchored: false)
      queries = []
      caller_thread = Thread.current
      observer = lambda do |*args|
        payload = args.last
        next unless Thread.current == caller_thread && !payload[:cached] && !%w[SCHEMA TRANSACTION].include?(payload[:name])
        next unless payload[:sql].match?(/\A\s*(SELECT|WITH|INSERT|UPDATE)\b/i)
        next if payload[:sql].include?("statement_timeout")

        queries << Plan::Statement.new(payload[:sql], payload[:binds])
      end
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { yield }
      raise "No plans for #{name}" if queries.empty?
      queries.uniq!(&:sql) if unique
      connection.transaction(requires_new: true) do
        connection.execute("SET LOCAL join_collapse_limit=1") if anchored
        result = queries.map { |statement| Plan.explain(connection, statement) }
        record("#{name}.plan", result)
        raise ActiveRecord::Rollback
      end
    end
  end
end
