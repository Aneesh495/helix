# Native Helix source kit

The complete source kit packages the Mix application, all its native tests,
the reference C CRC implementation, client sources, browser sources, and
algorithm documentation. This is **source**, not a compiled package, a
production cluster deployment, or a claim of complete recovery guarantees.

## Build and verify

Requires Python 3, Elixir 1.15 with OTP 25, Make and a C compiler. The
native Mix project has no Hex dependencies.

```sh
python3 scripts/package_source.py check-tracked
python3 scripts/package_source.py pack /tmp/helix-source.tar
python3 scripts/package_source.py verify /tmp/helix-source.tar --tree .
python3 scripts/package_source.py extract /tmp/helix-source.tar /tmp/helix-detached
cd /tmp/helix-detached
mix test --exclude source_package
mix run -e 'Helix.Chaos.ScenarioRunner.run_all()'
python3 clients/python/test_client.py
make -C c_src
./c_src/helix_crc_test
```

The allowlist is checked against the repository's tracked source paths.
Archives use ordered USTAR regular files with fixed ownership, permissions,
and timestamps; the manifest records each file's exact SHA-256 and size.
The archive SHA-256 authenticates content only when compared with a checksum
obtained through a trusted separate channel. The internal manifest detects
corruption, not a malicious party who can rewrite every byte.

The normal native test entrypoint builds twice, reproduces the archive from
its detached contents, rejects changed bytes and corrupt payloads, then runs
the native suite and local chaos controls from that independent source tree.
The Python client and C CRC are independently exercised there. Browser and
TypeScript source are included; their regular CI remains separate, and this
kit does not bundle npm dependencies or claim a detached browser build.

The smaller [delta algebra source kit](DELTA_ALGEBRA_SOURCE.md) is still
available for isolated CRDT work.
