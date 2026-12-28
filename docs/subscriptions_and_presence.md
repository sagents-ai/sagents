# Subscriptions & Presence

This describes how processes subscribe to events from a running agent
(or filesystem) in Sagents, and how presence makes those subscriptions
resilient to producer restarts.

## Mental Model

Per-agent events are delivered **directly** from each `AgentServer` to its subscribers via [`Sagents.Publisher`](../lib/sagents/publisher.ex). A subscriber registers itself by calling the producer's `subscribe` API (`GenServer.call`), and from then on every event is delivered by plain `send/2` from the producer to the subscriber pid. There is no `Phoenix.PubSub` topic in the path — the producer's named process is the rendezvous point.

Each producer maintains its own subscriber list, partitioned into channels.
For an `AgentServer`, two channels exist:

| Channel | Carries |
|---------|---------|
| `:main` | Status changes, LLM deltas/messages, todos, tool events, shutdown |
| `:debug` | State snapshots, middleware actions, sub-agent events, LLM errors |

`FileSystemServer` exposes a single `:main` channel for file change events.

An `AgentServer` also keeps its current subscribers in an ETS table, because
the events of a turn are sent from another process. See
[Why Subscribers Are Kept in an ETS Table](#why-subscribers-are-kept-in-an-ets-table).

The producer monitors each subscriber, so subscriber departure cleans up the
producer's bookkeeping automatically. To detect producer death, the
subscriber side uses its own monitor on the producer pid (see
[Subscriber-Side APIs](#subscriber-side-apis)).

`Phoenix.PubSub` is used for only two narrow purposes:

1. **Agent-discovery presence** — agents that come online publish their
   presence on a known topic so subscribers can discover them and attach.
2. **Application-level viewer presence** — optional, for hosts that want
   the agent to shut down when no one is watching.

These are explained below.

## Subscriber-Side APIs

### Direct: `AgentServer.subscribe/1`

The raw producer-side API:

```elixir
{:ok, server_pid, monitor_ref} = AgentServer.subscribe("conversation-123")
{:ok, server_pid, monitor_ref} = AgentServer.subscribe("conversation-123", :debug)

# Returns {:error, :process_not_found} if no AgentServer is running
# under that agent_id.
```

Events arrive at the subscriber as `{:agent, event}` (main) or `{:agent, {:debug, event}}` (debug).

```elixir
def handle_info({:agent, event}, socket) do
  {:noreply, handle_agent_event(event, socket)}
end
```

The producer monitors the subscriber, so a dying subscriber is removed
automatically. **It does not install the reverse monitor for you** — if you
want to detect producer death (e.g., to re-subscribe after a crash), call
`Process.monitor(server_pid)` on the returned pid yourself.

`AgentServer.unsubscribe/1` always returns `:ok`, even if the producer is no longer running.

`FileSystemServer.subscribe/1` and `unsubscribe/1` follow the same shape —
events arrive as `{:file_system, event}`.

### Recommended: `Sagents.Subscriber`

For long-lived hosts (LiveViews, GenServer bridges) that need crash-safe
subscriptions across an agent's full lifecycle, use
[`Sagents.Subscriber`](../lib/sagents/subscriber.ex). It provides
consumer-side bookkeeping over the raw API:

- Stores subscription metadata in a host-owned `subs()` map.
- **Installs `Process.monitor(server_pid)` on your behalf**, so the host
  receives `:DOWN` if the producer crashes.
- Tracks a `:pending` state when subscribing to an agent that isn't
  running yet — the subscription auto-upgrades to `:subscribed` once the
  agent appears (see [Agent-Discovery Presence](#agent-discovery-presence)).
- Provides `handle_publisher_down/3` and `handle_presence_diff/3` helpers
  that the host's `handle_info/2` clauses delegate to.

API surface:

```elixir
# Bookkeeping primitives (all take and return a subs map)
subs = Subscriber.subscribe_to_agent(subs, agent_id)            # :main channel
subs = Subscriber.subscribe_to_agent(subs, agent_id, :debug)
subs = Subscriber.subscribe_to_filesystem(subs, scope_key)
subs = Subscriber.unsubscribe_from_agent(subs, agent_id)
subs = Subscriber.unsubscribe_from_filesystem(subs, scope_key)

# Recovery handlers (call from host's handle_info/2)
{:matched, subs} | :no_match = Subscriber.handle_publisher_down(subs, ref, reason)
subs = Subscriber.handle_presence_diff(subs, Subscriber.presence_topic(), payload)

# Topic to subscribe to for agent-arrival events
topic = Subscriber.presence_topic()
```

The `subs()` map is opaque to callers — store it in your socket assigns or
GenServer state and pass it back into the next call.

`AgentServer.subscribe/1` is enough for short-lived or one-off subscribers.
Reach for `Sagents.Subscriber` when the host must survive an agent restart
or be ready to subscribe before the agent exists.

## Agent-Discovery Presence

When an `AgentServer` starts with the `presence_module:` option, it tracks
itself on the constant topic `"agent_server:presence"` and updates its
presence metadata on every status change. This is the mechanism that lets
subscribers learn an agent has come online so they can attach (or
re-attach after a restart).

```elixir
AgentServer.start_link(
  agent: agent,
  pubsub: {Phoenix.PubSub, MyApp.PubSub},  # required when presence_module is set
  presence_module: MyApp.Presence
)
```

Subscribers consume agent arrivals by subscribing to
`Sagents.Subscriber.presence_topic()` (which returns the same constant
string) via `Phoenix.PubSub.subscribe/2`, and then forwarding each
`presence_diff` broadcast to `Sagents.Subscriber.handle_presence_diff/3`.
For each entry in `payload.joins`, the subscriber upgrades any matching
`:pending` subscriptions to `:subscribed` and re-installs the producer
monitor.

The agent does not make these tracker calls itself. Every `Phoenix.Tracker`
write is a `GenServer.call` with a 5 second timeout, and every agent's
discovery entry lives on the same tracker shard, because the tracker shards by
topic and this topic is constant. Under load that shard falls behind. So the
agent casts each write to `Sagents.PresenceWriter`, a per-node process started
by `Sagents.Supervisor`, which makes the call on the agent's behalf. A slow or
failed write is logged and dropped; it never stalls or stops the agent. Each
write carries the entry's full metadata and recreates the entry if the tracker
lost it, so the next status change repairs a dropped one.

Start your `Phoenix.Presence` before `Sagents.Supervisor`. The writer stops
after the agents and releases their entries on the way down, which needs the
tracker still running.

This is what makes the load path safe: a LiveView opening a conversation
can call `Subscriber.subscribe_to_agent(subs, agent_id)` even if the agent
isn't running yet — the sub is recorded as `:pending`, and the next time
the agent starts, the `presence_diff` fulfillment closes the loop.

### Worked LiveView example

```elixir
defmodule MyAppWeb.ChatLive do
  use MyAppWeb, :live_view
  alias Sagents.Subscriber

  @impl true
  def mount(%{"id" => conversation_id}, _session, socket) do
    agent_id = "conversation-#{conversation_id}"

    socket =
      if connected?(socket) do
        # Subscribe to agent-arrival presence first, so we never miss a join.
        Phoenix.PubSub.subscribe(MyApp.PubSub, Subscriber.presence_topic())

        # Subscribe to the agent itself. If it isn't running yet, this is
        # recorded as :pending and resolved by the next presence_diff.
        subs = Subscriber.subscribe_to_agent(%{}, agent_id)
        assign(socket, sagents_subs: subs)
      else
        assign(socket, sagents_subs: %{})
      end

    {:ok, assign(socket, agent_id: agent_id)}
  end

  # Producer crashed — Sagents.Subscriber flips the entry back to :pending.
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
    subs = socket.assigns.sagents_subs

    socket =
      case Subscriber.handle_publisher_down(subs, ref, reason) do
        {:matched, new_subs} -> assign(socket, sagents_subs: new_subs)
        :no_match -> socket
      end

    {:noreply, socket}
  end

  # Agent came online — Sagents.Subscriber upgrades :pending → :subscribed.
  @impl true
  def handle_info(
        %Phoenix.Socket.Broadcast{event: "presence_diff", payload: payload},
        socket
      ) do
    new_subs =
      Subscriber.handle_presence_diff(
        socket.assigns.sagents_subs,
        Subscriber.presence_topic(),
        payload
      )

    {:noreply, assign(socket, sagents_subs: new_subs)}
  end

  # Actual agent events.
  @impl true
  def handle_info({:agent, event}, socket) do
    {:noreply, handle_agent_event(event, socket)}
  end
end
```

The two recovery clauses are six lines of dispatch. Apps that ship a
generator (like the demo) typically wrap them in a thin `AgentLiveHelpers`
module so the LiveView reads as one-liners. See
[`mix sagents.gen.live_helpers`](../lib/mix/tasks/sagents/gen/live_helpers.ex)
for the template.

## Multiple Subscribers

Multiple processes can subscribe to the same agent on the same channel.
Each gets its own monitor ref and receives every event delivered on that
channel:

```elixir
# Tab 1
{:ok, _pid, _ref} = AgentServer.subscribe("conversation-123")

# Tab 2 (same or different user)
{:ok, _pid, _ref} = AgentServer.subscribe("conversation-123")

# Both receive every {:agent, event} delivered on :main.
```

This enables multiple browser tabs on the same conversation, shared
conversations between users, and admin dashboards monitoring user
conversations.

## Event Reference

### Envelope shapes

A subscription that asks for no tag receives the bare envelope:

| Channel | Envelope |
|---------|----------|
| `:main` | `{:agent, event}` |
| `:debug` | `{:agent, {:debug, event}}` |
| filesystem | `{:file_system, change_info}` |

One that asks for a tag receives the three-tuple form on **every** delivery —
live broadcasts, the status snapshot sent at subscribe time, events broadcast
during the agent's boot when the subscription was seeded through
`:initial_subscribers`, and the re-subscription that follows a producer crash:

| Channel | Envelope |
|---------|----------|
| `:main` | `{:agent, tag, event}` |
| `:debug` | `{:agent, tag, {:debug, event}}` |
| filesystem | `{:file_system, tag, change_info}` |

```elixir
# {:agent, agent_id, event} — the library supplies the identity
Subscriber.subscribe_to_agent(subs, agent_id, tagged: true)

# {:agent, card_id, event} — the host supplies its own routing key
Subscriber.subscribe_to_agent(subs, agent_id, tag: card_id)
```

`nil` is a legal tag: the option is read as "was `:tag` given", not "is the
value truthy". See `Sagents.Subscriber.subscribe_to_agent/3` for the full
option list, and [Viewing several conversations from one
process](#viewing-several-conversations-from-one-process) for why a
multi-subscription host needs one.

A process that shows one agent at a time also needs the tag when it moves to
another agent. A few events of the previous agent can already be in its mailbox
when it unsubscribes, and only the tag tells them apart. With `tagged: true`, a
LiveView drops them with one clause above its other `{:agent, _, _}` clauses:

```elixir
def handle_info({:agent, agent_id, _event}, %{assigns: %{agent_id: current}} = socket)
    when agent_id != current do
  {:noreply, socket}
end
```

The event payloads below are written in the bare form. A tagged subscription
sees the same payloads with the tag inserted after `:agent`.

### Status events

```elixir
{:agent, {:status_changed, status, data}}
```

| Status | Data | Description |
|--------|------|-------------|
| `:idle` | `nil` | Agent ready, not executing |
| `:running` | `nil` | Execution in progress |
| `:interrupted` | `%InterruptData{}` | Waiting for HITL approval |
| `:paused` | `nil` | Infrastructure pause (e.g., node draining); state is persisted |
| `:cancelled` | `nil` | User cancelled execution |
| `:error` | `reason` | Execution failed |

```elixir
def handle_agent_event({:status_changed, status, data}, socket) do
  case {status, data} do
    {:running, nil} ->
      socket |> assign(status: :running) |> assign(streaming_content: "")

    {:idle, nil} ->
      assign(socket, status: :idle)

    {:interrupted, interrupt_data} ->
      socket
      |> assign(status: :interrupted, interrupt: interrupt_data)
      |> push_event("show_approval_modal", %{})

    {:error, reason} ->
      socket
      |> assign(status: :error)
      |> put_flash(:error, "Agent error: #{inspect(reason)}")

    {:cancelled, nil} ->
      assign(socket, status: :cancelled)
  end
end
```

### LLM message events

```elixir
{:agent, {:llm_deltas, [%MessageDelta{}, ...]}}   # streaming tokens
{:agent, {:llm_message, %Message{}}}              # complete message
{:agent, {:llm_token_usage, %TokenUsage{}}}       # token usage info
```

### TODO events

```elixir
{:agent, {:todos_updated, [%Todo{}, ...]}}
```

The TODO list is a complete snapshot, not a diff — replace the local list on each event.

### Tool events

```elixir
{:agent, {:tool_call_identified, tool_info}}
# tool_info contains: %{call_id, name, display_text, arguments}

{:agent, {:tool_execution_started, tool_info}}

{:agent, {:tool_execution_completed, call_id, %ToolResult{}}}

{:agent, {:tool_execution_failed, call_id, error}}
```

### Display message events

```elixir
{:agent, {:display_message_saved, display_message}}
{:agent, {:display_message_updated, display_message}}
```

Fired when a display message has been persisted to the database (requires
`DisplayMessagePersistence` to be configured).

### User request events

```elixir
{:agent, {:user_request_started, %{seq: seq}}}
{:agent, {:user_request_completed, report}}
```

A user request is one human message and all the work done for it (see
`Sagents.UserRequest`). `:user_request_started` fires when a human message opens
the next one. `:user_request_completed` carries the same report
`c:Sagents.DisplayMessagePersistence.complete_user_request/3` receives: `:seq`,
`:status`, `:final_message`, `:final_rows`, `:token_usage` and the counts. It
arrives before the `:status_changed` event that ends the run, so a UI can fold
the finished user request's work away and re-enable input in one render.

The generated `AgentLiveHelpers.handle_user_request_completed/2` handles it by
re-reading the request's rows, which is when their `user_request_final` flags
reach the screen.

### Shutdown event

```elixir
{:agent, {:agent_shutdown, %{reason: reason, metadata: map}}}
```

| Reason | Cause |
|--------|-------|
| `:inactivity` | Inactivity timeout expired |
| `:no_viewers` | Idle and no viewers in viewer-presence list (see [Viewer-Presence Shutdown](#viewer-presence-shutdown)) |
| `:manual` | Explicitly stopped via `AgentServer.stop/1` |
| `:crash` | Process crashed (rare; typically you'd see this via `:DOWN` first) |

### Debug events

Available on the `:debug` channel after `AgentServer.subscribe/2`.

```elixir
{:agent, {:debug, {:agent_state_update, %State{}}}}
{:agent, {:debug, {:middleware_action, module, data}}}
{:agent, {:debug, {:llm_error, error}}}
{:agent, {:debug, {:subagent, subagent_id, event}}}
```

> The [`sagents_live_debugger`](https://github.com/sagents-ai/sagents_live_debugger)
> package consumes these events to provide a real-time debugging dashboard
> covering agent state, middleware actions, and sub-agent hierarchies.

## Publishing Custom Events From Middleware

Middleware can publish events on either channel via the AgentServer API:

```elixir
defmodule MyMiddleware do
  @behaviour Sagents.Middleware

  def after_model(state, _config) do
    AgentServer.publish_event_from(
      state.agent_id,
      {:my_custom_event, %{data: "something"}}
    )

    AgentServer.publish_debug_event_from(
      state.agent_id,
      {:middleware_action, __MODULE__, {:custom_action, "details"}}
    )

    {:ok, state}
  end
end
```

Both functions are non-blocking casts. With zero subscribers on the target
channel, the broadcast is a no-op.

## Viewer-Presence Shutdown

This is a separate, optional mechanism: it lets the AgentServer shut itself
down when the application says no one is watching. It is unrelated to the
[Agent-Discovery Presence](#agent-discovery-presence) layer above.

Pass `presence_tracking:` at start time, supplying the application's
presence module and the topic the host LiveView (or other client) tracks
its viewers on:

```elixir
AgentServer.start_link(
  agent: agent,
  pubsub: {Phoenix.PubSub, MyApp.PubSub},
  presence_tracking: [
    enabled: true,
    presence_module: MyApp.Presence,
    topic: "conversation:#{conversation_id}",
    check_delay: 1_000  # ms before shutdown after presence drops to zero
  ]
)
```

The agent then:

1. Subscribes to the supplied topic via `Phoenix.PubSub` to receive
   `presence_diff` broadcasts.
2. On each broadcast, checks whether `presence_module.list(topic)` is
   empty.
3. If status is `:idle` and the list is empty, schedules
   `:shutdown_no_viewers` after `check_delay`.
4. Subscribers receive `{:agent, {:agent_shutdown, %{reason: :no_viewers}}}`
   and the process terminates.

The viewer list is read with a tracker call. If that call fails (it times out
while the shard is backed up, or the tracker is not running), the agent treats
the viewer count as unknown and stays up. Stopping on an unknown count would
stop idle agents exactly when presence cannot be trusted; the inactivity
timeout still applies.

### The host's side: track and release on the switch

`Sagents.Presence.track/4` tracks `self()`, and a subscriber process outlives
the conversation it is showing. A LiveView that opens conversation A, then
switches to B, is the same process throughout: the entry on A stays until that
process dies. So the release belongs on the **conversation switch**, not on
`mount/3` plus `terminate/2`.

`Phoenix.Presence` does reap an entry when the tracked process dies, but that is
a backstop, not the mechanism. It is also why the mistake is easy to miss:
closing the tab cleans up perfectly, so a session that tracked five
conversations and released none looks fine from the outside while five agents
sit past the check that exists to release them.

The generated helpers do this for you. Open a conversation through
`AgentLiveHelpers.load_conversation/3`, or through `enter_conversation/3` when
the caller already holds the conversation and no database read is wanted:

```elixir
# The load path: reads the conversation, subscribes, tracks the viewer, and
# releases whatever entry this socket held before.
{:ok, socket} =
  AgentLiveHelpers.load_conversation(socket, conversation_id,
    scope: socket.assigns.current_scope,
    user_id: socket.assigns.current_scope.user.id
  )

# A conversation the caller just created or was handed.
socket =
  AgentLiveHelpers.enter_conversation(socket, conversation,
    user_id: socket.assigns.current_scope.user.id
  )

# Leaving without entering another: a reset, a deleted thread, a closed panel.
socket = AgentLiveHelpers.reset_conversation(socket)
```

Every path that opens a conversation goes through one funnel that leaves the
previous one first, which is what keeps an entry from being taken without the
previous one being handed back.

Two rules keep it that way:

- Never assign `:conversation_id` directly. A path that assigns it and then
  navigates can short-circuit the host's own same-id guard, so
  `load_conversation/3` never runs for that conversation, and the hand-rolled
  `track_conversation_viewer/3` call such paths end up making is the one nothing
  releases.
- Never call `Coordinator.track_conversation_viewer/3` or
  `untrack_conversation_viewer/2` yourself. The session state records what
  Presence holds so a leaving path can release it without a viewer id it may no
  longer have, and calling the coordinator behind that record makes the two
  drift apart.

### Viewing several conversations from one process

Presence bookkeeping is a **set**, not a slot. One process can hold an entry per
conversation, which is what a split view, a dashboard with a row per running
agent, or a panel of threads each backed by its own forked agent all need.

The generated LiveView helpers above model a socket showing one conversation,
named by `:conversation_id`, and opening another replaces it. A host that shows
several at once is not restricted to that. It works the set directly, on its own
state map, through `AgentSubscriberSession`:

```elixir
# Incremental.
changes = AgentSubscriberSession.add_tracked_viewer(state, conversation_id, user_id)
changes = AgentSubscriberSession.remove_tracked_viewer(state, conversation_id)
changes = AgentSubscriberSession.clear_tracked_viewers(state)

# Declarative: whatever this process was viewing, it is viewing exactly these now.
changes = AgentSubscriberSession.sync_tracked_viewers(state, %{
  main_id => user_id,
  note_a_id => user_id,
  note_b_id => user_id
})
```

Prefer `sync_tracked_viewers/2` wherever the viewed set is derivable from state
the host already keeps. The incremental pair can accumulate entries, because
nothing in the library knows when one of the host's panels went away, and
declaring the set removes the question. It is also idempotent: re-declaring the
same set issues no calls at all, which matters because an untrack followed by a
track of the same conversation is a leave broadcast, and an idle agent that acts
on it schedules the very shutdown the entry exists to prevent.

Tag every subscription when you do this. A bare `{:agent, event}` names no
sender, so two agents streaming into one mailbox interleave with nothing to tell
them apart, and a `:status_changed` from one satisfies a clause written for the
other. That costs more than a misrendered panel when a status drives an action
rather than a render.

The shape that nested LiveViews cannot give you — one process, N component
states, one routing clause:

```elixir
subs =
  Enum.reduce(notes, %{}, fn note, acc ->
    Subscriber.subscribe_to_agent(acc, note.agent_id, tag: {:note, note.id})
  end)

def handle_info({:agent, {:note, note_id}, event}, socket) do
  send_update(ThreadComponent, id: note_id, agent_event: event)
  {:noreply, socket}
end
```

Both recovery helpers will also name the subscription they acted on, so a crash
or a revival flips exactly one panel and leaves its siblings' in-flight state
alone:

```elixir
def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
  case Subscriber.handle_publisher_down(socket.assigns.sagents_subs, ref, reason,
         report: true
       ) do
    {:matched, {:agent, agent_id}, subs} ->
      {:noreply, socket |> assign(:sagents_subs, subs) |> mark_panel_offline(agent_id)}

    :no_match ->
      {:noreply, socket}
  end
end

def handle_info(%{event: "presence_diff", topic: topic, payload: payload}, socket) do
  {subs, revived} =
    Subscriber.handle_presence_diff(socket.assigns.sagents_subs, topic, payload,
      report: true
    )

  {:noreply, socket |> assign(:sagents_subs, subs) |> mark_panels_live(revived)}
end
```

`report: true` is opt-in for the same reason the tag is: without it both helpers
return exactly what a single-subscription host already matches on. Do not feed
the reporting result back in on the next event — `subs` is guarded as a map on
every clause, so the compiler's type checker rejects the mistake outright rather
than letting it surface as a `BadMapError` two events later.

Viewer presence has no addressing limit of its own: entries are per topic and
one process can hold as many as it likes.

**Render collapsed threads without an agent.** Thirty findings on a page do not
mean thirty subscriptions. A closed thread is a plain function component over
stored messages; open a session only when the reader opens the thread. Starting
one per collapsed card means thirty agent processes, thirty sets of mount-time
reads, and thirty viewer-presence entries pinning agents nobody is reading.

Non-LiveView hosts use exactly these same functions on their own state map.

For lifecycle details (inactivity timeout, manual stop, grace periods),
see [lifecycle.md](lifecycle.md).

## Event Ordering

Events are delivered in order per agent (each producer's `send/2` is
sequential), but:

- No ordering guarantee across different agents.
- Streaming deltas may batch multiple tokens.
- State updates are eventual (not transactional).

Subscribing, unsubscribing and changing a tag take effect during a running
turn:

- A new subscriber gets the status snapshot first, then the rest of the turn.
  If it joins partway through a message, it sees only the remaining deltas, so
  the text can begin mid-sentence and a streaming tool call can lack its `name`.
  The `{:llm_message, msg}` that follows is complete.
- After unsubscribing, a few events that were already sent can still arrive.

Recommended consumer patterns:

- Use `{:llm_message, msg}` for final message content rather than
  accumulating `{:llm_deltas, _}` (deltas are for live UI; the complete
  message is the source of truth).
- Treat `{:todos_updated, todos}` as a snapshot replacement.
- Always handle `{:agent_shutdown, _}` (and `:DOWN` if you installed your
  own monitor) so the UI can react to the agent going away.

## Why Subscribers Are Kept in an ETS Table

You do not need this section to subscribe to events. It explains how a running
turn reaches the right subscribers, and what to do if you write your own
`Sagents.Publisher` producer.

### The problem: a turn runs in another process

An `AgentServer` runs each turn in a separate task, so the server stays free to
answer calls while the model is working. That task sends most of the turn's
events itself.

The subscriber list is part of the server's state, and processes do not share
state. The task gets a copy of the list when the turn starts, and that copy
never changes. A turn can last minutes, and during it people reload the page,
open a second tab, or move to another conversation. With only its copy, the task
would keep sending to a process that has unsubscribed and send nothing to one
that has just joined.

Sending every event through the server instead would not work well. The server
stops handling messages while it cancels a turn or shuts down, so events sent
during that time would be held up or lost. Every streamed delta would also be
copied to the server before being sent on.

### How the table solves it

The server creates and owns an ETS table with one row per channel, holding that
channel's current subscribers and their tags:

```elixir
{:main, [{#PID<0.512.0>, {:tag, "conversation-123"}}, {#PID<0.534.0>, :untagged}]}
{:debug, []}
```

1. When a process subscribes, unsubscribes, changes its tag or dies, the server
   updates its own state and then rewrites that channel's row.
2. The task's copy of the state includes a reference to the table. The reference
   stays valid when the rest of the copy is out of date.
3. Each broadcast reads the row at that moment and sends to the processes in it.

Some properties follow from this design:

- **Only the server writes.** Any process on the node can read the table, but
  only its owner can change it, so there is still one source of truth.
- **A broadcast never sees a partial change.** A channel's subscribers are a
  single row, which is read and replaced as a whole.
- **The status snapshot comes first.** The server records a new subscriber, sends
  it the snapshot, and only then writes the row. The task cannot reach the
  subscriber before that.
- **The table ends with the server.** ETS deletes a table when its owner exits. A
  broadcast after that finds no subscribers and does nothing.
- **Subscribers can be on other nodes.** Only the server and its task read the
  table, and they run on the same node. The events are ordinary messages.

### When to use `shared: true`

The table is optional. A producer asks for it when it creates its publisher
state:

```elixir
Sagents.Publisher.State.new([:main, :debug], shared: true)
```

| Option | Use it when | Example |
|--------|-------------|---------|
| `shared: true` | Another process, such as a task, broadcasts the producer's events | `AgentServer` |
| `shared: false` (default) | The producer sends all of its own events, so its list is always current | `FileSystemServer` |

Call `new/2` from the producer itself, normally in `init/1`. The process that
calls it owns the table, and only that process can add or remove subscribers.

## Best Practices

### Always check `connected?/1` in LiveView mount

Subscriptions cost a `GenServer.call` to the producer. Don't pay for them
during the disconnected initial render:

```elixir
def mount(_params, _session, socket) do
  socket =
    if connected?(socket) do
      assign(socket, sagents_subs: Subscriber.subscribe_to_agent(%{}, agent_id))
    else
      assign(socket, sagents_subs: %{})
    end

  {:ok, socket}
end
```

### Subscribe to presence_topic before subscribing to the agent

Order matters when an agent might be starting up concurrently. Subscribe
to `Sagents.Subscriber.presence_topic()` first, then to the agent — that
way, if the agent registers between your two calls, you still receive the
`presence_diff` and can fulfill any `:pending` entry.

### Let `Sagents.Subscriber` handle recovery for you

Don't roll your own `Process.monitor` + `presence_diff` loop. The
`handle_publisher_down/3` and `handle_presence_diff/3` helpers already
encode the `:pending ↔ :subscribed` state machine. Six lines of
`handle_info/2` dispatch is all the host needs.

### Explicit unsubscription when scope changes

Subscriptions are cleaned up automatically when the subscriber process
dies. But when a single LiveView switches between conversations, unsub
the previous one explicitly to free the producer's bookkeeping slot
sooner:

```elixir
def handle_event("close_conversation", _params, socket) do
  new_subs =
    Subscriber.unsubscribe_from_agent(
      socket.assigns.sagents_subs,
      socket.assigns.agent_id
    )

  {:noreply, assign(socket, sagents_subs: new_subs, agent_id: nil)}
end
```
