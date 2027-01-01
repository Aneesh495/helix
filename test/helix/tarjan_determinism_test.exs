defmodule Helix.TarjanDeterminismTest do
  use ExUnit.Case, async: true

  alias Helix.Core.{ConflictGraph, TarjanSCC}

  defp reachable(graph, node, seen \\ MapSet.new()) do
    if MapSet.member?(seen, node) do
      seen
    else
      Enum.reduce(Map.get(graph, node, []), MapSet.put(seen, node), fn child, found ->
        reachable(graph, child, found)
      end)
    end
  end

  defp check_against_oracle(graph) do
    nodes = Enum.reduce(graph, MapSet.new(Map.keys(graph)), fn {_, deps}, found ->
      Enum.reduce(deps, found, &MapSet.put(&2, &1))
    end)

    components = TarjanSCC.scc(graph)
    actual = MapSet.new(Enum.map(components, &MapSet.new/1))
    expected = MapSet.new(Enum.map(nodes, fn v ->
      reached = reachable(graph, v)
      MapSet.new(Enum.filter(reached, &MapSet.member?(reachable(graph, &1), v)))
    end))
    assert actual == expected
    assert Enum.sum(Enum.map(components, &length/1)) == MapSet.size(nodes)

    positions =
      components
      |> Enum.with_index()
      |> Enum.flat_map(fn {members, index} -> Enum.map(members, &{&1, index}) end)
      |> Map.new()

    Enum.each(graph, fn {v, deps} ->
      Enum.each(deps, fn w -> assert Map.fetch!(positions, w) <= Map.fetch!(positions, v) end)
    end)
  end

  test "term identities remain atomic, including list and numeric keys" do
    graph = %{:root => [[:x, :y], 1], 1 => [1.0], 1.0 => [1]}
    check_against_oracle(graph)

    cg =
      ConflictGraph.new()
      |> ConflictGraph.add_edge(:root, [:x, :y])
      |> ConflictGraph.add_edge(1, 1.0)
      |> ConflictGraph.add_edge(1.0, 1)

    assert MapSet.new(ConflictGraph.resolve_execution_order(cg)) ==
             MapSet.new([:root, [:x, :y], 1, 1.0])
    assert Enum.any?(ConflictGraph.resolve_execution_batches(cg), &(MapSet.new(&1) == MapSet.new([1, 1.0])))
  end

  test "dependency order is invariant to successor permutations" do
    a = %{a: [:c, :b], b: [], c: []}
    b = %{a: [:b, :c], b: [], c: []}
    assert TarjanSCC.scc(a) == TarjanSCC.scc(b)
    assert TarjanSCC.scc(a) == [[:b], [:c], [:a]]
  end

  test "independent mutual reachability and ordering on deterministic small graphs" do
    for seed <- 0..31 do
      graph =
        Map.new(0..8, fn i ->
          {i, Enum.filter(0..9, fn j -> rem(i * 19 + j * 11 + seed * (i + 3), 17) < 4 end)}
        end)

      check_against_oracle(graph)
      reversed = Map.new(graph, fn {k, values} -> {k, Enum.reverse(values)} end)
      assert TarjanSCC.scc(graph) == TarjanSCC.scc(reversed)
    end
  end

  test "long native dependency chains and rings retain exact memberships" do
    n = 12_000
    chain = Map.new(1..n, fn i -> {i, if(i == n, do: [], else: [i+1])} end)
    ring = Map.put(chain, n, [1])
    {chain_us, order} = :timer.tc(fn -> TarjanSCC.scc(chain) end)
    {ring_us, components} = :timer.tc(fn -> TarjanSCC.scc(ring) end)
    assert order == Enum.map(n..1//-1, &[&1])
    assert [members] = components
    assert MapSet.new(members) == MapSet.new(1..n)
    assert length(members) == n
    IO.puts("native SCC #{n} nodes: chain #{chain_us} us, ring #{ring_us} us")
  end
end
