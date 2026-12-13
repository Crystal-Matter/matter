require "../spec_helper"
require "../../src/matter/controller"
require "../../examples/chip-tool/commands/jointfabric"

private alias Jfa = Matter::Cluster::JointFabricAdministrator
private alias Jfd = Matter::Cluster::JointFabricDatastore
private alias JfCli = ChipTool::Commands::JointFabric

private def joint_fabric_attribute_report(endpoint_id : UInt16, cluster_id : UInt32,
                                          attribute_id : UInt32, value : TLV::Any) : Matter::InteractionModel::ReportDataMessage
  path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint_id,
    cluster: cluster_id, attribute: attribute_id)
  data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: value)
  Matter::InteractionModel::ReportDataMessage.new(
    attribute_reports: [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)])
end

private def joint_fabric_csr_response(result : Jfa::ICACCSRResponse, command : UInt32 = Jfa::CMD_ICACCSR_REQUEST_RESPONSE)
  path = Matter::InteractionModel::CommandPath.new(endpoint: 2_u16, cluster: Jfa::CLUSTER_ID, command: command)
  data = Matter::InteractionModel::CommandDataIBTlv.new(path, TLV::Any.from_slice(result.to_slice))
  Matter::InteractionModel::InvokeResponseMessage.new(invoke_responses: [
    Matter::InteractionModel::InvokeResponseIB.new(command_data: data),
  ])
end

describe ChipTool::Commands::JointFabric do
  it "returns the CSR only for the requested administrator response path" do
    csr = Bytes[0x30, 0x00, 0xff]
    result = Jfa::ICACCSRResponse.new(Jfa::ICACCSRResponseStatusCodeEnum::OK, csr)
    response = joint_fabric_csr_response(result)
    JfCli.decode_icaccsr(response, 2_u16).should eq(csr)
    expect_raises(Matter::ProtocolError) { JfCli.decode_icaccsr(response, 1_u16) }
    expect_raises(Matter::ProtocolError) do
      JfCli.decode_icaccsr(joint_fabric_csr_response(result, Jfa::CMD_ICACCSR_REQUEST), 2_u16)
    end
  end

  it "distinguishes administrator refusal from missing CSR bytes" do
    busy = Jfa::ICACCSRResponse.new(Jfa::ICACCSRResponseStatusCodeEnum::Busy)
    expect_raises(Matter::CommissioningError, /Busy/) do
      JfCli.decode_icaccsr(joint_fabric_csr_response(busy), 2_u16)
    end
    [nil, Bytes.empty].each do |csr|
      result = Jfa::ICACCSRResponse.new(Jfa::ICACCSRResponseStatusCodeEnum::OK, csr)
      expect_raises(Matter::ProtocolError) { JfCli.decode_icaccsr(joint_fabric_csr_response(result), 2_u16) }
    end
  end

  it "encodes typed Datastore node ACL commands" do
    add = JfCli.parse_acl_command("add-acl-to-node",
      ["0xB101", "view", "case", "0xB102,0xB103",
       "0x0006:2:null;null:null:0x0100", "0xA101", "1"]) ||
          raise Matter::ProtocolError.new("add-acl-to-node argument parsing failed")
    add.command_id.should eq(Jfd::CMD_ADD_ACL_TO_NODE)
    add.node_id.should eq(0xA101_u64)
    add.endpoint_id.should eq(1_u16)
    added = Jfd::AddACLToNodeRequest.from_slice(add.fields)
    added.node_id.should eq(0xB101_u64)
    added.acl_entry.privilege.should eq(Jfd::DatastoreAccessControlEntryPrivilegeEnum::View)
    added.acl_entry.auth_mode.should eq(Jfd::DatastoreAccessControlEntryAuthModeEnum::CASE)
    added.acl_entry.subjects.should eq([0xB102_u64, 0xB103_u64])
    targets = added.acl_entry.targets || raise Matter::ProtocolError.new("ACL targets omitted")
    targets.size.should eq(2)
    targets[0].cluster.should eq(6_u32)
    targets[0].endpoint.should eq(2_u16)
    targets[0].device_type.should be_nil
    targets[1].cluster.should be_nil
    targets[1].endpoint.should be_nil
    targets[1].device_type.should eq(0x0100_u32)

    empty = JfCli.parse_acl_command("add-acl-to-node",
      ["0xB101", "manage", "group", "null", "[]", "0xA101", "1"]) ||
            raise Matter::ProtocolError.new("nullable ACL argument parsing failed")
    empty_acl = Jfd::AddACLToNodeRequest.from_slice(empty.fields).acl_entry
    empty_acl.privilege.should eq(Jfd::DatastoreAccessControlEntryPrivilegeEnum::Manage)
    empty_acl.auth_mode.should eq(Jfd::DatastoreAccessControlEntryAuthModeEnum::Group)
    empty_acl.subjects.should be_nil
    empty_acl.targets.should eq([] of Jfd::DatastoreAccessControlTargetStruct)

    remove = JfCli.parse_acl_command("remove-acl-from-node", ["12", "0xB101", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("remove-acl-from-node argument parsing failed")
    remove.command_id.should eq(Jfd::CMD_REMOVE_ACL_FROM_NODE)
    removed = Jfd::RemoveACLFromNodeRequest.from_slice(remove.fields)
    removed.list_id.should eq(12_u16)
    removed.node_id.should eq(0xB101_u64)
  end

  it "rejects malformed node ACL arguments before CASE" do
    JfCli.parse_acl_command("add-acl-to-node", ["0xB101"]).should be_nil
    expect_raises(ArgumentError, /invalid auth-mode/) do
      JfCli.parse_acl_command("add-acl-to-node", ["0xB101", "view", "unknown", "[]", "[]", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /invalid ACL subject/) do
      JfCli.parse_acl_command("add-acl-to-node", ["0xB101", "view", "case", "invalid", "[]", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /target requires a cluster/) do
      JfCli.parse_acl_command("add-acl-to-node", ["0xB101", "view", "case", "[]",
                                                  "null:null:null", "0xA101", "1"])
    end
  end

  it "encodes typed Datastore endpoint Binding commands" do
    add = JfCli.parse_binding_command("add-binding-to-endpoint-for-node",
      ["0xB101", "2", "0xB102", "null", "3", "0x0006", "0xA101", "1"]) ||
          raise Matter::ProtocolError.new("add-binding-to-endpoint-for-node argument parsing failed")
    add.command_id.should eq(Jfd::CMD_ADD_BINDING_TO_ENDPOINT_FOR_NODE)
    add.node_id.should eq(0xA101_u64)
    add.endpoint_id.should eq(1_u16)
    added = Jfd::AddBindingToEndpointForNodeRequest.from_slice(add.fields)
    added.node_id.should eq(0xB101_u64)
    added.endpoint_id.should eq(2_u16)
    added.binding.node.should eq(0xB102_u64)
    added.binding.group.should be_nil
    added.binding.endpoint.should eq(3_u16)
    added.binding.cluster.should eq(6_u32)

    group = JfCli.parse_binding_command("add-binding-to-endpoint-for-node",
      ["0xB101", "2", "null", "0x1234", "null", "null", "0xA101", "1"]) ||
            raise Matter::ProtocolError.new("group Binding argument parsing failed")
    grouped = Jfd::AddBindingToEndpointForNodeRequest.from_slice(group.fields)
    grouped.binding.node.should be_nil
    grouped.binding.group.should eq(0x1234_u16)
    grouped.binding.endpoint.should be_nil
    grouped.binding.cluster.should be_nil

    remove = JfCli.parse_binding_command("remove-binding-from-endpoint-for-node",
      ["12", "0xB101", "2", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("remove-binding-from-endpoint-for-node argument parsing failed")
    remove.command_id.should eq(Jfd::CMD_REMOVE_BINDING_FROM_ENDPOINT_FOR_NODE)
    removed = Jfd::RemoveBindingFromEndpointForNodeRequest.from_slice(remove.fields)
    removed.list_id.should eq(12_u16)
    removed.node_id.should eq(0xB101_u64)
    removed.endpoint_id.should eq(2_u16)
  end

  it "rejects invalid endpoint Binding targets before CASE" do
    JfCli.parse_binding_command("add-binding-to-endpoint-for-node", ["0xB101"]).should be_nil
    expect_raises(ArgumentError, /exactly one node or group/) do
      JfCli.parse_binding_command("add-binding-to-endpoint-for-node",
        ["0xB101", "2", "null", "null", "null", "null", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /node binding requires/) do
      JfCli.parse_binding_command("add-binding-to-endpoint-for-node",
        ["0xB101", "2", "0xB102", "null", "null", "null", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /group binding requires/) do
      JfCli.parse_binding_command("add-binding-to-endpoint-for-node",
        ["0xB101", "2", "null", "0x1234", "3", "null", "0xA101", "1"])
    end
  end

  it "encodes typed endpoint metadata and group membership commands" do
    update = JfCli.parse_endpoint_command("update-endpoint-for-node",
      ["0xB101", "2", "Dining switch", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("update-endpoint-for-node argument parsing failed")
    update.command_id.should eq(Jfd::CMD_UPDATE_ENDPOINT_FOR_NODE)
    update.node_id.should eq(0xA101_u64)
    update.endpoint_id.should eq(1_u16)
    updated = Jfd::UpdateEndpointForNodeRequest.from_slice(update.fields)
    updated.node_id.should eq(0xB101_u64)
    updated.endpoint_id.should eq(2_u16)
    updated.friendly_name.should eq("Dining switch")

    add = JfCli.parse_endpoint_command("add-group-id-to-endpoint-for-node",
      ["0xB101", "2", "0x1234", "0xA101", "1"]) ||
          raise Matter::ProtocolError.new("add-group-id-to-endpoint-for-node argument parsing failed")
    add.command_id.should eq(Jfd::CMD_ADD_GROUP_ID_TO_ENDPOINT_FOR_NODE)
    added = Jfd::AddGroupIDToEndpointForNodeRequest.from_slice(add.fields)
    added.node_id.should eq(0xB101_u64)
    added.endpoint_id.should eq(2_u16)
    added.group_id.should eq(0x1234_u16)

    remove = JfCli.parse_endpoint_command("remove-group-id-from-endpoint-for-node",
      ["0xB101", "2", "0x1234", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("remove-group-id-from-endpoint-for-node argument parsing failed")
    remove.command_id.should eq(Jfd::CMD_REMOVE_GROUP_ID_FROM_ENDPOINT_FOR_NODE)
    removed = Jfd::RemoveGroupIDFromEndpointForNodeRequest.from_slice(remove.fields)
    removed.node_id.should eq(0xB101_u64)
    removed.endpoint_id.should eq(2_u16)
    removed.group_id.should eq(0x1234_u16)
  end

  it "rejects malformed endpoint group arguments before CASE" do
    JfCli.parse_endpoint_command("update-endpoint-for-node", ["0xB101"]).should be_nil
    expect_raises(ArgumentError, /requires a friendly name/) do
      JfCli.parse_endpoint_command("update-endpoint-for-node", ["0xB101", "2", "null", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /invalid group-id/) do
      JfCli.parse_endpoint_command("add-group-id-to-endpoint-for-node",
        ["0xB101", "2", "0x10000", "0xA101", "1"])
    end
  end

  it "encodes typed Datastore node lifecycle commands" do
    add = JfCli.parse_node_command("add-pending-node", ["0xB101", "Kitchen switch", "0xA101", "1"]) ||
          raise Matter::ProtocolError.new("add-pending-node argument parsing failed")
    add.command_id.should eq(Jfd::CMD_ADD_PENDING_NODE)
    add.node_id.should eq(0xA101_u64)
    add.endpoint_id.should eq(1_u16)
    added = Jfd::AddPendingNodeRequest.from_slice(add.fields)
    added.node_id.should eq(0xB101_u64)
    added.friendly_name.should eq("Kitchen switch")

    refresh = JfCli.parse_node_command("refresh-node", ["0xB101", "0xA101", "1"]) ||
              raise Matter::ProtocolError.new("refresh-node argument parsing failed")
    refresh.command_id.should eq(Jfd::CMD_REFRESH_NODE)
    Jfd::RefreshNodeRequest.from_slice(refresh.fields).node_id.should eq(0xB101_u64)

    update = JfCli.parse_node_command("update-node", ["0xB101", "Dining switch", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("update-node argument parsing failed")
    update.command_id.should eq(Jfd::CMD_UPDATE_NODE)
    updated = Jfd::UpdateNodeRequest.from_slice(update.fields)
    updated.node_id.should eq(0xB101_u64)
    updated.friendly_name.should eq("Dining switch")

    remove = JfCli.parse_node_command("remove-node", ["0xB101", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("remove-node argument parsing failed")
    remove.command_id.should eq(Jfd::CMD_REMOVE_NODE)
    Jfd::RemoveNodeRequest.from_slice(remove.fields).node_id.should eq(0xB101_u64)
  end

  it "rejects invalid node lifecycle arguments before CASE" do
    JfCli.parse_node_command("add-pending-node", ["0xB101"]).should be_nil
    expect_raises(ArgumentError, /invalid target-node-id/) do
      JfCli.parse_node_command("remove-node", ["bad", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /requires a friendly name/) do
      JfCli.parse_node_command("update-node", ["0xB101", "null", "0xA101", "1"])
    end
  end

  it "encodes typed Datastore administrator lifecycle commands from an ICAC file" do
    icac_path = File.join(Dir.tempdir, "matter-jfd-icac-#{Random::Secure.hex(8)}")
    icac = Bytes[0x30_u8, 0x02_u8, 0x01_u8, 0x00_u8]
    File.write(icac_path, icac)
    begin
      add = JfCli.parse_admin_command("add-admin", ["0xA102", "Second administrator", "0xFFF1",
                                                    "@#{icac_path}", "0xA101", "1"]) ||
            raise Matter::ProtocolError.new("add-admin argument parsing failed")
      add.command_id.should eq(Jfd::CMD_ADD_ADMIN)
      add.node_id.should eq(0xA101_u64)
      add.endpoint_id.should eq(1_u16)
      added = Jfd::AddAdminRequest.from_slice(add.fields)
      added.node_id.should eq(0xA102_u64)
      added.friendly_name.should eq("Second administrator")
      added.vendor_id.should eq(0xFFF1_u16)
      added.icac.should eq(icac)

      update = JfCli.parse_admin_command("update-admin", ["0xA102", "Updated administrator",
                                                          "null", "0xA101", "1"]) ||
               raise Matter::ProtocolError.new("update-admin argument parsing failed")
      update.command_id.should eq(Jfd::CMD_UPDATE_ADMIN)
      updated = Jfd::UpdateAdminRequest.from_slice(update.fields)
      updated.node_id.should eq(0xA102_u64)
      updated.friendly_name.should eq("Updated administrator")
      updated.icac.should be_nil

      update_icac = JfCli.parse_admin_command("update-admin", ["0xA102", "null",
                                                               "@#{icac_path}", "0xA101", "1"]) ||
                    raise Matter::ProtocolError.new("update-admin ICAC argument parsing failed")
      updated_icac = Jfd::UpdateAdminRequest.from_slice(update_icac.fields)
      updated_icac.friendly_name.should be_nil
      updated_icac.icac.should eq(icac)

      remove = JfCli.parse_admin_command("remove-admin", ["0xA102", "0xA101", "1"]) ||
               raise Matter::ProtocolError.new("remove-admin argument parsing failed")
      remove.command_id.should eq(Jfd::CMD_REMOVE_ADMIN)
      Jfd::RemoveAdminRequest.from_slice(remove.fields).node_id.should eq(0xA102_u64)
    ensure
      File.delete(icac_path) if File.exists?(icac_path)
    end
  end

  it "rejects invalid administrator certificate inputs before CASE" do
    JfCli.parse_admin_command("add-admin", ["0xA102"]).should be_nil
    expect_raises(ArgumentError, /requires a friendly name/) do
      JfCli.parse_admin_command("add-admin", ["0xA102", "null", "0xFFF1", "@unused", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /must be an @path/) do
      JfCli.parse_admin_command("add-admin", ["0xA102", "Second administrator", "0xFFF1",
                                              "deadbeef", "0xA101", "1"])
    end
    icac_path = File.join(Dir.tempdir, "matter-jfd-icac-#{Random::Secure.hex(8)}")
    File.write(icac_path, Bytes.new(Jfd::MAX_ADMIN_ICAC_BYTES + 1, 0x30_u8))
    begin
      expect_raises(ArgumentError, /exceeds/) do
        JfCli.parse_admin_command("update-admin", ["0xA102", "null", "@#{icac_path}", "0xA101", "1"])
      end
    ensure
      File.delete(icac_path) if File.exists?(icac_path)
    end
  end

  it "encodes typed Datastore key set lifecycle commands from binary key files" do
    key_path = File.join(Dir.tempdir, "matter-jfd-key-#{Random::Secure.hex(8)}")
    File.write(key_path, Bytes.new(Jfd::EPOCH_KEY_BYTES, 0x31_u8))
    begin
      args = ["0x1235", "trust-first", "@#{key_path}", "2220000", "null", "null", "null", "null",
              "0xA101", "1"]
      add = JfCli.parse_key_set_command("add-key-set", args) ||
            raise Matter::ProtocolError.new("add-key-set argument parsing failed")
      add.command_id.should eq(Jfd::CMD_ADD_KEY_SET)
      add.node_id.should eq(0xA101_u64)
      add.endpoint_id.should eq(1_u16)
      added = Jfd::AddKeySetRequest.from_slice(add.fields).group_key_set
      added.group_key_set_id.should eq(0x1235_u16)
      added.group_key_security_policy.should eq(Jfd::DatastoreGroupKeySecurityPolicyEnum::TrustFirst)
      added.epoch_key0.should eq(Bytes.new(Jfd::EPOCH_KEY_BYTES, 0x31_u8))
      added.epoch_start_time0.should eq(2_220_000_u64)
      added.epoch_key1.should be_nil

      update = JfCli.parse_key_set_command("update-key-set", args) ||
               raise Matter::ProtocolError.new("update-key-set argument parsing failed")
      update.command_id.should eq(Jfd::CMD_UPDATE_KEY_SET)
      Jfd::UpdateKeySetRequest.from_slice(update.fields).group_key_set.should eq(added)

      complete_args = args.dup
      complete_args[4] = "@#{key_path}"
      complete_args[5] = "2220001"
      complete_args[6] = "@#{key_path}"
      complete_args[7] = "2220002"
      complete = JfCli.parse_key_set_command("update-key-set", complete_args) ||
                 raise Matter::ProtocolError.new("three-epoch key set parsing failed")
      complete_set = Jfd::UpdateKeySetRequest.from_slice(complete.fields).group_key_set
      complete_set.epoch_key1.should eq(Bytes.new(Jfd::EPOCH_KEY_BYTES, 0x31_u8))
      complete_set.epoch_start_time1.should eq(2_220_001_u64)
      complete_set.epoch_key2.should eq(Bytes.new(Jfd::EPOCH_KEY_BYTES, 0x31_u8))
      complete_set.epoch_start_time2.should eq(2_220_002_u64)

      remove = JfCli.parse_key_set_command("remove-key-set", ["0x1235", "0xA101", "1"]) ||
               raise Matter::ProtocolError.new("remove-key-set argument parsing failed")
      remove.command_id.should eq(Jfd::CMD_REMOVE_KEY_SET)
      Jfd::RemoveKeySetRequest.from_slice(remove.fields).group_key_set_id.should eq(0x1235_u16)
    ensure
      File.delete(key_path) if File.exists?(key_path)
    end
  end

  it "rejects malformed key files and incomplete epoch pairs before CASE" do
    key_path = File.join(Dir.tempdir, "matter-jfd-key-#{Random::Secure.hex(8)}")
    File.write(key_path, Bytes.new(Jfd::EPOCH_KEY_BYTES - 1, 0x31_u8))
    begin
      args = ["0x1235", "trust-first", "@#{key_path}", "2220000", "null", "null", "null", "null",
              "0xA101", "1"]
      expect_raises(ArgumentError, /file must contain/) do
        JfCli.parse_key_set_command("add-key-set", args)
      end
      File.write(key_path, Bytes.new(Jfd::EPOCH_KEY_BYTES, 0x31_u8))
      expect_raises(ArgumentError, /matching start time/) do
        JfCli.parse_key_set_command("add-key-set", args.tap { |items| items[4] = "@#{key_path}" })
      end
      expect_raises(ArgumentError, /must increase/) do
        JfCli.parse_key_set_command("add-key-set", args.tap { |items| items[5] = "2220000" })
      end
      expect_raises(ArgumentError, /epoch-key-2 requires epoch-key-1/) do
        args[4] = "null"
        args[5] = "null"
        args[6] = "@#{key_path}"
        args[7] = "2220002"
        JfCli.parse_key_set_command("add-key-set", args)
      end
    ensure
      File.delete(key_path) if File.exists?(key_path)
    end
  end

  it "encodes typed Joint Fabric Datastore group lifecycle commands" do
    add = JfCli.parse_group_command("add-group", ["0x1234", "Kitchen group", "12", "null", "null",
                                                  "view", "0xA101", "1"]) ||
          raise Matter::ProtocolError.new("add-group argument parsing failed")
    add.command_id.should eq(Jfd::CMD_ADD_GROUP)
    add.node_id.should eq(0xA101_u64)
    add.endpoint_id.should eq(1_u16)
    added = Jfd::AddGroupRequest.from_slice(add.fields)
    added.group_id.should eq(0x1234_u16)
    added.friendly_name.should eq("Kitchen group")
    added.group_key_set_id.should eq(12_u16)
    added.group_cat.should be_nil
    added.group_cat_version.should be_nil
    added.group_permission.should eq(Jfd::DatastoreAccessControlEntryPrivilegeEnum::View)

    update = JfCli.parse_group_command("update-group", ["0x1234", "Kitchen group updated", "null",
                                                        "0x4567", "2", "manage", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("update-group argument parsing failed")
    update.command_id.should eq(Jfd::CMD_UPDATE_GROUP)
    updated = Jfd::UpdateGroupRequest.from_slice(update.fields)
    updated.group_id.should eq(0x1234_u16)
    updated.friendly_name.should eq("Kitchen group updated")
    updated.group_key_set_id.should be_nil
    updated.group_cat.should eq(0x4567_u16)
    updated.group_cat_version.should eq(2_u16)
    updated.group_permission.should eq(Jfd::DatastoreAccessControlEntryPrivilegeEnum::Manage)

    remove = JfCli.parse_group_command("remove-group", ["0x1234", "0xA101", "1"]) ||
             raise Matter::ProtocolError.new("remove-group argument parsing failed")
    remove.command_id.should eq(Jfd::CMD_REMOVE_GROUP)
    Jfd::RemoveGroupRequest.from_slice(remove.fields).group_id.should eq(0x1234_u16)
  end

  it "rejects invalid group command arguments before opening CASE" do
    JfCli.parse_group_command("add-group", ["0x1234"]).should be_nil
    expect_raises(ArgumentError, /invalid group-id/) do
      JfCli.parse_group_command("remove-group", ["0x10000", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /requires a permission/) do
      JfCli.parse_group_command("add-group", ["0x1234", "Kitchen", "null", "null", "null",
                                              "null", "0xA101", "1"])
    end
    expect_raises(ArgumentError, /requires a friendly name/) do
      JfCli.parse_group_command("add-group", ["0x1234", "null", "null", "null", "null",
                                              "view", "0xA101", "1"])
    end
  end

  it "extracts and prints the named JFA AdministratorFabricIndex" do
    report = joint_fabric_attribute_report(1_u16, Jfa::CLUSTER_ID,
      Jfa::ATTR_ADMINISTRATOR_FABRIC_INDEX, TLV::Any.new(2_u8, nil))

    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfa::CLUSTER_ID, Jfa::ATTR_ADMINISTRATOR_FABRIC_INDEX)
    ChipTool::Commands::JointFabric.format_administrator_fabric_index(value)
      .should eq("AdministratorFabricIndex: 2")
  end

  it "extracts and prints the named JFD AnchorNodeID and typed status" do
    node_report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ANCHOR_NODE_ID, TLV::Any.new(0xA101_u64, nil))
    node_value = ChipTool::Commands::JointFabric.extract_attribute(node_report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_ANCHOR_NODE_ID)
    ChipTool::Commands::JointFabric.format_anchor_node_id(node_value)
      .should eq("AnchorNodeID: 0xa101")

    status = Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Committed,
      123_u32, Jfd::NO_FAILURE_CODE)
    status_report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_STATUS, TLV::Any.from_slice(status.to_slice))
    status_value = ChipTool::Commands::JointFabric.extract_attribute(status_report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_STATUS)
    ChipTool::Commands::JointFabric.format_status(status_value)
      .should eq("Status: Committed (updated: 123, failure: 0)")
  end

  it "decodes the Anchor root, vendor, and friendly name from named Datastore attributes" do
    root = Bytes[0x30_u8, 0x02_u8, 0x01_u8]
    root_report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ANCHOR_ROOT_CA, TLV::Any.from_slice(root.to_tlv))
    root_value = ChipTool::Commands::JointFabric.extract_attribute(root_report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_ANCHOR_ROOT_CA)
    ChipTool::Commands::JointFabric.format_anchor_root_ca(root_value)
      .should eq("AnchorRootCA: 0x300201")

    vendor_report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ANCHOR_VENDOR_ID, TLV::Any.from_slice(0xFFF1_u16.to_tlv))
    vendor_value = ChipTool::Commands::JointFabric.extract_attribute(vendor_report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_ANCHOR_VENDOR_ID)
    ChipTool::Commands::JointFabric.format_anchor_vendor_id(vendor_value)
      .should eq("AnchorVendorID: 0xfff1")

    name_report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_FRIENDLY_NAME, TLV::Any.from_slice("SDK Anchor".to_tlv))
    name_value = ChipTool::Commands::JointFabric.extract_attribute(name_report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_FRIENDLY_NAME)
    ChipTool::Commands::JointFabric.format_friendly_name(name_value)
      .should eq("FriendlyName: SDK Anchor")
  end

  it "rejects an unrelated report path" do
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ANCHOR_NODE_ID, TLV::Any.new(0xA101_u64, nil))
    expect_raises(Matter::ProtocolError, /missing Joint Fabric attribute/) do
      ChipTool::Commands::JointFabric.extract_attribute(report, 2_u16,
        Jfd::CLUSTER_ID, Jfd::ATTR_ANCHOR_NODE_ID)
    end
  end

  it "decodes and prints typed Datastore administrator and node lists" do
    admin = Jfd::DatastoreAdministratorInformationEntryStruct.new(
      0xA202_u64, "SDK Anchor", 0xFFF1_u16, Bytes[1_u8, 2_u8])
    admin_value = TLV::Any.from_slice([admin].to_tlv)
    ChipTool::Commands::JointFabric.format_admin_list(admin_value).should eq(
      "AdminList: 1 entries\n  NodeID: 0xa202, FriendlyName: SDK Anchor, VendorID: 65521, ICAC bytes: 2")

    status = Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Pending,
      456_u32, Jfd::NO_FAILURE_CODE)
    node = Jfd::DatastoreNodeInformationEntryStruct.new(0xA203_u64, "SDK pending node", status)
    node_value = TLV::Any.from_slice([node].to_tlv)
    ChipTool::Commands::JointFabric.format_node_list(node_value).should eq(
      "NodeList: 1 entries\n  NodeID: 0xa203, FriendlyName: SDK pending node, State: Pending, FailureCode: 0")
  end

  it "decodes and prints typed Datastore groups with nullable fields" do
    group = Jfd::DatastoreGroupInformationEntryStruct.new(0x1234_u64,
      "SDK group", nil, nil, nil, Jfd::DatastoreAccessControlEntryPrivilegeEnum::View)
    linked = Jfd::DatastoreGroupInformationEntryStruct.new(0x1235_u64,
      "Linked group", 2_u16, 3_u16, 4_u16,
      Jfd::DatastoreAccessControlEntryPrivilegeEnum::Manage)
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_GROUP_LIST, TLV::Any.from_slice([group, linked].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_GROUP_LIST)
    expected = "GroupList: 2 entries\n" +
               "  GroupID: 0x1234, FriendlyName: SDK group, KeySetID: null, GroupCAT: null, GroupCATVersion: null, Permission: View\n" +
               "  GroupID: 0x1235, FriendlyName: Linked group, KeySetID: 2, GroupCAT: 3, GroupCATVersion: 4, Permission: Manage"
    ChipTool::Commands::JointFabric.format_group_list(value).should eq(expected)
  end

  it "prints Datastore key set metadata without exposing epoch keys" do
    complete = Jfd::DatastoreGroupKeySetStruct.new(10_u16,
      Jfd::DatastoreGroupKeySecurityPolicyEnum::TrustFirst,
      Bytes.new(16, 0xA1_u8), 123_u64,
      Bytes.new(16, 0xB2_u8), 456_u64,
      Bytes.new(16, 0xC3_u8), 789_u64)
    nullable = Jfd::DatastoreGroupKeySetStruct.new(11_u16,
      Jfd::DatastoreGroupKeySecurityPolicyEnum::TrustFirst,
      nil, nil, nil, nil, nil, nil)
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_GROUP_KEY_SET_LIST, TLV::Any.from_slice([complete, nullable].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_GROUP_KEY_SET_LIST)
    expected = "GroupKeySetList: 2 entries\n" +
               "  KeySetID: 10, SecurityPolicy: TrustFirst, EpochKey0 bytes: 16, EpochStartTime0: 123, EpochKey1 bytes: 16, EpochStartTime1: 456, EpochKey2 bytes: 16, EpochStartTime2: 789\n" +
               "  KeySetID: 11, SecurityPolicy: TrustFirst, EpochKey0 bytes: null, EpochStartTime0: null, EpochKey1 bytes: null, EpochStartTime1: null, EpochKey2 bytes: null, EpochStartTime2: null"
    ChipTool::Commands::JointFabric.format_group_key_set_list(value).should eq(expected)
  end

  it "decodes and prints typed Datastore node key set delivery status" do
    committed = Jfd::DatastoreNodeKeySetEntryStruct.new(0xA203_u64, 10_u16,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Committed,
        123_u32, Jfd::NO_FAILURE_CODE))
    pending = Jfd::DatastoreNodeKeySetEntryStruct.new(0xA204_u64, 11_u16,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Pending,
        456_u32, Jfd::NO_FAILURE_CODE))
    failed = Jfd::DatastoreNodeKeySetEntryStruct.new(0xA205_u64, 12_u16,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::CommitFailed,
        789_u32, 7_u8))
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_NODE_KEY_SET_LIST, TLV::Any.from_slice([committed, pending, failed].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_NODE_KEY_SET_LIST)
    expected = "NodeKeySetList: 3 entries\n" +
               "  NodeID: 0xa203, KeySetID: 10, State: Committed, Updated: 123, FailureCode: 0\n" +
               "  NodeID: 0xa204, KeySetID: 11, State: Pending, Updated: 456, FailureCode: 0\n" +
               "  NodeID: 0xa205, KeySetID: 12, State: CommitFailed, Updated: 789, FailureCode: 7"
    ChipTool::Commands::JointFabric.format_node_key_set_list(value).should eq(expected)
  end

  it "decodes Datastore node ACL subjects, nullable targets, and delivery status" do
    scoped_acl = Jfd::DatastoreAccessControlEntryStruct.new(
      Jfd::DatastoreAccessControlEntryPrivilegeEnum::View,
      Jfd::DatastoreAccessControlEntryAuthModeEnum::CASE,
      [0xA207_u64],
      [Jfd::DatastoreAccessControlTargetStruct.new(Matter::Cluster::OnOff::CLUSTER_ID,
        1_u16, nil)])
    unscoped_acl = Jfd::DatastoreAccessControlEntryStruct.new(
      Jfd::DatastoreAccessControlEntryPrivilegeEnum::Manage,
      Jfd::DatastoreAccessControlEntryAuthModeEnum::CASE, nil, nil)
    committed = Jfd::DatastoreACLEntryStruct.new(0xA203_u64, 3_u16, scoped_acl,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Committed,
        123_u32, Jfd::NO_FAILURE_CODE))
    pending = Jfd::DatastoreACLEntryStruct.new(0xA204_u64, 4_u16, unscoped_acl,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Pending,
        456_u32, Jfd::NO_FAILURE_CODE))
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_NODE_ACL_LIST, TLV::Any.from_slice([committed, pending].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_NODE_ACL_LIST)
    expected = "NodeACLList: 2 entries\n" +
               "  NodeID: 0xa203, ListID: 3, Privilege: View, AuthMode: CASE, Subjects: [0xa207], Targets: [{Cluster: 0x6, Endpoint: 1, DeviceType: null}], State: Committed, Updated: 123, FailureCode: 0\n" +
               "  NodeID: 0xa204, ListID: 4, Privilege: Manage, AuthMode: CASE, Subjects: null, Targets: null, State: Pending, Updated: 456, FailureCode: 0"
    ChipTool::Commands::JointFabric.format_node_acl_list(value).should eq(expected)
  end

  it "decodes and prints typed Datastore endpoint group delivery status" do
    committed = Jfd::DatastoreEndpointGroupIDEntryStruct.new(0xA203_u64, 1_u16, 0x1234_u16,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Committed,
        123_u32, Jfd::NO_FAILURE_CODE))
    failed = Jfd::DatastoreEndpointGroupIDEntryStruct.new(0xA204_u64, 2_u16, 0x1235_u16,
      Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::CommitFailed,
        456_u32, 7_u8))
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ENDPOINT_GROUP_ID_LIST, TLV::Any.from_slice([committed, failed].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_ENDPOINT_GROUP_ID_LIST)
    expected = "EndpointGroupIDList: 2 entries\n" +
               "  NodeID: 0xa203, EndpointID: 1, GroupID: 0x1234, State: Committed, Updated: 123, FailureCode: 0\n" +
               "  NodeID: 0xa204, EndpointID: 2, GroupID: 0x1235, State: CommitFailed, Updated: 456, FailureCode: 7"
    ChipTool::Commands::JointFabric.format_endpoint_group_id_list(value).should eq(expected)
  end

  it "decodes and prints typed Datastore endpoint bindings with nullable targets" do
    node_target = Jfd::DatastoreBindingTargetStruct.new(node: 0xA205_u64, endpoint: 1_u16)
    group_target = Jfd::DatastoreBindingTargetStruct.new(group: 0x1234_u16,
      cluster: Matter::Cluster::OnOff::CLUSTER_ID)
    committed = Jfd::DatastoreEndpointBindingEntryStruct.new(0xA203_u64, 1_u16, 3_u16,
      node_target, Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::Committed,
      123_u32, Jfd::NO_FAILURE_CODE))
    failed = Jfd::DatastoreEndpointBindingEntryStruct.new(0xA204_u64, 2_u16, 4_u16,
      group_target, Jfd::DatastoreStatusEntryStruct.new(Jfd::DatastoreStateEnum::CommitFailed,
      456_u32, 7_u8))
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ENDPOINT_BINDING_LIST, TLV::Any.from_slice([committed, failed].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_ENDPOINT_BINDING_LIST)
    expected = "EndpointBindingList: 2 entries\n" +
               "  NodeID: 0xa203, EndpointID: 1, ListID: 3, TargetNode: 0xa205, TargetGroup: null, TargetEndpoint: 1, TargetCluster: null, State: Committed, Updated: 123, FailureCode: 0\n" +
               "  NodeID: 0xa204, EndpointID: 2, ListID: 4, TargetNode: null, TargetGroup: 0x1234, TargetEndpoint: null, TargetCluster: 0x6, State: CommitFailed, Updated: 456, FailureCode: 7"
    ChipTool::Commands::JointFabric.format_endpoint_binding_list(value).should eq(expected)
  end

  it "decodes and prints typed Datastore node endpoints" do
    first = Jfd::DatastoreEndpointEntryStruct.new(1_u16, 0xA203_u64, "Kitchen switch")
    second = Jfd::DatastoreEndpointEntryStruct.new(2_u16, 0xA204_u64, "Hall sensor")
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_NODE_ENDPOINT_LIST, TLV::Any.from_slice([first, second].to_tlv))
    value = ChipTool::Commands::JointFabric.extract_attribute(report, 1_u16,
      Jfd::CLUSTER_ID, Jfd::ATTR_NODE_ENDPOINT_LIST)
    expected = "NodeEndpointList: 2 entries\n" +
               "  NodeID: 0xa203, EndpointID: 1, FriendlyName: Kitchen switch\n" +
               "  NodeID: 0xa204, EndpointID: 2, FriendlyName: Hall sensor"
    ChipTool::Commands::JointFabric.format_node_endpoint_list(value).should eq(expected)
  end
end
