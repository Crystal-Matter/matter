require "../spec_helper"
require "../../src/matter/controller"
require "../../examples/chip-tool/commands/jointfabric"

private alias Jfa = Matter::Cluster::JointFabricAdministrator
private alias Jfd = Matter::Cluster::JointFabricDatastore

private def joint_fabric_attribute_report(endpoint_id : UInt16, cluster_id : UInt32,
                                          attribute_id : UInt32, value : TLV::Any) : Matter::InteractionModel::ReportDataMessage
  path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint_id,
    cluster: cluster_id, attribute: attribute_id)
  data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: value)
  Matter::InteractionModel::ReportDataMessage.new(
    attribute_reports: [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)])
end

describe ChipTool::Commands::JointFabric do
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

  it "rejects an unrelated report path" do
    report = joint_fabric_attribute_report(1_u16, Jfd::CLUSTER_ID,
      Jfd::ATTR_ANCHOR_NODE_ID, TLV::Any.new(0xA101_u64, nil))
    expect_raises(Matter::ProtocolError, /missing Joint Fabric attribute/) do
      ChipTool::Commands::JointFabric.extract_attribute(report, 2_u16,
        Jfd::CLUSTER_ID, Jfd::ATTR_ANCHOR_NODE_ID)
    end
  end
end
