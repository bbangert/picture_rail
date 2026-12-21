defmodule PictureRail.SSHAccessChildrenTest do
  # Changes the application's environment.
  use ExUnit.Case, async: false

  alias PictureRail.SSHAccess

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    before = Map.new([:ssh, :data_dir], &{&1, Application.fetch_env(:picture_rail, &1)})
    Application.put_env(:picture_rail, :ssh, true)
    Application.put_env(:picture_rail, :data_dir, dir)

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:picture_rail, key, value)
          :error -> Application.delete_env(:picture_rail, key)
        end
      end
    end)
  end

  test "with SSH on, starts the key's server with the saved key and doesn't show it", %{
    tmp_dir: dir
  } do
    # NervesSSH is on the devices only: no SSH server here.
    assert [{SSHAccess, [keypair: keypair]} = child] = SSHAccess.children()
    refute inspect(child, limit: :infinity) =~ "PRIVATE KEY"

    assert keypair.() == SSHAccess.load_or_generate(Path.join(dir, "ssh_access_key"))
    assert [{SSHAccess, [keypair: again]}] = SSHAccess.children()
    assert again.() == keypair.()

    name = :"ssh_access_#{System.unique_integer([:positive])}"
    start_supervised!({SSHAccess, name: name, keypair: keypair})
    assert SSHAccess.public_key(name) == keypair.().public_key
  end
end
