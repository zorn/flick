defmodule FlickWeb.BrowserMetricsTest do
  use FlickWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @viewport %{"width" => 1280, "height" => 800, "dpr" => 2, "breakpoint" => "xl"}

  setup do
    test_pid = self()
    handler_id = "browser-metrics-test-#{inspect(test_pid)}"

    :telemetry.attach_many(
      handler_id,
      [[:flick, :browser, :viewport], [:flick, :browser, :event], [:flick, :browser, :page]],
      fn name, measurements, metadata, _config ->
        send(test_pid, {:telemetry, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  test "records the viewport on the first mount", %{conn: conn} do
    conn = put_connect_params(conn, %{"viewport" => @viewport})
    {:ok, _view, _html} = live(conn, ~p"/ballot/new")

    assert_receive {:telemetry, [:flick, :browser, :viewport], %{width: 1280, height: 800},
                    %{breakpoint: "xl", density: "2x"}}
  end

  test "ignores a breakpoint it doesn't know", %{conn: conn} do
    conn = put_connect_params(conn, %{"viewport" => %{@viewport | "breakpoint" => "huge"}})
    {:ok, _view, _html} = live(conn, ~p"/ballot/new")

    refute_received {:telemetry, [:flick, :browser, :viewport], _, _}
  end

  test "records samples only for events the LiveView handled, capping slow ones", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ballot/new")

    render_change(view, "validate", %{"ballot" => %{"question_title" => "x"}})

    render_hook(view, "browser-metrics:report", %{
      "samples" => [
        %{"event" => "validate", "ms" => 42},
        %{"event" => "made-up", "ms" => 7},
        %{"event" => "validate", "ms" => 99_999}
      ]
    })

    assert_receive {:telemetry, [:flick, :browser, :event], %{duration: 42},
                    %{view: "FlickWeb.Ballots.EditorLive", event: "validate"}}

    # Too slow to be real, so it counts at the cap instead of being dropped.
    assert_receive {:telemetry, [:flick, :browser, :event], %{duration: 10_000},
                    %{view: "FlickWeb.Ballots.EditorLive", event: "validate"}}

    refute_received {:telemetry, [:flick, :browser, :event], _, _}
  end

  test "records a page load against the LiveView that received it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ballot/new")

    render_hook(view, "browser-metrics:report", %{
      "samples" => [
        %{"page" => "event", "ms" => 180},
        %{"page" => "teleport", "ms" => 5}
      ]
    })

    assert_receive {:telemetry, [:flick, :browser, :page], %{duration: 180},
                    %{view: "FlickWeb.Ballots.EditorLive", trigger: "event"}}

    refute_received {:telemetry, [:flick, :browser, :page], _, _}
  end
end
