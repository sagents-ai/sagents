defmodule Sagents.AgentServerMidTurnSubscriberTest do
  @moduledoc """
  Subscribing, unsubscribing and changing a tag take effect during a running
  turn, whose events are broadcast from the execution task.

  Each turn is held open until the test releases it. The hold ends on its own
  when the test process exits, so a failed test does not leave the server's
  `terminate/2` waiting on a turn that never finishes.
  """
  use Sagents.BaseCase, async: false
  use Mimic

  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Message
  alias Sagents.{Agent, AgentServer, Publisher, State}

  setup :set_mimic_global

  setup_all do
    Mimic.copy(Agent)
    :ok
  end

  defp hold_turn(test_pid) do
    ref = Process.monitor(test_pid)
    send(test_pid, {:in_turn, self()})

    receive do
      :finish -> :ok
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    end
  end

  defp start_server(initial_subscribers) do
    agent_id = "mid-turn-#{System.unique_integer([:positive])}"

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

    start_supervised!({AgentServer, agent: agent, initial_subscribers: initial_subscribers})
    agent_id
  end

  # A turn held inside its model call.
  defp running_turn(initial_subscribers) do
    test_pid = self()

    stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
      hold_turn(test_pid)
      {:ok, [Message.new_assistant!("the answer")]}
    end)

    agent_id = start_server(initial_subscribers)
    :ok = AgentServer.add_message(agent_id, Message.new_user!("hi"))
    assert_receive {:in_turn, task}, 2_000
    {agent_id, task}
  end

  # A resumed turn that is held, then reports one message through the callbacks
  # the server passed in.
  defp resumed_turn(initial_subscribers) do
    test_pid = self()

    stub(Agent, :execute, fn _agent, state, _opts ->
      {:interrupt, state, %{action_requests: [], review_configs: %{}}}
    end)

    stub(Agent, :resume, fn _agent, state, _decisions, opts ->
      hold_turn(test_pid)
      message = Message.new_assistant!("resumed answer")

      for %{on_llm_token_usage: callback} <- opts[:callbacks] do
        callback.(nil, %LangChain.TokenUsage{input: 1, output: 1})
      end

      {:ok, State.add_message(state, message)}
    end)

    agent_id = start_server([{:main, start_witness()} | initial_subscribers])
    :ok = AgentServer.add_message(agent_id, Message.new_user!("hi"))
    assert_receive {:witness, {:agent, {:status_changed, :interrupted, _data}}}, 2_000
    :ok = AgentServer.resume(agent_id, [%{type: :approve}])
    assert_receive {:in_turn, task}, 2_000
    {agent_id, task}
  end

  # A second subscriber that relays what it receives. Its copy of an event sent
  # after the turn tells the test that every event of the turn has been sent.
  defp start_witness do
    test_pid = self()
    spawn_link(fn -> relay(test_pid) end)
  end

  defp relay(test_pid) do
    receive do
      message -> send(test_pid, {:witness, message})
    end

    relay(test_pid)
  end

  # The server reports the request complete after it has the task's result.
  # `:idle` would not do: the server also announces it when it boots.
  defp finish_and_await_completion(task) do
    send(task, :finish)
    assert_receive {:witness, {:agent, {:user_request_completed, _report}}}, 2_000
  end

  # The producer and the test each get their own :DOWN for a dead subscriber,
  # in no particular order, so the removal is awaited rather than assumed.
  defp await_recipients(publisher, channel, expected, attempts \\ 200) do
    case Publisher.State.recipients(publisher, channel) do
      ^expected ->
        :ok

      _other when attempts > 0 ->
        receive do
        after
          5 -> await_recipients(publisher, channel, expected, attempts - 1)
        end

      other ->
        flunk("expected recipients #{inspect(expected)}, got: #{inspect(other)}")
    end
  end

  describe ":main during a turn" do
    test "a subscriber that leaves hears no more of the turn" do
      {agent_id, task} = running_turn([{:main, self()}, {:main, start_witness()}])

      :ok = AgentServer.unsubscribe(agent_id)
      finish_and_await_completion(task)

      assert_received {:witness, {:agent, {:llm_message, %Message{role: :assistant}}}}
      refute_received {:agent, {:llm_message, %Message{role: :assistant}}}
    end

    test "a subscriber that joins hears the rest of the turn, after its snapshot" do
      {agent_id, task} = running_turn([])

      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)
      assert_received {:agent, {:status_changed, :running, nil}}

      send(task, :finish)
      assert_receive {:agent, {:llm_message, %Message{role: :assistant}}}, 2_000
    end

    test "a tagged subscriber that joins receives tagged events" do
      {agent_id, task} = running_turn([])

      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, tagged: true)
      send(task, :finish)

      assert_receive {:agent, ^agent_id, {:llm_message, %Message{role: :assistant}}}, 2_000
    end

    test "subscribing again with another tag changes the shape of later events" do
      {agent_id, task} = running_turn([{:main, self()}, {:main, start_witness()}])

      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, tag: :panel)
      finish_and_await_completion(task)

      assert_received {:agent, :panel, {:llm_message, %Message{role: :assistant}}}
      refute_received {:agent, {:llm_message, %Message{role: :assistant}}}
    end

    test "a subscriber that dies is removed and the others still hear the turn" do
      leaver = spawn(fn -> receive do: (:exit -> :ok) end)
      {agent_id, task} = running_turn([{:main, leaver}, {:main, self()}])
      publisher = :sys.get_state(AgentServer.get_pid(agent_id)).publisher

      send(leaver, :exit)
      await_recipients(publisher, :main, [{self(), :untagged}])

      send(task, :finish)
      assert_receive {:agent, {:llm_message, %Message{role: :assistant}}}, 2_000
    end
  end

  describe ":debug during a turn" do
    # The server appends the turn's messages to its own state and broadcasts
    # them itself. The final :agent_state_update is sent by the task.
    test "a subscriber that joins hears the task's state update" do
      {agent_id, task} = running_turn([{:main, start_witness()}])

      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, :debug)
      finish_and_await_completion(task)

      # One from the task when the run returns, one from the server afterwards.
      assert_receive {:agent, {:debug, {:agent_state_update, %State{}}}}, 1_000
      assert_receive {:agent, {:debug, {:agent_state_update, %State{}}}}, 1_000
    end

    test "a subscriber that leaves hears no state update" do
      {agent_id, task} = running_turn([{:debug, self()}, {:main, start_witness()}])

      :ok = AgentServer.unsubscribe(agent_id, :debug)
      finish_and_await_completion(task)
      _state = AgentServer.get_state(agent_id)

      refute_received {:agent, {:debug, {:agent_state_update, _state}}}
    end
  end

  describe "during a resumed turn" do
    test "a subscriber that joins hears the rest of the turn" do
      {agent_id, task} = resumed_turn([])

      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)
      finish_and_await_completion(task)

      assert_received {:agent, {:llm_token_usage, _usage}}
    end

    test "a subscriber that leaves hears no more of the turn" do
      {agent_id, task} = resumed_turn([{:main, self()}])

      :ok = AgentServer.unsubscribe(agent_id)
      finish_and_await_completion(task)

      assert_received {:witness, {:agent, {:llm_token_usage, _usage}}}
      refute_received {:agent, {:llm_token_usage, _usage}}
    end
  end
end
