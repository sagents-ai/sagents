defmodule Sagents.AgentServerTest do
  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, State}
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Message
  alias LangChain.Message.ContentPart

  setup :set_mimic_global
  setup :verify_on_exit!

  setup_all do
    # Copy Agent module for mocking
    Mimic.copy(Agent)
    :ok
  end

  describe "start_link/1" do
    test "starts server with agent and initial state" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, pid} =
               AgentServer.start_link(
                 agent: agent,
                 initial_state: initial_state,
                 name: AgentServer.get_name(agent_id),
                 pubsub: nil
               )

      assert Process.alive?(pid)

      # Verify state is accessible using agent_id
      state = AgentServer.get_state(agent_id)
      assert [_msg] = state.messages
    end

    test "starts server with default empty state" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      assert {:ok, _pid} =
               AgentServer.start_link(
                 agent: agent,
                 name: AgentServer.get_name(agent_id),
                 pubsub: nil
               )

      state = AgentServer.get_state(agent_id)
      assert state.messages == []
    end

    test "starts with named registration" do
      agent = create_test_agent()

      assert {:ok, pid} =
               AgentServer.start_link(
                 agent: agent,
                 name: :test_agent_server,
                 pubsub: nil
               )

      assert Process.whereis(:test_agent_server) == pid
    end

    test "initializes with idle status" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert AgentServer.get_status(agent_id) == :idle
    end
  end

  describe "initial_subscribers" do
    test "delivers the initial :status_changed :idle event without a subscribe race" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          initial_subscribers: [{:main, self()}]
        )

      # The initial idle broadcast comes from handle_continue, AFTER init
      # returns. With initial_subscribers it cannot be missed by the caller.
      assert_receive {:agent, {:status_changed, :idle, nil}}, 200
    end

    test "delivers debug events to a debug-channel initial subscriber" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          initial_subscribers: [{:debug, self()}]
        )

      :ok = AgentServer.publish_debug_event_from(agent_id, :hello_debug)
      assert_receive {:agent, {:debug, :hello_debug}}, 200
    end

    test "main and debug subscribers can be seeded together" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          initial_subscribers: [{:main, self()}, {:debug, self()}]
        )

      assert_receive {:agent, {:status_changed, :idle, nil}}, 200

      :ok = AgentServer.publish_debug_event_from(agent_id, :hi)
      assert_receive {:agent, {:debug, :hi}}, 200
    end

    test "a seeded subscription carries its tag on the boot broadcast" do
      # The boot :status_changed fires from handle_continue, before the caller
      # could possibly have called subscribe/3. If the seed did not carry the
      # tag, that first event would arrive bare while every later one arrived
      # tagged — a mixed shape worse than either consistent choice.
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          initial_subscribers: [{:main, self(), [tagged: true]}]
        )

      assert_receive {:agent, ^agent_id, {:status_changed, :idle, nil}}, 200
    end

    test "a seeded subscription honours a host-supplied tag on both channels" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          initial_subscribers: [{:main, self(), [tag: :card_a]}, {:debug, self(), [tag: :card_a]}]
        )

      assert_receive {:agent, :card_a, {:status_changed, :idle, nil}}, 200

      :ok = AgentServer.publish_debug_event_from(agent_id, :hi)
      assert_receive {:agent, :card_a, {:debug, :hi}}, 200
    end

    test "seeded entries with and without a tag coexist" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      owner = self()
      untagged = spawn_link(fn -> relay_loop(owner) end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          initial_subscribers: [{:main, self(), [tagged: true]}, {:main, untagged}]
        )

      assert_receive {:agent, ^agent_id, {:status_changed, :idle, nil}}, 200
      assert_receive {:relayed, {:agent, {:status_changed, :idle, nil}}}, 200
    end
  end

  describe "tagged subscriptions" do
    setup do
      agent = create_test_agent()

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent.agent_id),
          pubsub: nil
        )

      %{agent_id: agent.agent_id}
    end

    test "tagged: true addresses events with the agent id", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, tagged: true)

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})

      assert_receive {:agent, ^agent_id, {:custom_test_event, 42}}, 200
    end

    test "tag: value addresses events with the host's own key", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, tag: :card_a)

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})

      assert_receive {:agent, :card_a, {:custom_test_event, 42}}, 200
    end

    test "nil is a usable tag", %{agent_id: agent_id} do
      # Wrapping the tag internally is what makes this distinguishable from
      # an untagged subscription rather than collapsing into one.
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, tag: nil)

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})

      assert_receive {:agent, nil, {:custom_test_event, 42}}, 200
    end

    test "an untagged subscription receives the bare envelope", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})

      assert_receive {:agent, {:custom_test_event, 42}}, 200
      refute_receive {:agent, _, _}, 50
    end

    test "the subscribe-time status snapshot carries the tag", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, tag: :card_a)

      assert_receive {:agent, :card_a, {:status_changed, :idle, nil}}, 200
    end

    test "the debug channel carries the tag outside the :debug marker", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, channel: :debug, tag: :card_a)

      :ok = AgentServer.publish_debug_event_from(agent_id, :hello_debug)

      assert_receive {:agent, :card_a, {:debug, :hello_debug}}, 200
    end

    test "the envelope is per channel-and-pid, not per process", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, channel: :main, tag: :card_a)
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, channel: :debug)

      assert_receive {:agent, :card_a, {:status_changed, :idle, nil}}, 200

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})
      assert_receive {:agent, :card_a, {:custom_test_event, 42}}, 200

      :ok = AgentServer.publish_debug_event_from(agent_id, :hello_debug)
      assert_receive {:agent, {:debug, :hello_debug}}, 200
    end

    test "a positional channel still works alongside the opts form", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, :debug)

      :ok = AgentServer.publish_debug_event_from(agent_id, :hello_debug)

      assert_receive {:agent, {:debug, :hello_debug}}, 200
    end

    test "re-subscribing with a different tag restates the shape", %{agent_id: agent_id} do
      {:ok, _pid, ref1} = AgentServer.subscribe(agent_id, tag: :card_a)
      assert_receive {:agent, :card_a, {:status_changed, :idle, nil}}, 200

      # Registration is idempotent — same monitor, no second snapshot — but the
      # newest call is the one saying how this mailbox wants its events shaped.
      {:ok, _pid, ref2} = AgentServer.subscribe(agent_id, tag: :card_b)
      assert ref1 == ref2
      refute_receive {:agent, _, {:status_changed, _, _}}, 50

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})
      assert_receive {:agent, :card_b, {:custom_test_event, 42}}, 200
    end

    test "unsubscribe accepts the opts form", %{agent_id: agent_id} do
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id, channel: :debug, tag: :card_a)

      :ok = AgentServer.unsubscribe(agent_id, channel: :debug)

      :ok = AgentServer.publish_debug_event_from(agent_id, :hello_debug)
      refute_receive {:agent, :card_a, {:debug, :hello_debug}}, 50
    end

    test "a subscriber_pid may be given in the opts", %{agent_id: agent_id} do
      owner = self()
      relay = spawn_link(fn -> relay_loop(owner) end)

      {:ok, _pid, _ref} =
        AgentServer.subscribe(agent_id, subscriber_pid: relay, tag: :card_a)

      :ok = AgentServer.publish_event_from(agent_id, {:custom_test_event, 42})

      assert_receive {:relayed, {:agent, :card_a, {:custom_test_event, 42}}}, 200
    end
  end

  describe "on_server_start middleware errors" do
    test "logs error when middleware on_server_start fails" do
      # Define a middleware module that fails on on_server_start
      defmodule FailingStartMiddleware do
        @behaviour Sagents.Middleware

        @impl true
        def init(_opts), do: {:ok, %{}}

        @impl true
        def on_server_start(_state, _config) do
          {:error, "initialization failed: bad config"}
        end
      end

      agent =
        create_test_agent(middleware: [FailingStartMiddleware])

      agent_id = agent.agent_id

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _pid} =
            AgentServer.start_link(
              agent: agent,
              name: AgentServer.get_name(agent_id),
              pubsub: nil
            )

          # Synchronize to ensure handle_continue has completed
          _state = AgentServer.get_state(agent_id)
        end)

      assert log =~ "FailingStartMiddleware"
      assert log =~ "on_server_start failed"
      assert log =~ "initialization failed: bad config"

      # Agent should still be running despite middleware failure
      assert AgentServer.get_status(agent_id) == :idle
    end

    test "state returned from on_server_start is used in subsequent agent state" do
      # Middleware that mutates state in on_server_start by setting metadata.
      # The AgentServer must persist this returned state so later reads see it.
      defmodule StateMutatingStartMiddleware do
        @behaviour Sagents.Middleware

        @impl true
        def init(_opts), do: {:ok, %{}}

        @impl true
        def on_server_start(state, _config) do
          {:ok, State.put_metadata(state, "server_started", true)}
        end
      end

      agent = create_test_agent(middleware: [StateMutatingStartMiddleware])
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # get_state/1 is a GenServer.call, which also synchronizes with the
      # preceding handle_continue that runs on_server_start callbacks.
      state = AgentServer.get_state(agent_id)

      assert State.get_metadata(state, "server_started") == true
    end

    test "state mutations from multiple middleware on_server_start accumulate" do
      # Two middleware modules that both mutate state in on_server_start.
      # Each must see the previous middleware's changes and its own change must
      # be preserved in the final AgentServer state.
      defmodule FirstStartMiddleware do
        @behaviour Sagents.Middleware

        @impl true
        def init(_opts), do: {:ok, %{}}

        @impl true
        def on_server_start(state, _config) do
          {:ok, State.put_metadata(state, "first", "one")}
        end
      end

      defmodule SecondStartMiddleware do
        @behaviour Sagents.Middleware

        @impl true
        def init(_opts), do: {:ok, %{}}

        @impl true
        def on_server_start(state, _config) do
          assert State.get_metadata(state, "first") == "one",
                 "second middleware should observe state from first middleware"

          {:ok, State.put_metadata(state, "second", "two")}
        end
      end

      agent =
        create_test_agent(middleware: [FirstStartMiddleware, SecondStartMiddleware])

      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      state = AgentServer.get_state(agent_id)

      assert State.get_metadata(state, "first") == "one"
      assert State.get_metadata(state, "second") == "two"
    end
  end

  describe "get_state/1" do
    test "returns current state" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      msg = Message.new_user!("Test")
      initial_state = State.new!(%{messages: [msg]})

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      state = AgentServer.get_state(agent_id)
      assert length(state.messages) == 1
      assert hd(state.messages) == msg
    end
  end

  describe "get_status/1" do
    test "returns current status" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert AgentServer.get_status(agent_id) == :idle
    end

    test "returns :not_running when agent process doesn't exist" do
      # Use an agent_id that was never started
      non_existent_agent_id = "never-started-#{System.unique_integer([:positive])}"

      assert AgentServer.get_status(non_existent_agent_id) == :not_running
    end

    test "returns :not_running after agent is stopped" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Verify it's running
      assert AgentServer.get_status(agent_id) == :idle

      # Stop the agent
      :ok = AgentServer.stop(agent_id)
      refute Process.alive?(pid)

      # Should now return :not_running
      assert AgentServer.get_status(agent_id) == :not_running
    end
  end

  describe "agent_info/1" do
    test "returns info map with message_count and has_interrupt" do
      agent = create_test_agent(agent_id: "test_agent")
      agent_id = agent.agent_id

      initial_state =
        State.new!(%{agent_id: "test_agent", messages: [Message.new_user!("Hello")]})

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      info = AgentServer.agent_info(agent_id)

      assert info.agent_id == agent_id
      assert is_pid(info.pid)
      assert info.status == :idle
      assert info.message_count == 1
      assert info.has_interrupt == false
      assert info.state == initial_state
    end

    test "returns nil for non-existent agent" do
      assert AgentServer.agent_info("non-existent-agent") == nil
    end
  end

  describe "get_info/1" do
    test "returns comprehensive server info" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!(%{messages: [Message.new_user!("Test")]})

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      info = AgentServer.get_info(agent_id)

      assert info.status == :idle
      assert info.state.messages == initial_state.messages
      assert info.interrupt_data == nil
      assert info.error == nil
    end
  end

  describe "execute/1" do
    setup do
      # Mock the Agent.execute to avoid real LLM calls
      agent = create_test_agent()
      agent_id = agent.agent_id
      {:ok, agent: agent, agent_id: agent_id}
    end

    test "executes agent successfully", %{agent: agent, agent_id: agent_id} do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        # Simulate adding an assistant response
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Hi there!"}))
        {:ok, new_state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)

      # Wait for execution to complete
      Process.sleep(50)

      assert AgentServer.get_status(agent_id) == :idle
      state = AgentServer.get_state(agent_id)
      assert length(state.messages) == 2
    end

    test "event callbacks do not capture the agent's tools or message history" do
      tool_marker = "tool-description-marker"
      history_marker = "history-content-marker"

      tool =
        LangChain.Function.new!(%{
          name: "lookup",
          description: tool_marker,
          function: fn _args, _context -> {:ok, "ok"} end
        })

      agent = create_test_agent(tools: [tool])
      agent_id = agent.agent_id
      initial_state = State.new!(%{messages: [Message.new_user!(history_marker)]})
      test_pid = self()

      Agent
      |> expect(:execute, fn _agent, state, opts ->
        send(test_pid, {:callbacks, Keyword.fetch!(opts, :callbacks)})
        {:ok, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)
      assert_receive {:callbacks, callbacks}

      # A closure serializes with the terms it captured, so a marker found in the
      # binary means the callbacks hold that data.
      captured = :erlang.term_to_binary(callbacks)

      assert :binary.match(captured, tool_marker) == :nomatch
      assert :binary.match(captured, history_marker) == :nomatch
    end

    test "transitions to running status immediately", %{agent: agent, agent_id: agent_id} do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> stub(:execute, fn _agent, state ->
        Process.sleep(100)
        {:ok, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)
      # Should immediately be running
      assert AgentServer.get_status(agent_id) == :running
    end

    test "returns error if not idle", %{agent: agent, agent_id: agent_id} do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> stub(:execute, fn _agent, state ->
        Process.sleep(100)
        {:ok, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # First execution succeeds
      assert :ok = AgentServer.execute(agent_id)

      # Second execution while running fails
      assert {:error, _reason} = AgentServer.execute(agent_id)
    end

    test "handles agent execution error", %{agent: agent, agent_id: agent_id} do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, fn ^agent, _state, _opts ->
        {:error, "Something went wrong"}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)

      # Wait for execution to complete
      Process.sleep(50)

      assert AgentServer.get_status(agent_id) == :error
      info = AgentServer.get_info(agent_id)
      assert info.error == "Something went wrong"
    end

    test "transitions to :error when execution task crashes", %{agent: agent, agent_id: agent_id} do
      # Simulates the BadMapError-style crash inside the execution task
      # (e.g. langchain's check_tool_interrupts raising on stale state). The
      # AgentServer must transition cleanly to :error so the user sees a real
      # failure they can retry — not get stuck in :running with a dead task,
      # and not silently absorb the EXIT signal.
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, fn ^agent, _state, _opts ->
        raise BadMapError, term: nil
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)

      # Give the crash a moment to propagate through DOWN/EXIT.
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :error
    end

    test "handles 3-tuple {:ok, state, extra} from until_tool completion", %{
      agent: agent,
      agent_id: agent_id
    } do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      extra_data = %{tool_name: "submit", result: %{"answer" => 42}}

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Done!"}))
        {:ok, new_state, extra_data}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)

      # Wait for execution to complete
      Process.sleep(50)

      # Should transition to :idle, not crash
      assert AgentServer.get_status(agent_id) == :idle
      state = AgentServer.get_state(agent_id)
      assert length(state.messages) == 2
    end

    test "handles agent pause", %{agent: agent, agent_id: agent_id} do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:pause, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)

      # Wait for execution to complete
      Process.sleep(50)

      assert AgentServer.get_status(agent_id) == :paused
    end

    test "handles agent interrupt", %{agent: agent, agent_id: agent_id} do
      initial_state = State.new!(%{messages: [Message.new_user!("Write file")]})

      interrupt_data = %{
        action_requests: [
          %{tool_name: "write_file", arguments: %{"path" => "test.txt", "content" => "data"}}
        ],
        review_configs: %{}
      }

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:interrupt, state, interrupt_data}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert :ok = AgentServer.execute(agent_id)

      # Wait for execution to complete
      Process.sleep(50)

      assert AgentServer.get_status(agent_id) == :interrupted
      info = AgentServer.get_info(agent_id)
      assert info.interrupt_data == interrupt_data
    end
  end

  describe "cancel/1" do
    test "cancels a running task" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      # Mock execute to take a long time so we can cancel it
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        Process.sleep(1_000)
        {:ok, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Start execution
      assert :ok = AgentServer.execute(agent_id)
      assert AgentServer.get_status(agent_id) == :running

      # Pause briefly to let the task spin up
      Process.sleep(50)
      # Cancel it
      assert :ok = AgentServer.cancel(agent_id)

      # Should be cancelled now
      assert AgentServer.get_status(agent_id) == :cancelled
    end

    test "returns error when not running" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Server is idle, cannot cancel
      assert {:error, msg} = AgentServer.cancel(agent_id)
      assert msg == "Cannot cancel, server is not running (status: idle)"
    end

    test "returns error when already completed" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:ok, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Execute and wait for completion
      assert :ok = AgentServer.execute(agent_id)
      Process.sleep(50)
      assert AgentServer.get_status(agent_id) == :idle

      # Try to cancel - should fail
      assert {:error, msg} = AgentServer.cancel(agent_id)
      assert msg == "Cannot cancel, server is not running (status: idle)"
    end
  end

  describe "resume/2" do
    setup do
      agent = create_test_agent()
      agent_id = agent.agent_id

      initial_state = State.new!(%{messages: [Message.new_user!("Write file")]})

      interrupt_data = %{
        action_requests: [
          %{tool_name: "write_file", arguments: %{"path" => "test.txt", "content" => "data"}}
        ],
        review_configs: %{}
      }

      # Mock execute to return interrupt
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:interrupt, state, interrupt_data}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      :ok = AgentServer.execute(agent_id)
      Process.sleep(50)

      {:ok, agent: agent, agent_id: agent_id}
    end

    test "resumes execution after interrupt", %{agent: agent, agent_id: agent_id} do
      decisions = [%{type: :approve}]

      Agent
      |> expect(:resume, fn ^agent, state, ^decisions, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Done"}))
        {:ok, new_state}
      end)

      assert :ok = AgentServer.resume(agent_id, decisions)

      # Wait for resume to complete
      Process.sleep(50)

      assert AgentServer.get_status(agent_id) == :idle
    end

    test "returns error if not interrupted", %{agent: _agent, agent_id: setup_agent_id} do
      # Stop the server from setup first since it uses the default name
      :ok = AgentServer.stop(setup_agent_id)

      # Create a new idle server
      agent = create_test_agent()
      new_agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(new_agent_id),
          pubsub: nil
        )

      decisions = [%{type: :approve}]
      assert {:error, _reason} = AgentServer.resume(new_agent_id, decisions)
    end

    test "handles 3-tuple {:ok, state, extra} from resume with until_tool", %{
      agent: agent,
      agent_id: agent_id
    } do
      decisions = [%{type: :approve}]
      extra_data = %{tool_name: "submit", result: %{"answer" => 42}}

      Agent
      |> expect(:resume, fn ^agent, state, ^decisions, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Resumed!"}))
        {:ok, new_state, extra_data}
      end)

      assert :ok = AgentServer.resume(agent_id, decisions)

      # Wait for resume to complete
      Process.sleep(50)

      # Should transition to :idle, not crash
      assert AgentServer.get_status(agent_id) == :idle
      state = AgentServer.get_state(agent_id)
      # Original message + assistant response
      assert length(state.messages) == 2
    end

    test "handles resume error", %{agent: agent, agent_id: agent_id} do
      decisions = [%{type: :approve}]

      Agent
      |> expect(:resume, fn ^agent, _state, ^decisions, _opts ->
        {:error, "Resume failed"}
      end)

      assert :ok = AgentServer.resume(agent_id, decisions)

      # Wait for resume to complete
      Process.sleep(50)

      assert AgentServer.get_status(agent_id) == :error
      info = AgentServer.get_info(agent_id)
      assert info.error == "Resume failed"
    end
  end

  describe "PubSub events" do
    setup do
      # Start a test PubSub with supervisor
      pubsub_name = :"test_pubsub_#{:erlang.unique_integer([:positive])}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: "test_agent_#{:erlang.unique_integer([:positive])}"
        )

      # Subscribe to events
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)

      {:ok, agent: agent, agent_id: agent_id, pubsub_name: pubsub_name}
    end

    test "broadcasts status changes", %{agent: agent, agent_id: agent_id} do
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:ok, state}
      end)

      :ok = AgentServer.execute(agent_id)

      # Should receive running status (wrapped in {:agent, event} tuple)
      assert_receive {:agent, {:status_changed, :running, nil}}, 100

      # Should receive idle status (wrapped in {:agent, event} tuple)
      assert_receive {:agent, {:status_changed, :idle, nil}}, 100
    end

    test "broadcasts the pause cause as the :paused event payload", %{
      agent: agent,
      agent_id: agent_id
    } do
      pause_reason = {:node_draining, "node-1"}

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:pause, %{state | pause_reason: pause_reason}}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:status_changed, :running, nil}}, 100

      # The subscriber learns why the run paused from the event it already
      # receives -- the way :interrupted delivers interrupt_data
      assert_receive {:agent, {:status_changed, :paused, ^pause_reason}}, 200
    end

    test "broadcasts a nil :paused payload when the pause carries no cause", %{
      agent: agent,
      agent_id: agent_id
    } do
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:pause, state}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:status_changed, :running, nil}}, 100

      # Backward compatible: a reason-less pause keeps the nil payload
      assert_receive {:agent, {:status_changed, :paused, nil}}, 200
    end

    test "broadcasts idle status on 3-tuple until_tool completion", %{
      agent: agent,
      agent_id: agent_id
    } do
      extra_data = %{tool_name: "submit", result: %{"answer" => 42}}

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:ok, state, extra_data}
      end)

      :ok = AgentServer.execute(agent_id)

      # Should receive running status
      assert_receive {:agent, {:status_changed, :running, nil}}, 100

      # Should receive idle status (3-tuple delegates to normal completion handler)
      assert_receive {:agent, {:status_changed, :idle, nil}}, 100
    end

    test "broadcasts idle status on 3-tuple until_tool completion from resume", %{
      agent: agent,
      agent_id: agent_id
    } do
      interrupt_data = %{
        action_requests: [%{tool_name: "write_file"}],
        review_configs: %{}
      }

      # First, execute to get into interrupted state
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:interrupt, state, interrupt_data}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:status_changed, :running, nil}}, 100
      assert_receive {:agent, {:status_changed, :interrupted, ^interrupt_data}}, 200

      # Now resume with 3-tuple result
      decisions = [%{type: :approve}]
      extra_data = %{tool_name: "submit", result: %{"answer" => 42}}

      Agent
      |> expect(:resume, fn ^agent, _state, ^decisions, _opts ->
        {:ok, State.new!(%{messages: [Message.new_assistant!(%{content: "Done!"})]}), extra_data}
      end)

      :ok = AgentServer.resume(agent_id, decisions)

      # Should receive running status from resume
      assert_receive {:agent, {:status_changed, :running, nil}}, 100

      # Should receive idle status (3-tuple from resume delegates to normal completion handler)
      assert_receive {:agent, {:status_changed, :idle, nil}}, 100
    end

    test "broadcasts interrupt status with data", %{agent: agent, agent_id: agent_id} do
      interrupt_data = %{
        action_requests: [%{tool_name: "write_file"}],
        review_configs: %{}
      }

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:interrupt, state, interrupt_data}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:status_changed, :running, nil}}, 100
      assert_receive {:agent, {:status_changed, :interrupted, ^interrupt_data}}, 200
    end

    test "broadcasts error status", %{agent: agent, agent_id: agent_id} do
      Agent
      |> expect(:execute, fn ^agent, _state, _opts ->
        {:error, "Test error"}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:status_changed, :running, nil}}, 100
      assert_receive {:agent, {:status_changed, :error, "Test error"}}, 200
    end

    test "broadcasts chain_error via on_error callback", %{agent: agent, agent_id: agent_id} do
      error = LangChain.LangChainError.exception(message: "All retries exhausted")

      Agent
      |> expect(:execute, fn ^agent, state, opts ->
        # Extract the PubSub callbacks and fire on_error like LLMChain would
        [pubsub_callbacks | _rest] = Keyword.fetch!(opts, :callbacks)
        pubsub_callbacks.on_error.(nil, error)
        {:ok, state}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:chain_error, ^error}}, 200
    end

    test "broadcasts cancelled status when task is cancelled", %{agent: agent, agent_id: agent_id} do
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        Process.sleep(1_000)
        {:ok, state}
      end)

      :ok = AgentServer.execute(agent_id)

      # Should receive running status (wrapped in {:agent, event} tuple)
      assert_receive {:agent, {:status_changed, :running, nil}}, 100

      # let the task spin up
      Process.sleep(20)
      # Cancel the task
      :ok = AgentServer.cancel(agent_id)

      # Should receive cancelled status (wrapped in {:agent, event} tuple)
      assert_receive {:agent, {:status_changed, :cancelled, _state}}, 100
    end
  end

  describe "error callback debug events" do
    setup do
      pubsub_name = :"test_pubsub_#{:erlang.unique_integer([:positive])}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name}
        )

      # Subscribe to both main and debug channels
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)
      AgentServer.subscribe(agent_id, :debug)

      {:ok, agent: agent, agent_id: agent_id}
    end

    test "broadcasts llm_error on debug channel via on_llm_error callback", %{
      agent: agent,
      agent_id: agent_id
    } do
      error = LangChain.LangChainError.exception(message: "Rate limit exceeded")

      Agent
      |> expect(:execute, fn ^agent, state, opts ->
        # Extract the PubSub callbacks and fire on_llm_error like LLMChain would
        # during a transient failure that gets retried
        [pubsub_callbacks | _rest] = Keyword.fetch!(opts, :callbacks)
        pubsub_callbacks.on_llm_error.(nil, error)
        {:ok, state}
      end)

      :ok = AgentServer.execute(agent_id)

      assert_receive {:agent, {:debug, {:llm_error, ^error}}}, 200
    end
  end

  describe "state persistence on 3-tuple completion" do
    alias Sagents.TestAgentPersistence

    setup do
      # Start a test PubSub
      pubsub_name = :"test_pubsub_#{:erlang.unique_integer([:positive])}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      agent = create_test_agent()
      agent_id = agent.agent_id

      # Set up the test persistence collector
      TestAgentPersistence.setup()

      {:ok, agent: agent, agent_id: agent_id, pubsub_name: pubsub_name}
    end

    test "calls agent_persistence on execute 3-tuple completion", %{
      agent: agent,
      agent_id: agent_id,
      pubsub_name: pubsub_name
    } do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      extra_data = %{tool_name: "submit", result: %{"answer" => 42}}

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Done!"}))
        {:ok, new_state, extra_data}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: "test_persist_#{:erlang.unique_integer([:positive])}",
          agent_persistence: TestAgentPersistence
        )

      :ok = AgentServer.execute(agent_id)

      # Wait for execution to complete
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :idle

      # Verify persistence was called with :on_completion lifecycle
      calls = TestAgentPersistence.get_calls_for(agent_id)

      completion_call =
        Enum.find(calls, fn {_id, _scope, _data, ctx} -> ctx.lifecycle == :on_completion end)

      assert completion_call != nil
      {persisted_agent_id, _scope, persisted_state_data, ctx} = completion_call
      assert persisted_agent_id == agent_id
      assert ctx.lifecycle == :on_completion
      assert persisted_state_data["version"] == 2
      assert persisted_state_data["state"] != nil
    end

    test "calls agent_persistence on resume 3-tuple completion", %{
      agent: agent,
      agent_id: agent_id,
      pubsub_name: pubsub_name
    } do
      initial_state = State.new!(%{messages: [Message.new_user!("Write file")]})

      interrupt_data = %{
        action_requests: [
          %{tool_name: "write_file", arguments: %{"path" => "test.txt", "content" => "data"}}
        ],
        review_configs: %{}
      }

      extra_data = %{tool_name: "submit", result: %{"answer" => 42}}

      # Mock execute to return interrupt
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:interrupt, state, interrupt_data}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: "test_persist_resume_#{:erlang.unique_integer([:positive])}",
          agent_persistence: TestAgentPersistence
        )

      :ok = AgentServer.execute(agent_id)
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :interrupted

      # Clear calls from the interrupt persistence so we can isolate the resume calls
      TestAgentPersistence.clear()

      # Now resume with 3-tuple result
      decisions = [%{type: :approve}]

      Agent
      |> expect(:resume, fn ^agent, state, ^decisions, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Resumed!"}))
        {:ok, new_state, extra_data}
      end)

      :ok = AgentServer.resume(agent_id, decisions)
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :idle

      # Verify persistence was called with :on_completion lifecycle for resume 3-tuple
      calls = TestAgentPersistence.get_calls_for(agent_id)

      completion_call =
        Enum.find(calls, fn {_id, _scope, _data, ctx} -> ctx.lifecycle == :on_completion end)

      assert completion_call != nil
      {persisted_agent_id, _scope, persisted_state_data, ctx} = completion_call
      assert persisted_agent_id == agent_id
      assert ctx.lifecycle == :on_completion
      assert persisted_state_data["version"] == 2
    end
  end

  describe "set_interrupted/3 transition tracking" do
    alias Sagents.TestAgentPersistence

    setup do
      pubsub_name = :"test_pubsub_#{:erlang.unique_integer([:positive])}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      agent = create_test_agent()
      agent_id = agent.agent_id

      TestAgentPersistence.setup()

      {:ok, agent: agent, agent_id: agent_id, pubsub_name: pubsub_name}
    end

    test "no set_interrupted call when execute completes from idle without interrupt", %{
      agent: agent,
      agent_id: agent_id,
      pubsub_name: pubsub_name
    } do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Done!"}))
        {:ok, new_state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: "test_no_flag_#{:erlang.unique_integer([:positive])}",
          agent_persistence: TestAgentPersistence
        )

      :ok = AgentServer.execute(agent_id)
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :idle
      assert TestAgentPersistence.get_interrupt_calls_for(agent_id) == []
    end

    test "set_interrupted(true) fires once on interrupt, set_interrupted(false) once on resume completion",
         %{
           agent: agent,
           agent_id: agent_id,
           pubsub_name: pubsub_name
         } do
      initial_state = State.new!(%{messages: [Message.new_user!("Write file")]})

      interrupt_data = %{
        action_requests: [
          %{tool_name: "write_file", arguments: %{"path" => "test.txt", "content" => "data"}}
        ],
        review_configs: %{}
      }

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        {:interrupt, state, interrupt_data}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: "test_flag_transition_#{:erlang.unique_integer([:positive])}",
          agent_persistence: TestAgentPersistence
        )

      :ok = AgentServer.execute(agent_id)
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :interrupted

      interrupt_calls = TestAgentPersistence.get_interrupt_calls_for(agent_id)
      assert [{^agent_id, _scope, _ctx, true}] = interrupt_calls

      # Resume — should clear the flag exactly once.
      decisions = [%{type: :approve}]

      Agent
      |> expect(:resume, fn ^agent, state, ^decisions, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Resumed!"}))
        {:ok, new_state}
      end)

      :ok = AgentServer.resume(agent_id, decisions)
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :idle

      interrupt_calls = TestAgentPersistence.get_interrupt_calls_for(agent_id)
      assert length(interrupt_calls) == 2

      flags = Enum.map(interrupt_calls, fn {_id, _scope, _ctx, flag} -> flag end)
      assert flags == [true, false]
    end

    test "subsequent successful turns do not re-fire set_interrupted(false)", %{
      agent: agent,
      agent_id: agent_id,
      pubsub_name: pubsub_name
    } do
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      Agent
      |> expect(:execute, 2, fn ^agent, state, _opts ->
        new_state = State.add_message(state, Message.new_assistant!(%{content: "Done!"}))
        {:ok, new_state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: "test_no_redundant_#{:erlang.unique_integer([:positive])}",
          agent_persistence: TestAgentPersistence
        )

      :ok = AgentServer.execute(agent_id)
      Process.sleep(100)

      :ok = AgentServer.execute(agent_id)
      Process.sleep(100)

      assert AgentServer.get_status(agent_id) == :idle
      # Two completions, neither preceded by an interrupt — the flag never
      # transitioned, so set_interrupted should never have been called.
      assert TestAgentPersistence.get_interrupt_calls_for(agent_id) == []
    end
  end

  describe "publish_debug_event_from/2" do
    test "broadcasts debug event to subscribers on the :debug channel" do
      agent_id = generate_test_agent_id()
      pubsub_name = :"test_pubsub_#{agent_id}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      {:ok, agent} =
        Agent.new(%{
          agent_id: agent_id,
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: State.new!(),
          pubsub: {Phoenix.PubSub, pubsub_name}
        )

      # Subscribe to debug events
      AgentServer.subscribe(agent_id, :debug)

      # Publish a middleware action debug event
      test_event = {:middleware_action, TestMiddleware, {:test_action, "test_data"}}
      :ok = AgentServer.publish_debug_event_from(agent_id, test_event)

      # Assert we received the wrapped debug event (now wrapped in {:agent, {:debug, event}})
      assert_receive {:agent, {:debug, ^test_event}}, 100

      # Clean up
      AgentServer.stop(agent_id)
    end

    test "returns :ok when no subscribers are on the :debug channel" do
      agent_id = generate_test_agent_id()
      pubsub_name = :"test_pubsub_#{agent_id}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      {:ok, agent} =
        Agent.new(%{
          agent_id: agent_id,
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: State.new!(),
          pubsub: {Phoenix.PubSub, pubsub_name}
        )

      # Should not crash, just return :ok
      assert :ok = AgentServer.publish_debug_event_from(agent_id, {:test_event, "data"})

      # Clean up
      AgentServer.stop(agent_id)
    end
  end

  describe "restore_state/2" do
    test "restores state into a running agent" do
      # Create and start an agent with initial state
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_msg = Message.new_user!("Initial message")
      initial_state = State.new!(%{messages: [initial_msg]})

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Export the initial state
      exported_state = AgentServer.export_state(agent_id)

      # Modify the state by adding a new message
      new_msg = Message.new_user!("New message")
      :ok = AgentServer.add_message(agent_id, new_msg)

      # Verify the state was modified
      current_state = AgentServer.get_state(agent_id)
      assert length(current_state.messages) == 2

      # Restore the exported state
      assert :ok = AgentServer.restore_state(agent_id, exported_state)

      # Verify the state was restored to the initial state
      restored_state = AgentServer.get_state(agent_id)
      [first_msg] = restored_state.messages

      assert [%LangChain.Message.ContentPart{content: "Initial message"}] = first_msg.content

      # Verify agent is in idle status after restore
      assert AgentServer.get_status(agent_id) == :idle

      # Clean up
      :ok = AgentServer.stop(agent_id)
    end
  end

  describe "stop/1" do
    test "stops the server gracefully" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert Process.alive?(pid)
      assert :ok = AgentServer.stop(agent_id)
      refute Process.alive?(pid)
    end
  end

  describe "start_link_from_state/2" do
    test "restores agent from serialized state" do
      # Create and start an agent with some initial state
      agent = create_test_agent()
      original_agent_id = agent.agent_id
      user_msg = Message.new_user!("Hello, how are you?")
      assistant_msg = Message.new_assistant!(%{content: "I'm doing great!"})
      initial_state = State.new!(%{messages: [user_msg, assistant_msg]})

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(original_agent_id),
          pubsub: nil
        )

      # Export the state using the public API
      exported_state = AgentServer.export_state(original_agent_id)

      # Verify the exported state has the expected structure
      assert exported_state["version"] == 2
      assert exported_state["state"] != nil
      assert exported_state["serialized_at"] != nil

      # Stop the original agent
      :ok = AgentServer.stop(original_agent_id)

      # Restore the state with a new agent_id
      new_agent_id = "restored-agent-#{System.unique_integer([:positive])}"

      # Create a new agent from code (REQUIRED - agent config no longer deserialized)
      new_agent = create_test_agent()

      {:ok, _pid} =
        AgentServer.start_link_from_state(
          exported_state,
          agent: new_agent,
          agent_id: new_agent_id,
          pubsub: nil
        )

      # Verify the agent started and is in idle status
      assert AgentServer.get_status(new_agent_id) == :idle

      # Export the restored state and verify it matches the original
      restored_exported_state = AgentServer.export_state(new_agent_id)

      # Compare the state portions (messages, todos, metadata)
      # Agent config is no longer serialized - only conversation state is preserved
      assert restored_exported_state["state"]["messages"] == exported_state["state"]["messages"]
      assert restored_exported_state["state"]["todos"] == exported_state["state"]["todos"]
      assert restored_exported_state["state"]["metadata"] == exported_state["state"]["metadata"]

      # Clean up
      :ok = AgentServer.stop(new_agent_id)
    end

    test "fails when agent is not provided from code" do
      # Since agent config is no longer deserialized, the agent MUST be provided
      # from application code. Test that it fails appropriately when not provided.
      valid_state = %{
        "version" => 1,
        "state" => %{"messages" => [], "todos" => [], "metadata" => %{}},
        "serialized_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      new_agent_id = "no-agent-restore-#{System.unique_integer([:positive])}"

      # Trap exits to handle the GenServer init failure
      Process.flag(:trap_exit, true)

      # Try to restore WITHOUT providing an agent (should fail)
      result =
        AgentServer.start_link_from_state(
          valid_state,
          agent_id: new_agent_id,
          name: AgentServer.get_name(new_agent_id),
          pubsub: nil
          # Missing :agent option - should fail!
        )

      # When init returns {:stop, reason}, start_link returns {:error, reason}
      # or we might receive an EXIT message
      case result do
        {:error, _reason} ->
          # GenServer successfully returned an error about missing agent
          # (Could be KeyError tuple or other error format)
          assert true

        {:ok, pid} ->
          # If it somehow started, wait for EXIT message with KeyError
          assert_receive {:EXIT, ^pid, {%KeyError{key: :agent}, _stacktrace}}, 100
      end
    end
  end

  describe "inactivity timeout" do
    test "initializes with default 5 minute timeout" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      status = AgentServer.get_inactivity_status(agent_id)
      assert status.inactivity_timeout == 300_000
      assert status.timer_active == true
      assert status.last_activity_at != nil
    end

    test "accepts custom timeout value" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: 600_000
        )

      status = AgentServer.get_inactivity_status(agent_id)
      assert status.inactivity_timeout == 600_000
      assert status.timer_active == true
    end

    test "can disable timeout with nil" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: nil
        )

      status = AgentServer.get_inactivity_status(agent_id)
      assert status.inactivity_timeout == nil
      assert status.timer_active == false
    end

    test "can disable timeout with :infinity" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      status = AgentServer.get_inactivity_status(agent_id)
      assert status.inactivity_timeout == :infinity
      assert status.timer_active == false
    end

    test "resets timer on execute" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        # Simulate slow execution
        Process.sleep(50)
        {:ok, state}
      end)

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: 1_000
        )

      # Get initial status
      status1 = AgentServer.get_inactivity_status(agent_id)
      initial_time = status1.last_activity_at

      # Wait a bit
      Process.sleep(50)

      # Execute - should reset timer
      :ok = AgentServer.execute(agent_id)
      Process.sleep(100)

      # Check that activity time was updated
      status2 = AgentServer.get_inactivity_status(agent_id)
      assert DateTime.compare(status2.last_activity_at, initial_time) == :gt
    end

    test "resets timer on add_message" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: 1_000
        )

      # Get initial status
      status1 = AgentServer.get_inactivity_status(agent_id)
      initial_time = status1.last_activity_at

      # Wait a bit
      Process.sleep(50)

      # Add message - should reset timer
      :ok = AgentServer.add_message(agent_id, Message.new_user!("Hello"))

      # Check that activity time was updated
      status2 = AgentServer.get_inactivity_status(agent_id)
      assert DateTime.compare(status2.last_activity_at, initial_time) == :gt
    end

    test "resets timer on touch" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: 1_000
        )

      # Get initial status
      status1 = AgentServer.get_inactivity_status(agent_id)
      initial_time = status1.last_activity_at

      # Wait a bit
      Process.sleep(50)

      # Touch the agent - should reset timer
      :ok = AgentServer.touch(agent_id)

      # Wait for cast to be processed
      Process.sleep(10)

      # Check that activity time was updated
      status2 = AgentServer.get_inactivity_status(agent_id)
      assert DateTime.compare(status2.last_activity_at, initial_time) == :gt
    end

    # Note: The reset timer test is in agent_supervisor_test.exs where FileSystemServer is available

    test "time_since_activity increases over time" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          inactivity_timeout: 10_000
        )

      # Get initial time
      status1 = AgentServer.get_inactivity_status(agent_id)
      time1 = status1.time_since_activity

      # Wait a bit
      Process.sleep(100)

      # Check that time has increased
      status2 = AgentServer.get_inactivity_status(agent_id)
      time2 = status2.time_since_activity

      assert time2 > time1
      assert time2 >= 100
    end

    test "broadcasts shutdown event when timeout triggers" do
      # Start a test PubSub
      pubsub_name = :"test_pubsub_#{:erlang.unique_integer([:positive])}"
      {:ok, _pubsub_pid} = start_supervised({Phoenix.PubSub, name: pubsub_name})

      agent = create_test_agent()
      agent_id = agent.agent_id

      # Short timeout for testing
      {:ok, pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, pubsub_name},
          id: agent_id,
          inactivity_timeout: 100
        )

      # Subscribe to events
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)

      # Monitor the process
      _ref = Process.monitor(pid)

      # Wait for timeout and shutdown event (wrapped in {:agent, event} tuple)
      assert_receive {:agent, {:agent_shutdown, shutdown_data}}, 500
      assert shutdown_data.agent_id == agent_id
      assert shutdown_data.reason == :inactivity
      assert shutdown_data.last_activity_at != nil
      assert shutdown_data.shutdown_at != nil

      # Note: The actual shutdown happens at AgentSupervisor level,
      # so the process might not die in this standalone test
      # But the event should still be broadcast
    end
  end

  describe "boot with restored interrupt" do
    alias LangChain.Message.ToolResult

    defp interrupted_state(interrupt_data) do
      tool_call =
        LangChain.Message.ToolCall.new!(%{
          call_id: "call_1",
          name: "ask_user",
          arguments: %{}
        })

      assistant_msg = Message.new_assistant!(%{tool_calls: [tool_call]})

      tool_result =
        ToolResult.new!(%{
          tool_call_id: "call_1",
          name: "ask_user",
          content: "Waiting for user...",
          is_interrupt: true,
          interrupt_data: interrupt_data
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})

      State.new!(%{
        messages: [Message.new_user!("hi"), assistant_msg, tool_msg]
      })
    end

    test "get_status returns :interrupted and get_info carries enriched interrupt_data" do
      data = %{type: :ask_user_question, question: "Continue?"}
      enriched = Map.put(data, :tool_call_id, "call_1")
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: interrupted_state(data),
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert AgentServer.get_status(agent_id) == :interrupted
      info = AgentServer.get_info(agent_id)
      # tool_call_id is injected from the surrounding ToolResult, mirroring
      # LangChain's extract_interrupt_data/1 in the live path.
      assert info.interrupt_data == enriched
    end

    test "repopulates the virtual state.interrupt_data field with tool_call_id" do
      data = %{type: :ask_user_question, question: "Continue?"}
      enriched = Map.put(data, :tool_call_id, "call_1")
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: interrupted_state(data),
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      state = AgentServer.get_state(agent_id)
      assert state.interrupt_data == enriched
    end

    test "boot broadcast carries :interrupted with enriched interrupt_data" do
      data = %{type: :ask_user_question, question: "Continue?"}
      enriched = Map.put(data, :tool_call_id, "call_1")
      agent = create_test_agent()
      agent_id = agent.agent_id
      test_pid = self()

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: interrupted_state(data),
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          initial_subscribers: [{:main, test_pid}]
        )

      assert_receive {:agent, {:status_changed, :interrupted, ^enriched}}, 200
    end

    test "multiple interrupted tool results restore as :multiple_interrupts" do
      tool_call_a =
        LangChain.Message.ToolCall.new!(%{call_id: "call_a", name: "ask_user", arguments: %{}})

      tool_call_b =
        LangChain.Message.ToolCall.new!(%{call_id: "call_b", name: "ask_user", arguments: %{}})

      assistant_msg = Message.new_assistant!(%{tool_calls: [tool_call_a, tool_call_b]})

      result_a =
        ToolResult.new!(%{
          tool_call_id: "call_a",
          name: "ask_user",
          content: "Q1?",
          is_interrupt: true,
          interrupt_data: %{type: :ask_user_question, question: "A"}
        })

      result_b =
        ToolResult.new!(%{
          tool_call_id: "call_b",
          name: "ask_user",
          content: "Q2?",
          is_interrupt: true,
          interrupt_data: %{type: :ask_user_question, question: "B"}
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [result_a, result_b]})
      initial_state = State.new!(%{messages: [assistant_msg, tool_msg]})

      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert AgentServer.get_status(agent_id) == :interrupted
      info = AgentServer.get_info(agent_id)

      assert info.interrupt_data == %{
               type: :multiple_interrupts,
               interrupts: [
                 %{type: :ask_user_question, question: "A", tool_call_id: "call_a"},
                 %{type: :ask_user_question, question: "B", tool_call_id: "call_b"}
               ]
             }
    end

    test "boot from state with no interrupt still broadcasts :idle (regression)" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      test_pid = self()

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: State.new!(%{messages: [Message.new_user!("hi")]}),
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          initial_subscribers: [{:main, test_pid}]
        )

      assert_receive {:agent, {:status_changed, :idle, nil}}, 200
      assert AgentServer.get_status(agent_id) == :idle
    end

    test "interrupted tool result with nil interrupt_data does NOT trigger :interrupted boot" do
      # Mirrors the post-clean_stale_interrupts state when no middleware claimed
      # the data: is_interrupt should be cleared, but defensively, even if a
      # malformed state arrives with is_interrupt: true / interrupt_data: nil,
      # derive_boot_status must NOT promote it to :interrupted.
      tool_result =
        ToolResult.new!(%{
          tool_call_id: "call_1",
          name: "ask_user",
          content: "stale",
          is_interrupt: true,
          interrupt_data: nil
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})
      state = State.new!(%{messages: [tool_msg]})

      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert AgentServer.get_status(agent_id) == :idle
    end
  end

  describe "late subscribe snapshot" do
    alias LangChain.Message.ToolResult

    test "a late :main-channel subscriber receives a status snapshot on subscribe" do
      data = %{type: :ask_user_question, question: "Continue?"}

      tool_call =
        LangChain.Message.ToolCall.new!(%{
          call_id: "call_1",
          name: "ask_user",
          arguments: %{}
        })

      assistant_msg = Message.new_assistant!(%{tool_calls: [tool_call]})

      tool_result =
        ToolResult.new!(%{
          tool_call_id: "call_1",
          name: "ask_user",
          content: "Waiting...",
          is_interrupt: true,
          interrupt_data: data
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})
      initial_state = State.new!(%{messages: [assistant_msg, tool_msg]})

      agent = create_test_agent()
      agent_id = agent.agent_id

      # Boot the agent WITHOUT initial_subscribers — the boot broadcast goes
      # nowhere. This mirrors the real bug: agent has been running, the boot
      # broadcast already fired, and a fresh LiveView mount needs to learn the
      # current state somehow.
      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Subscribe AFTER boot — this is what the LiveView does on (re)mount.
      assert {:ok, _server_pid, _ref} = AgentServer.subscribe(agent_id)

      # The on_subscribed hook fires the current status to just this subscriber.
      # The interrupt_data carries the enriched shape (with :tool_call_id) so
      # downstream UI consumers see the same shape as a freshly-fired interrupt.
      enriched = Map.put(data, :tool_call_id, "call_1")
      assert_receive {:agent, {:status_changed, :interrupted, ^enriched}}, 200
    end

    test "a late subscriber to an idle agent receives :idle snapshot" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert {:ok, _server_pid, _ref} = AgentServer.subscribe(agent_id)
      assert_receive {:agent, {:status_changed, :idle, nil}}, 200
    end

    test ":debug-channel subscribers do NOT receive a status snapshot" do
      data = %{type: :ask_user_question, question: "?"}

      tool_call =
        LangChain.Message.ToolCall.new!(%{
          call_id: "call_1",
          name: "ask_user",
          arguments: %{}
        })

      assistant_msg = Message.new_assistant!(%{tool_calls: [tool_call]})

      tool_result =
        ToolResult.new!(%{
          tool_call_id: "call_1",
          name: "ask_user",
          content: "Waiting...",
          is_interrupt: true,
          interrupt_data: data
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})
      initial_state = State.new!(%{messages: [assistant_msg, tool_msg]})

      agent = create_test_agent()
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      assert {:ok, _server_pid, _ref} = AgentServer.subscribe(agent_id, :debug)

      # No snapshot on the debug channel — only :main carries status.
      refute_receive {:agent, {:status_changed, _, _}}, 100
    end
  end

  describe "add_message while :interrupted" do
    alias LangChain.Message.ToolResult

    test "demotes the pending interrupt and broadcasts :idle before the new turn" do
      data = %{type: :ask_user_question, question: "Continue?"}

      tool_call =
        LangChain.Message.ToolCall.new!(%{
          call_id: "call_1",
          name: "ask_user",
          arguments: %{}
        })

      assistant_msg = Message.new_assistant!(%{tool_calls: [tool_call]})

      tool_result =
        ToolResult.new!(%{
          tool_call_id: "call_1",
          name: "ask_user",
          content: "Waiting for user...",
          is_interrupt: true,
          interrupt_data: data
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})

      initial_state =
        State.new!(%{
          messages: [Message.new_user!("hi"), assistant_msg, tool_msg]
        })

      agent = create_test_agent()
      agent_id = agent.agent_id
      test_pid = self()

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentServer.get_name(agent_id),
          pubsub: nil,
          initial_subscribers: [{:main, test_pid}]
        )

      # Sanity: boot says :interrupted (with tool_call_id enrichment).
      enriched = Map.put(data, :tool_call_id, "call_1")
      assert_receive {:agent, {:status_changed, :interrupted, ^enriched}}, 200

      # Capture the state Agent.execute receives — it must already have the
      # pending interrupt demoted to an error result before the chain runs.
      Agent
      |> expect(:execute, fn ^agent, state, _opts ->
        send(test_pid, {:executed_with_state, state})
        {:ok, state}
      end)

      # User sends a free-text message instead of answering — implicit
      # cancellation of the pending interrupt.
      :ok = AgentServer.add_message(agent_id, Message.new_user!("never mind"))

      # The cancellation broadcast fires before execute is invoked.
      assert_receive {:agent, {:status_changed, :idle, nil}}, 200

      # Then the normal execute lifecycle.
      assert_receive {:agent, {:status_changed, :running, nil}}, 200
      assert_receive {:executed_with_state, state_seen_by_execute}, 500
      assert_receive {:agent, {:status_changed, :idle, nil}}, 200

      # The state passed to execute has the trailing tool result demoted to an
      # error and the new user message appended.
      messages = state_seen_by_execute.messages
      tool_message = Enum.find(messages, &(&1.role == :tool))
      [demoted] = tool_message.tool_results

      refute demoted.is_interrupt
      assert demoted.is_error
      assert is_nil(demoted.interrupt_data)
      assert ContentPart.content_to_string(demoted.content) =~ "user did not respond"

      # Server-level interrupt_data is cleared.
      info = AgentServer.get_info(agent_id)
      assert is_nil(info.interrupt_data)

      # Last message is the new user message — conversation ends with user.
      assert List.last(messages).role == :user
    end
  end

  describe "safe_call: action functions when the AgentServer is not running" do
    # Every lifecycle-action call routes through a single `safe_call/3`
    # helper that wraps GenServer.call against the via-tuple registry name
    # with try/catch. If the server has shut down (inactivity timeout,
    # crash, Horde migration in flight) callers should see
    # `{:error, :agent_not_running}` rather than a raw `(EXIT) no process`.

    test "execute/1 returns {:error, :agent_not_running}" do
      assert {:error, :agent_not_running} =
               AgentServer.execute("nonexistent-agent-#{System.unique_integer([:positive])}")
    end

    test "cancel/1 returns {:error, :agent_not_running}" do
      assert {:error, :agent_not_running} =
               AgentServer.cancel("nonexistent-agent-#{System.unique_integer([:positive])}")
    end

    test "resume/2 returns {:error, :agent_not_running}" do
      assert {:error, :agent_not_running} =
               AgentServer.resume(
                 "nonexistent-agent-#{System.unique_integer([:positive])}",
                 %{type: :approve}
               )
    end

    test "add_message/2 returns {:error, :agent_not_running}" do
      assert {:error, :agent_not_running} =
               AgentServer.add_message(
                 "nonexistent-agent-#{System.unique_integer([:positive])}",
                 Message.new_user!("Hi")
               )
    end

    test "reset/1 returns {:error, :agent_not_running}" do
      assert {:error, :agent_not_running} =
               AgentServer.reset("nonexistent-agent-#{System.unique_integer([:positive])}")
    end
  end

  # Forwards everything it receives to `owner`, so a test can assert on what a
  # subscriber pid other than itself was sent.
  defp relay_loop(owner) do
    receive do
      msg ->
        send(owner, {:relayed, msg})
        relay_loop(owner)
    end
  end
end
