defmodule Helix.Benchmark do
  @moduledoc """
  High-throughput benchmarking suite for Helix subsystems.
  Measures in-process EPaxos replica commit latency, Block-STM execution,
  CRDT merge and Sparse Merkle Tree proof verification rates. Consensus
  timings exclude real network transport, persistence and state execution.
  """

  alias Helix.Core.Types
  alias Helix.Core.SparseMerkleTree, as: SMT
  alias Helix.Core.MerkleProof
  alias Helix.STM.Engine
  alias Helix.CRDT.PNCounter
  alias Helix.Consensus.Replica

  @doc """
  Runs the full performance benchmark suite.
  """
  def run do
    IO.puts("\n=== Helix Distributed Kernel Performance Benchmarks ===")

    consensus = bench_consensus(100)
    IO.puts("[Benchmark] EPaxos (three local replica processes): " <>
      "#{consensus.committed} commits, p50=#{consensus.p50_us} us, " <>
      "p95=#{consensus.p95_us} us, p99=#{consensus.p99_us} us")
    bench_smt_throughput()
    bench_block_stm_speedup()
    bench_crdt_throughput()

    IO.puts("=== Performance Benchmarks Completed Successfully ===\n")
    :ok
  end


  @doc """
  Measure actual synchronous proposal-to-commit calls against three independent
  local replica actors and verify that every actor learns each same decision.
  Uses unique synthetic keys and a local ETS routing table, not real networking.
  Startup, command construction, and the all-replica check are outside samples.
  """
  def bench_consensus(count) when is_integer(count) and count > 0 and count <= 1000 do
    peers = ["bench-1", "bench-2", "bench-3"]
    table = :ets.new(:helix_benchmark_routes, [:set, :public])
    transport = fn target, msg ->
      [{^target, pid}] = :ets.lookup(table, target)
      :ets.update_counter(table, {:metric, elem(msg, 0)}, {2, 1},
        {{:metric, elem(msg, 0)}, 0})
      send(pid, {:msg, msg})
    end

    replicas =
      Enum.map(peers, fn id ->
        {:ok, replica} = Replica.start_link(replica_id: id,
          peers: Enum.reject(peers, &(&1 == id)), transport_fn: transport)
        :ets.insert(table, {id, replica})
        replica
      end)

    try do
      [coordinator | _] = replicas
      commands =
        for i <- 1..count do
          Types.make_command("bench_tx_#{i}", [{:write, "bench_key_#{i}", i}])
        end

      samples =
        Enum.map(commands, fn command ->
          {elapsed, {:ok, instance_id, :committed}} =
            :timer.tc(fn -> Replica.propose(coordinator, command, 5000) end)
          coordinator_value = Replica.get_instance(coordinator, instance_id)
          wait_for_learning(replicas, instance_id, command, coordinator_value.seq,
            coordinator_value.deps, System.monotonic_time(:millisecond) + 5000)
          elapsed
        end)

      sorted = Enum.sort(samples)
      percentile = fn rank -> Enum.at(sorted, div(rank * count + 99, 100) - 1) end
      %{committed: count, replicas: length(replicas), all_learned: true,
        samples_us: samples, p50_us: percentile.(50), p95_us: percentile.(95),
        p99_us: percentile.(99), preaccept_messages: metric(table, :preaccept),
        accept_messages: metric(table, :accept), commit_messages: metric(table, :commit)}
    after
      Enum.each(replicas, &GenServer.stop/1)
      :ets.delete(table)
    end
  end

  defp metric(table, name) do
    case :ets.lookup(table, {:metric, name}) do
      [{_, value}] -> value
      [] -> 0
    end
  end

  defp wait_for_learning(replicas, id, command, seq, deps, deadline) do
    learned = Enum.all?(replicas, fn replica ->
      case Replica.get_instance(replica, id) do
        %{status: status, command: ^command, seq: ^seq, deps: ^deps}
            when status in [:committed, :executed] -> true
        _ -> false
      end
    end)

    cond do
      learned -> :ok
      System.monotonic_time(:millisecond) >= deadline ->
        raise "replica did not learn the same final value"
      true ->
        Process.sleep(1)
        wait_for_learning(replicas, id, command, seq, deps, deadline)
    end
  end

  defp bench_smt_throughput do
    IO.write("[Benchmark] Benchmarking Sparse Merkle Tree (256-bit SMT)... ")

    count = 100
    keys = for i <- 1..count, do: {"key_#{i}", "value_#{i}"}

    {t_insert_us, tree} =
      :timer.tc(fn ->
        Enum.reduce(keys, SMT.new(), fn {k, v}, acc ->
          SMT.put(acc, k, v)
        end)
      end)

    insert_tps = trunc(count / (t_insert_us / 1_000_000))

    # Benchmark proof verification
    sample_key = "key_50"
    proof = MerkleProof.generate(tree, sample_key)
    root = SMT.root_hash(tree)

    {t_verify_us, _} =
      :timer.tc(fn ->
        for _ <- 1..500 do
          {:ok, ^root} = MerkleProof.verify(proof, root)
        end
      end)

    verify_ops = trunc(500 / (t_verify_us / 1_000_000))

    IO.puts("DONE [Inserts: #{insert_tps} ops/sec, Proof Verifications: #{verify_ops} ops/sec]")
  end

  defp bench_block_stm_speedup do
    IO.write("[Benchmark] Benchmarking Block-STM Parallel Execution... ")

    count = 200

    commands =
      for i <- 1..count do
        Types.make_command("tx_#{i}", [{:write, "key_#{rem(i, 20)}", i * 10}])
      end

    # Parallel execution
    {t_parallel_us, {:ok, _state, _smt, stats}} =
      :timer.tc(fn ->
        Engine.execute_block(commands)
      end)

    # Calculate throughput
    parallel_tps = trunc(count / (t_parallel_us / 1_000_000))

    IO.puts(
      "DONE [#{parallel_tps} TPS, committed #{stats.transactions_committed} txs across #{stats.waves} waves]"
    )
  end

  defp bench_crdt_throughput do
    IO.write("[Benchmark] Benchmarking Delta-CRDT Merge Throughput... ")

    count = 5000

    c1 =
      Enum.reduce(1..count, PNCounter.new(), fn i, acc ->
        PNCounter.increment(acc, "n_#{rem(i, 5)}", 1)
      end)

    c2 =
      Enum.reduce(1..count, PNCounter.new(), fn i, acc ->
        PNCounter.decrement(acc, "n_#{rem(i, 5)}", 1)
      end)

    {t_merge_us, _merged} =
      :timer.tc(fn ->
        PNCounter.merge(c1, c2)
      end)

    IO.puts("DONE [PN-Counter merge: #{t_merge_us} us]")
  end
end
