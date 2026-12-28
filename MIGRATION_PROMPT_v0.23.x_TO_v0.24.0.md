# Migration Guide: v0.23.x → v0.24.0

In v0.24.0, subscribing to an agent, unsubscribing, and changing a
subscription's tag take effect during a running turn. The fix is in the library,
so you get it with the dependency bump.

**Two changes to your code are recommended**, and two places are worth checking.
They are in code your app owns, so the bump does not touch them. Your copies may
differ from what the generator first wrote, so every step starts by finding your
code as it is today.

- **[Drop another agent's late events](#1-drop-another-agents-late-events)** in
  each LiveView that shows one conversation at a time.
- **[Check your streaming tool calls](#2-check-that-streaming-tool-calls-can-lack-a-name)**
  for code that assumes a tool call always has a name.
- **[Check what stops your agents](#3-check-every-place-that-stops-an-agent)**:
  stopping an agent now ends a long turn instead of leaving it running.
- **[End the agent when a conversation is deleted](#4-end-the-agent-when-a-conversation-is-deleted)**,
  with a new `end_conversation_session/1` in your coordinator.
- **[Update the generated module docs](#5-update-the-generated-module-docs)**, so
  the next person to read them gets the same advice.

There is no database migration and no function signature change. Your app may
need a newer `langchain` (see [Prerequisites](#prerequisites)). The compiler will
not point at any of this: an app that skips every step still compiles.

## What changed and why

An `AgentServer` runs each turn in a separate task, which sends most of the
turn's events itself. It now sends them to whoever is subscribed at that moment,
not to whoever was subscribed when the turn began.

| Situation | v0.23.x | v0.24.0 |
| --- | --- | --- |
| A page is reloaded during a turn | Shows `:running`, then nothing until the turn ends | Receives the rest of the turn live |
| A LiveView moves to another conversation during a turn | Keeps receiving the old turn's events | Stops receiving them, apart from any already sent |
| `AgentServer.stop/1` or `Session.stop/2`, when the turn outlasts the 25 second wait | The turn keeps running with no server | The turn and its sub-agents are ended |
| Starting an agent again after `AgentServer.stop/1` or `Session.stop/2` | Always fails with `:timeout_waiting_for_agent` | Works |
| A Horde node leaves after one of its agents was stopped | The stopped agent can start again on another node | It stays stopped |
| Messages a turn finishes during that wait, when it does not finish in time | Missing from the saved state | Saved |
| Saving an agent's state raises an error as a turn ends | The agent hangs for 25 seconds before it restarts | It restarts at once |

The second row is why step 1 is still needed. Events that were sent just before
the unsubscribe can already be in the LiveView's mailbox, and the library cannot
take them back. Only your code can ignore them.

---

## Prerequisites

1. Start from a clean, committed workspace. If it has uncommitted work, do not
   stash, commit or discard it yourself. Tell the user, and leave your changes
   unstaged so they can be told apart.
2. **Coming from a release before v0.23?** Read the guides in between as well.
   This one covers only what is new in v0.24.0.
3. Update the dependencies in `mix.exs`:
   - `sagents` to `~> 0.24.0`. If the project already points it at a git branch
     or a local path, leave that as it is.
   - `langchain` to `~> 0.18.0`, if your app lists it with an older requirement.
     Sagents has needed 0.18 since v0.23.2, and `~> 0.17.0` does not allow it.

   Then run `mix deps.get`. If it reports that version solving failed, the
   message names the requirement to raise. Look at the `mix.lock` diff
   afterwards: resolving can also upgrade packages you did not mention, and the
   user should know which.
4. Run `mix compile` and `mix test` **before changing any code**, so a failure
   caused by the dependency update is not mistaken for one caused by these steps.
5. Find the code this guide is about:

   ```
   grep -rn "{:agent," lib/
   grep -rn "subscribe_to_agent\|AgentServer.subscribe\|@subscribe_opts" lib/
   grep -rn "agent_id:\|:agent_id" lib/
   grep -rn "ensure_agent_session_running" lib/
   grep -rn "tool_calls" lib/
   grep -rn "stop_conversation_session\|Session\.stop\|AgentServer\.stop\|AgentSupervisor\.stop\|stop_agent" lib/
   grep -rn "delete_conversation\|archive_conversation\|delete_project\|archive_project" lib/
   ```

   The first search is wider than `handle_info` on purpose: a test harness or a
   worker can read agent events in a plain `receive`. In the last one, replace
   `project` with whatever owns conversations in your app.

   If `sagents` is a path dependency, `deps/sagents` can still hold the last
   release you fetched. Read the library, its docs and its templates at the path.

6. **Check that your events are tagged.** Step 1 needs events shaped
   `{:agent, agent_id, event}`. The generated code has asked for them, with
   `tagged: true`, since v0.15.0. If your clauses match `{:agent, event}`
   instead, first move to tagged events with
   [MIGRATION_PROMPT_v0.14.x_TO_v0.15.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.14.x_TO_v0.15.0.md).
   Every path that subscribes must agree, or the event shape changes partway
   through a conversation. If rewriting every clause is too much, step 1 has a
   single clause that needs only the subscriptions to change.

---

## Migration Steps

### 1. Drop another agent's late events

Do this for each LiveView that shows **one** conversation at a time. Add this
clause **above every other** `{:agent, _, _}` clause:

```elixir
# An event of an agent this page no longer shows. A few can already be in the
# mailbox when the page unsubscribes. Clauses match in order, so this one stays
# above every other `{:agent, _, _}` clause.
@impl true
def handle_info({:agent, agent_id, _event}, %{assigns: %{agent_id: current}} = socket)
    when agent_id != current do
  {:noreply, socket}
end
```

Check these before adding it:

- **`:agent_id` is assigned wherever the page subscribes.** The generated
  `load_conversation/3` and `enter_conversation/3` do this. If the assign exists
  but is `nil` or out of date while the page is subscribed, this clause drops
  every event, and the page looks frozen with no error. Follow each path that
  subscribes, including those that create a conversation or start an agent, and
  confirm it assigns `:agent_id` in the same callback. The generated
  `Coordinator.ensure_agent_session_running/2` returns `:agent_id` among its
  changes, so `assign(socket, changes)` is enough there.
- **The tag is the agent id.** That is what `tagged: true` gives you. If you
  subscribe with your own `tag: value`, compare against the assign that holds
  that value.
- **The app does not already do this.** If your handlers compare the agent id
  some other way, keep one check, not two. Do not remove a working check because
  of this release: it is still needed for events already in the mailbox.
- **No clause exists to receive other agents' events on purpose.** For example,
  a page may subscribe to a second agent, or update a conversation list from
  another conversation's events. This clause would silence those. Put the more
  specific clause above it.
- **None of your own events is news about something wider than the conversation.**
  Look for what your tools and middleware send with
  `AgentServer.publish_event_from/2`. An event such as `{:project_updated, id}` is
  still true after the user opens another conversation, and dropping it leaves
  the page out of date with no error. Put its clause above this one too.

**If your clauses match `{:agent, event}`** and you do not want to rewrite them,
one clause above them can check the id and pass the event on in the old shape.
It replaces the clause above, and any wider events are named in its condition:

```elixir
@impl true
def handle_info({:agent, agent_id, event}, socket) when is_binary(agent_id) do
  if agent_id == socket.assigns[:agent_id] or match?({:project_updated, _id}, event),
    do: handle_info({:agent, event}, socket),
    else: {:noreply, socket}
end
```

Every subscription still has to ask for `tagged: true`. One that does not goes
straight to the old clauses, unchecked.

**Do not add it to a process that shows several agents at once**, such as a
split view or a dashboard. Route on the id in `{:agent, agent_id, event}`
instead, and ignore ids that are not on screen.

A GenServer that follows one agent at a time needs the same check against its own
state.

### 2. Check that streaming tool calls can lack a name

A page that joins partway through a message receives only the deltas that remain.
So while a message is streaming:

- its text can begin mid-sentence, and
- a tool call in the merged delta can have a `nil` `name`, because the name was
  sent before the page joined.

The complete message replaces both when it arrives, so nothing needs to be
repaired. The code only has to not crash. Find where your components render the
tool calls of `streaming_delta`, and skip those with no name yet:

```elixir
delta.tool_calls
|> List.wrap()
|> Enum.filter(& &1.name)
|> Enum.map(fn tool_call -> ... end)
```

Check anything else that reads `name` from a streaming tool call, such as
`String` functions, `LangChain.Utils.humanize_tool_name/1`, or a `case` with no
fallback. Code that reads saved messages is not affected.

If nothing in your app renders streaming tool calls, there is nothing to do.

### 3. Check every place that stops an agent

`AgentServer.stop/1`, `Sagents.Session.stop/2` and the generated
`stop_conversation_session/1` wait up to 25 seconds for a running turn. That wait
is not new. What is new is that a turn still running afterwards is **ended**,
along with its sub-agents.

The generated `stop_conversation_session/1` only wraps `Session.stop/2`, so look
for what calls it. Many apps have no caller and let agents stop by themselves. In
that case there is nothing to change here.

Look at each caller you found and decide which it wants:

| The caller wants | Do this |
| --- | --- |
| To let the turn finish if it can, then stop | Nothing |
| To delete the conversation | Use `end_conversation_session/1` from [step 4](#4-end-the-agent-when-a-conversation-is-deleted) |
| To stop at once for another reason, such as closing a finished task | Use `end_conversation_session/1` as well |
| The turn to finish however long it takes | Do not stop the agent during a turn. It stops by itself after its inactivity timeout, which never interrupts a turn |

A caller inside a LiveView nearly always wants the turn ended. The wait happens in
the LiveView's own process, so the page answers no clicks for up to 25 seconds.

`end_conversation_session/1` calls `Sagents.AgentServer.cancel/1` first, and that
is a user-visible cancellation: it changes the status to `:cancelled` and can add
a "cancelled" row to the transcript. Do not use it in a caller that does not want
that.

If your app stops agents and relied on the turn carrying on, tell the user rather
than choosing for them.

### 4. End the agent when a conversation is deleted

Deleting a conversation does not stop its agent. A turn that is running carries
on calling the model, running tools and trying to save messages for a
conversation that is gone. This is not new in v0.24.0, but the generated
coordinator now has a function for it.

**Add the function to your coordinator**, after `stop_conversation_session/1`:

```elixir
@doc """
End a conversation's agent for good, including a turn that is running.

For a conversation that is about to be deleted. The turn is cancelled first,
so this does not wait for it to finish the way `stop_conversation_session/1`
does. The agent's whole process tree is then stopped, on whichever node it
runs.

Call it before deleting the conversation. The agent saves its state as it
stops, and that needs the conversation's row. Check that the user may delete
the conversation before calling this: it does no authorization.

Returns `:ok` when no agent is left running, which includes when none was.
"""
def end_conversation_session(conversation_id) do
  agent_id = conversation_agent_id(conversation_id)

  # An error here means there is no turn to cancel, or the agent did not
  # answer. Stopping it covers both.
  _result = Sagents.AgentServer.cancel(agent_id)

  case Sagents.AgentsDynamicSupervisor.stop_agent(agent_id) do
    :ok -> :ok
    {:error, :not_found} -> :ok
    {:error, _reason} = error -> error
  end
end
```

If you already wrote a function like this, compare the two and keep one. A
function that cancels and then calls `stop_conversation_session/1` also works in
v0.24.0, so replacing it is optional.

**Skip this step if one agent serves several conversations**, that is, if you
customized `conversation_agent_id/1` to return, for example, one agent per user.
Ending the agent would then end work in the user's other conversations. Tell the
user instead.

**Call it wherever a user deletes a conversation.** Find those places with the
last search from the Prerequisites. If your app never deletes conversations, add
the function and move on.

**A soft delete counts.** If your app archives the row instead of removing it,
nothing fails when the agent carries on, so nothing shows the problem: the turn
goes on spending tokens and changing the user's data, unseen. Check admin pages
as well as user-facing ones.

Keep this order:

1. Load the conversation through your scoped context function, so a user cannot
   end the agent of a conversation that is not theirs.
2. End the agent.
3. Delete the conversation, only if ending the agent returned `:ok`.

```elixir
# The agent stops first. One left running would carry on calling the model
# and saving messages for a conversation that no longer exists.
_conversation = Conversations.get_conversation!(scope, conversation_id)

with {:stop_agent, :ok} <-
       {:stop_agent, Coordinator.end_conversation_session(conversation_id)},
     {:ok, _deleted} <- Conversations.delete_conversation(scope, conversation_id) do
  # your existing success handling
else
  {:stop_agent, {:error, reason}} ->
    {:noreply,
     AgentLiveHelpers.flash_session_error(socket, reason,
       log_label: "failed to stop agent before deleting its conversation",
       user_message: "The conversation could not be deleted. Please try again."
     )}

  {:error, reason} ->
    # your existing failure handling
end
```

If the function that deletes also does the authorization, and only then tells you
which conversations it retired, end the agents after it. That is safe for a soft
delete, because the rows are still there for the agent's last save. For a hard
delete, split the check from the delete.

Keep your own success and failure handling, and any `rescue` for a conversation
that is not found. Deleting during a turn can take about 2 seconds, because
`cancel/1` gives the turn that long to wrap up.

Bulk deletes, such as a cleanup job or deleting a user's account, need the same
call for each conversation. So does deleting whatever owns conversations, such as
a project: its code never mentions them, because a database cascade removes them.
Where there is code that starts the delete, end the agents there first, including
those of archived conversations.

Start from the agents that are running, not from the project's conversations. The
conversations can go back years, and nearly all of them have no agent:

```elixir
# Coordinator
def end_project_sessions(project_id) do
  with {:ok, running_ids} <- running_conversation_ids() do
    running_ids
    |> Conversations.filter_project_conversation_ids(project_id)
    |> Enum.reduce_while(:ok, fn conversation_id, :ok ->
      case end_conversation_session(conversation_id) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end

# The inverse of `conversation_agent_id/1`. `list_running_agents/0` raises on a
# node that is shutting down, because a short list would read as a real answer.
defp running_conversation_ids do
  ids =
    for "conversation-" <> id <- Sagents.AgentServer.list_running_agents(),
        {:ok, conversation_id} <- [Ecto.UUID.cast(id)],
        do: conversation_id

  {:ok, ids}
rescue
  Sagents.RegistryUnavailableError -> {:error, :registry_unavailable}
end

# Conversations context
def filter_project_conversation_ids(conversation_ids, project_id) do
  Conversation
  |> where([c], c.id in ^conversation_ids and c.project_id == ^project_id)
  |> select([c], c.id)
  |> Repo.all()
end
```

This assumes the generated `"conversation-<id>"` agent ids and UUID primary keys.
With integer ids, use `Integer.parse/1` in place of the cast. If you customized
`conversation_agent_id/1`, change the pattern to match it.

**For deleting a user's account,** the templates have this ready made since
v0.24.1. Copy `end_all_conversation_sessions/1` and `running_conversation_ids/0`
from `priv/templates/coordinator.ex.eex`, and `filter_conversation_ids/2` from
`priv/templates/sagents.gen.persistence/context.ex.eex`. Pass the scope of the
account being deleted, not that of an admin deleting it. Skip this if your app
does not delete accounts.

Tell the user about any delete with no code to add this to.

### 5. Update the generated module docs

These are documentation only, but they are what people and coding agents read
when they add a clause later. Skip any passage your copy does not have. Copies
generated by different releases differ here.

Look for your own comments and docs on the subject too. Any that say a turn keeps
sending to whoever was subscribed when it began, or that a page joining mid-turn
sees nothing until the next one, were right for v0.23.x and are wrong now.

**`AgentLiveHelpers`, `## Subscription model`, item 2.** Replace the sentence
that begins "Events carry the agent id" and add the clause as the first example:

```
     Events carry the agent id. The first clause drops those of an agent the
     socket no longer shows, because a few can already be in the mailbox when it
     unsubscribes. Keep it above every other `{:agent, _, _}` clause:

         def handle_info({:agent, agent_id, _event}, %{assigns: %{agent_id: current}} = socket)
             when agent_id != current do
           {:noreply, socket}
         end
```

**`AgentLiveHelpers`, `## One conversation at a time`.** The sentence saying that
the event envelope "does not yet name its source agent" is wrong. Replace it:

```
Every event names its source agent, so such a host routes on the id in
`{:agent, agent_id, event}` instead of dropping the events of all agents but one.
```

**`Coordinator.stop_conversation_session/1`.** Add this before the paragraph that
begins "Returns":

```
  Stopping during a turn waits up to 25 seconds for the turn to finish and saves
  what it finished by then. A turn that takes longer is ended, along with its
  sub-agents. To end the turn without the wait, use
  `end_conversation_session/1`.

  The conversation can start an agent again as soon as this returns.
```

### 6. Add tests

**Late events (step 1).** Send the LiveView an event from an agent it does not
show, then one from the agent it does. The second half matters: it proves that the event would have
appeared, and that the new clause does not drop everything.

```elixir
test "events of an agent the page does not show are dropped", %{conn: conn} do
  user = user_fixture()
  scope = user_scope_fixture(user)
  shown = conversation_fixture(%{scope: scope})
  other = conversation_fixture(%{scope: scope})

  {:ok, view, _html} =
    conn |> log_in_user(user) |> live(~p"/chat?conversation_id=#{shown.id}")

  send(view.pid, text_event(other.id, "Late text"))
  refute render(view) =~ "Late text"

  send(view.pid, text_event(shown.id, "Current text"))
  assert render(view) =~ "Current text"
end

defp text_event(conversation_id, text) do
  delta =
    LangChain.MessageDelta.new!(%{role: :assistant, content: text, status: :incomplete})

  {:agent, Coordinator.conversation_agent_id(conversation_id), {:llm_deltas, [delta]}}
end
```

Substitute your own fixtures, route and coordinator. Use streaming text, as
here. A `:display_message_saved` event can pass without the clause, because some
apps answer it by reading their own conversation's rows again.

If your page already had a check of its own, it probably has a test as well. Run
Check 1 below against that test before writing another.

**Joining partway (step 2).** Merge deltas whose tool call has only an `index` and
`arguments`, render your streaming component with the result, and assert that no
tool call is drawn.

**Starting again after a stop (step 3),** if anything in your app calls
`stop_conversation_session/1`. Start a session, stop it, and start it again
straight away: the second start returns `{:ok, session}` with a different `pid`.
Test this with `stop_conversation_session/1` itself. A test that uses
`end_conversation_session/1` also passes on v0.23.x, so it does not show that the
upgrade took effect.

**Deleting (step 4),** with the model call stubbed so that it blocks:

- Deleting a conversation during a turn ends its agent. Monitor both the
  supervisor and the process that made the model call, and assert that both go
  down.
- The conversation can start an agent again afterwards. This matters most for a
  soft delete that can be undone.
- Deleting one conversation leaves the agent of another running.
- A user cannot end the agent of a conversation that is not theirs.
- If the agent cannot be ended, nothing is deleted. Stub `stop_agent/1` to return
  `{:error, :registry_unavailable}`. For a delete that starts from the running
  agents, stub `AgentServer.list_running_agents/0` to raise
  `Sagents.RegistryUnavailableError` as well.

The agent does not have to come from your factory. A bare one, started under the
conversation's agent id and with no persistence, is enough, and it makes no
queries that could disturb the test's database connection:

```elixir
# With Mimic in global mode, because the turn and the LiveView make these calls
# in their own processes.
stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
  ref = Process.monitor(test_pid)
  send(test_pid, {:model_called, self()})

  receive do
    {:DOWN, ^ref, :process, _pid, _reason} -> {:ok, [Message.new_assistant!("done")]}
  end
end)

agent_id = Coordinator.conversation_agent_id(conversation.id)

{:ok, agent} =
  Sagents.Agent.new(
    %{
      agent_id: agent_id,
      model: ChatAnthropic.new!(%{model: "any", api_key: "unused"}),
      base_system_prompt: "Answer briefly.",
      middleware: [],
      tools: []
    },
    replace_default_middleware: true
  )

{:ok, supervisor} =
  Sagents.AgentsDynamicSupervisor.start_agent_sync(agent_id: agent_id, agent: agent)

on_exit(fn -> Coordinator.end_conversation_session(conversation.id) end)

:ok = Sagents.AgentServer.add_message(agent_id, Message.new_user!("hi"))
assert_receive {:model_called, turn}, 2_000
refs = {Process.monitor(supervisor), Process.monitor(turn)}
```

If you use your real factory instead, let any turn a test left running finish
before the test ends, then end the agent. Tests that share one Ecto sandbox
connection can lose it if a turn is killed during a query, and the errors that
follow look unrelated.

Existing tests that stub `AgentServer.stop/1` or `Session.stop/2` for a caller you
moved to `end_conversation_session/1` have to stub
`AgentsDynamicSupervisor.stop_agent/1` instead.

---

## Optional: your own event producers

Skip this unless your app has its own GenServer that uses `Sagents.Publisher`:

```
grep -rn "Sagents.Publisher\|Publisher.State.new" lib/
```

If such a producer broadcasts from another process, such as a task it starts, it
has the problem this release fixes in `AgentServer`. Create its state with
`shared: true`, from the producer's own `init/1`:

```elixir
Sagents.Publisher.State.new([:main], shared: true)
```

A producer that sends all of its own events needs no change. See "Why Subscribers
Are Kept in an ETS Table" in `deps/sagents/docs/subscriptions_and_presence.md`.

---

## Verifying the migration

### Check 1: the clause does its job

`mix test` passes. Then remove the clause from step 1 for a moment and run the
new test: it must fail. Put the clause back. If the test passes either way, it is
not testing the clause.

### Check 2: the clause comes first

```
grep -n "handle_info({:agent" lib/my_app_web/live/chat_live.ex
```

The clause from step 1 is the first line listed, apart from any you placed above
it on purpose.

### Check 3: in a browser

This uses a real model, so ask the user before running it, or give them the steps.

1. Ask for something with a long answer. The text streams as before. If nothing
   appears, `:agent_id` is not assigned where the page subscribes (step 1).
2. Reload the page while the answer is streaming. The rest of it arrives live,
   and the complete message replaces it at the end.
3. Ask again, and open another conversation while the answer is streaming. None
   of the first answer appears in the second conversation.
4. Create a new conversation and send its first message. The answer streams.

### When you finish

Report to the user:

- which LiveViews got the clause, and which did not and why
- what you found in step 2
- each caller from step 3, and whether you changed it
- each place that deletes conversations, and whether it now ends the agent
- anything in this guide that did not match the code

---

## Recommended approach for generated files

Apply these steps by hand. Do not re-run the generators for this release: the
only template changes are a few functions (step 4) and documentation (step 5). The
clause in step 1 and the call in step 4 go in your LiveView, which no generator
writes.

The templates are the authority for steps 4 and 5. To see exactly what changed:

```
# Use the version you are upgrading from.
mix hex.package fetch sagents 0.23.4 --unpack --output /tmp/sagents-old
diff -ru /tmp/sagents-old/priv/templates deps/sagents/priv/templates
```

If `sagents` is a path dependency, use that path in place of `deps/sagents`.
