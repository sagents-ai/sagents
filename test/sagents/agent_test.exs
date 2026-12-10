defmodule Sagents.AgentTest do
  use Sagents.BaseCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias Sagents.{Agent, Middleware, State}
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.ChatModels.ChatOpenAI
  alias LangChain.ChatModels.ChatReqLLM
  alias LangChain.Message
  alias LangChain.Message.ToolCall
  alias LangChain.Message.ToolResult
  alias Sagents.MiddlewareEntry
  alias Sagents.Message.DisplayHelpers
  alias LangChain.Chains.LLMChain
  alias LangChain.LangChainError

  # Test middleware for composition testing

  defmodule TestMiddleware1 do
    @behaviour Middleware

    @impl true
    def init(opts) do
      {:ok, %{name: Keyword.get(opts, :name, "test1")}}
    end

    @impl true
    def system_prompt(config) do
      "Prompt from #{config.name}"
    end

    @impl true
    def tools(_config) do
      [
        LangChain.Function.new!(%{
          name: "tool1",
          description: "Test tool 1",
          function: fn _args, _params -> {:ok, "result1"} end
        })
      ]
    end

    @impl true
    def before_model(state, config) do
      calls = Map.get(state, :before_calls, [])
      {:ok, Map.put(state, :before_calls, calls ++ [config.name])}
    end

    @impl true
    def after_model(state, config) do
      calls = Map.get(state, :after_calls, [])
      {:ok, Map.put(state, :after_calls, calls ++ [config.name])}
    end
  end

  defmodule TestMiddleware2 do
    @behaviour Middleware

    @impl true
    def init(opts) do
      {:ok, %{name: Keyword.get(opts, :name, "test2")}}
    end

    @impl true
    def system_prompt(config) do
      "Another prompt from #{config.name}"
    end

    @impl true
    def tools(_config) do
      [
        LangChain.Function.new!(%{
          name: "tool2",
          description: "Test tool 2",
          function: fn _args, _params -> {:ok, "result2"} end
        })
      ]
    end

    @impl true
    def before_model(state, config) do
      calls = Map.get(state, :before_calls, [])
      {:ok, Map.put(state, :before_calls, calls ++ [config.name])}
    end

    @impl true
    def after_model(state, config) do
      calls = Map.get(state, :after_calls, [])
      {:ok, Map.put(state, :after_calls, calls ++ [config.name])}
    end
  end

  defmodule ErrorMiddleware do
    @behaviour Middleware

    @impl true
    def before_model(_state, _config) do
      {:error, "before_model failed"}
    end
  end

  # Registers a LangChain callback (`on_message_processed`) via `callbacks/1`.
  # Such callbacks only fire if their handler map is added to the LLMChain — the
  # behavior `Agent.execute/3` is responsible for when no callbacks are passed.
  defmodule CallbackRecordingMiddleware do
    @behaviour Middleware

    @impl true
    def init(opts), do: {:ok, %{pid: Keyword.fetch!(opts, :pid)}}

    @impl true
    def system_prompt(_config), do: ""

    @impl true
    def tools(_config), do: []

    @impl true
    def callbacks(config) do
      %{on_message_processed: fn _chain, _message -> send(config.pid, :mw_callback_fired) end}
    end
  end

  describe "new/1" do
    test "creates agent with required model" do
      assert {:ok, agent} = Agent.new(%{model: mock_model()})
      assert %Agent{} = agent
      assert agent.model != nil
      # System prompt now includes TodoList middleware prompt
      assert agent.assembled_system_prompt =~ "write_todos"
    end

    test "requires model parameter" do
      {:error, changeset} = Agent.new(%{})
      assert {"can't be blank", _opts} = changeset.errors[:model]
    end

    test "creates agent with system prompt" do
      {:ok, agent} = Agent.new(%{model: mock_model(), base_system_prompt: "You are helpful."})
      # System prompt includes user prompt + TodoList middleware
      assert agent.assembled_system_prompt =~ "You are helpful"
      assert agent.assembled_system_prompt =~ "write_todos"
    end

    test "creates agent with custom name" do
      {:ok, agent} = Agent.new(%{model: mock_model(), name: "my-agent"})
      assert agent.name == "my-agent"
    end

    test "creates agent with tools" do
      tool =
        LangChain.Function.new!(%{
          name: "custom_tool",
          description: "A custom tool",
          function: fn _args, _params -> {:ok, "result"} end
        })

      {:ok, agent} = Agent.new(%{model: mock_model(), tools: [tool]})

      # Now includes custom tool + write_todos (TodoList) + 7 filesystem tools (list_files, read_file, create_file, replace_file_text, find_in_file, delete_file, move_file) + SubAgents
      assert length(agent.tools) == 10
      tool_names = Enum.map(agent.tools, & &1.name)
      assert "custom_tool" in tool_names
      assert "write_todos" in tool_names
      assert "list_files" in tool_names
      assert "read_file" in tool_names
      assert "task" in tool_names
    end
  end

  describe "new!/1" do
    test "creates agent successfully" do
      agent = Agent.new!(%{model: mock_model()})
      assert %Agent{} = agent
    end

    test "raises on error" do
      assert_raise LangChain.LangChainError, fn ->
        Agent.new!(%{})
      end
    end
  end

  describe "middleware composition - default behavior" do
    test "appends user middleware to defaults" do
      # Defaults include TodoList, Filesystem, Summarization, and PatchToolCalls
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          middleware: [TestMiddleware1]
        })

      # Default middleware (TodoList + Filesystem + SubAgents + Summarization + PatchToolCalls) + TestMiddleware1 = 6
      assert length(agent.middleware) == 6
    end

    test "collects system prompts from middleware" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          base_system_prompt: "Base prompt",
          middleware: [
            {TestMiddleware1, [name: "first"]},
            {TestMiddleware2, [name: "second"]}
          ]
        })

      assert agent.assembled_system_prompt =~ "Base prompt"
      assert agent.assembled_system_prompt =~ "Prompt from first"
      assert agent.assembled_system_prompt =~ "Another prompt from second"
    end

    test "collects tools from middleware" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          middleware: [TestMiddleware1, TestMiddleware2]
        })

      # write_todos + 7 filesystem tools + tool1 + tool2 + SubAgents = 11
      assert length(agent.tools) == 11
      tool_names = Enum.map(agent.tools, & &1.name)
      assert "write_todos" in tool_names
      assert "list_files" in tool_names
      assert "tool1" in tool_names
      assert "tool2" in tool_names
      assert "task" in tool_names
    end

    test "combines user tools with middleware tools" do
      user_tool =
        LangChain.Function.new!(%{
          name: "user_tool",
          description: "User tool",
          function: fn _args, _params -> {:ok, "result"} end
        })

      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          tools: [user_tool],
          middleware: [TestMiddleware1]
        })

      # user_tool + write_todos + 7 filesystem tools + tool1 + SubAgents = 11
      assert length(agent.tools) == 11
      tool_names = Enum.map(agent.tools, & &1.name)
      assert "write_todos" in tool_names
      assert "user_tool" in tool_names
      assert "tool1" in tool_names
      assert "list_files" in tool_names
      assert "delete_file" in tool_names
      assert "task" in tool_names
    end
  end

  describe "new/2 options passed as attributes" do
    test "raises when replace_default_middleware is in the attributes map" do
      assert_raise ArgumentError, ~r/:replace_default_middleware/, fn ->
        Agent.new(%{model: mock_model(), replace_default_middleware: true})
      end
    end

    test "raises from new!/2 as well" do
      assert_raise ArgumentError, ~r/:filesystem_opts/, fn ->
        Agent.new!(%{model: mock_model(), filesystem_opts: [long_term_memory: true]})
      end
    end

    test "raises for string keys" do
      assert_raise ArgumentError, ~r/:interrupt_on/, fn ->
        Agent.new(%{"model" => mock_model(), "interrupt_on" => %{"write_file" => true}})
      end
    end

    test "names every misplaced option" do
      error =
        assert_raise ArgumentError, fn ->
          Agent.new(%{model: mock_model(), todo_opts: [], subagent_opts: []})
        end

      assert error.message =~ ":todo_opts"
      assert error.message =~ ":subagent_opts"
    end

    test "options in the second argument take effect" do
      assert {:ok, %Agent{middleware: []}} =
               Agent.new(%{model: mock_model()}, replace_default_middleware: true)
    end
  end

  describe "middleware composition - replace defaults" do
    test "uses only provided middleware when replace_default_middleware is true" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: [TestMiddleware1]
          },
          replace_default_middleware: true
        )

      assert length(agent.middleware) == 1
      %MiddlewareEntry{module: module} = hd(agent.middleware)
      assert module == TestMiddleware1
    end

    test "empty middleware when replace_default_middleware is true and no middleware provided" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: []
          },
          replace_default_middleware: true
        )

      assert agent.middleware == []
      assert agent.tools == []
      assert agent.assembled_system_prompt == ""
    end
  end

  describe "middleware initialization errors" do
    # Regression: previously, when a middleware's init/1 returned {:error, _}
    # the changeset got an error added but `assemble_full_system_prompt/1` and
    # `collect_all_tools/1` continued running against the un-normalized cast
    # value (raw {Module, opts} tuples), crashing with FunctionClauseError.
    # Both functions now short-circuit on invalid changesets, so the original
    # init error reaches the caller intact.
    test "Agent.new returns {:error, changeset} when a middleware init/1 fails" do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Agent.new(
                 %{
                   model: mock_model(),
                   middleware: [
                     {Sagents.Middleware.FileSystem,
                      [agent_id: "test", enabled_tools: ["bogus_tool_name"]]}
                   ]
                 },
                 replace_default_middleware: true
               )

      refute changeset.valid?
      assert {message, _opts} = changeset.errors[:middleware]
      assert message =~ "initialization failed"
      assert message =~ "bogus_tool_name"
      assert message =~ "find_in_file"
    end

    test "Agent.new logs middleware init failures so hosts see the cause without inspecting the changeset" do
      log =
        capture_log(fn ->
          {:error, _changeset} =
            Agent.new(
              %{
                model: mock_model(),
                middleware: [
                  {Sagents.Middleware.FileSystem,
                   [agent_id: "test", enabled_tools: ["bogus_tool_name"]]}
                ]
              },
              replace_default_middleware: true
            )
        end)

      assert log =~ "Middleware initialization failed"
      assert log =~ "Sagents.Middleware.FileSystem"
      assert log =~ "bogus_tool_name"
    end

    test "Agent.new! raises with a useful message when a middleware init/1 fails" do
      assert_raise LangChainError, ~r/bogus_tool_name/, fn ->
        Agent.new!(
          %{
            model: mock_model(),
            middleware: [
              {Sagents.Middleware.FileSystem,
               [agent_id: "test", enabled_tools: ["bogus_tool_name"]]}
            ]
          },
          replace_default_middleware: true
        )
      end
    end

    test "creates agent with max_runs" do
      {:ok, agent} = Agent.new(%{model: mock_model(), max_runs: 100})
      assert agent.max_runs == 100
    end

    test "max_runs defaults to nil" do
      {:ok, agent} = Agent.new(%{model: mock_model()})
      assert agent.max_runs == nil
    end

    test "creates agent with max_retry_count" do
      {:ok, agent} = Agent.new(%{model: mock_model(), max_retry_count: 6})
      assert agent.max_retry_count == 6
    end

    test "max_retry_count must be a positive integer" do
      for value <- [0, -1] do
        assert {:error, changeset} = Agent.new(%{model: mock_model(), max_retry_count: value})
        assert {"must be greater than %{number}", _opts} = changeset.errors[:max_retry_count]
      end
    end

    test "a built chain carries max_retry_count" do
      {:ok, agent} = Agent.new(%{model: mock_model(), max_retry_count: 6})
      {:ok, chain} = Agent.build_chain(agent, [], State.new!(), nil)
      assert chain.max_retry_count == 6
    end

    test "a built chain keeps LLMChain's default max_retry_count when unset" do
      {:ok, agent} = Agent.new(%{model: mock_model()})
      {:ok, chain} = Agent.build_chain(agent, [], State.new!(), nil)
      assert chain.max_retry_count == 3
    end

    test "a built chain carries max_refusal_count" do
      {:ok, agent} = Agent.new(%{model: mock_model(), max_refusal_count: 6})
      assert agent.max_refusal_count == 6
      {:ok, chain} = Agent.build_chain(agent, [], State.new!(), nil)
      assert chain.max_refusal_count == 6
    end

    test "a built chain has no refusal limit when max_refusal_count is unset" do
      {:ok, agent} = Agent.new(%{model: mock_model()})
      {:ok, chain} = Agent.build_chain(agent, [], State.new!(), nil)
      assert chain.max_refusal_count == nil
    end

    test "max_refusal_count must be a positive integer" do
      assert {:error, changeset} = Agent.new(%{model: mock_model(), max_refusal_count: 0})
      assert changeset.errors[:max_refusal_count]
    end
  end

  describe "system_prompt_cache_control" do
    @cache_control %{"type" => "ephemeral", "ttl" => "1h"}

    defp cached_agent(attrs) do
      Agent.new!(
        Map.merge(
          %{
            model: mock_model(),
            base_system_prompt: "Shared instructions",
            middleware: [{TestMiddleware1, [name: "per-user"]}],
            system_prompt_cache_control: @cache_control
          },
          attrs
        ),
        replace_default_middleware: true
      )
    end

    defp system_message(agent) do
      {:ok, chain} = Agent.build_chain(agent, [], State.new!(), nil)
      Enum.find(chain.messages, &(&1.role == :system))
    end

    test "puts the breakpoint on the base prompt and sends middleware prompts after it" do
      assert %Message{content: [base, rest]} = system_message(cached_agent(%{}))

      assert base.content == "Shared instructions"
      assert base.options[:cache_control] == @cache_control
      assert rest.content == "\n\nPrompt from per-user"
      refute rest.options[:cache_control]
    end

    test "splits the system prompt without changing its text" do
      cached = system_message(cached_agent(%{}))
      plain = system_message(cached_agent(%{system_prompt_cache_control: nil}))

      assert Enum.map_join(cached.content, & &1.content) ==
               Enum.map_join(plain.content, & &1.content)
    end

    test "sends one content part when unset" do
      assert %Message{content: [%{content: "Shared instructions\n\nPrompt from per-user"}]} =
               system_message(cached_agent(%{system_prompt_cache_control: nil}))
    end

    test "sends one content part without a breakpoint when the model isn't ChatAnthropic" do
      agent = cached_agent(%{model: ChatOpenAI.new!(%{model: "gpt-4o"})})

      assert %Message{
               content: [
                 %{content: "Shared instructions\n\nPrompt from per-user", options: options}
               ]
             } =
               system_message(agent)

      refute options[:cache_control]
    end

    test "sends one content part without a breakpoint when a fallback model isn't ChatAnthropic" do
      agent = cached_agent(%{fallback_models: [ChatOpenAI.new!(%{model: "gpt-4o"})]})

      assert %Message{
               content: [
                 %{content: "Shared instructions\n\nPrompt from per-user", options: options}
               ]
             } =
               system_message(agent)

      refute options[:cache_control]
    end

    test "puts the breakpoint on the base prompt for a ChatReqLLM Anthropic model" do
      for spec <- [
            "anthropic:claude-sonnet-4-5",
            "amazon_bedrock:us.anthropic.claude-sonnet-4-5-20250929-v1:0"
          ] do
        agent = cached_agent(%{model: ChatReqLLM.new!(%{model: spec})})

        assert %Message{content: [base, rest]} = system_message(agent)
        assert base.content == "Shared instructions"
        assert base.options[:cache_control] == @cache_control
        assert rest.content == "\n\nPrompt from per-user"
        refute rest.options[:cache_control]
      end
    end

    test "puts the breakpoint on the base prompt with ChatAnthropic and ChatReqLLM Anthropic fallbacks" do
      agent =
        cached_agent(%{
          fallback_models: [ChatReqLLM.new!(%{model: "anthropic:claude-haiku-4-5"})]
        })

      assert %Message{content: [%{options: options}, _rest]} = system_message(agent)
      assert options[:cache_control] == @cache_control
    end

    test "sends one content part without a breakpoint for a ChatReqLLM non-Anthropic model" do
      agent = cached_agent(%{model: ChatReqLLM.new!(%{model: "openai:gpt-4o"})})

      assert %Message{
               content: [
                 %{content: "Shared instructions\n\nPrompt from per-user", options: options}
               ]
             } =
               system_message(agent)

      refute options[:cache_control]
    end

    test "sends one content part without a breakpoint when a ChatReqLLM fallback isn't Anthropic" do
      agent =
        cached_agent(%{fallback_models: [ChatReqLLM.new!(%{model: "google:gemini-2.5-flash"})]})

      assert %Message{content: [%{options: options}]} = system_message(agent)
      refute options[:cache_control]
    end

    test "places the breakpoint on the base prompt's block in the req_llm Anthropic request" do
      agent = cached_agent(%{model: ChatReqLLM.new!(%{model: "anthropic:claude-sonnet-4-5"})})
      {:ok, chain} = Agent.build_chain(agent, [], State.new!(), nil)

      context =
        chain.messages
        |> Enum.flat_map(&ChatReqLLM.message_to_req_llm_messages/1)
        |> ReqLLM.Context.new()

      assert %{system: [base, rest]} =
               ReqLLM.Providers.Anthropic.Context.encode_request(context, %{
                 model: "claude-sonnet-4-5"
               })

      assert %{type: "text", text: "Shared instructions", cache_control: @cache_control} = base
      assert %{type: "text", text: "\n\nPrompt from per-user"} = rest
      refute Map.has_key?(rest, :cache_control)
    end

    test "puts the breakpoint on the base prompt in the active ability set's prompt" do
      fragment_mw = fn id, prompt ->
        {Sagents.TestAbilityMiddleware, id: id, tools: [], prompt: prompt}
      end

      agent =
        cached_agent(%{
          middleware: [
            {Sagents.Middleware.AbilitySetSwitcher,
             sets: %{
               "billing" => %{
                 name: "Billing",
                 when_to_use: "Invoices.",
                 middleware: [fragment_mw.("billing_mw", "Billing fragment.")]
               },
               "devices" => %{
                 name: "Devices",
                 when_to_use: "Devices.",
                 middleware: [fragment_mw.("devices_mw", "Devices fragment.")]
               }
             }}
          ]
        })

      state = State.new!(%{metadata: %{"active_ability_set" => "billing"}})
      {:ok, chain} = Agent.build_chain(agent, [], state, nil)

      assert %Message{content: [base, rest]} = Enum.find(chain.messages, &(&1.role == :system))
      assert base.content == "Shared instructions"
      assert base.options[:cache_control] == @cache_control
      assert rest.content =~ "Billing fragment."
    end

    test "sends one part when no middleware adds a prompt" do
      agent =
        Agent.new!(
          %{
            model: mock_model(),
            base_system_prompt: "Shared instructions",
            system_prompt_cache_control: true
          },
          replace_default_middleware: true
        )

      assert %Message{content: [%{content: "Shared instructions", options: options}]} =
               system_message(agent)

      assert options[:cache_control] == true
    end

    test "sends no breakpoint without a base prompt" do
      agent = cached_agent(%{base_system_prompt: nil})

      assert %Message{content: [%{content: "Prompt from per-user", options: options}]} =
               system_message(agent)

      refute options[:cache_control]
    end

    test "places the breakpoint on the base prompt's block in the Anthropic request" do
      {:ok, chain} = Agent.build_chain(cached_agent(%{}), [], State.new!(), nil)

      assert %{system: [base, rest]} = ChatAnthropic.for_api(chain.llm, chain.messages, [])

      assert base == %{
               "type" => "text",
               "text" => "Shared instructions",
               "cache_control" => @cache_control
             }

      refute Map.has_key?(rest, "cache_control")
    end

    test "must be true or a map" do
      assert {:error, changeset} =
               Agent.new(%{model: mock_model(), system_prompt_cache_control: "1h"})

      assert changeset.errors[:system_prompt_cache_control]
    end
  end

  describe "execute/2" do
    setup do
      # Mock ChatAnthropic.call to return a simple response
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Mock response")]}
      end)

      :ok
    end

    test "executes with empty middleware" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model()
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, result_state} = Agent.execute(agent, initial_state)
      assert %State{} = result_state
      # Mock execution adds an assistant message
      assert length(result_state.messages) == 2
      assert Enum.at(result_state.messages, 1).role == :assistant
    end

    test "puts a tool_context conversation_id on a state that has none" do
      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), tool_context: %{conversation_id: "from-host"}},
          replace_default_middleware: true
        )

      state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, result_state} = Agent.execute(agent, state)
      assert result_state.conversation_id == "from-host"
    end

    test "keeps the state's own conversation_id over the tool_context's" do
      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), tool_context: %{conversation_id: "from-host"}},
          replace_default_middleware: true
        )

      state = State.new!(%{conversation_id: "conv-1", messages: [Message.new_user!("Hello")]})

      assert {:ok, result_state} = Agent.execute(agent, state)
      assert result_state.conversation_id == "conv-1"
    end

    test "applies before_model hooks in order" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          middleware: [
            {TestMiddleware1, [name: "first"]},
            {TestMiddleware2, [name: "second"]}
          ]
        })

      initial_state = State.new!(%{messages: [Message.new_user!("Test")]})

      assert {:ok, result_state} = Agent.execute(agent, initial_state)
      assert result_state.before_calls == ["first", "second"]
    end

    test "applies after_model hooks in reverse order" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          middleware: [
            {TestMiddleware1, [name: "first"]},
            {TestMiddleware2, [name: "second"]}
          ]
        })

      initial_state = State.new!(%{messages: [Message.new_user!("Test")]})

      assert {:ok, result_state} = Agent.execute(agent, initial_state)
      # After hooks applied in reverse
      assert result_state.after_calls == ["second", "first"]
    end

    test "returns error if before_model hook fails" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          middleware: [ErrorMiddleware]
        })

      initial_state = State.new!(%{messages: [Message.new_user!("Test")]})

      assert {:error, "before_model failed"} = Agent.execute(agent, initial_state)
    end

    test "state flows through all hooks" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          middleware: [
            {TestMiddleware1, [name: "mw1"]},
            {TestMiddleware2, [name: "mw2"]}
          ]
        })

      initial_state = State.new!(%{messages: [Message.new_user!("Test")]})

      assert {:ok, result_state} = Agent.execute(agent, initial_state)

      # Verify hooks were called
      assert result_state.before_calls == ["mw1", "mw2"]
      assert result_state.after_calls == ["mw2", "mw1"]

      # Verify original messages preserved
      first_message = Enum.at(result_state.messages, 0)
      assert first_message.role == :user
      assert Message.ContentPart.content_to_string(first_message.content) == "Test"

      # Verify mock response added
      assert Enum.at(result_state.messages, 1).role == :assistant
    end

    test "propagates {:pause, state} from mode" do
      # Use a mode that always returns {:pause, chain} to simulate
      # infrastructure pause (e.g., node draining)
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            mode: Sagents.Test.PauseMode
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:pause, paused_state} = Agent.execute(agent, initial_state)
      assert %State{} = paused_state
      # Original message preserved, no assistant response added (paused before completion)
      assert [%{role: :user}] = paused_state.messages
      # A pause without a cause keeps the nil default
      assert paused_state.pause_reason == nil
    end

    test "carries the pause cause from custom_context.pause_reason onto the state" do
      # The only supported shape: reason folded into custom_context (what
      # Sagents.Mode.Steps.normalize_pause/1 produces) with a 2-tuple pause
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            mode: Sagents.Test.PauseContextMode
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:pause, paused_state} = Agent.execute(agent, initial_state)
      assert paused_state.pause_reason == %{cause: :store_unreachable}
      # The reason rides the state; the messages are untouched by the pause
      assert [%{role: :user}] = paused_state.messages
    end

    test "forwards max_runs from agent struct to mode" do
      # Agent with max_runs: 1 should error after a single LLM call that triggers tool use
      tool =
        LangChain.Function.new!(%{
          name: "test_tool",
          description: "A test tool",
          function: fn _args, _context -> {:ok, "done"} end
        })

      # LLM always requests tool call, forcing a loop
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           Message.new_assistant!(%{
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_#{:erlang.unique_integer([:positive])}",
                 name: "test_tool",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [tool],
            max_runs: 1
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, %LangChainError{type: "exceeded_max_runs"}} =
               Agent.execute(agent, initial_state)
    end

    test "max_runs in execute opts overrides agent struct" do
      # Agent struct has max_runs: 100 but execute opts set max_runs: 1
      tool =
        LangChain.Function.new!(%{
          name: "test_tool",
          description: "A test tool",
          function: fn _args, _context -> {:ok, "done"} end
        })

      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           Message.new_assistant!(%{
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_#{:erlang.unique_integer([:positive])}",
                 name: "test_tool",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [tool],
            max_runs: 100
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      # Override with a low limit via execute opts
      assert {:error, %LangChainError{type: "exceeded_max_runs"}} =
               Agent.execute(agent, initial_state, max_runs: 1)
    end

    test "max_runs exceeded logs warning and returns user-friendly message" do
      tool =
        LangChain.Function.new!(%{
          name: "test_tool",
          description: "A test tool",
          function: fn _args, _context -> {:ok, "done"} end
        })

      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           Message.new_assistant!(%{
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_#{:erlang.unique_integer([:positive])}",
                 name: "test_tool",
                 arguments: %{}
               })
             ]
           })
         ]}
      end)

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [tool],
            max_runs: 1
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      log =
        capture_log(fn ->
          assert {:error, %LangChainError{type: "exceeded_max_runs"} = error} =
                   Agent.execute(agent, initial_state)

          assert error.message ==
                   "Max number of automated turns reached. You may continue if desired."
        end)

      assert log =~ "exceeded max_runs limit"
      assert log =~ "Set :max_runs on the Agent struct"
    end
  end

  describe "execute/2 when the stream died" do
    # A chain whose stream dies still returns {:ok, chain}: the partial message
    # is on the chain and no error is raised. Agent turns that into
    # {:error, error} so the caller is not handed a silently truncated turn as a
    # success. Both shapes the supported LangChain range records a dead stream
    # in have to be recognized.

    test "returns the error for a message carrying :stream_error" do
      error = LangChainError.exception(type: "overloaded", message: "busy")

      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           %Message{
             role: :assistant,
             content: "Partial answ",
             status: :stream_error,
             metadata: %{streaming_error: error}
           }
         ]}
      end)

      {:ok, agent} = Agent.new(%{model: mock_model()}, replace_default_middleware: true)
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, %LangChainError{type: "overloaded"}} =
               Agent.execute(agent, initial_state)
    end

    test "returns the error for a message carrying :cancelled plus the error" do
      error = LangChainError.exception(type: "overloaded", message: "busy")

      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           %Message{
             role: :assistant,
             content: "Partial answ",
             status: :cancelled,
             metadata: %{streaming_error: error}
           }
         ]}
      end)

      {:ok, agent} = Agent.new(%{model: mock_model()}, replace_default_middleware: true)
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, %LangChainError{type: "overloaded"}} =
               Agent.execute(agent, initial_state)
    end

    test "returns the error when the run carried a result alongside the chain" do
      # Modes like until_tool return {:ok, chain, extra} rather than
      # {:ok, chain}. The dead-stream check has to apply to every successful
      # shape, not only the two-element one.
      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), mode: __MODULE__.DeadStreamThreeTupleMode},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, %LangChainError{type: "overloaded"}} =
               Agent.execute(agent, initial_state)
    end

    test "a healthy run carrying a result keeps its extra payload" do
      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), mode: __MODULE__.HealthyThreeTupleMode},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, %State{}, %ToolResult{name: "search"}} =
               Agent.execute(agent, initial_state)
    end

    test "a message that stopped for length ends the run as an error" do
      # A response cut off by the output token cap or context window is not the
      # model's finished turn, and any tool calls in it may be partial.
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [%Message{role: :assistant, content: "Partial answ", status: :length}]}
      end)

      {:ok, agent} = Agent.new(%{model: mock_model()}, replace_default_middleware: true)
      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, %LangChainError{type: "response_truncated"}} =
               Agent.execute(agent, initial_state)
    end

    # The partial is announced through :on_message_processed so it reaches the
    # host's transcript and an AgentServer's rolling state. Converting the run to
    # {:error, _} discards the chain, so this is the only chance to surface it.
    #
    # These drive a mode that appends via LLMChain.add_message/2, which is what
    # cancel_delta/3 does and which fires no callbacks. A model stub cannot show
    # the behaviour: messages returned from the model go through process_message/2,
    # which announces them anyway.

    test "announces the partial message so it can reach the transcript" do
      test_pid = self()

      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), mode: __MODULE__.DeadStreamAddMessageMode},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      callbacks = [
        %{
          on_message_processed: fn chain, message ->
            send(test_pid, {:processed, chain, message})
          end
        }
      ]

      assert {:error, %LangChainError{type: "overloaded"}} =
               Agent.execute(agent, initial_state, callbacks: callbacks)

      assert_received {:processed, %LLMChain{}, %Message{content: "Partial answ"} = announced}
      assert DisplayHelpers.stop_reason(announced) == :stream_error

      # Announced once. add_message/2 announces nothing, so nothing else can.
      refute_received {:processed, _chain, _message}
    end

    test "announces the partial when the run carried a result alongside the chain" do
      test_pid = self()

      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), mode: __MODULE__.DeadStreamThreeTupleMode},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      callbacks = [
        %{
          on_message_processed: fn chain, message ->
            send(test_pid, {:processed, chain, message})
          end
        }
      ]

      assert {:error, %LangChainError{type: "overloaded"}} =
               Agent.execute(agent, initial_state, callbacks: callbacks)

      assert_received {:processed, %LLMChain{}, %Message{content: "Partial answ"}}
    end

    test "a partial carrying nothing displayable is not announced" do
      # A stream that died before producing content yields a message with no
      # display items. Announcing it would put an empty assistant message in the
      # transcript and in persisted agent state, and would suppress the error row
      # that is then the only thing left to show.
      test_pid = self()

      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), mode: __MODULE__.DeadStreamEmptyPartialMode},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      callbacks = [
        %{
          on_message_processed: fn chain, message ->
            send(test_pid, {:processed, chain, message})
          end
        }
      ]

      assert {:error, %LangChainError{type: "overloaded"}} =
               Agent.execute(agent, initial_state, callbacks: callbacks)

      refute_received {:processed, _chain, _message}
    end
  end

  describe "execute/2 with callbacks as list" do
    setup do
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Mock response")]}
      end)

      :ok
    end

    test "accepts callbacks as a list of maps" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: [{TestMiddleware1, [name: "mw1"]}]
          },
          replace_default_middleware: true
        )

      test_pid = self()

      callback1 = %{
        on_after_middleware: fn _state ->
          send(test_pid, :callback1_fired)
        end
      }

      callback2 = %{
        on_after_middleware: fn _state ->
          send(test_pid, :callback2_fired)
        end
      }

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, _result_state} =
               Agent.execute(agent, initial_state, callbacks: [callback1, callback2])

      # Both callbacks should fire (fan-out)
      assert_received :callback1_fired
      assert_received :callback2_fired
    end

    test "accepts empty list of callbacks" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: [{TestMiddleware1, [name: "mw1"]}]
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})
      assert {:ok, _result_state} = Agent.execute(agent, initial_state, callbacks: [])
    end
  end

  describe "execute/2 middleware callback collection" do
    setup do
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Mock response")]}
      end)

      :ok
    end

    test "self-collects the agent's middleware callbacks when none are supplied" do
      # Direct callers (Agent.execute/3, Sagents.Extract.run/3) pass no
      # :callbacks. The agent's own middleware callbacks must still fire, so
      # callback-based middleware (e.g. token metering) works outside a server.
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: [{CallbackRecordingMiddleware, [pid: self()]}]
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, _result_state} = Agent.execute(agent, initial_state)
      assert_received :mw_callback_fired
    end

    test "merges supplied :callbacks with the agent's middleware callbacks" do
      # Supplying :callbacks adds to the middleware callbacks rather than
      # replacing them. A direct caller can pass an ad-hoc handler (e.g. a token
      # logger) without silently disabling middleware callbacks, and the server
      # layers pass only their PubSub callbacks while middleware still fires.
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: [{CallbackRecordingMiddleware, [pid: self()]}]
          },
          replace_default_middleware: true
        )

      test_pid = self()

      explicit = %{
        on_message_processed: fn _chain, _message -> send(test_pid, :explicit_fired) end
      }

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:ok, _result_state} =
               Agent.execute(agent, initial_state, callbacks: [explicit])

      # Both the supplied callback AND the middleware callback fire.
      assert_received :explicit_fired
      assert_received :mw_callback_fired
    end
  end

  describe "integration tests" do
    setup do
      # Mock ChatAnthropic.call to return a simple response
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Mock response")]}
      end)

      :ok
    end

    test "complete workflow with system prompt, tools, and middleware" do
      custom_tool =
        LangChain.Function.new!(%{
          name: "calculator",
          description: "Calculate things",
          function: fn _args, _params -> {:ok, "42"} end
        })

      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          name: "math-agent",
          base_system_prompt: "You are a math assistant.",
          tools: [custom_tool],
          middleware: [
            {TestMiddleware1, [name: "logging"]},
            {TestMiddleware2, [name: "validation"]}
          ]
        })

      # Verify agent structure
      assert agent.name == "math-agent"
      assert agent.assembled_system_prompt =~ "math assistant"
      assert agent.assembled_system_prompt =~ "logging"
      assert agent.assembled_system_prompt =~ "validation"
      # calculator + write_todos + 7 filesystem tools + tool1 + tool2 + SubAgents = 12
      assert length(agent.tools) == 12

      # Execute
      initial_state = State.new!(%{messages: [Message.new_user!("What is 2+2?")]})
      assert {:ok, result_state} = Agent.execute(agent, initial_state)

      # Verify execution
      assert length(result_state.messages) == 2
      assert result_state.before_calls == ["logging", "validation"]
      assert result_state.after_calls == ["validation", "logging"]
    end

    test "agent with no middleware works correctly" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            base_system_prompt: "Simple agent"
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hi")]})
      assert {:ok, result_state} = Agent.execute(agent, initial_state)

      assert length(result_state.messages) == 2
      # No middleware hooks were called, so these keys don't exist
      assert Map.get(result_state, :before_calls) == nil
      assert Map.get(result_state, :after_calls) == nil
    end
  end

  describe "TodoList middleware integration" do
    test "agents include TodoList middleware by default" do
      {:ok, agent} = Agent.new(%{model: mock_model()})

      # Should have TodoList middleware in the stack
      assert agent.middleware != []

      # Should have write_todos tool
      tool_names = Enum.map(agent.tools, & &1.name)
      assert "write_todos" in tool_names
    end

    test "TodoList middleware can be excluded" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            middleware: []
          },
          replace_default_middleware: true
        )

      # No middleware
      assert agent.middleware == []
      assert agent.tools == []
    end

    test "system prompt includes TODO instructions" do
      {:ok, agent} = Agent.new(%{model: mock_model()})

      assert agent.assembled_system_prompt =~ "write_todos"
    end
  end

  describe "fallback models" do
    test "accepts fallback_models field" do
      fallback_model = mock_model()

      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          fallback_models: [fallback_model]
        })

      assert agent.fallback_models == [fallback_model]
    end

    test "defaults to empty list when not provided" do
      {:ok, agent} = Agent.new(%{model: mock_model()})

      assert agent.fallback_models == []
    end

    test "accepts before_fallback function" do
      before_fallback_fn = fn chain -> chain end

      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          before_fallback: before_fallback_fn
        })

      assert agent.before_fallback == before_fallback_fn
    end

    test "defaults to nil when before_fallback not provided" do
      {:ok, agent} = Agent.new(%{model: mock_model()})

      assert agent.before_fallback == nil
    end
  end

  describe "custom execution mode" do
    setup do
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Mock response")]}
      end)

      :ok
    end

    test "accepts mode field" do
      {:ok, agent} =
        Agent.new(%{
          model: mock_model(),
          mode: Sagents.Modes.AgentExecution
        })

      assert agent.mode == Sagents.Modes.AgentExecution
    end

    test "defaults to nil when not provided" do
      {:ok, agent} = Agent.new(%{model: mock_model()})

      assert agent.mode == nil
    end

    test "custom mode is invoked during execute" do
      test_pid = self()

      # Define a custom mode inline via a module attribute trick:
      # We use a real module defined below (TestMode) that sends a message
      # to the test process.
      #
      # TestMode is defined at the bottom of this describe block.
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            mode: __MODULE__.TestMode
          },
          replace_default_middleware: true
        )

      # Store the test pid so TestMode can notify us
      Process.put(:test_mode_pid, test_pid)

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})
      assert {:ok, _result_state} = Agent.execute(agent, initial_state)

      # Verify our custom mode was called, not the default AgentExecution
      assert_received {:custom_mode_called, opts}
      assert Keyword.get(opts, :middleware) != nil
    end

    test "nil mode falls back to default AgentExecution" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            mode: nil
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      # Should work normally using the default AgentExecution mode
      assert {:ok, result_state} = Agent.execute(agent, initial_state)
      assert length(result_state.messages) == 2
      assert Enum.at(result_state.messages, 1).role == :assistant
    end

    test "custom mode receives middleware in opts" do
      test_pid = self()
      Process.put(:test_mode_pid, test_pid)

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            mode: __MODULE__.TestMode,
            middleware: [{TestMiddleware1, [name: "mw1"]}]
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})
      assert {:ok, _result_state} = Agent.execute(agent, initial_state)

      assert_received {:custom_mode_called, opts}
      middleware = Keyword.get(opts, :middleware)
      assert length(middleware) == 1
    end
  end

  describe "until_tool execution" do
    setup do
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Mock response")]}
      end)

      :ok
    end

    test "until_tool validation: valid tool name passes" do
      search_tool =
        LangChain.Function.new!(%{
          name: "search",
          description: "Search for information",
          function: fn _args, _params -> {:ok, "result"} end
        })

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [search_tool],
            middleware: []
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      # Should not return a validation error - the tool name is valid
      result = Agent.execute(agent, initial_state, until_tool: "search")
      # It may return an error about the tool not being called (since mock just returns text),
      # but NOT a validation error
      case result do
        {:error, %LangChainError{} = err} -> refute err.message =~ "not found"
        {:error, msg} when is_binary(msg) -> refute msg =~ "not found"
        _other -> :ok
      end
    end

    test "until_tool validation: invalid tool name returns error" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [],
            middleware: []
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, msg} = Agent.execute(agent, initial_state, until_tool: "nonexistent")
      assert msg =~ "until_tool"
      assert msg =~ "nonexistent"
      assert msg =~ "not found"
    end

    test "until_tool_success validation: invalid tool name returns error" do
      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), tools: [], middleware: []},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, msg} =
               Agent.execute(agent, initial_state, until_tool_success: "nonexistent")

      assert msg =~ "until_tool_success"
      assert msg =~ "not found"
    end

    test "until_tool and until_tool_success are mutually exclusive" do
      search_tool =
        LangChain.Function.new!(%{
          name: "search",
          description: "Search",
          function: fn _args, _params -> {:ok, "result"} end
        })

      {:ok, agent} =
        Agent.new(
          %{model: mock_model(), tools: [search_tool], middleware: []},
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, msg} =
               Agent.execute(agent, initial_state,
                 until_tool: "search",
                 until_tool_success: "search"
               )

      assert msg =~ "mutually exclusive"
    end

    test "until_tool validation: multiple tools, one invalid" do
      search_tool =
        LangChain.Function.new!(%{
          name: "search",
          description: "Search",
          function: fn _args, _params -> {:ok, "result"} end
        })

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [search_tool],
            middleware: []
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      assert {:error, msg} =
               Agent.execute(agent, initial_state, until_tool: ["search", "nonexistent"])

      assert msg =~ "nonexistent"
      assert msg =~ "not found"
      # Only "nonexistent" should be in the missing list, not "search"
      assert msg =~ ~s|tool(s) ["nonexistent"] not found|
    end

    test "until_tool: returns 3-tuple when target tool called" do
      submit_tool =
        LangChain.Function.new!(%{
          name: "submit_report",
          description: "Submit a report",
          parameters_schema: %{
            type: "object",
            properties: %{"title" => %{type: "string"}}
          },
          function: fn args, _ctx -> {:ok, Jason.encode!(args)} end
        })

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [submit_tool],
            middleware: []
          },
          replace_default_middleware: true
        )

      # LLM calls the target tool
      ChatAnthropic
      |> expect(:call, fn _model, _messages, _tools ->
        tool_call =
          ToolCall.new!(%{
            call_id: "call_1",
            name: "submit_report",
            arguments: %{"title" => "Test Report"}
          })

        {:ok, [Message.new_assistant!(%{tool_calls: [tool_call]})]}
      end)

      initial_state = State.new!(%{messages: [Message.new_user!("Write a report")]})

      assert {:ok, result_state, %ToolResult{name: "submit_report"}} =
               Agent.execute(agent, initial_state, until_tool: "submit_report")

      assert %State{} = result_state
    end

    test "until_tool: returns error when LLM stops without calling tool" do
      submit_tool =
        LangChain.Function.new!(%{
          name: "submit_report",
          description: "Submit a report",
          function: fn _args, _ctx -> {:ok, "done"} end
        })

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [submit_tool],
            middleware: []
          },
          replace_default_middleware: true
        )

      # LLM returns a plain text response without calling any tool
      ChatAnthropic
      |> expect(:call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("I'm done talking.")]}
      end)

      initial_state = State.new!(%{messages: [Message.new_user!("Do something")]})

      assert {:error, %LangChainError{type: "until_tool_not_called"} = err} =
               Agent.execute(agent, initial_state, until_tool: "submit_report")

      assert err.message =~ "submit_report"
      assert err.message =~ "without calling target tool"
    end

    test "3-tuple propagation: execute_chain passes extra through" do
      submit_tool =
        LangChain.Function.new!(%{
          name: "submit_report",
          description: "Submit a report",
          parameters_schema: %{
            type: "object",
            properties: %{"title" => %{type: "string"}}
          },
          function: fn args, _ctx -> {:ok, Jason.encode!(args)} end
        })

      search_tool =
        LangChain.Function.new!(%{
          name: "search",
          description: "Search",
          function: fn _args, _ctx -> {:ok, "found something"} end
        })

      # Agent with both tools so LLM can call search first, then submit_report
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [submit_tool, search_tool],
            middleware: []
          },
          replace_default_middleware: true
        )

      ChatAnthropic
      |> expect(:call, fn _model, _messages, _tools ->
        tool_call =
          ToolCall.new!(%{
            call_id: "call_1",
            name: "search",
            arguments: %{"query" => "test"}
          })

        {:ok, [Message.new_assistant!(%{tool_calls: [tool_call]})]}
      end)
      |> expect(:call, fn _model, _messages, _tools ->
        tool_call =
          ToolCall.new!(%{
            call_id: "call_2",
            name: "submit_report",
            arguments: %{"title" => "Found it"}
          })

        {:ok, [Message.new_assistant!(%{tool_calls: [tool_call]})]}
      end)

      initial_state = State.new!(%{messages: [Message.new_user!("Research and report")]})

      assert {:ok, result_state, %ToolResult{name: "submit_report"}} =
               Agent.execute(agent, initial_state, until_tool: "submit_report")

      assert %State{} = result_state
      # Should have multiple messages from the multi-step execution
      assert length(result_state.messages) > 2
    end

    test "resume after HITL interrupt completes with until_tool 3-tuple" do
      write_file_tool =
        LangChain.Function.new!(%{
          name: "write_file",
          description: "Write content to a file",
          parameters_schema: %{
            type: "object",
            properties: %{
              "path" => %{type: "string"},
              "content" => %{type: "string"}
            },
            required: ["path", "content"]
          },
          function: fn args, _ctx -> {:ok, "File written: #{args["path"]}"} end
        })

      submit_report_tool =
        LangChain.Function.new!(%{
          name: "submit_report",
          description: "Submit a report",
          parameters_schema: %{
            type: "object",
            properties: %{
              "title" => %{type: "string"}
            }
          },
          function: fn args, _ctx -> {:ok, Jason.encode!(args)} end
        })

      # Call 1 (during execute): LLM returns a write_file tool call (HITL protected)
      ChatAnthropic
      |> expect(:call, fn _model, _messages, _tools ->
        tool_call =
          ToolCall.new!(%{
            call_id: "call_1",
            name: "write_file",
            arguments: %{"path" => "report.txt", "content" => "data"}
          })

        {:ok, [Message.new_assistant!(%{tool_calls: [tool_call]})]}
      end)
      # Call 2 (during resume, after write_file executes): LLM returns submit_report
      |> expect(:call, fn _model, _messages, _tools ->
        tool_call =
          ToolCall.new!(%{
            call_id: "call_2",
            name: "submit_report",
            arguments: %{"title" => "Final Report"}
          })

        {:ok, [Message.new_assistant!(%{tool_calls: [tool_call]})]}
      end)

      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            tools: [write_file_tool, submit_report_tool],
            base_system_prompt: "Test agent",
            middleware: [
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"write_file" => true}]}
            ]
          },
          replace_default_middleware: true,
          interrupt_on: %{"write_file" => true}
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Write a report")]})

      # Step 1: Execute should return HITL interrupt because write_file is protected
      assert {:interrupt, interrupted_state, interrupt_data} =
               Agent.execute(agent, initial_state, until_tool: "submit_report")

      # Verify interrupt data
      assert %{action_requests: [action_request]} = interrupt_data
      assert action_request.tool_name == "write_file"
      assert action_request.arguments == %{"path" => "report.txt", "content" => "data"}

      # Step 2: Resume with approval decision for the write_file tool call
      decisions = [%{type: :approve}]

      assert {:ok, final_state, %ToolResult{name: "submit_report"} = tool_result} =
               Agent.resume(agent, interrupted_state, decisions, until_tool: "submit_report")

      assert %State{} = final_state
      # The tool result should contain the submit_report result
      assert tool_result.name == "submit_report"
    end

    test "raw LangChain mode warning" do
      {:ok, agent} =
        Agent.new(
          %{
            model: mock_model(),
            mode: LangChain.Chains.LLMChain.Modes.WhileNeedsResponse,
            middleware: []
          },
          replace_default_middleware: true
        )

      initial_state = State.new!(%{messages: [Message.new_user!("Hello")]})

      log =
        capture_log(fn ->
          Agent.execute(agent, initial_state)
        end)

      assert log =~ "raw LangChain mode"
      assert log =~ "HITL interrupts and state propagation will NOT be applied"
      assert log =~ "WhileNeedsResponse"
    end
  end

  describe "resume/4 classify_interrupt dispatch" do
    setup :verify_on_exit!

    test "returns error for unknown interrupt type" do
      {:ok, agent} =
        Agent.new(%{
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      state = State.new!(%{interrupt_data: %{type: :unknown_type}})

      assert {:error, "No middleware handled the resume for this interrupt"} =
               Agent.resume(agent, state, [])
    end

    test "returns error for nil interrupt_data" do
      {:ok, agent} =
        Agent.new(%{
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      state = State.new!()

      assert {:error, "No middleware handled the resume for this interrupt"} =
               Agent.resume(agent, state, [])
    end

    test "dispatches to subagent resume when interrupt_data.type is :subagent_hitl" do
      {:ok, agent} =
        Agent.new(%{
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      # Mock SubAgentServer.resume to return success
      expect(Sagents.SubAgentServer, :resume, fn "sub-agent-1", [%{type: :approve}] ->
        {:ok, "Sub-agent completed successfully."}
      end)

      # Mock the ChatAnthropic call for the continue execution after sub-agent completes
      expect(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Done!")]}
      end)

      # Create a state with sub-agent interrupt data and a tool message with interrupt placeholder
      tool_result =
        LangChain.Message.ToolResult.new!(%{
          tool_call_id: "call_task_1",
          name: "task",
          content: "SubAgent 'researcher' requires human approval.",
          is_interrupt: true,
          interrupt_data: %{type: :subagent_hitl, sub_agent_id: "sub-agent-1"}
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})

      assistant_msg =
        Message.new_assistant!(%{
          tool_calls: [
            LangChain.Message.ToolCall.new!(%{
              call_id: "call_task_1",
              name: "task",
              arguments: %{}
            })
          ]
        })

      state =
        State.new!(%{
          messages: [Message.new_user!("Do research"), assistant_msg, tool_msg],
          interrupt_data: %{
            type: :subagent_hitl,
            sub_agent_id: "sub-agent-1",
            task_name: "researcher",
            tool_call_id: "call_task_1",
            interrupt_data: %{action_requests: []}
          }
        })

      decisions = [%{type: :approve}]

      result = Agent.resume(agent, state, decisions)
      assert {:ok, final_state} = result

      # The placeholder tool result should have been replaced
      tool_message = Enum.find(final_state.messages, &(&1.role == :tool))
      [replaced_result] = tool_message.tool_results
      assert replaced_result.is_interrupt == false
    end

    test "sub-agent re-interrupts during resume" do
      {:ok, agent} =
        Agent.new(%{
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      new_inner_data = %{action_requests: [%{tool_name: "file_write"}]}

      expect(Sagents.SubAgentServer, :resume, fn "sub-agent-1", [%{type: :approve}] ->
        {:interrupt, new_inner_data}
      end)

      tool_result =
        LangChain.Message.ToolResult.new!(%{
          tool_call_id: "call_task_1",
          name: "task",
          content: "placeholder",
          is_interrupt: true,
          interrupt_data: %{type: :subagent_hitl}
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})

      state =
        State.new!(%{
          messages: [Message.new_user!("Do research"), tool_msg],
          interrupt_data: %{
            type: :subagent_hitl,
            sub_agent_id: "sub-agent-1",
            task_name: "researcher",
            tool_call_id: "call_task_1",
            interrupt_data: %{action_requests: [%{tool_name: "web_search"}]}
          }
        })

      result = Agent.resume(agent, state, [%{type: :approve}])

      assert {:interrupt, updated_state, updated_interrupt} = result
      assert updated_interrupt.type == :subagent_hitl
      assert updated_interrupt.sub_agent_id == "sub-agent-1"
      assert updated_interrupt.interrupt_data == new_inner_data
      assert updated_state.interrupt_data == updated_interrupt
    end

    test "sub-agent error during resume creates error tool result and continues" do
      {:ok, agent} =
        Agent.new(%{
          model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})
        })

      expect(Sagents.SubAgentServer, :resume, fn "sub-agent-1", [%{type: :approve}] ->
        {:error, :process_not_found}
      end)

      # The agent will continue execution after patching error — mock the LLM
      expect(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("The sub-agent failed, sorry.")]}
      end)

      tool_result =
        LangChain.Message.ToolResult.new!(%{
          tool_call_id: "call_task_1",
          name: "task",
          content: "placeholder",
          is_interrupt: true,
          interrupt_data: %{type: :subagent_hitl}
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [tool_result]})

      state =
        State.new!(%{
          messages: [Message.new_user!("Do research"), tool_msg],
          interrupt_data: %{
            type: :subagent_hitl,
            sub_agent_id: "sub-agent-1",
            task_name: "researcher",
            tool_call_id: "call_task_1",
            interrupt_data: %{}
          }
        })

      result = Agent.resume(agent, state, [%{type: :approve}])
      assert {:ok, final_state} = result

      # The error tool result should be in the messages
      tool_message = Enum.find(final_state.messages, &(&1.role == :tool))
      [error_result] = tool_message.tool_results
      assert error_result.is_error == true
      assert error_result.is_interrupt == false
    end

    test "dispatches to direct HITL when interrupt_data has action_requests" do
      {:ok, agent} =
        Agent.new(
          %{model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"})},
          interrupt_on: %{"tool1" => true}
        )

      state =
        State.new!(%{
          messages: [Message.new_user!("hi")],
          interrupt_data: %{
            action_requests: [%{tool_call_id: "call_1", tool_name: "tool1"}],
            hitl_tool_call_ids: ["call_1"]
          }
        })

      # direct_hitl path requires HITL middleware validation + chain rebuild
      # For this test, we just verify it takes the right path (not :unknown)
      result = Agent.resume(agent, state, [%{type: :approve}])
      refute match?({:error, "Unknown interrupt type" <> _}, result)
    end

    test "ask_user interrupt is claimed by AskUserQuestion middleware, not HITL" do
      {:ok, agent} =
        Agent.new(
          %{
            model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"}),
            middleware: [
              Sagents.Middleware.AskUserQuestion,
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"write_file" => true}]}
            ]
          },
          replace_default_middleware: true
        )

      # Mock the LLM for the re-execution after resume
      expect(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Great choice!")]}
      end)

      # Build state with ask_user interrupt placeholder
      interrupt_result =
        LangChain.Message.ToolResult.new!(%{
          tool_call_id: "call_ask",
          content: "Waiting for user response...",
          name: "ask_user",
          is_interrupt: true
        })

      tool_msg = Message.new_tool_result!(%{content: nil, tool_results: [interrupt_result]})

      question_data = %{
        type: :ask_user_question,
        question: "Which DB?",
        response_type: :single_select,
        options: [%{label: "PG", value: "pg"}, %{label: "Mongo", value: "mongo"}],
        allow_other: false,
        allow_cancel: true,
        tool_call_id: "call_ask"
      }

      state =
        State.new!(%{
          messages: [Message.new_user!("hi"), tool_msg],
          interrupt_data: question_data
        })

      response = %{type: :answer, selected: ["pg"], tool_call_id: "call_ask"}
      result = Agent.resume(agent, state, response)

      assert {:ok, final_state} = result
      # The tool result should be replaced with the answer
      tool_message = Enum.find(final_state.messages, &(&1.role == :tool))
      [resolved] = tool_message.tool_results
      refute resolved.is_interrupt
    end

    test "HITL resume surfaces ask_user interrupt when both tools in same turn" do
      # When the LLM calls both delete_file (HITL) and ask_user in one turn:
      # 1. HITL fires pre-tool, interrupts for delete_file approval
      # 2. User approves -> HITL executes ALL tools via execute_tool_calls_with_decisions
      # 3. delete_file runs (approved), ask_user runs (auto-approved) -> interrupt ToolResult
      # 4. HITL detects the interrupt ToolResult, returns {:cont, state} with ask_user interrupt_data
      # 5. apply_handle_resume_hooks re-scans -> AskUserQuestion claims it with {:interrupt}
      # 6. Agent.resume returns {:interrupt, state, %{type: :ask_user_question}}

      # Standalone delete_file tool (HITL middleware doesn't provide tools, just gates them)
      delete_tool =
        LangChain.Function.new!(%{
          name: "delete_file",
          description: "Delete a file",
          parameters_schema: %{
            type: "object",
            properties: %{file_path: %{type: "string"}},
            required: ["file_path"]
          },
          function: fn _args, _ctx -> {:ok, "File deleted"} end
        })

      # AskUserQuestion middleware provides the ask_user tool via tools/1.
      # No standalone ask_user tool needed.
      {:ok, agent} =
        Agent.new(
          %{
            model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"}),
            middleware: [
              Sagents.Middleware.AskUserQuestion,
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"delete_file" => true}]}
            ],
            tools: [delete_tool]
          },
          replace_default_middleware: true
        )

      # No LLM call should happen -- HITL detects the secondary interrupt and
      # returns {:cont}, which re-scans to AskUserQuestion returning
      # {:interrupt}. Agent.resume never calls execute(). Stub to catch any
      # unexpected calls.
      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        flunk("LLM should not be called -- the interrupt should be caught before execute()")
      end)

      # The assistant called both tools with proper arguments
      ask_user_args = %{
        "question" => "Which DB?",
        "response_type" => "single_select",
        "options" => [
          %{"label" => "PG", "value" => "pg"},
          %{"label" => "Mongo", "value" => "mongo"}
        ]
      }

      assistant_msg =
        Message.new_assistant!(%{
          tool_calls: [
            LangChain.Message.ToolCall.new!(%{
              call_id: "call_delete",
              name: "delete_file",
              arguments: %{"file_path" => "/tmp/test.txt"}
            }),
            LangChain.Message.ToolCall.new!(%{
              call_id: "call_ask",
              name: "ask_user",
              arguments: ask_user_args
            })
          ]
        })

      state =
        State.new!(%{
          messages: [Message.new_user!("Delete and ask"), assistant_msg],
          interrupt_data: %{
            action_requests: [
              %{
                tool_call_id: "call_delete",
                tool_name: "delete_file",
                arguments: %{"file_path" => "/tmp/test.txt"}
              }
            ],
            review_configs: %{
              "delete_file" => %{allowed_decisions: [:approve, :edit, :reject]}
            },
            hitl_tool_call_ids: ["call_delete"]
          }
        })

      result = Agent.resume(agent, state, [%{type: :approve}])

      assert {:interrupt, interrupted_state, interrupt_data} = result
      assert interrupt_data.type == :ask_user_question
      assert interrupt_data.question == "Which DB?"

      # The delete_file tool result should also be in messages (it executed successfully)
      tool_msg = Enum.find(interrupted_state.messages, &(&1.role == :tool))
      delete_result = Enum.find(tool_msg.tool_results, &(&1.name == "delete_file"))
      refute delete_result.is_interrupt
    end

    test "ask_user works without HITL middleware in the stack" do
      # When HITL is not in the middleware stack, ask_user interrupts flow
      # through the normal mode pipeline (execute_tools ->
      # check_tool_interrupts). No HITL pre-tool gate, no
      # execute_tool_calls_with_decisions.

      {:ok, agent} =
        Agent.new(
          %{
            model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"}),
            middleware: [Sagents.Middleware.AskUserQuestion],
            tools: []
          },
          replace_default_middleware: true
        )

      # Mock LLM to return an ask_user tool call
      ask_user_args = %{
        "question" => "What's your name?",
        "response_type" => "freeform"
      }

      expect(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           Message.new_assistant!(%{
             tool_calls: [
               ToolCall.new!(%{
                 call_id: "call_ask",
                 name: "ask_user",
                 arguments: ask_user_args
               })
             ]
           })
         ]}
      end)

      state = State.new!(%{messages: [Message.new_user!("Ask me something")]})
      result = Agent.execute(agent, state)

      # Should interrupt for the question (no HITL involved)
      assert {:interrupt, interrupted_state, interrupt_data} = result
      assert interrupt_data.type == :ask_user_question
      assert interrupt_data.question == "What's your name?"

      # Now resume with an answer
      expect(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Nice to meet you, Mark!")]}
      end)

      response = %{type: :answer, other_text: "Mark", tool_call_id: "call_ask"}
      assert {:ok, final_state} = Agent.resume(agent, interrupted_state, response)
      last_msg = List.last(final_state.messages)
      assert last_msg.role == :assistant
    end

    test "HITL resume with no secondary interrupts still works (regression)" do
      # When HITL resumes and all tools complete normally (no interrupt
      # ToolResults), behavior must be identical to before: {:ok, state} ->
      # Agent.execute continues.

      delete_tool =
        LangChain.Function.new!(%{
          name: "delete_file",
          description: "Delete a file",
          parameters_schema: %{
            type: "object",
            properties: %{file_path: %{type: "string"}},
            required: ["file_path"]
          },
          function: fn _args, _ctx -> {:ok, "File deleted"} end
        })

      {:ok, agent} =
        Agent.new(
          %{
            model: ChatAnthropic.new!(%{model: "claude-sonnet-4-5-20250929"}),
            middleware: [
              Sagents.Middleware.AskUserQuestion,
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"delete_file" => true}]}
            ],
            tools: [delete_tool]
          },
          replace_default_middleware: true
        )

      # After HITL resume + tool execution, Agent.execute calls the LLM
      expect(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("File has been deleted.")]}
      end)

      assistant_msg =
        Message.new_assistant!(%{
          tool_calls: [
            ToolCall.new!(%{
              call_id: "call_delete",
              name: "delete_file",
              arguments: %{"file_path" => "/tmp/test.txt"}
            })
          ]
        })

      state =
        State.new!(%{
          messages: [Message.new_user!("Delete the file"), assistant_msg],
          interrupt_data: %{
            action_requests: [
              %{
                tool_call_id: "call_delete",
                tool_name: "delete_file",
                arguments: %{"file_path" => "/tmp/test.txt"}
              }
            ],
            review_configs: %{
              "delete_file" => %{allowed_decisions: [:approve, :edit, :reject]}
            },
            hitl_tool_call_ids: ["call_delete"]
          }
        })

      # Resume with approve -- no secondary interrupts, should complete normally
      result = Agent.resume(agent, state, [%{type: :approve}])
      assert {:ok, final_state} = result
      last_msg = List.last(final_state.messages)
      assert last_msg.role == :assistant
    end
  end

  # A test mode module that implements the Mode behaviour.
  # It notifies the test process that it was called, then delegates
  # to the default AgentExecution so the rest of execution completes normally.
  defmodule TestMode do
    @behaviour LangChain.Chains.LLMChain.Mode

    @impl true
    def run(chain, opts) do
      # Notify the test process
      if pid = Process.get(:test_mode_pid) do
        send(pid, {:custom_mode_called, opts})
      end

      # Delegate to the real mode so execution completes
      Sagents.Modes.AgentExecution.run(chain, opts)
    end
  end

  # Returns the {:ok, chain, extra} shape that until_tool and friends produce,
  # with a chain whose last message is a stream that died. Driving this through
  # a mode is the only way to reach that arm without a full tool round trip.
  # Reproduces LLMChain.cancel_delta/3: the partial is appended with
  # add_message/2, which announces nothing, and the run still reports success.
  defmodule DeadStreamAddMessageMode do
    @behaviour LangChain.Chains.LLMChain.Mode

    @impl true
    def run(chain, _opts) do
      {:ok, LangChain.Chains.LLMChain.add_message(chain, DeadStreamAddMessageMode.partial())}
    end

    def partial(content \\ "Partial answ") do
      %LangChain.Message{
        role: :assistant,
        content: content,
        status: :stream_error,
        metadata: %{
          streaming_error: LangChain.LangChainError.exception(type: "overloaded", message: "busy")
        }
      }
    end
  end

  # The stream died before any content arrived, so the partial yields no display
  # items.
  defmodule DeadStreamEmptyPartialMode do
    @behaviour LangChain.Chains.LLMChain.Mode

    @impl true
    def run(chain, _opts) do
      partial = DeadStreamAddMessageMode.partial("")
      {:ok, LangChain.Chains.LLMChain.add_message(chain, partial)}
    end
  end

  defmodule DeadStreamThreeTupleMode do
    @behaviour LangChain.Chains.LLMChain.Mode

    @impl true
    def run(chain, _opts) do
      error = LangChain.LangChainError.exception(type: "overloaded", message: "busy")

      message = %LangChain.Message{
        role: :assistant,
        content: "Partial answ",
        status: :stream_error,
        metadata: %{streaming_error: error}
      }

      {:ok, LangChain.Chains.LLMChain.add_message(chain, message), tool_result()}
    end

    # Matches the documented shape: the third element of a 3-tuple completion is
    # the ToolResult that satisfied until_tool.
    def tool_result do
      LangChain.Message.ToolResult.new!(%{
        tool_call_id: "call_abc",
        name: "search",
        content: "Found"
      })
    end
  end

  defmodule HealthyThreeTupleMode do
    @behaviour LangChain.Chains.LLMChain.Mode

    @impl true
    def run(chain, _opts) do
      message = LangChain.Message.new_assistant!("All done")

      {:ok, LangChain.Chains.LLMChain.add_message(chain, message),
       DeadStreamThreeTupleMode.tool_result()}
    end
  end
end
