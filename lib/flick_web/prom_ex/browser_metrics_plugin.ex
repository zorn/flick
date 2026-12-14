defmodule FlickWeb.PromEx.BrowserMetricsPlugin do
  @moduledoc """
  Turns the browser's measurements from `FlickWeb.BrowserMetrics` into
  Prometheus metrics.
  """

  use PromEx.Plugin

  @impl PromEx.Plugin
  def event_metrics(_opts) do
    Event.build(:flick_browser_event_metrics, [
      # From the user's action to the painted page. 200 and 500 match the
      # thresholds Google uses for "good" and "poor" interaction latency (INP).
      # The browser records an event that never finishes as 10 s.
      distribution(
        [:flick, :browser, :event, :duration, :milliseconds],
        event_name: [:flick, :browser, :event],
        description: "Time from a LiveView event in the browser to the painted page.",
        measurement: :duration,
        tags: [:view, :event],
        reporter_options: [
          buckets: [5, 10, 25, 50, 75, 100, 150, 200, 300, 500, 750, 1000, 2000, 5000, 10_000]
        ]
      ),
      # From the start of a page load to the new LiveView's first painted
      # render. The trigger says what started the clock.
      distribution(
        [:flick, :browser, :page, :duration, :milliseconds],
        event_name: [:flick, :browser, :page],
        description: "Time from the start of a page load to the painted LiveView.",
        measurement: :duration,
        tags: [:view, :trigger],
        reporter_options: [
          buckets: [100, 250, 500, 750, 1000, 1500, 2000, 3000, 5000, 10_000, 20_000]
        ]
      ),
      # Tailwind's breakpoints start at 640, 768, 1024, 1280, and 1536 px, and
      # a breakpoint includes its first pixel. A bucket includes its upper
      # bound, so the half-pixel bounds put exactly 640 px in the sm range.
      distribution(
        [:flick, :browser, :viewport, :width, :pixels],
        event_name: [:flick, :browser, :viewport],
        description: "Viewport width in CSS pixels, once per page load.",
        measurement: :width,
        keep: &real_page_load?/1,
        reporter_options: [
          buckets: [639.5, 767.5, 1023.5, 1279.5, 1535.5, 1919.5, 2559.5]
        ]
      ),
      distribution(
        [:flick, :browser, :viewport, :height, :pixels],
        event_name: [:flick, :browser, :viewport],
        description: "Viewport height in CSS pixels, once per page load.",
        measurement: :height,
        keep: &real_page_load?/1,
        reporter_options: [buckets: [599.5, 699.5, 799.5, 899.5, 1079.5, 1439.5]]
      ),
      # A sum, not a counter, so the zero-count seed events create each series
      # without counting as a page load.
      sum(
        [:flick, :browser, :viewport, :count],
        event_name: [:flick, :browser, :viewport],
        description: "Page loads by the Tailwind breakpoint and pixel density they got.",
        measurement: :count,
        tags: [:breakpoint, :density]
      )
    ])
  end

  # `FlickWeb.BrowserMetrics.seed_metrics/0` sends events with no size.
  defp real_page_load?(metadata), do: not Map.get(metadata, :seed, false)
end
