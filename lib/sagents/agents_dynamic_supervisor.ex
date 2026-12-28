defmodule Sagents.AgentsDynamicSupervisor do
  @moduledoc """
  Dynamic supervisor for managing AgentSupervisor instances.

  Each AgentSupervisor manages a single agent (conversation) and its supporting infrastructure.
  This supervisor allows agents to be started and stopped dynamically as conversations are created
  and terminated.

  ## Scope

  Unlike FileSystemSupervisor which scopes by user/project, this supervisor manages individual
  agent instances identified by `agent_id` (typically "conversation-{id}").

  ## Usage

      # Start the supervisor (typically in your Application)
      {:ok, pid} = AgentsDynamicSupervisor.start_link(name: MyApp.AgentsDynamicSupervisor)

      # Start an agent supervisor
      {:ok, agent_sup_pid} = AgentsDynamicSupervisor.start_agent(
        agent_id: "conversation-123",
        agent: agent,
        initial_state: state,
        pubsub: {Phoenix.PubSub, :my_app_pubsub}
      )

      # Stop an agent supervisor
      :ok = AgentsDynamicSupervisor.stop_agent("conversation-123")

      # List all running agents
      agent_ids = AgentsDynamicSupervisor.list_agents()
  """

  use DynamicSupervisor
  require Logger

  alias Sagents.AgentServer
  alias Sagents.AgentSupervisor

  # Milliseconds before the first check that an agent is ready. Doubles each time.
  @initial_poll_delay 10

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Start the AgentsDynamicSupervisor.

  ## Options

  - `:name` - Registered name for the supervisor (optional, defaults to `__MODULE__`)

  ## Examples

      {:ok, pid} = start_link(name: MyApp.AgentsDynamicSupervisor)
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    DynamicSupervisor.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Start a new agent supervisor as a child of this dynamic supervisor.

  ## Parameters

  - `opts` - Keyword list of options passed to AgentSupervisor.start_link/1
    - `:agent_id` - Agent identifier (required, will be extracted to set supervisor name)
    - `:agent` - The Agent struct (required unless `:builder` is given)
    - `:builder` - `{module, function, args}` that builds the start options on
      the node hosting the agent. See `Sagents.AgentSupervisor.start_link/1`.
    - `:initial_state` - State for a conversation with nothing persisted (optional)
    - `:pubsub` - PubSub configuration as `{module(), atom()}` tuple (optional, used only for `Phoenix.Presence` wiring)
    - `:inactivity_timeout` - Timeout in milliseconds (optional)
    - `:shutdown_delay` - Shutdown delay in milliseconds (optional)
    - `:presence_tracking` - Presence tracking configuration (optional)
    - `:conversation_id` - Conversation identifier (optional)
    - `:agent_persistence` - Module implementing `Sagents.AgentPersistence` (optional)
    - `:display_message_persistence` - Module implementing `Sagents.DisplayMessagePersistence` (optional)
    - `:supervisor` - Supervisor reference (optional, defaults to `__MODULE__`)

  ## Returns

  - `{:ok, pid}` - Agent supervisor started successfully
  - `{:ok, pid, info}` - Agent supervisor already running (idempotent)
  - `{:error, :stale_closures}` - The node chosen to host the agent cannot call
    an anonymous function in `opts`, so nothing was started. See
    `Sagents.AgentSupervisor.start_link/1`.
  - `{:error, reason}` - Failed to start

  ## Examples

      {:ok, agent_sup_pid} = AgentsDynamicSupervisor.start_agent(
        agent_id: "conversation-123",
        agent: agent,
        initial_state: state,
        pubsub: {Phoenix.PubSub, :my_app_pubsub}
      )
  """
  @spec start_agent(keyword()) ::
          {:ok, pid()} | {:ok, pid(), :already_started} | {:error, term()}
  def start_agent(opts) do
    supervisor = Keyword.get(opts, :supervisor, __MODULE__)

    # Extract agent_id and set supervisor name
    agent_id = Keyword.fetch!(opts, :agent_id)
    supervisor_name = AgentSupervisor.get_name(agent_id)

    # Add name to opts for AgentSupervisor
    supervisor_opts = Keyword.put(opts, :name, supervisor_name)

    # Record which run of which node requested the start. The child spec keeps
    # it, so AgentSupervisor can tell a start on the requesting node from one
    # Horde placed or moved elsewhere, and use a `:builder` for the latter.
    supervisor_opts = Keyword.put_new(supervisor_opts, :origin, AgentSupervisor.incarnation())

    # Remove :supervisor key as it's not needed by AgentSupervisor
    supervisor_opts = Keyword.delete(supervisor_opts, :supervisor)

    # Start as child of dynamic supervisor
    # Note: DynamicSupervisor always shows :undefined for child IDs in which_children/1
    # This is expected behavior - children are tracked by PID, not ID
    child_spec = %{
      id: AgentSupervisor,
      start: {AgentSupervisor, :start_link, [supervisor_opts]},
      restart: :transient,
      type: :supervisor
    }

    case Sagents.ProcessSupervisor.start_child(supervisor, child_spec) do
      {:ok, pid} ->
        Logger.debug("Started AgentSupervisor for agent_id=#{agent_id}, pid=#{inspect(pid)}")
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        Logger.debug(
          "AgentSupervisor already running for agent_id=#{agent_id}, pid=#{inspect(pid)}"
        )

        {:ok, pid, :already_started}

      :ignore ->
        # AgentSupervisor.start_link/1 logs the modules involved on the node
        # that refused the start.
        {:error, :stale_closures}

      {:error, reason} = error ->
        if registration_timeout?(reason) do
          # Retryable: the :via registration call exceeded Horde's hardcoded 5s
          # default. Logged at warning since `start_agent_sync/1` retries it; a
          # genuinely-live prior registration surfaces as {:already_started, _}
          # above, so we deliberately do NOT trust a possibly-dead remote pid
          # here (Process.alive?/1 can't check a remote node).
          Logger.warning(
            "AgentSupervisor registration for agent_id=#{agent_id} timed out: #{inspect(reason)}"
          )
        else
          Logger.error(
            "Failed to start AgentSupervisor for agent_id=#{agent_id}: #{inspect(reason)}"
          )
        end

        error
    end
  end

  @doc """
  Start a new agent supervisor and wait for it to be ready.

  This is a synchronous version that waits for the AgentServer child to be
  fully registered before returning. See `AgentSupervisor.start_link_sync/1`
  for details on why this is needed.

  ## Parameters

  Same as `start_agent/1`, plus:
  - `:startup_timeout` - Maximum time to wait for AgentServer to be ready (default: 5000ms)
  - `:registration_retries` - How many extra times to retry the start if the
    AgentSupervisor's `:via` registration times out (Horde/distributed only).
    Defaults to `1`. See "Registration timeouts" below.
  - `:registration_retry_backoff` - Milliseconds to wait between registration
    retries (default: 250ms).

  ## Registration timeouts

  Under the `:horde` distribution backend, a newly-spawned `AgentSupervisor`
  registers its `:via` name in `Horde.Registry` before `init/1` runs, via a
  `GenServer.call` that uses Horde's hardcoded 5000ms default. On a busy or
  churning cluster that call can time out, surfacing as
  `{:timeout, {GenServer, :call, [Sagents.Registry, {:register, ...}, 5000]}}`.

  The `GenServer.call` timeout runs *inside the spawning supervisor* during
  `:gen.init_it`, so the timeout exit kills that process — after this error the
  supervisor is gone, not lingering. This function therefore simply **retries**
  the start with a short backoff (up to `:registration_retries` times).

  It deliberately does not try to "recover" by looking the pid back up: the
  process is dead, and the placed pid is typically on a remote node where
  `Process.alive?/1` cannot verify liveness anyway. A genuinely-live prior
  registration (e.g. a concurrent start that won) still surfaces correctly as
  `{:ok, pid, :already_started}` from `start_agent/1`.

  ## Starting an agent that is being stopped

  The agent found by a start can be on its way down, stopped by another caller
  or by its inactivity timeout. When its supervisor goes away before its
  `AgentServer` is ready, the agent is started again, within `:startup_timeout`.

  ## Examples

      {:ok, agent_sup_pid} = AgentsDynamicSupervisor.start_agent_sync(
        agent_id: "conversation-123",
        agent: agent,
        initial_state: state,
        pubsub: {Phoenix.PubSub, :my_app_pubsub},
        startup_timeout: 10_000
      )
  """
  @spec start_agent_sync(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_agent_sync(opts) do
    startup_timeout = Keyword.get(opts, :startup_timeout, 5_000)
    retries = Keyword.get(opts, :registration_retries, 1)
    agent_id = Keyword.fetch!(opts, :agent_id)

    do_start_agent_sync(opts, agent_id, startup_timeout, retries, deadline_in(startup_timeout))
  end

  # `deadline` limits how long this keeps finding supervisors that go away. An
  # agent this call starts itself gets the whole `startup_timeout` to appear.
  defp do_start_agent_sync(opts, agent_id, startup_timeout, retries_left, deadline) do
    case start_agent(opts) do
      {:ok, sup_pid} ->
        await_agent_server(agent_id, sup_pid, deadline_in(startup_timeout))

      {:ok, sup_pid, :already_started} ->
        case await_existing_agent(agent_id, sup_pid, deadline) do
          {:error, :supervisor_down} ->
            do_start_agent_sync(opts, agent_id, startup_timeout, retries_left, deadline)

          result ->
            result
        end

      {:error, reason} = error ->
        if retries_left > 0 and registration_timeout?(reason) do
          backoff = Keyword.get(opts, :registration_retry_backoff, 250)

          Logger.warning(
            "Retrying AgentSupervisor start for agent_id=#{agent_id} after registration " <>
              "timeout (#{retries_left} attempt(s) left, backoff=#{backoff}ms)"
          )

          Process.sleep(backoff)

          # A registration can use up the whole timeout before it fails, so the
          # retry gets a deadline of its own.
          do_start_agent_sync(
            opts,
            agent_id,
            startup_timeout,
            retries_left - 1,
            deadline_in(startup_timeout)
          )
        else
          error
        end
    end
  end

  @doc """
  Stop an agent supervisor.

  ## Parameters

  - `agent_id` - Agent identifier
  - `opts` - Options (optional)
    - `:supervisor` - Supervisor reference (defaults to `__MODULE__`)
    - `:reason` - Exit reason used when the agent is stopped directly rather
      than through the supervisor (defaults to `:normal`). See below.
    - `:timeout` - Shutdown timeout in milliseconds for that direct stop
      (defaults to `:infinity`)

  ## Returns

  - `:ok` - The agent is no longer running
  - `{:error, :not_found}` - No agent is registered under `agent_id`
  - `{:error, :registry_unavailable}` - This node's registry is shutting down
  - `{:error, reason}` - The direct stop failed, for example on `:timeout`

  ## Stopping an agent placed on another node

  Under the `:horde` distribution backend, the registry and the supervisor
  replicate their state separately. Shortly after an agent starts on another
  node, this node's registry can already name its `AgentSupervisor` while this
  node's supervisor does not yet hold it as a child, and
  `Horde.DynamicSupervisor.terminate_child/2` answers `{:error, :not_found}`.
  When that happens the `AgentSupervisor` is stopped directly by pid with
  `Supervisor.stop/3`, which works across nodes. The child is `:transient`, so
  its supervisor does not restart it after a `:normal` or `:shutdown` exit.

  ## Examples

      :ok = AgentsDynamicSupervisor.stop_agent("conversation-123")
      :ok = AgentsDynamicSupervisor.stop_agent("conversation-123", reason: :shutdown, timeout: 5000)
  """
  @spec stop_agent(String.t(), keyword()) ::
          :ok | {:error, :not_found | :registry_unavailable | term()}
  def stop_agent(agent_id, opts \\ []) when is_binary(agent_id) do
    supervisor = Keyword.get(opts, :supervisor, __MODULE__)

    with {:ok, pid} <- AgentSupervisor.get_pid(agent_id),
         :ok <- terminate_agent_supervisor(supervisor, pid, opts) do
      Logger.debug("Stopped AgentSupervisor for agent_id=#{agent_id}")
      :ok
    end
  end

  defp terminate_agent_supervisor(supervisor, pid, opts) do
    case Sagents.ProcessSupervisor.terminate_child(supervisor, pid) do
      :ok ->
        :ok

      # The registry names the pid but this node's supervisor does not hold it
      # as a child, which under Horde means the process CRDT has not synced it
      # here yet. Stop it directly instead.
      {:error, :not_found} ->
        stop_directly(
          pid,
          Keyword.get(opts, :reason, :normal),
          Keyword.get(opts, :timeout, :infinity)
        )
    end
  end

  defp stop_directly(pid, reason, timeout) do
    Supervisor.stop(pid, reason, timeout)
  catch
    # Gone between the lookup and the stop. The caller asked for it not to be
    # running, and it is not.
    :exit, :noproc -> :ok
    :exit, {:noproc, _call} -> :ok
    :exit, reason -> {:error, reason}
  end

  @doc """
  List all running agent IDs.

  ## Parameters

  - `supervisor` - Supervisor reference (optional, defaults to `__MODULE__`)

  ## Returns

  List of agent_id strings

  ## Examples

      agent_ids = AgentsDynamicSupervisor.list_agents()
      # => ["conversation-1", "conversation-2"]
  """
  @spec list_agents(atom() | pid()) :: [String.t()]
  def list_agents(supervisor \\ __MODULE__) do
    Sagents.ProcessSupervisor.which_children(supervisor)
    |> Enum.map(fn {_id, pid, _type, _modules} ->
      # Get agent_id from the AgentSupervisor's registered name via Registry.
      # keys/1 raises on a node whose registry is gone, which is the right
      # answer for a listing: an empty or short list reads as a real result.
      case Sagents.ProcessRegistry.keys(pid) do
        [{:agent_supervisor, agent_id}] -> agent_id
        _other -> nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Count running agents.

  ## Parameters

  - `supervisor` - Supervisor reference (optional, defaults to `__MODULE__`)

  ## Examples

      count = AgentsDynamicSupervisor.count_agents()
      # => 5
  """
  @spec count_agents(atom() | pid()) :: non_neg_integer()
  def count_agents(supervisor \\ __MODULE__) do
    Sagents.ProcessSupervisor.count_children(supervisor).active
  end

  # ============================================================================
  # Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  # Matches the exact shape of a Horde `:via` registration timeout, e.g.
  # `{:timeout, {GenServer, :call, [Sagents.Registry, {:register, _, _, _}, 5000]}}`.
  # Anything else (a real crash, :already_present, etc.) is a genuine failure.
  defp registration_timeout?(
         {:timeout, {GenServer, :call, [registry, {:register, _key, _value, _pid} | _rest]}}
       ) do
    registry == Sagents.ProcessRegistry.registry_name()
  end

  defp registration_timeout?(_reason), do: false

  defp deadline_in(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp await_agent_server(agent_id, sup_pid, deadline, monitor \\ nil) do
    case wait_for_agent_ready(agent_id, deadline, monitor, @initial_poll_delay) do
      :ok -> {:ok, sup_pid}
      {:error, _reason} = error -> error
    end
  end

  # As `await_agent_server/3`, but answers `{:error, :supervisor_down}` when the
  # supervisor goes away first.
  defp await_existing_agent(agent_id, sup_pid, deadline) do
    monitor = Process.monitor(sup_pid)
    result = await_agent_server(agent_id, sup_pid, deadline, monitor)
    Process.demonitor(monitor, [:flush])

    # Under Horde the registry can name the dead supervisor a little longer, and
    # the next start would find it again.
    if result == {:error, :supervisor_down}, do: Process.sleep(@initial_poll_delay)

    result
  end

  # Waits on the AgentServer's own registration, which is the key every caller
  # of a started agent looks up.
  #
  # An AgentSupervisor registers its `:via` name inside `:gen.init_it`, before
  # `init/1` runs, while its AgentServer child registers only once that `init/1`
  # has finished loading persisted state. Waiting on the supervisor's key
  # reports ready during the span between the two, and a caller acting on that
  # gets `:agent_not_running` from the very next lookup. The two keys are
  # written to the registry at different moments, so under Horde they also reach
  # another node's replica at different moments.
  defp wait_for_agent_ready(agent_id, deadline, monitor, delay) do
    case AgentServer.fetch_pid(agent_id) do
      {:ok, pid} ->
        if exited?(pid),
          do: poll_agent_ready(agent_id, deadline, monitor, delay),
          else: :ok

      {:error, :not_running} ->
        poll_agent_ready(agent_id, deadline, monitor, delay)

      {:error, :registry_unavailable} = error ->
        # The node started shutting down mid-start. Polling cannot succeed
        # again on this node, so fail fast instead of burning the timeout.
        error
    end
  end

  defp poll_agent_ready(agent_id, deadline, monitor, delay) do
    if System.monotonic_time(:millisecond) < deadline do
      receive do
        {:DOWN, ^monitor, :process, _pid, _reason} -> {:error, :supervisor_down}
      after
        # Exponential backoff with max 100ms
        delay -> wait_for_agent_ready(agent_id, deadline, monitor, min(delay * 2, 100))
      end
    else
      {:error, :timeout_waiting_for_agent}
    end
  end

  # A name can stay registered for a moment after its process has exited. This
  # can only be checked for a process on this node.
  defp exited?(pid), do: node(pid) == node() and not Process.alive?(pid)
end
