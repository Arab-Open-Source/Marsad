defmodule MarsadWeb.Desktop.PanelStateTest do
  use ExUnit.Case, async: true

  alias MarsadWeb.Desktop.DockerPanel
  alias MarsadWeb.Desktop.Logs
  alias MarsadWeb.Desktop.SystemdPanel

  describe "DockerPanel.fresh_state/1" do
    test "builds the default container-panel state for a server" do
      state = DockerPanel.fresh_state(7)

      assert state.server_id == 7
      assert state.data == nil
      assert state.list_ref == nil
      assert state.filter == ""
      assert state.status == "all"
      assert state.sort == "name"
      assert state.tab == "containers"
      assert state.logs == nil
      assert state.stats == nil
      assert state.inspect == nil
      assert state.busy == nil
      assert state.images == nil
      assert state.stacks == nil
      assert state.expanded_stack == nil
      assert state.stack_services == nil
      assert state.audit == []
    end
  end

  describe "DockerPanel.stack_config/2" do
    test "returns the compose config of a loaded project" do
      state = %{stacks: {:ok, [%{name: "web", config: "services:\n  web:"}]}}
      assert DockerPanel.stack_config(state, "web") == "services:\n  web:"
    end

    test "returns nil for empty config, unknown stacks and unloaded state" do
      empty = %{stacks: {:ok, [%{name: "web", config: ""}]}}
      assert DockerPanel.stack_config(empty, "web") == nil
      assert DockerPanel.stack_config(empty, "missing") == nil
      assert DockerPanel.stack_config(%{stacks: nil}, "web") == nil
      assert DockerPanel.stack_config(%{}, "web") == nil
    end
  end

  describe "DockerPanel validators" do
    test "valid_status/1 keeps known statuses and falls back to all" do
      assert DockerPanel.valid_status("running") == "running"
      assert DockerPanel.valid_status("exited") == "exited"
      assert DockerPanel.valid_status("bogus") == "all"
      assert DockerPanel.valid_status(nil) == "all"
    end

    test "valid_sort/1 keeps known sorts and falls back to name" do
      assert DockerPanel.valid_sort("image") == "image"
      assert DockerPanel.valid_sort("state") == "state"
      assert DockerPanel.valid_sort("bogus") == "name"
    end
  end

  describe "SystemdPanel.fresh_state/1" do
    test "builds the default units-panel state for a server" do
      state = SystemdPanel.fresh_state(9)

      assert state.server_id == 9
      assert state.data == nil
      assert state.data_ref == nil
      assert state.filter == ""
      assert state.state == "all"
      assert state.sort == "name"
      assert state.unit_type == "service"
      assert state.logs == nil
      assert state.log_tail == 200
      assert state.log_priority == nil
      assert state.detail == nil
      assert state.unit_preview == nil
      assert state.busy == nil
      assert state.last_refreshed_at == nil
      assert state.auto_refresh == false
      assert state.create == nil
    end
  end

  describe "SystemdPanel.unit_template/1" do
    test "derives the description from the unit name" do
      template = SystemdPanel.unit_template("my-cool-service.service")

      assert template =~ "[Unit]"
      assert template =~ "Description=my cool service"
      assert template =~ "ExecStart=/usr/bin/env my cool service"
      assert template =~ "WantedBy=multi-user.target"
    end

    test "falls back to My Service for an empty derived description" do
      assert SystemdPanel.unit_template(".timer") =~ "Description=My Service"
    end
  end

  describe "SystemdPanel.parse_sid/1" do
    test "accepts positive integer ids" do
      assert SystemdPanel.parse_sid("3") == {:ok, 3}
      assert SystemdPanel.parse_sid(12) == {:ok, 12}
    end

    test "rejects zero, negatives, junk and nil" do
      assert SystemdPanel.parse_sid("0") == :error
      assert SystemdPanel.parse_sid("-1") == :error
      assert SystemdPanel.parse_sid("3x") == :error
      assert SystemdPanel.parse_sid(nil) == :error
      assert SystemdPanel.parse_sid("abc") == :error
    end
  end

  describe "SystemdPanel.log_opts/2" do
    test "defaults to tail 200 and no priority" do
      assert SystemdPanel.log_opts(%{}) == [tail: 200, priority: nil]
    end

    test "uses the state's log_tail and log_priority" do
      state = %{log_tail: 500, log_priority: "err"}
      assert SystemdPanel.log_opts(state) == [tail: 500, priority: "err"]
    end

    test "validates overrides" do
      assert SystemdPanel.log_opts(%{}, tail: 50, priority: "debug") ==
               [tail: 50, priority: "debug"]

      assert SystemdPanel.log_opts(%{}, tail: 999, priority: "bogus") ==
               [tail: 200, priority: nil]
    end
  end

  describe "Logs.logs_opts/1" do
    test "reads tail/timestamps from an open logs panel" do
      state = %{logs: %{tail: 50, timestamps: true}}
      assert Logs.logs_opts(state) == [tail: 50, timestamps: true]
    end

    test "falls back to tail 200 without timestamps" do
      assert Logs.logs_opts(%{}) == [tail: 200, timestamps: false]
      assert Logs.logs_opts(%{logs: nil}) == [tail: 200, timestamps: false]
    end
  end

  describe "Logs.parse_log_tail/1" do
    test "accepts the allowed tail sizes" do
      assert Logs.parse_log_tail("50") == {:ok, 50}
      assert Logs.parse_log_tail(1000) == {:ok, 1000}
      assert Logs.parse_log_tail("200") == {:ok, 200}
    end

    test "falls back to 200 for anything else" do
      assert Logs.parse_log_tail("999") == {:ok, 200}
      assert Logs.parse_log_tail("abc") == {:ok, 200}
      assert Logs.parse_log_tail(nil) == {:ok, 200}
    end
  end

  describe "SystemdPanel.valid_unit_type/1" do
    test "keeps service/timer/socket, falls back to service" do
      assert SystemdPanel.valid_unit_type("timer") == "timer"
      assert SystemdPanel.valid_unit_type("socket") == "socket"
      assert SystemdPanel.valid_unit_type("bogus") == "service"
      assert SystemdPanel.valid_unit_type(nil) == "service"
    end
  end
end
