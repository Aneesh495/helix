defmodule Helix.ExecutionCycleTest do
  use ExUnit.Case, async: true

  alias Helix.Consensus.ExecutionQueue
  alias Helix.Core.Types

  test "committed strongly connected component waits for its exterior dependency" do
    root = {"root", 1}
    a = {"a", 1}
    b = {"b", 1}
    c = {"c", 1}
    consumer = {"consumer", 1}

    cycle = [
      {a, 5, [b, root]},
      {b, 2, [c]},
      {c, 2, [a]}
    ]

    # Enumerate all a/b/c delivery orders. No sleeps or scheduler timing assumptions.
    for i <- 0..2, j <- 0..2, i != j do
      k = 3 - i - j
      {:ok, queue} = ExecutionQueue.start_link(subscriber: self())

      enqueue(queue, consumer, 6, [a])

      for index <- [i, j, k] do
        {id, seq, deps} = Enum.at(cycle, index)
        enqueue(queue, id, seq, deps)
      end

      assert :ok = ExecutionQueue.drain(queue)
      assert ExecutionQueue.get_execution_order(queue) == []
      refute_received {:instance_executed, _, _}

      enqueue(queue, root, 1, [])
      assert :ok = ExecutionQueue.drain(queue)
      assert ExecutionQueue.get_execution_order(queue) == [root, b, c, a, consumer]

      for id <- [root, b, c, a, consumer] do
        assert_received {:instance_executed, ^id, _}
      end

      refute_received {:instance_executed, _, _}
      GenServer.stop(queue)
    end
  end

  test "a repeated committed instance is dispatched at most once" do
    {:ok, queue} = ExecutionQueue.start_link(subscriber: self())
    id = {"r", 1}
    enqueue(queue, id, 1, [])
    enqueue(queue, id, 1, [])
    assert :ok = ExecutionQueue.drain(queue)
    assert ExecutionQueue.get_execution_order(queue) == [id]
    assert_received {:instance_executed, ^id, _}
    refute_received {:instance_executed, _, _}
  end

  defp enqueue(queue, id, seq, deps) do
    cmd = Types.make_command(inspect(id), [{:write, "k", seq}])
    ExecutionQueue.enqueue_committed(queue, id, cmd, seq, MapSet.new(deps))
  end
end
