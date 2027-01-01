defmodule Helix.Core.TarjanSCC do
  @moduledoc """
  Tarjan's strongly connected components for EPaxos dependency graphs.
  The graph traversal visits each vertex and edge once. Canonical root and
  successor ordering adds sorting work, and BEAM maps supply the visited
  and lowlink indexes. Dependencies appear before their consumers.
  """

  @type node_id :: term()
  @type adjacency_map :: %{node_id() => [node_id()]}
  @type component :: [node_id()]

  defmodule State do
    @moduledoc false
    defstruct index: 0,
              stack: [],
              on_stack: MapSet.new(),
              indices: %{},
              lowlinks: %{},
              sccs: []
  end

  @doc """
  Computes maximal strongly connected components in canonical
  dependency-first order. Successor-only vertices are visited directly;
  a list-valued identifier is one vertex, not an adjacency sublist.
  """
  @spec scc(adjacency_map()) :: [component()]
  def scc(adj_map) when is_map(adj_map) do
    state =
      adj_map
      |> Map.keys()
      |> canonical_sort()
      |> Enum.reduce(%State{}, fn node, s ->
        if Map.has_key?(s.indices, node) do
          s
        else
          enter(node, adj_map, s, [])
        end
      end)

    Enum.reverse(state.sccs)
  end

  # BEAM term ordering treats numerically equivalent integers and floats
  # as equal for comparison although map keys distinguish them. Break
  # these rare ties by deterministic term encoding, not insertion order.
  @doc false
  def canonical_sort(nodes) do
    Enum.sort(nodes, fn a, b ->
      cond do
        a === b -> true
        a < b -> true
        a > b -> false
        true -> :erlang.term_to_binary(a, [:deterministic]) <=
                  :erlang.term_to_binary(b, [:deterministic])
      end
    end)
  end

  defp enter(v, adj, %State{} = state, frames) do
    idx = state.index

    state = %State{
      state
      | index: idx + 1,
        indices: Map.put(state.indices, v, idx),
        lowlinks: Map.put(state.lowlinks, v, idx),
        stack: [v | state.stack],
        on_stack: MapSet.put(state.on_stack, v)
    }

    walk([{v, canonical_sort(Map.get(adj, v, []))} | frames], adj, state)
  end

  # Each explicit DFS frame holds its vertex and unvisited successor tail.
  # The component stack remains distinct: a finished frame can stay on
  # that stack until the root of its maximal component finishes.
  defp walk([], _adj, state), do: state

  defp walk([{v, [w | rest]} | parents], adj, state) do
    frames = [{v, rest} | parents]

    cond do
      not Map.has_key?(state.indices, w) ->
        enter(w, adj, state, frames)

      MapSet.member?(state.on_stack, w) ->
        low = min(Map.fetch!(state.lowlinks, v), Map.fetch!(state.indices, w))
        walk(frames, adj, %{state | lowlinks: Map.put(state.lowlinks, v, low)})

      true ->
        walk(frames, adj, state)
    end
  end

  defp walk([{v, []} | parents], adj, state) do
    state =
      if Map.fetch!(state.lowlinks, v) == Map.fetch!(state.indices, v) do
        {members, stack, on_stack} = pop_until(v, state.stack, state.on_stack, [])
        %{state | stack: stack, on_stack: on_stack, sccs: [members | state.sccs]}
      else
        state
      end

    case parents do
      [{parent, _} | _] ->
        # Return from a DFS tree edge, not an arbitrary edge to an
        # already indexed vertex. Only the tree return propagates lowlink.
        low = min(Map.fetch!(state.lowlinks, parent), Map.fetch!(state.lowlinks, v))
        walk(parents, adj, %{state | lowlinks: Map.put(state.lowlinks, parent, low)})

      [] ->
        state
    end
  end

  defp pop_until(target, [top | rest], on_stack, acc) do
    new_on_stack = MapSet.delete(on_stack, top)
    new_acc = [top | acc]

    if top === target do
      {new_acc, rest, new_on_stack}
    else
      pop_until(target, rest, new_on_stack, new_acc)
    end
  end
end
