require "../../src/matter/controller"
require "../../src/matter/controller/joint_commissioning"
require "../../examples/chip-tool/commands/jointfabric"

private alias SdkDatastore = Matter::Cluster::JointFabricDatastore
private alias SwitchGroups = Matter::Cluster::Groups
private alias SwitchBinding = Matter::Cluster::Binding
private alias SwitchAccessControl = Matter::Cluster::AccessControl
private alias SwitchGroupKeys = Matter::Cluster::GroupKeyManagement

# An independent Crystal controller commissions the official SDK JFA as an
# Anchor, then reads its Joint Fabric identity and exercises Datastore key-set,
# group, pending-node, administrator, and live-node endpoint/group/binding commands over CASE. The SDK JFC ->
# Crystal device smoke runs separately, using a fresh JFA store for this direction.
module SdkJfaInverseDriver
  extend self

  FABRIC_ID                  =   0xA200_u64
  CONTROLLER_ID              =   0xA201_u64
  SDK_JFA_ID                 =   0xA202_u64
  TEST_VENDOR_ID             =   0xFFF1_u16
  SDK_JFA_PORT               =         5533
  SDK_DISCRIMINATOR          =     3840_u16
  SDK_PASSCODE               = 11022033_u32
  JFA_ENDPOINT               =        1_u16
  TIMEOUT                    = 90.seconds
  SDK_PAA_CERT               = "credentials/development/paa-root-certs/Chip-Test-PAA-FFF1-Cert.der"
  SDK_CD_CERT_GLOB           = "credentials/development/cd-certs/CSA_Matter_CD_Signing_Key_*.cert.der"
  TEST_GROUP_ID              = 0x1234_u16
  TEST_KEY_SET_ID            = 0x1235_u16
  TEST_NODE_ID               = 0xA203_u64
  TEST_ADMIN_ID              = 0xA204_u64
  TEST_LIVE_NODE_ID          = 0xA205_u64
  TEST_BINDING_NODE_ID       = 0xA206_u64
  TEST_ACL_SUBJECT_ID        = 0xA207_u64
  TEST_OTHER_BINDING_NODE_ID = 0xA208_u64
  SWITCH_ENDPOINT            =      1_u16
  TEST_ADMIN_VENDOR_ID       = 0xFFF2_u16
  # SDK v1.6.0.0 examples/platform/linux/CommissionerMain.cpp installs this
  # test-only IPK when its commissioned JFA enters commissioner mode.
  SDK_EXAMPLE_IPK = "temporary ipk 01".to_slice

  private def sdk_attestation_trust(sdk_root : String) : Matter::Controller::AttestationTrustStore
    trust = Matter::Controller::AttestationTrustStore.matter_test_fixture
    trust.paa_certificates << File.read(File.join(sdk_root, SDK_PAA_CERT)).to_slice.dup
    signer_paths = Dir.glob(File.join(sdk_root, SDK_CD_CERT_GLOB))
    raise Matter::ConfigurationError.new("No SDK development CD signers found") if signer_paths.empty?
    signer_paths.each do |path|
      signer = OpenSSL::X509::Certificate.from_der(File.read(path).to_slice)
      extension = signer.extensions.find { |entry| entry.oid == "subjectKeyIdentifier" } ||
                  raise Matter::ConfigurationError.new("SDK CD signer has no subject key identifier")
      ski = extension.value.gsub(/[^0-9A-Fa-f]/, "").upcase
      unless ski.matches?(/\A[0-9A-F]{40}\z/)
        raise Matter::ConfigurationError.new("SDK CD signer has invalid subject key identifier")
      end
      trust.cd_signers[ski] = signer.public_key.as(OpenSSL::PKey::EC).public_key_bytes
    end
    trust
  end

  private def store(path : String) : Matter::Controller::StateStore
    Matter::Controller::StateStore.new(Matter::Storage::YamlFile.new(path))
  end

  private def attribute(im : Matter::Controller::ImClient,
                        session : Matter::Session::SecureContext,
                        peer : Socket::IPAddress, cluster : UInt32,
                        id : UInt32) : TLV::Any
    report = im.read_attribute(session: session, peer: peer,
      endpoint_id: JFA_ENDPOINT, cluster_id: cluster, attribute_id: id)
    data = report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
      .first.attribute_data || raise Matter::ProtocolError.new("SDK JFA attribute read returned a status")
    data.data || raise Matter::ProtocolError.new("SDK JFA attribute read omitted data")
  end

  private def group_list(im : Matter::Controller::ImClient,
                         session : Matter::Session::SecureContext,
                         peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreGroupInformationEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_GROUP_LIST)
    Array(SdkDatastore::DatastoreGroupInformationEntryStruct).from_tlv(data.to_slice)
  end

  private def key_set_list(im : Matter::Controller::ImClient,
                           session : Matter::Session::SecureContext,
                           peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreGroupKeySetStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_GROUP_KEY_SET_LIST)
    Array(SdkDatastore::DatastoreGroupKeySetStruct).from_tlv(data.to_slice)
  end

  private def node_key_set_list(im : Matter::Controller::ImClient,
                                session : Matter::Session::SecureContext,
                                peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreNodeKeySetEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_NODE_KEY_SET_LIST)
    Array(SdkDatastore::DatastoreNodeKeySetEntryStruct).from_tlv(data.to_slice)
  end

  private def node_list(im : Matter::Controller::ImClient,
                        session : Matter::Session::SecureContext,
                        peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreNodeInformationEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_NODE_LIST)
    Array(SdkDatastore::DatastoreNodeInformationEntryStruct).from_tlv(data.to_slice)
  end

  private def admin_list(im : Matter::Controller::ImClient,
                         session : Matter::Session::SecureContext,
                         peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreAdministratorInformationEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_ADMIN_LIST)
    Array(SdkDatastore::DatastoreAdministratorInformationEntryStruct).from_tlv(data.to_slice)
  end

  private def endpoint_list(im : Matter::Controller::ImClient,
                            session : Matter::Session::SecureContext,
                            peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreEndpointEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_NODE_ENDPOINT_LIST)
    Array(SdkDatastore::DatastoreEndpointEntryStruct).from_tlv(data.to_slice)
  end

  private def endpoint_group_list(im : Matter::Controller::ImClient,
                                  session : Matter::Session::SecureContext,
                                  peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreEndpointGroupIDEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_ENDPOINT_GROUP_ID_LIST)
    Array(SdkDatastore::DatastoreEndpointGroupIDEntryStruct).from_tlv(data.to_slice)
  end

  private def endpoint_binding_list(im : Matter::Controller::ImClient,
                                    session : Matter::Session::SecureContext,
                                    peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreEndpointBindingEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_ENDPOINT_BINDING_LIST)
    Array(SdkDatastore::DatastoreEndpointBindingEntryStruct).from_tlv(data.to_slice)
  end

  private def node_acl_list(im : Matter::Controller::ImClient,
                            session : Matter::Session::SecureContext,
                            peer : Socket::IPAddress) : Array(SdkDatastore::DatastoreACLEntryStruct)
    data = attribute(im, session, peer,
      SdkDatastore::CLUSTER_ID, SdkDatastore::ATTR_NODE_ACL_LIST)
    Array(SdkDatastore::DatastoreACLEntryStruct).from_tlv(data.to_slice)
  end

  private def switch_acl(im : Matter::Controller::ImClient,
                         session : Matter::Session::SecureContext,
                         peer : Socket::IPAddress) : Array(SwitchAccessControl::AccessControlEntry)
    report = im.read_attribute(session: session, peer: peer,
      endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
      cluster_id: SwitchAccessControl::CLUSTER_ID,
      attribute_id: SwitchAccessControl::ATTR_ACL)
    data = report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
      .first.attribute_data || raise Matter::ProtocolError.new("Switch ACL read returned a status")
    value = data.data || raise Matter::ProtocolError.new("Switch ACL read omitted data")
    Array(SwitchAccessControl::AccessControlEntry).from_tlv(value.to_slice)
  end

  private def switch_binding_targets(im : Matter::Controller::ImClient,
                                     session : Matter::Session::SecureContext,
                                     peer : Socket::IPAddress) : Array(SwitchBinding::Target)
    report = im.read_attribute(session: session, peer: peer,
      endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
      cluster_id: SwitchBinding::CLUSTER_ID,
      attribute_id: SwitchBinding::ATTR_BINDING)
    data = report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
      .first.attribute_data || raise Matter::ProtocolError.new("Switch Binding read returned a status")
    value = data.data || raise Matter::ProtocolError.new("Switch Binding read omitted data")
    Array(SwitchBinding::Target).from_tlv(value.to_slice)
  end

  private def switch_current_fabric_index(im : Matter::Controller::ImClient,
                                          session : Matter::Session::SecureContext,
                                          peer : Socket::IPAddress) : UInt8
    report = im.read_attribute(session: session, peer: peer,
      endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
      cluster_id: Matter::Cluster::OperationalCredentials::CLUSTER_ID,
      attribute_id: Matter::Cluster::OperationalCredentials::ATTR_CURRENT_FABRIC_INDEX)
    data = report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
      .first.attribute_data || raise Matter::ProtocolError.new("Switch CurrentFabricIndex read returned a status")
    value = data.data || raise Matter::ProtocolError.new("Switch CurrentFabricIndex read omitted data")
    UInt8.from_tlv(value.to_slice)
  end

  private def grant_sdk_jfa_switch_access(im : Matter::Controller::ImClient,
                                          session : Matter::Session::SecureContext,
                                          peer : Socket::IPAddress) : Nil
    acl_report = im.read_attribute(session: session, peer: peer,
      endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
      cluster_id: Matter::Cluster::AccessControl::CLUSTER_ID,
      attribute_id: Matter::Cluster::AccessControl::ATTR_ACL)
    acl_data = acl_report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
      .first.attribute_data || raise Matter::ProtocolError.new("Switch ACL read returned a status")
    acl_value = acl_data.data || raise Matter::ProtocolError.new("Switch ACL read omitted data")
    acl = Array(Matter::Cluster::AccessControl::AccessControlEntry).from_tlv(acl_value.to_slice)
    anchor_admin_subject = Matter::DataType::NodeId.from_case_authenticated_tag(
      Matter::DataType::CaseAuthenticatedTag.create(
        SdkDatastore::ADMINISTRATOR_CAT, 1_u16)).id
    already_granted = acl.any? do |entry|
      entry.subjects.try(&.includes?(SDK_JFA_ID)) &&
        entry.privilege == Matter::Cluster::AccessControl::AccessControlEntryPrivilege::Administer
    end
    unless already_granted
      acl << Matter::Cluster::AccessControl::AccessControlEntry.new(
        Matter::Cluster::AccessControl::AccessControlEntryPrivilege::Administer,
        Matter::Cluster::AccessControl::AccessControlEntryAuthMode::CASE,
        [anchor_admin_subject, SDK_JFA_ID], nil)
      acl_write = im.write_attribute(session: session, peer: peer,
        endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
        cluster_id: Matter::Cluster::AccessControl::CLUSTER_ID,
        attribute_id: Matter::Cluster::AccessControl::ATTR_ACL,
        value: acl.to_tlv)
      unless acl_write.write_responses.first.status.status == Matter::InteractionModel::StatusCode::Success.value
        raise Matter::ProtocolError.new("Switch did not grant SDK Anchor administrator access")
      end
    end
    acl_readback = im.read_attribute(session: session, peer: peer,
      endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
      cluster_id: Matter::Cluster::AccessControl::CLUSTER_ID,
      attribute_id: Matter::Cluster::AccessControl::ATTR_ACL)
    acl_readback_data = acl_readback.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
      .first.attribute_data || raise Matter::ProtocolError.new("Switch ACL readback returned a status")
    acl_readback_value = acl_readback_data.data || raise Matter::ProtocolError.new("Switch ACL readback omitted data")
    acl_entries = Array(Matter::Cluster::AccessControl::AccessControlEntry).from_tlv(acl_readback_value.to_slice)
    unless acl_entries.any? { |entry| entry.subjects.try(&.includes?(SDK_JFA_ID)) }
      raise Matter::ProtocolError.new("Switch ACL did not retain SDK JFA node grant")
    end
  end

  private def switch_group_ids(im : Matter::Controller::ImClient,
                               session : Matter::Session::SecureContext,
                               peer : Socket::IPAddress) : Array(UInt16)
    response = im.invoke(session: session, peer: peer,
      endpoint_id: SWITCH_ENDPOINT, cluster_id: SwitchGroups::CLUSTER_ID,
      command_id: SwitchGroups::CMD_GET_GROUP_MEMBERSHIP,
      fields: SwitchGroups::GetGroupMembershipRequest.new([] of Matter::DataType::GroupId).to_slice)
    entry = Matter::Controller::ImClient.single_invoke_response!(response, "Switch group membership")
    data = entry.command_data || raise Matter::ProtocolError.new("Switch group membership returned no data")
    unless data.command_path.command == SwitchGroups::CMD_GET_GROUP_MEMBERSHIP_RESPONSE
      raise Matter::ProtocolError.new("Switch group membership returned a different command")
    end
    fields = data.command_fields || raise Matter::ProtocolError.new("Switch group membership omitted fields")
    SwitchGroups::GetGroupMembershipResponse.from_slice(fields.to_slice).group_list.map(&.id)
  end

  private def switch_key_set_ids(im : Matter::Controller::ImClient,
                                 session : Matter::Session::SecureContext,
                                 peer : Socket::IPAddress) : Array(UInt16)
    response = im.invoke(session: session, peer: peer,
      endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
      cluster_id: SwitchGroupKeys::CLUSTER_ID,
      command_id: SwitchGroupKeys::CMD_KEY_SET_READ_ALL_INDICES,
      fields: Bytes.empty)
    entry = Matter::Controller::ImClient.single_invoke_response!(response, "Switch key set indices")
    data = entry.command_data || raise Matter::ProtocolError.new("Switch key set indices returned no data")
    unless data.command_path.command == SwitchGroupKeys::CMD_KEY_SET_READ_ALL_INDICES_RESPONSE
      raise Matter::ProtocolError.new("Switch key set indices returned a different command")
    end
    fields = data.command_fields || raise Matter::ProtocolError.new("Switch key set indices omitted fields")
    SwitchGroupKeys::KeySetReadAllIndicesResponse.from_slice(fields.to_slice).group_key_set_i_ds
  end

  private def invoke_datastore(im : Matter::Controller::ImClient,
                               session : Matter::Session::SecureContext,
                               peer : Socket::IPAddress,
                               command_id : UInt32, fields : Bytes) : Nil
    response = im.invoke(session: session, peer: peer,
      endpoint_id: JFA_ENDPOINT,
      cluster_id: SdkDatastore::CLUSTER_ID,
      command_id: command_id, fields: fields)
    Matter::Controller::JointCommissioning.assert_status_success(response)
  end

  def run(path : String, address : String, sdk_root : String,
          switch_pin : UInt32, switch_discriminator : UInt16) : Nil
    bootstrap = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      FABRIC_ID, CONTROLLER_ID, TEST_VENDOR_ID, ipk_value: SDK_EXAMPLE_IPK)
    state_store = store(path)
    state_store.save(Matter::Controller::State.new(fabric: bootstrap.fabric,
      commissioner_node_id: CONTROLLER_ID))
    peer = Socket::IPAddress.new(address, SDK_JFA_PORT)
    client = Matter::Controller::Client.new(counter_lease: state_store.counter_lease(CONTROLLER_ID))
    begin
      issuer = ->(fabric_id : UInt64, node_id : UInt64, public_key : Bytes) do
        unless fabric_id == FABRIC_ID && node_id == SDK_JFA_ID
          raise Matter::ConfigurationError.new("Unexpected SDK JFA commissioning identity")
        end
        bootstrap.issue_anchor_administrator_noc(node_id, public_key)
      end
      code = Matter::SetupPayload.generate_manual_code(SDK_DISCRIMINATOR, SDK_PASSCODE)
      Matter::Controller::Commissioning::Commissioner.new(state_store, client,
        timeout: TIMEOUT, certificate_issuer: issuer,
        attestation_verifier: Matter::Controller::DeviceAttestationVerifier.new(
          sdk_attestation_trust(sdk_root))).pairing_code(
        SDK_JFA_ID, code, peer)
      puts "Crystal commissioned official SDK JFA as Anchor"

      fabric = state_store.load.fabric || raise Matter::ConfigurationError.new("Anchor fabric missing")
      session = Matter::Controller::Pairing::CasePairing.new.pair(client, peer, fabric,
        peer_node_id: SDK_JFA_ID, timeout: TIMEOUT)
      im = Matter::Controller::ImClient.new(client, TIMEOUT)
      chip_context = ChipTool::Context.new(File.dirname(path), 10.seconds, state_store, client)
      admin_index = attribute(im, session, peer,
        Matter::Cluster::JointFabricAdministrator::CLUSTER_ID,
        Matter::Cluster::JointFabricAdministrator::ATTR_ADMINISTRATOR_FABRIC_INDEX)
      unless admin_index.as_u8 == 1_u8
        raise Matter::ProtocolError.new("SDK JFA did not activate its Anchor fabric")
      end

      root = attribute(im, session, peer,
        Matter::Cluster::JointFabricDatastore::CLUSTER_ID,
        Matter::Cluster::JointFabricDatastore::ATTR_ANCHOR_ROOT_CA)
      unless Bytes.from_tlv(root.to_slice) == fabric.root_cert
        raise Matter::AuthenticationError.new("SDK Datastore AnchorRootCA differs from commissioned root")
      end
      anchor_id = attribute(im, session, peer,
        Matter::Cluster::JointFabricDatastore::CLUSTER_ID,
        Matter::Cluster::JointFabricDatastore::ATTR_ANCHOR_NODE_ID)
      unless anchor_id.as_u64 == SDK_JFA_ID
        raise Matter::ProtocolError.new("SDK Datastore AnchorNodeID differs from commissioned JFA")
      end
      cli_root = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["anchor-root-ca", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_root) == 0 &&
             cli_root.to_s.strip == "AnchorRootCA: 0x#{fabric.root_cert.hexstring}"
        raise Matter::ProtocolError.new("Crystal chip-tool decoded a different SDK JFA AnchorRootCA")
      end
      vendor = attribute(im, session, peer,
        Matter::Cluster::JointFabricDatastore::CLUSTER_ID,
        Matter::Cluster::JointFabricDatastore::ATTR_ANCHOR_VENDOR_ID)
      cli_vendor = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["anchor-vendor-id", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_vendor) == 0 &&
             cli_vendor.to_s.strip == "AnchorVendorID: 0x#{UInt16.from_tlv(vendor.to_slice).to_s(16)}"
        raise Matter::ProtocolError.new("Crystal chip-tool decoded a different SDK JFA AnchorVendorID")
      end
      name = attribute(im, session, peer,
        Matter::Cluster::JointFabricDatastore::CLUSTER_ID,
        Matter::Cluster::JointFabricDatastore::ATTR_FRIENDLY_NAME)
      cli_name = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["friendly-name", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_name) == 0 &&
             cli_name.to_s.strip == "FriendlyName: #{String.from_tlv(name.to_slice)}"
        raise Matter::ProtocolError.new("Crystal chip-tool decoded a different SDK JFA FriendlyName")
      end
      entries = admin_list(im, session, peer)
      unless entries.any? { |entry| entry.node_id == SDK_JFA_ID && entry.vendor_id == TEST_VENDOR_ID }
        raise Matter::ProtocolError.new("SDK Datastore AdminList omitted Anchor JFA")
      end
      puts "PASS: Crystal CASE read official SDK JFA and Datastore Anchor identity"

      initial_key_sets = key_set_list(im, session, peer)
      unless initial_key_sets.any?(&.group_key_set_id.==(SdkDatastore::IPK_KEY_SET_ID))
        raise Matter::ProtocolError.new("SDK Datastore GroupKeySetList omitted reserved IPK key set")
      end
      if initial_key_sets.any?(&.group_key_set_id.==(TEST_KEY_SET_ID))
        raise Matter::ProtocolError.new("SDK Datastore test GroupKeySetID already exists")
      end
      first_key_set = SdkDatastore::DatastoreGroupKeySetStruct.new(TEST_KEY_SET_ID,
        SdkDatastore::DatastoreGroupKeySecurityPolicyEnum::TrustFirst,
        Bytes.new(16, 0x11_u8), 2_220_000_u64, nil, nil, nil, nil)
      key_path = File.join(File.dirname(path), "sdk-jfa-test-epoch-key.bin")
      File.write(key_path, first_key_set.epoch_key0.as(Bytes))
      unless ChipTool::Commands::JointFabric.run_key_set_command(chip_context, "add-key-set",
               [TEST_KEY_SET_ID.to_s, "trust-first", "@#{key_path}", "2220000",
                "null", "null", "null", "null", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add an SDK JFA key set")
      end
      added_key_set = key_set_list(im, session, peer).find(&.group_key_set_id.==(TEST_KEY_SET_ID)) ||
                      raise Matter::ProtocolError.new("SDK Datastore AddKeySet did not update GroupKeySetList")
      unless added_key_set == first_key_set
        raise Matter::ProtocolError.new("SDK Datastore AddKeySet returned different epoch fields")
      end
      cli_key_sets = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["group-key-set-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_key_sets) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA GroupKeySetList")
      end
      expected_key_set = "KeySetID: #{TEST_KEY_SET_ID}, SecurityPolicy: TrustFirst, " +
                         "EpochKey0 bytes: 16, EpochStartTime0: 2220000, " +
                         "EpochKey1 bytes: null, EpochStartTime1: null, " +
                         "EpochKey2 bytes: null, EpochStartTime2: null"
      unless cli_key_sets.to_s.includes?(expected_key_set)
        raise Matter::ProtocolError.new("Crystal chip-tool decoded different SDK JFA GroupKeySetList metadata")
      end
      rotated_key_set = SdkDatastore::DatastoreGroupKeySetStruct.new(TEST_KEY_SET_ID,
        SdkDatastore::DatastoreGroupKeySecurityPolicyEnum::TrustFirst,
        Bytes.new(16, 0x22_u8), 2_220_001_u64, nil, nil, nil, nil)
      File.write(key_path, rotated_key_set.epoch_key0.as(Bytes))
      unless ChipTool::Commands::JointFabric.run_key_set_command(chip_context, "update-key-set",
               [TEST_KEY_SET_ID.to_s, "trust-first", "@#{key_path}", "2220001",
                "null", "null", "null", "null", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not update an SDK JFA key set")
      end
      updated_key_set = key_set_list(im, session, peer).find(&.group_key_set_id.==(TEST_KEY_SET_ID)) ||
                        raise Matter::ProtocolError.new("SDK Datastore UpdateKeySet removed the key set")
      unless updated_key_set == rotated_key_set
        raise Matter::ProtocolError.new("SDK Datastore UpdateKeySet did not replace the epoch key and time")
      end
      cli_key_sets = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["group-key-set-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_key_sets) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA GroupKeySetList")
      end
      expected_key_set = "KeySetID: #{TEST_KEY_SET_ID}, SecurityPolicy: TrustFirst, " +
                         "EpochKey0 bytes: 16, EpochStartTime0: 2220001, " +
                         "EpochKey1 bytes: null, EpochStartTime1: null, " +
                         "EpochKey2 bytes: null, EpochStartTime2: null"
      unless cli_key_sets.to_s.includes?(expected_key_set)
        raise Matter::ProtocolError.new("Crystal chip-tool decoded different rotated SDK JFA GroupKeySetList metadata")
      end
      unless ChipTool::Commands::JointFabric.run_key_set_command(chip_context, "remove-key-set",
               [TEST_KEY_SET_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove an SDK JFA key set")
      end
      File.delete(key_path)
      final_key_sets = key_set_list(im, session, peer)
      if final_key_sets.any?(&.group_key_set_id.==(TEST_KEY_SET_ID)) ||
         final_key_sets.map(&.group_key_set_id).sort! != initial_key_sets.map(&.group_key_set_id).sort!
        raise Matter::ProtocolError.new("SDK Datastore RemoveKeySet did not restore GroupKeySetList")
      end
      puts "PASS: Crystal controller added, updated, and removed an SDK JFA Datastore key set over CASE"

      initial_groups = group_list(im, session, peer)
      if initial_groups.any?(&.group_id.==(TEST_GROUP_ID.to_u64))
        raise Matter::ProtocolError.new("SDK Datastore test GroupID already exists")
      end
      unless ChipTool::Commands::JointFabric.run_group_command(chip_context, "add-group",
               [TEST_GROUP_ID.to_s, "Crystal SDK group", "null", "null", "null", "view",
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add an SDK JFA group")
      end
      added = group_list(im, session, peer).find(&.group_id.==(TEST_GROUP_ID.to_u64)) ||
              raise Matter::ProtocolError.new("SDK Datastore AddGroup did not update GroupList")
      unless added.friendly_name == "Crystal SDK group" &&
             added.group_key_set_id.nil? && added.group_cat.nil? &&
             added.group_cat_version.nil? &&
             added.group_permission == SdkDatastore::DatastoreAccessControlEntryPrivilegeEnum::View
        raise Matter::ProtocolError.new("SDK Datastore AddGroup returned different group fields")
      end
      cli_group_list = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["group-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_group_list) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA GroupList")
      end
      expected_group = "GroupID: 0x#{TEST_GROUP_ID.to_s(16)}, FriendlyName: Crystal SDK group, " +
                       "KeySetID: null, GroupCAT: null, GroupCATVersion: null, Permission: View"
      unless cli_group_list.to_s.includes?(expected_group)
        raise Matter::ProtocolError.new("Crystal chip-tool decoded different SDK JFA GroupList fields")
      end
      unless ChipTool::Commands::JointFabric.run_group_command(chip_context, "update-group",
               [TEST_GROUP_ID.to_s, "Crystal SDK group updated", "null", "null", "null", "null",
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not update an SDK JFA group")
      end
      updated = group_list(im, session, peer).find(&.group_id.==(TEST_GROUP_ID.to_u64)) ||
                raise Matter::ProtocolError.new("SDK Datastore UpdateGroup removed the group")
      unless updated.friendly_name == "Crystal SDK group updated" &&
             updated.group_permission == SdkDatastore::DatastoreAccessControlEntryPrivilegeEnum::View
        raise Matter::ProtocolError.new("SDK Datastore UpdateGroup did not preserve group fields")
      end
      cli_group_list = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["group-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_group_list) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA GroupList")
      end
      expected_group = "GroupID: 0x#{TEST_GROUP_ID.to_s(16)}, FriendlyName: Crystal SDK group updated, " +
                       "KeySetID: null, GroupCAT: null, GroupCATVersion: null, Permission: View"
      unless cli_group_list.to_s.includes?(expected_group)
        raise Matter::ProtocolError.new("Crystal chip-tool decoded different updated SDK JFA GroupList fields")
      end
      unless ChipTool::Commands::JointFabric.run_group_command(chip_context, "remove-group",
               [TEST_GROUP_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove an SDK JFA group")
      end
      final_groups = group_list(im, session, peer)
      if final_groups.any?(&.group_id.==(TEST_GROUP_ID.to_u64)) ||
         final_groups.map(&.group_id).sort! != initial_groups.map(&.group_id).sort!
        raise Matter::ProtocolError.new("SDK Datastore RemoveGroup did not restore GroupList")
      end
      puts "PASS: Crystal controller added, updated, and removed an SDK JFA Datastore group over CASE"

      initial_nodes = node_list(im, session, peer)
      if initial_nodes.any?(&.node_id.==(TEST_NODE_ID))
        raise Matter::ProtocolError.new("SDK Datastore test NodeID already exists")
      end
      unless ChipTool::Commands::JointFabric.run_node_command(chip_context, "add-pending-node",
               [TEST_NODE_ID.to_s, "Crystal pending node", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s],
               IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add an SDK JFA pending node")
      end
      added_node = node_list(im, session, peer).find(&.node_id.==(TEST_NODE_ID)) ||
                   raise Matter::ProtocolError.new("SDK Datastore AddPendingNode did not update NodeList")
      unless added_node.friendly_name == "Crystal pending node" &&
             added_node.commissioning_status_entry.state == SdkDatastore::DatastoreStateEnum::Pending
        raise Matter::ProtocolError.new("SDK Datastore AddPendingNode returned different node fields")
      end
      cli_node_list = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_node_list) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA NodeList")
      end
      unless cli_node_list.to_s.includes?("NodeID: 0x#{TEST_NODE_ID.to_s(16)}, FriendlyName: Crystal pending node, State: Pending")
        raise Matter::ProtocolError.new("Crystal chip-tool decoded different SDK JFA NodeList fields")
      end
      unless ChipTool::Commands::JointFabric.run_node_command(chip_context, "update-node",
               [TEST_NODE_ID.to_s, "Crystal pending node updated", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s],
               IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not update an SDK JFA pending node")
      end
      updated_node = node_list(im, session, peer).find(&.node_id.==(TEST_NODE_ID)) ||
                     raise Matter::ProtocolError.new("SDK Datastore UpdateNode removed the node")
      unless updated_node.friendly_name == "Crystal pending node updated" &&
             updated_node.commissioning_status_entry.state == SdkDatastore::DatastoreStateEnum::Pending
        raise Matter::ProtocolError.new("SDK Datastore UpdateNode did not preserve pending state")
      end
      unless ChipTool::Commands::JointFabric.run_node_command(chip_context, "remove-node",
               [TEST_NODE_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove an SDK JFA pending node")
      end
      final_nodes = node_list(im, session, peer)
      if final_nodes.any?(&.node_id.==(TEST_NODE_ID)) ||
         final_nodes.map(&.node_id).sort! != initial_nodes.map(&.node_id).sort!
        raise Matter::ProtocolError.new("SDK Datastore RemoveNode did not restore NodeList")
      end
      puts "PASS: Crystal controller added, updated, and removed an SDK JFA Datastore pending node over CASE"

      if entries.any?(&.node_id.==(TEST_ADMIN_ID))
        raise Matter::ProtocolError.new("SDK Datastore test Administrator NodeID already exists")
      end
      test_icac = fabric.intermediate_cert ||
                  raise Matter::ConfigurationError.new("Anchor ICAC is missing")
      admin_icac_path = File.join(File.dirname(path), "sdk-jfa-test-admin-icac.der")
      File.write(admin_icac_path, test_icac)
      unless ChipTool::Commands::JointFabric.run_admin_command(chip_context, "add-admin",
               [TEST_ADMIN_ID.to_s, "Crystal SDK administrator", TEST_ADMIN_VENDOR_ID.to_s,
                "@#{admin_icac_path}", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add an SDK JFA administrator")
      end
      added_admin = admin_list(im, session, peer).find(&.node_id.==(TEST_ADMIN_ID)) ||
                    raise Matter::ProtocolError.new("SDK Datastore AddAdmin did not update AdminList")
      unless added_admin.friendly_name == "Crystal SDK administrator" &&
             added_admin.vendor_id == TEST_ADMIN_VENDOR_ID && added_admin.icac == test_icac
        raise Matter::ProtocolError.new("SDK Datastore AddAdmin returned different administrator fields")
      end
      cli_admin_list = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["admin-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_admin_list) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA AdminList")
      end
      unless cli_admin_list.to_s.includes?("NodeID: 0x#{TEST_ADMIN_ID.to_s(16)}, FriendlyName: Crystal SDK administrator, VendorID: #{TEST_ADMIN_VENDOR_ID}")
        raise Matter::ProtocolError.new("Crystal chip-tool decoded different SDK JFA AdminList fields")
      end
      unless ChipTool::Commands::JointFabric.run_admin_command(chip_context, "update-admin",
               [TEST_ADMIN_ID.to_s, "Crystal SDK administrator updated", "null",
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not update an SDK JFA administrator")
      end
      updated_admin = admin_list(im, session, peer).find(&.node_id.==(TEST_ADMIN_ID)) ||
                      raise Matter::ProtocolError.new("SDK Datastore UpdateAdmin removed the administrator")
      unless updated_admin.friendly_name == "Crystal SDK administrator updated" &&
             updated_admin.vendor_id == TEST_ADMIN_VENDOR_ID && updated_admin.icac == test_icac
        raise Matter::ProtocolError.new("SDK Datastore UpdateAdmin did not preserve vendor and ICAC")
      end
      unless ChipTool::Commands::JointFabric.run_admin_command(chip_context, "remove-admin",
               [TEST_ADMIN_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove an SDK JFA administrator")
      end
      File.delete(admin_icac_path)
      final_admins = admin_list(im, session, peer)
      if final_admins.any?(&.node_id.==(TEST_ADMIN_ID)) ||
         final_admins.map(&.node_id).sort! != entries.map(&.node_id).sort!
        raise Matter::ProtocolError.new("SDK Datastore RemoveAdmin did not restore AdminList")
      end
      puts "PASS: Crystal controller added, updated, and removed an SDK JFA Datastore administrator over CASE"

      # RefreshNode needs a real operational peer: the SDK JFA reads its
      # Descriptor and Access Control state before it can name an endpoint.
      switch_peer = Socket::IPAddress.new(address, Matter::Device::DEFAULT_PORT)
      switch_code = Matter::SetupPayload.generate_manual_code(switch_discriminator, switch_pin)
      Matter::Controller::Commissioning::Commissioner.new(state_store, client,
        timeout: TIMEOUT,
        attestation_verifier: Matter::Controller::DeviceAttestationVerifier.new(
          Matter::Controller::AttestationTrustStore.matter_test_fixture)).pairing_code(
        TEST_LIVE_NODE_ID, switch_code, switch_peer,
        fabric_id: FABRIC_ID, root_public_key: fabric.root_public_key,
        controller_node_id: CONTROLLER_ID)
      switch_session = Matter::Controller::Pairing::CasePairing.new.pair(client,
        switch_peer, fabric, peer_node_id: TEST_LIVE_NODE_ID, timeout: TIMEOUT)
      grant_sdk_jfa_switch_access(im, switch_session, switch_peer)
      switch_fabric_index = switch_current_fabric_index(im, switch_session, switch_peer)

      initial_endpoints = endpoint_list(im, session, peer)
      if initial_endpoints.any?(&.node_id.==(TEST_LIVE_NODE_ID))
        raise Matter::ProtocolError.new("SDK Datastore live NodeID already has endpoints")
      end
      unless ChipTool::Commands::JointFabric.run_node_command(chip_context, "add-pending-node",
               [TEST_LIVE_NODE_ID.to_s, "Crystal live switch", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s],
               IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add the live SDK JFA node")
      end
      unless ChipTool::Commands::JointFabric.run_node_command(chip_context, "refresh-node",
               [TEST_LIVE_NODE_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not refresh the live SDK JFA node")
      end
      deadline = Time.instant + 120.seconds
      loop do
        live_node = node_list(im, session, peer).find(&.node_id.==(TEST_LIVE_NODE_ID))
        discovered = endpoint_list(im, session, peer).any? do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.endpoint_id == SWITCH_ENDPOINT
        end
        break if live_node &&
                 live_node.commissioning_status_entry.state == SdkDatastore::DatastoreStateEnum::Committed &&
                 discovered
        if Time.instant >= deadline
          raise Matter::TimeoutError.new("SDK JFA did not commit the live switch and discover its endpoint")
        end
        sleep 1.second
      end
      unless ChipTool::Commands::JointFabric.run_endpoint_command(chip_context, "update-endpoint-for-node",
               [TEST_LIVE_NODE_ID.to_s, SWITCH_ENDPOINT.to_s, "Crystal live endpoint",
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not rename the live SDK JFA endpoint")
      end
      updated_endpoint = endpoint_list(im, session, peer).find do |entry|
        entry.node_id == TEST_LIVE_NODE_ID && entry.endpoint_id == SWITCH_ENDPOINT
      end || raise Matter::ProtocolError.new("SDK Datastore lost the live endpoint")
      unless updated_endpoint.friendly_name == "Crystal live endpoint"
        raise Matter::ProtocolError.new("SDK Datastore UpdateEndpointForNode did not rename the endpoint")
      end
      cli_endpoints = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-endpoint-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_endpoints) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA NodeEndpointList")
      end
      expected_endpoint = "NodeID: 0x#{TEST_LIVE_NODE_ID.to_s(16)}, EndpointID: #{SWITCH_ENDPOINT}, " +
                          "FriendlyName: Crystal live endpoint"
      unless cli_endpoints.to_s.includes?(expected_endpoint)
        raise Matter::ProtocolError.new("Crystal chip-tool did not decode the renamed SDK JFA node endpoint")
      end

      # RefreshNode synchronizes Access Control; restore the grant before group sync.
      grant_sdk_jfa_switch_access(im, switch_session, switch_peer)

      # The SDK JFA sends Groups commands to this live switch and updates the
      # Datastore status after the target acknowledges them.
      initial_endpoint_groups = endpoint_group_list(im, session, peer)
      if initial_endpoint_groups.any?(&.group_id.==(TEST_GROUP_ID)) ||
         switch_group_ids(im, switch_session, switch_peer).includes?(TEST_GROUP_ID)
        raise Matter::ProtocolError.new("Live switch test group already exists")
      end
      initial_node_key_sets = node_key_set_list(im, session, peer)
      initial_switch_key_set_ids = switch_key_set_ids(im, switch_session, switch_peer)
      if initial_switch_key_set_ids.includes?(TEST_KEY_SET_ID)
        raise Matter::ProtocolError.new("Live switch test group key already exists")
      end
      live_key_set = SdkDatastore::DatastoreGroupKeySetStruct.new(TEST_KEY_SET_ID,
        SdkDatastore::DatastoreGroupKeySecurityPolicyEnum::TrustFirst,
        Bytes.new(16, 0x31_u8), 2_220_002_u64, nil, nil, nil, nil)
      invoke_datastore(im, session, peer, SdkDatastore::CMD_ADD_KEY_SET,
        SdkDatastore::AddKeySetRequest.new(live_key_set).to_slice)
      invoke_datastore(im, session, peer, SdkDatastore::CMD_ADD_GROUP,
        SdkDatastore::AddGroupRequest.new(TEST_GROUP_ID, "Crystal live group", TEST_KEY_SET_ID, nil, nil,
          SdkDatastore::DatastoreAccessControlEntryPrivilegeEnum::View).to_slice)
      unless ChipTool::Commands::JointFabric.run_endpoint_command(chip_context,
               "add-group-id-to-endpoint-for-node",
               [TEST_LIVE_NODE_ID.to_s, SWITCH_ENDPOINT.to_s, TEST_GROUP_ID.to_s,
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add live SDK JFA endpoint group membership")
      end
      group_deadline = Time.instant + 90.seconds
      loop do
        membership = endpoint_group_list(im, session, peer).find do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.endpoint_id == SWITCH_ENDPOINT &&
            entry.group_id == TEST_GROUP_ID
        end
        key_entry = node_key_set_list(im, session, peer).find do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.group_key_set_id == TEST_KEY_SET_ID
        end
        break if membership && membership.status_entry.state == SdkDatastore::DatastoreStateEnum::Committed &&
                 switch_group_ids(im, switch_session, switch_peer).includes?(TEST_GROUP_ID) &&
                 key_entry && key_entry.status_entry.state == SdkDatastore::DatastoreStateEnum::Committed &&
                 switch_key_set_ids(im, switch_session, switch_peer).includes?(TEST_KEY_SET_ID)
        if Time.instant >= group_deadline
          raise Matter::TimeoutError.new("SDK JFA did not commit live switch keyed group membership: " +
                                         "membership=#{membership.try(&.status_entry.state)}, " +
                                         "key=#{key_entry.try(&.status_entry.state)}, " +
                                         "switch groups=#{switch_group_ids(im, switch_session, switch_peer).inspect}, " +
                                         "keys=#{switch_key_set_ids(im, switch_session, switch_peer).inspect}")
        end
        sleep 1.second
      end
      puts "PASS: SDK JFA delivered a group key set and membership to a live Crystal switch"
      cli_node_key_sets = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-key-set-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_node_key_sets) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA NodeKeySetList")
      end
      expected_node_key = "NodeID: 0x#{TEST_LIVE_NODE_ID.to_s(16)}, KeySetID: #{TEST_KEY_SET_ID}, State: Committed"
      unless cli_node_key_sets.to_s.includes?(expected_node_key)
        raise Matter::ProtocolError.new("Crystal chip-tool did not decode the committed SDK JFA node key set")
      end
      cli_endpoint_groups = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["endpoint-group-id-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_endpoint_groups) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA EndpointGroupIDList")
      end
      expected_endpoint_group = "NodeID: 0x#{TEST_LIVE_NODE_ID.to_s(16)}, EndpointID: #{SWITCH_ENDPOINT}, " +
                                "GroupID: 0x#{TEST_GROUP_ID.to_s(16)}, State: Committed"
      unless cli_endpoint_groups.to_s.includes?(expected_endpoint_group)
        raise Matter::ProtocolError.new("Crystal chip-tool did not decode the committed SDK JFA endpoint group")
      end

      unless ChipTool::Commands::JointFabric.run_endpoint_command(chip_context,
               "remove-group-id-from-endpoint-for-node",
               [TEST_LIVE_NODE_ID.to_s, SWITCH_ENDPOINT.to_s, TEST_GROUP_ID.to_s,
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove live SDK JFA endpoint group membership")
      end
      removal_deadline = Time.instant + 90.seconds
      loop do
        membership = endpoint_group_list(im, session, peer).any? do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.endpoint_id == SWITCH_ENDPOINT &&
            entry.group_id == TEST_GROUP_ID
        end
        remaining_node_key = node_key_set_list(im, session, peer).any? do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.group_key_set_id == TEST_KEY_SET_ID
        end
        break if !membership && !switch_group_ids(im, switch_session, switch_peer).includes?(TEST_GROUP_ID) &&
                 !remaining_node_key && !switch_key_set_ids(im, switch_session, switch_peer).includes?(TEST_KEY_SET_ID)
        if Time.instant >= removal_deadline
          raise Matter::TimeoutError.new("SDK JFA did not remove the live switch group membership and key set")
        end
        sleep 1.second
      end
      cli_node_key_sets = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-key-set-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_node_key_sets) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA NodeKeySetList")
      end
      if cli_node_key_sets.to_s.includes?(expected_node_key)
        raise Matter::ProtocolError.new("Crystal chip-tool still shows the removed SDK JFA node key set")
      end
      cli_endpoint_groups = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["endpoint-group-id-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_endpoint_groups) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA EndpointGroupIDList")
      end
      if cli_endpoint_groups.to_s.includes?(expected_endpoint_group)
        raise Matter::ProtocolError.new("Crystal chip-tool still shows the removed SDK JFA endpoint group")
      end
      invoke_datastore(im, session, peer, SdkDatastore::CMD_REMOVE_GROUP,
        SdkDatastore::RemoveGroupRequest.new(TEST_GROUP_ID).to_slice)
      invoke_datastore(im, session, peer, SdkDatastore::CMD_REMOVE_KEY_SET,
        SdkDatastore::RemoveKeySetRequest.new(TEST_KEY_SET_ID).to_slice)
      final_endpoint_groups = endpoint_group_list(im, session, peer)
      endpoint_baseline_preserved = initial_endpoint_groups.all? do |original|
        final_endpoint_groups.any? do |entry|
          entry.node_id == original.node_id &&
            entry.endpoint_id == original.endpoint_id &&
            entry.group_id == original.group_id
        end
      end
      final_switch_keys = switch_key_set_ids(im, switch_session, switch_peer)
      if group_list(im, session, peer).map(&.group_id).sort! != initial_groups.map(&.group_id).sort! ||
         final_endpoint_groups.size != initial_endpoint_groups.size ||
         !endpoint_baseline_preserved ||
         node_key_set_list(im, session, peer) != initial_node_key_sets ||
         final_switch_keys.sort! != initial_switch_key_set_ids.sort!
        raise Matter::ProtocolError.new("SDK Datastore live group cleanup changed baseline lists")
      end
      puts "PASS: Crystal controller observed SDK JFA key-set delivery and removal on a live switch"

      # The pinned SDK writes Binding on endpoint 0 even when the Datastore
      # entry names endpoint 1. Verify the actual wire write and its receipt.
      initial_endpoint_bindings = endpoint_binding_list(im, session, peer)
      initial_switch_bindings = switch_binding_targets(im, switch_session, switch_peer)
      binding_target = SdkDatastore::DatastoreBindingTargetStruct.new(
        node: TEST_BINDING_NODE_ID, endpoint: SWITCH_ENDPOINT)
      if initial_endpoint_bindings.any?(&.binding.==(binding_target)) ||
         initial_switch_bindings.any? { |entry| entry.node == TEST_BINDING_NODE_ID }
        raise Matter::ProtocolError.new("Live switch test binding already exists")
      end
      unless ChipTool::Commands::JointFabric.run_binding_command(chip_context,
               "add-binding-to-endpoint-for-node",
               [TEST_LIVE_NODE_ID.to_s, SWITCH_ENDPOINT.to_s, TEST_BINDING_NODE_ID.to_s,
                "null", SWITCH_ENDPOINT.to_s, "null", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s],
               IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add the live SDK JFA endpoint Binding")
      end
      binding_deadline = Time.instant + 90.seconds
      binding_entry = nil.as(SdkDatastore::DatastoreEndpointBindingEntryStruct?)
      loop do
        binding_entry = endpoint_binding_list(im, session, peer).find do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.endpoint_id == SWITCH_ENDPOINT &&
            entry.binding == binding_target
        end
        live_binding = switch_binding_targets(im, switch_session, switch_peer).any? do |entry|
          entry.node == TEST_BINDING_NODE_ID && entry.endpoint == SWITCH_ENDPOINT &&
            entry.group.nil? && entry.cluster.nil? && entry.fabric_index == switch_fabric_index
        end
        break if binding_entry && binding_entry.status_entry.state == SdkDatastore::DatastoreStateEnum::Committed &&
                 live_binding
        if Time.instant >= binding_deadline
          raise Matter::TimeoutError.new("SDK JFA did not commit the live switch binding: " +
                                         "Datastore=#{binding_entry.try(&.status_entry.state)}, " +
                                         "switch=#{switch_binding_targets(im, switch_session, switch_peer).inspect}")
        end
        sleep 1.second
      end
      committed_binding = binding_entry ||
                          raise Matter::ProtocolError.new("SDK JFA committed binding entry disappeared")
      cli_bindings = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["endpoint-binding-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_bindings) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA EndpointBindingList")
      end
      expected_binding = "NodeID: 0x#{TEST_LIVE_NODE_ID.to_s(16)}, EndpointID: #{SWITCH_ENDPOINT}, " +
                         "ListID: #{committed_binding.list_id}, TargetNode: 0x#{TEST_BINDING_NODE_ID.to_s(16)}, " +
                         "TargetGroup: null, TargetEndpoint: #{SWITCH_ENDPOINT}, TargetCluster: null, State: Committed"
      unless cli_bindings.to_s.includes?(expected_binding)
        raise Matter::ProtocolError.new("Crystal chip-tool did not decode the committed SDK JFA endpoint binding")
      end
      verify_nonempty_fetch = ENV["MATTER_INTEROP_VERIFY_NONEMPTY_BINDING_FETCH"]? == "1"
      expected_switch_bindings = initial_switch_bindings
      if verify_nonempty_fetch
        # SDK 1.6.1 fixes the nonempty Binding fetch crash. An unrelated live
        # target must survive the SDK removal attempt regardless of whether
        # the SDK version propagates deletion of the managed target.
        unrelated_binding = SwitchBinding::Target.new(
          node: TEST_OTHER_BINDING_NODE_ID, endpoint: SWITCH_ENDPOINT,
          fabric_index: switch_fabric_index)
        expected_switch_bindings = initial_switch_bindings + [unrelated_binding]
        binding_write = im.write_attribute(session: switch_session, peer: switch_peer,
          endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
          cluster_id: SwitchBinding::CLUSTER_ID,
          attribute_id: SwitchBinding::ATTR_BINDING,
          value: (switch_binding_targets(im, switch_session, switch_peer) + [unrelated_binding]).to_tlv)
        unless binding_write.write_responses.all? { |entry| entry.status.status == Matter::InteractionModel::StatusCode::Success.value }
          raise Matter::ProtocolError.new("Crystal CASE could not add the unrelated switch Binding")
        end
        unless switch_binding_targets(im, switch_session, switch_peer).any? do |entry|
                 entry.node == TEST_OTHER_BINDING_NODE_ID && entry.endpoint == SWITCH_ENDPOINT &&
                 entry.fabric_index == switch_fabric_index
               end
          raise Matter::ProtocolError.new("Unrelated switch Binding was not installed before SDK removal")
        end
      else
        # SDK 1.6.0 dereferences an absent objectToWrite during a nonempty
        # Binding fetch. Retain its existing Datastore-only removal baseline.
        binding_restore = im.write_attribute(session: switch_session, peer: switch_peer,
          endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
          cluster_id: SwitchBinding::CLUSTER_ID,
          attribute_id: SwitchBinding::ATTR_BINDING,
          value: initial_switch_bindings.to_tlv)
        unless binding_restore.write_responses.all? { |entry| entry.status.status == Matter::InteractionModel::StatusCode::Success.value }
          raise Matter::ProtocolError.new("Crystal CASE could not restore the switch Binding baseline")
        end
        unless switch_binding_targets(im, switch_session, switch_peer) == initial_switch_bindings
          raise Matter::ProtocolError.new("Switch Binding baseline changed after direct CASE cleanup")
        end
      end
      unless ChipTool::Commands::JointFabric.run_binding_command(chip_context,
               "remove-binding-from-endpoint-for-node",
               [committed_binding.list_id.to_s, TEST_LIVE_NODE_ID.to_s, SWITCH_ENDPOINT.to_s,
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove the live SDK JFA endpoint Binding")
      end
      binding_removal_deadline = Time.instant + 90.seconds
      loop do
        datastore_binding = endpoint_binding_list(im, session, peer).any? do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.endpoint_id == SWITCH_ENDPOINT &&
            entry.binding == binding_target
        end
        live_binding = switch_binding_targets(im, switch_session, switch_peer).any? do |entry|
          entry.node == TEST_BINDING_NODE_ID && entry.endpoint == SWITCH_ENDPOINT
        end
        break if !datastore_binding && (verify_nonempty_fetch || !live_binding)
        if Time.instant >= binding_removal_deadline
          raise Matter::TimeoutError.new("SDK JFA Binding removal did not finish: " +
                                         "Datastore target present=#{datastore_binding}, " +
                                         "live target present=#{live_binding}, " +
                                         "live targets=#{switch_binding_targets(im, switch_session, switch_peer).inspect}")
        end
        sleep 1.second
      end
      cli_bindings = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["endpoint-binding-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_bindings) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA EndpointBindingList")
      end
      if cli_bindings.to_s.includes?(expected_binding)
        raise Matter::ProtocolError.new("Crystal chip-tool still shows the removed SDK JFA endpoint binding")
      end
      final_endpoint_bindings = endpoint_binding_list(im, session, peer)
      final_switch_bindings = switch_binding_targets(im, switch_session, switch_peer)
      endpoint_bindings_preserved = initial_endpoint_bindings.all? do |original|
        final_endpoint_bindings.any?(&.==(original))
      end
      switch_bindings_preserved = expected_switch_bindings.all? do |original|
        final_switch_bindings.any? do |entry|
          entry.node == original.node && entry.group == original.group &&
            entry.endpoint == original.endpoint && entry.cluster == original.cluster &&
            entry.fabric_index == original.fabric_index
        end
      end
      managed_binding_remains = final_switch_bindings.any? do |entry|
        entry.node == TEST_BINDING_NODE_ID && entry.endpoint == SWITCH_ENDPOINT &&
          entry.fabric_index == switch_fabric_index
      end
      expected_switch_count = expected_switch_bindings.size + (verify_nonempty_fetch && managed_binding_remains ? 1 : 0)
      unless final_endpoint_bindings.size == initial_endpoint_bindings.size &&
             final_switch_bindings.size == expected_switch_count &&
             endpoint_bindings_preserved && switch_bindings_preserved
        raise Matter::ProtocolError.new("SDK Datastore live binding cleanup changed baseline lists: " +
                                        "Datastore=#{final_endpoint_bindings.inspect}, " +
                                        "live=#{final_switch_bindings.inspect}")
      end
      puts "PASS: Crystal controller observed SDK JFA Binding add on a live switch and cleared the Datastore entry"
      if verify_nonempty_fetch
        puts "PASS: SDK JFA handled a nonempty Binding fetch without abort; " +
             "managed target remains=#{managed_binding_remains}, unrelated target preserved over CASE"
      end

      initial_node_acls = node_acl_list(im, session, peer)
      initial_switch_acl = switch_acl(im, switch_session, switch_peer)
      datastore_acl_exists = initial_node_acls.any? do |entry|
        entry.node_id == TEST_LIVE_NODE_ID &&
          entry.acl_entry.subjects.try(&.includes?(TEST_ACL_SUBJECT_ID))
      end
      switch_acl_exists = initial_switch_acl.any? do |entry|
        entry.subjects.try(&.includes?(TEST_ACL_SUBJECT_ID))
      end
      if datastore_acl_exists || switch_acl_exists
        raise Matter::ProtocolError.new("Live switch test ACL subject already exists")
      end
      test_acl = SdkDatastore::DatastoreAccessControlEntryStruct.new(
        SdkDatastore::DatastoreAccessControlEntryPrivilegeEnum::View,
        SdkDatastore::DatastoreAccessControlEntryAuthModeEnum::CASE,
        [TEST_ACL_SUBJECT_ID], [] of SdkDatastore::DatastoreAccessControlTargetStruct)
      unless ChipTool::Commands::JointFabric.run_acl_command(chip_context, "add-acl-to-node",
               [TEST_LIVE_NODE_ID.to_s, "view", "case", TEST_ACL_SUBJECT_ID.to_s, "[]",
                SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not add the live SDK JFA node ACL")
      end
      acl_deadline = Time.instant + 90.seconds
      committed_acl = nil.as(SdkDatastore::DatastoreACLEntryStruct?)
      loop do
        committed_acl = node_acl_list(im, session, peer).find do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.acl_entry == test_acl
        end
        live_acl = switch_acl(im, switch_session, switch_peer).any? do |entry|
          entry.privilege == SwitchAccessControl::AccessControlEntryPrivilege::View &&
            entry.auth_mode == SwitchAccessControl::AccessControlEntryAuthMode::CASE &&
            entry.subjects == [TEST_ACL_SUBJECT_ID] && entry.targets.try(&.empty?) == true &&
            entry.fabric_index == switch_fabric_index
        end
        break if committed_acl && committed_acl.status_entry.state == SdkDatastore::DatastoreStateEnum::Committed &&
                 live_acl
        if Time.instant >= acl_deadline
          raise Matter::TimeoutError.new("SDK JFA did not commit the live switch ACL: " +
                                         "Datastore=#{node_acl_list(im, session, peer).inspect}, " +
                                         "switch=#{switch_acl(im, switch_session, switch_peer).inspect}")
        end
        sleep 1.second
      end
      acl_entry = committed_acl || raise Matter::ProtocolError.new("SDK JFA committed ACL entry disappeared")
      cli_acls = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-acl-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_acls) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not read the SDK JFA NodeACLList")
      end
      expected_acl = "NodeID: 0x#{TEST_LIVE_NODE_ID.to_s(16)}, ListID: #{acl_entry.list_id}, " +
                     "Privilege: View, AuthMode: CASE, Subjects: [0x#{TEST_ACL_SUBJECT_ID.to_s(16)}], " +
                     "Targets: [], State: Committed"
      unless cli_acls.to_s.includes?(expected_acl)
        raise Matter::ProtocolError.new("Crystal chip-tool did not decode the committed SDK JFA node ACL")
      end

      # Pinned SDK v1.6 loses Datastore list IDs when it reads a target ACL.
      # Restore the target directly before RemoveACLFromNode, so the SDK's
      # delete path sees only the baseline. This verifies Add propagation and
      # Datastore cleanup, not SDK delivery of a target ACL deletion.
      acl_restore = im.write_attribute(session: switch_session, peer: switch_peer,
        endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
        cluster_id: SwitchAccessControl::CLUSTER_ID,
        attribute_id: SwitchAccessControl::ATTR_ACL,
        value: initial_switch_acl.to_tlv)
      unless acl_restore.write_responses.all? { |entry| entry.status.status == Matter::InteractionModel::StatusCode::Success.value }
        raise Matter::ProtocolError.new("Crystal CASE could not restore the switch ACL baseline")
      end
      unless switch_acl(im, switch_session, switch_peer) == initial_switch_acl
        raise Matter::ProtocolError.new("Switch ACL baseline changed after direct CASE cleanup")
      end
      unless ChipTool::Commands::JointFabric.run_acl_command(chip_context, "remove-acl-from-node",
               [acl_entry.list_id.to_s, TEST_LIVE_NODE_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s],
               IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove the live SDK JFA node ACL")
      end
      acl_removal_deadline = Time.instant + 90.seconds
      loop do
        remaining_acl = node_acl_list(im, session, peer).any? do |entry|
          entry.node_id == TEST_LIVE_NODE_ID && entry.list_id == acl_entry.list_id
        end
        break unless remaining_acl
        if Time.instant >= acl_removal_deadline
          raise Matter::TimeoutError.new("SDK JFA did not clear the test Datastore ACL entry")
        end
        sleep 1.second
      end
      unless node_acl_list(im, session, peer) == initial_node_acls &&
             switch_acl(im, switch_session, switch_peer) == initial_switch_acl
        raise Matter::ProtocolError.new("SDK JFA ACL cleanup changed baseline lists")
      end
      cli_acls_after = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-acl-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_acls_after) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA NodeACLList")
      end
      if cli_acls_after.to_s.includes?("0x#{TEST_ACL_SUBJECT_ID.to_s(16)}") ||
         !cli_acls_after.to_s.includes?("NodeACLList: #{initial_node_acls.size} entries")
        raise Matter::ProtocolError.new("Crystal chip-tool still displayed the removed SDK JFA ACL")
      end
      puts "PASS: Crystal controller observed SDK JFA ACL add on a live switch and cleared the Datastore entry"

      unless ChipTool::Commands::JointFabric.run_node_command(chip_context, "remove-node",
               [TEST_LIVE_NODE_ID.to_s, SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], IO::Memory.new) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not remove the live SDK JFA node")
      end
      if node_list(im, session, peer).map(&.node_id).sort! != initial_nodes.map(&.node_id).sort!
        raise Matter::ProtocolError.new("SDK Datastore live-node cleanup did not restore baseline NodeList")
      end
      final_endpoints = endpoint_list(im, session, peer)
      baseline_preserved = initial_endpoints.all? do |original|
        final_endpoints.any? do |entry|
          entry.node_id == original.node_id &&
            entry.endpoint_id == original.endpoint_id &&
            entry.friendly_name == original.friendly_name
        end
      end
      unless baseline_preserved
        raise Matter::ProtocolError.new("SDK Datastore live-node update changed a baseline endpoint")
      end
      cli_endpoints = IO::Memory.new
      unless ChipTool::Commands::JointFabric.read_datastore(chip_context,
               ["node-endpoint-list", SDK_JFA_ID.to_s, JFA_ENDPOINT.to_s], cli_endpoints) == 0
        raise Matter::ProtocolError.new("Crystal chip-tool could not reread the SDK JFA NodeEndpointList")
      end
      initial_endpoints.each do |entry|
        baseline_endpoint = "NodeID: 0x#{entry.node_id.to_s(16)}, EndpointID: #{entry.endpoint_id}, " +
                            "FriendlyName: #{entry.friendly_name}"
        unless cli_endpoints.to_s.includes?(baseline_endpoint)
          raise Matter::ProtocolError.new("Crystal chip-tool lost a baseline SDK JFA node endpoint")
        end
      end
      puts "PASS: Crystal controller refreshed and renamed a live SDK JFA Datastore endpoint over CASE"
    ensure
      client.close
    end
  end
end

unless ARGV.size == 5
  STDERR.puts "Usage: sdk_jfa_inverse_driver <private-controller-state.yml> <sdk-jfa-ipv6-address> <sdk-root> <switch-pin> <switch-discriminator>"
  exit 2
end
SdkJfaInverseDriver.run(ARGV[0], ARGV[1], ARGV[2], ARGV[3].to_u32, ARGV[4].to_u16)
