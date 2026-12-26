defmodule Glasgow.MixProject do
  use Mix.Project

  @version "0.2.5"
  @url "https://github.com/c2bw/glasgow"

  def project do
    [
      app: :glasgow,
      version: @version,
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      docs: docs(),
      description: "Elixir Logger handler for Grafana Loki",
      test_coverage: [summary: [threshold: 90], ignore_modules: [~r/Logproto\./, ~r/Stats\./, Google.Protobuf.Timestamp]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Glasgow.Application, []}
    ]
  end

  defp deps do
    [
      {:stream_data, "~> 1.2", only: :test},
      {:credo, "~> 1.7", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: :dev, runtime: false},
      {:mimic, "~> 1.7", only: :test},
      {:ex_doc, "~> 0.37.3", only: :dev, runtime: false},
      {:snappyrex, "~> 0.2.0"},
      {:protobuf, "~> 0.17.0"},
      {:telemetry, "~> 1.0"},
      {:req, "~> 0.6.0"}
    ]
  end

  defp package do
    [
      name: "glasgow",
      source_url: @url,
      files: ["lib", "mix.exs", "README.md", "guides", "CHANGELOG.md", "LICENSE"],
      licenses: ["MIT"],
      links: %{"GitHub" => @url}
    ]
  end

  defp docs do
    [
      main: "readme",
      name: "glasgow",
      canonical: "https://hexdocs.pm/glasgow",
      source_url: @url,
      source_ref: "v#{@version}",
      extras: ["README.md", "guides/configuration.md", "guides/operations.md", "guides/testing.md", "CHANGELOG.md", "LICENSE"],
      groups_for_extras: [Guides: ~r/^guides/],
      before_closing_body_tag: &diagram/1
    ]
  end

  defp diagram(:html) do
    """
    <script type="module">
    async function renderDiagram() {
      const code = document.querySelector("pre code.mermaid");
      if (!code || code.dataset.loading) return;
      code.dataset.loading = "true";
      const {default: mermaid} = await import("https://cdn.jsdelivr.net/npm/mermaid@11.12.2/dist/mermaid.esm.min.mjs");
      mermaid.initialize({startOnLoad: false, theme: "neutral"});
      const {svg} = await mermaid.render("glasgow-delivery", code.textContent);
      code.parentElement.outerHTML = svg;
    }
    window.addEventListener("exdoc:loaded", renderDiagram);
    renderDiagram();
    </script>
    """
  end

  defp diagram(_), do: ""
end
