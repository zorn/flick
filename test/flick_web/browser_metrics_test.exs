defmodule FlickWeb.BrowserMetricsTest do
  use FlickWeb.ConnCase, async: true

  import ParameterizedTest
  import ParameterizedTest.Sigil
  import Phoenix.LiveViewTest

  alias FlickWeb.BrowserMetrics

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

    assert_receive {:telemetry, [:flick, :browser, :viewport],
                    %{width: 1280, height: 800, count: 1}, %{breakpoint: "xl", density: "2x"}}
  end

  test "ignores a breakpoint it doesn't know", %{conn: conn} do
    conn = put_connect_params(conn, %{"viewport" => %{@viewport | "breakpoint" => "huge"}})
    {:ok, _view, _html} = live(conn, ~p"/ballot/new")

    refute_received {:telemetry, [:flick, :browser, :viewport], _, _}
  end

  # LiveViewTest always sends `_mounts` as 0, so a reconnect needs a direct call.
  test "records the viewport only on a page's first join" do
    mount_connected(%{"_mounts" => 0, "viewport" => @viewport})
    assert_received {:telemetry, [:flick, :browser, :viewport], _, _}

    mount_connected(%{"_mounts" => 1, "viewport" => @viewport})
    refute_received {:telemetry, [:flick, :browser, :viewport], _, _}
  end

  param_test "labels the pixel density by the nearest whole ratio",
             ~PARAMS"""
             | dpr  | density |
             | ---- | ------- |
             | 1    | "1x"    |
             | 1.49 | "1x"    |
             | 1.5  | "2x"    |
             | 2    | "2x"    |
             | 2.5  | "3x"    |
             | 3    | "3x"    |
             """,
             %{dpr: dpr, density: density} do
    mount_connected(%{"_mounts" => 0, "viewport" => %{@viewport | "dpr" => dpr}})

    assert_received {:telemetry, [:flick, :browser, :viewport], _, %{density: ^density}}
  end

  test "records samples only for events the LiveView handled, capping slow ones", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ballot/new")

    view
    |> form("#ballot-form", ballot: %{question_title: "x"})
    |> render_change()

    render_hook(view, "browser-metrics:report", %{
      "samples" => [
        %{"event" => "validate", "ms" => 42},
        %{"event" => "made-up", "ms" => 7},
        %{"event" => "validate", "ms" => 99_999}
      ]
    })

    assert_receive {:telemetry, [:flick, :browser, :event], %{duration: 42},
                    %{view: "FlickWeb.Ballots.EditorLive", event: "validate"}}

    # Above the cap, so it counts at the cap instead of being dropped.
    assert_receive {:telemetry, [:flick, :browser, :event], %{duration: 10_000},
                    %{view: "FlickWeb.Ballots.EditorLive", event: "validate"}}

    refute_received {:telemetry, [:flick, :browser, :event], _, _}
  end

  test "records a page load against the LiveView that received it, capping slow ones",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ballot/new")

    render_hook(view, "browser-metrics:report", %{
      "samples" => [
        %{"page" => "event", "ms" => 180},
        %{"page" => "teleport", "ms" => 5},
        %{"page" => "load", "ms" => 99_999}
      ]
    })

    assert_receive {:telemetry, [:flick, :browser, :page], %{duration: 180},
                    %{view: "FlickWeb.Ballots.EditorLive", trigger: "event"}}

    assert_receive {:telemetry, [:flick, :browser, :page], %{duration: 30_000},
                    %{trigger: "load"}}

    refute_received {:telemetry, [:flick, :browser, :page], _, _}
  end

  test "records at most 50 samples from one report", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ballot/new")

    samples = List.duplicate(%{"page" => "load", "ms" => 1}, 51)
    render_hook(view, "browser-metrics:report", %{"samples" => samples})

    for _sample <- 1..50 do
      assert_receive {:telemetry, [:flick, :browser, :page], _, _}
    end

    refute_received {:telemetry, [:flick, :browser, :page], _, _}
  end

  test "drops malformed samples and survives a report without samples", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ballot/new")

    render_hook(view, "browser-metrics:report", %{})

    # The valid last sample proves the earlier ones were already handled.
    render_hook(view, "browser-metrics:report", %{
      "samples" => [
        %{"page" => "load", "ms" => -1},
        %{"page" => "load", "ms" => "fast"},
        %{"page" => "navigate", "ms" => 1}
      ]
    })

    assert_receive {:telemetry, [:flick, :browser, :page], _, %{trigger: "navigate"}}
    refute_received {:telemetry, [:flick, :browser, :page], _, _}
  end

  test "exposes the metrics to Prometheus, with seeded series that count no page load",
       %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_connect_params(%{"viewport" => @viewport})
      |> live(~p"/ballot/new")

    render_hook(view, "browser-metrics:report", %{"samples" => [%{"page" => "load", "ms" => 1}]})

    width_count = fn ->
      metric_value(scrape(conn), "flick_browser_viewport_width_pixels_count")
    end

    before = width_count.()
    assert before >= 1

    BrowserMetrics.seed_metrics()

    assert width_count.() == before

    metrics = scrape(conn)
    assert metrics =~ ~s(flick_browser_viewport_count{breakpoint="base",density="1x"})
    assert metrics =~ "flick_browser_page_duration_milliseconds_count{"
  end

  defp mount_connected(connect_params) do
    socket = %Phoenix.LiveView.Socket{
      transport_pid: self(),
      private: %{connect_params: connect_params, lifecycle: %Phoenix.LiveView.Lifecycle{}}
    }

    {:cont, _socket} = BrowserMetrics.on_mount(:default, %{}, %{}, socket)
  end

  defp scrape(conn) do
    conn
    |> put_req_header(
      "authorization",
      Plug.BasicAuth.encode_basic_auth("flick-metrics", "unsafe-metrics-password")
    )
    |> get("/metrics")
    |> response(200)
  end

  defp metric_value(metrics, name) do
    [_line, value] = Regex.run(~r/^#{name} (\d+)$/m, metrics)
    String.to_integer(value)
  end
end
