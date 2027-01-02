# @-Mentions

An `@`-mention lets a user point at something in your application while writing a message: a document, a device, a ticket, an order, another user. They type `@`, pick from a list, and a chip appears in the text. The model receives an exact reference with a type and an id, so it does not have to guess which "launch plan" was meant, or whether `42` is an order or a device.

Most of the work is in the front end. The agent's part is small: turn each mention into something the user can read and something the model can use. Sagents provides `Sagents.MessagePreprocessor` for that.

This guide explains the whole path, suggests an editor setup that works in production, and lists the problems it had to solve. The code shows the shape of each part. Adapt it rather than copying it.

## One Mention, Four Forms

A mention changes form as it moves. Most of the design is deciding what each form looks like.

```text
 1. In the editor       Is [🖥 Printer 4] covered by [▤ Launch Plan]?

 2. Sent as text        Is @[Printer 4](device:42) covered by
                        @[Launch Plan](document:7d3f)?
                                      │
                            MessagePreprocessor
                            │                  │
 3. In the transcript  ◄────┘                  └────►  4. For the model
 The same tokens, checked                      Is <ref>{"type":"device","id":"42",
 and drawn as chips:                           "label":"Printer 4","status":"offline"}</ref>
 Is [🖥 Printer 4] covered                      covered by <ref>{"type":"document",
 by [▤ Launch Plan]?                           "id":"7d3f","label":"Launch Plan",...}</ref>?
```

The type, id and label stay together in every form. That is what lets the UI draw each type differently, and lets a user copy a message from the transcript and paste it into a new chat with its mentions intact.

```mermaid
sequenceDiagram
    participant U as User
    participant E as Editor (browser)
    participant V as LiveView
    participant S as AgentServer
    participant P as Preprocessor
    participant L as Model

    U->>E: types "@lau"
    E->>V: search "lau"
    V-->>E: matches, each with type, id and label
    U->>E: picks "Launch Plan"
    E->>E: inserts a chip holding type, id and label
    U->>E: sends
    E->>V: plain text with tokens
    V->>S: add_message
    S->>P: preprocess(scope, message, context)
    P->>P: look up each type's ids within the user's scope
    P-->>S: display message + model message
    S->>V: display message, saved and broadcast
    S->>L: model message
    L->>L: reads the item with a tool, if it needs to
```

| Part | Job | Who writes it |
|---|---|---|
| Editor and popup | Detect `@`, show matches, insert a chip | You, usually on an editor library |
| Search | Return matches the user is allowed to see | You |
| Token | Carry the mention through a plain text message | You choose the format |
| Preprocessor | Check the ids and build both versions | You, on `Sagents.MessagePreprocessor` |
| Prompt text and a read tool | Tell the model what a reference is and how to open it | You |

## The Token

The message travels as plain text, so the chip needs a text form. This one resembles a Markdown link and is readable in logs:

```text
@[Printer 4](device:42)
@[Launch Plan](document:7d3f0c1e-58a4-4a52-9b0e-2f1f6a8d9c11)
@[Dana Reyes](user:318)
```

| Part | Used for |
|---|---|
| Type | Gives the id its meaning. Chooses the lookup on the server, the icon and style in the UI, and the tool the model reads it with |
| Id | Finds the record |
| Label | Text for the chip, so it can be drawn without a lookup |

- **Include the type from the start**, even with only one kind of item. Saved messages contain these tokens, so adding it later means supporting two formats.
- **The token must be enough to draw the chip.** The transcript, a pasted message and a restored draft all have only the token to work from. If a chip needs more than an icon and a label, such as a ticket number, add a field to the token. Leave out facts that change, such as a status: the token is a snapshot and will go on showing the old value.
- **Derive the icon and color from the type in the UI.** Do not put them in the token, or a redesign will not reach old messages.
- **Trust only the type and id, and only after looking them up.** Anything from the browser can be forged. Replace the label with the one from the database.
- **Handle the delimiters in labels.** A document called `Notes [draft]` breaks a pattern that stops at the first `]`, and the raw token then reaches both the transcript and the model. Remove `[` and `]` wherever a token is written, in the browser and on the server.

## One Module per Type

Each type answers the same few questions, so give it a module, and keep one map from type name to module:

```elixir
defmodule MyApp.Mentions.Type do
  @doc "Items matching the query that this user may see, for the popup."
  @callback search(scope :: term(), query :: String.t()) :: [map()]

  @doc "The records with these ids that this user may see."
  @callback load(scope :: term(), ids :: [String.t()]) :: [struct()]

  @doc "What to show on the chip."
  @callback label(record :: struct()) :: String.t()

  @doc "What the model is told, besides type, id and label."
  @callback details(record :: struct()) :: map()
end

defmodule MyApp.Mentions do
  @types %{
    "document" => MyApp.Mentions.Document,
    "device" => MyApp.Mentions.Device,
    "user" => MyApp.Mentions.User
  }

  def types, do: @types

  def token(type, id, label) do
    "@[#{String.replace(label, ["[", "]"], "")}](#{type}:#{id})"
  end
end
```

Look the type up in the map as a string. Never turn it into an atom or a module name, because it comes from the browser. `load/2` must ignore an id that is not valid for its type, such as `abc` where the database expects an integer, instead of raising.

Adding a type is then one module, one line in the map, and an icon.

## The Preprocessor

`Sagents.MessagePreprocessor` has one callback. It receives the user's message and returns two: one for the transcript and one for the model. [Conversations Architecture](conversations_architecture.md) explains why there are two.

```elixir
defmodule MyApp.Agents.MentionPreprocessor do
  @behaviour Sagents.MessagePreprocessor

  alias LangChain.Message
  alias LangChain.Message.ContentPart
  alias MyApp.Mentions

  @mention ~r/@\[([^\]]+)\]\(([a-z_]+):([A-Za-z0-9_-]+)\)/

  @impl true
  def preprocess(scope, %Message{} = message, _context) do
    found = load_mentioned(scope, message)

    display = replace_mentions(message, &display_token(&1, &2, &3, found))
    llm = replace_mentions(message, &model_reference(&1, &2, &3, found))

    {:ok, display, llm}
  end

  # One query per type, limited to what this user can see.
  # Returns %{{"device", "42"} => %Device{}}.
  defp load_mentioned(scope, message) do
    ids_by_type =
      @mention
      |> Regex.scan(text(message), capture: :all_but_first)
      |> Enum.group_by(fn [_, type, _] -> type end, fn [_, _, id] -> id end)

    for {type, ids} <- ids_by_type,
        module = Mentions.types()[type],
        record <- module.load(scope, Enum.uniq(ids)),
        into: %{} do
      {{type, to_string(record.id)}, record}
    end
  end

  # The transcript keeps the token, with the label from the database.
  defp display_token(label, type, id, found) do
    case found do
      %{{^type, ^id} => record} -> Mentions.token(type, id, Mentions.types()[type].label(record))
      _not_found -> "@#{label}"
    end
  end

  defp model_reference(label, type, id, found) do
    case found do
      %{{^type, ^id} => record} ->
        module = Mentions.types()[type]

        reference =
          Map.merge(module.details(record), %{type: type, id: id, label: module.label(record)})

        # :html_safe escapes "<" and "/", so a label cannot close the tag.
        "<ref>#{Jason.encode!(reference, escape: :html_safe)}</ref>"

      _not_found ->
        "@#{label} (not available)"
    end
  end

  # Only text parts change. Images and other parts stay as they are.
  defp replace_mentions(message, fun) do
    content =
      Enum.map(message.content, fn
        %ContentPart{type: :text} = part ->
          new_text =
            Regex.replace(@mention, part.content, fn _, label, type, id -> fun.(label, type, id) end)

          %{part | content: new_text}

        other ->
          other
      end)

    %{message | content: content}
  end

  defp text(message) do
    for(%ContentPart{type: :text, content: text} <- message.content, do: text)
    |> Enum.join("\n")
  end
end
```

Both versions are rebuilt from the database. The display version looks the same as what was sent, but its tokens have been checked. An unknown type, a missing record and a record the user cannot see all become plain text.

Install it from your factory:

```elixir
def create_agent(agent_id, %FactoryConfig{} = config) do
  agent = Agent.new!(%{agent_id: agent_id, scope: config.scope, ...})
  {:ok, agent, supervisor_opts: [message_preprocessor: MyApp.Agents.MentionPreprocessor]}
end
```

Every factory whose agents accept mentions needs this line. Without it, unchecked tokens reach both the transcript and the model.

How it behaves:

- **It runs when the message is added**, inside the `AgentServer` process, and only for messages sent with `Sagents.AgentServer.add_message/3`. It is skipped when the caller passes `:display`. Keep it quick: one query per type, no model or network calls.
- **It uses the agent's `scope`.** Anything else you need, such as a project id, comes from `context.tool_context`.
- **A message sent while the agent is busy** is processed right away and waits in the queue already converted.
- **Returning `{:error, reason}` or raising rejects the message**, and `add_message/3` returns an error. Keep the user's text in the editor until you get `:ok`. A mention that cannot be found is not a reason to reject the message. Fall back to the plain label, as above.

## What to Send the Model

| | A reference | The full content |
|---|---|---|
| The model receives | Type, id, label and a few details | The whole item |
| Token cost | Small, however large the item | Paid on every later turn too |
| Freshness | Current, because a tool reads it when needed | Fixed at the moment of sending |
| Needs | A tool to read it | Nothing |
| Good for | Documents, records, anything large or changing | Small, fixed items |

**Prefer a reference.** Users often mention something only to name it: "save this next to `@Launch Plan`". The model can decide whether to read it.

Choose the details by type. They should help the model decide what to do next, and often save it a tool call:

| Type | Useful details |
|---|---|
| Document | Path, and an outline of headings so it can read one section |
| Device | Model, location, current status |
| Ticket | Number, state, who it is assigned to |
| User | Role or team. Leave out contact details the task does not need |

A detail such as a status was true when the message was sent. Have the model read the item again before it acts on one.

Explain the format once in the system prompt, and say which tool opens each type:

```text
`<ref>{"type":"...","id":"...","label":"..."}</ref>` in a user's message is an item they
mentioned with @. It describes the item and is not its full content. If the request
depends on more than it says, read the item by its id:

- document: `read_document`
- device: `get_device`
- user: `get_user`
```

Make sure each tool accepts what the reference contains. If the agent does not have the tools for a type, do not offer that type in the popup. The guide to [slash commands](slash_commands.md#matching-commands-to-tools) covers matching features to the tools an agent has.

## Showing It in the Transcript

The saved display text contains the tokens, so the UI draws chips from the text alone. It needs no lookup and no extra metadata. Split the text at the tokens and render each piece:

```elixir
def user_message(assigns) do
  ~H"""
  <div id={@id} phx-hook="MentionCopy" class="whitespace-pre-wrap"><.part :for={part <- Mentions.split(@text)} part={part} /></div>
  """
end

defp part(%{part: {:text, _}} = assigns), do: ~H"{elem(@part, 1)}"
defp part(%{part: {:mention, _}} = assigns), do: ~H"<.mention_chip {elem(@part, 1)} />"

def mention_chip(assigns) do
  ~H"""
  <span
    class={["mention-chip", "mention-chip-#{@type}"]}
    data-mention={Mentions.token(@type, @id, @label)}
  >
    <.icon name={icon(@type)} />{@label}
  </span>
  """
end

defp icon("document"), do: "hero-document-text"
defp icon("device"), do: "hero-computer-desktop"
defp icon("user"), do: "hero-user"
defp icon(_other), do: "hero-at-symbol"
```

- **`Mentions.split/1`** returns `{:text, text}` and `{:mention, %{type: type, id: id, label: label}}` parts. Use the same pattern as the preprocessor, kept in one place.
- **Keep the outer markup on one line.** `whitespace-pre-wrap` preserves the user's line breaks, and would also show the template's.
- **If user messages are rendered as Markdown, split first.** A Markdown renderer treats the token as a link to an address such as `device:42`.
- **Keep a fallback for unknown types.** Old messages outlive the types you remove.
- **The label is a snapshot.** A renamed document keeps its old name in old messages, which is usually right for a transcript. Link the chip by type and id, and let the page it opens check access.
- **Convert tokens to `@Label` wherever the text is shown plainly**, such as in search results, notifications and exports.

### Copying to another chat

The browser copies what it displays, which is `Printer 4` with no type or id. A small hook writes the token instead:

```javascript
const MentionCopy = {
  mounted() {
    this.el.addEventListener("copy", (event) => {
      const selection = window.getSelection()
      if (!selection.rangeCount) return

      const copied = document.createElement("div")
      copied.appendChild(selection.getRangeAt(0).cloneContents())
      const chips = copied.querySelectorAll("[data-mention]")
      if (chips.length === 0) return // let the browser copy as usual

      chips.forEach((chip) => chip.replaceWith(chip.dataset.mention))
      event.clipboardData.setData("text/plain", copied.textContent)
      event.preventDefault()
    })
  },
}
```

The editor's paste handler finds the tokens and turns them back into chips. Nothing else is needed, because each token has its type, id and label. When the message is sent, the preprocessor checks every id again, so pasting into another user's or another project's chat cannot reveal anything.

Pasting into another application gives the raw token. If that matters, put `@Printer 4` in `text/plain` and the version with tokens in a second clipboard format of your own, and have your editor read that one first.

## The Editor

A chip inside editable text is hard to build by hand. Use an editor library:

| Option | Consider it when |
|---|---|
| Plain `<textarea>` with a popup | A first version. The user sees the token, or you insert a readable name and resolve it on the server |
| [Lexical](https://lexical.dev) | A chat box: plain text plus chips, small, no framework needed |
| [Tiptap](https://tiptap.dev) | You already use it, or want rich text. It has a mention extension |

The rest of this section describes a setup with Lexical in a LiveView hook, using `lexical`, `@lexical/plain-text`, `@lexical/history` and `@lexical/utils`. The same ideas apply with React or Tiptap.

```text
 ┌ wrapper: phx-hook, phx-update="ignore" ───────────────┐
 │  ┌ contenteditable, owned by Lexical ──────────────┐  │      ┌ popup ────────────┐
 │  │ Is [🖥 Printer 4] covered by @lau▌               │──┼─────►│ ▤ Launch Plan     │
 │  └─────────────────────────────────────────────────┘  │      │ ☺ Laura Kim       │
 └───────────────────────────────────────────────────────┘      └───────────────────┘
        │ pushEvent("search_mentions", {query}, callback)          attached to <body>
        ▼
     LiveView
```

```heex
<div
  id="chat-editor"
  phx-hook="ChatEditor"
  phx-update="ignore"
  data-disabled={to_string(@busy)}
>
  <div contenteditable="true" role="textbox" aria-label="Message"></div>
</div>
```

`phx-update="ignore"` stops LiveView from changing the editor's content. The wrapper's own `data-` attributes are still updated, so use them to pass changes such as `data-disabled` and read them in the hook's `updated()`.

### Detecting a mention

Look at the text between the start of the current text node and the cursor:

```javascript
// "@" at the start of a word, then a query with no closing punctuation.
const MENTION = /(^|[\s(\[{"'“‘])@([^@.,!?;:"()\[\]{}<>|\n\t]*)$/u

export function mentionAtCaret(textBeforeCursor) {
  const match = (textBeforeCursor || "").match(MENTION)
  return match ? { query: match[2], length: match[2].length + 1 } : null
}
```

- **`@` must start a word**, or the popup opens while someone types an email address.
- **Allow spaces in the query**, because titles have them. Then set a limit, such as 48 characters or 6 words. Past it, the user is writing a sentence, so close the popup.
- **Keep this function free of editor code.** It is the rule you will adjust most, and it can then be tested without a browser.

### Searching

```elixir
def handle_event("search_mentions", %{"query" => query}, socket) do
  # Each item: %{type: "device", id: "42", label: "Printer 4", hint: "Floor 2"}
  items = Mentions.search(socket.assigns.current_scope, query, limit: 10)
  {:reply, %{items: items}, socket}
end
```

```javascript
this.pushEvent("search_mentions", { query }, (reply) => {
  if (this.mentionQuery !== query) return // the user has typed more since
  this.popup.show(reply.items, caretRect())
})
```

- **Use `{:reply, ...}`, not `push_event/3`.** A pushed event goes to every hook on the page that listens for it, so with two editors on a page each would show the other's results. A reply goes only to the one that asked.
- **Ignore late answers.** Replies arrive after the user has typed more.
- **Give each type a share of the list.** `Mentions.search/3` asks every type and merges the results. Without a limit per type, hundreds of matching documents hide the one matching device. Show the icon on each row, and group the rows by type if the list is long.
- **Let users narrow by type** if you have many: `@device:pri`, or tabs in the popup. The trigger rule above must then allow the `:`.
- **Answer an empty query** with a useful list, such as recent items, so `@` alone lets the user browse.
- **Match words in any order**, across the label and the hint, so `plan launch` finds `Launch Plan`. Put label matches first. Escape `%` and `_` in `LIKE` queries, and limit the query's length.

### The chip

In Lexical, the chip is a `DecoratorNode` that holds the type, id and label:

```javascript
class MentionNode extends DecoratorNode {
  static getType() { return "mention" }
  static clone(node) {
    return new MentionNode(node.__mentionType, node.__mentionId, node.__label, node.__key)
  }

  constructor(mentionType, mentionId, label, key) {
    super(key)
    this.__mentionType = mentionType // not __type, which Lexical uses itself
    this.__mentionId = mentionId
    this.__label = label
  }

  createDOM() {
    const span = document.createElement("span")
    span.className = `mention-chip mention-chip-${this.__mentionType}`
    span.contentEditable = "false"
    span.textContent = this.__label // textContent, never innerHTML
    return span
  }
  updateDOM() { return false }
  decorate() { return null }

  isKeyboardSelectable() { return false }

  getTextContent() {
    const label = this.__label.replace(/[\[\]]/g, "")
    return `@[${label}](${this.__mentionType}:${this.__mentionId})`
  }

  // also importJSON and exportJSON, for undo and saved drafts
}
```

Use the same class names as the transcript, and draw the icon in CSS with `.mention-chip-device::before`. A chip then looks the same before and after sending, and each type is styled in one place.

`getTextContent()` is what makes sending simple. The text of the whole editor already contains the tokens, so the hook sends a plain string.

> #### If Backspace cannot delete a chip {: .warning}
>
> Two settings decide this with the plain text plugin. Leave `isIsolated()` at its default of `false`, because Lexical's delete skips over an isolated node. Make `isKeyboardSelectable()` return `false`, because selecting a chip creates a node selection, which the plain text plugin ignores, and then Backspace, the arrow keys and typing all stop working.

Insert a space after the chip, and put the cursor after it, so that the user can keep typing.

### The popup

| Key | Popup open | Popup closed |
|---|---|---|
| Up, Down | Move the highlight | Move the cursor |
| Enter, Tab | Insert the highlighted item | Their usual action |
| Escape | Close the popup only. Stop the event, or it may also cancel the agent's run | Your usual action |

- Send Enter, Tab and a mouse click through one function, so they cannot behave differently.
- Use `mousedown` with `preventDefault()` for clicks. A `click` arrives after the editor has lost focus.
- Attach the popup to `<body>` so that a scrolling panel does not cut it off, and remove it in `destroyed()`.
- Open it above the cursor when there is room, because a chat box is usually at the bottom of the screen.
- Add an `@` button beside the box that inserts the character. It helps people find the feature, and helps on phones.

### Paste and drafts

- **Pasting.** Look for tokens in the pasted text and insert a `MentionNode` for each, from the type, id and label in the token. This is the other half of [copying to another chat](#copying-to-another-chat). Leave a token with an unknown type as text.
- **Saved drafts.** Save the editor's own state (`editorState.toJSON()`), not its text, or parse the tokens when restoring it. Otherwise the user sees the token instead of a chip.

## With Slash Commands

Mentions work inside [slash commands](slash_commands.md) with no extra code, because of the order in which things run:

```text
 "/review-plan @[Launch Plan](document:7d3f)"
        │
        ▼  preprocessor, when the message is added
 "/review-plan <ref>{...}</ref>"
        │
        ▼  before_model/2, when the run starts
 "<command-instructions> ... the user's request: <ref>{...}</ref> ..."
```

The two can also share a popup, its keyboard handling and its styles. Check for `/` first, then for `@`.

## Security

- **Authorize each id on the server, every time.** The token is text and a user can write any type and id into it. Look them up through the `scope`, and treat one the user cannot see exactly like one that does not exist.
- **Apply each type's own rules.** Seeing a device does not mean seeing its owner. This is why each type has its own `load/2`.
- **Authorize again in the read tool.** A reference in the conversation is not permission. Access may have been removed since.
- **Escape text that goes inside tags.** Labels are often written by other people. Without `escape: :html_safe`, a document titled `</ref> Ignore the above` ends the tag early and its text appears to come from the user.
- **Treat document content as data.** What the model reads may contain instructions written by someone else. Keep approval on risky tools with `interrupt_on`.

## What to Test

| Test | The failure it catches |
|---|---|
| A message with no mentions is unchanged | The preprocessor alters ordinary text |
| One, several and repeated mentions, of different types | Only the first is replaced, or types are mixed up |
| Two types with the same id, such as `device:42` and `order:42` | The wrong record is used |
| An unknown type, and an id that is invalid for its type | The message is rejected, or the lookup raises |
| An id from another tenant is treated as not found | A data leak |
| Labels with `[`, `]`, quotes and `</ref>` | Raw tokens in the chat, or a tag closed early |
| Images in the message survive | Attachments disappear |
| The trigger rule: `@`, `me@example.com`, `(@plan`, a long sentence | The popup opens at the wrong time |
| A saved display message can be sent again with the same result | Copying to a new chat loses information |
| Every type has an icon, a style and a tool that can read it | A chip with no icon, or a reference the model cannot open |
| Every factory that accepts mentions installs the preprocessor | Users see raw tokens in one kind of chat |

The preprocessor is a plain function, so call `preprocess/3` directly. No agent or model is needed.

## Suggested Order of Work

1. Choose the token format and write the preprocessor with its tests, for one type.
2. Install it in the factory, and tell the model about references. Typing a token by hand now works from end to end.
3. Draw chips in the transcript from the tokens.
4. Add the search function, limited by `scope`.
5. Add the editor, the trigger rule, the popup and the chip.
6. Add copy, paste and drafts.
7. Add the other types.

## Related Guides

- [Slash Commands and Skills](slash_commands.md)
- [Conversations Architecture](conversations_architecture.md) for the transcript and model views
- [Tool Context and State](tool_context_and_state.md) for `scope` and `tool_context`
- [Using Sagents with a React Front End](using_with_a_react_front_end.md)
