defmodule Helix.MerkleProofTest do
  use ExUnit.Case, async: true

  alias Helix.Core.SparseMerkleTree, as: SMT
  alias Helix.Core.MerkleProof

  test "generated proofs commit to the requested key and value across updates" do
    keys = Enum.map(1..24, &"record-#{&1}")

    trees =
      Enum.scan(keys, SMT.new(), fn key, tree ->
        SMT.put(tree, key, %{key: key})
      end)

    final = List.last(trees)
    updated = SMT.put(final, hd(keys), nil)
    removed = SMT.delete(updated, List.last(keys))

    for tree <- [SMT.new(), updated, removed | trees],
        key <- keys ++ ["not-present"] do
      proof = MerkleProof.generate(tree, key)
      assert {:ok, tree.root_hash} == MerkleProof.verify(proof, tree.root_hash)

      case SMT.get(tree, key) do
        {:ok, value} ->
          refute proof.non_membership
          assert proof.value == value

        :not_found ->
          assert proof.non_membership
      end
    end
  end

  test "malformed proof records fail closed rather than raising" do
    tree = SMT.new() |> SMT.put("a", :value) |> SMT.put("b", 2)
    proof = MerkleProof.generate(tree, "a")

    for malformed <- [
          nil,
          %{proof | key: nil},
          %{proof | key_path: <<0>>},
          %{proof | value_hash: nil},
          %{proof | root_hash: nil},
          %{proof | siblings: nil},
          %{proof | siblings: [{:unknown, <<0>>}]},
          %{proof | non_membership: nil}
        ] do
      assert {:error, _reason} = MerkleProof.verify(malformed, tree.root_hash)
    end

    assert {:error, _reason} = MerkleProof.verify(proof, <<0>>)
  end

  test "ambiguous exclusion records are rejected" do
    empty = SMT.new()
    proof = MerkleProof.generate(empty, "absent")

    for malformed <- [
          %{proof | value: :unexpected},
          %{proof | value_hash: <<0>>},
          %{proof | conflicting_val_hash: <<0>>}
        ] do
      assert {:error, _reason} = MerkleProof.verify(malformed, empty.root_hash)
    end
  end
end
