defmodule Sagents.AgentServerStopMidTurnTest do
  @moduledoc """
  An AgentServer that stops during a turn waits for the turn, persists the
  messages it finished, and ends it when it takes longer.

  The server is suspended before the turn is released, so what the turn sends
  is still in the server's mailbox when `terminate/2` runs. A suspended process
  still handles a stop.
  """
  use Sagents.BaseCase, async: false
  use Mimic

  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Function
  alias LangChain.Message
  alias LangChain.Message.ToolCall
  alias Sagents.{Agent, AgentServer, SubAgentsDynamicSupervisor, TestAgentPersistence}

  setup :set_mimic_global

  setup do
    TestAgentPersistence.setup()
    on_exit(fn -> Application.delete_env(:sagents, :turn_shutdown_timeout) end)
  end

  # The first model call asks for a tool and the second answers. Each is held
  # until the test releases it, or until the test process exits.
  defp start_turn(turn_shutdown_timeout) do
    Application.put_env(:sagents, :turn_shutdown_timeout, turn_shutdown_timeout)
    test_pid = self()

    stub(ChatAnthropic, :call, fn _model, messages, _tools ->
      ref = Process.monitor(test_pid)
      send(test_pid, {:model_called, self()})

      receive do
        :continue -> :ok
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      end

      if Enum.any?(messages, &(&1.role == :tool)) do
        {:ok, [Message.new_assistant!("finished")]}
      else
        call = ToolCall.new!(%{call_id: "call_1", name: "lookup", arguments: %{}})
        {:ok, [Message.new_assistant!(%{tool_calls: [call], status: :complete})]}
      end
    end)

    lookup =
      Function.new!(%{
        name: "lookup",
        description: "Look up a value",
        function: fn _args, _context -> {:ok, "found"} end
      })

    agent_id = "stop-mid-turn-#{System.unique_integer([:positive])}"

    {:ok, agent} =
      Agent.new(
        %{
          agent_id: agent_id,
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-6", api_key: "unused"}),
          base_system_prompt: "Answer briefly.",
          middleware: [],
          tools: [lookup]
        },
        replace_default_middleware: true
      )

    server =
      start_supervised!(
        {AgentServer,
         agent: agent, conversation_id: agent_id, agent_persistence: TestAgentPersistence}
      )

    :ok = AgentServer.add_message(agent_id, Message.new_user!("hi"))
    assert_receive {:model_called, task}, 2_000
    {agent_id, server, task}
  end

  # Lets the turn finish its tool call while the server handles no messages, and
  # returns once the turn is held in its second model call.
  defp finish_tool_call(server, task) do
    :ok = :sys.suspend(server)
    send(task, :continue)
    assert_receive {:model_called, ^task}, 2_000
  end

  defp persisted_roles(agent_id, lifecycle) do
    for {_id, _scope, data, %{lifecycle: ^lifecycle}} <-
          TestAgentPersistence.get_calls_for(agent_id),
        do: Enum.map(data["state"]["messages"], & &1["role"])
  end

  test "messages finished during the wait are persisted" do
    {agent_id, server, task} = start_turn(50)
    finish_tool_call(server, task)

    :ok = AgentServer.stop(agent_id)

    assert persisted_roles(agent_id, :on_shutdown) == [["user", "assistant", "tool"]]
  end

  test "a turn that outlasts the wait is ended" do
    {agent_id, _server, task} = start_turn(50)
    ref = Process.monitor(task)

    :ok = AgentServer.stop(agent_id)

    assert_receive {:DOWN, ^ref, :process, ^task, :killed}, 2_000
  end

  test "the sub-agents of a turn that outlasts the wait are ended" do
    {agent_id, _server, _task} = start_turn(50)
    supervisor = start_supervised!({SubAgentsDynamicSupervisor, agent_id: agent_id})

    # Stands in for a sub-agent that is blocked in a model call.
    {:ok, sub_agent} =
      DynamicSupervisor.start_child(supervisor, {Task, fn -> Process.sleep(:infinity) end})

    ref = Process.monitor(sub_agent)

    :ok = AgentServer.stop(agent_id)

    assert_receive {:DOWN, ^ref, :process, ^sub_agent, :shutdown}, 2_000
  end

  test "a turn that finishes within the wait is persisted as completed" do
    {agent_id, server, task} = start_turn(5_000)
    finish_tool_call(server, task)
    send(task, :continue)

    :ok = AgentServer.stop(agent_id)

    assert persisted_roles(agent_id, :on_completion) == [
             ["user", "assistant", "tool", "assistant"]
           ]
  end

  # A server that crashes while it handles the end of a turn has already taken
  # the task's messages, so none is left to tell it that the task is gone.
  describe "a server that crashes after its turn has ended" do
    setup do
      %{turn_shutdown_timeout: 10_000}
    end

    @tag capture_log: true
    test "does not wait when saving fails during a cancel", %{turn_shutdown_timeout: timeout} do
      {agent_id, server, _task} = start_turn(timeout)
      fail_persist(:on_cancel)
      ref = Process.monitor(server)

      # The caller learns that the server failed, not that it is still working.
      assert {:error, {:outcome_unknown, _reason}} = AgentServer.cancel(agent_id)
      assert_receive {:DOWN, ^ref, :process, ^server, {%RuntimeError{}, _stack}}, 2_000
    end

    @tag capture_log: true
    test "does not wait when saving fails as the turn completes", %{
      turn_shutdown_timeout: timeout
    } do
      {_agent_id, server, task} = start_turn(timeout)
      fail_persist(:on_completion)
      ref = Process.monitor(server)

      send(task, :continue)
      assert_receive {:model_called, ^task}, 2_000
      send(task, :continue)

      assert_receive {:DOWN, ^ref, :process, ^server, {%RuntimeError{}, _stack}}, 2_000
    end
  end

  defp fail_persist(lifecycle) do
    stub(TestAgentPersistence, :persist_state, fn
      _scope, _data, %{lifecycle: ^lifecycle} -> raise "the database is unavailable"
      _scope, _data, _context -> :ok
    end)
  end

  test "stopping through the supervisor persists the same messages" do
    {agent_id, server, task} = start_turn(50)
    finish_tool_call(server, task)

    :ok = stop_supervised(AgentServer)

    assert persisted_roles(agent_id, :on_shutdown) == [["user", "assistant", "tool"]]
  end
end
