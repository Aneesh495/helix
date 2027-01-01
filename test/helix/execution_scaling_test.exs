defmodule Helix.ExecutionScalingTest do
  use ExUnit.Case, async: true

  alias Helix.Consensus.ExecutionQueue
  alias Helix.Core.Types

  defp enqueue(queue, n, deps) do
    id = {"chain", n}
    cmd = Types.make_command(Integer.to_string(n), [{:write, "k", n}])
    ExecutionQueue.enqueue_committed(queue, id, cmd, n, MapSet.new(deps))
  end

  test "late dependency chain defers global sweeps without early execution" do
    n = 384
    {:ok, queue} = ExecutionQueue.start_link(subscriber: self())
    {blocked_us, _} = :timer.tc(fn ->
      for i <- 1..(n-1), do: enqueue(queue, i, [{"chain", i+1}])
      assert ExecutionQueue.get_execution_order(queue) == []
    end)
    stats = ExecutionQueue.get_resolution_stats(queue)
    IO.puts("blocked chain #{n-1} commits: #{inspect(stats)} in #{blocked_us} us")
    assert stats == %{passes: 0, vertices: 0}
    refute_received {:instance_executed, _, _}

    {release_us, _} = :timer.tc(fn ->
      enqueue(queue, n, [])
      assert ExecutionQueue.get_execution_order(queue) == Enum.map(n..1//-1, &{"chain",&1})
    end)
    stats = ExecutionQueue.get_resolution_stats(queue)
    IO.puts("late dependency release: #{inspect(stats)} in #{release_us} us")
    assert stats == %{passes: 1, vertices: n}
    for i <- n..1//-1 do
      assert_received {:instance_executed, {"chain", ^i}, _}
    end
    refute_received {:instance_executed, _, _}
    GenServer.stop(queue)
  end

  test "history remains chronological across independent commits and drain" do
    {:ok, queue} = ExecutionQueue.start_link()
    for i <- 1..1000, do: enqueue(queue, i, [])
    expected = Enum.map(1..1000, &{"chain", &1})
    assert ExecutionQueue.get_execution_order(queue) == expected
    assert :ok = ExecutionQueue.drain(queue)
    enqueue(queue, 1, [])
    assert ExecutionQueue.get_execution_order(queue) == expected
    GenServer.stop(queue)
  end

  test "explicit drain does not release a cycle with a missing external member" do
    {:ok, queue} = ExecutionQueue.start_link()
    enqueue(queue, 1, [{"chain", 2}, {"chain", 3}])
    enqueue(queue, 2, [{"chain", 1}])
    assert :ok = ExecutionQueue.drain(queue)
    assert ExecutionQueue.get_execution_order(queue) == []
    enqueue(queue, 3, [])
    assert ExecutionQueue.get_execution_order(queue) == [{"chain",3},{"chain",1},{"chain",2}]
    GenServer.stop(queue)
  end
end
