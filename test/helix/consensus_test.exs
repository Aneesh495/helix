defmodule Helix.ConsensusTest do
  use ExUnit.Case, async: false

  alias Helix.Core.Types
  alias Helix.Consensus.Ballot
  alias Helix.Consensus.Quorum
  alias Helix.Consensus.ConflictDetector
  alias Helix.Consensus.Replica
  alias Helix.Consensus.ExecutionQueue
  alias Helix.Consensus.Recovery

  describe "Ballot & Quorum" do
    test "ballots strictly order lexicographically" do
      b1 = Ballot.initial("node1")
      b2 = Ballot.next_ballot(b1, "node1")
      b3 = Ballot.next_epoch(b2, "node1")

      assert Ballot.compare(b1, b2) == :lt
      assert Ballot.compare(b2, b3) == :lt
      assert Ballot.dominates?(b3, b2) == true
      assert Ballot.dominates?(b2, b3) == false
    end

    test "quorums match theoretical bounds" do
      # N = 3: classic = 2, fast = 2
      assert Quorum.classic_size(3) == 2
      assert Quorum.fast_size(3) == 2

      # N = 5: classic = 3, fast = 3
      assert Quorum.classic_size(5) == 3
      assert Quorum.fast_size(5) == 3
    end
  end

  describe "Conflict Detector" do
    test "tracks key readers and writers to determine dependencies" do
      detector = ConflictDetector.new()
      cmd1 = Types.make_command("tx1", [{:write, "account_a", 100}])
      id1 = {"node1", 1}

      {deps1, seq1} = ConflictDetector.find_conflicts(detector, cmd1, id1)
      assert MapSet.size(deps1) == 0
      assert seq1 == 1

      detector = ConflictDetector.record(detector, id1, cmd1, seq1)

      # Command 2 writes same key
      cmd2 = Types.make_command("tx2", [{:write, "account_a", 200}])
      id2 = {"node2", 1}

      {deps2, seq2} = ConflictDetector.find_conflicts(detector, cmd2, id2)
      assert MapSet.member?(deps2, id1) == true
      assert seq2 == 2
    end
    test "repeated phase records leave one footprint and prune fully" do
      id = {"node1", 1}
      other = {"node2", 1}
      cmd = Types.make_command("repeat", [{:write, "x", 1}, {:read, "y"}])
      probe = Types.make_command("probe", [{:read, "x"}, {:write, "y", 2}])
      d0 = ConflictDetector.new()
      d1 = ConflictDetector.record(d0, id, cmd, 2)
      d2 = ConflictDetector.record(d1, id, cmd, 5)
      d3 = ConflictDetector.record(d2, id, cmd, 5)
      assert d2 == d3
      assert ConflictDetector.find_conflicts(d3, probe, other) == {MapSet.new([id]), 6}
      assert ConflictDetector.find_conflicts(d1, probe, other) == {MapSet.new([id]), 3}

      pruned = ConflictDetector.prune(d3, id, cmd)
      assert ConflictDetector.find_conflicts(pruned, probe, other) == {MapSet.new(), 1}
      assert pruned.key_readers == %{}
      assert pruned.key_writers == %{}
      assert pruned.instance_seqs == %{}
    end

    test "replacement removes obsolete keys without removing other instances" do
      id = {"node1", 1}
      other = {"node2", 1}
      old = Types.make_command("old", [{:write, "x", 1}])
      new = Types.make_command("new", [{:read, "y"}])
      read_x = Types.make_command("rx", [{:read, "x"}])
      write_y = Types.make_command("wy", [{:write, "y", 2}])
      d = ConflictDetector.new()
          |> ConflictDetector.record(id, old, 2)
          |> ConflictDetector.record(other, old, 4)
          |> ConflictDetector.record(id, new, 9)
      assert ConflictDetector.find_conflicts(d, read_x, {"node3", 1}) == {MapSet.new([other]), 5}
      assert ConflictDetector.find_conflicts(d, write_y, {"node3", 1}) == {MapSet.new([id]), 10}

      pruned = ConflictDetector.prune(d, id, old)
      assert ConflictDetector.find_conflicts(pruned, write_y, {"node3", 1}) == {MapSet.new(), 1}
      assert ConflictDetector.find_conflicts(pruned, read_x, {"node3", 1}) == {MapSet.new([other]), 5}
    end

    test "duplicate input keys and no-op replacements leave no stale footprint" do
      id = {"node1", 1}
      cmd = %{read_keys: ["x", "x"], write_keys: ["y", "y"]}
      probe = %{read_keys: ["y"], write_keys: ["x"]}
      d = ConflictDetector.record(ConflictDetector.new(), id, cmd, 3)
      assert length(d.key_readers["x"]) == 1
      assert length(d.key_writers["y"]) == 1
      assert ConflictDetector.find_conflicts(d, probe, {"other", 1}) == {MapSet.new([id]), 4}
      cleared = ConflictDetector.record(d, id, nil, 5)
      assert ConflictDetector.find_conflicts(cleared, probe, {"other", 1}) == {MapSet.new(), 1}
    end
  end

  describe "Single-Node Replica" do
    test "commits transactions immediately" do
      {:ok, queue} = ExecutionQueue.start_link()
      {:ok, replica} = Replica.start_link(replica_id: "node1", peers: [], execution_queue: queue)

      cmd = Types.make_command("tx1", [{:write, "foo", "bar"}])
      assert {:ok, {"node1", 1}, :committed} = Replica.propose(replica, cmd)

      inst = Replica.get_instance(replica, {"node1", 1})
      assert inst.status == :committed

      # Verify delivered to execution queue
      assert ExecutionQueue.get_execution_order(queue) == [{"node1", 1}]
    end
  end

  describe "Multi-Node Cluster (3 Replicas)" do
    test "executes 1-RTT fast path on independent keys" do
      {:ok, q1} = ExecutionQueue.start_link()
      {:ok, q2} = ExecutionQueue.start_link()
      {:ok, q3} = ExecutionQueue.start_link()

      # Direct in-process delivery via transport_fn

      transport_fn = fn target, msg ->
        target_pid =
          case target do
            "n1" -> Process.whereis(:test_r1)
            "n2" -> Process.whereis(:test_r2)
            "n3" -> Process.whereis(:test_r3)
            pid when is_pid(pid) -> pid
          end

        if target_pid, do: send(target_pid, {:msg, msg})
      end

      {:ok, r1} =
        Replica.start_link(
          name: :test_r1,
          replica_id: "n1",
          peers: ["n2", "n3"],
          execution_queue: q1,
          transport_fn: transport_fn
        )

      {:ok, r2} =
        Replica.start_link(
          name: :test_r2,
          replica_id: "n2",
          peers: ["n1", "n3"],
          execution_queue: q2,
          transport_fn: transport_fn
        )

      {:ok, r3} =
        Replica.start_link(
          name: :test_r3,
          replica_id: "n3",
          peers: ["n1", "n2"],
          execution_queue: q3,
          transport_fn: transport_fn
        )

      cmd1 = Types.make_command("tx1", [{:write, "alpha", 1}])
      assert {:ok, {"n1", 1}, :committed} = Replica.propose(r1, cmd1)

      # Verify all 3 replicas learned the commit
      Process.sleep(20)
      assert Replica.get_instance(r1, {"n1", 1}).status == :committed
      assert Replica.get_instance(r2, {"n1", 1}).status == :committed
      assert Replica.get_instance(r3, {"n1", 1}).status == :committed
    end

    test "handles conflicting concurrent proposals via slow path" do
      transport_fn = fn target, msg ->
        target_pid =
          case target do
            "s1" -> Process.whereis(:test_s1)
            "s2" -> Process.whereis(:test_s2)
            "s3" -> Process.whereis(:test_s3)
          end

        if target_pid, do: send(target_pid, {:msg, msg})
      end

      {:ok, s1} =
        Replica.start_link(
          name: :test_s1,
          replica_id: "s1",
          peers: ["s2", "s3"],
          transport_fn: transport_fn
        )

      {:ok, s2} =
        Replica.start_link(
          name: :test_s2,
          replica_id: "s2",
          peers: ["s1", "s3"],
          transport_fn: transport_fn
        )

      {:ok, _s3} =
        Replica.start_link(
          name: :test_s3,
          replica_id: "s3",
          peers: ["s1", "s2"],
          transport_fn: transport_fn
        )

      cmd_a = Types.make_command("tx_a", [{:write, "shared_key", 100}])
      cmd_b = Types.make_command("tx_b", [{:write, "shared_key", 200}])

      # Propose concurrently from two different replicas
      task_a = Task.async(fn -> Replica.propose(s1, cmd_a) end)
      task_b = Task.async(fn -> Replica.propose(s2, cmd_b) end)

      assert {:ok, {"s1", 1}, :committed} = Task.await(task_a)
      assert {:ok, {"s2", 1}, :committed} = Task.await(task_b)

      # Both transactions committed successfully
      Process.sleep(20)
      assert Replica.get_instance(s1, {"s1", 1}).status == :committed
      assert Replica.get_instance(s2, {"s2", 1}).status == :committed
    end
  end

  describe "Finalized instance stability" do
    test "late phase messages cannot replace a committed instance or replay its execution" do
      owner = self()
      transport = fn _peer, msg -> send(owner, {:wire, msg}) end
      {:ok, replica} =
        Replica.start_link(replica_id: "n1", peers: ["n2"], execution_queue: owner,
          transport_fn: transport)

      cmd = Types.make_command("original", [{:write, "k", 1}])
      changed = Types.make_command("late", [{:write, "k", 2}])
      # Finalize through a configured peer so the subsequent late phase
      # rejection still tests the actual finalized-value boundary.
      task = Task.async(fn -> Replica.propose(replica, cmd) end)
      assert_receive {:wire, {:preaccept, "n1", id, initial, ^cmd, seq, deps}}
      Replica.deliver_message(replica, {:preaccept_ok, "n2", id, initial, seq, deps})
      assert {:ok, ^id, :committed} = Task.await(task)
      assert_receive {:enqueue_committed, ^id, ^cmd, ^seq, ^deps}
      assert_receive {:wire, {:commit, "n1", ^id, ^cmd, ^seq, ^deps}}
      original = Replica.get_instance(replica, id)
      ballot = Ballot.next_ballot(original.ballot, "n2")

      Replica.deliver_message(replica, {:preaccept, "n2", id, ballot, changed, 90, MapSet.new()})
      assert Replica.get_instance(replica, id) == original
      assert_receive {:wire, {:preaccept_reject, "n1", ^id, _}}

      Replica.deliver_message(replica, {:accept, "n2", id, ballot, changed, 91, MapSet.new()})
      assert Replica.get_instance(replica, id) == original
      assert_receive {:wire, {:accept_reject, "n1", ^id, _}}

      Replica.deliver_message(replica, {:commit, "n2", id, changed, 92, MapSet.new()})
      assert Replica.get_instance(replica, id) == original
      Replica.deliver_message(replica, {:commit, "n2", id, cmd, seq, deps})
      assert Replica.get_instance(replica, id) == original
      refute_receive {:enqueue_committed, ^id, _, _, _}, 20

      # Exercise the terminal executed representation directly; this replica
      # does not itself receive execution-queue completion notifications.
      executed = Helix.Consensus.Instance.transition_to_executed(original)
      :sys.replace_state(replica, fn state ->
        %{state | instances: Map.put(state.instances, id, executed)}
      end)
      Replica.deliver_message(replica, {:preaccept, "n2", id, ballot, changed, 93, MapSet.new()})
      assert Replica.get_instance(replica, id) == executed
      Replica.deliver_message(replica, {:accept, "n2", id, ballot, changed, 94, MapSet.new()})
      assert Replica.get_instance(replica, id) == executed
      Replica.deliver_message(replica, {:commit, "n2", id, cmd, seq, deps})
      assert Replica.get_instance(replica, id) == executed
      refute_receive {:enqueue_committed, ^id, _, _, _}, 20
    end
  end

  describe "Execution Queue" do
    test "delivers committed instances in deterministic dependency order" do
      test_pid = self()
      {:ok, queue} = ExecutionQueue.start_link(subscriber: test_pid)

      id1 = {"n1", 1}
      id2 = {"n2", 1}
      id3 = {"n1", 2}

      cmd1 = Types.make_command("tx1", [{:write, "k1", 1}])
      cmd2 = Types.make_command("tx2", [{:write, "k1", 2}])
      cmd3 = Types.make_command("tx3", [{:write, "k1", 3}])

      # id3 depends on id2, id2 depends on id1
      ExecutionQueue.enqueue_committed(queue, id3, cmd3, 3, MapSet.new([id2]))
      ExecutionQueue.enqueue_committed(queue, id2, cmd2, 2, MapSet.new([id1]))
      ExecutionQueue.enqueue_committed(queue, id1, cmd1, 1, MapSet.new())

      # Wait for execution drainage
      ExecutionQueue.drain(queue)

      order = ExecutionQueue.get_execution_order(queue)
      assert order == [id1, id2, id3]
    end
  end

  @members ["n1", "n2", "n3"]
  @slot {"n1", 5}
  @round {0, 9, "n3"}

  defp promise(from, status, voted, cmd, seq, deps \\ MapSet.new()) do
    {:prepare_ok, from, @slot, @round, status, voted, cmd, seq, deps}
  end

  describe "Recovery Logic" do
    test "legacy unscoped responses cannot authorize a decision" do
      old = Types.make_command("old", [{:write, "k", 1}])
      new = Types.make_command("new", [{:write, "k", 2}])
      replies = [%{status: :accepted, ballot: {0, 1, "n1"}, cmd: old, seq: 3, deps: MapSet.new()},
                 %{status: :accepted, ballot: {0, 8, "n2"}, cmd: new, seq: 7, deps: MapSet.new()}]
      assert {:error, :membership_required} = Recovery.decide_recovery_state(replies, 3)
      assert {:error, :membership_required} = Recovery.decide_recovery_state([], 3)
    end

    test "chooses the highest accepted ballot regardless of arrival order" do
      old = Types.make_command("old", [{:write, "k", 1}])
      new = Types.make_command("new", [{:write, "k", 2}])
      low = promise("n1", :accepted, {0, 1, "n1"}, old, 3)
      high = promise("n2", :accepted, {0, 8, "n2"}, new, 7, MapSet.new([{"n1", 2}]))
      empty = promise("n3", :empty, nil, nil, 0)
      expected = {:accept, new, 7, MapSet.new([{"n1", 2}])}
      for a <- [low, high, empty], b <- [low, high, empty] -- [a] do
        [c] = [low, high, empty] -- [a,b]
        assert Recovery.decide_recovery_state([a,b,c], @members, @slot, @round) == expected
      end
    end

    test "requires distinct fixed members answering the exact instance and ballot" do
      cmd = Types.make_command("tx", [{:write, "k", 1}])
      a = promise("n1", :accepted, {0,1,"n1"}, cmd, 1)
      b = promise("n2", :empty, nil, nil, 0)
      assert {:error, :insufficient_quorum} = Recovery.decide_recovery_state([a,a], @members,@slot,@round)
      assert {:error, :invalid_reply} = Recovery.decide_recovery_state([a,put_elem(b,1,"out")], @members,@slot,@round)
      assert {:error, :invalid_reply} = Recovery.decide_recovery_state([a,put_elem(b,2,{"n1",6})], @members,@slot,@round)
      assert {:error, :invalid_reply} = Recovery.decide_recovery_state([a,put_elem(b,3,{0,8,"n3"})], @members,@slot,@round)
      assert {:error, :invalid_reply} = Recovery.decide_recovery_state([a,put_elem(a,5,{0,10,"n3"}),b], @members,@slot,@round)
      assert {:error, :invalid_membership} = Recovery.decide_recovery_state([a,b], ["n1","n1","n3"],@slot,@round)
      assert {:accept,^cmd,1,_} = Recovery.decide_recovery_state([a,a,b], @members,@slot,@round)
      assert {:error, :conflicting_sender} = Recovery.decide_recovery_state([a,put_elem(a,7,2),b], @members,@slot,@round)
    end

    test "contradictory highest accepted and finalized triples are not recoverable" do
      first = Types.make_command("first", [{:write, "k", 1}])
      other = Types.make_command("other", [{:write, "k", 2}])
      ballot = {0, 6, "n2"}
      a = promise("n1", :accepted, ballot, first, 1)
      b = promise("n2", :accepted, ballot, other, 1)
      assert {:error, :conflicting_accepted} = Recovery.decide_recovery_state([a,b], @members,@slot,@round)
      c = promise("n1", :committed, nil, first, 1)
      d = promise("n2", :executed, nil, other, 1)
      assert {:error, :conflicting_committed} = Recovery.decide_recovery_state([c,d],@members,@slot,@round)
      e = promise("n2", :executed, nil, first, 1)
      assert {:commit,^first,1,_} = Recovery.decide_recovery_state([c,e],@members,@slot,@round)
    end

    test "does not manufacture no-op or preaccept recovery from partial evidence" do
      cmd = Types.make_command("pre", [{:write, "k", 1}])
      a = promise("n1", :empty, nil, nil, 0)
      b = promise("n2", :empty, nil, nil, 0)
      assert {:error, :requires_preaccept_recovery} = Recovery.decide_recovery_state([a,b],@members,@slot,@round)
      p = promise("n2", :preaccepted, {0, 8, "n2"}, cmd, 2)
      assert {:error, :requires_preaccept_recovery} = Recovery.decide_recovery_state([a,p],@members,@slot,@round)
      accepted = promise("n1", :accepted, {0, 1, "n1"}, cmd, 1)
      assert {:error, :requires_preaccept_recovery} = Recovery.decide_recovery_state([accepted,p],@members,@slot,@round)
      assert {:error, :membership_required} = Recovery.decide_recovery_state([], 3)
      assert {:error, :membership_required} = Recovery.decide_recovery_state([%{status: :committed, cmd: cmd, seq: 1, deps: MapSet.new()}], 3)
    end

    test "consumes the actual prepare replies from two native replica actors" do
      observer = self()
      transport = fn peer, msg -> send(observer, {:wire, peer, msg}) end
      {:ok, r1} = Replica.start_link(replica_id: "n1", peers: ["n2","n3"], transport_fn: transport)
      {:ok, r2} = Replica.start_link(replica_id: "n2", peers: ["n1","n3"], transport_fn: transport)
      low = Types.make_command("low", [{:write, "k", 1}])
      high = Types.make_command("high", [{:write, "k", 2}])
      deps = MapSet.new([{"n1", 2}])
      Replica.deliver_message(r1, {:accept,"n2",@slot,{0,1,"n2"},low,3,MapSet.new()})
      Replica.deliver_message(r2, {:accept,"n1",@slot,{0,8,"n1"},high,7,deps})
      assert_receive {:wire,"n2",{:accept_ok,"n1",@slot,{0,1,"n2"}}}
      assert_receive {:wire,"n1",{:accept_ok,"n2",@slot,{0,8,"n1"}}}
      Replica.deliver_message(r1,{:prepare,"n3",@slot,@round})
      Replica.deliver_message(r2,{:prepare,"n3",@slot,@round})
      assert_receive {:wire,"n3",{:prepare_ok,"n1",@slot,@round,:accepted,_,_,_,_}=one}
      assert_receive {:wire,"n3",{:prepare_ok,"n2",@slot,@round,:accepted,_,_,_,_}=two}
      assert {:accept,^high,7,^deps} = Recovery.decide_recovery_state([one,two],@members,@slot,@round)
    end
  end
end
