defmodule Sagents.Middleware.ConversationTitleIntegrationTest do
  use Sagents.BaseCase, async: false
  use Mimic

  import ExUnit.CaptureLog

  alias Sagents.{Agent, AgentServer, State}
  alias Sagents.Middleware.ConversationTitle
  alias Sagents.Middleware.ProcessContext
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Message
  alias LangChain.Message.ContentPart

  # Because we are mocking ChatAnthropic and it is being executed by the
  # AgentServer -> Task, we are making it global and running with `async:
  # false`.
  setup :set_mimic_global

  setup do
    start_supervised({Phoenix.PubSub, name: :langchain_pubsub})
    :ok
  end

  defp create_agent_with_title_middleware(opts \\ []) do
    chat_model = Keyword.get(opts, :chat_model, mock_model())
    fallbacks = Keyword.get(opts, :fallbacks, [])
    agent_id = Keyword.get(opts, :agent_id, "test-agent-#{System.unique_integer([:positive])}")

    middleware_config = [
      chat_model: chat_model,
      fallbacks: fallbacks,
      callbacks: Keyword.get(opts, :callbacks, [])
    ]

    Agent.new!(
      %{
        agent_id: agent_id,
        model: mock_model(),
        base_system_prompt: "Test agent",
        middleware:
          Keyword.get(opts, :middleware_before, []) ++
            [{ConversationTitle, middleware_config}]
      },
      replace_default_middleware: true
    )
  end

  defp start_server!(agent) do
    {:ok, server_pid} =
      AgentServer.start_link(
        agent: agent,
        name: AgentServer.get_name(agent.agent_id),
        pubsub: {Phoenix.PubSub, :langchain_pubsub}
      )

    server_pid
  end

  describe "title chain identity" do
    test "the title chain's custom_context carries the agent's identity" do
      test_pid = self()

      handler = %{
        on_message_processed: fn chain, _message ->
          send(test_pid, {:title_context, chain.custom_context})
        end
      }

      agent = create_agent_with_title_middleware(callbacks: [handler])

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent.agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub},
          conversation_id: "conv-title-1"
        )

      AgentServer.subscribe(agent.agent_id)

      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "What's the weather today?"}]} ->
            {:ok, [Message.new_assistant!("The weather is balmy and icky.")]}

          _title_request ->
            {:ok, [Message.new_assistant!("Asking about the weather")]}
        end
      end)

      :ok =
        AgentServer.add_message(agent.agent_id, Message.new_user!("What's the weather today?"))

      assert_receive {:agent, {:conversation_title_generated, _title, _agent_id}}, 500
      assert_received {:title_context, context}

      [user_message] =
        agent.agent_id
        |> AgentServer.get_state()
        |> Map.fetch!(:messages)
        |> Enum.filter(&(&1.role == :user))

      assert context.agent_id == agent.agent_id
      assert context.conversation_id == "conv-title-1"
      assert context.user_request_seq >= 1
      assert context.user_request_seq == user_message.metadata[:user_request_seq]
    end
  end

  describe "title task process context" do
    test "the title chain runs with the agent's ProcessContext" do
      test_pid = self()
      Process.put(:title_test_tenant, "tenant-42")

      # ProcessContext captures :title_test_tenant here, in the caller.
      agent =
        create_agent_with_title_middleware(
          middleware_before: [{ProcessContext, keys: [:title_test_tenant]}]
        )

      start_server!(agent)
      AgentServer.subscribe(agent.agent_id)

      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "What's the weather today?"}]} ->
            {:ok, [Message.new_assistant!("The weather is balmy and icky.")]}

          _title_request ->
            send(test_pid, {:title_tenant, Process.get(:title_test_tenant)})
            {:ok, [Message.new_assistant!("Asking about the weather")]}
        end
      end)

      :ok =
        AgentServer.add_message(agent.agent_id, Message.new_user!("What's the weather today?"))

      assert_receive {:agent, {:conversation_title_generated, _title, _agent_id}}, 500
      assert_received {:title_tenant, "tenant-42"}
    end
  end

  describe "title generation failure" do
    # The task reports a failure to the AgentServer, which routes it to
    # handle_message/3. Tracing the server's mailbox shows the message arriving
    # there, rather than in the agent's execution task that ran before_model.
    # The server is linked to the test process, so the trace ends with the test.
    defp trace_server_receives(server_pid) do
      :erlang.trace(server_pid, true, [:receive])
    end

    test "a crash in the title model reaches the AgentServer" do
      agent = create_agent_with_title_middleware()
      server_pid = start_server!(agent)
      trace_server_receives(server_pid)

      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "What's the weather today?"}]} ->
            {:ok, [Message.new_assistant!("The weather is balmy and icky.")]}

          _title_request ->
            throw(:title_model_crashed)
        end
      end)

      log =
        capture_log(fn ->
          :ok =
            AgentServer.add_message(
              agent.agent_id,
              Message.new_user!("What's the weather today?")
            )

          assert_receive {:trace, ^server_pid, :receive,
                          {:middleware_message, ConversationTitle,
                           {:title_generation_failed, {:throw, :title_model_crashed}}}},
                         1_000

          # Synchronous call: handle_message/3 has run once this returns.
          state = AgentServer.get_state(agent.agent_id)
          assert State.get_metadata(state, "conversation_title") == nil
        end)

      assert log =~ "Title generation failed"
    end

    test "an exception building the title chain reaches the AgentServer" do
      # Not a chat model struct, so TextToTitleChain.new!/1 raises in the task.
      agent = create_agent_with_title_middleware(chat_model: :not_a_chat_model)
      server_pid = start_server!(agent)
      trace_server_receives(server_pid)

      stub(ChatAnthropic, :call, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("The weather is balmy and icky.")]}
      end)

      log =
        capture_log(fn ->
          :ok =
            AgentServer.add_message(
              agent.agent_id,
              Message.new_user!("What's the weather today?")
            )

          assert_receive {:trace, ^server_pid, :receive,
                          {:middleware_message, ConversationTitle,
                           {:title_generation_failed, %LangChain.LangChainError{}}}},
                         1_000

          state = AgentServer.get_state(agent.agent_id)
          assert State.get_metadata(state, "conversation_title") == nil
        end)

      assert log =~ "Title generation failed"
    end
  end

  describe "middleware integration with AgentServer" do
    test "full integration: generates title after user message" do
      # This test should verify the FULL integration flow:
      # 1. User sends a message to the agent
      # 2. Agent processes the message and responds
      # 3. ConversationTitle middleware detects it's a new conversation
      # 4. Middleware spawns async task to generate title
      # 5. Title is generated via LLM call and stored in metadata

      agent = create_agent_with_title_middleware()
      agent_id = agent.agent_id

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub}
        )

      AgentServer.subscribe(agent_id)
      AgentServer.subscribe(agent_id, :debug)

      # Made NOT LIVE here
      #
      # Mock ChatAnthropic responses here
      # - Mock the main agent's response to the user message
      # - Mock the ConversationTitle middleware's LLM call for title generation
      #
      # Expecting 2 calls using ChatAnthropic.
      # - FIRST request is for the answer to the weather question
      # - SECOND request is for the answer to the title
      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        # Pattern match on the last message to differentiate when it's the
        # user's message vs the request to generate a title.
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "What's the weather today?"}]} ->
            {:ok, [Message.new_assistant!("The weather is balmy and icky.")]}

          # For the generated conversation title response
          _other ->
            {:ok, [Message.new_assistant!("Asking about the weather")]}
        end
      end)

      # Send a user message through the proper API
      :ok = AgentServer.add_message(agent_id, Message.new_user!("What's the weather today?"))

      # Should receive broadcast debug event wrapped in {:agent, {:debug, event}} tuple
      assert_receive {:agent, {:debug, {:agent_state_update, _received_state}}}, 500

      # Should receive PubSub event of title generation (async Task, needs longer timeout)
      assert_receive {:agent, {:conversation_title_generated, title, _agent_id}}, 500
      assert title == "Asking about the weather"

      # Verify title was generated and stored
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "conversation_title") == "Asking about the weather"
    end

    test "the title chain's callbacks see the title model's finished message" do
      test_pid = self()

      handler = %{
        on_message_processed: fn _chain, message -> send(test_pid, {:title_message, message}) end
      }

      agent = create_agent_with_title_middleware(callbacks: [handler])
      agent_id = agent.agent_id

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub}
        )

      AgentServer.subscribe(agent_id)

      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "What's the weather today?"}]} ->
            {:ok, [Message.new_assistant!("The weather is balmy and icky.")]}

          _title_request ->
            {:ok, [Message.new_assistant!("Asking about the weather")]}
        end
      end)

      :ok = AgentServer.add_message(agent_id, Message.new_user!("What's the weather today?"))

      assert_receive {:agent, {:conversation_title_generated, _title, _agent_id}}, 500

      # Only the title chain carries the handler, so the agent's own reply never
      # reaches it.
      assert_received {:title_message, %Message{role: :assistant} = message}
      assert ContentPart.parts_to_string(message.content) == "Asking about the weather"
      refute_received {:title_message, _}
    end

    test "title generation failure doesn't break agent" do
      # Integration test: When the title generation LLM call fails,
      # the agent should continue working normally. TextToTitleChain will
      # return a fallback title, but the important thing is the agent doesn't crash.

      agent = create_agent_with_title_middleware()
      agent_id = agent.agent_id

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub}
        )

      AgentServer.subscribe(agent_id)
      AgentServer.subscribe(agent_id, :debug)

      # Mock ChatAnthropic responses:
      # - First call (agent response) succeeds
      # - Second call (title generation) fails
      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "Tell me a joke"}]} ->
            {:ok, [Message.new_assistant!("Why did the chicken cross the road?")]}

          # Title generation request fails
          _other ->
            {:error, "API timeout"}
        end
      end)

      # Send a user message
      :ok = AgentServer.add_message(agent_id, Message.new_user!("Tell me a joke"))

      # Wait for title generation event (will use fallback title)
      assert_receive {:agent, {:conversation_title_generated, fallback_title, _agent_id}}, 200

      # Verify fallback title was generated (TextToTitleChain returns "New topic" by default on error)
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "conversation_title") == fallback_title
      assert fallback_title == "New topic"

      # Verify agent is still functional - can send another message
      # Only 1 LLM call expected (no title generation since title exists)
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Another response")]}
      end)

      :ok = AgentServer.add_message(agent_id, Message.new_user!("Another question"))

      # Should NOT receive another title generation event
      # Builds in the delay as well
      refute_receive {:agent, {:conversation_title_generated, _title, _agent_id}}, 100
    end

    test "title generation skipped when title already exists" do
      # Integration test: When a title already exists in metadata,
      # the middleware should NOT generate a new title

      agent = create_agent_with_title_middleware()
      agent_id = agent.agent_id

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub}
        )

      AgentServer.subscribe(agent_id)
      AgentServer.subscribe(agent_id, :debug)

      # Pre-populate the conversation with an existing title by sending a middleware message
      existing_title = "Existing Conversation Title"

      AgentServer.notify_middleware(
        agent_id,
        ConversationTitle,
        {:title_generated, existing_title}
      )

      # Synchronize: ensure the middleware message has been processed
      _state = AgentServer.get_state(agent_id)

      # Mock only ONE ChatAnthropic call - for the agent's response
      # No second call should happen for title generation (verifies middleware skips title gen)
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Sure, I can help with that.")]}
      end)

      # Send a user message
      :ok = AgentServer.add_message(agent_id, Message.new_user!("Can you help me?"))

      # Should NOT receive a title generation event (key assertion: middleware didn't trigger)
      # Builds in the delay as well
      refute_receive {:agent, {:conversation_title_generated, _title, _agent_id}}, 100

      # Verify title is still the original one (not regenerated)
      final_state = AgentServer.get_state(agent_id)
      assert State.get_metadata(final_state, "conversation_title") == existing_title
    end

    test "a title delivered while the run is going is kept when the run ends" do
      agent = create_agent_with_title_middleware()
      agent_id = agent.agent_id
      test_pid = self()

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub}
        )

      AgentServer.subscribe(agent_id)

      # The agent's own call waits until the title is in, so the run ends after
      # the title was delivered.
      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "Hello!"}]} ->
            send(test_pid, {:agent_call_waiting, self()})

            receive do
              :finish -> {:ok, [Message.new_assistant!("Hi there!")]}
            end

          _title_request ->
            {:ok, [Message.new_assistant!("Greeting")]}
        end
      end)

      :ok = AgentServer.add_message(agent_id, Message.new_user!("Hello!"))

      assert_receive {:agent_call_waiting, agent_call}, 1_000
      assert_receive {:agent, {:conversation_title_generated, "Greeting", _agent_id}}, 1_000

      assert State.get_metadata(AgentServer.get_state(agent_id), "conversation_title") ==
               "Greeting"

      send(agent_call, :finish)
      assert_receive {:agent, {:status_changed, :idle, nil}}, 1_000

      assert State.get_metadata(AgentServer.get_state(agent_id), "conversation_title") ==
               "Greeting"
    end

    test "only first message triggers title generation" do
      # Integration test: In a new conversation with multiple messages,
      # only the first message should trigger title generation

      agent = create_agent_with_title_middleware()
      agent_id = agent.agent_id

      {:ok, _server_pid} =
        AgentServer.start_link(
          agent: agent,
          name: AgentServer.get_name(agent_id),
          pubsub: {Phoenix.PubSub, :langchain_pubsub}
        )

      AgentServer.subscribe(agent_id)
      AgentServer.subscribe(agent_id, :debug)

      # First message: expect 2 calls (agent response + title generation)
      expect(ChatAnthropic, :call, 2, fn _model, messages, _tools ->
        case List.last(messages) do
          %Message{content: [%ContentPart{content: "Hello!"}]} ->
            {:ok, [Message.new_assistant!("Hi there!")]}

          _other ->
            {:ok, [Message.new_assistant!("Initial Greeting Conversation")]}
        end
      end)

      # Send first user message
      :ok = AgentServer.add_message(agent_id, Message.new_user!("Hello!"))

      # Wait for title generation event (key signal: middleware triggered)
      assert_receive {:agent, {:conversation_title_generated, title, _agent_id}}, 200
      assert title == "Initial Greeting Conversation"

      # Verify title was stored
      state = AgentServer.get_state(agent_id)
      assert State.get_metadata(state, "conversation_title") == "Initial Greeting Conversation"

      # Second message: expect only 1 call (agent response only, no title generation)
      # This mock expectation proves the middleware didn't try to generate a title
      expect(ChatAnthropic, :call, 1, fn _model, _messages, _tools ->
        {:ok, [Message.new_assistant!("Sure, how can I help?")]}
      end)

      # Send second user message
      :ok = AgentServer.add_message(agent_id, Message.new_user!("Can you help me?"))

      # Should NOT receive another title generation event (key assertion)
      # Builds in the delay as well
      refute_receive {:agent, {:conversation_title_generated, _title, _agent_id}}, 100

      # Verify title is unchanged (no regeneration)
      final_state = AgentServer.get_state(agent_id)

      assert State.get_metadata(final_state, "conversation_title") ==
               "Initial Greeting Conversation"
    end
  end
end
