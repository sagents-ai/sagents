defmodule Sagents.AgentSupervisor do
  @moduledoc """
  Custom supervisor for managing an Agent and its supporting infrastructure.

  AgentSupervisor coordinates the lifecycle of:
  - AgentServer - Agent execution and state management
  - SubAgentsDynamicSupervisor - Dynamic supervisor for spawning sub-agents

  ## Supervision Strategy

  Uses `:rest_for_one` strategy to ensure crash resilience:
  - If AgentServer crashes, SubAgentsDynamicSupervisor restarts
  - SubAgentsDynamicSupervisor crashes only affect itself

  ## Filesystem Integration

  Filesystems are now managed independently via FileSystemSupervisor.
  Agents reference filesystems through the `filesystem_scope` field in the Agent struct.
  See `Sagents.FileSystem` for filesystem lifecycle management.

  ## Configuration

  Accepts a keyword list with:
  - `:agent` - The Agent struct (required unless `:builder` is given)
  - `:initial_state` - State for a conversation with nothing persisted (optional). With
    `:agent_persistence`, the AgentServer loads the persisted conversation on every start
    and uses this only when there is none.
  - `:pubsub` - PubSub configuration as `{module(), atom()}` tuple or `nil` (optional, default: nil)
  - `:shutdown_delay` - Delay in milliseconds to allow the supervisor to gracefully stop all children (optional, default: 5000)
  - `:conversation_id` - Optional conversation identifier for message persistence (optional, default: nil)
  - `:agent_persistence` - Module implementing `Sagents.AgentPersistence` (optional, default: nil)
  - `:display_message_persistence` - Module implementing `Sagents.DisplayMessagePersistence` (optional, default: nil)

  ## Examples

      # Minimal configuration
      {:ok, agent} = Agent.new(
        agent_id: "my-agent",
        model: model,
        base_system_prompt: "You are a helpful assistant."
      )

      {:ok, sup_pid} = AgentSupervisor.start_link(agent: agent)

      # With initial state and PubSub
      initial_state = State.new!(%{
        messages: [Message.new_user!("Hello!")]
      })

      {:ok, sup_pid} = AgentSupervisor.start_link(
        agent: agent,
        initial_state: initial_state,
        pubsub: {Phoenix.PubSub, :my_app_pubsub}
      )

      # With external filesystem
      # Start filesystem separately
      {:ok, config} = FileSystemConfig.new(%{
        scope_key: {:user, 123},
        base_directory: "Memories",
        persistence_module: Sagents.FileSystem.Persistence.Disk,
        storage_opts: [path: "/data/users/123"]
      })
      {:ok, _fs_pid} = FileSystem.ensure_filesystem({:user, 123}, [config])

      # Create agent with filesystem reference
      {:ok, agent} = Agent.new(%{
        agent_id: "my-agent",
        model: model,
        filesystem_scope: {:user, 123}
      })

      {:ok, sup_pid} = AgentSupervisor.start_link(agent: agent)
  """

  # `:transient` because a `:normal` exit means the agent was stopped or timed
  # out. A supervisor that restarted it would undo that.
  use Supervisor, restart: :transient
  require Logger

  alias Sagents.Agent
  alias Sagents.AgentServer
  alias Sagents.BuildHandoff
  alias Sagents.Closures
  alias Sagents.ProcessRegistry
  alias Sagents.SubAgentsDynamicSupervisor

  @doc """
  Get the name of the AgentSupervisor process for a specific agent.

  ## Examples

      name = AgentSupervisor.get_name("my-agent-1")
      AgentSupervisor.stop(name)
  """
  @spec get_name(String.t()) :: GenServer.name()
  def get_name(agent_id) when is_binary(agent_id) do
    ProcessRegistry.via_tuple({:agent_supervisor, agent_id})
  end

  @doc """
  Get the PID of an AgentSupervisor by agent_id.

  `{:error, :registry_unavailable}` means this node's registry could not answer,
  not that nothing is running. It is deliberately distinct from `:not_found`:
  treating it as "not found" makes callers start a second AgentSupervisor for an
  agent that already has one. See `docs/deployment.md`.

  ## Examples

      {:ok, pid} = AgentSupervisor.get_pid("my-agent-1")
      {:error, :not_found} = AgentSupervisor.get_pid("non-existent")
  """
  @spec get_pid(String.t()) :: {:ok, pid()} | {:error, :not_found | :registry_unavailable}
  def get_pid(agent_id) when is_binary(agent_id) do
    case ProcessRegistry.fetch({:agent_supervisor, agent_id}) do
      {:ok, pid} -> {:ok, pid}
      {:error, :not_registered} -> {:error, :not_found}
      {:error, :registry_unavailable} = error -> error
    end
  end

  @doc """
  Stop the AgentSupervisor.

  `{:error, :registry_unavailable}` means this node's registry could not answer,
  so nothing was stopped and nothing is known about whether anything was
  running. It is distinct from `:not_found` for the same reason it is in
  `get_pid/1`.

  ## Examples

      AgentSupervisor.stop("my-agent-1")
      AgentSupervisor.stop("my-agent-1", 10_000) # 10 second timeout

  """
  @spec stop(String.t(), timeout()) :: :ok | {:error, :not_found | :registry_unavailable}
  def stop(agent_id, timeout \\ 5_000) do
    case get_pid(agent_id) do
      {:ok, pid} ->
        Supervisor.stop(pid, :normal, timeout)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Start the AgentSupervisor.

  ## Options

  - `:agent` - The Agent struct (required unless `:builder` is given)
  - `:initial_state` - State for a conversation with nothing persisted (optional). With
    `:agent_persistence`, the AgentServer loads the persisted conversation on every start
    and uses this only when there is none.
  - `:pubsub` - PubSub configuration as `{module(), atom()}` tuple or `nil` (optional, default: nil).
    Used only for `Phoenix.Presence` `presence_diff` wiring; per-agent events are
    delivered directly to subscriber pids via `Sagents.Publisher`.
  - `:inactivity_timeout` - Timeout in milliseconds for automatic shutdown (optional, default: 300_000 - 5 minutes)
    Set to `nil` or `:infinity` to disable automatic shutdown
    An agent that is running a turn is never stopped by it; the countdown
    starts over when the turn ends. Published events and `touch/1` count as
    activity and restart it.
  - `:name` - Supervisor name registration (optional)
  - `:shutdown_delay` - Delay in milliseconds to allow the supervisor to gracefully stop all children (optional, default: 5000)
  - `:conversation_id` - Optional conversation identifier for message persistence (optional, default: nil)
  - `:agent_persistence` - Module implementing `Sagents.AgentPersistence` (optional, default: nil)
  - `:display_message_persistence` - Module implementing `Sagents.DisplayMessagePersistence` (optional, default: nil)

  - `:builder` - `{module, function, args}` that builds the start options on the
    node hosting the agent (optional). See "Building on the hosting node".

  ## Building on the hosting node

  Under the `:horde` distribution these options travel between nodes. Horde can
  place a start on another member, and it restarts a departed node's agents on a
  survivor from the options of the original start. During a rolling deploy those
  nodes run different builds, so an `%Agent{}` built on one of them carries that
  build's configuration: its system prompt, tools, and middleware config, and
  anonymous functions that only that build can call.

  A `:builder` lets the hosting node build its own. `start_link/1` calls
  `apply(module, function, args)` instead of using `:agent` when:

  - there is no `:agent`,
  - the start was requested by a different node, or by an earlier run of this
    node (`Sagents.AgentsDynamicSupervisor.start_agent/1` records which), or
  - the options hold an anonymous function this node cannot call.

  The builder runs in the new `AgentSupervisor` process, during its `init/1`,
  so anything it leaves in the process dictionary stays with this agent. It
  does not run in the calling process, so it cannot rely on that process's
  dictionary, `self()`, or context.

  The builder returns `{:ok, opts}` or `{:error, reason}`. The returned options
  replace those of the original start, and options it does not return are kept,
  so a builder returns everything it is responsible for (normally `:agent`,
  `:initial_state`, and any configuration derived alongside them). An error is
  returned from `start_link/1`, and on a handover the agent is not started.

  `Sagents.Session` leaves `:agent` out of the options under `:horde` and hands
  the agent it built to the start through a table on its own node. A start that
  Horde places on that node, by the same run, starts from that agent without
  calling the builder. A start placed on another node, a handover, and a
  restart by a supervisor find nothing there and call the builder.

  Store only modules and plain data in `args`. They travel with the options, so
  an anonymous function in `args` has the same problem the builder exists to
  avoid. Keep them to what identifies the agent (an id, a scope, request
  inputs) and let the builder derive the rest, since `args` were produced by
  whatever build requested the start.

  `Sagents.Session` supplies a builder that re-runs the configured router and
  factory.

  ## Functions the local node cannot call

  Returns `:ignore`, starting nothing, when the options it would start with hold
  an anonymous function this node cannot call. See `Sagents.Closures`. With a
  `:builder` this only happens when the builder's own `args`, or options it does
  not return, hold one.

  An agent started with such a function would run normally and fail every tool
  call, so it is not started. Nothing is left registered for it, and the next
  start builds the agent from the code this node is running.

  ## Examples

      {:ok, sup_pid} = AgentSupervisor.start_link(
        agent: agent,
        pubsub: {Phoenix.PubSub, :my_app_pubsub}
      )

      {:ok, sup_pid} = AgentSupervisor.start_link(
        agent: agent,
        name: AgentSupervisor.get_name("agent-123")
      )

      # With custom inactivity timeout
      {:ok, sup_pid} = AgentSupervisor.start_link(
        agent: agent,
        inactivity_timeout: 600_000  # 10 minutes
      )

      # Disable automatic shutdown
      {:ok, sup_pid} = AgentSupervisor.start_link(
        agent: agent,
        inactivity_timeout: nil
      )
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(config) do
    {name, config} = Keyword.pop(config, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, config, name: name)
  end

  @doc false
  # Identifies this run of this node. `:creation` changes each time a node
  # starts, so a node that restarts under the same name on a new build does not
  # match an `:origin` recorded by its previous run.
  @spec incarnation() :: {node(), non_neg_integer()}
  def incarnation, do: {node(), :erlang.system_info(:creation)}

  defp prepare_config(config) do
    {builder, config} = Keyword.pop(config, :builder)
    {origin, config} = Keyword.pop(config, :origin)
    {handoff, config} = Keyword.pop(config, :build_handoff)
    config = take_handed_off_build(config, handoff, origin)

    case builder do
      nil ->
        {:ok, config}

      {module, function, args} when is_atom(module) and is_atom(function) and is_list(args) ->
        case rebuild_reason(config, origin) do
          nil -> {:ok, config}
          reason -> build(builder, config, reason)
        end

      other ->
        raise ArgumentError,
              "`:builder` must be a {module, function, args} tuple, got: #{inspect(other)}"
    end
  end

  # A start whose options leave out the built agent can carry a key to it in
  # this node's build handoff table (see `Sagents.Session`). The entry exists
  # only on the node and run that requested the start, and only until it is
  # taken, so a start Horde placed elsewhere, a handover, and a restart by a
  # supervisor all find nothing and fall through to the builder.
  defp take_handed_off_build(config, nil, _origin), do: config

  defp take_handed_off_build(config, handoff, origin) do
    with false <- Keyword.has_key?(config, :agent),
         true <- origin == incarnation(),
         {:ok, build} <- BuildHandoff.take(handoff) do
      Logger.debug(
        "Starting agent #{inspect(Keyword.get(config, :agent_id))} on #{node()} " <>
          "from the build made by the process that requested the start"
      )

      Keyword.merge(config, build)
    else
      _no_build -> config
    end
  end

  # A start with no `:origin` did not come through AgentsDynamicSupervisor and
  # was requested on this node.
  defp rebuild_reason(config, origin) do
    cond do
      not Keyword.has_key?(config, :agent) -> :no_agent
      origin not in [nil, incarnation()] -> :other_origin
      Closures.stale_modules(config) != [] -> :stale_closures
      true -> nil
    end
  end

  defp build({module, function, args}, config, reason) do
    case apply(module, function, args) do
      {:ok, built} when is_list(built) ->
        config = Keyword.merge(config, Keyword.delete(built, :name))

        Logger.info(
          "Built agent #{inspect(agent_id_from(config))} on #{node()} with " <>
            "#{inspect(module)}.#{function}/#{length(args)} (#{reason})"
        )

        :telemetry.execute(
          [:sagents, :agent, :built],
          %{count: 1},
          %{agent_id: agent_id_from(config), reason: reason, node: node()}
        )

        {:ok, config}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:invalid_builder_return, other}}
    end
  end

  defp check_closures(config) do
    case Closures.stale_modules(config) do
      [] ->
        :ok

      modules ->
        Logger.warning(
          "Not starting agent #{inspect(agent_id_from(config))} on #{node()}: its " <>
            "configuration holds anonymous functions from #{inspect(modules)} that were " <>
            "created by a different version of the code than this node runs."
        )

        :telemetry.execute(
          [:sagents, :agent, :stale_closures],
          %{count: 1},
          %{agent_id: agent_id_from(config), modules: modules, node: node()}
        )

        :ignore
    end
  end

  defp agent_id_from(config) do
    case Keyword.get(config, :agent) do
      %Agent{agent_id: agent_id} -> agent_id
      _other -> Keyword.get(config, :agent_id)
    end
  end

  @doc """
  Start the AgentSupervisor and wait for the AgentServer to be ready.

  This is a synchronous version of `start_link/1` that waits for the AgentServer
  child process to be fully registered before returning. This prevents race
  conditions where callers try to interact with the AgentServer (e.g., subscribe,
  add_message) before it's ready.

  ## Why This Is Needed

  When `start_link/1` returns successfully, the supervisor is running but its
  children are still completing their initialization asynchronously. If you
  immediately try to call `AgentServer.get_pid/1` or `AgentServer.subscribe/1`,
  the AgentServer might not be registered yet, causing failures.

  This function solves that by:
  1. Starting the supervisor normally
  2. Polling for the AgentServer to be registered with exponential backoff
  3. Returning only when the AgentServer is confirmed ready

  ## Use Cases

  Use this function when you need immediate access to the AgentServer:
  - Web request handlers that need to subscribe or send messages right away
  - CLI tools that need synchronous agent startup
  - Test setups that require the agent to be fully ready

  Use regular `start_link/1` when:
  - Startup timing isn't critical
  - You can handle eventual consistency
  - You're starting many agents in parallel

  ## Options

  Same as `start_link/1`, plus:
  - `:startup_timeout` - Maximum time to wait for AgentServer readiness (default: 5000ms)

  ## Examples

      # Start and wait for agent to be ready
      {:ok, sup_pid} = AgentSupervisor.start_link_sync(
        agent: agent,
        pubsub: {Phoenix.PubSub, :my_app_pubsub}
      )

      # Agent is guaranteed to be ready - safe to use immediately
      :ok = AgentServer.subscribe(agent.agent_id)

      # Custom startup timeout
      {:ok, sup_pid} = AgentSupervisor.start_link_sync(
        agent: agent,
        startup_timeout: 10_000
      )

  ## Returns

  - `{:ok, supervisor_pid}` - Supervisor started and AgentServer is ready
  - `{:error, {:agent_startup_timeout, agent_id}}` - AgentServer failed to become ready
  - `{:error, :stale_closures}` - The options hold an anonymous function this
    node cannot call, so nothing was started. See `start_link/1`.
  - `{:error, reason}` - Supervisor failed to start
  """
  @spec start_link_sync(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link_sync(config) do
    # Extract startup_timeout before passing to start_link
    {startup_timeout, config} = Keyword.pop(config, :startup_timeout, 5_000)

    # Get agent_id for waiting. A start that builds its agent names it up front.
    agent_id =
      case Keyword.fetch(config, :agent) do
        {:ok, %Agent{agent_id: agent_id}} -> agent_id
        :error -> Keyword.fetch!(config, :agent_id)
      end

    # Start supervisor normally
    case start_link(config) do
      {:ok, sup_pid} ->
        # Wait for AgentServer to be ready
        case wait_for_agent_ready(agent_id, startup_timeout) do
          :ok ->
            {:ok, sup_pid}

          {:error, :timeout} ->
            {:error, {:agent_startup_timeout, agent_id}}
        end

      {:error, {:already_started, sup_pid}} ->
        # Already running - verify AgentServer is ready
        case wait_for_agent_ready(agent_id, startup_timeout) do
          :ok ->
            {:ok, sup_pid}

          {:error, :timeout} ->
            {:error, {:agent_startup_timeout, agent_id}}
        end

      :ignore ->
        {:error, :stale_closures}

      error ->
        error
    end
  end

  @impl true
  def init(config) do
    # The build and the closure check run here, in this agent's own supervisor
    # process on the node that hosts it, so both happen against the code that
    # will run the agent. Anything a router or factory leaves in the process
    # dictionary stays with this agent rather than in the placing supervisor,
    # which every agent on the node shares. The placing supervisor still waits
    # for init/1 to return before it handles its next request.
    #
    # A builder error is thrown rather than returned. `:supervisor` accepts only
    # `{:ok, spec}` or `:ignore` from this callback, but the gen_server running
    # it treats a value thrown from init as its result, and `{:error, reason}`
    # there ends the start without a crash: the name is released, the process
    # exits `:normal` (so a linked caller is not taken down), and start_link/1
    # returns `{:error, reason}`.
    with {:ok, config} <- prepare_config(config),
         :ok <- check_closures(config) do
      init_children(config)
    else
      {:error, _reason} = error -> throw(error)
      :ignore -> :ignore
    end
  end

  defp init_children(config) do
    # Extract and validate agent first (before accessing agent_id)
    agent = Keyword.fetch!(config, :agent)

    # Validate agent
    unless is_struct(agent, Agent) do
      raise ArgumentError, "`:agent` must be a Sagents.Agent struct"
    end

    # Extract agent_id from the agent
    agent_id = agent.agent_id

    unless is_binary(agent_id) and agent_id != "" do
      raise ArgumentError, "Agent must have a valid agent_id"
    end

    # Extract remaining configuration
    #
    # Persisted state is not loaded here. The AgentServer loads it in its own
    # init/1 so that every start of the AgentServer, including a restart by this
    # supervisor, reads the conversation as it is now. `:initial_state` is
    # passed through as the fallback for a conversation with nothing persisted.
    initial_state = Keyword.get(config, :initial_state)
    pubsub = Keyword.get(config, :pubsub)
    inactivity_timeout = Keyword.get(config, :inactivity_timeout, 300_000)
    shutdown_delay = Keyword.get(config, :shutdown_delay, 5000)
    presence_tracking = Keyword.get(config, :presence_tracking)
    conversation_id = Keyword.get(config, :conversation_id)
    agent_persistence = Keyword.get(config, :agent_persistence)
    display_message_persistence = Keyword.get(config, :display_message_persistence)
    message_preprocessor = Keyword.get(config, :message_preprocessor)
    presence_module = Keyword.get(config, :presence_module)
    initial_subscribers = Keyword.get(config, :initial_subscribers, [])
    pending_resume = Keyword.get(config, :pending_resume)
    pending_resume_for = Keyword.get(config, :pending_resume_for)

    # Build AgentServer options
    agent_server_opts = [
      agent: agent,
      initial_state: initial_state,
      inactivity_timeout: inactivity_timeout,
      shutdown_delay: shutdown_delay,
      id: agent_id,
      name: AgentServer.get_name(agent_id),
      initial_subscribers: initial_subscribers
    ]

    # Add pubsub if provided
    agent_server_opts =
      if pubsub, do: Keyword.put(agent_server_opts, :pubsub, pubsub), else: agent_server_opts

    # Add presence_tracking if provided
    agent_server_opts =
      if presence_tracking,
        do: Keyword.put(agent_server_opts, :presence_tracking, presence_tracking),
        else: agent_server_opts

    # Add conversation_id if provided
    agent_server_opts =
      if conversation_id,
        do: Keyword.put(agent_server_opts, :conversation_id, conversation_id),
        else: agent_server_opts

    # Add agent_persistence if provided
    agent_server_opts =
      if agent_persistence,
        do: Keyword.put(agent_server_opts, :agent_persistence, agent_persistence),
        else: agent_server_opts

    # Add display_message_persistence if provided
    agent_server_opts =
      if display_message_persistence,
        do:
          Keyword.put(
            agent_server_opts,
            :display_message_persistence,
            display_message_persistence
          ),
        else: agent_server_opts

    # Add message_preprocessor if provided
    agent_server_opts =
      if message_preprocessor,
        do: Keyword.put(agent_server_opts, :message_preprocessor, message_preprocessor),
        else: agent_server_opts

    # Add presence_module if provided
    agent_server_opts =
      if presence_module,
        do: Keyword.put(agent_server_opts, :presence_module, presence_module),
        else: agent_server_opts

    # Add pending_resume if provided (an interrupt answer submitted while the
    # agent was asleep, applied at boot before the initial status broadcast)
    agent_server_opts =
      if pending_resume,
        do:
          agent_server_opts
          |> Keyword.put(:pending_resume, pending_resume)
          |> Keyword.put(:pending_resume_for, pending_resume_for),
        else: agent_server_opts

    # Build child specifications
    # Note: FileSystemServer is now managed independently via FileSystemSupervisor
    # Agents reference filesystems through the filesystem_scope field
    children = [
      # 1. AgentServer - manages agent execution
      {AgentServer, agent_server_opts},

      # 2. SubAgentsDynamicSupervisor - for spawning sub-agents
      {SubAgentsDynamicSupervisor, agent_id: agent_id}
    ]

    # Use :rest_for_one strategy
    # - AgentServer crash: SubAgentsDynamicSupervisor restarts
    # - SubAgentsDynamicSupervisor crash: only itself restarts
    Supervisor.init(children, strategy: :rest_for_one)
  end

  ## Private Helpers

  # Wait for the AgentServer to be registered and ready
  # Retries with exponential backoff up to the timeout
  defp wait_for_agent_ready(agent_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_agent_ready(agent_id, deadline, 10, 0)
  end

  defp do_wait_for_agent_ready(agent_id, deadline, retry_delay_ms, attempt) do
    case AgentServer.fetch_pid(agent_id) do
      {:error, :not_running} ->
        now = System.monotonic_time(:millisecond)
        time_left = deadline - now

        if now >= deadline do
          Logger.error(
            "AgentServer #{agent_id} failed to register within timeout (#{attempt} attempts)"
          )

          {:error, :timeout}
        else
          # Log first few attempts and then periodically
          if attempt < 3 or rem(attempt, 10) == 0 do
            Logger.debug(
              "AgentServer #{agent_id} not yet registered, retrying... (attempt #{attempt}, #{time_left}ms left)"
            )
          end

          # Sleep briefly and retry with exponential backoff (max 100ms)
          Process.sleep(retry_delay_ms)
          next_delay = min(retry_delay_ms * 2, 100)
          do_wait_for_agent_ready(agent_id, deadline, next_delay, attempt + 1)
        end

      {:ok, pid} when is_pid(pid) ->
        :ok

      {:error, :registry_unavailable} = error ->
        # This node is starting down while an agent is starting up. Retrying
        # cannot succeed here, so surface the condition instead of spending the
        # whole timeout on it.
        error
    end
  end
end
