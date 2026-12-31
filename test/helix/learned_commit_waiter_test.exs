defmodule Helix.LearnedCommitWaiterTest do
  use ExUnit.Case, async: true

  alias Helix.Core.Types
  alias Helix.Consensus.Replica

  defp replica do
    observer = self()
    {:ok, r} =
      Replica.start_link(replica_id: "n1", peers: ["n2", "n3"],
        execution_queue: observer, transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    r
  end

  test "learning the submitted command resolves the outstanding caller exactly once" do
    r = replica()
    command = Types.make_command("local", [{:write, "key", 1}])
    task = Task.async(fn -> Replica.propose(r, command) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, ballot, ^command, seq, deps}}
    commit = {:commit, "n2", id, command, seq, deps}
    Replica.deliver_message(r, commit)
    assert_receive {:enqueue_committed, ^id, ^command, ^seq, ^deps}
    assert Task.yield(task, 500) == {:ok, {:ok, id, :committed}}
    committed = Replica.get_instance(r, id)
    assert committed.status == :committed
    assert committed.caller == nil
    Replica.deliver_message(r, commit)
    Replica.deliver_message(r, {:preaccept_ok, "n3", id, ballot, seq, deps})
    assert Replica.get_instance(r, id) == committed
    refute_receive {:enqueue_committed, ^id, _, _, _}, 20
  end

  test "learning a different value does not acknowledge the original submitted command" do
    r = replica()
    original = Types.make_command("local", [{:write, "key", 1}])
    learned = Types.make_command("learned", [{:write, "key", 2}])
    task = Task.async(fn -> Replica.propose(r, original) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, ballot, ^original, seq, deps}}
    Replica.deliver_message(r, {:preaccept_ok, "n2", id, ballot, seq + 1, deps})
    assert_receive {:wire, _, {:accept, "n1", ^id, ^ballot, ^original, _, _}}
    assert Replica.get_instance(r, id).status == :accepted
    commit = {:commit, "n2", id, learned, seq + 2, deps}
    Replica.deliver_message(r, commit)
    assert_receive {:enqueue_committed, ^id, ^learned, _, _}
    assert Task.yield(task, 500) == {:ok, {:error, {:outcome_unknown, id}}}
    committed = Replica.get_instance(r, id)
    assert committed.status == :committed
    assert committed.command == learned
    assert committed.caller == nil
    Replica.deliver_message(r, commit)
    Replica.deliver_message(r, {:accept_ok, "n3", id, ballot})
    assert Replica.get_instance(r, id) == committed
    refute_receive {:enqueue_committed, ^id, _, _, _}, 20
  end
  test "only configured peers can deliver a learned decision" do
    r = replica()
    command = Types.make_command("local", [{:write, "key", 1}])
    task = Task.async(fn -> Replica.propose(r, command) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, _ballot, ^command, seq, deps}}
    before = Replica.get_instance(r, id)

    Replica.deliver_message(r, {:commit, "unconfigured", id, command, seq, deps})
    assert Replica.get_instance(r, id) == before
    refute_receive {:enqueue_committed, ^id, _, _, _}, 20

    Replica.deliver_message(r, {:commit, "unconfigured", {"unconfigured", 1}, command, seq, deps})
    assert Replica.get_instance(r, {"unconfigured", 1}) == nil

    Replica.deliver_message(r, {:commit, "n2", id, command, seq, deps})
    assert_receive {:enqueue_committed, ^id, ^command, ^seq, ^deps}
    assert Task.yield(task, 500) == {:ok, {:ok, id, :committed}}
  end

end
