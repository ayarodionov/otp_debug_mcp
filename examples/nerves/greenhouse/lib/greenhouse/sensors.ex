defmodule Greenhouse.Sensors do
  @moduledoc "Supervises the sensor drivers, patient with them: a driver may fail for a while."
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    Supervisor.init([Greenhouse.Humidity],
      strategy: :one_for_one,
      max_restarts: 100,
      max_seconds: 60
    )
  end
end
