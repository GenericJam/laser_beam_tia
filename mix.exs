defmodule LaserBeamTia.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/Trellys-LLC/laser_beam_tia"

  def project do
    [
      app: :laser_beam_tia,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: false,
      description:
        "BEAM-native Test Impact Analysis for ExUnit: combines OTP 27+ JIT function counters, " <>
          "Mix compile-time/macro/compile_env graphs, AST config-key & migration-table diffing, " <>
          "Ecto/Postgrex SQL tracking, and runtime file tracing with zero runtime dependencies.",
      source_url: @source_url,
      homepage_url: @source_url,
      package: package(),
      docs: docs(),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: ["README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end
end
