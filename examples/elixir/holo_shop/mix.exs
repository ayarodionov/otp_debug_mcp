defmodule HoloShop.MixProject do
  use Mix.Project

  def project do
    [
      app: :holo_shop,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: ["app", "lib"],
      compilers: Mix.compilers() ++ [:hologram],
      deps: deps()
    ]
  end

  def application do
    [mod: {HoloShop.Application, []}, extra_applications: [:logger, :inets]]
  end

  defp deps do
    [
      {:hologram, "~> 0.13.2"},
      {:phoenix, "~> 1.8"},
      {:bandit, "~> 1.13"},
      {:jason, "~> 1.4"}
    ]
  end
end
