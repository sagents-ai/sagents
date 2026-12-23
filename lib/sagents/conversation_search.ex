defmodule Sagents.ConversationSearch do
  @moduledoc """
  Behaviour for finding and reading a user's past conversations.

  `Sagents.Middleware.History` uses it to answer questions about past work and
  to resume it. The application implements it, so the application decides where
  conversations are stored, who may see them, and how the search works:
  full-text search, embeddings, or a search service.

  `mix sagents.setup` generates an implementation that searches the generated
  conversation tables with PostgreSQL full-text search.

  ## Scope

  Every callback takes the application's scope as its first argument: the
  agent's `scope`, which tools read as `context.scope`. It is `nil` for an agent
  that has none. Return only what the scope may see.

  The scope is the only thing the callbacks are given. An application that
  narrows history by anything else, such as a project or a workspace, puts it in
  the agent's scope.

  **A language model chooses the `conversation_id` given to
  `c:read_conversation/3`.** `Sagents.Middleware.History` passes on an id that
  its main agent was given or made up, usually as a string. Cast the id and check
  that the conversation belongs to `scope`. Return `{:error, :not_found}` when it
  doesn't, the same as for an id that does not exist.

  Apply the same filters in all three callbacks. If `c:search/3` leaves out some
  conversations, such as archived ones, `c:read_conversation/3` must refuse them
  too. Otherwise a model can open by its id a conversation that search hides.

  ## Ids

  Ids can be any term that `to_string/1` accepts and turns into a different
  string for each id, such as a UUID or an integer.

  ## What to return

  Return user and assistant text, and the tool calls of
  `c:read_conversation/3` as activity entries. Don't return tool results: they
  are large, and can hold text from outside the user's control.

  The one tool result to return is that of a `resume_work` call, as a `:resumed`
  entry. It is the brief that a conversation started from when it continued
  another, and the library wrote it from the user's own history. When that
  conversation is itself resumed, the brief carries the earlier work forward. A
  model sees only the brief in it. Leave out a `resume_work` result that is an
  error.

  A model sees a tool call only as one line. `c:describe_tool_call/2` writes it,
  such as "Changed /Quotes/Acme renewal". Without it, or when it returns `nil`,
  the line is the entry's `display_text`, or else the tool's name. The
  arguments never reach a model.

  ## Example

      defmodule MyApp.Agents.ConversationSearch do
        @behaviour Sagents.ConversationSearch

        @impl true
        def search(scope, query, opts) do
          hits = MyApp.Conversations.search_conversations(scope, query, opts)
          unmatched = MyApp.Conversations.unmatched_search_terms(scope, query, opts)
          {:ok, hits, %{unmatched_terms: unmatched}}
        end

        # list_recent/2 and read_conversation/3 ...
      end
  """

  @typedoc "Who wrote a message."
  @type role :: :user | :assistant

  @typedoc "An excerpt of one message that matched a search."
  @type fragment :: %{
          required(:display_message_id) => term(),
          required(:role) => role(),
          required(:text) => String.t(),
          required(:inserted_at) => DateTime.t(),
          optional(:user_request_seq) => integer() | nil,
          optional(:score) => number(),
          optional(atom()) => term()
        }

  @typedoc """
  A conversation that matched a search. `fragments` is empty when only the title
  matched.
  """
  @type hit :: %{
          required(:conversation_id) => term(),
          required(:title) => String.t() | nil,
          required(:last_message_at) => DateTime.t(),
          required(:fragments) => [fragment()],
          optional(:score) => number(),
          optional(atom()) => term()
        }

  @typedoc """
  What a search knows besides its hits. `unmatched_terms` are the words of the
  query that no conversation the search could return contains. See
  `c:search/3`.
  """
  @type search_info :: %{
          optional(:unmatched_terms) => [String.t()],
          optional(atom()) => term()
        }

  @typedoc "A conversation in a list of recent ones."
  @type conversation_summary :: %{
          required(:conversation_id) => term(),
          required(:title) => String.t() | nil,
          required(:last_message_at) => DateTime.t(),
          optional(atom()) => term()
        }

  @typedoc "One message of a conversation, with its whole text."
  @type message_entry :: %{
          required(:display_message_id) => term(),
          required(:role) => role(),
          required(:text) => String.t(),
          required(:inserted_at) => DateTime.t(),
          optional(atom()) => term()
        }

  @typedoc """
  A tool call in a conversation. `arguments` are given only to
  `c:describe_tool_call/2`. `display_text` is the tool's label, when stored.
  """
  @type activity_entry :: %{
          required(:display_message_id) => term(),
          required(:role) => :activity,
          required(:tool_name) => String.t(),
          required(:arguments) => map(),
          required(:inserted_at) => DateTime.t(),
          optional(:display_text) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc """
  The result of a `resume_work` call, with the text the tool returned, as it was
  stored.
  """
  @type resumed_entry :: %{
          required(:display_message_id) => term(),
          required(:role) => :resumed,
          required(:text) => String.t(),
          required(:inserted_at) => DateTime.t(),
          optional(atom()) => term()
        }

  @typedoc "One entry of a conversation: a message, a tool call, or a resumed brief."
  @type entry :: message_entry() | activity_entry() | resumed_entry()

  @typedoc """
  Part of a conversation. `entries` are oldest first. `next_cursor` gives the
  page of older entries before this one, or is `nil` when there are none. A
  page read with `from: :start` has `next_cursor: nil`.
  """
  @type page :: %{
          required(:conversation_id) => term(),
          required(:title) => String.t() | nil,
          required(:last_message_at) => DateTime.t(),
          required(:entries) => [entry()],
          required(:next_cursor) => term() | nil,
          optional(atom()) => term()
        }

  @doc """
  Finds conversations related to `query`, best match first.

  `query` is free text: a few words, a whole sentence, or alternatives separated
  by `|`.

  ## Words that match nothing

  A search that matches any of the words nearly always finds something, so a
  model can't tell from the hits alone that a name the user gave appears
  nowhere. Return `{:ok, hits, %{unmatched_terms: words}}` to tell it. Each word
  is a word of `query` as it was written, such as `"Contoso"`, that no
  conversation the search may return contains: the same scope, `:since` and
  `:exclude_conversation_ids`, and not only the hits within `:limit`. The search
  decides what a word is, and whether stemming or a quoted phrase makes one.

  Leaving a word out is always safe, and so is returning `{:ok, hits}`. Reporting
  a word that does match is not: the model is told that no conversation mentions
  it. Leave out a word the search can't match at all, such as a stop word that
  full-text search drops.

  ## Options

    * `:since` - A `DateTime`. Leave out conversations whose latest message is
      older
    * `:limit` - Maximum number of conversations
    * `:fragments_per_conversation` - Maximum number of fragments for each one
    * `:exclude_conversation_ids` - Conversations to leave out
  """
  @callback search(scope :: term() | nil, query :: String.t(), opts :: keyword()) ::
              {:ok, [hit()]} | {:ok, [hit()], search_info()} | {:error, term()}

  @doc """
  Lists the latest conversations, most recent first.

  ## Options

    * `:since` - A `DateTime`. Leave out conversations whose latest message is
      older
    * `:limit` - Maximum number of conversations
  """
  @callback list_recent(scope :: term() | nil, opts :: keyword()) ::
              {:ok, [conversation_summary()]} | {:error, term()}

  @doc """
  Reads one page of a conversation, starting from its end.

  Without a `:cursor`, returns the **latest** entries. A page's `next_cursor`,
  given as `:cursor`, returns the entries before that page.

  Entries are user and assistant messages, tool calls as activity entries, and
  the results of `resume_work` as resumed entries, in the order they happened.
  No other tool result is returned. See "What to return".

  Check `conversation_id` against `scope`, with the same filters as
  `c:search/3`. See the "Scope" section.

  ## Options

    * `:cursor` - The `next_cursor` of an earlier page of this conversation
    * `:limit` - Maximum number of entries
    * `:from` - `:end` (default) or `:start`. With `:start`, returns the
      earliest entries, and `:cursor` is not given
  """
  @callback read_conversation(
              scope :: term() | nil,
              conversation_id :: term(),
              opts :: keyword()
            ) :: {:ok, page()} | {:error, :not_found | term()}

  @doc """
  Describes a tool call in one line, for a model reading the conversation.

  Return a short line about what was done and to what, such as "Read
  /Accounts/Acme". Return `nil` to use the tool's `display_text`. Leave out
  anything a model should not see: the line is all of the call that it gets.
  """
  @callback describe_tool_call(tool_name :: String.t(), arguments :: map()) ::
              String.t() | nil

  @optional_callbacks describe_tool_call: 2
end
