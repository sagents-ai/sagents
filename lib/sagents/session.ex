defmodule Sagents.Session do
  @moduledoc """
  Session lifecycle for conversation-centric agents. Owns the procedural
  work of: router consult, factory invocation, state seeding, supervisor
  config, subscriber wiring.

  ## Configuration

  Session functions take a `config` map with the following keys:

  - `:factory_router` - module implementing `Sagents.FactoryRouter`.
  - `:agent_persistence` - module implementing `Sagents.AgentPersistence`.
  - `:display_message_persistence` - module implementing
    `Sagents.DisplayMessagePersistence`.
  - `:pubsub` - `{Phoenix.PubSub, name}` tuple.
  - `:presence_module` - Phoenix Presence module.
  - `:inactivity_timeout` - milliseconds before agent stops on idle.
  - `:agent_id_fun` - 1-arity function mapping `conversation_id` →
    `agent_id` string.

  ## Factory contract

  Factories implement `c:Sagents.Factory.create_agent/2` taking
  `(agent_id, config)` and returning `{:ok, agent, session_opts}`. The
  router supplies `config` verbatim — by convention a typed struct from
  a paired `*Config` module. The library recognizes these keys in
  `session_opts`:

  - `:fresh_state_attrs` - map seeded into `Sagents.State.new!/1` on fresh
    state only (ignored when persisted state is restored). Use this to
    pre-populate todos, scratchpad data, or any other initial state. For
    seeding todos:

        {:ok, agent, fresh_state_attrs: %{todos: my_todos}}

  - `:supervisor_opts` - keyword list merged into the supervisor_config
    passed to `Sagents.AgentsDynamicSupervisor.start_agent_sync/1`. Use
    this for per-factory `AgentSupervisor` / `AgentServer` configuration
    such as `:message_preprocessor` or any other supervisor-level opt.
    The library does NOT inspect the contents — keys are forwarded
    verbatim, so factories can pass anything the supervisor accepts
    (including future additions) without requiring a library change.

  All other keys in `session_opts` are app-internal; the library plumbs
  them through but does not inspect them.

  ## Rebuilding on the hosting node

  Every agent is started with a `:builder` (see
  `Sagents.AgentSupervisor.start_link/1`) that repeats the router and factory
  calls from the scope, conversation id, and `:request_opts`. When Horde places
  or moves the agent onto a node other than the one that built it, or a
  supervisor restarts it, the hosting node builds the agent again from its own
  code. The router and factory therefore have to work outside the calling
  process; see `Sagents.Factory`.

  The agent is first built in the calling process, so router and factory
  errors are returned to the caller. Under the `:horde` backend that agent and
  its initial state are not part of the start options Horde stores: Horde
  replicates those options to every node and resends them on each sync, so an
  idle agent's cost would grow with their size. They are handed to the start
  through a table on the calling node instead. When Horde places the agent on
  that node, it starts from the caller's build, and the router and factory run
  once, in the calling process. When Horde places it on another node, that node
  builds it.

  The build does not read the persisted conversation. The `Sagents.AgentServer`
  reads it when it starts, and uses the initial state only when nothing is
  persisted.
  """

  require Logger

  alias Sagents.{
    AgentServer,
    AgentSupervisor,
    AgentsDynamicSupervisor,
    AgentUtils,
    BuildHandoff,
    Publisher,
    State,
    Subscriber
  }

  @type config :: %{
          required(:factory_router) => module(),
          required(:agent_persistence) => module(),
          required(:display_message_persistence) => module(),
          required(:pubsub) => {module(), atom()},
          required(:presence_module) => module(),
          required(:inactivity_timeout) => pos_integer(),
          required(:agent_id_fun) => (term() -> String.t())
        }

  @type session_info :: %{
          agent_id: String.t(),
          pid: pid(),
          conversation_id: term(),
          started: boolean()
        }

  @doc """
  Starts (or returns the existing) agent session for a conversation.

  Idempotent: if an agent is already running for `conversation_id`, returns
  the existing session info without consulting the router or factory again.

  `session_info.started` distinguishes the two: `true` when this call created
  the process, `false` when it found one already up. Callers that pass
  start-time-only options (`:initial_subscribers`, `:pending_resume`) need
  this, because those options are consumed by `init/1` and are silently
  ignored on the already-running path.

  ## Options

  - `:scope` — Phoenix scope (forwarded to factory + persistence).
  - `:request_opts` — keyword list passed to the router as the third
    argument. Routers commonly forward this verbatim into `factory_opts`.
  - `:initial_subscribers` — list of `{channel, pid}` or `{channel, pid, opts}`
    tuples seeded as subscribers before the agent's `init/1` returns. Use to
    atomically start-and-subscribe. `opts` accepts `:tag` / `:tagged`; see
    `Sagents.AgentServer.subscribe/3`.
  - `:pending_resume` — a resume payload applied during boot, before the
    initial status broadcast. See `resume/4`, which is the supported way to
    set this.
  - `:pending_resume_for`: the tool call ids of the interrupt
    `:pending_resume` answers (see
    `Sagents.AgentUtils.interrupt_tool_call_ids/1`). The answer is applied
    only if the agent boots waiting on exactly those calls. `resume/4` sets
    this from the host's `:interrupt_data`.
  """
  @spec start(config(), conversation_id :: term(), opts :: keyword()) ::
          {:ok, session_info()} | {:error, term()}
  def start(config, conversation_id, opts \\ []) do
    agent_id = config.agent_id_fun.(conversation_id)

    case AgentServer.fetch_pid(agent_id) do
      {:error, :not_running} ->
        do_start(config, conversation_id, agent_id, opts)

      {:ok, pid} ->
        Logger.debug("Agent session already running for conversation #{inspect(conversation_id)}")

        {:ok,
         %{
           agent_id: agent_id,
           pid: pid,
           conversation_id: conversation_id,
           started: false
         }}

      {:error, :registry_unavailable} = error ->
        # This node cannot answer whether an agent is running, so it must not
        # guess. Starting one anyway is how a conversation ends up with two
        # AgentServers. Report it and let the caller retry elsewhere.
        Logger.warning(
          "Refusing to start agent session for conversation " <>
            "#{inspect(conversation_id)}: registry unavailable on this node"
        )

        error
    end
  end

  @doc """
  Ensure the agent session for `state.conversation_id` is running and
  that the calling process is subscribed to its events.

  `state` is the host's process-level map (LiveView socket assigns,
  GenServer state, etc.). Required keys:

  - `:conversation_id`
  - `:current_scope`

  Optional keys:

  - `:sagents_subs` (defaults to `%{}`) — existing `Sagents.Subscriber`
    subs map.

  Per-request data destined for the FactoryConfig flows through `opts`,
  not the state map:

  - `:request_opts` — keyword list forwarded verbatim to the router as
    its third argument. The router converts this to a map and passes it
    to your `*Config.from_inputs/1`. Use this for per-call fields like
    `:timezone`, `:tool_context`, or anything else your Config consumes.

  ## Options

  - `:tag` — address this session's events with the given value, so they arrive
    as `{:agent, tag, event}` instead of `{:agent, event}`. `nil` is a legal
    tag.
  - `:tagged` — when `true`, address them with the session's `agent_id`.

  Tag whenever the calling process holds more than one session. The bare
  envelope names no sender, so a `:status_changed` from one agent is
  indistinguishable from the same event out of another sharing the mailbox —
  which costs more than display fidelity if a status drives an action rather
  than a render.

      # A panel of note threads, each keyed by the card it renders into.
      {:ok, changes} = Session.ensure_running(config, state, tag: {:note, note_id})

      def handle_info({:agent, {:note, note_id}, event}, socket) do
        send_update(ThreadComponent, id: note_id, agent_event: event)
        {:noreply, socket}
      end

  Returns `{:ok, %{sagents_subs: new_subs, agent_id: agent_id}}` for the
  caller to merge back into its state map.
  """
  @spec ensure_running(config(), state_map :: map(), opts :: keyword()) ::
          {:ok, %{sagents_subs: map(), agent_id: String.t()}} | {:error, term()}
  def ensure_running(config, state, opts \\ []) when is_map(state) do
    case do_ensure_running(config, state, opts) do
      {:ok, changes, _session_info} -> {:ok, changes}
      {:error, reason} -> {:error, reason}
    end
  end

  # Same as ensure_running/3 but also returns the session_info, so callers that
  # passed start-time-only options can tell whether their options were consumed
  # by a fresh boot or dropped because an agent was already up.
  defp do_ensure_running(config, state, opts) do
    conversation_id = Map.fetch!(state, :conversation_id)
    agent_id = config.agent_id_fun.(conversation_id)
    subs = Map.get(state, :sagents_subs, %{})

    # The same pid is enrolled twice: seeded before init/1 returns so it cannot
    # miss the boot broadcasts, then subscribed again for the subs-map
    # bookkeeping. Both carry the tag. The publisher keeps one entry per
    # {channel, pid} and the later call restates its shape, so a tag on only
    # one of these paths is a tag the host does not get.
    subscribe_opts = Keyword.take(opts, [:tag, :tagged])

    start_opts = [
      scope: Map.fetch!(state, :current_scope),
      request_opts: Keyword.get(opts, :request_opts, []),
      initial_subscribers: [{:main, self(), subscribe_opts}],
      pending_resume: Keyword.get(opts, :pending_resume),
      pending_resume_for: Keyword.get(opts, :pending_resume_for)
    ]

    case start(config, conversation_id, start_opts) do
      {:ok, %{pid: pid} = session_info} ->
        desired_tag = Publisher.State.resolve_tag(subscribe_opts, agent_id)

        new_subs =
          case Map.get(subs, {:agent, agent_id}) do
            # A re-subscribe restates the envelope shape, so an entry that
            # already carries the requested tag is the only one safe to skip.
            %{state: :subscribed, server_pid: ^pid, tag: ^desired_tag} ->
              subs

            _other ->
              Subscriber.subscribe_to_agent(subs, agent_id, subscribe_opts)
          end

        {:ok, %{sagents_subs: new_subs, agent_id: agent_id}, session_info}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Answer a pending interrupt, waking the agent first if it has gone to sleep.

  Use this everywhere a host would otherwise call
  `Sagents.AgentServer.resume/2` directly. Interrupts are durable: the
  persisted state carries `interrupt_data`, and a fresh boot rebuilds it and
  comes up `:interrupted`. So "the agent is not running" is not a reason an
  answer has to fail — it is only a reason to start a process to take it.

  `state` is the host's process-level map, with the same required keys as
  `ensure_running/3` (`:conversation_id`, `:current_scope`, optionally
  `:sagents_subs`).

  ## Options

  - `:request_opts` — forwarded verbatim to `ensure_running/3` on the wake
    path. Pass the same per-request data you pass when starting a session
    (timezone, tool context, and so on); an agent woken to take an answer is
    configured exactly like one woken any other way.

  ## Returns

  - `:ok` — the answer was delivered, or the agent was started with the
    answer in hand.
  - `{:ok, changes}` — same, plus the state-map changes to merge (currently
    the subscription bookkeeping from a wake). Callers that ignore the
    second element still behave correctly, but will re-subscribe on their
    next `ensure_running/3`.
  - `{:error, reason}` — passed through. Note a **live** agent that is not
    interrupted returns an error rather than being woken, because there is
    nothing to wake and nothing to resume.
  - `{:error, {:outcome_unknown, reason}}`: the agent took the call and then
    failed (it crashed, or the call timed out). The answer may already be in
    effect, and an approved tool may be running, so this is not a reason to
    wake the agent and is never retried here. Tell the user the outcome is
    unknown rather than inviting them to answer again.

  ## Ordering

  On the wake path this does not poll, retry on a timer, or wait for a
  broadcast. `Sagents.AgentsDynamicSupervisor.start_agent_sync/1` blocks
  until the agent is registered, the boot status is computed inside
  `init/1`, and a `GenServer.call` is serialized after `init/1` and
  `handle_continue/2`. The `:pending_resume` option carries the answer into
  that boot, so the woken agent applies it before it broadcasts anything:
  subscribers see a single `{:status_changed, :running, nil}` rather than an
  `:interrupted` snapshot for a question that is already answered.

  ## Example

      case Session.resume(config, socket.assigns, response, request_opts: opts) do
        :ok ->
          assign(socket, answered_changes)

        {:ok, changes} ->
          socket |> assign(changes) |> assign(answered_changes)

        {:error, reason} ->
          put_flash(socket, :error, "Could not submit response: \#{inspect(reason)}")
      end

  """
  @spec resume(config(), state_map :: map(), resume_data :: term(), opts :: keyword()) ::
          :ok | {:ok, %{sagents_subs: map(), agent_id: String.t()}} | {:error, term()}
  def resume(config, state, resume_data, opts \\ []) when is_map(state) do
    conversation_id = Map.fetch!(state, :conversation_id)
    agent_id = config.agent_id_fun.(conversation_id)

    # Ask the agent, not the host's assigns. Checking at call time also covers
    # a crash that never broadcast a shutdown, and keeps the common case (a
    # live, interrupted agent) at exactly one call.
    case AgentServer.resume(agent_id, resume_data) do
      :ok ->
        :ok

      {:error, :agent_not_running} ->
        wake_and_resume(config, state, agent_id, resume_data, opts)

      {:error, _reason} = error ->
        # A live agent in the wrong state, or any other refusal. Waking would
        # be a no-op and would hide a real problem, so pass it through.
        error
    end
  end

  defp wake_and_resume(config, state, agent_id, resume_data, opts) do
    start_opts =
      opts
      |> Keyword.put(:pending_resume, resume_data)
      |> Keyword.put(:pending_resume_for, answered_interrupt(state))

    case do_ensure_running(config, state, start_opts) do
      {:ok, changes, %{started: true}} ->
        # We booted the agent; init/1 took the answer with it.
        {:ok, changes}

      {:ok, changes, %{started: false}} ->
        # Someone else (another tab, an admin wake) won the race and started
        # the agent between our failed resume and this call, so `:pending_resume`
        # was never consumed. The agent is up now, so just ask it.
        case AgentServer.resume(agent_id, resume_data) do
          :ok -> {:ok, changes}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The interrupt the host was showing when the user answered, named by its
  # tool call ids. The woken agent applies the answer only to that interrupt.
  # nil when the host state does not carry the interrupt, which leaves the
  # answer unbound.
  defp answered_interrupt(state) do
    case AgentUtils.interrupt_tool_call_ids(Map.get(state, :interrupt_data)) do
      [] -> nil
      ids -> ids
    end
  end

  @doc """
  Dismiss a terminal `:halt` interrupt, waking the agent first if it has gone
  to sleep.

  The mirror of `resume/4` for the one interrupt type that is *acknowledged*
  rather than answered. Use this everywhere a host would otherwise call
  `Sagents.AgentServer.dismiss_interrupt/1` directly.

  A halt is restorable, so a dormant conversation keeps its halt panel on
  screen (see `Sagents.AgentUtils.shutdown_session_changes/2`). The button that
  clears it therefore has to work whether or not a process is backing the
  session, exactly like the answer to a dormant question.

  `state` is the host's process-level map, with the same required keys as
  `ensure_running/3` (`:conversation_id`, `:current_scope`, optionally
  `:sagents_subs`).

  ## Options

  - `:request_opts` - forwarded verbatim to the router on the wake path. Pass
    the same per-request data you pass when starting a session; an agent woken
    to accept a dismissal is configured exactly like one woken any other way.

  ## Returns

  - `:ok` - a live agent dismissed the halt.
  - `{:ok, changes}` - the agent was asleep. It was woken and then dismissed.
    Merge `changes` (subscription bookkeeping) into your state map.
  - `{:error, reason}` - passed through. A live agent that is not interrupted,
    or one holding an interrupt that needs an explicit response rather than an
    acknowledgement, returns an error rather than being woken.

  ## Example

      case Session.dismiss(config, socket.assigns, request_opts: opts) do
        :ok ->
          assign(socket, AgentUtils.cleared_interrupt_changes())

        {:ok, changes} ->
          socket |> assign(changes) |> assign(AgentUtils.cleared_interrupt_changes())

        {:error, reason} ->
          put_flash(socket, :error, "Could not dismiss: \#{inspect(reason)}")
      end

  """
  @spec dismiss(config(), state_map :: map(), opts :: keyword()) ::
          :ok | {:ok, %{sagents_subs: map(), agent_id: String.t()}} | {:error, term()}
  def dismiss(config, state, opts \\ []) when is_map(state) do
    conversation_id = Map.fetch!(state, :conversation_id)
    agent_id = config.agent_id_fun.(conversation_id)

    # Ask the agent, not the host's assigns, for the same reasons as resume/4:
    # it covers a crash that never broadcast a shutdown, and keeps the common
    # case (a live agent holding a halt) at exactly one call.
    case AgentServer.dismiss_interrupt(agent_id) do
      :ok ->
        :ok

      {:error, :agent_not_running} ->
        wake_and_dismiss(config, state, agent_id, opts)

      {:error, _reason} = error ->
        # A live agent in the wrong state, or an interrupt that needs a real
        # response. Waking would be a no-op and would hide a real problem.
        error
    end
  end

  # There is deliberately no `:pending_dismiss` start option mirroring
  # `:pending_resume`. That option exists to stop a woken agent announcing an
  # `:interrupted` snapshot for a question it is about to leave. Here that
  # snapshot re-presents a halt panel that is already on screen, since the panel
  # surviving the nap is the whole point, so subscribers see no visible
  # transition before the dismissal lands. One extra call after boot is cheaper
  # than a second boot-time hook.
  defp wake_and_dismiss(config, state, agent_id, opts) do
    case do_ensure_running(config, state, opts) do
      {:ok, changes, _session_info} ->
        # A restorable halt is rebuilt during boot, and this call is serialized
        # after `init/1` and `handle_continue/2`, so the retry always has
        # something to land on. Unlike the resume path, `started: false` needs
        # no special case: nothing was carried into the boot to be dropped.
        case AgentServer.dismiss_interrupt(agent_id) do
          :ok -> {:ok, changes}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Stop the agent session for a conversation. No-op if nothing is running.

  Stopping during a turn waits up to 25 seconds for the turn to finish and saves
  what it finished by then. A turn that takes longer is ended, along with its
  sub-agents. To end the turn without the wait, call
  `Sagents.AgentServer.cancel/1` first.

  The conversation can start an agent again as soon as this returns.
  """
  @spec stop(config(), conversation_id :: term()) ::
          {:ok, :stopped | :not_running} | {:error, :registry_unavailable}
  def stop(config, conversation_id) do
    agent_id = config.agent_id_fun.(conversation_id)

    case AgentServer.fetch_pid(agent_id) do
      {:error, :not_running} ->
        {:ok, :not_running}

      {:ok, _pid} ->
        stop_server(agent_id)

      {:error, :registry_unavailable} = error ->
        error
    end
  end

  # A name can stay registered for a moment after its process has exited, so the
  # agent found by the lookup may already be gone.
  defp stop_server(agent_id) do
    AgentServer.stop(agent_id)
    {:ok, :stopped}
  catch
    :exit, {:noproc, _call} -> {:ok, :not_running}
  end

  @doc """
  Whether an agent session is currently running for `conversation_id`.
  **Raises on a node whose registry is unavailable.**

  A `?`-suffixed predicate is the least likely function in this API to be
  suspected of raising, so the warning is here in the summary rather than
  further down: `Sagents.RegistryUnavailableError` comes out of this whenever
  this node's registry cannot answer, which covers the drain window of every
  rolling deploy.

  A boolean has no room for "cannot tell", and `false` would be read as
  "nothing is running", which callers respond to by starting a duplicate agent.
  Use `fetch_running/2` where that matters, or `ensure_running/3`, which reports
  the condition as a value.

  If you wrap this in your own host predicate, carry the warning into that
  function's docs too. The wrapper is where the next reader will meet it.
  """
  @spec running?(config(), conversation_id :: term()) :: boolean()
  def running?(config, conversation_id) do
    case fetch_running(config, conversation_id) do
      {:ok, running?} ->
        running?

      {:error, :registry_unavailable} ->
        raise Sagents.RegistryUnavailableError, operation: :"Session.running?/2"
    end
  end

  @doc """
  Whether an agent session is running for `conversation_id`, without raising.

  The non-raising sibling of `running?/2`, in the same relationship as
  `Sagents.AgentServer.fetch_pid/1` to `get_pid/1` and
  `Sagents.ProcessRegistry.fetch/1` to `lookup/1`:

  - `{:ok, true}` / `{:ok, false}` - the registry answered
  - `{:error, :registry_unavailable}` - this node's registry could not answer

  Prefer this anywhere a web request can reach. `{:ok, false}` means "start
  one"; the error means this node cannot know, so it must not guess.

  ## Examples

      case Session.fetch_running(config, conversation_id) do
        {:ok, true} -> :already_running
        {:ok, false} -> start_it()
        {:error, :registry_unavailable} -> {:error, :draining}
      end
  """
  @spec fetch_running(config(), conversation_id :: term()) ::
          {:ok, boolean()} | {:error, :registry_unavailable}
  def fetch_running(config, conversation_id) do
    agent_id = config.agent_id_fun.(conversation_id)

    case AgentServer.fetch_pid(agent_id) do
      {:ok, _pid} -> {:ok, true}
      {:error, :not_running} -> {:ok, false}
      {:error, :registry_unavailable} = error -> error
    end
  end

  # ===========================================================================
  # Internals
  # ===========================================================================

  defp do_start(config, conversation_id, agent_id, opts) do
    Logger.info("Starting agent session for conversation #{inspect(conversation_id)}")

    build_args = %{
      factory_router: config.factory_router,
      agent_persistence: config.agent_persistence,
      display_message_persistence: config.display_message_persistence,
      pubsub: config.pubsub,
      presence_module: config.presence_module,
      inactivity_timeout: config.inactivity_timeout,
      agent_id: agent_id,
      conversation_id: conversation_id,
      scope: Keyword.get(opts, :scope),
      request_opts: Keyword.get(opts, :request_opts, [])
    }

    # The first build runs here, in the caller, so router and factory errors
    # reach the caller directly. The builder repeats it on the hosting node when
    # that node has no build from this caller to start from.
    with {:ok, start_opts} <- build_start_opts(build_args) do
      {start_opts, handoff} = hand_off_build(start_opts)

      supervisor_config =
        start_opts
        |> Keyword.put(:builder, {__MODULE__, :build_start_opts, [build_args]})
        |> Keyword.put(:initial_subscribers, Keyword.get(opts, :initial_subscribers, []))
        |> Keyword.put(:pending_resume, Keyword.get(opts, :pending_resume))
        |> Keyword.put(:pending_resume_for, Keyword.get(opts, :pending_resume_for))

      try do
        case AgentsDynamicSupervisor.start_agent_sync(supervisor_config) do
          {:ok, _supervisor_pid} ->
            session_info(agent_id, conversation_id)

          {:error, reason} ->
            Logger.error("Failed to start agent session: #{inspect(reason)}")
            {:error, reason}
        end
      after
        # Unused when Horde placed the agent on another node or it was already
        # running. Used or not, it is not needed past this point.
        BuildHandoff.delete(handoff)
      end
    end
  end

  # Under Horde the start options become the child spec, which every node holds
  # a replica of. DeltaCrdt resends the values of unchanged keys on every sync
  # interval, so the cost of an idle agent grows with the size of its spec. The
  # agent and its loaded state are the large parts, so they are left out of it.
  #
  # They go into this node's build handoff table instead, and the start options
  # carry only its key. When Horde places the agent on this node,
  # `AgentSupervisor.init/1` starts from this build, made in the calling process
  # with its context. On any other node, or on a restart, the key finds nothing
  # and the builder runs there. The local backend keeps no replicas and starts
  # from the build in the options.
  defp hand_off_build(start_opts) do
    case Sagents.ProcessSupervisor.distribution_type() do
      :horde ->
        {build, start_opts} = Keyword.split(start_opts, [:agent, :initial_state])

        case BuildHandoff.put(build) do
          nil -> {start_opts, nil}
          handoff -> {Keyword.put(start_opts, :build_handoff, handoff), handoff}
        end

      :local ->
        {start_opts, nil}
    end
  end

  @doc false
  # The `:builder` for `Sagents.AgentSupervisor`. Consults the router and the
  # factory and returns the supervisor options they produce. `build_args` holds
  # only modules and data, never `config.agent_id_fun`, because it is stored in
  # the child spec and has to be usable by a different build.
  @spec build_start_opts(map()) :: {:ok, keyword()} | {:error, term()}
  def build_start_opts(build_args) do
    %{
      agent_id: agent_id,
      conversation_id: conversation_id,
      scope: scope,
      request_opts: request_opts
    } = build_args

    with {:ok, factory_module, factory_config} <-
           build_args.factory_router.resolve(scope, conversation_id, request_opts),
         {:ok, agent, session_opts} <-
           invoke_factory(factory_module, factory_config, agent_id) do
      # The AgentServer reads the persisted conversation itself on every start,
      # and uses `:initial_state` only when nothing is persisted. So the build
      # supplies just that fallback, and the conversation is read once per
      # start, by the process that runs it.
      state = State.new!(derive_fresh_state_attrs(session_opts))

      {:ok,
       build_supervisor_config(
         build_args,
         agent,
         state,
         Keyword.get(session_opts, :supervisor_opts, [])
       )}
    end
  end

  defp invoke_factory(factory_module, config, agent_id) do
    factory_module.create_agent(agent_id, config)
    |> handle_factory_return(factory_module)
  rescue
    e in [FunctionClauseError, UndefinedFunctionError] ->
      if function_exported?(factory_module, :create_agent, 1) do
        reraise ArgumentError,
                """
                #{inspect(factory_module)} appears to use the legacy
                `create_agent/1` (keyword-opts) shape. The Sagents.Factory
                contract is now `create_agent(agent_id, config)`.

                Migration:

                    @impl Sagents.Factory
                    def create_agent(agent_id, %YourConfig{} = config) do
                      # ...
                    end

                See `Sagents.Factory` for the full contract.
                """,
                __STACKTRACE__
      else
        reraise e, __STACKTRACE__
      end
  end

  defp handle_factory_return({:ok, _agent, session_opts} = ok, _factory_module)
       when is_list(session_opts),
       do: ok

  defp handle_factory_return({:error, _reason} = err, _factory_module), do: err

  defp handle_factory_return({:ok, _agent, other}, factory_module) do
    raise ArgumentError, """
    #{inspect(factory_module)}.create_agent/2 returned a third element
    that is not a keyword list: #{inspect(other)}.

    The Sagents.Factory contract requires `{:ok, agent, session_opts}`
    where `session_opts` is a keyword list.
    """
  end

  defp handle_factory_return(other, factory_module) do
    raise ArgumentError, """
    #{inspect(factory_module)} returned an unexpected value from
    create_agent/2: #{inspect(other)}.

    Expected `{:ok, agent, session_opts}` or `{:error, reason}`.
    """
  end

  defp derive_fresh_state_attrs(session_opts) do
    case Keyword.fetch(session_opts, :fresh_state_attrs) do
      {:ok, attrs} when is_map(attrs) -> attrs
      :error -> %{}
    end
  end

  defp build_supervisor_config(build_args, agent, state, supervisor_opts) do
    %{agent_id: agent_id, conversation_id: conversation_id} = build_args

    presence_tracking = [
      enabled: true,
      presence_module: build_args.presence_module,
      topic: presence_topic(conversation_id)
    ]

    [
      agent_id: agent_id,
      name: AgentSupervisor.get_name(agent_id),
      agent: agent,
      initial_state: state,
      pubsub: build_args.pubsub,
      inactivity_timeout: build_args.inactivity_timeout,
      presence_tracking: presence_tracking,
      presence_module: build_args.presence_module,
      conversation_id: conversation_id,
      agent_persistence: build_args.agent_persistence,
      display_message_persistence: build_args.display_message_persistence
    ]
    # Merge factory-supplied supervisor_opts (e.g. :message_preprocessor) last
    # so factories CAN override base defaults if they have reason to. The
    # common case is additive keys the supervisor/AgentServer accept.
    |> Keyword.merge(supervisor_opts)
  end

  # `start_agent_sync/1` only returns `:ok` once the AgentServer is registered,
  # so this lookup normally succeeds. It can still fail if the node began
  # shutting down in between, in which case the error is passed on rather than
  # reporting `pid: nil` for an agent that was just confirmed running.
  defp session_info(agent_id, conversation_id) do
    case AgentServer.fetch_pid(agent_id) do
      {:ok, pid} ->
        {:ok,
         %{
           agent_id: agent_id,
           pid: pid,
           conversation_id: conversation_id,
           started: true
         }}

      {:error, _reason} = error ->
        error
    end
  end

  defp presence_topic(conversation_id), do: "conversation:#{conversation_id}"
end
