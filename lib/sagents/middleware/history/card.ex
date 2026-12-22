defmodule Sagents.Middleware.History.Card do
  @moduledoc false

  # A short description of a past conversation, for a sub-agent choosing
  # between several.
  #
  # A title comes from the first message and goes stale as a conversation moves
  # on, and a search excerpt shows only why a conversation matched. A card shows
  # how the conversation began, how it ended, and what was done in it.
  #
  # How it began is the first few user messages, not the first alone: a first
  # message is often a greeting or a test, and the one that says what the work
  # is comes after it.

  # A message is cut to about this many characters, at a word boundary.
  @message_chars 200
  @opening_chars 120
  @openings 3
  @matched_chars 150
  # The text of one card, with every field counted.
  @budget 1_200

  @doc """
  Builds a card.

  `summary` has the conversation's `conversation_id`, `title` and
  `last_message_at`. `entries` are what was read of it, oldest first, with
  activity entries that have their line as `text`. Only user and assistant
  messages and activity are shown. `fragments` are the search matches: `nil` for
  a conversation that was listed, not searched.
  """
  @spec new(map(), [map()], [map()] | nil) :: map()
  def new(summary, entries, fragments) do
    user = Enum.filter(entries, &(&1.role == :user))
    openings = Enum.take(user, @openings)
    latest_user = List.last(user)
    latest_assistant = entries |> Enum.filter(&(&1.role == :assistant)) |> List.last()

    latest =
      %{
        user: unless(opening?(latest_user, openings), do: cut_entry(latest_user)),
        assistant: cut_entry(latest_assistant)
      }
      |> reject_nil()

    %{
      conversation_id: to_string(summary.conversation_id),
      title: summary.title,
      started_at: started_at(entries),
      last_message_at: summary.last_message_at,
      openings: Enum.map(openings, &cut(&1.text, @opening_chars)),
      latest: if(latest == %{}, do: nil, else: latest),
      matched: matched(fragments),
      activity: activity(entries)
    }
    |> fit()
    |> reject_nil()
  end

  defp opening?(nil, _openings), do: true

  defp opening?(entry, openings),
    do: Enum.any?(openings, &(&1.display_message_id == entry.display_message_id))

  defp started_at([first | _rest]), do: first.inserted_at
  defp started_at([]), do: nil

  defp cut_entry(nil), do: nil
  defp cut_entry(entry), do: cut(entry.text, @message_chars)

  defp matched(nil), do: nil
  defp matched([]), do: "the title only"
  defp matched([best | _rest]), do: "#{best.role}: #{cut(one_line(best.text), @matched_chars)}"

  # The same line once, with how often it happened, in the order first seen.
  defp activity(entries) do
    lines = for %{role: :activity, text: line} <- entries, do: line
    counts = Enum.frequencies(lines)

    lines
    |> Enum.uniq()
    |> Enum.map(fn line ->
      if counts[line] == 1, do: line, else: "#{line} (#{counts[line]} times)"
    end)
  end

  # Over its budget, a card loses its oldest activity first, then the matched
  # line, then its openings from the last. The first opening always stays.
  defp fit(card, left_out \\ 0) do
    cond do
      size(card) <= @budget ->
        card

      card.activity != [] ->
        [_oldest | rest] = card.activity
        fit(%{card | activity: rest}, left_out + 1)

      card.matched ->
        fit(%{card | matched: nil}, left_out)

      length(card.openings) > 1 ->
        fit(%{card | openings: Enum.drop(card.openings, -1)}, left_out)

      true ->
        card
    end
    |> note_left_out(left_out)
  end

  defp note_left_out(card, 0), do: card
  defp note_left_out(%{activity: []} = card, _count), do: card

  defp note_left_out(%{activity: activity} = card, count) do
    if String.starts_with?(hd(activity), "... and "),
      do: card,
      else: %{card | activity: ["... and #{count} earlier actions" | activity]}
  end

  defp size(card) do
    texts =
      [card.title, card.matched] ++
        card.openings ++
        Map.values(card.latest || %{}) ++ card.activity

    texts |> Enum.reject(&is_nil/1) |> Enum.map(&String.length/1) |> Enum.sum()
  end

  @doc """
  Cuts `text` to about `chars` characters, at a word boundary, and notes how
  long the whole is.
  """
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, chars) do
    text = String.trim(text)

    if String.length(text) <= chars do
      text
    else
      start = String.slice(text, 0, chars)

      start =
        case Regex.run(~r/^(.*\S)\s/su, start) do
          [_match, words] -> words
          nil -> start
        end

      words = text |> String.split() |> length()
      "#{start}... (#{format_count(words)} words)"
    end
  end

  defp one_line(text), do: text |> String.split() |> Enum.join(" ")

  defp format_count(count) do
    count
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp reject_nil(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
end
