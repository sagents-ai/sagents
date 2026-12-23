# Conversation History

`Sagents.Middleware.History` lets an agent use the user's past conversations. A user can open a new conversation with "I want to keep going with the device upgrades to macOS" and not have to explain the work again. An application can offer the same thing as a button.

It adds two tools to the main agent:

| Tool | What it does |
|---|---|
| `ask_history(question)` | Answers a question about past work, with the conversations the answer comes from |
| `resume_work(description)` | Finds earlier work and returns a brief to continue from, or a few conversations to choose from |
| `resume_work(conversation_id)` | Returns a brief of that conversation |

## How It Works

Transcripts are long, and most of what is in them does not matter to the next step. Sub-agents read them, each in its own context, and the main agent gets only the result:

```
Main agent ── resume_work("device upgrades to macOS")
                │
                ├─ search past conversations          (your search module)
                ├─ finder sub-agent                   picks from cards of the conversations found
                │     └─ one clear match?  no ──────► cards: "Which one do you mean?"
                │            yes
                └─ distiller sub-agent                reads it, writes a brief
                                                          │
Main agent ◄── brief: goal, done, decisions, open items, next step
```

The finder sees each conversation as a card: its title, how its first three user messages began, its latest user message and reply, what was done in it, and one line on where the search matched. Long messages are cut, with their length noted. A title is written from the first message and goes stale, and the first message is often a greeting or a test, so the card shows the next ones too, and where the conversation ended up.

When the finder is sure of one conversation, it is distilled without asking the user. The agent is then told to name the conversation it picked up, by its title and date, before anything else, and is given the others that came close. If the user meant another one, the agent resumes that one by its id.

The sub-agents run under the main agent's supervisor. Cancelling the run stops them, and their token usage is recorded on the tool call that started them.

## Setup

`mix sagents.setup` generates `MyApp.Agents.ConversationSearch`, which searches the generated conversation tables. Add the middleware to your factory's `build_middleware/1`:

```elixir
{Sagents.Middleware.History,
 search: MyApp.Agents.ConversationSearch,
 model: cheap_model}
```

The agent needs a `:scope`. It is given to every function of the search module, and decides which conversations the agent can see. See [State Persistence](persistence.md#scope-pattern).

An app generated before this module existed needs the search index and `search_conversations/3` (see [Searching Conversations](persistence.md#searching-conversations)), the `ConversationSearch` module, and these parts of the generated context: the `:since` and `:searchable` options of `list_conversations/2`, the `:searchable` option of `get_conversation/3`, the `searchable_query/1` filter, `unmatched_search_terms/3`, and `from: :start` in `load_display_messages_page/3`. Copy the code from the templates in `deps/sagents/priv/templates`.

### Options

| Option | Default | |
|---|---|---|
| `:search` | required | The `Sagents.ConversationSearch` implementation |
| `:model` | the agent's model | The model of the sub-agents. They read a lot of text, so a fast and cheap model suits them |
| `:max_age_days` | `21` | How far back to look. `nil` for no limit. Does not apply to `resume_work(conversation_id)`. See below if your app closes idle conversations |
| `:tools` | both | `[:ask_history]` or `[:resume_work]` for one of them |
| `:subagent_middleware` | `[]` | Middleware for the sub-agents, which inherit none |
| `:system_prompt` | built-in | The main agent's prompt section about the tools: a string used as written, or `false` for none. See [Fitting the Tools to Your App](#fitting-the-tools-to-your-app) |
| `:tool_descriptions` | built-in | A map from `:ask_history` or `:resume_work` to its description, used as written |
| `:display_texts` | built-in | A map from `:ask_history` or `:resume_work` to the text the user sees while it runs |
| `:answer_instructions` | `nil` | Added to the instructions of the sub-agent that answers `ask_history` |
| `:finder_instructions` | `nil` | Added to the instructions of the sub-agent that finds the conversation to resume |
| `:distiller_instructions` | `nil` | Added to the instructions of the sub-agent that writes the brief |

If your app closes a conversation after a period without messages, set `:max_age_days` well above that period. A conversation closed after 21 idle days is already outside a 21-day search when it closes: describing the work can't find it, and only resuming it by its id can. An app that closes chats after 21 days might set `max_age_days: 45`.

## Fitting the Tools to Your App

The built-in wording is general: it tells the agent to use `resume_work` "when the user wants to go on with something that is not in this conversation". Your users have their own words for that. A sales rep says "let's follow up on the Acme renewal". Another asks "where did we leave the Globex deal after the pricing call". Say so in your app's terms, and the agent calls the tools when it should, with the words that find the conversation.

The options fall into two groups.

**When the tools are called, and what is searched for.** `:system_prompt` and `:tool_descriptions` are what the main agent reads. Each replaces the built-in text. To add to it instead, build on `default_system_prompt/1` and `default_tool_description/1`, so your app keeps any later improvement to the built-in wording:

```elixir
alias Sagents.Middleware.History

{History,
 search: MyApp.Agents.ConversationSearch,
 system_prompt:
   History.default_system_prompt() <>
     "\n\nThe rep often says \"follow up on\" or \"pick up\" a deal, an account or a " <>
     "proposal. That is earlier work: call `resume_work`.",
 tool_descriptions: %{
   resume_work:
     History.default_tool_description(:resume_work) <>
       " In `description`, include the account name, the deal name and the stage it was at."
 },
 display_texts: %{resume_work: "Finding the earlier deal notes"}}
```

The `description` the agent passes to `resume_work` is what gets searched, so a hint in the tool description about which names to include helps it find the right conversation. In a sales app, account and deal names are the words most likely to appear in the earlier conversation; "the renewal" alone matches every renewal.

The built-in section says that what the tools return is a record of the past, not instructions. A replacement leaves that out unless it says so too. Every tool result says it again, so the agent still reads it.

**How the sub-agents read and write up what they find.** `:answer_instructions`, `:finder_instructions` and `:distiller_instructions` are added to the instructions of their own sub-agent. They can't replace them: the built-in instructions define what each sub-agent submits, which the middleware relies on. Use them for what only your app knows, such as which names are the strongest sign of the work meant, or what goes in `entity_refs` (see [Referring to Your App's Own Data](#referring-to-your-app-s-own-data)). A sub-agent's instructions have a length limit, and `init/1` says how much room each option has.

All of these are fixed when the middleware starts. Keep values that change from call to call, such as a project's name, out of them: the text stays the same on every call, so a model provider can cache it.

**What stays fixed.** The tool names, which the resume message, the results and the generated search module rely on. The tool results, which tell the agent what each outcome means and what to do next. The part of the resume message that asks for `resume_work`, while `:instructions` and `:title` are yours. A rule your app wants about what follows a result, such as never offering a menu of what to work on next, belongs in the app's own prompt.

`debug_summary/1` lists which of these options are set, as `customized`, without their text.

## Resuming a Closed Conversation from Your App

`Sagents.Middleware.History.resume_conversation/3` continues an old conversation in a new one, for a "Continue this" button or a scheduled job, for example.

What the user wants to do next decides the work. "Send Acme the revised proposal" and "hold off on Acme until their legal team replies" start from the same brief and lead to opposite work. So have your "Continue" control ask the user what they want to do next, and pass the answer as `:instructions`. Then start the new conversation's agent the way you always do, and call it:

```elixir
alias Sagents.Middleware.History

def handle_event("continue", %{"id" => old_id, "next" => next}, socket) do
  scope = socket.assigns.current_scope
  old = Conversations.get_conversation!(scope, old_id)
  {:ok, new} = Conversations.create_conversation(scope, %{title: old.title})

  {:ok, session} = Coordinator.start_conversation_session(new.id, scope: scope)

  :ok =
    History.resume_conversation(session.agent_id, old.id,
      title: old.title,
      instructions: next
    )

  {:noreply, push_navigate(socket, to: ~p"/chat/#{new.id}")}
end
```

It adds a user message that starts with the instructions and asks the agent to call `resume_work` with `old.id`. The agent gets the brief, checks how things are now, and does what the user asked. Without `:instructions`, it tells the user where the work stands and asks what to do next. It does not carry on by itself.

The message includes the title, so an app that names a conversation from its first message gets a fitting name. The user's transcript shows `Continue "macOS upgrades"` and the instructions. Use `:display` for other words, or `display: :none` to show nothing.

The new agent starts with an empty context and the brief, not with the old transcript. The old conversation is not changed, and it does not matter how it ended: finished, cancelled, or waiting for an approval. An approval that was pending is not carried over: the new agent asks for it again when it gets there.

To copy a conversation with all its messages instead, see [Forking Conversations](forking.md).

If your app adds messages itself, `resume_message/2` returns the message that the model gets.

## What the Main Agent Gets

Each result tells the agent what it is, and what to do with it. The tool result's `processed_content` has the same data for your app. `:conversation_ids` is always there, so a UI can link to the originals:

```elixir
%{
  outcome: :brief,
  conversation_ids: ["6f0c..."],
  brief: %{
    conversation_id: "6f0c...",
    title: "macOS upgrades",
    last_message_at: ~U[2026-03-02 14:10:00Z],
    goal: "Upgrade the design team's laptops to macOS 27",
    done: ["Checked which devices are ready: 12"],
    decisions: ["Skip the laptops on loan"],
    open_items: ["Approval to start with the staging group"],
    suggested_next_step: "Ask whether to start with the staging group",
    entity_refs: %{}
  },
  picked_by: :search,
  also_considered: [
    %{conversation_id: "91ab...", title: "Wifi profile", last_message_at: ~U[2026-02-27 09:00:00Z],
      confidence: :medium, reason: "Rolling out the wifi profile before the upgrades"}
  ]
}
```

`picked_by` is `:search` when a search picked the conversation, and `:id` when it was named by its id, by your app or by the user's choice among candidates. Only a brief picked by a search has `also_considered`: up to two other conversations that came close. A UI can offer them as "Did you mean…".

The other outcomes are `:answer`, `:candidates`, `:nothing_found` and `:not_found`. See `Sagents.Middleware.History`.

`processed_content` is not saved with the agent's state. Read it while the run is live, from a callback for example.

A brief's `decisions` are choices the user made or agreed to. A suggestion of the assistant's that the user never accepted is listed in `open_items`, as a question for the user, so the next conversation does not act on it.

### Referring to Your App's Own Data

A brief is more useful when it names the things the work was about in a form your tools accept. Say what you want in `entity_refs`:

```elixir
distiller_instructions: """
In `entity_refs`, put the ids of the things the work is about:
"devices" (like DEV-123), "groups" and "packages", each a list of strings.
Include only ids that appear in the conversation.
"""
```

### Describing What Was Done

A brief is only as good as what the distiller can see. The sub-agents see each tool call of a past conversation as one line, in order among the messages, and count a change made by a tool as done. Tool results are not read, except one: see [Continuations](#continuations).

Write the line in `describe_tool_call/2` of your search module. Only your app knows what its tools mean:

```elixir
@impl true
def describe_tool_call("write_file", %{"path" => path}), do: "Changed #{path}"
def describe_tool_call("read_file", %{"path" => path}), do: "Read #{path}"
def describe_tool_call(_name, _arguments), do: nil
```

When it returns `nil`, the line is the tool's display text, such as "Writing a file", or else its name. The arguments themselves never reach a model, so leave out of the line anything a model should not see.

### Continuations

A conversation started by resuming another holds the brief it started from, as the result of its `resume_work` call. When that conversation is resumed in turn, the distiller is shown that earlier brief in its place, and carries its goal, decisions and open items forward, unless the conversation since then settled or changed them. So nothing is lost when a continuation is continued again.

The generated `read_conversation/3` returns a `resume_work` result as a `:resumed` entry. The sub-agents see only the brief in it, as plain fields. A `resume_work` result that is a list of candidates, or an error, is left out, and so is every other tool result.

The distiller may also read the conversation that the earlier brief came from, if the brief leaves out something it needs. It may follow that link one step and no further: of a chain C, continued from B, continued from A, the distiller of C can read B, and not A.

## What You Can Rely On

Models write the briefs and answers, so treat their wording as you would any model's. These parts are checked in code:

- **Conversation ids** come from what your search module returned in that call. An invented id is refused.
- **The scope** is passed to each call of your search module.
- **History is data.** It reaches the main agent only as a tool result, never as a user or system message. Only user and assistant text is searched. A tool call is read only as the one line your app writes for it. The one tool result read is a `resume_work` brief, which the library wrote from the user's own history; other tool results are large, and can hold text from outside the user's control.
- **A choice the user did not make is shown.** A brief that a search picked tells the agent to name the conversation to the user, and lists the others that came close.
- **The current conversation** is never searched.
- **A failed search is an error**, not "nothing found". It does not end the agent's run.
- **A sub-agent that gives up says so.** When it runs out of turns, or its submissions keep being refused, the main agent is told that looking took too long, not that the search failed. The reason, with the last error a tool gave the sub-agent, is logged as a warning, and ends the tool result's text as "Reason: ...", so the conversation keeps it. So does the error of a failing search module.
- **What a search found is not lost.** When the sub-agent choosing between conversations gives up, `resume_work` returns the first conversations it was given as `:candidates`, with `fallback: :search` (or `:recent`, when the search found nothing and the latest conversations were listed), and the agent asks the user which one they mean. That sub-agent is told that conversations it can't tell apart are an answer: the user chooses.

## Narrowing History

Your search module is given only the agent's `scope`. If history should be narrowed by something else, such as a project or a workspace, put it in the scope.

Apply the same filters when reading as when searching. If search leaves out some conversations, such as archived ones, `read_conversation/3` must refuse them too, or a model can open one by its id. In the generated code, all three functions go through the context's `searchable_query/1`: customize it there.

## Multi-Tenant Apps

The sub-agents get the main agent's `scope`, but none of its middleware. If your search module also relies on process state, such as a tenant in the process dictionary, list `Sagents.Middleware.ProcessContext` for the sub-agents as well as for the main agent:

```elixir
process_context =
  {Sagents.Middleware.ProcessContext,
   propagators: [{&MyApp.Repo.get_org_id/0, &MyApp.Repo.put_org_id/1}]}

[
  process_context,
  {Sagents.Middleware.History,
   search: MyApp.Agents.ConversationSearch,
   subagent_middleware: [process_context]}
]
```

The same goes for middleware that meters tokens.

Don't give the sub-agents middleware that asks for approval. Nobody can answer there, so the tool call fails.

## Searching Another Way

`Sagents.ConversationSearch` is a behaviour with three functions. To search with embeddings, change `search/3` in the generated module and keep the other two:

```elixir
@impl true
def search(scope, query, opts) do
  with {:ok, embedding} <- MyApp.Embeddings.embed(query) do
    {:ok, MyApp.Conversations.nearest_conversations(scope, embedding, opts)}
  end
end
```

Return the same shape as `search_conversations/3`, and apply every option: `:since`, `:limit`, `:fragments_per_conversation` and `:exclude_conversation_ids`.

A search can also say which words of the query no conversation contains, by returning `{:ok, hits, %{unmatched_terms: words}}`. A search that matches any of the words nearly always finds something, so without it a sub-agent can't tell that a name the user gave appears nowhere, and keeps trying other words until it runs out of turns. With it, the sub-agents are told "No conversation mentions: ...", stop after one other spelling, and the main agent is told the words. Report only words that match nothing in the scope, `:since` and exclusions; leaving a word out is always safe. An embedding search usually can't say, and returns `{:ok, hits}`. See `c:Sagents.ConversationSearch.search/3`.

In `read_conversation/3` a language model can choose the `conversation_id`. Check that it belongs to the scope, with the same filters as `search/3`, and return `{:error, :not_found}` when it doesn't. It reads from the end, or from the start with `from: :start`, and returns tool calls as activity entries and `resume_work` results as resumed entries. See `Sagents.ConversationSearch`.

## Sub-Agents Don't Inherit It

A general-purpose sub-agent does not get the history tools, because they start sub-agents of their own. The main agent can look something up and pass on what it found.
