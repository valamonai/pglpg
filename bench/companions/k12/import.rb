# frozen_string_literal: true

require_relative "experiment"

module K12
  module Import
    Viewer = Data.define(:level, :writer)
    def self.node(table, viewer) = table[:level].lteq(viewer.level)
    def self.edge(table, viewer) = node(table, viewer)
    def self.authorize?(request) = request.viewer.writer && request.attrs.fetch(:level, 1) <= request.viewer.level

    Graph = Pglpg::Graph.define("imports", visibility: self, write_policy: self,
                               trusted_writer_allowed: ->(ctx) { ctx.viewer.writer }) do
      column :level, :integer, null: false, default: 1
      node :Revision do
        property :ordinal, :integer, required: true
        key :ordinal
      end
      node :Target
      edge :LINK, from: :Revision, to: :Target do
        property :sequence, :integer, required: true
        key :sequence
      end
    end

    class Writer
      def initialize(viewer, targets)
        @viewer = viewer
        @context = Graph.for(viewer:)
        @targets = targets
      end

      def db = ActiveRecord::Base.lease_connection

      # The control uses exactly one commit per group, just like the batch.
      def single(keys)
        db.transaction(requires_new: true) do
          writer = @context.trusted_writer
          sources = keys.map { |key| writer.insert_node(:Revision, properties: { ordinal: key }) }
          sources.zip(keys).each do |ref, key|
            @targets.each_with_index do |target, index|
              writer.insert_edge(:LINK, from: ref, to: target, properties: { sequence: key * 8 + index })
            end
          end
          sources.size
        end
      end

      # Benchmark-only SQL for this closed schema and the policy above. It
      # intentionally has no extension points, generated keys or upserts.
      def batch(keys)
        db.transaction(requires_new: true) do
          rows = insert_revisions(keys)
          insert_links(rows)
          rows.size
        end
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::InvalidForeignKey
        raise Pglpg::WriteRejected, cause: nil
      end

      def authorize!(operation, type, properties, from: nil, to: nil)
        request = Pglpg::WriteRequest.new(viewer: @viewer, operation:, type:, from:, to:, properties:,
                                           attrs: {}, trusted: true, target: nil, key: nil, validity: {},
                                           validity_supplied: { valid_from: false, valid_to: false })
        raise Pglpg::WriteRejected unless Import.authorize?(request)
      end

      def execute(sql, rows)
        string = ActiveRecord::Type::String.new
        binds = [JSON.generate(rows), @viewer.level.to_s].map do |value|
          ActiveRecord::Relation::QueryAttribute.new("value", value, string)
        end
        db.exec_query(sql, "Batch", binds).rows
      end

      def insert_revisions(keys)
        @context.trusted_writer
        raise ArgumentError unless keys.size.between?(1, 100)
        keys.each do |key|
          raise ArgumentError unless key.is_a?(Integer) && key.between?(1, 2**59)

          authorize!(:insert_node, :Revision, { ordinal: key })
        end
        rows = execute(<<~SQL, keys)
          INSERT INTO imports_nodes (key_label,labels,properties)
          SELECT 'Revision','{Revision}',jsonb_build_object('ordinal',value::bigint)
          FROM jsonb_array_elements_text($1::jsonb) WHERE $2::integer >= 1
          ORDER BY value::bigint
          RETURNING id, (properties->>'ordinal')::bigint
        SQL
        refs = rows.to_h { |id, key| [key, Graph.ref(:node, id)] }
        raise Pglpg::WriteRejected unless refs.size == keys.size

        keys.map { |key| [refs.fetch(key), key] }
      end

      def insert_links(sources)
        @context.trusted_writer
        raise ArgumentError unless @targets.size == 8
        tuples = sources.flat_map do |from, key|
          @targets.map.with_index do |to, index|
            raise ArgumentError unless to.is_a?(Pglpg::Ref) && to.graph == Graph.name && to.node?

            sequence = key * 8 + index
            authorize!(:insert_edge, :LINK, { sequence: }, from:, to:)
            { src: from.id, dst: to.id, seq: sequence }
          end
        end
        ids = execute(<<~SQL, tuples)
          INSERT INTO imports_edges (type,source_id,target_id,properties)
          SELECT 'LINK',s.id,t.id,jsonb_build_object('sequence',x.seq)
          FROM jsonb_to_recordset($1::jsonb) AS x(src bigint,dst bigint,seq bigint)
          JOIN imports_nodes s ON s.id=x.src AND s.labels @> '{Revision}'::text[] AND s.level <= $2::integer
          JOIN imports_nodes t ON t.id=x.dst AND t.labels @> '{Target}'::text[] AND t.level <= $2::integer
          ORDER BY x.seq FOR SHARE OF s,t
          RETURNING id
        SQL
        raise Pglpg::WriteRejected unless ids.size == tuples.size
      end
    end
  end
end
