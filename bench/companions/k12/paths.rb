# frozen_string_literal: true

module K12
  # The graph-v1 fixture has one decisive input per accepted location.
  # Project that input's clearance and project onto its direct edge. Some
  # additional restrictions are deliberately on internal elements only.
  def self.prepare(db)
    db.transaction do
      db.execute(<<~SQL)
        CREATE TABLE k12_questions (
          subject_id bigint NOT NULL, property text NOT NULL, effective_id bigint,
          assertion_id bigint NOT NULL, PRIMARY KEY (subject_id, property)
        );
        INSERT INTO k12_questions
          SELECT 1+(i-1)/8, CASE (i-1)%8 WHEN 0 THEN 'INJURED_COUNT' WHEN 1 THEN 'OCCURRED_AT' ELSE 'COUNT_'||((i-1)%8) END,
                 651000+i, 251000+i FROM generate_series(1,80000) i;
        UPDATE k00_edges SET clearance=CASE WHEN source_id%5=0 THEN 4 ELSE 1 END,
                             project=CASE WHEN source_id%7=0 THEN 2 ELSE 1 END
          WHERE type='OCCURRED_AT';
        UPDATE k00_nodes SET clearance=4 WHERE id IN (161011,61006,9,10011);
        UPDATE k00_edges SET clearance=4 WHERE type='USES' AND source_id=651018;

        -- A hidden replacement leaves the previous decision in the graph.
        INSERT INTO k00_nodes (key_label,labels,clearance) VALUES ('Resolution','{Resolution}',4);
        INSERT INTO k00_edges (source_id,target_id,type)
          SELECT 811001,target_id,type FROM k00_edges WHERE source_id=651026 AND type IN ('USES','ACCEPTS');
        UPDATE k12_questions SET effective_id=811001 WHERE subject_id=4 AND property='OCCURRED_AT';
        UPDATE k00_edges SET clearance=4 WHERE type='OCCURRED_AT' AND source_id IN (2,3,4,6);

        -- A candidate without a standing decision must not count as a hop.
        UPDATE k12_questions SET effective_id=NULL WHERE subject_id=13 AND property='OCCURRED_AT';
        DELETE FROM k00_edges WHERE source_id=13 AND type='OCCURRED_AT';

        -- Give one venue 266 incoming facts for the bounded expansion.
        UPDATE k00_edges SET target_id=11000 WHERE type='OCCURRED_AT' AND source_id BETWEEN 7001 AND 7256;
        UPDATE k00_edges SET target_id=11000 WHERE type='OBJECT'
          AND source_id BETWEEN 161002+7000*9 AND 161002+7255*9;
        ANALYZE k00_edges;
        ANALYZE k00_nodes;
        ANALYZE k12_questions;
      SQL
    end
  end

  # This is a fixture-specific cost experiment, not a query compiler. All
  # identifiers and joins are constants. Only parameter values vary by reader.
  class Paths
    def initialize(context)
      @context = context
      @db = ActiveRecord::Base.lease_connection
      @access = [context.viewer.clearance, array(context.viewer.projects)]
    end

    def array(ids) = "{#{ids.join(',')}}"

    def query(sql, *values)
      binds = (@access + values).map do |value|
        ActiveRecord::Relation::QueryAttribute.new("param", value.to_s, ActiveRecord::Type::String.new)
      end
      @db.exec_query(sql, "Discovery", binds).rows
    end

    def visible(name)
      "#{name}.clearance <= $1::int AND #{name}.project = ANY($2::int[])"
    end

    def node(name, id, label)
      "JOIN k00_nodes #{name} ON #{name}.id=#{id} AND #{name}.key_label='#{label}' AND #{visible(name)}"
    end

    def edge(name, type, condition)
      "JOIN k00_edges #{name} ON #{name}.type='#{type}' AND #{condition} AND #{visible(name)}"
    end

    # Resolve the effective pointer before applying visibility. Never walk
    # back to an accessible obsolete resolution. Anchor the expansion on the
    # selective endpoint in either direction, with no resolution ID supplied.
    def path(incoming)
      start = if incoming
                <<~SQL
                  FROM k00_edges obj
                  #{edge("own", "HAS_CLAIM", "own.target_id=obj.source_id")}
                  JOIN k12_questions q ON q.subject_id=own.source_id AND q.property='OCCURRED_AT'
                  #{edge("a", "ACCEPTS", "a.source_id=q.effective_id AND a.target_id=obj.source_id")}
                SQL
              else
                <<~SQL
                  FROM k12_questions q
                  #{edge("a", "ACCEPTS", "a.source_id=q.effective_id")}
                  JOIN k00_edges obj ON obj.source_id=a.target_id
                  #{edge("own", "HAS_CLAIM", "own.source_id=q.subject_id AND own.target_id=a.target_id")}
                SQL
              end
      <<~SQL
        SELECT q.subject_id AS src, obj.target_id AS dst
        #{start}
        #{node("s", "q.subject_id", "Incident")}
        #{node("d", "obj.target_id", "Location")}
        #{node("c", "a.target_id", "Claim")}
        #{node("r", "q.effective_id", "Resolution")}
        #{edge("u", "USES", "u.source_id=r.id")}
        #{node("cit", "u.target_id", "Citation")}
        #{edge("sup", "SUPPORTS", "sup.source_id=cit.id AND sup.target_id=c.id")}
        #{edge("pin", "CITES", "pin.source_id=cit.id")}
        #{node("v", "pin.target_id", "MaterialVersion")}
        #{edge("ver", "VERSION_OF", "ver.source_id=v.id")}
        #{node("doc", "ver.target_id", "Document")}
        #{node("input", "q.assertion_id", "Assertion")}
        #{edge("asserts", "ASSERTS", "asserts.source_id=input.id AND asserts.target_id=c.id")}
        #{edge("st", "STATES", "st.target_id=input.id")}
        #{node("rev", "st.source_id", "ReportRevision")}
        #{edge("supply", "PROVIDES", "supply.source_id=rev.id AND supply.target_id=v.id")}
        WHERE q.property='OCCURRED_AT' AND c.properties->>'predicate'=q.property
          AND obj.type='OBJECT' AND #{visible("obj")}
          AND #{incoming ? "obj.target_id" : "q.subject_id"}=ANY($3::bigint[])
      SQL
    end

    def snapshot(&block)
      @db.transaction(isolation: :repeatable_read) do
        @db.execute("SET LOCAL join_collapse_limit=1")
        @db.execute("SET LOCAL statement_timeout='5s'")
        block.call
      end
    end

    def location(id)
      snapshot { query(path(false), array([id])).map(&:last) }
    end

    def neighbors(frontier, visited, direction, limit)
      steps = []
      steps << "SELECT dst AS id FROM (#{path(false)}) f" unless direction == :in
      steps << "SELECT src AS id FROM (#{path(true)}) i" unless direction == :out
      sql = <<~SQL
        SELECT DISTINCT id FROM (#{steps.join(" UNION ALL ")}) both_ways
        WHERE id<>ALL($4::bigint[]) ORDER BY id LIMIT $5::int
      SQL
      query(sql, array(frontier), array(visited), limit).flatten
    end

    def explore(seed, direction:, max_depth:, max_nodes:, max_edges:)
      snapshot do
        next [[], [], false, false] if query("SELECT id FROM k00_nodes n WHERE id=$3::bigint AND #{visible('n')}", seed).empty?

        frontier = [seed]
        selected = { seed => 0 }
        overflow = false
        1.upto(max_depth) do |depth|
          left = max_nodes - selected.size
          frontier = neighbors(frontier, selected.keys, direction, left + 1)
          frontier.take(left).each { |id| selected[id] = depth }
          overflow = frontier.size > left
          break if frontier.empty? || overflow
        end
        # Probe induced edges independently of expansion direction and never
        # count an edge touching the overflow node. One edge per subject here.
        sql = <<~SQL
          SELECT DISTINCT src,dst FROM (#{path(false)}) accepted
          WHERE dst=ANY($3::bigint[]) ORDER BY src LIMIT $4::int
        SQL
        pairs = query(sql, array(selected.keys), max_edges + 1)
        [selected.to_a, pairs.take(max_edges), overflow, pairs.size > max_edges]
      end
    end
  end
end
