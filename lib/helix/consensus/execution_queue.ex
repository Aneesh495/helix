defmodule Helix.Consensus.ExecutionQueue do
  @moduledoc """
  Background transaction linearization queue for Egalitarian Paxos.
  Ingests committed instances, resolves the distributed conflict dependency graph
  using Tarjan SCC and sequence number ordering, and dispatches linearizable batches.
  """

  use GenServer

  alias Helix.Core.Types
  alias Helix.Core.ConflictGraph

  defstruct [
    :subscriber,
    graph: nil,
    committed: %{},
    executed_ids: MapSet.new(),
    execution_order_rev: [],
    resolution_passes: 0,
    resolution_vertices: 0
  ]

  @type t :: %__MODULE__{
          subscriber: pid() | nil,
          graph: ConflictGraph.t(),
          committed: %{
            Types.instance_id() =>
              {Types.command(), non_neg_integer(), MapSet.t(Types.instance_id())}
          },
          executed_ids: MapSet.t(Types.instance_id()),
          execution_order_rev: [Types.instance_id()],
          resolution_passes: non_neg_integer(),
          resolution_vertices: non_neg_integer()
        }

  # Client API

  @doc """
  Starts the execution queue GenServer.
  """
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Enqueues a committed instance for dependency resolution and execution.
  """
  def enqueue_committed(queue, instance_id, command, seq, deps) do
    GenServer.cast(queue, {:enqueue_committed, instance_id, command, seq, deps})
  end

  @doc """
  Returns the chronological list of all executed instance IDs in strict order.
  """
  def get_execution_order(queue) do
    GenServer.call(queue, :get_execution_order)
  end

  @doc """
  Forces an immediate execution drainage pass.
  """
  def drain(queue) do
    GenServer.call(queue, :drain)
  end

  @doc "Returns actual whole-graph resolution passes and vertex visits."
  def get_resolution_stats(queue), do: GenServer.call(queue, :resolution_stats)

  # Server Callbacks

  @impl true
  def init(opts) do
    subscriber = Keyword.get(opts, :subscriber)

    state = %__MODULE__{
      subscriber: subscriber,
      graph: ConflictGraph.new(),
      committed: %{},
      executed_ids: MapSet.new(),
      execution_order_rev: []
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get_execution_order, _from, state) do
    {:reply, Enum.reverse(state.execution_order_rev), state}
  end

  def handle_call(:resolution_stats, _from, state) do
    {:reply, %{passes: state.resolution_passes, vertices: state.resolution_vertices}, state}
  end

  @impl true
  def handle_call(:drain, _from, state) do
    new_state = process_execution_graph(state)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_cast({:enqueue_committed, id, cmd, seq, deps}, state) do
    if MapSet.member?(state.executed_ids, id) or Map.has_key?(state.committed, id) do
      {:noreply, state}
    else
      {:noreply, accept_committed(state, id, cmd, seq, deps)}
    end
  end

  @impl true
  def handle_info({:enqueue_committed, id, cmd, seq, deps}, state) do
    handle_cast({:enqueue_committed, id, cmd, seq, deps}, state)
  end

  defp accept_committed(state, id, cmd, seq, deps) do
    # Filter out already executed dependencies
    pending_deps =
      Enum.reject(deps, fn dep_id ->
        MapSet.member?(state.executed_ids, dep_id)
      end)
      |> MapSet.new()

    new_committed = Map.put(state.committed, id, {cmd, seq, pending_deps})

    # Add to graph
    g =
      state.graph
      |> ConflictGraph.add_node(id, %{seq: seq, cmd: cmd})
      |> ConflictGraph.add_dependencies(id, pending_deps)

    updated_state = %{state | graph: g, committed: new_committed}
    # Previous arrivals have already reached a readiness fixed point. If
    # this newly committed member directly needs an uncommitted vertex,
    # no newly executable component can contain it. Nothing else gains a
    # committed dependency until it executes. Defer the global scan until
    # an arrival can actually make progress; explicit drain remains eager.
    if Enum.any?(pending_deps, fn dep -> dep !== id and not Map.has_key?(new_committed, dep) end) do
      updated_state
    else
      process_execution_graph(updated_state)
    end
  end

  defp process_execution_graph(state) do
    state = %{state | resolution_passes: state.resolution_passes + 1,
                       resolution_vertices: state.resolution_vertices + map_size(state.graph.nodes)}
    batches = ConflictGraph.resolve_execution_batches(state.graph)

    {executed_rev, remaining_graph, remaining_committed, updated_executed_set} =
      Enum.reduce(
        batches,
        {[], state.graph, state.committed, state.executed_ids},
        fn component, {exec_acc, g, committed_acc, executed_set} = acc ->
          members = MapSet.new(component)

          # All members must be committed; internal dependencies are satisfied
          # by the batch, but an unresolved external dependency blocks it all.
          ready =
            Enum.all?(component, fn id ->
              case Map.fetch(committed_acc, id) do
                {:ok, {_cmd, _seq, deps}} ->
                  Enum.all?(deps, fn dep_id ->
                    MapSet.member?(members, dep_id) or MapSet.member?(executed_set, dep_id)
                  end)

                :error ->
                  false
              end
            end)

          if ready do
            Enum.reduce(component, acc, fn id, {rev, graph, committed, executed} ->
              {cmd, _seq, _deps} = Map.fetch!(committed, id)

              if state.subscriber do
                send(state.subscriber, {:instance_executed, id, cmd})
              end

              {[id | rev], ConflictGraph.remove_node(graph, id), Map.delete(committed, id),
               MapSet.put(executed, id)}
            end)
          else
            {exec_acc, g, committed_acc, executed_set}
          end
        end
      )

    %{
      state
      | graph: remaining_graph,
        committed: remaining_committed,
        executed_ids: updated_executed_set,
        execution_order_rev: executed_rev ++ state.execution_order_rev
    }
  end
end
