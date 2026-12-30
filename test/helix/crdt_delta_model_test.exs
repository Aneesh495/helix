defmodule Helix.CRDTDeltaModelTest do
  use ExUnit.Case, async: true
  alias Helix.CRDT.{AWSet, CausalContext, PNCounter}

  @ops [{:add, :x}, {:add, :y}, {:remove, :x}, {:remove, :y}]

  defp of_length(0), do: [[]]
  defp of_length(n), do: for(op <- @ops, tail <- of_length(n - 1), do: [op | tail])

  # The reference uses literal sets of observed event identities, not a
  # compressed causal frontier or the production AWSet merge routine.
  defp literal_base do
    %{live: %{x: MapSet.new([{:seed, 1}])}, seen: MapSet.new([{:seed, 1}]), next: 0}
  end

  defp simulate(model, [], _node), do: model

  defp simulate(model, [{:add, element} | rest], node) do
    counter = model.next + 1
    dot = {node, counter}
    next = %{model | live: Map.put(model.live, element, MapSet.new([dot])),
      seen: MapSet.put(model.seen, dot), next: counter}
    simulate(next, rest, node)
  end

  defp simulate(model, [{:remove, element} | rest], node) do
    simulate(%{model | live: Map.delete(model.live, element)}, rest, node)
  end

  defp literal_join(left, right) do
    live =
      Enum.reduce(Map.keys(left.live) ++ Map.keys(right.live), %{}, fn element, acc ->
        l = Map.get(left.live, element, MapSet.new())
        r = Map.get(right.live, element, MapSet.new())
        dots =
          MapSet.intersection(l, r)
          |> MapSet.union(MapSet.difference(l, right.seen))
          |> MapSet.union(MapSet.difference(r, left.seen))

        if MapSet.size(dots) == 0, do: acc, else: Map.put(acc, element, dots)
      end)
    %{live: live, seen: MapSet.union(left.seen, right.seen)}
  end

  defp play(state, ops, node) do
    Enum.reduce(ops, state, fn
      {:add, element}, s -> AWSet.add(s, element, node)
      {:remove, element}, s -> AWSet.remove(s, element)
    end)
  end

  defp deliver(state, nil), do: state
  defp deliver(state, delta), do: AWSet.merge(state, delta)

  defp assert_literal(state, expected) do
    assert state.elements == expected.live
    for node <- [:a, :b, :seed], counter <- 1..4 do
      assert CausalContext.member?(state.causal_context, node, counter) ==
        MapSet.member?(expected.seen, {node, counter})
    end
  end

  test "all 7225 finite two-replica history pairs match explicit observed events" do
    histories = Enum.flat_map(0..3, &of_length/1)
    base = AWSet.new() |> AWSet.add(:x, :seed) |> AWSet.reset_delta()
    assert length(histories) == 85

    cases = for left_ops <- histories, right_ops <- histories do
      left = play(base, left_ops, :a)
      right = play(base, right_ops, :b)
      lref = simulate(literal_base(), left_ops, :a)
      rref = simulate(literal_base(), right_ops, :b)
      expected = literal_join(lref, rref)
      assert_literal(deliver(base, AWSet.delta(left)), lref)
      assert_literal(deliver(base, AWSet.delta(right)), rref)
      forward = base |> deliver(AWSet.delta(left)) |> deliver(AWSet.delta(right))
      reverse = base |> deliver(AWSet.delta(right)) |> deliver(AWSet.delta(left))
      assert_literal(forward, expected)
      assert_literal(reverse, expected)
      assert_literal(deliver(forward, AWSet.delta(left)), expected)
      assert_literal(AWSet.merge(left, right), expected)
      1
    end
    assert Enum.sum(cases) == 7225
  end

  test "counter batches agree with a literal signed sequence across replicas" do
    ops = [{:increment, 1}, {:increment, 3}, {:decrement, 2}]
    for first <- ops, second <- ops, third <- ops, fourth <- ops do
      l = Enum.reduce([first, second], PNCounter.new(), fn {action, n}, c -> apply(PNCounter, action, [c, :a, n]) end)
      r = Enum.reduce([third, fourth], PNCounter.new(), fn {action, n}, c -> apply(PNCounter, action, [c, :b, n]) end)
      expected = Enum.reduce([first, second, third, fourth], 0, fn
        {:increment, n}, acc -> acc + n
        {:decrement, n}, acc -> acc - n
      end)
      a = PNCounter.new() |> PNCounter.merge(PNCounter.delta(l)) |> PNCounter.merge(PNCounter.delta(r))
      b = PNCounter.new() |> PNCounter.merge(PNCounter.delta(r)) |> PNCounter.merge(PNCounter.delta(l))
      assert PNCounter.value(a) == expected
      assert {a.pos, a.neg} == {b.pos, b.neg}
      assert PNCounter.merge(a, PNCounter.delta(l)) == a
    end
  end
end
