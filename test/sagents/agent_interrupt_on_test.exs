defmodule Sagents.AgentInterruptOnTest do
  @moduledoc """
  The approval rules given to an agent gate its tools, wherever the rules were
  given and however the middleware stack was built.
  """
  use Sagents.BaseCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Function
  alias LangChain.Message
  alias LangChain.Message.ToolCall
  alias Sagents.Agent
  alias Sagents.Middleware.AbilitySetSwitcher
  alias Sagents.Middleware.AskUserQuestion
  alias Sagents.Middleware.HumanInTheLoop
  alias Sagents.Middleware.TodoList
  alias Sagents.State
  alias Sagents.SubAgent
  alias Sagents.TestAbilityMiddleware

  setup :verify_on_exit!

  @default_rule %{allowed_decisions: [:approve, :edit, :reject]}

  defp model, do: ChatAnthropic.new!(%{model: "claude-sonnet-4-6", stream: false})

  # A tool that tells the test process when it runs.
  defp tool(name) do
    test_pid = self()

    Function.new!(%{
      name: name,
      description: "Runs #{name}",
      parameters_schema: %{type: "object", properties: %{}},
      function: fn _args, _context ->
        send(test_pid, {:tool_ran, name})
        {:ok, "#{name} done"}
      end
    })
  end

  defp call(name, args \\ %{}),
    do: ToolCall.new!(%{call_id: "call_#{name}", name: name, arguments: args})

  # The model makes `tool_calls` in one batch, then finishes once it has results.
  defp stub_model(tool_calls) do
    stub(ChatAnthropic, :call, fn _model, messages, _tools ->
      if Enum.any?(messages, &(&1.role == :tool)),
        do: {:ok, [Message.new_assistant!("Done")]},
        else: {:ok, [Message.new_assistant!(%{tool_calls: tool_calls})]}
    end)
  end

  defp user_state, do: State.new!(%{messages: [Message.new_user!("Go ahead")]})

  defp hitl(rules), do: {HumanInTheLoop, interrupt_on: rules}

  defp hitl_entries(agent), do: Enum.filter(agent.middleware, &(&1.module == HumanInTheLoop))

  defp middleware_error(attrs, opts) do
    {result, _log} =
      with_log(fn -> Agent.new(Map.merge(%{model: model()}, attrs), opts) end)

    assert {:error, changeset} = result
    assert [{message, _meta}] = Keyword.get_values(changeset.errors, :middleware)
    message
  end

  describe "replaced default middleware" do
    test "interrupt_on gates the tool until it is approved" do
      stub_model([call("delete_record")])

      {:ok, agent} =
        Agent.new(
          %{model: model(), tools: [tool("delete_record")], middleware: [TodoList]},
          replace_default_middleware: true,
          interrupt_on: %{"delete_record" => true}
        )

      assert {:interrupt, waiting, %{action_requests: [%{tool_name: "delete_record"}]}} =
               Agent.execute(agent, user_state())

      refute_received {:tool_ran, _name}

      assert {:ok, _state} = Agent.resume(agent, waiting, [%{type: :approve}])
      assert_received {:tool_ran, "delete_record"}
      refute_received {:tool_ran, _name}
    end

    test "a sub-agent built from the agent's middleware is gated by the same rules" do
      {:ok, parent} =
        Agent.new(
          %{model: model(), middleware: [TodoList]},
          replace_default_middleware: true,
          interrupt_on: %{"delete_record" => true}
        )

      inherited =
        parent.middleware
        |> SubAgent.subagent_middleware_stack()
        |> Sagents.MiddlewareEntry.to_raw_specs()

      {:ok, child} =
        Agent.new(
          %{model: model(), tools: [tool("delete_record")], middleware: inherited},
          replace_default_middleware: true
        )

      stub_model([call("delete_record")])

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: parent.agent_id,
          instructions: "Delete it",
          agent_config: child
        )

      assert {:interrupt, _subagent} = SubAgent.execute(subagent)
      refute_received {:tool_ran, _name}
    end

    test "nil and an empty map add no approval step" do
      for interrupt_on <- [nil, %{}], replace <- [true, false] do
        {:ok, agent} =
          Agent.new(%{model: model()},
            replace_default_middleware: replace,
            interrupt_on: interrupt_on
          )

        assert hitl_entries(agent) == []
      end
    end
  end

  describe "rules given in more than one place" do
    test "different rules are an error that names the tools" do
      for replace <- [true, false] do
        message =
          middleware_error(%{middleware: [hitl(%{"tool_b" => true})]},
            replace_default_middleware: replace,
            interrupt_on: %{"tool_a" => true}
          )

        assert message =~ "different approval rules"
        assert message =~ ":interrupt_on"
        assert message =~ "tool_a"
        assert message =~ "tool_b"
      end
    end

    test "a different configuration for the same tool is an error naming only that tool" do
      message =
        middleware_error(
          %{
            middleware: [
              hitl(%{"same" => true, "changed" => %{allowed_decisions: [:approve, :reject]}})
            ]
          },
          interrupt_on: %{"same" => true, "changed" => true}
        )

      assert message =~ "changed"
      refute message =~ ~s("same")
    end

    test "two listed entries with different rules are an error" do
      message =
        middleware_error(
          %{middleware: [hitl(%{"tool_a" => true}), hitl(%{"tool_b" => true})]},
          replace_default_middleware: true
        )

      assert message =~ "different approval rules"
    end

    test "the same rules leave one entry, whether shortened or spelled out" do
      for listed <- [%{"delete_record" => true}, %{"delete_record" => @default_rule}],
          replace <- [true, false] do
        {:ok, agent} =
          Agent.new(
            %{model: model(), middleware: [hitl(listed)]},
            replace_default_middleware: replace,
            interrupt_on: %{"delete_record" => true}
          )

        assert [%{config: %{interrupt_on: %{"delete_record" => @default_rule}}}] =
                 hitl_entries(agent)
      end
    end

    test "a prebuilt default stack holding the same rules leaves one entry" do
      rules = %{"delete_record" => true}
      stack = Agent.build_default_middleware(model(), "prebuilt", interrupt_on: rules)

      {:ok, agent} =
        Agent.new(
          %{agent_id: "prebuilt", model: model(), middleware: stack},
          replace_default_middleware: true,
          interrupt_on: rules
        )

      assert [_entry] = hitl_entries(agent)
    end

    test "invalid rules are an error" do
      message =
        middleware_error(%{},
          replace_default_middleware: true,
          interrupt_on: %{"delete_record" => %{recovery: :retry}}
        )

      assert message =~ "invalid :recovery"
    end
  end

  describe "position" do
    test "an approved batch goes on to the question asked in the same batch" do
      question = %{
        "question" => "Which region?",
        "response_type" => "freeform"
      }

      # Without a listed entry, and with one listed ahead of AskUserQuestion.
      for {middleware, index} <-
            Enum.with_index([
              [AskUserQuestion],
              [hitl(%{"delete_record" => true}), AskUserQuestion]
            ]) do
        stub_model([call("delete_record"), call("ask_user", question)])

        {:ok, agent} =
          Agent.new(
            %{
              agent_id: "position-#{index}",
              model: model(),
              tools: [tool("delete_record")],
              middleware: middleware
            },
            interrupt_on: %{"delete_record" => true}
          )

        assert {:interrupt, waiting, %{action_requests: [_request]}} =
                 Agent.execute(agent, user_state())

        refute_received {:tool_ran, _name}

        assert {:interrupt, _state, %{type: :ask_user_question}} =
                 Agent.resume(agent, waiting, [%{type: :approve}])

        assert_received {:tool_ran, "delete_record"}
      end
    end

    test "HumanInTheLoop follows the caller's middleware and every ability set's" do
      {:ok, agent} =
        Agent.new(
          %{model: model(), middleware: [switcher([ability("devices_mw")]), AskUserQuestion]},
          interrupt_on: %{"deploy_package" => true}
        )

      assert List.last(agent.middleware).module == HumanInTheLoop
      assert [_entry] = hitl_entries(agent)
    end
  end

  describe "ability sets" do
    test "a set holding other rules than the ones outside it is an error" do
      # The default id is refused as a duplicate. A custom id is refused for
      # its rules.
      for set_hitl <- [
            hitl(%{"tool_b" => true}),
            {HumanInTheLoop, id: "set_hitl", interrupt_on: %{"tool_b" => true}}
          ] do
        assert middleware_error(%{middleware: [switcher([set_hitl])]},
                 replace_default_middleware: true,
                 interrupt_on: %{"tool_a" => true}
               ) =~ "initialization failed"
      end
    end

    test "two sets may each hold their own rules" do
      sets = %{
        "devices" => set([{HumanInTheLoop, id: "a", interrupt_on: %{"tool_a" => true}}]),
        "billing" => set([{HumanInTheLoop, id: "b", interrupt_on: %{"tool_b" => true}}])
      }

      assert {:ok, agent} =
               Agent.new(
                 %{model: model(), middleware: [{AbilitySetSwitcher, sets: sets}]},
                 replace_default_middleware: true
               )

      assert [_devices, _billing] = hitl_entries(agent)
    end
  end

  describe "configured sub-agents" do
    defp subagent_config(attrs) do
      SubAgent.Config.new!(
        Map.merge(
          %{
            name: "cleaner",
            description: "Cleans up",
            instructions: "Clean up",
            tools: [tool("tool_a"), tool("tool_b")]
          },
          attrs
        )
      )
    end

    test "the sub-agent's own interrupt_on is applied" do
      config = subagent_config(%{interrupt_on: %{"tool_a" => true}})

      assert {:ok, %{"cleaner" => agent}} = SubAgent.build_agent_map([config], model())
      assert [%{config: %{interrupt_on: %{"tool_a" => _rule}}}] = hitl_entries(agent)
    end

    test "different rules in its middleware and its interrupt_on are an error" do
      config =
        subagent_config(%{
          middleware: [hitl(%{"tool_b" => true})],
          interrupt_on: %{"tool_a" => true}
        })

      {result, _log} = with_log(fn -> SubAgent.build_agent_map([config], model()) end)

      assert {:error, reason} = result
      assert reason =~ "different approval rules"
    end
  end

  defp switcher(middleware),
    do: {AbilitySetSwitcher, sets: %{"devices" => set(middleware)}}

  defp set(middleware),
    do: %{name: "Set", when_to_use: "Work on this area.", middleware: middleware}

  defp ability(id),
    do: {TestAbilityMiddleware, id: id, tools: [], prompt: "Fragment.", test_pid: self()}
end
