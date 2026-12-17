# frozen_string_literal: true

require_relative "import"

module K12
  class Writes
    include Import

    def initialize(run)
      @run = run
      @db = run.db
      Graph.storage.create!
      admin = Graph.for(viewer: Viewer.new(4, true))
      @targets = Array.new(8) { admin.insert_node(:Target) }
      @hidden = admin.insert_node(:Target, attrs: { level: 4 })
      @viewer = Viewer.new(2, true)
      @writer = Writer.new(@viewer, @targets)
      @next_key = 1000
    end

    def counts
      @db.select_rows("SELECT (SELECT count(*) FROM imports_nodes), (SELECT count(*) FROM imports_edges)").first
    end

    def reject(*errors)
      before = counts
      begin
        yield
        raise "Invalid import succeeded"
      rescue *errors
        raise "Partial import" unless before == counts
      end
    end

    def contracts
      wrong = Graph.for(viewer: @viewer).trusted_writer.insert_node(:Revision, properties: { ordinal: 1 })
      %i[single batch].each do |mode|
        @writer.public_send(mode, [mode == :single ? 2 : 3])
        reject(Pglpg::WriteRejected) { @writer.public_send(mode, [4, 1]) }
        reject(Pglpg::NotTrusted) { Writer.new(Viewer.new(2, false), @targets).public_send(mode, [4]) }
        [wrong, @hidden, Graph.ref(:node, 999_999_999)].each do |bad|
          reject(Pglpg::WriteRejected) { Writer.new(@viewer, @targets.take(7) + [bad]).public_send(mode, [4, 5]) }
        end
      end
      reject(ArgumentError) { @writer.batch([4, "bad"]) }
      reject(Pglpg::WriteRejected) { @writer.batch([4, 4]) }
      # Failure in a savepoint must leave the enclosing transaction usable.
      @db.transaction do
        reject(Pglpg::WriteRejected) { @writer.batch([4, 1]) }
        @writer.batch([4])
        raise ActiveRecord::Rollback
      end
      raise "Rollback failed" unless counts == [12, 16]
    end

    def keys(size)
      @next_key += size
      ((@next_key - size)...@next_key).to_a
    end

    def timings
      [1, 10, 100].each do |size|
        %i[single batch].each do |mode|
          before = counts
          @run.measure("#{mode}_#{size}", prepare: ->(_) { keys(size) }, verify: ->(n) { raise unless n == size }) do |input|
            @writer.public_send(mode, input)
          end
          n = (@run.samples + 2) * size
          raise "Row count mismatch" unless counts == [before.first + n, before.last + 8 * n]
        end
      end
    end

    def rolled_back
      @db.transaction(requires_new: true) do
        yield
        raise ActiveRecord::Rollback
      end
    end

    def plans
      before = counts
      # Execute the instrumented statements and the subsequent EXPLAIN
      # separately. Recreate edge plans with existing, visible endpoints.
      @run.plans("batch_nodes") { rolled_back { @writer.insert_revisions(keys(100)) } }
      context = Graph.for(viewer: @viewer).trusted_writer
      @run.plans("single_node") { rolled_back { context.insert_node(:Revision, properties: { ordinal: 15 }) } }
      rolled_back do
        sources = @writer.insert_revisions(keys(100))
        @run.plans("batch_edges") { rolled_back { @writer.insert_links(sources) } }
        @run.plans("single_edge") do
          rolled_back { context.insert_edge(:LINK, from: sources.first.first, to: @targets.first, properties: { sequence: 1 }) }
        end
      end
      raise "Explain committed" unless before == counts
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Two independent writers share target rows. Poll actual wait events
    # for the writers and one concurrent page reader. One round per writer
    # also races the same batch, where exactly one commit must win.
    def contention(mode, collision:)
      before = counts
      rounds = collision ? 1 : @run.samples
      jobs = Array.new(2) { Array.new(rounds) { keys(10) } }
      jobs[1] = jobs[0] if collision
      ready = Queue.new
      gate = Queue.new
      workers = jobs.map do |chunks|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |db|
            writer = Writer.new(@viewer, @targets)
            ready << db.select_value("SELECT pg_backend_pid()")
            gate.pop
            chunks.map do |chunk|
              started = clock
              writer.public_send(mode, chunk)
              ((clock - started) * 1000).round(3)
            rescue Pglpg::WriteRejected
              raise unless collision

              nil
            end
          end
        end
      end
      reader = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |db|
          context = Graph.for(viewer: @viewer)
          ready << db.select_value("SELECT pg_backend_pid()")
          gate.pop
          samples = []
          loop do
            t = clock
            rows = context.match.node(:target, ref: @targets.first).in(:LINK, :revision)
                          .return(:revision).limit(25).to_a
            samples << ((clock - t) * 1000).round(3)
            raise "Invalid page" unless rows.size == 25 && rows.all? { |row| row.fetch(:revision).label?(:Revision) }
            break unless workers.any?(&:alive?)
          end
          samples
        end
      end
      pids = Array.new(3) { Integer(ready.pop(timeout: 10)) }
      started = clock
      3.times { gate << true }
      polls = waits = 0
      while workers.any?(&:alive?)
        polls += 1
        waits += 1 if @db.select_value(<<~SQL)
          SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pid IN (#{pids.join(",")}) AND wait_event_type='Lock')
        SQL
        sleep(0.002)
      end
      elapsed = clock - started
      reads = reader.value.sort
      values = workers.flat_map(&:value)
      committed = values.compact.sort
      raise "Conflict not isolated" unless values.count(nil) == (collision ? 1 : 0)
      n = committed.size * 10
      raise "Partial group" unless counts == [before.first + n, before.last + n * 8]

      { batches_ms: values, p95_ms: committed[(committed.size * 0.95).ceil - 1],
        groups_committed: committed.size, rejected: values.count(nil), revisions_per_second: (n / elapsed).round(2),
        polls:, lock_polls: waits, reads_ms: reads, read_p95_ms: reads[(reads.size * 0.95).ceil - 1] }
    ensure
      3.times { gate << true }
      workers&.each(&:join)
      reader&.join
    end

    def run
      contracts
      plans
      timings
      data = %i[single batch].to_h do |mode|
        [mode, { distinct: contention(mode, collision: false), collision: contention(mode, collision: true) }]
      end
      @run.record("contention", data)
      expected = counts.last
      # Each source has eight unique keys. Check all endpoints against the
      # original sequence, independent of returned row order or identity gaps.
      reconciled = @db.select_value(<<~SQL)
        SELECT count(*) FROM imports_edges e JOIN imports_nodes n ON n.id=e.source_id
        WHERE e.type='LINK' AND n.key_label='Revision'
          AND (e.properties->>'sequence')::bigint/8=(n.properties->>'ordinal')::bigint
          AND e.target_id=(ARRAY[#{@targets.map(&:id).join(",")}])[(e.properties->>'sequence')::int%8+1]
      SQL
      raise "Wrong mapping" unless expected == reconciled && counts.first == 10 + expected / 8
      @run.metrics.storage(@db.tables)
      puts "Verified #{expected} links"
    end
  end
end

run = K12::Experiment.new(fixture: "eight keyed links per revision", group_sizes: [1, 10, 100])
ActiveRecord::Base.uncached { K12::Writes.new(run).run }
