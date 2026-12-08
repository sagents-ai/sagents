defmodule Sagents.AgentServerMiddlewareMessagingTest do
  use Sagents.BaseCase, async: false

  import ExUnit.CaptureLog

  alias Sagents.{AgentServer, State, Middleware, MiddlewareEntry}

  setup do
    # Start PubSub for each test
    start_supervised({Phoenix.PubSub, name: :langchain_pubsub})
    :ok
  end

  # Test middleware that implements handle_message
  defmodule TestMiddleware do
    @behaviour Middleware

    @impl true
    def init(opts) do
      # Convert opts to map and preserve all options including :id
      config =
        opts
        |> Enum.into(%{})
        |> Map.put_new(:test_key, "default_value")

      {:ok, config}
    end

    @impl true
    def handle_message({:test_message, value}, state, config) do
      # Update state metadata with the value
      updated_state = State.put_metadata(state, "test_value", value)

      # Notify test process
      if config[:test_pid] do
        send(config[:test_pid], {:middleware_handled, value})
      end

      {:ok, updated_state}
    end

    @impl true
    def handle_message({:test_error}, _state, _config) do
      {:error, :intentional_test_error}
    end

    @impl true
    def handle_message(_message, state, _config) do
      {:ok, state}
    end
  end

  # Another test middleware to test multiple instances
  defmodule AnotherTestMiddleware do
    @behaviour Middleware

    @impl true
    def init(opts) do
      # Convert opts to map and preserve all options including :id
      config =
        opts
        |> Enum.into(%{})
        |> Map.put_new(:instance_name, "default")

      {:ok, config}
    end

    @impl true
    def handle_message({:instance_message, value}, state, config) do
      updated_state = State.put_metadata(state, "instance_#{config.instance_name}", value)

      if config[:test_pid] do
        send(config[:test_pid], {:instance_handled, config.instance_name, value})
      end

      {:ok, updated_state}
    end

    @impl true
    def handle_message(_message, state, _config) do
      {:ok, state}
    end
  end

  describe "middleware registry initialization" do
    test "builds middleware registry with default module name IDs" do
      middleware_specs = [
        {TestMiddleware, [test_key: "value1"]},
        {AnotherTestMiddleware, [instance_name: "first"]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Get the server state to inspect the registry
      state = :sys.get_state(AgentServer.get_name(agent_id))

      # Verify agent.middleware is a list of MiddlewareEntry structs
      assert Enum.all?(state.agent.middleware, &match?(%MiddlewareEntry{}, &1))

      # Verify middleware entries have IDs
      assert Enum.all?(state.agent.middleware, fn %Sagents.MiddlewareEntry{id: id} ->
               id != nil
             end)

      # Verify registry has entries for both middleware
      assert Map.has_key?(state.middleware_registry, TestMiddleware)
      assert Map.has_key?(state.middleware_registry, AnotherTestMiddleware)

      # Verify entry structure
      entry = state.middleware_registry[TestMiddleware]
      assert entry.id == TestMiddleware
      assert entry.module == TestMiddleware
      # ID is stored in the entry struct, not in config
      assert is_map(entry.config) or is_list(entry.config)
    end

    test "builds middleware registry with custom IDs" do
      middleware_specs = [
        {TestMiddleware, [id: "custom_test_1", test_key: "value1"]},
        {TestMiddleware, [id: "custom_test_2", test_key: "value2"]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Get the server state to inspect the registry
      state = :sys.get_state(AgentServer.get_name(agent_id))

      # Verify registry has entries with custom IDs
      assert Map.has_key?(state.middleware_registry, "custom_test_1")
      assert Map.has_key?(state.middleware_registry, "custom_test_2")

      # Verify both instances use the same module but different configs
      entry1 = state.middleware_registry["custom_test_1"]
      entry2 = state.middleware_registry["custom_test_2"]

      assert entry1.module == TestMiddleware
      assert entry2.module == TestMiddleware
      assert entry1.config.test_key == "value1"
      assert entry2.config.test_key == "value2"
    end
  end

  describe "middleware message routing" do
    test "routes messages to correct middleware by module name" do
      test_pid = self()

      middleware_specs = [
        {TestMiddleware, [test_pid: test_pid]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Send middleware message
      send(server_pid, {:middleware_message, TestMiddleware, {:test_message, "hello"}})

      # Wait for middleware to handle the message
      assert_receive {:middleware_handled, "hello"}, 1000

      # Verify state was updated
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "test_value") == "hello"
    end

    test "routes messages to correct middleware by custom ID" do
      test_pid = self()

      middleware_specs = [
        {TestMiddleware, [id: "custom_middleware", test_pid: test_pid]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Send middleware message using custom ID
      send(server_pid, {:middleware_message, "custom_middleware", {:test_message, "world"}})

      # Wait for middleware to handle the message
      assert_receive {:middleware_handled, "world"}, 1000

      # Verify state was updated
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "test_value") == "world"
    end

    test "handles messages to multiple middleware instances correctly" do
      test_pid = self()

      middleware_specs = [
        {AnotherTestMiddleware, [id: "instance_1", instance_name: "first", test_pid: test_pid]},
        {AnotherTestMiddleware, [id: "instance_2", instance_name: "second", test_pid: test_pid]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Send messages to both instances
      send(server_pid, {:middleware_message, "instance_1", {:instance_message, "value1"}})
      send(server_pid, {:middleware_message, "instance_2", {:instance_message, "value2"}})

      # Wait for both middleware to handle messages
      assert_receive {:instance_handled, "first", "value1"}, 1000
      assert_receive {:instance_handled, "second", "value2"}, 1000

      # Verify both states were updated independently
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "instance_first") == "value1"
      assert State.get_metadata(state, "instance_second") == "value2"
    end

    test "handles unknown middleware ID gracefully" do
      middleware_specs = [
        {TestMiddleware, []}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Send message to non-existent middleware
      send(server_pid, {:middleware_message, :unknown_middleware, {:test_message, "test"}})

      # Give it a moment to process
      Process.sleep(100)

      # Server should still be alive and state unchanged
      assert Process.alive?(server_pid)
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "test_value") == nil
    end

    test "handles middleware errors gracefully" do
      test_pid = self()

      middleware_specs = [
        {TestMiddleware, [test_pid: test_pid]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: nil
        )

      # Send message that will cause an error
      send(server_pid, {:middleware_message, TestMiddleware, {:test_error}})

      # Give it a moment to process
      Process.sleep(100)

      # Server should still be alive
      assert Process.alive?(server_pid)
    end
  end

  describe "middleware state broadcast" do
    test "broadcasts state update to debug channel on middleware state changes" do
      test_pid = self()

      middleware_specs = [
        {TestMiddleware, [test_pid: test_pid]}
      ]

      agent = create_test_agent(middleware: middleware_specs)
      agent_id = agent.agent_id

      {:ok, server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id)
        )

      {:ok, _server, _ref} = AgentServer.subscribe(agent_id, :debug)

      # Send message that updates state
      send(
        server_pid,
        {:middleware_message, TestMiddleware, {:test_message, "test_value"}}
      )

      # Wait for middleware to handle the message
      assert_receive {:middleware_handled, "test_value"}, 100

      # Should receive broadcast event on debug channel wrapped in {:debug, event} tuple
      assert_receive {:agent, {:debug, {:agent_state_update, TestMiddleware, _state}}}, 100
    end
  end

  describe "process messages (handle_info/3)" do
    # Takes `{:job_finished, job_id}`. Each instance adds its `:label` to the
    # "handled_by" metadata, which then lists the instances that ran, in order.
    # An instance given an `:error` option returns that error instead.
    defmodule JobMiddleware do
      @behaviour Middleware

      @impl true
      def handle_info({:job_finished, job_id}, state, config) do
        handled_by = State.get_metadata(state, "handled_by", [])
        send(config.test_pid, {:job_handled, config.label, job_id, handled_by})

        case config do
          %{error: reason} ->
            {:error, reason}

          _no_error ->
            {:ok, State.put_metadata(state, "handled_by", handled_by ++ [config.label])}
        end
      end
    end

    # Subscribes the AgentServer to a topic of its own when the server starts.
    defmodule SubscribingMiddleware do
      @behaviour Middleware

      @impl true
      def on_server_start(state, _config) do
        :ok = Phoenix.PubSub.subscribe(:langchain_pubsub, "agent_jobs:#{state.agent_id}")
        {:ok, state}
      end

      @impl true
      def handle_info({:job_finished, job_id}, state, config) do
        send(config.test_pid, {:broadcast_handled, job_id})
        {:ok, State.put_metadata(state, "finished_job", job_id)}
      end
    end

    # Takes every message it is offered.
    defmodule EveryMessageMiddleware do
      @behaviour Middleware

      @impl true
      def handle_info(message, state, config) do
        send(config.test_pid, {:offered, message})
        {:ok, state}
      end
    end

    # Returns `:ok` with something that is not a state.
    defmodule BadReturnMiddleware do
      @behaviour Middleware

      @impl true
      def handle_info({:job_finished, _job_id}, _state, _config), do: {:ok, :not_a_state}
    end

    test "a message sent to the server reaches a middleware that matches it" do
      {agent_id, server_pid} =
        start_agent_server([{JobMiddleware, [label: :jobs, test_pid: self()]}])

      send(server_pid, {:job_finished, "job-1"})

      assert_receive {:job_handled, :jobs, "job-1", []}, 1000
      assert handled_by(agent_id) == [:jobs]
    end

    test "a PubSub broadcast reaches a middleware that subscribed in on_server_start/2" do
      {agent_id, _server_pid} = start_agent_server([{SubscribingMiddleware, [test_pid: self()]}])

      # on_server_start/2 runs before the server answers its first call, so the
      # subscription exists once this returns.
      AgentServer.get_state(agent_id)

      Phoenix.PubSub.broadcast(
        :langchain_pubsub,
        "agent_jobs:#{agent_id}",
        {:job_finished, "job-1"}
      )

      assert_receive {:broadcast_handled, "job-1"}, 1000
      assert agent_id |> AgentServer.get_state() |> State.get_metadata("finished_job") == "job-1"
    end

    test "a middleware without the callback is skipped" do
      {agent_id, server_pid} = start_agent_server([{TestMiddleware, []}])

      send(server_pid, {:not_for_any_middleware, agent_id})

      # The server answers this after the message above, so it has dealt with it.
      assert agent_id |> AgentServer.get_state() |> State.get_metadata("test_value") == nil
      assert Process.alive?(server_pid)
    end

    test "a middleware with no clause for the message is skipped" do
      middleware_id = "jobs-#{System.unique_integer([:positive])}"

      {agent_id, server_pid} =
        start_agent_server([{JobMiddleware, [id: middleware_id, label: :jobs, test_pid: self()]}])

      log =
        capture_log(fn ->
          send(server_pid, {:not_for_any_middleware, agent_id})
          # The server answers this after the message above, so it has dealt with it.
          assert handled_by(agent_id) == nil
        end)

      refute log =~ "Error handling process message for #{inspect(middleware_id)}"
      refute_received {:job_handled, :jobs, _job_id, _handled_by}
      assert Process.alive?(server_pid)
    end

    test "every middleware that matches runs, in order, on the state the previous one returned" do
      {agent_id, server_pid} =
        start_agent_server([
          {JobMiddleware, [id: "first", label: :first, test_pid: self()]},
          {JobMiddleware, [id: "second", label: :second, test_pid: self()]}
        ])

      send(server_pid, {:job_finished, "job-1"})

      assert_receive {:job_handled, :first, "job-1", []}, 1000
      assert_receive {:job_handled, :second, "job-1", [:first]}, 1000
      assert handled_by(agent_id) == [:first, :second]
    end

    test "an error from one middleware is logged, and the next middleware still runs" do
      failing_id = "failing-#{System.unique_integer([:positive])}"

      {agent_id, server_pid} =
        start_agent_server([
          {JobMiddleware,
           [id: failing_id, label: :failing, test_pid: self(), error: :lookup_failed]},
          {JobMiddleware, [id: "second", label: :second, test_pid: self()]}
        ])

      log =
        capture_log(fn ->
          send(server_pid, {:job_finished, "job-1"})
          # The server answers this after the message above, so it has dealt with it.
          assert handled_by(agent_id) == [:second]
        end)

      assert_received {:job_handled, :failing, "job-1", []}
      assert_received {:job_handled, :second, "job-1", []}

      assert log =~
               "Error handling process message for #{inspect(failing_id)}: :lookup_failed"
    end

    test "messages the server handles itself are not offered" do
      {_agent_id, server_pid} =
        start_agent_server([{EveryMessageMiddleware, [test_pid: self()]}])

      send(server_pid, {:llm_deltas, []})
      send(server_pid, {:middleware_message, EveryMessageMiddleware, :for_handle_message})
      send(server_pid, :sent_after_the_server_messages)

      # The mailbox is ordered, so the server has dealt with the first two by now.
      assert_receive {:offered, :sent_after_the_server_messages}, 1000
      refute_received {:offered, {:llm_deltas, _deltas}}
      refute_received {:offered, {:middleware_message, _middleware_id, _message}}
    end

    test "broadcasts the state a middleware returned on the debug channel" do
      {agent_id, server_pid} =
        start_agent_server([{JobMiddleware, [label: :jobs, test_pid: self()]}])

      {:ok, _server, _ref} = AgentServer.subscribe(agent_id, :debug)

      send(server_pid, {:job_finished, "job-1"})

      assert_receive {:agent, {:debug, {:agent_state_update, JobMiddleware, %State{} = state}}},
                     1000

      assert State.get_metadata(state, "handled_by") == [:jobs]
    end

    test "emits a telemetry event for each middleware that takes a message, and for no other" do
      {agent_id, server_pid} =
        start_agent_server([
          {TestMiddleware, []},
          {JobMiddleware, [id: "first", label: :first, test_pid: self()]},
          {JobMiddleware, [id: "second", label: :second, test_pid: self()]}
        ])

      handler_id = "process-message-received-#{agent_id}"

      :telemetry.attach(
        handler_id,
        [:sagents, :middleware, :info, :received],
        &__MODULE__.forward_telemetry/4,
        self()
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      send(server_pid, {:job_finished, "job-1"})
      send(server_pid, {:not_for_any_middleware, agent_id})
      # The server answers this after both messages, so every event has been emitted.
      AgentServer.get_state(agent_id)

      assert_received {:telemetry, %{count: 1}, %{middleware_id: "first", agent_id: ^agent_id}}
      assert_received {:telemetry, %{count: 1}, %{middleware_id: "second", agent_id: ^agent_id}}
      refute_received {:telemetry, _measurements, %{agent_id: ^agent_id}}
    end

    test "a return that is not {:ok, state} or {:error, reason} stops the server" do
      Process.flag(:trap_exit, true)
      {_agent_id, server_pid} = start_agent_server([{BadReturnMiddleware, []}])

      send(server_pid, {:job_finished, "job-1"})

      assert_receive {:EXIT, ^server_pid, {{:case_clause, {:ok, :not_a_state}}, _stacktrace}},
                     1000
    end
  end

  def forward_telemetry(_event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry, measurements, metadata})
  end

  defp start_agent_server(middleware_specs) do
    agent = create_test_agent(middleware: middleware_specs)

    {:ok, server_pid} =
      AgentServer.start_link(
        agent: agent,
        name: AgentServer.get_name(agent.agent_id),
        pubsub: nil
      )

    {agent.agent_id, server_pid}
  end

  defp handled_by(agent_id) do
    agent_id |> AgentServer.get_state() |> State.get_metadata("handled_by")
  end
end
