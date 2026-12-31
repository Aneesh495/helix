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

  test "late same-ballot preaccept cannot regress an accepted follower" do
    observer = self()
    {:ok, replica} =
      Replica.start_link(replica_id: "n1", peers: ["n2", "n3"],
        transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    id = {"n2", 41}
    ballot = Ballot.initial("n2")
    cmd = Types.make_command("original", [{:write, "key", 1}])
    deps = MapSet.new([{"n3", 2}])
    Replica.deliver_message(replica, {:accept, "n2", id, ballot, cmd, 8, deps})
    assert_receive {:wire, "n2", {:accept_ok, "n1", ^id, ^ballot}}
    original = Replica.get_instance(replica, id)
    assert original.status == :accepted
    Replica.deliver_message(replica, {:preaccept, "n2", id, ballot, cmd, 1, MapSet.new()})
    assert Replica.get_instance(replica, id) == original
    assert_receive {:wire, "n2", {:preaccept_reject, "n1", ^id, ^ballot}}
  end

  test "same-ballot accepted values are immutable and exact retries are acknowledged" do
    observer = self()
    {:ok, replica} =
      Replica.start_link(replica_id: "n1", peers: ["n2", "n3"],
        transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    id = {"n2", 42}
    ballot = Ballot.initial("n2")
    cmd = Types.make_command("original", [{:write, "key", 1}])
    changed = Types.make_command("other", [{:write, "key", 2}])
    deps = MapSet.new([{"n3", 2}])
    accept = {:accept, "n2", id, ballot, cmd, 8, deps}
    Replica.deliver_message(replica, {:preaccept, "n2", id, ballot, cmd, 1, MapSet.new()})
    assert_receive {:wire, "n2", {:preaccept_ok, "n1", ^id, ^ballot, _, _}}
    Replica.deliver_message(replica, accept)
    assert_receive {:wire, "n2", {:accept_ok, "n1", ^id, ^ballot}}
    original = Replica.get_instance(replica, id)
    Replica.deliver_message(replica, accept)
    assert_receive {:wire, "n2", {:accept_ok, "n1", ^id, ^ballot}}
    assert Replica.get_instance(replica, id) == original
    for changed_msg <- [
      {:accept, "n2", id, ballot, changed, 8, deps},
      {:accept, "n2", id, ballot, cmd, 9, deps},
      {:accept, "n2", id, ballot, cmd, 8, MapSet.new()}
    ] do
      Replica.deliver_message(replica, changed_msg)
      assert Replica.get_instance(replica, id) == original
      assert_receive {:wire, "n2", {:accept_reject, "n1", ^id, ^ballot}}
    end
  end

  test "same-ballot preaccept retries retain the first recorded conflict vote" do
    observer = self()
    {:ok, replica} =
      Replica.start_link(replica_id: "n1", peers: ["n2", "n3"],
        transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    id = {"n2", 43}
    ballot = Ballot.initial("n2")
    cmd = Types.make_command("original", [{:write, "key", 1}])
    changed = Types.make_command("other", [{:write, "key", 2}])
    pre = {:preaccept, "n2", id, ballot, cmd, 1, MapSet.new()}
    Replica.deliver_message(replica, pre)
    assert_receive {:wire, "n2", {:preaccept_ok, "n1", ^id, ^ballot, seq, deps}}
    original = Replica.get_instance(replica, id)
    Replica.deliver_message(replica, {:preaccept, "n3", {"n3", 8}, Ballot.initial("n3"), changed, 50, MapSet.new()})
    assert_receive {:wire, "n3", {:preaccept_ok, "n1", _, _, _, _}}
    Replica.deliver_message(replica, pre)
    assert_receive {:wire, "n2", {:preaccept_ok, "n1", ^id, ^ballot, ^seq, ^deps}}
    assert Replica.get_instance(replica, id) == original
    Replica.deliver_message(replica, {:preaccept, "n2", id, ballot, changed, 1, MapSet.new()})
    assert Replica.get_instance(replica, id) == original
    assert_receive {:wire, "n2", {:preaccept_reject, "n1", ^id, ^ballot}}
  end
end
