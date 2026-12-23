defmodule Sagents.Middleware.History.Lookup do
  @moduledoc false

  # What one call of a history tool has looked up.
  #
  # A call runs one or two sub-agents, and every search, list and read they make
  # goes through here. The lookup applies the limits, leaves out the current
  # conversation, and records each conversation it returned. A conversation id
  # that a sub-agent submits is then checked against that record, so an id the
  # model made up is refused.
  #
  # The record is an ETS table because the sub-agents' tools run in other
  # processes than the one that made the call. That process owns the table, so
  # the table goes away with it.

  require Logger

  alias Sagents.Middleware.History
  alias Sagents.Middleware.History.Card

  @enforce_keys [:search, :scope, :table]
  defstruct [:search, :scope, :table, :since, :current_id]

  @type t :: %__MODULE__{
          search: module(),
          scope: term(),
          table: :ets.table(),
          since: DateTime.t() | nil,
          current_id: term() | nil
        }

  @hit_limit 8
  @fragments_per_hit 3
  @recent_limit 10
  @page_limit 30
  @pages_per_call 8
  # Entries read from each end of a conversation for its card.
  @card_entries 30
  # An activity line is cut to this many characters.
  @activity_chars 200
  # Unmatched words kept from one search, and their length.
  @unmatched_limit 10
  @unmatched_chars 60

  @doc """
  Runs `fun` with a new lookup, which is gone when it returns.
  """
  @spec with_lookup(keyword(), (t() -> result)) :: result when result: term()
  def with_lookup(attrs, fun) do
    table = :ets.new(__MODULE__, [:set, :public])

    try do
      fun.(struct!(__MODULE__, Keyword.put(attrs, :table, table)))
    after
      :ets.delete(table)
    end
  end

  @doc """
  Searches, and returns a card for each conversation found, with the words of
  the query that the search module says no conversation contains. The words are
  `[]` when it says nothing about them.
  """
  @spec search(t(), String.t()) :: {:ok, [map()], [String.t()]} | {:error, :failed}
  def search(%__MODULE__{} = lookup, query) do
    excluded = if lookup.current_id, do: [lookup.current_id], else: []

    opts = [
      since: lookup.since,
      limit: @hit_limit,
      fragments_per_conversation: @fragments_per_hit,
      exclude_conversation_ids: excluded
    ]

    with {:ok, {hits, info}} <- call(lookup, :search, [lookup.scope, query, opts]) do
      unmatched = unmatched(info)
      record_unmatched(lookup, unmatched)

      hits =
        hits
        |> reject_current(lookup)
        |> Enum.take(@hit_limit)
        |> Enum.map(fn hit ->
          Map.update!(hit, :fragments, &Enum.take(&1, @fragments_per_hit))
        end)

      Enum.each(hits, &record_conversation(lookup, &1))
      {:ok, Enum.map(hits, &card(lookup, &1, &1.fragments)), unmatched}
    end
  end

  @doc """
  Every word that a search of this lookup said no conversation contains, in
  the order first reported. Whether a word matches depends on the conversations
  searched, not on the query, so a word reported once holds for the whole call.
  """
  @spec unmatched_terms(t()) :: [String.t()]
  def unmatched_terms(lookup) do
    case fetch(lookup, :unmatched_terms, nil) do
      {:ok, terms} -> terms
      {:error, nil} -> []
    end
  end

  # The words of a search's `search_info`, as a model is shown them. Anything
  # malformed is no information: the hits are still good.
  defp unmatched(%{unmatched_terms: terms}) when is_list(terms) do
    terms
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.trim() |> String.slice(0, @unmatched_chars)))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(@unmatched_limit)
  end

  defp unmatched(_info), do: []

  defp record_unmatched(_lookup, []), do: :ok

  defp record_unmatched(lookup, terms) do
    known = unmatched_terms(lookup)
    seen = MapSet.new(known, &String.downcase/1)
    new = Enum.reject(terms, &MapSet.member?(seen, String.downcase(&1)))
    :ets.insert(lookup.table, {:unmatched_terms, known ++ new})
  end

  @doc """
  Lists the latest conversations, and returns a card for each.
  """
  @spec list_recent(t()) :: {:ok, [map()]} | {:error, :failed}
  def list_recent(%__MODULE__{} = lookup) do
    # One more than needed, because the current conversation is likely first.
    opts = [since: lookup.since, limit: @recent_limit + 1]

    with {:ok, conversations} <- call(lookup, :list_recent, [lookup.scope, opts]) do
      conversations = conversations |> reject_current(lookup) |> Enum.take(@recent_limit)
      Enum.each(conversations, &record_conversation(lookup, &1))
      {:ok, Enum.map(conversations, &card(lookup, &1, nil))}
    end
  end

  # Reads the end of the conversation, and its start when the end is not all of
  # it. These reads are made by code, so they don't count against the pages a
  # sub-agent may read. A conversation that can't be read gets a card without
  # messages.
  defp card(lookup, conversation, fragments) do
    id = conversation.conversation_id

    entries =
      with {:ok, last} <- card_read(lookup, id, limit: @card_entries),
           {:ok, first} <- card_start(lookup, id, last) do
        Enum.uniq_by(first ++ last.entries, &to_string(&1.display_message_id))
      else
        _unreadable -> []
      end

    Card.new(conversation, entries, fragments)
  end

  defp card_start(_lookup, _id, %{next_cursor: nil}), do: {:ok, []}

  defp card_start(lookup, id, _last) do
    with {:ok, first} <- card_read(lookup, id, limit: @card_entries, from: :start) do
      {:ok, first.entries}
    end
  end

  defp card_read(lookup, id, opts) do
    with {:ok, page} <- call(lookup, :read_conversation, [lookup.scope, id, opts], false) do
      {:ok, describe_entries(lookup, page)}
    end
  end

  @doc """
  Reads the latest page of the conversation to distill, which this lookup may
  not have returned yet, such as one the main agent named. The search module
  checks that the scope may see it.

  When that conversation began by resuming another, the other one becomes
  readable for this call: see `continued_from/1`. Only the conversation opened
  here is looked at for that link, so a chain of continuations is followed one
  step and no further.
  """
  @spec open(t(), term()) :: {:ok, map()} | {:error, :not_found | :failed | :page_limit}
  def open(%__MODULE__{} = lookup, conversation_id),
    do: read_page(lookup, conversation_id, nil, &record_link(lookup, &1))

  @doc """
  The conversation that the opened one continued, as a map with
  `:conversation_id`, `:title` and `:brief?`, or `nil`. `:brief?` says whether the
  opened conversation holds the brief it started from.
  """
  @spec continued_from(t()) :: map() | nil
  def continued_from(lookup) do
    case fetch(lookup, :continued_from, nil) do
      {:ok, link} -> link
      {:error, nil} -> nil
    end
  end

  # The link is in the first entries, where the conversation called
  # `resume_work`. The brief it got back names the conversation, whether the
  # call gave an id or a description. Without a readable brief, the call's own
  # `conversation_id` argument does. The start is read the way cards are read:
  # by code, without counting as a page.
  defp record_link(lookup, page) do
    entries =
      if page.next_cursor do
        case call(
               lookup,
               :read_conversation,
               [lookup.scope, page.conversation_id, [limit: @card_entries, from: :start]],
               false
             ) do
          {:ok, start} -> start.entries ++ page.entries
          _unreadable -> page.entries
        end
      else
        page.entries
      end

    excluded = [
      to_string(page.conversation_id),
      lookup.current_id && to_string(lookup.current_id)
    ]

    with %{conversation_id: id} = link <- find_link(entries),
         false <- to_string(id) in excluded do
      # A conversation a search already returned keeps what it recorded.
      :ets.insert_new(
        lookup.table,
        {{:conversation, to_string(id)},
         %{conversation_id: id, title: link.title, last_message_at: nil}}
      )

      :ets.insert(lookup.table, {:continued_from, link})
    end
  end

  defp find_link(entries) do
    from_briefs =
      for %{role: :resumed, text: text} <- entries,
          {:ok, brief} <- [History.earlier_brief(text)],
          do: %{conversation_id: brief["conversation_id"], title: brief["title"], brief?: true}

    from_calls =
      for %{role: :activity, tool_name: "resume_work", arguments: %{"conversation_id" => id}}
          when is_binary(id) and id != "" <- entries,
          do: %{conversation_id: id, title: nil, brief?: false}

    List.first(from_briefs ++ from_calls)
  end

  @doc """
  Reads a page of a conversation this lookup returned. `id` and `cursor` are
  strings written by a model.
  """
  @spec read(t(), String.t(), String.t() | nil) ::
          {:ok, map()}
          | {:error, :unknown_conversation | :unknown_cursor | :not_found | :failed | :page_limit}
  def read(%__MODULE__{} = lookup, id, cursor) do
    with {:ok, conversation} <- conversation(lookup, id),
         {:ok, cursor} <- cursor(lookup, id, cursor) do
      read_page(lookup, conversation.conversation_id, cursor)
    end
  end

  defp read_page(lookup, conversation_id, cursor, on_read \\ fn _page -> :ok end) do
    opts = [limit: @page_limit] ++ if(cursor, do: [cursor: cursor], else: [])
    pages = :ets.update_counter(lookup.table, :pages, 1, {:pages, 0})

    with true <- pages <= @pages_per_call || {:error, :page_limit},
         {:ok, page} <-
           call(lookup, :read_conversation, [lookup.scope, conversation_id, opts]) do
      record_conversation(lookup, page)
      on_read.(page)
      page = describe_entries(lookup, page)

      if page.next_cursor do
        key = {:cursor, to_string(page.conversation_id), to_string(page.next_cursor)}
        :ets.insert(lookup.table, {key, page.next_cursor})
      end

      {:ok, page}
    end
  end

  @doc """
  The conversation with this id, if this lookup returned it.
  """
  @spec conversation(t(), term()) :: {:ok, map()} | {:error, :unknown_conversation}
  def conversation(lookup, id),
    do: fetch(lookup, {:conversation, id_key(id)}, :unknown_conversation)

  defp cursor(_lookup, _id, cursor) when cursor in [nil, ""], do: {:ok, nil}

  defp cursor(lookup, id, cursor),
    do: fetch(lookup, {:cursor, id_key(id), id_key(cursor)}, :unknown_cursor)

  @doc """
  Notes an error a tool gave a sub-agent, for the log if the sub-agent fails.
  """
  @spec note_tool_error(t(), term()) :: true
  def note_tool_error(lookup, error), do: :ets.insert(lookup.table, {:last_tool_error, error})

  @doc """
  The last error a tool gave a sub-agent of this call, or `nil`.
  """
  @spec last_tool_error(t()) :: term()
  def last_tool_error(lookup) do
    case fetch(lookup, :last_tool_error, nil) do
      {:ok, error} -> error
      {:error, nil} -> nil
    end
  end

  @doc """
  What the search module returned the last time a request failed, as text, or
  `nil`.
  """
  @spec search_error(t()) :: String.t() | nil
  def search_error(lookup) do
    case fetch(lookup, :search_error, nil) do
      {:ok, error} -> error
      {:error, nil} -> nil
    end
  end

  @doc """
  Whether the last request to the search module failed. A sub-agent that then
  reports that there is nothing to find has not looked.
  """
  @spec failed?(t()) :: boolean()
  def failed?(lookup), do: :ets.member(lookup.table, :failed)

  # Calls the application's search module. Its errors are logged here, and reach
  # the models only as "it failed". `track?` is false for the reads that build
  # cards: a card without messages is still a result.
  defp call(%__MODULE__{search: search, table: table}, function, args, track? \\ true) do
    case search |> apply_search(function, args) |> with_info(function) do
      {:ok, result} ->
        if track?, do: :ets.delete(table, :failed)
        {:ok, result}

      {:error, :not_found} when function == :read_conversation ->
        {:error, :not_found}

      other ->
        error = "#{inspect(search)}.#{function}/#{length(args)} failed: #{inspect(other)}"
        Logger.error(error)
        if track?, do: :ets.insert(table, [{:failed, true}, {:search_error, short(error)}])
        {:error, :failed}
    end
  end

  # Gives each activity entry its line, and leaves out its arguments, which
  # never reach a model. A resumed entry keeps only the brief in it; one
  # without a brief, such as a list of candidates, is left out.
  defp describe_entries(lookup, page) do
    Map.update!(page, :entries, fn entries ->
      Enum.flat_map(entries, fn
        %{role: :activity} = entry ->
          [
            entry
            |> Map.take([:display_message_id, :role, :inserted_at])
            |> Map.put(:text, activity_line(lookup.search, entry))
          ]

        %{role: :resumed} = entry ->
          case History.earlier_brief(entry[:text]) do
            {:ok, brief} ->
              [
                entry
                |> Map.take([:display_message_id, :role, :inserted_at])
                |> Map.put(:brief, brief)
              ]

            :error ->
              []
          end

        entry ->
          [entry]
      end)
    end)
  end

  defp activity_line(search, entry) do
    name = to_string(Map.get(entry, :tool_name) || "tool")

    [
      describe_tool_call(search, name, Map.get(entry, :arguments) || %{}),
      entry[:display_text],
      name
    ]
    |> Enum.find_value(&present_text/1)
    |> Card.cut(@activity_chars)
  end

  defp describe_tool_call(search, name, arguments) do
    if function_exported?(search, :describe_tool_call, 2) do
      try do
        search.describe_tool_call(name, arguments)
      rescue
        exception ->
          Logger.error("#{inspect(search)}.describe_tool_call/2 failed: #{inspect(exception)}")
          nil
      end
    end
  end

  # An exception can be long. Its start says what failed.
  @error_chars 300

  defp short(text) do
    if String.length(text) > @error_chars,
      do: String.slice(text, 0, @error_chars) <> "...",
      else: text
  end

  defp present_text(text) when is_binary(text) do
    case text |> String.split() |> Enum.join(" ") do
      "" -> nil
      line -> line
    end
  end

  defp present_text(_other), do: nil

  # A search gives `{hits, info}`, with `%{}` for a module that returns only its
  # hits. Only `c:Sagents.ConversationSearch.search/3` may return a third
  # element.
  defp with_info({:ok, hits}, :search), do: {:ok, {hits, %{}}}
  defp with_info({:ok, hits, info}, :search), do: {:ok, {hits, info}}
  defp with_info(result, _function), do: result

  defp apply_search(search, function, args) do
    apply(search, function, args)
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp reject_current(conversations, %{current_id: nil}), do: conversations

  defp reject_current(conversations, %{current_id: current_id}) do
    current = to_string(current_id)
    Enum.reject(conversations, &(to_string(&1.conversation_id) == current))
  end

  defp record_conversation(lookup, conversation) do
    conversation = Map.take(conversation, [:conversation_id, :title, :last_message_at])
    key = {:conversation, to_string(conversation.conversation_id)}
    :ets.insert(lookup.table, {key, conversation})
  end

  defp fetch(lookup, key, error) do
    case :ets.lookup(lookup.table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> {:error, error}
    end
  end

  # Ids are recorded as strings. A model can send anything, so only what can be
  # an id is turned into one, and the rest matches nothing.
  defp id_key(id) when is_binary(id) or is_integer(id) or is_atom(id), do: to_string(id)
  defp id_key(_other), do: nil
end
