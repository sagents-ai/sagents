# Slash Commands and Skills

A slash command is a named set of instructions for one kind of task. The user types `/release-notes for v2.1`, and the model receives a page of instructions on how your application wants release notes written. The model can also start a command itself when a request matches one. "Skill" is another name for the same thing, and this guide uses "command" for both.

Sagents has no slash command feature, because what a command contains, where it is stored and how it is shown are decisions for your application. It has the parts to build one from. This guide describes a design that works in production, the choices to make along the way, and the mistakes that are easy to make. The code shows the shape of each part. Adapt it rather than copying it.

Useful background: [Middleware Development](middleware.md) and [Tool Context and State](tool_context_and_state.md).

## How the Parts Fit

```mermaid
flowchart TB
    subgraph sources["Where commands come from"]
        APP["Application code"]
        DB[("Database")]
    end

    REG["Registry<br/>which commands can this agent run?"]
    UI["Picker and buttons"]
    MW["SlashCommands middleware"]
    RENDER["Renderer<br/>command + user's words = instructions"]
    LLM["Model"]

    APP --> REG
    DB -.-> REG
    REG -->|"same list"| UI
    REG -->|"same list"| MW
    UI -->|"user sends /command"| MW
    LLM -->|"calls activate_command"| MW
    MW --> RENDER
    RENDER -->|"user-role instructions"| LLM
```

| Part | Job | Who writes it |
|---|---|---|
| Command struct | Plain data: name, description, instructions, what it needs | You |
| Registry | Gathers commands and works out which ones an agent can run | You |
| Renderer | Turns a command and the user's words into one block of text | You |
| Middleware | Expands a typed command, and gives the model a tool to start one | You, on `Sagents.Middleware` |
| UI | Lists commands and sends the chosen one as an ordinary message | You |

The UI and the agent must get their commands from the same function. If they have separate lists, a user will eventually pick a command the agent does not have. The text then reaches the model as an ordinary message starting with a slash, and nothing reports an error.

## The Command

```elixir
defmodule MyApp.Chat.SlashCommand do
  @enforce_keys [:name, :label, :description, :instructions]
  defstruct [
    :name,            # "release-notes", stored without the slash
    :label,           # "Write release notes", for people
    :description,     # one line, read by people and by the model
    :instructions,    # the text the model follows
    :mode,            # an ability set to switch to, if you use them
    requires: [],     # middleware whose tools the instructions use
    featured: false,  # show as a suggestion in an empty chat
    preloaded: false  # tell the model about it, so it can start it
  ]
end
```

- **Store the name without the slash.** The slash is chat syntax. The model's tool and system prompt use the bare name. Accept both forms on lookup.
- **Keep `featured` and `preloaded` separate.** One is about what people discover, the other about what the model knows. Every preloaded command adds a line to the system prompt of every call, so preload only the ones worth it.

## Two Triggers, One Result

A command can start in two ways. Render both with the same function, so a command behaves the same however it was started.

```text
 User types "/release-notes for v2.1"      Model calls activate_command("release-notes", "for v2.1")
                │                                              │
        before_model/2                                   tool function
                │                                              │
                └──────────────► render/2 ◄────────────────────┘
                                    │
                 <command-instructions>
                 Write release notes. First call `list_changes` ...
                 The user's request: for v2.1
                 </command-instructions>
                                    │
                         in a user-role message
```

**The instructions belong in a user-role message.** Models treat user messages as instructions and tool results as data. Instructions returned as an ordinary tool result are followed less reliably.

### Trigger 1: the user types it

The middleware looks at the last message before the model is called and replaces the command line with the instructions.

```mermaid
sequenceDiagram
    participant U as User
    participant S as AgentServer
    participant M as SlashCommands middleware
    participant L as Model

    U->>S: "/release-notes for v2.1"
    S->>S: save what the user typed to the transcript
    S->>M: before_model
    M->>M: find the command, render it, replace the line
    M->>L: instructions + "for v2.1"
    L-->>U: starts the work
```

The transcript shows exactly what the user typed, because the display message is saved before `before_model/2` runs. See [Conversations Architecture](conversations_architecture.md) for the two views.

```elixir
@impl true
def before_model(state, config) do
  with %Message{role: :user} = message <- List.last(state.messages),
       {:ok, command, request, line_index} <- find_command(message, config.commands) do
    block = Renderer.render(command, request)
    {:ok, replace_command_line(state, line_index, block)}
  else
    _no_command -> {:ok, state}
  end
end
```

Details that matter in `find_command` and `replace_command_line`:

- **Check each line, not only the start of the message.** Another middleware may have added a context block above the user's words by the time yours runs.
- **Replace only that line.** The rest of the message, including other content parts such as images, must survive.
- **Match only commands this agent has.** Leave anything else alone. `/etc/hosts` is a legitimate thing to type.
- **Make it safe to run twice.** Skip a message that already holds a rendered block.

`before_model/2` runs once per execution, before the first model call, and not again after each tool result.

> #### Could a message preprocessor do this? {: .info}
>
> `Sagents.MessagePreprocessor` also splits a message into what the user sees and what the model sees, and it can expand simple commands. Middleware is the better home once commands depend on the agent, because it holds the agent's own command list, can change `Sagents.State` (to switch modes, for example), and can also provide the tool for the second trigger.

### Trigger 2: the model starts it

Announce the preloaded commands in `system_prompt/1`, and provide one tool in `tools/1`:

```text
## Available commands

When the request is a strong match for a command below, call `activate_command`
with its name and the user's request in their own words. Do not activate one on
a weak match, or while you are still following another.

- `release-notes`: Write release notes from the merged changes.
- `triage-bug`: Reproduce, classify and assign a bug report.
```

The tool returns a `LangChain.MessageExpansion`. This inserts messages into the conversation just before the next model call in the same run, so the instructions arrive in the right role with no extra turn:

```elixir
def activate(command, request) do
  block = Renderer.render(command, request)

  LangChain.MessageExpansion.expand(
    block,
    [
      Message.new_assistant!("I have the instructions for this request and will follow them."),
      Message.new_user!(block)
    ],
    result_content: "The `#{command.name}` instructions are now part of this conversation."
  )
end
```

- **The assistant message comes first** to keep the instructions in a turn of their own. Some providers merge a user message into the tool result before it.
- **The user message comes last** so that the model answers it. A trailing assistant message is read as the start of the model's own reply.
- **`result_content` is what the tool result says from then on.** State a fact. An instruction such as "begin now" would still be there fifty turns later.

If no commands are preloaded, return `""` and `[]` so the feature costs nothing.

## Matching Commands to Tools

Instructions name tools: "call `list_changes`, then `save_document`". If the agent does not have those tools, the model calls them anyway and fails, or works around them badly. Nothing in the text warns you, so the design has to prevent it. There are two approaches.

### Approach A: offer only what the agent can run

Each command is defined next to the middleware whose tools it uses. An agent offers the command only if that middleware is in its stack.

```mermaid
flowchart LR
    subgraph stack["This agent's stack"]
        R["Releases"]
        D["Documents"]
    end

    C1["/release-notes<br/>needs Releases, Documents"]
    C2["/triage-bug<br/>needs Issues"]

    C1 --> OK["offered"]
    C2 --> NO["hidden: no Issues middleware"]
    R -.-> C1
    D -.-> C1
```

A small behaviour lets a middleware declare its commands:

```elixir
defmodule MyApp.Agents.SlashCommandProvider do
  @callback slash_commands() :: [MyApp.Chat.SlashCommand.t()]
end
```

The registry adds the provider itself to each command's requirements, so a definition cannot forget it, then filters against the stack:

```elixir
def all do
  for provider <- @providers, command <- provider.slash_commands() do
    %{command | requires: Enum.uniq([provider | command.requires])}
  end
end

def available(commands, middleware) do
  present = MapSet.new(middleware, &module_of/1)
  Enum.filter(commands, fn c -> Enum.all?(c.requires, &MapSet.member?(present, &1)) end)
end
```

`module_of/1` should accept a bare module, a `{module, opts}` tuple and a `Sagents.MiddlewareEntry`, so the same function works on a stack you are about to build and on a built agent.

The factory passes the result to the middleware. The UI often needs the list before any agent is running, so expose it as a function on the factory that both call:

```elixir
{MyApp.Middleware.SlashCommands, [commands: slash_commands(config)]}
```

This works well with agents that differ by plan, permission or project settings. The commands follow the stack with no second set of rules.

### Approach B: switch to the mode the command needs

With `Sagents.Middleware.AbilitySetSwitcher`, an agent has several named sets of middleware and only one is active at a time. All commands can be offered, and each names the mode it runs in. Starting the command switches the mode.

```mermaid
stateDiagram-v2
    direction LR
    General: No mode (general tools only)
    Releases: Releases mode
    Issues: Issues mode
    General --> Releases: /release-notes
    General --> Issues: /triage-bug
    Releases --> Issues: /triage-bug
    Issues --> Releases: /release-notes
```

Put the SlashCommands middleware outside every set, so it is active in all of them.

**When the model starts the command**, request the switch from the tool and return it with the expansion:

```elixir
with {:ok, switch} <- AbilitySetSwitcher.request_mode_switch(context, command.mode),
     {:ok, result} <- activate(command, request) do
  {:ok, %ToolResult{result | processed_content: switch}}
end
```

The instructions and the new tools both arrive on the next model call. Skip the request for a command with no mode.

**When the user types the command**, no tool is running, so the middleware sets the active mode in `before_model/2`. The model call that follows is built for the new set:

```elixir
defp enter_mode(state, nil), do: state

defp enter_mode(state, mode) do
  if State.get_metadata(state, "active_ability_set") == mode do
    state
  else
    state
    |> State.put_metadata("active_ability_set", mode)
    |> Map.update!(:messages, &LangChain.Message.strip_reasoning/1)
  end
end
```

The key is the switcher's `:state_key`. Setting it directly does less than a switch made by a tool, so handle the difference yourself:

| | Tool requests the switch | `before_model/2` sets the mode |
|---|---|---|
| New tools and prompt on the next model call | Yes | Yes |
| Earlier reasoning removed (some providers reject it after the tools change) | Yes | Only if you call `strip_reasoning/1`, as above |
| The new set's own `before_model/2` hooks run in this execution | Yes | No, they start with the next one |
| `{:agent, {:ability_set_changed, from, to}}`, `:on_switch` and telemetry | Yes | No |

If the set's `before_model/2` hooks must run on the first turn, change the mode before the run starts. Send the middleware a message with `Sagents.AgentServer.notify_middleware/3` just before `add_message/2`, and make the same two changes in `handle_message/3`. Do this only while the agent is idle. A change made during a run can be lost when the run's own state replaces it.

The mode stays active after the command finishes. If your UI shows the current mode, update it when a command changes it.

### Choosing

| | A: filter by middleware | B: switch modes |
|---|---|---|
| Good for | One focused agent, or agents that vary by plan or permission | One agent covering several areas with many tools |
| Tools sent per call | All of the agent's tools | General tools plus the active mode's |
| Commands offered | Those the stack supports | All of them |
| Prompt cache | Stays warm | A switch changes the prompt and tools, so it misses |
| Complexity | Low | Higher |

Start with A. Move to B when the number of tools is itself a problem.

They also combine: use A to decide which commands exist for this user, and B to decide which mode each runs in. In that case do not check availability against `agent.middleware` alone, because it holds the middleware of every set, active or not. Check that a command's requirements are met by its own mode with `Sagents.AbilitySets.effective/2`.

## Where Commands Come From

**Application-defined** commands are code. They are reviewed, tested and deployed with the tools they name. Start here.

**User-defined** commands are rows in your database, scoped to a user or team. Load them through the `scope`, like any other tenant data.

**A blend** merges the two into the same struct. Everything after the merge, including filtering, rendering and the UI, stays the same:

```elixir
def for_agent(scope, middleware) do
  app = all()
  reserved = MapSet.new(app, & &1.name)

  user =
    scope
    |> Commands.list_for_scope()
    |> Enum.reject(&MapSet.member?(reserved, &1.name))
    |> Enum.map(&to_slash_command/1)

  available(app ++ user, middleware)
end
```

> #### Never evaluate user-written instructions as a template {: .error}
>
> `LangChain.PromptTemplate.format_text/2` evaluates its template as EEx, which is Elixir code. That is fine for instructions written in your source code. For instructions from a database, it lets whoever wrote them run code on your server. Use plain substitution for those, such as `String.replace(text, "{{request}}", request)`, or append the request to the end. It is simplest to do this for every command.

Other questions that appear once users write commands:

- **Name collisions.** Decide who wins, and check on save as well as on load, because a later release may add a built-in with the same name. Letting the application win is the safer choice.
- **Tool requirements.** Users do not know your module names. Offer a list of capabilities such as "Releases" or "Documents", store the chosen keys, and map them to modules in code. Never turn a stored string into a module name.
- **Shared commands.** A command written by a colleague runs as the person who starts it, with that person's access. Show who wrote it. Keep enforcing permissions in the tools, and keep approval on risky ones with `interrupt_on`.
- **Letting the model start them.** A preloaded command's description goes into the system prompt. Limit its length and the number of commands. Descriptions that differ per user also mean the prompt cache is not shared between users.
- **Changes while an agent is running.** Options given to a middleware are fixed when the agent is built, so an edited command is stale until the agent restarts. To pick up edits at once, give the middleware the `scope` and load the instructions when the command starts.

## The User Interface

The UI has one job: help the user send a message that starts with a command. Send the plain text `/release-notes for v2.1` through the same path as any other message, and let the middleware do the rest. Typing, picking from a menu and clicking a button then cannot behave differently.

```text
 ┌────────────────────────────────────────────────┐
 │ ▸ /release-notes   Write release notes         │
 │     From the merged changes since a version    │
 │   /review-plan     Review a release plan       │
 │     Look for gaps, risks and missing owners    │
 └────────────────────────────────────────────────┘
 ┌────────────────────────────────────────────────┐
 │ /re▌                                    [ / ]  │
 └────────────────────────────────────────────────┘
```

**Picker.** The list is short, so send it with the page and filter in the browser. Include only the name, label and description. The instructions have no reason to reach the client.

- Open it when `/` is the first character of the message, so a path or a fraction in a sentence does not.
- Match on the name and the label.
- Arrow keys move, Enter and Tab choose, Escape closes only the picker. If Tab is not handled, it moves focus to the send button and the next key press sends a half-typed `/rel` to the model as text.
- Choosing inserts `/release-notes ` with a trailing space and leaves the cursor there, so the user can add details. It does not send.
- With no commands, show no menu at all.

**Buttons.** Suggestions in an empty chat (`featured`) and buttons elsewhere in the app can send the same text:

```heex
<button
  :for={command <- @featured_commands}
  phx-click="send_message"
  phx-value-message={"/" <> command.name}
>
  {command.label}
</button>
```

A command name in a button is a link that the compiler cannot check. Test that it resolves.

**Transcript.** A command the model started appears as a tool call. Show its label, such as "Starting: Write release notes". Look it up among all known commands, not only the ones available now, so old conversations still display correctly after a command is removed or hidden. Use that wider lookup for display only, never to run a command.

**More than one kind of agent.** If some conversations use an agent without the SlashCommands middleware, offer no commands there.

The picker and its keyboard handling can be shared with `@`-mentions. See [@-Mentions](mentions.md), which covers the editor in more detail.

## Writing Instructions That Work

- **Name the tool for every step that needs one.** "Call `read_document` on each file" works. "Read each file" may be satisfied by reading a list of file names.
- **Do not ask the model to work out what a tool could return.** If the order matters, have the tool return the order.
- **Say what to do when a step finds nothing** or a tool refuses. Otherwise the model invents a way forward.
- **Mark where the user's words go**, and say that they may be empty. Most commands are often sent with nothing after the name.
- **Load required data in code.** If a command always needs the same record, have the renderer fetch it and include it, and return a clear message if it is missing.

## What to Test

| Test | The failure it catches |
|---|---|
| Every tool named in a command's instructions is on an agent that offers it | A renamed or removed tool breaks the command, with no error |
| Every module that implements the provider behaviour is in `@providers` | A new provider's commands never appear |
| The list given to the middleware equals the list given to the UI | The picker offers a command the agent ignores |
| A command is hidden when one of its requirements is missing | The model calls tools it does not have |
| Both triggers produce the same instruction block | A command works when typed but not when the model starts it |
| Text around the command line and non-text parts survive | Context or an attachment is lost |
| Names are unique | One command hides another |

The first is the most valuable. Collect the tool names in backticks from each command's instructions and compare them with the tools on an agent built by your real factory. It covers every command you add later. With modes, compare against `Sagents.AbilitySets.effective/2` for the command's mode.

## Suggested Order of Work

1. Define the struct and two application commands.
2. Write the registry with `all/0`, `available/2` and lookup by name.
3. Write the renderer.
4. Write the middleware with `before_model/2` only. Typed commands now work, and can be tested with no UI.
5. Pass the list from the factory, and add the tests above.
6. Add the picker and buttons, reading the same list.
7. Add `activate_command` and the system prompt section, if the model should start commands.
8. Add modes or database commands when there is a need for them.

## Related Guides

- [@-Mentions](mentions.md) for references inside a message, including inside a command: `/review-plan @Q3 Launch`
- [Middleware Development](middleware.md)
- [Middleware Messaging](middleware_messaging.md)
- `Sagents.Middleware.AbilitySetSwitcher` for declaring and switching modes
- `LangChain.MessageExpansion` for tool results that become messages
