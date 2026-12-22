defmodule Sagents.AgentServerPresenceTest do
  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, AgentSupervisor, State}
  alias LangChain.Message

  setup :set_mimic_global
  setup :verify_on_exit!

  setup_all do
    Mimic.copy(Agent)
    :ok
  end

  # Cross-process presence mock using Elixir's Agent
  defmodule TestPresence do
    def start_link(_opts \\ []) do
      Elixir.Agent.start_link(fn -> %{} end, name: __MODULE__)
    end

    def stop do
      case Process.whereis(__MODULE__) do
        nil -> :ok
        pid when is_pid(pid) -> Elixir.Agent.stop(__MODULE__, :normal, :infinity)
      end
    catch
      :exit, _reason -> :ok
    end

    def set_viewers(topic, viewers) do
      Elixir.Agent.update(__MODULE__, fn state -> Map.put(state, topic, viewers) end)
    end

    def clear_viewers(topic) do
      Elixir.Agent.update(__MODULE__, fn state -> Map.delete(state, topic) end)
    end

    # Phoenix.Presence compatible interface
    def track(_pid, _topic, _id, _metadata) do
      {:ok, make_ref()}
    end

    def untrack(_pid, _topic, _id) do
      :ok
    end

    def list(topic) do
      Elixir.Agent.get(__MODULE__, fn state -> Map.get(state, topic, %{}) end)
    end
  end

  setup do
    {:ok, _pid} = TestPresence.start_link()
    on_exit(fn -> TestPresence.stop() end)
    :ok
  end

  # Mock agent execution to return success immediately
  defp mock_quick_execution do
    Agent
    |> expect(:execute, fn _agent, _state, _callbacks ->
      {:ok, State.new!()}
    end)
  end

  # Short delays for fast tests
  @check_delay 10
  @shutdown_delay 10

  describe "presence-based shutdown" do
    test "agent shuts down when idle with no viewers" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()
      presence_topic = "conversation:test-no-viewers"

      TestPresence.set_viewers(presence_topic, %{})
      mock_quick_execution()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          shutdown_delay: @shutdown_delay,
          presence_tracking: [
            enabled: true,
            presence_module: TestPresence,
            topic: presence_topic,
            check_delay: @check_delay
          ]
        )

      agent_pid = AgentServer.get_pid(agent_id)
      assert is_pid(agent_pid)

      ref = Process.monitor(agent_pid)

      assert :ok = AgentServer.add_message(agent_id, Message.new_user!("test"))

      assert_receive {:DOWN, ^ref, :process, ^agent_pid, _reason}, 500

      refute Process.alive?(agent_pid)
    end

    test "agent stays alive when idle with viewers present" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()
      presence_topic = "conversation:test-with-viewers"

      TestPresence.set_viewers(presence_topic, %{
        "user-1" => %{metas: [%{joined_at: System.system_time(:second)}]},
        "user-2" => %{metas: [%{joined_at: System.system_time(:second)}]}
      })

      mock_quick_execution()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          shutdown_delay: @shutdown_delay,
          presence_tracking: [
            enabled: true,
            presence_module: TestPresence,
            topic: presence_topic,
            check_delay: @check_delay
          ]
        )

      agent_pid = AgentServer.get_pid(agent_id)
      assert is_pid(agent_pid)

      assert :ok = AgentServer.add_message(agent_id, Message.new_user!("test"))

      # Wait past the check delay
      Process.sleep(50)

      # Agent should still be alive (viewers present)
      assert Process.alive?(agent_pid)

      AgentSupervisor.stop(agent_id)
    end

    test "agent shuts down after viewers leave" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()
      presence_topic = "conversation:test-viewers-leave"

      TestPresence.set_viewers(presence_topic, %{
        "user-1" => %{metas: [%{joined_at: System.system_time(:second)}]}
      })

      mock_quick_execution()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          shutdown_delay: @shutdown_delay,
          presence_tracking: [
            enabled: true,
            presence_module: TestPresence,
            topic: presence_topic,
            check_delay: @check_delay
          ]
        )

      agent_pid = AgentServer.get_pid(agent_id)
      ref = Process.monitor(agent_pid)

      # Trigger execution - should stay alive due to viewers
      assert :ok = AgentServer.add_message(agent_id, Message.new_user!("test"))
      Process.sleep(50)
      assert Process.alive?(agent_pid)

      # Now remove viewers and trigger another execution
      TestPresence.set_viewers(presence_topic, %{})

      mock_quick_execution()
      assert :ok = AgentServer.add_message(agent_id, Message.new_user!("another message"))

      # Should now shut down
      assert_receive {:DOWN, ^ref, :process, ^agent_pid, _reason}, 500
      refute Process.alive?(agent_pid)
    end

    test "a scheduled shutdown does not fire once a viewer has returned" do
      # `check_delay` is a window the user can navigate out of a conversation
      # and back into, and neither the scheduled shutdown nor its timer can be
      # revoked. The viewer list is therefore re-read when the message lands
      # rather than trusted from when it was scheduled.
      agent = create_test_agent()
      agent_id = agent.agent_id
      presence_topic = "conversation:test-viewer-returned"

      TestPresence.set_viewers(presence_topic, %{})

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: State.new!(),
          name: AgentSupervisor.get_name(agent_id),
          shutdown_delay: @shutdown_delay,
          presence_tracking: [
            enabled: true,
            presence_module: TestPresence,
            topic: presence_topic,
            # Long enough that only the hand-delivered message below reaches
            # the handler during this test.
            check_delay: 5_000
          ]
        )

      agent_pid = AgentServer.get_pid(agent_id)
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)
      assert AgentServer.get_status(agent_id) == :idle

      # The viewer comes back while the shutdown is still in flight.
      TestPresence.set_viewers(presence_topic, %{
        "user-1" => %{metas: [%{joined_at: System.system_time(:second)}]}
      })

      send(agent_pid, :shutdown_no_viewers)

      # Synchronize: the handler has run by the time this call is answered.
      _state = AgentServer.get_state(agent_id)

      # The event is what the assertion hangs on rather than the pid: shutdown
      # broadcasts before it stops, and the stop itself runs from a spawned
      # process whose timing a live pid says nothing about.
      refute_receive {:agent, {:agent_shutdown, _payload}}, 200

      AgentSupervisor.stop(agent_id)
    end

    test "a scheduled shutdown does not fire while the agent is working" do
      # A message can arrive from somewhere other than a viewer, such as an API
      # call or a resume handed to a sleeping agent, and put the agent back to
      # work inside the delay. Stopping then would kill a run in progress.
      agent = create_test_agent()
      agent_id = agent.agent_id
      presence_topic = "conversation:test-back-to-work"

      TestPresence.set_viewers(presence_topic, %{})

      test_pid = self()

      Agent
      |> expect(:execute, fn _agent, _state, _callbacks ->
        send(test_pid, {:execution_started, self()})

        test_ref = Process.monitor(test_pid)

        receive do
          :finish_execution -> {:ok, State.new!()}
          {:DOWN, ^test_ref, :process, _pid, _reason} -> {:ok, State.new!()}
        end
      end)

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: State.new!(),
          name: AgentSupervisor.get_name(agent_id),
          shutdown_delay: @shutdown_delay,
          presence_tracking: [
            enabled: true,
            presence_module: TestPresence,
            topic: presence_topic,
            check_delay: 5_000
          ]
        )

      agent_pid = AgentServer.get_pid(agent_id)
      {:ok, _pid, _ref} = AgentServer.subscribe(agent_id)

      assert :ok = AgentServer.add_message(agent_id, Message.new_user!("test"))
      assert_receive {:execution_started, execution_pid}, 1_000
      assert AgentServer.get_status(agent_id) == :running

      send(agent_pid, :shutdown_no_viewers)

      # Synchronize: the handler has run by the time this call is answered.
      _state = AgentServer.get_state(agent_id)

      refute_receive {:agent, {:agent_shutdown, _payload}}, 200

      send(execution_pid, :finish_execution)

      AgentSupervisor.stop(agent_id)
    end

    test "agent uses standard inactivity timeout when presence disabled" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      mock_quick_execution()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          inactivity_timeout: 10_000
        )

      agent_pid = AgentServer.get_pid(agent_id)
      assert is_pid(agent_pid)

      assert :ok = AgentServer.add_message(agent_id, Message.new_user!("test"))

      Process.sleep(50)

      # Agent should still be alive (no presence-based shutdown)
      assert Process.alive?(agent_pid)

      AgentSupervisor.stop(agent_id)
    end

    test "presence config is properly passed through supervisor to server" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()
      presence_topic = "conversation:test-config"

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_tracking: [
            enabled: true,
            presence_module: TestPresence,
            topic: presence_topic,
            check_delay: 500
          ]
        )

      agent_pid = AgentServer.get_pid(agent_id)
      assert is_pid(agent_pid)

      state = :sys.get_state(agent_pid)

      assert state.presence_config != nil
      assert state.presence_config.enabled == true
      assert state.presence_config.presence_module == TestPresence
      assert state.presence_config.topic == presence_topic
      assert state.presence_config.check_delay == 500

      AgentSupervisor.stop(agent_id)
    end
  end

  # Tracking presence module that records calls for verification
  defmodule AgentPresence do
    def start_link(_opts \\ []) do
      Elixir.Agent.start_link(fn -> %{tracked: []} end, name: __MODULE__)
    end

    def stop do
      case Process.whereis(__MODULE__) do
        nil -> :ok
        pid when is_pid(pid) -> Elixir.Agent.stop(__MODULE__, :normal, :infinity)
      end
    catch
      :exit, _reason -> :ok
    end

    # Agents write presence through Sagents.PresenceWriter, so flush it before
    # reading what was written.
    def get_tracked do
      Sagents.PresenceWriter.flush()
      Elixir.Agent.get(__MODULE__, fn state -> state.tracked end)
    end

    # Phoenix.Presence compatible interface
    def track(pid, topic, id, metadata) do
      Elixir.Agent.update(__MODULE__, fn state ->
        %{state | tracked: [{pid, topic, id, metadata} | state.tracked]}
      end)

      {:ok, make_ref()}
    end

    # Like Phoenix.Tracker: replaces the metadata of an entry this pid tracks,
    # and answers {:error, :nopresence} for one it does not.
    def update(pid, topic, id, metadata) when is_map(metadata) do
      Elixir.Agent.get_and_update(__MODULE__, fn state ->
        if Enum.any?(state.tracked, &match?({^pid, ^topic, ^id, _meta}, &1)) do
          tracked =
            Enum.map(state.tracked, fn
              {^pid, ^topic, ^id, _meta} -> {pid, topic, id, metadata}
              other -> other
            end)

          {{:ok, make_ref()}, %{state | tracked: tracked}}
        else
          {{:error, :nopresence}, state}
        end
      end)
    end

    def untrack(_pid, _topic, _id) do
      :ok
    end

    def list(_topic) do
      # Return empty for now, not used in these tests
      %{}
    end
  end

  describe "agent presence tracking" do
    setup do
      {:ok, _pid} = AgentPresence.start_link()
      on_exit(fn -> AgentPresence.stop() end)
      :ok
    end

    test "agent tracks presence on startup when presence_module is configured" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: AgentPresence
        )

      agent_pid = AgentServer.get_pid(agent_id)
      assert is_pid(agent_pid)

      # Synchronize: ensure handle_continue has completed
      _state = AgentServer.get_state(agent_id)

      # Verify presence was tracked
      tracked = AgentPresence.get_tracked()
      assert length(tracked) == 1

      {pid, topic, tracked_id, metadata} = hd(tracked)
      assert pid == agent_pid
      assert topic == "agent_server:presence"
      assert tracked_id == agent_id
      assert metadata.status == :idle
      assert is_struct(metadata.started_at, DateTime)

      AgentSupervisor.stop(agent_id)
    end

    test "agent does not track presence when presence_module is nil" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id)
          # No presence_module specified
        )

      # Synchronize: ensure handle_continue has completed
      _state = AgentServer.get_state(agent_id)

      # No presence should be tracked
      tracked = AgentPresence.get_tracked()
      assert tracked == []

      AgentSupervisor.stop(agent_id)
    end

    test "presence_module is stored in server state" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: AgentPresence
        )

      agent_pid = AgentServer.get_pid(agent_id)
      state = :sys.get_state(agent_pid)

      assert state.presence_module == AgentPresence

      AgentSupervisor.stop(agent_id)
    end

    test "agent includes conversation_id in presence metadata" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()
      conversation_id = "conv-123"

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: AgentPresence,
          conversation_id: conversation_id
        )

      # Synchronize: ensure handle_continue has completed
      _state = AgentServer.get_state(agent_id)

      tracked = AgentPresence.get_tracked()
      assert length(tracked) == 1

      {_pid, _topic, _id, metadata} = hd(tracked)
      assert metadata.conversation_id == conversation_id

      AgentSupervisor.stop(agent_id)
    end

    test "agent includes filesystem_scope in presence metadata" do
      # Create agent with filesystem_scope
      agent = create_test_agent(filesystem_scope: {:project_id, "proj-456"})
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: AgentPresence
        )

      # Synchronize: ensure handle_continue has completed
      _state = AgentServer.get_state(agent_id)

      tracked = AgentPresence.get_tracked()
      assert length(tracked) == 1

      {_pid, _topic, _id, metadata} = hd(tracked)
      assert metadata.project_id == "proj-456"

      AgentSupervisor.stop(agent_id)
    end

    test "agent includes last_activity_at in initial presence metadata" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      before_start = DateTime.utc_now()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: AgentPresence
        )

      # Synchronize: ensure handle_continue has completed
      _state = AgentServer.get_state(agent_id)

      assert [tracked] = AgentPresence.get_tracked()

      {_pid, _topic, _id, metadata} = tracked
      assert is_struct(metadata.last_activity_at, DateTime)
      # last_activity_at should be around the same time as started_at
      assert DateTime.compare(metadata.last_activity_at, before_start) in [:gt, :eq]
      assert metadata.last_activity_at == metadata.started_at

      AgentSupervisor.stop(agent_id)
    end
  end

  # Helper to get metadata from real presence
  defp get_presence_metadata(agent_id) do
    Sagents.PresenceWriter.flush()
    presences = Sagents.TestPresence.list("agent_server:presence")

    case Map.get(presences, agent_id) do
      %{metas: [meta | _rest]} -> meta
      _other -> nil
    end
  end

  describe "presence activity updates (Phase 2)" do
    test "touch updates last_activity_at in presence metadata" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: Sagents.TestPresence
        )

      # Synchronize: ensure handle_continue has completed (presence is tracked)
      _state = AgentServer.get_state(agent_id)

      # Get initial last_activity_at
      initial_metadata = get_presence_metadata(agent_id)
      assert initial_metadata != nil
      initial_activity = initial_metadata.last_activity_at

      # Wait a moment so timestamps differ, then touch
      Process.sleep(50)
      AgentServer.touch(agent_id)
      # Synchronize: ensure touch handler has completed
      _state = AgentServer.get_state(agent_id)

      # Verify last_activity_at was updated
      updated_metadata = get_presence_metadata(agent_id)
      assert DateTime.compare(updated_metadata.last_activity_at, initial_activity) == :gt

      AgentSupervisor.stop(agent_id)
    end

    test "activity writes presence at most once per interval, status changes always" do
      agent = create_test_agent()
      agent_id = agent.agent_id

      mock_quick_execution()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: State.new!(%{messages: [Message.new_user!("Hi")]}),
          name: AgentSupervisor.get_name(agent_id),
          presence_module: Sagents.TestPresence
        )

      _state = AgentServer.get_state(agent_id)

      # The first activity writes presence.
      Process.sleep(5)
      AgentServer.touch(agent_id)
      _state = AgentServer.get_state(agent_id)
      first_write = get_presence_metadata(agent_id).last_activity_at

      # Activity right after it, by touch or by a published event, does not.
      Process.sleep(5)
      AgentServer.touch(agent_id)
      :ok = AgentServer.publish_event_from(agent_id, {:custom_event, :tick})
      _state = AgentServer.get_state(agent_id)
      assert get_presence_metadata(agent_id).last_activity_at == first_write

      # A status change still writes immediately.
      {:ok, _server_pid, _ref} = AgentServer.subscribe(agent_id)
      :ok = AgentServer.execute(agent_id)
      assert_receive {:agent, {:status_changed, :idle, nil}}, 1_000
      _state = AgentServer.get_state(agent_id)

      assert DateTime.compare(get_presence_metadata(agent_id).last_activity_at, first_write) ==
               :gt

      AgentSupervisor.stop(agent_id)
    end

    test "status change updates last_activity_at in presence metadata" do
      agent = create_test_agent()
      agent_id = agent.agent_id
      initial_state = State.new!()

      mock_quick_execution()

      {:ok, _pid} =
        AgentSupervisor.start_link(
          agent: agent,
          initial_state: initial_state,
          name: AgentSupervisor.get_name(agent_id),
          presence_module: Sagents.TestPresence
        )

      # Synchronize: ensure handle_continue has completed (presence is tracked)
      _state = AgentServer.get_state(agent_id)

      # Get initial last_activity_at
      initial_metadata = get_presence_metadata(agent_id)
      assert initial_metadata != nil
      initial_activity = initial_metadata.last_activity_at

      # Wait a moment so timestamps differ, then trigger execution
      Process.sleep(50)
      AgentServer.add_message(agent_id, Message.new_user!("test"))
      # Synchronize: ensure message handling and status update completed
      _state = AgentServer.get_state(agent_id)

      # Verify last_activity_at was updated
      updated_metadata = get_presence_metadata(agent_id)
      assert DateTime.compare(updated_metadata.last_activity_at, initial_activity) == :gt

      AgentSupervisor.stop(agent_id)
    end
  end
end
