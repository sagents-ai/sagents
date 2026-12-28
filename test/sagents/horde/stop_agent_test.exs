defmodule Sagents.Horde.StopAgentTest do
  @moduledoc """
  `Sagents.AgentsDynamicSupervisor.stop_agent/1` stops an agent from any node in
  the cluster, including one whose registry replica already names the agent
  while its supervisor CRDT does not yet hold the child.

  Run with: mix test --include cluster
  """
  use ExUnit.Case, async: false

  @moduletag :cluster

  @attempts 10

  setup_all do
    LocalCluster.start()

    unless Node.alive?() do
      raise "Distributed Erlang did not start. Run `epmd -daemon` and retry."
    end

    {:ok, cluster} =
      LocalCluster.start_link(2,
        environment: [sagents: [distribution: :horde, horde: [members: :participation]]]
      )

    {:ok, nodes} = LocalCluster.nodes(cluster)

    for node <- nodes do
      {:ok, _pid} = :rpc.call(node, Sagents.ClusterTestHelper, :start_supervisor, [])
    end

    # Let :pg participation and the Horde CRDTs converge before placing agents.
    Process.sleep(2_000)

    on_exit(fn -> LocalCluster.stop(cluster) end)

    %{nodes: nodes}
  end

  test "stops an agent the moment another node's registry names it", %{nodes: [node1, node2]} do
    for attempt <- 1..@attempts do
      agent_id = "stop-agent-test-#{attempt}-#{System.unique_integer([:positive])}"

      # Start from node1 and stop from node2, and the reverse, so the agent is
      # placed on the far side of the stopping node at least some of the time.
      {start_node, stop_node} = if rem(attempt, 2) == 0, do: {node1, node2}, else: {node2, node1}

      stopper =
        Task.async(fn ->
          :rpc.call(stop_node, Sagents.ClusterTestHelper, :stop_agent_when_visible, [agent_id])
        end)

      # Not start_agent_sync/1: the stop can land before the AgentServer
      # registers, and the sync start would then wait out its timeout.
      assert {:ok, _sup_pid} =
               :rpc.call(start_node, Sagents.ClusterTestHelper, :start_agent, [
                 agent_id,
                 :start_agent
               ])

      assert {:ok, pid} = Task.await(stopper, 10_000)
      assert is_pid(pid)

      refute :rpc.call(node(pid), Process, :alive?, [pid]),
             "attempt #{attempt}: stop_agent/1 on #{stop_node} returned :ok for an agent " <>
               "on #{node(pid)} that is still running"
    end
  end

  test "AgentServer.stop/1 stops the whole tree from any node", %{nodes: [node1, node2]} do
    for attempt <- 1..@attempts do
      agent_id = "stop-server-test-#{attempt}-#{System.unique_integer([:positive])}"
      {start_node, stop_node} = if rem(attempt, 2) == 0, do: {node1, node2}, else: {node2, node1}

      assert {:ok, supervisor} =
               :rpc.call(start_node, Sagents.ClusterTestHelper, :start_agent, [agent_id])

      wait_until_visible(stop_node, agent_id)
      assert :ok = :rpc.call(stop_node, Sagents.AgentServer, :stop, [agent_id])
      refute :rpc.call(node(supervisor), Process, :alive?, [supervisor])

      # The name is free, so the agent can start again straight away.
      assert {:ok, _supervisor} =
               :rpc.call(stop_node, Sagents.ClusterTestHelper, :start_agent, [agent_id])

      assert {:ok, server} = :rpc.call(stop_node, Sagents.AgentServer, :fetch_pid, [agent_id])
      assert :rpc.call(node(server), Process, :alive?, [server])
    end
  end

  # The supervisor and the server register separately, and each reaches the
  # other node's replica on its own.
  defp wait_until_visible(node, agent_id, attempts \\ 500) do
    with {:ok, _supervisor} <- :rpc.call(node, Sagents.AgentSupervisor, :get_pid, [agent_id]),
         {:ok, _server} <- :rpc.call(node, Sagents.AgentServer, :fetch_pid, [agent_id]) do
      :ok
    else
      _not_yet when attempts > 0 ->
        Process.sleep(10)
        wait_until_visible(node, agent_id, attempts - 1)

      _not_yet ->
        flunk("#{agent_id} did not become visible on #{node}")
    end
  end
end
