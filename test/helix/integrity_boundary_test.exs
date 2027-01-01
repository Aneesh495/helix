defmodule Helix.IntegrityBoundaryTest do
  use ExUnit.Case, async: true
  alias Helix.Core.Types
  alias Helix.Consensus.{Replica, Ballot}

  defp fixture do
    observer = self()
    {:ok, replica} = Replica.start_link(replica_id: "n1", peers: ["n2", "n3"],
      execution_queue: observer, transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    replica
  end

  test "unconfigured or invalid phase identities never create conflict-index instances" do
    r = fixture()
    cmd = Types.make_command("candidate", [{:write, "key", 1}])
    deps = MapSet.new()
    for {phase, peer, id, ballot} <- [
      {:preaccept, "outsider", {"n2", 1}, Ballot.initial("outsider")},
      {:accept, "outsider", {"n2", 2}, Ballot.initial("outsider")},
      {:preaccept, "n2", {"n2", 3}, Ballot.initial("n3")},
      {:accept, "n2", {"n2", 4}, :invalid},
      {:preaccept, "n2", {"outside", 5}, Ballot.initial("n2")}
    ] do
      Replica.deliver_message(r, {phase, peer, id, ballot, cmd, 1, deps})
      assert Replica.get_instance(r, id) == nil
      refute_received {:wire, _, _}
    end
    assert Replica.get_integrity_stats(r).rejected_phase_requests == 5

    id = {"n3", 9}
    ballot = Ballot.next_ballot(Ballot.initial("n3"), "n2")
    Replica.deliver_message(r, {:preaccept, "n2", id, ballot, cmd, 1, deps})
    assert_receive {:wire, "n2", {:preaccept_ok, "n1", ^id, ^ballot, _, _}}
    Replica.deliver_message(r, {:accept, "n2", id, ballot, cmd, 1, deps})
    assert_receive {:wire, "n2", {:accept_ok, "n1", ^id, ^ballot}}
    assert Replica.get_instance(r, id).status == :accepted
  end

  test "conflicting finalized triples are detectable but never replace the learned command" do
    r = fixture()
    cmd = Types.make_command("original", [{:write, "key", 1}])
    other = Types.make_command("different", [{:write, "key", 2}])
    id = {"n2", 77}
    deps = MapSet.new()
    Replica.deliver_message(r, {:commit, "n2", id, cmd, 1, deps})
    assert_receive {:enqueue_committed, ^id, ^cmd, 1, ^deps}
    original = Replica.get_instance(r, id)
    Replica.deliver_message(r, {:commit, "n3", id, cmd, 1, deps})
    assert Replica.get_instance(r, id) == original
    assert Replica.get_integrity_stats(r).conflicting_commits == 0

    for {candidate, seq, candidate_deps} <- [
      {other, 1, deps}, {cmd, 2, deps}, {cmd, 1, MapSet.new([{"n3", 1}])}
    ] do
      Replica.deliver_message(r, {:commit, "n3", id, candidate, seq, candidate_deps})
      assert Replica.get_instance(r, id) == original
      refute_received {:enqueue_committed, ^id, _, _, _}
    end
    stats = Replica.get_integrity_stats(r)
    assert stats.conflicting_commits == 3
    assert stats.last_conflict == %{sender: "n3", instance_id: id}
    Replica.deliver_message(r, {:commit, "outside", id, other, 2, deps})
    assert Replica.get_integrity_stats(r) == stats
  end
end
