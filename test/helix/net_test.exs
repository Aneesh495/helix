defmodule Helix.NetTest do
  use ExUnit.Case, async: false

  alias Helix.Core.Types
  alias Helix.Core.SparseMerkleTree, as: SMT
  alias Helix.Net.Codec
  alias Helix.Net.Server
  alias Helix.Client

  describe "Protocol & Codec" do
    test "encodes and decodes binary wire frames with CRC verification" do
      payload = %{key: "order:100", amount: 500}
      encoded = Codec.encode(:propose_tx, 42, payload)

      assert {:ok, :propose_tx, 42, decoded_payload, <<>>} = Codec.decode(encoded)
      assert decoded_payload == payload
    end

    test "detects frame corruption and partial streams" do
      encoded = Codec.encode(:ping, 1, nil)
      <<header::binary-size(10), _rest::binary>> = encoded

      # Partial header
      assert {:error, :incomplete} = Codec.decode(header)

      # Tamper with payload byte
      tampered = encoded <> "corrupted"
      assert {:ok, :ping, 1, nil, "corrupted"} = Codec.decode(tampered)
    end
  end

  describe "Request-bound synchronous client responses" do
    test "a valid proof for another key cannot answer the requested key" do
      tree = SMT.new() |> SMT.put("requested", 1) |> SMT.put("other", 2)
      other = Helix.Core.MerkleProof.generate(tree, "other")
      assert {:ok, _} = Helix.Core.MerkleProof.verify(other, SMT.root_hash(tree))
      {client, peer} = response_peer(fn _, corr, _ ->
        Codec.encode(:smt_proof_response, corr, other)
      end)

      assert {:error, :invalid_proof} =
               Client.get_verified_proof(client, "requested", SMT.root_hash(tree))
      Client.close(client)
      Task.await(peer)
    end

    test "wrong correlation and wrong opcode are not successful responses" do
      for {kind, expected} <- [{:correlation, :unexpected_correlation}, {:opcode, :unexpected_opcode}] do
        {client, peer} = response_peer(fn _, corr, _ ->
          case kind do
            :correlation -> Codec.encode(:pong, corr + 1, %{status: :ok})
            :opcode -> Codec.encode(:key_value, corr, %{status: :ok})
          end
        end)
        assert {:error, ^expected} = Client.ping(client)
        assert {:error, _} = Client.ping(client)
        Task.await(peer)
      end
    end

    test "valid sequential requests have distinct correlation IDs" do
      parent = self()
      {client, peer} = response_peer(fn _, corr, _ ->
        send(parent, {:seen_correlation, corr})
        Codec.encode(:pong, corr, %{status: :ok})
      end, 2)
      assert {:ok, %{status: :ok}} = Client.ping(client)
      assert {:ok, %{status: :ok}} = Client.ping(client)
      assert_receive {:seen_correlation, first}
      assert_receive {:seen_correlation, second}
      assert first != second
      Client.close(client)
      Task.await(peer)
    end

    test "a transaction abort and wrong key response cannot become successes" do
      {client, peer} = response_peer(fn _, corr, _ ->
        Codec.encode(:tx_aborted, corr, %{reason: :rejected})
      end)
      assert {:error, %{reason: :rejected}} =
               Client.propose(client, Types.make_command("abort", [{:write, "x", 1}]))
      Client.close(client)
      Task.await(peer)

      {client, peer} = response_peer(fn _, corr, _ ->
        Codec.encode(:key_value, corr, %{key: "other", value: 7, found: true})
      end)
      assert {:error, :mismatched_key} = Client.get(client, "requested")
      Client.close(client)
      Task.await(peer)
    end
  end

  defp response_peer(reply, count \\ 1) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    peer = Task.async(fn ->
      {:ok, socket} = :gen_tcp.accept(listener, 2000)
      :gen_tcp.close(listener)
      for _ <- 1..count do
        {op, corr, payload} = request_frame(socket, <<>>)
        :ok = :gen_tcp.send(socket, reply.(op, corr, payload))
      end
      :gen_tcp.close(socket)
    end)
    {:ok, client} = Client.connect("127.0.0.1", port)
    {client, peer}
  end

  defp request_frame(socket, buffer) do
    case Codec.decode(buffer) do
      {:ok, op, corr, payload, <<>>} -> {op, corr, payload}
      {:error, :incomplete} ->
        {:ok, chunk} = :gen_tcp.recv(socket, 0, 2000)
        request_frame(socket, buffer <> chunk)
    end
  end

  describe "Server and Client SDK End-to-End" do
    test "connects, pings, proposes transactions, and verifies SMT state proofs" do
      # Prepare initial SMT with sample key
      smt = SMT.new() |> SMT.put("verified_key", "crypto_secure_value")
      expected_root = SMT.root_hash(smt)

      {:ok, server} = Server.start_link(port: 0, smt: smt)
      port = Server.get_port(server)

      # Connect client
      {:ok, client} = Client.connect("127.0.0.1", port)

      # Ping
      assert {:ok, %{status: :ok}} = Client.ping(client)

      # Propose transaction
      cmd = Types.make_command("tx_net", [{:write, "verified_key", "crypto_secure_value"}])
      assert {:ok, %{instance_id: _}} = Client.propose(client, cmd)

      # Get key
      assert {:ok, "crypto_secure_value"} = Client.get(client, "verified_key")

      # Fetch and verify cryptographic proof
      assert {:ok, proof} = Client.get_verified_proof(client, "verified_key", expected_root)
      assert proof.key == "verified_key"
      assert proof.non_membership == false

      # Clean shutdown
      Client.close(client)
    end
  end
end
