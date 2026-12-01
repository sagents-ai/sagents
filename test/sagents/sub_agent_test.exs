defmodule Sagents.SubAgentTest do
  use ExUnit.Case, async: true

  alias Sagents.SubAgent
  alias Sagents.Agent
  alias Sagents.MiddlewareEntry
  alias LangChain.Function
  alias LangChain.ChatModels.ChatAnthropic

  # Import SubAgent structs directly to avoid module name conflicts
  alias Sagents.SubAgent.Config, as: SubAgentConfig
  alias Sagents.SubAgent.Compiled, as: SubAgentCompiled

  # Helper to create a test tool
  defp test_tool(name \\ "test_tool") do
    Function.new!(%{
      name: name,
      description: "A test tool",
      function: fn _args, _context -> {:ok, "result"} end
    })
  end

  # Helper to create a test model
  defp test_model do
    ChatAnthropic.new!(%{
      model: "claude-sonnet-4-6",
      api_key: "test_key"
    })
  end

  # Helper to create a test agent
  defp test_agent do
    Agent.new!(
      %{
        model: test_model(),
        base_system_prompt: "Test agent",
        middleware: []
      },
      replace_default_middleware: true
    )
  end

  describe "SubAgentConfig.new/1" do
    test "creates config with required fields" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool()]
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.name == "test-agent"
      assert config.description == "A test agent"
      assert config.system_prompt == "You are a test agent"
      assert length(config.tools) == 1
      assert config.model == nil
      assert config.middleware == []
      assert config.interrupt_on == nil
    end

    test "creates config with optional fields" do
      model = test_model()
      middleware = [{SomeMiddleware, []}]

      attrs = %{
        name: "custom-agent",
        description: "Custom agent",
        system_prompt: "Custom prompt",
        tools: [test_tool()],
        model: model,
        middleware: middleware,
        interrupt_on: %{"write_file" => true}
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.model == model
      assert config.middleware == middleware
      assert config.interrupt_on == %{"write_file" => true}
    end

    test "requires name field" do
      attrs = %{
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool()]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{name: ["can't be blank"]} = errors_on(changeset)
    end

    test "requires description field" do
      attrs = %{
        name: "test",
        system_prompt: "Test",
        tools: [test_tool()]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{description: ["can't be blank"]} = errors_on(changeset)
    end

    test "requires at least one prompt source (system_prompt, instructions, or override)" do
      attrs = %{
        name: "test",
        description: "Test",
        tools: [test_tool()]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      errors = errors_on(changeset)

      assert errors[:system_prompt] == [
               "at least one of :system_prompt, :instructions, or :system_prompt_override must be set"
             ]
    end

    test "accepts instructions alone (no system_prompt)" do
      attrs = %{
        name: "test",
        description: "Test",
        tools: [test_tool()],
        instructions: "Do the thing."
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.instructions == "Do the thing."
      assert config.system_prompt == nil
    end

    test "accepts use_instructions, display_text, and system_prompt_override" do
      attrs = %{
        name: "test",
        description: "Test",
        tools: [test_tool()],
        instructions: "Work body",
        use_instructions: "How to use me",
        display_text: "Running the thing",
        system_prompt_override: "Custom header"
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.use_instructions == "How to use me"
      assert config.display_text == "Running the thing"
      assert config.system_prompt_override == "Custom header"
    end

    test "requires tools field" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test"
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      errors = errors_on(changeset)
      assert errors[:tools]

      assert "can't be blank" in errors[:tools] or
               "must contain at least one tool" in errors[:tools]
    end

    test "validates tools must be non-empty list" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: []
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{tools: ["must contain at least one tool"]} = errors_on(changeset)
    end

    test "validates tools must be Function structs" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: ["not a function"]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{tools: ["must be a list of LangChain.Function structs"]} = errors_on(changeset)
    end

    test "validates name length" do
      attrs = %{
        name: String.duplicate("x", 101),
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool()]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{name: [_msg]} = errors_on(changeset)
    end

    test "validates description length" do
      attrs = %{
        name: "test",
        description: String.duplicate("x", 501),
        system_prompt: "Test",
        tools: [test_tool()]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{description: [_msg]} = errors_on(changeset)
    end

    test "validates system_prompt length" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: String.duplicate("x", 10_001),
        tools: [test_tool()]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{system_prompt: [_msg]} = errors_on(changeset)
    end

    test "accepts multiple tools" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool("tool1"), test_tool("tool2"), test_tool("tool3")]
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert length(config.tools) == 3
    end

    test "defaults until_tool_success to nil" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool("submit")]
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.until_tool_success == nil
    end

    test "casts until_tool_success name" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool("submit")],
        until_tool_success: "submit"
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.until_tool_success == "submit"
    end

    test "rejects until_tool_success referencing an unknown tool" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool("submit")],
        until_tool_success: "missing"
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{until_tool_success: [_msg]} = errors_on(changeset)
    end

    test "rejects setting both until_tool and until_tool_success" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool("submit")],
        until_tool: "submit",
        until_tool_success: "submit"
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      assert %{until_tool_success: [_msg]} = errors_on(changeset)
    end
  end

  describe "SubAgentConfig.new!/1" do
    test "returns config on success" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test",
        tools: [test_tool()]
      }

      assert %SubAgentConfig{} = SubAgentConfig.new!(attrs)
    end

    test "raises on error" do
      attrs = %{
        name: "test",
        description: "Test",
        system_prompt: "Test"
      }

      assert_raise LangChain.LangChainError, fn ->
        SubAgentConfig.new!(attrs)
      end
    end
  end

  describe "SubAgentCompiled.new/1" do
    test "creates compiled config with required fields" do
      agent = test_agent()

      attrs = %{
        name: "custom-agent",
        description: "Custom pre-built agent",
        agent: agent
      }

      assert {:ok, compiled} = SubAgentCompiled.new(attrs)
      assert compiled.name == "custom-agent"
      assert compiled.description == "Custom pre-built agent"
      assert compiled.agent == agent
    end

    test "requires name field" do
      attrs = %{
        description: "Test",
        agent: test_agent()
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{name: ["can't be blank"]} = errors_on(changeset)
    end

    test "requires description field" do
      attrs = %{
        name: "test",
        agent: test_agent()
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{description: ["can't be blank"]} = errors_on(changeset)
    end

    test "requires agent field" do
      attrs = %{
        name: "test",
        description: "Test"
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      errors = errors_on(changeset)
      assert errors[:agent]
      assert "can't be blank" in errors[:agent]
    end

    test "validates agent must be Agent struct" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: "not an agent"
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{agent: ["must be a Sagents.Agent struct"]} = errors_on(changeset)
    end

    test "validates name length" do
      attrs = %{
        name: String.duplicate("x", 101),
        description: "Test",
        agent: test_agent()
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{name: [_msg]} = errors_on(changeset)
    end

    test "validates description length" do
      attrs = %{
        name: "test",
        description: String.duplicate("x", 501),
        agent: test_agent()
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{description: [_msg]} = errors_on(changeset)
    end
  end

  describe "SubAgentCompiled.new!/1" do
    test "returns compiled on success" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent()
      }

      assert %SubAgentCompiled{} = SubAgentCompiled.new!(attrs)
    end

    test "raises on error" do
      attrs = %{
        name: "test",
        description: "Test"
      }

      assert_raise LangChain.LangChainError, fn ->
        SubAgentCompiled.new!(attrs)
      end
    end
  end

  describe "SubAgentCompiled initial_messages" do
    test "creates compiled with initial_messages" do
      agent = test_agent()

      messages = [
        LangChain.Message.new_user!("Test question"),
        LangChain.Message.new_assistant!("Test response")
      ]

      attrs = %{
        name: "test",
        description: "Test",
        agent: agent,
        initial_messages: messages
      }

      assert {:ok, compiled} = SubAgentCompiled.new(attrs)
      assert length(compiled.initial_messages) == 2
      assert Enum.at(compiled.initial_messages, 0).role == :user
      assert Enum.at(compiled.initial_messages, 1).role == :assistant
    end

    test "defaults initial_messages to empty list when not provided" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent()
      }

      assert {:ok, compiled} = SubAgentCompiled.new(attrs)
      assert compiled.initial_messages == []
    end

    test "treats nil initial_messages as empty list" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent(),
        initial_messages: nil
      }

      assert {:ok, compiled} = SubAgentCompiled.new(attrs)
      assert compiled.initial_messages == []
    end

    test "validates initial_messages must be list of Message structs" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent(),
        initial_messages: ["not a message"]
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{initial_messages: ["must be a list of Message structs"]} = errors_on(changeset)
    end

    test "validates initial_messages must be a list" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent(),
        initial_messages: "not a list"
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      errors = errors_on(changeset)

      # Should have an error on initial_messages field (Ecto returns "is invalid" for type mismatch)
      assert errors[:initial_messages]
      assert is_list(errors[:initial_messages])
      assert errors[:initial_messages] != []
    end

    test "accepts empty list for initial_messages" do
      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent(),
        initial_messages: []
      }

      assert {:ok, compiled} = SubAgentCompiled.new(attrs)
      assert compiled.initial_messages == []
    end

    test "validates mixed list with non-Message items" do
      message = LangChain.Message.new_user!("Valid message")

      attrs = %{
        name: "test",
        description: "Test",
        agent: test_agent(),
        initial_messages: [message, "not a message"]
      }

      assert {:error, changeset} = SubAgentCompiled.new(attrs)
      assert %{initial_messages: ["must be a list of Message structs"]} = errors_on(changeset)
    end
  end

  describe "build_agent_map/3" do
    test "builds registry from Config subagents" do
      model = test_model()
      middleware = []

      configs = [
        SubAgentConfig.new!(%{
          name: "agent1",
          description: "First agent",
          system_prompt: "First",
          tools: [test_tool()]
        }),
        SubAgentConfig.new!(%{
          name: "agent2",
          description: "Second agent",
          system_prompt: "Second",
          tools: [test_tool()]
        })
      ]

      assert {:ok, registry} = SubAgent.build_agent_map(configs, model, middleware)
      assert map_size(registry) == 2
      assert %Agent{} = registry["agent1"]
      assert %Agent{} = registry["agent2"]
    end

    test "builds registry from Compiled subagents" do
      model = test_model()
      agent1 = test_agent()
      agent2 = test_agent()

      compiled1 =
        SubAgentCompiled.new!(%{
          name: "custom1",
          description: "Custom 1",
          agent: agent1
        })

      compiled2 =
        SubAgentCompiled.new!(%{
          name: "custom2",
          description: "Custom 2",
          agent: agent2
        })

      configs = [compiled1, compiled2]

      assert {:ok, registry} = SubAgent.build_agent_map(configs, model, [])
      assert map_size(registry) == 2
      # Registry now stores entire Compiled struct to preserve metadata
      assert %SubAgentCompiled{} = registry["custom1"]
      assert registry["custom1"].agent == agent1
      assert %SubAgentCompiled{} = registry["custom2"]
      assert registry["custom2"].agent == agent2
    end

    test "builds registry from mixed Config and Compiled" do
      model = test_model()
      pre_built = test_agent()

      compiled_config =
        SubAgentCompiled.new!(%{
          name: "compiled",
          description: "Compiled agent",
          agent: pre_built
        })

      configs = [
        SubAgentConfig.new!(%{
          name: "dynamic",
          description: "Dynamic agent",
          system_prompt: "Dynamic",
          tools: [test_tool()]
        }),
        compiled_config
      ]

      assert {:ok, registry} = SubAgent.build_agent_map(configs, model, [])
      assert map_size(registry) == 2
      assert %Agent{} = registry["dynamic"]
      # Registry now stores entire Compiled struct
      assert %SubAgentCompiled{} = registry["compiled"]
      assert registry["compiled"].agent == pre_built
    end

    test "Config subagent uses default model when not specified" do
      model = test_model()

      configs = [
        SubAgentConfig.new!(%{
          name: "agent",
          description: "Agent",
          system_prompt: "Prompt",
          tools: [test_tool()]
        })
      ]

      assert {:ok, registry} = SubAgent.build_agent_map(configs, model, [])
      agent = registry["agent"]
      assert agent.model == model
    end

    test "Config subagent uses its own model when specified" do
      default_model = test_model()
      custom_model = ChatAnthropic.new!(%{model: "claude-3-opus-20240229", api_key: "test"})

      configs = [
        SubAgentConfig.new!(%{
          name: "agent",
          description: "Agent",
          system_prompt: "Prompt",
          tools: [test_tool()],
          model: custom_model
        })
      ]

      assert {:ok, registry} = SubAgent.build_agent_map(configs, default_model, [])
      agent = registry["agent"]
      assert agent.model == custom_model
    end

    test "Config subagent preserves max_runs on the built agent" do
      config =
        SubAgentConfig.new!(%{
          name: "bounded-agent",
          description: "Bounded agent",
          system_prompt: "Prompt",
          tools: [test_tool()],
          max_runs: 7
        })

      assert {:ok, registry} = SubAgent.build_agent_map([config], test_model(), [])
      assert registry["bounded-agent"].max_runs == 7
    end

    test "Config subagent preserves max_retry_count on the built agent" do
      config =
        SubAgentConfig.new!(%{
          name: "patient-agent",
          description: "Patient agent",
          system_prompt: "Prompt",
          tools: [test_tool()],
          max_retry_count: 5
        })

      assert {:ok, registry} = SubAgent.build_agent_map([config], test_model(), [])
      assert registry["patient-agent"].max_retry_count == 5
    end

    test "Config subagent preserves max_refusal_count on the built agent" do
      config =
        SubAgentConfig.new!(%{
          name: "patient-agent",
          description: "Patient agent",
          system_prompt: "Prompt",
          tools: [test_tool()],
          max_refusal_count: 4
        })

      assert {:ok, registry} = SubAgent.build_agent_map([config], test_model(), [])
      assert registry["patient-agent"].max_refusal_count == 4
    end

    test "Config subagent preserves system_prompt_cache_control on the built agent" do
      config =
        SubAgentConfig.new!(%{
          name: "cached-agent",
          description: "Cached agent",
          system_prompt: "Prompt",
          tools: [test_tool()],
          system_prompt_cache_control: true
        })

      assert {:ok, registry} = SubAgent.build_agent_map([config], test_model(), [])
      assert registry["cached-agent"].system_prompt_cache_control == true
    end

    test "Config subagent refuses a system_prompt_cache_control that isn't true or a map" do
      assert {:error, changeset} =
               SubAgentConfig.new(%{
                 name: "agent",
                 description: "Agent",
                 system_prompt: "Prompt",
                 tools: [test_tool()],
                 system_prompt_cache_control: "1h"
               })

      assert changeset.errors[:system_prompt_cache_control]
    end

    test "Config subagent refuses a non-positive max_retry_count" do
      assert {:error, changeset} =
               SubAgentConfig.new(%{
                 name: "agent",
                 description: "Agent",
                 system_prompt: "Prompt",
                 tools: [test_tool()],
                 max_retry_count: 0
               })

      assert changeset.errors[:max_retry_count]
    end

    test "Config subagent gets middleware from config" do
      model = test_model()

      configs = [
        SubAgentConfig.new!(%{
          name: "agent",
          description: "Agent",
          system_prompt: "Prompt",
          tools: [test_tool()],
          middleware: [{CustomMiddleware, []}]
        })
      ]

      assert {:ok, registry} = SubAgent.build_agent_map(configs, model, [])
      agent = registry["agent"]
      # Middleware should be appended
      assert Enum.any?(agent.middleware, fn
               %MiddlewareEntry{module: CustomMiddleware} -> true
               _other -> false
             end)
    end

    test "returns error on invalid configuration" do
      # This would happen if instantiation fails
      # Invalid model
      model = nil

      configs = [
        SubAgentConfig.new!(%{
          name: "agent",
          description: "Agent",
          system_prompt: "Prompt",
          tools: [test_tool()]
        })
      ]

      assert {:error, reason} = SubAgent.build_agent_map(configs, model, [])
      assert reason =~ "Failed to build subagent registry"
    end

    test "handles empty configs list" do
      model = test_model()

      assert {:ok, registry} = SubAgent.build_agent_map([], model, [])
      assert registry == %{}
    end
  end

  describe "build_agent_map!/3" do
    test "returns registry on success" do
      model = test_model()

      configs = [
        SubAgentConfig.new!(%{
          name: "agent",
          description: "Agent",
          system_prompt: "Prompt",
          tools: [test_tool()]
        })
      ]

      registry = SubAgent.build_agent_map!(configs, model, [])
      assert is_map(registry)
      assert map_size(registry) == 1
    end

    test "raises on error" do
      model = nil

      configs = [
        SubAgentConfig.new!(%{
          name: "agent",
          description: "Agent",
          system_prompt: "Prompt",
          tools: [test_tool()]
        })
      ]

      assert_raise LangChain.LangChainError, fn ->
        SubAgent.build_agent_map!(configs, model, [])
      end
    end
  end

  describe "build_descriptions/1" do
    test "builds descriptions map from configs" do
      configs = [
        SubAgentConfig.new!(%{
          name: "agent1",
          description: "First agent description",
          system_prompt: "Prompt",
          tools: [test_tool()]
        }),
        SubAgentConfig.new!(%{
          name: "agent2",
          description: "Second agent description",
          system_prompt: "Prompt",
          tools: [test_tool()]
        })
      ]

      descriptions = SubAgent.build_descriptions(configs)

      assert descriptions == %{
               "agent1" => "First agent description",
               "agent2" => "Second agent description"
             }
    end

    test "works with Compiled configs" do
      configs = [
        SubAgentCompiled.new!(%{
          name: "custom",
          description: "Custom agent description",
          agent: test_agent()
        })
      ]

      descriptions = SubAgent.build_descriptions(configs)
      assert descriptions == %{"custom" => "Custom agent description"}
    end

    test "works with mixed configs" do
      configs = [
        SubAgentConfig.new!(%{
          name: "dynamic",
          description: "Dynamic description",
          system_prompt: "Prompt",
          tools: [test_tool()]
        }),
        SubAgentCompiled.new!(%{
          name: "compiled",
          description: "Compiled description",
          agent: test_agent()
        })
      ]

      descriptions = SubAgent.build_descriptions(configs)

      assert descriptions == %{
               "dynamic" => "Dynamic description",
               "compiled" => "Compiled description"
             }
    end

    test "handles empty list" do
      assert SubAgent.build_descriptions([]) == %{}
    end
  end

  describe "subagent_middleware_stack/2" do
    test "filters out SubAgent middleware from defaults" do
      default_middleware = [
        {Sagents.Middleware.TodoList, []},
        {Sagents.Middleware.SubAgent, []},
        {Sagents.Middleware.FileSystem, []}
      ]

      result = SubAgent.subagent_middleware_stack(default_middleware)

      assert length(result) == 2

      refute Enum.any?(result, fn
               {Sagents.Middleware.SubAgent, _config} -> true
               _other -> false
             end)
    end

    test "filters out SubAgent middleware without config tuple" do
      default_middleware = [
        {Sagents.Middleware.TodoList, []},
        Sagents.Middleware.SubAgent,
        {Sagents.Middleware.FileSystem, []}
      ]

      result = SubAgent.subagent_middleware_stack(default_middleware)

      assert length(result) == 2
      refute Enum.any?(result, &match?(Sagents.Middleware.SubAgent, &1))
    end

    test "appends additional middleware" do
      default_middleware = [
        {Sagents.Middleware.TodoList, []}
      ]

      additional = [{CustomMiddleware, []}]

      result = SubAgent.subagent_middleware_stack(default_middleware, additional)

      assert length(result) == 2
      assert Enum.at(result, 1) == {CustomMiddleware, []}
    end

    test "preserves other middleware" do
      default_middleware = [
        {Sagents.Middleware.TodoList, []},
        {Sagents.Middleware.FileSystem, []},
        {Sagents.Middleware.PatchToolCalls, []}
      ]

      result = SubAgent.subagent_middleware_stack(default_middleware)

      assert length(result) == 3

      assert Enum.all?(result, fn
               {mod, _config} -> mod != Sagents.Middleware.SubAgent
             end)
    end

    test "handles empty default middleware" do
      result = SubAgent.subagent_middleware_stack([])
      assert result == []
    end

    test "handles empty additional middleware" do
      default_middleware = [{SomeMiddleware, []}]
      result = SubAgent.subagent_middleware_stack(default_middleware, [])
      assert result == [{SomeMiddleware, []}]
    end

    test "filters out SubAgent middleware from MiddlewareEntry structs" do
      # Create initialized middleware list (as it would be in agent.middleware)
      {:ok, agent} =
        Agent.new(%{
          model: test_model(),
          middleware: [
            Sagents.Middleware.TodoList,
            Sagents.Middleware.SubAgent,
            Sagents.Middleware.FileSystem
          ]
        })

      # agent.middleware is now a list of MiddlewareEntry structs
      assert Enum.all?(agent.middleware, &match?(%MiddlewareEntry{}, &1))

      result = SubAgent.subagent_middleware_stack(agent.middleware)

      # SubAgent middleware should be filtered out
      refute Enum.any?(result, fn
               %MiddlewareEntry{module: Sagents.Middleware.SubAgent} -> true
               _other -> false
             end)

      # Other middleware should remain
      assert Enum.any?(result, fn
               %MiddlewareEntry{module: Sagents.Middleware.TodoList} -> true
               _other -> false
             end)

      assert Enum.any?(result, fn
               %MiddlewareEntry{module: Sagents.Middleware.FileSystem} -> true
               _other -> false
             end)

      # Should have 2 items (TodoList and FileSystem) - SubAgent filtered out
      # Note: Agent.new adds other default middleware, so we check for at least these
      assert length(result) >= 2

      # Verify NO SubAgent middleware in any format
      refute Enum.any?(result, &SubAgent.is_subagent_middleware?/1)
    end

    test "filters out SubAgent middleware from mixed formats" do
      # Mix of raw specs and MiddlewareEntry structs
      middleware_entry = %MiddlewareEntry{
        id: Sagents.Middleware.SubAgent,
        module: Sagents.Middleware.SubAgent,
        config: %{}
      }

      default_middleware = [
        {Sagents.Middleware.TodoList, []},
        middleware_entry,
        Sagents.Middleware.FileSystem
      ]

      result = SubAgent.subagent_middleware_stack(default_middleware)

      # SubAgent should be filtered out
      assert length(result) == 2
      refute Enum.any?(result, &SubAgent.is_subagent_middleware?/1)
    end
  end

  describe "subagent_middleware_stack/3 with block_middleware option" do
    alias Sagents.Middleware.SubAgent, as: SubAgentMW
    alias Sagents.Middleware.TodoList
    alias Sagents.Middleware.FileSystem

    test "no block_middleware option behaves like original function" do
      middleware = [
        TodoList,
        {FileSystem, [root: "/tmp"]},
        {SubAgentMW, [model: test_model(), middleware: []]}
      ]

      result = SubAgent.subagent_middleware_stack(middleware, [])
      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, FileSystem] = modules
    end

    test "empty block_middleware list behaves like no option" do
      middleware = [TodoList, FileSystem, SubAgentMW]

      result = SubAgent.subagent_middleware_stack(middleware, [], block_middleware: [])
      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, FileSystem] = modules
    end

    test "single module in block_middleware is filtered" do
      middleware = [
        TodoList,
        FileSystem,
        SomeOtherMiddleware,
        {SubAgentMW, []}
      ]

      result =
        SubAgent.subagent_middleware_stack(middleware, [],
          block_middleware: [SomeOtherMiddleware]
        )

      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, FileSystem] = modules
    end

    test "multiple modules in block_middleware are all filtered" do
      middleware = [
        TodoList,
        SomeOtherMiddleware,
        AnotherMiddleware,
        FileSystem,
        SubAgentMW
      ]

      result =
        SubAgent.subagent_middleware_stack(middleware, [],
          block_middleware: [SomeOtherMiddleware, AnotherMiddleware]
        )

      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, FileSystem] = modules
    end

    test "SubAgent middleware is always filtered even if not in block list" do
      middleware = [TodoList, SubAgentMW, FileSystem]

      # Block TodoList, but SubAgent middleware should also be filtered automatically
      result =
        SubAgent.subagent_middleware_stack(middleware, [], block_middleware: [TodoList])

      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [FileSystem] = modules
    end

    test "blocking module not in stack has no effect" do
      middleware = [TodoList, FileSystem, SubAgentMW]

      result =
        SubAgent.subagent_middleware_stack(middleware, [],
          block_middleware: [SomeNonExistentMiddleware]
        )

      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, FileSystem] = modules
    end

    test "additional_middleware still appended after filtering" do
      middleware = [TodoList, SomeOtherMiddleware, SubAgentMW]
      additional = [CustomMiddleware]

      result =
        SubAgent.subagent_middleware_stack(middleware, additional,
          block_middleware: [SomeOtherMiddleware]
        )

      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, CustomMiddleware] = modules
    end

    test "handles MiddlewareEntry structs in block filtering" do
      # Simulate middleware that has been initialized (as MiddlewareEntry structs)
      {:ok, agent} =
        Agent.new(
          %{
            model: test_model(),
            middleware: [TodoList, {FileSystem, [root: "/tmp", agent_id: "test"]}]
          },
          replace_default_middleware: true
        )

      # agent.middleware contains MiddlewareEntry structs
      result =
        SubAgent.subagent_middleware_stack(agent.middleware, [], block_middleware: [FileSystem])

      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList] = modules
    end
  end

  describe "is_subagent_middleware?/1" do
    test "returns true for raw SubAgent module" do
      assert SubAgent.is_subagent_middleware?(Sagents.Middleware.SubAgent)
    end

    test "returns true for SubAgent tuple" do
      assert SubAgent.is_subagent_middleware?({Sagents.Middleware.SubAgent, []})
      assert SubAgent.is_subagent_middleware?({Sagents.Middleware.SubAgent, [opt: 1]})
    end

    test "returns true for SubAgent MiddlewareEntry struct" do
      entry = %MiddlewareEntry{
        id: Sagents.Middleware.SubAgent,
        module: Sagents.Middleware.SubAgent,
        config: %{}
      }

      assert SubAgent.is_subagent_middleware?(entry)
    end

    test "returns false for other middleware modules" do
      refute SubAgent.is_subagent_middleware?(Sagents.Middleware.TodoList)
      refute SubAgent.is_subagent_middleware?({Sagents.Middleware.TodoList, []})
    end

    test "returns false for other MiddlewareEntry structs" do
      entry = %MiddlewareEntry{
        id: Sagents.Middleware.TodoList,
        module: Sagents.Middleware.TodoList,
        config: %{}
      }

      refute SubAgent.is_subagent_middleware?(entry)
    end

    test "returns false for unknown types" do
      refute SubAgent.is_subagent_middleware?("string")
      refute SubAgent.is_subagent_middleware?(123)
      refute SubAgent.is_subagent_middleware?(%{})
    end
  end

  describe "extract_middleware_module/1" do
    test "extracts module from raw atom" do
      assert SubAgent.extract_middleware_module(Sagents.Middleware.TodoList) ==
               Sagents.Middleware.TodoList
    end

    test "extracts module from tuple" do
      assert SubAgent.extract_middleware_module({Sagents.Middleware.TodoList, []}) ==
               Sagents.Middleware.TodoList

      assert SubAgent.extract_middleware_module({Sagents.Middleware.FileSystem, [opt: 1]}) ==
               Sagents.Middleware.FileSystem
    end

    test "extracts module from MiddlewareEntry struct" do
      entry = %MiddlewareEntry{
        id: Sagents.Middleware.TodoList,
        module: Sagents.Middleware.TodoList,
        config: %{some: "config"}
      }

      assert SubAgent.extract_middleware_module(entry) == Sagents.Middleware.TodoList
    end

    test "returns nil for unknown formats" do
      assert SubAgent.extract_middleware_module("string") == nil
      assert SubAgent.extract_middleware_module(123) == nil
      assert SubAgent.extract_middleware_module(%{}) == nil
      assert SubAgent.extract_middleware_module([]) == nil
    end
  end

  describe "new_from_config/1" do
    test "creates SubAgent with proper initialization" do
      agent_config = test_agent()

      parent_state = %{messages: []}

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: parent_state
        )

      assert %SubAgent{} = subagent
      assert subagent.status == :idle
      assert subagent.parent_agent_id == "test-parent"
      assert String.starts_with?(subagent.id, "test-parent-sub-")
      assert subagent.chain != nil
      assert subagent.interrupt_on == %{}
    end

    test "puts the configured agent's system prompt cache breakpoint on its system message" do
      agent_config = %{test_agent() | system_prompt_cache_control: true}

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config
        )

      assert %{content: [%{content: "Test agent", options: options}]} =
               Enum.find(subagent.chain.messages, &(&1.role == :system))

      assert options[:cache_control] == true
    end

    test "inherits max_runs from the configured agent" do
      agent_config = %{test_agent() | max_runs: 7}

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config
        )

      assert subagent.max_runs == 7
      assert Keyword.get(SubAgent.build_mode_opts(subagent), :max_runs) == 7
    end

    test "explicit max_runs overrides the configured agent" do
      agent_config = %{test_agent() | max_runs: 7}

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          max_runs: 3
        )

      assert subagent.max_runs == 3
    end

    test "stores interrupt_on from agent_config middleware" do
      agent_config =
        Agent.new!(
          %{
            model: test_model(),
            system_prompt: "Test",
            middleware: [
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"dangerous_tool" => true}]}
            ]
          },
          replace_default_middleware: true
        )

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      # HumanInTheLoop middleware transforms true into a config map
      assert subagent.interrupt_on == %{
               "dangerous_tool" => %{allowed_decisions: [:approve, :edit, :reject]}
             }
    end
  end

  describe "new_from_config/1 with an ability set" do
    defp subagent_attributes(opts) do
      subagent =
        SubAgent.new_from_config(
          [
            parent_agent_id: "parent-1",
            instructions: "Do something",
            agent_config: test_agent(),
            parent_trace: %{otel_attributes: %{"sagents.ability_set" => "billing"}}
          ] ++ opts
        )

      {subagent, subagent.chain.custom_context.otel_attributes}
    end

    test "records the set and reports it on the sub-agent's spans" do
      {subagent, attributes} =
        subagent_attributes(ability_set: "devices", ability_set_source: :requested)

      assert subagent.ability_set == "devices"
      assert subagent.ability_set_source == :requested
      assert attributes["sagents.ability_set"] == "devices"
    end

    test "a rails-only sub-agent reports no set, not the parent's" do
      {subagent, attributes} = subagent_attributes(ability_set_source: :inherited)

      assert subagent.ability_set == nil
      refute Map.has_key?(attributes, "sagents.ability_set")
    end

    test "a sub-agent not built from an ability set keeps the inherited attribute" do
      {subagent, attributes} = subagent_attributes([])

      assert subagent.ability_set_source == nil
      assert attributes["sagents.ability_set"] == "billing"
    end
  end

  describe "new_from_compiled/1" do
    test "the chain uses the compiled agent's max_retry_count" do
      compiled_agent = Agent.new!(%{model: test_model(), max_retry_count: 5})

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent
        )

      assert subagent.chain.max_retry_count == 5
    end

    test "the max_retry_count option overrides the compiled agent's value" do
      compiled_agent = Agent.new!(%{model: test_model(), max_retry_count: 5})

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent,
          max_retry_count: 2
        )

      assert subagent.chain.max_retry_count == 2
    end

    test "the chain uses the compiled agent's max_refusal_count, or the option" do
      compiled_agent = Agent.new!(%{model: test_model(), max_refusal_count: 5})

      from_agent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent
        )

      from_option =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent,
          max_refusal_count: 2
        )

      assert from_agent.chain.max_refusal_count == 5
      assert from_option.chain.max_refusal_count == 2
    end

    test "puts the compiled agent's system prompt cache breakpoint on its system message" do
      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: %{test_agent() | system_prompt_cache_control: true}
        )

      assert %{content: [%{content: "Test agent", options: options}]} =
               Enum.find(subagent.chain.messages, &(&1.role == :system))

      assert options[:cache_control] == true
    end

    test "the chain keeps LLMChain's default when no max_retry_count is set" do
      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: test_agent()
        )

      assert subagent.chain.max_retry_count == 3
      assert subagent.chain.max_refusal_count == nil
    end

    test "creates SubAgent from compiled agent" do
      compiled_agent = test_agent()

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent,
          parent_state: %{messages: []}
        )

      assert %SubAgent{} = subagent
      assert subagent.status == :idle
      assert subagent.parent_agent_id == "test-parent"
      assert subagent.chain != nil
    end

    test "stores interrupt_on from compiled_agent middleware" do
      compiled_agent =
        Agent.new!(
          %{
            model: test_model(),
            system_prompt: "Test",
            middleware: [
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"write_file" => true}]}
            ]
          },
          replace_default_middleware: true
        )

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test",
          instructions: "Task",
          compiled_agent: compiled_agent,
          parent_state: %{messages: []}
        )

      # HumanInTheLoop middleware transforms true into a config map
      assert subagent.interrupt_on == %{
               "write_file" => %{allowed_decisions: [:approve, :edit, :reject]}
             }
    end

    test "includes initial_messages in chain when provided" do
      compiled_agent = test_agent()

      initial_messages = [
        LangChain.Message.new_user!("Previous question"),
        LangChain.Message.new_assistant!("Previous answer")
      ]

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "New task",
          compiled_agent: compiled_agent,
          initial_messages: initial_messages,
          parent_state: %{messages: []}
        )

      assert %SubAgent{} = subagent
      # Chain should contain: system message + initial_messages + user instruction
      # Exact count depends on system_prompt (may be nil or present)
      assert length(subagent.chain.messages) >= 3

      # Verify initial messages are included in chain (check for content match)
      # Extract text content from messages (content is a list of ContentPart structs)
      message_texts =
        Enum.flat_map(subagent.chain.messages, fn msg ->
          Enum.map(msg.content, fn
            %LangChain.Message.ContentPart{type: :text, content: text} -> text
            _other -> ""
          end)
        end)

      assert "Previous question" in message_texts
      assert "Previous answer" in message_texts
      assert "New task" in message_texts
    end

    test "works with empty initial_messages list" do
      compiled_agent = test_agent()

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Task",
          compiled_agent: compiled_agent,
          initial_messages: [],
          parent_state: %{messages: []}
        )

      assert %SubAgent{} = subagent
      assert subagent.chain != nil
    end
  end

  describe "SubAgent status checks" do
    test "can_execute?/1 returns true for idle SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      assert SubAgent.can_execute?(subagent)
    end

    test "can_execute?/1 returns false for non-idle SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      running_subagent = %{subagent | status: :running}
      refute SubAgent.can_execute?(running_subagent)
    end

    test "can_resume?/1 returns true for interrupted SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      interrupted_subagent = %{
        subagent
        | status: :interrupted,
          interrupt_data: %{action_requests: [], hitl_tool_call_ids: []}
      }

      assert SubAgent.can_resume?(interrupted_subagent)
    end

    test "can_resume?/1 returns false for non-interrupted SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      refute SubAgent.can_resume?(subagent)
    end

    test "is_terminal?/1 returns true for completed SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      completed_subagent = %{subagent | status: :completed}
      assert SubAgent.is_terminal?(completed_subagent)
    end

    test "is_terminal?/1 returns true for error SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      error_subagent = %{subagent | status: :error, error: "test error"}
      assert SubAgent.is_terminal?(error_subagent)
    end

    test "is_terminal?/1 returns false for non-terminal SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      refute SubAgent.is_terminal?(subagent)
    end
  end

  describe "execute/1" do
    test "returns error for non-idle SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      running_subagent = %{subagent | status: :running}

      assert {:error, {:invalid_status, :running, :expected_idle}} =
               SubAgent.execute(running_subagent)
    end
  end

  describe "resume/2" do
    test "returns error for non-interrupted SubAgent" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test",
          instructions: "Task",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      assert {:error, {:invalid_status, :idle, :expected_interrupted}} =
               SubAgent.resume(subagent, [])
    end
  end

  describe "SubAgentConfig until_tool field" do
    test "Config.new accepts until_tool as a string" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool("submit")],
        until_tool: "submit"
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.until_tool == "submit"
    end

    test "Config.new accepts until_tool as a list of strings" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool("submit"), test_tool("finalize")],
        until_tool: ["submit", "finalize"]
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.until_tool == ["submit", "finalize"]
    end

    test "Config.new defaults until_tool to nil when not provided" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool()]
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.until_tool == nil
    end

    test "Config rejects until_tool referencing nonexistent tool" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool("real_tool")],
        until_tool: "nonexistent"
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      errors = errors_on(changeset)
      assert errors[:until_tool]
      assert hd(errors[:until_tool]) =~ "nonexistent"
    end

    test "Config rejects until_tool list with nonexistent tool" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool("real_tool")],
        until_tool: ["real_tool", "nonexistent"]
      }

      assert {:error, changeset} = SubAgentConfig.new(attrs)
      errors = errors_on(changeset)
      assert errors[:until_tool]
      assert hd(errors[:until_tool]) =~ "nonexistent"
    end

    test "Config accepts valid until_tool name" do
      tool = test_tool("submit_result")

      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [tool],
        until_tool: "submit_result"
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.until_tool == "submit_result"
    end
  end

  describe "SubAgent until_tool schema field" do
    test "SubAgent struct has until_tool field defaulting to nil" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      assert %SubAgent{} = subagent
      assert subagent.until_tool == nil
    end
  end

  describe "new_from_config/1 with until_tool" do
    test "passes until_tool from opts to SubAgent struct" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []},
          until_tool: "submit"
        )

      assert %SubAgent{} = subagent
      assert subagent.until_tool == "submit"
    end

    test "passes until_tool list from opts to SubAgent struct" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []},
          until_tool: ["submit", "finalize"]
        )

      assert %SubAgent{} = subagent
      assert subagent.until_tool == ["submit", "finalize"]
    end

    test "defaults until_tool to nil when not in opts" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      assert subagent.until_tool == nil
    end
  end

  describe "new_from_compiled/1 with until_tool" do
    test "passes until_tool from opts to SubAgent struct" do
      compiled_agent = test_agent()

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent,
          parent_state: %{messages: []},
          until_tool: "submit"
        )

      assert %SubAgent{} = subagent
      assert subagent.until_tool == "submit"
    end

    test "defaults until_tool to nil when not in opts" do
      compiled_agent = test_agent()

      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: compiled_agent,
          parent_state: %{messages: []}
        )

      assert subagent.until_tool == nil
    end
  end

  describe "suppress_debug_events" do
    test "Config.new casts suppress_debug_events" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool()],
        suppress_debug_events: true
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.suppress_debug_events == true
    end

    test "Config.new defaults suppress_debug_events to false" do
      attrs = %{
        name: "test-agent",
        description: "A test agent",
        system_prompt: "You are a test agent",
        tools: [test_tool()]
      }

      assert {:ok, config} = SubAgentConfig.new(attrs)
      assert config.suppress_debug_events == false
    end

    test "new_from_config passes suppress_debug_events to the SubAgent struct" do
      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: test_agent(),
          parent_state: %{messages: []},
          suppress_debug_events: true
        )

      assert %SubAgent{suppress_debug_events: true} = subagent
    end

    test "new_from_compiled passes suppress_debug_events to the SubAgent struct" do
      subagent =
        SubAgent.new_from_compiled(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          compiled_agent: test_agent(),
          parent_state: %{messages: []},
          suppress_debug_events: true
        )

      assert %SubAgent{suppress_debug_events: true} = subagent
    end

    test "both constructors default suppress_debug_events to false" do
      opts = [
        parent_agent_id: "test-parent",
        instructions: "Do something",
        parent_state: %{messages: []}
      ]

      from_config = SubAgent.new_from_config([agent_config: test_agent()] ++ opts)
      from_compiled = SubAgent.new_from_compiled([compiled_agent: test_agent()] ++ opts)

      assert %SubAgent{suppress_debug_events: false} = from_config
      assert %SubAgent{suppress_debug_events: false} = from_compiled
    end
  end

  describe "build_mode_opts/1" do
    test "returns just mode when no HITL and no until_tool" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :mode) == Sagents.Modes.AgentExecution
      refute Keyword.has_key?(opts, :middleware)
      refute Keyword.has_key?(opts, :until_tool)
    end

    test "returns opts with middleware entry when HITL interrupt_on is set" do
      agent_config =
        Agent.new!(
          %{
            model: test_model(),
            system_prompt: "Test",
            middleware: [
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"dangerous_tool" => true}]}
            ]
          },
          replace_default_middleware: true
        )

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :mode) == Sagents.Modes.AgentExecution
      assert [%MiddlewareEntry{} = entry] = Keyword.get(opts, :middleware)
      assert entry.module == Sagents.Middleware.HumanInTheLoop
      assert is_map(entry.config.interrupt_on)
      assert Map.has_key?(entry.config.interrupt_on, "dangerous_tool")
    end

    test "returns opts with until_tool when set" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []},
          until_tool: "submit"
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :mode) == Sagents.Modes.AgentExecution
      assert Keyword.get(opts, :until_tool) == "submit"
      refute Keyword.has_key?(opts, :middleware)
    end

    test "returns opts with both middleware and until_tool when both are set" do
      agent_config =
        Agent.new!(
          %{
            model: test_model(),
            system_prompt: "Test",
            middleware: [
              {Sagents.Middleware.HumanInTheLoop, [interrupt_on: %{"write_file" => true}]}
            ]
          },
          replace_default_middleware: true
        )

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []},
          until_tool: ["submit", "finalize"]
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :mode) == Sagents.Modes.AgentExecution
      assert [%MiddlewareEntry{}] = Keyword.get(opts, :middleware)
      assert Keyword.get(opts, :until_tool) == ["submit", "finalize"]
    end

    test "threads require_tool_success: true alongside until_tool when set" do
      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: test_agent(),
          parent_state: %{messages: []},
          until_tool: "submit",
          require_tool_success: true
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :until_tool) == "submit"
      assert Keyword.get(opts, :require_tool_success) == true
    end

    test "threads require_tool_success: false by default with until_tool" do
      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: test_agent(),
          parent_state: %{messages: []},
          until_tool: "submit"
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :until_tool) == "submit"
      assert Keyword.get(opts, :require_tool_success) == false
    end

    test "omits until-tool keys entirely when no until_tool is set" do
      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: test_agent(),
          parent_state: %{messages: []}
        )

      opts = SubAgent.build_mode_opts(subagent)

      refute Keyword.has_key?(opts, :until_tool)
      refute Keyword.has_key?(opts, :require_tool_success)
    end

    test "does not include middleware when interrupt_on is empty map" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      # Verify interrupt_on is empty
      assert subagent.interrupt_on == %{}

      opts = SubAgent.build_mode_opts(subagent)

      refute Keyword.has_key?(opts, :middleware)
    end

    test "returns opts with max_runs when set" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []},
          max_runs: 100
        )

      opts = SubAgent.build_mode_opts(subagent)

      assert Keyword.get(opts, :max_runs) == 100
    end

    test "does not include max_runs when not set" do
      agent_config = test_agent()

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "test-parent",
          instructions: "Do something",
          agent_config: agent_config,
          parent_state: %{messages: []}
        )

      opts = SubAgent.build_mode_opts(subagent)

      refute Keyword.has_key?(opts, :max_runs)
    end
  end

  describe "new_from_config/1 with :initial_messages" do
    test "defaults to no extra messages — chain is [system, user]" do
      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "parent",
          instructions: "Do work",
          agent_config: test_agent()
        )

      assert [%LangChain.Message{role: :system}, %LangChain.Message{role: :user}] =
               subagent.chain.messages
    end

    test "slots :initial_messages between system and user" do
      msg_a = LangChain.Message.new_assistant!("preamble A")
      msg_b = LangChain.Message.new_assistant!("preamble B")

      subagent =
        SubAgent.new_from_config(
          parent_agent_id: "parent",
          instructions: "Do work",
          agent_config: test_agent(),
          initial_messages: [msg_a, msg_b]
        )

      assert [
               %LangChain.Message{role: :system},
               ^msg_a,
               ^msg_b,
               %LangChain.Message{role: :user}
             ] = subagent.chain.messages
    end
  end

  describe "subagent_middleware_stack/3 excludes AskUserQuestion from inheritance" do
    alias Sagents.Middleware.AskUserQuestion
    alias Sagents.Middleware.FileSystem
    alias Sagents.Middleware.TodoList

    test "is filtered without being named in block_middleware" do
      middleware = [TodoList, AskUserQuestion, FileSystem]

      result = SubAgent.subagent_middleware_stack(middleware)
      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, FileSystem] = modules
    end

    test "is filtered from initialized MiddlewareEntry structs" do
      # agent.middleware holds MiddlewareEntry structs rather than raw specs.
      # This is the shape the production path actually passes in.
      {:ok, agent} =
        Agent.new(%{
          model: test_model(),
          middleware: [TodoList, AskUserQuestion, FileSystem]
        })

      assert Enum.any?(agent.middleware, &match?(%MiddlewareEntry{module: AskUserQuestion}, &1))

      result = SubAgent.subagent_middleware_stack(agent.middleware)

      refute Enum.any?(result, &match?(%MiddlewareEntry{module: AskUserQuestion}, &1))
      assert Enum.any?(result, &match?(%MiddlewareEntry{module: TodoList}, &1))
    end

    test "is filtered when the tool has a configured name" do
      {:ok, agent} =
        Agent.new(%{
          model: test_model(),
          middleware: [TodoList, {AskUserQuestion, tool_name: "request_user_choice"}]
        })

      result = SubAgent.subagent_middleware_stack(agent.middleware)

      refute Enum.any?(result, &match?(%MiddlewareEntry{module: AskUserQuestion}, &1))
    end

    test "is still filtered when block_middleware names other modules" do
      middleware = [TodoList, AskUserQuestion, FileSystem]

      result = SubAgent.subagent_middleware_stack(middleware, [], block_middleware: [FileSystem])
      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList] = modules
    end

    test "is kept when the sub-agent asks for it explicitly" do
      # Only inheritance is filtered. A SubAgent.Config naming AskUserQuestion in
      # its own :middleware list passes it through additional_middleware, which
      # is the opt-back-in route.
      result = SubAgent.subagent_middleware_stack([TodoList, AskUserQuestion], [AskUserQuestion])
      modules = Enum.map(result, &SubAgent.extract_middleware_module/1)

      assert [TodoList, AskUserQuestion] = modules
    end

    test "removes the ask_user_question tool from an inheriting sub-agent" do
      # The point of the exclusion: the sub-agent must not be handed a tool the
      # task-subagent system prompt then has to tell it not to use.
      {:ok, parent} =
        Agent.new(%{
          model: test_model(),
          middleware: [TodoList, AskUserQuestion]
        })

      assert "ask_user" in Enum.map(parent.tools, & &1.name)

      {:ok, subagent} =
        Agent.new(%{
          model: test_model(),
          middleware:
            parent.middleware
            |> SubAgent.subagent_middleware_stack()
            |> MiddlewareEntry.to_raw_specs()
        })

      refute "ask_user" in Enum.map(subagent.tools, & &1.name)
    end
  end

  # Helper function to extract errors from changeset
  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        # Use inspect for complex types that don't implement String.Chars
        str_value =
          if is_binary(value) or is_number(value) or is_atom(value) do
            to_string(value)
          else
            inspect(value)
          end

        String.replace(acc, "%{#{key}}", str_value)
      end)
    end)
  end
end
