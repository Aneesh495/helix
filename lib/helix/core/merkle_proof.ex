defmodule Helix.Core.MerkleProof do
  @moduledoc """
  Cryptographic inclusion and non-inclusion proof generation and verification
  for the Helix Sparse Merkle Tree.
  Supports both empty-slot non-membership and conflicting-leaf exclusion proofs.
  """

  alias Helix.Core.SparseMerkleTree, as: SMT

  defstruct [
    :key,
    :value,
    :key_path,
    :value_hash,
    :root_hash,
    :siblings,
    :conflicting_path,
    :conflicting_val_hash,
    non_membership: false
  ]

  @type t :: %__MODULE__{
          key: binary(),
          value: term() | nil,
          key_path: binary(),
          value_hash: binary() | nil,
          root_hash: binary(),
          siblings: list({:left | :right, binary()}),
          conflicting_path: binary() | nil,
          conflicting_val_hash: binary() | nil,
          non_membership: boolean()
        }

  @doc """
  Generates a Merkle audit proof for a given key in the SMT.
  """
  @spec generate(SMT.t(), binary()) :: t()
  def generate(%SMT{} = tree, key) when is_binary(key) do
    key_path = SMT.hash_key(key)
    lookup = SMT.get(tree, key)

    {value, val_hash, non_member} =
      case lookup do
        {:ok, val} -> {val, SMT.hash_value(val), false}
        :not_found -> {nil, nil, true}
      end

    {siblings, conflict_info} = collect_proof_path(tree.root, key_path, 0)

    {conf_path, conf_val_hash} =
      case conflict_info do
        {:conflict, cp, cvh} -> {cp, cvh}
        _ -> {nil, nil}
      end

    %__MODULE__{
      key: key,
      value: value,
      key_path: key_path,
      value_hash: val_hash,
      root_hash: tree.root_hash,
      siblings: siblings,
      conflicting_path: conf_path,
      conflicting_val_hash: conf_val_hash,
      non_membership: non_member
    }
  end

  @doc """
  Verifies a Merkle proof against a trusted root hash.
  """
  @spec verify(t(), binary()) :: {:ok, binary()} | {:error, atom()}
  def verify(%__MODULE__{} = proof, expected_root_hash) do
    with true <- hash?(expected_root_hash) and hash?(proof.root_hash),
         true <- is_binary(proof.key) and hash?(proof.key_path),
         true <- SMT.hash_key(proof.key) == proof.key_path,
         {:ok, depth} <- validate_siblings(proof.siblings, proof.key_path, 0),
         {:ok, start_hash} <- claim_hash(proof, depth) do
      computed_root =
        proof.siblings
        |> Enum.reverse()
        |> Enum.reduce(start_hash, fn
          {:right, sibling_hash}, current_hash ->
            :crypto.hash(:sha256, <<2::8>> <> current_hash <> sibling_hash)

          {:left, sibling_hash}, current_hash ->
            :crypto.hash(:sha256, <<2::8>> <> sibling_hash <> current_hash)
        end)

      if computed_root == expected_root_hash and proof.root_hash == expected_root_hash do
        {:ok, computed_root}
      else
        {:error, :root_hash_mismatch}
      end
    else
      false -> {:error, :invalid_proof}
      {:error, _reason} = error -> error
    end
  end

  def verify(_proof, _expected_root_hash), do: {:error, :invalid_proof}

  defp hash?(hash), do: is_binary(hash) and byte_size(hash) == 32

  defp validate_siblings([], _path, depth), do: {:ok, depth}

  defp validate_siblings([{side, sibling_hash} | rest], path, depth) when depth < 256 do
    expected_side = if SMT.get_bit(path, depth) == 0, do: :right, else: :left

    if side == expected_side and hash?(sibling_hash) do
      validate_siblings(rest, path, depth + 1)
    else
      {:error, :invalid_proof}
    end
  end

  defp validate_siblings(_siblings, _path, _depth), do: {:error, :invalid_proof}

  defp claim_hash(%{non_membership: false} = proof, _depth) do
    if is_nil(proof.conflicting_path) and is_nil(proof.conflicting_val_hash) and
         hash?(proof.value_hash) and SMT.hash_value(proof.value) == proof.value_hash do
      {:ok, SMT.compute_leaf_hash(proof.key_path, proof.value_hash)}
    else
      {:error, :invalid_proof}
    end
  end

  defp claim_hash(%{non_membership: true, value: nil, value_hash: nil} = proof, depth) do
    cond do
      is_nil(proof.conflicting_path) and is_nil(proof.conflicting_val_hash) ->
        {:ok, SMT.empty_hash()}

      hash?(proof.conflicting_path) and hash?(proof.conflicting_val_hash) and
        proof.conflicting_path != proof.key_path and
          same_prefix?(proof.conflicting_path, proof.key_path, depth) ->
        {:ok, SMT.compute_leaf_hash(proof.conflicting_path, proof.conflicting_val_hash)}

      true ->
        {:error, :invalid_exclusion_proof}
    end
  end

  defp claim_hash(_proof, _depth), do: {:error, :invalid_proof}

  defp same_prefix?(left, right, depth) do
    <<left_prefix::bitstring-size(depth), _::bitstring>> = left
    <<right_prefix::bitstring-size(depth), _::bitstring>> = right
    left_prefix == right_prefix
  end

  defp collect_proof_path(:empty, _key_path, _depth) do
    {[], :empty}
  end

  defp collect_proof_path({:leaf, _h, path, val_hash}, key_path, _depth) do
    if path == key_path do
      {[], :exact}
    else
      {[], {:conflict, path, val_hash}}
    end
  end

  defp collect_proof_path({:branch, _h, left, right}, key_path, depth) do
    bit = SMT.get_bit(key_path, depth)

    if bit == 0 do
      sibling_hash = SMT.node_hash(right)
      {sub_siblings, outcome} = collect_proof_path(left, key_path, depth + 1)
      {[{:right, sibling_hash} | sub_siblings], outcome}
    else
      sibling_hash = SMT.node_hash(left)
      {sub_siblings, outcome} = collect_proof_path(right, key_path, depth + 1)
      {[{:left, sibling_hash} | sub_siblings], outcome}
    end
  end
end
