defmodule Sagents.Publisher.State do
  @moduledoc """
  Subscriber bookkeeping for a `Sagents.Publisher` producer.

  Tracks subscribers across one or more channels and maintains a reverse
  index from monitor ref → `{pid, channel}` so `{:DOWN, ref, ...}` messages
  can be cleaned up in O(1) without iterating channels.

  Subscriber lookup by pid within a channel is also O(1), so duplicate
  subscribe calls dedupe trivially (returning the existing monitor ref
  rather than starting a second monitor).

  Each subscription also carries a `t:tag/0` recording how its events are
  addressed. A process holding several subscriptions at once needs the
  envelope to name the subscription; one that holds a single subscription
  does not, and pays nothing for the option.

  ## Broadcasting from another process

  This struct is a value, so a process holding a copy of it does not see later
  subscribes and unsubscribes. A producer that broadcasts from a process other
  than itself, such as a task it started, creates its state with
  `new(channels, shared: true)`. The current subscribers are then also kept in
  an ETS table, which `recipients/2` reads through any copy of the struct.
  """

  @typedoc "A channel identifier."
  @type channel :: atom()

  @typedoc """
  How events are addressed to one subscription.

  `:untagged` delivers the bare envelope the producer builds for everyone.
  `{:tag, value}` delivers an envelope carrying `value`, so a process holding
  several subscriptions can attribute each event to one of them.

  The value is wrapped rather than stored bare so that `nil` is a usable tag.
  """
  @type tag :: :untagged | {:tag, term()}

  @typedoc "One subscription: the producer's monitor on the subscriber, plus its envelope shape."
  @type entry :: %{ref: reference(), tag: tag()}

  defstruct channels: %{}, monitors: %{}, table: nil

  @type t :: %__MODULE__{
          # channel => %{pid => entry}
          channels: %{channel() => %{pid() => entry()}},
          # monitor_ref => {pid, channel}
          monitors: %{reference() => {pid(), channel()}},
          # One {channel, [{pid, tag}]} row per channel, or nil when not shared
          table: :ets.table() | nil
        }

  @doc """
  Build a fresh publisher state with the given channel atoms pre-initialized
  to empty subscriber maps.

  Channels are auto-created on first subscribe, but pre-declaring them makes
  the supported set explicit at the host module level.

  ## Options

  - `:shared` - when `true`, keep the current subscribers in an ETS table that
    any process holding a copy of the struct can broadcast from. The calling
    process owns the table and is the only one that can change it, so call this
    from the producer itself. Default: `false`.
  """
  @spec new([channel()], keyword()) :: t()
  def new(channels \\ [:main], opts \\ []) when is_list(channels) and is_list(opts) do
    channel_map = Map.new(channels, fn ch when is_atom(ch) -> {ch, %{}} end)

    table =
      if Keyword.get(opts, :shared, false),
        do: :ets.new(:sagents_subscribers, [:set, :protected, read_concurrency: true])

    %__MODULE__{channels: channel_map, monitors: %{}, table: table}
  end

  @doc """
  The `{pid, tag}` pairs a broadcast on `channel` goes to.

  For a shared state these are the producer's subscribers at the time of the
  call, however old the given struct is. Once the producer has exited there are
  none.
  """
  @spec recipients(t(), channel()) :: [{pid(), tag()}]
  def recipients(%__MODULE__{table: nil} = state, channel) when is_atom(channel) do
    for {pid, %{tag: tag}} <- subscriber_entries(state, channel), do: {pid, tag}
  end

  def recipients(%__MODULE__{table: table}, channel) when is_atom(channel) do
    case :ets.lookup(table, channel) do
      [{^channel, recipients}] -> recipients
      [] -> []
    end
  rescue
    # The table goes away with the producer that owns it.
    ArgumentError -> []
  end

  @doc false
  # Make the struct's subscribers for `channel` the ones `recipients/2` returns
  # to every process. A no-op when the state is not shared.
  @spec share(t(), channel()) :: t()
  def share(%__MODULE__{table: nil} = state, _channel), do: state

  def share(%__MODULE__{table: table} = state, channel) do
    :ets.insert(table, {channel, recipients(%{state | table: nil}, channel)})
    state
  end

  @doc """
  Resolve subscription options into a `t:tag/0`.

  - `tag: value` addresses events with the host's own routing key. `nil` is a
    legal value.
  - `tagged: true` addresses events with `default_identity`, the identity the
    producer knows itself by (an agent id, a filesystem scope key).
  - Neither delivers the bare envelope.

  `:tag` wins when both are given.

  ## Examples

      iex> Sagents.Publisher.State.resolve_tag([], "agent-1")
      :untagged

      iex> Sagents.Publisher.State.resolve_tag([tagged: true], "agent-1")
      {:tag, "agent-1"}

      iex> Sagents.Publisher.State.resolve_tag([tag: :card_7], "agent-1")
      {:tag, :card_7}

      iex> Sagents.Publisher.State.resolve_tag([tag: nil], "agent-1")
      {:tag, nil}
  """
  @spec resolve_tag(keyword(), term()) :: tag()
  def resolve_tag(opts, default_identity) when is_list(opts) do
    cond do
      Keyword.has_key?(opts, :tag) -> {:tag, Keyword.get(opts, :tag)}
      Keyword.get(opts, :tagged, false) -> {:tag, default_identity}
      true -> :untagged
    end
  end

  @doc """
  Turn a `t:tag/0` back into the option list that produces it.

  Round-trips a stored tag through a public subscribe function, which is what
  re-subscribing a revived subscription needs.

  ## Examples

      iex> Sagents.Publisher.State.tag_to_opts(:untagged)
      []

      iex> Sagents.Publisher.State.tag_to_opts({:tag, :card_7})
      [tag: :card_7]
  """
  @spec tag_to_opts(tag()) :: keyword()
  def tag_to_opts(:untagged), do: []
  def tag_to_opts({:tag, value}), do: [tag: value]

  @doc """
  Bulk-seed subscribers from a list of `{channel, pid}` or
  `{channel, pid, opts}` tuples.

  Useful in producer `init/1` to enroll subscribers passed as
  `:initial_subscribers` *before* the GenServer starts handling messages.
  This closes the race between "agent started" and "subscriber missed
  initial events" (e.g., the `:status_changed` and `:node_transferred`
  broadcasts emitted from `handle_continue/2`).

  `opts` accepts `:tag` and `:tagged`, resolved against `default_identity`
  by `resolve_tag/2`, so a seeded subscription is addressed exactly as one
  established through the producer's own `subscribe` function.

  Each entry establishes a monitor exactly as `add/4` would. Duplicates
  within the list are deduped per-channel — the existing monitor is
  reused, and the last entry's tag is the one that stands.

  Returns the updated state.
  """
  @spec seed(t(), [{channel(), pid()} | {channel(), pid(), keyword()}], term()) :: t()
  def seed(%__MODULE__{} = state, entries, default_identity \\ nil) when is_list(entries) do
    Enum.reduce(entries, state, fn entry, acc ->
      {channel, pid, tag} = normalize_seed_entry(entry, default_identity)
      {_ref, new_acc} = add(acc, channel, pid, tag)
      new_acc
    end)
  end

  defp normalize_seed_entry({channel, pid}, _default)
       when is_atom(channel) and is_pid(pid) do
    {channel, pid, :untagged}
  end

  defp normalize_seed_entry({channel, pid, opts}, default)
       when is_atom(channel) and is_pid(pid) and is_list(opts) do
    {channel, pid, resolve_tag(opts, default)}
  end

  @doc """
  Add a subscriber pid to a channel with the given envelope shape.

  Idempotent for registration — a pid already subscribed to the channel keeps
  its monitor and its existing ref is returned. The tag is restated, because
  the most recent call is the one saying how this mailbox wants its events
  shaped.

  Returns `{ref, new_state}`.
  """
  @spec add(t(), channel(), pid(), tag()) :: {reference(), t()}
  def add(%__MODULE__{} = state, channel, pid, tag \\ :untagged)
      when is_atom(channel) and is_pid(pid) do
    {ref, new_state} = register(state, channel, pid, tag)
    {ref, share(new_state, channel)}
  end

  @doc false
  # `add/4` without `share/2`. The subscriber is recorded and monitored, but
  # broadcasts from other processes do not reach it until the state is shared,
  # so the producer can send it a snapshot first.
  @spec register(t(), channel(), pid(), tag()) :: {reference(), t()}
  def register(%__MODULE__{} = state, channel, pid, tag)
      when is_atom(channel) and is_pid(pid) do
    channel_subs = Map.get(state.channels, channel, %{})

    case Map.fetch(channel_subs, pid) do
      {:ok, %{ref: existing_ref} = existing} ->
        new_channel_subs = Map.put(channel_subs, pid, %{existing | tag: tag})
        {existing_ref, %{state | channels: Map.put(state.channels, channel, new_channel_subs)}}

      :error ->
        ref = Process.monitor(pid)
        new_channel_subs = Map.put(channel_subs, pid, %{ref: ref, tag: tag})
        new_channels = Map.put(state.channels, channel, new_channel_subs)
        new_monitors = Map.put(state.monitors, ref, {pid, channel})
        {ref, %{state | channels: new_channels, monitors: new_monitors}}
    end
  end

  @doc """
  Remove a subscriber pid from a channel.

  Demonitors the existing monitor (with `:flush` to drop any in-flight DOWN).
  No-op if the pid is not subscribed.
  """
  @spec remove_pid(t(), channel(), pid()) :: t()
  def remove_pid(%__MODULE__{} = state, channel, pid) when is_atom(channel) and is_pid(pid) do
    channel_subs = Map.get(state.channels, channel, %{})

    case Map.pop(channel_subs, pid) do
      {nil, _subs} ->
        state

      {%{ref: ref}, new_channel_subs} ->
        Process.demonitor(ref, [:flush])
        new_channels = Map.put(state.channels, channel, new_channel_subs)
        new_monitors = Map.delete(state.monitors, ref)
        share(%{state | channels: new_channels, monitors: new_monitors}, channel)
    end
  end

  @doc """
  Remove a subscriber by monitor ref (for `:DOWN` cleanup).

  Returns `{:ok, new_state}` if the ref was tracked, `:error` otherwise.
  """
  @spec remove_ref(t(), reference()) :: {:ok, t()} | :error
  def remove_ref(%__MODULE__{} = state, ref) when is_reference(ref) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        :error

      {{pid, channel}, new_monitors} ->
        channel_subs = Map.get(state.channels, channel, %{}) |> Map.delete(pid)
        new_channels = Map.put(state.channels, channel, channel_subs)
        {:ok, share(%{state | channels: new_channels, monitors: new_monitors}, channel)}
    end
  end

  @doc """
  List subscriber pids for a channel.
  """
  @spec subscribers(t(), channel()) :: [pid()]
  def subscribers(%__MODULE__{} = state, channel) when is_atom(channel) do
    state.channels
    |> Map.get(channel, %{})
    |> Map.keys()
  end

  @doc """
  Subscriber entries for a channel as `%{pid => entry}`.

  Producers broadcasting a per-subscriber envelope iterate this rather than
  `subscribers/2`.
  """
  @spec subscriber_entries(t(), channel()) :: %{pid() => entry()}
  def subscriber_entries(%__MODULE__{} = state, channel) when is_atom(channel) do
    Map.get(state.channels, channel, %{})
  end

  @doc """
  The envelope shape for one subscription. `:untagged` when the pid is not
  subscribed to the channel, which is the shape a producer would use anyway.
  """
  @spec tag_for(t(), channel(), pid()) :: tag()
  def tag_for(%__MODULE__{} = state, channel, pid) do
    case state.channels |> Map.get(channel, %{}) |> Map.get(pid) do
      %{tag: tag} -> tag
      nil -> :untagged
    end
  end

  @doc """
  Total number of subscriptions across all channels (useful for tests/metrics).
  """
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{} = state), do: map_size(state.monitors)

  @doc """
  Whether a pid is subscribed to a channel.
  """
  @spec subscribed?(t(), channel(), pid()) :: boolean()
  def subscribed?(%__MODULE__{} = state, channel, pid) do
    state.channels |> Map.get(channel, %{}) |> Map.has_key?(pid)
  end
end
