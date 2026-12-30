defmodule Helix.CRDTDeltaLawsTest do
  use ExUnit.Case, async: true
  alias Helix.CRDT.{AWSet, CausalContext, PNCounter}

  test "counter batches retain both signs and replica coordinates" do
    source =
      PNCounter.new()
      |> PNCounter.increment(:a, 5)
      |> PNCounter.decrement(:a, 2)
      |> PNCounter.increment(:b, 7)
      |> PNCounter.decrement(:b, 1)

    remote = PNCounter.merge(PNCounter.new(), PNCounter.delta(source))
    assert {remote.pos, remote.neg, PNCounter.value(remote)} ==
      {source.pos, source.neg, 9}
    assert PNCounter.merge(remote, PNCounter.delta(source)) == remote

    source = PNCounter.reset_delta(source) |> PNCounter.increment(:a, 3)
    incoming = PNCounter.new() |> PNCounter.decrement(:other, 4)
    after_merge = PNCounter.merge(source, PNCounter.delta(incoming))
    assert PNCounter.value(PNCounter.merge(remote, PNCounter.delta(after_merge))) == 12
    assert PNCounter.delta(PNCounter.reset_delta(after_merge)) == nil
  end

  test "counter amounts are positive integers" do
    for amount <- [1.5, 0, -1] do
      assert_raise FunctionClauseError, fn -> PNCounter.increment(PNCounter.new(), :a, amount) end
      assert_raise FunctionClauseError, fn -> PNCounter.decrement(PNCounter.new(), :a, amount) end
    end
  end

  test "replacement add delta retires observed dots and later removal cannot resurrect them" do
    initial = AWSet.new() |> AWSet.add(:item, :a) |> AWSet.reset_delta()
    source = AWSet.add(initial, :item, :a)
    receiver = AWSet.merge(initial, AWSet.delta(source))
    assert receiver.elements == source.elements
    removed = source |> AWSet.reset_delta() |> AWSet.remove(:item)
    receiver = AWSet.merge(receiver, AWSet.delta(removed))
    refute AWSet.member?(receiver, :item)
    refute AWSet.member?(AWSet.merge(receiver, AWSet.delta(source)), :item)
  end

  test "set batches preserve additions, removals and concurrent add-wins across receive" do
    base = AWSet.new() |> AWSet.add(:x, :a) |> AWSet.reset_delta()
    source = base |> AWSet.remove(:x) |> AWSet.add(:y, :a) |> AWSet.add(:z, :a)
    concurrent = base |> AWSet.add(:x, :b)
    receiver = AWSet.merge(concurrent, AWSet.delta(source))
    assert Enum.sort(AWSet.value(receiver)) == [:x, :y, :z]
    assert receiver.elements == AWSet.merge(concurrent, source).elements
    joined = AWSet.merge(source, AWSet.delta(concurrent))
    assert AWSet.delta(joined) != nil
    assert AWSet.merge(concurrent, AWSet.delta(joined)).elements == joined.elements
    assert AWSet.delta(AWSet.reset_delta(joined)) == nil
  end

  test "next causal dot stays above sparse observations without filling holes" do
    context = CausalContext.new() |> CausalContext.add_dot(:a, 4)
    {{:a, 5}, context} = CausalContext.next_dot(context, :a)
    assert CausalContext.member?(context, :a, 4)
    assert CausalContext.member?(context, :a, 5)
    refute CausalContext.member?(context, :a, 3)
    {{:a, 6}, context} = CausalContext.next_dot(context, :a)
    context = Enum.reduce(1..3, context, fn counter, acc -> CausalContext.add_dot(acc, :a, counter) end)
    assert context.max_dots[:a] == 6
    assert MapSet.size(context.sparse_dots) == 0
  end
end
