defmodule Sagents.Middleware.SubAgent do
  @moduledoc """
  Middleware for delegating tasks to specialized SubAgents.

  Provides a `task` tool that allows the main agent to delegate complex,
  multi-step work to specialized SubAgents. SubAgents run in isolated
  contexts with their own conversation history, providing token efficiency
  and clean separation of concerns.

  ## Features

  - **Dynamic SubAgents**: Create SubAgents from configuration at runtime
  - **Pre-compiled SubAgents**: Use pre-built Agent instances
  - **HITL Propagation**: SubAgent interrupts automatically propagate to parent
  - **Token Efficiency**: Parent only sees final result, not SubAgent's internal work
  - **Process Isolation**: SubAgents run as supervised processes

  ## Configuration Options

  The middleware accepts these options:

    * `:subagents` - List of `SubAgent.Config` or `SubAgent.Compiled` configurations
      for pre-defined subagents. Defaults to `[]`.

    * `:model` - The chat model for dynamic subagents. Required.

    * `:middleware` - Additional middleware to add to subagents. Defaults to `[]`.

    * `:block_middleware` - List of middleware modules to exclude from general-purpose
      subagent inheritance. Defaults to `[]`. See "Middleware Filtering" below.

    * `:include_task_list` - Whether to render the `## Available Tasks` section
      (one bullet per configured sub-agent plus `general-purpose`) into the
      middleware's system prompt. Defaults to `true`.

      Set to `false` when the integrating application supplies the task menu
      another way. For example, a `/commands` flow that injects only the
      relevant task entry on demand to keep the base context lean and reduce
      the chance of the model picking the wrong task. The `task` tool's
      `task_name` enum still constrains valid values regardless.

    * `:general_purpose_modes` - Whether the `task` tool offers a `mode`
      argument for the general-purpose sub-agent when the parent has a
      `Sagents.Middleware.AbilitySetSwitcher`. Defaults to `true`. See
      "Ability sets" below.

  ## Configuration Example

      middleware = [
        {SubAgent, [
          model: model,
          subagents: [
            SubAgent.Config.new!(%{
              name: "researcher",
              description: "Research topics using internet search",
              system_prompt: "You are an expert researcher...",
              tools: [internet_search_tool]
            }),
            SubAgent.Compiled.new!(%{
              name: "coder",
              description: "Write code for specific tasks",
              agent: pre_built_coder_agent
            })
          ],
          block_middleware: [ConversationTitle, Summarization]
        ]}
      ]

  ## Middleware Filtering

  When a general-purpose subagent is created, it inherits the parent agent's middleware
  stack with certain exclusions:

  1. **SubAgent middleware is ALWAYS excluded** - This prevents recursive subagent
     nesting which could lead to resource exhaustion. You cannot override this.

  2. **AskUserQuestion middleware is excluded** - A subagent has no user to ask.
     Its `:ask_user_question` interrupt is raised from inside a tool body, so it
     returns to the parent wrapped as `:subagent_hitl` with the question buried
     where the question-rendering path does not look. The task-subagent system
     prompt already states "You cannot ask the user questions. There is no user
     in this conversation.", so inheriting the `ask_user` tool handed the
     subagent a capability the prompt then had to police.

  3. **History middleware is excluded** - The tools of `Sagents.Middleware.History`
     run sub-agents of their own, so inheriting them would nest sub-agents. The
     parent can look something up and pass what it found in the `instructions`.

  4. **Blocked middleware is excluded** - Any modules listed in `:block_middleware`
     are filtered out before passing to the subagent.

  5. **One ability set is inherited** - When the parent uses
     `Sagents.Middleware.AbilitySetSwitcher`, the subagent inherits the rails
     plus the members of one set, as ordinary middleware: the set active when
     it starts, or the set named by `mode`. The switcher and the members of
     other sets are left out, so the subagent works in that mode for its whole
     task and cannot switch. See "Ability sets" below.

  Exclusions apply to *inheritance* only. A pre-configured subagent that names
  one of these in its own `:middleware` list still receives it.

  ### Example: Blocking Unnecessary Middleware

  Some middleware is inappropriate for short-lived subagents:

      {SubAgent, [
        model: model,
        subagents: [],

        # These middleware modules won't be inherited by general-purpose subagents
        block_middleware: [
          Sagents.Middleware.ConversationTitle,  # Subagents don't need titles
          Sagents.Middleware.Summarization       # Short tasks don't need summarization
        ]
      ]}

  ### Pre-configured Subagents

  The `:block_middleware` option only affects **general-purpose** subagents created
  dynamically via the `task` tool. Pre-configured subagents (defined in `:subagents`)
  use their own explicitly defined middleware and are NOT affected by this option.

      {SubAgent, [
        subagents: [
          # This subagent defines its own middleware - block_middleware doesn't apply
          SubAgent.Config.new!(%{
            name: "researcher",
            middleware: [ConversationTitle]  # Explicitly included
          })
        ],
        block_middleware: [ConversationTitle]  # Only affects general-purpose
      ]}

  ## Ability sets

  When the parent has a `Sagents.Middleware.AbilitySetSwitcher`, the `task`
  tool takes an optional `mode` for the general-purpose sub-agent, an enum of
  every set the switcher declares. The sub-agent starts with that set's tools,
  prompt fragments and model hooks instead of the parent's current set's, and
  its final message comes back as the `task` result. The parent stays in its
  own set.

  It suits a self-contained piece of work that belongs to another mode: a
  parent in a packages mode that has built a package hands the deployment to
  a sub-agent in the deployments mode, instead of switching there and back
  with a rebuild and a prompt cache miss each way. The deployment's tool
  traffic stays in the sub-agent.

      task(task_name: "general-purpose", mode: "deployments",
           instructions: "Deploy package acme-1.2 to the staging group, then report the result.")

  Tools the parent gates with `interrupt_on` stay gated: the sub-agent
  inherits the parent's `HumanInTheLoop` with the rails, and a gated call in it
  interrupts the parent for approval.

  `mode` is an error for a pre-configured task, and for a set the switcher does
  not declare. Set `general_purpose_modes: false` to leave it out of the
  schema.

  ## Suppressing Debug Events

  A sub-agent's events are published on the **parent's** `:debug` channel, and
  they carry content: the initial messages, every inner LLM message live, and
  the whole inner chain on failure or cancellation. For a sub-agent that exists
  as a confidentiality boundary — it reads sensitive data and is meant to return
  only a narrow result — set `:suppress_debug_events` on its config:

      {SubAgent, [
        model: model,
        subagents: [
          SubAgent.Config.new!(%{
            name: "pii-extractor",
            description: "Extract structured fields from a sensitive document",
            tools: [extract_tool],
            suppress_debug_events: true
          })
        ]
      ]}

  Nothing about that sub-agent's run reaches the parent's `:debug` channel. The
  parent still receives the outcome as the `task` tool result; only the observer
  fan-out is silenced. Defaults to `false`, so existing consumers are unaffected.

  The setting is per sub-agent type and all-or-nothing. It does not apply to the
  **general-purpose** sub-agent, which is created dynamically rather than
  declared in `:subagents` and so has no config to carry the flag.

  ## Usage Example

      # Main agent decides to delegate work
      "I need to research renewable energy. I'll use the researcher SubAgent."
      → Calls: task("Research renewable energy impacts", "researcher")

      # SubAgent executes independently
      # If SubAgent hits HITL interrupt (e.g., internet_search needs approval):
      #   1. SubAgent pauses
      #   2. Interrupt propagates to parent
      #   3. User sees: "SubAgent 'researcher' needs approval for 'internet_search'"
      #   4. User approves
      #   5. Parent resumes, which resumes SubAgent
      #   6. SubAgent completes and returns result

  ## Architecture

      Main Agent
        │
        ├─ task("research task", "researcher")
        │   │
        │   └─ SubAgent (as SubAgentServer process)
        │       ├─ Fresh conversation
        │       ├─ Specialized tools
        │       ├─ LLM executes
        │       └─ Returns final message only
        │
        └─ Receives result, continues

  ## HITL Interrupt Flow

      1. SubAgent hits HITL interrupt
      2. SubAgentServer.execute() returns {:interrupt, interrupt_data}
      3. Task tool receives interrupt
      4. Task tool returns {:interrupt, enhanced_data} to parent
      5. Parent agent propagates to AgentServer
      6. User approves
      7. Parent agent resumes
      8. Task tool calls SubAgentServer.resume(decisions)
      9. SubAgent continues and completes

  ## Halts are propagated, not wrapped

  The flow above applies to interrupts that can be *resolved*: a HITL
  approval, a question. A `:halt` is different. It declares the workflow
  over, so there is nothing to approve and nothing to resume.

  When a sub-agent tool emits `%{type: :halt}` (or a `:multiple_interrupts`
  batch containing one, since "halt wins"), the halt is propagated to the parent
  **as a halt** rather than wrapped in `:subagent_hitl`, and the sub-agent
  process is stopped. This is what lets the parent's existing halt machinery
  apply: the loop terminates without another LLM call,
  `Sagents.Middleware.Haltable` claims the interrupt for cold-start restore,
  and `Sagents.AgentUtils.interrupt_session_changes/1` surfaces the halt's
  author-facing `:message`.

  The propagated halt keeps the emitting tool's `:source_tool` and gains a
  `:source_task` naming the sub-agent that ran it. It deliberately carries no
  `:sub_agent_id`, because a restorable interrupt must be pure data and the
  sub-agent process does not survive a reboot.
  """

  @behaviour Sagents.Middleware

  require Logger

  # Static descriptions for the `task` tool. The list of available task types
  # is rendered in the system prompt under "## Available Tasks", so the
  # description here only needs to point at it. When the list is suppressed
  # via `:include_task_list`, the description switches to a "wait to be
  # directed" instruction so the model doesn't try to guess at task types
  # whose descriptions it cannot see.
  @task_tool_description_with_list "Delegate a task to a specialized handler. " <>
                                     "See the `Available Tasks` section for the list of " <>
                                     "task types and what each one does. Choose the matching `task_name` and " <>
                                     "provide clear `instructions` describing what the handler should accomplish."

  @task_tool_description_without_list "Delegate a task to a specialized handler. " <>
                                        "Only invoke this tool when the user or another part of the conversation " <>
                                        "has explicitly directed you to a specific task type. Pass that task type " <>
                                        "as `task_name` and provide clear `instructions` describing what the " <>
                                        "handler should accomplish. Do not guess at task types on your own."

  alias Sagents.Modes.AgentExecution
  alias Sagents.State
  alias Sagents.SubAgent
  alias Sagents.SubAgentServer
  alias Sagents.SubAgentsDynamicSupervisor
  alias LangChain.Function
  alias LangChain.Message.ToolResult

  ## Middleware Callbacks

  # Deliberately does NOT implement `c:Sagents.Middleware.restorable_interrupt?/1`.
  # SubAgent interrupt_data references a sub-agent process that is gone with
  # the BEAM after a restart, so the only safe behaviour on cold load is to
  # demote to an error result. The default `false` from the helper achieves
  # exactly that.

  @impl true
  def init(opts) do
    # Extract configuration
    subagents = Keyword.get(opts, :subagents, [])
    agent_id = Keyword.fetch!(opts, :agent_id)
    model = Keyword.fetch!(opts, :model)
    middleware = Keyword.get(opts, :middleware, [])
    block_middleware = Keyword.get(opts, :block_middleware, [])
    include_task_list = Keyword.get(opts, :include_task_list, true)

    modes =
      if Keyword.get(opts, :general_purpose_modes, true),
        do: Keyword.get(opts, :ability_set_modes, []),
        else: []

    # Validate block_middleware entries (warn about potential issues)
    validate_block_middleware(block_middleware, middleware)

    # Build agent lookup map from subagent configs
    # Returns {:ok, %{"researcher" => agent_struct, "coder" => agent_struct}}
    # This is just a MAP for looking up which Agent to use, NOT a process Registry
    case SubAgent.build_agent_map(subagents, model, middleware) do
      {:ok, agent_map} ->
        # Build descriptions map for tool schema
        descriptions = SubAgent.build_descriptions(subagents)

        # Collapse each config's mutually-exclusive until_tool / until_tool_success
        # into the internal {tool_name, require_success} representation, keyed by
        # task name. Tasks with neither set are omitted.
        until_tool_targets =
          subagents
          |> Enum.filter(&is_struct(&1, SubAgent.Config))
          |> Enum.flat_map(fn config ->
            case AgentExecution.collapse_until_tool(config.until_tool, config.until_tool_success) do
              {nil, _require_success} -> []
              {name, require_success} -> [{config.name, {name, require_success}}]
            end
          end)
          |> Map.new()

        # Names of the subagent types whose events must not reach the parent's
        # :debug channel. A set rather than a map because the setting is one
        # boolean per task name, and absence means "publish" — the default.
        # Named `_targets` like `until_tool_targets` above: the per-config field
        # is a boolean, this is the collapsed lookup keyed by task name.
        suppress_debug_targets =
          for cfg <- subagents,
              Map.get(cfg, :suppress_debug_events) == true,
              into: MapSet.new(),
              do: cfg.name

        # Build display_texts map: %{task_name => display_text}.
        # The `task` tool labels a call with the sub-agent's display_text when
        # the model gives no usable `title`.
        display_texts_map =
          for cfg <- subagents,
              text = Map.get(cfg, :display_text),
              is_binary(text) and text != "",
              into: %{},
              do: {cfg.name, text}

        # Build use_instructions map: %{task_name => use_instructions}.
        # Presence of any entry enables the `get_task_instructions` tool.
        use_instructions_map =
          for cfg <- subagents,
              text = Map.get(cfg, :use_instructions),
              is_binary(text) and text != "",
              into: %{},
              do: {cfg.name, text}

        # Add "general-purpose" entry for dynamic subagent creation
        # This special marker enables runtime tool inheritance
        agent_map_with_general = Map.put(agent_map, "general-purpose", :dynamic)

        descriptions_with_general =
          Map.put(
            descriptions,
            "general-purpose",
            general_purpose_description(modes)
          )

        config = %{
          agent_map: agent_map_with_general,
          descriptions: descriptions_with_general,
          agent_id: agent_id,
          model: model,
          block_middleware: block_middleware,
          until_tool_targets: until_tool_targets,
          suppress_debug_targets: suppress_debug_targets,
          display_texts_map: display_texts_map,
          use_instructions_map: use_instructions_map,
          include_task_list: include_task_list,
          modes: modes
        }

        {:ok, config}

      {:error, reason} ->
        {:error, "Failed to build subagent lookup map: #{reason}"}
    end
  end

  @impl true
  def system_prompt(config) do
    base = """
    ## SubAgent Delegation

    You have access to a `task` tool for delegating work to specialized SubAgents.

    **Use SubAgents when:**
    - Task is complex and multi-step
    - Task can be fully delegated in isolation
    - You only care about the final result
    - Heavy context/token usage would benefit from isolation
    - Instructed to use a specific task

    **Do NOT use SubAgents when:**
    - Task is trivial (single tool call)
    - You need to see intermediate reasoning
    - Task requires iterative back-and-forth

    SubAgents have their own conversation context and will work independently
    to complete the task. You will receive only their final result.

    Give every `task` call a `title`: a short phrase, starting with a verb, that
    tells the user what this SubAgent is doing, such as "Investigate device
    state". The user sees the title, not your instructions. When you start
    several SubAgents in one turn, give each one a title that tells them apart,
    such as "Investigate DESKTOP-01 state" and "Investigate DESKTOP-02 state".
    """

    base
    |> maybe_append_available_tasks(config)
    |> maybe_append_use_instructions_guidance(config)
  end

  defp maybe_append_available_tasks(prompt, config) do
    if include_task_list?(config) do
      descriptions = Map.get(config, :descriptions, %{})
      use_instructions_map = Map.get(config, :use_instructions_map, %{})

      case build_available_tasks_section(descriptions, use_instructions_map) do
        nil -> prompt
        section -> prompt <> "\n" <> section
      end
    else
      prompt
    end
  end

  # The flag defaults to `false` here (rather than `true` as in `init/1`) so
  # legacy callers passing a bare map or `nil` to `system_prompt/1` (e.g. the
  # `system_prompt(nil)` test) get the safe "render nothing" behaviour.
  defp include_task_list?(config) when is_map(config),
    do: Map.get(config, :include_task_list, false) == true

  defp include_task_list?(_other), do: false

  defp task_tool_description(config) do
    if include_task_list?(config) do
      @task_tool_description_with_list
    else
      @task_tool_description_without_list
    end
  end

  defp maybe_append_use_instructions_guidance(prompt, config) do
    # The guidance text references the `Available Tasks` list. When that list
    # is suppressed via `include_task_list: false`, skip the guidance too —
    # the integrating app (e.g. a `/commands` flow) is then responsible for
    # telling the model when to use `get_task_instructions`.
    if include_task_list?(config) and has_use_instructions?(config) do
      prompt <>
        """

        When a task in the `Available Tasks` list has a terse description, call
        `get_task_instructions(task_name: "...")` first to fetch its full
        usage guide, then invoke `task` with informed `instructions`. For
        trivial cases where the description is clear, skip the fetch and call
        `task` directly.
        """
    else
      prompt
    end
  end

  defp build_available_tasks_section(descriptions, _use_instructions_map)
       when map_size(descriptions) == 0,
       do: nil

  defp build_available_tasks_section(descriptions, use_instructions_map) do
    bullets =
      descriptions
      |> Enum.sort_by(fn {name, _desc} -> name end)
      |> Enum.map_join("\n", fn {name, desc} ->
        if Map.has_key?(use_instructions_map, name) do
          "- #{name}: #{desc} Call `get_task_instructions(\"#{name}\")` for the full usage guide before invoking."
        else
          "- #{name}: #{desc}"
        end
      end)

    "## Available Tasks\n\n" <> bullets <> "\n"
  end

  @impl true
  def tools(config) do
    if has_use_instructions?(config) do
      [build_task_tool(config), build_get_task_instructions_tool(config)]
    else
      [build_task_tool(config)]
    end
  end

  # The `task` tool labels its calls through `display_text_from_args`, so this
  # middleware adds no chain callbacks.
  @impl true
  def callbacks(_config), do: %{}

  @impl true
  def debug_summary(config) do
    subagents =
      Enum.map(config.agent_map, fn
        {name, :dynamic} -> "#{name} (general-purpose, dynamic tool inheritance)"
        {name, _agent_struct} -> name
      end)

    %{
      subagents: subagents,
      descriptions: config.descriptions,
      block_middleware: config.block_middleware,
      until_tool_targets: Map.get(config, :until_tool_targets, %{}),
      # Named here because "my sub-agent publishes no debug events" is a real
      # question an operator asks of this middleware's configuration.
      suppress_debug_targets:
        config |> Map.get(:suppress_debug_targets, MapSet.new()) |> Enum.sort(),
      has_use_instructions: not Enum.empty?(Map.get(config, :use_instructions_map, %{}))
    }
  end

  defp has_use_instructions?(config) when is_map(config) do
    config
    |> Map.get(:use_instructions_map, %{})
    |> map_size()
    |> Kernel.>(0)
  end

  defp has_use_instructions?(_other), do: false

  ## Private Functions - Tool Building

  defp general_purpose_description([]) do
    "General-purpose subagent for complex, multi-step tasks. " <>
      "Inherits all tools and middleware from parent agent. " <>
      "Use when you need to delegate independent work that can run in isolation."
  end

  defp general_purpose_description(_modes) do
    "General-purpose subagent for complex, multi-step tasks. " <>
      "Starts with your current mode's tools, or with another mode's tools when you pass `mode`, " <>
      "and cannot switch modes. Use it to delegate independent work that can run in isolation, " <>
      "including work that belongs to another mode, without switching yourself."
  end

  defp build_task_tool(config) do
    # Get list of available subagent names from the lookup map
    task_names = config.agent_map |> Map.keys()
    display_texts_map = Map.get(config, :display_texts_map, %{})

    Function.new!(%{
      name: "task",
      description: task_tool_description(config),
      display_text: "Running task",
      parameters_schema: %{
        type: "object",
        required: ["instructions", "task_name"],
        properties:
          %{
            "instructions" => %{
              type: "string",
              description:
                "Detailed instructions for what the SubAgent should accomplish. Be specific about the task, expected output, and any context needed."
            },
            "task_name" => %{
              type: "string",
              enum: task_names,
              description: "Which specialized task to perform"
            },
            "system_prompt" => %{
              type: "string",
              description:
                "Optional custom system prompt to define how the SubAgent should behave. " <>
                  "Only applicable for 'general-purpose' type. Defines role, capabilities, and constraints. " <>
                  "If omitted, a default general-purpose prompt will be used."
            },
            "title" => %{
              type: "string",
              description:
                "A short title for this work, shown to the user while it runs. 2 to 5 words, " <>
                  "starting with a verb and naming the subject, in sentence case with no ending " <>
                  "punctuation. Describe the work, not the tool or mode: \"Investigate device state\", " <>
                  "\"Review deployment failures\", \"Compare installer options\". Leave out IDs, " <>
                  "secrets and anything the user shouldn't see in the interface."
            }
          }
          |> put_mode_property(config)
      },
      # The call's label: the model's title, else the chosen sub-agent's
      # display_text, else "Running task".
      display_text_from_args: &task_display_text(&1, display_texts_map),
      function: fn args, context ->
        execute_task(args, context, config)
      end,
      # Allow multiple SubAgents to run in parallel
      async: true
    })
  end

  @title_max_length 60

  # The label for a `task` call: its sanitized `title` when that leaves any
  # text, otherwise the chosen sub-agent's configured display_text, otherwise
  # nil (the tool's static "Running task").
  @spec task_display_text(map(), %{String.t() => String.t()}) :: String.t() | nil
  defp task_display_text(args, display_texts_map) do
    case sanitize_title(Map.get(args, "title")) do
      nil -> Map.get(display_texts_map, Map.get(args, "task_name"))
      title -> title
    end
  end

  # The label of the `task` call that started a sub-agent, from the call's
  # arguments and the middleware config.
  defp task_label(args, config),
    do: task_display_text(args, Map.get(config, :display_texts_map, %{}))

  # A `:subagent_hitl` interrupt carries the `task` call's label as
  # `:display_text` so the parent's approval updates show it. A call with no
  # label has no key, and the updates use their generic text.
  defp put_label(interrupt, label) when is_binary(label),
    do: Map.put(interrupt, :display_text, label)

  defp put_label(interrupt, _label), do: interrupt

  # A title is a single-line UI label: whitespace runs (newlines included)
  # collapse to one space, and a long title is cut at the last word boundary
  # within the limit, or hard at the limit when it has no space there.
  @spec sanitize_title(any()) :: String.t() | nil
  defp sanitize_title(title) when is_binary(title) do
    case title |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> nil
      collapsed -> truncate_title(collapsed)
    end
  end

  defp sanitize_title(_title), do: nil

  defp truncate_title(title) do
    if String.length(title) <= @title_max_length do
      title
    else
      cut = String.slice(title, 0, @title_max_length)

      # When the character after the cut is a space, the cut already ends on a
      # word boundary.
      if String.at(title, @title_max_length) == " " do
        String.trim_trailing(cut)
      else
        case cut |> String.split(" ") |> Enum.drop(-1) do
          [] -> cut
          words -> words |> Enum.join(" ") |> String.trim_trailing()
        end
      end
    end
  end

  # A general-purpose sub-agent can start in any mode the parent's switcher
  # declares. Without modes the schema is unchanged.
  defp put_mode_property(properties, %{modes: modes, agent_map: agent_map})
       when modes != [] and is_map_key(agent_map, "general-purpose") do
    Map.put(properties, "mode", %{
      type: "string",
      enum: modes,
      description:
        "Only for 'general-purpose'. Start the SubAgent in this mode, with that mode's tools, " <>
          "instead of your current mode. Use it to hand off work that belongs to another mode " <>
          "without switching yourself."
    })
  end

  defp put_mode_property(properties, _config), do: properties

  defp build_get_task_instructions_tool(config) do
    use_instructions_map = Map.get(config, :use_instructions_map, %{})
    eligible = Map.keys(use_instructions_map)

    Function.new!(%{
      name: "get_task_instructions",
      description:
        "Fetch the full usage guide for a specific sub-agent before calling `task`. " <>
          "Use this to learn how to frame the `instructions` argument or what prerequisites the sub-agent expects.",
      display_text: "Reading task instructions",
      async: false,
      parameters_schema: %{
        type: "object",
        required: ["task_name"],
        properties: %{
          "task_name" => %{
            type: "string",
            enum: eligible,
            description: "Which tasks's usage guide to retrieve."
          }
        }
      },
      function: fn %{"task_name" => name}, _ctx ->
        case Map.fetch(use_instructions_map, name) do
          {:ok, txt} -> {:ok, txt}
          :error -> {:error, "no usage guide for tasks #{inspect(name)}"}
        end
      end
    })
  end

  ## Private Functions - Task Execution

  defp execute_task(args, context, config) do
    instructions = Map.fetch!(args, "instructions")
    task_name = Map.fetch!(args, "task_name")

    # Check if we're resuming an existing SubAgent
    case get_resume_context(context) do
      {:resume, sub_agent_id} ->
        # Resume existing SubAgent with decisions
        resume_subagent(sub_agent_id, context)

      :new ->
        # Start new SubAgent task (pass full args for system_prompt support)
        start_subagent(instructions, task_name, args, context, config)
    end
  end

  defp get_resume_context(context) do
    # Check if this is a resume operation
    # The context will contain resume info from Agent.resume
    case Map.get(context, :resume_info) do
      %{sub_agent_id: sub_agent_id} ->
        {:resume, sub_agent_id}

      _other ->
        :new
    end
  end

  @doc """
  Starts and executes a new SubAgent to delegate work.

  This function allows custom tools and middleware to spawn SubAgents for
  delegating complex, multi-step tasks, similar to how the built-in `task` tool
  works. The SubAgent runs as an isolated, supervised process with its own
  conversation context.

  ## Parameters

  - `instructions` - Detailed instructions for what the SubAgent should
    accomplish. Be specific about the task, expected output, and any context
    needed.

  - `task_name` - The name of the task to use. Must match a configured
    SubAgent name (from middleware init) or "general-purpose" for dynamic
    SubAgents.

  - `args` - Full arguments map containing:
    - `"instructions"` (required) - Same as instructions parameter
    - `"task_name"` (required) - Same as task_name parameter
    - `"system_prompt"` (optional) - Custom system prompt for general-purpose
      SubAgents
    - `"mode"` (optional) - For general-purpose SubAgents of a parent with an
      ability set switcher: the set the SubAgent starts in instead of the
      parent's current one
    - `"title"` (optional) - A short label for the work, shown to the user. It
      is a UI label only and is not passed to the SubAgent

  - `context` - Tool execution context map containing:
    - `:agent_id` - Parent agent ID
    - `:state` - Parent agent state
    - `:parent_middleware` - Parent middleware list (for general-purpose
      SubAgents)
    - `:resume_info` - Resume information if continuing interrupted SubAgent

  - `config` - The configuration map `init/1` returns. Build it once, in the
    `init/1` of the middleware that owns the calling tool; see the example. One
    key may be added to it for a call:
    - `:initial_messages` (optional) - List of `%LangChain.Message{}` structs
      to slot between the sub-agent's system messages and the user instruction.
      Use this to inject per-call reference content (e.g. a
      `<references>` synthetic preamble) as established context for
      the sub-agent's first turn. Empty list or omitted key means no
      augmentation. Supported on all task types: for Compiled subagents,
      these are appended *after* the registered `Compiled.initial_messages`.

  ## Raises

  - `ArgumentError` if `config[:initial_messages]` is supplied but is not a
    list of `%LangChain.Message{}` structs.

  ## Returns

  - `{:ok, text}` - SubAgent completed, `text` is its final message
  - `{:ok, text, %LangChain.Message.ToolResult{}}` - a SubAgent configured with
    `:until_tool` or `:until_tool_success` completed by calling that tool. The
    struct is the tool's result, and its `processed_content` holds the Elixir
    value the tool returned as the third element of `{:ok, text, value}`. Use it
    to get structured data out of a SubAgent
  - `{:interrupt, message, interrupt_data}` - SubAgent needs a human decision,
    or halted. Return it from the tool unchanged
  - `{:error, reason}` - Failed to start or execute SubAgent

  ## Example

  A middleware with a tool that runs a SubAgent and uses the structured result:

      defmodule MyApp.Middleware.Research do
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
              instructions: "Research the topic, then call submit_findings.",
              tools: [search_tool(), submit_tool()],
              until_tool_success: "submit_findings",
              # The complete list. Nothing is inherited from the parent.
              middleware: [{Sagents.Middleware.ProcessContext, propagators: [...]}]
            })

          # `:agent_id` and `:model` are added to every middleware's options.
          SubAgentMiddleware.init(
            agent_id: Keyword.fetch!(opts, :agent_id),
            model: Keyword.fetch!(opts, :model),
            subagents: [researcher]
          )
        end

        @impl true
        def tools(subagent_config) do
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
              function: &research(&1, &2, subagent_config)
            })
          ]
        end

        defp research(%{"topic" => topic}, context, subagent_config) do
          case SubAgentMiddleware.start_subagent(topic, "researcher", %{}, context, subagent_config) do
            {:ok, _text, %ToolResult{processed_content: findings}} ->
              {:ok, "Found \#{length(findings)} sources", findings}

            other ->
              other
          end
        end

        defp submit_tool do
          Function.new!(%{
            name: "submit_findings",
            # ...
            function: fn %{"findings" => findings}, _context ->
              {:ok, "Submitted", findings}
            end
          })
        end

        # ...
      end

  ## Notes

  - SubAgents run in isolated process contexts with their own conversation
    history
  - Parent only sees final result, not intermediate reasoning (token efficient)
  - The SubAgent's tools receive the parent's `context.scope` and
    `tool_context`
  - For "general-purpose" type, tools and middleware are inherited from parent.
    A configured SubAgent gets **only the middleware its config lists**. If its
    tools rely on process state carried by `Sagents.Middleware.ProcessContext`,
    such as a tenant or a trace, list that middleware in the config
  - The call blocks until the SubAgent finishes and **has no timeout** of its
    own. Set `:max_runs` in the config to limit the work. An `async: true` tool
    is also subject to the agent's `:async_tool_timeout`
  - Killing the calling process **does not stop the SubAgent**. It runs under
    the agent's own supervisor, and keeps calling the model until it finishes,
    or until the parent's run fails or is cancelled. Don't call this from a
    task that you may time out yourself
  - Cancelling the parent's run stops the SubAgent. The tool call that started
    it is reported as `:cancelled` under its own name
  - The SubAgent's token usage is recorded against the tool call in
    `context.tool_call_id`
  - After a human decision, the SubAgent's result goes straight to the parent
    agent. The rest of the calling tool's function does not run
  """
  @spec start_subagent(String.t(), String.t(), args :: map(), context :: map(), config :: map()) ::
          {:ok, String.t()}
          | {:ok, String.t(), term()}
          | {:interrupt, String.t(), map()}
          | {:error, String.t()}
  def start_subagent(instructions, task_name, args, context, config) do
    Logger.debug("Starting SubAgent: #{task_name}")

    per_call_initial = Map.get(config, :initial_messages, [])

    if not valid_initial_messages?(per_call_initial) do
      raise ArgumentError,
            "config[:initial_messages] must be a list of LangChain.Message structs, got: #{inspect(per_call_initial)}"
    end

    # Get agent from lookup map
    case Map.fetch(config.agent_map, task_name) do
      {:ok, :dynamic} ->
        # Handle "general-purpose" dynamic subagent with tool inheritance
        start_dynamic_subagent(instructions, args, context, config, per_call_initial)

      {:ok, agent_config} ->
        start_pre_configured_subagent(
          instructions,
          task_name,
          agent_config,
          args,
          context,
          config,
          per_call_initial
        )

      :error ->
        {:error, "Unknown task name: #{task_name}"}
    end
  end

  # A pre-configured subagent brings its own middleware, so a `mode` naming an
  # ability set does not apply to it.
  defp start_pre_configured_subagent(
         _instructions,
         _task_name,
         _agent_config,
         %{"mode" => _mode},
         _context,
         _config,
         _per_call_initial
       ),
       do: {:error, "mode applies only to the general-purpose task"}

  defp start_pre_configured_subagent(
         instructions,
         task_name,
         agent_config,
         args,
         context,
         config,
         per_call_initial
       ) do
    # Look up the collapsed until-tool target for this subagent type:
    # {tool_name, require_success}, or {nil, false} when not configured.
    until_tool_targets = Map.get(config, :until_tool_targets, %{})
    {until_tool, require_tool_success} = Map.get(until_tool_targets, task_name, {nil, false})

    # Does this subagent type publish its events on the parent's :debug
    # channel? Threaded here rather than read inside SubAgentServer because
    # the server receives only the built struct — the same reason
    # :until_tool is threaded through this call.
    suppress_debug_events =
      config
      |> Map.get(:suppress_debug_targets, MapSet.new())
      |> MapSet.member?(task_name)

    # Extract parent's tool_context, metadata, runtime, and scope so
    # SubAgent tools see the same context as parent tools. Agent.build_chain
    # stores the original tool_context map as an explicit :tool_context key
    # in custom_context, and scope under the canonical :scope key. Metadata
    # and runtime are nested in state and copied into the SubAgent's fresh
    # State.
    {parent_tool_context, parent_metadata, parent_runtime, parent_scope, parent_trace} =
      extract_parent_context(context)

    # Create SubAgent struct from pre-configured agent
    # Check if it's a Compiled struct (with initial_messages) or just an Agent
    subagent =
      case agent_config do
        %SubAgent.Compiled{} = compiled ->
          final_initial = (compiled.initial_messages || []) ++ per_call_initial

          SubAgent.new_from_compiled(
            parent_agent_id: config.agent_id,
            instructions: instructions,
            compiled_agent: compiled.agent,
            initial_messages: final_initial,
            until_tool: until_tool,
            require_tool_success: require_tool_success,
            suppress_debug_events: suppress_debug_events,
            parent_tool_context: parent_tool_context,
            parent_metadata: parent_metadata,
            parent_runtime: parent_runtime,
            scope: parent_scope,
            parent_trace: parent_trace,
            user_request_seq: Map.get(context, :user_request_seq, 0)
          )

        agent ->
          # Regular Agent struct from Config
          SubAgent.new_from_config(
            parent_agent_id: config.agent_id,
            instructions: instructions,
            agent_config: agent,
            initial_messages: per_call_initial,
            until_tool: until_tool,
            require_tool_success: require_tool_success,
            suppress_debug_events: suppress_debug_events,
            parent_tool_context: parent_tool_context,
            parent_metadata: parent_metadata,
            parent_runtime: parent_runtime,
            scope: parent_scope,
            parent_trace: parent_trace,
            user_request_seq: Map.get(context, :user_request_seq, 0)
          )
      end

    # Get supervisor for this parent agent
    # Uses existing Sagents.Registry for process lookup
    supervisor_name = SubAgentsDynamicSupervisor.get_name(config.agent_id)

    # Spawn SubAgentServer under supervision
    # SubAgentServer will register itself in Sagents.Registry
    tool_call_id = Map.get(context, :tool_call_id)

    child_spec = %{
      id: subagent.id,
      start: {SubAgentServer, :start_link, [[subagent: subagent, tool_call_id: tool_call_id]]},
      # Don't restart on crash
      restart: :temporary
    }

    try do
      case DynamicSupervisor.start_child(supervisor_name, child_spec) do
        {:ok, _pid} ->
          # Execute SubAgent synchronously (blocks until complete or interrupt)
          execute_subagent(subagent.id, task_name, task_label(args, config))

        # A duplicate subagent.id should be impossible by construction
        # (fresh UUID per spawn). Surface it as a distinct error so the
        # bug is loud instead of masquerading as a generic startup
        # failure or silently reusing an unrelated SubAgentServer.
        {:error, {:already_started, _pid}} ->
          {:error, "Duplicate SubAgent id #{inspect(subagent.id)} — refusing to start"}

        {:error, reason} ->
          {:error, "Failed to start task: #{inspect(reason)}"}
      end
    catch
      :exit, reason ->
        {:error, "Failed to start task: #{inspect(reason)}"}
    end
  end

  defp valid_initial_messages?(list) when is_list(list),
    do: Enum.all?(list, &is_struct(&1, LangChain.Message))

  defp valid_initial_messages?(_other), do: false

  ## Starting Dynamic SubAgent (general-purpose with tool inheritance)

  defp start_dynamic_subagent(instructions, args, context, config, per_call_initial) do
    Logger.debug("Starting dynamic general-purpose SubAgent")

    # Get optional custom system prompt, or use default
    system_prompt = Map.get(args, "system_prompt", default_general_purpose_prompt())

    with {:ok, parent_middleware, ability_set, ability_set_source} <-
           inherited_middleware(args, context),
         :ok <- validate_system_prompt(system_prompt) do
      # Filter middleware using block list from config
      filtered_middleware =
        SubAgent.subagent_middleware_stack(
          parent_middleware,
          [],
          block_middleware: Map.get(config, :block_middleware, [])
        )

      # Convert MiddlewareEntry structs back to raw middleware specs
      # parent_middleware contains initialized MiddlewareEntry structs, but Agent.new!
      # expects raw middleware specs (module or {module, opts} tuples)
      raw_middleware_specs = Sagents.MiddlewareEntry.to_raw_specs(filtered_middleware)

      # Build Agent struct with inherited middleware capabilities
      # Do NOT pass parent_tools - let filtered_middleware provide tools naturally
      # This ensures SubAgent "task" tool is not inherited after filtering out SubAgent middleware
      agent_config =
        Sagents.Agent.new!(
          %{
            model: config.model,
            base_system_prompt: system_prompt,
            middleware: raw_middleware_specs
          },
          replace_default_middleware: true,
          interrupt_on: nil
        )

      # Extract parent's tool_context, metadata, runtime, and scope for SubAgent
      # inheritance.
      {parent_tool_context, parent_metadata, parent_runtime, parent_scope, parent_trace} =
        extract_parent_context(context)

      # Create SubAgent struct with parent context
      subagent =
        SubAgent.new_from_config(
          parent_agent_id: config.agent_id,
          instructions: instructions,
          agent_config: agent_config,
          initial_messages: per_call_initial,
          parent_tool_context: parent_tool_context,
          parent_metadata: parent_metadata,
          parent_runtime: parent_runtime,
          scope: parent_scope,
          parent_trace: parent_trace,
          user_request_seq: Map.get(context, :user_request_seq, 0),
          ability_set: ability_set,
          ability_set_source: ability_set_source
        )

      # Get supervisor and start SubAgent (same as pre-configured)
      supervisor_name = SubAgentsDynamicSupervisor.get_name(config.agent_id)
      tool_call_id = Map.get(context, :tool_call_id)

      child_spec = %{
        id: subagent.id,
        start: {SubAgentServer, :start_link, [[subagent: subagent, tool_call_id: tool_call_id]]},
        restart: :temporary
      }

      try do
        case DynamicSupervisor.start_child(supervisor_name, child_spec) do
          {:ok, _pid} ->
            execute_subagent(subagent.id, "general-purpose", task_label(args, config))

          # See start_pre_configured_subagent/7 above — duplicate ids
          # are impossible by construction, so surface explicitly.
          {:error, {:already_started, _pid}} ->
            {:error, "Duplicate SubAgent id #{inspect(subagent.id)} — refusing to start"}

          {:error, reason} ->
            {:error, "Failed to start task: #{inspect(reason)}"}
        end
      catch
        :exit, reason ->
          {:error, "Failed to start task: #{inspect(reason)}"}
      end
    else
      {:error, {:mode, reason}} -> {:error, reason}
      {:error, reason} -> {:error, "Invalid system_prompt: #{reason}"}
    end
  end

  # The parent middleware a general-purpose sub-agent starts from, with the
  # ability set it comes from and how that set was chosen. Without a `mode` it
  # is the parent's current set (`:parent_middleware`, set by
  # Agent.build_chain). A `mode` names another set; its stack is precomputed in
  # the ability set index the chain context carries. Either way the switcher is
  # left out, so the sub-agent cannot switch.
  defp inherited_middleware(%{"mode" => mode}, %{
         ability_sets: %{config: config, effective: effective}
       }) do
    if is_binary(mode) and Map.has_key?(config.sets, mode),
      do:
        {:ok, Sagents.AbilitySets.inheritable_middleware(effective[mode].middleware), mode,
         :requested},
      else: {:error, {:mode, unknown_mode_message(mode, config)}}
  end

  defp inherited_middleware(%{"mode" => _mode}, _context),
    do: {:error, {:mode, "mode is unavailable: this agent has no modes."}}

  defp inherited_middleware(_args, %{ability_sets: %{active: active}} = context),
    do: {:ok, Map.get(context, :parent_middleware, []), active, :inherited}

  defp inherited_middleware(_args, context),
    do: {:ok, Map.get(context, :parent_middleware, []), nil, nil}

  defp unknown_mode_message(mode, config) do
    "Unknown mode #{inspect(mode)}. Available modes: " <>
      Enum.join(Sagents.Middleware.AbilitySetSwitcher.set_names(config), ", ") <> "."
  end

  # Extract parent's tool_context, state.metadata, state.runtime, and scope
  # from the runtime context.
  #
  # Agent.build_chain stores the original tool_context map as an explicit
  # :tool_context key in custom_context, and the parent's scope under the
  # canonical :scope key. We read both directly.
  # Metadata and runtime live nested inside context.state.
  #
  # Returns {tool_context_map, metadata_map, runtime_map, scope}.
  defp extract_parent_context(context) do
    parent_tool_context = Map.get(context, :tool_context, %{})
    parent_metadata = get_in(context, [:state, Access.key(:metadata)]) || %{}
    parent_runtime = get_in(context, [:state, Access.key(:runtime)]) || %{}
    parent_scope = Map.get(context, :scope)

    # Observability context the parent chain carries. Without this a sub-agent's
    # spans lose the tenant/user attributes and the conversation grouping that the
    # parent's spans have, which is precisely when a trace is hardest to read.
    parent_trace = %{
      otel_attributes: Map.get(context, :otel_attributes, %{}),
      conversation_id: Map.get(context, :conversation_id)
    }

    {parent_tool_context, parent_metadata, parent_runtime, parent_scope, parent_trace}
  end

  defp default_general_purpose_prompt() do
    """
    You are a general-purpose assistant SubAgent. You have access to tools. Focus on completing the specific task you've been given.
    Return a clear, concise result suitable for the parent agent to use.
    """
  end

  defp validate_system_prompt(system_prompt) when is_binary(system_prompt) do
    cond do
      String.length(system_prompt) == 0 ->
        {:error, "system_prompt cannot be empty"}

      String.length(system_prompt) > 10_000 ->
        {:error, "system_prompt too long (max 10,000 characters)"}

      contains_potential_injection?(system_prompt) ->
        {:error, "system_prompt contains potentially unsafe content"}

      true ->
        :ok
    end
  end

  defp validate_system_prompt(_other), do: {:error, "system_prompt must be a string"}

  # Validate block_middleware entries and log warnings for potential issues
  # Note: We only validate that entries are atoms and loaded modules.
  # We don't check if they're in the parent middleware stack because that
  # information isn't available at init time - the actual parent middleware
  # is passed via context when creating subagents at runtime.
  defp validate_block_middleware(block_list, _middleware) when is_list(block_list) do
    for module <- block_list do
      cond do
        not is_atom(module) ->
          Logger.warning(
            "[SubAgent] block_middleware entry #{inspect(module)} is not a module atom"
          )

        not Code.ensure_loaded?(module) ->
          Logger.warning("[SubAgent] block_middleware module #{inspect(module)} is not loaded")

        true ->
          :ok
      end
    end

    :ok
  end

  defp validate_block_middleware(block_list, _parent_middleware) do
    Logger.warning("[SubAgent] block_middleware must be a list, got: #{inspect(block_list)}")
    :ok
  end

  # Basic safety check for prompt injection patterns
  defp contains_potential_injection?(text) do
    # Check for common prompt injection patterns
    dangerous_patterns = [
      ~r/ignore\s+(all\s+)?previous\s+instructions/i,
      ~r/disregard\s+(all\s+)?previous\s+instructions/i,
      ~r/forget\s+(all\s+)?previous\s+instructions/i,
      ~r/new\s+instructions:/i,
      ~r/system\s*:\s*you\s+are\s+now/i
    ]

    Enum.any?(dangerous_patterns, fn pattern ->
      Regex.match?(pattern, text)
    end)
  end

  defp execute_subagent(sub_agent_id, task_name, label) do
    Logger.debug("Executing SubAgent: #{sub_agent_id}")

    case SubAgentServer.execute(sub_agent_id) do
      {:ok, final_result} ->
        Logger.debug("Task #{sub_agent_id} completed")
        SubAgentServer.stop(sub_agent_id)
        {:ok, final_result}

      {:ok, final_result, extra} ->
        # SubAgent completed with extra data (e.g., until_tool result). The run
        # is over either way, so the process is stopped exactly as it is for a
        # plain completion.
        Logger.debug("Task #{sub_agent_id} completed with extra data")
        SubAgentServer.stop(sub_agent_id)
        {:ok, final_result, extra}

      {:interrupt, interrupt_data} ->
        case find_halt(interrupt_data) do
          nil ->
            Logger.info("Task '#{task_name}' interrupted for HITL")

            # Return 3-tuple that LangChain.execute_tool_call recognizes
            # Keep alive — needs resume later
            {:interrupt, "'#{task_name}' requires human approval.",
             put_label(
               %{
                 type: :subagent_hitl,
                 sub_agent_id: sub_agent_id,
                 task_name: task_name,
                 interrupt_data: interrupt_data
               },
               label
             )}

          halt ->
            propagate_halt(halt, sub_agent_id, task_name)
        end

      {:error, reason} ->
        Logger.error("Task #{sub_agent_id} failed: #{inspect(reason)}")
        # The rich error (final_messages, turn_count, original term) is
        # broadcast to the debugger via SubAgentServer's :subagent_failed_with_context
        # event -- see sub_agent_server.ex. This tool-result string is just the
        # summary returned to the parent LLM.
        SubAgentServer.stop(sub_agent_id)
        {:error, format_subagent_error(reason, task_name)}
    end
  end

  # Locate a `:halt` in sub-agent interrupt data.
  #
  # "Halt wins": inside a `:multiple_interrupts` batch a single halt terminates
  # the workflow, so sibling questions/approvals are moot. This mirrors the
  # policy already implemented in `Haltable.restorable_interrupt?/1` and
  # `AgentUtils.interrupt_session_changes/1`.
  defp find_halt(%{type: :halt} = halt), do: halt

  defp find_halt(%{type: :multiple_interrupts, interrupts: subs}) when is_list(subs) do
    Enum.find(subs, &match?(%{type: :halt}, &1))
  end

  defp find_halt(_other), do: nil

  # A `:halt` raised inside a sub-agent is terminal: there is nothing to approve
  # and nothing to resume. Propagate it to the parent *as a halt* rather than
  # wrapping it in `:subagent_hitl`, so the parent's existing halt machinery
  # applies: the loop stops without another LLM call, `Middleware.Haltable`
  # claims it for cold-start restore, and `AgentUtils.interrupt_session_changes/1`
  # surfaces the author-facing `:message` instead of an empty approval prompt.
  #
  # The sub-agent process is stopped, unlike the HITL pause above: there is no
  # resume leg to keep it alive for. Dropping the sub-agent's `:tool_call_id` is
  # what makes the propagated halt pure data and therefore restorable. It must
  # not reference a process that will not survive a reboot. LangChain refills
  # `:tool_call_id` with the parent's `task` call when it normalizes this return.
  defp propagate_halt(halt, sub_agent_id, task_name) do
    Logger.info("Task '#{task_name}' halted by a sub-agent tool")
    SubAgentServer.stop(sub_agent_id)

    message = Map.get(halt, :message, "Sub-agent task '#{task_name}' halted.")

    propagated =
      halt
      |> Map.drop([:tool_call_id])
      |> Map.put(:type, :halt)
      |> Map.put(:source_task, task_name)

    {:interrupt, "Task '#{task_name}' halted: #{message}", propagated}
  end

  # Preserve structure for LangChainError (e.g., length-stopped) so the caller
  # can tell an LLM length truncation apart from an infrastructure failure.
  defp format_subagent_error(%LangChain.LangChainError{type: type, message: msg}, task_name)
       when is_binary(msg) do
    "Task '#{task_name}' failed (#{type || "error"}): #{msg}"
  end

  defp format_subagent_error(reason, task_name) do
    "Task '#{task_name}' failed: #{inspect(reason)}"
  end

  @doc """
  Handle resume for SubAgent interrupts.

  Claims interrupts where `state.interrupt_data` has `type: :subagent_hitl`.
  Delegates to SubAgentServer.resume and handles completion, re-interrupt,
  and error cases. Also handles `type: :multiple_interrupts` by processing
  the first interrupt and queuing the rest.
  """
  @impl true
  def handle_resume(
        _agent,
        %State{interrupt_data: %{type: :subagent_hitl} = data} = state,
        resume_data,
        _config,
        _opts
      ) do
    %{sub_agent_id: sub_agent_id, task_name: task_name, tool_call_id: tool_call_id} =
      data

    case SubAgentServer.resume(sub_agent_id, resume_data) do
      {:ok, result} ->
        SubAgentServer.stop(sub_agent_id)

        new_tool_result =
          ToolResult.new!(%{
            tool_call_id: tool_call_id,
            content: result,
            name: "task",
            is_interrupt: false
          })

        patched_state = State.replace_tool_result(state, tool_call_id, new_tool_result)
        {:ok, patched_state}

      {:interrupt, new_inner_interrupt_data} ->
        updated_interrupt =
          put_label(
            %{
              type: :subagent_hitl,
              sub_agent_id: sub_agent_id,
              task_name: task_name,
              tool_call_id: tool_call_id,
              interrupt_data: new_inner_interrupt_data
            },
            Map.get(data, :display_text)
          )

        {:interrupt, %{state | interrupt_data: updated_interrupt}, updated_interrupt}

      {:error, reason} ->
        SubAgentServer.stop(sub_agent_id)

        error_result =
          ToolResult.new!(%{
            tool_call_id: tool_call_id,
            content: format_subagent_error(reason, task_name),
            name: "task",
            is_error: true,
            is_interrupt: false
          })

        patched_state = State.replace_tool_result(state, tool_call_id, error_result)
        {:ok, patched_state}
    end
  end

  def handle_resume(_agent, state, _resume_data, _config, _opts), do: {:cont, state}

  ## Resuming Existing SubAgent

  defp resume_subagent(sub_agent_id, context) do
    Logger.debug("Resuming SubAgent: #{sub_agent_id}")

    decisions = Map.get(context.resume_info, :decisions, [])
    task_name = Map.get(context.resume_info, :task_name, "unknown")
    label = Map.get(context.resume_info, :display_text)

    case SubAgentServer.resume(sub_agent_id, decisions) do
      {:ok, final_result} ->
        Logger.debug("SubAgent #{sub_agent_id} completed after resume")
        SubAgentServer.stop(sub_agent_id)
        {:ok, final_result}

      {:ok, final_result, extra} ->
        # SubAgent completed with extra data after approval
        Logger.debug("SubAgent #{sub_agent_id} completed after resume with extra data")
        {:ok, final_result, extra}

      {:interrupt, interrupt_data} ->
        case find_halt(interrupt_data) do
          nil ->
            Logger.info("SubAgent '#{task_name}' interrupted again")

            # Return 3-tuple that LangChain.execute_tool_call recognizes
            # Keep alive — needs resume later
            {:interrupt, "'#{task_name}' requires human approval.",
             put_label(
               %{
                 type: :subagent_hitl,
                 sub_agent_id: sub_agent_id,
                 task_name: task_name,
                 interrupt_data: interrupt_data
               },
               label
             )}

          halt ->
            propagate_halt(halt, sub_agent_id, task_name)
        end

      {:error, reason} ->
        Logger.error("SubAgent #{sub_agent_id} resume failed: #{inspect(reason)}")
        SubAgentServer.stop(sub_agent_id)
        {:error, format_subagent_error(reason, task_name)}
    end
  end
end
