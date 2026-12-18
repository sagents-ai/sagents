defmodule Sagents.TestingHelpers.TestResearchMiddleware do
  @moduledoc """
  A middleware with a `research` tool that runs sub-agents through
  `Sagents.Middleware.SubAgent.start_subagent/5`, the way its documentation
  shows. Each sub-agent ends by calling `submit_findings`.

  ## Options

  - `:parallel` - how many sub-agents one `research` call starts. Default `1`.
  """

  @behaviour Sagents.Middleware

  alias LangChain.Function
  alias LangChain.Message.ToolResult
  alias Sagents.Middleware.SubAgent, as: SubAgentMiddleware
  alias Sagents.SubAgent

  @impl true
  def init(opts) do
    researcher =
      SubAgent.Config.new!(%{
        name: "researcher",
        description: "Researches one topic",
        instructions: "You research things slowly.",
        tools: [submit_tool()],
        until_tool_success: "submit_findings"
      })

    with {:ok, subagent_config} <-
           SubAgentMiddleware.init(
             agent_id: Keyword.fetch!(opts, :agent_id),
             model: Keyword.fetch!(opts, :model),
             subagents: [researcher]
           ) do
      {:ok, %{subagent: subagent_config, parallel: Keyword.get(opts, :parallel, 1)}}
    end
  end

  @impl true
  def tools(config) do
    [
      Function.new!(%{
        name: "research",
        description: "Research a topic",
        parameters_schema: %{
          type: "object",
          properties: %{"topic" => %{type: "string"}},
          required: ["topic"]
        },
        async: true,
        function: &research(&1, &2, config)
      })
    ]
  end

  defp research(%{"topic" => topic}, context, %{parallel: 1} = config) do
    case SubAgentMiddleware.start_subagent(topic, "researcher", %{}, context, config.subagent) do
      {:ok, _text, %ToolResult{processed_content: findings}} ->
        {:ok, "Found #{length(findings)} sources", findings}

      other ->
        other
    end
  end

  defp research(args, context, config) do
    1..config.parallel
    |> Enum.map(fn _n ->
      Task.async(fn -> research(args, context, %{config | parallel: 1}) end)
    end)
    |> Task.await_many(:infinity)
    |> hd()
  end

  defp submit_tool do
    Function.new!(%{
      name: "submit_findings",
      description: "Submit the findings",
      parameters_schema: %{
        type: "object",
        properties: %{"findings" => %{type: "array", items: %{type: "string"}}},
        required: ["findings"]
      },
      function: fn %{"findings" => findings}, _context ->
        {:ok, "Submitted", Enum.map(findings, &{:finding, &1})}
      end
    })
  end
end
