defmodule Sagents.Middleware do
  @moduledoc """
  Behavior for DeepAgent middleware components.

  Middleware provides a composable pattern for adding capabilities to agents. Each
  middleware component can contribute:

  - System prompt additions
  - Tools (Functions)
  - State schema modifications
  - Pre/post processing hooks
  - LLM callback handlers (token usage, tool execution, message processing)

  ## Middleware Lifecycle

  1. **Initialization** - `init/1` is called when middleware is configured
  2. **Tool Collection** - `tools/1` provides tools to add to the agent
  3. **Prompt Assembly** - `system_prompt/1` contributes to the system prompt
  4. **Callback Collection** - `callbacks/1` provides LLM event handlers
  5. **Before Model** - `before_model/2` preprocesses state once, before a run's first LLM call
  6. **After Model** - `after_model/2` postprocesses state once, after a run's final response

  ## Example

      defmodule MyMiddleware do
        @behaviour Sagents.Middleware

        @impl true
        def init(opts) do
          config = %{enabled: Keyword.get(opts, :enabled, true)}
          {:ok, config}
        end

        @impl true
        def system_prompt(_config) do
          "You have access to custom capabilities."
        end

        @impl true
        def tools(_config) do
          [my_custom_tool()]
        end

        @impl true
        def callbacks(_config) do
          %{
            on_llm_token_usage: fn _chain, usage ->
              Logger.info("Token usage: \#{inspect(usage)}")
            end
          }
        end

        @impl true
        def before_model(state, _config) do
          # Preprocess state
          {:ok, state}
        end
      end

  ## Middleware Configuration

  Middleware can be specified as:

  - Module name: `MyMiddleware`
  - Tuple with options: `{MyMiddleware, [enabled: true]}`

  ## Restorable interrupts

  When an agent is interrupted (e.g. an `ask_user` question, a HITL approval
  request, a sub-agent waiting on the user), the active `ToolResult` carries
  `is_interrupt: true` plus a payload in the (virtual) `interrupt_data` field.

  Persistence rounds that payload through JSONB. `interrupt_data` is encoded
  opaquely as a Base64 binary alongside the rest of the tool result and decoded
  on the way back. Because the data is just bytes to the storage layer, the
  framework needs middleware help to decide whether each persisted interrupt
  is *safe to resume* after a process restart.

  Implement `c:restorable_interrupt?/1` if your middleware can resume one of
  its own interrupt types from a cold start. The framework calls each
  middleware's callback at state-load time; if no middleware claims the data,
  the interrupted tool result is converted to an error result so the LLM sees
  a recoverable failure and conversation continues.

  ### Convention

  Middleware "owns" an interrupt type by pattern-matching on the `:type`
  atom that it puts into `interrupt_data`. Pattern-match on that same atom
  in `restorable_interrupt?/1`:

      def restorable_interrupt?(%{type: :ask_user_question}), do: true
      def restorable_interrupt?(_), do: false

  The default is `false` (conservative — opting in is a deliberate decision).

  ### When NOT to opt in

  Only opt in if your middleware's resume path requires *no* in-memory context
  beyond what is in `interrupt_data` itself. Specifically: no GenServer
  references, no PIDs, no monitors, no ETS handles. If the original process
  is gone, can the data alone tell the middleware what to do? If yes, opt in.
  If no, leave the default and let the framework demote.

  Example: `Sagents.Middleware.SubAgent` deliberately does *not* implement
  this callback — its interrupts reference a sub-agent process that is gone
  with the BEAM, so demotion is the only correct behaviour.

  ### Schema evolution

  If you change the shape of your `interrupt_data` map, old persisted rows
  may either:

  1. Fail to decode (unknown atoms — Erlang's `binary_to_term(_, [:safe])`
     refuses to materialize atoms it doesn't already know).
  2. Decode but fail at resume time because the shape no longer matches.

  Both failures are caught and converted to an error result. The conversation
  continues, the LLM re-asks if needed. **This is the intended failure mode.**
  Do not work around it with `:unsafe` decoding (would re-introduce atom-table
  exhaustion as a DoS vector).

  ### Data-only restriction

  Anything you place in `interrupt_data` should be *data*, not *behaviour*:
  atoms, strings, numbers, lists, maps, tuples are fine. Functions, PIDs,
  references, ports — never. None of those round-trip through serialization.

  ## Interrupt-data catalog

  The framework ships with a small set of well-known interrupt types,
  identified by the `:type` atom on `interrupt_data`. Each is owned by a
  specific middleware (the one that pattern-matches on `:type` in
  `restorable_interrupt?/1`):

  | Type | Owner | Intent | Resume payload | Required keys |
  | --- | --- | --- | --- | --- |
  | `:ask_user_question` | `Sagents.Middleware.AskUserQuestion` | Pause for a typed response, then slot the answer into the halted tool call | `%{type: :answer, ...}` or `%{type: :cancel}` | `:question`, `:response_type`, `:options`, `:allow_other`, `:allow_cancel`, `:context`, `:tool_call_id` |
  | `:halt` | `Sagents.Middleware.Haltable` | **Terminate the workflow.** Surface a message; do not invoke the LLM again. The user's next message is a fresh turn — not a continuation of the halted tool call. | None (the user's next free-text message demotes the halt via `Sagents.State.cancel_pending_interrupts/1`) | `:type`, `:message` (String), `:source_tool` (String, or `:source` for non-tool emitters); `:tool_call_id` is added by the framework |
  | `:subagent_hitl` | `Sagents.Middleware.SubAgent` | Propagate a HITL approval up from an inner sub-agent | `[%{type: :approve | :reject | ...}]` matching the original action requests | `:interrupt_data` (the wrapped HITL interrupt), `:sub_agent_id`, `:task_name`, `:tool_call_id`, and `:display_text` (the `task` call's label) when the call has one |
  | HITL action-request map (no `:type`) | `Sagents.Middleware.HumanInTheLoop` | Request approval for one or more sensitive tool calls | `[%{type: :approve | :reject | ...}]` per action request | `:action_requests`, `:review_configs` |
  | `:multiple_interrupts` | (none — wrapper) | Two or more parallel tool calls each emitted an interrupt in the same turn | A list of resume payloads (one per sub-interrupt), or the framework's "halt wins" demotion if any sub is `:halt` | `:interrupts` (list of sub-interrupt maps) |

  ### `:halt` specifics

  A `:halt` is structurally different from the other types: it does not
  pause for a response. The tool that emits it is declaring the workflow
  *over*. The framework does not invoke the LLM again, and the integrator
  surfaces the halt's `:message` to the user. When the user sends a new
  free-text message, `Sagents.AgentServer` demotes the interrupted tool
  result (preserving the halt's message in the demoted content) and
  transitions back to `:idle` so the new message proceeds as a fresh
  turn. See `Sagents.Middleware.Haltable` for the full semantics.

  ### "Halt wins" inside `:multiple_interrupts`

  If a `:multiple_interrupts` wrapper contains any `:halt` sub-interrupt,
  the surrounding UI and the cold-start restoration both treat the whole
  batch as a halt. Sibling `:ask_user_question` / HITL sub-interrupts are
  moot because the workflow is over.
  """
  alias Sagents.State
  alias Sagents.MiddlewareEntry

  @type config :: keyword()
  @type middleware_config :: any()
  @type middleware_result ::
          {:ok, State.t()} | {:interrupt, State.t(), any()} | {:error, term()}

  @doc """
  Initialize middleware with configuration options.

  Called once when the middleware is added to an agent. Returns configuration
  that will be passed to other callbacks.

  ## Convention

  - Input: `opts` as keyword list
  - Output: `config` as map for efficient runtime access

  Defaults to converting opts to a map if not implemented.

  ## Example

      def init(opts) do
        config = %{
          enabled: Keyword.get(opts, :enabled, true),
          max_retries: Keyword.get(opts, :max_retries, 3)
        }
        {:ok, config}
      end
  """
  @callback init(config) :: {:ok, middleware_config} | {:error, term()}

  @doc """
  Provide system prompt text for this middleware.

  Can return a single string or list of strings that will be joined.

  Defaults to empty string if not implemented.
  """
  @callback system_prompt(middleware_config) :: String.t() | [String.t()]

  @doc """
  Provide tools that this middleware adds to the agent.

  Usually `LangChain.Function`s. A `LangChain.NativeTool`, a tool the
  provider defines and runs, may be returned too, as
  `Sagents.Middleware.ToolSearch` does with the provider's search tool.

  Defaults to empty list if not implemented.
  """
  @callback tools(middleware_config) :: [LangChain.Function.t() | LangChain.NativeTool.t()]

  @doc """
  Process state before a run's first LLM call.

  Receives the current agent state and can modify messages, add context, or
  perform validation before the LLM is invoked.

  Runs once per `Sagents.Agent.execute/3`, not once per LLM call: a run that uses
  tools calls the LLM several times after this hook. `Sagents.Agent.resume/4`
  starts a new run, so it runs again there. When a run switches ability sets, it
  also runs for the middleware the new set adds. To act on every LLM call, use
  `c:callbacks/1`.

  Defaults to `{:ok, state}` if not implemented.

  ## Parameters

  - `state` - The current `Sagents.State` struct
  - `config` - The middleware configuration from `init/1`

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Failure, halts execution
  """
  @callback before_model(State.t(), middleware_config) :: middleware_result()

  @doc """
  Process state after receiving LLM response.

  Receives the state after the LLM has responded and can modify the response,
  extract information, or update state.

  Runs once, when a run finishes: after the LLM's final response, and after any
  tools the run used. It is not called for a run that interrupts, pauses or
  fails. To act on every LLM call, use `c:callbacks/1`.

  Defaults to `{:ok, state}` if not implemented.

  ## Parameters

  - `state` - The current `Sagents.State` struct (with LLM response)
  - `config` - The middleware configuration from `init/1`

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:interrupt, state, interrupt_data}` - Pause execution for human intervention
  - `{:error, reason}` - Failure, halts execution
  """
  @callback after_model(State.t(), middleware_config) :: middleware_result()

  @doc """
  Transform an outbound message into its display representation before it is
  persisted or broadcast.

  This is the outbound mirror of `Sagents.MessagePreprocessor`. Where a
  preprocessor turns user input (a display chip, a mention) into something for
  the model, this callback turns a model-produced message into something for the
  UI. The most common use is **metadata annotation**: a middleware inspects the
  message and sets `metadata` on it so the UI renders it accordingly. It could
  also rewrite content (for example, an XML tag with a JSON body becoming a
  renderable structure).

  ## When it runs

  Runs per message at display-commit time, inside `AgentServer`, just before the
  message is handed to `DisplayMessagePersistence.save_message/3` and broadcast.
  It receives the message that is about to become a display message and returns
  the version to persist and broadcast. The message in agent state (what the LLM
  sees next turn) is left untouched.

  ## Metadata vs the LLM

  `LangChain.Message.metadata` is a local field and is not sent to the LLM, so
  annotating a message with metadata is safe: it never changes what the model
  sees. Note that for annotated metadata to reach the persisted display record,
  the `DisplayMessagePersistence` implementation must carry `message.metadata`
  onto the record it stores; live subscribers receive it via the broadcast
  message regardless.

  ## Streaming caveat

  Because this fires when a message is complete, a middleware that **rewrites
  content** while the integrator streams responses will cause the streamed text
  to be replaced once complete. Metadata annotation does not have this problem.

  Because divergence between what the user sees and what the model sees is
  possible when content is rewritten, keeping it intentional is the developer's
  responsibility.

  All of an agent's middleware run in order, each receiving the previous one's
  output, so transforms compose.

  ## Parameters

  - `message` - The `LangChain.Message` about to become a display message.
  - `config` - This middleware's configuration.

  ## Returns

  - `{:ok, message}` - The (possibly transformed) message to persist/broadcast.
  - `{:error, reason}` - Failure; the untransformed message is used and the error logged.

  Defaults to returning the message unchanged if not implemented.
  """
  @callback transform_display_message(LangChain.Message.t(), middleware_config) ::
              {:ok, LangChain.Message.t()} | {:error, term()}

  @doc """
  Handle messages sent to this middleware.

  Messages are routed to a specific middleware by ID through the AgentServer's
  middleware registry. Any process can send a targeted message to a middleware
  using `AgentServer.notify_middleware/3`.

  This enables two primary patterns:

  ### 1. External notifications

  LiveViews, controllers, or other processes can send context updates to a
  running middleware. The middleware updates state metadata, which `before_model/2`
  reads on the next run.

      # In a LiveView — user switched to editing a different blog post
      AgentServer.notify_middleware(agent_id, MyApp.UserContext, {:post_changed, %{
        slug: "/blog/getting-started-with-elixir",
        title: "Getting Started with Elixir"
      }})

      # In the middleware
      def handle_message({:post_changed, post_info}, state, _config) do
        {:ok, State.put_metadata(state, "current_post", post_info)}
      end

  ### 2. Async task results

  Middleware that spawns background tasks sends results back to itself for
  state updates.

      def handle_message({:title_generated, title}, state, _config) do
        {:ok, State.put_metadata(state, "conversation_title", title)}
      end

  Defaults to `{:ok, state}` if not implemented.

  ## Parameters

  - `message` - The message payload (any term — typically a tagged tuple)
  - `state` - The current `Sagents.State` struct
  - `config` - The middleware configuration from `init/1`

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Failure (logged but does not halt agent execution)
  """
  @callback handle_message(message :: term(), State.t(), middleware_config) ::
              {:ok, State.t()}
              | {:error, term()}

  @doc """
  Handle a process message that the AgentServer does not handle itself.

  The AgentServer is a process, and a middleware can have messages delivered
  to it: by subscribing it to a `Phoenix.PubSub` topic, by setting a timer with
  `Process.send_after/3`, or by giving its pid to another process. Every
  message the server does not claim for itself is offered to the middleware
  through this callback. A middleware can then react to a broadcast when it
  arrives, instead of checking for a result on a timer.

  Subscribe in `c:on_server_start/2`, which runs in the AgentServer process:

      def on_server_start(state, _config) do
        Phoenix.PubSub.subscribe(MyApp.PubSub, "agent_jobs:\#{state.agent_id}")
        {:ok, state}
      end

      def handle_info({:job_finished, job_id, summary}, state, _config) do
        # A cast, so it is safe to call from inside the AgentServer.
        AgentServer.queue_message_from_tool(
          state.agent_id,
          Message.new_user!("Job \#{job_id} finished: \#{summary}"),
          display: :none
        )

        {:ok, state}
      end

  ## Which middleware are called

  There is no registration step and a message has no addressee. Defining the
  callback is the opt-in, and a middleware takes a message by having a clause
  that matches it. No catch-all clause is needed. The server offers the
  message to each middleware in the agent's middleware order:

  | The middleware | What happens |
  | --- | --- |
  | Does not define `handle_info/3` | Skipped |
  | Defines it, and no clause matches the message | Skipped |
  | Returns `{:ok, state}` | The next middleware receives that state |
  | Returns `{:error, reason}` | Logged as an error, the state is unchanged, and the next middleware is still offered the message |
  | Returns anything else, or raises | Not caught. The AgentServer exits, as it does for `c:handle_message/3` |

  When several middleware match one message, all of them run. A message that
  no middleware takes is logged at debug level and dropped.

  The state the last middleware returns becomes the server's state. A process
  message is not user activity, so it does not reset the inactivity timer.

  ## Limits

  - **Handlers run in the AgentServer process.** Return quickly. Do not call
    an `AgentServer` function that is a `GenServer.call` to the same agent,
    such as `add_message/3` or `get_state/1`: a process cannot call itself.
    Casts such as `queue_message_from_tool/3` and `publish_event_from/2` are
    safe.
  - **State returned during a run does not last.** A run executes in its own
    task on a copy of the state, and the state it finishes with replaces the
    server's. A change returned here while the agent is `:running` is gone
    when the run ends. Act through side effects, carry what you need in the
    message, or read a changing fact from its source in `c:before_model/2`.
    The same is true of `c:handle_message/3`.
  - **Subscribe from the server process.** `c:on_server_start/2`,
    `c:handle_message/3` and this callback run in the AgentServer. Tools,
    `c:before_model/2` and `c:after_model/2` run in the execution task, where
    `self()` is not the server and a subscription ends with the run.
  - **Subscribe to a topic once.** `Phoenix.PubSub` delivers a message once per
    subscription. If two middleware each subscribe the server to one topic,
    each of them is called twice for every broadcast.
  - **A subscription ends with the process.** `c:on_server_start/2` runs again
    when an agent restarts or moves to another node, so a subscription made
    there is made again. One made later is not, and a broadcast sent while no
    process was running is not delivered.
  - **Messages the server claims are never offered.** These are its own
    execution task's reply and `:DOWN`, the `:DOWN` of a subscriber it
    monitors, `{:EXIT, ...}`, `{:llm_deltas, _}`, `:inactivity_timeout`,
    `:shutdown_no_viewers`, presence diffs, and the
    `{:middleware_message, id, message}` envelope behind
    `AgentServer.notify_middleware/3`.
  - **Tasks and monitors a middleware starts report here.** The reply of a
    `Task.async/1` and the `:DOWN` of a `Process.monitor/1` started inside the
    server are offered like any other message. A task delivers both its reply
    and a `:DOWN` with reason `:normal`, so match on the reference you kept,
    or call `Process.demonitor(ref, [:flush])` once the reply arrives.
  - **Sub-agents are not covered.** Only the AgentServer offers messages. A
    middleware running inside a sub-agent is not called.

  ## Parameters

  - `message` - The process message (any term)
  - `state` - The current `Sagents.State` struct
  - `config` - The middleware configuration from `init/1`

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Failure (logged but does not halt agent execution)
  """
  @callback handle_info(message :: term(), State.t(), middleware_config) ::
              {:ok, State.t()}
              | {:error, term()}

  @doc """
  Provide the state schema module for this middleware.

  If the middleware needs to add fields to the agent state, it should
  return a module that defines those fields.

  Defaults to `nil` if not implemented.
  """
  @callback state_schema() :: module() | nil

  @doc """
  Called when the AgentServer starts or restarts.

  This allows middleware to perform initialization actions that require
  the AgentServer to be running, such as broadcasting initial state to
  subscribers (e.g., TODOs for UI display).

  It runs in the AgentServer process, so it is also the place to subscribe
  that process to a `Phoenix.PubSub` topic. `c:handle_info/3` receives the
  broadcasts.

  Receives the current state and middleware config.
  Returns `{:ok, state}` (state is not typically modified here but could be).

  Defaults to `{:ok, state}` if not implemented.

  ## Parameters

  - `state` - The current `Sagents.State` struct
  - `config` - The middleware configuration from `init/1`

  ## Returns

  - `{:ok, state}` - Success (state typically unchanged)
  - `{:error, reason}` - Failure (logged but does not halt agent)

  ## Example

      def on_server_start(state, _config) do
        # Broadcast initial todos when AgentServer starts
        broadcast_todos(state.agent_id, state.todos)
        {:ok, state}
      end
  """
  @callback on_server_start(State.t(), middleware_config) :: {:ok, State.t()} | {:error, term()}

  @doc """
  Provide LangChain callback handlers for this middleware.

  Receives the middleware configuration from `init/1` and returns a callback
  handler map compatible with `LangChain.Chains.LLMChain.add_callback/2`.
  This allows middleware to observe LLM events such as token usage, tool
  execution, and message processing.

  When multiple middleware declare callbacks, all handlers are collected and
  fire in fan-out fashion (every matching handler from every middleware fires).

  Defaults to empty map (`%{}`) if not implemented. Return `%{}` for no callbacks.

  ## Parameters

  - `config` - The middleware configuration from `init/1`

  ## Returns

  - A map of callback keys to handler functions

  ## Available Callback Keys

  These are the LangChain-native keys supported by `LLMChain`. Use only these
  keys in your callback map (see `LangChain.Chains.ChainCallbacks` for full
  type signatures):

  **Model-level callbacks:**
  - `:on_llm_new_delta` - Streaming token/delta received
  - `:on_llm_new_message` - Complete message from LLM
  - `:on_llm_ratelimit_info` - Rate limit headers from provider
  - `:on_llm_token_usage` - Token usage information
  - `:on_llm_response_headers` - Raw response headers

  **Chain-level callbacks:**
  - `:on_message_processed` - Message fully processed by chain
  - `:on_message_processing_error` - Error processing a message
  - `:on_error_message_created` - Error message created
  - `:on_tool_call_identified` - Tool call detected during streaming
  - `:on_tool_execution_started` - Tool begins executing
  - `:on_tool_execution_completed` - Tool finished successfully
  - `:on_tool_execution_failed` - Tool execution errored
  - `:on_tool_response_created` - Tool response message created
  - `:on_retries_exceeded` - Max retries exhausted

  ## Example

      def callbacks(_config) do
        %{
          on_llm_token_usage: fn _chain, usage ->
            Logger.info("Token usage: \#{inspect(usage)}")
          end,
          on_message_processed: fn _chain, message ->
            Logger.info("Message: \#{inspect(message)}")
          end
        }
      end
  """
  @callback callbacks(middleware_config) :: map()

  @doc """
  Handle a resume after an interrupt.

  Called by `Sagents.Agent.resume/3` to give each middleware a chance to claim and handle
  an interrupt. The middleware should pattern-match on `state.interrupt_data` to
  decide whether the interrupt belongs to it.

  ## Return Values

  - `{:cont, state}` - "Not mine, pass to next middleware." Default when not implemented.
  - `{:ok, updated_state}` - "Handled. State is ready for re-execution." Halts the chain.
  - `{:interrupt, state, new_interrupt_data}` - "Handled, but needs another round." Halts the chain.
  - `{:error, reason}` - "Handled, but invalid." Halts the chain.

  ## Parameters

  - `agent` - The `Sagents.Agent` struct
  - `state` - The current `Sagents.State` struct (with interrupt_data set)
  - `resume_data` - The data provided by the caller to resume execution (polymorphic)
  - `config` - The middleware configuration from `init/1`
  - `opts` - Options from `Sagents.Agent.resume/3` (includes `:callbacks` for LLMChain event handlers)
  """
  @callback handle_resume(
              Sagents.Agent.t(),
              State.t(),
              resume_data :: term(),
              middleware_config(),
              opts :: keyword()
            ) ::
              {:ok, State.t()}
              | {:cont, State.t()}
              | {:interrupt, State.t(), interrupt_data :: map()}
              | {:error, term()}

  @doc """
  Return `true` if this middleware can resume an interrupted tool call from
  the given `interrupt_data` after a process restart (no in-memory context
  required), or `false` otherwise.

  Called at state-load time for every `LangChain.Message.ToolResult` with
  `is_interrupt: true`. The framework asks each middleware in the agent's
  middleware list; if no middleware says `true`, the interrupt is converted
  to an error result and the LLM is told the prior call could not be resumed.

  Default: `false` (every middleware must opt in).

  Recommended pattern — pattern-match on the middleware's own `:type` value
  in `interrupt_data` and return `true` only for that type:

      def restorable_interrupt?(%{type: :ask_user_question}), do: true
      def restorable_interrupt?(_), do: false

  See the "Restorable interrupts" section in the module documentation for
  the full guidance, including the data-only restriction and schema
  evolution caveats.
  """
  @callback restorable_interrupt?(interrupt_data :: map()) :: boolean()

  @doc """
  Optional. Returns a debugger-friendly representation of this middleware's
  runtime config, suitable for rendering in the live debugger's Middleware
  tab.

  Use this when your config holds large structures (compiled agents, caches,
  big maps) that would dominate the inspect output and slow down the debugger
  UI. Keep the result small — this is for human reading.

  Return either a map (rendered as a key/value config table) or a string
  (rendered verbatim in a code block). If not implemented, the debugger falls
  back to inspecting the raw config map with bounded limits.
  """
  @callback debug_summary(middleware_config()) :: map() | String.t()

  @doc """
  Optional. Declares this middleware's tools as one provider tool search
  namespace, used when the agent's stack includes
  `Sagents.Middleware.ToolSearch`.

  Return `nil` (the default) to keep the tools always visible, or a keyword
  list:

  - `:namespace` - the namespace name, matching `^[a-z][a-z0-9_]{0,63}$`
    (required)
  - `:description` - what the namespace is for, shown to the model before
    any of its tools load (required)

  Each `LangChain.Function` the middleware returns from `tools/1` is then
  deferred and placed in the namespace. Options a function sets itself win, so
  a middleware can keep one tool visible with `defer_loading: false` or split
  its tools across namespaces.

      @impl true
      def tool_search(_config) do
        [
          namespace: "devices",
          description: "Find, inspect, and restart the managed devices at a site."
        ]
      end

  The middleware's `system_prompt/1` fragment is sent as it is with or without
  a namespace, and it cannot change when the namespace loads, because that
  would change the cached prompt. Write it for tools the model has not loaded
  yet, for example to say when the namespace is worth loading, or return no
  fragment.

  Without `Sagents.Middleware.ToolSearch` in the stack, this callback is not
  called.
  """
  @callback tool_search(middleware_config()) :: keyword() | nil

  @optional_callbacks [
    init: 1,
    system_prompt: 1,
    tools: 1,
    before_model: 2,
    after_model: 2,
    transform_display_message: 2,
    handle_message: 3,
    handle_info: 3,
    state_schema: 0,
    on_server_start: 2,
    callbacks: 1,
    handle_resume: 5,
    restorable_interrupt?: 1,
    debug_summary: 1,
    tool_search: 1
  ]

  @doc """
  Normalize middleware specification to {module, config} tuple.

  Accepts:
  - Module atom: `MyMiddleware` -> `{MyMiddleware, []}`
  - Tuple with keyword list: `{MyMiddleware, [key: value]}` -> `{MyMiddleware, [key: value]}`
  """
  def normalize(middleware) when is_atom(middleware) do
    {middleware, []}
  end

  def normalize({module, opts}) when is_atom(module) and is_list(opts) do
    {module, opts}
  end

  def normalize({module, opts}) when is_atom(module) and is_map(opts) do
    # Convert map to keyword list for consistency
    {module, Map.to_list(opts)}
  end

  def normalize(middleware) do
    raise ArgumentError,
          "Invalid middleware specification: #{inspect(middleware)}. " <>
            "Expected module or {module, opts} tuple with keyword list options."
  end

  @doc """
  Initialize a middleware module with its configuration.
  Returns a MiddlewareEntry struct.

  ## Configuration Convention

  - Input `opts` should be a keyword list
  - Returned `config` should be a map for efficient runtime access
  """
  def init_middleware(middleware) do
    {module, opts} = normalize(middleware)

    config =
      try do
        case module.init(opts) do
          {:ok, config} when is_map(config) ->
            config

          {:ok, config} when is_list(config) ->
            # Convert keyword list to map for consistency
            Map.new(config)

          {:error, reason} ->
            raise "Failed to initialize #{module}: #{inspect(reason)}"
        end
      rescue
        UndefinedFunctionError ->
          # If no init/1, convert opts to map
          Map.new(opts)
      end

    # Determine middleware ID (use custom :id from config, or default to module name)
    middleware_id = Map.get(config, :id, module)

    %MiddlewareEntry{
      id: middleware_id,
      module: module,
      config: config
    }
  end

  @doc """
  Get system prompt from middleware.
  """
  def get_system_prompt(%MiddlewareEntry{module: module, config: config}) do
    try do
      case module.system_prompt(config) do
        prompts when is_list(prompts) -> Enum.join(prompts, "\n\n")
        prompt when is_binary(prompt) -> prompt
      end
    rescue
      UndefinedFunctionError -> ""
    end
  end

  @doc """
  Get tools from middleware.

  When the entry is a tool search namespace (`MiddlewareEntry.tool_search`),
  each `LangChain.Function` comes back deferred and in that namespace. See
  `Sagents.ToolSearch.stamp/2`.
  """
  def get_tools(%MiddlewareEntry{module: module, config: config} = entry) do
    # Don't use function_exported? as it can return false positives
    # in test environments due to code reloading issues
    tools =
      try do
        module.tools(config)
      rescue
        UndefinedFunctionError -> []
      end

    Sagents.ToolSearch.stamp(tools, entry.tool_search)
  end

  @doc """
  Get a middleware's tool search declaration from its `tool_search/1`
  callback, or `nil` when it does not implement one.

  Returns what the callback returned, unchecked; `Sagents.Agent.new/2`
  validates it and reports a declaration that is not a keyword list.
  """
  @spec get_tool_search(MiddlewareEntry.t()) :: term()
  def get_tool_search(%MiddlewareEntry{module: module, config: config}) do
    try do
      module.tool_search(config)
    rescue
      UndefinedFunctionError -> nil
    end
  end

  @doc """
  Get LLM callback handlers from middleware.

  Returns the callback handler map from the middleware's `callbacks/1` callback,
  or `nil` if the callback is not implemented.
  """
  def get_callbacks(%MiddlewareEntry{module: module, config: config}) do
    try do
      module.callbacks(config)
    rescue
      UndefinedFunctionError -> nil
    end
  end

  @doc """
  Collect callback handler maps from all middleware.

  Calls `get_callbacks/1` on each middleware entry and filters out nils.
  Returns a list of callback handler maps suitable for passing
  to `LLMChain.add_callback/2`.
  """
  @spec collect_callbacks([MiddlewareEntry.t()]) :: [map()]
  def collect_callbacks(middleware) when is_list(middleware) do
    middleware
    |> Enum.map(&get_callbacks/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  The `custom_context` for a chain a middleware runs on its own, outside the
  agent's chain, such as the title chain of `Sagents.Middleware.ConversationTitle`
  or the summary chain of `Sagents.Middleware.Summarization`.

  It carries the same identity keys as the agent's chain, taken from the state:

  - `:agent_id` - the agent the state belongs to. Within a sub-agent this is
    the sub-agent's own id.
  - `:conversation_id` - the conversation, or `nil` when the agent has none.
    LangChain's OpenTelemetry layer reads it for `gen_ai.conversation.id`.
  - `:user_request_seq` - the user request the work belongs to (`0` outside
    `Sagents.AgentServer`).

  A callback registered on the side chain reads them from `chain.custom_context`
  the same way it would on the agent's chain, so token usage and spans are
  attributed to the conversation and user request that caused them.

  `extra` holds any other entries for the chain's `custom_context`. The
  identity keys win over the same keys in `extra`, so a caller cannot
  attribute a call to another agent or request by accident.

  ## Example

      summarizer =
        SummarizeConversationChain.new!(%{
          llm: model,
          callbacks: config.callbacks,
          custom_context: Sagents.Middleware.side_chain_context(state)
        })
  """
  @spec side_chain_context(State.t(), map()) :: map()
  def side_chain_context(%State{} = state, extra \\ %{}) when is_map(extra) do
    Map.merge(extra, %{
      agent_id: state.agent_id,
      conversation_id: state.conversation_id,
      user_request_seq: state.user_request_seq
    })
  end

  @doc """
  Apply before_model hook from middleware.

  ## Parameters

  - `state` - The current agent state
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Error from middleware
  """
  @spec apply_before_model(State.t(), Sagents.MiddlewareEntry.t()) ::
          middleware_result()
  def apply_before_model(state, %MiddlewareEntry{module: module, config: config}) do
    try do
      module.before_model(state, config)
    rescue
      UndefinedFunctionError -> {:ok, state}
    end
  end

  @doc """
  Apply after_model hook from middleware.

  ## Parameters

  - `state` - The current agent state (with LLM response)
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Error from middleware
  """
  @spec apply_after_model(State.t(), Sagents.MiddlewareEntry.t()) ::
          middleware_result()
  def apply_after_model(state, %MiddlewareEntry{module: module, config: config}) do
    try do
      module.after_model(state, config)
    rescue
      UndefinedFunctionError -> {:ok, state}
    end
  end

  @doc """
  Apply the transform_display_message callback from middleware.

  Returns the (possibly transformed) message. Middleware that doesn't implement
  the callback, returns an unexpected shape, or raises `UndefinedFunctionError`
  passes the message through unchanged.

  ## Parameters

  - `message` - The `LangChain.Message` about to become a display message
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:ok, message}` - The message to persist/broadcast
  - `{:error, reason}` - Middleware returned an error (caller decides handling)
  """
  @spec apply_transform_display_message(LangChain.Message.t(), Sagents.MiddlewareEntry.t()) ::
          {:ok, LangChain.Message.t()} | {:error, term()}
  def apply_transform_display_message(message, %MiddlewareEntry{module: module, config: config}) do
    try do
      case module.transform_display_message(message, config) do
        {:ok, %LangChain.Message{} = transformed} -> {:ok, transformed}
        {:error, reason} -> {:error, reason}
        _other -> {:ok, message}
      end
    rescue
      UndefinedFunctionError -> {:ok, message}
    end
  end

  @doc """
  Apply handle_message callback from middleware.

  ## Parameters

  - `message` - The message payload to handle
  - `state` - The current agent state
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Error from middleware
  """
  @spec apply_handle_message(term(), State.t(), Sagents.MiddlewareEntry.t()) ::
          {:ok, State.t()} | {:error, term()}
  def apply_handle_message(message, state, %MiddlewareEntry{module: module, config: config}) do
    try do
      module.handle_message(message, state, config)
    rescue
      UndefinedFunctionError -> {:ok, state}
    end
  end

  @doc """
  Offer a process message to a middleware's handle_info callback.

  A middleware takes a message by having a `handle_info/3` clause that matches
  it. This returns `:skip` when the middleware does not take the message:
  either it does not implement the callback, or no clause of the callback
  matches. An error raised by other code inside a matching clause is not a
  skip and is raised again.

  ## Parameters

  - `message` - The process message to offer
  - `state` - The current agent state
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:ok, updated_state}` - Success with potentially modified state
  - `{:error, reason}` - Error from middleware
  - `:skip` - The middleware does not take this message
  """
  @spec apply_handle_info(term(), State.t(), Sagents.MiddlewareEntry.t()) ::
          {:ok, State.t()} | {:error, term()} | :skip
  def apply_handle_info(message, state, %MiddlewareEntry{module: module, config: config}) do
    # Every message the AgentServer does not claim is offered to every
    # middleware, and most middleware do not implement this callback. Calling
    # a function a module does not export goes through the VM's error handler
    # and raises, which costs microseconds per middleware per message. The
    # export check is a table lookup. `init_middleware/1` has already called
    # into the module, so it is loaded and the check cannot miss it.
    if Code.ensure_loaded?(module) and function_exported?(module, :handle_info, 3) do
      try do
        module.handle_info(message, state, config)
      rescue
        error in FunctionClauseError ->
          case error do
            %{module: ^module, function: :handle_info, arity: 3} -> :skip
            _other -> reraise error, __STACKTRACE__
          end
      end
    else
      :skip
    end
  end

  @doc """
  Apply on_server_start callback from middleware.

  Called when the AgentServer starts to allow middleware to perform
  initialization actions like broadcasting initial state.

  ## Parameters

  - `state` - The current agent state
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:ok, state}` - Success (state typically unchanged)
  - `{:error, reason}` - Error from middleware
  """
  @spec apply_on_server_start(State.t(), Sagents.MiddlewareEntry.t()) ::
          {:ok, State.t()} | {:error, term()}
  def apply_on_server_start(state, %MiddlewareEntry{module: module, config: config}) do
    try do
      module.on_server_start(state, config)
    rescue
      UndefinedFunctionError -> {:ok, state}
    end
  end

  @doc """
  Apply handle_resume callback from middleware.

  Returns `{:cont, state}` if the middleware does not implement the callback,
  allowing the next middleware in the stack to try.

  ## Parameters

  - `agent` - The Agent struct
  - `state` - The current agent state (with interrupt_data)
  - `resume_data` - The polymorphic resume data from the caller
  - `entry` - MiddlewareEntry struct with module and config

  ## Returns

  - `{:cont, state}` - Middleware does not handle this interrupt
  - `{:ok, updated_state}` - Interrupt handled, state ready for re-execution
  - `{:interrupt, state, new_interrupt_data}` - Handled but needs another round
  - `{:error, reason}` - Handled but invalid
  """
  @spec apply_handle_resume(
          Sagents.Agent.t(),
          State.t(),
          term(),
          Sagents.MiddlewareEntry.t(),
          keyword()
        ) ::
          {:ok, State.t()}
          | {:cont, State.t()}
          | {:interrupt, State.t(), map()}
          | {:error, term()}
  def apply_handle_resume(
        agent,
        state,
        resume_data,
        %MiddlewareEntry{
          module: module,
          config: config
        },
        opts \\ []
      ) do
    try do
      module.handle_resume(agent, state, resume_data, config, opts)
    rescue
      UndefinedFunctionError -> {:cont, state}
    end
  end

  @doc """
  Ask a middleware whether it can resume the given `interrupt_data` from a
  cold start. Returns `false` if the callback isn't implemented, returns
  `false` if the callback raises (a buggy middleware must not crash the load
  path), and otherwise returns the callback's boolean result.

  ## Parameters

  - `entry` - MiddlewareEntry struct with module and config
  - `interrupt_data` - The decoded interrupt data map from the tool result
  """
  @spec apply_restorable_interrupt?(Sagents.MiddlewareEntry.t(), map()) :: boolean()
  def apply_restorable_interrupt?(%MiddlewareEntry{module: module}, interrupt_data)
      when is_map(interrupt_data) do
    try do
      module.restorable_interrupt?(interrupt_data) == true
    rescue
      UndefinedFunctionError -> false
      _other -> false
    catch
      _kind, _other -> false
    end
  end

  def apply_restorable_interrupt?(_entry, _interrupt_data), do: false
end
