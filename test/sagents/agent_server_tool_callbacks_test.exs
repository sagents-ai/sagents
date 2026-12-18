defmodule Sagents.AgentServerToolCallbacksTest do
  @moduledoc """
  Tests for AgentServer tool execution callback functionality.

  This verifies that the consolidated tool execution event is properly broadcast:
  {:tool_execution_update, status, tool_info}

  Where status is :executing, :completed, or :failed
  """

  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, AgentSupervisor}
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.{Message, Function}
  alias LangChain.Message.{ContentPart, ToolCall, ToolResult}

  setup :set_mimic_global

  defmodule RecordingPersistence do
    @moduledoc false
    # Sends each `update_tool_status/4` call to the registered test process.
    # The call runs in the agent's execution task, not the test process.
    @behaviour Sagents.DisplayMessagePersistence

    def register_test_process(pid), do: :persistent_term.put({__MODULE__, :pid}, pid)

    @impl true
    def save_message(_scope, _message, _context), do: {:ok, []}

    @impl true
    def update_tool_status(_scope, status, tool_info, _context) do
      send(:persistent_term.get({__MODULE__, :pid}), {:update_tool_status, status, tool_info})
      {:error, :not_found}
    end
  end

  # Helper to start agent with tools
  defp start_agent_with_tools(agent_id, tools, supervisor_opts \\ []) do
    model =
      ChatAnthropic.new!(%{
        model: "claude-sonnet-4-6",
        api_key: "test_key"
      })

    {:ok, agent} =
      Agent.new(
        %{
          agent_id: agent_id,
          model: model,
          base_system_prompt: "Test agent",
          middleware: [],
          tools: tools
        },
        replace_default_middleware: true
      )

    {:ok, _pid} =
      AgentSupervisor.start_link(
        [name: AgentSupervisor.get_name(agent_id), agent: agent] ++ supervisor_opts
      )

    # Subscribe via the new direct transport now that the agent is up.
    {:ok, _server, _ref} = AgentServer.subscribe(agent_id)

    agent_id
  end

  defp stop_agent(agent_id) do
    AgentServer.stop(agent_id)
  end

  describe "tool_execution_update :executing event" do
    test "broadcasts with display_text" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"

      tool =
        Function.new!(%{
          name: "test_tool",
          description: "A test tool",
          display_text: "Testing something",
          parameters_schema: %{type: "object", properties: %{}},
          function: fn _args, _ctx -> {:ok, "Success"} end
        })

      # First call: return tool call
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "Using tool",
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_123",
                 name: "test_tool",
                 arguments: %{"arg" => "value"}
               })
             ]
           })
         ]}
      end)

      # Second call: return plain message to end the loop
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Done!")]}
      end)

      start_agent_with_tools(agent_id, [tool])

      AgentServer.add_message(agent_id, Message.new_user!("Test"))

      # Verify consolidated tool_execution_update event
      assert_receive {:agent, {:tool_execution_update, :executing, tool_info}}

      assert tool_info.call_id == "call_123"
      assert tool_info.name == "test_tool"
      assert tool_info.display_text == "Testing something"
      assert tool_info.arguments == %{"arg" => "value"}

      # Wait for execution to complete before stopping
      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end

    test "uses friendly fallback when display_text is nil" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"

      tool =
        Function.new!(%{
          name: "web_search",
          description: "Search",
          # No display_text
          parameters_schema: %{type: "object", properties: %{}},
          function: fn _args, _ctx -> {:ok, "Results"} end
        })

      # First call: return tool call
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "Searching",
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_456",
                 name: "web_search",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      # Second call: return plain message to end the loop
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Done!")]}
      end)

      start_agent_with_tools(agent_id, [tool])

      AgentServer.add_message(agent_id, Message.new_user!("Search"))

      assert_receive {:agent, {:tool_execution_update, :executing, tool_info}}

      assert tool_info.name == "web_search"
      # Fallback: "web_search" -> "Web search"
      assert tool_info.display_text == "Web search"

      # Wait for execution to complete before stopping
      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end
  end

  describe "tool_execution_update :completed event" do
    test "broadcasts when tool succeeds" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"

      tool =
        Function.new!(%{
          name: "success_tool",
          description: "Succeeds",
          display_text: "Succeeding",
          parameters_schema: %{type: "object", properties: %{}},
          function: fn _args, _ctx -> {:ok, "Success result"} end
        })

      # First call: return tool call
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "OK",
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_789",
                 name: "success_tool",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      # Second call: return plain message to end the loop
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Done!")]}
      end)

      start_agent_with_tools(agent_id, [tool])

      AgentServer.add_message(agent_id, Message.new_user!("Test"))

      # Should get both executing and completed
      assert_receive {:agent, {:tool_execution_update, :executing, _}}
      assert_receive {:agent, {:tool_execution_update, :completed, tool_info}}

      assert tool_info.call_id == "call_789"
      assert tool_info.name == "success_tool"
      assert is_binary(tool_info.result)

      # Wait for execution to complete before stopping
      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end

    test "carries the result's display_data to subscribers and persistence" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"
      RecordingPersistence.register_test_process(self())

      candidates = %{
        candidates: [
          %{id: 12, title: "Chapter 3", date: ~D[2026-12-01]},
          %{id: 15, title: "Chapter 4", date: ~D[2026-12-03]}
        ]
      }

      tool =
        Function.new!(%{
          name: "find_tool",
          description: "Finds candidates",
          parameters_schema: %{type: "object", properties: %{}},
          function: fn _args, _ctx ->
            {:ok,
             %ToolResult{
               content: [ContentPart.text!("Found 2 matches")],
               display_data: candidates
             }}
          end
        })

      expect_single_tool_call("call_find", "find_tool")

      start_agent_with_tools(agent_id, [tool], display_message_persistence: RecordingPersistence)

      AgentServer.add_message(agent_id, Message.new_user!("Find it"))

      assert_receive {:agent,
                      {:tool_execution_update, :completed,
                       %{call_id: "call_find", name: "find_tool", display_data: ^candidates}}}

      assert_receive {:update_tool_status, :completed,
                      %{call_id: "call_find", display_data: ^candidates}}

      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end

    test "carries a nil display_data, not processed_content, when the tool sets none" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"
      RecordingPersistence.register_test_process(self())

      tool =
        Function.new!(%{
          name: "internal_tool",
          description: "Returns native data for the application",
          parameters_schema: %{type: "object", properties: %{}},
          function: fn _args, _ctx -> {:ok, "Done", %{internal: :not_for_display}} end
        })

      expect_single_tool_call("call_internal", "internal_tool")

      start_agent_with_tools(agent_id, [tool], display_message_persistence: RecordingPersistence)

      AgentServer.add_message(agent_id, Message.new_user!("Go"))

      assert_receive {:agent,
                      {:tool_execution_update, :completed, %{call_id: "call_internal"} = info}}

      assert %{display_data: nil} = info
      refute Map.has_key?(info, :processed_content)

      assert_receive {:update_tool_status, :completed,
                      %{call_id: "call_internal", display_data: nil}}

      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end
  end

  # The model calls `tool_name` once, then answers in plain text.
  defp expect_single_tool_call(call_id, tool_name) do
    expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
      {:ok,
       [
         Message.new_assistant!(%{
           content: "Calling",
           tool_calls: [ToolCall.new!(%{call_id: call_id, name: tool_name, arguments: %{}})]
         })
       ]}
    end)

    expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
      {:ok, [Message.new_assistant!("Done!")]}
    end)
  end

  describe "tool_execution_update :failed event" do
    test "broadcasts when tool fails" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"

      tool =
        Function.new!(%{
          name: "failing_tool",
          description: "Fails",
          display_text: "Trying",
          parameters_schema: %{type: "object", properties: %{}},
          function: fn _args, _ctx -> {:error, "Tool error"} end
        })

      # First call: return tool call
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "Trying",
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_fail",
                 name: "failing_tool",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      # Second call: return plain message to end the loop
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Done!")]}
      end)

      start_agent_with_tools(agent_id, [tool])

      AgentServer.add_message(agent_id, Message.new_user!("Test"))

      # Should get executing but then failed
      assert_receive {:agent, {:tool_execution_update, :executing, _}}
      assert_receive {:agent, {:tool_execution_update, :failed, tool_info}}

      assert tool_info.call_id == "call_fail"
      assert is_binary(tool_info.error)

      # Wait for execution to complete before stopping
      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end

    test "broadcasts for non-existent tool" do
      agent_id = "test-#{:erlang.unique_integer([:positive])}"

      # First call: return tool call for non-existent tool
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "Using",
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_invalid",
                 name: "nonexistent_tool",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      # Second call: return plain message to end the loop
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Done!")]}
      end)

      # No tools!
      start_agent_with_tools(agent_id, [])

      AgentServer.add_message(agent_id, Message.new_user!("Test"))

      # Should get failed event for invalid tool
      assert_receive {:agent, {:tool_execution_update, :failed, tool_info}}

      assert tool_info.call_id == "call_invalid"
      assert tool_info.error =~ "tool not found"

      # Wait for execution to complete before stopping
      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      stop_agent(agent_id)
    end
  end
end
