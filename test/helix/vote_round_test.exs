defmodule Helix.VoteRoundTest do
  use ExUnit.Case, async: true
  alias Helix.Core.Types
  alias Helix.Consensus.{Ballot, Replica}

  defp replica(peers) do
    observer = self()
    {:ok, r} = Replica.start_link(replica_id: "n1", peers: peers,
      execution_queue: observer, transport_fn: fn peer, msg -> send(observer, {:wire, peer, msg}) end)
    r
  end

  test "an unconfigured reply cannot decide a local round" do
    r = replica(["n2","n3"])
    cmd = Types.make_command("member", [{:write,"a",1}])
    task = Task.async(fn -> Replica.propose(r,cmd) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, ballot, ^cmd, seq, deps}}
    Replica.deliver_message(r,{:preaccept_ok,"outsider",id,ballot,seq,deps})
    Replica.deliver_message(r,{:preaccept_ok,"n2",id,Ballot.next_ballot(ballot,"n2"),seq,deps})
    Replica.deliver_message(r,{:preaccept_ok,"n2",id,seq,deps})
    assert Replica.get_instance(r,id).status == :preaccepted
    Replica.deliver_message(r,{:preaccept_ok,"n2",id,ballot,seq,deps})
    assert {:ok,^id,:committed} = Task.await(task)
  end

  test "a follower cannot count replies as coordinator" do
    r = replica(["n2","n3"])
    id = {"n2", 1}
    cmd = Types.make_command("follower", [{:write,"a",1}])
    ballot = Ballot.initial("n2")
    Replica.deliver_message(r,{:preaccept,"n2",id,ballot,cmd,1,MapSet.new()})
    inst = Replica.get_instance(r,id)
    for from <- ["n2","n3"] do
      Replica.deliver_message(r,{:preaccept_ok,from,id,ballot,inst.seq,inst.deps})
    end
    assert Replica.get_instance(r,id).status == :preaccepted
    refute_receive {:enqueue_committed,^id,_,_,_}, 10
  end

  test "higher rejection fences the local round without claiming abort" do
    r = replica(["n2","n3"])
    cmd = Types.make_command("reject", [{:write,"a",1}])
    task = Task.async(fn -> Replica.propose(r,cmd) end)
    assert_receive {:wire, _, {:preaccept,"n1",id,ballot,^cmd,seq,deps}}
    high = Ballot.next_ballot(ballot,"n2")
    Replica.deliver_message(r,{:preaccept_reject,"n2",id,high})
    assert Replica.get_instance(r,id).caller == nil
    assert {:error,{:outcome_unknown,^id}} = Task.await(task)
    Replica.deliver_message(r,{:preaccept_ok,"n3",id,ballot,seq,deps})
    assert Replica.get_instance(r,id).status == :preaccepted
    refute_receive {:enqueue_committed,^id,_,_,_}, 10
  end

  test "slow accept requires configured vote for exactly its ballot" do
    r = replica(["n2","n3"])
    cmd = Types.make_command("slow", [{:write,"a",1}])
    task = Task.async(fn -> Replica.propose(r,cmd) end)
    assert_receive {:wire, _, {:preaccept,"n1",id,ballot,^cmd,seq,deps}}
    Replica.deliver_message(r,{:preaccept_ok,"n2",id,ballot,seq+1,deps})
    assert_receive {:wire, _, {:accept,"n1",^id,^ballot,^cmd,_,_}}
    Replica.deliver_message(r,{:accept_ok,"outsider",id,ballot})
    Replica.deliver_message(r,{:accept_ok,"n2",id,Ballot.next_ballot(ballot,"n2")})
    Replica.deliver_message(r,{:accept_ok,"n2",id})
    assert Replica.get_instance(r,id).status == :accepted
    Replica.deliver_message(r,{:accept_ok,"n2",id,ballot})
    assert {:ok,^id,:committed} = Task.await(task)
  end

  test "membership rejects duplicate, self, or unbound PID targets" do
    for peers <- [["n2","n2"],["n1"],[self()]] do
      assert {:stop,:invalid_peer_membership} = Replica.init(replica_id: "n1",peers: peers)
    end
    assert {:ok,state} = Replica.init(replica_id: "n1",peers: [{"n2",self()}])
    assert state.peers == ["n2"]
    assert state.peer_targets["n2"] == self()
  end
end
