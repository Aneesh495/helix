defmodule Helix.ConsensusBenchmarkTest do
  use ExUnit.Case, async: true

  test "benchmark commits real replica calls and verifies all three learned values" do
    result = Helix.Benchmark.bench_consensus(16)
    assert result.committed == 16
    assert result.replicas == 3
    assert result.all_learned
    assert length(result.samples_us) == 16
    assert Enum.all?(result.samples_us, &(&1 >= 0))
    assert result.preaccept_messages == 32
    assert result.accept_messages == 0
    assert result.commit_messages == 32
    sorted = Enum.sort(result.samples_us)
    assert result.p50_us == Enum.at(sorted, 7)
    assert result.p95_us == List.last(sorted)
    assert result.p99_us == List.last(sorted)
    IO.puts("EPaxos local actors: 16 exact commits, p50=#{result.p50_us} us p95=#{result.p95_us} us")
  end
end
