# Migration Guide: v0.22.x → v0.23.0

v0.23.0 adds `Sagents.Middleware.History`, which lets an agent search and resume
a user's past conversations. It reads them through a new behaviour,
`Sagents.ConversationSearch`, and `mix sagents.setup` now generates an
implementation of it, backed by PostgreSQL full-text search over the generated
conversation tables.

**Nothing here is required.** There are no breaking changes: an app keeps
working after the dependency bump. The few small behavior changes are listed
under Changed and Fixed in the CHANGELOG. Follow this
guide only to **use History** in an app generated before v0.23.0. The change
lives in code your app already owns, and your copies may differ from what the
generator first wrote. Every step starts by finding your code as it is today.

- **[A search index](#1-add-the-search-index)**, in a migration that builds it
  without blocking writes.
- **[The `searchable_query` filter](#2-add-the-searchable_query-filter)** that
  decides which conversations history can see, and the options that use it on
  [`get_conversation`](#3-give-get_conversation-an-options-argument) and
  [`list_conversations/2`](#4-add-since-and-searchable-to-list_conversations2).
- **[Reading a conversation from its start](#5-add-from-start-to-load_display_messages_page3)**
  with `load_display_messages_page/3`.
- **[`search_conversations/3`](#6-add-search_conversations3)**, the ranked
  search itself.
- **[The `ConversationSearch` module](#7-add-the-conversationsearch-module)** and
  **[the middleware in your factory](#8-add-the-middleware-to-your-factory)**.

One migration: an index, no schema change. The compiler catches some of this
(a missing function), but not the part that matters most: an index whose
expression doesn't match the query is silently ignored.

## What changed and why

An agent forgets everything once a conversation is closed. A user who says
"let's follow up on the Acme renewal" has to explain the work again. History
gives the main agent two tools: `ask_history` answers a question about past
work, and `resume_work` finds earlier work and returns a short brief to continue
from. Sub-agents do the searching and reading in their own contexts, through
three callbacks your app implements: `search/3`, `list_recent/2` and
`read_conversation/3`.

The generated implementation needs these from your conversations context:

| What | Where it lands | Used by |
| --- | --- | --- |
| Full-text index on `display_messages` | A new migration | `search_conversations/3` |
| `searchable_query/1` and `searchable_if/2` (private) | Your conversations context | Steps 3, 4 and 6 |
| `get_conversation/3` with `searchable: true` | Your conversations context | `read_conversation/3` |
| `list_conversations/2` with `:since` and `searchable: true` | Your conversations context | `list_recent/2` |
| `load_display_messages_page/3` with `from: :start` | Your conversations context | `read_conversation/3` |
| `search_conversations/3` | Your conversations context | `search/3` |
| `MyApp.Agents.ConversationSearch` | A new module | The middleware |
| `{Sagents.Middleware.History, ...}` | Your factory | The agent |

The generated context no longer has `search_messages/2`. Nothing in Sagents
calls it, and `search_conversations/3` does not replace it: it has a different
purpose, matching and return shape. Step 6 says whether to keep yours.

## Read this before you start

**v0.22.0's paging comes first.** The `ConversationSearch` module reads
conversations with `load_display_messages_page/3`, which the v0.22.0 templates
added. If your context doesn't have it, apply
[MIGRATION_PROMPT_v0.21.x_TO_v0.22.0.md](MIGRATION_PROMPT_v0.21.x_TO_v0.22.0.md)
step 2 first (and step 1, which it calls).

**The index and the query must match exactly.** PostgreSQL uses an expression
index only for a query with the same expression and the same `WHERE`
conditions, the language included. The query is in `search_conversations/3`
(step 6), the index in step 1. Copy both from this release, and if you change
one, change the other. Check 2 confirms the index is used.

**Your table prefix.** The generator's default is `sagents_`
(`sagents_display_messages`). Use whatever your app's tables are named.

**Who can see what is decided by your context.** Every callback receives the
agent's `scope` and reads only through your context's scoped functions. A
language model chooses the `conversation_id` that `read_conversation/3` is
given, so that read must be scoped and filtered the same way as search. Steps 2
to 4 make that so. If you narrow history by anything besides the owner, such as
a project or a workspace, put it in the scope.

**Ecto 3.10 or later.** `search_conversations/3` uses `selected_as/2`.

---

## Prerequisites

1. Start from a clean, committed workspace.
2. Update the dependency to `~> 0.23.0` and run `mix deps.get`.
3. Run `mix compile`. It will be clean. Nothing has been adopted yet.
4. Find your generated modules and the code this guide changes. The defaults
   are `MyApp.Conversations`, `MyApp.Agents.Factory` and
   `MyApp.Agents.DisplayMessagePersistence`:

   ```
   grep -rn "def get_conversation\|def list_conversations\|def load_display_messages_page\|def search_messages" lib/
   grep -rn "defp page_cursor\|defp load_page\|defp after_cursor\|defp scope_conversation_query" lib/
   grep -rn "display_messages" priv/repo/migrations/ | head
   grep -rn "def build_middleware\|Sagents.Middleware" lib/ | grep -i factory
   grep -rn "search_messages" lib/ test/
   ```

   The examples below use the default names and the `sagents_` prefix.
   Substitute your own everywhere.

5. Keep the templates open as you work. They are the authority, and they ship
   in the package:

   ```
   deps/sagents/priv/templates/sagents.gen.persistence/context.ex.eex
   deps/sagents/priv/templates/sagents.gen.persistence/migration.exs.eex
   deps/sagents/priv/templates/conversation_search.ex.eex
   ```

---

## Migration Steps

### 1. Add the search index

Generate a migration (`mix ecto.gen.migration add_display_messages_search_index`)
and write it like this:

```elixir
defmodule MyApp.Repo.Migrations.AddDisplayMessagesSearchIndex do
  use Ecto.Migration

  # A concurrent build can't run inside a transaction, or under the migration
  # lock that holds one open. It lets messages be saved while the index builds.
  @disable_ddl_transaction true
  @disable_migration_lock true

  # PostgreSQL uses this index only for a query with the same expression and the
  # same WHERE conditions, the language included: they must match
  # `search_conversations/3` in the conversations context.
  #
  # The text is cut because a `tsvector` can't be larger than 1 MB. Without the
  # cut, saving a very large message would fail.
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

Replace `sagents_` in both names with your prefix. Leave the expression and the
`WHERE` clause exactly as they are.

The cut at 100,000 characters is not only for performance. Without it, saving a
user message with more than 1 MB of distinct words fails, because the index
can't hold its `tsvector`.

A concurrent build that fails (a deploy killed mid-migration, say) leaves an
invalid index behind. Drop it before running the migration again:

```sql
DROP INDEX CONCURRENTLY IF EXISTS sagents_display_messages_search_index;
```

**Another language.** `english` appears in the index and in
`search_conversations/3`, several times. To search another language, change
every one of them, in both places.

### 2. Add the `searchable_query` filter

Add these two private functions to your conversations context, next to
`scope_query/2`:

```elixir
# The conversations that `search_conversations/3` searches, and that the
# History middleware's search module lists and reads, out of the ones the
# scope can see. All three go through this one filter, so a conversation that
# search hides can't be read by its id either. `query` has the conversation
# bound as `:conversation`.
#
# CUSTOMIZE to leave conversations out of history, such as archived ones:
#
#   defp searchable_query(query) do
#     where(query, [conversation: c], is_nil(c.archived_at))
#   end
defp searchable_query(query), do: query

defp searchable_if(query, opts) do
  if Keyword.get(opts, :searchable, false), do: searchable_query(query), else: query
end
```

**Decide what history should not see**, and write it here now. Archived or
deleted-but-kept conversations, internal threads, review or system
conversations: anything your UI hides from the user's own list probably belongs
here. A conversation this filter lets through can be searched, read in full by
a sub-agent, and summarized into the current conversation.

The filter refers to the conversation by the named binding `:conversation`.
Every query that calls it binds it that way (steps 3, 4 and 6).

### 3. Give `get_conversation` an options argument

```elixir
# Before
def get_conversation(%Scope{} = scope, id) do
  Conversation
  |> scope_query(scope)
  |> Repo.get(id)
  |> case do
    ...

# After
def get_conversation(%Scope{} = scope, id, opts \\ []) do
  from(c in Conversation, as: :conversation)
  |> scope_query(scope)
  |> searchable_if(opts)
  |> Repo.get(id)
  |> case do
    ...
```

Keep your own body if it differs. What matters: the query binds
`as: :conversation`, it is scoped, and `searchable_if/2` is applied before the
`Repo` call. Existing callers pass two arguments and are unaffected. Add
`:searchable` to the function's `## Options` documentation.

### 4. Add `:since` and `:searchable` to `list_conversations/2`

```elixir
# Before
def list_conversations(%Scope{} = scope, opts \\ []) do
  limit = Keyword.get(opts, :limit, 50)
  offset = Keyword.get(opts, :offset, 0)

  Conversation
  |> scope_query(scope)
  |> order_by([c], desc: c.last_message_at, desc: c.inserted_at)
  ...

# After
def list_conversations(%Scope{} = scope, opts \\ []) do
  limit = Keyword.get(opts, :limit, 50)
  offset = Keyword.get(opts, :offset, 0)
  base = from(c in Conversation, as: :conversation)

  query =
    case Keyword.get(opts, :since) do
      nil -> base
      since -> where(base, [c], c.last_message_at >= ^since)
    end

  query
  |> scope_query(scope)
  |> searchable_if(opts)
  |> order_by([c], desc: c.last_message_at, desc: c.inserted_at)
  ...
```

`:since` is a `DateTime`, compared with `last_message_at`. Document both options.

### 5. Add `from: :start` to `load_display_messages_page/3`

The `ConversationSearch` module reads the start of a conversation as well as its
end. Three small changes, all in the paging code v0.22.0 added:

```elixir
# page_cursor/2: accept :from, and map from: :start to :earliest
defp page_cursor(conversation_id, opts) do
  case Keyword.take(opts, [:before, :after, :around, :from]) do
    [] ->
      {:ok, :latest}

    [from: :start] ->
      {:ok, :earliest}

    [{direction, id}] ->
      ...

    cursors ->
      raise ArgumentError,
            "load_display_messages_page/3 takes at most one of :before, :after, " <>
              ":around and from: :start, got: " <> inspect(cursors)
  end
end

# load_page/3: a new clause, next to the :latest one
defp load_page(conversation_id, :earliest, limit) do
  {rows, more_after?} = rows_after(conversation_id, nil, limit)
  %{messages: rows, more_before?: false, more_after?: more_after?}
end

# after_cursor/2: a nil cursor means "from the first row"
defp after_cursor(query, nil), do: query
```

Put the `after_cursor(query, nil)` clause next to the existing one. Add `from: :start` to the function's documentation ("the
oldest `:limit` rows, with no cursor").

If your paging code has drifted from the v0.22.0 template, the requirement is:
`load_display_messages_page(scope, conversation_id, from: :start, limit: n)`
returns the oldest `n` rows in transcript order, with `more_before?: false` and
`more_after?` telling whether there are more.

### 6. Add `search_conversations/3`

In `context.ex.eex`, copy everything from the `# Conversation search` comment
block down to, but not including, the `# Private Helpers` comment block. It has
no template tags, so it goes in as it is. It holds:

- `defmacrop search_vector/1`: the indexed expression
- `@search_candidates`
- `search_conversations/3`, with its `@doc` and `@spec`
- the private `search_terms/1`, `matching_rows/4`, `matching_titles/4`,
  `search_filters/3`, `group_matches/2`, `conversation_score/3`,
  `put_fragments/3`, `load_excerpts/2` and `search_role/1`

It calls `scope_query/2` and `scope_conversation_query/2`, which your context
already has, and `searchable_query/1` from step 2. Your context must
`import Ecto.Query` (it does, if generated).

**Leave the matching conditions alone.** In `matching_rows/4`,
`search_vector/1` and the `content_type`/`message_type` conditions are what let
PostgreSQL use the index from step 1. The narration condition is extra, and the
index still applies.

**Keep `"text"` and `["user", "assistant"]` as literals.** Ecto writes a literal
into the SQL, which is how PostgreSQL can tell that the rows fit the index's
`WHERE`. Pinned (`^"text"`, `^roles`), they are sent as parameters instead.
Tests and the first few searches still use the index. After a prepared
statement has run a few times, PostgreSQL may switch to a generic plan, which
can't use a partial index whose condition depends on a parameter, and search
quietly reads the whole table. Check 2 catches this.

**`search_messages/2`.** If the Prerequisites search found no callers, remove
it. It searches the whole JSONB of every row, tool arguments and results
included, with no limit. If something calls it, leave it.

### 7. Add the `ConversationSearch` module

Copy `deps/sagents/priv/templates/conversation_search.ex.eex` to
`lib/my_app/agents/conversation_search.ex` and replace its two template tags:

- `<%= module %>` with `MyApp.Agents.ConversationSearch`
- `<%= conversations_module %>` with `MyApp.Conversations`

Then check it against your app:

- **Ids.** `read_conversation/3` casts the id with `Ecto.UUID.cast/1`, because
  generated tables use `binary_id`. If your conversation ids are integers, cast
  with `Ecto.Type.cast(:id, conversation_id)` instead. Keep a cast: a model
  chooses this id, and it may be anything.
- **Display rows.** `entry/1` reads text rows (`"text"` content), tool calls
  (`"tool_call"` with a `"name"`) and `resume_work` results (`"tool_result"`
  named `"resume_work"`). If your display message persistence writes other
  shapes, adjust the clauses. The `"tool_result"` clause must match only
  `resume_work`: every other tool result stays out of history, because it can
  be large and can hold text from outside the user's control.
- **`describe_tool_call/2`.** Write one line per tool call of yours, from its
  arguments: what was done, to what. This is how the sub-agents learn what was
  done in a conversation. The arguments themselves never reach a model, so
  leave out of the line anything a model should not see:

  ```elixir
  @impl true
  def describe_tool_call("update_deal", %{"deal" => deal, "stage" => stage}),
    do: "Moved #{deal} to #{stage}"

  def describe_tool_call("read_account", %{"account" => account}),
    do: "Read the #{account} account"

  def describe_tool_call(_tool_name, _arguments), do: nil
  ```

  With `nil`, the line is the call's `display_text`, or else the tool's name.

### 8. Add the middleware to your factory

```elixir
{Sagents.Middleware.History,
 search: MyApp.Agents.ConversationSearch,
 # A fast, inexpensive chat model, built the way your factory builds the
 # agent's own. Leave out `:model` to use the agent's model.
 model: cheap_model}
```

- **The agent needs a `:scope`.** It is what every callback receives. Without
  one, the callbacks get `nil`, the context's `%Scope{}` patterns don't match,
  and every history call reports that past conversations could not be
  searched.
- **`:model`.** The sub-agents read a lot of text: a fast, cheap model suits
  them. Default: the agent's model.
- **`:max_age_days`** (default `21`). If your app closes idle conversations,
  set it well above that period, or a conversation is outside the search by the
  time it closes.
- **Multi-tenant apps.** The sub-agents get the agent's `scope` but none of its
  middleware. If your context relies on process state, such as a tenant in the
  process dictionary, list `Sagents.Middleware.ProcessContext` in
  `:subagent_middleware` as well. The same goes for token metering middleware.
- **Fit the wording to your app.** `:system_prompt`, `:tool_descriptions`,
  `:answer_instructions`, `:finder_instructions` and `:distiller_instructions`
  let you say, in your users' terms, when to use the tools and what matters in
  a brief. `:distiller_instructions` is where you say what goes in a brief's
  `entity_refs` (account ids, deal ids). See "Fitting the Tools to Your App" in
  `deps/sagents/docs/history.md`.

A "Continue this conversation" control is optional. If you want one, see
`Sagents.Middleware.History.resume_conversation/3` and "Resuming a Closed
Conversation from Your App" in `docs/history.md`.

### 9. Add tests

Against PostgreSQL, in your app's test suite:

- **A sentence finds its conversation.** Save a conversation about one subject,
  and search with a whole sentence that also has words it doesn't contain
  ("I want to keep going with the Acme renewal"). It is found, and ranked
  first. A search that required every word would find nothing.
- **Scope holds.** Another user's conversation with the same words is never
  returned, by its text or by its title.
- **The filter holds for reads.** A conversation that `searchable_query/1` hides
  is not found by search, not listed by `list_recent/2`, and
  `read_conversation/3` with its id returns `{:error, :not_found}`. So does an
  id from another scope, and an id that isn't an id at all.
- **Odd queries don't raise:** an empty string, only stop words, an unclosed
  quote, `mac os|upgrade`, a leading `-`.
- **Tool calls, tool results and thinking don't match.** Only user and
  assistant text does.
- **Reading from both ends.** `read_conversation/3` with `from: :start` returns
  the first entries, and without it, the last.
- **The index is used** (Check 2, as a test). Capture the SQL with a handler
  on your repo's `[:my_app, :repo, :query]` telemetry event, assert that
  `'text'` and `('user','assistant')` appear in it as literals, and `EXPLAIN`
  it.

---

## Verifying the migration

### Check 1: search works from IEx

```elixir
scope = # a scope for a user with some conversations
MyApp.Conversations.search_conversations(scope, "a few words from an old conversation")
MyApp.Agents.ConversationSearch.read_conversation(scope, conversation_id, limit: 10)
```

The first returns that conversation with excerpts. The second returns its last
entries, with `next_cursor` when there are more.

### Check 2: the index is used

Check the query your app sends, not a copy of it: a copy can match the index
while your `matching_rows/4` does not.

In IEx, turn on query logging with `Logger.configure(level: :debug)` and run
Check 1's search again. Copy the logged query on `sagents_display_messages`
(the one with `websearch_to_tsquery` and `ts_rank`) and its parameters. In
`psql`:

```sql
SET enable_seqscan = off;
SET plan_cache_mode = force_generic_plan;
PREPARE search_check AS <the logged SQL, with its $1, $2 ...>;
EXPLAIN EXECUTE search_check(<the logged parameters>);
DEALLOCATE search_check;
```

`force_generic_plan` plans the query the way PostgreSQL may once a prepared
statement has run a few times: without looking at the parameter values.

The plan names `sagents_display_messages_search_index`. If it shows a
sequential scan even with `enable_seqscan` off, the index and the query differ.
Compare step 1 with `search_vector/1` and `matching_rows/4`, and check that the
logged SQL has `'text'` and `('user','assistant')` written into it, not as `$n`
parameters (step 6). Also check that the index is valid:
`\d sagents_display_messages` shows no `INVALID` after its name.

### Check 3: an agent uses it

Start a new conversation and say you want to pick up something from an earlier
one, in the words a user would use. The agent calls `resume_work`, and either
names the conversation it picked up, by title and date, or lists a few and asks
which one you mean. Ask `ask_history` a question about a past decision too. If
the agent doesn't call the tools for phrasings your users use, fit the wording
(step 8).

History sees only conversations whose latest message is less than
`:max_age_days` old (default 21). If your development database has only older
conversations, the agent finds nothing: start a fresh one to resume from, or raise the setting while you
check.

### Check 4: read the inventory back

Re-run the Prerequisites searches. `get_conversation` takes `opts`,
`list_conversations/2` handles `:since`, `page_cursor` accepts `:from`, and
`search_conversations` is defined. `grep -rn "searchable_query" lib/` shows the
filter, and calls from `searchable_if/2` and `search_filters/3`.

---

## Recommended approach for generated files

Steps 2 to 7 are template changes. Steps 1, 8 and 9 are yours: the migration is
written by hand (see below), and no template knows your factory or your tests.

**If your generated modules are close to stock,** start from a clean
workspace, re-run `mix sagents.setup` with the same options used originally,
accept the overwrites, and diff your customizations back in. The new context
has no `search_messages/2`: if something in your app calls it, restore it with
the rest (step 6). The generator writes the new `ConversationSearch` module
too. **Then delete the migration the generator just
wrote.** It creates every persistence table from scratch and fails against an
existing database. Write step 1's migration instead: the generator's version of
the index is not concurrent, because it runs on empty tables.

**If they have drifted,** apply the steps by hand. Steps 3 to 5 are small, and
steps 6 and 7 are copies.

**Either way, the templates are the authority.** The exact upstream delta is
two commands away:

```
# Use the version you are upgrading from.
mix hex.package fetch sagents 0.22.1 --unpack --output /tmp/sagents-old
diff -u /tmp/sagents-old/priv/templates/sagents.gen.persistence/context.ex.eex \
        deps/sagents/priv/templates/sagents.gen.persistence/context.ex.eex
```

`conversation_search.ex.eex` is new in this release, so there is nothing to
diff it against.
