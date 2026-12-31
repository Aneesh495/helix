defmodule Helix.PreacceptVoteTest do
  use ExUnit.Case, async: true
  alias Helix.Core.Types
  alias Helix.Consensus.{Instance, Ballot, Replica, Quorum}

  test "replayed preaccept votes cannot form a quorum" do
    observer = self()
    {:ok, replica} =
      Replica.start_link(replica_id: "n1", peers: ["n2", "n3", "n4", "n5"],
        execution_queue: observer, transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)

    cmd = Types.make_command("original", [{:write, "key", 1}])
    task = Task.async(fn -> Replica.propose(replica, cmd) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, ballot, ^cmd, seq, deps}}
    vote = {:preaccept_ok, "n2", id, ballot, seq, deps}
    for _ <- 1..8, do: Replica.deliver_message(replica, vote)
    inst = Replica.get_instance(replica, id)
    assert inst.status == :preaccepted
    assert length(inst.preaccept_replies) == 2
    refute_receive {:enqueue_committed, ^id, _, _, _}, 10

    Replica.deliver_message(replica, {:preaccept_ok, "n3", id, ballot, seq, deps})
    assert {:ok, ^id, :committed} = Task.await(task)
    assert_receive {:enqueue_committed, ^id, ^cmd, ^seq, ^deps}
  end

  test "a duplicated sender cannot replace an earlier vote" do
    empty = MapSet.new()
    first = %{from: "n2", seq: 1, deps: empty}
    conflicting = %{from: "n2", seq: 999, deps: MapSet.new([{"other", 9}])}
    inst = Instance.new({"n1", 1}, nil, Ballot.initial("n1"), "n1")
    inst = Instance.record_preaccept_reply(inst, first)
    assert Instance.record_preaccept_reply(inst, conflicting).preaccept_replies == [first]
  end

  test "an even membership waits for a third distinct vote" do
    observer = self()
    {:ok, replica} =
      Replica.start_link(replica_id: "n1", peers: ["n2", "n3", "n4"],
        transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    cmd = Types.make_command("even", [{:write, "key", 2}])
    task = Task.async(fn -> Replica.propose(replica, cmd) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, ballot, ^cmd, seq, deps}}
    Replica.deliver_message(replica, {:preaccept_ok, "n2", id, ballot, seq, deps})
    assert Replica.get_instance(replica, id).status == :preaccepted
    Replica.deliver_message(replica, {:preaccept_ok, "n3", id, ballot, seq, deps})
    assert {:ok, ^id, :committed} = Task.await(task)
  end

  test "the fast threshold is never below a strict majority" do
    for n <- 1..32 do
      assert Quorum.fast_size(n) >= Quorum.classic_size(n)
      assert Quorum.fast_size(n) <= n
    end
  end
end
