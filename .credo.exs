%{
  configs: [
    %{
      name: "default",
      files: %{
        included: [
          "examples/desktop/lib/**/*.ex",
          "examples/desktop/test/**/*.exs",
          "examples/desktop/config/**/*.exs",
          "examples/desktop/scripts/**/*.exs",
          "examples/desktop/mix.exs",
          "sdk/provider/lib/**/*.ex",
          "sdk/provider/test/**/*.exs",
          "sdk/provider/mix.exs"
        ]
      }
    }
  ]
}
