# frozen_string_literal: true

module Pglpg
  # What a write asks for, as passed to the write policy.
  #   operation: :insert_node, :update_node, :upsert_node, :delete_node,
  #              :insert_edge, :update_edge, :upsert_edge or :delete_edge
  #   type:      the node or edge type
  #   target:    the Ref being changed (update and delete), else nil
  #   from, to:  endpoint Refs for edge inserts and upserts
  #   key:       the key for upserts
  # Scope-wide occupancy permission, distinct from write or read access.
  KeyScopeRequest = Data.define(:context, :domain, :scope)

  WriteRequest = Data.define(:viewer, :operation, :type, :target, :from, :to, :key, :properties, :attrs, :trusted, :validity, :validity_supplied)

  # Compiles writes into single statements. Visibility of the existing row,
  # the policy's conditions on it and endpoint checks all run inside the
  # statement, so they hold against the row the statement actually touches,
  # even under concurrent writes.
  class Writer
    attr_reader :context

    def initialize(context, trusted:)
      context.writable!
      @context = context
      @graph = context.graph
      @trusted = trusted
    end

    def insert_node(type, properties: {}, attrs: {})
      sql = new_sql
      compile_node(sql, type:, properties:, attrs:)
      ref(:node, write(sql))
    end

    def insert_nodes(rows)
      insert_batch(:node, rows) { |sql, row| compile_node(sql, **row) }
    end

    def insert_edges(rows)
      insert_batch(:edge, rows) { |sql, row| compile_edge(sql, **row) }
    end

    private def compile_node(sql, type:, properties: {}, attrs: {})
      node_type = concrete_node_type!(type)
      props = prepare_key(node_type, properties)
      key = node_type.key
      json = node_type.encode_properties(props)
      cols = encode_attrs(@graph.type.node_columns, attrs, insert: true)
      authorize!(:insert_node, node_type.name, properties: props, attrs:)
      if key&.scope && !@trusted && properties.keys.map(&:to_sym).include?(key.property)
        scope = { key.scope => props.fetch(key.scope).dup.freeze }.freeze
        request = KeyScopeRequest.new(context:, domain: key.declared_on, scope:)
        allowed = @graph.key_scope_allowed
        raise WriteRejected unless allowed.respond_to?(:call) && allowed.call(request) == true
      end

      insert_node_values(sql, node_type, json, cols)
      sql << " RETURNING id"
    end

    def update_node(ref, properties: {}, attrs: {})
      @graph.check_ref!(ref, :node)
      node = @context.find(ref) or raise WriteRejected
      node_type = @graph.type.node_type!(node.key_label)
      props = node_type.normalize_properties(properties)
      raise ArgumentError, "keys cannot be changed" if node_type.key && (props.keys & node_type.key.properties).any?

      json = node_type.encode_properties(props, partial: true)
      cols = encode_attrs(@graph.type.node_columns, attrs, insert: false)
      request = authorize!(:update_node, node_type.name, target: ref, properties: props, attrs:)

      sql = new_sql
      sql << "UPDATE " << table(@graph.nodes_table) << " AS tgt SET "
      set_properties(sql, "tgt.properties", json, null_keys(props))
      set_columns(sql, cols)
      sql << " WHERE tgt.id = "
      sql.bind(ref.id, "bigint") << " AND tgt.key_label = "
      sql.bind(node_type.name.to_s, "text") << " AND "
      existing_row(sql, :node, request)
      sql << " RETURNING tgt.id"
      self.ref(:node, write(sql))
    end

    # Trusted only. Inserts, or updates the node of the same type with this key.
    def upsert_node(type, key:, properties: {}, attrs: {})
      trusted!(:upsert_node)
      node_type = concrete_node_type!(type)
      node_key = node_type.key or raise ArgumentError, "#{node_type.name} has no key"
      key = key.transform_keys(&:to_sym)
      node_key.validate_values!(node_type, key)

      props = node_type.normalize_properties(properties)
      raise ArgumentError, "pass the key in key:, not properties:" if (props.keys & node_key.properties).any?

      props = props.merge(key)
      json = node_type.encode_properties(props)
      cols = encode_attrs(@graph.type.node_columns, attrs, insert: true)
      request = authorize!(:upsert_node, node_type.name, key:, properties: props, attrs:)

      sql = new_sql
      insert_node_values(sql, node_type, json, cols)
      sql << " ON CONFLICT ("
      sql << node_key.expressions(@graph.connection).join(", ")
      sql << ") WHERE labels @> ARRAY["
      sql.literal(node_key.declared_on) << "]::text[] DO UPDATE SET "
      set_properties(sql, "tgt.properties", json, null_keys(props), excluded: true)
      set_columns(sql, cols, excluded: true)
      sql << " WHERE tgt.key_label = EXCLUDED.key_label AND "
      existing_row(sql, :node, request)
      sql << " RETURNING id"
      ref(:node, write(sql))
    end

    # Trusted only. Nodes that still have edges cannot be deleted.
    def delete_node(ref)
      trusted!(:delete_node)
      @graph.check_ref!(ref, :node)
      node = @context.find(ref) or raise WriteRejected
      request = authorize!(:delete_node, node.key_label, target: ref)

      sql = new_sql
      sql << "DELETE FROM " << table(@graph.nodes_table) << " AS tgt WHERE tgt.id = "
      sql.bind(ref.id, "bigint") << " AND tgt.key_label = "
      sql.bind(node.key_label.to_s, "text") << " AND "
      existing_row(sql, :node, request)
      sql << " RETURNING tgt.id"
      write(sql)
      true
    end

    def insert_edge(type, from:, to:, properties: {}, attrs: {}, valid_from: Temporal::OMITTED, valid_to: Temporal::OMITTED)
      sql = new_sql
      compile_edge(sql, type:, from:, to:, properties:, attrs:, valid_from:, valid_to:)
      ref(:edge, write(sql))
    end

    private def compile_edge(sql, type:, from:, to:, properties: {}, attrs: {}, valid_from: Temporal::OMITTED, valid_to: Temporal::OMITTED)
      edge_type = @graph.type.edge_type!(type)
      if edge_type.unique_tuple? && !@trusted
        raise ArgumentError, "#{edge_type.name} is unique per pair or property tuple; write it through the trusted writer"
      end

      compile_edge_write(sql, :insert_edge, edge_type, from, to, properties, attrs, valid_from, valid_to)
    end

    # Trusted only. A declared edge key takes precedence as conflict arbiter;
    # otherwise the endpoint/property tuple is used.
    def upsert_edge(type, from:, to:, key: nil, properties: {}, attrs: {}, valid_from: Temporal::OMITTED, valid_to: Temporal::OMITTED)
      trusted!(:upsert_edge)
      edge_type = @graph.type.edge_type!(type)
      if edge_type.key
        raise ArgumentError, "#{edge_type.name} requires key:" unless key.is_a?(Hash)

        key = key.transform_keys(&:to_sym)
        edge_type.key.validate_values!(edge_type, key)
        properties = edge_type.normalize_properties(properties)
        raise ArgumentError, "pass the key in key:, not properties:" if (properties.keys & edge_type.key.properties).any?

        properties = properties.merge(key)
      else
        raise ArgumentError, "#{edge_type.name} has no property key" unless key.nil?
        raise ArgumentError, "#{edge_type.name} is not unique; use insert_edge" unless edge_type.unique_tuple?
      end
      sql = new_sql
      compile_edge_write(sql, :upsert_edge, edge_type, from, to, properties, attrs, valid_from, valid_to, key:)
      ref(:edge, write(sql))
    end

    def update_edge(ref, properties: {}, attrs: {}, valid_from: Temporal::OMITTED, valid_to: Temporal::OMITTED)
      @graph.check_ref!(ref, :edge)
      edge = @graph.for(viewer: @context.viewer, as_of: :any).find(ref) or raise WriteRejected
      edge_type = @graph.type.edge_type!(edge.type)
      validity = Temporal.bounds(edge_type, valid_from, valid_to)
      Temporal.validate_interval!(validity.fetch(:valid_from, edge.valid_from), validity.fetch(:valid_to, edge.valid_to))
      props = edge_type.normalize_properties(properties)
      if (props.keys & edge_type.immutable_properties).any?
        raise ArgumentError, "key and uniqueness properties cannot be changed"
      end
      json = edge_type.encode_properties(props, partial: true)
      cols = encode_attrs(@graph.type.edge_columns, attrs, insert: false)
      cols += validity_columns(validity)
      request = authorize!(:update_edge, edge_type.name, target: ref, properties: props, attrs:, validity:)

      sql = new_sql
      sql << "UPDATE " << table(@graph.edges_table) << " AS tgt SET "
      set_properties(sql, "tgt.properties", json, null_keys(props))
      set_columns(sql, cols)
      sql << " FROM " << table(@graph.nodes_table) << " AS s, " << table(@graph.nodes_table) << " AS t"
      edge_row_condition(sql, ref, edge_type, request)
      sql << " RETURNING tgt.id"
      self.ref(:edge, write(sql))
    end

    def delete_edge(ref)
      @graph.check_ref!(ref, :edge)
      edge = @graph.for(viewer: @context.viewer, as_of: :any).find(ref) or raise WriteRejected
      request = authorize!(:delete_edge, edge.type, target: ref)

      sql = new_sql
      sql << "DELETE FROM " << table(@graph.edges_table) << " AS tgt USING "
      sql << table(@graph.nodes_table) << " AS s, " << table(@graph.nodes_table) << " AS t"
      edge_row_condition(sql, ref, @graph.type.edge_type!(edge.type), request)
      sql << " RETURNING tgt.id"
      write(sql)
      true
    end

    private

    def compile_edge_write(sql, operation, edge_type, from, to, properties, attrs, valid_from, valid_to, key: nil)
      validity = Temporal.bounds(edge_type, valid_from, valid_to, required: true)
      @graph.check_ref!(from, :node)
      @graph.check_ref!(to, :node)
      if edge_type.symmetric?
        if from.id == to.id && !edge_type.allow_self_loops?
          raise ArgumentError, "#{edge_type.name} does not allow self-loops"
        end

        # Stored in canonical orientation, so either order names the same pair.
        from, to = to, from if from.id > to.id
      end
      props = prepare_key(edge_type, properties)
      json = edge_type.encode_properties(props)
      cols = encode_attrs(@graph.type.edge_columns, attrs, insert: true)
      update_cols = cols + validity_columns(validity)
      cols += validity_columns(edge_type.temporal? ? { valid_from: nil, valid_to: nil }.merge(validity) : {})
      request = authorize!(operation, edge_type.name, from:, to:, key:, properties: props, attrs:, validity:)

      sql << "INSERT INTO " << table(@graph.edges_table) << " AS tgt (type, source_id, target_id, properties"
      cols.each { |c, _| sql << ", " << ident(c.name) }
      sql << ") SELECT "
      sql.bind(edge_type.name.to_s, "text") << ", s.id, t.id, "
      sql.bind_json(json)
      cols.each do |c, v|
        sql << ", "
        sql.bind(v, c.sql_type(@graph.connection))
      end
      sql << " FROM " << table(@graph.nodes_table) << " AS s, " << table(@graph.nodes_table) << " AS t WHERE s.id = "
      sql.bind(from.id, "bigint") << " AND t.id = "
      sql.bind(to.id, "bigint") << " AND ("
      endpoint_labels(sql, edge_type.from, edge_type.to)
      if edge_type.symmetric? && edge_type.from != edge_type.to
        # Either endpoint may carry either label.
        sql << " OR "
        endpoint_labels(sql, edge_type.to, edge_type.from)
      end
      sql << ") AND "
      @context.append_node_visible(sql, "s")
      sql << " AND "
      @context.append_node_visible(sql, "t")
      # Endpoints stay locked against concurrent change until commit.
      sql << " FOR SHARE OF s, t"
      if operation == :upsert_edge
        expressions = if edge_type.key
                        edge_type.key.expressions(@graph.connection)
                      else
                        ["source_id", "target_id", *(edge_type.pair_key&.expressions(@graph.connection) || [])]
                      end
        sql << " ON CONFLICT (" << expressions.join(", ") << ") WHERE type = "
        sql.literal(edge_type.name) << " DO UPDATE SET "
        set_properties(sql, "tgt.properties", json, null_keys(props), excluded: true)
        set_columns(sql, update_cols, excluded: true)
        # A property key must never redirect an existing relationship. Pair
        # properties are immutable too, including when a global key arbitrates.
        sql << " WHERE tgt.source_id = EXCLUDED.source_id AND tgt.target_id = EXCLUDED.target_id"
        edge_type.unique_pair_properties.each do |property|
          sql << " AND tgt.properties->"
          sql.literal(property) << " = EXCLUDED.properties->"
          sql.literal(property)
        end
        sql << " AND "
        existing_row(sql, :edge, request)
      end
      sql << " RETURNING id"
    end

    def prepare_key(type, properties)
      props = type.normalize_properties(properties)
      key = type.key
      return props unless key
      unless key.generated?
        raise ArgumentError, "#{type.name} has a caller-chosen key; use the trusted writer" unless @trusted

        return props
      end
      if props.key?(key.property)
        unless @trusted || (type.is_a?(Schema::NodeType) && key.scope)
          raise ArgumentError, "#{type.name}.#{key.property} is a key and is generated"
        end
      else
        props[key.property] = key.generate(type.name)
      end
      props
    end

    def endpoint_labels(sql, source_label, target_label)
      sql << "(s.labels @> "
      sql.bind_text_array([source_label]) << " AND t.labels @> "
      sql.bind_text_array([target_label]) << ")"
    end

    def insert_node_values(sql, node_type, json, cols)
      sql << "INSERT INTO " << table(@graph.nodes_table) << " AS tgt (key_label, labels, properties"
      cols.each { |c, _| sql << ", " << ident(c.name) }
      sql << ") VALUES ("
      sql.bind(node_type.name.to_s, "text") << ", "
      sql.bind_text_array(node_type.labels) << ", "
      sql.bind_json(json)
      cols.each do |c, v|
        sql << ", "
        sql.bind(v, c.sql_type(@graph.connection))
      end
      sql << ")"
    end

    # The edge row and both endpoints must be visible, and the policy's
    # conditions on the stored edge must hold.
    def edge_row_condition(sql, ref, edge_type, request)
      sql << " WHERE tgt.id = "
      sql.bind(ref.id, "bigint") << " AND tgt.type = "
      sql.bind(edge_type.name.to_s, "text")
      sql << " AND s.id = tgt.source_id AND t.id = tgt.target_id AND "
      @context.append_node_visible(sql, "s")
      sql << " AND "
      @context.append_node_visible(sql, "t")
      sql << " AND "
      existing_row(sql, :edge, request)
    end

    # Visibility of the stored row "tgt" plus the policy's optional
    # conditions on it (allowed old-to-new transitions).
    def existing_row(sql, kind, request)
      kind == :node ? @context.append_node_visible(sql, "tgt") : @context.append_edge_visible(sql, "tgt")
      policy = @graph.write_policy
      return unless policy.respond_to?(:existing)

      condition = policy.existing(Arel::Table.new("tgt"), request)
      return if condition.nil?
      unless condition.is_a?(Arel::Nodes::Node) || condition.is_a?(Arel::Nodes::SqlLiteral)
        raise ConfigurationError, "write policy returned #{condition.class}, expected an Arel condition"
      end

      sql << " AND ("
      sql.arel(condition)
      sql << ")"
    end

    # properties = (old || new) - removed keys
    def set_properties(sql, current, json, removed, excluded: false)
      sql << "properties = (" << current << " || "
      excluded ? sql << "EXCLUDED.properties" : sql.bind_json(json)
      sql << ") - "
      sql.bind_text_array(removed)
      sql << ", updated_at = now()"
    end

    def set_columns(sql, cols, excluded: false)
      cols.each do |c, v|
        sql << ", " << ident(c.name) << " = "
        excluded ? sql << "EXCLUDED." << ident(c.name) : sql.bind(v, c.sql_type(@graph.connection))
      end
    end

    def validity_columns(validity)
      validity.map { |name, value| [Schema::Column.new(name, :date), value&.iso8601] }
    end

    def null_keys(props) = props.select { |_, v| v.nil? }.keys.map(&:to_s)

    def authorize!(operation, type, target: nil, from: nil, to: nil, key: nil, properties: {}, attrs: {}, validity: {}.freeze)
      request = WriteRequest.new(viewer: @context.viewer, operation:, type: type.to_sym, target:, from:, to:, key:,
                                 properties: properties.freeze, attrs: attrs.transform_keys(&:to_sym).freeze,
                                 trusted: @trusted, validity:,
                                 validity_supplied: Temporal::NAMES.to_h { [_1, validity.key?(_1)] }.freeze)
      raise WriteRejected unless @graph.write_policy.authorize?(request) == true

      request
    end

    def trusted!(operation)
      raise NotTrusted, "#{operation} needs the trusted writer" unless @trusted
    end

    def concrete_node_type!(type)
      node_type = @graph.type.node_type!(type)
      raise ValidationError, "#{node_type.name} is abstract" if node_type.abstract?

      node_type
    end

    def encode_attrs(columns, attrs, insert:)
      attrs = (attrs || {}).transform_keys(&:to_sym)
      unknown = attrs.keys - columns.keys
      raise ValidationError, "unknown column#{"s" if unknown.size > 1} #{unknown.join(", ")}" if unknown.any?

      columns.each_value do |c|
        raise ValidationError, "#{c.name} is required" if insert && c.required? && attrs[c.name].nil?
        raise ValidationError, "#{c.name} cannot be null" if attrs.key?(c.name) && attrs[c.name].nil? && !c.null?
      end
      attrs.map { |name, v| [columns.fetch(name), v] }
    end

    # Runs a write in a savepoint, so a refusal never aborts the caller's
    # transaction. Zero rows means the statement's own checks refused it.
    # Each guarded insert returns one id or none. Scalar subqueries preserve
    # input order and turn a filtered endpoint into NULL, aborting the savepoint.
    def insert_batch(kind, rows)
      raise ArgumentError, "expected an array of at most 100 rows" unless rows.is_a?(Array) && rows.size <= 100
      return [] if rows.empty?

      sql = new_sql << "WITH "
      columns = rows.map.with_index do |row, i|
        sql << ", " unless i.zero?
        sql << "insert_#{i} AS ("
        yield sql, row
        sql << ")"
        "(SELECT id FROM insert_#{i})"
      end
      sql << " SELECT " << columns.join(", ")
      write_ids(sql, rows.size).map { |id| ref(kind, id) }
    end

    def write(sql) = write_ids(sql, 1).first

    def write_ids(sql, count)
      @graph.with_connection do |c|
        c.transaction(requires_new: true) do
          ids = c.exec_query(sql.to_s, "Pglpg", sql.binds).rows.first
          raise WriteRejected unless ids && ids.size == count && ids.none?(&:nil?)

          ids.map(&:to_i)
        end
      end
    rescue ActiveRecord::StatementInvalid => e
      case e.cause
      when PG::UniqueViolation, PG::ForeignKeyViolation, PG::RestrictViolation then raise WriteRejected, cause: nil
      when PG::NotNullViolation, PG::CheckViolation then raise ValidationError, "write violates schema constraints", cause: nil
      else raise
      end
    end

    def ref(kind, id) = @graph.ref(kind, id)

    def new_sql = Sql.new(@graph.connection)

    def table(name) = @graph.connection.quote_table_name(name)

    def ident(name) = @graph.connection.quote_column_name(name)
  end
end
