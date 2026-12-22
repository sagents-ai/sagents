defmodule Sagents.TestingHelpers.TestConversationSearch do
  @moduledoc """
  An in-memory `Sagents.ConversationSearch`.

  The data is in the scope, so a callback that gets another scope finds nothing:

      %{
        test_pid: pid,            # gets {:search_callback, name, args}
        conversations: [%{conversation_id: _, title: _, last_message_at: _, entries: [...]}],
        fail: [:search],          # callbacks that return an error
        raise: [:search],         # callbacks that raise
        report: :tenant           # sends {:process_value, Process.get(:tenant)}
      }

  A conversation matches a query when one of its messages has a word of the
  query. Entries with the role `:activity` (tool calls) or `:resumed` (a
  `resume_work` result) are read, and never match.
  """

  @behaviour Sagents.ConversationSearch

  @impl true
  def search(scope, query, opts) do
    with :ok <- called(scope, :search, [query, opts]) do
      words = query |> String.downcase() |> String.split()

      hits =
        for conversation <- recent(scope, opts),
            conversation.conversation_id not in Keyword.get(opts, :exclude_conversation_ids, []),
            matches =
              Enum.filter(
                conversation.entries,
                &(&1.role in [:user, :assistant] and matches?(&1, words))
              ),
            matches != [] do
          conversation |> Map.delete(:entries) |> Map.merge(%{fragments: matches, score: 1.0})
        end

      {:ok, Enum.take(hits, opts[:limit])}
    end
  end

  @impl true
  def list_recent(scope, opts) do
    with :ok <- called(scope, :list_recent, [opts]) do
      {:ok,
       scope |> recent(opts) |> Enum.take(opts[:limit]) |> Enum.map(&Map.delete(&1, :entries))}
    end
  end

  # The cursor is the number of entries already returned.
  @impl true
  def read_conversation(scope, id, opts) do
    with :ok <- called(scope, :read_conversation, [id, opts]) do
      conversation =
        Enum.find(scope.conversations, &(to_string(&1.conversation_id) == to_string(id)))

      case {conversation, opts[:from]} do
        {nil, _from} ->
          {:error, :not_found}

        {%{entries: entries}, :start} ->
          {:ok, put_cursor(%{conversation | entries: Enum.take(entries, opts[:limit])}, nil)}

        {conversation, _from_end} ->
          skip = opts[:cursor] || 0
          remaining = Enum.drop(conversation.entries, -skip)
          entries = Enum.take(remaining, -opts[:limit])
          next = if length(remaining) > length(entries), do: skip + length(entries)
          {:ok, put_cursor(%{conversation | entries: entries}, next)}
      end
    end
  end

  defp put_cursor(conversation, cursor), do: Map.put(conversation, :next_cursor, cursor)

  defp called(scope, name, args) do
    send(scope.test_pid, {:search_callback, name, args})
    if key = scope[:report], do: send(scope.test_pid, {:process_value, Process.get(key)})

    cond do
      name in Map.get(scope, :fail, []) -> {:error, :unavailable}
      name in Map.get(scope, :raise, []) -> raise "search is broken"
      true -> :ok
    end
  end

  defp recent(scope, opts) do
    scope.conversations
    |> Enum.filter(&(is_nil(opts[:since]) or DateTime.after?(&1.last_message_at, opts[:since])))
    |> Enum.sort_by(& &1.last_message_at, {:desc, DateTime})
  end

  defp matches?(entry, words) do
    text = String.downcase(entry.text)
    Enum.any?(words, &String.contains?(text, &1))
  end
end
