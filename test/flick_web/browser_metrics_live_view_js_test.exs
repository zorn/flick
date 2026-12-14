defmodule FlickWeb.BrowserMetricsLiveViewJSTest do
  use ExUnit.Case, async: true

  alias FlickWeb.BrowserMetrics

  test "LiveView's client still has the undocumented features browser_metrics.js uses" do
    js =
      :phoenix_live_view
      |> Application.app_dir("priv/static/phoenix_live_view.esm.js")
      |> File.read!()

    for feature <- BrowserMetrics.undocumented_live_view_js() do
      assert js =~ feature, "LiveView's client no longer contains #{feature}"
    end
  end
end
