# Migration Guide: v0.21.x → v0.22.0

v0.22.0 changes the generated persistence and LiveView helper code so that a
chat no longer reloads its whole transcript every time a row is saved, and so
that a transcript can be read a page at a time. The library itself does not
change behavior: an existing app keeps working after the dependency bump,
exactly as before. Everything in this guide is about **adopting** the change in
code your app already owns, and your copies may differ from what the generator
first wrote. Every step starts by finding your code as it is today.

- **[A total order for display rows](#1-add-id-to-every-display-message-order).**
  A private `transcript_order/2` helper that ends every display order with
  `id`. Small and safe on its own, and the later steps call it.
- **[A keyset page query](#2-add-the-page-query-optional)** for apps that want
  to show long conversations a page at a time. Optional.
- **[Saved rows inserted, not reloaded](#4-insert-the-saved-row-instead-of-reloading)**,
  with the [completion refresh](#5-handle-user_request_completed-report) and the
  [revival reload](#6-reload-once-when-a-subscription-revives) that make it
  safe. Steps 3 to 6 go together.
- **[A search of your own code](#8-check-your-own-code)** for places that
  relied on the reload as a side effect.

No migration and no schema change. Nothing here is caught by the compiler.
Skipping this guide leaves your app as it is.

## What changed and why

The generated `handle_display_message_saved/2` handled every
`{:display_message_saved, row}` event by reading every display row of the
conversation and resetting the `:messages` stream. One saved message produces
several rows (the user's text, thinking, text, one per tool call and per tool
result), and each is broadcast on its own. So a turn that saves five rows read
the whole transcript five times and resent its rendered HTML to the browser
five times. The cost grew with the length of the conversation, not with the
size of the change.

The broadcast row is the record as stored, so nothing needs reading back to
show it. A row rewritten later (a tool call's status, a resolved tool result)
arrives as `{:display_message_updated, row}`, which the helpers already insert
in place. Two things relied on the full reload without saying so, and v0.22.0
handles each directly:

- **Final-answer flags.** Completing a user request flags the rows of its final
  answer `user_request_final`, with a bulk update that broadcasts no row. Its
  signal is `{:user_request_completed, report}`, and the new
  `handle_user_request_completed/2` re-reads that request's rows.
- **Rows missed while a subscription was down.** When the agent process dies
  (a crash, a node draining in a deploy), the subscription waits as `:pending`
  and revives on a presence diff. Rows saved in between were never delivered.
  The helpers now reload the transcript once when the subscription to the
  current agent revives.

Separately, display queries ordered by `inserted_at, sequence`, which is not a
total order: rows of two different messages saved in the same microsecond
share both values, and Postgres returns them in no fixed order. That is harmless
for a full load and a bug for paging, where a page boundary between two tied
rows can repeat one and skip the other. `id` is now the last key everywhere.

| What | Where it lands | Required? |
| --- | --- | --- |
| `id` as the last `order_by` key | Your conversations context, and your own display queries | Recommended |
| `load_display_messages_page/3` | Your conversations context | Optional |
| `load_user_request_display_messages/3` | Your conversations context | Needed by steps 5 and 7 |
| `handle_display_message_saved/2` inserts the row | Your `AgentLiveHelpers` | Recommended |
| `handle_user_request_completed/2` and its `handle_info` route | Your `AgentLiveHelpers` and your LiveView | With step 4 |
| Reload on a revived subscription | Your `AgentSubscriberSession` and `AgentLiveHelpers` | With step 4 |
| Code that deletes, reorders or re-renders display rows | Your own code | **Check** |

## Read this before you start

**The library does not need this.** No Sagents module calls these functions.
The change lives in your generated copies, so you can adopt it in this release
or a later one.

**Steps 3 to 6 go together.** The insert-only save handler on its own shows
final-answer flags late (step 5 fixes that) and loses rows saved while an agent
was down (step 6 fixes that). Take all four or none.

**Step 1 comes first.** Steps 2, 3 and 7 call the `transcript_order/2` helper
it adds, so skipping it is a compile error in those steps. Step 2 is optional.

**Your save handler may not look like the template's.** Apps often change it.
Read what yours does before replacing it:

- It reloads and resets a stream of **rows**, each rendered from that row
  alone: steps 4 to 6 as written.
- It reloads and resets a stream whose items are **not the stored rows as they
  are**: you cannot insert a bare row. Do step 3, then step 7 instead of steps
  4 and 5, then step 6. This covers more than it first seems:
  - **groups**, one item per user request or any other unit built from several
    rows;
  - **prepared rows**, one item per row but built with help from other rows:
    a row folded into another (progress notes nested under their tool call),
    a value computed from the previous row (time since the last message), or
    rows left out of the stream (content types the UI never shows);
  - **anything passed through a function** between `Repo.all` and `stream/4`.
    If the full load calls something on the list before streaming it, a bare
    broadcast row skips that function, and inserting it shows the row
    differently from how a reload would.
- It already inserts rows rather than reloading: check that it also does steps
  5 and 6, which is where an insert-only handler usually falls short.
- It loads **a page or window** of the transcript rather than all of it (see
  step 2): read "If your stream holds only part of the transcript" in step 4
  before inserting anything.

When unsure, compare one row both ways: render the conversation after a full
reload, then render it with that row arriving as a broadcast. If they differ,
the row needs the step 7 treatment.

**The compiler will not help you.** Work the steps in order and run the
searches.

---

## Prerequisites

1. Start from a clean, committed workspace.
2. Update the dependency to `~> 0.22.0` and run `mix deps.get`.
3. Run `mix compile`. It will be clean. That is expected; nothing has been
   adopted yet.
4. Find your generated modules and the code this guide changes. The defaults
   are `MyApp.Conversations`, `MyAppWeb.AgentLiveHelpers` and
   `MyApp.Agents.AgentSubscriberSession`:

   ```
   grep -rn "def load_display_messages\|def trailing_answer_row_ids\|def user_requests_by_seq" lib/
   grep -rn -A4 "order_by" lib/ | grep "sequence"
   grep -rn "def handle_display_message_saved\|def reload_messages_from_db" lib/
   grep -rn "def handle_presence_diff" lib/
   grep -rn "display_message_saved\|display_message_updated\|user_request_completed" lib/
   ```

   The examples below use the default names. Substitute your own everywhere.
   If your context names a helper differently (`authorize_conversation/2`,
   `Scope`, `Repo`), use yours.

---

## Migration Steps

### 1. Add `id` to every display-message order

Every `order_by` on display rows that ends in `m.sequence` gains `m.id`, in the
same direction. The generated context spells that order once, in a private
helper that every display query calls. Add the helper below
`load_display_messages/3`:

```elixir
  # Transcript order: oldest first with `:asc`, newest first with `:desc`.
  #
  # `id` is a random UUID, so it carries no time order. It only decides between
  # rows equal on `inserted_at` and `sequence`: their order is arbitrary but the
  # same on every query, which paging relies on.
  defp transcript_order(query, direction) do
    order_by(query, [m], [
      {^direction, m.inserted_at},
      {^direction, m.sequence},
      {^direction, m.id}
    ])
  end
```

Then replace each display-message `order_by` with a call to it. The generated
ones are in `load_display_messages/3` and `trailing_answer_row_ids/3`:

```elixir
# Before
|> order_by([m], [asc: m.inserted_at, asc: m.sequence])

# After
|> transcript_order(:asc)
```

```elixir
# Before
|> order_by([m], desc: m.inserted_at, desc: m.sequence)

# After
|> transcript_order(:desc)
```

Do the same in any display query of your own that the `order_by` search in
Prerequisites found. A query outside the context module cannot call the private
helper; give it `m.id` as its last key, in the same direction, instead. The existing `[:conversation_id, :inserted_at, :sequence]`
index still serves these queries: Postgres sorts only the tied rows by `id`.
No migration.

If your `DisplayMessage` schema keeps the generated moduledoc, its "Querying"
section now reads:

```markdown
### Querying:

Always order by timestamp, then sequence, then id:

    from m in DisplayMessage,
      where: m.conversation_id == ^conversation_id,
      order_by: [asc: m.inserted_at, asc: m.sequence, asc: m.id]

`sequence` orders the rows of one saved message, which can share a
timestamp. `id` breaks the remaining ties, between rows of different messages
saved in the same microsecond. Without it those rows come back in no fixed
order, and a page boundary between two of them can repeat one row and skip
the other.
```

### 2. Add the page query (optional)

Skip this step unless you want to show long conversations a page at a time.
`load_conversation/3` does not use it; adopting it means building scrollback
in your UI (load the newest page on open, then `before:` the oldest row on
screen as the user scrolls up).

Add this to your context after `load_display_messages/3`, and add the pointer
line to `load_display_messages/3`'s doc:

```elixir
  To page through a transcript, use `load_display_messages_page/3`; an offset
  shifts as rows are written.
```

```elixir
  @empty_page %{messages: [], more_before?: false, more_after?: false}

  @doc """
  Loads one page of a conversation's display messages, by keyset.

  A chat UI can show a long conversation a page at a time with this, rather
  than loading the whole transcript. Pages are cut at a cursor row, not an
  offset: rows are written while the user is paging, and an offset would shift
  under them.

  ## Options

  Give at most one cursor. Each is the id of a display message in the
  conversation:

    * `before: id` - the `:limit` rows just before the cursor
    * `after: id` - the `:limit` rows just after the cursor
    * `around: id` - the cursor row, with up to `div(limit, 2)` rows before it
      and the rest of the limit after it
    * none - the newest `:limit` rows

  `:limit` is required and must be a positive integer.

  ## Returns

  `%{messages: [...], more_before?: boolean, more_after?: boolean}`, with the
  messages in transcript order. The flags say whether the conversation holds
  further rows on either side of the page.

  A cursor that is not a row of this conversation (another conversation's
  message, a deleted one, or an id that is not a UUID) gives an empty page, as
  does a conversation outside `scope`.
  """
  def load_display_messages_page(%Scope{} = scope, conversation_id, opts) do
    limit = page_limit!(opts)

    with :ok <- authorize_conversation(scope, conversation_id),
         {:ok, cursor} <- page_cursor(conversation_id, opts) do
      load_page(conversation_id, cursor, limit)
    else
      _not_found -> @empty_page
    end
  end

  defp page_limit!(opts) do
    case Keyword.fetch(opts, :limit) do
      {:ok, limit} when is_integer(limit) and limit > 0 ->
        limit

      other ->
        raise ArgumentError,
              "load_display_messages_page/3 needs a positive integer :limit, got: " <>
                inspect(other)
    end
  end

  defp page_cursor(conversation_id, opts) do
    case Keyword.take(opts, [:before, :after, :around]) do
      [] ->
        {:ok, :latest}

      [{direction, id}] ->
        case display_message_in(conversation_id, id) do
          nil -> :error
          row -> {:ok, {direction, row}}
        end

      cursors ->
        raise ArgumentError,
              "load_display_messages_page/3 takes at most one of :before, :after " <>
                "and :around, got: " <> inspect(cursors)
    end
  end

  # The cursor row, found only inside this conversation, so an id from another
  # one never anchors a page here.
  defp display_message_in(conversation_id, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        conversation_id
        |> page_query()
        |> where([m], m.id == ^uuid)
        |> Repo.one()

      :error ->
        nil
    end
  end

  defp load_page(conversation_id, :latest, limit) do
    {rows, more_before?} = rows_before(conversation_id, nil, limit)
    %{messages: rows, more_before?: more_before?, more_after?: false}
  end

  # The cursor row lies after a `before:` page and before an `after:` page, so
  # the side facing the cursor always has more.
  defp load_page(conversation_id, {:before, cursor}, limit) do
    {rows, more_before?} = rows_before(conversation_id, cursor, limit)
    %{messages: rows, more_before?: more_before?, more_after?: true}
  end

  defp load_page(conversation_id, {:after, cursor}, limit) do
    {rows, more_after?} = rows_after(conversation_id, cursor, limit)
    %{messages: rows, more_before?: true, more_after?: more_after?}
  end

  defp load_page(conversation_id, {:around, cursor}, limit) do
    before_limit = div(limit, 2)
    after_limit = limit - before_limit - 1
    {before_rows, more_before?} = rows_before(conversation_id, cursor, before_limit)
    {after_rows, more_after?} = rows_after(conversation_id, cursor, after_limit)

    %{
      messages: before_rows ++ [cursor | after_rows],
      more_before?: more_before?,
      more_after?: more_after?
    }
  end

  # The display rows of one conversation. Every page query starts here, so a
  # filter on which rows a page holds (leaving out a content type, say) goes
  # here once.
  defp page_query(conversation_id) do
    where(DisplayMessage, [m], m.conversation_id == ^conversation_id)
  end

  # Each fetches one row more than asked for, to answer "is there more?"
  # without a count.
  #
  # A limit of 0 comes only from `around:` with a small limit, asking for no
  # neighbors on that side. It reports `true`: the page has not looked, and
  # must not claim the conversation ends at the cursor.
  defp rows_before(_conversation_id, _cursor, 0), do: {[], true}

  defp rows_before(conversation_id, cursor, limit) do
    rows =
      conversation_id
      |> page_query()
      |> before_cursor(cursor)
      |> transcript_order(:desc)
      |> limit(^(limit + 1))
      |> Repo.all()

    {rows |> Enum.take(limit) |> Enum.reverse(), length(rows) > limit}
  end

  defp rows_after(_conversation_id, _cursor, 0), do: {[], true}

  defp rows_after(conversation_id, cursor, limit) do
    rows =
      conversation_id
      |> page_query()
      |> after_cursor(cursor)
      |> transcript_order(:asc)
      |> limit(^(limit + 1))
      |> Repo.all()

    {Enum.take(rows, limit), length(rows) > limit}
  end

  # `(inserted_at, sequence, id) < cursor`, spelled out rather than written as
  # a row-value fragment so Ecto casts each parameter to its column's type.
  #
  # The leading `inserted_at <=` repeats part of the `or` below and changes no
  # result. Postgres takes no index range from an `or`, so without it the
  # query walks every row newer than the cursor before reaching the page; with
  # it, the scan starts at the cursor.
  defp before_cursor(query, nil), do: query

  defp before_cursor(query, %DisplayMessage{inserted_at: at, sequence: seq, id: id}) do
    where(
      query,
      [m],
      m.inserted_at <= ^at and
        (m.inserted_at < ^at or
           (m.inserted_at == ^at and (m.sequence < ^seq or (m.sequence == ^seq and m.id < ^id))))
    )
  end

  # `(inserted_at, sequence, id) > cursor`. See `before_cursor/2`.
  defp after_cursor(query, %DisplayMessage{inserted_at: at, sequence: seq, id: id}) do
    where(
      query,
      [m],
      m.inserted_at >= ^at and
        (m.inserted_at > ^at or
           (m.inserted_at == ^at and (m.sequence > ^seq or (m.sequence == ^seq and m.id > ^id))))
    )
  end
```

Adopting this changes what steps 4 and 5 may do. Once the stream holds only
part of the transcript, inserting a row the screen does not already show can
put it in the wrong place: read "If your stream holds only part of the
transcript" in step 4.

Two things to keep if you change it:

- **`page_query/1` is where a filter goes.** Every page query starts there, so
  leaving a content type out of pages (say, rows your UI renders inside another
  row) is one `where` in that function.
- **Keep the leading `inserted_at <=` and `inserted_at >=` bounds** in
  `before_cursor/2` and `after_cursor/2`. They repeat part of the `or` and
  change no result, but Postgres takes no index range from an `or`. Without
  them, every page deep in a long conversation scans all newer rows first.

### 3. Add `load_user_request_display_messages/3`

Add this to your context beside `user_requests_by_seq/2`. It uses the existing
`[:conversation_id, :user_request_seq]` index.

If your context already has a function by this name and arity (an app that
built paging before this release may have one, taking a list of request numbers
for example), do not change its callers to fit. Give the template's
one-request version this name, rename yours to say what differs, and update its
callers. The template's name is the one later guides and templates will refer
to.

```elixir
  @doc """
  Loads the display messages of one user request, in transcript order.

  A chat UI refreshes these when the user request completes, because that is
  when its final answer's rows are flagged `user_request_final`, and the flags
  are written in bulk with no event per row.
  """
  def load_user_request_display_messages(%Scope{} = scope, conversation_id, seq)
      when is_integer(seq) do
    case authorize_conversation(scope, conversation_id) do
      :ok ->
        DisplayMessage
        |> where([m], m.conversation_id == ^conversation_id and m.user_request_seq == ^seq)
        |> transcript_order(:asc)
        |> Repo.all()

      {:error, :not_found} ->
        []
    end
  end
```

### 4. Insert the saved row instead of reloading

```elixir
# Before
  @doc """
  Display message saved — reload from DB and stream-reset (or fall back to
  `stream_insert/3` if there's no conversation context yet).
  """
  def handle_display_message_saved(socket, display_msg) do
    socket =
      if socket.assigns[:conversation_id] && socket.assigns[:current_scope] do
        socket
        |> assign(:streaming_delta, nil)
        |> reload_messages_from_db()
      else
        stream_insert(socket, :messages, display_msg)
      end

    assign(socket, :has_messages, true)
  end
```

```elixir
# After
  @doc """
  Display message saved: insert the row into the `:messages` stream.

  The broadcast row is the record as stored, so nothing is read back, and a
  save costs the same however long the conversation is. A row rewritten later
  arrives as `{:display_message_updated, row}` and replaces this one in place.
  """
  def handle_display_message_saved(socket, display_msg) do
    socket
    |> assign(:streaming_delta, nil)
    |> stream_insert(:messages, display_msg)
    |> assign(:has_messages, true)
  end
```

If your handler does more than the template's (pushes a scroll event, moves the
conversation up a list, updates other assigns), keep that and replace only the
reload. If your LiveView's `{:display_message_saved, _}` clause calls
`reload_messages_from_db/1` itself, change that call too. Check that
`stream_insert: 3` is in your `import Phoenix.LiveView, only: [...]` list.

#### If your stream holds only part of the transcript

`stream_insert/3` of a row that is not in the stream **appends it at the end**.
That is right for a full transcript, where a saved row is always the newest.
It is wrong when the stream holds a page or window (step 2, or your own
paging) and the user has scrolled back so the newest rows are not loaded: the
row appears after old messages, with a gap before it. Before inserting a saved
row, check that the stream holds the conversation's newest row. If it does not,
skip the insert and show that newer messages exist (a "jump to latest"
control); loading forward reads the row from the database later anyway. If
your stream prunes with `:limit`, pass the limit on this insert too: a limit
given to `stream/4` does not carry over to later inserts.

Update `reload_messages_from_db/1` so it sets `:has_messages` from what it
loaded, and its doc so the next reader knows when it is still the right call.
The old reload always ran inside the save handler, which set `:has_messages`
right after it. Step 6 calls it on its own, and in a conversation that opened
empty, a reload that leaves `:has_messages` false keeps the empty state on
screen over the rows it just loaded:

```elixir
  @doc """
  Reload display messages from the database and stream-reset.

  Saves and updates reach the stream row by row, so call this when the rows on
  screen can no longer be brought up to date that way: after the host deletes
  or reorders display rows, or changes how they render, and when a revived
  subscription may have missed rows.

  Sets `:has_messages` from what it loaded. A reload can be the first thing to
  put rows on screen: a conversation opened empty whose agent saved rows while
  the subscription was down.
  """
  def reload_messages_from_db(socket) do
    if socket.assigns[:conversation_id] && socket.assigns[:current_scope] do
      messages =
        Conversations.load_display_messages(
          socket.assigns.current_scope,
          socket.assigns.conversation_id
        )

      socket
      |> stream(:messages, messages, reset: true)
      |> assign(:has_messages, messages != [])
    else
      socket
    end
  end
```

If your reload builds groups or prepared items (step 7), set the flag from
what it streams.

### 5. Handle `{:user_request_completed, report}`

Add the helper beside `handle_display_message_saved/2`:

```elixir
  @doc """
  User request completed: refresh that request's rows from the database.

  Completing a user request flags the rows of its final answer
  `user_request_final`. Those flags are written in bulk and no row event
  carries them, so the request's rows are read back and inserted, each
  replacing its copy in place.
  """
  def handle_user_request_completed(socket, %{seq: seq}) when is_integer(seq) do
    if socket.assigns[:conversation_id] && socket.assigns[:current_scope] do
      socket.assigns.current_scope
      |> Conversations.load_user_request_display_messages(
        socket.assigns.conversation_id,
        seq
      )
      |> Enum.reduce(socket, &stream_insert(&2, :messages, &1))
    else
      socket
    end
  end

  def handle_user_request_completed(socket, _report), do: socket
```

The template inserts every row of the request. With a full transcript every
one of those rows is already on screen, so each insert replaces its copy in
place. If your stream may lack some of them (it holds a page or window, or it
leaves some content types out), the missing ones are appended at the end, out
of order, and rows you deliberately left out appear. In that case insert with
`update_only: true`, which replaces a row on screen and ignores one that is
not:

```elixir
      |> Enum.reduce(socket, &stream_insert(&2, :messages, &1, update_only: true))
```

`:update_only` needs Phoenix LiveView 1.1 or later; check your `mix.lock`. On
an older LiveView, filter the rows to the ids your stream holds, which needs a
record of those ids in your assigns. With a full transcript, the template's
plain insert is right. It also delivers any row of the request the screen
missed, though at the end of the stream rather than in its place; the reload
in step 6 is what puts a missed row back in order.

Route the event to it from every LiveView that shows a transcript:

```elixir
def handle_info({:agent, _agent_id, {:user_request_completed, report}}, socket) do
  {:noreply, AgentLiveHelpers.handle_user_request_completed(socket, report)}
end
```

If the Prerequisites search found a clause for this event already, add the
call to it rather than a second clause. If your subscription is untagged, your
events arrive as `{:agent, event}`; match the shape your other clauses use.

### 6. Reload once when a subscription revives

In your `AgentSubscriberSession`, replace `handle_presence_diff/2` with this
pair. The existing function keeps its return shape; the new one also reports
which agents came back:

```elixir
# Before
  def handle_presence_diff(state, payload) do
    subs = Map.get(state, :sagents_subs, %{})

    {new_subs, _revived} =
      Subscriber.handle_presence_diff(subs, Subscriber.presence_topic(), payload, report: true)

    %{sagents_subs: new_subs}
  end
```

```elixir
# After
  def handle_presence_diff(state, payload) do
    {changes, _revived_agent_ids} = handle_presence_diff_reporting(state, payload)
    changes
  end

  @doc """
  Like `handle_presence_diff/2`, but also returns the ids of the agents whose
  subscriptions the diff revived: `{changes, revived_agent_ids}`.

  Events an agent sent while its subscription was down were never delivered.
  A host uses the list to re-read what those events would have carried.
  """
  def handle_presence_diff_reporting(state, payload) do
    subs = Map.get(state, :sagents_subs, %{})

    # `revived` names the subscriptions that just came back. A host holding
    # several flips exactly those panels from offline to live. Only the map
    # goes back into state: `sagents_subs` is a map on every path that reads
    # it, and storing the reporting tuple instead is what makes the *next*
    # diff fail.
    {new_subs, revived} =
      Subscriber.handle_presence_diff(subs, Subscriber.presence_topic(), payload, report: true)

    revived_agent_ids = for {:agent, agent_id} <- revived, do: agent_id

    {%{sagents_subs: new_subs}, revived_agent_ids}
  end
```

In your `AgentLiveHelpers`:

```elixir
# Before
  def handle_presence_diff(socket, payload),
    do: assign(socket, AgentSubscriberSession.handle_presence_diff(socket.assigns, payload))
```

```elixir
# After
  def handle_presence_diff(socket, payload) do
    {changes, revived_agent_ids} =
      AgentSubscriberSession.handle_presence_diff_reporting(socket.assigns, payload)

    socket = assign(socket, changes)

    if socket.assigns[:agent_id] in revived_agent_ids do
      reload_messages_from_db(socket)
    else
      socket
    end
  end
```

If you overrode either function, apply the rule to your version: after the
subscriptions are updated, reload the transcript once when the agent on screen
is among the revived. The reload must set `:has_messages` (step 4), or a
conversation that opened empty keeps its empty state over the reloaded rows. Never store the `{changes, revived}` tuple in
`sagents_subs`; only the map goes back into state.

Your `handle_presence_diff/2` may already return a tuple, if you adopted
`report: true` earlier. Move it to the template's shape anyway: the plain
function returns the changes, and `handle_presence_diff_reporting/2` returns
the tuple. Update its callers. Note the second element: the library reports
subscription keys (`{:agent, agent_id}`), and the reporting function turns them
into bare agent ids, which is what the comparison with `:agent_id` needs.

"Reload the transcript" means whatever your app does to show a conversation
from the database. If your stream holds a page or window, reloading the newest
page is right for a user who is following the bottom, but it moves a user who
has scrolled back to read. For them, refresh only what they can see (the
current user request, say) and leave a detached view alone; loading forward
reads the missed rows later.

### 7. Apps whose stream items are not bare rows

Skip this step if each stream item is a stored row, rendered from that row
alone. "Read this before you start" lists the cases that need it: groups,
prepared rows, and anything the full load passes through a function. The
remedy is the same for all of them: refresh the user request the event
belongs to, built the way the full load builds it.

If each stream item is built from several rows (one group per user request,
holding its opening message, its work and its final answer), a bare row cannot
be inserted. Rebuild only the affected group instead: read its rows with
`load_user_request_display_messages/3`, build that one group with the function
that builds your groups, and `stream_insert/3` it. The group's DOM id must be
the one your full load gives it, so the insert replaces it in place, and a new
group (a new user request) appends at the end, where a full reload would also
put it. If your stream holds a page or window, read "If your stream holds only
part of the transcript" in step 4 first: a new group inserted while the user
has scrolled back lands after old messages, just as a bare row would.

```elixir
def handle_display_message_saved(socket, display_msg) do
  socket
  |> assign(:streaming_delta, nil)
  |> refresh_row_group(display_msg)
  |> assign(:has_messages, true)
end

def handle_display_message_updated(socket, updated_msg),
  do: refresh_row_group(socket, updated_msg)

def handle_user_request_completed(socket, %{seq: seq}) when is_integer(seq),
  do: refresh_group(socket, seq)

def handle_user_request_completed(socket, _report), do: socket

defp refresh_row_group(socket, %{user_request_seq: seq}) when is_integer(seq),
  do: refresh_group(socket, seq)

# A row with no user request number: if its group's id depends on its
# position in the whole transcript, only a full reload can place it.
defp refresh_row_group(socket, _row), do: reload_messages_from_db(socket)

defp refresh_group(socket, seq) do
  if socket.assigns[:conversation_id] && socket.assigns[:current_scope] do
    scope = socket.assigns.current_scope
    conversation_id = socket.assigns.conversation_id

    scope
    |> Conversations.load_user_request_display_messages(conversation_id, seq)
    |> MyAppWeb.UserRequestGroups.build(user_request_for(scope, conversation_id, seq))
    |> Enum.reduce(socket, &stream_insert(&2, :messages, &1))
  else
    socket
  end
end
```

`MyAppWeb.UserRequestGroups.build/2` and `user_request_for/3` stand for your
own group builder and whatever it needs besides the rows. If it takes the
recorded user requests, read the one for `seq` rather than all of them, so a
save does not read every request of the conversation. Do step 6 as written:
a revival still reloads everything. Make that reload set `:has_messages` from the
groups it streams, as step 4 describes for rows.

**Prepared rows** follow the same pattern with one item per row: read the
request's rows, run them through the same function the full load uses, and
insert each result. A row that now prepares to nothing (a content type you
leave out) and is on screen needs `stream_delete/3`, not an insert. If the
preparation needs rows outside the request (the row before the request, for a
time since the last message), read those too, or accept that the first row of
a request is prepared without it, as it would be at the edge of a page.

**Bursts.** One saved message broadcasts several rows back to back, so a
handler that reads per event reads the same request several times. If that
matters to you, coalesce with a flag in your assigns:

- An event that finds no flush pending refreshes its request at once, sets
  `refresh_pending?` to `true`, and does `send(self(), :refresh_pending)`.
- An event that finds a flush pending only records its request number.
- On `:refresh_pending`, refresh the recorded requests once, clear the list,
  and set `refresh_pending?` back to `false`.

Clearing the flag in the flush is what keeps this correct: an event that
arrives after the flush finds no flush pending and starts a new one, rather
than being recorded and never refreshed. Usually the rest of a burst is
already in the mailbox when `:refresh_pending` is handled, so a burst costs two
reads, but that is not guaranteed: the agent sends its rows one at a time, and
across nodes nothing orders its messages against the one the LiveView sends
itself. This is an optimization; skip it unless reads per save show up.

### 8. Check your own code

Saves no longer reload the transcript as a side effect. Code that changed rows
and counted on the next save to show it must now reload itself:

```
grep -rn -B8 "Repo.delete\|delete_all\|update_all" lib/ | grep -i "display"
grep -rn "reload_messages_from_db" lib/
```

The `-B8` matters: a query usually names `DisplayMessage` several lines above
the `Repo` call that runs it, so a search for both on one line finds almost
nothing. Each hit is a line near a write, not the write itself; open the file
and read the pipeline. The generated `mark_final_rows/3` is one of the hits,
and step 5 already covers it.

- Deleting display rows: call `reload_messages_from_db/1` afterwards in the
  LiveView showing the conversation, or `stream_delete/3` the rows.
- Rewriting rows with `update_all` or another path that broadcasts no row: do
  the same, or broadcast the updated rows.
- Changing how rows render (a debug toggle, a language switch): stream items
  are not re-rendered when an assign changes, so reload.

### 9. Add tests

Your app cannot run the template's own checks, so test your copies:

- **The page query, against the database** (if you took step 2). Insert rows,
  then give some the same `inserted_at` and `sequence` with `Repo.update_all`.
  Page backward from the newest page and forward from the first row with a
  `limit` that puts a boundary between tied rows, and assert the pages join up
  to the full transcript with no repeat. Also: a cursor from another
  conversation, a non-UUID cursor and another user's scope give an empty page,
  and `limit: 0` raises.
- **The per-request query.** Rows of three user requests; the middle one
  returns only its rows, in order, and `[]` for another user's scope.
- **The handlers.** With your context stubbed, `handle_display_message_saved/2`
  reads nothing, `handle_user_request_completed/2` reads that request's rows,
  and `handle_presence_diff/2` reloads only when the revived list holds the
  current agent.
- **The revival, end to end.** A real revival needs the agent process to die
  and register again, which a test cannot arrange reliably. Stub
  `handle_presence_diff_reporting/2` to report the conversation's agent as
  revived, insert a row straight into the database (so no event carries it),
  send the LiveView a `%Phoenix.Socket.Broadcast{event: "presence_diff"}`, and
  assert the row is rendered. Open the conversation empty for this one: it
  also proves the reload replaces the empty state. Then, with a row already on
  screen so the list renders, report a different agent id and assert the new
  row did not appear. Everything after the stub is real.
- **A partial stream** (if yours holds a page or window): a completed request
  whose early rows are not loaded leaves the rendered order unchanged.

---

## Verifying the migration

### Check 1: a turn streams in place

Open a conversation with some history, open the browser's network panel on
the LiveView websocket, and send a message that makes the agent call a tool or
two. Rows appear in order, tool calls change status in place, and each saved
row sends one small diff (with step 7, a diff the size of the current user
request). If each frame carries the whole transcript, a reload is still running
on save: check step 4 and your LiveView's clause.

### Check 2: the final answer is flagged when the request ends

If your UI renders `user_request_final` (folding the work away behind the
answer, say), it changes as the request finishes, without reopening the
conversation. If it changes only after a reload, check step 5's route.

### Check 3: a revived agent fills its gap

This is hard to see by hand. Rows are missed only when a new agent process
saves them before the presence diff revives the subscription, and stopping an
agent by hand rarely produces that. Rely on the end-to-end revival test from
step 9. If you do try it by hand (restart the node hosting an agent during a
long turn), look for the reload rather than for missing rows: the transcript
redraws once when the agent comes back.

### Check 4: read the inventory back

Re-run the Prerequisites searches. The `order_by` search now finds only the
`transcript_order/2` helper, the one place display rows are ordered; confirm
every display query calls it with `grep -rn "transcript_order" lib/`, and that
any display query outside the context ends its own `order_by` with `m.id`. The
other searches find the new context functions, the insert (or, with step 7, the
request refresh) in the save handler, the
completion handler and its route, the reporting presence diff, and whatever you
changed in step 8.

---

## Recommended approach for generated files

Steps 1 to 6 are template changes. Steps 7 to 9 are yours; no template covers
your UI's own shapes.

**If your generated modules are close to stock,** start from a clean
workspace, re-run `mix sagents.setup` with the same options used originally,
accept the overwrites, and diff your customizations back in. **Then delete the
migration the generator just wrote.** It creates every persistence table from
scratch and fails against an existing database. This release needs no
migration.

**If they have drifted,** apply the steps by hand. They are small.

**Either way, the templates are the authority.** They ship inside the package,
so the exact upstream delta is two commands away:

```
# Use the version you are upgrading from.
mix hex.package fetch sagents 0.21.8 --unpack --output /tmp/sagents-old
diff -u /tmp/sagents-old/priv/templates/sagents.gen.persistence/context.ex.eex \
        deps/sagents/priv/templates/sagents.gen.persistence/context.ex.eex
```

Repeat for `sagents.gen.persistence/display_message.ex.eex`,
`agent_live_helpers.ex.eex` and `agent_subscriber_session.ex.eex`.

**Either way, do step 8.** It finds code of your own that relied on the reload,
which no template reaches.
