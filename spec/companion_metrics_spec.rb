# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../bench/companions/metrics"

RSpec.describe CompanionBench::Metrics do
  around do |example|
    Dir.mktmpdir do |directory|
      @directory = directory
      example.run
    end
  end

  def results
    JSON.parse(File.read(File.join(@directory, "results.json"))).fetch("results")
  end

  def recorder
    # Library specs can run on a database with asynchronous durability.
    allow_any_instance_of(described_class).to receive(:environment).and_return({})
    described_class.new(@directory, fixture: "test")
  end

  it "executes warm-ups without a verifier and counts only measured SQL" do
    seen = []
    recorder.measure("lookup", count: 3, warmup: 2, prepare: ->(i) { i }) do |i|
      seen << i
      ActiveRecord::Base.connection.select_value("SELECT 1")
    end
    expect(seen).to eq([0, 1, 2, 3, 4])
    expect(results["lookup"].fetch("samples").size).to eq(3)
    expect(results["lookup"]["sql_range"]).to eq([1, 1])
  end

  it "checks warm-up answers and records a failure without reporting timings" do
    meter = recorder
    expect do
      meter.measure("broken", count: 2, verify: ->(value) { raise "unexpected" unless value == 1 }) { 0 }
    end.to raise_error("unexpected")
    expect(results["broken"]).to eq("failure" => "RuntimeError")
  end

  it "includes only queries from the observed thread" do
    recorder.measure("reader", count: 1, warmup: 0) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { |db| db.select_value("SELECT 1") }
      end.value
    end
    expect(results["reader"]["sql_range"]).to eq([0, 0])
  end
end
