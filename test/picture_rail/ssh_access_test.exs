defmodule PictureRail.SSHAccessTest do
  use ExUnit.Case, async: true

  alias PictureRail.SSHAccess
  alias PictureRail.SSHAccess.Keypair

  @moduletag :tmp_dir

  defp start(keypair, uptime_ms) do
    name = :"ssh_access_#{System.unique_integer([:positive])}"

    start_supervised!(
      {SSHAccess, name: name, keypair: fn -> keypair end, uptime_ms: fn -> uptime_ms end},
      id: name
    )

    name
  end

  describe "generate/0" do
    test "makes an ed25519 key with its fingerprint" do
      keypair = SSHAccess.generate()

      assert [{{{:ECPoint, _point}, {:namedCurve, {1, 3, 101, 112}}} = key, _attrs}] =
               :ssh_file.decode(keypair.public_key, :auth_keys)

      assert keypair.fingerprint == to_string(:ssh.hostkey_fingerprint(:sha256, key))
      assert String.starts_with?(keypair.fingerprint, "SHA256:")
    end

    test "makes a different key each time" do
      assert SSHAccess.generate().public_key != SSHAccess.generate().public_key
    end

    test "writes a private key file OpenSSH reads back as the public key", %{tmp_dir: dir} do
      keygen = System.find_executable("ssh-keygen")
      assert keygen, "ssh-keygen is needed to check the private key file"

      keypair = SSHAccess.generate()
      file = Path.join(dir, "key")
      File.write!(file, keypair.private_key)
      File.chmod!(file, 0o600)

      assert {derived, 0} = System.cmd(keygen, ["-y", "-f", file])
      [type, blob | _] = String.split(keypair.public_key, " ")
      assert String.starts_with?(String.trim(derived), "#{type} #{blob}")
    end

    test "is inspected without the private key" do
      keypair = SSHAccess.generate()
      refute inspect(keypair) =~ "PRIVATE"
      assert inspect(keypair) =~ keypair.fingerprint
    end
  end

  describe "load_or_generate/1" do
    test "saves a new key, private to its owner, and reads it back", %{tmp_dir: dir} do
      file = Path.join(dir, "ssh_access_key")
      keypair = SSHAccess.load_or_generate(file)

      assert %File.Stat{mode: mode} = File.stat!(file)
      assert Bitwise.band(mode, 0o777) == 0o600
      assert SSHAccess.load_or_generate(file) == keypair
    end

    test "replaces a file that isn't a key", %{tmp_dir: dir} do
      file = Path.join(dir, "ssh_access_key")
      good = Map.from_struct(SSHAccess.generate())

      for contents <- [
            "",
            "not JSON",
            ~s({"public_key": 1}),
            Jason.encode!(%{good | public_key: "ssh-ed25519 nonsense"}),
            Jason.encode!(%{good | private_key: "nonsense"})
          ] do
        File.write!(file, contents)
        assert %Keypair{} = keypair = SSHAccess.load_or_generate(file)
        assert SSHAccess.load_or_generate(file) == keypair
      end
    end

    test "leaves alone a file it can't read, with a key for now", %{tmp_dir: dir} do
      file = Path.join(dir, "ssh_access_key")
      File.mkdir!(file)

      assert %Keypair{} = SSHAccess.load_or_generate(file)
      assert File.dir?(file)
    end

    test "gives a key that works until restart when it can't be saved", %{tmp_dir: dir} do
      blocker = Path.join(dir, "file")
      File.write!(blocker, "")

      assert %Keypair{} = SSHAccess.load_or_generate(Path.join(blocker, "ssh_access_key"))
    end
  end

  describe "ensure_host_key/1" do
    test "makes a host key OpenSSH can read, once", %{tmp_dir: dir} do
      keygen = System.find_executable("ssh-keygen")
      assert keygen, "ssh-keygen is needed to check the host key file"

      assert SSHAccess.ensure_host_key(Path.join(dir, "ssh")) == :ok
      file = Path.join(dir, "ssh/ssh_host_ed25519_key")
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
      assert {"ssh-ed25519 " <> _, 0} = System.cmd(keygen, ["-y", "-f", file])
      assert {:ok, _key} = :ssh_file.host_key(:"ssh-ed25519", system_dir: Path.join(dir, "ssh"))

      before = File.read!(file)
      assert SSHAccess.ensure_host_key(Path.join(dir, "ssh")) == :ok
      assert File.read!(file) == before
    end

    test "replaces a host key that can't be read", %{tmp_dir: dir} do
      file = Path.join(dir, "ssh/ssh_host_ed25519_key")
      File.mkdir_p!(Path.dirname(file))

      for contents <- ["", "not a key"] do
        File.write!(file, contents)
        assert SSHAccess.ensure_host_key(Path.join(dir, "ssh")) == :ok
        assert {:ok, _key} = :ssh_file.host_key(:"ssh-ed25519", system_dir: Path.join(dir, "ssh"))
      end
    end

    test "says when the key can't be saved", %{tmp_dir: dir} do
      blocker = Path.join(dir, "file")
      File.write!(blocker, "")
      assert {:error, _reason} = SSHAccess.ensure_host_key(Path.join(blocker, "ssh"))
    end
  end

  describe "private_key/1" do
    setup do
      %{keypair: SSHAccess.generate()}
    end

    test "is the key while the frame has just started", %{keypair: keypair} do
      assert SSHAccess.private_key(start(keypair, 0)) == {:ok, keypair.private_key}

      assert SSHAccess.private_key(start(keypair, SSHAccess.window_ms() - 1)) ==
               {:ok, keypair.private_key}
    end

    test "is closed once the frame has been up for 15 minutes", %{keypair: keypair} do
      assert SSHAccess.window_ms() == 15 * 60 * 1000
      assert SSHAccess.private_key(start(keypair, SSHAccess.window_ms())) == {:error, :closed}
    end

    test "the public key and fingerprint stay available", %{keypair: keypair} do
      server = start(keypair, SSHAccess.window_ms())
      assert SSHAccess.public_key(server) == keypair.public_key
      assert SSHAccess.fingerprint(server) == keypair.fingerprint
    end

    test "the server's state isn't shown", %{keypair: keypair} do
      server = start(keypair, 0)
      assert :sys.get_state(server).keypair == keypair
      {:status, _pid, _module, items} = :sys.get_status(server)
      shown = inspect(items, limit: :infinity, structs: false)
      refute shown =~ "PRIVATE KEY"
      assert shown =~ "hidden"
    end

    test "counts the 15 minutes from when the frame started", %{keypair: keypair} do
      # this VM hasn't run for 15 minutes yet
      name = :"ssh_access_#{System.unique_integer([:positive])}"
      start_supervised!({SSHAccess, name: name, keypair: fn -> keypair end}, id: name)
      assert SSHAccess.private_key(name) == {:ok, keypair.private_key}
    end

    test "closes while the server runs", %{keypair: keypair} do
      {:ok, clock} = Agent.start_link(fn -> 0 end)
      name = :"ssh_access_#{System.unique_integer([:positive])}"

      start_supervised!(
        {SSHAccess,
         name: name, keypair: fn -> keypair end, uptime_ms: fn -> Agent.get(clock, & &1) end},
        id: name
      )

      assert {:ok, _key} = SSHAccess.private_key(name)
      Agent.update(clock, fn _ -> SSHAccess.window_ms() + 1 end)
      assert SSHAccess.private_key(name) == {:error, :closed}
    end
  end

  describe "children/0" do
    test "starts nothing unless SSH is on" do
      refute Application.get_env(:picture_rail, :ssh, false)
      assert SSHAccess.children() == []
    end
  end
end
