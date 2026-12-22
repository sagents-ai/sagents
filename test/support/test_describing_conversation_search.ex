defmodule Sagents.TestingHelpers.TestDescribingConversationSearch do
  @moduledoc """
  `Sagents.TestingHelpers.TestConversationSearch`, with a
  `describe_tool_call/2` that names a tool call's `path` argument, and gives
  `nil` for a call without one.
  """

  @behaviour Sagents.ConversationSearch

  alias Sagents.TestingHelpers.TestConversationSearch

  @impl true
  defdelegate search(scope, query, opts), to: TestConversationSearch

  @impl true
  defdelegate list_recent(scope, opts), to: TestConversationSearch

  @impl true
  defdelegate read_conversation(scope, id, opts), to: TestConversationSearch

  @impl true
  def describe_tool_call("write_file", %{"path" => path}), do: "Changed #{path}"
  def describe_tool_call("read_file", %{"path" => path}), do: "Read #{path}"
  def describe_tool_call(_name, _arguments), do: nil
end
