defmodule Sagents.StopThenStartTest do
  @moduledoc """
  Stopping an agent stops its whole process tree, which frees its name for the
  next start.
  """
  use Sagents.BaseCase, async: false

  alias LangChain.ChatModels.ChatAnthropic
  alias Sagents.{Agent, AgentServer, AgentSupervisor, AgentsDynamicSupervisor, Session}

  setup do
    agent_id = "stop-start-#{System.unique_integer([:positive])}"

    {:ok, agent} =
      Agent.new(
        %{
          agent_id: agent_id,
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-6", api_key: "unused"}),
          base_system_prompt: "Answer briefly.",
          middleware: []
        },
        replace_default_middleware: true
      )

    %{agent_id: agent_id, agent: agent}
  end

  defp start_agent(ctx) do
    opts = [agent_id: ctx.agent_id, agent: ctx.agent, startup_timeout: 2_000]
    {:ok, supervisor} = AgentsDynamicSupervisor.start_agent_sync(opts)
    on_exit(fn -> AgentsDynamicSupervisor.stop_agent(ctx.agent_id) end)

    %{opts: opts, supervisor: supervisor}
  end

  describe "an agent under AgentsDynamicSupervisor" do
    setup :start_agent

    test "can start again right after Session.stop/2", ctx do
      config = %{agent_id_fun: & &1}

      for _attempt <- 1..50 do
        assert {:ok, :stopped} = Session.stop(config, ctx.agent_id)
        assert {:ok, _supervisor} = AgentsDynamicSupervisor.start_agent_sync(ctx.opts)
      end

      assert {:ok, :stopped} = Session.stop(config, ctx.agent_id)
      assert {:ok, :not_running} = Session.stop(config, ctx.agent_id)
    end

    test "has no supervisor left when AgentServer.stop/1 returns", ctx do
      ref = Process.monitor(ctx.supervisor)
      :ok = AgentServer.stop(ctx.agent_id)

      # `:normal` leaves a process linked to the supervisor alone.
      assert_received {:DOWN, ^ref, :process, _pid, :normal}
      refute ctx.agent_id in AgentsDynamicSupervisor.list_agents()
    end

    test "is restarted under the same supervisor after a crash", ctx do
      {:ok, server} = AgentServer.fetch_pid(ctx.agent_id)
      ref = Process.monitor(server)
      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, ^server, :killed}

      # Answers once the supervisor has handled the exit.
      assert [_sub_agents, {AgentServer, restarted, _type, _modules}] =
               Supervisor.which_children(ctx.supervisor)

      assert is_pid(restarted) and restarted != server
      assert {:ok, ctx.supervisor} == AgentSupervisor.get_pid(ctx.agent_id)
    end
  end

  # The supervisor outlives its server for a moment during every stop. Stopping
  # only the server holds that moment open.
  describe "a start that finds a supervisor whose server has stopped" do
    setup :start_agent

    setup ctx do
      :ok = GenServer.stop(AgentServer.get_name(ctx.agent_id))
    end

    test "starts the agent again once that supervisor is gone", ctx do
      test_pid = self()

      start =
        Task.async(fn ->
          send(test_pid, :starting)
          AgentsDynamicSupervisor.start_agent_sync(ctx.opts)
        end)

      assert_receive :starting

      # Still waiting: the supervisor it found is there, with no server.
      refute Task.yield(start, 100)
      :ok = Supervisor.stop(ctx.supervisor, :normal)

      assert {:ok, supervisor} = Task.await(start)
      assert supervisor != ctx.supervisor
      assert {:ok, _server} = AgentServer.fetch_pid(ctx.agent_id)
    end

    test "gives up after the startup timeout when the supervisor stays", ctx do
      opts = Keyword.put(ctx.opts, :startup_timeout, 200)

      {elapsed_us, result} = :timer.tc(fn -> AgentsDynamicSupervisor.start_agent_sync(opts) end)

      assert {:error, :timeout_waiting_for_agent} = result
      assert elapsed_us >= 200_000
    end
  end

  describe "an agent started another way" do
    test "stays stopped under an application's own supervisor", ctx do
      child = {AgentSupervisor, agent: ctx.agent, name: AgentSupervisor.get_name(ctx.agent_id)}

      app_supervisor =
        start_supervised!(%{
          id: :app_supervisor,
          start: {Supervisor, :start_link, [[child], [strategy: :one_for_one]]},
          type: :supervisor
        })

      :ok = AgentServer.stop(ctx.agent_id)

      # Answers once the supervisor has handled the exit.
      assert [{AgentSupervisor, :undefined, _type, _modules}] =
               Supervisor.which_children(app_supervisor)
    end

    test "stops when it has no AgentSupervisor", ctx do
      server = start_supervised!({AgentServer, agent: ctx.agent})
      ref = Process.monitor(server)

      :ok = AgentServer.stop(ctx.agent_id)
      assert_received {:DOWN, ^ref, :process, ^server, :normal}
    end
  end
end
