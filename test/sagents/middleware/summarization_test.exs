defmodule Sagents.Middleware.SummarizationTest do
  use Sagents.BaseCase, async: true
  use Mimic

  alias Sagents.Middleware.Summarization
  alias Sagents.State
  alias LangChain.Message
  alias LangChain.Message.ContentPart
  alias LangChain.Message.ToolCall
  alias LangChain.Message.ToolResult
  alias LangChain.ChatModels.ChatOpenAI
  alias LangChain.LangChainError

  setup do
    %{agent_id: generate_test_agent_id()}
  end

  describe "init/1" do
    test "uses default configuration" do
      assert {:ok, config} = Summarization.init([])
      assert config.max_tokens_before_summary == 170_000
      assert config.messages_to_keep == 6
      assert is_function(config.token_counter, 1)
      assert is_binary(config.summary_prompt)
    end

    test "accepts custom configuration" do
      model = ChatOpenAI.new!(%{model: "gpt-4", stream: false})

      opts = [
        model: model,
        max_tokens_before_summary: 100_000,
        messages_to_keep: 10,
        token_counter: fn _msgs -> 1000 end
      ]

      assert {:ok, config} = Summarization.init(opts)
      assert config.model == model
      assert config.max_tokens_before_summary == 100_000
      assert config.messages_to_keep == 10
      assert config.token_counter.([]) == 1000
    end

    test "callbacks default to none and are kept when given" do
      assert {:ok, %{callbacks: []}} = Summarization.init([])

      handler = %{on_llm_token_usage: fn _chain, _usage -> :ok end}
      assert {:ok, %{callbacks: [^handler]}} = Summarization.init(callbacks: [handler])
    end
  end

  describe "before_model/2" do
    test "returns state unchanged when under token threshold", %{agent_id: agent_id} do
      messages = [
        Message.new_system!("You are helpful"),
        Message.new_user!("Hello"),
        Message.new_assistant!("Hi there!")
      ]

      state = State.new!(%{agent_id: agent_id, messages: messages})

      config = %{
        max_tokens_before_summary: 1_000_000,
        messages_to_keep: 6,
        token_counter: fn _msgs -> 100 end
      }

      assert {:ok, ^state} = Summarization.before_model(state, config)
    end

    test "returns state unchanged when messages is empty", %{agent_id: agent_id} do
      state = State.new!(%{agent_id: agent_id, messages: []})

      config = %{
        max_tokens_before_summary: 1000,
        messages_to_keep: 6,
        token_counter: fn _msgs -> 0 end
      }

      assert {:ok, ^state} = Summarization.before_model(state, config)
    end

    test "returns state unchanged when messages is nil", %{agent_id: agent_id} do
      state = State.new!(%{agent_id: agent_id})

      config = %{
        max_tokens_before_summary: 1000,
        messages_to_keep: 6,
        token_counter: fn _msgs -> 0 end
      }

      assert {:ok, ^state} = Summarization.before_model(state, config)
    end

    test "keeps all messages when no safe cutoff point found", %{agent_id: agent_id} do
      # Create scenario where all recent messages are assistant+tool pairs
      tool_call =
        ToolCall.new!(%{
          call_id: "call_1",
          name: "search",
          arguments: %{"q" => "test"}
        })

      messages = [
        Message.new_system!("System"),
        Message.new_user!("Search for something"),
        Message.new_assistant!(%{tool_calls: [tool_call]}),
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{tool_call_id: "call_1", name: "search", content: "Results"})
          ]
        })
      ]

      state = State.new!(%{agent_id: agent_id, messages: messages})

      config = %{
        model: nil,
        max_tokens_before_summary: 10,
        # Keep 2 messages, would need to cut between assistant and tool
        messages_to_keep: 2,
        summary_prompt: "Summarize",
        token_counter: fn _msgs -> 1000 end
      }

      # Should keep all messages since we can't safely cut the assistant+tool pair
      assert {:ok, result_state} = Summarization.before_model(state, config)
      assert result_state.messages == messages
    end
  end

  describe "token counting" do
    test "counts tokens for simple text messages" do
      messages = [
        Message.new_user!("Hello world"),
        Message.new_assistant!("Hi there, how can I help you today?")
      ]

      {:ok, config} = Summarization.init([])

      tokens = config.token_counter.(messages)
      # Should be roughly proportional to text length
      assert tokens > 0
      assert tokens < 100
    end

    test "counts tokens for messages with tool calls" do
      tool_call =
        ToolCall.new!(%{
          call_id: "call_1",
          name: "calculator",
          arguments: %{"expression" => "2 + 2"}
        })

      messages = [
        Message.new_assistant!(%{tool_calls: [tool_call]})
      ]

      {:ok, config} = Summarization.init([])

      tokens = config.token_counter.(messages)
      # Tool calls add extra tokens
      assert tokens > 10
    end

    test "counts tokens for messages with tool results" do
      messages = [
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{
              tool_call_id: "call_1",
              name: "calculator",
              content: "The result is 4"
            })
          ]
        })
      ]

      {:ok, config} = Summarization.init([])
      tokens = config.token_counter.(messages)
      assert tokens > 10
    end

    test "counts tokens for ContentPart messages" do
      message =
        Message.new_user!([
          Message.ContentPart.new!(%{type: :text, content: "Look at this image"}),
          Message.ContentPart.new!(%{type: :image_url, url: "http://example.com/image.jpg"})
        ])

      {:ok, config} = Summarization.init([])
      tokens = config.token_counter.([message])

      # Text + image should be substantial
      assert tokens > 100
    end
  end

  describe "safe cutoff detection" do
    test "cuts before an assistant with tool calls, keeping the pair intact", %{
      agent_id: agent_id
    } do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Summary")]}
      end)

      {:ok, config} = summarizing_config(messages_to_keep: 3)

      tool_call =
        ToolCall.new!(%{
          call_id: "call_1",
          name: "search",
          arguments: %{"q" => "test"}
        })

      # The target cutoff lands on the assistant with tool_calls, so the whole
      # tool cycle stays on the kept side.
      messages = [
        Message.new_system!("System"),
        Message.new_user!("Message 1"),
        Message.new_assistant!("Response 1"),
        Message.new_user!("Message 2"),
        Message.new_assistant!(%{tool_calls: [tool_call]}),
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{tool_call_id: "call_1", name: "search", content: "Results"})
          ]
        }),
        Message.new_user!("Recent message")
      ]

      state = State.new!(%{agent_id: agent_id, messages: messages})

      assert {:ok, %State{messages: updated}} = Summarization.before_model(state, config)

      assert [
               %Message{role: :system},
               %Message{role: :user},
               %Message{role: :assistant},
               %Message{role: :assistant, tool_calls: [%ToolCall{call_id: "call_1"}]},
               %Message{role: :tool} = kept_result,
               %Message{role: :user}
             ] = updated

      assert [%ToolResult{tool_call_id: "call_1"}] = kept_result.tool_results
    end

    test "summarizes a completed tool cycle as a unit", %{agent_id: agent_id} do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Summary")]}
      end)

      {:ok, config} = summarizing_config(messages_to_keep: 2)

      tool_call =
        ToolCall.new!(%{
          call_id: "call_1",
          name: "search",
          arguments: %{"q" => "test"}
        })

      # The target cutoff lands after the tool result, so the call and its
      # result go into the summary together.
      messages = [
        Message.new_system!("System"),
        Message.new_user!("Search request"),
        Message.new_assistant!(%{tool_calls: [tool_call]}),
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{tool_call_id: "call_1", name: "search", content: "Results"})
          ]
        }),
        Message.new_user!("Thanks!"),
        Message.new_assistant!("You're welcome!")
      ]

      state = State.new!(%{agent_id: agent_id, messages: messages})

      assert {:ok, %State{messages: updated}} = Summarization.before_model(state, config)

      assert [
               %Message{role: :system},
               %Message{role: :user},
               %Message{role: :assistant},
               %Message{role: :user} = kept_user,
               %Message{role: :assistant} = kept_assistant
             ] = updated

      assert ContentPart.parts_to_string(kept_user.content) == "Thanks!"
      assert ContentPart.parts_to_string(kept_assistant.content) == "You're welcome!"
    end
  end

  describe "summarization execution" do
    test "registers callbacks on the summary chain", %{agent_id: agent_id} do
      usage = LangChain.TokenUsage.new!(%{input: 500, output: 40})

      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "Summary of the earlier conversation",
             metadata: %{usage: usage}
           })
         ]}
      end)

      test_pid = self()

      handler = %{
        on_message_processed: fn _chain, message -> send(test_pid, {:processed, message}) end,
        on_llm_token_usage: fn _chain, usage -> send(test_pid, {:usage, usage}) end
      }

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 2,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end,
          callbacks: [handler]
        )

      state = State.new!(%{agent_id: agent_id, messages: over_threshold_conversation()})

      assert {:ok, %State{}} = Summarization.before_model(state, config)

      assert_received {:processed, %Message{role: :assistant} = processed}

      assert ContentPart.parts_to_string(processed.content) ==
               "Summary of the earlier conversation"

      assert_received {:usage, ^usage}
      refute_received {:processed, _}
    end

    test "the summary chain carries the agent's identity in custom_context", %{
      agent_id: agent_id
    } do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Summary of the earlier conversation")]}
      end)

      test_pid = self()

      handler = %{
        on_message_processed: fn chain, _message ->
          send(test_pid, {:custom_context, chain.custom_context})
        end
      }

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 2,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end,
          callbacks: [handler]
        )

      state =
        State.new!(%{
          agent_id: agent_id,
          conversation_id: "conv-77",
          user_request_seq: 4,
          messages: over_threshold_conversation()
        })

      assert {:ok, %State{}} = Summarization.before_model(state, config)

      assert_received {:custom_context, context}
      assert context.agent_id == agent_id
      assert context.conversation_id == "conv-77"
      assert context.user_request_seq == 4
    end

    test "callbacks are not called when under the threshold", %{agent_id: agent_id} do
      test_pid = self()
      handler = %{on_message_processed: fn _chain, msg -> send(test_pid, {:processed, msg}) end}

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          max_tokens_before_summary: 1_000_000,
          callbacks: [handler]
        )

      state = State.new!(%{agent_id: agent_id, messages: over_threshold_conversation()})

      assert {:ok, ^state} = Summarization.before_model(state, config)
      refute_received {:processed, _}
    end

    test "replaces older messages with an LLM summary when over threshold", %{agent_id: agent_id} do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Summary of the earlier conversation")]}
      end)

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 2,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end
        )

      messages = over_threshold_conversation()
      state = State.new!(%{agent_id: agent_id, messages: messages})

      assert {:ok, %State{messages: updated}} = Summarization.before_model(state, config)

      # [system | summary user/assistant pair | the messages_to_keep tail]
      assert [
               %Message{role: :system} = system,
               %Message{role: :user},
               %Message{role: :assistant} = summary,
               %Message{role: :user} = kept_user,
               %Message{role: :assistant} = kept_assistant
             ] = updated

      assert system == List.first(messages)
      assert ContentPart.parts_to_string(summary.content) == "Summary of the earlier conversation"
      assert kept_user == Enum.at(messages, 5)
      assert kept_assistant == Enum.at(messages, 6)
    end

    test "the summary messages are flagged and carry the summarizer's usage", %{
      agent_id: agent_id
    } do
      usage = LangChain.TokenUsage.new!(%{input: 500, output: 40})

      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok,
         [
           Message.new_assistant!(%{
             content: "Summary of the earlier conversation",
             metadata: %{usage: usage}
           })
         ]}
      end)

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 2,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end
        )

      state = State.new!(%{agent_id: agent_id, messages: over_threshold_conversation()})

      assert {:ok, %State{messages: [_system, summary_user, summary_assistant | _kept]}} =
               Summarization.before_model(state, config)

      assert %Message{role: :user, metadata: %{summary: true}} = summary_user

      assert %Message{
               role: :assistant,
               metadata: %{summary: true, usage: %LangChain.TokenUsage{input: 500, output: 40}}
             } = summary_assistant

      refute Sagents.UserRequest.final_answer?(summary_assistant)
    end

    test "keeps every message when the summarizing LLM fails", %{agent_id: agent_id} do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:error, LangChainError.exception(type: "api_error", message: "summarizer unavailable")}
      end)

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 2,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end
        )

      messages = over_threshold_conversation()
      state = State.new!(%{agent_id: agent_id, messages: messages})

      assert {:ok, %State{messages: ^messages}} = Summarization.before_model(state, config)
    end

    test "keeps an assistant tool call with its result instead of orphaning the result", %{
      agent_id: agent_id
    } do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Summary of the earlier conversation")]}
      end)

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 2,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end
        )

      tool_call = ToolCall.new!(%{call_id: "call_1", name: "search", arguments: %{"q" => "test"}})

      # The target cutoff (count - messages_to_keep) lands exactly between the
      # assistant's tool call and its result. Cutting there orphans the kept
      # result — providers reject tool outputs with no matching call, so the
      # cut must move back to keep the pair together.
      messages = [
        Message.new_system!("You are helpful"),
        Message.new_user!("First question"),
        Message.new_assistant!("First answer"),
        Message.new_user!("Search for something"),
        Message.new_assistant!(%{tool_calls: [tool_call]}),
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{tool_call_id: "call_1", name: "search", content: "Results"})
          ]
        }),
        Message.new_user!("What did you find?")
      ]

      state = State.new!(%{agent_id: agent_id, messages: messages})

      assert {:ok, %State{messages: updated}} = Summarization.before_model(state, config)

      assert [
               %Message{role: :system},
               %Message{role: :user},
               %Message{role: :assistant},
               %Message{role: :assistant, tool_calls: [%ToolCall{call_id: "call_1"}]},
               %Message{role: :tool} = kept_result,
               %Message{role: :user}
             ] = updated

      assert [%ToolResult{tool_call_id: "call_1"}] = kept_result.tool_results
    end

    test "never cuts between consecutive tool results from parallel tool calls", %{
      agent_id: agent_id
    } do
      stub(ChatOpenAI, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Summary of the earlier conversation")]}
      end)

      {:ok, config} =
        Summarization.init(
          model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
          messages_to_keep: 3,
          max_tokens_before_summary: 100,
          token_counter: fn _msgs -> 1_000 end
        )

      call_a = ToolCall.new!(%{call_id: "call_a", name: "search", arguments: %{"q" => "a"}})
      call_b = ToolCall.new!(%{call_id: "call_b", name: "search", arguments: %{"q" => "b"}})

      # The target cutoff lands between the two tool results. The message
      # before the cut is a tool result (not an assistant), so the pre-fix
      # algorithm called this cut safe — orphaning the second result.
      messages = [
        Message.new_system!("You are helpful"),
        Message.new_user!("Search two things"),
        Message.new_assistant!(%{tool_calls: [call_a, call_b]}),
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{tool_call_id: "call_a", name: "search", content: "A results"})
          ]
        }),
        Message.new_tool_result!(%{
          tool_results: [
            ToolResult.new!(%{tool_call_id: "call_b", name: "search", content: "B results"})
          ]
        }),
        Message.new_user!("Now compare them"),
        Message.new_assistant!("Comparison")
      ]

      state = State.new!(%{agent_id: agent_id, messages: messages})

      assert {:ok, %State{messages: updated}} = Summarization.before_model(state, config)

      assert [
               %Message{role: :system},
               %Message{role: :user},
               %Message{role: :assistant},
               %Message{
                 role: :assistant,
                 tool_calls: [%ToolCall{call_id: "call_a"}, %ToolCall{call_id: "call_b"}]
               },
               %Message{role: :tool} = result_a,
               %Message{role: :tool} = result_b,
               %Message{role: :user},
               %Message{role: :assistant}
             ] = updated

      assert [%ToolResult{tool_call_id: "call_a"}] = result_a.tool_results
      assert [%ToolResult{tool_call_id: "call_b"}] = result_b.tool_results
    end
  end

  describe "configuration validation" do
    test "accepts valid messages_to_keep values" do
      assert {:ok, config} = Summarization.init(messages_to_keep: 0)
      assert config.messages_to_keep == 0

      assert {:ok, config} = Summarization.init(messages_to_keep: 20)
      assert config.messages_to_keep == 20
    end

    test "accepts valid max_tokens_before_summary values" do
      assert {:ok, config} = Summarization.init(max_tokens_before_summary: 1000)
      assert config.max_tokens_before_summary == 1000

      assert {:ok, config} = Summarization.init(max_tokens_before_summary: 500_000)
      assert config.max_tokens_before_summary == 500_000
    end

    test "accepts custom token counter function" do
      custom_counter = fn messages -> length(messages) * 100 end
      assert {:ok, config} = Summarization.init(token_counter: custom_counter)
      assert config.token_counter.([1, 2, 3]) == 300
    end
  end

  describe "edge cases" do
    test "handles empty message list", %{agent_id: agent_id} do
      state = State.new!(%{agent_id: agent_id, messages: []})
      {:ok, config} = Summarization.init([])

      assert {:ok, ^state} = Summarization.before_model(state, config)
    end

    test "handles state with only system message", %{agent_id: agent_id} do
      messages = [Message.new_system!("You are helpful")]
      state = State.new!(%{agent_id: agent_id, messages: messages})
      {:ok, config} = Summarization.init(max_tokens_before_summary: 10)

      # Token counter returns high value to trigger summarization
      config = %{config | token_counter: fn _msgs -> 1000 end}

      # Should keep the system message
      assert {:ok, result_state} = Summarization.before_model(state, config)
      assert result_state.messages != []
      assert List.first(result_state.messages).role == :system
    end

    test "handles messages with minimal content" do
      messages = [
        Message.new_user!("."),
        Message.new_assistant!(".")
      ]

      {:ok, config} = Summarization.init([])
      tokens = config.token_counter.(messages)

      # Should handle gracefully
      assert tokens >= 0
    end

    test "handles messages with very long content" do
      long_text = String.duplicate("word ", 10_000)
      messages = [Message.new_user!(long_text)]

      {:ok, config} = Summarization.init([])
      tokens = config.token_counter.(messages)

      # Should count substantial tokens for long text
      assert tokens > 1000
    end
  end

  # A config that always trips the token threshold, so `before_model/2` runs a
  # real (stubbed) compaction rather than short-circuiting.
  defp summarizing_config(opts) do
    Summarization.init(
      [
        model: ChatOpenAI.new!(%{model: "gpt-4", stream: false}),
        max_tokens_before_summary: 100,
        token_counter: fn _msgs -> 1_000 end
      ] ++ opts
    )
  end

  # Seven messages with an all-text tail so `find_safe_cutoff` (with
  # messages_to_keep: 2) lands cleanly: the first four get summarized, the last
  # two are preserved.
  defp over_threshold_conversation do
    [
      Message.new_system!("You are helpful"),
      Message.new_user!("First question"),
      Message.new_assistant!("First answer"),
      Message.new_user!("Second question"),
      Message.new_assistant!("Second answer"),
      Message.new_user!("Third question"),
      Message.new_assistant!("Third answer")
    ]
  end
end
