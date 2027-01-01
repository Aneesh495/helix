defmodule Helix.Consensus.Recovery do
  @moduledoc """
  Conservative, side-effect-free selection from a fixed-membership PrepareOK quorum.

  This module does not send Prepare/Accept/Commit messages or establish
  authenticated, durable recovery. In particular, empty and preaccepted-only
  evidence requires a separate EPaxos recovery procedure.
  """

  alias Helix.Consensus.{Ballot, Quorum}

  @doc "Unscoped legacy replies cannot establish a valid recovery quorum."
  def decide_recovery_state(_replies, _cluster_size), do: {:error, :membership_required}

  @doc """
  Selects a candidate triple from exact-round PrepareOK responses.

  A distinct majority of configured replicas is required. Exact duplicate
  replies are counted once; contradictory and malformed replies fail closed.
  Returns a candidate :commit or :accept triple, not a committed decision.
  """
  def decide_recovery_state(replies, members, instance, round) do
    with :ok <- validate_context(members, instance, round),
         {:ok, votes} <- collect(replies, members, instance, round),
         true <- map_size(votes) >= Quorum.classic_size(length(members)) do
      choose(Map.values(votes))
    else
      false -> {:error, :insufficient_quorum}
      {:error, _} = error -> error
    end
  end

  defp member_id?(id), do: is_binary(id) or (is_integer(id) and id >= 0)

  defp instance?(members, {origin, seq}) when is_integer(seq) and seq >= 0,
    do: origin in members
  defp instance?(_, _), do: false

  defp ballot?(members, {epoch, counter, owner})
       when is_integer(epoch) and epoch >= 0 and is_integer(counter) and counter >= 0,
    do: owner in members
  defp ballot?(_, _), do: false

  defp validate_context(members, instance, round) when is_list(members) do
    if members != [] and Enum.all?(members, &member_id?/1) and
         length(members) == MapSet.size(MapSet.new(members)) and
         instance?(members, instance) and ballot?(members, round),
      do: :ok, else: {:error, :invalid_membership}
  end
  defp validate_context(_, _, _), do: {:error, :invalid_membership}

  defp collect(replies, members, instance, round) when is_list(replies) do
    Enum.reduce_while(replies, {:ok, %{}}, fn
      {:prepare_ok, from, id, ballot, status, voted, cmd, seq, deps}, {:ok, acc} ->
        if from in members and id === instance and ballot === round and
             valid_report?(status, voted, cmd, seq, deps, members, round) do
          report = %{status: status, voted: voted, cmd: cmd, seq: seq, deps: deps}
          case Map.fetch(acc, from) do
            :error -> {:cont, {:ok, Map.put(acc, from, report)}}
            {:ok, ^report} -> {:cont, {:ok, acc}}
            {:ok, _} -> {:halt, {:error, :conflicting_sender}}
          end
        else
          {:halt, {:error, :invalid_reply}}
        end
      _, _ -> {:halt, {:error, :invalid_reply}}
    end)
  end
  defp collect(_, _, _, _), do: {:error, :invalid_reply}

  defp valid_report?(:empty, nil, nil, 0, %MapSet{} = deps, _, _),
    do: MapSet.size(deps) == 0

  defp valid_report?(status, voted, cmd, seq, %MapSet{} = deps, members, round)
       when is_map(cmd) and is_integer(seq) and seq >= 0 do
    valid_deps = Enum.all?(deps, &instance?(members, &1))
    valid_deps and
      case status do
        s when s in [:committed, :executed] -> is_nil(voted)
        s when s in [:accepted, :preaccepted] ->
          ballot?(members, voted) and Ballot.dominates?(round, voted)
        _ -> false
      end
  end
  defp valid_report?(_, _, _, _, _, _, _), do: false

  defp triple(v), do: {v.cmd, v.seq, v.deps}

  defp consistent(votes, action, error) do
    [{cmd, seq, deps} | rest] = Enum.map(votes, &triple/1)
    if Enum.all?(rest, &(&1 === {cmd, seq, deps})),
      do: {action, cmd, seq, deps}, else: {:error, error}
  end

  defp choose(votes) do
    committed = Enum.filter(votes, &(&1.status in [:committed, :executed]))
    accepted = Enum.filter(votes, &(&1.status == :accepted))
    cond do
      committed != [] ->
        consistent(committed, :commit, :conflicting_committed)
      accepted != [] ->
        highest = Enum.reduce(accepted, fn v, best ->
          if Ballot.compare(v.voted, best.voted) == :gt, do: v, else: best
        end).voted
        # A later preaccept needs the still-unimplemented EPaxos intersection
        # reasoning; don't silently replace it with a classical-Paxos guess.
        if Enum.any?(votes, &(&1.status == :preaccepted and Ballot.compare(&1.voted, highest) == :gt)) do
          {:error, :requires_preaccept_recovery}
        else
          candidates = Enum.filter(accepted, &(&1.voted === highest))
          consistent(candidates, :accept, :conflicting_accepted)
        end
      true ->
        {:error, :requires_preaccept_recovery}
    end
  end
end
