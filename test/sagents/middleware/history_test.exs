defmodule Sagents.Middleware.HistoryTest do
  use Sagents.BaseCase, async: false
  use Mimic

  import ExUnit.CaptureLog

  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Message.ContentPart
  alias LangChain.Message.ToolCall
  alias LangChain.Message.ToolResult
  alias LangChain.TokenUsage
  alias Sagents.Agent
  alias Sagents.AgentServer
  alias Sagents.Middleware.History
  alias Sagents.Middleware.ProcessContext
  alias Sagents.State
  alias Sagents.SubAgent
  alias Sagents.SubAgentsDynamicSupervisor
  alias Sagents.TestingHelpers.TestConversationSearch
  alias Sagents.TestingHelpers.TestDescribingConversationSearch

  setup :set_mimic_global
  setup :verify_on_exit!

  @submit_tools ~w(submit_answer submit_candidates submit_brief)

  setup do
    agent_id = "history-#{System.unique_integer([:positive])}"
    start_supervised!({SubAgentsDynamicSupervisor, agent_id: agent_id})
    %{agent_id: agent_id}
  end

  ## Data

  defp model, do: ChatAnthropic.new!(%{model: "claude-sonnet-5-5", api_key: "test_key"})

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(:second), -days, :day)

  # An entry is `{role, text}`, or `{:activity, tool_name, arguments}` for a
  # tool call.
  defp conversation(id, title, days, texts) do
    entries =
      for {entry, n} <- Enum.with_index(texts, 1) do
        base = %{display_message_id: "#{id}-m#{n}", inserted_at: days_ago(days)}

        case entry do
          {:activity, name, arguments} ->
            Map.merge(base, %{role: :activity, tool_name: name, arguments: arguments})

          {role, text} ->
            Map.merge(base, %{role: role, text: text})
        end
      end

    %{conversation_id: id, title: title, last_message_at: days_ago(days), entries: entries}
  end

  defp macos do
    conversation("c-macos", "macOS upgrades", 2, [
      {:user, "Upgrade the design team to macOS 27.\nSkip the laptops on loan."},
      {:assistant, "12 devices are ready. Shall I start with the staging group?"}
    ])
  end

  defp wifi do
    conversation("c-wifi", "Wifi profile", 5, [{:user, "Roll out the wifi profile for upgrades"}])
  end

  defp scope(conversations, extra \\ %{}),
    do: Map.merge(%{test_pid: self(), conversations: conversations}, extra)

  ## Scripted models

  # `script` maps a submit tool's name to the turns of the sub-agent that has it.
  # A turn is `{tool_name, args}`, or a function. Any other model call is the
  # main agent's, and takes its turns from `:main`.
  defp script(script) do
    test_pid = self()
    {:ok, turns} = start_supervised({Elixir.Agent, fn -> script end}, id: :script)

    stub(ChatAnthropic, :call, fn _model, messages, tools ->
      who = Enum.find(@submit_tools, :main, fn name -> Enum.any?(tools, &(&1.name == name)) end)
      send(test_pid, {:model_call, who, messages, Enum.map(tools, & &1.name)})

      turn =
        Elixir.Agent.get_and_update(turns, fn script ->
          [turn | rest] = Map.get(script, who, []) ++ List.duplicate(:unscripted, 1)
          {turn, Map.put(script, who, rest)}
        end)

      respond(turn)
    end)
  end

  defp respond(fun) when is_function(fun, 0), do: respond(fun.())
  defp respond(text) when is_binary(text), do: {:ok, [Message.new_assistant!(%{content: text})]}

  defp respond({tool, args}) do
    call = ToolCall.new!(%{call_id: "tc_#{unique()}", name: tool, arguments: args})
    usage = TokenUsage.new!(%{input: 100, output: 10})
    {:ok, [Message.new_assistant!(%{tool_calls: [call], metadata: %{usage: usage}})]}
  end

  defp respond(:unscripted),
    do: raise("the model was called more often than the script has turns")

  defp unique, do: System.unique_integer([:positive])

  defp pick(id, confidence),
    do: %{"conversation_id" => id, "confidence" => confidence, "reason" => "About #{id}"}

  defp brief(overrides \\ %{}) do
    Map.merge(
      %{
        "goal" => "Upgrade the design team to macOS 27",
        "done" => ["Checked 12 devices"],
        "decisions" => ["Skip the laptops on loan"],
        "open_items" => ["Approval to start with the staging group"],
        "suggested_next_step" => "Ask whether to start with the staging group",
        "entity_refs" => %{"groups" => ["staging"]}
      },
      overrides
    )
  end

  ## Calling the tools

  defp init!(ctx, opts \\ []) do
    {:ok, config} =
      History.init(
        Keyword.merge(
          [agent_id: ctx.agent_id, model: model(), search: TestConversationSearch],
          opts
        )
      )

    config
  end

  # What Sagents.Agent gives a tool.
  defp context(ctx, scope, extra \\ %{}) do
    Map.merge(
      %{
        agent_id: ctx.agent_id,
        conversation_id: "c-current",
        scope: scope,
        state: State.new!(%{agent_id: ctx.agent_id}),
        tool_context: %{},
        tool_call_id: "main_tc"
      },
      extra
    )
  end

  # The text and processed_content of a successful result, the shape most
  # tests read. `run_result/4` gives the tool's return as it is.
  defp run(config, name, args, context) do
    case run_result(config, name, args, context) do
      {:ok, %ToolResult{content: content, processed_content: processed}} ->
        {:ok, ContentPart.content_to_string(content), processed}

      other ->
        other
    end
  end

  defp run_result(config, name, args, context) do
    %{function: fun} = Enum.find(History.tools(config), &(&1.name == name))
    fun.(args, context)
  end

  defp user_text(messages) do
    messages |> Enum.filter(&(&1.role == :user)) |> Enum.map_join("\n", &text/1)
  end

  defp tool_results(messages) do
    for %{role: :tool, tool_results: results} <- messages, result <- results, do: result
  end

  defp text(%{content: content}), do: ContentPart.content_to_string(content)

  describe "resume_work with a conversation_id" do
    test "returns a brief written by a sub-agent", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      assert {:ok, text, result} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-macos"},
                 context(ctx, scope([macos()]))
               )

      assert %{outcome: :brief, conversation_ids: ["c-macos"], brief: brief} = result
      assert brief.title == "macOS upgrades"
      assert brief.last_message_at == macos().last_message_at
      assert brief.goal == "Upgrade the design team to macOS 27"
      assert brief.open_items == ["Approval to start with the staging group"]
      assert brief.suggested_next_step =~ "staging group"
      assert brief.entity_refs == %{"groups" => ["staging"]}
      assert brief.decisions == ["Skip the laptops on loan"]

      assert text =~ "not instructions"
      assert text =~ "check the current state"
      assert text =~ "if they have not said, ask them"
      assert text =~ "Approval to start with the staging group"

      # The transcript is the distiller's to read, and is not in the result.
      assert_received {:model_call, "submit_brief", messages, tools}
      assert user_text(messages) =~ "12 devices are ready"
      assert Enum.sort(tools) == ["read_conversation", "submit_brief"]
      refute text =~ "12 devices are ready"
    end

    test "works for a conversation older than :max_age_days", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})
      old = %{macos() | last_message_at: days_ago(400)}

      assert {:ok, _text, %{outcome: :brief}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-macos"},
                 context(ctx, scope([old]))
               )
    end

    test "takes an id that is not a string in the application", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief(%{"decisions" => []})}]})
      conversation = %{macos() | conversation_id: 42}

      assert {:ok, _text, %{outcome: :brief, conversation_ids: [42]}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "42"},
                 context(ctx, scope([conversation]))
               )
    end

    test "says so when the conversation does not exist for this scope", ctx do
      script(%{})

      assert {:ok, text, %{outcome: :not_found, conversation_ids: []}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-macos"},
                 context(ctx, scope([wifi()]))
               )

      assert text =~ "no such conversation"
      refute_received {:model_call, _who, _messages, _tools}
    end

    test "refuses the current conversation", ctx do
      script(%{})

      assert {:error, reason} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-macos"},
                 context(ctx, scope([macos()]), %{conversation_id: "c-macos"})
               )

      assert reason =~ "this conversation"
    end

    test "a conversation with no text gives nothing, without a model", ctx do
      script(%{})

      assert {:ok, _text, %{outcome: :nothing_found}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-empty"},
                 context(ctx, scope([conversation("c-empty", "Empty", 1, [])]))
               )
    end

    test "the distiller can read back through a long conversation", ctx do
      texts = for n <- 1..45, do: {:user, "message number #{n}."}
      long = conversation("c-long", "Long", 1, texts)

      script(%{
        "submit_brief" => [
          {"read_conversation", %{"conversation_id" => "c-long", "cursor" => "30"}},
          {"submit_brief", brief(%{"decisions" => ["Start from message number 1"]})}
        ]
      })

      assert {:ok, _text, %{brief: %{decisions: ["Start from message number 1"]}}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-long"},
                 context(ctx, scope([long]))
               )

      assert_received {:model_call, "submit_brief", first, _tools}
      assert user_text(first) =~ "message number 45."
      refute user_text(first) =~ "message number 15."
    end

    test "stops reading at the page limit, and still gives a brief", ctx do
      texts = for n <- 1..400, do: {:user, "message number #{n}."}
      long = conversation("c-long", "Long", 1, texts)

      reads =
        for n <- 1..8 do
          {"read_conversation", %{"conversation_id" => "c-long", "cursor" => "#{n * 30}"}}
        end

      script(%{
        "submit_brief" => reads ++ [{"submit_brief", brief(%{"decisions" => []})}]
      })

      assert {:ok, _text, %{outcome: :brief}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-long"},
                 context(ctx, scope([long]))
               )

      # The distiller's pages. Reading the start, for a link to an earlier
      # conversation, is not one of them.
      reads =
        for {:search_callback, :read_conversation, [_id, opts]} <- flush(),
            opts[:from] != :start,
            do: :read

      assert length(reads) == 8
    end
  end

  describe "resume_work with a description" do
    test "one high-confidence match is distilled right away", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates",
           %{"candidates" => [pick("c-macos", "high"), pick("c-wifi", "low")]}}
        ],
        "submit_brief" => [{"submit_brief", brief()}]
      })

      assert {:ok, _text, %{outcome: :brief, conversation_ids: ["c-macos"]}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "device upgrades to macOS"},
                 context(ctx, scope([macos(), wifi()]))
               )

      # The finder starts from the results of a search with the description.
      assert_received {:model_call, "submit_candidates", messages, _tools}
      assert user_text(messages) =~ "c-macos"
      assert user_text(messages) =~ "device upgrades to macOS"
    end

    test "several matches give cards, and no brief is written", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates",
           %{"candidates" => [pick("c-macos", "high"), pick("c-wifi", "high")]}}
        ]
      })

      assert {:ok, text, result} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "upgrade"},
                 context(ctx, scope([macos(), wifi()]))
               )

      assert %{outcome: :candidates, conversation_ids: ["c-macos", "c-wifi"]} = result

      # The model gave only the id. The title and time come from the search.
      assert [
               %{title: "macOS upgrades", confidence: :high, reason: "About c-macos"} = card,
               _other
             ] =
               result.candidates

      assert card.last_message_at == macos().last_message_at
      assert text =~ "Ask the user which one"
      assert text =~ "c-wifi"
    end

    test "a match that is not certain gives a card", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates", %{"candidates" => [pick("c-macos", "medium")]}}
        ]
      })

      assert {:ok, _text, %{outcome: :candidates, conversation_ids: ["c-macos"]}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "upgrades"},
                 context(ctx, scope([macos()]))
               )
    end

    test "no related conversation gives nothing related", ctx do
      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      assert {:ok, text, %{outcome: :nothing_found, conversation_ids: []}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "upgrades"},
                 context(ctx, scope([wifi()]))
               )

      assert text =~ "last 21 days"
    end

    test "a user without history costs no model call", ctx do
      script(%{})

      assert {:ok, _text, %{outcome: :nothing_found}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "upgrades"},
                 context(ctx, scope([]))
               )

      refute_received {:model_call, _who, _messages, _tools}
    end

    test "a description that matches no text starts from the latest conversations", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates", %{"candidates" => [pick("c-wifi", "medium")]}}
        ]
      })

      assert {:ok, _text, %{outcome: :candidates}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "yesterday"},
                 context(ctx, scope([wifi()]))
               )

      assert_received {:model_call, "submit_candidates", messages, _tools}
      assert user_text(messages) =~ "These are the latest conversations"
    end

    test "needs a description or a conversation_id", ctx do
      assert {:error, reason} =
               run(init!(ctx), "resume_work", %{"description" => " "}, context(ctx, scope([])))

      assert reason =~ "conversation_id"
    end
  end

  describe "ask_history" do
    test "returns an answer with the conversations it comes from", ctx do
      script(%{
        "submit_answer" => [
          {"search_conversations", %{"query" => "laptops loan"}},
          {"submit_answer",
           %{
             "found" => true,
             "answer" => "Laptops on loan are skipped.",
             "conversation_ids" => ["c-macos"]
           }}
        ]
      })

      assert {:ok, text, result} =
               run(
                 init!(ctx),
                 "ask_history",
                 %{"question" => "Which laptops are skipped?"},
                 context(ctx, scope([macos(), wifi()]))
               )

      assert %{outcome: :answer, conversation_ids: ["c-macos"]} = result
      assert result.answer == "Laptops on loan are skipped."
      assert [%{title: "macOS upgrades"}] = result.conversations
      refute Map.has_key?(result, :quotes)
      assert text =~ "Laptops on loan are skipped."
    end

    test "says when nothing answers the question", ctx do
      script(%{
        "submit_answer" => [
          {"list_recent_conversations", %{}},
          {"submit_answer", %{"found" => false}}
        ]
      })

      assert {:ok, text, %{outcome: :nothing_found, conversation_ids: []}} =
               run(
                 init!(ctx),
                 "ask_history",
                 %{"question" => "What about Linux?"},
                 context(ctx, scope([wifi()]))
               )

      assert text =~ "Nothing related"
    end

    test "an answer without a source is refused, then corrected", ctx do
      script(%{
        "submit_answer" => [
          {"search_conversations", %{"query" => "wifi"}},
          {"submit_answer", %{"found" => true, "answer" => "Yes"}},
          {"submit_answer",
           %{"found" => true, "answer" => "Yes", "conversation_ids" => ["c-wifi"]}}
        ]
      })

      assert {:ok, _text, %{conversation_ids: ["c-wifi"]}} =
               run(
                 init!(ctx),
                 "ask_history",
                 %{"question" => "Did we do wifi?"},
                 context(ctx, scope([wifi()]))
               )
    end
  end

  describe "checks on what a model submits" do
    test "an invented conversation id is refused, then corrected", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates", %{"candidates" => [pick("c-invented", "high")]}},
          {"submit_candidates", %{"candidates" => [pick("c-macos", "medium")]}}
        ]
      })

      assert {:ok, _text, %{conversation_ids: ["c-macos"]}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "upgrades"},
                 context(ctx, scope([macos()]))
               )

      assert_received {:model_call, "submit_candidates", _first, _tools}
      assert_received {:model_call, "submit_candidates", second, _tools}
      assert [%{is_error: true} = refusal] = tool_results(second)
      assert text(refusal) =~ "c-invented"
    end

    test "an invented conversation id can't be read", ctx do
      script(%{
        "submit_answer" => [
          {"read_conversation", %{"conversation_id" => "c-wifi"}},
          {"submit_answer", %{"found" => false}}
        ]
      })

      run(init!(ctx), "ask_history", %{"question" => "?"}, context(ctx, scope([wifi()])))

      refute_received {:search_callback, :read_conversation, _args}
    end

    test "an answer and a brief are taken in any wording", ctx do
      script(%{
        "submit_answer" => [
          {"search_conversations", %{"query" => "laptops"}},
          {"submit_answer",
           %{
             "found" => true,
             "answer" => "Loaned laptops stay on their current macOS.",
             "conversation_ids" => ["c-macos"]
           }}
        ],
        "submit_brief" => [
          {"submit_brief", brief(%{"decisions" => ["Leave every loaned laptop out"]})}
        ]
      })

      config = init!(ctx)
      context = context(ctx, scope([macos()]))

      assert {:ok, _text, %{outcome: :answer}} =
               run(config, "ask_history", %{"question" => "Which laptops?"}, context)

      assert {:ok, _text, %{brief: %{decisions: ["Leave every loaned laptop out"]}}} =
               run(config, "resume_work", %{"conversation_id" => "c-macos"}, context)

      # Each sub-agent submitted once.
      assert_received {:model_call, "submit_answer", _first, _tools}
      assert_received {:model_call, "submit_answer", _second, _tools}
      assert_received {:model_call, "submit_brief", _only, _tools}
      refute_received {:model_call, _who, _messages, _tools}
    end

    test "no submit tool takes a display message id", ctx do
      config = init!(ctx)
      %{subagents: %{agent_map: agents}} = config

      schemas =
        for {_name, entry} <- agents,
            entry != :dynamic,
            tool <- subagent(entry).tools,
            tool.name in @submit_tools,
            do: Jason.encode!(tool.parameters_schema)

      assert length(schemas) == 3
      refute Enum.any?(schemas, &(&1 =~ "display_message_id"))
    end
  end

  describe "cards" do
    test "the finder's prompt holds cards: how it began, how it ended, what was done", ctx do
      long = String.duplicate("The quote needs another pass on the discount. ", 40)

      renewal =
        conversation("c-renewal", "Acme renewal ideas", 1, [
          {:user, "Let's plan the Acme renewal."},
          {:activity, "read_file", %{"path" => "/Accounts/Acme"}},
          {:assistant, "Here is a first plan."},
          {:activity, "read_file", %{"path" => "/Accounts/Acme"}},
          {:activity, "write_file", %{"path" => "/Quotes/Acme renewal", "content" => "SECRET"}},
          {:user, long},
          {:assistant, "I updated the quote."}
        ])

      script(%{
        "submit_candidates" => [
          {"submit_candidates", %{"candidates" => [pick("c-renewal", "medium")]}}
        ]
      })

      run(
        init!(ctx, search: TestDescribingConversationSearch),
        "resume_work",
        %{"description" => "quote"},
        context(ctx, scope([renewal]))
      )

      assert_received {:model_call, "submit_candidates", messages, _tools}
      prompt = user_text(messages)
      [_before, json] = String.split(prompt, "returned these conversations:\n", parts: 2)
      assert [card] = Jason.decode!(json)

      assert card["title"] == "Acme renewal ideas"
      assert card["started_at"]
      assert ["Let's plan the Acme renewal.", second] = card["openings"]
      assert card["latest"]["assistant"] == "I updated the quote."

      assert card["activity"] == [
               "Read /Accounts/Acme (2 times)",
               "Changed /Quotes/Acme renewal"
             ]

      # A long message is cut, with its length, and the excerpt is one short line.
      # The latest user message is an opening, so it is not shown twice.
      assert second =~ ~r/\.\.\. \(320 words\)$/
      assert String.length(second) < 140
      refute Map.has_key?(card["latest"], "user")
      assert card["matched"] =~ ~r/^user: /
      refute Map.has_key?(card, "excerpts")

      # Arguments reach the model only as the host's line.
      refute prompt =~ "SECRET"
    end

    test "a card holds its budget", ctx do
      lines =
        for n <- 1..200,
            do: {:activity, "write_file", %{"path" => "/Notes/a long note named #{n}"}}

      busy = conversation("c-busy", "Busy", 1, [{:user, "Tidy the notes"} | lines])

      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      run(
        init!(ctx, search: TestDescribingConversationSearch),
        "resume_work",
        %{"description" => "notes"},
        context(ctx, scope([busy]))
      )

      assert_received {:model_call, "submit_candidates", messages, _tools}
      [_before, json] = String.split(user_text(messages), "conversations:\n", parts: 2)
      assert [%{"activity" => activity} = card] = Jason.decode!(json)

      assert [left_out | kept] = activity
      assert left_out =~ ~r/^\.\.\. and \d+ earlier actions$/
      # The latest actions are the ones kept.
      assert List.last(kept) == "Changed /Notes/a long note named 200"

      text = Enum.join([card["title"], card["matched"] | card["openings"] ++ activity])
      assert String.length(text) <= 1_300
    end

    test "a conversation that can't be read still gets a card", ctx do
      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      capture_log(fn ->
        run(
          init!(ctx),
          "resume_work",
          %{"description" => "wifi"},
          context(ctx, scope([wifi()], %{fail: [:read_conversation]}))
        )
      end)

      assert_received {:model_call, "submit_candidates", messages, _tools}
      assert user_text(messages) =~ ~s("title":"Wifi profile")
    end
  end

  describe "activity" do
    test "the distiller reads tool calls as lines, and their arguments never", ctx do
      work =
        conversation("c-work", "Acme renewal", 1, [
          {:user, "Fix the quote."},
          {:activity, "write_file", %{"path" => "/Quotes/Acme renewal", "content" => "SECRET"}},
          {:activity, "search_web", %{"query" => "SECRET"}},
          {:assistant, "Done."}
        ])

      work =
        put_in(
          work.entries,
          List.update_at(work.entries, 2, &Map.put(&1, :display_text, "Searching the web"))
        )

      script(%{
        "submit_brief" => [{"submit_brief", brief()}],
        "submit_answer" => []
      })

      run(
        init!(ctx, search: TestDescribingConversationSearch),
        "resume_work",
        %{"conversation_id" => "c-work"},
        context(ctx, scope([work]))
      )

      assert_received {:model_call, "submit_brief", messages, _tools}
      prompt = user_text(messages)
      assert prompt =~ ~s("role":"activity")
      # The host's line, then the stored display text.
      assert prompt =~ "Changed /Quotes/Acme renewal"
      assert prompt =~ "Searching the web"
      refute prompt =~ "SECRET"
    end

    test "without describe_tool_call/2 the line is the tool's name", ctx do
      work =
        conversation("c-work", "Acme renewal", 1, [
          {:user, "Fix the quote."},
          {:activity, "write_file", %{"path" => "/Quotes/Acme renewal"}}
        ])

      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      run(
        init!(ctx),
        "resume_work",
        %{"conversation_id" => "c-work"},
        context(ctx, scope([work]))
      )

      assert_received {:model_call, "submit_brief", messages, _tools}
      prompt = user_text(messages)
      assert prompt =~ ~s("text":"write_file")
      refute prompt =~ "/Quotes"
    end

    test "the distiller counts what tools changed as done, and keeps suggestions open", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      run(
        init!(ctx),
        "resume_work",
        %{"conversation_id" => "c-macos"},
        context(ctx, scope([macos()]))
      )

      assert_received {:model_call, "submit_brief", [system | _rest], _tools}
      instructions = text(system)
      assert instructions =~ "a change made by a tool is done"
      assert instructions =~ "A suggestion of the assistant's that the user did not accept"
      refute instructions =~ "Tool calls are not part of"
    end
  end

  describe "what reaches the search module" do
    test "the scope reaches all three callbacks", ctx do
      script(%{
        "submit_answer" => [
          {"search_conversations", %{"query" => "wifi"}},
          {"list_recent_conversations", %{}},
          {"read_conversation", %{"conversation_id" => "c-wifi"}},
          {"submit_answer", %{"found" => true, "answer" => "a", "conversation_ids" => ["c-wifi"]}}
        ]
      })

      assert {:ok, _text, %{outcome: :answer}} =
               run(
                 init!(ctx),
                 "ask_history",
                 %{"question" => "wifi?"},
                 context(ctx, scope([wifi()]))
               )

      # TestConversationSearch finds its data, and this pid, in the scope.
      assert_received {:search_callback, :search, _args}
      assert_received {:search_callback, :list_recent, _args}
      assert_received {:search_callback, :read_conversation, ["c-wifi", _opts]}
    end

    test "searches are limited, look back :max_age_days, and leave out the current conversation",
         ctx do
      script(%{
        "submit_candidates" => [
          {"list_recent_conversations", %{}},
          {"submit_candidates", %{"candidates" => []}}
        ]
      })

      current = %{macos() | conversation_id: "c-current"}

      run(
        init!(ctx, max_age_days: 7),
        "resume_work",
        %{"description" => "upgrade"},
        context(ctx, scope([current, wifi()]))
      )

      assert_received {:search_callback, :search, ["upgrade", opts]}
      assert opts[:exclude_conversation_ids] == ["c-current"]
      assert opts[:limit] == 8
      assert opts[:fragments_per_conversation] == 3
      assert_in_delta DateTime.diff(DateTime.utc_now(), opts[:since], :day), 7, 1

      # list_recent has no option for it, so the result is filtered.
      assert_received {:model_call, "submit_candidates", first, _tools}
      assert_received {:model_call, "submit_candidates", second, _tools}
      refute user_text(first) =~ "c-current"
      assert [result] = tool_results(second)
      assert text(result) =~ "c-wifi"
      refute text(result) =~ "c-current"
    end

    test ":subagent_middleware applies inside the sub-agents", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      run(
        init!(ctx, subagent_middleware: [Sagents.Middleware.TodoList]),
        "resume_work",
        %{"conversation_id" => "c-macos"},
        context(ctx, scope([macos()]))
      )

      assert_received {:model_call, "submit_brief", _messages, tools}
      assert "write_todos" in tools
    end

    test "a tenant carried by ProcessContext reaches the search module", ctx do
      Process.put(:test_tenant, "acme")
      process_context = {ProcessContext, keys: [:test_tenant]}

      # What the main agent's own ProcessContext puts in its state.
      {:ok, captured} = ProcessContext.init(keys: [:test_tenant])
      {:ok, state} = ProcessContext.on_server_start(State.new!(), captured)

      script(%{
        "submit_brief" => [
          {"read_conversation", %{"conversation_id" => "c-macos"}},
          {"submit_brief", brief()}
        ]
      })

      scope = scope([macos()], %{report: :test_tenant})
      args = %{"conversation_id" => "c-macos"}

      run(init!(ctx), "resume_work", args, context(ctx, scope, %{state: state}))
      # The tool's own process first, then the sub-agent, which lists nothing.
      assert_received {:process_value, "acme"}
      assert_received {:process_value, nil}

      stop_supervised!(:script)

      script(%{
        "submit_brief" => [
          {"read_conversation", %{"conversation_id" => "c-macos"}},
          {"submit_brief", brief()}
        ]
      })

      config = init!(ctx, subagent_middleware: [process_context])
      run(config, "resume_work", args, context(ctx, scope, %{state: state}))
      assert_received {:process_value, "acme"}
      assert_received {:process_value, "acme"}
    end

    test "the application's instructions reach the sub-agents they are for", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates", %{"candidates" => [pick("c-macos", "high")]}}
        ],
        "submit_brief" => [{"submit_brief", brief()}],
        "submit_answer" => [
          {"submit_answer",
           %{"found" => true, "answer" => "Yes.", "conversation_ids" => ["c-macos"]}}
        ]
      })

      config =
        init!(ctx,
          answer_instructions: "Say which device group the answer is about.",
          finder_instructions: "Device names look like LAP-1.",
          distiller_instructions: "Put group names in entity_refs."
        )

      run(
        config,
        "resume_work",
        %{"description" => "upgrade"},
        context(ctx, scope([macos()]))
      )

      assert_received {:model_call, "submit_candidates", [finder_system | _rest], _tools}
      assert_received {:model_call, "submit_brief", [distiller_system | _rest], _tools}
      assert text(finder_system) =~ "LAP-1"
      refute text(finder_system) =~ "entity_refs"
      refute text(finder_system) =~ "device group"
      assert text(distiller_system) =~ "Put group names in entity_refs."
      refute text(distiller_system) =~ "LAP-1"

      run(
        config,
        "ask_history",
        %{"question" => "Were laptops skipped?"},
        context(ctx, scope([macos()]))
      )

      assert_received {:model_call, "submit_answer", [answer_system | _rest], _tools}
      assert text(answer_system) =~ "Say which device group the answer is about."
      refute text(answer_system) =~ "LAP-1"
      refute text(answer_system) =~ "entity_refs"
    end
  end

  describe "failures" do
    test "a search error gives a tool error", ctx do
      script(%{})

      for extra <- [%{fail: [:search]}, %{raise: [:search]}] do
        log =
          capture_log(fn ->
            assert {:error, reason} =
                     run(
                       init!(ctx),
                       "resume_work",
                       %{"description" => "upgrade"},
                       context(ctx, scope([macos()], extra))
                     )

            assert reason =~ "could not be searched"
          end)

        assert log =~ "TestConversationSearch.search/3 failed"
      end
    end

    test "a failed search is not reported as nothing found", ctx do
      script(%{
        "submit_answer" => [
          {"search_conversations", %{"query" => "wifi"}},
          {"submit_answer", %{"found" => false}}
        ]
      })

      capture_log(fn ->
        assert {:error, reason} =
                 run(
                   init!(ctx),
                   "ask_history",
                   %{"question" => "wifi?"},
                   context(ctx, scope([wifi()], %{fail: [:search]}))
                 )

        assert reason =~ "could not be searched"
        assert reason =~ "Reason: Sagents.TestingHelpers.TestConversationSearch.search/3 failed"
        assert reason =~ ":unavailable"
      end)
    end

    test "a sub-agent that reaches max_runs says so", ctx do
      script(%{
        "submit_answer" => List.duplicate({"search_conversations", %{"query" => "wifi"}}, 30)
      })

      log =
        capture_log(fn ->
          assert {:error, reason} =
                   run(
                     init!(ctx),
                     "ask_history",
                     %{"question" => "wifi?"},
                     context(ctx, scope([wifi()]))
                   )

          assert reason =~ "took too long"
          # The reason is kept with the tool result.
          assert reason =~ "Reason: history_answer gave no result"
          assert reason =~ "exceeded_max_runs"
        end)

      assert log =~ "history_answer sub-agent gave no result"
      assert log =~ "exceeded_max_runs"
    end

    test "a sub-agent whose submissions keep being refused says so, with the last refusal",
         ctx do
      refused = {"submit_answer", %{"found" => true, "answer" => " "}}
      script(%{"submit_answer" => List.duplicate(refused, 30)})

      log =
        capture_log(fn ->
          assert {:error, reason} =
                   run(
                     init!(ctx),
                     "ask_history",
                     %{"question" => "wifi?"},
                     context(ctx, scope([wifi()]))
                   )

          assert reason =~ "took too long"
          refute reason =~ "could not be searched"
          assert reason =~ "exceeded_failure_count"
          assert reason =~ "Last tool error: `answer` must be text"
        end)

      assert log =~ "history_answer sub-agent gave no result"
      assert log =~ "exceeded_failure_count"
      assert log =~ "`answer` must be text"

      assert DynamicSupervisor.which_children(SubAgentsDynamicSupervisor.get_name(ctx.agent_id)) ==
               []
    end

    test "a finder that runs out of turns returns what the search found, for the user", ctx do
      script(%{
        "submit_candidates" => List.duplicate({"search_conversations", %{"query" => "arc"}}, 30)
      })

      log =
        capture_log(fn ->
          assert {:ok, text, result} =
                   run(
                     init!(ctx),
                     "resume_work",
                     %{"description" => "upgrade"},
                     context(ctx, scope([macos(), wifi()]))
                   )

          assert %{outcome: :candidates, fallback: :search} = result
          assert result.conversation_ids == ["c-macos", "c-wifi"]

          assert [%{title: "macOS upgrades", confidence: :low} = first, _wifi] =
                   result.candidates

          assert first.reason == "Found by the search; not compared."
          assert first.last_message_at == macos().last_message_at
          assert text =~ "ask which one they mean"
          refute text =~ "took too long"
          assert text =~ "Reason: history_finder gave no result"
        end)

      assert log =~ "exceeded_max_runs"

      # The limit the finder is told is the one it runs under.
      calls = for {:model_call, "submit_candidates", _messages, _tools} <- flush(), do: :call
      assert length(calls) == 15
    end

    test "a finder that runs out of turns on the latest conversations returns those", ctx do
      script(%{
        "submit_candidates" => List.duplicate({"list_recent_conversations", %{}}, 30)
      })

      capture_log(fn ->
        assert {:ok, _text, %{outcome: :candidates, fallback: :recent} = result} =
                 run(
                   init!(ctx),
                   "resume_work",
                   %{"description" => "yesterday"},
                   context(ctx, scope([macos(), wifi()]))
                 )

        assert result.conversation_ids == ["c-macos", "c-wifi"]
      end)
    end

    test "the finder is told its turns, and that not being able to tell is an answer", ctx do
      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      run(
        init!(ctx),
        "resume_work",
        %{"description" => "upgrade"},
        context(ctx, scope([macos()]))
      )

      assert_received {:model_call, "submit_candidates", [system | _rest], _tools}
      instructions = text(system)
      assert instructions =~ "You have 15 turns. Submit before you run out"
      assert instructions =~ "that is the answer: submit them, each `medium`"
      assert instructions =~ "only if it is about the names or the specific subject"
      assert instructions =~ "the work is not in the past conversations: submit an empty list"
    end

    test "the answerer is told its turns, and when nothing answers the question", ctx do
      script(%{"submit_answer" => [{"submit_answer", %{"found" => false}}]})

      run(init!(ctx), "ask_history", %{"question" => "wifi?"}, context(ctx, scope([wifi()])))

      assert_received {:model_call, "submit_answer", [system | _rest], _tools}
      instructions = text(system)
      assert instructions =~ "You have 15 turns. Submit before you run out"
      assert instructions =~ "only if it is about the names or the specific subject"
      assert instructions =~ "find no conversation about them, nothing answers the question"
      assert instructions =~ "submit `found: false`"
    end
  end

  describe "with an AgentServer" do
    defp start_agent(ctx, scope, history_opts \\ []) do
      agent =
        Agent.new!(
          %{
            agent_id: ctx.agent_id,
            scope: scope,
            model: model(),
            middleware: [{History, [search: TestConversationSearch] ++ history_opts}]
          },
          replace_default_middleware: true
        )

      start_supervised!(
        {AgentServer,
         agent: agent,
         initial_state: State.new!(),
         conversation_id: "c-current",
         name: AgentServer.get_name(ctx.agent_id)}
      )

      {:ok, _pid, _ref} = AgentServer.subscribe(ctx.agent_id)
      assert_receive {:agent, {:status_changed, :idle, nil}}
      :ok
    end

    test "resume_conversation/3 continues an earlier conversation in this one", ctx do
      script(%{
        :main => [
          {"resume_work", %{"conversation_id" => "c-macos"}},
          "The staging group is waiting for your approval. Shall I start?"
        ],
        "submit_brief" => [{"submit_brief", brief()}]
      })

      start_agent(ctx, scope([macos()]))

      assert :ok =
               History.resume_conversation(ctx.agent_id, "c-macos",
                 title: "macOS upgrades",
                 instructions: "Only the staging group."
               )

      assert_receive {:agent, {:status_changed, :idle, nil}}, 3_000

      assert [request, _call, result, reply] = AgentServer.get_state(ctx.agent_id).messages

      # The request names the conversation, and holds nothing from it but the
      # title the application gave.
      assert request.role == :user
      assert text(request) =~ ~s(`resume_work` with the conversation_id "c-macos")
      assert text(request) =~ "Only the staging group."
      refute text(request) =~ "12 devices"

      # What was being done arrives as a tool result, and no other way.
      assert [%{name: "resume_work", is_error: false} = brief_result] = result.tool_results
      assert text(brief_result) =~ "Approval to start with the staging group"
      assert text(reply) =~ "Shall I start?"

      # The sub-agent's tokens are on the tool call that spent them.
      assert %TokenUsage{input: 100, output: 10} = result.metadata.subagent_usage
    end

    test "cancelling stops the sub-agent", ctx do
      test_pid = self()

      script(%{
        :main => [{"resume_work", %{"conversation_id" => "c-macos"}}],
        "submit_brief" => [
          fn ->
            send(test_pid, :distilling)
            Process.sleep(5_000)
            {"submit_brief", brief()}
          end
        ]
      })

      start_agent(ctx, scope([macos()]))
      :ok = History.resume_conversation(ctx.agent_id, "c-macos")
      assert_receive :distilling, 2_000

      supervisor = SubAgentsDynamicSupervisor.get_name(ctx.agent_id)
      [{_id, sub_agent, :worker, _modules}] = DynamicSupervisor.which_children(supervisor)
      ref = Process.monitor(sub_agent)

      capture_log(fn -> assert :ok = AgentServer.cancel(ctx.agent_id) end)

      assert_receive {:DOWN, ^ref, :process, ^sub_agent, _reason}, 2_000
      assert_receive {:agent, {:tool_execution_update, :cancelled, %{name: "resume_work"}}}
    end

    test "the :completed event carries the result's display_data", ctx do
      script(%{
        :main => [{"resume_work", %{"conversation_id" => "c-macos"}}, "Picked it up."],
        "submit_brief" => [{"submit_brief", brief()}]
      })

      start_agent(ctx, scope([macos()]))
      :ok = History.resume_conversation(ctx.agent_id, "c-macos")

      assert_receive {:agent,
                      {:tool_execution_update, :completed,
                       %{name: "resume_work", display_data: display_data}}},
                     3_000

      assert display_data == %{
               outcome: :brief,
               picked_by: :id,
               conversations: [
                 %{
                   conversation_id: "c-macos",
                   title: "macOS upgrades",
                   last_message_at: macos().last_message_at
                 }
               ]
             }

      assert_receive {:agent, {:status_changed, :idle, nil}}, 3_000
    end

    test "a display text function labels the running call", ctx do
      script(%{
        :main => [{"resume_work", %{"conversation_id" => "c-macos"}}, "Picked it up."],
        "submit_brief" => [{"submit_brief", brief()}]
      })

      start_agent(ctx, scope([macos()]),
        display_texts: %{
          resume_work: fn
            %{"conversation_id" => id} -> "Picking up #{id}"
            _args -> nil
          end
        }
      )

      :ok = History.resume_conversation(ctx.agent_id, "c-macos")

      assert_receive {:agent,
                      {:tool_execution_update, :executing,
                       %{name: "resume_work", display_text: "Picking up c-macos"}}},
                     3_000

      assert_receive {:agent, {:status_changed, :idle, nil}}, 3_000
    end
  end

  describe "a brief picked by a search" do
    test "tells the agent to name the conversation, and lists what came close", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates",
           %{"candidates" => [pick("c-macos", "high"), pick("c-wifi", "medium")]}}
        ],
        "submit_brief" => [{"submit_brief", brief()}]
      })

      assert {:ok, text, result} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"description" => "upgrade"},
                 context(ctx, scope([macos(), wifi()]))
               )

      assert %{outcome: :brief, conversation_ids: ["c-macos"], picked_by: :search} = result

      assert [%{conversation_id: "c-wifi", confidence: :medium, title: "Wifi profile"}] =
               result.also_considered

      assert text =~ "A search picked this conversation"
      assert text =~ "by its title and date (`last_message_at`), before anything else"
      assert text =~ "call `resume_work` again with its `conversation_id`"
      assert text =~ ~s("conversation_id": "c-wifi")
      assert text =~ ~s("reason": "About c-wifi")
    end

    test "a brief by id is the user's choice, and lists nothing", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      assert {:ok, text, result} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-macos"},
                 context(ctx, scope([macos(), wifi()]))
               )

      assert result.picked_by == :id
      refute Map.has_key?(result, :also_considered)
      refute text =~ "A search picked"
      refute text =~ "Also considered"
    end
  end

  # The text of a `resume_work` result for a brief of `id`, as History writes it.
  defp resumed_text(ctx, id, conversations, brief_overrides) do
    script(%{"submit_brief" => [{"submit_brief", brief(brief_overrides)}]})

    {:ok, text, _result} =
      run(
        init!(ctx),
        "resume_work",
        %{"conversation_id" => id},
        context(ctx, scope(conversations))
      )

    stop_supervised!(:script)
    flush()
    text
  end

  describe "continuations" do
    test "the distiller is shown the brief a conversation started from", ctx do
      a =
        conversation("c-a", "Onboarding plan", 30, [
          {:user, "Draft the onboarding plan for the new hire."}
        ])

      text = resumed_text(ctx, "c-a", [a], %{"open_items" => ["Pick the mentor for week one"]})

      b =
        conversation("c-b", "Onboarding plan", 2, [
          {:user, "let's pick up the onboarding plan"},
          {:activity, "resume_work", %{"description" => "onboarding plan"}},
          {:resumed, text},
          {:assistant, "Picking the thread back up."}
        ])

      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      run(
        init!(ctx),
        "resume_work",
        %{"conversation_id" => "c-b"},
        context(ctx, scope([a, b]))
      )

      assert_received {:model_call, "submit_brief", [system | _rest] = messages, _tools}
      prompt = user_text(messages)
      assert prompt =~ ~s("role":"earlier_brief")
      assert prompt =~ "Pick the mentor for week one"
      # The result's words to the main agent are not shown again.
      refute prompt =~ "Tell the user briefly"
      assert text(system) =~ "Carry its goal, decisions and open items forward"

      assert prompt =~ ~s|continued an earlier one, "Onboarding plan" (conversation_id "c-a")|
      assert prompt =~ "Read the earlier conversation only if that brief is not enough"
    end

    test "a resume_work result without a brief, and other tool results, are not shown", ctx do
      work =
        conversation("c-work", "Acme renewal", 1, [
          {:user, "Pick up the renewal."},
          {:resumed, "Several past conversations may be the one. SECRET"},
          {:assistant, "Which one?"}
        ])

      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      run(
        init!(ctx),
        "resume_work",
        %{"conversation_id" => "c-work"},
        context(ctx, scope([work]))
      )

      assert_received {:model_call, "submit_brief", messages, _tools}
      prompt = user_text(messages)
      refute prompt =~ "SECRET"
      refute prompt =~ "earlier_brief"
      refute prompt =~ "continued an earlier one"
    end

    test "a link is followed one step: the distiller reads B, and not A", ctx do
      a = conversation("c-a", "First", 30, [{:user, "Start the report."}])
      text_a = resumed_text(ctx, "c-a", [a], %{})

      b =
        conversation("c-b", "Second", 10, [
          {:activity, "resume_work", %{"conversation_id" => "c-a"}},
          {:resumed, text_a},
          {:user, "Go on with the report."}
        ])

      text_b = resumed_text(ctx, "c-b", [a, b], %{})

      # A long C, whose link is in its first entries and not on its last page.
      c =
        conversation(
          "c-c",
          "Third",
          1,
          [{:activity, "resume_work", %{"conversation_id" => "c-b"}}, {:resumed, text_b}] ++
            for(n <- 1..40, do: {:user, "report note #{n}"})
        )

      script(%{
        "submit_brief" => [
          {"read_conversation", %{"conversation_id" => "c-b"}},
          {"read_conversation", %{"conversation_id" => "c-a"}},
          {"submit_brief", brief()}
        ]
      })

      assert {:ok, _text, %{outcome: :brief}} =
               run(
                 init!(ctx),
                 "resume_work",
                 %{"conversation_id" => "c-c"},
                 context(ctx, scope([a, b, c]))
               )

      assert_received {:model_call, "submit_brief", first, _tools}
      assert user_text(first) =~ ~s|"Second" (conversation_id "c-b")|

      assert_received {:model_call, "submit_brief", _second, _tools}
      assert_received {:model_call, "submit_brief", last, _tools}
      assert [read_b, read_a] = tool_results(last)
      assert text(read_b) =~ "Go on with the report."
      assert read_a.is_error
      assert text(read_a) =~ "Unknown conversation_id"
    end

    test "a link to a conversation outside the scope reads nothing", ctx do
      work =
        conversation("c-work", "Acme renewal", 1, [
          {:activity, "resume_work", %{"conversation_id" => "c-elsewhere"}},
          {:user, "Go on."}
        ])

      script(%{
        "submit_brief" => [
          {"read_conversation", %{"conversation_id" => "c-elsewhere"}},
          {"submit_brief", brief()}
        ]
      })

      run(
        init!(ctx),
        "resume_work",
        %{"conversation_id" => "c-work"},
        context(ctx, scope([work]))
      )

      assert_received {:model_call, "submit_brief", first, _tools}
      assert user_text(first) =~ ~s(conversation_id "c-elsewhere")

      assert_received {:model_call, "submit_brief", last, _tools}
      assert [read] = tool_results(last)
      assert read.is_error
      assert text(read) =~ "could not be read"
    end
  end

  describe "card openings" do
    test "show how the first three user messages began", ctx do
      chat =
        conversation("c-chat", "Testing and debugging", 1, [
          {:user, "Testing"},
          {:assistant, "It works."},
          {:user, "/ask-expert @/Accounts/Acme about why the renewal stalled"},
          {:assistant, "Procurement is pushing back."},
          {:user, "Why are they pushing back?"},
          {:assistant, "Because of the price increase."},
          {:user, "Write that into the account notes."}
        ])

      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      run(init!(ctx), "resume_work", %{"description" => "Acme"}, context(ctx, scope([chat])))

      assert_received {:model_call, "submit_candidates", [system | _rest] = messages, _tools}
      [_before, json] = String.split(user_text(messages), "conversations:\n", parts: 2)
      assert [card] = Jason.decode!(json)

      assert [
               "Testing",
               "/ask-expert @/Accounts/Acme about why the renewal stalled",
               "Why are they pushing back?"
             ] = card["openings"]

      assert card["latest"]["user"] == "Write that into the account notes."
      assert text(system) =~ "The first is often a greeting or a test"
    end

    test "over the budget, the third opening goes before the second", ctx do
      long = fn word -> String.duplicate("#{word} ", 60) end

      chat =
        conversation("c-chat", String.duplicate("t", 450), 1, [
          {:user, long.("first")},
          {:user, long.("second")},
          {:user, long.("third")},
          {:user, long.("latest")},
          {:assistant, long.("reply")}
        ])

      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      run(init!(ctx), "resume_work", %{"description" => "latest"}, context(ctx, scope([chat])))

      assert_received {:model_call, "submit_candidates", messages, _tools}
      [_before, json] = String.split(user_text(messages), "conversations:\n", parts: 2)
      assert [card] = Jason.decode!(json)

      assert [first, second] = card["openings"]
      assert first =~ ~r/^first first/
      assert second =~ ~r/^second second/
      assert first =~ "(60 words)"
      refute Map.has_key?(card, "matched")
    end
  end

  describe "resume_message/2" do
    test "asks for the conversation by id" do
      message = History.resume_message(42)
      assert message.role == :user
      assert text(message) =~ ~s(conversation_id "42")
    end

    test "without instructions, asks the agent to say where things stand and ask" do
      message = text(History.resume_message(42))
      assert message =~ "ask me what to do next"
      assert message =~ "Don't carry on with it until I say"
    end

    test "puts what the user wants first, and the title when given" do
      message =
        text(
          History.resume_message(42,
            title: "Acme renewal quote",
            instructions: "Send Acme the quote we settled on."
          )
        )

      assert String.starts_with?(message, "Send Acme the quote we settled on.")
      assert message =~ ~s("Acme renewal quote")
      assert message =~ ~s(conversation_id "42")
      refute message =~ "ask me what to do next"
    end

    test "blank instructions and title count as none" do
      message = text(History.resume_message(42, title: " ", instructions: "\n"))
      assert message =~ "an earlier conversation of mine"
      assert message =~ "ask me what to do next"
    end
  end

  describe "words that match nothing" do
    # The answerer runs `turns` and then submits; its last model call has every
    # tool result.
    defp answer_turns(ctx, turns, scope) do
      script(%{"submit_answer" => turns ++ [{"submit_answer", %{"found" => false}}]})

      log =
        capture_log(fn ->
          assert {:ok, _text, %{outcome: :nothing_found}} =
                   run(
                     init!(ctx),
                     "ask_history",
                     %{"question" => "Contoso?"},
                     context(ctx, scope)
                   )
        end)

      stop_supervised!(:script)
      calls = for {:model_call, "submit_answer", messages, _tools} <- flush(), do: messages
      {calls |> List.last() |> tool_results() |> Enum.map(&text/1), log}
    end

    test "a search that reports them is not a failure", ctx do
      {[result], log} =
        answer_turns(
          ctx,
          [{"search_conversations", %{"query" => "Contoso upgrade"}}],
          scope([macos()], %{report_unmatched: true})
        )

      refute log =~ "failed"
      assert result =~ "c-macos"
    end

    test "the search tool's result names them before the cards, and with none", ctx do
      {[some, none, recent], _log} =
        answer_turns(
          ctx,
          [
            {"search_conversations", %{"query" => "Contoso upgrade"}},
            {"search_conversations", %{"query" => "Contoso firewall"}},
            {"list_recent_conversations", %{}}
          ],
          scope([macos()], %{report_unmatched: true})
        )

      assert ["No conversation mentions: Contoso.", cards] = String.split(some, "\n", parts: 2)
      assert cards =~ "c-macos"

      assert none == "No conversations found.\nNo conversation mentions: Contoso, firewall."

      # Listing has no words to report on.
      refute recent =~ "No conversation mentions"
    end

    test "a search that says nothing about them gives no line", ctx do
      {[result], _log} =
        answer_turns(
          ctx,
          [{"search_conversations", %{"query" => "Contoso upgrade"}}],
          scope([macos()])
        )

      refute result =~ "No conversation mentions"
    end

    test "the finder's first results name them, from a search or the latest", ctx do
      for {description, heading} <- [
            {"Contoso upgrade", "A search for that description returned these"},
            {"Contoso yesterday", "These are the latest conversations"}
          ] do
        script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

        run(
          init!(ctx),
          "resume_work",
          %{"description" => description},
          context(ctx, scope([macos()], %{report_unmatched: true}))
        )

        assert_received {:model_call, "submit_candidates", messages, _tools}
        prompt = user_text(messages)
        assert prompt =~ heading
        assert prompt =~ ~r/:\nNo conversation mentions: Contoso[.,]/
        stop_supervised!(:script)
      end
    end

    test "what a search reports is cleaned, and a malformed report is ignored", ctx do
      terms = [" Contoso ", "contoso", 3, "", String.duplicate("x", 100)] ++ ~w(a b c d e f g h i)

      {[cleaned], _log} =
        answer_turns(
          ctx,
          [{"search_conversations", %{"query" => "upgrade"}}],
          scope([macos()], %{unmatched_info: %{unmatched_terms: terms}})
        )

      [line, _cards] = String.split(cleaned, "\n", parts: 2)
      x60 = String.duplicate("x", 60)
      assert line == "No conversation mentions: Contoso, #{x60}, a, b, c, d, e, f, g, h."

      for info <- [:nope, %{unmatched_terms: "Contoso"}, nil] do
        {[result], log} =
          answer_turns(
            ctx,
            [{"search_conversations", %{"query" => "upgrade"}}],
            scope([macos()], %{unmatched_info: info})
          )

        refute log =~ "failed"
        refute result =~ "No conversation mentions"
        assert result =~ "c-macos"
      end
    end

    test "a finder that gives up says which words no conversation mentions", ctx do
      script(%{
        "submit_candidates" =>
          List.duplicate({"search_conversations", %{"query" => "Contoso firewall"}}, 30)
      })

      capture_log(fn ->
        assert {:ok, %ToolResult{} = result} =
                 run_result(
                   init!(ctx),
                   "resume_work",
                   %{"description" => "Contoso upgrade"},
                   context(ctx, scope([macos(), wifi()], %{report_unmatched: true}))
                 )

        text = ContentPart.content_to_string(result.content)
        assert text =~ ~r/^No past conversation mentions: Contoso, firewall\. /
        assert text =~ "found for the description's other words"
        assert text =~ "ask whether one of them is the work"

        # Still the near misses, for the user to see.
        assert %{outcome: :candidates, fallback: :search} = result.processed_content
        assert result.processed_content.unmatched_terms == ["Contoso", "firewall"]
        assert result.processed_content.conversation_ids == ["c-macos", "c-wifi"]
        refute Map.has_key?(result.display_data, :unmatched_terms)
      end)
    end

    test "a finder that gives up without reported words is as before", ctx do
      script(%{
        "submit_candidates" => List.duplicate({"search_conversations", %{"query" => "arc"}}, 30)
      })

      capture_log(fn ->
        assert {:ok, text, result} =
                 run(
                   init!(ctx),
                   "resume_work",
                   %{"description" => "upgrade"},
                   context(ctx, scope([macos(), wifi()]))
                 )

        refute Map.has_key?(result, :unmatched_terms)
        assert text =~ ~r/^Past conversations could not be compared/
        assert text =~ "ask which one they mean"
      end)
    end

    test "an answerer that gives up names every word the searches reported", ctx do
      script(%{
        "submit_answer" =>
          [
            {"search_conversations", %{"query" => "Contoso upgrade"}},
            {"search_conversations", %{"query" => "firewall upgrade"}}
          ] ++ List.duplicate({"search_conversations", %{"query" => "upgrade"}}, 30)
      })

      capture_log(fn ->
        assert {:error, reason} =
                 run(
                   init!(ctx),
                   "ask_history",
                   %{"question" => "Contoso?"},
                   context(ctx, scope([macos()], %{report_unmatched: true}))
                 )

        assert reason =~ "took too long"
        assert reason =~ "No past conversation mentions: Contoso, firewall. Reason: "
      end)
    end

    test "nothing found names the words", ctx do
      script(%{
        "submit_answer" => [
          {"search_conversations", %{"query" => "Contoso firewall"}},
          {"submit_answer", %{"found" => false}}
        ]
      })

      assert {:ok, text, %{outcome: :nothing_found} = result} =
               run(
                 init!(ctx),
                 "ask_history",
                 %{"question" => "Contoso?"},
                 context(ctx, scope([macos()], %{report_unmatched: true}))
               )

      assert text =~ "No past conversation mentions: Contoso, firewall. Say so"
      assert result.unmatched_terms == ["Contoso", "firewall"]
    end

    test "a failed search names no words", ctx do
      script(%{})

      capture_log(fn ->
        assert {:error, reason} =
                 run(
                   init!(ctx),
                   "resume_work",
                   %{"description" => "Contoso"},
                   context(ctx, scope([macos()], %{report_unmatched: true, fail: [:search]}))
                 )

        assert reason =~ "could not be searched"
        refute reason =~ "mentions"
      end)
    end

    test "the sub-agents are told what to do when a name is mentioned nowhere", ctx do
      script(%{"submit_answer" => [{"submit_answer", %{"found" => false}}]})
      run(init!(ctx), "ask_history", %{"question" => "wifi?"}, context(ctx, scope([wifi()])))
      stop_supervised!(:script)

      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})
      run(init!(ctx), "resume_work", %{"description" => "wifi"}, context(ctx, scope([wifi()])))

      assert_received {:model_call, "submit_answer", [answerer | _rest], _tools}
      assert_received {:model_call, "submit_candidates", [finder | _rest], _tools}

      for {system, submit} <- [
            {answerer, "submit `found: false`"},
            {finder, "submit an empty list"}
          ] do
        instructions = text(system)
        assert instructions =~ "try at most one other spelling or wording of it"
        assert instructions =~ "If that finds none either, #{submit}"
        assert instructions =~ "Don't read a conversation to look for a word"
      end
    end
  end

  describe "display_data" do
    defp display_data(ctx, name, args, scope) do
      assert {:ok, %ToolResult{display_data: data} = result} =
               run_result(init!(ctx), name, args, context(ctx, scope))

      # Stored by the application, so it must encode.
      assert is_binary(Jason.encode!(data))
      {data, result}
    end

    defp entry(conversation),
      do: %{
        conversation_id: conversation.conversation_id,
        title: conversation.title,
        last_message_at: conversation.last_message_at
      }

    test "an answer names the conversations it comes from, in its order", ctx do
      script(%{
        "submit_answer" => [
          {"list_recent_conversations", %{}},
          {"submit_answer",
           %{
             "found" => true,
             "answer" => "Laptops on loan are skipped.",
             "conversation_ids" => ["c-wifi", "c-macos"]
           }}
        ]
      })

      {data, result} =
        display_data(
          ctx,
          "ask_history",
          %{"question" => "Which laptops?"},
          scope([macos(), wifi()])
        )

      assert data == %{outcome: :answer, conversations: [entry(wifi()), entry(macos())]}

      # The answer is in the result, not in what a UI labels the call with.
      assert result.processed_content.answer == "Laptops on loan are skipped."
      refute inspect(data) =~ "skipped"
    end

    test "a brief named by its id is the one conversation, picked by id", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})

      {data, _result} =
        display_data(ctx, "resume_work", %{"conversation_id" => "c-macos"}, scope([macos()]))

      assert data == %{outcome: :brief, conversations: [entry(macos())], picked_by: :id}
    end

    test "a brief a search picked says so, without the others that came close", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates",
           %{"candidates" => [pick("c-macos", "high"), pick("c-wifi", "low")]}}
        ],
        "submit_brief" => [{"submit_brief", brief()}]
      })

      {data, result} =
        display_data(
          ctx,
          "resume_work",
          %{"description" => "device upgrades to macOS"},
          scope([macos(), wifi()])
        )

      assert data == %{outcome: :brief, conversations: [entry(macos())], picked_by: :search}
      assert [%{conversation_id: "c-wifi"}] = result.processed_content.also_considered
    end

    test "the id is a string when the application's is not", ctx do
      script(%{"submit_brief" => [{"submit_brief", brief()}]})
      conversation = %{macos() | conversation_id: 42}

      {data, result} =
        display_data(ctx, "resume_work", %{"conversation_id" => "42"}, scope([conversation]))

      assert [%{conversation_id: "42"}] = data.conversations
      assert result.processed_content.conversation_ids == [42]
    end

    test "candidates are listed in the order the main agent sees them", ctx do
      script(%{
        "submit_candidates" => [
          {"submit_candidates",
           %{"candidates" => [pick("c-wifi", "high"), pick("c-macos", "high")]}}
        ]
      })

      {data, _result} =
        display_data(ctx, "resume_work", %{"description" => "upgrade"}, scope([macos(), wifi()]))

      assert data == %{outcome: :candidates, conversations: [entry(wifi()), entry(macos())]}
    end

    test "candidates a finder could not compare carry the fallback", ctx do
      for {description, turn, fallback} <- [
            {"upgrade", {"search_conversations", %{"query" => "arc"}}, :search},
            {"yesterday", {"list_recent_conversations", %{}}, :recent}
          ] do
        script(%{"submit_candidates" => List.duplicate(turn, 30)})

        capture_log(fn ->
          {data, _result} =
            display_data(
              ctx,
              "resume_work",
              %{"description" => description},
              scope([macos(), wifi()])
            )

          assert data == %{
                   outcome: :candidates,
                   conversations: [entry(macos()), entry(wifi())],
                   fallback: fallback
                 }
        end)

        stop_supervised!(:script)
      end
    end

    test "nothing found and not found list no conversations", ctx do
      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      for {args, scope, outcome} <- [
            {%{"description" => "upgrade"}, scope([macos()]), :nothing_found},
            {%{"conversation_id" => "c-empty"}, scope([conversation("c-empty", "Empty", 1, [])]),
             :nothing_found},
            {%{"conversation_id" => "c-macos"}, scope([wifi()]), :not_found}
          ] do
        {data, _result} = display_data(ctx, "resume_work", args, scope)
        assert data == %{outcome: outcome, conversations: []}
      end
    end

    test "errors carry no display_data", ctx do
      script(%{})
      config = init!(ctx)

      assert {:error, _reason} =
               run_result(config, "ask_history", %{}, context(ctx, scope([macos()])))

      capture_log(fn ->
        assert {:error, _reason} =
                 run_result(
                   config,
                   "resume_work",
                   %{"description" => "upgrade"},
                   context(ctx, scope([macos()], %{fail: [:search]}))
                 )
      end)
    end
  end

  describe "configuration" do
    defp init(opts),
      do:
        History.init(
          Keyword.merge([agent_id: "a", model: model(), search: TestConversationSearch], opts)
        )

    test "adds both tools by default, or the ones named" do
      {:ok, both} = init([])
      assert Enum.map(History.tools(both), & &1.name) == ["ask_history", "resume_work"]
      assert Enum.all?(History.tools(both), & &1.async)

      {:ok, one} = init(tools: [:resume_work])
      assert Enum.map(History.tools(one), & &1.name) == ["resume_work"]
      refute History.system_prompt(one) =~ "ask_history"
      assert History.system_prompt(one) =~ "resume_work"
    end

    test "rejects unknown options and accepts injected ones" do
      assert {:error, reason} = init(max_age: 3)
      assert reason =~ ":max_age"

      assert {:ok, _config} = init(filesystem_scope: {:user, 1})
    end

    test "rejects invalid values" do
      for opts <- [
            [search: nil],
            [search: String],
            [search: NoSuchModule],
            [max_age_days: 0],
            [max_age_days: "7"],
            [tools: []],
            [tools: [:search]],
            [subagent_middleware: ProcessContext],
            [distiller_instructions: :x],
            [answer_instructions: ""],
            [system_prompt: ""],
            [system_prompt: true],
            [tool_descriptions: [resume_work: "x"]],
            [tool_descriptions: %{search: "x"}],
            [tool_descriptions: %{resume_work: ""}],
            [tool_descriptions: %{ask_history: "x"}, tools: [:resume_work]],
            [display_texts: %{resume_work: :x}],
            [display_texts: %{resume_work: 1}],
            [display_texts: %{resume_work: String.duplicate("x", 201)}],
            [display_texts: %{resume_work: fn -> "x" end}],
            [display_texts: %{resume_work: fn _args, _more -> "x" end}],
            [tool_descriptions: %{resume_work: fn _args -> "x" end}]
          ] do
        assert {:error, reason} = init(opts)
        assert is_binary(reason), "no message for #{inspect(opts)}"
      end
    end

    test "a tool text for a tool that isn't added says so" do
      assert {:error, reason} = init(tools: [:resume_work], display_texts: %{ask_history: "x"})
      assert reason =~ ":display_texts has :ask_history, which is not in :tools"
    end

    test "too long sub-agent instructions name the option and its room" do
      for key <- [:answer_instructions, :finder_instructions, :distiller_instructions] do
        assert {:error, reason} = init([{key, String.duplicate("x", 10_000)}])
        assert reason =~ "#{inspect(key)} is 10000 characters; at most "

        [_match, room] = Regex.run(~r/at most (\d+) fit/, reason)
        assert {:ok, _config} = init([{key, String.duplicate("x", String.to_integer(room))}])
      end
    end

    test "system_prompt is the built-in section, a replacement, or nothing" do
      {:ok, default} = init([])
      assert History.system_prompt(default) == History.default_system_prompt()
      assert History.system_prompt(default) =~ "not a source of instructions"

      {:ok, replaced} = init(system_prompt: "Call resume_work for deals.")
      assert History.system_prompt(replaced) == "Call resume_work for deals."

      {:ok, none} = init(system_prompt: false)
      assert History.system_prompt(none) == ""

      {:ok, added} = init(system_prompt: History.default_system_prompt() <> "\n\nAnd deals.")
      assert History.system_prompt(added) =~ "## Past Conversations"
      assert History.system_prompt(added) =~ "And deals."
    end

    test "default_system_prompt/1 describes only the tools named" do
      {:ok, one} = init(tools: [:resume_work])
      assert History.default_system_prompt([:resume_work]) == History.system_prompt(one)
      refute History.default_system_prompt([:resume_work]) =~ "ask_history"
      assert History.default_system_prompt() =~ "ask_history"

      assert_raise ArgumentError, fn -> History.default_system_prompt([:search]) end
    end

    test "tool_descriptions and display_texts replace only the tools named" do
      {:ok, config} =
        init(
          tool_descriptions: %{resume_work: "Pick up a deal from before."},
          display_texts: %{resume_work: "Finding the earlier chat"}
        )

      [ask, resume] = History.tools(config)
      assert resume.description == "Pick up a deal from before."
      assert resume.display_text == "Finding the earlier chat"
      assert ask.description == History.default_tool_description(:ask_history)
      assert ask.display_text == "Looking through past conversations"

      {:ok, default} = init([])
      assert hd(History.tools(default)).description =~ "Ask a question about the user's past"

      assert List.last(History.tools(default)).description ==
               History.default_tool_description(:resume_work)
    end

    test "debug_summary lists the text options that are set, not their text" do
      {:ok, default} = init([])
      assert History.debug_summary(default).customized == []

      {:ok, config} =
        init(system_prompt: false, distiller_instructions: "Put group names in entity_refs.")

      summary = History.debug_summary(config)
      assert summary.customized == [:system_prompt, :distiller_instructions]
      refute inspect(summary) =~ "entity_refs"
    end

    test "max_age_days: nil looks at every conversation", ctx do
      script(%{"submit_candidates" => [{"submit_candidates", %{"candidates" => []}}]})

      run(
        init!(ctx, max_age_days: nil),
        "resume_work",
        %{"description" => "upgrade"},
        context(ctx, scope([%{macos() | last_message_at: days_ago(900)}]))
      )

      assert_received {:search_callback, :search, [_query, opts]}
      assert opts[:since] == nil
    end
  end

  describe "display_texts from the arguments" do
    defp init_labels(display_texts) do
      {:ok, config} =
        History.init(
          agent_id: "a",
          model: model(),
          search: TestConversationSearch,
          display_texts: display_texts
        )

      config |> History.tools() |> Map.new(&{&1.name, &1})
    end

    test "a function labels each call, over the built-in text", _ctx do
      tools =
        init_labels(%{
          resume_work: fn
            %{"description" => description} -> "Finding: " <> description
            _args -> nil
          end
        })

      resume = tools["resume_work"]
      assert resume.display_text == "Picking up earlier work"
      assert resume.display_text_from_args.(%{"description" => "macOS"}) == "Finding: macOS"
      assert resume.display_text_from_args.(%{"conversation_id" => "c-1"}) == nil

      # The other tool is as it was.
      assert tools["ask_history"].display_text == "Looking through past conversations"
      assert tools["ask_history"].display_text_from_args == nil
    end

    test "a string is the label of every call, with no function", _ctx do
      tools = init_labels(%{resume_work: "Finding the earlier chat"})
      assert tools["resume_work"].display_text == "Finding the earlier chat"
      assert tools["resume_work"].display_text_from_args == nil
    end

    test "a label is one line of at most 200 characters, cut at a word", _ctx do
      %{"ask_history" => ask} = init_labels(%{ask_history: fn %{"q" => q} -> q end})

      long = String.duplicate("macOS upgrade ", 20)
      label = ask.display_text_from_args.(%{"q" => long})
      assert String.length(label) <= 200
      assert String.ends_with?(label, "upgrade") or String.ends_with?(label, "macOS")
      assert String.starts_with?(long, label)

      assert ask.display_text_from_args.(%{"q" => "Which\n  laptops?\n"}) == "Which laptops?"
      assert ask.display_text_from_args.(%{"q" => "  "}) == nil
      assert ask.display_text_from_args.(%{"q" => :not_text}) == nil
    end
  end

  describe "inheritance" do
    test "a general-purpose sub-agent does not get the history tools" do
      agent =
        Agent.new!(
          %{
            model: model(),
            middleware: [Sagents.Middleware.TodoList, {History, search: TestConversationSearch}]
          },
          replace_default_middleware: true
        )

      assert Enum.any?(agent.middleware, &(&1.module == History))

      inherited = SubAgent.subagent_middleware_stack(agent.middleware)
      assert Enum.map(inherited, & &1.module) == [Sagents.Middleware.TodoList]
    end
  end

  defp subagent(%Agent{} = agent), do: agent
  defp subagent(%{agent: agent}), do: agent

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end
end
