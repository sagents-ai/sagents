defmodule Sagents.SubAgent do
  @moduledoc """
  A runnable, pausable, and resumable agent execution context.

  ## Core Philosophy

  **"The SubAgent struct HOLDS the LLMChain."**

  This is the key insight that makes pause/resume trivial:
  - **The chain persists** in the SubAgent struct between pause and resume
  - The chain remembers all messages, tool calls, and state
  - Pause = stop executing, save the SubAgent struct
  - Resume = continue the SAME chain with decisions
  - No reconstruction needed

  ## The SubAgent Struct

  The SubAgent holds:
  - **The LLMChain** - THE KEY FIELD - manages the entire conversation
  - **Status tracking** (idle, running, interrupted, completed, error)
  - **Interrupt data** when paused (which tools need approval)
  - **Error** when failed
  - **Metadata** (id, parent_agent_id, created_at)

  ## How It Works

  1. **Initialization**: Create LLMChain with initial messages, tools, and model
  2. **Execution**: Run LLMChain in a loop until completion or interrupt
  3. **Conversation**: All messages live in the chain - it's all there
  4. **Results**: Extract from the final message in the chain

  ## Key Design Principles

  1. **Chain Persistence = Simple Resume**
     - Chain is already paused at the right spot
     - Resume just continues the chain with decisions
     - The chain remembers everything

  2. **Direct Chain Management**
     - SubAgent.execute runs LLMChain.run directly
     - No delegation to Agent
     - Full control over the execution loop

  3. **HITL = Pause/Resume**
     - Interrupt → Chain pauses after LLM returns tool calls
     - Save interrupt data (which tools, what arguments)
     - Resume → Apply decisions, execute tools, continue chain
     - Can have multiple pause/resume cycles naturally

  ## SubAgent Execution Flow

  ### Creating a SubAgent

      # From configuration
      subagent = SubAgent.new_from_config(
        parent_agent_id: "main-agent",
        instructions: "Research renewable energy",
        agent_config: agent_from_registry,
        parent_state: parent_state
      )

  ### Executing

      case SubAgent.execute(subagent) do
        {:ok, completed_subagent} ->
          # Extract result
          result = SubAgent.extract_result(completed_subagent)

        {:interrupt, interrupted_subagent} ->
          # Needs human approval
          # interrupted_subagent.interrupt_data contains action requests

        {:error, error_subagent} ->
          # Execution failed
          # error_subagent.error contains the error
      end

  ### Resuming After Interrupt

      case SubAgent.resume(interrupted_subagent, decisions) do
        {:ok, completed_subagent} -> # Completed
        {:interrupt, interrupted_subagent} -> # Another interrupt
        {:error, error_subagent} -> # Failed
      end

  ## Multiple Interrupts

  The beauty of this design: multiple interrupts just repeat the pause/resume:

      # First execution
      {:interrupt, subagent1} = SubAgent.execute(subagent0)
      # chain paused at: [user, assistant_with_tool_call_1]

      # First resume
      {:interrupt, subagent2} = SubAgent.resume(subagent1, [decision1])
      # chain paused at: [user, assistant_1, tool_result_1, assistant_with_tool_call_2]

      # Second resume
      {:ok, subagent3} = SubAgent.resume(subagent2, [decision2])
      # chain completed
  """

  use Ecto.Schema
  import Ecto.Changeset
  require Logger

  alias __MODULE__
  alias Sagents.Agent
  alias Sagents.AgentUtils
  alias Sagents.Middleware.HumanInTheLoop
  alias Sagents.Middleware.ProcessContext
  alias Sagents.State
  alias LangChain.Chains.LLMChain
  alias LangChain.Message
  alias LangChain.Message.ContentPart
  alias LangChain.Message.ToolResult
  alias LangChain.Utils

  # Middleware never inherited by a sub-agent from its parent, whether or not
  # the caller lists it in `:block_middleware`.
  #
  # `SubAgent` would allow recursive nesting. `AskUserQuestion` contributes the
  # `ask_user` tool, but a sub-agent has no user to ask: its interrupt
  # is raised from inside a tool body, so it comes back to the parent wrapped as
  # `:subagent_hitl` with the question buried where nothing looks for it. See
  # `compose_child_system_prompt/1`, which already instructs every task
  # sub-agent that it cannot ask questions. `History` runs sub-agents of its own
  # to read past conversations, so inheriting it would nest them.
  #
  # This filters inheritance only. A `SubAgent.Config` naming one of these in
  # its own `:middleware` list still gets it.
  @never_inherited_middleware [
    Sagents.Middleware.SubAgent,
    Sagents.Middleware.AskUserQuestion,
    Sagents.Middleware.History
  ]

  @primary_key false
  embedded_schema do
    # Core execution context - THE KEY FIELD
    # LLMChain struct
    field :chain, :any, virtual: true

    # Status tracking
    field :status, Ecto.Enum,
      values: [:idle, :running, :interrupted, :completed, :error],
      default: :idle

    # HITL configuration - which tools require approval
    field :interrupt_on, :map, virtual: true

    # Interrupt data (when status = :interrupted)
    field :interrupt_data, :map, virtual: true

    # Error information (when status = :error)
    field :error, :any, virtual: true

    # Until-tool termination: tool name (string) or list of tool names.
    field :until_tool, :any, virtual: true

    # When true, :until_tool stops only on a successful (non-error) result; an
    # error result keeps the loop running so the LLM can retry. Defaults to
    # false (any call to :until_tool ends the run).
    field :require_tool_success, :boolean, default: false, virtual: true

    # Maximum number of LLM calls per execution. Overrides the mode's default
    # (50 for AgentExecution). See Agent :max_runs for details.
    field :max_runs, :integer, virtual: true

    # When true, SubAgentServer publishes none of this sub-agent's events on the
    # parent's :debug channel. Set it for a sub-agent whose inner work must not
    # leave the sub-agent — the events carry initial messages, every inner LLM
    # message live, the final chain on failure or cancellation, and the result.
    # The parent still receives the run's outcome as the `task` tool result;
    # only the debug fan-out is silenced. Defaults to false.
    field :suppress_debug_events, :boolean, default: false, virtual: true

    # The parent's ability set this sub-agent works in, for a general-purpose
    # sub-agent of a parent with a switcher: the set its `task` call named
    # (`:requested`) or the parent's current set (`:inherited`). `nil` set with
    # a source means rails only. Both are nil for a sub-agent that does not take
    # its middleware from a parent's ability set.
    field :ability_set, :string, virtual: true
    field :ability_set_source, :any, virtual: true

    # Metadata
    field :id, :string
    field :parent_agent_id, :string
    field :created_at, :utc_datetime
  end

  @type t :: %__MODULE__{
          chain: LLMChain.t() | nil,
          status: :idle | :running | :interrupted | :completed | :error,
          interrupt_on: map() | nil,
          interrupt_data: map() | nil,
          error: term() | nil,
          until_tool: String.t() | [String.t()] | nil,
          require_tool_success: boolean(),
          max_runs: integer() | nil,
          suppress_debug_events: boolean(),
          ability_set: String.t() | nil,
          ability_set_source: :requested | :inherited | nil,
          id: String.t() | nil,
          parent_agent_id: String.t() | nil,
          created_at: DateTime.t() | nil
        }

  ## Construction Functions

  @doc """
  Create a SubAgent from configuration (dynamic subagent).

  The main agent configures a subagent through the task tool by providing:
  - Instructions (becomes user message)
  - Agent configuration (Agent struct)

  ## Options

  - `:parent_agent_id` - Parent's agent ID (required)
  - `:instructions` - Task description (required)
  - `:agent_config` - Agent struct with tools, model, middleware (required)
  - `:initial_messages` - Optional list of `%LangChain.Message{}` structs to
    slot between the system messages and the user instruction. Use this to
    inject established context (e.g. a `<references>` synthetic
    preamble) for the sub-agent's first turn. Defaults to `[]`.
  - `:parent_tool_context` - Parent's tool_context map to inherit (optional).
    Static, caller-supplied data (e.g., `user_id`, feature flags) that tools
    access as flat top-level keys on context. Defaults to `%{}`.
  - `:parent_metadata` - Parent's state metadata map to inherit (optional).
    Dynamic, middleware-managed data (e.g., `conversation_title`) that tools
    access via `context.state.metadata`. Defaults to `%{}`.
  - `:parent_runtime` - Parent's `state.runtime` map to inherit (optional).
    Process-local middleware state such as captured `ProcessContext` snapshots.
    Inherited so sub-agents continue to see the parent's propagated tenant /
    OTel / Sentry context. Defaults to `%{}`.
  - `:scope` - Scope struct to inherit from the parent (optional). Propagated to
    the SubAgent's `custom_context.scope` so sub-agent tools and persistence callbacks
    see the same tenant context as the parent. Defaults to `agent_config.scope`.
  - `:user_request_seq` - The parent's current user request (optional; see
    `Sagents.UserRequest`). The sub-agent's messages are stamped with it, and
    its tools read it as `context.user_request_seq`. Defaults to `0`.
  - `:suppress_debug_events` - When true, none of this sub-agent's events are
    published on the parent's `:debug` channel (optional). Use it for a
    sub-agent whose inner messages must not leave the sub-agent. The parent
    still receives the run's outcome through the normal return value; only the
    debug fan-out is silenced. Defaults to `false`.
  - `:ability_set` - The parent's ability set the sub-agent's middleware comes
    from, or `nil` for rails only (optional). Recorded for observability: it
    reaches the `{:subagent_started, metadata}` debug event and the sub-agent's
    spans as `"sagents.ability_set"`. Defaults to `nil`.
  - `:ability_set_source` - `:requested` when the `task` call named the set,
    `:inherited` when it is the parent's current set, `nil` when the sub-agent
    does not take its middleware from an ability set (optional). Defaults to
    `nil`.

  ## Examples

      subagent = SubAgent.new_from_config(
        parent_agent_id: "main-agent",
        instructions: "Research renewable energy impacts",
        agent_config: agent_struct,
        parent_tool_context: %{user_id: 42, tenant: "acme"},
        parent_metadata: %{"conversation_title" => "Research"},
        scope: %MyApp.Accounts.Scope{user: user}
      )
  """
  def new_from_config(opts) do
    agent_config = Keyword.fetch!(opts, :agent_config)
    instructions = Keyword.fetch!(opts, :instructions)
    initial_messages = Keyword.get(opts, :initial_messages, [])

    system_messages = Agent.system_messages(agent_config, agent_config.assembled_system_prompt)
    user_message = Message.new_user!(instructions)
    messages = system_messages ++ initial_messages ++ [user_message]

    build_subagent(agent_config, messages, opts)
  end

  @doc """
  Create a SubAgent from compiled agent (pre-built).

  A compiled subagent is pre-defined by the application with complete control
  over configuration.

  ## Options

  - `:parent_agent_id` - Parent's agent ID (required)
  - `:instructions` - Task description (required)
  - `:compiled_agent` - Pre-built Agent struct (required)
  - `:initial_messages` - Optional initial message sequence (default: [])
  - `:parent_tool_context` - Parent's tool_context map to inherit (optional).
    Static, caller-supplied data (e.g., `user_id`, feature flags) that tools
    access as flat top-level keys on context. Defaults to `%{}`.
  - `:parent_metadata` - Parent's state metadata map to inherit (optional).
    Dynamic, middleware-managed data (e.g., `conversation_title`) that tools
    access via `context.state.metadata`. Defaults to `%{}`.
  - `:parent_runtime` - Parent's `state.runtime` map to inherit (optional).
    Process-local middleware state such as captured `ProcessContext` snapshots.
    Inherited so sub-agents continue to see the parent's propagated tenant /
    OTel / Sentry context. Defaults to `%{}`.
  - `:scope` - Scope struct to inherit from the parent (optional). Propagated to
    the SubAgent's `custom_context.scope` so sub-agent tools and persistence callbacks
    see the same tenant context as the parent. Defaults to `compiled_agent.scope`.
  - `:user_request_seq` - The parent's current user request (optional). See
    `new_from_config/1`. Defaults to `0`.
  - `:suppress_debug_events` - When true, none of this sub-agent's events are
    published on the parent's `:debug` channel (optional). See
    `new_from_config/1`. Defaults to `false`.
  - `:max_retry_count` - Maximum consecutive failed rounds for the sub-agent's
    chain (optional). Defaults to `compiled_agent.max_retry_count`, then to
    LLMChain's default. The parent agent's value is not inherited.
  - `:max_refusal_count` - Maximum consecutive refusal rounds for the
    sub-agent's chain (optional). Defaults the same way as `:max_retry_count`.

  ## Examples

      subagent = SubAgent.new_from_compiled(
        parent_agent_id: "main-agent",
        instructions: "Extract structured data",
        compiled_agent: data_extractor_agent,
        initial_messages: [prep_message],
        parent_tool_context: %{user_id: 42},
        parent_metadata: %{"conversation_title" => "Extraction"}
      )
  """
  def new_from_compiled(opts) do
    compiled_agent = Keyword.fetch!(opts, :compiled_agent)
    instructions = Keyword.fetch!(opts, :instructions)
    initial_messages = Keyword.get(opts, :initial_messages, [])

    system_messages =
      Agent.system_messages(compiled_agent, compiled_agent.assembled_system_prompt)

    user_message = Message.new_user!(instructions)
    messages = system_messages ++ initial_messages ++ [user_message]

    build_subagent(compiled_agent, messages, opts)
  end

  # Shared construction logic for all SubAgent creation paths.
  #
  # Given an Agent struct (from either Config or Compiled), the initial messages,
  # and the caller's opts, builds the complete SubAgent with:
  # - Fresh state inheriting parent's metadata snapshot
  # - tool_context merged into custom_context (flat for tool access, preserved
  #   as :tool_context key for nested SubAgent extraction)
  # - Chain wired up with model, tools, and messages
  #
  # ## Context propagation
  #
  # Two context channels flow from parent to SubAgent:
  # - `parent_tool_context`: static, caller-supplied data merged flat into
  #   custom_context (e.g., user_id, current_scope). This is the sole source
  #   of tool_context for SubAgents -- the Agent struct's own tool_context is
  #   not used because pre-configured SubAgent Agents are built at init time
  #   without access to the parent's runtime tool_context.
  # - `parent_metadata`: dynamic, middleware-managed data copied into the
  #   SubAgent's State.metadata (e.g., conversation_title)
  #
  # See docs/tool_context_and_state.md for full details.
  defp build_subagent(agent, messages, opts) do
    parent_agent_id = Keyword.fetch!(opts, :parent_agent_id)
    parent_tool_context = Keyword.get(opts, :parent_tool_context, %{})
    parent_metadata = Keyword.get(opts, :parent_metadata, %{})
    parent_runtime = Keyword.get(opts, :parent_runtime, %{})
    # Scope propagates from parent to SubAgent so sub-agent tools and callbacks
    # see the same tenant context. Fall back to the compiled/config agent's own
    # `:scope` field if the caller didn't pass one (e.g., direct new_from_compiled).
    scope = Keyword.get(opts, :scope, agent.scope)
    until_tool = Keyword.get(opts, :until_tool)
    require_tool_success = Keyword.get(opts, :require_tool_success, false)
    max_runs = Keyword.get(opts, :max_runs) || agent.max_runs
    max_retry_count = Keyword.get(opts, :max_retry_count) || agent.max_retry_count
    max_refusal_count = Keyword.get(opts, :max_refusal_count) || agent.max_refusal_count
    parent_trace = Keyword.get(opts, :parent_trace, %{})
    suppress_debug_events = Keyword.get(opts, :suppress_debug_events, false)
    user_request_seq = Keyword.get(opts, :user_request_seq, 0)
    ability_set = Keyword.get(opts, :ability_set)
    ability_set_source = Keyword.get(opts, :ability_set_source)

    sub_agent_id = "#{parent_agent_id}-sub-#{:erlang.unique_integer([:positive])}"

    # SubAgent gets its own state but inherits the parent's metadata snapshot
    # and runtime context. The runtime carries process-local middleware state
    # like ProcessContext snapshots.
    subagent_state =
      State.new!(%{
        agent_id: sub_agent_id,
        metadata: parent_metadata,
        runtime: parent_runtime,
        user_request_seq: user_request_seq,
        # The sub-agent works within the parent's conversation, so chains a
        # middleware runs on the sub-agent's state group with it too.
        conversation_id: Map.get(parent_trace, :conversation_id)
      })

    # Merge parent_tool_context into custom_context (same pattern as
    # Agent.build_chain). Internal keys always take precedence on collision.
    custom_context =
      parent_tool_context
      |> Map.merge(%{
        state: subagent_state,
        parent_middleware: agent.middleware,
        # Preserve the tool_context as an explicit key so nested SubAgents
        # can extract it cleanly (same as Agent.build_chain).
        tool_context: parent_tool_context,
        # First-class scope channel, same canonical key as Agent.build_chain.
        scope: scope,
        # Direct to the parent agent id.
        agent_id: parent_agent_id,
        # The parent's user request. Sub-agent tools read it to attribute any
        # agent work they start; the sub-agent's own messages are stamped
        # with it.
        user_request_seq: user_request_seq,
        # Lineage and observability context. `agent_id` above intentionally points
        # at the parent (tools use it to publish events back through the parent's
        # AgentServer), so the sub-agent's own identity is carried separately here.
        # Without these a sub-agent's spans appear in the trace with no indication
        # of which agent produced them or what tenant they belong to.
        sub_agent_id: sub_agent_id,
        parent_agent_id: parent_agent_id,
        agent_name: agent.name,
        conversation_id: Map.get(parent_trace, :conversation_id),
        otel_attributes:
          agent
          |> subagent_otel_attributes(parent_trace, sub_agent_id, parent_agent_id)
          |> put_ability_set_attribute(ability_set, ability_set_source)
      })

    chain_config = %{llm: agent.model, custom_context: custom_context}

    # The sub-agent's own limits, never the parent's. An unset one keeps
    # LLMChain's default.
    chain_config =
      chain_config
      |> maybe_put(:max_retry_count, max_retry_count)
      |> maybe_put(:max_refusal_count, max_refusal_count)

    chain =
      chain_config
      |> LLMChain.new!()
      |> LLMChain.add_tools(agent.tools)
      |> LLMChain.add_messages(messages)

    interrupt_on = extract_interrupt_on_from_middleware(agent.middleware)

    %SubAgent{
      id: sub_agent_id,
      parent_agent_id: parent_agent_id,
      chain: chain,
      interrupt_on: interrupt_on,
      until_tool: until_tool,
      require_tool_success: require_tool_success,
      max_runs: max_runs,
      suppress_debug_events: suppress_debug_events,
      ability_set: ability_set,
      ability_set_source: ability_set_source,
      status: :idle,
      created_at: DateTime.utc_now()
    }
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Span attributes for a SubAgent: the parent's context, then the sub-agent's own,
  # then lineage last so it always describes the real structure.
  #
  # Lineage goes through `:otel_attributes` rather than sitting in `custom_context`
  # alone because LangChain only maps a fixed set of context keys onto spans
  # (`:agent_name`, `:agent_id`, `:conversation_id`, `:otel_attributes`). Keys placed
  # anywhere else reach tool functions but are invisible in the trace, which is where
  # a multi-agent run most needs them.
  #
  # `gen_ai.agent.id` is overridden deliberately. `custom_context[:agent_id]` points
  # at the *parent* so tools can publish events back through its AgentServer, which
  # would otherwise make every sub-agent's spans claim to be the parent. Caller
  # attributes lose to this, which is correct: the span's own identity is not
  # something an application should be able to misreport.
  defp subagent_otel_attributes(agent, parent_trace, sub_agent_id, parent_agent_id) do
    (Map.get(parent_trace, :otel_attributes) || %{})
    |> Map.merge(agent.otel_attributes || %{})
    |> Map.merge(%{
      "gen_ai.agent.id" => sub_agent_id,
      "sagents.parent_agent_id" => parent_agent_id
    })
  end

  # The parent's spans carry its own active set as `"sagents.ability_set"`. A
  # sub-agent working in an ability set reports that set instead, and one with
  # rails only reports none. A sub-agent not built from the parent's sets keeps
  # what it inherited.
  defp put_ability_set_attribute(attributes, _set, nil), do: attributes

  defp put_ability_set_attribute(attributes, nil, _source),
    do: Map.delete(attributes, "sagents.ability_set")

  defp put_ability_set_attribute(attributes, set, _source),
    do: Map.put(attributes, "sagents.ability_set", set)

  ## Execution Functions

  @doc """
  Execute the SubAgent.

  Runs the LLMChain until:
  - Natural completion (no more tool calls)
  - HITL interrupt (tool needs approval)
  - Error

  Returns updated SubAgent struct with new status.

  ## Options

  - `:callbacks` - Map of LLMChain callbacks (e.g., `%{on_message_processed: fn...}`)

  ## Examples

      case SubAgent.execute(subagent) do
        {:ok, completed_subagent} ->
          result = SubAgent.extract_result(completed_subagent)

        {:interrupt, interrupted_subagent} ->
          # interrupted_subagent.interrupt_data contains action_requests

        {:error, error_subagent} ->
          # error_subagent.error contains the error
      end

      # With callbacks for real-time message broadcasting
      callbacks = %{
        on_message_processed: fn _chain, message ->
          broadcast_message(message)
        end
      }
      SubAgent.execute(subagent, callbacks: callbacks)
  """
  def execute(subagent, opts \\ [])

  def execute(%SubAgent{status: :idle, chain: chain} = subagent, opts) do
    apply_process_context(chain)
    callbacks = AgentUtils.resolve_callbacks(subagent_middleware(chain), opts)
    Logger.debug("SubAgent #{subagent.id} executing")

    # Update status to running
    running_subagent = %{subagent | status: :running}

    # Add callbacks to chain once at entry point (not in the loop)
    chain_with_callbacks = maybe_add_callbacks(chain, callbacks)

    # Execute using the mode system
    case run_with_mode(chain_with_callbacks, subagent) do
      {:ok, final_chain} ->
        # Chain completed successfully
        Logger.debug("SubAgent #{subagent.id} completed successfully")

        {:ok,
         %SubAgent{
           running_subagent
           | status: :completed,
             chain: final_chain
         }}

      {:ok, final_chain, extra} ->
        # Chain completed with extra data (e.g., until_tool result)
        Logger.debug("SubAgent #{subagent.id} completed successfully with extra data")

        {:ok,
         %SubAgent{
           running_subagent
           | status: :completed,
             chain: final_chain
         }, extra}

      {:interrupt, interrupted_chain, interrupt_data} ->
        # Chain hit HITL interrupt
        Logger.debug("SubAgent #{subagent.id} interrupted for HITL")

        {:interrupt,
         %SubAgent{
           running_subagent
           | status: :interrupted,
             chain: interrupted_chain,
             interrupt_data: interrupt_data
         }}

      {:error, reason} ->
        Logger.error("SubAgent #{subagent.id} execution error: #{inspect(reason)}")

        {:error,
         %SubAgent{
           running_subagent
           | status: :error,
             error: reason
         }}
    end
  end

  def execute(%SubAgent{status: status}, _opts) do
    {:error, {:invalid_status, status, :expected_idle}}
  end

  @doc """
  Resume the SubAgent after HITL interrupt.

  Takes human decisions and continues execution from where it left off.
  This is the magic - the agent state is already paused at the right spot.

  ## Parameters

  - `subagent` - SubAgent with status :interrupted
  - `decisions` - List of decision maps from human reviewer
  - `opts` - Optional keyword list with:
    - `:callbacks` - Map of LLMChain callbacks (e.g., `%{on_message_processed: fn...}`)

  ## Returns

  - `{:ok, completed_subagent}` - Execution completed
  - `{:interrupt, interrupted_subagent}` - Another interrupt (multiple HITL tools)
  - `{:error, error_subagent}` - Resume ran but failed; the `SubAgent` carries
    the reason in its `:error` field
  - `{:error, {:unsupported_interrupt, :tool_raised}}` - Interrupted on a shape
    this function cannot apply decisions to (see below)
  - `{:error, {:invalid_status, status, :expected_interrupted}}` - Not interrupted

  ## Supported interrupt shapes

  Only the pre-tool HITL interrupt is resumable. That shape carries
  `:action_requests` and `:hitl_tool_call_ids`, and names tool calls that have
  *not* run yet, so the decisions can be applied by executing them.

  An interrupt raised from inside a tool body (`is_interrupt: true` on a
  `ToolResult`, surfaced by `check_tool_interrupts/2`) is **not** resumable
  here and returns `{:error, {:unsupported_interrupt, :tool_raised}}`. Its
  tool has already executed, so resolving it means replacing the recorded
  tool result rather than executing a pending call — the job of the
  middleware that owns the interrupt type, working on `Sagents.State` via
  `State.replace_tool_result/3`. A sub-agent runs a bare chain with no
  `handle_resume/5` dispatch, so it has no owner to hand the interrupt to.

  Callers resolve these at the parent instead: `Sagents.Middleware.SubAgent`
  turns the error into a tool result for the parent chain and stops the
  sub-agent process.

  ## Examples

      decisions = [
        %{type: :approve},
        %{type: :edit, arguments: %{"path" => "safe.txt"}}
      ]

      case SubAgent.resume(interrupted_subagent, decisions) do
        {:ok, completed_subagent} ->
          result = SubAgent.extract_result(completed_subagent)

        {:interrupt, interrupted_again} ->
          # Another interrupt - repeat the process

        {:error, error_subagent} ->
          # Handle error
      end
  """
  def resume(subagent, decisions, opts \\ [])

  def resume(
        %SubAgent{
          status: :interrupted,
          chain: chain,
          interrupt_data:
            %{action_requests: _action_requests, hitl_tool_call_ids: _hitl_tool_call_ids} =
              interrupt_data
        } = subagent,
        decisions,
        opts
      ) do
    apply_process_context(chain)
    callbacks = AgentUtils.resolve_callbacks(subagent_middleware(chain), opts)
    Logger.debug("SubAgent #{subagent.id} resuming with #{length(decisions)} decisions")

    # Update status to running
    running_subagent = %{
      subagent
      | status: :running,
        interrupt_data: nil
    }

    # Extract interrupt context
    action_requests = interrupt_data.action_requests
    hitl_tool_call_ids = interrupt_data.hitl_tool_call_ids

    # The interrupted chain ends with the approval placeholders. The decisions
    # answer the assistant message before them, and their results replace them.
    chain = HumanInTheLoop.remove_approval_placeholders(chain)

    # Get ALL tool calls from the last assistant message (HITL + non-HITL)
    all_tool_calls = AgentUtils.get_tool_calls_from_last_message(chain)

    # Build full decisions list (mix human decisions with auto-approvals)
    # This is needed because LLMChain.execute_tool_calls_with_decisions expects
    # a decision for EVERY tool call, not just the HITL ones
    full_decisions =
      AgentUtils.build_full_decisions(
        all_tool_calls,
        hitl_tool_call_ids,
        decisions,
        action_requests,
        Map.get(interrupt_data, :pre_decided, %{})
      )

    # Reset callbacks before re-adding — the chain from the initial execute()
    # already has callbacks attached. Without clearing, they'd stack and fire twice.
    chain_clean = %{chain | callbacks: []}
    chain_with_callbacks = maybe_add_callbacks(chain_clean, callbacks)

    # Use LLMChain to execute tool calls with decisions
    # This handles approve/edit/reject logic and creates tool result messages
    chain_with_results =
      LLMChain.execute_tool_calls_with_decisions(
        chain_with_callbacks,
        all_tool_calls,
        full_decisions
      )

    # Continue execution using the mode system after applying decisions
    case run_with_mode(chain_with_results, subagent) do
      {:ok, final_chain} ->
        # SubAgent completed after resume
        Logger.debug("SubAgent #{subagent.id} completed after resume")

        {:ok,
         %SubAgent{
           running_subagent
           | status: :completed,
             chain: final_chain
         }}

      {:ok, final_chain, extra} ->
        # SubAgent completed with extra data after resume
        Logger.debug("SubAgent #{subagent.id} completed after resume with extra data")

        {:ok,
         %SubAgent{
           running_subagent
           | status: :completed,
             chain: final_chain
         }, extra}

      {:interrupt, interrupted_chain, new_interrupt_data} ->
        # Another interrupt (multiple HITL tools in sequence)
        Logger.debug("SubAgent #{subagent.id} interrupted again")

        {:interrupt,
         %SubAgent{
           running_subagent
           | status: :interrupted,
             chain: interrupted_chain,
             interrupt_data: new_interrupt_data
         }}

      {:error, reason} ->
        Logger.error("SubAgent #{subagent.id} resume failed: #{inspect(reason)}")

        {:error,
         %SubAgent{
           running_subagent
           | status: :error,
             error: reason
         }}
    end
  end

  # Interrupted, but on a shape this function cannot apply decisions to —
  # a tool-raised interrupt whose tool has already executed. Fail with a named
  # error the caller can match on instead of a KeyError from destructuring
  # fields that only the pre-tool HITL shape carries.
  def resume(%SubAgent{status: :interrupted} = subagent, _decisions, _opts) do
    Logger.warning(
      "SubAgent #{subagent.id} cannot resume a tool-raised interrupt; " <>
        "resolve it at the parent instead"
    )

    {:error, {:unsupported_interrupt, :tool_raised}}
  end

  def resume(%SubAgent{status: status}, _decisions, _opts) do
    {:error, {:invalid_status, status, :expected_interrupted}}
  end

  ## State Query Functions

  @doc """
  Check if SubAgent can be executed.

  Only SubAgents with status :idle can be executed.
  """
  def can_execute?(%SubAgent{status: :idle}), do: true
  def can_execute?(%SubAgent{}), do: false

  @doc """
  Check if SubAgent can be resumed.

  Only SubAgents with status :interrupted can be resumed.
  """
  def can_resume?(%SubAgent{status: :interrupted}), do: true
  def can_resume?(%SubAgent{}), do: false

  @doc """
  Check if SubAgent is in a terminal state.

  Terminal states are :completed and :error.
  """
  def is_terminal?(%SubAgent{status: :completed}), do: true
  def is_terminal?(%SubAgent{status: :error}), do: true
  def is_terminal?(%SubAgent{}), do: false

  ## Result Extraction

  @doc """
  Extract result from completed SubAgent.

  For completed SubAgents, extracts the final message content as a string.
  This is the default extraction - middleware or custom logic can provide
  different extraction.

  An `until_tool` run terminates the moment the target tool's result lands, so
  its final message is a *tool* message and the result the caller wants is that
  tool's content — not assistant prose. Those runs extract the matched tool
  result directly; every other completion still goes through
  `LangChain.Utils.ChainResult.to_string/1`. A tool result flagged `is_error`
  is returned as `{:error, content}` so a failed submission does not read as a
  successful one.

  Returns `{:ok, string}` on success or `{:error, reason}` on failure.

  ## Examples

      {:ok, completed_subagent} = SubAgent.execute(subagent)
      {:ok, result} = SubAgent.extract_result(completed_subagent)
      # => {:ok, "Research complete: Solar energy has shown..."}
  """
  def extract_result(%SubAgent{status: :completed, chain: chain, until_tool: until_tool})
      when not is_nil(until_tool) do
    case matched_tool_result(chain, until_tool) do
      %ToolResult{is_error: true} = result -> {:error, tool_result_to_string(result)}
      %ToolResult{} = result -> {:ok, tool_result_to_string(result)}
      # The run ended some other way (e.g. a resume that completed with prose).
      nil -> chain_result_to_string(chain)
    end
  end

  def extract_result(%SubAgent{status: :completed, chain: chain}) do
    chain_result_to_string(chain)
  end

  def extract_result(%SubAgent{status: status}) do
    {:error, {:invalid_status, status, :expected_completed}}
  end

  defp chain_result_to_string(chain) do
    case Utils.ChainResult.to_string(chain) do
      {:ok, result} -> {:ok, result}
      {:error, _chain, reason} -> {:error, reason}
    end
  end

  # The tool result that ended the run, mirroring the match the mode's
  # until-tool step made on the same final message.
  defp matched_tool_result(
         %LLMChain{last_message: %Message{role: :tool, tool_results: results}},
         until_tool
       )
       when is_list(results) do
    names = List.wrap(until_tool)
    Enum.find(results, &(&1.name in names))
  end

  defp matched_tool_result(_chain, _until_tool), do: nil

  # `ToolResult` normalizes content into a list of ContentParts (see
  # `LangChain.Utils.migrate_to_content_parts/1`), so this reads parts far more
  # often than a bare string. `content_to_string/1` returns nil for an empty
  # result or one carrying no text parts (an image-only result, say), and
  # `extract_result/1` promises a string — so fall back to "".
  defp tool_result_to_string(%ToolResult{content: content}) do
    ContentPart.content_to_string(content) || ""
  end

  ## Private Helper Functions

  # Extract interrupt_on configuration from middleware list
  defp extract_interrupt_on_from_middleware(middleware) when is_list(middleware) do
    Enum.find_value(middleware, %{}, fn
      %Sagents.MiddlewareEntry{
        module: Sagents.Middleware.HumanInTheLoop,
        config: config
      } ->
        cond do
          is_map(config) -> Map.get(config, :interrupt_on)
          is_list(config) -> Keyword.get(config, :interrupt_on)
          true -> nil
        end

      _other ->
        nil
    end)
  end

  defp extract_interrupt_on_from_middleware(_other), do: %{}

  # Execute chain using the mode system (replaces execute_chain_with_hitl/2)
  #
  # Delegates to LLMChain.run/2 with mode: Sagents.Modes.AgentExecution,
  # giving SubAgents the same pipeline as Agents (check_max_runs, check_pause,
  # HITL, propagate_state, until_tool).
  #
  # Note: Callbacks should be added to the chain BEFORE calling this function.
  defp run_with_mode(chain, subagent) do
    mode_opts = build_mode_opts(subagent)

    case LLMChain.run(chain, mode_opts) do
      {:ok, final_chain} -> {:ok, final_chain}
      {:ok, final_chain, extra} -> {:ok, final_chain, extra}
      {:interrupt, chain, interrupt_data} -> {:interrupt, chain, interrupt_data}
      # Infrastructure pause is treated as completion for SubAgents.
      # SubAgents are short-lived and don't support the external pause signal
      # that LangChain modes can return. If the mode pauses, we consider the
      # SubAgent's work done with whatever progress was made.
      {:pause, chain} -> {:ok, chain}
      {:error, _chain, reason} -> {:error, reason}
    end
  end

  @doc false
  def build_mode_opts(%SubAgent{
        interrupt_on: interrupt_on,
        until_tool: until_tool,
        require_tool_success: require_tool_success,
        max_runs: max_runs
      }) do
    opts = [mode: Sagents.Modes.AgentExecution]

    opts =
      if interrupt_on != nil and is_map(interrupt_on) and map_size(interrupt_on) > 0 do
        # Build a MiddlewareEntry for the HITL middleware so that
        # check_pre_tool_hitl in the mode pipeline can find it.
        # We call HumanInTheLoop.init/1 to get a properly normalized config.
        {:ok, hitl_config} =
          Sagents.Middleware.HumanInTheLoop.init(interrupt_on: interrupt_on)

        hitl_entry = %Sagents.MiddlewareEntry{
          id: Sagents.Middleware.HumanInTheLoop,
          module: Sagents.Middleware.HumanInTheLoop,
          config: hitl_config
        }

        Keyword.put(opts, :middleware, [hitl_entry])
      else
        opts
      end

    opts =
      case until_tool do
        nil ->
          opts

        ut ->
          opts
          |> Keyword.put(:until_tool, ut)
          |> Keyword.put(:require_tool_success, require_tool_success)
      end

    opts =
      case max_runs do
        nil -> opts
        mr -> Keyword.put(opts, :max_runs, mr)
      end

    opts
  end

  # Extract the inherited parent middleware from the sub-agent's chain. This is
  # the source `AgentUtils.resolve_callbacks/2` collects this sub-agent's
  # middleware callbacks from (the same source `SubAgentServer` used to read).
  # The chain runs in the calling process, which crosses none of the
  # boundaries `ProcessContext` hooks: no `on_server_start/2` or
  # `before_model/2` runs for a sub-agent. Code that runs there before any
  # tool's own `:on_tool_pre_execution`, such as an `:on_tool_call_review`
  # handler, would otherwise see an empty process context. The snapshot comes
  # from the sub-agent's state, which holds the parent's latest one. A
  # sub-agent without `ProcessContext` in its stack (blocked, or a
  # pre-configured sub-agent that did not list it) is left alone.
  defp apply_process_context(chain) do
    if Enum.any?(subagent_middleware(chain), &match?(%{module: ProcessContext}, &1)) do
      ProcessContext.apply_from_state(Map.get(chain.custom_context || %{}, :state))
    end

    :ok
  end

  defp subagent_middleware(chain) do
    case chain do
      %{custom_context: %{parent_middleware: mw}} when is_list(mw) -> mw
      _other -> []
    end
  end

  # Helper to conditionally add callbacks to chain

  defp maybe_add_callbacks(chain, callbacks) when callbacks in [nil, %{}, []], do: chain

  defp maybe_add_callbacks(chain, callbacks) when is_list(callbacks) do
    Enum.reduce(callbacks, chain, fn cb_map, acc ->
      LLMChain.add_callback(acc, cb_map)
    end)
  end

  ## Nested Modules (Config and Compiled)

  defmodule Config do
    @moduledoc """
    Configuration for dynamically-created SubAgents.

    Defines all parameters needed to instantiate a SubAgent at runtime.
    """

    use Ecto.Schema
    import Ecto.Changeset
    alias __MODULE__

    @primary_key false
    embedded_schema do
      field :name, :string
      field :description, :string
      field :system_prompt, :string
      field :instructions, :string
      field :system_prompt_override, :string
      field :use_instructions, :string
      field :display_text, :string
      field :tools, {:array, :any}, default: [], virtual: true
      field :model, :any, virtual: true
      field :middleware, {:array, :any}, default: [], virtual: true
      field :interrupt_on, :map
      field :until_tool, :any, virtual: true
      # See SubAgent.until_tool_success. Tool name (string) or list; mutually
      # exclusive with :until_tool. Stops only on a successful result.
      field :until_tool_success, :any, virtual: true
      field :max_runs, :integer, virtual: true
      # See Agent :max_retry_count and :max_refusal_count. Not inherited from
      # the parent agent.
      field :max_retry_count, :integer, virtual: true
      field :max_refusal_count, :integer, virtual: true
      # See Agent :system_prompt_cache_control. Not inherited from the parent agent.
      field :system_prompt_cache_control, :any, virtual: true
      # See SubAgent.suppress_debug_events. When true, this sub-agent type
      # publishes none of its events on the parent's :debug channel.
      field :suppress_debug_events, :boolean, default: false
    end

    @type t :: %Config{
            name: String.t(),
            description: String.t(),
            system_prompt: String.t() | nil,
            instructions: String.t() | nil,
            system_prompt_override: String.t() | nil,
            use_instructions: String.t() | nil,
            display_text: String.t() | nil,
            tools: [LangChain.Function.t()],
            model: term() | nil,
            middleware: list(),
            interrupt_on: map() | nil,
            until_tool: String.t() | [String.t()] | nil,
            until_tool_success: String.t() | [String.t()] | nil,
            max_runs: integer() | nil,
            max_retry_count: integer() | nil,
            max_refusal_count: integer() | nil,
            system_prompt_cache_control: true | map() | nil,
            suppress_debug_events: boolean()
          }

    def new(attrs) do
      %Config{}
      |> cast(attrs, [
        :name,
        :description,
        :system_prompt,
        :instructions,
        :system_prompt_override,
        :use_instructions,
        :display_text,
        :tools,
        :model,
        :middleware,
        :interrupt_on,
        :until_tool,
        :until_tool_success,
        :max_runs,
        :max_retry_count,
        :max_refusal_count,
        :system_prompt_cache_control,
        :suppress_debug_events
      ])
      |> validate_required([:name, :description, :tools])
      |> validate_length(:name, min: 1, max: 100)
      |> validate_length(:description, min: 1, max: 500)
      |> validate_length(:system_prompt, min: 1, max: 10_000)
      |> validate_length(:instructions, min: 1, max: 10_000)
      |> validate_length(:system_prompt_override, min: 1, max: 10_000)
      |> validate_length(:use_instructions, min: 1, max: 10_000)
      |> validate_length(:display_text, min: 1, max: 200)
      |> validate_number(:max_retry_count, greater_than: 0)
      |> validate_number(:max_refusal_count, greater_than: 0)
      |> Agent.validate_system_prompt_cache_control()
      |> validate_tools()
      |> validate_until_tool()
      |> validate_prompt_source()
      |> apply_action(:insert)
    end

    def new!(attrs) do
      case new(attrs) do
        {:ok, config} -> config
        {:error, changeset} -> raise LangChain.LangChainError, changeset
      end
    end

    defp validate_tools(changeset) do
      case get_field(changeset, :tools) do
        tools when is_list(tools) and tools != [] ->
          if Enum.all?(tools, &is_struct(&1, LangChain.Function)) do
            changeset
          else
            add_error(changeset, :tools, "must be a list of LangChain.Function structs")
          end

        [] ->
          add_error(changeset, :tools, "must contain at least one tool")

        _other ->
          add_error(changeset, :tools, "must be a list")
      end
    end

    defp validate_until_tool(changeset) do
      call = get_field(changeset, :until_tool)
      success = get_field(changeset, :until_tool_success)
      tools = get_field(changeset, :tools)

      cond do
        not is_nil(call) and not is_nil(success) ->
          add_error(
            changeset,
            :until_tool_success,
            "cannot be set together with :until_tool (they are mutually exclusive)"
          )

        not is_nil(call) ->
          validate_until_tool_value(changeset, :until_tool, call, tools)

        not is_nil(success) ->
          validate_until_tool_value(changeset, :until_tool_success, success, tools)

        true ->
          changeset
      end
    end

    defp validate_until_tool_value(changeset, key, value, tools) do
      case value do
        name when is_binary(name) ->
          validate_tool_names_exist(changeset, key, [name], tools)

        names when is_list(names) ->
          validate_tool_names_exist(changeset, key, names, tools)

        _other ->
          add_error(changeset, key, "must be a string or list of strings")
      end
    end

    defp validate_tool_names_exist(changeset, key, names, tools) when is_list(tools) do
      tool_names =
        tools
        |> Enum.filter(&is_struct(&1, LangChain.Function))
        |> Enum.map(& &1.name)
        |> MapSet.new()

      missing = Enum.reject(names, &MapSet.member?(tool_names, &1))

      if missing == [] do
        changeset
      else
        add_error(
          changeset,
          key,
          "references tools that are not in the tools list: #{Enum.join(missing, ", ")}"
        )
      end
    end

    defp validate_tool_names_exist(changeset, _key, _names, _tools), do: changeset

    # At least one of system_prompt, instructions, or system_prompt_override
    # must be present so the sub-agent has *some* task framing beyond the
    # boilerplate.
    defp validate_prompt_source(changeset) do
      sources = [:system_prompt, :instructions, :system_prompt_override]
      any_present? = Enum.any?(sources, &present?(get_field(changeset, &1)))

      if any_present? do
        changeset
      else
        add_error(
          changeset,
          :system_prompt,
          "at least one of :system_prompt, :instructions, or :system_prompt_override must be set"
        )
      end
    end

    defp present?(nil), do: false
    defp present?(""), do: false
    defp present?(str) when is_binary(str), do: true
    defp present?(_other), do: false
  end

  defmodule Compiled do
    @moduledoc """
    Pre-compiled SubAgent with an existing Agent instance.
    """

    use Ecto.Schema
    import Ecto.Changeset
    alias __MODULE__

    @primary_key false
    embedded_schema do
      field :name, :string
      field :description, :string
      field :use_instructions, :string
      field :display_text, :string
      field :agent, :any, virtual: true
      field :extract_result, :any, virtual: true
      field :initial_messages, {:array, :any}, default: [], virtual: true
    end

    @type t :: %Compiled{
            name: String.t(),
            description: String.t(),
            use_instructions: String.t() | nil,
            display_text: String.t() | nil,
            agent: Sagents.Agent.t(),
            extract_result: (State.t() -> any()) | nil,
            initial_messages: [LangChain.Message.t()]
          }

    def new(attrs) do
      %Compiled{}
      |> cast(attrs, [
        :name,
        :description,
        :use_instructions,
        :display_text,
        :agent,
        :extract_result,
        :initial_messages
      ])
      |> validate_required([:name, :description, :agent])
      |> validate_length(:name, min: 1, max: 100)
      |> validate_length(:description, min: 1, max: 500)
      |> validate_length(:use_instructions, min: 1, max: 10_000)
      |> validate_length(:display_text, min: 1, max: 200)
      |> validate_agent()
      |> validate_extract_result()
      |> validate_initial_messages()
      |> apply_action(:insert)
    end

    def new!(attrs) do
      case new(attrs) do
        {:ok, compiled} -> compiled
        {:error, changeset} -> raise LangChain.LangChainError, changeset
      end
    end

    defp validate_agent(changeset) do
      case get_field(changeset, :agent) do
        %Sagents.Agent{} ->
          changeset

        _other ->
          add_error(changeset, :agent, "must be a Sagents.Agent struct")
      end
    end

    defp validate_extract_result(changeset) do
      case get_field(changeset, :extract_result) do
        nil ->
          changeset

        fun when is_function(fun, 1) ->
          changeset

        _other ->
          add_error(
            changeset,
            :extract_result,
            "must be a function that takes one argument (State)"
          )
      end
    end

    defp validate_initial_messages(changeset) do
      case get_field(changeset, :initial_messages) do
        nil ->
          # Treat nil as empty list
          put_change(changeset, :initial_messages, [])

        [] ->
          changeset

        messages when is_list(messages) ->
          # Validate all items are Message structs
          if Enum.all?(messages, &is_struct(&1, LangChain.Message)) do
            changeset
          else
            add_error(changeset, :initial_messages, "must be a list of Message structs")
          end

        _other ->
          add_error(changeset, :initial_messages, "must be a list of Message structs")
      end
    end
  end

  ## AgentMap Building Functions

  @doc """
  Build an agent map of subagents from configurations.
  """
  def build_agent_map(configs, default_model, default_middleware \\ []) do
    try do
      registry =
        Enum.reduce(configs, %{}, fn config, acc ->
          agent = configure_new_subagent(config, default_model, default_middleware)
          Map.put(acc, config.name, agent)
        end)

      {:ok, registry}
    rescue
      e -> {:error, "Failed to build subagent registry: #{Exception.message(e)}"}
    end
  end

  @doc """
  Build a registry of subagents, raising on error.
  """
  def build_agent_map!(configs, default_model, default_middleware \\ []) do
    case build_agent_map(configs, default_model, default_middleware) do
      {:ok, registry} -> registry
      {:error, reason} -> raise LangChain.LangChainError, reason
    end
  end

  @doc """
  Build descriptions map for subagents.
  """
  def build_descriptions(configs) do
    Enum.reduce(configs, %{}, fn config, acc ->
      Map.put(acc, config.name, config.description)
    end)
  end

  @doc """
  Build a middleware stack for subagents, filtering out blocked middleware.

  Three middleware modules are excluded from inheritance by default, without
  needing to appear in `:block_middleware`:

  - `Sagents.Middleware.SubAgent`, to prevent recursive subagent nesting.
  - `Sagents.Middleware.AskUserQuestion`, because a sub-agent has no user to
    ask. `compose_child_system_prompt/1` already tells every task sub-agent
    "You cannot ask the user questions. There is no user in this
    conversation.", so inheriting the `ask_user` tool handed the sub-agent a
    capability the prompt then had to police.
  - `Sagents.Middleware.History`, because its tools run sub-agents, which a
    sub-agent must not do.

  Only *inherited* middleware is filtered. Middleware passed explicitly as
  `additional_middleware` (a `SubAgent.Config`'s own `:middleware` list) is
  always kept, so a sub-agent that genuinely needs one of these can still opt
  back in.

  This function handles middleware in all formats:
  - Raw module atoms (e.g., `Sagents.Middleware.SubAgent`)
  - Raw tuples (e.g., `{Sagents.Middleware.SubAgent, opts}`)
  - Initialized MiddlewareEntry structs (from `agent.middleware`)

  ## Options

    * `:block_middleware` - List of middleware modules to exclude from inheritance.
      These modules will not be passed to general-purpose subagents. Defaults to `[]`.

  ## Examples

      # Default behavior: SubAgent and AskUserQuestion middleware are filtered
      subagent_middleware_stack(parent_middleware)

      # Block additional middleware from being inherited
      subagent_middleware_stack(parent_middleware, [],
        block_middleware: [ConversationTitle, Summarization]
      )

      # Add additional middleware while blocking others
      subagent_middleware_stack(parent_middleware, [CustomMiddleware],
        block_middleware: [ConversationTitle]
      )

  """
  @spec subagent_middleware_stack(list(), list(), keyword()) :: list()
  def subagent_middleware_stack(default_middleware, additional_middleware \\ [], opts \\ []) do
    block_list = Keyword.get(opts, :block_middleware, [])

    # Always block the never-inherited modules + user-specified ones.
    # Use MapSet for O(1) lookup performance
    blocked_modules = MapSet.new(@never_inherited_middleware ++ block_list)

    filtered =
      Enum.reject(default_middleware, fn mw ->
        extract_middleware_module(mw) in blocked_modules
      end)

    # Only inherited middleware is filtered. `additional_middleware` is the
    # sub-agent's own explicit list, so it passes through untouched and stays
    # the opt-back-in route for anything blocked above.
    filtered ++ additional_middleware
  end

  @doc """
  Check if a middleware spec refers to the SubAgent middleware.

  Handles all middleware formats: raw modules, tuples, and MiddlewareEntry structs.
  """
  @spec is_subagent_middleware?(any()) :: boolean()
  def is_subagent_middleware?(middleware) do
    extract_middleware_module(middleware) == Sagents.Middleware.SubAgent
  end

  @doc """
  Extract the module from any middleware format.

  Returns the middleware module regardless of whether the input is:
  - A raw module atom
  - A {module, opts} tuple
  - A MiddlewareEntry struct

  Returns nil for unrecognized formats.
  """
  @spec extract_middleware_module(any()) :: module() | nil
  def extract_middleware_module(%Sagents.MiddlewareEntry{module: module}), do: module
  def extract_middleware_module({module, _opts}) when is_atom(module), do: module
  def extract_middleware_module(module) when is_atom(module), do: module
  def extract_middleware_module(_other), do: nil

  ## Private Functions

  # Universal framing for task-style sub-agents. Prepended to every Config-path
  # sub-agent's system prompt so authors can focus on task specifics in
  # `instructions`. Overridable via `system_prompt_override`.
  @task_subagent_boilerplate """
  You are a sub-agent invoked by to perform a specific, bounded task. You have access to tools. Focus on completing the task you've been given.

  - You must complete the task and return a result, or fail and return a clear error. Do not stall.
  - You cannot ask the user questions. There is no user in this conversation — only the instructions you've been given.
  - Do not request clarification. Make the best decision with the information you have and report what you did.
  - When finished, return a clear, concise result suitable for the parent agent to use.
  """

  @doc """
  Returns the universal framing prompt prepended to every task-style sub-agent's
  system prompt.

  Encodes the "no user, complete-or-fail, no clarifying questions" contract so
  that `Sagents.SubAgent.Task` authors can focus their `instructions/0` on the
  substantive procedure. Host compilers combine this with the task's
  `instructions/0` to form the child agent's system prompt; it can be replaced
  per-sub-agent via `Sagents.SubAgent.Config`'s `system_prompt_override`.
  """
  def task_subagent_boilerplate, do: @task_subagent_boilerplate

  @doc """
  Compose the child agent's `base_system_prompt` from a Config.

  Composition rule:
  - Header = `system_prompt_override` (if set) else the built-in boilerplate.
  - Body = `instructions` (if set) else `system_prompt` (legacy) else "".

  The header and body are joined with a blank line. Middleware-contributed
  prompt fragments are appended later by the normal `Sagents.Agent` compile
  path — this function does not handle those.
  """
  def compose_child_system_prompt(%Config{} = cfg) do
    header = cfg.system_prompt_override || @task_subagent_boilerplate
    body = cfg.instructions || cfg.system_prompt || ""

    [header, body]
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp configure_new_subagent(%Config{} = config, default_model, default_middleware) do
    # Use config's model or fall back to default
    model = config.model || default_model

    # Build middleware stack (filters out SubAgent middleware)
    middleware = subagent_middleware_stack(default_middleware, config.middleware)

    # Append HITL middleware if interrupt_on is configured on this sub-agent.
    # This must be done explicitly because replace_default_middleware: true
    # skips build_default_middleware where HITL would normally be added.
    middleware =
      Sagents.Middleware.HumanInTheLoop.maybe_append(middleware, config.interrupt_on)

    base_system_prompt = compose_child_system_prompt(config)

    # Create the agent with explicit middleware (replace defaults to avoid duplication)
    Agent.new!(
      %{
        model: model,
        base_system_prompt: base_system_prompt,
        tools: config.tools,
        middleware: middleware,
        max_runs: config.max_runs,
        max_retry_count: config.max_retry_count,
        max_refusal_count: config.max_refusal_count,
        system_prompt_cache_control: config.system_prompt_cache_control
      },
      replace_default_middleware: true
    )
  end

  defp configure_new_subagent(%Compiled{} = compiled, _default_model, _default_middleware) do
    # Return the entire Compiled struct to preserve initial_messages and other metadata
    compiled
  end
end
