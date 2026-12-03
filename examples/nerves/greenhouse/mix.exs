defmodule Greenhouse.MixProject do
  use Mix.Project

  # A greenhouse controller, set up as a Nerves device is: RingLogger as
  # its only log, nerves_ssh for access, and Erlang distribution started
  # at run time on loopback. It runs in a 32-bit ARM container, not on a
  # board; see ../README.md.
  def project do
    [
      app: :greenhouse,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: true,
      deps: deps(),
      releases: [greenhouse: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [extra_applications: [:logger, :runtime_tools], mod: {Greenhouse.Application, []}]
  end

  defp deps do
    [
      {:ring_logger, "~> 0.11.7"},
      {:logger_backends, "~> 1.0"},
      {:nerves_ssh, "~> 1.3"}
    ]
  end
end
