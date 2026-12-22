defmodule Sagents.AgentServerTaskMessagesTest do
  @moduledoc """
  The AgentServer treats a `{reference, result}` reply or a `:DOWN` message as
  its execution task's only when the reference is that task's monitor
  reference. Any other reply or `:DOWN`, such as one from a `Task.async/1` or
  `Process.monitor/1` a middleware started inside the server, is left to the
  catch-all clause and offered to middleware through `handle_info/3`.

  Runs are stubbed through Mimic and gated on a message, so a test controls
  exactly when a run is in flight. The stub is private to the test and allowed
  for the server, whose run task reaches it through `$callers`, so no other
  process in the VM can consume it.
  """
  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, State}
  alias LangChain.Message

  setup :verify_on_exit!

  setup_all do
    Mimic.copy(Agent)
    :ok
  end

  # Starts work from inside the AgentServer, the way a middleware handler
  # would, and reports every reply and `:DOWN` it is offered back to the test.
  defmodule BackgroundWorkMiddleware do
    @behaviour Sagents.Middleware

    @impl true
    def handle_info(:start_task, state, config) do
      task = Task.async(fn -> :task_done end)
      send(config.test_pid, {:task_started, task.ref})
      {:ok, state}
    end

    def handle_info(:start_monitored_crash, state, config) do
      {_pid, ref} = spawn_monitor(fn -> exit(:boom) end)
      send(config.test_pid, {:monitor_started, ref})
      {:ok, state}
    end

    def handle_info({ref, result}, state, config) when is_reference(ref) do
      send(config.test_pid, {:reply_offered, ref, result})
      {:ok, state}
    end

    def handle_info({:DOWN, ref, :process, _pid, reason}, state, config) do
      send(config.test_pid, {:down_offered, ref, reason})
      {:ok, state}
    end
  end

  defp start_server(agent) do
    {:ok, pid} =
      AgentServer.start_link(
        agent: agent,
        initial_state: State.new!(),
        name: AgentServer.get_name(agent.agent_id),
        pubsub: nil
      )

    Mimic.allow(Agent, self(), pid)
    {:ok, _server, _ref} = AgentServer.subscribe(agent.agent_id)
    pid
  end

  # A stubbed run that reports when it starts and blocks until the test sends
  # `{:finish, fun}`, so the run's result is the test's choice.
  #
  # The gate has no timeout. A timeout would end the run with a result the
  # test did not choose whenever the runner is slow, and the test would then
  # assert on that result. The run ends without `{:finish, fun}` only when the
  # test process exits, so a failed test does not leave the server's
  # `terminate/2` waiting on a run that never finishes.
  defp expect_gated_run(test_pid) do
    Agent
    |> expect(:execute, 1, fn _agent, state, _opts ->
      test_ref = Process.monitor(test_pid)
      send(test_pid, {:run_started, self()})

      receive do
        {:finish, finisher} -> finisher.(state)
        {:DOWN, ^test_ref, :process, _pid, _reason} -> {:ok, state}
      end
    end)
  end

  defp start_gated_run(agent_id) do
    :ok = AgentServer.add_message(agent_id, Message.new_user!("hello"))
    assert_receive {:run_started, run_pid}, 1_000
    assert_receive {:agent, {:status_changed, :running, _}}, 1_000
    run_pid
  end

  defp finish_run(run_pid, result_fun), do: send(run_pid, {:finish, result_fun})

  describe "a {reference, result} reply that is not the execution task's" do
    test "leaves an idle server idle when the result is not a run result" do
      agent = create_test_agent()
      pid = start_server(agent)

      send(pid, {make_ref(), :some_reply})

      # The server answers this after the message above, so it has dealt with it.
      assert AgentServer.get_status(agent.agent_id) == :idle
      assert Process.alive?(pid)
    end

    test "leaves the state alone when the result looks like a run result" do
      agent = create_test_agent()
      pid = start_server(agent)
      state_before = AgentServer.get_state(agent.agent_id)

      send(pid, {make_ref(), {:ok, :not_a_state}})

      assert AgentServer.get_state(agent.agent_id) == state_before
      assert AgentServer.get_status(agent.agent_id) == :idle
    end

    test "does not end a run in flight, which still finishes with its own result" do
      agent = create_test_agent()
      expect_gated_run(self())
      pid = start_server(agent)
      run_pid = start_gated_run(agent.agent_id)

      send(pid, {make_ref(), {:error, :not_the_run}})
      assert AgentServer.get_status(agent.agent_id) == :running

      finish_run(run_pid, fn state -> {:ok, State.put_metadata(state, "finished", true)} end)

      assert_receive {:agent, {:status_changed, :idle, _}}, 2_000
      refute_received {:agent, {:status_changed, :error, _}}
      assert agent.agent_id |> AgentServer.get_state() |> State.get_metadata("finished")
    end
  end

  describe "a :DOWN message that is not the execution task's" do
    test "leaves an idle server idle whatever the exit reason" do
      agent = create_test_agent()
      pid = start_server(agent)

      send(pid, {:DOWN, make_ref(), :process, self(), :killed})

      assert AgentServer.get_status(agent.agent_id) == :idle
      refute_received {:agent, {:status_changed, :error, _}}
    end

    test "does not end a run in flight" do
      agent = create_test_agent()
      expect_gated_run(self())
      pid = start_server(agent)
      run_pid = start_gated_run(agent.agent_id)

      send(pid, {:DOWN, make_ref(), :process, self(), :killed})
      assert AgentServer.get_status(agent.agent_id) == :running

      finish_run(run_pid, fn state -> {:ok, state} end)

      assert_receive {:agent, {:status_changed, :idle, _}}, 2_000
      refute_received {:agent, {:status_changed, :error, _}}
    end
  end

  describe "the execution task's own messages" do
    test "a run that crashes puts the agent into :error" do
      agent = create_test_agent()
      expect_gated_run(self())
      _pid = start_server(agent)
      run_pid = start_gated_run(agent.agent_id)

      finish_run(run_pid, fn _state -> exit(:run_crashed) end)

      assert_receive {:agent, {:status_changed, :error, :run_crashed}}, 1_000
      assert AgentServer.get_status(agent.agent_id) == :error
    end
  end

  describe "a middleware's own tasks and monitors" do
    test "a Task.async/1 reply and its :DOWN reach the middleware that started it" do
      agent = create_test_agent(middleware: [{BackgroundWorkMiddleware, [test_pid: self()]}])
      pid = start_server(agent)

      send(pid, :start_task)

      assert_receive {:task_started, ref}, 1_000
      assert_receive {:reply_offered, ^ref, :task_done}, 1_000
      assert_receive {:down_offered, ^ref, :normal}, 1_000
      assert AgentServer.get_status(agent.agent_id) == :idle
    end

    test "a monitored process that crashes reaches the middleware, and the agent stays idle" do
      agent = create_test_agent(middleware: [{BackgroundWorkMiddleware, [test_pid: self()]}])
      pid = start_server(agent)

      send(pid, :start_monitored_crash)

      assert_receive {:monitor_started, ref}, 1_000
      assert_receive {:down_offered, ^ref, :boom}, 1_000
      assert AgentServer.get_status(agent.agent_id) == :idle
      refute_received {:agent, {:status_changed, :error, _}}
    end
  end
end
