ExUnit.start(exclude: [:real_checkout])
{:ok, _} = Application.ensure_all_started(:phoenix)
