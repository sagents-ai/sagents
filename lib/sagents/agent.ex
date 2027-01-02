defmodule Sagents.Agent do
  @moduledoc """
  Main entry point for creating Agents.

  A Agent is an AI agent with composable middleware that provides
  capabilities like TODO management, filesystem operations, and task delegation.

  ## Basic Usage

      # Create agent with default middleware
      {:ok, agent} = Agent.new(%{
        agent_id: "my-agent-1",
        model: ChatAnthropic.new!(%{model: "claude-sonnet-4-6"}),
        base_system_prompt: "You are a helpful assistant."
      })

      # Execute with messages
      state = State.new!(%{messages: [%{role: "user", content: "Hello!"}]})
      {:ok, result_state} = Agent.execute(agent, state)

  ## Middleware Composition

      # Append custom middleware to defaults
      {:ok, agent} = Agent.new(%{
        model: model,
        middleware: [MyCustomMiddleware]
      })

      # Customize default middleware
      {:ok, agent} = Agent.new(
        %{model: model},
        filesystem_opts: [long_term_memory: true]
      )

      # Provide complete middleware stack
      {:ok, agent} = Agent.new(
        %{
          model: model,
          middleware: [{MyMiddleware, []}]
        },
        replace_default_middleware: true
      )
  """

  use Ecto.Schema
  import Ecto.Changeset
  require Logger

  alias __MODULE__
  alias Sagents.AbilitySets
  alias Sagents.AbilitySets.Switch
  alias Sagents.AgentUtils
  alias Sagents.UserRequest
  alias Sagents.Message.DisplayHelpers
  alias Sagents.Middleware
  alias Sagents.MiddlewareEntry
  alias Sagents.State
  alias Sagents.ToolSearch
  alias LangChain.LangChainError
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.ChatModels.ChatReqLLM
  # ChatReqLLM is compiled only when the optional req_llm dependency is present.
  @compile {:no_warn_undefined, ChatReqLLM}
  alias LangChain.Message
  alias LangChain.Message.ContentPart
  alias LangChain.Message.ToolResult
  alias LangChain.Chains.LLMChain
  alias Sagents.Middleware.HumanInTheLoop

  @primary_key false
  embedded_schema do
    field :agent_id, :string
    field :model, :any, virtual: true
    field :base_system_prompt, :string
    field :assembled_system_prompt, :string
    field :tools, {:array, :any}, default: [], virtual: true
    field :middleware, {:array, :any}, default: [], virtual: true
    field :name, :string
    field :filesystem_scope, :any, virtual: true
    # Integrator-defined scope struct (e.g., MyApp.Accounts.Scope). Opaque to
    # sagents. NOT serialized — scope is session state that belongs to the
    # caller starting the agent, not to persisted conversations.
    field :scope, :any, virtual: true, default: nil
    # Caller-supplied context merged into LLMChain.custom_context for tool functions.
    field :tool_context, :map, default: %{}, virtual: true
    # Flat map of OpenTelemetry span attributes describing this agent's context
    # (tenant, user, feature). Forwarded to LLMChain.custom_context under the
    # `:otel_attributes` key LangChain reserves, which puts them on every span the
    # agent produces. Not serialized: like `:scope`, this is session state belonging
    # to the caller that started the agent, not to the persisted conversation.
    field :otel_attributes, :map, default: %{}, virtual: true
    # Timeout for async tool execution. Integer (ms) or :infinity.
    # Overrides application config when set. See LLMChain docs for details.
    field :async_tool_timeout, :any, virtual: true
    # Fallback models to use when primary model fails
    field :fallback_models, {:array, :any}, default: [], virtual: true
    # Optional function to modify chain before each LLM attempt (including first)
    # Signature: (LLMChain.t() -> LLMChain.t())
    field :before_fallback, :any, virtual: true
    # Custom LLMChain execution mode module. Must implement the
    # LangChain.Chains.LLMChain.Mode behaviour. Defaults to
    # Sagents.Modes.AgentExecution when nil.
    field :mode, :any, virtual: true
    # Maximum number of LLM calls per execution. Overrides the mode's default
    # (50 for AgentExecution). Can also be overridden per-invocation via
    # Agent.execute/3 opts.
    field :max_runs, :integer, virtual: true
    # Maximum consecutive failed rounds (tool errors or rejected LLM responses)
    # before the chain stops with "exceeded_failure_count". Uses LLMChain's
    # default (3) when nil.
    field :max_retry_count, :integer, virtual: true
    # Maximum consecutive refusal rounds (tool rounds whose errors are all
    # refusals: calls turned down before they changed anything). When nil, a
    # refusal round counts against max_retry_count. See LLMChain's
    # "Failure Limits" docs.
    field :max_refusal_count, :integer, virtual: true
    # Prompt cache breakpoint at the end of base_system_prompt: `true` or a
    # cache_control map. nil sends the system prompt as one content part.
    field :system_prompt_cache_control, :any, virtual: true
    # What each ability set sends (`Sagents.AbilitySets.Index`), computed in
    # new/2 when the stack holds a `Sagents.Middleware.AbilitySetSwitcher`; nil
    # otherwise.
    field :ability_index, :any, virtual: true, default: nil
    # The tool search namespaces the agent's tools declare
    # (`Sagents.ToolSearch.index/0`), computed in new/2 when the stack holds a
    # `Sagents.Middleware.ToolSearch`; nil otherwise.
    field :tool_search_index, :any, virtual: true, default: nil
  end

  @type t :: %Agent{}

  @typedoc """
  Result of `execute/3` (and `resume/4`).

  The `{:ok, state, tool_result}` shape is returned for `:until_tool` /
  `:until_tool_success` completions; the third element is the matching
  `LangChain.Message.ToolResult`.
  """
  @type execute_result ::
          {:ok, State.t()}
          | {:ok, State.t(), ToolResult.t()}
          | {:interrupt, State.t(), any()}
          | {:pause, State.t()}
          | {:error, any()}

  @create_fields [
    :agent_id,
    :model,
    :base_system_prompt,
    :assembled_system_prompt,
    :tools,
    :middleware,
    :name,
    :filesystem_scope,
    :scope,
    :tool_context,
    :otel_attributes,
    :async_tool_timeout,
    :fallback_models,
    :before_fallback,
    :mode,
    :max_runs,
    :max_retry_count,
    :max_refusal_count,
    :system_prompt_cache_control
  ]
  @required_fields [:agent_id, :model]

  # Keys `new/2` reads from its `opts` keyword list. Ecto's `cast/3` drops unknown
  # keys, so one of these placed in `attrs` would be ignored without an error.
  @option_keys [
    :replace_default_middleware,
    :todo_opts,
    :filesystem_opts,
    :summarization_opts,
    :subagent_opts,
    :interrupt_on
  ]

  @doc """
  Create a new Agent.

  ## Attributes

  - `:agent_id` - Unique identifier for the agent (optional, auto-generated if not provided)
  - `:model` - LangChain ChatModel struct (required)
  - `:base_system_prompt` - Base system instructions
  - `:tools` - Additional tools beyond middleware (default: [])
  - `:middleware` - List of middleware modules/configs (default: [])
  - `:name` - Agent name for identification (default: nil)
  - `:filesystem_scope` - Optional scope key for referencing an independently-running filesystem (e.g., `{:user, 123}`, `{:project, 456}`)
  - `:scope` - Integrator-defined scope struct (e.g., `%MyApp.Accounts.Scope{}`). Opaque
    to Sagents — propagated as the first positional argument to persistence callbacks
    (`AgentPersistence`, `DisplayMessagePersistence`, `FileSystemCallbacks`) and auto-merged
    into tool-call `custom_context` under the canonical `:scope` key. Default: `nil`.
    Note: **not serialized** — scope is session/runtime state belonging to the caller
    starting the agent, not to persisted conversations. On restore, scope comes from the
    fresh Coordinator invocation that starts the agent.
  - `:tool_context` - Map of caller-supplied data merged into `LLMChain.custom_context`
    so every tool function receives it as part of its second argument. Internal keys
    (`:state`, `:parent_middleware`, `:parent_tools`, `:scope`) always take precedence on
    collision. (default: `%{}`)
  - `:otel_attributes` - Flat map of OpenTelemetry span attributes describing this agent's
    context, e.g. `%{"user.id" => user.id, "organization.id" => org.id}`. Applied to every
    span the agent produces: the `invoke_agent` chain span, each `chat` span, and each
    `execute_tool` span, including tools running in their own process. Keys may be strings
    or atoms; namespace application-specific ones (`myapp.*`). See `put_otel_attributes/2`
    to add to them after construction. Not serialized. (default: `%{}`)
  - `:async_tool_timeout` - Timeout for parallel tool execution. Integer (milliseconds) or
    `:infinity`. Overrides application-level config. See LLMChain module docs for details.
    (default: uses application config or `:infinity`)
  - `:fallback_models` - List of ChatModel structs to try if primary model fails (default: [])
  - `:before_fallback` - Optional function to modify chain before each attempt (default: nil).
    Signature: `fn chain -> modified_chain end`.
    Useful for provider-specific system prompts or modifications
  - `:max_runs` - Maximum number of LLM calls per execution (default: 50 for AgentExecution mode).
    Agents with many tools or complex middleware may need higher values. Can also be overridden
    per-invocation via `execute/3` opts: `execute(agent, state, max_runs: 100)`.
  - `:max_retry_count` - Maximum consecutive failed rounds before execution stops with an
    `"exceeded_failure_count"` error. A round fails when any of its tool results is an error.
    A positive integer. (default: LangChain's `LLMChain` default of 3)
  - `:max_refusal_count` - Maximum consecutive refusal rounds: tool rounds whose errors are all
    refusals, calls turned down before they changed anything (see
    `LangChain.Message.ToolResult`). When set, refusal rounds are counted apart from
    `:max_retry_count`. A positive integer. (default: `nil`, a refusal round counts as a failed
    round)
  - `:system_prompt_cache_control` - Puts a prompt cache breakpoint at the end of
    `:base_system_prompt`. `true` or a `cache_control` map such as
    `%{"type" => "ephemeral", "ttl" => "1h"}`. The system message is then sent as two content
    parts: the base prompt carrying the breakpoint, then the middleware system prompts.
    Conversations whose tools and base prompt match share the cached prefix, while middleware
    prompts can differ per user. Keep per-user text out of the base prompt, or each user gets
    their own cache entry. Applies only when the model and every fallback model send to
    Anthropic's Messages API: `ChatAnthropic`, or `ChatReqLLM` with an Anthropic model
    (`"anthropic:..."`, or an Anthropic model on Amazon Bedrock). With any other model the
    system prompt is sent as one content part.
    Anthropic allows 4 breakpoints per request, counting the model's own `:cache_control`, and a
    breakpoint can't have a shorter TTL than one after it, so this TTL must be at least the
    model's. (default: `nil`, the system prompt is one content part)

  ## Options

  - `:replace_default_middleware` - If true, use only provided middleware (default: false)
  - `:todo_opts` - Options for TodoList middleware
  - `:filesystem_opts` - Options for Filesystem middleware
  - `:summarization_opts` - Options for Summarization middleware (e.g., `[max_tokens_before_summary: 150_000, messages_to_keep: 8]`)
  - `:subagent_opts` - Options for SubAgent middleware
  - `:interrupt_on` - Map of tool names to interrupt configuration. Applies whether or not the
    default middleware is replaced (default: nil)

  Options belong in the second argument, not the attributes map. `Ecto.Changeset.cast/3`
  drops keys it does not recognize, so an option placed among the attributes would be
  ignored. Passing one there raises `ArgumentError`:

      # Raises ArgumentError
      Agent.new(%{model: model, replace_default_middleware: true})

      # Correct
      Agent.new(%{model: model}, replace_default_middleware: true)

  ### Human-in-the-loop configuration

  The `:interrupt_on` option enables human oversight for specific tools:

      # Simple boolean configuration
      interrupt_on: %{
        "write_file" => true,    # Require approval
        "delete_file" => true,
        "read_file" => false     # No approval needed
      }

      # Advanced configuration
      interrupt_on: %{
        "write_file" => %{
          allowed_decisions: [:approve, :edit, :reject]
        }
      }

  The option adds `Sagents.Middleware.HumanInTheLoop` as the last middleware, after the
  default stack and after everything in `:middleware`. With `replace_default_middleware: true`
  it is added to the end of the provided list.

  Give the rules in one place: this option, or a `HumanInTheLoop` entry in `:middleware`. The
  same rules in both are accepted and leave one entry, in last position. Different rules
  return an error on `:middleware`, since only one set of rules can gate the agent's tools.

  ## Examples

      # Basic agent
      {:ok, agent} = Agent.new(%{
        agent_id: "basic-agent",
        model: ChatAnthropic.new!(%{model: "claude-sonnet-4-6"}),
        base_system_prompt: "You are helpful."
      })

      # With custom tools
      {:ok, agent} = Agent.new(%{
        agent_id: "tool-agent",
        model: model,
        tools: [write_file_tool, search_tool]
      })

      # With human-in-the-loop for file operations
      {:ok, agent} = Agent.new(
        %{
          agent_id: "hitl-agent",
          model: model,
          tools: [write_file_tool, delete_file_tool]
        },
        interrupt_on: %{
          "write_file" => true,  # Require approval for writes
          "delete_file" => %{allowed_decisions: [:approve, :reject]}  # No edit for deletes
        }
      )

      # Execute and handle interrupts
      case Agent.execute(agent, state) do
        {:ok, final_state} ->
          IO.puts("Agent completed successfully")

        {:interrupt, interrupted_state, interrupt_data} ->
          # Present interrupt_data.action_requests to user
          # Get their decisions
          decisions = UI.get_decisions(interrupt_data)
          {:ok, final_state} = Agent.resume(agent, interrupted_state, decisions)

        {:error, reason} ->
          Logger.error("Agent failed: \#{inspect(reason)}")
      end

      # With custom middleware configuration
      {:ok, agent} = Agent.new(
        %{
          agent_id: "custom-middleware-agent",
          model: model
        },
        filesystem_opts: [long_term_memory: true]
      )

      # With caller-supplied context for tool functions
      {:ok, agent} = Agent.new(%{
        agent_id: "context-agent",
        model: model,
        tool_context: %{user_id: 42, tenant: "acme"}
      })

      # Tool functions receive the context as their second argument:
      # fn args, context ->
      #   context.user_id  #=> 42
      #   context.tenant   #=> "acme"
      #   context.state    #=> %State{} (always present)
      # end
  """
  def new(attrs \\ %{}, opts \\ []) do
    reject_options_in_attrs!(attrs)

    %Agent{}
    |> cast(attrs, @create_fields)
    |> put_agent_id_if_missing()
    |> validate_required(@required_fields)
    |> validate_number(:max_retry_count, greater_than: 0)
    |> validate_number(:max_refusal_count, greater_than: 0)
    |> validate_system_prompt_cache_control()
    |> build_and_initialize_middleware(opts)
    |> resolve_tool_search()
    |> build_ability_index()
    |> assemble_full_system_prompt()
    |> build_tool_search_index()
    |> collect_all_tools()
    |> apply_action(:insert)
  end

  @doc """
  Create a new Agent, raising on error.
  """
  def new!(attrs \\ %{}, opts \\ []) do
    case new(attrs, opts) do
      {:ok, agent} -> agent
      {:error, changeset} -> raise LangChainError, changeset
    end
  end

  @doc """
  Merge additional OpenTelemetry span attributes into the agent.

  New values win on key collision. Use this when some of an agent's tracing context
  is only known after construction — a workspace resolved during setup, a feature
  flag read after the middleware stack was assembled.

  The attributes reach every span the agent produces (the `invoke_agent` chain span,
  each `chat` span, and each `execute_tool` span) by way of the `:otel_attributes` key
  LangChain reserves in `LLMChain.custom_context`.

  ## Examples

      agent = Sagents.Agent.put_otel_attributes(agent, %{"myapp.workspace" => ws.id})

      # Values that are not strings, numbers or booleans are JSON-encoded by
      # LangChain rather than rejected.
      agent = Sagents.Agent.put_otel_attributes(agent, %{"myapp.retries" => 3})
  """
  @spec put_otel_attributes(t(), map()) :: t()
  def put_otel_attributes(%Agent{} = agent, attributes) when is_map(attributes) do
    %Agent{agent | otel_attributes: Map.merge(agent.otel_attributes || %{}, attributes)}
  end

  @doc false
  def changeset(agent \\ %Agent{}, attrs) do
    agent
    |> cast(attrs, @create_fields)
    |> validate_required(@required_fields)
  end

  defp reject_options_in_attrs!(attrs) when is_map(attrs) do
    misplaced =
      Enum.filter(@option_keys, fn key ->
        Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key))
      end)

    if misplaced != [] do
      raise ArgumentError,
            "Agent.new/2 received #{Enum.map_join(misplaced, ", ", &inspect/1)} in the " <>
              "attributes map. These are options and must be passed in the second " <>
              "argument, e.g. Agent.new(%{model: model}, replace_default_middleware: true)"
    end

    :ok
  end

  defp reject_options_in_attrs!(_attrs), do: :ok

  defp put_agent_id_if_missing(changeset) do
    case get_field(changeset, :agent_id) do
      nil -> put_change(changeset, :agent_id, generate_agent_id())
      _existing -> changeset
    end
  end

  @doc false
  def validate_system_prompt_cache_control(changeset) do
    case get_field(changeset, :system_prompt_cache_control) do
      value when is_nil(value) or value == true or is_map(value) ->
        changeset

      _other ->
        add_error(changeset, :system_prompt_cache_control, "must be true or a cache_control map")
    end
  end

  defp build_and_initialize_middleware(changeset, opts) do
    # Build middleware list
    replace_defaults = Keyword.get(opts, :replace_default_middleware, false)
    user_middleware = get_field(changeset, :middleware) || []
    model = get_field(changeset, :model)
    agent_id = get_field(changeset, :agent_id)
    filesystem_scope = get_field(changeset, :filesystem_scope)

    # `:interrupt_on` is applied to the finished list, so it is left out of the
    # default stack here.
    {interrupt_on, default_opts} = Keyword.pop(opts, :interrupt_on)

    middleware_list =
      case replace_defaults do
        false ->
          # Append user middleware to defaults (inject agent_id, model, and filesystem_scope)
          build_default_middleware(model, agent_id, default_opts) ++
            inject_agent_context(user_middleware, agent_id, model, filesystem_scope)

        true ->
          # Use only user-provided middleware (inject agent_id, model, and filesystem_scope)
          inject_agent_context(user_middleware, agent_id, model, filesystem_scope)
      end
      |> HumanInTheLoop.maybe_append(interrupt_on)

    # A `Sagents.Middleware.AbilitySetSwitcher` entry contributes its sets'
    # middleware at its own position, each tagged with the sets it belongs to.
    inject = fn spec ->
      [injected] = inject_agent_context([spec], agent_id, model, filesystem_scope)
      injected
    end

    with {:ok, tagged_list} <- AbilitySets.expand(middleware_list, inject),
         {:ok, initialized} <- initialize_middleware_list(tagged_list),
         {:ok, settled} <- HumanInTheLoop.settle_entries(initialized) do
      put_change(changeset, :middleware, settled)
    else
      {:error, reason} ->
        Logger.error("Middleware initialization failed: #{reason}")
        add_error(changeset, :middleware, "initialization failed: #{inspect(reason)}")
    end
  end

  @doc false
  # The keys `inject_agent_context/4` adds to every middleware's options, for
  # middleware that reject options they do not know.
  @spec injected_context_keys() :: [atom()]
  def injected_context_keys, do: [:agent_id, :model, :filesystem_scope]

  # Inject agent_id, model, and filesystem_scope into user middleware configurations
  defp inject_agent_context(middleware_list, agent_id, model, filesystem_scope) do
    base_context =
      if filesystem_scope do
        [agent_id: agent_id, model: model, filesystem_scope: filesystem_scope]
      else
        [agent_id: agent_id, model: model]
      end

    Enum.map(middleware_list, fn
      # Module without options - inject context
      module when is_atom(module) ->
        {module, base_context}

      # Module with options - merge context
      {module, opts} when is_list(opts) ->
        {module, Keyword.merge(base_context, opts)}

      # Module with map options - merge context
      {module, opts} when is_map(opts) ->
        merged = Map.merge(Map.new(base_context), opts)
        {module, Map.to_list(merged)}

      # Pass through anything else as-is
      other ->
        other
    end)
  end

  @doc """
  Build the default middleware stack.

  This is a utility function that can be used to build the default middleware
  stack with custom options. Useful when you want to customize middleware
  configuration or when building subagents.

  ## Parameters

  - `model` - The LangChain ChatModel struct
  - `agent_id` - The agent's unique identifier
  - `opts` - Keyword list of middleware options

  ## Options

  - `:todo_opts` - Options for TodoList middleware
  - `:filesystem_opts` - Options for Filesystem middleware
  - `:summarization_opts` - Options for Summarization middleware
  - `:subagent_opts` - Options for SubAgent middleware
  - `:interrupt_on` - Map of tool names to interrupt configuration

  ## Examples

      middleware = Agent.build_default_middleware(
        model,
        "agent-123",
        filesystem_opts: [long_term_memory: true],
        interrupt_on: %{"create_file" => true}
      )
  """
  def build_default_middleware(model, agent_id, opts \\ []) do
    # Build middleware stack Note: SubAgent middleware accesses parent
    # middleware/tools via runtime context, not via init configuration. See
    # execute_loop/3 where custom_context is set.
    [
      # TodoList middleware for task management
      {Sagents.Middleware.TodoList, Keyword.get(opts, :todo_opts, [])},
      # Filesystem middleware for mock file operations
      {Sagents.Middleware.FileSystem,
       Keyword.merge([agent_id: agent_id], Keyword.get(opts, :filesystem_opts, []))},
      # SubAgent middleware for delegating to specialized sub-agents
      {Sagents.Middleware.SubAgent,
       Keyword.merge(
         [agent_id: agent_id, model: model],
         Keyword.get(opts, :subagent_opts, [])
       )},
      # Summarization middleware for managing conversation length
      {Sagents.Middleware.Summarization,
       Keyword.merge([model: model], Keyword.get(opts, :summarization_opts, []))},
      # PatchToolCalls middleware to fix dangling tool calls
      {Sagents.Middleware.PatchToolCalls, []}
    ]
    # Conditionally add HumanInTheLoop middleware if interrupt_on is configured
    |> HumanInTheLoop.maybe_append(Keyword.get(opts, :interrupt_on))
  end

  defp initialize_middleware_list(tagged_list) do
    try do
      initialized =
        Enum.map(tagged_list, fn {spec, ability_sets} ->
          %MiddlewareEntry{Middleware.init_middleware(spec) | ability_sets: ability_sets}
        end)

      {:ok, initialized}
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # Each entry's tool search namespace is resolved before anything collects
  # tools, because `Middleware.get_tools/1` stamps from it and ability sets
  # collect their own.
  defp resolve_tool_search(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp resolve_tool_search(changeset) do
    case ToolSearch.resolve(get_field(changeset, :middleware) || []) do
      {:ok, entries} -> put_change(changeset, :middleware, entries)
      {:error, reason} -> add_error(changeset, :middleware, reason)
    end
  end

  defp build_tool_search_index(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  # Runs before `collect_all_tools/1`, while `:tools` still holds only the
  # base tools.
  defp build_tool_search_index(changeset) do
    middleware = get_field(changeset, :middleware) || []
    base_tools = get_field(changeset, :tools) || []

    case ToolSearch.build_index(middleware, base_tools) do
      {:ok, index} -> put_change(changeset, :tool_search_index, index)
      {:error, reason} -> add_error(changeset, :tools, reason)
    end
  end

  defp build_ability_index(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp build_ability_index(changeset) do
    case AbilitySets.build_index(
           get_field(changeset, :middleware) || [],
           get_field(changeset, :tools) || [],
           get_field(changeset, :base_system_prompt)
         ) do
      {:ok, index} ->
        put_change(changeset, :ability_index, index)

      {:error, reason} ->
        add_error(changeset, :middleware, reason)
    end
  end

  # Skip when the changeset already has errors — most commonly this means
  # `build_and_initialize_middleware/2` called `add_error` after a middleware
  # `init/1` returned `{:error, _}`. In that case the `:middleware` field still
  # holds the un-normalized cast value (raw `{Module, opts}` tuples), and
  # iterating it here would crash with FunctionClauseError, masking the real
  # error message we want the caller to see.
  defp assemble_full_system_prompt(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  # With ability sets, the assembled prompt is the default set's, so readers of
  # the field see the prompt a new conversation starts with.
  defp assemble_full_system_prompt(changeset) do
    case get_field(changeset, :ability_index) do
      %AbilitySets.Index{config: config, effective: effective} ->
        put_change(
          changeset,
          :assembled_system_prompt,
          Map.fetch!(effective, config.default).system_prompt
        )

      nil ->
        assemble_stack_system_prompt(changeset)
    end
  end

  # The tool search switch's fragment is its catalog of the tools this prompt
  # goes out with: the base tools plus every middleware's stamped tools.
  defp assemble_stack_system_prompt(changeset) do
    base_prompt = get_field(changeset, :base_system_prompt) || ""
    initialized_middleware = get_field(changeset, :middleware) || []

    tools =
      if ToolSearch.enabled?(initialized_middleware),
        do:
          (get_field(changeset, :tools) || []) ++
            Enum.flat_map(initialized_middleware, &Middleware.get_tools/1),
        else: []

    middleware_prompts =
      initialized_middleware
      |> Enum.map(fn entry ->
        if ToolSearch.switch?(entry),
          do: ToolSearch.switch_prompt(entry, tools),
          else: Middleware.get_system_prompt(entry)
      end)
      |> Enum.reject(&(&1 == ""))

    full_prompt =
      [base_prompt | middleware_prompts]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    put_change(changeset, :assembled_system_prompt, full_prompt)
  end

  defp collect_all_tools(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp collect_all_tools(changeset) do
    base_tools = get_field(changeset, :tools) || []
    initialized_middleware = get_field(changeset, :middleware) || []

    middleware_tools =
      initialized_middleware
      |> Enum.flat_map(&Middleware.get_tools/1)

    all_tools = base_tools ++ middleware_tools

    put_change(changeset, :tools, all_tools)
  end

  @doc """
  Execute the agent with the given state.

  Applies middleware hooks in order:
  1. before_model hooks (in order)
  2. LLM execution, which calls the LLM again after each batch of tools
  3. after_model hooks (in reverse order), if the run finishes

  ## Options

  - `:callbacks` - A list of callback handler maps. Each map may contain
    LangChain callback keys (see `LangChain.Chains.ChainCallbacks`) and/or
    the Sagents-specific `:on_after_middleware` key. All maps are added to
    the LLMChain, and matching handlers fire in fan-out (all maps checked).

    LangChain callback keys (e.g., `:on_llm_token_usage`, `:on_message_processed`)
    are fired by `LLMChain.run/2` during execution. The `:on_after_middleware`
    key is fired by the agent directly after `before_model` hooks complete,
    before the LLM call — it receives the prepared state as its single argument.

    `resume/4` also fires the Sagents-specific `:on_subagent_resolved` key when
    a sub-agent paused for approval finishes, before the agent continues. It
    receives the `:subagent_hitl` interrupt data, `:completed` or `:failed`,
    and the `LangChain.Message.ToolResult` now holding the sub-agent's result.
    A sub-agent's result is patched into the state rather than produced by
    running its tool again, so no LangChain tool-completion callback fires for
    that call.

    This agent's own middleware callbacks (from `Middleware.collect_callbacks/1`)
    are always collected and run — supplying `:callbacks` adds to them rather
    than replacing them, so an ad-hoc handler never silently disables middleware
    callbacks. When running via `AgentServer`, the only callbacks passed here are
    the PubSub broadcasting callbacks; middleware collection happens internally.

  - `:user_request_seq` - The user request this run belongs to (see
    `Sagents.UserRequest`). Every message the run adds is stamped with it,
    and tools read it as `context.user_request_seq`. Defaults to the state's
    `user_request_seq`. `Sagents.AgentServer` sets it; a tool that runs an
    agent of its own passes `context.user_request_seq` so that work is
    attributed to the user request that caused it.

  - `:until_tool` - Tool name (string) or list of tool names. When set, the run
    completes (returning `{:ok, state, tool_result}`) as soon as the target tool
    is *called*, regardless of whether it succeeded or returned an error. Errors
    with `until_tool_not_called` if the LLM stops without calling it.

  - `:until_tool_success` - Tool name (string) or list of tool names. Like
    `:until_tool`, but the run completes only when the target tool returns a
    *successful* (non-error) result. An error result keeps the loop running so
    the LLM can correct its arguments, up to `:max_runs` attempts. Use this
    *instead of* `:until_tool` when the tool validates its input and you want the
    model to retry. Passing both `:until_tool` and `:until_tool_success` is an
    error (they are mutually exclusive).

    On success the run returns `{:ok, state, %LangChain.Message.ToolResult{}}`.
    The tool can hand a processed result back on that `ToolResult` by returning
    `{:ok, "text for LLM", processed_term}` — the 3rd element becomes the
    result's `processed_content` and is **not** sent to the model. Read it with
    `Sagents.AgentResult.processed_content/1`. This is the building block
    `Sagents.Extract` is built on.

        # A submit tool that validates + persists, returning the inserted record:
        submit =
          LangChain.Function.new!(%{
            name: "submit",
            parameters_schema: schema,
            function: fn args, _ctx ->
              case MyApp.create_person(args) do
                {:ok, person} -> {:ok, "Saved \#{person.id}.", person}
                # an error result loops so the LLM can correct the call:
                {:error, reason} -> {:error, "Could not save: \#{reason}"}
              end
            end
          })

        {:ok, _state, %LangChain.Message.ToolResult{}} = result =
          Agent.execute(agent, state, until_tool_success: "submit", max_runs: 5)

        {:ok, %MyApp.Person{} = person} =
          Sagents.AgentResult.processed_content(result)

    Plain `:until_tool` would instead terminate on the *first* call even when the
    tool returns `{:error, ...}`, so the validate-and-retry loop above needs
    `:until_tool_success`. Note `processed_content` is a virtual field. Read it
    from the `execute/3` return value; it is not persisted across a state
    serialize/reload.

  ## Returns

  - `{:ok, state}` - Normal completion
  - `{:ok, state, tool_result}` - `:until_tool` / `:until_tool_success` completion;
    the third element is the matching `%LangChain.Message.ToolResult{}` (see those
    options and `Sagents.AgentResult`)
  - `{:interrupt, state, interrupt_data}` - Execution paused for human approval
  - `{:pause, state}` - Infrastructure pause; `state.pause_reason` carries the
    cause the mode attached (nil when it attached none)
  - `{:error, reason}` - Execution failed

  ## Examples

      state = State.new!(%{messages: [%{role: "user", content: "Hello"}]})

      case Agent.execute(agent, state) do
        {:ok, final_state} ->
          # Normal completion
          handle_response(final_state)

        {:interrupt, interrupted_state, interrupt_data} ->
          # Human approval needed
          decisions = get_human_decisions(interrupt_data)
          {:ok, final_state} = Agent.resume(agent, interrupted_state, decisions)
          handle_response(final_state)

        {:error, err} ->
          # Handle error
          Logger.error("Agent execution failed: \#{inspect(err)}")
      end

      # With custom callbacks
      callbacks = [
        %{
          on_llm_token_usage: fn _chain, usage ->
            IO.inspect(usage, label: "tokens")
          end
        }
      ]

      Agent.execute(agent, state, callbacks: callbacks)
  """
  @spec execute(t(), State.t(), keyword()) :: execute_result()
  def execute(%Agent{} = agent, %State{} = state, opts \\ []) do
    state =
      agent
      |> put_identity(state)
      |> put_user_request_seq(opts)

    # Messages inserted by a tool's expansion and the canonical messages that
    # replace the rolling state at a clean finish pass no callback, so the
    # result is stamped as a whole. Messages that already carry a number keep it.
    agent
    |> do_execute(state, opts)
    |> UserRequest.stamp_result(state.user_request_seq)
  end

  # `:user_request_seq` sets the number this run's messages are stamped with.
  # Without it the state's own number is used.
  # The library sets the agent's identity on the state at the start of a run,
  # so the agent's chain and the chains middleware run on their own read the
  # same values from the state.
  defp put_identity(%Agent{} = agent, %State{} = state) do
    put_conversation_id(agent, %State{state | agent_id: agent.agent_id})
  end

  # A conversation_id the host put in `tool_context` stands when the state
  # carries none.
  defp put_conversation_id(%Agent{} = agent, %State{conversation_id: nil} = state) do
    %State{state | conversation_id: Map.get(agent.tool_context || %{}, :conversation_id)}
  end

  defp put_conversation_id(_agent, %State{} = state), do: state

  defp put_user_request_seq(%State{} = state, opts) do
    case Keyword.get(opts, :user_request_seq) do
      seq when is_integer(seq) and seq >= 0 ->
        %State{state | user_request_seq: seq}

      nil ->
        state

      other ->
        raise ArgumentError,
              ":user_request_seq must be a non-negative integer, got: #{inspect(other)}"
    end
  end

  defp do_execute(%Agent{} = agent, %State{} = state, opts) do
    callbacks = AgentUtils.resolve_callbacks(agent.middleware, opts)
    active = AbilitySets.active(agent, state)
    %{middleware: middleware} = AbilitySets.effective(agent, active)

    with {:ok, validated_opts} <- validate_until_tool(agent, opts),
         {:ok, prepared_state} <- apply_before_model_hooks(state, middleware) do
      # Fire callback with post-middleware state (before LLM call)
      fire_callback(callbacks, :on_after_middleware, [prepared_state])

      # What this call has done so far, carried across the chains of an
      # ability set switch.
      run = %{
        before_model_ran: MapSet.new(middleware, & &1.id),
        mode_state: nil
      }

      agent
      |> execute_model(prepared_state, callbacks, validated_opts, run)
      |> finish_execution(agent, callbacks, validated_opts, run)
    end
  end

  # The model switched ability sets. The chain it ended holds every message so
  # far, ending with the switch tool's result, and its state names the new set.
  # The call continues on a new chain built for that set, so the new tools are
  # sent on the very next LLM call.
  defp finish_execution({:ok, state, %Switch{} = switch}, agent, callbacks, opts, run) do
    %{middleware: middleware} = AbilitySets.effective(agent, switch.to)
    entering = Enum.reject(middleware, &MapSet.member?(run.before_model_ran, &1.id))

    # Between chains, State holds the messages, so a hook that rewrites them is
    # safe here. Entries that already ran this call do not run again.
    with {:ok, switched_state} <- apply_before_model_hooks(state, entering) do
      fire_callback(callbacks, :on_after_middleware, [switched_state])

      run = %{
        run
        | before_model_ran: Enum.into(entering, run.before_model_ran, & &1.id),
          mode_state: switch.mode_state
      }

      agent
      |> execute_model(switched_state, callbacks, opts, run)
      |> finish_execution(agent, callbacks, opts, run)
    end
  end

  # after_model belongs to the set active when the call finishes.
  defp finish_execution({:ok, response_state}, agent, _callbacks, _opts, _run) do
    apply_after_model_hooks(response_state, final_middleware(agent, response_state))
  end

  defp finish_execution({:ok, response_state, extra}, agent, _callbacks, _opts, _run) do
    # 3-tuple completion (e.g., until_tool result) - run after_model hooks
    # and re-attach extra data
    case apply_after_model_hooks(response_state, final_middleware(agent, response_state)) do
      {:ok, final_state} ->
        {:ok, final_state, extra}

      {:interrupt, interrupted_state, interrupt_data} ->
        {:interrupt, interrupted_state, interrupt_data}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Interrupts and infrastructure pauses return immediately without
  # after_model hooks.
  defp finish_execution({:interrupt, state, interrupt_data}, _agent, _callbacks, _opts, _run),
    do: {:interrupt, state, interrupt_data}

  defp finish_execution({:pause, paused_state}, _agent, _callbacks, _opts, _run),
    do: {:pause, paused_state}

  defp finish_execution({:error, reason}, _agent, _callbacks, _opts, _run),
    do: {:error, reason}

  defp final_middleware(agent, state),
    do: AbilitySets.effective(agent, AbilitySets.active(agent, state)).middleware

  @doc """
  Resume agent execution after an interrupt.

  Cycles through the middleware stack, giving each middleware a chance to claim
  and handle the interrupt via `handle_resume/4`. The first middleware that returns
  `{:ok, state}` or `{:interrupt, ...}` or `{:error, ...}` wins. If no middleware
  claims the interrupt, returns an error.

  ## Parameters

  - `agent` - The agent instance
  - `state` - The state at the point of interruption (with `interrupt_data` set)
  - `resume_data` - Data provided by the caller to resume (polymorphic per middleware)
  - `opts` - Options (same as `execute/3`, including `:callbacks`)

  ## Examples

      # HITL resume with decisions
      {:interrupt, state, interrupt_data} = Agent.execute(agent, initial_state)
      decisions = [%{type: :approve}, %{type: :reject}]
      {:ok, final_state} = Agent.resume(agent, state, decisions)

      # AskUserQuestion resume with response
      {:interrupt, state, %{type: :ask_user_question}} = Agent.execute(agent, initial_state)
      response = %{type: :answer, selected: ["PostgreSQL"]}
      {:ok, final_state} = Agent.resume(agent, state, response)
  """
  @spec resume(t(), State.t(), any(), keyword()) :: execute_result()
  def resume(%Agent{} = agent, %State{} = state, resume_data, opts \\ []) do
    state =
      agent
      |> put_identity(state)
      |> put_user_request_seq(opts)

    result =
      case apply_handle_resume_hooks(agent, state, resume_data, agent.middleware, opts) do
        {:ok, updated_state} ->
          notify_resolved_subagents(agent, state, updated_state, opts)

          # A switch held by the interrupt takes effect when the resume runs
          # the approved calls. The execute that follows is built for the new
          # set, so it is announced here.
          announce_switch({:ok, updated_state}, agent, AbilitySets.active(agent, state))
          execute(agent, %{updated_state | interrupt_data: nil}, opts)

        {:interrupt, interrupted_state, new_interrupt_data} ->
          # Of several interrupted sub-agents, some can finish while another
          # pauses again.
          notify_resolved_subagents(agent, state, interrupted_state, opts)

          {:interrupt, %{interrupted_state | interrupt_data: new_interrupt_data},
           new_interrupt_data}

        {:error, reason} ->
          {:error, reason}
      end

    # A resume hook can patch a tool result into the state without running the
    # model (sub-agent HITL); stamping covers those messages too.
    UserRequest.stamp_result(result, state.user_request_seq)
  end

  # A resumed sub-agent's result is patched into the state by the SubAgent
  # middleware's handle_resume/5 rather than by running the `task` tool again,
  # so the chain fires no tool-completion callback for that call. Each
  # sub-agent interrupt whose placeholder result the resume hooks replaced is
  # announced through `:on_subagent_resolved`, before the agent continues its
  # turn. A sub-agent that paused again still has its placeholder and is not
  # announced.
  defp notify_resolved_subagents(%Agent{} = agent, %State{} = before, %State{} = resolved, opts) do
    callbacks = AgentUtils.resolve_callbacks(agent.middleware, opts)

    before.interrupt_data
    |> subagent_interrupts()
    |> Enum.each(fn %{tool_call_id: tool_call_id} = interrupt ->
      with %ToolResult{is_interrupt: true} <- State.find_tool_result(before, tool_call_id),
           %ToolResult{is_interrupt: false} = result <-
             State.find_tool_result(resolved, tool_call_id) do
        status = if result.is_error, do: :failed, else: :completed
        fire_callback(callbacks, :on_subagent_resolved, [interrupt, status, result])
      end
    end)
  end

  defp subagent_interrupts(%{type: :subagent_hitl, tool_call_id: id} = interrupt)
       when is_binary(id),
       do: [interrupt]

  defp subagent_interrupts(%{type: :multiple_interrupts, interrupts: interrupts})
       when is_list(interrupts),
       do: Enum.flat_map(interrupts, &subagent_interrupts/1)

  defp subagent_interrupts(_interrupt_data), do: []

  defp apply_handle_resume_hooks(agent, state, resume_data, middleware, opts) do
    original_interrupt_data = state.interrupt_data

    result =
      Enum.reduce_while(middleware, {:cont, state}, fn mw, {:cont, current_state} ->
        case Middleware.apply_handle_resume(agent, current_state, resume_data, mw, opts) do
          {:cont, updated_state} -> {:cont, {:cont, updated_state}}
          {:ok, updated_state} -> {:halt, {:ok, updated_state}}
          {:interrupt, s, d} -> {:halt, {:interrupt, s, d}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:cont, new_state} ->
        if new_state.interrupt_data != nil and
             new_state.interrupt_data != original_interrupt_data do
          # A middleware (e.g., HITL) discovered a secondary interrupt during
          # its work and set it on state via {:cont}. Re-scan the middleware
          # stack so the owning middleware can claim it. Pass nil for
          # resume_data since this is a claim cycle, not a user-initiated
          # resume.
          apply_handle_resume_hooks(agent, new_state, nil, middleware, opts)
        else
          {:error, "No middleware handled the resume for this interrupt"}
        end

      other ->
        other
    end
  end

  @doc false
  def build_chain(agent, messages, state, callbacks) do
    build_chain_impl(agent, messages, state, callbacks, %{mode_state: nil})
  end

  # Private functions

  defp generate_agent_id do
    # Generate a unique ID using Elixir's Uniq library or a simple UUID
    ("agent_" <> :crypto.strong_rand_bytes(16)) |> Base.url_encode64(padding: false)
  end

  defp apply_before_model_hooks(state, middleware) do
    Enum.reduce_while(middleware, {:ok, state}, fn mw, {:ok, current_state} ->
      case Middleware.apply_before_model(current_state, mw) do
        {:ok, updated_state} -> {:cont, {:ok, updated_state}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp apply_after_model_hooks(state, middleware) do
    # Apply in reverse order
    middleware
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, state}, fn mw, {:ok, current_state} ->
      case Middleware.apply_after_model(current_state, mw) do
        {:ok, updated_state} ->
          {:cont, {:ok, updated_state}}

        {:interrupt, interrupted_state, interrupt_data} ->
          # Middleware requested an interrupt, halt and return interrupt
          {:halt, {:interrupt, interrupted_state, interrupt_data}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # Fire a callback key across every handler map, in fan-out.
  #
  # Two kinds of key reach this. Sagents-specific keys such as
  # `:on_after_middleware` are not LangChain-native, so `LLMChain.run/2` will
  # never fire them and this is the only path they have. LangChain-native keys
  # are normally fired by the chain itself, having been added to it by
  # maybe_add_callbacks/2, and are fired from here only for a message the chain
  # is known not to announce — see notify_partial_message/3.
  defp fire_callback([], _key, _args), do: :ok

  defp fire_callback(callbacks, key, args) when is_list(callbacks) do
    Enum.each(callbacks, fn cb_map ->
      case cb_map do
        %{^key => callback} when is_function(callback) ->
          apply(callback, args)

        _other ->
          :ok
      end
    end)
  end

  defp execute_model(%Agent{} = agent, %State{} = state, callbacks, opts, run) do
    with {:ok, langchain_messages} <- validate_messages(state.messages),
         {:ok, chain} <- build_chain_impl(agent, langchain_messages, state, callbacks, run) do
      built_for = AbilitySets.active(agent, state)
      %{middleware: middleware} = AbilitySets.effective(agent, built_for)

      # The chain result is kept alongside the converted state because
      # reject_streaming_error/3 announces the partial message a dead stream
      # leaves behind, and `:on_message_processed` handlers are passed the chain
      # that produced it.
      chain_result = execute_chain(chain, middleware, agent, opts)

      chain_result
      |> handle_chain_result(state)
      |> reject_streaming_error(chain_result, callbacks)
      |> strip_reasoning_if_switched(agent, built_for)
      |> announce_switch(agent, built_for)
    end
  end

  # Every switch a chain records is announced once, here, however the chain
  # ended: with a Switch result that continues on a new chain, or with a switch
  # made in the same tool batch as an interrupt, an until_tool hit or a pause,
  # which ends the call without a new chain.
  defp announce_switch(result, agent, built_for) do
    with %State{} = state <- result_state(result),
         to when to != built_for <- AbilitySets.active(agent, state) do
      AbilitySets.notify_switch(agent, %Switch{from: built_for, to: to})
    end

    result
  end

  defp result_state({:ok, %State{} = state}), do: state
  defp result_state({:ok, %State{} = state, _extra}), do: state
  defp result_state({:interrupt, %State{} = state, _data}), do: state
  defp result_state({:pause, %State{} = state}), do: state
  defp result_state(_result), do: nil

  # A chain whose tools switched the ability set leaves reasoning bound to the
  # old prompt and tools. It is dropped from the state once, here, so neither
  # the next chain nor the stored conversation carries it.
  defp strip_reasoning_if_switched({tag, %State{} = state}, agent, built_for),
    do: {tag, AbilitySets.strip_reasoning_if_switched(agent, state, built_for)}

  defp strip_reasoning_if_switched({tag, %State{} = state, extra}, agent, built_for),
    do: {tag, AbilitySets.strip_reasoning_if_switched(agent, state, built_for), extra}

  defp strip_reasoning_if_switched(result, _agent, _built_for), do: result

  defp handle_chain_result({:ok, executed_chain}, state),
    do: extract_state_from_chain(executed_chain, state)

  defp handle_chain_result({:ok, executed_chain, extra}, state) do
    with {:ok, final_state} <- extract_state_from_chain(executed_chain, state) do
      {:ok, final_state, extra}
    end
  end

  defp handle_chain_result({:interrupt, interrupted_chain, interrupt_data}, state) do
    # Tool calls need human approval - return interrupt with current state
    with {:ok, interrupted_state} <- extract_state_from_chain(interrupted_chain, state) do
      # Add interrupt_data to state so it's available during resume
      state_with_interrupt_data = %{interrupted_state | interrupt_data: interrupt_data}
      {:interrupt, state_with_interrupt_data, interrupt_data}
    end
  end

  defp handle_chain_result({:pause, paused_chain}, state) do
    # Infrastructure pause (e.g., node draining). Extract state and propagate,
    # carrying the pause cause onto the state the way the interrupt clause
    # above carries interrupt_data. Sagents.Modes.AgentExecution folds a
    # step's `{:pause, chain, reason}` into `custom_context.pause_reason`;
    # a pause without one keeps the nil default.
    with {:ok, paused_state} <- extract_state_from_chain(paused_chain, state) do
      {:pause, %{paused_state | pause_reason: pause_reason_from_chain(paused_chain)}}
    end
  end

  defp handle_chain_result({:error, reason}, _state), do: {:error, reason}

  defp pause_reason_from_chain(%LLMChain{custom_context: %{pause_reason: reason}}), do: reason
  defp pause_reason_from_chain(_chain), do: nil

  # A stream that dies mid-flight is not an error at the chain level. LLMChain
  # keeps the partial message and reports the run as successful, with the cause
  # in that message's metadata, so a run has to be inspected before its result
  # is handed back. Without this the caller receives a silently truncated turn
  # as a success.
  #
  # The partial message is announced on the way past, so that converting the run
  # to an error does not also lose the text the model produced. See
  # notify_partial_message/3.
  #
  # Applied to the result of `handle_chain_result/2` rather than inside its
  # clauses. The check is cross-cutting and the clauses dispatch on result
  # shape, so attaching it per clause lets the shapes disagree about whether a
  # dead stream counts. A new successful shape needs a clause here.
  defp reject_streaming_error({:ok, %State{} = state} = success, chain_result, callbacks),
    do: streaming_error_or(state, success, chain_result, callbacks)

  defp reject_streaming_error({:ok, %State{} = state, _extra} = success, chain_result, callbacks),
    do: streaming_error_or(state, success, chain_result, callbacks)

  # An interrupt or a pause is the chain stopping deliberately, with the stream
  # intact. Only errors reach the remaining clause, and they are already errors.
  defp reject_streaming_error(other, _chain_result, _callbacks), do: other

  defp streaming_error_or(%State{} = state, success, chain_result, callbacks) do
    with %Message{} = message <- List.last(state.messages),
         %LangChainError{} = error <- DisplayHelpers.streaming_error(message) do
      notify_partial_message(callbacks, chain_result, message)
      {:error, error}
    else
      _other -> success
    end
  end

  # Announce the partial message a dead stream left behind.
  #
  # `LLMChain.cancel_delta/3` appends it with `add_message/2`, which fires no
  # callbacks, so without this the text the model did produce reaches neither the
  # host's transcript nor the rolling state an AgentServer keeps — it exists only
  # inside the chain, which the `{:error, _}` return is about to discard.
  # Firing `:on_message_processed` puts it on the same path every other message
  # takes. `Sagents.Message.DisplayHelpers.extract_display_items/1` marks it
  # `stop_reason: "stream_error"`, so a host renders it as a message that stopped
  # early rather than as ordinary output.
  #
  # A partial carrying nothing displayable is not announced. There is no text for
  # a reader to gain, and an empty assistant message in the transcript and in
  # persisted agent state is worse than none.
  #
  # This cannot double-fire: `add_message/2` is the only way the message was
  # produced, and it announces nothing.
  defp notify_partial_message(callbacks, chain_result, %Message{} = message) do
    if DisplayHelpers.extract_display_items(message) != [] do
      fire_callback(callbacks, :on_message_processed, [executed_chain(chain_result), message])
    end

    :ok
  end

  # Only the two successful shapes reach notify_partial_message/3, so a chain is
  # always present by the time this is asked.
  defp executed_chain({:ok, %LLMChain{} = chain}), do: chain
  defp executed_chain({:ok, %LLMChain{} = chain, _extra}), do: chain
  defp executed_chain(_other), do: nil

  defp validate_messages(messages) do
    # Messages are already LangChain.Message structs, just validate them
    if Enum.all?(messages, &is_struct(&1, Message)) do
      {:ok, messages}
    else
      {:error, "All messages must be LangChain.Message structs"}
    end
  end

  @doc false
  # The system message for an assembled `prompt`. With `:system_prompt_cache_control`
  # set, the base prompt is its own content part carrying the cache breakpoint, so
  # middleware fragments after it don't change the cached prefix.
  @spec system_messages(t(), String.t() | nil) :: [Message.t()]
  def system_messages(%Agent{} = agent, prompt) when is_binary(prompt) and prompt != "" do
    [Message.new_system!(system_content(agent, prompt))]
  end

  def system_messages(_agent, _prompt), do: []

  defp system_content(%Agent{system_prompt_cache_control: nil}, prompt), do: prompt

  defp system_content(
         %Agent{base_system_prompt: base, system_prompt_cache_control: cache_control} = agent,
         prompt
       )
       when is_binary(base) and base != "" do
    # Other providers reject or rewrite a multi-part system message, and fallback
    # models are sent the same messages.
    if Enum.all?([agent.model | agent.fallback_models || []], &anthropic_messages_api?/1) and
         String.starts_with?(prompt, base) do
      rest = binary_part(prompt, byte_size(base), byte_size(prompt) - byte_size(base))

      [ContentPart.text!(base, cache_control: cache_control)] ++
        if(rest == "", do: [], else: [ContentPart.text!(rest)])
    else
      prompt
    end
  end

  defp system_content(_agent, prompt), do: prompt

  # Models whose requests go to Anthropic's Messages API, which reads a cache
  # breakpoint on a system content part. That is ChatAnthropic, and ChatReqLLM
  # with an Anthropic model, directly or on Amazon Bedrock.
  defp anthropic_messages_api?(%ChatAnthropic{}), do: true

  # ChatReqLLM may not be compiled (see the @compile above). It is called through
  # the struct's own module, which a ChatReqLLM struct guarantees is loaded, so
  # Dialyzer doesn't flag a call to a module missing from the build.
  defp anthropic_messages_api?(%module{model: model_spec}) when module == ChatReqLLM,
    do: module.anthropic_model?(model_spec)

  defp anthropic_messages_api?(_model), do: false

  # The chain is built for the ability set the state names: its system prompt,
  # tools and inherited middleware are that set's. `run` carries, after a
  # switch, the previous chain's `mode_state`, so the `:max_runs` budget spans
  # both chains.
  defp build_chain_impl(agent, messages, state, callbacks, run) do
    state = put_conversation_id(agent, state)
    active = AbilitySets.active(agent, state)
    effective = AbilitySets.effective(agent, active)

    messages_with_system = system_messages(agent, effective.system_prompt) ++ messages

    chain_config = %{
      llm: agent.model,
      verbose: false,
      # verbose: true,
      custom_context:
        Map.merge(
          agent.tool_context || %{},
          %{
            state: state,
            # Make parent agent's middleware and tools available to tools (e.g., SubAgent middleware).
            # A dynamic sub-agent inherits the active ability set, without the
            # ability to switch.
            parent_middleware: AbilitySets.inheritable_middleware(effective.middleware),
            parent_tools: effective.tools,
            # Preserve the original tool_context map as an explicit key so
            # SubAgent middleware can extract it cleanly without reconstructing
            # it.
            tool_context: agent.tool_context || %{},
            # First-class scope channel: tool functions read `context.scope`. If
            # tool_context contained `:scope`, it's overridden here.
            scope: agent.scope,
            # Identity key LangChain's OpenTelemetry layer reads to populate
            # `gen_ai.agent.name`.
            agent_name: agent.name,
            # Reserved LangChain key: a flat attribute map applied to every span
            # this agent produces.
            otel_attributes: otel_attributes(agent, active)
          }
          |> put_ability_sets_context(agent, active, run)
          # `agent_id`, `conversation_id` and `user_request_seq` come from the
          # state, through the same helper middleware use for the chains they
          # run themselves, so every chain of a run carries the same identity.
          # Tools read `context.agent_id` to publish events back through their
          # AgentServer, and `context.user_request_seq` to attribute work to
          # the user request. AgentServer's callbacks read `user_request_seq`
          # from the chain to stamp messages as they arrive. LangChain's
          # OpenTelemetry layer reads `conversation_id` for
          # `gen_ai.conversation.id`.
          |> then(&Middleware.side_chain_context(state, &1))
        )
    }

    # Add async_tool_timeout if explicitly set on agent
    chain_config =
      if agent.async_tool_timeout do
        Map.put(chain_config, :async_tool_timeout, agent.async_tool_timeout)
      else
        chain_config
      end

    chain_config =
      chain_config
      |> maybe_put(:max_retry_count, agent.max_retry_count)
      |> maybe_put(:max_refusal_count, agent.max_refusal_count)

    chain =
      chain_config
      |> LLMChain.new!()
      |> LLMChain.add_tools(effective.tools)
      |> LLMChain.add_messages(messages_with_system)
      |> maybe_add_callbacks(callbacks)

    {:ok, chain}
  rescue
    error -> {:error, "Failed to build chain: #{inspect(error)}"}
  end

  # Failure limits go on the chain only when set, so an unset one keeps
  # LLMChain's default.
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp otel_attributes(agent, active) do
    attributes = agent.otel_attributes || %{}

    if agent.ability_index && active,
      do: Map.put(attributes, "sagents.ability_set", active),
      else: attributes
  end

  # `ability_sets` exists only on an agent with a switcher, so an agent without
  # one pays a single map lookup in the loop's switch check. `mode_state` is
  # present only after a switch; LangChain's ensure_mode_state/1 keeps it.
  defp put_ability_sets_context(context, agent, active, run) do
    context =
      case AbilitySets.chain_context(agent, active) do
        nil -> context
        ability_sets -> Map.put(context, :ability_sets, ability_sets)
      end

    case run.mode_state do
      nil -> context
      mode_state -> Map.put(context, :mode_state, mode_state)
    end
  end

  # Add each callback map to the LLMChain for LangChain-native key dispatch.
  # Each map is added individually so LLMChain can fan-out: if multiple maps
  # contain the same key (e.g., :on_llm_token_usage), all handlers fire.
  # Any non-LangChain keys in the maps (e.g., :on_after_middleware) are
  # silently ignored by LLMChain — those are handled by fire_callback/3.
  defp maybe_add_callbacks(chain, nil), do: chain
  defp maybe_add_callbacks(chain, []), do: chain

  defp maybe_add_callbacks(chain, callbacks) when is_list(callbacks) do
    Enum.reduce(callbacks, chain, fn cb_map, acc ->
      LLMChain.add_callback(acc, cb_map)
    end)
  end

  # Build options for LLMChain.run/2, including fallback configuration
  defp build_run_options(agent, base_opts \\ []) do
    opts = base_opts

    # Add fallback models if configured
    opts =
      if agent.fallback_models != [] do
        Keyword.put(opts, :with_fallbacks, agent.fallback_models)
      else
        opts
      end

    # Add before_fallback function if configured
    # NOTE: This fires for EVERY attempt, including the first
    opts =
      if agent.before_fallback do
        Keyword.put(opts, :before_fallback, agent.before_fallback)
      else
        opts
      end

    opts
  end

  # `:until_tool` and `:until_tool_success` both name the target tool (string or
  # list of strings). They are mutually exclusive: `:until_tool` stops when the
  # tool is called (any result); `:until_tool_success` stops only on a successful
  # (non-error) result, retrying on errors.
  defp validate_until_tool(%Agent{} = agent, opts) do
    call = Keyword.get(opts, :until_tool)
    success = Keyword.get(opts, :until_tool_success)

    cond do
      not is_nil(call) and not is_nil(success) ->
        {:error,
         "Cannot pass both :until_tool and :until_tool_success; they are mutually exclusive. " <>
           "Use :until_tool to stop when the tool is called, or :until_tool_success to stop " <>
           "only when it returns a successful result."}

      not is_nil(call) ->
        validate_until_tool_target(agent, :until_tool, call, opts)

      not is_nil(success) ->
        validate_until_tool_target(agent, :until_tool_success, success, opts)

      true ->
        {:ok, opts}
    end
  end

  defp validate_until_tool_target(agent, key, value, opts) do
    case value do
      tool when is_binary(tool) ->
        do_validate_tool_names(agent, key, [tool], opts)

      tools when is_list(tools) ->
        do_validate_tool_names(agent, key, tools, opts)

      other ->
        {:error,
         "Invalid #{inspect(key)} option: expected string or list, got: #{inspect(other)}"}
    end
  end

  defp do_validate_tool_names(%Agent{tools: tools}, key, target_names, opts) do
    available = MapSet.new(tools, & &1.name)
    missing = Enum.reject(target_names, &MapSet.member?(available, &1))

    case missing do
      [] ->
        {:ok, opts}

      names ->
        {:error,
         "#{key}: tool(s) #{inspect(names)} not found. Available: #{inspect(MapSet.to_list(available))}"}
    end
  end

  defp execute_chain(chain, middleware, agent, opts) do
    run_opts = build_run_options(agent)

    mode_opts =
      run_opts
      |> Keyword.put(:mode, agent.mode || Sagents.Modes.AgentExecution)
      |> Keyword.put(:middleware, middleware)
      |> put_until_tool_opts(opts)
      |> maybe_put_max_runs(agent, opts)

    if is_raw_langchain_mode?(agent.mode) do
      Logger.warning(
        "Agent #{agent.agent_id} is using raw LangChain mode #{inspect(agent.mode)}. " <>
          "HITL interrupts and state propagation will NOT be applied. " <>
          "Consider using Sagents.Modes.AgentExecution with opts instead."
      )
    end

    case LLMChain.run(chain, mode_opts) do
      {:ok, chain} ->
        {:ok, chain}

      {:ok, chain, extra} ->
        {:ok, chain, extra}

      {:interrupt, chain, interrupt_data} ->
        {:interrupt, chain, interrupt_data}

      {:pause, chain} ->
        {:pause, chain}

      {:error, _chain, %LangChainError{type: "exceeded_max_runs"} = reason} ->
        Logger.warning(
          "Agent #{agent.agent_id} exceeded max_runs limit (#{reason.message}). " <>
            "Set :max_runs on the Agent struct or pass max_runs: N to Agent.execute/3 opts."
        )

        {:error,
         %LangChainError{
           reason
           | message: "Max number of automated turns reached. You may continue if desired."
         }}

      {:error, _chain, %LangChainError{} = reason} ->
        {:error, reason}
    end
  end

  # Collapse the public either-or options into the mode's internal
  # `:until_tool` + `:require_tool_success` representation (see
  # `Sagents.Modes.AgentExecution.collapse_until_tool/2`). Mutual exclusivity is
  # already enforced by `validate_until_tool/2`.
  defp put_until_tool_opts(mode_opts, opts) do
    case Sagents.Modes.AgentExecution.collapse_until_tool(
           Keyword.get(opts, :until_tool),
           Keyword.get(opts, :until_tool_success)
         ) do
      {nil, _require_success} ->
        mode_opts

      {until_tool, require_success} ->
        mode_opts
        |> Keyword.put(:until_tool, until_tool)
        |> Keyword.put(:require_tool_success, require_success)
    end
  end

  defp maybe_put_max_runs(mode_opts, agent, opts) do
    case Keyword.get(opts, :max_runs) || agent.max_runs do
      nil -> mode_opts
      max_runs -> Keyword.put(mode_opts, :max_runs, max_runs)
    end
  end

  defp is_raw_langchain_mode?(nil), do: false

  defp is_raw_langchain_mode?(module) when is_atom(module) do
    String.starts_with?(Atom.to_string(module), "Elixir.LangChain.Chains.LLMChain.Modes.")
  end

  defp extract_state_from_chain(chain, %State{} = original_state) do
    # Use the chain's current set of messages as the agent's messages state.
    {_system, chain_messages} = LangChain.Utils.split_system_message(chain.messages)

    # Extract any state updates from tool results (used by middleware like
    # TodoList) Some tools return State objects as processed_content to update
    # agent state
    state_updates =
      chain_messages
      |> Enum.filter(&(&1.role == :tool))
      |> Enum.flat_map(fn message ->
        case message.tool_results do
          nil ->
            []

          tool_results when is_list(tool_results) ->
            Enum.filter(tool_results, fn result ->
              is_struct(result.processed_content, State)
            end)
            |> Enum.map(& &1.processed_content)

          _other ->
            []
        end
      end)

    # Use the full set of chain messages (excluding the system message)
    # for the state's set of messages.
    updated_state = %State{original_state | messages: chain_messages}

    # Merge in any state updates from tools (e.g., todo list updates)
    final_state =
      Enum.reduce(state_updates, updated_state, fn state_update, acc ->
        State.merge_states(acc, state_update)
      end)

    {:ok, final_state}
  rescue
    error -> {:error, "Failed to extract state: #{inspect(error)}"}
  end
end
