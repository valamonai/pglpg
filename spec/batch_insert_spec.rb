# frozen_string_literal: true

RSpec.describe "batch inserts" do
  let(:attrs) { { classification: 1 } }
  let(:db) { ActiveRecord::Base.connection }

  it "returns generated references in input order with one command per batch" do
    viewer = ctx
    log = []
    listener = ->(*, payload) { log << payload[:sql] if payload[:name] == "Pglpg" }
    refs = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      viewer.insert_nodes(%w[Mae Ada Lin].map { |name| { type: :Person, properties: { name: }, attrs: } })
    end
    expect(log.size).to eq(1)
    expect(refs.map { viewer.find(_1)[:name] }).to eq(%w[Mae Ada Lin])
    edges = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      viewer.insert_edges(refs.each_cons(2).map { |a, b| { type: :KNOWS, from: a, to: b, attrs: } })
    end
    expect(log.size).to eq(2)
    expect(edges.map { viewer.find(_1).target }).to eq(refs.drop(1))
  end

  it "rolls back visible siblings if a later endpoint is hidden" do
    a, b, hidden = person, person, person(4)
    expect do
      ctx(2).insert_edges([b, hidden].map { |to| { type: :KNOWS, from: a, to:, attrs: } })
    end.to raise_error(Pglpg::WriteRejected)
    expect(db.select_value("SELECT count(*) FROM #{Kg.edges_table}")).to eq(0)
  end

  it "authorizes every row and rolls back key conflicts" do
    expect { ctx(2).insert_nodes([1, 3].map { |n| { type: :Person, attrs: { classification: n } } }) }
      .to raise_error(Pglpg::WriteRejected)
    row = { type: :Project, properties: { uid: "x", title: "Sample" }, attrs: }
    expect { ctx.trusted_writer.insert_nodes([row, row]) }.to raise_error(Pglpg::WriteRejected)
    expect(db.select_value("SELECT count(*) FROM #{Kg.nodes_table}")).to eq(0)
    expect(ctx.insert_nodes([])).to eq([])
    expect { ctx.insert_edges([{}] * 101) }.to raise_error(ArgumentError)
  end
end
