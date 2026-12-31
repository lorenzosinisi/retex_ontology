defmodule RetexOntology.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/lorenzosinisi/retex_ontology"

  def project do
    [
      app: :retex_ontology,
      version: @version,
      elixir: "~> 1.18",
      description: "Company and project ontologies for AI agents, reasoned over with Retex",
      package: [
        files: ["lib", "skills", "mix.exs", "README.md", "LICENSE"],
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => @source_url}
      ],
      source_url: @source_url,
      escript: [main_module: RetexOntology.CLI, name: "onto", emu_args: "+fnu"],
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps, do: [{:retex, "~> 0.1.11"}]
end
