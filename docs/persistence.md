# State Persistence

This document covers saving and restoring agent conversations.

## Overview

Sagents separates **configuration** from **state**:

| Component | Stored In | Contains |
|-----------|-----------|----------|
| Configuration | Code | Model, middleware, tools, prompts |
| State | Database | Messages, todos, metadata |

This separation means:
- You can update middleware without migrating data
- Agent capabilities are version-controlled with code
- Secrets (API keys) stay out of the database

## Data Model

### What Gets Persisted

```elixir
# State structure (stored as JSONB in agent_states.state_data)
%State{
  agent_id: "conversation-123",     # Links to conversation
  messages: [...],                  # Full conversation history
  todos: [...],                     # Current TODO list
  metadata: %{                      # Middleware-specific data
    "conversation_title" => "...",
    "preferences" => %{...}
  },
  interrupt: nil                    # Pending HITL (if any)
}
```

### What Stays in Code

```elixir
# Agent configuration
%Agent{
  model: %ChatAnthropic{...},      # LLM configuration
  middleware: [...],                # Middleware stack
  tools: [...],                     # Additional tools
  base_system_prompt: "...",        # System prompt
  scope: %Scope{...}                # Tenant scope (session/runtime state; NOT persisted)
}
```

> **Note on scope:** `agent.scope` is session/runtime state belonging to the
> caller who started the agent right now, not to the persisted conversation.
> It is deliberately excluded from serialization. On restore, scope comes from
> the fresh Coordinator invocation, not from anything loaded out of the
> database. Never stash scope into `State.metadata` — that would leak across
> sessions.

## Code Generator

### Basic Usage

```bash
mix sagents.setup MyApp.Conversations --scope MyApp.Accounts.Scope
```

This generates:
- `lib/my_app/conversations.ex` — Context module (scope-filtered CRUD, display messages, tool-call lifecycle)
- `lib/my_app/conversations/conversation.ex` — Conversation schema
- `lib/my_app/conversations/agent_state.ex` — State schema
- `lib/my_app/conversations/display_message.ex` — UI message schema
- `lib/my_app/agents/factory.ex` — Agent factory (model + middleware)
- `lib/my_app/agents/coordinator.ex` — Session management and agent lifecycle
- `lib/my_app/agents/agent_persistence.ex` — `Sagents.AgentPersistence` implementation
- `lib/my_app/agents/display_message_persistence.ex` — `Sagents.DisplayMessagePersistence` implementation
- `priv/repo/migrations/..._create_sagents_tables.exs` — Migration

### With Options

```bash
mix sagents.setup MyApp.Conversations \
  --scope MyApp.Accounts.Scope \
  --owner-type user \
  --owner-field user_id \
  --owner-module MyApp.Accounts.User \
  --table-prefix sagents_
```

Options:
- `--scope` — Application scope module (required)
- `--owner-type` — Owner type (`user`, `account`, `team`, `org`, `none`)
- `--owner-field` — Foreign key field name (default: `user_id`)
- `--owner-module` — Owner schema module (inferred from `--owner-type` if omitted)
- `--table-prefix` — Database table prefix (default: `sagents_`)
- `--factory` / `--coordinator` / `--pubsub` / `--presence` — Module name overrides

See `mix help sagents.setup` for the full option list.

## Generated Schemas

### Conversation

```elixir
defmodule MyApp.Conversations.Conversation do
  use Ecto.Schema

  schema "sagents_conversations" do
    belongs_to :user, MyApp.Accounts.User, foreign_key: :user_id, type: :id

    has_one :agent_state, MyApp.Conversations.AgentState
    has_many :display_messages, MyApp.Conversations.DisplayMessage

    field :title, :string
    field :version, :integer, default: 1
    field :metadata, :map, default: %{}
    field :last_message_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
```

`last_message_at` is the time of the conversation's latest display message, or its creation time when it has none. `create_changeset/2` sets it and `append_display_message/3` moves it forward; it is never cast from attrs. "Most recent first" listings sort by it rather than `updated_at`, which messages never touch (they live in their own table) and which renaming or other row edits move.

Tenant isolation is enforced through the owner foreign key (`user_id` by default) and the context's `scope_query/2` helper, not through a generic `:scope` column.

### AgentState

```elixir
defmodule MyApp.Conversations.AgentState do
  use Ecto.Schema

  schema "sagents_agent_states" do
    belongs_to :conversation, MyApp.Conversations.Conversation

    field :state_data, :map   # Serialized State struct (JSONB)
    field :version, :integer

    timestamps(type: :utc_datetime_usec)
  end
end
```

### DisplayMessage

```elixir
defmodule MyApp.Conversations.DisplayMessage do
  use Ecto.Schema

  schema "sagents_display_messages" do
    belongs_to :conversation, MyApp.Conversations.Conversation

    field :message_type, :string      # "user", "assistant", "tool", "system"
    field :content, :map              # Flexible JSONB storage
    field :tool_call_id, :string      # store denormalized link: tool_call <-> tool_result
    field :content_type, :string      # "text", "thinking", "image", "tool_call", etc.
    field :sequence, :integer, default: 0
    field :status, :string, default: "completed"
    field :metadata, :map, default: %{}
    field :user_request_seq, :integer  # the user request the row belongs to
    field :user_request_final, :boolean, default: false  # part of its final answer

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
```

DisplayMessages are multi-content-type: one logical assistant turn can produce several rows (thinking + text + tool_call), ordered by `(inserted_at, sequence)`. See the schema's moduledoc for the valid `content_type` values and their expected `content` shapes.

For `tool_call` and `tool_result` rows the call/result id is pulled out of the `content` JSONB into the top-level `tool_call_id` column (populated at insert time). It's the linking key between a tool call and its result, and the tool-call lifecycle queries (`mark_tool_executing/2`, `complete_tool_call/3`, etc.) use a plain indexed equality on it. The id still lives in `content` as well; the column is an additional indexed copy.

### UserRequest

```elixir
defmodule MyApp.Conversations.UserRequest do
  use Ecto.Schema

  schema "sagents_user_requests" do
    belongs_to :conversation, MyApp.Conversations.Conversation

    field :seq, :integer
    field :status, :string                 # "completed", "error", "cancelled", "superseded"
    field :completed_at, :utc_datetime_usec
    field :assistant_message_count, :integer, default: 0
    field :tool_calls, :map, default: %{}  # %{"tool_name" => count}
    field :token_usage, :map, default: %{} # %{"input" => n, "output" => n}
    field :classification, :string         # set by the host; never written by sagents

    timestamps(type: :utc_datetime_usec)
  end
end
```

A user request is one human message and all the work done for it: every model
turn, tool call, queued follow-up run, sub-agent and summarization it caused,
including the user's answers to questions and approvals along the way.
User requests are numbered per conversation from 1 (see `Sagents.UserRequest`).
Each display row stores the number it belongs to, so a transcript can be
grouped by request, and the rows of the final answer are flagged
`user_request_final` so a UI can fold the rest of the work away.

The ledger holds one row per finished user request, unique on
`(conversation_id, seq)`. It is written by the generated
`complete_user_request/3` and upserted, because a run continued without a new
human message reports the same user request again. `token_usage` includes
sub-agent and summarization usage, which makes the table a per-request billing
record.

## Context Module

The generated context provides scope-filtered CRUD. Every public function takes a `%Scope{}` as its first argument. Wrong-scope callers receive `{:error, :not_found}`.

```elixir
defmodule MyApp.Conversations do
  # Conversation CRUD
  def create_conversation(scope, attrs)
  def get_conversation(scope, id, opts \\ [])
  def get_conversation!(scope, id)
  def update_conversation(conversation, attrs)
  def delete_conversation(conversation)
  def delete_conversation(scope, id)
  def filter_conversation_ids(scope, conversation_ids)   # those the scope owns
  def list_conversations(scope, opts \\ [])   # newest last_message_at first
  def search_conversations(scope, query, opts \\ [])   # ranked excerpts, by conversation
  def unmatched_search_terms(scope, query, opts \\ [])   # words no conversation has

  # Agent state
  def save_agent_state(scope, conversation_id, state)
  def load_agent_state(scope, conversation_id)
  def load_todos(scope, conversation_id)

  # Display messages
  def append_display_message(scope, conversation_id, attrs)   # also sets last_message_at
  def append_text_message(scope, conversation_id, message_type, text)
  def load_display_messages(scope, conversation_id, opts \\ [])
  def load_display_messages_page(scope, conversation_id, opts)   # keyset pages

  # User requests
  def complete_user_request(scope, conversation_id, attrs, final_row_ids)
  def trailing_answer_row_ids(scope, conversation_id, seq)
  def user_requests_by_seq(scope, conversation_id)

  # Tool-call lifecycle
  def mark_tool_executing(scope, call_id)
  def complete_tool_call(scope, call_id, metadata)
  def fail_tool_call(scope, call_id, error_info)
  def interrupt_tool_call(scope, call_id, info)
  def cancel_tool_call(scope, call_id)
  def record_hitl_decision(scope, call_id, decision)
  def resolve_interrupted_tool_result(scope, tool_call_id, content)
end
```

## Usage Patterns

### Creating a Conversation

```elixir
# scope is whatever your Scope module builds, typically from the caller's session
scope = socket.assigns.current_scope

{:ok, conversation} = MyApp.Conversations.create_conversation(scope, %{title: "New Chat"})
```

### Starting an Agent with Persistence

The generated `Coordinator` module handles this end-to-end. You do not implement persistence wiring yourself — the Coordinator starts an `AgentSupervisor` with `:agent_persistence` and `:display_message_persistence` set to your generated behaviour implementations, and sagents threads scope through them.

```elixir
# In a LiveView handle_event
filesystem_scope = {:user, socket.assigns.current_scope.user.id}

{:ok, session} =
  MyApp.Agents.Coordinator.start_conversation_session(
    conversation_id,
    scope: socket.assigns.current_scope,
    request_opts: [filesystem_scope: filesystem_scope]
  )

# session = %{agent_id: "conversation-123", pid: pid, conversation_id: ...}
```

Per-request fields like `:filesystem_scope`, `:timezone`, or `:tool_context`
flow through the `request_opts` keyword list, which the Coordinator
forwards to the `FactoryRouter`. The router builds your `%FactoryConfig{}`
from those inputs, and the Factory reads them off the config struct.

Internally the Coordinator (via `Sagents.Session.start/3`):
1. Calls `FactoryRouter.resolve(scope, conversation_id, request_opts)` to pick the factory and build its `%FactoryConfig{}`.
2. Calls `Factory.create_agent(agent_id, factory_config)` to build the `%Sagents.Agent{}`.
3. Calls `AgentPersistence.load_state(scope, %{agent_id: ..., conversation_id: ...})` to restore saved state (or starts fresh on `{:error, :not_found}`, optionally seeded with the factory's `:fresh_state_attrs`).
4. Starts the `AgentSupervisor` with `:agent_persistence` and `:display_message_persistence` configured.

The `AgentServer` calls `load_state/2` again in its own `init/1`, on every start. A supervisor restarts a crashed `AgentServer` with the options it was first started with, so this is what brings it back with the conversation as last persisted rather than as it was when the session started. The state from step 3 is used only when nothing is persisted yet. If `load_state/2` returns an error other than `{:error, :not_found}`, the start fails rather than continuing with a fallback state that would later be persisted over the stored conversation.

From that point, AgentServer invokes the callbacks automatically at the right lifecycle points — no callback-function wiring required at the call site.

### How Persistence Callbacks Fire

`AgentServer` holds the `:agent_persistence` and `:display_message_persistence` module references in its state. At each lifecycle point it calls the behaviour:

| Trigger | Callback |
|---------|----------|
| Agent state should be snapshotted (idle, shutdown, post-interrupt) | `AgentPersistence.persist_state(scope, state_data, context)` |
| New message produced (user, assistant, tool) | `DisplayMessagePersistence.save_message(scope, message, context)` |
| Tool execution starts / completes / fails / interrupts / cancels | `DisplayMessagePersistence.update_tool_status(scope, status, tool_info, context)` |
| Sub-agent resumes and produces the final tool result | `DisplayMessagePersistence.resolve_tool_result(scope, tool_call_id, content, context)` |
| A user request ends (clean finish, error, cancel, dismissed halt, or a new message sent instead of answering an interrupt) | `DisplayMessagePersistence.complete_user_request(scope, report, context)` (optional) |

In every callback, `scope` is the first positional argument — sourced from `server_state.agent.scope`. The `context` map carries `:agent_id`, `:conversation_id`, and (for `persist_state`) `:lifecycle`. Display-message callbacks also receive `:user_request_seq`, the user request the row belongs to (0 before the first human message).

See the moduledocs of `Sagents.AgentPersistence` and `Sagents.DisplayMessagePersistence` for the full behaviour contract.

### Manual Save

```elixir
# Grab current serialized state (map; safe to store as JSONB)
state_data = AgentServer.export_state(agent_id)

# Persist through your context, with the correct scope
MyApp.Conversations.save_agent_state(scope, conversation_id, state_data)
```

### Loading Conversations for UI

```elixir
# List user's conversations
conversations =
  MyApp.Conversations.list_conversations(scope, limit: 20, offset: 0)

# Load a single conversation + messages
conversation = MyApp.Conversations.get_conversation!(scope, id)
display_messages = MyApp.Conversations.load_display_messages(scope, id)

# Load just the todos (no need to start the agent)
todos = MyApp.Conversations.load_todos(scope, id)
```

If you try to load a conversation the scope doesn't own, `get_conversation/2` returns `{:error, :not_found}`, `get_conversation!/2` raises `Ecto.NoResultsError`, and `load_display_messages/3` returns `[]`.

## Display Messages

Display messages are a UI-friendly representation of the conversation.

### Why Separate from State?

1. **Performance**: Don't deserialize full state just to show the message list.
2. **Flexibility**: Multi-content-type rendering (thinking + text + image + tool_call as separate rows) that doesn't map cleanly to the LLM message shape.
3. **History**: Keep display messages even if the agent's internal state is summarized.

### Saving Display Messages

Saving is handled by the generated `DisplayMessagePersistence` module; AgentServer calls `save_message/3` on every new LangChain message. You don't wire this up — `mix sagents.setup` did.

If you need to append a message manually (e.g., a system notification from a LiveView event):

```elixir
# Via the convenience helper for text
MyApp.Conversations.append_text_message(
  scope,
  conversation_id,
  :assistant,
  "Task complete."
)

# Or with a full attrs map for other content types
MyApp.Conversations.append_display_message(scope, conversation_id, %{
  message_type: "assistant",
  content_type: "text",
  content: %{"text" => "Hi there!"},
  metadata: %{"token_usage" => %{input: 12, output: 34}}
})
```

### Loading for UI

```elixir
def handle_params(%{"conversation_id" => id}, _uri, socket) do
  scope = socket.assigns.current_scope
  conversation = MyApp.Conversations.get_conversation!(scope, id)
  messages = MyApp.Conversations.load_display_messages(scope, id)

  {:noreply,
   socket
   |> assign(:conversation, conversation)
   |> stream(:messages, messages, reset: true)}
end
```

`load_display_messages/3` returns the whole transcript. For a long
conversation, show it a page at a time with `load_display_messages_page/3`:

```elixir
# The newest 50 rows
%{messages: rows, more_before?: more?} =
  MyApp.Conversations.load_display_messages_page(scope, id, limit: 50)

# The 50 rows before the oldest row on screen, as the user scrolls up
MyApp.Conversations.load_display_messages_page(scope, id,
  before: oldest_row.id,
  limit: 50
)
```

Pages are cut at a cursor row (`before:`, `after:` or `around:` a display
message id), not an offset, so rows written while the user is paging never
shift a page. `from: :start` gives the oldest rows, with no cursor. The result carries `more_before?` and `more_after?`, which say
whether the conversation holds further rows on either side. Rows sort by
`inserted_at`, then `sequence`, then `id`, an order with no ties, so a page
boundary never repeats or skips a row.

## Searching Conversations

`search_conversations/3` finds a user's past conversations by what was said in them:

```elixir
MyApp.Conversations.search_conversations(scope, "device upgrades to macOS",
  since: DateTime.add(DateTime.utc_now(), -30, :day),
  limit: 5
)
# [
#   %{
#     conversation_id: "...",
#     title: "macOS upgrades",
#     last_message_at: ~U[...],
#     score: 0.06,
#     fragments: [
#       %{display_message_id: "...", role: :user, text: "Plan the macOS upgrade ...", ...}
#     ]
#   }
# ]
```

It searches user and assistant text, and conversation titles. Tool calls, tool results, thinking and narration are left out. A message can be found as soon as it is saved, so a conversation that stopped while waiting for an approval is found too.

A conversation matches when it has any word of the query. Having more of the words ranks it higher, and so does being more recent. A conversation that matches by its title alone comes after every one that matches in its text, because a title is written from the first message and goes stale. `score` only orders the results of one call.

Every search goes through the private `searchable_query/1` filter, which keeps every conversation in the scope. Customize it to leave some out of search, such as archived ones. `list_conversations/2` and `get_conversation/3` apply it when given `searchable: true`, as the generated `ConversationSearch` module does, so a conversation that search hides can't be read by its id either.

Options: `:since`, `:limit` (default 8), `:fragments_per_conversation` (default 3) and `:exclude_conversation_ids`.

Because any word matches, a search nearly always finds something. `unmatched_search_terms/3` takes the same query and options and returns the words that no conversation the search could return contains, such as a name the user gave that appears nowhere:

```elixir
# Conversations mention a migration, but none mentions Contoso or a firewall.
MyApp.Conversations.unmatched_search_terms(scope, "the Contoso firewall migration")
# ["Contoso", "firewall"]
```

It checks every searchable conversation, not only those within `:limit`, with one more query on the same index. Words the search ignores, such as "the", are never returned. The generated `ConversationSearch` module passes them to the History middleware, whose sub-agents then stop looking for a name that is mentioned nowhere.

To let an agent use these results, see [Conversation History](history.md).

### Changing the Language

The generated code uses PostgreSQL's `english` configuration, which matches different forms of a word ("upgrade", "upgrading") and ignores words like "the". To use another one, replace `english` in two places:

1. the `display_messages_search_index` expression in the migration
2. every search function in the context, `search_vector/1` included

PostgreSQL uses the index only for a query with the same expression. If the two differ, the search still returns results, but it reads every message to find them.

### Adding the Index to an Existing App

`mix sagents.setup` creates the index together with the tables. On tables that already hold messages, build it concurrently so that messages can still be saved during the build:

```elixir
defmodule MyApp.Repo.Migrations.AddDisplayMessagesSearchIndex do
  use Ecto.Migration

  # CREATE INDEX CONCURRENTLY can't run in a transaction.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("""
    CREATE INDEX CONCURRENTLY sagents_display_messages_search_index
      ON sagents_display_messages
      USING gin (to_tsvector('english'::regconfig, left(content->>'text', 100000)))
      WHERE content_type = 'text' AND message_type IN ('user', 'assistant')
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY sagents_display_messages_search_index")
  end
end
```

Use your own table prefix in place of `sagents_`. If a concurrent build fails, it leaves an invalid index behind: drop that index before you run the migration again.

The text is cut at 100,000 characters because a PostgreSQL `tsvector` can't be larger than 1 MB. Without the cut, saving a very large message would fail. The rest of such a message is not searchable.

## Serialization

### State Serialization

```elixir
# State.to_serialized/1 produces a plain map (safe for JSONB)
%{
  "messages" => [
    %{"role" => "user", "content" => "Hello", "metadata" => %{}},
    %{"role" => "assistant", "content" => "Hi there!", "tool_calls" => [], "metadata" => %{}}
  ],
  "todos" => [
    %{"id" => "todo-1", "content" => "Task description", "status" => "completed"}
  ],
  "metadata" => %{
    "conversation_title" => "Greeting",
    "custom_data" => %{...}
  }
}
```

### State Deserialization

```elixir
{:ok, state} = State.from_serialized(agent_id, serialized_data)
```

The `agent_id` is required because it's not stored in the serialized data — it's the conversation's identity, supplied by the restoring caller.

### Custom Serialization

Middleware can define custom serialization via `state_schema/0`:

```elixir
defmodule MyMiddleware do
  @behaviour Sagents.Middleware

  @impl true
  def state_schema do
    [
      my_data: %{
        serialize: fn data -> Base.encode64(:erlang.term_to_binary(data)) end,
        deserialize: fn str -> :erlang.binary_to_term(Base.decode64!(str)) end
      }
    ]
  end
end
```

## Migration Patterns

### Adding New Middleware

When adding middleware to existing agents, the middleware itself should handle missing state gracefully rather than migrating stored agent state. This keeps migration logic colocated with the middleware and avoids touching persisted data:

```elixir
defmodule MyNewMiddleware do
  @behaviour Sagents.Middleware

  @impl true
  def init(config), do: {:ok, config}

  @impl true
  def before_model(state, _config) do
    # Initialize state if this middleware hasn't been used before
    state =
      case State.get_metadata(state, :my_feature) do
        nil -> State.put_metadata(state, :my_feature, default_value())
        _ -> state
      end

    {:ok, state}
  end

  defp default_value, do: %{initialized: true, data: []}
end
```

This approach is preferred because:
- Migration logic lives with the middleware, not the persistence layer.
- No database migrations needed when adding middleware.
- Each middleware is responsible for its own defaults.
- Existing conversations seamlessly gain new capabilities.

### Changing Middleware Configuration

Since middleware config is in code, just update the code:

```elixir
# Before
{FileSystem, [enabled_tools: ["ls", "read_file"]]}

# After - existing states work fine
{FileSystem, [enabled_tools: ["ls", "read_file", "write_file"]]}
```

### Removing Middleware

Orphaned metadata is harmless and can be left in place:

```elixir
# Before
middleware: [TodoList, OldMiddleware, FileSystem]

# After - OldMiddleware's metadata stays in state but is ignored
middleware: [TodoList, FileSystem]
```

The unused metadata has no effect on agent behavior and will naturally disappear as conversations expire or are deleted.

## Scope Pattern

Sagents uses the Phoenix `Scope` pattern. The integrator defines a scope struct; sagents treats it as opaque and passes it through as the first positional argument to every context function.

```elixir
defmodule MyApp.Accounts.Scope do
  alias MyApp.Accounts.User

  defstruct [:user, :org]

  def for_user(%User{} = user), do: %__MODULE__{user: user}
  def for_user_in_org(user, org), do: %__MODULE__{user: user, org: org}
end
```

The generated context contains a `scope_query/2` helper that turns a scope into an Ecto `where` clause. The default assumes your Scope has a field matching `--owner-type` (e.g., `:user`) with a struct containing an `:id`:

```elixir
# Default generated implementation
defp scope_query(query, %Scope{} = scope) do
  owner_id = get_owner_id(scope)
  from q in query, where: q.user_id == ^owner_id
end

defp get_owner_id(%Scope{user: user}), do: user.id
```

Customize `scope_query/2` (and `scope_conversation_query/2` for queries already joined to Conversation) if your Scope has a different shape — for example, multi-tenant by organization:

```elixir
defp scope_query(query, %Scope{org: %{id: org_id}}) do
  from q in query,
    join: u in assoc(q, :user),
    where: u.organization_id == ^org_id
end
```

## Best Practices

### 1. Always Pass Scope

```elixir
# Good
Conversations.get_conversation(scope, id)
Conversations.load_display_messages(scope, id)

# Compiles but blows up at runtime — every generated function pattern-matches %Scope{}
Conversations.get_conversation(id)
```

### 2. Let the Generated Persistence Modules Do the Work

`mix sagents.setup` wires `AgentPersistence` and `DisplayMessagePersistence` into the Coordinator for you. Agents started through the Coordinator get automatic state snapshots (on idle, on shutdown, post-interrupt) and message/tool-call persistence. You should rarely need to call `save_agent_state/3` directly.

### 3. Handle Missing State Gracefully on Restore

The generated `AgentPersistence.load_state/2` already returns `{:error, :not_found}` for both "no row exists" and "row exists but belongs to a different scope." Callers should treat both the same way:

```elixir
case Conversations.load_agent_state(scope, id) do
  {:ok, state_data} ->
    {:ok, state} = State.from_serialized(agent_id, state_data["state"])
    state

  {:error, :not_found} ->
    # Fresh state — normal for new conversations or wrong-scope access
    State.new!(%{})
end
```

### 4. Clean Up Old Conversations

```elixir
# Periodic cleanup job
def cleanup_old_conversations do
  cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

  MyApp.Conversations.Conversation
  |> where([c], c.last_message_at < ^cutoff)
  |> Repo.delete_all()
end
```

`AgentState` and `DisplayMessage` rows cascade-delete via the foreign-key constraint on `conversation_id` (the migration sets `on_delete: :delete_all`).

### 5. Never Persist Scope

`agent.scope` is excluded from serialization on purpose. If you find yourself reaching for `State.put_metadata(state, :scope, scope)` to "remember" it across restores, stop — that would leak scope across sessions. Scope must come from the fresh caller on every agent start, via `Coordinator.start_conversation_session(id, scope: current_scope, request_opts: [...])` (or `Coordinator.ensure_agent_session_running/2`, which pulls scope from `state.current_scope`).
