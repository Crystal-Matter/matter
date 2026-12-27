# Matter 1.6 Joint Fabric implementation status

This page tracks the Crystal implementation against the [Matter 1.6 Core
Specification](https://csa-iot.org/wp-content/uploads/2026/06/23-27349-011_Matter-1.6-Core-Specification.pdf)
and the [official Joint Fabric guide](https://project-chip.github.io/connectedhomeip-doc/guides/joint_fabric_guide.html).
The implementation is still under interoperability development. Treat each
item below as covered only to the extent of its cited tests.

## Available building blocks

`Controller::JointFabricNodeRemoval` implements the committed ordinary-node
subset of Core §11.24.4.2. `NetworkPort#initial_journal` authenticates the
target over CASE and pins its current NOC. Persist that journal with
`JournalStore#load_or_create` on the controller's durable backend, then call
`Workflow#run`. After restart, call `JournalStore#load` before trying to reach
the target, since a completed removal makes its NOC unreadable. The workflow
first saves a snapshot of target-owned group memberships, target-owned
bindings, incoming bindings from other nodes, and non-IPK key sets. It sends
the corresponding JFDS membership and binding removal commands, waits until
all those entries disappear after target delivery, then removes direct Node ID
ACL grants on other nodes. Only after those grants disappear does it send
`RemoveNode`. The IPK key-set entry is fabric bootstrap state and is removed
with the node itself. A lost response leaves the
durable journal at `Removing`; after restart, call `reconcile_removed!` to
advance only if an authenticated Anchor NodeList read proves the node absent.
The workflow never automatically repeats an uncertain `RemoveNode`.

For a CASE ACL that names the departing Node ID alongside other subjects,
the workflow journals the original ACL and stages an otherwise identical ACL
for the remaining subjects. It waits for that replacement to reach Committed
before removing the original, and verifies both conditions before RemoveNode.
An interrupted or lost AddACL response is reconciled by matching the exact
replacement content; a changed original or a replacement missing after the
original disappears stops removal.
Wildcard ACLs cannot be attributed to one Node ID and require an explicit
host policy decision before removal.

CAT-bearing controller targets require an `Effective` receipt from
`SharedFabric.stage_joint_group_revocation` for every CAT authenticated in the
target's current CASE session. The receipt is saved in the removal journal and
rechecked against the Anchor before each removal step. This path rejects
Administrator nodes and wildcard ACL grants. A host must address unsupported grants
and ensure the target remains reachable before starting this workflow. If the
Datastore is unavailable or the target identity changes, removal stops without
deleting its NodeList entry. The host must retain journals and present a
blocked removal for operator reconciliation.

- Controller state stores multiple fabrics and scopes known nodes to a fabric.
  Commissioning and chip-tool selection accept explicit fabric identity.
- Device AddNOC and UpdateNOC bind the issued NOC to the CSR public key. CASE
  verifies the peer's certificate chain, Node ID, and CATs. The verified
  subjects survive session persistence and reach cluster handlers.
- Device UpdateNOC and UpdateFabricLabel use the accessing CASE fabric. Their
  command payloads do not carry FabricIndex; a legacy extra field cannot
  redirect an update, and a fabricless PASE invoke is rejected. UpdateNOC
  accepts omitted ICACValue as specified by the Matter 1.6 wire schema.
- A controller can install an externally issued identity with an ICAC, delegate
  a separate identity under an existing root, and grant that Node ID an ACL
  entry. See `SharedFabric` in the controller library.
- For a Joint Fabric whose ICAC signing key is available locally,
  `SharedFabric.delegate_joint` issues a controller NOC with a non-reserved
  group CAT. `SharedFabric.grant_joint_admin` verifies that identity, the
  expected Anchor CASE peer, and the Datastore root and AnchorNodeID, then uses AddGroup,
  AddGroupIDToEndpointForNode, and AddACLToNode as needed. Repeating the
  grant checks existing Datastore entries before sending commands and calls
  RefreshNode when a matching membership or ACL has CommitFailed. The
  Datastore propagates the pending membership and ACL to the target node;
  callers should observe its status before assuming the controller can access
  that node. Existing `grant_admin` remains available for fabrics that do
  not use the Joint Fabric Datastore.
  The Anchor propagation worker revisits recoverable target delivery failures
  on later polling passes, including after restart, by rearming the node
  through RefreshNode. Each pass retains a bounded retry count; target-side
  ResourceExhausted and ConstraintError remain terminal for automatic retry.
  When a recoverable entry shares a node with a terminal entry, RefreshNode
  prunes that terminal entry as specified in Core §11.24.7.11.
- `SharedFabric.stage_joint_group_revocation` removes one controller from a
  shared group by reissuing every surviving controller NOC on its existing
  operational key at the next GroupCATVersion, then invoking Datastore
  UpdateGroup. The host must provide the complete set of surviving controller
  stores and distribute their new NOCs before relying on continued access.
  The API preserves the group and its endpoint memberships. It returns a
  serializable pending receipt. Save it durably and call
  `SharedFabric.joint_group_revocation_status` until every target ACL is
  Committed at the new CAT version; only then is the old CAT denied on those
  targets. On CommitFailed, call `retry_failed_joint_group_revocation`, then
  poll again. If the Anchor cannot confirm target ACL delivery, revocation
  remains Pending and requires operator follow-up. See Matter 1.6 Core
  §11.24.4.9. If UpdateGroup's response is lost, retry the same stage call
  with the original revoked NOC and survivor stores. It authenticates the
  Anchor, recognizes the already rotated CAT version and ACLs, and returns a
  new Pending receipt without issuing another UpdateGroup. Keep the original
  revoked NOC available until the receipt is obtained.
  For a group with `GroupKeySetID`, supply a `JointGroupKeyRotation` containing
  the previous key set ID and a new, unused `DatastoreGroupKeySetStruct` with
  fresh epoch keys. The method stages `AddKeySet` before one `UpdateGroup`
  carrying both the replacement key set ID and next CAT version, as required
  by Core §11.24.4.5. The host must retain the rotation input for retries and
  securely install the new epoch key on every surviving groupcast controller;
  the Datastore only distributes it to target devices. A keyed receipt remains
  Pending until the replacement key set and group mapping are committed on
  every target and an unneeded prior key set has been removed. Never treat a
  queued Datastore update as proof of revoked unicast or groupcast access.
- After JCM, a joining Administrator can use
  `JointFabricDeviceMigration.cross_signed_issuer` with its original ICAC
  private key and A's cross-signed ICAC. The resulting issuer's
  `delegate_controller` method gives a B-ecosystem controller its own
  operational key and a group CAT NOC on Fabric A. Install that identity in a
  controller store, then call `SharedFabric.grant_joint_admin` through A's
  Datastore for each target device and wait for the node ACL to commit.
  The issuer keeps B's ICAC private key; the delegated controller receives
  only its operational key. The two-JFA E2E scenario verifies that the
  migrated A device denies access before the Datastore grant, accepts B's
  cross-signed controller afterward, and retains access after restart.
- Joint Fabric Administrator (0x0753) and Datastore (0x0752) have typed Matter
  1.6 schemas and cluster handlers. Datastore entries track Pending,
  Committed, DeletePending, and CommitFailed. The controller synchronizer
  applies key sets, groups, ACLs, and bindings to nodes and records outcomes.
  For legacy keyed groups, it reads the target's CurrentFabricIndex under CASE
  before writing GroupKeyMap, including when the map is empty. An advertised
  Groupcast server without GKM GroupcastAdoption uses legacy Groups commands.
  The official SDK group recipient E2E covers first key set and group delivery.
  Legacy Groups GroupName allows 16 UTF-8 bytes while Datastore FriendlyName
  allows 32. Delivery sends a UTF-8-safe 16-byte prefix for longer names and
  retains the full name in the Datastore. The SDK migrated-device E2E checks
  first keyed membership and key/CAT revocation after JCM. It also checks that
  a Crystal Anchor delivers a Binding entry to the pinned SDK device's endpoint
  1, observes the SDK Binding attribute over CASE, and retires that binding
  through the committed ordinary-node removal workflow before deleting its
  NodeList entry. This tests Crystal-to-SDK device delivery, not the pinned
  SDK JFA's separate Binding propagation path.
  The same fixture adds a direct Node ID ACL for a revoked controller through
  the Crystal Anchor's Datastore, observes restored CASE access to the SDK
  device, removes the exact ACL ListID, and observes access denied again. This
  covers Crystal-to-SDK ACL delivery and removal, not the pinned SDK JFA's
  separate ACL deletion path.
  RemoveGroup retires a rotated key set from every node that received it,
  including nodes that never joined the group.
  RefreshNode rejects a target ProxyView ACL, which the Matter 1.6 Datastore
  privilege enum cannot represent, before changing local Datastore lists; the
  node remains Pending for an operator to resolve the incompatible ACL.
  When RefreshNode finds an endpoint missing from Descriptor PartsList, it
  removes that endpoint's NodeEndpointList entry and committed group/binding
  snapshots. Recoverable group and binding additions and removals remain in
  the Datastore and are delivered if the endpoint appears in a later RefreshNode;
  they are not sent to an endpoint absent from the current PartsList.
  An opt-in Groupcast Listener target accepts the provisioned key sets through
  GKM, adopts the fabric, and applies endpoint group membership through root
  Groupcast JoinGroup/LeaveGroup. RefreshNode imports Groupcast membership
  when present. It also reconciles Groups and Binding on endpoint 0 when those
  clusters are advertised there, while NodeEndpointList continues to contain
  only the target's Descriptor PartsList endpoints. The target derives
  fabric-scoped AuxiliaryACL entries for
  authorized group endpoints and hides legacy GKM maps from an adopted fabric.
  An opt-in Sender on the same shared fabric can provision send-only membership
  with no listener endpoints and transmit authenticated group commands using
  its fabric credentials and a durable outbound counter. The optional
  provisional PerGroup feature routes messages to Fabric ID and Group ID scoped
  multicast addresses. Listener subscriptions and UsedMcastAddrCount follow
  the selected policy across restart, LeaveGroup, and fabric removal; Sender-only
  memberships count their destination policy without joining a receive socket.
- The Joint Commissioning workflow verifies the joining administrator's
  operational VID proof, NOC chain, and Administrator CAT before issuing a
  NOC. A wildcard AdministratorFabricIndex discovery result must also expose
  the Joint Fabric Administrator device type and server cluster on its
  Descriptor endpoint, even when PartsList omits that endpoint. The pinned
  SDK v1.6.0.0 JFA example hosts the JFA server on endpoint 1 but advertises
  only Color Temperature Light as its device type. The official interop
  workflow corrects that example's DeviceTypeList before building it; Crystal
  rejects the unpatched example at JCM discovery. The reachable Anchor
  Administrator device performs Announce and the ICAC exchange; the returned
  certificate is checked against the previously
  authenticated key and Anchor root. Trust anchors, attestation, and consent
  are explicit host decisions. Pending registration and the cross-signed ICAC
  persist across restart. On the joining side, outbound CASE to a discovered
  Anchor must carry both Administrator and Anchor CATs in the authenticated
  peer subjects and an Anchor ICAC issued by the accessing fabric's root
  before the first Joint
  Fabric attribute read. CASE validates the peer NOC through that ICAC; this
  additional check rejects ordinary administrators that advertise an Anchor.
  The joining Administrator verifies the exact endpoint named in
  AnnounceJointFabricAdministrator. Its Descriptor device type and server list,
  AdministratorFabricIndex, operational Vendor ID, and accessing-fabric
  identity must agree; another valid JFA endpoint cannot stand in for it.
  Participant Administrator follow-up checks the authenticated Administrator
  CAT before endpoint discovery. Known-address Anchor Datastore registration
  paths apply both role checks before reading or changing the Datastore.
  During the joining Administrator's JCM fail-safe session, AddNOC requires
  the current Administrator CAT in the NOC and the current Anchor CAT as
  CaseAdminSubject, using the local Datastore GroupList. A host using the JFA
  service outside the worked example must wire
  `CredentialService#on_validate_add_noc` with the same JCM-scoped policy.
  For AddICAC or a deferred handoff interrupted before
  CommissioningComplete, the pending record also retains the observed
  cumulative fail-safe deadline and the joiner's original fabric identity.
  `JointCommissioning::Workflow#recover_abandoned_pending` can clear that
  record after the deadline only when CASE to the original fabric reads an
  unfiltered Fabrics list showing the original identity and no Anchor fabric
  identity for the joining node. The caller must supply original-fabric
  controller credentials and the peer address; the default network port
  performs the CASE exchange and read. A custom `RecoveryPort` must provide
  equivalent authentication. Deferred recovery additionally requires the
  matching saved handoff and removes it with the registration in one storage
  transaction. Acknowledged completion still resumes through the existing
  registration path. The three-Administrator E2E fixture interrupts a deferred
  handoff before Anchor finalization and checks the provisional fabric, real
  rollback, and authenticated controller recovery. Legacy records without the
  saved deadline remain blocked.
- The device implements SignVIDVerificationRequest and
  SetVIDVerificationStatement, including signed challenge binding, fabric
  filtering, persistence, and fail-safe rollback. The controller verifier
  requires a trusted operational root or verified VID statement.
  AddNOC and SetVIDVerificationStatement enforce operational Vendor IDs from
  1 through 0xFFF4; reserved IDs return their Matter 1.6 command statuses.
  SignVIDVerificationRequest reports ConstraintError for a challenge with an
  invalid length while preserving the command's typed TLV decoding. VID
  metadata changes and fail-safe rollback report Fabrics and NOCs updates to
  active subscribers. ArmFailSafe(0) removes a pending AddNOC fabric or restores
  an UpdateNOC identity while the device remains running. The fail-safe's NOC
  rollback snapshot is also journaled to the device store before a fabric
  document changes. At startup, an unacknowledged AddNOC is removed before CASE
  or operational discovery starts, and an unacknowledged UpdateNOC restores its
  previous certificate, key, node ID, and CATs. Fabric-scoped orphan ACL entries
  are removed and persisted before the journal is cleared. A successful
  CommissioningComplete clears the journal before acknowledging the command.
  If a later callback or the network response fails, the credentials remain
  committed, as with a lost acknowledgement. CommissioningComplete also
  persists accepted Terms and Conditions in the same file transaction as the
  credential journal clear; direct acceptance outside a fail-safe is persisted
  before SetTCAcknowledgements reports success. File-backed crash regressions
  cover both paths, failed file flushes, and a failed journal clear.
- DNS-SD understands Joint Fabric `JF` role bits and `CM=3`. A Joint Fabric
  Administrator example exposes the mandatory device type (0x0130) and both
  clusters. It advertises Anchor status only when explicitly provisioned with
  an Anchor CAT and ICAC, and requires explicit local consent to open a Joint
  Commissioning window. A freshly commissioned but unprovisioned Administrator
  serves the specified fail-safe and ICAC validation statuses while its
  AdministratorFabricIndex remains null.
- AddICAC stores a provisional AdministratorFabricIndex and its rollback value
  in one cluster document. A restart before CommissioningComplete restores the
  previous index before the cluster serves reads. The service treats the
  cross-signed ICAC as uncommitted until its persistence callback returns. A
  host must persist the ICAC and cluster's post-commit document in one backend
  transaction inside that callback. The worked JFA example does so for YAML,
  SQLite, and PostgreSQL backends. Failed file transactions roll back their
  in-memory tree, including when an inner transaction raises. A crash before
  the transaction restores the previous index and ICAC; a crash after it
  restores the new pair, even if the service had not yet cleared its in-memory
  marker. Hosts with a callback
  that stores only the ICAC must still reconcile the validated committed fabric
  during startup, before serving reads or advertising operationally. A service
  configured without a persistence callback provides no durable ICAC commit.
  In the JFA example, CommissioningComplete writes the ICAC, the post-commit
  AdministratorFabricIndex, accepted Terms and Conditions, and the device's
  NOC journal clear in one backend transaction. A failed write leaves the
  live fail-safe and provisional state available for retry or rollback.
  File-backed restart and live-retry regressions cover this commit boundary.
  Other hosts must wire both commissioning commit callbacks to the same
  backend for this guarantee. A storage commit can succeed even if the
  CommissioningComplete response is lost; a commissioner should reconcile
  the committed fabric before trying to repeat provisioning.
- The Docker two-administrator test bootstraps separate fabrics, performs the
  JCM credential exchange between the Crystal implementations, and checks the
  stored cross-signed ICAC. CommissioningComplete is deferred to the Anchor
  JFA and acknowledged before the controller publishes the joined identity.
  The pending handoff survives restart and an acknowledged result can be
  reconciled after the fail-safe deadline.
- Anchor transfer has a persisted candidate journal and participant follow-up
  for cross-signing and removal of the old fabric. Administrator removal has a
  consent gate, persisted journal, Datastore update, and Administrator CAT/NOC
  rotation. The Docker three-administrator test jointly commissions B and C,
  transfers the Anchor from A to B, and removes A. It interrupts B after
  TransferAnchorComplete, restarts it with a persisted FollowingUp journal,
  and verifies participant follow-up without changing B's NOC or the
  Administrator CAT version again. It also interrupts after A completes its
  individual follow-up while C is still pending, restarts B, and verifies
  that only C's follow-up runs on resume. It also restarts B after a lost RemoveFabric
  acknowledgement, verifies the persisted journal blocks replay,
  and reconciles the result. It also restarts B after a lost RemoveAdmin
  acknowledgement, checks the removal in B's persisted AdminList over CASE,
  and resumes CAT/NOC rotation only after checked reconciliation.
  Removing the fabric bound to the endpoint-1 JFA also clears its pending Anchor transfer journal;
  a reused fabric index cannot resume transfer from the former fabric.
  Recovery binds the journal to the prior Administrator CAT version, the exact
  pre-removal AdminList and outgoing entry, the Anchor root certificate and
  fabric index, and a Datastore state matching its durable record. The Anchor
  rejects journals missing these snapshots instead of guessing an outcome.
  An explicit no-effect recovery path also checks B's durable Datastore after
  an interruption before RemoveAdmin: the outgoing Administrator must still
  have the journaled entry, including its ICAC, even if unrelated Datastore
  changes advanced the cluster-wide DataVersion,
  and the Administrator CAT must remain unchanged. The three-Administrator
  Docker scenario now exercises this path by adding an unrelated Group entry
  after B restarts, checking the advanced DataVersion and unchanged ICAC,
  reconciling the no-effect outcome, and then completing removal. A resumed
  removal at DatastoreRemoved or AnchorRotated also compares the entire live
  AdminList with the pre-removal journal snapshot and rejects a changed
  participant set before issuing another credential rotation. B and C remain
  registered while B is also restarted after lost Anchor and participant rotation
  acknowledgements. Recovery uses fresh CASE and a host-supplied 32-byte
  nonce in SignVIDVerificationRequest to prove possession of the target's
  current NOC. It checks the complete NOC chain against the local root,
  exact fabric and Node ID, and the journaled Administrator CAT version;
  Anchor recovery also checks the selected Anchor CAT version. Recovery sends
  CommissioningComplete over that CASE session: success commits a provisional
  NOC, while NoFailSafe confirms no pending fail-safe. It then proves the NOC
  again with a fresh challenge before advancing the journal. The separate
  `reconcile-anchor-rotation-no-effect` command handles an interruption after
  the Anchor saved its new Datastore CAT and ACL but before its UpdateNOC took
  effect. It requires a fresh CASE signature over the host's 32-byte nonce,
  the exact pre-rotation NOC saved in the removal journal and still present
  in the durable fabric record, the journaled prior
  Administrator CAT and current Anchor CAT, a matching live and durable
  Datastore snapshot, no armed fail-safe, and no pending credential undo
  journal. A legacy journal without a pre-rotation NOC cannot take this path.
  Recovery rechecks the local state after the signed proof before rewinding
  the removal journal to `DatastoreRemoved`; the already saved Datastore CAT
  and ACL stay in place because the retry applies their update idempotently.
  An old CAT without those checks remains inconclusive: an armed fail-safe
  could still commit a provisional rotation. The three-Administrator Docker
  scenario exercises this no-effect command after restarting the Anchor at
  the Datastore-to-UpdateNOC boundary, then retries the rotation.
  A `RotatingParticipant` interruption before C's UpdateNOC can likewise
  reconcile no effect only when the journal saved C's exact pre-rotation
  NOCStruct before the command. The promoted Anchor checks its frozen
  AdminList, CAT version, participant order, and durable Datastore, then
  obtains C's private host witness of the durable old credential, endpoint
  binding and role, and cleared fail-safe and credential undo journal. B
  separately authenticates C over CASE and verifies a fresh signed challenge
  against that exact NOCStruct. Before the final witness, B durably saves a
  recovery lease ID in its removal journal. B then asks C through their
  authenticated private host channel to persist a lease bound to B, C, the
  fabric, and the outgoing credential before C returns a fresh witness. C
  rejects Matter command invokes and attribute writes while leased, except
  for the authenticated CASE VID-signature command B needs to verify C during
  crash recovery. That command does not mutate credentials. C also guards its
  public fail-safe, credential, and fabric mutation APIs while leased.
  C restores the lease and its guards before starting its network transport
  after a restart. B rewinds its journal only after checking the leased
  witness, then asks C to release the exact lease after the rewind is
  durably saved. A failed B save or lost release acknowledgement leaves the
  lease in place or lets B retry release idempotently from its journaled ID.
  This implementation serializes Matter invokes, the example's private
  credential exchange loop, and the full fail-safe, credential,
  fabric-table, and group-key mutation calls used by the example. They hold
  the device's reentrant protocol lock during lease acquisition. A direct
  host call that entered before acquisition must finish before C can inspect
  and install the lease. A persisted lease paired with a pending credential
  undo journal stops startup before the journal can roll back the credential.
  A conflicting saved fabric binding also stops startup before
  reconciliation can erase recovery evidence.
  Raw backend writes, mutable returned objects, direct configuration setters,
  and replacing guard callbacks remain trusted host capabilities outside the fence.
  Leases have no timeout and never release automatically; a stranded lease
  requires authenticated B recovery or operator repair after checking B's
  durable journal. The host must restrict the private command channel to the
  intended B and C processes and protect its storage; the nonce establishes
  witness freshness but cannot authenticate that channel. Legacy journals
  without the credential snapshot and independent participants without an
  equivalent durable lease and witness fail closed. The three-Administrator
  Docker scenario interrupts B before its rewind save and after its durable
  write but before the acknowledgement, verifies a competing ArmFailSafe is
  Busy before and after C restarts, and completes the checked retry after B
  releases the lease.
  Before A's authorized removal, B rejects an unconsented
  request to remove C and the test checks that C's fabric, B's AdminList, and
  the Administrator CAT version are unchanged. The former
  Anchor subscribes to the new Anchor's authenticated Datastore and suspends
  Joint Commissioning when that view is stale. The subscription discovers the
  active Datastore endpoint through Descriptor reads and verifies its root and
  Node ID over CASE; promotion binds the copied store to B's fabric and retires
  B's bootstrap store. A rotated nonzero Anchor CAT version remains valid after
  restart. The subscription is invalidated if its fabric changes. A joined
  Crystal JFA verifies its committed cross-signed ICAC against the fabric root.
  A local signer must prove possession of the committed key; an SDK-owned
  remote signer may use a different ICAC ID when the cross-signed public key
  matches its original, SDK-commissioned bootstrap ICAC public key rather
  than the joined fabric's operational intermediate key. Without a retained
  bootstrap endpoint, restart verifies that key against the still-installed
  original Anchor fabric and restores its controller identity before restoring
  the joined Administrator service.
  The transfer journal records each completed Administrator credential rotation
  and identifies an uncertain in-flight rotation. After restart, the caller
  must inspect that Administrator's NOC/CAT and reconcile the rotation before
  resuming; completed rotations are skipped. A three-Administrator spec covers
  interruption during the second rotation.
  A candidate interrupted in `Copying` can reconcile a Datastore copy only
  when its journal contains the exact pre-transfer NOC, ICAC, fabric identity,
  and CATs and its durable Datastore, IPK, bindings, and role match the frozen
  old Anchor snapshot. Older journals without that credential snapshot remain
  blocked. A candidate interrupted in `Rotating` proves the selected old
  Anchor or second Administrator's committed NOC with fresh CASE and a signed
  host nonce. Recovery checks the exact new fabric, Node ID, Administrator CAT,
  active target, and already completed rotation prefix before saving the
  reconciled stage. The official three-Administrator scenario restarts at each
  of these boundaries and verifies that recovery does not repeat a committed
  copy or credential rotation.
  A candidate restart after a lost TransferAnchorRequest acknowledgement reads
  the old Anchor's Datastore over CASE. A still-Committed snapshot permits a
  retry. A frozen DeletePending snapshot alone cannot identify which
  Administrator initiated the transfer, so recovery stops until a trusted
  host supplies a nonce-bound witness matching the old fabric, root, Anchor
  Node ID, and candidate Node ID. The Crystal Docker fixture obtains that
  witness from the old Anchor's persisted requester through its private
  command channel, then resumes the Requested stage without sending the
  request again. An independent Anchor needs an equivalent trusted host
  witness; the Matter 1.6 JFA cluster has no requester read attribute.
  The three-Administrator Docker scenario injects the lost acknowledgement,
  restarts B, checks the fail-closed path, and continues after reconciliation.
- The Datastore accepts CASE reads and commands only while this device is the
  Anchor. During transfer it remains readable for the candidate's frozen
  snapshot; after TransferAnchorComplete, the former Anchor rejects Datastore
  reads and commands, including after restart. Its propagation worker stops
  when the Datastore freezes.
- A dedicated Docker RefreshNode test observes an offline node fail propagation,
  then commissions it and confirms live endpoint and ACL reconciliation to
  Committed over CASE.
- `Controller::IpkRollout.update_key_set_safely` is the host-side path for a
  KeySet0 update that evicts a retained IPK epoch. Before invoking the cluster
  command, it checks every ordinary node in `NodeList` has a `Committed`
  KeySet0 entry in `NodeKeySetList`, and every other Administrator in
  `AdminList` has acknowledged the exact current KeySet0. An acknowledgment
  binds the Administrator Node ID, Fabric ID, Anchor root certificate digest,
  and full KeySet0 digest. Missing, stale, or wrong-fabric acknowledgments
  block eviction; the host can retry after the offline participant has
  reconnected and adopted the current key set. The Administrator's trusted
  host must issue its acknowledgment only after durable local adoption.
  Matter GKM `KeySetRead` omits key bytes, so an ordinary remote read cannot
  prove the exact IPK material. The Anchor host must serialize the preflight
  and update against concurrent direct KeySet0 writes. The wire-level JFDS
  `UpdateKeySet` command remains available and does not enforce this policy;
  callers using it directly are responsible for safe rollout.
- Opt-in controller Datastore registration journals AddPendingNode before the
  device's final CASE, then RefreshNode after acknowledged commissioning. The
  Anchor CASE adapter checks NodeList before AddNOC and rejects an occupied
  Node ID even when its FriendlyName matches. A first AddPendingNode also
  rejects any existing entry; only a durably acknowledged local registration
  may treat a matching Pending entry as a retry. If AddPendingNode's response
  is lost, the journal remains Pending because NodeList has no attempt token
  that proves ownership against a concurrent Administrator. The host must
  reconcile that entry; automated retry cannot safely claim or remove it.
  The read and subsequent AddPendingNode are not atomic across Administrators,
  so hosts should coordinate Node ID allocation. The current wire schema has
  no attempt token to distinguish concurrent same-name AddPendingNode calls. A Joint
  Commissioning workflow without this opt-in registrar requires an authenticated
  Anchor `node_list_check` callback and fails closed when it is absent. The
  `RemoteDatastoreRegistrar#node_list_check` adapter uses the same CASE NodeList
  reader as device registration; its lookup and a later AddAdmin are not atomic
  across Administrators. Known failures
  remove the pending entry. A lost CommissioningComplete result requires
  explicit reconciliation before removal. An opt-in Commissioner starts a
  retry worker that scans the durable controller journal immediately at startup
  and periodically thereafter. A durably pending AddPendingNode attempt is retried
  before the saved commissioning deadline, while an acknowledged completion is
  retried through RefreshNode. An uncertain Completing stage remains blocked
  until authenticated reconciliation; the worker does not remove that entry.
  Retry delivery and foreground registrar mutations are serialized through the
  journal save, so a delayed retry cannot overwrite a newer completion stage.
  Journal mutations use short atomic StateStore updates; network delivery stays
  outside the storage transaction. Each retry resolves its fabric from fresh
  state before sending a command, so a removed controller identity is skipped.
  A Joint Commissioning workflow owns its worker while its inner Commissioner
  uses the same registrar. Closing the owner wakes an idle worker immediately
  and waits for any active delivery before the controller client closes.
  Focused controller specs cover the
  journal, retry, and network command behavior. A dedicated Docker scenario
  first commissions a Crystal switch with official chip-tool, then joins the
  Anchor fabric through the opt-in registrar; it observes the pending NodeList
  record before final CASE and the committed node, endpoint, and ACL afterward.
- `JointFabricDeviceMigration` provides the post-JCM Fabric B device migration
  sequence from Core §12.2.5. It keeps B's A-fabric operational ICAC separate
  from the cross-signed ICAC used to issue device NOCs. It verifies the latter
  against B's original ICAC key, the
  current Administrator CAT on B's authenticated Datastore, and A's root and
  IPK on A's authenticated Datastore. It then opens an enhanced commissioning
  window over B CASE, attests the target, adds a pending A NodeList entry after
  AddNOC and before CommissioningComplete, then verifies A CASE and refreshes
  the A NodeList entry after successful completion. A confirmed commissioning
  failure removes the pending entry; an ambiguous result retains it until
  authenticated recovery proves whether A committed. Only after the A
  NodeList commits does migration remove B from the device and B's NodeList.
  Before each removal and when checking whether an interrupted removal had
  no effect, B reads its Datastore over CASE and requires exactly one entry
  for the source Node ID. That entry must still be committed.
  Each local Datastore registration carries a durable attempt ID. Before
  cleanup sends RemoveNode, it changes that registration to Removing in the
  shared controller store. Other library writers cannot stage the same Node ID
  until removal succeeds or an authenticated NodeList read proves it absent.
  An uncertain RemoveNode result remains Removing across restarts and is not
  replayed automatically. The guard coordinates writers using the same
  controller store; a separate JFA that writes the Anchor Datastore directly
  must be excluded by deployment policy because RemoveNode has no conditional
  attempt ID on the wire.
  A per-device journal blocks automatic replay of uncertain commands;
  authenticated CASE and Datastore reads allow explicit reconciliation when a
  command took effect or provably had no effect. The latter restores the prior
  journal stage so an operator can retry. A partially applied command remains
  uncertain until its postcondition is met or an operator repairs the device
  and Datastore state. Completion reconciliation checks both A's committed
  NodeList entry and B's absent device fabric and NodeList entry, guarding
  against split ownership. After that authenticated proof, it deletes the
  stale B device record from the controller store before journaling Complete;
  a failed local save leaves the removal stage pending for reconciliation.
  Migration and rollback reject empty Fabrics lists, reserved or duplicate
  fabric indexes, and repeated root and fabric ID pairs before selecting a
  removal target or accepting evidence of removal. Different roots may use
  the same fabric ID. The same report must include the surviving fabric's
  root, fabric ID and device Node ID. A list containing only unrelated
  fabrics cannot confirm removal, even after a successful CASE exchange.
  Rollback is available before B removal. An
  interrupted rollback can be resumed explicitly: authenticated reads check
  whether each A NodeList and device fabric removal took effect before issuing
  only the remaining command. Once both removals are proven, it deletes the
  stale A device record from the controller store before marking the rollback
  complete. For journals already marked Complete or RolledBack by an older
  release, the consented `reconcile-device-migration` command authenticates
  the corresponding remote postcondition and removes any stale controller
  node record without replaying removal commands. The JFA example now
  publishes its IPK as GroupKeySetID zero.
  The migration journal also records the device's CommissioningComplete
  acknowledgement before the controller node record is saved. If a process
  crashes in that window, recovery validates both fabric CASE sessions, B's
  committed NodeList entry, A's matching staged NodeList entry, and the A
  fabric descriptor before restoring the local node record. The journal also records
  the device's reported maximum cumulative fail-safe duration immediately
  after ArmFailSafe. If CommissioningComplete's reply is lost, recovery waits
  that full duration plus a safety margin using a fresh monotonic interval,
  then repeats the authenticated checks to establish durable A ownership.
  The saved UTC deadline is diagnostic and never shortens this wait, even if
  the controller clock changes during a restart. A fabric visible before the
  wait may still be provisional. A restarted `migrate-device` automatically
  performs this proof and continues if it succeeds;
  other uncertain mutation stages still require explicit reconciliation.
  Older journals lacking the reported duration remain uncertain and require
  manual repair rather than adopting A from a UTC timestamp alone.
  Recovery atomically assigns attempt IDs to older journals and matching
  staged Datastore records that predate attempt tracking. A failed
  CommissioningComplete may leave the A Datastore entry Committed while the
  device's A fabric rolls back under fail-safe. After authenticated proof that
  the A fabric is absent, cleanup can remove that matching Committed entry.
  A lost RemoveNode result retains the durable removal guard until an
  authenticated NodeList read proves absence.
  Journals saved before AddPendingNode moved ahead of CommissioningComplete
  are marked as legacy during load. If such a journal resumes after A was
  commissioned and no A Datastore entry exists, migration verifies A CASE,
  B ownership, and the recorded device peer before staging the missing entry.
  The staging intent is durable before the Anchor command, and the local
  guard is released only after a Committed NodeList read.
  An old `AddingAnchorNode` journal uses the explicit
  `resume-anchor-registration` command for the same recovery. If the prior
  AddPendingNode request never reached the Anchor, this command reuses its
  durable local attempt and stages the missing entry after authenticated A
  and B checks; ordinary `migrate-device` still refuses to replay an
  uncertain command automatically.
  The local command channel accepts `reconcile-device-migration` after an
  authenticated completed postcondition, `reconcile-device-migration-no-effect`
  after authenticated proof that the command had no effect, and
  `resume-rollback-device-migration` for a partially completed rollback. All
  retain the same consent and selected fabric/device identity checks as
  `migrate-device`.
  If AddPendingNode has created an A NodeList entry but propagation remains
  Pending or CommitFailed, `resume-anchor-registration` explicitly sends
  RefreshNode and waits for a Committed entry without repeating AddPendingNode.
  The default JFA has only endpoint 1. Endpoint 2 is removed before startup
  unless the bootstrap Datastore retention option is enabled, so wildcard JCM
  reads cannot encounter an unprovisioned second JFA.
  With `MATTER_JFA_KEEP_BOOTSTRAP_DATASTORE=1`, endpoint 2 keeps both B's JFA
  service and Datastore bound to B after endpoint 1 joins A. The two services
  retain separate AdministratorFabricIndex, ICAC and Anchor role records, and
  B's NodeList remains available until migration completes. On restart, the
  bootstrap fabric is restored before the joined fabric; removal of A keeps
  B's JFA credentials and endpoint available. The
  Docker two-JFA test migrates a real switch from B201 to A201 and verifies A
  CASE, absence of the B fabric, and NodeList movement in both Datastores.
  The dedicated Linux GitHub Actions Docker E2E migrates the pinned official Matter 1.6 SDK
  all-clusters app as an independent ordinary device from B202 to A203. It
  verifies the SDK device's sole A fabric over fresh CASE, its A-issued NOC
  with B's cross-signed ICAC, and the moved NodeList entries. SDK development
  PAA/CD credentials and revocation allowance are opt-in test fixtures. This
  case runs in separate jobs for SDK v1.6.0.0 and v1.6.1.0. Each job verifies
  its SDK tag and mounts the same build into Compose for both migration and
  bridged commissioning. [Both builds passed both scenarios](https://github.com/Crystal-Matter/matter/actions/runs/51219254079)
  on PR #777. The migration spec runs only when
  `MATTER_E2E_SDK16_MIGRATION=1`; the regular Docker suite skips the extra
  device handoff. The SDK fixture now interrupts B after it durably records
  `RemovingOldFabric` but before sending RemoveFabric to the SDK device. After
  B restarts, fresh CASE from both fabrics confirms the SDK device still has
  both credentials, both Datastores retain their node entries, and an ordinary
  retry remains blocked. Authenticated no-effect reconciliation permits B to
  retry RemoveFabric.
  The same SDK fixture then withholds the successful RemoveFabric response
  before MRP acknowledgement or IM delivery. After B and the SDK process
  restart, A establishes fresh CASE and reads the SDK device's sole A fabric
  while B still retains its old NodeList entry. B blocks an ordinary replay,
  rejects a no-effect claim, and records `OldFabricRemoved` only after
  authenticated reconciliation. It then removes only B's old Datastore entry.
  The test checks that the removal command was sent exactly once.
  Before that handoff, the fixture interrupts after B durably saves the
  device's cumulative fail-safe bound but before AddNOC or AddPendingNode.
  It restarts B and the device, verifies B remains the sole owner, checks that
  an ordinary retry cannot commission A, and uses authenticated no-effect
  reconciliation after the full recovery interval before retrying successfully.
  The SDK fixture also interrupts after AddNOC succeeds and the provisional A
  CASE path works, but before CommissioningComplete. After B restarts, it
  confirms both SDK device fabrics are visible. A normal retry waits the full
  advertised cumulative fail-safe bound, then refuses to advance the journal
  when A has rolled back. Authenticated no-effect reconciliation then observes
  the SDK's rollback to B alone, removes any staged A NodeList entry, and
  permits a clean retry.
  During the provisional interval, the pinned SDK omits B's ICAC from a fresh
  B CASE Sigma2; the test reads through its preexisting B session and requires
  a fresh B CASE after rollback.
  On the SDK retry, B receives the device's successful
  CommissioningComplete reply and drops it before MRP acknowledgement or IM
  delivery. After B and the SDK process restart, the test observes both fabric
  CASE paths and NodeLists without
  treating the visible A fabric as durable yet. B waits the SDK device's
  advertised cumulative fail-safe bound plus the recovery margin, authenticates
  the completed handoff, and continues to the old-fabric removal boundary
  without recommissioning the device. The test records one completion command
  send and checks that recovery sends no duplicate.
  A separate SDK rollback identity exercises the acknowledged side of that
  boundary: B saves the successful CommissioningComplete acknowledgement and
  stops before saving the A controller node. After B restarts, fresh CASE
  confirms both SDK fabrics, both Datastores retain the device, and the local
  A node is absent. A normal migration retry authenticates that state,
  restores the local node, and reaches Anchor registration without waiting for
  fail-safe expiry.
  The Crystal switch fixture also injects an interruption after it commits
  CommissioningComplete but before B durably records acknowledgement. It
  restarts B and checks that recovery waits the advertised cumulative fail-safe
  bound and verifies both fabrics before continuing. This tests the ambiguous
  persisted result; it does not drop a UDP packet on the wire.
  After that recovery, the fixture interrupts before Anchor verification,
  restarts B, and requires authenticated no-effect reconciliation before
  verification may be retried. For the later AddingAnchorNode stage, modern
  commissioning has already preregistered the device in A's NodeList. The
  fixture verifies that a committed entry rejects a no-effect claim and leaves
  the uncertain journal unchanged.
  The same scenario then interrupts B after the Anchor Datastore commits
  the refreshed node but before B advances its durable per-device journal. After
  restart, B refuses to replay RefreshNode. Reconciliation rejects a missing
  Anchor NodeList entry while B still owns the device, then accepts the
  restored committed entry and completes the handoff.
  Before device RemoveFabric, the fixture also interrupts after B durably
  records RemovingOldFabric, restarts B and the device, verifies both fabrics
  and NodeLists remain, and requires authenticated no-effect reconciliation
  before retrying the removal.
  Before B's Datastore RemoveNode, the fixture now interrupts after saving
  RemovingOldNode, restarts B, checks that its NodeList is unchanged, and
  requires authenticated no-effect reconciliation before retrying RemoveNode.
  The independent SDK migration fixture exercises the same pre-RemoveNode
  restart boundary after the SDK device has moved to A. It verifies fresh A
  CASE, the SDK device's sole A fabric, B's unchanged NodeList, blocked
  automatic replay, and authenticated no-effect reconciliation before retry.
  It also restarts B after the migrated device commits RemoveFabric and after
  B's Datastore commits RemoveNode, with each acknowledgement lost before the
  migration journal advances. The first reconciliation rejects a missing
  Anchor NodeList entry while B's old NodeList entry remains; after restoring
  A's committed entry, it verifies A CASE and the absence of the device's B
  fabric before proceeding. The second restart verifies the old B NodeList is
  absent and completes the journal without sending RemoveNode again.
  Before that handoff, the fixture uses a separate A Node ID to roll back the
  same device after a committed Anchor registration. It restarts B after
  durably saving `RollingBack` but before sending Anchor RemoveNode. Fresh
  CASE to the SDK device and authenticated NodeList reads show both fabrics
  and registrations still present; an ordinary forward retry stays blocked,
  while explicit rollback resumes the removal sequence. It then restarts B after
  Anchor RemoveNode commits but before B advances its rollback journal,
  refuses automatic replay, then explicitly resumes. The device then commits
  Anchor RemoveFabric, but its encoded InvokeResponse is discarded at the
  target's outgoing packet boundary before UDP transmission or MRP caching.
  B times out and restarts with a RollingBack journal. The fixture counts one
  handled RemoveFabric request and no replay during reconciliation.
  Authenticated CASE and Datastore reads prove B ownership persists
  and A's fabric and NodeList entry are absent; read-only reconciliation
  completes the rollback without repeating RemoveFabric. The example's local
  inspection command confirms the A controller node record is deleted before
  the rollback is marked complete.
  The local `migrate-device` command requires explicit device consent and an
  attestation trust configuration. An embedding application sets
  `Device#migration_attestation_trust=` with an `AttestationTrustStore` holding
  DER PAA certificates, CD signer SKI-to-public-key entries, and a revocation
  callback. The callback must return `Good` only after its own trust source
  confirms the DAC/PAI/PAA chain; `Unavailable` fails commissioning. The
  example's Matter test-root option is enabled only in the Docker fixture.

Local restart and transport-interruption specs cover both possible outcomes
at each persisted Anchor transfer command boundary (request, Datastore copy,
credential rotation, candidate promotion, and completion), including restart
during participant follow-up, and each
Administrator removal boundary (RemoveFabric, Datastore RemoveAdmin, Anchor
rotation, and participant rotation). They verify that an observed completed
command is not replayed and an observed no-effect command can be retried after
reconciliation. Stable journal stages resume without repeating earlier
commands. B-to-A device migration already has the same five-command recovery
matrix, plus rollback and a fresh file-backend restart test. These local tests
exercise journal logic; wider live network interruption coverage remains open.

The two-JFA Docker scenario also drops the `TransferAnchorComplete` response
after the old Anchor commits it, restarts the candidate at `Completing`, and
checks that follow-up resumes without repeating credential rotation. The old
Datastore is inactive at this point and remains inaccessible on the Matter
endpoint. The example obtains a fresh nonce-bound completion witness from the
old Anchor's flushed private role and transfer-watch records through its
opt-in, provisioned local command channel. The witness binds the old fabric,
its root and Anchor Node ID, the authenticated requester on that fabric, and
the mapped new Anchor Node ID. The controller checks the witness against
recorded source and candidate node identities even if the caller and witness
agree on a different node. The JFA also checks the candidate fabric ID and
root across promotion, when its NOC and CATs change. An embedding host must provide an equivalently
authenticated and durable witness channel before it can reconcile
`Completing`; when the channel or witness is unavailable, recovery fails closed.

Each participant follow-up journal records both fabric IDs and root public
keys before cross-signing. A retry must match that pair and the participant
node ID, even when the saved stage is `Completed`. Older journals past
`Ready` without fabric evidence need host reconciliation before resuming.
The first cross-sign attempt also saves the participant JFA endpoint.
An interrupted exchange or removal requires that same endpoint on restart.
If an older in-progress journal lacks the endpoint, the host must reconcile
it before retrying. After cross-signing, the participant's
`AdministratorFabricIndex` must identify the surviving CASE fabric before
removal and again before completion, including when a retry finds the old
fabric already absent.

The three-JFA Docker scenario also interrupts C's follow-up after C durably
commits its cross-signed ICAC and B flushes that ICAC into its Administrator
list, but before B records `CrossSigned`. B restarts at `CrossSigning` and
blocks an ordinary retry. The example's explicit reconciliation obtains a
fresh nonce-bound result from C's private, host-authenticated command channel.
C checks its durable B-fabric credential, committed ICAC, JFA endpoint binding,
role, and cleared fail-safe and credential journal. B checks its durable
Administrator record and promoted Anchor identity, then authenticates C over
CASE and compares the result with the pending ICAC and B fabric before saving
`CrossSigned`. The controller checks the pending ICAC against the participant
key, ICAC ID and Anchor fabric even when the host omits the Datastore
callback. A nonce supplies freshness but does not authenticate the host
channel. An independent JFA without an equivalent trusted host witness must
remain at `CrossSigning` rather than infer commitment from Matter wire reads.
The three-JFA scenario also interrupts B after C receives AddICAC but before
B can save the pending ICAC. B and C restart; C's private host channel proves
that its fail-safe and credential undo journal are clear, both selected fabric
records remain durable, its JFA endpoint and committed ICAC still belong to
the old fabric, and no new-root ICAC committed. B verifies that fresh witness
against C's live CASE identity and both fabric descriptors, then durably
rewinds `CrossSigning` to `Ready`. A missing or mismatched witness leaves the
journal blocked and C's old fabric in place. Before a Ready retry, B re-reads
C's JFA AdministratorFabricIndex over CASE and requires the old fabric index;
a concurrent cross-sign that changed C's JFA binding fails closed.
After cross-signing and on removal retries, B reads Fabrics again before
RemoveFabric. The old root and fabric ID must identify a single entry for
the expected participant with a valid, unique fabric index. The same list
must identify the participant on B's fabric by root, fabric ID and Node ID.
Only then can B treat an absent old fabric as completed follow-up without
issuing RemoveFabric. After a successful RemoveFabric response, B reads
Fabrics again over CASE. The journal stays at `RemovingOld` until that
read confirms the old fabric is absent and the new identity still matches.

## Official certification scenario mirrors

`spec/cluster/joint_fabric_certification_parity_spec.cr` runs local command
sequences drawn from connectedhomeip v1.6.0.0's `TC_JFADMIN_1_1`, `1_2`,
`1_4` and `TC_JFDS_2_1` through `2_4`. It checks the Anchor's advertised
Datastore values, reserved key set and CAT groups, key set/group/admin command
outcomes, JFA fail-safe statuses, and Joint Commissioning window parameter
boundaries. The `TC_JFDS_2_2` invalid security policy is injected as raw TLV:
the handler returns `ConstraintError` as the certification test requires.

These are local parity checks. The independent SDK cases and their exact
coverage are tracked below and in `docs/official_joint_fabric_certification.md`.

## Official SDK certification runner

`e2e/interop/sdk_jfadmin_certification.py` launches a fresh Crystal JFA and
runs connectedhomeip's `TC_JFADMIN_1_2.py` with the SDK Python
controller. It supplies the device's generated setup code and discriminator,
and retains the SDK and device logs under
`tmp/interop-jfadmin-certification`. The Linux workflow
`.github/workflows/sdk-jfadmin-certification.yml` builds the SDK Python
controller separately from v1.6.0.0 and v1.6.1.0 and runs this case on pull requests that
change the JFA implementation. The case covers the JFA command and fail-safe
sequence before Joint Commissioning; it does not cover the controller's JCM
or the Datastore scenarios. The runner inserts one missing `jf_admin = None`
initialization into the test copy for both tags for non-CI teardown. The
certification steps and assertions are unchanged.
The [integrated SDK run](https://github.com/Crystal-Matter/matter/actions/runs/39691585152)
passed `TC_JFADMIN_1_2` against the merged Crystal JFA.

The same workflow runs the `opcreds` case on pull requests and allows
selecting it separately on manual runs. It uses the unmodified Matter 1.6
`TC_OPCREDS_3_8.py` against a freshly commissioned Crystal JFA. The
[SDK run](https://github.com/Crystal-Matter/matter/actions/runs/39859190491)
passed all steps 0–28 with two requested tests passed and zero skips. It covers
live AddNOC and UpdateNOC rollback, VID/VVS updates, subscriptions, and
CommissioningComplete. File-backed crash recovery and the joined JFA
completion transaction have separate local regressions above.

`e2e/interop/sdk_jf_cert_matrix.py` runs the official SDK v1.6.0.0 and v1.6.1.0
`TC_JFADMIN_1_1`, `1_4`, and `TC_JFDS_2_1` through `2_3` scripts unchanged
against Crystal. `TC_JFDS_2_4` inherits every official step and assertion but
converts the SDK fixture's 410-byte X.509 DER ICAC input to Matter TLV before
AddAdmin's 400-byte field. The Linux workflows upload separate logs per SDK tag.
The [integrated matrix run](https://github.com/Crystal-Matter/matter/actions/runs/39688721274)
passed all six cases against the expanded two-controller Joint Fabric E2E
branch, which was subsequently merged as PR #112.

`e2e/interop/sdk_jfc_jcm_live.py` separately commissions a Crystal B JFA
with the official v1.6 JFC, verifies its SDK-held Anchor ICAC CSR, then has a
Crystal A Anchor complete JCM and validate the cross-signed ICAC and Datastore
registration. It then restarts B before re-reading both fabrics, the committed
cross-ICAC, and AdministratorFabricIndex. It also restarts A and compares its
fabric identity and exact durable Administrator entries with the committed
pre-restart state before the still-running SDK JFC can
read B's Fabrics over its original CASE fabric. The SDK JFC then attempts to
open a new Joint Commissioning window on that bootstrap fabric; the fixture
requires `UnsupportedAccess` after B's AdministratorFabricIndex has switched
to A, and checks that the rejected command did not change B's committed
identity. The dedicated Linux workflow previously passed the JCM and restart
path with the official SDK JFC/JFA binaries. This checks an independent JCM
implementation and post-commit recovery; the official
multi-ecosystem certification cases are separate coverage.
The [integrated JCM run](https://github.com/Crystal-Matter/matter/actions/runs/39691566828)
passed against merged `develop`, including a streamed Anchor ICAC CSR signature
and Datastore registration.

The Anchor also keeps a nonce-scoped finalization result in its durable host
store. It saves the cross-ICAC before sending CommissioningComplete, then marks
the result acknowledged only after the device returns success and the host
save completes. The private host result command rejects a missing, unacknowledged,
or mismatched nonce, fabric, root, node, ICAC key, or JFA endpoint. It also
rejects replay after the device ceases to be the Anchor. After a lost host command response,
the controller first confirms B's joined Administrator fabric over fresh
A-fabric CASE, reads A's acknowledged host result, and validates the returned
cross-ICAC against its pending issuer and public key before registering B.
The pre-completion and post-completion interruption fixtures check this across
Anchor and joining-device restarts. An interruption between B's successful
CommissioningComplete and A's acknowledgement save remains ambiguous and
requires operator reconciliation; a pre-ack certificate alone is not proof
of completion. The private host channel must authenticate its caller.

The manual `sdk-jfc-smoke.yml` workflow also runs the inverse Crystal
controller to pinned SDK v1.6 JFA scenario. Its fresh Anchor fabric now
commissions a live Crystal switch, grants the SDK Anchor's Administrator CAT
access, and checks that typed Datastore RefreshNode discovers and commits the
switch's endpoint before UpdateEndpointForNode renames it. The test reads
NodeEndpointList over CASE and removes the test node from NodeList. The SDK's
RemoveNode retains discovered endpoint entries, so the test checks that initial
entries are unchanged and discards the private SDK store after the scenario.
This covers endpoint discovery and naming against the SDK server. The same
fixture then creates a Datastore group, adds and removes its membership on
the live switch, and checks both the SDK EndpointGroupIDList state and the
switch's Groups GetGroupMembership response over CASE.
The inverse key-set lane additionally checks that the SDK JFA sends GKM
KeySetWrite and KeySetRemove to that live switch when a keyed Datastore group
gains and loses a live member. It observes committed NodeKeySetList entries and
the switch's GKM KeySetReadAllIndices result, then restores the original key
set list. An independent fail-first UpdateGroup rotation reached the new key
set on the switch but retained the old key in both the SDK NodeKeySetList and
the switch GKM. The pinned SDK's RemoveNodeKeySetEntry sends a zero-initialized
entry instead of a DeletePending entry with the old key ID, so the SDK delegate
cannot issue the correct KeySetRemove. The pinned SDK JFA delegate also does
not write the target's GroupKeyMap when it adds or rotates a Datastore group;
it only reads that map during RefreshNode. Thus this lane establishes initial
key-set delivery and retirement after membership removal, not functional
groupcast or secure keyed-group rotation. Both upstream gaps remain under Core
§11.24.4.5 and GKM §11.2.6.4.

The binding extension sends typed
AddBindingToEndpointForNode and RemoveBindingFromEndpointForNode, checks
EndpointBindingList reaches Committed, and reads the switch's Binding attribute
over CASE. The pinned SDK JFA currently writes the Binding attribute at
endpoint 0 even when its Datastore entry names endpoint 1; the test switch
exposes Binding there and verifies that actual wire behavior. The pinned SDK's
Binding fetch callback dereferences an absent `objectToWrite` when it reads a
nonempty list, aborting RemoveBinding before it can propagate the removal. The
test restores the live switch's Binding baseline with a direct Crystal CASE
write, then invokes RemoveBinding to clear the SDK Datastore entry. SDK removal
propagation and endpoint-1 Binding placement remain unverified in v1.6.0.0.
The separate v1.6.1.0 inverse smoke lane retains the managed Binding until
RemoveBinding runs and places an unrelated target beside it. It checks that
the SDK accepts the command, reads the nonempty list over CASE without
aborting, clears its Datastore entry, and preserves the unrelated live target.
The SDK's fetched
binding records still omit the Datastore NodeID and ListID needed by its
deletion predicate, so the managed target remained on the live switch in the
initial CI run. The lane records whether that target remains but does not
require the defect to persist. SDK delivery of Binding deletion and endpoint-1
Binding placement remain unverified. The inverse
fixture also sends AddACLToNode, requires NodeACLList to reach Committed, and
reads the new CASE View entry on the Crystal switch's root AccessControl ACL
over CASE. The pinned SDK JFA's ACL fetch path drops Datastore list IDs, so its
RemoveACLFromNode path cannot reliably identify the added target entry. The test
restores the switch's baseline ACL directly over Crystal CASE before invoking
RemoveACLFromNode to clear the SDK Datastore record. SDK delivery of ACL
deletion remains unverified.

The live JCM workflow runs the official JFC from v1.6.0.0 and v1.6.1.0 in
separate jobs against Crystal Administrators. Each job checks the SDK tag
before building and uploads logs under `sdk-jfc-crystal-jfa-jcm-logs-<sdk-tag>`.

The opt-in SDK JFC JCM fixture also publishes the SDK issuer's **public**
operational root through an ephemeral HTTPS DCL-shaped mirror on loopback.
Crystal's `DclOperationalTrustAnchors` must reject the SDK-issued joining
Administrator root when its DCL record has the wrong VID or has been removed,
then accept it when the active VID `0xFFF1` record is restored. A separate
attempt with the trusted root and explicit `consent=false` must stop before
credential issuance and Datastore registration. The fixture then reopens the
window and completes JCM with consent. The JFA example selects this mirror
through `MATTER_JFA_DCL_GATEWAY_URL=https://127.0.0.1`; its configured root
source remains available for other no-VVS fabrics.
The HTTPS certificate is generated per run and trusted only by fixture
processes. This verifies the SDK's independently issued operational root and
Crystal's trust and consent gates; it does not verify production DCL ledger
freshness, VVS interoperability, or a production consent policy.
After committed JCM, the fixture restarts B while leaving the SDK JFC and A
running. It checks that B's joined identity persists and the former JFC's
request to reopen joint commissioning is denied without changing B's fabrics
or credentials. The denial is checked again after A restarts.

The multi-ecosystem workflow runs both official JFADMIN cases and the VVS
consent scenario separately for SDK v1.6.0.0 and v1.6.1.0. Each job uploads
logs under `official-jfadmin-multi-logs-<sdk-tag>`. Both releases share the
same AddICAC handler, so the VVS case checks rollback after the incomplete
response. A pass here does not establish successful SDK AddICAC completion.

`e2e/interop/sdk_jfadmin_multi.py` supplies isolated SDK issuer stores and a
Crystal JFA to the unmodified official `TC_JFADMIN_2_2.py` and
`TC_JFADMIN_2_1.py` scripts. The latter imports the SDK issuer's private key
into a test-only Crystal Anchor fixture; its private input and state stay
outside the uploaded CI artifact. The SDK persists issuer certificates as
X.509 DER, so the fixture converts them with the SDK's `chip-cert` tool
before passing Matter TLV certificates to Crystal. The converter checks that
the round trip retains the certificate subject and public key, and the Crystal
fixture checks each certificate against its corresponding private key.
For `2_2`, the fixture holds the Crystal JFA's commissionable mDNS record
until the official SDK has commissioned its first test device. Both devices
share the CI host address, and advertising the external DUT before that step
can make the SDK's on-network pairing select the wrong listener.
When Crystal B verifies the SDK Anchor's operational Vendor ID after an
authenticated Announce, its controller client shares the JFA device's UDP
listener. This keeps the verifier's fresh CASE handshake on the same source
port as the JFA's commissioned operational address; an ephemeral source port
can cause the SDK peer route to point away from the JFA. The shared client
claims only its own CASE exchange and secure session replies. Device requests
remain on an ordered worker so the verifier can receive its replies while the
Announce command waits. Missing operational trust or a failed CASE/VID check
still leaves the initiator unverified. Once verification succeeds, the JFA
adopts that CASE session into its device registry. The SDK may use the newest
session for its next ICACCSRRequest; adopting it keeps the authenticated
session available after the temporary controller client closes while the
original Announce exchange finishes on its earlier session.
The SDK may also refresh CASE between Announce, ICACCSRRequest, and AddICAC.
Crystal keeps the VID decision and CSR owner bound to the authenticated
Anchor node and fabric across those sessions; a different node or fabric
cannot reuse either decision.
The local Anchor ICAC exchange handoff retains a discovered link-local IPv6
peer's interface scope in its persisted request. The scoped-address round-trip
spec covers this representation. The dedicated Docker link-local JCM scenario
attaches its controller to two IPv6 bridges, derives the second bridge's
interface index at runtime, and completes controller-to-Joiner JCM over a
scoped link-local address. The Anchor and controller run in separate network
namespaces, so its separate ICAC exchange uses the Joiner's bridge ULA rather
than copying the controller's interface index into the Anchor namespace.
The example's operational discovery and CASE source fallbacks also retain an
IPv6 scope when choosing a new port. On Unix, the responder joins and sends
IPv6 mDNS on each active interface, and filters A/AAAA records to the sending
interface. IPv4 mDNS filters address records to its selected outgoing
interface. On Windows, IP Helper enumerates active adapters and the responder
joins and sends IPv6 mDNS on each adapter's IPv6 interface index. Windows CI
checks adapter enumeration, but a multi-adapter Windows network has not yet
been exercised end to end.
The Docker JFAs attach to both bridges; the scenario requires the scanner to
discover the Joiner's link-local AAAA with the second bridge's scope before
using it for JCM.
The unmodified official SDK v1.6.0.0 `TC_JFADMIN_2_2` and
`TC_JFADMIN_2_1` each passed all steps against Crystal in
[the integrated multi-ecosystem CI run](https://github.com/Crystal-Matter/matter/actions/runs/39691543775)
against merged `develop`. Both cases and the VVS rollback check also passed
on v1.6.0.0 and v1.6.1.0 in [the two-release CI run](https://github.com/Crystal-Matter/matter/actions/runs/51175751908).

The same CI workflow also runs `e2e/interop/TC_SDK_JFA_VVS.py` with the pinned
SDK JFA as a VVS-bearing joining Administrator and Crystal as the Anchor and
JCM controller. The SDK JFC provisions the JFA's original ICAC fabric; an SDK
Python controller installs an independently signed 85-byte VVS without VVSC
and reads back the unchanged ICAC. Crystal queries a local HTTPS DCL-shaped
signer mirror over a fresh PASE session, rejects wrong VID, wrong signer,
removed, and cached records, and accepts the active Root→ICA→signer chain.
The fixture then denies consent and checks that neither JFA fabric nor the
Anchor Datastore changed. With consent, Crystal reaches the SDK's AddICAC
handler after Announce and ICACCSRRequest, but both SDK releases return
Interaction Model Success rather than the required ICACResponse. Its handler
validates the cross-signed ICAC but does not store it. AddNOC has already
installed the Anchor fabric provisionally under the fail-safe; without
CommissioningComplete that fabric is not committed and must roll back when
the fail-safe expires. The test requires Crystal to reject the incomplete
response and verifies the SDK's original NOC, VVS, and
AdministratorFabricIndex remain unchanged, the Anchor fabric is still
provisional, and the Anchor Datastore has no new Administrator. It verifies
the original ICAC before AddNOC. After AddNOC, the pinned SDK reports a null
ICAC for that fabric even through a fabric-filtered NOCs read, so this test
cannot assert post-boundary ICAC preservation. **This is not
a completed independent SDK JFA join.** The signer and DCL records are
synthetic; this does not test a
deployed DCL or a real user's consent decision. The SDK's own VVS verifier
remains unsupported, so the joining SDK JFA verifies Crystal's no-VVS Anchor
fabric through its preknown root while Crystal verifies the SDK JFA's VVS.

`e2e/interop/matterjs_vvs_live.py` checks the VVS-bearing VID path against an
independent matter.js 0.18.0 device, pinned to commit
`7e1f5d7892dcea4330828b6a82d31ffe2a04cc0b`. The Crystal controller
commissions the device, installs an 85-byte VVS and Matter-TLV VVSC through
SetVIDVerificationStatement on its commissioned fabric, and reads the exact
bytes and FabricIndex back through OperationalCredentials. Each VID check then
opens a new CASE session, obtains a fresh SignVIDVerificationRequest response
from matter.js, and reads Root/ICA records from a local HTTPS DCL-shaped
fixture. It rejects wrong VID, wrong root, and removed Root/ICA records; it
accepts the Root→ICA→VVSC chain and VVS signature when the records are active.
The signer and DCL records are generated for the test. matter.js 0.18.0 uses a
Matter 1.6.1 model and supplies an ordinary device here, rather than an
independent Joint Fabric Administrator. Its own VVS verifier still does not
validate the DCL certificate path. This test proves independent device wire
and signature interoperability with Crystal's verifier; production DCL
freshness and an independently implemented VVS-signed JFA consent/JCM
exchange remain to be verified.
An Administrator's original fabric uses an ICAC for Joint Commissioning.
Matter 1.6 permits a VVS on that fabric only without a VVSC: NOCStruct's ICAC
and VVSC fields are mutually exclusive. A VID signer trusted through DCL can
sign the VVS while the original NOC keeps its ICAC.

`e2e/spec/joint_fabric_two_jfa_spec.cr` installs a signed VVS without VVSC on
the joining Crystal Administrator's original ICAC fabric, reads back the VVS
and unchanged NOC, rejects removed and mismatched DCL signer records over live
CASE, and verifies the active DCL signer during Anchor-to-joiner JCM. The VVS,
ICAC, and absent VVSC remain unchanged across B's restart and the
three-Administrator Anchor transfer. The test-only HTTPS mirror supplies
Root/ICA/VIDSignerPKI records. Static root trust covers the fixture's no-VVS
fabrics; VVS verification has no root fallback. Independent Administrator
implementations, deployed DCL signer records, and production consent policies
remain to be tested together.

The JFA example accepts `MATTER_JFA_DCL_GATEWAY_URL` as an explicit HTTPS
origin for operational VID verification of an Anchor during JCM and subsequent
Anchor transfer. The configured endpoint must present a certificate trusted by
the host TLS trust store. `MATTER_JFA_TEST_DCL_GATEWAY_URL` remains limited to
loopback or the Compose `tests` service; the two settings cannot be combined.
The three-JFA Compose scenario uses the production setting with a test CA and
HTTPS mirror, including the live VVS-bearing joiner and transferred Anchor.
The built-in DCL client requests cache revalidation on every Root, ICA, and
VID signer query. It refuses HTTP responses with a nonzero or malformed `Age`
header, including when a cached signer would otherwise verify. The live
three-JFA mirror tests that refusal with a stale signer response.
`MATTER_JFA_VID_TRUST_ROOT_PATH` can additionally name provisioned roots for
fabrics without a VVS; a present VVS always requires a DCL signer and cannot
fall back to those roots. Operators must select an authenticated DCL gateway
with an appropriate ledger freshness policy; HTTP cache checks and TLS cannot
prove the ledger state served by that gateway is current. The DCL's own
multi-value queries require a trusted node because they do not include state
proofs ([DCL client guidance](https://github.com/zigbee-alliance/distributed-compliance-ledger#clients)).

## Work required for interoperable Joint Commissioning

1. Exercise independent consent decisions with real ecosystem policies and
   validate operational roots against a deployed, authenticated DCL gateway.
   The local SDK fixture above covers an independently issued root with an
   ephemeral HTTPS mirror and explicit test consent choices. The explicit
   `HttpDclSource` reads VID-scoped DCL
   OperationalPKI roots, ICAs, and VIDSignerPKI leaves. The local adapter binds
   an RCAC to a DCL root by VID, RCAC ID, public key, and SKID, and validates
   a VVS signature through a signer-specific leaf and a Root/ICA CA chain. The
   official SDK v1.6 implements the root lookup path but marks its VVS path
   unsupported. The matter.js device test above covers VVS-bearing wire
   verification with a synthetic signer and DCL fixture. The Crystal JCM test
   above covers a joining Administrator with an ICAC and VVS but no VVSC,
   using a fixture HTTPS DCL signer through Anchor transfer. The SDK VVS JFA
   fixture above extends that path through an independent joining
   Administrator's Announce, CSR and AddICAC validation boundary. The SDK's
   incomplete AddICAC response prevents a full independent join.
   Independently deployed trust and consent policies remain unverified.
   Deployment must authenticate and freshen its DCL gateway. The optional
   Matter-TLV VVSC is checked for its signed signer profile and issuer path.
   The Appendix F.5 fixed-vector spec checks fabric-binding and VVS-bearing
   signed-message byte layout against official SDK bytes. Its signed-message
   case substitutes a locally generated root key because the published vector
   does not supply that root's private key. This establishes encoding agreement;
   the separate matter.js device test covers the live VVS certificate path.
2. Exercise interruption at each remaining Anchor transfer and administrator
   removal journal transition. The Docker three-administrator scenario covers
   retries against the outgoing Anchor node ID, fabric ID and root public key
   recorded before the first request. The JFA rejects a different source even
   after completion. Older JFA journals past `Ready` without this evidence
   require host reconciliation before retry. The scenario also covers
   A-to-B transfer with B restarts after reconciliation of both the request
   and completion acknowledgements. B rejects duplicate reconciliation,
   retains the saved `Requested` or `Transferred` stage, and resumes copying
   or participant follow-up respectively. B also restarts after durable
   Datastore copy and participant credential rotation, and after B's own
   promotion commits before its journal advances. Promotion reconciliation compares the committed B NOC and exact
   CAT versions with raw durable Datastore, fabric bindings, endpoint ownership,
   and explicit role records while A remains frozen over CASE. Partial promotion
   stays blocked so B's UpdateNOC is never replayed. The test also restarts
   before participant follow-up and after C's committed ICAC but before B's
   `CrossSigned` save; it checks the copied Administrator entries, authenticated
   C commit witness, and C's new-fabric NOC across those restarts. It also covers A removal,
   B restart after lost RemoveFabric, RemoveAdmin, Anchor rotation, and
   participant rotation acknowledgements, and B/C registration. After B
   restarts at `FabricRemoved` and `DatastoreRemoved`, the scenario checks that
   duplicate reconciliation fails, only A leaves the AdminList at RemoveAdmin,
   and the Administrator CAT version stays unchanged until rotation.
   At `AnchorRotated`, B restarts before C rotates. The test checks that
   B retains its new credential, C still has its original credential, and
   the AdminList and incremented CAT version survive. It checks B’s credential
   again after C rotates. A completed
   removal retry must match the outgoing node, Anchor node, fabric ID and
   root public key. The scenario restarts B before retrying and checks that
   B and C retain their credentials, AdminList entries and CAT version. Recovery of
   an old-CAT observation remains blocked unless the host establishes the
   fail-safe outcome through the durable private witness and lease path
   described above.
3. Deploy production PAA/CD signers and a trusted CRL distribution source
   through the JFA example's explicit injection point. The bundled
   `OfflineAttestationRevocation` verifies issuer, signature, time, and chain
   scope for host-provisioned DER CRLs; automated DCL CRL retrieval is outside
   this library. The Docker fixture opts into Matter test PAA/CD roots.
   Provisioned Datastores created before IPK seeding now repair their
   GroupKeySetID zero from the installed Anchor fabric IPK on startup. The
   repair is saved before the Datastore is served and startup fails closed if
   it cannot be saved; a file-backed restart regression covers process loss
   before the normal debounced save.
   Exercise restart and network interruption at each per-device journal stage
   with independent ecosystem devices before claiming conformance. The SDK
   all-clusters migration verifies the successful independent device path;
   most interruption coverage still uses a Crystal target; the SDK device now
   covers both lost and durably saved CommissioningComplete acknowledgements,
   a restart at `AnchorCommissioned` after interrupted verification is
   reconciled as having no effect, and a restart at `AnchorVerified` before
   final Anchor NodeList confirmation. B rejects duplicate reconciliation
   and resumes verification with both SDK fabrics intact. AddNOC and
   CommissioningComplete counts must stay unchanged. The scenario also covers
   pre-RemoveFabric and
   pre-RemoveNode no-effect, and post-RemoveFabric/RemoveNode recovery through
   live B restarts. When B loses the completion acknowledgement before
   saving it, the scenario restarts B after recovery at `AnchorCommissioned`
   and again at `RolledBack`. Retrying the same migration must leave the SDK
   device on B alone, retain B’s committed NodeList entry and keep the AddNOC
   count at one. The SDK scenario also restarts B after recovery to `Ready`
   both before AddNOC and after a provisional AddNOC expires. It checks that
   B rejects duplicate reconciliation and sends AddNOC once per new attempt
   that reaches credential installation. B restarts at `AnchorNodeAdded` and
   `OldFabricRemoved` after successful reconciliation and again after confirming
   that the next removal had no effect. Both fabrics must remain on the SDK
   device until RemoveFabric succeeds. B must then retain its committed
   NodeList entry until RemoveNode succeeds.
   After B reconciles the final RemoveNode,
   the scenario restarts B and checks that the journal remains at `Complete`
   across a migration retry. AddNOC, CommissioningComplete and RemoveFabric
   counts must stay unchanged, and a fresh CASE session on A must show only
   the migrated fabric and its certificate chain.
   On the rollback path, B resumes a committed registration after losing
   its acknowledgement. After restart B rejects a duplicate resume and
   retains `AnchorNodeAdded` without repeating AddNOC. The scenario also
   covers a rollback-start restart before Anchor
   RemoveNode and recovery after the rollback removal commands. Once B
   reconciles rollback of a committed Anchor entry, it restarts and retries
   the same migration. The test checks that the journal stays at `RolledBack`,
   the Anchor entry and controller record stay absent, and the SDK device
   retains only its original fabric without another AddNOC.

The opt-in `HttpDclRevocationSource` queries the v1.6 DCL
`/dcl/pki/revocation-points/{issuerSKID}` index at an explicitly selected
HTTPS gateway. The built-in index fetch requests cache revalidation and rejects
nonzero or malformed HTTP `Age` values before using distribution records. The
three-JFA HTTPS fixture checks a fresh index and an explicitly aged response.
This does not prove the gateway's ledger state is current.
`DclAttestationRevocation` validates direct and delegated
PAA/PAI CRLs, including complete partition sets indexed by the issuer SKID.
Each partition needs a distinct DCL label and URL, and its critical IDP URI
must match the URL byte for byte. The signer must be the candidate PAA/PAI or
a certificate signed by it with the delegated CRL signer profile. It downloads from explicitly
approved HTTPS hosts (or separately opted-in HTTP hosts) with a 1 MiB streaming
limit and no redirects, then checks every CRL signature, freshness, extensions,
issuer mapping, and serial. Missing coverage, malformed partitions, unmatched
delegators, unsupported IDP scope flags, delta CRLs, and unknown critical CRL
extensions return `Unavailable`. CRLs with more than 32 points for one issuer
are outside this bounded profile. The host
must authenticate and freshen its DCL gateway; this adapter does not establish
the gateway's ledger synchronization or replace production PAA/CD provisioning.

## Security boundaries

The Ecosystem Information cluster on a Bridged Node exposes names and
locations only when the bridge host publishes them for a fabric. Use
`Cluster::EcosystemInformation#publish` after the host's consent decision;
its read-only directories require Manage privilege and are filtered by fabric.
The device removes their entries when that fabric is removed. An empty
directory means the host has no metadata to share. Matter 1.6 requires this
cluster on a FabricSynchronizedNode Bridged Node and makes it optional on other
Bridged Nodes. Commissioner Control is required on an Aggregator with the
FabricSynchronization condition; its approval, UI and reverse commissioning
flow still needs a host policy implementation.

For a FabricSynchronizedNode, add a
`Cluster::BridgedAdministratorCommissioning` to that bridged endpoint alongside
`Cluster::EcosystemInformation`. Construct it with the remote
`target_fabric_index`, `target_node_id`, and both `on_open` and `on_revoke`
callbacks. The callbacks receive that target identity plus the authenticated
caller fabric; `on_open` also receives the verifier request. They must perform
the operation on the actual remote node and return its completed status.
The host calls `publish_remote_window_state` when it observes that node's
window status, opener fabric, and vendor. The cluster deliberately has no local
PASE or mDNS window. After restart its published state starts closed until the
host refreshes it. Advertising this endpoint requires the host to maintain the
remote-node mapping and forwarding path; this library does not create them.
The host must bind the mapping to the remote fabric's durable identity and
revalidate it before each forwarded command because a fabric index can be
reused. This bridged cluster does not advertise Basic Commissioning, so the
host cannot publish `BasicWindowOpen` as its state.

`examples/matter_ecosystem_bridge_device.cr` is an opt-in interoperability
fixture. It publishes clearly synthetic names and a location for each newly
commissioned fabric, so the official chip-tool E2E can read both directories,
restart the bridge and verify two-fabric isolation.
The ordinary bridge example does not enable this fixture.

`Controller::CommissionerControlClient` provides opt-in typed client operations
for the approval request, fabric-filtered result event, and `CommissionNode`.
It matches result events to the CASE client's fabric, NodeID, and RequestID,
and gives `CommissionNode` its requested 30–120 second response deadline without
changing the default timeout for other Interaction Model invokes. The host
still chooses the local target and opens its window after receiving the typed
response; applications can poll the result journal or use the general event
subscription API while awaiting a decision. Applications should use unique
RequestIDs; when reusing one, pass `event_min` to exclude an older matching
result from the event journal.

`Controller::BridgedCommissioningHost` is an opt-in real-target adapter for a
FabricSynchronizedNode Bridged Node. A host first provisions a controller
fabric and calls `bind!`, which establishes CASE and verifies the remote
target's Fabric ID, root public key, Node ID and FabricIndex before persisting
the binding. Every timed OpenCommissioningWindow or RevokeCommissioning call
reloads that binding, obtains a fresh host consent decision, repeats the
authenticated check, forwards the command to the remote root endpoint, and
publishes only the window state read back from that target. The example also
polls the remote state so window expiry is reflected on the bridged endpoint.
A denied decision returns UnsupportedAccess without contacting the target. The opt-in
`matter_fabric_sync_bridge` example uses a one-use local consent file. A denied
command writes the required grant to `<consent path>.request`; the local
operator can inspect and copy that exact value to the configured consent path.
The grant names the caller's Fabric ID, root public key, authenticated CASE
Node ID, and local FabricIndex. Reusing an index cannot authorize another
fabric. Its Docker E2E commissions a real Crystal switch, verifies a denied command,
opens and revokes its enhanced window through the bridge, and restarts the
bridge while the window is open. Deployments must provide their own user
consent policy and controller identity provisioning.

`Cluster::CommissionerControl` provides the Matter 1.6 wire schema and a
host-driven approval state machine for a fabric-synchronizing Aggregator. It
advertises `FabricSynchronization` only after a host configures both callbacks:
one to start approval and one to prepare a response with deferred commissioning
work. `RequestCommissioningApproval` records the CASE fabric,
client NodeID and RequestID, and the host later calls `resolve_approval` to
emit a result event visible only on that fabric. Without a host, requests
receive a failure result and `CommissionNode` cannot return a window. The
approval callback must enqueue consent work and return promptly; the host
resolves the request asynchronously after a decision. Approval is consumed
when a matching `CommissionNode` has prepared a valid response. The host calls
`expire_approval` when its manufacturer-defined validity interval ends. Fabric
removal and restart also discard outstanding approvals.
At most 64 requests are tracked; accepting a new one retires the oldest and
emits a failure result if that older request was still pending. Each accepted
request has a local generation token so a late host decision cannot approve a
later request that reuses the same wire RequestID.

The host must obtain any user consent it requires before approving. The
`prepare_window` callback creates a `PreparedWindow`: public enhanced-window
parameters and a private commissioning task holding the setup PIN. The cluster
validates the wire parameters and returns them immediately. Only after the
matching encrypted InvokeResponse has been sent in full, including its final
chunk, does the protocol layer start the task, outside its session lock. A
rejected chunk or a later-chunk send failure discards the task. This ordering
matters: the client opens the intended target's window only after receiving
`ReverseOpenCommissioningWindow`.
The device attempts an IM Failure status for a later-chunk send error. The
controller can issue a fresh Invoke while the approval is still valid.
The host must finish preparation within `ResponseTimeoutSeconds` and its task
must use the approved VendorID/ProductID when calling
`Controller::Commissioning::Commissioner#pairing_code` with `expected_identity`.
That option checks both IDs after device attestation and before AddNOC. A
failed preparation leaves the approval available for a retry. A failed
InvokeResponse send discards its pending task and permits another preparation.
An authenticated retransmission of the same single-command `CommissionNode`
request can retry on its original MRP counter; a multi-command request needs a
fresh InvokeRequest so other commands cannot be executed twice. A successful
send consumes the approval. Ordinary device and bridge examples do not
advertise this cluster.
`examples/matter_commissioner_control_device.cr` is an opt-in synthetic
Aggregator used for command and event interoperability testing. It returns
dummy reverse-window bytes and does not commission a target.

The regular Docker E2E also exercises a real Crystal target through
`examples/matter_reverse_commissioning_device.cr` and
`examples/matter_reverse_target_device.cr`. With explicit test consent, the
host approves the target's fixed test VID/PID, generates a fresh SPAKE2+
verifier, and returns it through Commissioner Control. The chip-tool requester
opens that target's enhanced commissioning window after the response arrives.
The host's deferred task then attests the target, checks the approved VID/PID,
and commissions it onto its persisted test source fabric. The E2E verifies the
target has two fabrics and the controller recorded its Node ID. The shared
window-parameter file and test root are fixture-only facilities; production
hosts must supply their own consent, trust policy and requester-to-target
window delivery. This regular fixture does not enroll the Aggregator device
onto the controller's source fabric; the SDK run below covers a full two-fabric
Aggregator and bridge path.

For a real two-fabric SDK interoperability run, use
`e2e/interop/sdk_reverse_commissioning.sh` on Linux x64. It pins the official
SDK to `v1.6.0.0`, builds its RPC-enabled `fabric-admin` and
`fabric-bridge-app`, and uses `examples/matter_reverse_commissioning_device.cr`
as the Crystal Aggregator. The fixture first commissions that Aggregator onto
a Crystal-owned source fabric. The SDK FabricAdmin commissions its local bridge
onto an independent destination fabric, then joins the Aggregator to that
fabric through an Enhanced Commissioning Window. The SDK's real
`fabricsync add-bridge` command requests approval, receives the
`ReverseOpenCommissioningWindow` response, and opens its local bridge window
over Pigweed RPC. Crystal then attests and commissions the SDK bridge onto the
source fabric, checking the approved test VID/PID before AddNOC. The harness
verifies both nodes report two commissioned fabrics over fresh CASE sessions.
Logs are retained under `tmp/interop-sdk-reverse/`. This test requires
`MATTER_REVERSE_TEST_CONSENT=1` and loads the pinned SDK FFF1 test PAA and
development Certification Declaration signer certificates into this example's attestation
trust store. Those are opt-in test policy and trust, not a production consent UI
or a production attestation authority.
The [official SDK v1.6.0.0 run](https://github.com/Crystal-Matter/matter/actions/runs/39799454842)
completed this flow: SDK approval and enhanced-window handoff, Crystal's
attestation and AddNOC of the SDK bridge, and fresh CASE reads showing two
fabrics on both the Aggregator and bridge. The SDK test fixture did not
configure a DAC revocation delegate; production deployments must supply their
own revocation policy and consent UI.

Only authenticated CASE NOC subjects may satisfy an Administrator or Anchor
CAT check. The controller's `OperationalTrustAnchors` implementation must
validate the source of an operational root or VID Verification Statement. An
absent trust decision fails the JCM verification step. Applications must make
an explicit user consent decision for each ecosystem joining a fabric.
Concrete single-attribute controller reads reject ReportData entries carrying
another concrete AttributePath, including a mismatched status beside valid
data. This guards VID verification, JCM attribute reads, and authenticated
recovery's Fabrics read from consuming an unrelated response payload. Wildcard
reads still return all reported paths.

For DCL-backed operational VID checks, construct
`VidVerification::DclOperationalTrustAnchors.new(VidVerification::HttpDclSource.new("https://<trusted-dcl-gateway>"))`
and pass it to the JCM verifier. The gateway URL is an explicit HTTPS origin.
For a mixed deployment with explicitly provisioned roots on no-VVS fabrics,
wrap that DCL trust as the signer policy in
`VidVerification::CompositeOperationalTrustAnchors.new(root_trust, dcl_trust)`.
The verifier asks `root_trust` only for fabrics without a VVS; it asks
`dcl_trust` for every VVS and never falls back to a trusted root after signer
failure.
The adapter reads the DCL's active, VID-scoped NOC root, ICA, and signer indexes.
It verifies the operational RCAC ID, public key, and SKID against an approved
OperationalPKI root. Without a supplied VVSC, it validates a VVS signature
through a DCL VIDSignerPKI leaf issued by an OperationalPKI Root/ICA CA chain
of at most three certificates. That signer must carry the Matter VID signer
subject, use P-256 ECDSA-SHA256, and have the leaf digital-signature profile.
With a supplied VVSC, it validates the signed Matter certificate through the
DCL OperationalPKI Root/ICA CA path without requiring a duplicate DCL signer
leaf. CA parents need the Matter Root/ICA subject and certificate-signing
profile. The built-in fetcher uses a 1 MiB streaming limit,
five-second connection/read timeouts, and rejects redirects.
CA path length constraints are enforced for the signer chain.
Missing, malformed, expired, mismatched, or removed records fail closed.
Applications may implement `DclSource` for a locally authenticated DCL mirror.
An untrusted gateway can lie about the active/revoked status, so deploy with a
gateway whose ledger synchronization and transport you trust. The optional
Matter-TLV VVSC is checked for its VVS identifier, issuer name, validity,
digital-signature usage, non-CA status, SKID/AKID, and signature under its
DCL-approved Root/ICA issuer. The
SDK v1.6 does not implement independent VVS path verification. The pinned
matter.js device run above exercises its independent on-wire responder and
Crystal's full VVS trust path. The SDK VVS JFA fixture exercises an independent
joining Administrator through Crystal's JCM trust and consent checks, but
cannot complete JCM because SDK v1.6.0.0 and v1.6.1.0 lack a successful
AddICAC response and storage path. A production DCL source remains to be exercised.

For administrator removal, Matter 1.6 recommends transferring to a fresh
trusted root after rotating Administrator CAT credentials, because an ICAC
issued under the old root cannot be revoked. The removal coordinator does not
automatically perform that optional root transition.
