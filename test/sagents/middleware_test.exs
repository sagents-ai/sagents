defmodule Sagents.MiddlewareTest do
  use ExUnit.Case, async: true

  alias Sagents.Middleware
  alias Sagents.MiddlewareEntry

  # Test middleware implementations

  defmodule MinimalMiddleware do
    @behaviour Middleware

    # All callbacks are optional, so this is valid
  end

  defmodule FullMiddleware do
    @behaviour Middleware

    @impl true
    def init(opts) do
      config = %{
        enabled: Keyword.get(opts, :enabled, true),
        name: Keyword.get(opts, :name, "full")
      }

      {:ok, config}
    end

    @impl true
    def system_prompt(config) do
      "System prompt from #{config.name}"
    end

    @impl true
    def tools(_config) do
      [
        LangChain.Function.new!(%{
          name: "test_tool",
          description: "A test tool",
          function: fn _args, _params -> {:ok, "result"} end
        })
      ]
    end

    @impl true
    def before_model(state, config) do
      updated_state = Map.put(state, :before_hook_called, config.name)
      {:ok, updated_state}
    end

    @impl true
    def after_model(state, config) do
      updated_state = Map.put(state, :after_hook_called, config.name)
      {:ok, updated_state}
    end

    @impl true
    def state_schema do
      __MODULE__.State
    end
  end

  defmodule FailingInitMiddleware do
    @behaviour Middleware

    @impl true
    def init(_opts) do
      {:error, "initialization failed"}
    end
  end

  defmodule MultiPromptMiddleware do
    @behaviour Middleware

    @impl true
    def system_prompt(_config) do
      ["First prompt", "Second prompt"]
    end
  end

  defmodule CallbackMiddleware do
    @behaviour Middleware

    @impl true
    def init(opts) do
      {:ok, Map.new(opts)}
    end

    @impl true
    def callbacks(config) do
      test_pid = config.test_pid

      %{
        on_llm_token_usage: fn _chain, usage ->
          send(test_pid, {:token_usage, usage})
        end
      }
    end
  end

  defmodule EmptyCallbackMiddleware do
    @behaviour Middleware

    @impl true
    def callbacks(_config) do
      %{}
    end
  end

  describe "normalize/1" do
    test "normalizes bare module to tuple" do
      assert {MinimalMiddleware, []} = Middleware.normalize(MinimalMiddleware)
    end

    test "passes through {module, opts} tuple" do
      assert {MinimalMiddleware, [key: "value"]} =
               Middleware.normalize({MinimalMiddleware, [key: "value"]})
    end

    test "raises on invalid specification" do
      assert_raise ArgumentError, fn ->
        Middleware.normalize("invalid")
      end
    end
  end

  describe "init_middleware/1" do
    test "initializes middleware with bare module" do
      %MiddlewareEntry{module: module, config: config, id: id} =
        Middleware.init_middleware(MinimalMiddleware)

      assert module == MinimalMiddleware
      assert config == %{}
      assert id == MinimalMiddleware
    end

    test "initializes middleware with options" do
      %MiddlewareEntry{module: module, config: config, id: id} =
        Middleware.init_middleware({FullMiddleware, [name: "custom"]})

      assert module == FullMiddleware
      assert config.name == "custom"
      assert config.enabled == true
      assert id == FullMiddleware
    end

    test "raises on initialization failure" do
      assert_raise RuntimeError, ~r/Failed to initialize/, fn ->
        Middleware.init_middleware(FailingInitMiddleware)
      end
    end
  end

  describe "get_system_prompt/1" do
    test "returns empty string for minimal middleware" do
      mw = Middleware.init_middleware(MinimalMiddleware)
      assert Middleware.get_system_prompt(mw) == ""
    end

    test "returns prompt string from middleware" do
      mw = Middleware.init_middleware({FullMiddleware, [name: "test"]})
      prompt = Middleware.get_system_prompt(mw)
      assert prompt == "System prompt from test"
    end

    test "joins list of prompts" do
      mw = Middleware.init_middleware(MultiPromptMiddleware)
      prompt = Middleware.get_system_prompt(mw)
      assert prompt == "First prompt\n\nSecond prompt"
    end
  end

  describe "get_tools/1" do
    test "returns empty list for minimal middleware" do
      mw = Middleware.init_middleware(MinimalMiddleware)
      assert Middleware.get_tools(mw) == []
    end

    test "returns tools from middleware" do
      mw = Middleware.init_middleware(FullMiddleware)
      tools = Middleware.get_tools(mw)
      assert length(tools) == 1
      assert hd(tools).name == "test_tool"
    end
  end

  describe "apply_before_model/2" do
    test "returns unchanged state for minimal middleware" do
      mw = Middleware.init_middleware(MinimalMiddleware)
      state = %{key: "value"}

      assert {:ok, ^state} = Middleware.apply_before_model(state, mw)
    end

    test "applies before_model hook" do
      mw = Middleware.init_middleware({FullMiddleware, [name: "test"]})
      state = %{key: "value"}

      assert {:ok, updated_state} = Middleware.apply_before_model(state, mw)
      assert updated_state.before_hook_called == "test"
      assert updated_state.key == "value"
    end
  end

  describe "apply_after_model/2" do
    test "returns unchanged state for minimal middleware" do
      mw = Middleware.init_middleware(MinimalMiddleware)
      state = %{key: "value"}

      assert {:ok, ^state} = Middleware.apply_after_model(state, mw)
    end

    test "applies after_model hook" do
      mw = Middleware.init_middleware({FullMiddleware, [name: "test"]})
      state = %{key: "value"}

      assert {:ok, updated_state} = Middleware.apply_after_model(state, mw)
      assert updated_state.after_hook_called == "test"
      assert updated_state.key == "value"
    end
  end

  describe "apply_handle_info/3" do
    defmodule HandleInfoMiddleware do
      @behaviour Middleware

      @impl true
      def handle_info({:job_finished, job_id}, state, _config) do
        {:ok, Map.put(state, :finished_job, job_id)}
      end

      def handle_info({:job_failed, job_id}, _state, _config) do
        {:error, {:job_failed, job_id}}
      end

      # The two clauses below match, then fail inside the handler.
      def handle_info({:clause_error_inside, value}, state, _config) do
        {:ok, Map.put(state, :checked, only_ok(value))}
      end

      def handle_info({:undefined_function_inside, module}, state, _config) do
        {:ok, Map.put(state, :result, module.not_a_function())}
      end

      defp only_ok(:ok), do: :ok
    end

    test "skips a middleware that does not implement the callback" do
      entry = Middleware.init_middleware(MinimalMiddleware)

      assert :skip = Middleware.apply_handle_info({:job_finished, "job-1"}, %{}, entry)
    end

    test "skips a middleware when no clause of the callback matches the message" do
      entry = Middleware.init_middleware(HandleInfoMiddleware)

      assert :skip = Middleware.apply_handle_info(:unrelated_message, %{}, entry)
    end

    test "returns the state from a matching clause" do
      entry = Middleware.init_middleware(HandleInfoMiddleware)
      state = %{key: "value"}

      assert {:ok, %{key: "value", finished_job: "job-1"}} =
               Middleware.apply_handle_info({:job_finished, "job-1"}, state, entry)
    end

    test "returns the error from a matching clause" do
      entry = Middleware.init_middleware(HandleInfoMiddleware)

      assert {:error, {:job_failed, "job-1"}} =
               Middleware.apply_handle_info({:job_failed, "job-1"}, %{}, entry)
    end

    test "raises a clause error that comes from inside a matching clause" do
      entry = Middleware.init_middleware(HandleInfoMiddleware)

      error =
        assert_raise FunctionClauseError, fn ->
          Middleware.apply_handle_info({:clause_error_inside, :not_ok}, %{}, entry)
        end

      assert %{module: HandleInfoMiddleware, function: :only_ok, arity: 1} = error
    end

    test "raises an undefined function error that comes from inside a matching clause" do
      entry = Middleware.init_middleware(HandleInfoMiddleware)

      error =
        assert_raise UndefinedFunctionError, fn ->
          Middleware.apply_handle_info(
            {:undefined_function_inside, MinimalMiddleware},
            %{},
            entry
          )
        end

      assert %{module: MinimalMiddleware, function: :not_a_function, arity: 0} = error
    end
  end

  describe "middleware composition" do
    test "multiple middleware can be initialized" do
      middleware_list = [
        MinimalMiddleware,
        {FullMiddleware, [name: "first"]},
        {FullMiddleware, [name: "second"]}
      ]

      initialized = Enum.map(middleware_list, &Middleware.init_middleware/1)

      assert length(initialized) == 3
    end

    test "system prompts can be collected from multiple middleware" do
      middleware_list = [
        {FullMiddleware, [name: "first"]},
        {FullMiddleware, [name: "second"]}
      ]

      prompts =
        middleware_list
        |> Enum.map(&Middleware.init_middleware/1)
        |> Enum.map(&Middleware.get_system_prompt/1)

      assert length(prompts) == 2
      assert Enum.at(prompts, 0) == "System prompt from first"
      assert Enum.at(prompts, 1) == "System prompt from second"
    end

    test "tools can be collected from multiple middleware" do
      middleware_list = [
        FullMiddleware,
        FullMiddleware
      ]

      tools =
        middleware_list
        |> Enum.map(&Middleware.init_middleware/1)
        |> Enum.flat_map(&Middleware.get_tools/1)

      assert length(tools) == 2
    end

    test "before_model hooks are applied in order" do
      defmodule BeforeMiddleware1 do
        @behaviour Middleware

        @impl true
        def before_model(state, _config) do
          calls = Map.get(state, :calls, [])
          {:ok, Map.put(state, :calls, calls ++ [:before1])}
        end
      end

      defmodule BeforeMiddleware2 do
        @behaviour Middleware

        @impl true
        def before_model(state, _config) do
          calls = Map.get(state, :calls, [])
          {:ok, Map.put(state, :calls, calls ++ [:before2])}
        end
      end

      middleware = [
        Middleware.init_middleware(BeforeMiddleware1),
        Middleware.init_middleware(BeforeMiddleware2)
      ]

      state = %{calls: []}

      final_state =
        Enum.reduce(middleware, {:ok, state}, fn mw, {:ok, current_state} ->
          Middleware.apply_before_model(current_state, mw)
        end)

      assert {:ok, %{calls: [:before1, :before2]}} = final_state
    end

    test "after_model hooks should be applied in reverse order" do
      defmodule AfterMiddleware1 do
        @behaviour Middleware

        @impl true
        def after_model(state, _config) do
          calls = Map.get(state, :calls, [])
          {:ok, Map.put(state, :calls, calls ++ [:after1])}
        end
      end

      defmodule AfterMiddleware2 do
        @behaviour Middleware

        @impl true
        def after_model(state, _config) do
          calls = Map.get(state, :calls, [])
          {:ok, Map.put(state, :calls, calls ++ [:after2])}
        end
      end

      middleware = [
        Middleware.init_middleware(AfterMiddleware1),
        Middleware.init_middleware(AfterMiddleware2)
      ]

      state = %{calls: []}

      # Apply in reverse order (as Agent.execute would do)
      final_state =
        middleware
        |> Enum.reverse()
        |> Enum.reduce({:ok, state}, fn mw, {:ok, current_state} ->
          Middleware.apply_after_model(current_state, mw)
        end)

      assert {:ok, %{calls: [:after2, :after1]}} = final_state
    end
  end

  describe "get_callbacks/1" do
    test "returns nil for middleware without callbacks/1" do
      mw = Middleware.init_middleware(MinimalMiddleware)
      assert Middleware.get_callbacks(mw) == nil
    end

    test "returns empty map for middleware with empty callbacks" do
      mw = Middleware.init_middleware(EmptyCallbackMiddleware)
      assert Middleware.get_callbacks(mw) == %{}
    end

    test "returns callback handler map from middleware" do
      mw = Middleware.init_middleware({CallbackMiddleware, [test_pid: self()]})
      callbacks = Middleware.get_callbacks(mw)

      assert is_map(callbacks)
      assert is_function(callbacks.on_llm_token_usage)
    end
  end

  describe "collect_callbacks/1" do
    test "returns empty list when no middleware has callbacks" do
      middleware = [
        Middleware.init_middleware(MinimalMiddleware),
        Middleware.init_middleware(FullMiddleware)
      ]

      assert Middleware.collect_callbacks(middleware) == []
    end

    test "collects callback maps from middleware, filtering nils" do
      middleware = [
        Middleware.init_middleware(MinimalMiddleware),
        Middleware.init_middleware({CallbackMiddleware, [test_pid: self()]}),
        Middleware.init_middleware(EmptyCallbackMiddleware)
      ]

      result = Middleware.collect_callbacks(middleware)

      # MinimalMiddleware returns nil (no callbacks/1), so it's filtered out.
      # CallbackMiddleware and EmptyCallbackMiddleware both define callbacks/1.
      assert length(result) == 2
    end

    test "collects callbacks from multiple middleware" do
      middleware = [
        Middleware.init_middleware({CallbackMiddleware, [test_pid: self()]}),
        Middleware.init_middleware({CallbackMiddleware, [test_pid: self()]})
      ]

      result = Middleware.collect_callbacks(middleware)
      assert length(result) == 2
    end

    test "returns empty list for empty middleware list" do
      assert Middleware.collect_callbacks([]) == []
    end
  end

  describe "apply_restorable_interrupt?/2" do
    defmodule RestorableYesMiddleware do
      @behaviour Middleware

      @impl true
      def restorable_interrupt?(%{type: :my_type}), do: true
      def restorable_interrupt?(_other), do: false
    end

    defmodule RestorableRaisesMiddleware do
      @behaviour Middleware

      @impl true
      def restorable_interrupt?(_other), do: raise("boom")
    end

    test "returns false when middleware does not implement the callback" do
      entry = Middleware.init_middleware(MinimalMiddleware)
      refute Middleware.apply_restorable_interrupt?(entry, %{type: :my_type})
    end

    test "returns true when the middleware claims the interrupt type" do
      entry = Middleware.init_middleware(RestorableYesMiddleware)
      assert Middleware.apply_restorable_interrupt?(entry, %{type: :my_type})
    end

    test "returns false when the middleware does not claim the interrupt type" do
      entry = Middleware.init_middleware(RestorableYesMiddleware)
      refute Middleware.apply_restorable_interrupt?(entry, %{type: :other})
    end

    test "returns false (does not propagate) when the callback raises" do
      entry = Middleware.init_middleware(RestorableRaisesMiddleware)
      refute Middleware.apply_restorable_interrupt?(entry, %{type: :anything})
    end

    test "returns false for non-map interrupt_data" do
      entry = Middleware.init_middleware(RestorableYesMiddleware)
      refute Middleware.apply_restorable_interrupt?(entry, nil)
      refute Middleware.apply_restorable_interrupt?(entry, "string")
    end
  end

  describe "side_chain_context/2" do
    test "carries the state's agent_id, conversation_id and user_request_seq" do
      state =
        Sagents.State.new!(%{agent_id: "agent-1", conversation_id: "conv-1", user_request_seq: 3})

      assert Middleware.side_chain_context(state) == %{
               agent_id: "agent-1",
               conversation_id: "conv-1",
               user_request_seq: 3
             }
    end

    test "keeps a nil conversation_id and the default user_request_seq" do
      context = Middleware.side_chain_context(Sagents.State.new!(%{agent_id: "agent-1"}))

      assert Map.has_key?(context, :conversation_id)
      assert context.conversation_id == nil
      assert context.user_request_seq == 0
    end

    test "adds extra entries, with the identity keys winning over the same keys in extra" do
      state =
        Sagents.State.new!(%{agent_id: "agent-1", conversation_id: "conv-1", user_request_seq: 3})

      context =
        Middleware.side_chain_context(state, %{
          agent_id: "other-agent",
          conversation_id: "other-conv",
          user_request_seq: 99,
          otel_attributes: %{"tenant.id" => "t-1"}
        })

      assert context.agent_id == "agent-1"
      assert context.conversation_id == "conv-1"
      assert context.user_request_seq == 3
      assert context.otel_attributes == %{"tenant.id" => "t-1"}
    end
  end
end
