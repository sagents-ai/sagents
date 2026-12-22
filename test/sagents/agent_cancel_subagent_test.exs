defmodule Sagents.AgentCancelSubAgentTest do
  @moduledoc """
  Integration coverage for the main-agent-cancel → sub-agent-cancel contract.

  When the main agent is cancelled, every running SubAgentServer must die too
  (the parent won't consume the sub-agent's result) AND the debugger must see
  a terminal :subagent_cancelled event before the sub-agent vanishes.

  A sub-agent blocked in an LLM call cannot broadcast that event for itself, so
  the parent broadcasts a minimal one on its behalf. Resolving the sub-agent's
  id for that broadcast reads this node's registry, which is why one test here
  drives the same path with the registry refusing to answer.

  Tagged :slow because the mocked sub-agent sleeps 5 seconds; the tests assert
  it dies well before that.
  """

  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, ProcessRegistry, State, SubAgent}
  alias Sagents.RegistryUnavailableError
  alias Sagents.SubAgentsDynamicSupervisor
  alias Sagents.TestingHelpers.TestResearchMiddleware
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Function
  alias LangChain.Message
  alias LangChain.Message.ToolCall

  setup :set_mimic_global
  setup :verify_on_exit!

  setup_all do
    Mimic.copy(ChatAnthropic)
    :ok
  end

  defp test_model do
    ChatAnthropic.new!(%{model: "claude-sonnet-4-6", api_key: "test_key"})
  end

  defp make_parent_agent(agent_id, subagent_configs) do
    Agent.new!(
      %{
        agent_id: agent_id,
        model: test_model(),
        system_prompt: "You delegate tasks to sub-agents."
      },
      subagent_opts: [subagents: subagent_configs]
    )
  end

  defp slow_researcher_config do
    SubAgent.Config.new!(%{
      name: "slow-researcher",
      description: "Performs slow research",
      system_prompt: "You research things slowly.",
      tools: [
        Function.new!(%{
          name: "noop",
          description: "Placeholder tool; never actually called in this test.",
          function: fn _args, _ctx -> {:ok, "noop"} end
        })
      ]
    })
  end

  defp task_call do
    ToolCall.new!(%{
      call_id: "parent_tc_1",
      name: "task",
      arguments: %{"instructions" => "do slow research", "task_name" => "slow-researcher"}
    })
  end

  # Mock LLM: the parent's first call returns `parent_call`; the sub-agent's
  # first call sleeps 5s to simulate being stuck mid-LLM-call. A cancel that
  # fails to kill the sub-agent lets the full sleep elapse and the assertions
  # time out.
  defp stub_blocked_subagent_llm(test_pid, parent_call) do
    ChatAnthropic
    |> stub(:call, fn _model, messages, _tools ->
      is_subagent_call =
        Enum.any?(messages, fn
          %Message{role: :system, content: parts} ->
            text =
              parts
              |> List.wrap()
              |> Enum.map_join("", fn
                %{content: c} when is_binary(c) -> c
                _other -> ""
              end)

            text =~ "research things slowly"

          _other ->
            false
        end)

      if is_subagent_call do
        send(test_pid, :subagent_llm_started)
        Process.sleep(5_000)
        {:ok, [Message.new_assistant!(%{content: "done"})]}
      else
        {:ok, [Message.new_assistant!(%{tool_calls: [parent_call]})]}
      end
    end)
  end

  # Leaves the parent running with one sub-agent blocked inside its LLM call,
  # which is the state that routes cancellation through the parent's fallback
  # broadcast rather than the sub-agent's own.
  defp start_parent_with_blocked_subagent(agent_id) do
    agent = make_parent_agent(agent_id, [slow_researcher_config()])
    %{sub_pids: [sub_pid]} = start_parent_with_blocked_subagents(agent, task_call(), 1)
    %{sub_pid: sub_pid}
  end

  defp start_parent_with_blocked_subagents(agent, parent_call, count) do
    agent_id = agent.agent_id

    # Start the SubAgentsDynamicSupervisor that the SubAgent middleware needs.
    {:ok, _sup} = SubAgentsDynamicSupervisor.start_link(agent_id: agent_id)

    stub_blocked_subagent_llm(self(), parent_call)

    initial_state = State.new!(%{messages: [Message.new_user!("Research")]})

    {:ok, _server_pid} =
      AgentServer.start_link(
        agent: agent,
        initial_state: initial_state,
        name: AgentServer.get_name(agent_id)
      )

    {:ok, _server, _ref_main} = AgentServer.subscribe(agent_id)
    {:ok, _server, _ref_debug} = AgentServer.subscribe(agent_id, :debug)

    assert :ok = AgentServer.execute(agent_id)

    # Wait for every sub-agent's LLM call to actually start. This proves the
    # sub-agent processes are up and blocked inside Process.sleep(5_000).
    for _n <- 1..count, do: assert_receive(:subagent_llm_started, 2_000)

    # Find the sub-agent pids by enumerating the per-agent supervisor's children.
    sup_pid = SubAgentsDynamicSupervisor.whereis(agent_id)
    assert is_pid(sup_pid)

    sub_pids =
      for {_id, pid, :worker, _modules} <- DynamicSupervisor.which_children(sup_pid), do: pid

    assert length(sub_pids) == count

    %{sub_pids: sub_pids}
  end

  # An agent whose `research` tool starts `parallel` sub-agents in one call.
  defp start_parent_with_blocked_research(parallel) do
    agent =
      Agent.new!(
        %{
          agent_id: "parent-research-#{System.unique_integer([:positive])}",
          model: test_model(),
          middleware: [{TestResearchMiddleware, parallel: parallel}]
        },
        replace_default_middleware: true
      )

    call =
      ToolCall.new!(%{
        call_id: "research_tc_1",
        name: "research",
        arguments: %{"topic" => "wind power"}
      })

    agent
    |> start_parent_with_blocked_subagents(call, parallel)
    |> Map.put(:agent_id, agent.agent_id)
  end

  @tag :slow
  test "cancelling main agent kills running sub-agent and broadcasts :subagent_cancelled" do
    agent_id = "parent-cancel-#{System.unique_integer([:positive])}"

    %{sub_pid: sub_pid} = start_parent_with_blocked_subagent(agent_id)

    ref = Process.monitor(sub_pid)

    # Cancel the main agent.
    assert :ok = AgentServer.cancel(agent_id)

    # Assert 1: sub-agent process actually dies well before the 5s sleep would
    # have completed naturally.
    assert_receive {:DOWN, ^ref, :process, ^sub_pid, _reason}, 2_000

    # Assert 2: observability. The terminal :subagent_cancelled event fired.
    # Context is empty in this test because the sub-agent was blocked in an
    # LLM call and the parent fallback-broadcasts without state -- the
    # debugger already has the per-turn messages from its own stream.
    assert_receive {:agent, {:debug, {:subagent, _sub_id, {:subagent_cancelled, ctx}}}},
                   1_000

    assert is_map(ctx)

    # Assert 3: no :subagent_completed or :subagent_error fires after cancel.
    # Drain the mailbox briefly and check nothing terminal-but-successful snuck through.
    refute_receive {:agent, {:debug, {:subagent, _sub_id, {:subagent_completed, _}}}},
                   300

    refute_receive {:agent, {:debug, {:subagent, _sub_id, {:subagent_error, _}}}},
                   0

    # Assert 4: main agent is cancelled.
    assert AgentServer.get_status(agent_id) == :cancelled

    # Assert 5: the main agent's task tool call received a :cancelled status
    # update so the chat UI can stop showing a spinner for the abandoned work.
    assert_receive {:agent,
                    {:tool_execution_update, :cancelled, %{call_id: "parent_tc_1", name: "task"}}},
                   1_000
  end

  @tag :slow
  test "cancel completes when the registry cannot resolve the sub-agent id" do
    agent_id = "parent-cancel-drain-#{System.unique_integer([:positive])}"

    %{sub_pid: sub_pid} = start_parent_with_blocked_subagent(agent_id)

    # The drain window, narrowed to the single call the fallback broadcast
    # makes. keys/1 raises rather than exiting, and it runs inside the :cancel
    # handle_call, so an error escaping it takes the AgentServer down partway
    # through cancelling.
    stub(ProcessRegistry, :keys, fn _pid ->
      raise RegistryUnavailableError, operation: :keys
    end)

    ref = Process.monitor(sub_pid)

    # A crashed handle_call would exit the caller here rather than answering.
    assert :ok = AgentServer.cancel(agent_id)

    # Teardown still completes: the sub-agent dies and the parent survives to
    # record the cancellation. get_status/1 is the synchronous proof of both.
    assert_receive {:DOWN, ^ref, :process, ^sub_pid, _reason}, 2_000
    assert AgentServer.get_status(agent_id) == :cancelled

    # What is lost is the best-effort observability event, because the
    # sub-agent's id cannot be resolved without the registry. Losing the event
    # is the acceptable outcome; losing the AgentServer is not.
    refute_receive {:agent, {:debug, {:subagent, _sub_id, {:subagent_cancelled, _ctx}}}},
                   300
  end

  @tag :slow
  test "a custom tool's sub-agent is reported as cancelled under the tool's own name" do
    %{agent_id: agent_id, sub_pids: [sub_pid]} = start_parent_with_blocked_research(1)
    ref = Process.monitor(sub_pid)

    assert :ok = AgentServer.cancel(agent_id)
    assert_receive {:DOWN, ^ref, :process, ^sub_pid, _reason}, 2_000

    assert_receive {:agent, {:tool_execution_update, :cancelled, update}}, 1_000
    assert update == %{call_id: "research_tc_1", name: "research"}
  end

  @tag :slow
  test "two sub-agents started by one call give one cancelled update" do
    %{agent_id: agent_id, sub_pids: sub_pids} = start_parent_with_blocked_research(2)
    refs = Enum.map(sub_pids, &Process.monitor/1)

    assert :ok = AgentServer.cancel(agent_id)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, 2_000)

    assert_receive {:agent, {:tool_execution_update, :cancelled, %{call_id: "research_tc_1"}}},
                   1_000

    refute_receive {:agent, {:tool_execution_update, :cancelled, _update}}, 200
  end
end
