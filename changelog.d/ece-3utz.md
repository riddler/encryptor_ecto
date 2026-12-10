### Changed

- The vault pin moves from `encryptor == 0.9.0` to `encryptor == 0.10.0`, so a host resolves `encryptor` 0.10.0 through this package.
- `Encryptor.Ecto.KeyStore` passes `Encryptor.Provider.GcpKms`'s new `unwrap_cache:` option through `:gcp_kms` like the rest of the provider's options, so a host that names the cache and starts its process gets one Cloud KMS `Decrypt` per scope key version per `max_age` per node, while the key table is still read on every call; with the option absent nothing changes.
- `Encryptor.Ecto.KeyStore`'s documentation no longer says the vault's materials cache collapses provider round trips, names the provider's unwrap cache as the one cache on this path, and says how to clear a shredded scope's entries from it.
