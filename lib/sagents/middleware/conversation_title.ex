defmodule Sagents.Middleware.ConversationTitle do
  @moduledoc """
  Middleware that automatically generates conversation titles based on the initial user message.

  Spawns an async task before the first LLM call to generate a concise title
  using an LLM. By running in `before_model`, title generation happens in parallel
  with the main execution, so titles appear quickly even when long-running tools
  are involved. The title is stored in state metadata and broadcast to subscribers.

  ## Usage

      {:ok, agent} = Agent.new(
        llm: main_model,
        middleware: [
          {ConversationTitle, [
            chat_model: ChatAnthropic.new!(%{model: "claude-3-5-haiku-latest"}),
            fallbacks: [backup_model]
          ]}
        ]
      )

  ## Configuration Options

  - `:chat_model` (required) - The LLM model to use for title generation
  - `:fallbacks` - List of fallback models if primary fails (default: [])
  - `:prompt_template` - Custom prompt template (default: uses TextToTitleChain defaults)
  - `:examples` - List of example titles to guide LLM (default: provided examples)
  - `:callbacks` - LangChain callback maps attached to the title chain, e.g. to
    meter the title model's token usage (default: `[]`)
  - `:id` - Custom middleware ID for multiple instances (default: module name)

  ## Events

  Broadcasts the following events to PubSub:

  - `{:conversation_title_generated, title, agent_id}` - For backward compatibility with LiveView
  - `{:agent_state_update, %{conversation_title: title}}` - Generic agent state update notification

  ## Metadata

  Stores the generated title in state metadata:

  - `"conversation_title"` - The generated title string (presence indicates title has been generated)
  """

  @behaviour Sagents.Middleware

  require Logger
  alias Sagents.State
  alias LangChain.Chains.TextToTitleChain
  alias LangChain.Message
  alias Sagents.AgentServer
  alias Sagents.Middleware
  alias Sagents.Middleware.ProcessContext

  @default_examples [
    "Debug payment processing error",
    "Plan quarterly team objectives",
    "Analyze website traffic patterns"
  ]

  @doc """
  Initialize the ConversationTitle middleware with configuration options.

  ## Required Options

  - `:chat_model` - The ChatModel to use for title generation

  ## Optional Options

  - `:fallbacks` - List of fallback ChatModels if primary fails (default: `[]`)
  - `:prompt_template` - Custom prompt template for title generation (default: uses TextToTitleChain defaults)
  - `:examples` - List of example titles to guide the LLM (default: provided examples)
  - `:callbacks` - List of LangChain callback maps for the title chain. Title
    generation runs in its own chain, outside the agent's, so the agent's
    callbacks never see it; this is how a caller observes it, for example
    `on_message_processed` to record the title model's token usage. The
    chain's `custom_context` holds the agent's `agent_id`, `conversation_id`
    and `user_request_seq` (see `Sagents.Middleware.side_chain_context/2`),
    taken when the title task starts (default: `[]`)
  - `:id` - Custom middleware ID for multiple instances (default: module name)

  ## Returns

  - `{:ok, config}` - Configuration map to be passed to other callbacks
  - `{:error, reason}` - Initialization failed

  ## Example

      {:ok, config} = ConversationTitle.init([
        chat_model: ChatAnthropic.new!(%{model: "claude-3-5-haiku-latest"}),
        fallbacks: [backup_model],
        examples: ["Debug API error", "Plan sprint goals"]
      ])
  """
  @impl true
  def init(opts) do
    # Extract configuration options
    chat_model = Keyword.get(opts, :chat_model)
    fallbacks = Keyword.get(opts, :fallbacks, [])
    prompt_template = Keyword.get(opts, :prompt_template)
    examples = Keyword.get(opts, :examples, @default_examples)
    callbacks = Keyword.get(opts, :callbacks, [])
    middleware_id = Keyword.get(opts, :id)

    # Validate required options
    if chat_model do
      config = %{
        chat_model: chat_model,
        fallbacks: fallbacks,
        prompt_template: prompt_template,
        examples: examples,
        callbacks: callbacks
      }

      # Add custom ID if provided
      config =
        if middleware_id do
          Map.put(config, :id, middleware_id)
        else
          config
        end

      {:ok, config}
    else
      {:error, "ConversationTitle middleware requires :chat_model option"}
    end
  end

  @doc """
  Called before the LLM model call.

  Checks if a conversation title has already been generated. If not, spawns
  an async task to generate one based on the user's message content. Running
  in `before_model` allows title generation to happen in parallel with the
  main LLM call and any subsequent tool execution.

  The async task will send a message back to the AgentServer when complete,
  which will be handled by `handle_message/3`.

  ## Parameters

  - `state` - The current agent state before model call
  - `config` - The middleware configuration from `init/1`

  ## Returns

  - `{:ok, state}` - Always returns the unchanged state (title generation happens asynchronously)
  """
  @impl true
  def before_model(state, config) do
    # Generate title from the user's message before the LLM call starts.
    # This runs the title generation in parallel with the main execution,
    # so titles appear quickly even when long-running tools are involved.
    #
    # We check both "conversation_title" (set when generation completes) and
    # "conversation_title_triggered" (set immediately below) to prevent a race
    # condition where a second execution starts before the async title task
    # delivers its result, which would spawn a duplicate title generation.
    if State.get_metadata(state, "conversation_title") == nil and
         State.get_metadata(state, "conversation_title_triggered") == nil do
      spawn_title_generation_task(state, config)
      {:ok, State.put_metadata(state, "conversation_title_triggered", true)}
    else
      {:ok, state}
    end
  end

  @doc """
  Handle messages from async title generation tasks.

  This callback receives messages sent by the async task spawned in `before_model/2`.
  It handles both success and failure cases.

  ## Success Message: `{:title_generated, title}`

  When a title is successfully generated:
  - Stores the title in state metadata under the key `"conversation_title"`
  - Requests a broadcast to notify subscribers (LiveViews, external clients)

  ## Failure Message: `{:title_generation_failed, reason}`

  When title generation fails:
  - Logs a warning with the failure reason
  - Does not update state or broadcast

  ## Parameters

  - `message` - The message tuple from the async task
  - `state` - The current agent state
  - `config` - The middleware configuration

  ## Returns

  - `{:ok, updated_state}` - For successful title generation
  - `{:ok, state}` - For failures (no state changes)
  """
  @impl true
  def handle_message({:title_generated, title}, %State{} = state, _config) do
    Logger.debug("Received title: #{title}")
    # Update the Agent state with the generated title
    updated_state = State.put_metadata(state, "conversation_title", title)

    {:ok, updated_state}
  end

  def handle_message({:title_generation_failed, reason}, state, _config) do
    Logger.warning("Title generation failed: #{inspect(reason)}")
    # Don't update state, just log the error
    {:ok, state}
  end

  ## Private Functions

  # Spawn async task to generate title
  defp spawn_title_generation_task(state, config) do
    # TODO: THE MIDDLEWARE ID shouldn't reading with default shouldn't be done here like this. This is business logic to me. It should be the ID. The ID should be set correctly earlier. Or it should use a function so the default behavior is more consistent.

    # Get the middleware ID for message routing
    middleware_id = Map.get(config, :id, __MODULE__)

    # Extract text from the last user message (the user's actual first message)
    user_text = extract_last_user_message_text(state)

    # Get agent_id from state for event broadcasting
    # This should always be present - if nil, it indicates improper state deserialization
    agent_id = state.agent_id

    unless agent_id do
      Logger.error("""
      ConversationTitle middleware: state.agent_id is nil!
      This indicates the state was not properly initialized or deserialized.
      When deserializing state, ensure you call: State.from_serialized(agent_id, data)
      """)

      raise ArgumentError,
            "state.agent_id is required for ConversationTitle middleware. " <>
              "Ensure State.from_serialized(agent_id, data) is called when deserializing."
    end

    # Taken now, not inside the task, so the title is attributed to the user
    # request that triggered it.
    custom_context = Middleware.side_chain_context(state)

    # Emit telemetry for task spawn
    :telemetry.execute(
      [:sagents, :middleware, :task, :spawned],
      %{count: 1},
      %{middleware: middleware_id, task_type: :title_generation}
    )

    Task.start(fn ->
      try do
        # The task is a new process, so it starts without the caller context
        # (OpenTelemetry, Sentry, tenancy) that ProcessContext carries for the
        # agent. Applying it here puts the title chain's spans in the agent's
        # trace. A no-op when the agent has no ProcessContext.
        ProcessContext.apply_from_state(state)

        # Publish debug event for title generation start
        AgentServer.publish_debug_event_from(
          agent_id,
          {:middleware_action, __MODULE__,
           {:title_generation_started, String.slice(user_text, 0, 100)}}
        )

        # Generate title using TextToTitleChain
        title = generate_title(user_text, custom_context, config)

        # Publish debug event for successful completion
        AgentServer.publish_debug_event_from(
          agent_id,
          {:middleware_action, __MODULE__, {:title_generation_completed, title}}
        )

        # Emit telemetry for successful completion
        :telemetry.execute(
          [:sagents, :middleware, :task, :completed],
          %{count: 1},
          %{middleware: middleware_id, task_type: :title_generation}
        )

        # Send success message back to AgentServer
        AgentServer.notify_middleware(agent_id, middleware_id, {:title_generated, title})

        # Publish the event
        AgentServer.publish_event_from(agent_id, {:conversation_title_generated, title, agent_id})
      rescue
        error ->
          stacktrace = __STACKTRACE__

          # Publish debug event for failure
          AgentServer.publish_debug_event_from(
            agent_id,
            {:middleware_action, __MODULE__, {:title_generation_failed, inspect(error)}}
          )

          Logger.error(
            "Title generation task failed: #{inspect(error)}\n#{Exception.format_stacktrace(stacktrace)}"
          )

          # Emit telemetry for failure
          :telemetry.execute(
            [:sagents, :middleware, :task, :failed],
            %{count: 1},
            %{middleware: middleware_id, task_type: :title_generation, error: inspect(error)}
          )

          # before_model runs in the agent's execution task, not the
          # AgentServer, so the reply is addressed through the agent_id.
          AgentServer.notify_middleware(
            agent_id,
            middleware_id,
            {:title_generation_failed, error}
          )
      catch
        kind, reason ->
          stacktrace = __STACKTRACE__

          # Publish debug event for crash
          AgentServer.publish_debug_event_from(
            agent_id,
            {:middleware_action, __MODULE__,
             {:title_generation_failed, "#{kind}: #{inspect(reason)}"}}
          )

          Logger.error(
            "Title generation task crashed (#{kind}): #{inspect(reason)}\n#{Exception.format_stacktrace(stacktrace)}"
          )

          :telemetry.execute(
            [:sagents, :middleware, :task, :failed],
            %{count: 1},
            %{
              middleware: middleware_id,
              task_type: :title_generation,
              error: "#{kind}: #{inspect(reason)}"
            }
          )

          AgentServer.notify_middleware(
            agent_id,
            middleware_id,
            {:title_generation_failed, {kind, reason}}
          )
      end
    end)
  end

  # Generate title using TextToTitleChain
  defp generate_title(user_text, custom_context, config) do
    chain_config = %{
      llm: config.chat_model,
      input_text: user_text,
      examples: config.examples,
      callbacks: Map.get(config, :callbacks, []),
      custom_context: custom_context
    }

    # Add custom prompt template if provided
    chain_config =
      if config.prompt_template do
        Map.put(chain_config, :override_system_prompt, config.prompt_template)
      else
        chain_config
      end

    # Build chain and evaluate
    chain_config
    |> TextToTitleChain.new!()
    |> TextToTitleChain.evaluate(with_fallbacks: config.fallbacks)
  end

  # Extract text from the last user message
  # This handles pre-loaded conversations where earlier user messages might be examples
  defp extract_last_user_message_text(state) do
    state.messages
    |> Enum.reverse()
    |> Enum.find(fn msg -> msg.role == :user end)
    |> case do
      nil ->
        ""

      message ->
        Message.ContentPart.parts_to_string(message.content)
    end
  end
end
