# Protocol ABI fixtures

The checked-in ABI has two full-parity corpora, `v1/` and `v2/`. Each corpus contains one paired
vector (`.json` plus matching `.cbor.hex`) for every known `ClientMsg` and `HostMsg` wire
discriminator: `client/` has 132 files (66 pairs), and `host/` has 104 files (52 pairs). The
`.json` file is the exact UTF-8 document exposed by `NucleicProtocolC.dll`; the matching
`.cbor.hex` file is the exact CBOR wire payload.

`v1` pins the permanently-supported legacy `carbon*` dialect; its bytes are frozen forever because
v1 decoding is permanent under design doc §7.3. `v2` pins the dormant `hydrangea*` dialect. The
corpora differ only in the Hydrangea-owned `carbon*` → `hydrangea*` discriminator spellings;
decoders accept both dialects.

`ProtocolABIFixtureTests` parameterizes the pinning test over `HydrangeaWireDialect.allCases` and
verifies both encodings byte-for-byte, then decodes them back to the same representative value.
`HostMsg.unknown` is intentionally absent: it is the forward-compatibility fallback for future
tags, not a protocol message kind.

After an intentional wire change, regenerate the corpus from the package root with:

```sh
NUCLEIC_UPDATE_PROTOCOL_ABI=1 swift test --filter ProtocolABIFixtureTests.checkedInVectorsMatchTheCodecs
```

The updater regenerates both dialects in one run. Review the fixture diff as an ABI change. Do not
update it merely to make a failing test pass.
