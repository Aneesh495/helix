defmodule Helix.Consensus.ConflictDetector do
  @moduledoc """
  In-memory index for fast transaction dependency discovery and sequence number derivation.
  Maps keys to historical reader and writer instance IDs.
  """

  alias Helix.Core.Types

  defstruct key_writers: %{},
            key_readers: %{},
            instance_seqs: %{},
            footprints: %{}

  @type instance_id :: Types.instance_id()
  @type t :: %__MODULE__{
          key_writers: %{Types.key() => [instance_id()]},
          key_readers: %{Types.key() => [instance_id()]},
          instance_seqs: %{instance_id() => non_neg_integer()},
          footprints: %{instance_id() => {MapSet.t(Types.key()), MapSet.t(Types.key())}}
        }

  @doc """
  Initializes an empty conflict detector.
  """
  @spec new() :: t()
  def new do
    %__MODULE__{
      key_writers: %{},
      key_readers: %{},
      instance_seqs: %{},
      footprints: %{}
    }
  end

  @doc """
  Finds all conflicting instances for a proposed command, returning the dependency set
  and the minimum valid sequence number (1 + max(seq of conflicting instances)).
  """
  @spec find_conflicts(t(), Types.command(), instance_id()) ::
          {MapSet.t(instance_id()), non_neg_integer()}
  def find_conflicts(
        %__MODULE__{} = detector,
        %{read_keys: reads, write_keys: writes},
        current_id
      ) do
    # Conflicts for reads: any prior writer to this key
    read_conflicts =
      Enum.flat_map(reads, fn key ->
        Map.get(detector.key_writers, key, [])
      end)

    # Conflicts for writes: any prior reader or writer to this key
    write_conflicts =
      Enum.flat_map(writes, fn key ->
        writers = Map.get(detector.key_writers, key, [])
        readers = Map.get(detector.key_readers, key, [])
        writers ++ readers
      end)

    # Remove self and deduplicate into MapSet
    deps =
      (read_conflicts ++ write_conflicts)
      |> Enum.reject(&(&1 == current_id))
      |> MapSet.new()

    # Calculate sequence number: 1 + max(deps.seq)
    max_dep_seq =
      Enum.reduce(deps, 0, fn dep_id, max_s ->
        seq = Map.get(detector.instance_seqs, dep_id, 0)
        max(max_s, seq)
      end)

    {deps, max_dep_seq + 1}
  end

  @doc """
  Records or replaces one instance footprint. Repeated phase messages must
  not accumulate duplicates or retain keys from a superseded command.
  """
  @spec record(t(), instance_id(), Types.command() | nil, non_neg_integer()) :: t()
  def record(%__MODULE__{} = detector, id, nil, _seq), do: clear(detector, id)

  def record(%__MODULE__{} = detector, id, %{read_keys: reads, write_keys: writes}, seq) do
    read_set = MapSet.new(reads)
    write_set = MapSet.new(writes)
    footprint = {read_set, write_set}

    if Map.get(detector.footprints, id) == footprint do
      %{detector | instance_seqs: Map.put(detector.instance_seqs, id, seq)}
    else
      detector = clear(detector, id)

      %{
        detector
        | key_writers: add_keys(detector.key_writers, write_set, id),
          key_readers: add_keys(detector.key_readers, read_set, id),
          instance_seqs: Map.put(detector.instance_seqs, id, seq),
          footprints: Map.put(detector.footprints, id, footprint)
      }
    end
  end

  defp add_keys(index, keys, id) do
    Enum.reduce(keys, index, fn key, acc ->
      Map.update(acc, key, [id], &[id | &1])
    end)
  end

  defp remove_keys(index, keys, id) do
    Enum.reduce(keys, index, fn key, acc ->
      remaining = Enum.reject(Map.get(acc, key, []), &(&1 == id))
      if remaining == [], do: Map.delete(acc, key), else: Map.put(acc, key, remaining)
    end)
  end

  defp clear(detector, id) do
    case Map.pop(detector.footprints, id) do
      {nil, _} ->
        %{detector | instance_seqs: Map.delete(detector.instance_seqs, id)}

      {{reads, writes}, footprints} ->
        %{
          detector
          | key_writers: remove_keys(detector.key_writers, writes, id),
            key_readers: remove_keys(detector.key_readers, reads, id),
            instance_seqs: Map.delete(detector.instance_seqs, id),
            footprints: footprints
        }
    end
  end

  @doc """
  Removes an instance using the recorded footprint, not a potentially stale
  command argument. Other replicas' entries and empty-key cleanup are preserved.
  """
  @spec prune(t(), instance_id(), Types.command() | nil) :: t()
  def prune(%__MODULE__{} = detector, id, _command), do: clear(detector, id)
end
