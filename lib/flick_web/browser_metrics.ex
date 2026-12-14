defmodule FlickWeb.BrowserMetrics do
  @moduledoc """
  Records what the browser measured: the viewport once per page load, how long
  each LiveView event took from the user's action to the painted page, and how
  long each page took to load. `assets/js/hooks/browser_metrics.js` sends all
  three.
  Each becomes a telemetry event, which
  `FlickWeb.PromEx.BrowserMetricsPlugin` turns into Prometheus metrics.

  Everything here comes from the browser, so nothing is trusted as a label
  unless the server can check it.
  """

  import Phoenix.LiveView

  @report_event "browser-metrics:report"
  @breakpoints ~w(base sm md lg xl 2xl)
  @max_event_ms 10_000
  @max_page_ms 30_000
  @page_triggers ~w(load navigate event)
  @max_samples 50
  @densities ~w(1x 2x 3x)

  @doc """
  Lists the undocumented LiveView client features that
  `assets/js/hooks/browser_metrics.js` relies on: the `phx:push` DOM event and
  the `loadingComplete` promise in its detail. A test checks that LiveView's
  bundled client still contains each one, so an upgrade that drops them fails
  CI instead of silently stopping the timings.
  """
  @spec undocumented_live_view_js() :: [String.t()]
  def undocumented_live_view_js, do: [~s("phx:push"), "loadingComplete"]

  @doc """
  Creates every breakpoint and density series at 0. Call it once at boot,
  after PromEx starts.

  PromQL's `increase()` works from the change between samples. A series
  that first appears at 1 shows no change, so without this, the first page
  load of each kind after a deploy would go uncounted.
  """
  @spec seed_metrics() :: :ok
  def seed_metrics do
    for breakpoint <- @breakpoints, density <- @densities do
      :telemetry.execute(
        [:flick, :browser, :viewport],
        %{count: 0},
        %{breakpoint: breakpoint, density: density, seed: true}
      )
    end

    :ok
  end

  @spec on_mount(:default, map() | :not_mounted_at_router, map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      record_viewport(get_connect_params(socket))

      socket =
        socket
        |> put_private(:browser_metrics_handled_events, MapSet.new())
        |> attach_hook(:browser_metrics, :handle_event, &handle_event/3)

      {:cont, socket}
    else
      {:cont, socket}
    end
  end

  # LiveView sends connect params on every join, including reconnects and live
  # navigation. `_mounts` is 0 only on the first, so each page load counts once.
  defp record_viewport(%{
         "_mounts" => 0,
         "viewport" => %{
           "width" => width,
           "height" => height,
           "dpr" => dpr,
           "breakpoint" => breakpoint
         }
       })
       when is_number(width) and is_number(height) and is_number(dpr) and
              breakpoint in @breakpoints do
    :telemetry.execute(
      [:flick, :browser, :viewport],
      %{width: width, height: height, count: 1},
      %{breakpoint: breakpoint, density: density(dpr)}
    )
  end

  defp record_viewport(_params), do: :ok

  defp density(dpr) when dpr < 1.5, do: "1x"
  defp density(dpr) when dpr < 2.5, do: "2x"
  defp density(_dpr), do: "3x"

  defp handle_event(@report_event, %{"samples" => samples}, socket) when is_list(samples) do
    samples
    |> Enum.take(@max_samples)
    |> Enum.each(&record_sample(&1, socket))

    {:halt, socket}
  end

  defp handle_event(@report_event, _params, socket), do: {:halt, socket}

  defp handle_event(event, _params, socket) do
    handled = MapSet.put(socket.private.browser_metrics_handled_events, event)
    {:cont, put_private(socket, :browser_metrics_handled_events, handled)}
  end

  # A value above its cap counts at the cap rather than being dropped, so the
  # slowest waits still show in the charts.

  # Keep an event sample only if this LiveView process handled that event. A
  # client can't invent event labels this way, and a sample queued before a
  # live navigation is dropped rather than credited to the new view.
  defp record_sample(%{"event" => event, "ms" => ms}, socket)
       when is_binary(event) and is_number(ms) and ms >= 0 do
    if MapSet.member?(socket.private.browser_metrics_handled_events, event) do
      :telemetry.execute([:flick, :browser, :event], %{duration: min(ms, @max_event_ms)}, %{
        view: inspect(socket.view),
        event: event
      })
    end
  end

  # The hook sends a page load to the LiveView it mounted in, so the view comes
  # from the server.
  defp record_sample(%{"page" => trigger, "ms" => ms}, socket)
       when trigger in @page_triggers and is_number(ms) and ms >= 0 do
    :telemetry.execute([:flick, :browser, :page], %{duration: min(ms, @max_page_ms)}, %{
      view: inspect(socket.view),
      trigger: trigger
    })
  end

  defp record_sample(_sample, _socket), do: :ok
end
