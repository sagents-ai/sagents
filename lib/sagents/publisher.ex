defmodule Sagents.Publisher do
  @moduledoc """
  Direct, monitored process subscriptions for GenServers that publish events.

  This is the producer side of the Sagents publish/subscribe transport. It
  provides per-server event channels (AgentServer, FileSystemServer) with a
  point-to-point `send/2` between the producer GenServer and a small set of
  subscriber pids it tracks itself.

  ## Why not Phoenix.PubSub?

  `Phoenix.PubSub` is a cluster-aware broadcast bus. With a clustered adapter
  every published message is serialized and shipped to every node, where each
  node's local PubSub server filters by topic. For per-agent event channels this
  is a lot of cross-node noise for what is, at the receiver, almost always a
  single in-node process.

  Direct `send/2` works transparently across nodes when the pid is remote, but
  routes one hop per known subscriber rather than a per-node broadcast.

  ## Producer side

  A producer GenServer embeds a `Sagents.Publisher.State` struct in its own
  state and `use`s this module. The `use` macro installs the `handle_call/3`
  clauses that handle subscribe/unsubscribe.

      defmodule MyServer do
        use GenServer
        use Sagents.Publisher,
          channels: [:main, :debug],
          state_field: :publisher

        defstruct [..., publisher: Sagents.Publisher.State.new([:main, :debug])]

        def init(opts) do
          {:ok, %__MODULE__{publisher: Sagents.Publisher.State.new([:main, :debug])}}
        end

        # Inside any handler that needs to broadcast:
        defp emit(state, event) do
          Sagents.Publisher.broadcast(state.publisher, :main, {:my_server, event})
          state
        end
      end

  A producer that broadcasts from another process, such as a task it started,
  passes `shared: true` to `Sagents.Publisher.State.new/2`. The copy of the
  state that process holds then reaches the current subscribers, including ones
  that joined or left after the copy was made.

  ## Consumer side

  Subscribers locate the producer by name (typically via
  `Sagents.ProcessRegistry` via_tuple), call `Sagents.Publisher.subscribe/3`,
  and receive the wrapped events as ordinary process messages. The producer
  monitors each subscriber to clean up on death.

  ## Typical entry points

  Most consumers should not call `Publisher.subscribe/3` directly — there are
  higher-level wrappers that take an agent id (or filesystem scope key) and
  resolve the via-tuple internally:

    * `Sagents.AgentServer.subscribe/3` — `subscribe(agent_id, channel \\ :main,
      subscriber_pid \\ nil)`. Covers the common case of subscribing `self()`
      to `:main`, plus `:debug` (used by `sagents_live_debugger`) and
      foreign-pid subscribers (e.g. a bridge GenServer proxying events to
      another transport).
    * `Sagents.FileSystemServer.subscribe/1` — same shape for filesystem
      change events.
    * `Sagents.Subscriber` — for hosts (LiveView, GenServer) that need
      crash-recovery + Phoenix.Presence-driven re-subscription. Wraps the
      AgentServer/FileSystemServer entry points and threads a subs map
      through the host's state.

  Reach for `Publisher.subscribe/3` directly only when implementing a new
  producer module that needs to expose its own `subscribe/N` shorthand.

  ## Returned subscription handle

  `subscribe/3` returns `{:ok, server_pid, monitor_ref}`. The subscriber is
  expected to `Process.monitor/1` the server pid (or use the included
  `monitor_ref` from this side — the producer's monitor on the subscriber) to
  detect server death and trigger re-subscription via Presence arrival.

  Most consumers should `use Sagents.Subscriber` rather than calling this module
  directly.
  """

  alias Sagents.Publisher.State, as: PubState

  @typedoc "A channel identifier used to partition subscribers within a single producer."
  @type channel :: atom()

  # ---------------------------------------------------------------------------
  # Behaviour: producer-side macro
  # ---------------------------------------------------------------------------

  @doc """
  Inject subscribe/unsubscribe handlers into the host GenServer.

  Options:

    * `:state_field` (required) — the field name on the host's state struct
      that holds the `%Sagents.Publisher.State{}` value.
    * `:channels` (optional) — list of channel atoms the host supports.
      Defaults to `[:main]`. Used only for documentation/validation; the
      runtime data structure is created by `Sagents.Publisher.State.new/1`
      from the host's `init/1`.

  The macro injects two `handle_call/3` clauses that match on
  `{:__publisher__, channel, :subscribe | :unsubscribe, pid}`. These clauses
  must come before any catch-all `handle_call/3` clause in the host.

  The macro also injects a default no-op `on_subscribed/3` callback that the
  host can override to send a state snapshot to a newly registered subscriber.
  This is how late subscribers (e.g. a LiveView mounting after the producer
  has already broadcast its initial state) get synced to the current state
  without relying on out-of-band polling.

      def on_subscribed(:main, subscriber_pid, state) do
        send(subscriber_pid, {:agent, {:status_changed, state.status, state.data}})
        state
      end

      def on_subscribed(_channel, _pid, state), do: state

  The callback runs inside the subscribe `handle_call` *after* registration
  but *before* the reply, so the snapshot is guaranteed to arrive at the
  subscriber before any later broadcasts on the same channel.

  It fires only for a **newly registered** pid. A pid that is already
  subscribed to the channel (e.g. one seeded via
  `Sagents.Publisher.State.seed/2` as an `:initial_subscribers` entry, which
  then calls `subscribe/3` for its own bookkeeping) has been receiving every
  broadcast on that channel since registration, so there is nothing to
  resync and a second snapshot would be a duplicate event. Hosts that want
  an on-demand snapshot should expose a pull-based call instead (the
  AgentServer's equivalent is `Sagents.AgentServer.get_info/1`).
  """
  defmacro __using__(opts) do
    state_field = Keyword.fetch!(opts, :state_field)

    quote do
      @publisher_state_field unquote(state_field)

      @impl true
      def handle_call({:__publisher__, channel, :subscribe, subscriber_pid}, from, state)
          when is_atom(channel) and is_pid(subscriber_pid) do
        # A caller that predates per-subscription tags. The bare envelope is
        # what it is built to receive.
        handle_call(
          {:__publisher__, channel, :subscribe, subscriber_pid, :untagged},
          from,
          state
        )
      end

      def handle_call({:__publisher__, channel, :subscribe, subscriber_pid, tag}, _from, state)
          when is_atom(channel) and is_pid(subscriber_pid) do
        pub = Map.fetch!(state, @publisher_state_field)

        # `add/4` is idempotent for registration, but `on_subscribed/3` is a
        # *new subscriber* hook. A pid that is already registered has been
        # receiving broadcasts all along, so re-running the snapshot would
        # deliver a duplicate event, not a resync.
        already_subscribed? =
          Sagents.Publisher.State.subscribed?(pub, channel, subscriber_pid)

        {ref, new_pub} =
          Sagents.Publisher.State.register(pub, channel, subscriber_pid, tag)

        new_state = Map.put(state, @publisher_state_field, new_pub)

        new_state =
          if already_subscribed? do
            new_state
          else
            on_subscribed(channel, subscriber_pid, new_state)
          end

        # Shared only now, so a broadcast from another process cannot reach the
        # subscriber ahead of the snapshot on_subscribed/3 sends.
        new_state
        |> Map.fetch!(@publisher_state_field)
        |> Sagents.Publisher.State.share(channel)

        {:reply, {:ok, self(), ref}, new_state}
      end

      def handle_call({:__publisher__, channel, :unsubscribe, subscriber_pid}, _from, state)
          when is_atom(channel) and is_pid(subscriber_pid) do
        pub = Map.fetch!(state, @publisher_state_field)
        new_pub = Sagents.Publisher.State.remove_pid(pub, channel, subscriber_pid)
        new_state = Map.put(state, @publisher_state_field, new_pub)
        {:reply, :ok, new_state}
      end

      @doc """
      Hook fired after a subscriber is registered. Default no-op. Override
      to send a snapshot of the current state to the new subscriber so it
      can sync without polling.
      """
      def on_subscribed(_channel, _subscriber_pid, state), do: state
      defoverridable on_subscribed: 3
    end
  end

  # ---------------------------------------------------------------------------
  # Client API (called from the subscriber's process)
  # ---------------------------------------------------------------------------

  @doc """
  Subscribe a pid to a channel on the named producer.

  `server` may be a pid, a registered name atom, or a `:via` tuple.
  Defaults the subscriber to `self()`.

  `tag` is a `t:Sagents.Publisher.State.tag/0`, already resolved. Producers
  exposing their own `subscribe/N` shorthand accept `:tag` / `:tagged` options
  from hosts and resolve them with `Sagents.Publisher.State.resolve_tag/2`
  before calling here, because the identity behind `tagged: true` is the
  producer's to supply.

  Returns `{:ok, server_pid, monitor_ref}` on success, where `monitor_ref`
  is the ref the producer uses to monitor this subscriber. The subscriber
  may also `Process.monitor/1` the returned `server_pid` to detect
  producer death.

  Returns `{:error, :process_not_found}` if the producer is not running.
  """
  @spec subscribe(GenServer.server(), channel(), pid() | nil, PubState.tag()) ::
          {:ok, pid(), reference()} | {:error, :process_not_found}
  def subscribe(server, channel \\ :main, subscriber_pid \\ nil, tag \\ :untagged) do
    pid = subscriber_pid || self()

    try do
      GenServer.call(server, {:__publisher__, channel, :subscribe, pid, tag})
    catch
      :exit, _reason -> {:error, :process_not_found}
    end
  end

  @doc """
  Resolve host subscription options into a `t:Sagents.Publisher.State.tag/0`.

  See `Sagents.Publisher.State.resolve_tag/2`.
  """
  @spec resolve_tag(keyword(), term()) :: PubState.tag()
  defdelegate resolve_tag(opts, default_identity), to: PubState

  @doc """
  Unsubscribe a pid from a channel.

  Returns `:ok`. If the producer is no longer running, returns `:ok`
  (the subscriber would have been cleaned up anyway).
  """
  @spec unsubscribe(GenServer.server(), channel(), pid() | nil) :: :ok
  def unsubscribe(server, channel \\ :main, subscriber_pid \\ nil) do
    pid = subscriber_pid || self()

    try do
      GenServer.call(server, {:__publisher__, channel, :unsubscribe, pid})
    catch
      :exit, _reason -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Server-side helpers. Broadcasting from a process other than the producer
  # needs a shared publisher state.
  # ---------------------------------------------------------------------------

  @doc """
  Broadcast a message to every subscriber of a channel.

  This is a fire-and-forget `send/2` per subscriber. No filtering on
  source pid — the producer is the source by construction.

  Returns the publisher state unchanged.
  """
  @spec broadcast(PubState.t(), channel(), term()) :: PubState.t()
  def broadcast(%PubState{} = pub, channel, message) when is_atom(channel) do
    pub
    |> PubState.recipients(channel)
    |> Enum.each(fn {pid, _tag} -> send(pid, message) end)

    pub
  end

  @doc """
  Broadcast with a per-subscription envelope.

  Untagged subscriptions receive `untagged_message`, built once for all of
  them. A tagged subscription receives `tag_fun.(tag)`, so an event names the
  subscription it belongs to and a process holding several can route on it.

  Returns the publisher state unchanged.
  """
  @spec broadcast(PubState.t(), channel(), term(), (term() -> term())) :: PubState.t()
  def broadcast(%PubState{} = pub, channel, untagged_message, tag_fun)
      when is_atom(channel) and is_function(tag_fun, 1) do
    pub
    |> PubState.recipients(channel)
    |> Enum.each(fn
      {pid, :untagged} -> send(pid, untagged_message)
      {pid, {:tag, tag}} -> send(pid, tag_fun.(tag))
    end)

    pub
  end

  @doc """
  Handle a `{:DOWN, ref, :process, pid, reason}` info message.

  If the ref belongs to a tracked subscriber, returns
  `{:matched, new_publisher_state}`. Otherwise returns `:no_match` so the
  host can delegate to its own DOWN handlers (e.g. for Task monitors).
  """
  @spec handle_down(PubState.t(), reference(), pid()) ::
          {:matched, PubState.t()} | :no_match
  def handle_down(%PubState{} = pub, ref, _pid) when is_reference(ref) do
    case PubState.remove_ref(pub, ref) do
      {:ok, new_pub} -> {:matched, new_pub}
      :error -> :no_match
    end
  end
end
