defmodule Helix.Client do
  @moduledoc """
  Official client driver for the Helix distributed transaction kernel.
  Provides connection management, binary wire framing, synchronous request binding,
  and client-side cryptographic state proof verification.
  """

  alias Helix.Net.Codec
  alias Helix.Core.MerkleProof

  defstruct [
    :socket,
    :host,
    :port,
    # Legacy struct field; actual correlation IDs are generated per request.
    correlation_counter: 1
  ]

  @type t :: %__MODULE__{
          socket: :gen_tcp.socket(),
          host: binary(),
          port: non_neg_integer(),
          correlation_counter: pos_integer()
        }

  @doc """
  Connects to a Helix cluster node over TCP.
  """
  @spec connect(binary(), non_neg_integer(), keyword()) :: {:ok, t()} | {:error, term()}
  def connect(host \\ "127.0.0.1", port \\ 9000, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5000)
    charlist_host = if is_binary(host), do: String.to_charlist(host), else: host

    tcp_options = [
      :binary,
      packet: :raw,
      active: false,
      nodelay: true
    ]

    case :gen_tcp.connect(charlist_host, port, tcp_options, timeout) do
      {:ok, socket} ->
        {:ok,
         %__MODULE__{
           socket: socket,
           host: host,
           port: port,
           correlation_counter: 1
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Sends a heartbeat ping to verify connection liveness.
  """
  @spec ping(t()) :: {:ok, map()} | {:error, term()}
  def ping(%__MODULE__{} = client) do
    send_request(client, :ping, nil)
  end

  @doc """
  Fetches the current value of a key.
  """
  @spec get(t(), binary()) :: {:ok, term()} | :not_found | {:error, term()}
  def get(%__MODULE__{} = client, key) when is_binary(key) do
    case send_request(client, :get_key, %{key: key}) do
      {:ok, %{key: ^key, found: true, value: val}} -> {:ok, val}
      {:ok, %{key: ^key, found: false}} -> :not_found
      {:ok, _other} -> {:error, :mismatched_key}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Proposes a transactional command to the cluster.
  """
  @spec propose(t(), map()) :: {:ok, map()} | {:error, term()}
  def propose(%__MODULE__{} = client, command) do
    send_request(client, :propose_tx, command)
  end

  @doc """
  Fetches a cryptographic Sparse Merkle Tree proof for a key and verifies it against expected root hash.
  """
  @spec get_verified_proof(t(), binary(), binary()) ::
          {:ok, MerkleProof.t()} | {:error, :invalid_proof | term()}
  def get_verified_proof(%__MODULE__{} = client, key, expected_root_hash) do
    case send_request(client, :get_smt_proof, %{key: key}) do
      {:ok, %MerkleProof{key: ^key} = proof} ->
        case MerkleProof.verify(proof, expected_root_hash) do
          {:ok, _root} -> {:ok, proof}
          {:error, _reason} -> {:error, :invalid_proof}
        end

      {:ok, _other} ->
        {:error, :invalid_proof}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Closes the client TCP connection.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{socket: socket}) do
    :gen_tcp.close(socket)
  end

  # A struct can be reused across synchronous calls. A monotonic VM-local
  # integer binds each request without relying on an immutable field.
  # There is deliberately only one outstanding request per socket.
  defp send_request(%__MODULE__{socket: socket}, op, payload) do
    corr_id = System.unique_integer([:positive, :monotonic])
    if corr_id > 0xFFFFFFFFFFFFFFFF do
      fail_connection(socket, :correlation_exhausted)
    else
      frame = Codec.encode(op, corr_id, payload)

      case :gen_tcp.send(socket, frame) do
        :ok -> recv_response(socket, <<>>, corr_id, op)
        {:error, reason} -> fail_connection(socket, reason)
      end
    end
  end

  defp expected_reply(:ping), do: :pong
  defp expected_reply(:get_key), do: :key_value
  defp expected_reply(:get_smt_proof), do: :smt_proof_response
  defp expected_reply(:propose_tx), do: :tx_committed

  defp fail_connection(socket, reason) do
    :gen_tcp.close(socket)
    {:error, reason}
  end

  defp recv_response(socket, buffer, expected_corr, request_op) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, chunk} ->
        full_buffer = buffer <> chunk

        case Codec.decode(full_buffer) do
          {:ok, _op, corr_id, _payload, _remaining} when corr_id != expected_corr ->
            fail_connection(socket, :unexpected_correlation)

          {:ok, _op, _corr_id, _payload, remaining} when remaining != <<>> ->
            fail_connection(socket, :unexpected_trailing_data)

          {:ok, :error, ^expected_corr, payload, <<>>} ->
            {:error, payload}

          {:ok, :tx_aborted, ^expected_corr, payload, <<>>} when request_op == :propose_tx ->
            {:error, payload}

          {:ok, response_op, ^expected_corr, payload, <<>>} ->
            if response_op == expected_reply(request_op),
              do: {:ok, payload},
              else: fail_connection(socket, :unexpected_opcode)

          {:error, :incomplete} ->
            recv_response(socket, full_buffer, expected_corr, request_op)

          {:error, reason} ->
            fail_connection(socket, reason)
        end

      {:error, reason} ->
        fail_connection(socket, reason)
    end
  end
end
