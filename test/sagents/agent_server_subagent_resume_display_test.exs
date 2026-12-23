defmodule Sagents.AgentServerSubagentResumeDisplayTest do
  @moduledoc """
  When a sub-agent paused for approval is resumed and finishes, the parent's
  `task` call is reported as `:completed` (or `:failed`) and its persisted
  placeholder result is resolved with the sub-agent's real result. Both happen
  before the parent agent continues its turn. A sub-agent that pauses again
  reports nothing until it finishes.
  """
  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, AgentSupervisor, SubAgent, SubAgentServer}
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.{Function, Message}
  alias LangChain.Message.ToolCall

  setup :set_mimic_global

  defmodule RecordingPersistence do
    @moduledoc false
    @behaviour Sagents.DisplayMessagePersistence

    def register_test_process(pid), do: :persistent_term.put({__MODULE__, :pid}, pid)
    defp test_pid, do: :persistent_term.get({__MODULE__, :pid})

    @impl true
    def save_message(_scope, %Message{role: role}, _context) do
      send(test_pid(), {:persisted, :save_message, role})
      {:ok, []}
    end

    @impl true
    def update_tool_status(_scope, status, tool_info, _context) do
      send(test_pid(), {:persisted, :update_tool_status, status, tool_info})
      {:error, :not_found}
    end

    @impl true
    def resolve_tool_result(_scope, tool_call_id, content, _context) do
      send(test_pid(), {:persisted, :resolve_tool_result, tool_call_id, content})
      {:error, :not_found}
    end
  end

  setup do
    RecordingPersistence.register_test_process(self())
    :ok
  end

  defp writer do
    SubAgent.Config.new!(%{
      name: "writer",
      description: "Writes files",
      system_prompt: "You write files.",
      tools: [
        Function.new!(%{
          name: "file_write",
          description: "Write a file",
          function: fn _args, _context -> {:ok, "written"} end
        })
      ],
      interrupt_on: %{"file_write" => true}
    })
  end

  defp parent_agent do
    Agent.new!(
      %{
        agent_id: "resume-display-#{System.unique_integer([:positive])}",
        model: ChatAnthropic.new!(%{model: "claude-sonnet-4-6", api_key: "test_key"}),
        base_system_prompt: "You delegate tasks to sub-agents."
      },
      subagent_opts: [subagents: [writer()]]
    )
  end

  defp task_call do
    Message.new_assistant!(%{
      tool_calls: [
        ToolCall.new!(%{
          call_id: "parent_tc",
          name: "task",
          arguments: %{"task_name" => "writer", "instructions" => "Write it."}
        })
      ]
    })
  end

  defp file_write_call(call_id) do
    Message.new_assistant!(%{
      tool_calls: [ToolCall.new!(%{call_id: call_id, name: "file_write", arguments: %{}})]
    })
  end

  # Model responses in order; the last one repeats.
  defp stub_model(responses) do
    calls = :counters.new(1, [:atomics])

    stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
      :counters.add(calls, 1, 1)
      index = min(:counters.get(calls, 1), length(responses)) - 1
      {:ok, Enum.at(responses, index)}
    end)
  end

  defp start_parent(opts \\ []) do
    agent = parent_agent()

    start_supervised!(
      {AgentSupervisor, [name: AgentSupervisor.get_name(agent.agent_id), agent: agent] ++ opts}
    )

    {:ok, _server, _ref} = AgentServer.subscribe(agent.agent_id)
    agent.agent_id
  end

  defp with_persistence,
    do: [conversation_id: "conv-1", display_message_persistence: RecordingPersistence]

  defp interrupt(agent_id) do
    :ok = AgentServer.add_message(agent_id, Message.new_user!("Write a file"))
    assert_receive {:agent, {:status_changed, :interrupted, _}}, 5_000
    assert_receive {:persisted, :update_tool_status, :interrupted, %{call_id: "parent_tc"}}
    # Start the resume from an empty record of persistence calls.
    persisted_in_order()
  end

  # The persistence calls already in the mailbox, oldest first, without the tag.
  defp persisted_in_order do
    receive do
      {:persisted, call, a} -> [{call, a} | persisted_in_order()]
      {:persisted, call, a, b} -> [{call, a, b} | persisted_in_order()]
    after
      0 -> []
    end
  end

  # The persistence calls in arrival order, up to and including `last`.
  defp persisted_until(last) do
    call =
      receive do
        {:persisted, call, a} -> {call, a}
        {:persisted, call, a, b} -> {call, a, b}
      after
        5_000 -> flunk("no persistence call #{inspect(last)} arrived")
      end

    if call == last, do: [call], else: [call | persisted_until(last)]
  end

  describe "a sub-agent that finishes after approval" do
    test "reports the task call completed with the sub-agent's result before the parent continues" do
      agent_id = start_parent(with_persistence())

      stub_model([
        task_call(),
        file_write_call("sub_tc_1"),
        Message.new_assistant!(%{content: "Done."})
      ])

      interrupt(agent_id)

      :ok = AgentServer.resume(agent_id, [%{type: :approve}])

      assert_receive {:agent,
                      {:tool_execution_update, :completed, %{call_id: "parent_tc"} = info}},
                     5_000

      assert %{name: "task", result: "Done.", display_data: nil} = info

      # The parent's own reply is saved only after the task call is resolved.
      assert [
               {:update_tool_status, :completed, %{call_id: "parent_tc"}},
               {:resolve_tool_result, "parent_tc", "Done."},
               {:save_message, :assistant}
             ] = persisted_until({:save_message, :assistant})
    end

    test "reports the task call failed when the sub-agent errors on resume" do
      agent_id = start_parent(with_persistence())

      stub_model([
        task_call(),
        file_write_call("sub_tc_1"),
        Message.new_assistant!(%{content: "Done."})
      ])

      interrupt(agent_id)

      stub(SubAgentServer, :resume, fn _sub_agent_id, _decisions -> {:error, :boom} end)
      :ok = AgentServer.resume(agent_id, [%{type: :approve}])

      assert_receive {:agent, {:tool_execution_update, :failed, %{call_id: "parent_tc"} = info}},
                     5_000

      assert info.error =~ "failed"
      assert_receive {:persisted, :update_tool_status, :failed, %{call_id: "parent_tc"}}
      assert_receive {:persisted, :resolve_tool_result, "parent_tc", content}
      assert content =~ "failed"
      refute_received {:agent, {:tool_execution_update, :completed, %{call_id: "parent_tc"}}}
    end

    test "is broadcast when no display persistence is configured" do
      agent_id = start_parent()

      stub_model([
        task_call(),
        file_write_call("sub_tc_1"),
        Message.new_assistant!(%{content: "Done."})
      ])

      :ok = AgentServer.add_message(agent_id, Message.new_user!("Write a file"))
      assert_receive {:agent, {:status_changed, :interrupted, _}}, 5_000

      :ok = AgentServer.resume(agent_id, [%{type: :approve}])

      assert_receive {:agent, {:tool_execution_update, :completed, %{call_id: "parent_tc"}}},
                     5_000
    end
  end

  describe "a sub-agent that pauses again" do
    test "reports nothing for the task call until it finishes" do
      agent_id = start_parent(with_persistence())

      stub_model([
        task_call(),
        file_write_call("sub_tc_1"),
        file_write_call("sub_tc_2"),
        Message.new_assistant!(%{content: "Done."})
      ])

      interrupt(agent_id)

      :ok = AgentServer.resume(agent_id, [%{type: :approve}])
      assert_receive {:agent, {:status_changed, :interrupted, _}}, 5_000
      refute_received {:agent, {:tool_execution_update, :completed, %{call_id: "parent_tc"}}}
      refute_received {:persisted, :resolve_tool_result, "parent_tc", _content}

      :ok = AgentServer.resume(agent_id, [%{type: :approve}])

      assert_receive {:agent, {:tool_execution_update, :completed, %{call_id: "parent_tc"}}},
                     5_000

      assert_receive {:persisted, :resolve_tool_result, "parent_tc", "Done."}
    end
  end
end
