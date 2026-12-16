# frozen_string_literal: true

require "digest"
require "etc"
require "fileutils"
require "json"
require "open3"
require "time"

# Both the host and the standalone graph driver use the same measurement boundaries.
module CompanionBench
  class Metrics
    def initialize(directory, metadata)
      @root = File.expand_path(directory)
      FileUtils.mkdir_p(@root)
      @samples = {}
      @mutex = Mutex.new
      @metadata = metadata.merge(environment)
      save
    end

    def environment
      db = ActiveRecord::Base.connection
      settings = db.select_rows(<<~SQL).to_h
        SELECT name, setting FROM pg_settings WHERE name IN
          ('server_version','work_mem','shared_buffers','jit','fsync','synchronous_commit',
           'max_parallel_workers_per_gather','random_page_cost','effective_cache_size')
      SQL
      raise "Durability disabled" unless settings.values_at("fsync", "synchronous_commit") == %w[on on]
      hw = if RUBY_PLATFORM.include?("darwin")
             Open3.capture2("sysctl", "-n", "machdep.cpu.brand_string", "hw.ncpu", "hw.memsize").first.lines.map(&:strip)
           else
             [RUBY_PLATFORM, Etc.nprocessors]
           end
      { ruby: RUBY_DESCRIPTION, hardware: hw, postgres: settings,
        revision: Open3.capture2("git", "rev-parse", "HEAD").first.strip,
        dependencies: Gem.loaded_specs.transform_values { |g| g.version.to_s }.sort.to_h,
        lock_sha256: Digest::SHA256.file("Gemfile.lock").hexdigest,
        cache: "Warm process and shared buffers, no forced cache eviction", started: Time.now.utc.iso8601 }
    end

    def storage(tables)
      db = ActiveRecord::Base.connection
      @metadata[:storage] = tables.to_h do |table|
        name = db.quote(table)
        [table, db.select_one("SELECT pg_total_relation_size(#{name}) AS total_bytes, pg_indexes_size(#{name}) AS index_bytes")]
      end
      save
    end

    def plan(name, relation)
      db = ActiveRecord::Base.connection
      sql = relation.to_sql
      plan = db.select_value("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) #{sql}")
      File.write(File.join(@root, "#{name}.plan.json"), plan)
    end

    def measure(name, count:, warmup: 1, budget: nil, prepare: nil, verify: nil)
      raise ArgumentError, "Invalid trial count" unless count.positive? && warmup >= 0

      warmup.times do |i|
        args = prepare&.call(i)
        value = yield(args)
        verify&.call(value)
      end
      samples = []
      count.times do |i|
        args = prepare&.call(warmup + i)
        queries = commits = 0
        current = Thread.current
        listener = lambda do |*event|
          next unless Thread.current == current
          payload = event.last
          next if payload[:cached] || payload[:name] == "SCHEMA"
          if payload[:name] == "TRANSACTION"
            commits += 1 if payload[:sql].match?(/\ACOMMIT/i)
          else
            queries += 1
          end
        end
        result = nil
        elapsed = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result = yield(args)
          (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
        end
        verify&.call(result)
        samples << { ms: elapsed.round(3), sql: queries, commits: commits }
      end
      times = samples.map { |s| s[:ms] }.sort
      p95 = times[(0.95 * count).ceil - 1]
      median = (times[(count - 1) / 2] + times[count / 2]) / 2.0
      summary = { n: count, warmup: warmup, median_ms: median.round(3), p95_ms: p95,
                  sql_range: samples.map { |s| s[:sql] }.minmax, commits: samples.sum { |s| s[:commits] },
                  ops_per_second: times.sum.positive? ? (1000.0 * count / times.sum).round(2) : nil,
                  budget_ms: budget, met: budget && p95 < budget }
      @mutex.synchronize do
        puts "#{name} #{summary.to_json}"
        @samples[name] = summary.merge(samples: samples)
        save
      end
    rescue StandardError => error
      @mutex.synchronize do
        @samples[name] = { failure: error.class.name }
        save
      end
      raise
    end

    def save
      File.write(File.join(@root, "results.json"), JSON.pretty_generate(metadata: @metadata, results: @samples))
    end
  end
end
