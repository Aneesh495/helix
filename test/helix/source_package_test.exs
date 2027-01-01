defmodule Helix.SourcePackageTest do
  use ExUnit.Case, async: false

  @moduletag :source_package
  @tag timeout: 180_000
  test "complete native source kit is reproducible, isolated and executable" do
    root = Path.expand("../..", __DIR__)
    nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    work = Path.join(System.tmp_dir!(), "helix-source-" <> nonce)
    File.mkdir_p!(work)
    on_exit(fn -> File.rm_rf!(work) end)

    archive = Path.join(work, "helix.tar")
    again = Path.join(work, "again.tar")
    detached = Path.join(work, "detached")
    script = Path.join(root, "scripts/package_source.py")

    if File.exists?(Path.join(root, ".git")) do
      checked!("python3", [script, "check-tracked"], root)
    end

    checked!("python3", [script, "pack", archive], root)
    checked!("python3", [script, "pack", again], work)
    assert File.read!(archive) == File.read!(again)
    assert checked!("python3", [script, "verify", archive, "--tree", root], work) =~
             "Verified "

    checked!("python3", [script, "extract", archive, detached], work)
    refute File.exists?(Path.join(detached, ".git"))
    refute File.exists?(Path.join(detached, "_build"))

    # The extracted kit must reproduce its exact bytes without Git or cwd dependence.
    detached_script = Path.join(detached, "scripts/package_source.py")
    checked!("python3", [detached_script, "pack", again], work)
    assert File.read!(archive) == File.read!(again)

    # Independent mismatch and nonempty extraction controls must fail closed.
    license = Path.join(detached, "LICENSE")
    original = File.read!(license)
    File.write!(license, original <> "\ntampered\n")
    {message, status} =
      System.cmd("python3", [script, "verify", archive, "--tree", detached],
        cd: work, stderr_to_stdout: true)
    assert status != 0
    assert message =~ "archive bytes do not match source tree"
    File.write!(license, original)
    {message, status} =
      System.cmd("python3", [script, "extract", archive, detached],
        cd: work, stderr_to_stdout: true)
    assert status != 0
    assert message =~ "empty destination"

    # Corrupt a known payload byte without modifying the manifest.
    damaged = Path.join(work, "damaged.tar")
    mutation = """
    import pathlib, sys, tarfile
    raw = bytearray(pathlib.Path(sys.argv[1]).read_bytes())
    with tarfile.open(sys.argv[1], 'r:') as a:
        offset = a.getmember('LICENSE').offset_data
    raw[offset] ^= 1
    pathlib.Path(sys.argv[2]).write_bytes(raw)
    """
    checked!("python3", ["-c", mutation, archive, damaged], work)
    {message, status} =
      System.cmd("python3", [script, "verify", damaged], cd: work, stderr_to_stdout: true)
    assert status != 0
    assert message =~ "manifest does not match"

    # Do not inherit another checkout's build path. The nested full native
    # suite excludes only this packaging test, avoiding recursive extraction.
    env = [
      {"MIX_ENV", "test"},
      {"MIX_BUILD_PATH", Path.join(detached, "_build")},
      {"MIX_DEPS_PATH", Path.join(detached, "deps")},
      {"ERL_FLAGS", "+S 2:2"}
    ]
    native = checked!("mix", ["test", "--exclude", "source_package"], detached, env)
    assert native =~ ~r/[1-9][0-9]* tests?, 0 failures/
    smoke = checked!("mix", ["run", "-e", "Helix.Chaos.ScenarioRunner.run_all()"], detached, env)
    assert smoke =~ "All Chaos Scenarios Passed"
    assert checked!("python3", ["clients/python/test_client.py"], detached) =~ "OK"
    checked!("make", ["-C", "c_src"], detached)
    checked!(Path.join(detached, "c_src/helix_crc_test"), [], work)
    IO.puts("Detached Helix source kit: full native suite, chaos, Python client and C CRC passed")
  end

  defp checked!(executable, args, directory, env \\ []) do
    {output, code} = System.cmd(executable, args, cd: directory,
      env: env, stderr_to_stdout: true)
    assert code == 0, "#{executable} failed (#{code}):\n#{output}"
    output
  end
end
