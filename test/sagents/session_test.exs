defmodule Sagents.SessionTest do
  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{AgentServer, AgentsDynamicSupervisor, Session}

  setup :set_mimic_global
  setup :verify_on_exit!

  setup_all do
    Mimic.copy(AgentServer)
    Mimic.copy(AgentsDynamicSupervisor)
    :ok
  end

  # ===========================================================================
  # Test doubles
  # ===========================================================================

  defmodule StubPersistence do
    @behaviour Sagents.AgentPersistence

    @impl true
    def persist_state(_scope, _state, _ctx), do: :ok

    @impl true
    def load_state(_scope, ctx) do
      send(self(), {:load_state_called, ctx})

      case Process.get(:stub_load_response, {:error, :not_found}) do
        {:error, :not_found} -> {:error, :not_found}
        {:ok, _payload} = ok -> ok
      end
    end
  end

  defmodule StubDisplayMessagePersistence do
    @behaviour Sagents.DisplayMessagePersistence

    @impl true
    def save_message(_scope, _message, _ctx), do: {:ok, []}
    @impl true
    def update_tool_status(_scope, _status, _tool_info, _ctx), do: {:ok, %{}}
    @impl true
    def resolve_tool_result(_scope, _tool_call_id, _result_content, _ctx), do: {:ok, %{}}
    @impl true
    def save_synthetic_message(_scope, _attrs, _ctx), do: {:ok, %{}}
  end

  # Minimal config struct used by the spy router.
  defmodule SpyConfig do
    defstruct [:scope, :conversation_id, :request_opts]
  end

  # Spy router — every call records what it received via the test pid and
  # returns a SpyConfig wrapping the inputs.
  defmodule SpyRouter do
    @behaviour Sagents.FactoryRouter

    @impl true
    def resolve(scope, conversation_id, request_opts) do
      test_pid = Process.get(:spy_test_pid)
      send(test_pid, {:router_resolve, scope, conversation_id, request_opts})

      case Process.get(:spy_router_response) do
        {:error, _reason} = err ->
          err

        _other ->
          factory =
            Process.get(:spy_factory_module, Sagents.SessionTest.HappyFactory)

          config = %Sagents.SessionTest.SpyConfig{
            scope: scope,
            conversation_id: conversation_id,
            request_opts: request_opts
          }

          {:ok, factory, config}
      end
    end
  end

  # Every conversation has the same saved state, holding one todo. Usable from
  # any process, unlike StubPersistence, so a real AgentServer can load it.
  defmodule SavedConversationPersistence do
    @behaviour Sagents.AgentPersistence

    @impl true
    def persist_state(_scope, _state, _ctx), do: :ok

    @impl true
    def load_state(_scope, _ctx) do
      state =
        Sagents.State.new!(%{
          todos: [%Sagents.Todo{id: "saved", content: "saved", status: :pending}]
        })

      {:ok, %{"state" => Sagents.Persistence.StateSerializer.serialize_state(state)}}
    end
  end

  defmodule HappyFactory do
    @behaviour Sagents.Factory

    @impl true
    def create_agent(agent_id, %Sagents.SessionTest.SpyConfig{} = config) do
      test_pid = Process.get(:spy_test_pid)
      send(test_pid, {:factory_called, agent_id, config})

      agent = %Sagents.Agent{
        agent_id: agent_id,
        model: nil,
        middleware: []
      }

      session_opts = Process.get(:happy_factory_session_opts, [])
      {:ok, agent, session_opts}
    end
  end

  defmodule LegacyShapeFactory do
    # Legacy single-arg shape — must trigger the migration error in
    # Sagents.Session.invoke_factory/3.
    def create_agent(opts) do
      agent = %Sagents.Agent{
        agent_id: Keyword.fetch!(opts, :agent_id),
        model: nil,
        middleware: []
      }

      {:ok, agent}
    end
  end

  defmodule ErrorFactory do
    @behaviour Sagents.Factory

    @impl true
    def create_agent(_agent_id, _config), do: {:error, :boom}
  end

  defmodule BadShapeFactory do
    @behaviour Sagents.Factory

    @impl true
    def create_agent(agent_id, _config) do
      agent = %Sagents.Agent{agent_id: agent_id, model: nil, middleware: []}
      {:ok, agent, :not_a_keyword_list}
    end
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  defp base_config(overrides \\ %{}) do
    Map.merge(
      %{
        factory_router: SpyRouter,
        agent_persistence: StubPersistence,
        display_message_persistence: StubDisplayMessagePersistence,
        pubsub: {Phoenix.PubSub, :test_pubsub},
        presence_module: FakePresence,
        inactivity_timeout: :timer.minutes(10),
        agent_id_fun: fn id -> "conversation-#{id}" end
      },
      overrides
    )
  end

  setup do
    Process.put(:spy_test_pid, self())
    on_exit(fn -> :ok end)
    :ok
  end

  # Config and state for the tests that boot a real agent rather than stubbing
  # the supervisor. Everything else in this file works against test doubles;
  # these exist because the tag has to survive a real init/1 to be believed.
  defp real_config do
    base_config(%{presence_module: Sagents.TestPresence})
  end

  defp real_state(conversation_id) do
    %{conversation_id: conversation_id, current_scope: :my_scope, sagents_subs: %{}}
  end

  defp unique_conversation_id, do: System.unique_integer([:positive])

  defp stub_supervisor_ok(captured_ref) do
    fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
    monitor_ref = make_ref()

    stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)

    # Subscriber.subscribe_to_agent calls AgentServer.subscribe to set up the
    # producer-side monitor. We don't have a live AgentServer in these tests,
    # so stub it to return a successful subscription tuple referencing our
    # fake pid.
    stub(AgentServer, :subscribe, fn _agent_id, _opts ->
      {:ok, fake_pid, monitor_ref}
    end)

    stub(AgentsDynamicSupervisor, :start_agent_sync, fn opts ->
      send(captured_ref, {:supervisor_config, opts})
      # After the start, simulate the agent being registered.
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      {:ok, fake_pid}
    end)

    fake_pid
  end

  # ===========================================================================
  # start/3
  # ===========================================================================

  describe "start/3" do
    test "consults the configured router on every call" do
      _fake_pid = stub_supervisor_ok(self())

      config = base_config()

      assert {:ok, %{conversation_id: 42}} = Session.start(config, 42, scope: :my_scope)

      assert_received {:router_resolve, :my_scope, 42, []}
    end

    test "forwards :request_opts verbatim to the router" do
      _fake_pid = stub_supervisor_ok(self())

      config = base_config()

      Session.start(config, 7,
        scope: :s,
        request_opts: [foo: :bar, conversation: %{id: 7, kind: "x"}]
      )

      assert_received {:router_resolve, :s, 7, [foo: :bar, conversation: %{id: 7, kind: "x"}]}
    end

    test "passes router-returned config verbatim to the factory (no merging)" do
      _fake_pid = stub_supervisor_ok(self())

      config = base_config()

      Session.start(config, 1, scope: :s, request_opts: [project_id: 123])

      assert_receive {:factory_called, agent_id, %SpyConfig{} = received_config}
      assert agent_id == "conversation-1"
      assert received_config.scope == :s
      assert received_config.conversation_id == 1
      assert received_config.request_opts == [project_id: 123]
    end

    test "passes a builder that repeats the router and factory from plain data" do
      _fake_pid = stub_supervisor_ok(self())

      Session.start(base_config(), 1, scope: :s, request_opts: [project_id: 123])

      assert_receive {:router_resolve, :s, 1, [project_id: 123]}
      assert_receive {:factory_called, "conversation-1", _config}
      assert_receive {:supervisor_config, opts}

      assert {Session, :build_start_opts, [build_args] = args} = opts[:builder]

      # The builder is stored in the child spec and run by other builds, so it
      # must not carry agent_id_fun or any other function.
      refute inspect(args, limit: :infinity) =~ "#Function"

      assert {:ok, built} = Session.build_start_opts(build_args)

      assert_receive {:router_resolve, :s, 1, [project_id: 123]}
      assert_receive {:factory_called, "conversation-1", _config}

      assert %Sagents.Agent{agent_id: "conversation-1"} = built[:agent]
      assert built[:agent_persistence] == StubPersistence
      refute Keyword.has_key?(built, :initial_subscribers)
      refute Keyword.has_key?(built, :pending_resume)
    end

    test "under :horde, keeps the built agent and state out of the start options" do
      _fake_pid = stub_supervisor_ok(self())
      stub(Sagents.ProcessSupervisor, :distribution_type, fn -> :horde end)

      assert {:ok, _info} = Session.start(base_config(), 3, scope: :s)

      # Built once in the caller, so router and factory errors still reach it.
      assert_receive {:factory_called, "conversation-3", _config}
      assert_receive {:supervisor_config, opts}

      refute Keyword.has_key?(opts, :agent)
      refute Keyword.has_key?(opts, :initial_state)
      assert is_reference(opts[:build_handoff])
      assert {Session, :build_start_opts, [build_args]} = opts[:builder]
      assert opts[:agent_id] == "conversation-3"
      assert opts[:agent_persistence] == StubPersistence

      # The builder supplies what the start options leave out.
      assert {:ok, built} = Session.build_start_opts(build_args)
      assert %Sagents.Agent{agent_id: "conversation-3"} = built[:agent]
      assert %Sagents.State{} = built[:initial_state]
    end

    test "under :horde, hands the caller's build to the start and removes it afterwards" do
      _fake_pid = stub_supervisor_ok(self())
      stub(Sagents.ProcessSupervisor, :distribution_type, fn -> :horde end)
      test_pid = self()

      # Stands in for AgentSupervisor.init/1 on this node: the entry is there
      # for the start to take.
      stub(AgentsDynamicSupervisor, :start_agent_sync, fn opts ->
        send(test_pid, {:handed_off, Sagents.BuildHandoff.take(opts[:build_handoff])})
        stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, self()} end)
        {:ok, self()}
      end)

      assert {:ok, _info} = Session.start(base_config(), 5, scope: :s)

      assert_receive {:handed_off, {:ok, build}}
      assert %Sagents.Agent{agent_id: "conversation-5"} = build[:agent]
      assert %Sagents.State{} = build[:initial_state]
      assert Keyword.keys(build) |> Enum.sort() == [:agent, :initial_state]
    end

    test "under :horde, removes an entry the start did not take" do
      stub(Sagents.ProcessSupervisor, :distribution_type, fn -> :horde end)
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)
      test_pid = self()

      # Horde placed the agent on another node, which did not take the entry.
      stub(AgentsDynamicSupervisor, :start_agent_sync, fn opts ->
        send(test_pid, {:handoff, opts[:build_handoff]})
        {:error, :boom}
      end)

      assert {:error, :boom} = Session.start(base_config(), 6, scope: :s)

      assert_receive {:handoff, handoff}
      assert :error = Sagents.BuildHandoff.take(handoff)
    end

    test "under :horde, removes the entry when the start raises" do
      stub(Sagents.ProcessSupervisor, :distribution_type, fn -> :horde end)
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)
      test_pid = self()

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn opts ->
        send(test_pid, {:handoff, opts[:build_handoff]})
        raise "start failed"
      end)

      assert_raise RuntimeError, "start failed", fn ->
        Session.start(base_config(), 7, scope: :s)
      end

      assert_receive {:handoff, handoff}
      assert :error = Sagents.BuildHandoff.take(handoff)
    end

    test "under :local, starts from the agent and state already built" do
      _fake_pid = stub_supervisor_ok(self())
      stub(Sagents.ProcessSupervisor, :distribution_type, fn -> :local end)

      assert {:ok, _info} = Session.start(base_config(), 4, scope: :s)

      assert_receive {:supervisor_config, opts}
      assert %Sagents.Agent{agent_id: "conversation-4"} = opts[:agent]
      assert %Sagents.State{} = opts[:initial_state]
      refute Keyword.has_key?(opts, :build_handoff)
    end

    test "raises with a clear migration error when factory uses legacy create_agent/1" do
      _fake_pid = stub_supervisor_ok(self())

      Process.put(:spy_factory_module, LegacyShapeFactory)
      config = base_config()

      assert_raise ArgumentError, ~r/legacy\s+`create_agent\/1`/, fn ->
        Session.start(config, 1, scope: :s)
      end
    end

    test "raises when factory returns a non-keyword session_opts" do
      _fake_pid = stub_supervisor_ok(self())

      Process.put(:spy_factory_module, BadShapeFactory)
      config = base_config()

      assert_raise ArgumentError, ~r/not a keyword list/, fn ->
        Session.start(config, 1, scope: :s)
      end
    end

    test "propagates {:error, _} from the factory" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)

      Process.put(:spy_factory_module, ErrorFactory)
      config = base_config()

      assert {:error, :boom} = Session.start(config, 1, scope: :s)
    end

    test "propagates {:error, _} from the router" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)

      Process.put(:spy_router_response, {:error, :no_route})
      config = base_config()

      assert {:error, :no_route} = Session.start(config, 1, scope: :s)
    end

    test "seeds :fresh_state_attrs from session_opts on fresh state" do
      ref = self()
      _fake_pid = stub_supervisor_ok(ref)

      todos = [%Sagents.Todo{id: "t1", content: "hi", status: :pending}]
      Process.put(:happy_factory_session_opts, fresh_state_attrs: %{todos: todos})

      config = base_config()

      assert {:ok, _info} = Session.start(config, 1, scope: :s)

      assert_receive {:supervisor_config, supervisor_opts}
      initial_state = Keyword.fetch!(supervisor_opts, :initial_state)
      assert initial_state.todos == todos
    end

    test "builds without reading the persisted conversation" do
      _fake_pid = stub_supervisor_ok(self())

      original = Sagents.State.new!(%{todos: []})
      serialized = Sagents.Persistence.StateSerializer.serialize_state(original)
      Process.put(:stub_load_response, {:ok, %{"state" => serialized}})

      seed = [%Sagents.Todo{id: "seed", content: "x", status: :pending}]
      Process.put(:happy_factory_session_opts, fresh_state_attrs: %{todos: seed})

      assert {:ok, _info} = Session.start(base_config(), 5, scope: :s)

      # The AgentServer reads it when it starts. The build supplies only the
      # state used when nothing is persisted.
      refute_received {:load_state_called, _ctx}
      assert_receive {:supervisor_config, supervisor_opts}
      assert Keyword.fetch!(supervisor_opts, :initial_state).todos == seed
    end

    test "a started agent restores the saved conversation over :fresh_state_attrs" do
      stub(Sagents.ProcessSupervisor, :distribution_type, fn -> :local end)

      Process.put(
        :happy_factory_session_opts,
        fresh_state_attrs: %{todos: [%Sagents.Todo{id: "seed", content: "x", status: :pending}]}
      )

      config =
        base_config(%{agent_persistence: SavedConversationPersistence, presence_module: nil})

      assert {:ok, %{agent_id: agent_id}} = Session.start(config, 11, scope: :s)
      on_exit(fn -> AgentsDynamicSupervisor.stop_agent(agent_id) end)

      assert [%Sagents.Todo{content: "saved"}] = AgentServer.get_state(agent_id).todos
    end

    test "wires presence, pubsub, and persistence config into the supervisor" do
      ref = self()
      _fake_pid = stub_supervisor_ok(ref)

      config = base_config()

      Session.start(config, 9, scope: :s)

      assert_receive {:supervisor_config, supervisor_opts}
      assert supervisor_opts[:agent_persistence] == StubPersistence
      assert supervisor_opts[:display_message_persistence] == StubDisplayMessagePersistence
      assert supervisor_opts[:pubsub] == {Phoenix.PubSub, :test_pubsub}
      assert supervisor_opts[:presence_module] == FakePresence
      assert supervisor_opts[:conversation_id] == 9
      assert supervisor_opts[:agent_id] == "conversation-9"

      presence_tracking = supervisor_opts[:presence_tracking]
      assert presence_tracking[:enabled] == true
      assert presence_tracking[:topic] == "conversation:9"
      assert presence_tracking[:presence_module] == FakePresence
    end

    test "is idempotent — returns existing session without re-consulting router" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)

      config = base_config()

      assert {:ok, info} = Session.start(config, 1, scope: :s)
      assert info.pid == fake_pid

      refute_received {:router_resolve, _, _, _}
    end
  end

  # ===========================================================================
  # ensure_running/2
  # ===========================================================================

  describe "ensure_running/2" do
    test "works without :filesystem_scope in the state map" do
      _fake_pid = stub_supervisor_ok(self())

      config = base_config()

      state = %{
        conversation_id: 1,
        current_scope: :my_scope,
        sagents_subs: %{}
      }

      assert {:ok, %{sagents_subs: subs, agent_id: "conversation-1"}} =
               Session.ensure_running(config, state)

      assert is_map(subs)
    end

    test "upgrades :pending subs entry to :subscribed" do
      fake_pid = stub_supervisor_ok(self())

      config = base_config()

      pending_subs = %{
        {:agent, "conversation-1"} => %{state: :pending, server_pid: nil, tag: :untagged}
      }

      state = %{
        conversation_id: 1,
        current_scope: :my_scope,
        sagents_subs: pending_subs
      }

      assert {:ok, %{sagents_subs: new_subs}} = Session.ensure_running(config, state)

      entry = Map.fetch!(new_subs, {:agent, "conversation-1"})
      assert entry.state == :subscribed
      assert entry.server_pid == fake_pid
    end

    test "leaves an already-:subscribed entry alone (no duplicate monitor)" do
      fake_pid = stub_supervisor_ok(self())

      config = base_config()

      ref = make_ref()

      already_subbed = %{
        {:agent, "conversation-1"} => %{
          state: :subscribed,
          server_pid: fake_pid,
          monitor_ref: ref,
          tag: :untagged
        }
      }

      state = %{
        conversation_id: 1,
        current_scope: :my_scope,
        sagents_subs: already_subbed
      }

      assert {:ok, %{sagents_subs: new_subs}} = Session.ensure_running(config, state)
      assert new_subs == already_subbed
    end

    test "forwards :tag to both the seeded entry and the subs bookkeeping" do
      fake_pid = stub_supervisor_ok(self())

      state = %{conversation_id: 1, current_scope: :my_scope, sagents_subs: %{}}

      assert {:ok, %{sagents_subs: subs}} =
               Session.ensure_running(base_config(), state, tag: {:note, 9})

      # Seeded before init/1 returns, so the boot broadcasts carry the tag.
      assert_receive {:supervisor_config, opts}
      assert opts[:initial_subscribers] == [{:main, self(), [tag: {:note, 9}]}]

      # And recorded in the subs entry, so a revival can restore the shape.
      assert %{{:agent, "conversation-1"} => %{tag: {:tag, {:note, 9}}, server_pid: ^fake_pid}} =
               subs
    end

    test "forwards :tagged to both subscribe paths" do
      _fake_pid = stub_supervisor_ok(self())

      state = %{conversation_id: 1, current_scope: :my_scope, sagents_subs: %{}}

      assert {:ok, %{sagents_subs: subs}} =
               Session.ensure_running(base_config(), state, tagged: true)

      assert_receive {:supervisor_config, opts}
      assert opts[:initial_subscribers] == [{:main, self(), [tagged: true]}]
      assert %{{:agent, "conversation-1"} => %{tag: {:tag, "conversation-1"}}} = subs
    end

    test "an entry already carrying the requested tag is left alone" do
      fake_pid = stub_supervisor_ok(self())
      ref = make_ref()

      already_subbed = %{
        {:agent, "conversation-1"} => %{
          state: :subscribed,
          server_pid: fake_pid,
          monitor_ref: ref,
          tag: {:tag, :card_a}
        }
      }

      state = %{
        conversation_id: 1,
        current_scope: :my_scope,
        sagents_subs: already_subbed
      }

      assert {:ok, %{sagents_subs: new_subs}} =
               Session.ensure_running(base_config(), state, tag: :card_a)

      assert new_subs == already_subbed
    end

    test "a second call with a different tag re-subscribes rather than keeping the old shape" do
      fake_pid = stub_supervisor_ok(self())

      already_subbed = %{
        {:agent, "conversation-1"} => %{
          state: :subscribed,
          server_pid: fake_pid,
          monitor_ref: make_ref(),
          tag: {:tag, :card_a}
        }
      }

      state = %{
        conversation_id: 1,
        current_scope: :my_scope,
        sagents_subs: already_subbed
      }

      assert {:ok, %{sagents_subs: new_subs}} =
               Session.ensure_running(base_config(), state, tag: :card_b)

      assert %{{:agent, "conversation-1"} => %{tag: {:tag, :card_b}}} = new_subs
    end

    test "no tag options leave the entry untagged" do
      _fake_pid = stub_supervisor_ok(self())

      state = %{conversation_id: 1, current_scope: :my_scope, sagents_subs: %{}}

      assert {:ok, %{sagents_subs: subs}} = Session.ensure_running(base_config(), state)

      assert_receive {:supervisor_config, opts}
      assert opts[:initial_subscribers] == [{:main, self(), []}]
      assert %{{:agent, "conversation-1"} => %{tag: :untagged}} = subs
    end

    test "no tag options mean the bare envelope, end to end" do
      # No supervisor stub: this boots a real AgentServer through the real
      # dynamic supervisor, so the assertions are about what lands in this
      # process's mailbox rather than what was passed along.
      conversation_id = unique_conversation_id()

      assert {:ok, %{agent_id: agent_id}} =
               Session.ensure_running(real_config(), real_state(conversation_id))

      on_exit(fn -> AgentServer.stop(agent_id) end)

      assert_receive {:agent, {:status_changed, :idle, nil}}, 500
      refute_receive {:agent, _tag, _event}, 50
    end

    test "a tag on the boot path reaches the events broadcast during init" do
      # The seeded subscriber is the only one enrolled when handle_continue
      # broadcasts the initial status, so a tag that fails to reach the seed
      # shows up here and nowhere else.
      conversation_id = unique_conversation_id()

      assert {:ok, %{agent_id: agent_id, sagents_subs: subs}} =
               Session.ensure_running(
                 real_config(),
                 real_state(conversation_id),
                 tag: {:note, 42}
               )

      on_exit(fn -> AgentServer.stop(agent_id) end)

      assert_receive {:agent, {:note, 42}, {:status_changed, :idle, nil}}, 500
      assert %{tag: {:tag, {:note, 42}}} = subs[{:agent, agent_id}]

      AgentServer.publish_event_from(agent_id, {:tick, 1})
      assert_receive {:agent, {:note, 42}, {:tick, 1}}, 500
    end

    test "a tag on an already-running agent tags the subscribe-time snapshot" do
      # The subscribe-only path: someone else started the agent, so
      # `:initial_subscribers` is never consumed and the tag can only arrive
      # through Subscriber.subscribe_to_agent/3. The snapshot is the first
      # thing that subscription receives.
      conversation_id = unique_conversation_id()
      agent_id = "conversation-#{conversation_id}"

      agent = create_test_agent(agent_id: agent_id)
      {:ok, _pid} = AgentServer.start_link(agent: agent)

      assert {:ok, %{sagents_subs: subs}} =
               Session.ensure_running(real_config(), real_state(conversation_id), tag: :panel)

      assert %{tag: {:tag, :panel}} = subs[{:agent, agent_id}]
      assert_receive {:agent, :panel, {:status_changed, :idle, nil}}, 500
    end

    test "calling twice with the same tag keeps delivery tagged" do
      # The seed-then-subscribe strip: the publisher keeps one entry per
      # {channel, pid} and the later call restates its shape, so a second
      # untagged subscribe would silently downgrade the envelope.
      conversation_id = unique_conversation_id()
      config = real_config()

      assert {:ok, %{agent_id: agent_id, sagents_subs: subs}} =
               Session.ensure_running(config, real_state(conversation_id), tag: :panel)

      on_exit(fn -> AgentServer.stop(agent_id) end)
      assert_receive {:agent, :panel, {:status_changed, :idle, nil}}, 500

      state = real_state(conversation_id) |> Map.put(:sagents_subs, subs)

      assert {:ok, %{sagents_subs: ^subs}} =
               Session.ensure_running(config, state, tag: :panel)

      AgentServer.publish_event_from(agent_id, {:tick, 1})
      assert_receive {:agent, :panel, {:tick, 1}}, 500
      refute_receive {:agent, {:tick, 1}}, 50
    end

    test "a second call with a different tag switches the delivered shape" do
      conversation_id = unique_conversation_id()
      config = real_config()

      assert {:ok, %{agent_id: agent_id, sagents_subs: subs}} =
               Session.ensure_running(config, real_state(conversation_id), tag: :old)

      on_exit(fn -> AgentServer.stop(agent_id) end)
      assert_receive {:agent, :old, {:status_changed, :idle, nil}}, 500

      state = real_state(conversation_id) |> Map.put(:sagents_subs, subs)

      assert {:ok, %{sagents_subs: new_subs}} =
               Session.ensure_running(config, state, tag: :new)

      assert %{tag: {:tag, :new}} = new_subs[{:agent, agent_id}]

      AgentServer.publish_event_from(agent_id, {:tick, 1})
      assert_receive {:agent, :new, {:tick, 1}}, 500
      refute_receive {:agent, :old, {:tick, 1}}, 50
    end

    test "forwards explicit request_opts arg to the router" do
      _fake_pid = stub_supervisor_ok(self())

      config = base_config()

      state = %{conversation_id: 1, current_scope: :my_scope}

      Session.ensure_running(config, state, request_opts: [project_id: 99, timezone: "UTC"])

      assert_receive {:router_resolve, :my_scope, 1, request_opts}
      assert request_opts[:project_id] == 99
      assert request_opts[:timezone] == "UTC"
    end

    test "defaults request_opts to [] when none supplied" do
      _fake_pid = stub_supervisor_ok(self())

      config = base_config()

      state = %{conversation_id: 1, current_scope: :my_scope}

      Session.ensure_running(config, state)

      assert_receive {:router_resolve, :my_scope, 1, []}
    end
  end

  # ===========================================================================
  # stop/2 + running?/2
  # ===========================================================================

  describe "stop/2" do
    test "returns {:ok, :not_running} when no agent is running" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)

      assert {:ok, :not_running} = Session.stop(base_config(), 1)
    end

    test "stops the running agent and returns {:ok, :stopped}" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      stub(AgentServer, :stop, fn _agent_id -> :ok end)

      assert {:ok, :stopped} = Session.stop(base_config(), 1)
    end

    test "returns {:ok, :not_running} when the agent is gone by the time it is stopped" do
      # A name can stay registered for a moment after its process has exited.
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)

      stub(AgentServer, :stop, fn _agent_id ->
        exit({:noproc, {GenServer, :stop, [fake_pid, :normal, :infinity]}})
      end)

      assert {:ok, :not_running} = Session.stop(base_config(), 1)
    end
  end

  describe "running?/2" do
    test "false when no agent is registered" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)
      refute Session.running?(base_config(), 1)
    end

    test "true when an agent is registered" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      assert Session.running?(base_config(), 1)
    end

    test "raises rather than answering false when the registry cannot answer" do
      # false would be read as "nothing is running", and a caller responds to
      # that by starting a duplicate agent for a conversation that already has
      # one on another node.
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :registry_unavailable} end)

      assert_raise Sagents.RegistryUnavailableError, fn ->
        Session.running?(base_config(), 1)
      end
    end
  end

  describe "fetch_running/2" do
    test "{:ok, false} when no agent is registered" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)
      assert {:ok, false} = Session.fetch_running(base_config(), 1)
    end

    test "{:ok, true} when an agent is registered" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      assert {:ok, true} = Session.fetch_running(base_config(), 1)
    end

    test "keeps 'cannot answer' distinct from 'not running'" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :registry_unavailable} end)
      assert {:error, :registry_unavailable} = Session.fetch_running(base_config(), 1)
    end
  end

  # ===========================================================================
  # resume/4
  # ===========================================================================

  describe "resume/4" do
    # The host's process-level state map, as ensure_running/3 expects it.
    defp resume_state(overrides \\ %{}) do
      Map.merge(%{conversation_id: 1, current_scope: :my_scope, sagents_subs: %{}}, overrides)
    end

    test "a live interrupted agent takes the answer in exactly one call" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)

      test_pid = self()

      stub(AgentServer, :resume, fn agent_id, resume_data ->
        send(test_pid, {:resume_called, agent_id, resume_data})
        :ok
      end)

      # No supervisor start at all on the fast path.
      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert :ok = Session.resume(base_config(), resume_state(), %{type: :answer})

      assert_received {:resume_called, "conversation-1", %{type: :answer}}
      refute_received :unexpected_start
    end

    test "an unknown outcome is passed through, never retried or woken" do
      test_pid = self()

      stub(AgentServer, :resume, fn _agent_id, _resume_data ->
        send(test_pid, :resume_called)
        {:error, {:outcome_unknown, :killed}}
      end)

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert {:error, {:outcome_unknown, :killed}} =
               Session.resume(base_config(), resume_state(), [%{type: :approve}])

      assert_received :resume_called
      refute_received :resume_called
      refute_received :unexpected_start
    end

    test "a sleeping agent is started with the answer in hand" do
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)

      stub(AgentServer, :resume, fn _agent_id, _resume_data ->
        {:error, :agent_not_running}
      end)

      assert {:ok, changes} =
               Session.resume(base_config(), resume_state(), %{type: :answer, selected: ["yes"]})

      assert changes.agent_id == "conversation-1"
      assert Map.has_key?(changes, :sagents_subs)

      # The answer rides into the boot rather than being stashed by the host
      # and replayed against a broadcast.
      assert_receive {:supervisor_config, opts}
      assert opts[:pending_resume] == %{type: :answer, selected: ["yes"]}
      assert opts[:initial_subscribers] == [{:main, self(), []}]
    end

    test "the woken agent is told which interrupt the answer is for" do
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)
      stub(AgentServer, :resume, fn _agent_id, _resume_data -> {:error, :agent_not_running} end)

      shown = %{
        action_requests: [%{tool_call_id: "call_b"}, %{tool_call_id: "call_a"}],
        hitl_tool_call_ids: ["call_b", "call_a"]
      }

      Session.resume(base_config(), resume_state(%{interrupt_data: shown}), [
        %{type: :approve},
        %{type: :reject}
      ])

      assert_receive {:supervisor_config, opts}
      assert opts[:pending_resume_for] == ["call_a", "call_b"]
    end

    test "an answer given without the interrupt in host state is left unbound" do
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)
      stub(AgentServer, :resume, fn _agent_id, _resume_data -> {:error, :agent_not_running} end)

      Session.resume(base_config(), resume_state(), %{type: :answer})

      assert_receive {:supervisor_config, opts}
      assert opts[:pending_resume_for] == nil
    end

    test "forwards :request_opts on the wake path so the woken agent is configured normally" do
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)

      stub(AgentServer, :resume, fn _agent_id, _resume_data -> {:error, :agent_not_running} end)

      Session.resume(base_config(), resume_state(), %{type: :answer},
        request_opts: [timezone: "America/Chicago"]
      )

      assert_received {:router_resolve, :my_scope, 1, [timezone: "America/Chicago"]}
    end

    test "a live agent in the wrong state errors instead of being woken" do
      # Nothing to wake and nothing to resume. Routing this to the wake path
      # would be a no-op that hides a real problem (e.g. the question was
      # already answered from another tab).
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      test_pid = self()

      stub(AgentServer, :resume, fn _agent_id, _resume_data ->
        {:error, "Cannot resume, server is not interrupted"}
      end)

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert {:error, "Cannot resume, server is not interrupted"} =
               Session.resume(base_config(), resume_state(), %{type: :answer})

      refute_received :unexpected_start
    end

    test "retries against the process when another caller won the wake race" do
      # Between our failed resume and the start, another tab (or an admin wake)
      # booted the agent. `:pending_resume` is a start-time option, so it was
      # never consumed and the answer would otherwise be silently dropped.
      test_pid = self()
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")

      Process.put(:resume_calls, 0)

      stub(AgentServer, :resume, fn agent_id, resume_data ->
        case Process.get(:resume_calls) do
          0 ->
            Process.put(:resume_calls, 1)
            {:error, :agent_not_running}

          _already_retried ->
            send(test_pid, {:retried, agent_id, resume_data})
            :ok
        end
      end)

      # The agent is up by the time Session.start/3 looks, so it returns
      # started: false without ever reaching the supervisor.
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)

      stub(AgentServer, :subscribe, fn _agent_id, _opts ->
        {:ok, fake_pid, make_ref()}
      end)

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert {:ok, _changes} = Session.resume(base_config(), resume_state(), %{type: :answer})

      assert_received {:retried, "conversation-1", %{type: :answer}}
      refute_received :unexpected_start
    end

    test "forwards :tag through the wake path" do
      # resume/4 hands its whole option list to do_ensure_running/3, so a tag
      # passed here has to land on both subscribe paths exactly as it does for
      # ensure_running/3.
      _fake_pid = stub_supervisor_ok(self())
      stub(AgentServer, :resume, fn _agent_id, _resume_data -> {:error, :agent_not_running} end)

      assert {:ok, %{sagents_subs: subs}} =
               Session.resume(base_config(), resume_state(), %{type: :answer}, tag: :card_a)

      assert_receive {:supervisor_config, opts}
      assert opts[:initial_subscribers] == [{:main, self(), [tag: :card_a]}]
      assert %{{:agent, "conversation-1"} => %{tag: {:tag, :card_a}}} = subs
    end

    test "passes a start failure through" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)
      stub(AgentServer, :resume, fn _agent_id, _resume_data -> {:error, :agent_not_running} end)
      Process.put(:spy_router_response, {:error, :no_route})

      assert {:error, :no_route} = Session.resume(base_config(), resume_state(), %{type: :answer})
    end
  end

  describe "dismiss/3" do
    test "a live agent holding a halt is dismissed in exactly one call" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)

      test_pid = self()

      stub(AgentServer, :dismiss_interrupt, fn agent_id ->
        send(test_pid, {:dismiss_called, agent_id})
        :ok
      end)

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert :ok = Session.dismiss(base_config(), resume_state())

      assert_received {:dismiss_called, "conversation-1"}
      refute_received :unexpected_start
    end

    test "a dormant halt is woken and then dismissed" do
      # The regression this exists to prevent: a halt is restorable, so the
      # panel survives the nap, and before this its only button returned
      # {:error, :agent_not_running} forever.
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)

      Process.put(:dismiss_calls, 0)

      stub(AgentServer, :dismiss_interrupt, fn agent_id ->
        case Process.get(:dismiss_calls) do
          0 ->
            Process.put(:dismiss_calls, 1)
            {:error, :agent_not_running}

          _after_wake ->
            send(test_pid, {:dismissed_after_wake, agent_id})
            :ok
        end
      end)

      assert {:ok, changes} = Session.dismiss(base_config(), resume_state())

      assert changes.agent_id == "conversation-1"
      assert Map.has_key?(changes, :sagents_subs)
      assert_received {:dismissed_after_wake, "conversation-1"}

      # No :pending_dismiss equivalent rides into the boot; the dismissal is a
      # second call once the agent is up.
      assert_receive {:supervisor_config, opts}
      assert opts[:pending_resume] == nil
      assert opts[:initial_subscribers] == [{:main, self(), []}]
    end

    test "forwards :request_opts on the wake path so the woken agent is configured normally" do
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)

      Process.put(:dismiss_calls, 0)

      stub(AgentServer, :dismiss_interrupt, fn _agent_id ->
        case Process.get(:dismiss_calls) do
          0 ->
            Process.put(:dismiss_calls, 1)
            {:error, :agent_not_running}

          _after_wake ->
            :ok
        end
      end)

      Session.dismiss(base_config(), resume_state(), request_opts: [timezone: "America/Chicago"])

      assert_received {:router_resolve, :my_scope, 1, [timezone: "America/Chicago"]}
    end

    test "a live agent in the wrong state errors instead of being woken" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      test_pid = self()

      stub(AgentServer, :dismiss_interrupt, fn _agent_id ->
        {:error, "Cannot dismiss, server is not interrupted (status: idle)"}
      end)

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert {:error, "Cannot dismiss, server is not interrupted (status: idle)"} =
               Session.dismiss(base_config(), resume_state())

      refute_received :unexpected_start
    end

    test "an interrupt needing an explicit response is not woken and not dismissed" do
      # AskUserQuestion and HITL interrupts must go through resume/4. Waking to
      # retry a dismissal they will refuse again is pointless.
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)
      test_pid = self()

      stub(AgentServer, :dismiss_interrupt, fn _agent_id ->
        {:error, "interrupt requires explicit response (use resume)"}
      end)

      stub(AgentsDynamicSupervisor, :start_agent_sync, fn _opts ->
        send(test_pid, :unexpected_start)
        {:error, :should_not_be_called}
      end)

      assert {:error, "interrupt requires explicit response (use resume)"} =
               Session.dismiss(base_config(), resume_state())

      refute_received :unexpected_start
    end

    test "passes a start failure through" do
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:error, :not_running} end)
      stub(AgentServer, :dismiss_interrupt, fn _agent_id -> {:error, :agent_not_running} end)
      Process.put(:spy_router_response, {:error, :no_route})

      assert {:error, :no_route} = Session.dismiss(base_config(), resume_state())
    end

    test "surfaces a post-wake dismissal failure rather than reporting success" do
      test_pid = self()
      _fake_pid = stub_supervisor_ok(test_pid)

      stub(AgentServer, :dismiss_interrupt, fn _agent_id -> {:error, :agent_not_running} end)

      assert {:error, :agent_not_running} = Session.dismiss(base_config(), resume_state())
    end
  end

  describe "start/3 session_info :started flag" do
    test "true when this call created the process" do
      _fake_pid = stub_supervisor_ok(self())

      assert {:ok, %{started: true}} = Session.start(base_config(), 1, scope: :s)
    end

    test "false when an agent was already running" do
      fake_pid = :erlang.list_to_pid(~c"<0.99999.0>")
      stub(AgentServer, :fetch_pid, fn _agent_id -> {:ok, fake_pid} end)

      assert {:ok, %{started: false}} = Session.start(base_config(), 1, scope: :s)
    end
  end
end
