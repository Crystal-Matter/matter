# Crystal chip-tool (WIP)

This is a small Crystal-native controller CLI built on top of this library, loosely modeled after `connectedhomeip/examples/chip-tool`.

## Build

```bash
CRYSTAL_CACHE_DIR=./tmp/.crystal_cache crystal build examples/chip-tool.cr -o ./bin/chip-tool-crystal
```

## Usage

All commands are invoked as:

```bash
./bin/chip-tool-crystal <cluster|command-set> <command> [args...] [--storage-directory <dir>] [--timeout <seconds>]
```

`--storage-directory` persists controller state (the fabric, its certificates, the known nodes and
the unsecured message counter) to `controller.yml` inside that directory, through
`Matter::Storage::YamlFile`. `bin/matter-storage inspect yaml:<dir>/controller.yml` prints it with
the keys and certificates redacted.

## Pairing

Commission a device over IP using a manual pairing code:

```bash
./bin/chip-tool-crystal pairing code 0x1 1495-753-5193 --allow-test-attestation
```

To skip mDNS discovery and target a specific address:

```bash
./bin/chip-tool-crystal pairing code 0x1 1495-753-5193 --address 192.168.1.50:5540 --allow-test-attestation
```

For a Wi-Fi or Thread device already reachable over IP, pass regulatory
information so the commissioner can issue `SetRegulatoryConfig` when its
Network Commissioning feature map requires it:

```bash
./bin/chip-tool-crystal pairing code 0x1 1495-753-5193 --regulatory-location indoor --country-code AU
```

The example devices use the public Matter test PAA and CD signer. The
`--allow-test-attestation` flag explicitly opts in to those credentials.
The controller rejects commissioning without a configured attestation verifier;
applications commissioning production devices must provide their own trusted
PAA certificates and CD signer keys through `AttestationTrustStore`.
The current verifier supports the compact CD CMS profile without signed
attributes; it rejects other CMS profiles. Production trust stores also need
an explicit revocation provider. An unavailable revocation result rejects the
device. The opt-in test fixture reports `Good` only for local examples.

## OnOff

Read the `OnOff` attribute:

```bash
./bin/chip-tool-crystal onoff read on-off 0x1 1
```

Send commands:

```bash
./bin/chip-tool-crystal onoff on 0x1 1
./bin/chip-tool-crystal onoff off 0x1 1
./bin/chip-tool-crystal onoff toggle 0x1 1
```

## Joint Fabric inspection

After commissioning an Administrator, use its node ID and Joint Fabric
endpoint ID to read the Administrator fabric index. An Anchor controller with
Datastore access can also inspect the Anchor node and Datastore status:

```bash
./bin/chip-tool-crystal jointfabricadministrator read administrator-fabric-index 0xA101 1
./bin/chip-tool-crystal jointfabricadministrator icaccsr-request 0xB102 2
./bin/chip-tool-crystal jointfabricdatastore read anchor-root-ca 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read anchor-node-id 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read anchor-vendor-id 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read friendly-name 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read status 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read admin-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read node-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read group-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read group-key-set-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read node-key-set-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read node-acl-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read endpoint-group-id-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read endpoint-binding-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore read node-endpoint-list 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-group 0x1234 "Kitchen lights" null null null view 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore update-group 0x1234 "Kitchen and dining lights" null null null null 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-group 0x1234 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-key-set 0x1235 trust-first @/secure/epoch0.bin 2220000 null null null null 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore update-key-set 0x1235 trust-first @/secure/epoch0-next.bin 2220001 null null null null 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-key-set 0x1235 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-admin 0xA102 "Second administrator" 0xFFF1 @/secure/admin-icac.der 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore update-admin 0xA102 "Updated administrator" null 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-admin 0xA102 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-pending-node 0xB101 "Kitchen switch" 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore refresh-node 0xB101 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore update-node 0xB101 "Dining switch" 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-node 0xB101 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore update-endpoint-for-node 0xB101 2 "Dining switch endpoint" 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-group-id-to-endpoint-for-node 0xB101 2 0x1234 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-group-id-from-endpoint-for-node 0xB101 2 0x1234 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-binding-to-endpoint-for-node 0xB101 2 0xB102 null 3 null 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-binding-from-endpoint-for-node 12 0xB101 2 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore add-acl-to-node 0xB101 view case 0xB102 '0x0006:2:null' 0xA101 1
./bin/chip-tool-crystal jointfabricdatastore remove-acl-from-node 12 0xB101 0xA101 1
```

Use `icaccsr-request` on the joining administrator with Administer access over
CASE and an armed fail-safe. It prints the public CSR in hex. The caller remains
responsible for trust and consent checks, certificate signing and installation.

These commands use the selected controller fabric and its CASE credentials.
Use `--storage-directory` and, when the store has several fabrics, `--fabric-id`
to select the same controller state used for commissioning. Datastore reads
require the Joint Fabric access granted to the Anchor; an ordinary commissioner
receives an access error.
`group-key-set-list` prints key set IDs, security policies, epoch key lengths,
and epoch start times. It does not print the epoch key bytes.
`node-key-set-list` prints each node's key set ID and delivery status.
`node-acl-list` prints each node's ACL list ID, privilege, authentication mode,
subjects, nullable targets, and delivery status; storage-only delivery history
is omitted.
`endpoint-group-id-list` prints each node endpoint's group ID and delivery status.
`endpoint-binding-list` prints each node endpoint's binding target, list ID, and delivery status.
`node-endpoint-list` prints each discovered node endpoint and its friendly name.
The group commands create, update, and remove a Datastore group over CASE.
`add-group` and `update-group` take group ID, friendly name, key set ID, GroupCAT,
GroupCAT version, permission, node ID, and endpoint ID in that order. Use `null`
for an unset optional field; an added group requires a friendly name and a
permission. Permissions are `view`, `operate`, `manage`, or `administer`.
`remove-group` takes group ID, node ID, and endpoint ID. Numeric IDs accept
decimal or `0x` hex notation.
The key set commands take key set ID, security policy (`trust-first`), three
epoch key file/start time pairs, node ID, and endpoint ID. Prefix each binary
key file path with `@`; each file must contain exactly 16 bytes. Use `null`
for both members of an unused epoch pair. The first pair is required, start
times must increase, and the third pair requires the second. The CLI reads
keys from files so they are absent from shell command arguments and never
prints key bytes. Protect the key files with host filesystem permissions.
`remove-key-set` takes key set ID, node ID, and endpoint ID.
The administrator commands add, update, or remove an AdminList entry over
CASE. `add-admin` takes administrator node ID, friendly name, vendor ID, a
DER ICAC file prefixed with `@`, Datastore node ID, and endpoint ID.
`update-admin` takes administrator node ID, friendly name or `null`, ICAC file
or `null`, Datastore node ID, and endpoint ID. `remove-admin` takes
administrator node ID, Datastore node ID, and endpoint ID. The CLI reads
ICAC bytes from a file and prints only the command result; protect the file
with host filesystem permissions.
The node commands add a pending NodeList entry, request a live refresh,
update its friendly name, or remove it. Each takes the target node ID followed
by the Datastore node ID and endpoint ID; `add-pending-node` and `update-node`
take a required friendly name between them. `refresh-node` requires the
target device to be reachable with the Administrator's operational credentials.
The endpoint commands take target node ID and endpoint ID, then a required
friendly name for `update-endpoint-for-node` or a group ID for membership
changes, followed by the Datastore node ID and endpoint ID. A group must
exist in GroupList before it can be assigned to a target endpoint; the
Administrator delivers the change to the reachable target device.
`add-binding-to-endpoint-for-node` takes target node and endpoint IDs, then
binding node, group, endpoint, and cluster fields (use `null` when absent),
followed by the Datastore node and endpoint IDs. Exactly one binding node or
group is required. A node binding requires a binding endpoint; a group
binding has no binding endpoint. `remove-binding-from-endpoint-for-node`
takes the list ID shown by `endpoint-binding-list`, target node and endpoint
IDs, then the Datastore node and endpoint IDs. The Administrator propagates
the Binding change to the target device.
`add-acl-to-node` takes target node ID, privilege (`view`, `operate`,
`manage`, or `administer`), auth mode (`pase`, `case`, or `group`), subjects,
targets, then Datastore node and endpoint IDs. Subjects are comma-separated
node/CAT IDs. Use `null` for an absent list or `[]` for an empty list. Targets
are semicolon-separated `cluster:endpoint:device-type` triples; use `null`
within a triple for an unset field and quote targets in the shell. A target
must specify at least one field. `remove-acl-from-node` takes the list ID
shown by `node-acl-list`, target node ID, then Datastore node and endpoint IDs.
The Administrator propagates the ACL change to the reachable target device.

