defmodule Helix.Consensus.Replica do
  @moduledoc """
  Core Egalitarian Paxos (EPaxos) replica actor.
  Orchestrates decentralized leaderless consensus with 1-RTT fast path,
  classic 2-RTT slow path fallbacks, and recovery handling.
  """

  use GenServer

  alias Helix.Core.Types
  alias Helix.Consensus.Ballot
  alias Helix.Consensus.Instance
  alias Helix.Consensus.Quorum
  alias Helix.Consensus.ConflictDetector
  alias Helix.Consensus.Recovery

  defstruct [
    :replica_id,
    :peers,
    :peer_targets,
    :execution_queue,
    instance_counter: 1,
    instances: %{},
    promises: %{},
    recovery_queries: %{},
    conflict_detector: nil,
    ballot: nil,
    transport_fn: nil,
    rejected_phase_requests: 0,
    conflicting_commits: 0,
    last_conflict: nil
  ]

  @type t :: %__MODULE__{
          replica_id: Types.replica_id(),
          peers: [Types.replica_id()],
          peer_targets: %{Types.replica_id() => term()},
          execution_queue: pid() | atom() | nil,
          instance_counter: pos_integer(),
          instances: %{Types.instance_id() => Instance.t()},
          promises: %{Types.instance_id() => Ballot.t()},
          recovery_queries: map(),
          conflict_detector: ConflictDetector.t(),
          ballot: Ballot.t(),
          transport_fn: (term(), term() -> any()) | nil,
          rejected_phase_requests: non_neg_integer(),
          conflicting_commits: non_neg_integer(),
          last_conflict: map() | nil
        }

  # Client API

  @doc """
  Starts an EPaxos replica GenServer.
  """
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Proposes a new transactional command to this replica.
  Waits until the command achieves consensus (fast or slow path) and commits.
  """
  def propose(server, command, timeout \\ 5000) do
    GenServer.call(server, {:propose, command}, timeout)
  end

  @doc """
  Queries a fresh prepare quorum and returns only a candidate recovery triple.
  No Accept, Commit, or execution is initiated by this API.
  """
  def query_recovery(server, instance, ballot, timeout \\ 1000)
  def query_recovery(server, instance, ballot, timeout)
      when is_integer(timeout) and timeout > 0 and timeout <= 30_000 do
    GenServer.call(server, {:query_recovery, instance, ballot, timeout}, timeout + 1000)
  end
  def query_recovery(_, _, _, _), do: {:error, :invalid_recovery_request}

  @doc """
  Fetches an instance state by instance_id.
  """
  def get_instance(server, instance_id) do
    GenServer.call(server, {:get_instance, instance_id})
  end

  @doc """
  Delivers a consensus message to the replica.
  """
  def deliver_message(server, msg) do
    GenServer.cast(server, {:msg, msg})
  end

  @doc "Returns bounded local diagnostics for inconsistent learned decisions and rejected phase requests."
  def get_integrity_stats(server), do: GenServer.call(server, :integrity_stats)

  # Server Callbacks

  @impl true
  def init(opts) do
    replica_id = Keyword.get(opts, :replica_id, "node1")
    peers = Keyword.get(opts, :peers, [])
    exec_queue = Keyword.get(opts, :execution_queue, nil)
    transport_fn = Keyword.get(opts, :transport_fn, nil)

    with {:ok, ids, targets} <- peer_membership(peers, replica_id) do
      state = %__MODULE__{
      replica_id: replica_id,
      peers: ids,
      peer_targets: targets,
      execution_queue: exec_queue,
      instance_counter: 1,
      instances: %{},
      conflict_detector: ConflictDetector.new(),
      ballot: Ballot.initial(replica_id),
      transport_fn: transport_fn
    }

      {:ok, state}
    else
      :error -> {:stop, :invalid_peer_membership}
    end
  end

  @impl true
  def handle_call({:propose, command}, from, state) do
    # A recovered or promised local slot must not be reused by a new command.
    counter = next_free_instance(state, state.instance_counter)
    inst_id = {state.replica_id, counter}
    {deps, seq} = ConflictDetector.find_conflicts(state.conflict_detector, command, inst_id)

    # Record local conflict
    new_detector = ConflictDetector.record(state.conflict_detector, inst_id, command, seq)

    inst = Instance.new(inst_id, command, state.ballot, state.replica_id, from)
    inst = %{inst | seq: seq, deps: deps}

    cluster_size = length(state.peers) + 1

    if cluster_size == 1 do
      # Single-node cluster: commit immediately
      committed_inst = Instance.transition_to_committed(inst, seq, deps)
      notify_execution_queue(state.execution_queue, inst_id, command, seq, deps)
      GenServer.reply(from, {:ok, inst_id, :committed})

      new_instances = Map.put(state.instances, inst_id, committed_inst)

      {:noreply,
       %{
         state
         | instance_counter: counter + 1,
           instances: new_instances,
           conflict_detector: new_detector
       }}
    else
      # Multi-node cluster: initiate PreAccept fast-path broadcast
      new_instances = Map.put(state.instances, inst_id, inst)

      preaccept_msg = {:preaccept, state.replica_id, inst_id, state.ballot, command, seq, deps}
      broadcast_to_peers(state, preaccept_msg)

      # Record self as having voted for fast path
      self_reply = %{from: state.replica_id, seq: seq, deps: deps}
      updated_inst = Instance.record_preaccept_reply(inst, self_reply)
      final_instances = Map.put(new_instances, inst_id, updated_inst)

      {:noreply,
       %{
         state
         | instance_counter: counter + 1,
           instances: final_instances,
           conflict_detector: new_detector
       }}
    end
  end

  def handle_call({:query_recovery, id, ballot, timeout}, from, state) do
    promised = promised_ballot(state, id, Map.get(state.instances, id))
    cond do
      not valid_ballot?(state, ballot) or elem(ballot, 2) !== state.replica_id or
          not valid_instance?(state, id) or not is_integer(timeout) or timeout <= 0 or timeout > 30_000 ->
        {:reply, {:error, :invalid_recovery_request}, state}
      Map.has_key?(state.recovery_queries, id) ->
        {:reply, {:error, :query_in_progress}, state}
      map_size(state.recovery_queries) >= 128 ->
        {:reply, {:error, :too_many_queries}, state}
      promised != nil and Ballot.compare(ballot, promised) != :gt ->
        {:reply, {:error, {:stale_ballot, promised}}, state}
      true ->
        {reply, state} = record_prepare(state, id, ballot)
        token = make_ref()
        timer = Process.send_after(self(), {:recovery_timeout, id, token}, timeout)
        query = %{ballot: ballot, from: from, token: token, timer: timer,
          replies: %{state.replica_id => reply}}
        state = %{state | recovery_queries: Map.put(state.recovery_queries, id, query)}
        broadcast_to_peers(state, {:prepare, state.replica_id, id, ballot})
        {:noreply, evaluate_query(state, id, query)}
    end
  end

  @impl true
  def handle_call({:get_instance, instance_id}, _from, state) do
    {:reply, Map.get(state.instances, instance_id), state}
  end

  def handle_call(:integrity_stats, _from, state) do
    {:reply, %{rejected_phase_requests: state.rejected_phase_requests,
      conflicting_commits: state.conflicting_commits, last_conflict: state.last_conflict}, state}
  end

  @impl true
  def handle_cast({:msg, msg}, state) do
    handle_consensus_message(msg, state)
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    handle_consensus_message(msg, state)
  end

  def handle_info({:recovery_timeout, id, token}, state) do
    case Map.get(state.recovery_queries, id) do
      %{token: ^token} = query ->
        {:noreply, finish_query(state, id, query, {:error, {:prepare_timeout, map_size(query.replies)}})}
      _ -> {:noreply, state}
    end
  end

  # Consensus Protocol Message Dispatcher

  defp handle_consensus_message({:prepare, from, inst_id, ballot}, state) do
    inst = Map.get(state.instances, inst_id)
    promised = promised_ballot(state, inst_id, inst)

    cond do
      not valid_phase_sender?(state, from, ballot, inst_id) ->
        {:noreply, %{state | rejected_phase_requests: state.rejected_phase_requests + 1}}

      promised != nil and Ballot.compare(ballot, promised) == :lt ->
        send_to_peer(state, from, {:prepare_reject, state.replica_id, inst_id, promised})
        {:noreply, state}

      true ->
        {reply, state} = record_prepare(state, inst_id, ballot)
        send_to_peer(state, from, reply)
        {:noreply, fence_query_if_obsolete(state, inst_id)}
    end
  end

  defp handle_consensus_message({:prepare_ok, from, id, ballot, _, _, _, _, _} = reply, state) do
    case Map.get(state.recovery_queries, id) do
      %{ballot: ^ballot} = query when from != state.replica_id ->
        if from in state.peers do
          case Map.fetch(query.replies, from) do
            {:ok, ^reply} -> {:noreply, state}
            {:ok, _} -> {:noreply, finish_query(state, id, query, {:error, :conflicting_sender})}
            :error ->
              updated = %{query | replies: Map.put(query.replies, from, reply)}
              state = %{state | recovery_queries: Map.put(state.recovery_queries, id, updated)}
              {:noreply, evaluate_query(state, id, updated)}
          end
        else
          {:noreply, state}
        end
      _ -> {:noreply, state}
    end
  end

  defp handle_consensus_message({:prepare_reject, from, id, higher}, state) do
    case Map.get(state.recovery_queries, id) do
      nil -> {:noreply, state}
      query ->
        if from in state.peers and valid_ballot?(state, higher) and Ballot.compare(higher, query.ballot) == :gt do
          state = %{state | promises: Map.put(state.promises, id, higher)}
          {:noreply, finish_query(state, id, query, {:error, {:fenced, higher}})}
        else
          {:noreply, state}
        end
    end
  end

  defp handle_consensus_message({:preaccept, from, inst_id, ballot, cmd, seq, deps}, state) do
    local_inst = Map.get(state.instances, inst_id)
    promised = promised_ballot(state, inst_id, local_inst)

    cond do
      not valid_phase_sender?(state, from, ballot, inst_id) ->
        {:noreply, %{state | rejected_phase_requests: state.rejected_phase_requests + 1}}

      promised != nil and Ballot.compare(ballot, promised) == :lt ->
        send_to_peer(state, from, {:preaccept_reject, state.replica_id, inst_id, promised})
        {:noreply, state}

      local_inst != nil and local_inst.ballot == ballot and
          local_inst.status == :preaccepted and local_inst.leader == from and
          local_inst.command == cmd and is_nil(local_inst.caller) ->
        # The first vote for this ballot is stable, even if the conflict index
        # has changed since the original request.
        send_to_peer(state, from, {:preaccept_ok, state.replica_id, inst_id, ballot,
          local_inst.seq, local_inst.deps})
        {:noreply, state}

      local_inst == nil or
          (local_inst.status == :preaccepted and
             Ballot.compare(ballot, local_inst.ballot) == :gt) ->
        # Peer calculates its local conflicts
        {local_deps, local_seq} =
          ConflictDetector.find_conflicts(state.conflict_detector, cmd, inst_id)

        merged_deps = MapSet.union(deps, local_deps)
        merged_seq = max(seq, local_seq)

        new_detector = ConflictDetector.record(state.conflict_detector, inst_id, cmd, merged_seq)

        inst =
          case local_inst do
            nil -> Instance.new(inst_id, cmd, ballot, from)
            existing -> follow_phase(existing, from, ballot, cmd)
          end

        inst = %{inst | seq: merged_seq, deps: merged_deps, status: :preaccepted}
        new_instances = Map.put(state.instances, inst_id, inst)

        # Send PreAcceptOK back to coordinator
        reply_msg = {:preaccept_ok, state.replica_id, inst_id, ballot, merged_seq, merged_deps}
        send_to_peer(state, from, reply_msg)

        {:noreply, %{state | instances: new_instances, conflict_detector: new_detector}}
      true ->
        # Ballot rejection
        reject_msg = {:preaccept_reject, state.replica_id, inst_id, promised}
        send_to_peer(state, from, reject_msg)
        {:noreply, state}
    end
  end

  defp handle_consensus_message({:preaccept_ok, from, inst_id, ballot, seq, deps}, state) do
    case {Map.get(state.instances, inst_id), from in state.peers} do
      {%Instance{status: :preaccepted, ballot: ^ballot, leader: leader, caller: caller} = inst, true}
      when leader == state.replica_id and not is_nil(caller) ->
        reply_record = %{from: from, seq: seq, deps: deps}
        updated_inst = Instance.record_preaccept_reply(inst, reply_record)

        cluster_size = length(state.peers) + 1
        fast_q_size = Quorum.fast_size(cluster_size)

        if length(updated_inst.preaccept_replies) >= fast_q_size do
          # Check if all replies agree on initial sequence and dependencies
          if Quorum.fast_path_agreed?(updated_inst.preaccept_replies, inst.seq, inst.deps) do
            # FAST PATH SUCCESS (1 RTT)
            committed_inst = Instance.transition_to_committed(updated_inst, inst.seq, inst.deps)
            commit_msg = {:commit, state.replica_id, inst_id, inst.command, inst.seq, inst.deps}
            broadcast_to_peers(state, commit_msg)

            notify_execution_queue(
              state.execution_queue,
              inst_id,
              inst.command,
              inst.seq,
              inst.deps
            )

            if inst.caller, do: GenServer.reply(inst.caller, {:ok, inst_id, :committed})

            new_instances = Map.put(state.instances, inst_id, %{committed_inst | caller: nil})
            {:noreply, %{state | instances: new_instances}}
          else
            # SLOW PATH FALLBACK (2 RTT)
            final_seq =
              Enum.reduce(updated_inst.preaccept_replies, inst.seq, fn r, acc ->
                max(acc, r.seq)
              end)

            final_deps =
              Enum.reduce(updated_inst.preaccept_replies, inst.deps, fn r, acc ->
                MapSet.union(acc, r.deps)
              end)

            accepted_inst = Instance.transition_to_accepted(updated_inst, final_seq, final_deps)
            # Record self accept
            accepted_inst = Instance.record_accept_reply(accepted_inst, state.replica_id)

            accept_msg =
              {:accept, state.replica_id, inst_id, inst.ballot, inst.command, final_seq,
               final_deps}

            broadcast_to_peers(state, accept_msg)

            new_instances = Map.put(state.instances, inst_id, accepted_inst)
            {:noreply, %{state | instances: new_instances}}
          end
        else
          new_instances = Map.put(state.instances, inst_id, updated_inst)
          {:noreply, %{state | instances: new_instances}}
        end

      _other ->
        {:noreply, state}
    end
  end

  defp handle_consensus_message({:accept, from, inst_id, ballot, cmd, seq, deps}, state) do
    local_inst = Map.get(state.instances, inst_id)
    promised = promised_ballot(state, inst_id, local_inst)

    cond do
      not valid_phase_sender?(state, from, ballot, inst_id) ->
        {:noreply, %{state | rejected_phase_requests: state.rejected_phase_requests + 1}}

      promised != nil and Ballot.compare(ballot, promised) == :lt ->
        send_to_peer(state, from, {:accept_reject, state.replica_id, inst_id, promised})
        {:noreply, state}

      local_inst != nil and local_inst.ballot == ballot and
          local_inst.status == :accepted and local_inst.leader == from and
          local_inst.command == cmd and local_inst.seq == seq and
          local_inst.deps == deps and is_nil(local_inst.caller) ->
        send_to_peer(state, from, {:accept_ok, state.replica_id, inst_id, ballot})
        {:noreply, state}

      local_inst == nil or
          (local_inst.status not in [:committed, :executed] and
             (Ballot.compare(ballot, local_inst.ballot) == :gt or
                (local_inst.ballot == ballot and local_inst.status == :preaccepted and
                   local_inst.leader == from and local_inst.command == cmd and
                   is_nil(local_inst.caller)))) ->
        new_detector = ConflictDetector.record(state.conflict_detector, inst_id, cmd, seq)

        inst =
          case local_inst do
            nil -> Instance.new(inst_id, cmd, ballot, from)
            existing -> follow_phase(existing, from, ballot, cmd)
          end

        accepted_inst = Instance.transition_to_accepted(inst, seq, deps)
        new_instances = Map.put(state.instances, inst_id, accepted_inst)

        send_to_peer(state, from, {:accept_ok, state.replica_id, inst_id, ballot})
        {:noreply, %{state | instances: new_instances, conflict_detector: new_detector}}
      true ->
        send_to_peer(state, from, {:accept_reject, state.replica_id, inst_id, promised})
        {:noreply, state}
    end
  end

  defp handle_consensus_message({:accept_ok, from, inst_id, ballot}, state) do
    case {Map.get(state.instances, inst_id), from in state.peers} do
      {%Instance{status: :accepted, ballot: ^ballot, leader: leader, caller: caller} = inst, true}
      when leader == state.replica_id and not is_nil(caller) ->
        updated_inst = Instance.record_accept_reply(inst, from)
        cluster_size = length(state.peers) + 1
        classic_q_size = Quorum.classic_size(cluster_size)

        if MapSet.size(updated_inst.accept_replies) >= classic_q_size do
          # SLOW PATH COMMIT (Majority accepted)
          committed_inst = Instance.transition_to_committed(updated_inst, inst.seq, inst.deps)
          commit_msg = {:commit, state.replica_id, inst_id, inst.command, inst.seq, inst.deps}
          broadcast_to_peers(state, commit_msg)

          notify_execution_queue(
            state.execution_queue,
            inst_id,
            inst.command,
            inst.seq,
            inst.deps
          )

          if inst.caller, do: GenServer.reply(inst.caller, {:ok, inst_id, :committed})

          new_instances = Map.put(state.instances, inst_id, %{committed_inst | caller: nil})
          {:noreply, %{state | instances: new_instances}}
        else
          new_instances = Map.put(state.instances, inst_id, updated_inst)
          {:noreply, %{state | instances: new_instances}}
        end

      _other ->
        {:noreply, state}
    end
  end

  defp handle_consensus_message({kind, from, inst_id, higher}, state)
       when kind in [:preaccept_reject, :accept_reject] and
              is_tuple(higher) and tuple_size(higher) == 3 and
              is_integer(elem(higher, 0)) and elem(higher, 0) >= 0 and
              is_integer(elem(higher, 1)) and elem(higher, 1) >= 0 do
    case {Map.get(state.instances, inst_id), from in state.peers} do
      {%Instance{leader: leader, caller: caller} = inst, true}
      when leader == state.replica_id and not is_nil(caller) ->
        phase_matches = (kind == :preaccept_reject and inst.status == :preaccepted) or
          (kind == :accept_reject and inst.status == :accepted)

        if phase_matches and elem(higher, 2) in [state.replica_id | state.peers] and
             Ballot.compare(higher, inst.ballot) == :gt do
          GenServer.reply(caller, {:error, {:outcome_unknown, inst_id}})
          # A rejection does not prove that no peer committed the value.
          fenced = %{inst | caller: nil,
            preaccept_replies: [], accept_replies: MapSet.new()}
          {:noreply, %{state | instances: Map.put(state.instances, inst_id, fenced),
            promises: Map.put(state.promises, inst_id, higher)}}
        else
          {:noreply, state}
        end
      _ ->
        {:noreply, state}
    end
  end

  defp handle_consensus_message({:commit, from, inst_id, cmd, seq, deps}, state) do
    local_inst = Map.get(state.instances, inst_id)

    # Learn only from configured peers, using the same fixed membership as
    # vote replies. This is an identity check, not transport authentication.
    # An already finalized command is immutable and never enqueued twice.
    cond do
      from not in state.peers or not valid_instance?(state, inst_id) ->
        {:noreply, state}

      local_inst != nil and local_inst.status in [:committed, :executed] ->
        if local_inst.command === cmd and local_inst.seq === seq and local_inst.deps === deps do
          {:noreply, state}
        else
          # Retain the first finalized triple and surface the contradiction.
          # No payload is overwritten, dispatched or retained in diagnostics.
          {:noreply, %{state | conflicting_commits: state.conflicting_commits + 1,
            last_conflict: %{sender: from, instance_id: inst_id}}}
        end

      true ->
      new_detector = ConflictDetector.record(state.conflict_detector, inst_id, cmd, seq)

      inst =
        case local_inst do
          nil -> Instance.new(inst_id, cmd, state.ballot, elem(inst_id, 0))
          existing -> %{existing | command: cmd}
        end

      committed_inst = Instance.transition_to_committed(%{inst | caller: nil}, seq, deps)
      new_instances = Map.put(state.instances, inst_id, committed_inst)

      notify_execution_queue(state.execution_queue, inst_id, cmd, seq, deps)

      # A locally submitted command may finish via a learned decision instead
      # of our vote path. Never acknowledge a different learned command as ours.
      if local_inst != nil and local_inst.caller != nil do
        result =
          if local_inst.command == cmd,
            do: {:ok, inst_id, :committed},
            else: {:error, {:outcome_unknown, inst_id}}

        GenServer.reply(local_inst.caller, result)
      end

      {:noreply, %{state | instances: new_instances, conflict_detector: new_detector}}
    end
  end

  defp handle_consensus_message(_msg, state) do
    {:noreply, state}
  end

  # Helper Functions

  # Promise only: never turn a prepare into a vote or a learned decision.
  defp record_prepare(state, inst_id, ballot) do
    inst = Map.get(state.instances, inst_id)
    {status, voted, cmd, seq, deps} =
      case inst do
        nil -> {:empty, nil, nil, 0, MapSet.new()}
        %Instance{status: status} when status in [:committed, :executed] ->
          # The legacy commit message carries no decision ballot.
          {status, nil, inst.command, inst.seq, inst.deps}
        _ -> {inst.status, inst.ballot, inst.command, inst.seq, inst.deps}
      end

    instances =
      if inst != nil and inst.caller != nil and Ballot.compare(ballot, inst.ballot) == :gt do
        GenServer.reply(inst.caller, {:error, {:outcome_unknown, inst_id}})
        fenced = %{inst | caller: nil, preaccept_replies: [], accept_replies: MapSet.new()}
        Map.put(state.instances, inst_id, fenced)
      else
        state.instances
      end

    reply = {:prepare_ok, state.replica_id, inst_id, ballot, status, voted, cmd, seq, deps}
    {reply, %{state | instances: instances, promises: Map.put(state.promises, inst_id, ballot)}}
  end


  defp finish_query(state, id, query, result) do
    Process.cancel_timer(query.timer)
    GenServer.reply(query.from, result)
    %{state | recovery_queries: Map.delete(state.recovery_queries, id)}
  end

  defp fence_query_if_obsolete(state, id) do
    case Map.get(state.recovery_queries, id) do
      nil -> state
      query ->
        current = promised_ballot(state, id, Map.get(state.instances, id))
        if current != nil and Ballot.compare(current, query.ballot) == :gt,
          do: finish_query(state, id, query, {:error, {:fenced, current}}), else: state
    end
  end

  defp evaluate_query(state, id, query) do
    state = fence_query_if_obsolete(state, id)
    if Map.has_key?(state.recovery_queries, id), do: evaluate_current_query(state, id, query), else: state
  end

  defp evaluate_current_query(state, id, query) do
    members = [state.replica_id | state.peers]
    result = Recovery.decide_recovery_state(Map.values(query.replies), members, id, query.ballot)
    case result do
      {:error, :insufficient_quorum} -> state
      {:error, :requires_preaccept_recovery} when map_size(query.replies) < length(members) -> state
      {action, _, _, _} when action in [:accept, :commit] ->
        finish_query(state, id, query, {:ok, result})
      error -> finish_query(state, id, query, error)
    end
  end

  defp valid_ballot?(state, {epoch, counter, owner})
       when is_integer(epoch) and epoch >= 0 and is_integer(counter) and counter >= 0,
    do: owner in [state.replica_id | state.peers]
  defp valid_ballot?(_, _), do: false

  defp promised_ballot(state, id, inst) do
    saved = Map.get(state.promises, id)
    cond do
      inst == nil -> saved
      saved == nil -> inst.ballot
      Ballot.dominates?(saved, inst.ballot) -> saved
      true -> inst.ballot
    end
  end

  defp next_free_instance(state, counter) do
    id = {state.replica_id, counter}
    if Map.has_key?(state.instances, id) or Map.has_key?(state.promises, id),
      do: next_free_instance(state, counter + 1), else: counter
  end

  defp valid_instance?(state, {origin, sequence}) when is_integer(sequence) and sequence >= 0,
    do: member_id?(origin) and origin in [state.replica_id | state.peers]

  defp valid_instance?(_state, _id), do: false

  # A transport target is not a voting identity. Named IDs keep the legacy
  # route; PID transport targets require an explicit ID association.
  defp member_id?(id), do: is_binary(id) or (is_integer(id) and id >= 0)

  # Identity and structural validation only: a real network must separately
  # authenticate the sender. The ballot owner is the coordinator for this
  # request, while recovery may operate on another member's instance.
  defp valid_phase_sender?(state, from, {epoch, counter, owner}, {origin, sequence})
       when is_integer(epoch) and epoch >= 0 and is_integer(counter) and counter >= 0 and
              is_integer(sequence) and sequence >= 0 do
    member_id?(from) and from in state.peers and owner === from and
      member_id?(origin) and origin in [state.replica_id | state.peers]
  end

  defp valid_phase_sender?(_state, _from, _ballot, _instance), do: false

  defp peer_membership(peers, replica_id) when is_list(peers) do
    if member_id?(replica_id) do
      result = Enum.reduce_while(peers, {[], %{}}, fn peer, {ids, targets} ->
        {id, target} =
          case peer do
            {id, pid} when is_pid(pid) -> {id, pid}
            id -> {id, id}
          end

        if member_id?(id) and id != replica_id and not Map.has_key?(targets, id) and
             not Enum.member?(Map.values(targets), target) do
          {:cont, {[id | ids], Map.put(targets, id, target)}}
        else
          {:halt, :error}
        end
      end)
      case result do
        {ids, targets} -> {:ok, Enum.reverse(ids), targets}
        :error -> :error
      end
    else
      :error
    end
  end

  defp peer_membership(_, _), do: :error

  defp follow_phase(inst, from, ballot, cmd) do
    if inst.caller do
      GenServer.reply(inst.caller, {:error, {:outcome_unknown, inst.id}})
    end
    %{inst | leader: from, ballot: ballot, command: cmd, caller: nil,
      preaccept_replies: [], accept_replies: MapSet.new()}
  end

  defp broadcast_to_peers(state, msg) do
    Enum.each(state.peers, fn peer ->
      send_to_peer(state, peer, msg)
    end)
  end

  defp send_to_peer(state, peer, msg) do
    peer = Map.get(state.peer_targets, peer, peer)
    if state.transport_fn do
      state.transport_fn.(peer, msg)
    else
      cond do
        is_pid(peer) ->
          send(peer, {:msg, msg})

        is_atom(peer) or is_binary(peer) ->
          case Process.whereis(peer_to_atom(peer)) do
            pid when is_pid(pid) -> send(pid, {:msg, msg})
            nil -> :ok
          end

        true ->
          :ok
      end
    end
  end

  defp peer_to_atom(peer) when is_atom(peer), do: peer
  defp peer_to_atom(peer) when is_binary(peer), do: String.to_atom(peer)

  defp notify_execution_queue(nil, _id, _cmd, _seq, _deps), do: :ok

  defp notify_execution_queue(queue, id, cmd, seq, deps) do
    if is_pid(queue) do
      send(queue, {:enqueue_committed, id, cmd, seq, deps})
    else
      case Process.whereis(queue) do
        pid when is_pid(pid) -> send(pid, {:enqueue_committed, id, cmd, seq, deps})
        nil -> :ok
      end
    end
  end
end
