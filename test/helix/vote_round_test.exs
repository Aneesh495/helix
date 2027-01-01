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
  test "prepare fences stale votes without changing the last accepted ballot" do
    r = replica(["n2","n3"])
    id = {"n2", 41}
    low = Ballot.initial("n2")
    high = Ballot.next_ballot(low, "n3")
    cmd = Types.make_command("accepted", [{:write, "x", 1}])
    deps = MapSet.new([{"n3", 7}])
    Replica.deliver_message(r, {:accept, "n2", id, low, cmd, 8, deps})
    assert_receive {:wire, "n2", {:accept_ok, "n1", ^id, ^low}}
    for _ <- 1..2 do
      Replica.deliver_message(r, {:prepare, "n3", id, high})
      assert_receive {:wire, "n3", {:prepare_ok, "n1", ^id, ^high, :accepted, ^low, ^cmd, 8, ^deps}}
    end
    assert Replica.get_instance(r, id).ballot == low
    Replica.deliver_message(r, {:accept, "n2", id, low, cmd, 8, deps})
    assert_receive {:wire, "n2", {:accept_reject, "n1", ^id, ^high}}
    Replica.deliver_message(r, {:preaccept, "n2", id, low, cmd, 8, deps})
    assert_receive {:wire, "n2", {:preaccept_reject, "n1", ^id, ^high}}
    Replica.deliver_message(r, {:prepare, "n2", id, low})
    assert_receive {:wire, "n2", {:prepare_reject, "n1", ^id, ^high}}
    Replica.deliver_message(r, {:accept, "n3", id, high, cmd, 8, deps})
    assert_receive {:wire, "n3", {:accept_ok, "n1", ^id, ^high}}
    newer = Ballot.next_ballot(high, "n2")
    Replica.deliver_message(r, {:prepare, "n2", id, newer})
    assert_receive {:wire, "n2", {:prepare_ok, "n1", ^id, ^newer, :accepted, ^high, ^cmd, 8, ^deps}}
  end

  test "empty promises fence an unknown slot and do not invent an accepted value" do
    r = replica(["n2", "n3"])
    id = {"n2", 42}
    low = Ballot.initial("n2")
    high = Ballot.next_ballot(low, "n3")
    cmd = Types.make_command("late", [{:write, "x", 1}])
    deps = MapSet.new()
    Replica.deliver_message(r, {:prepare, "outsider", id, {0, 9, "outsider"}})
    Replica.deliver_message(r, {:prepare, "n3", id, high})
    assert_receive {:wire, "n3", {:prepare_ok, "n1", ^id, ^high, :empty, nil, nil, 0, ^deps}}
    assert Replica.get_instance(r, id) == nil
    Replica.deliver_message(r, {:accept, "n2", id, low, cmd, 8, deps})
    assert_receive {:wire, "n2", {:accept_reject, "n1", ^id, ^high}}
    assert Replica.get_instance(r, id) == nil
    Replica.deliver_message(r, {:accept, "n3", id, high, cmd, 8, deps})
    assert_receive {:wire, "n3", {:accept_ok, "n1", ^id, ^high}}
    assert Replica.get_instance(r, id).status == :accepted
  end

  test "a higher rejection preserves the accepted vote for a subsequent prepare" do
    r = replica(["n2","n3"])
    cmd = Types.make_command("local-accepted", [{:write, "a", 1}])
    task = Task.async(fn -> Replica.propose(r, cmd) end)
    assert_receive {:wire, _, {:preaccept, "n1", id, low, ^cmd, seq, deps}}
    Replica.deliver_message(r, {:preaccept_ok, "n2", id, low, seq+1, deps})
    assert_receive {:wire, _, {:accept, "n1", ^id, ^low, ^cmd, accepted_seq, ^deps}}
    high = Ballot.next_ballot(low, "n3")
    Replica.deliver_message(r, {:accept_reject, "n3", id, high})
    assert {:error, {:outcome_unknown, ^id}} = Task.await(task)
    assert Replica.get_instance(r, id).ballot == low
    Replica.deliver_message(r, {:prepare, "n3", id, high})
    assert_receive {:wire, "n3", {:prepare_ok, "n1", ^id, ^high, :accepted, ^low, ^cmd, ^accepted_seq, ^deps}}
    Replica.deliver_message(r, {:accept_ok, "n2", id, low})
    refute_receive {:enqueue_committed, ^id, _, _, _}, 20
  end

  test "an empty reservation prevents local proposals from reusing that instance" do
    r = replica(["n2", "n3"])
    reserved = {"n1", 1}
    high = {0, 1, "n2"}
    Replica.deliver_message(r, {:prepare, "n2", reserved, high})
    assert_receive {:wire, "n2", {:prepare_ok, "n1", ^reserved, ^high, :empty, nil, nil, 0, _}}
    cmd = Types.make_command("next", [{:write, "a", 1}])
    task = Task.async(fn -> Replica.propose(r, cmd) end)
    assert_receive {:wire, _, {:preaccept, "n1", {"n1", 2} = id, ballot, ^cmd, seq, deps}}
    Replica.deliver_message(r, {:preaccept_ok, "n2", id, ballot, seq, deps})
    assert {:ok, ^id, :committed} = Task.await(task)
  end

  test "a higher preaccept does not destroy an already accepted value" do
    r = replica(["n2", "n3"])
    id = {"n2", 43}
    low = Ballot.initial("n2")
    high = Ballot.next_ballot(low, "n3")
    cmd = Types.make_command("accepted", [{:write, "a", 1}])
    other = Types.make_command("other", [{:write, "a", 2}])
    deps = MapSet.new()
    Replica.deliver_message(r, {:accept, "n2", id, low, cmd, 8, deps})
    assert_receive {:wire, "n2", {:accept_ok, "n1", ^id, ^low}}
    Replica.deliver_message(r, {:preaccept, "n3", id, high, other, 9, deps})
    assert_receive {:wire, "n3", {:preaccept_reject, "n1", ^id, ^low}}
    assert Replica.get_instance(r, id).command == cmd
    Replica.deliver_message(r, {:prepare, "n3", id, high})
    assert_receive {:wire, "n3", {:prepare_ok, "n1", ^id, ^high, :accepted, ^low, ^cmd, 8, ^deps}}
  end

  test "prepare on a learned decision returns the final triple without inventing a vote" do
    r = replica(["n2", "n3"])
    id = {"n2", 44}
    cmd = Types.make_command("learned", [{:write, "a", 1}])
    deps = MapSet.new()
    Replica.deliver_message(r, {:commit, "n2", id, cmd, 8, deps})
    assert_receive {:enqueue_committed, ^id, ^cmd, 8, ^deps}
    old = Replica.get_instance(r,id)
    high = {0, 9, "n3"}
    Replica.deliver_message(r, {:prepare, "n3", id, high})
    assert_receive {:wire, "n3", {:prepare_ok, "n1", ^id, ^high, :committed, nil, ^cmd, 8, ^deps}}
    assert Replica.get_instance(r,id) == old
    refute_receive {:enqueue_committed, ^id, _, _, _}, 20
  end

  test "invalid learned instance IDs cannot create instances or terminate the replica" do
    r = replica(["n2", "n3"])
    cmd = Types.make_command("malformed", [{:write, "a", 1}])
    for id <- [{"outside", 1}, {"n2", -1}, :bad] do
      Replica.deliver_message(r, {:commit, "n2", id, cmd, 8, MapSet.new()})
      assert Replica.get_instance(r,id) == nil
    end
    assert Process.alive?(r)
    refute_receive {:enqueue_committed, _, _, _, _}, 20
  end

  test "prepare query consumes a real peer actor reply without executing the candidate" do
    r = replica(["n2","n3"])
    observer = self()
    {:ok, other} = Replica.start_link(replica_id: "n2", peers: ["n1", "n3"],
      transport_fn: fn peer, msg -> send(observer, {:wire,peer,msg}) end)
    id = {"n2", 45}
    low = Types.make_command("old", [{:write, "a", 1}])
    high = Types.make_command("high", [{:write, "a", 2}])
    deps = MapSet.new()
    Replica.deliver_message(r, {:accept, "n2", id, {0,1,"n2"}, low, 3, deps})
    Replica.deliver_message(other, {:accept, "n3", id, {0,8,"n3"}, high, 7, deps})
    assert_receive {:wire, "n2", {:accept_ok,"n1",^id,{0,1,"n2"}}}
    assert_receive {:wire, "n3", {:accept_ok,"n2",^id,{0,8,"n3"}}}
    round = {0,9,"n1"}
    task = Task.async(fn -> Replica.query_recovery(r,id,round,1000) end)
    assert_receive {:wire,"n2",{:prepare,"n1",^id,^round}=prepare}
    assert_receive {:wire,"n3",{:prepare,"n1",^id,^round}}
    Replica.deliver_message(other, prepare)
    assert_receive {:wire,"n1",{:prepare_ok,"n2",^id,^round,:accepted,{0,8,"n3"},^high,7,^deps}=reply}
    Replica.deliver_message(r, reply)
    assert {:ok, {:accept,^high,7,^deps}} = Task.await(task)
    assert Replica.get_instance(r,id).command == low
    assert Replica.get_instance(r,id).status == :accepted
    refute_receive {:enqueue_committed, ^id, _, _, _}, 20
    refute_receive {:wire,_,{:accept,"n1",^id,_,_,_,_}}, 20
  end

  test "query counts distinct peers in the exact active round" do
    r = replica(["n2","n3","n4","n5"])
    id = {"n2",46}
    round = {0,9,"n1"}
    cmd = Types.make_command("candidate", [{:write,"a",1}])
    d = MapSet.new()
    task = Task.async(fn -> Replica.query_recovery(r,id,round,1000) end)
    for peer <- ["n2","n3","n4","n5"] do
      assert_receive {:wire,^peer,{:prepare,"n1",^id,^round}}
    end
    vote = {:prepare_ok,"n2",id,round,:accepted,{0,1,"n2"},cmd,3,d}
    Replica.deliver_message(r, put_elem(vote,1,"outside"))
    Replica.deliver_message(r, put_elem(put_elem(vote,1,"n3"),3,{0,8,"n1"}))
    for _ <- 1..5, do: Replica.deliver_message(r,vote)
    assert Task.yield(task, 30) == nil
    Replica.deliver_message(r, {:prepare_ok,"n3",id,round,:empty,nil,nil,0,d})
    assert {:ok, {:accept,^cmd,3,^d}} = Task.await(task)
  end

  test "timed-out round cannot be reused and old replies cannot satisfy a fresh query" do
    r = replica(["n2","n3"])
    id = {"n2",47}
    round = {0,1,"n1"}
    cmd = Types.make_command("candidate", [{:write,"a",1}])
    d = MapSet.new()
    task = Task.async(fn -> Replica.query_recovery(r,id,round,50) end)
    assert_receive {:wire,"n2",{:prepare,"n1",^id,^round}}
    assert_receive {:wire,"n3",{:prepare,"n1",^id,^round}}
    assert {:error,{:prepare_timeout,1}} = Task.await(task)
    assert {:error,{:stale_ballot,^round}} = Replica.query_recovery(r,id,round,100)
    next = {0,2,"n1"}
    task = Task.async(fn -> Replica.query_recovery(r,id,next,1000) end)
    assert_receive {:wire,"n2",{:prepare,"n1",^id,^next}}
    assert_receive {:wire,"n3",{:prepare,"n1",^id,^next}}
    Replica.deliver_message(r, {:prepare_ok,"n2",id,round,:accepted,{0,0,"n2"},cmd,3,d})
    assert Task.yield(task,20) == nil
    higher = {0,3,"n3"}
    Replica.deliver_message(r, {:prepare,"n3",id,higher})
    assert_receive {:wire,"n3",{:prepare_ok,"n1",^id,^higher,:empty,nil,nil,0,^d}}
    assert {:error,{:fenced,^higher}} = Task.await(task)
    assert {:error,{:stale_ballot,^higher}} = Replica.query_recovery(r,id,next,100)
  end

  test "empty quorum never commits a no-op" do
    r = replica(["n2","n3"])
    id = {"n2",48}
    round = {0,1,"n1"}
    d = MapSet.new()
    task = Task.async(fn -> Replica.query_recovery(r,id,round,1000) end)
    assert_receive {:wire,"n2",{:prepare,"n1",^id,^round}}
    assert_receive {:wire,"n3",{:prepare,"n1",^id,^round}}
    Replica.deliver_message(r, {:prepare_ok,"n2",id,round,:empty,nil,nil,0,d})
    assert Task.yield(task,20) == nil
    Replica.deliver_message(r, {:prepare_ok,"n3",id,round,:empty,nil,nil,0,d})
    assert {:error,:requires_preaccept_recovery} = Task.await(task)
    assert Replica.get_instance(r,id) == nil
    refute_receive {:enqueue_committed,^id,_,_,_},20
  end

  test "configured rejection and conflicting duplicate replies fence a query" do
    r = replica(["n2","n3","n4","n5"])
    id = {"n2",49}
    round = {0,1,"n1"}
    assert {:error,:invalid_recovery_request} = Replica.query_recovery(r,id,{0,1,"n2"},100)
    task = Task.async(fn -> Replica.query_recovery(r,id,round,1000) end)
    for peer <- ["n2","n3","n4","n5"] do
      assert_receive {:wire,^peer,{:prepare,"n1",^id,^round}}
    end
    assert {:error,:query_in_progress} = Replica.query_recovery(r,id,{0,2,"n1"},100)
    cmd = Types.make_command("candidate", [{:write,"a",1}])
    d = MapSet.new()
    reply = {:prepare_ok,"n2",id,round,:accepted,{0,0,"n2"},cmd,3,d}
    Replica.deliver_message(r,reply)
    Replica.deliver_message(r,put_elem(reply,7,4))
    assert {:error,:conflicting_sender} = Task.await(task)
    next = {0,2,"n1"}
    task = Task.async(fn -> Replica.query_recovery(r,id,next,1000) end)
    assert_receive {:wire,"n2",{:prepare,"n1",^id,^next}}
    higher = {0,3,"n3"}
    Replica.deliver_message(r,{:prepare_reject,"outside",id,higher})
    assert Task.yield(task,20) == nil
    Replica.deliver_message(r,{:prepare_reject,"n2",id,higher})
    assert {:error,{:fenced,^higher}} = Task.await(task)
    assert {:error,{:stale_ballot,^higher}} = Replica.query_recovery(r,id,next,100)
  end

end
