require "../spec_helper"
require "../../src/matter/controller/joint_commissioning"
require "../support/counter_store_fixture"

private class JointTestTrust < Matter::Controller::VidVerification::OperationalTrustAnchors
  def trusted_root?(vendor_id : UInt16, root_certificate : Bytes) : Bool
    false
  end

  def verify_statement?(vendor_id : UInt16, signer_skid : Bytes, statement_tbs : Bytes,
                        signature : Bytes, vvsc : Bytes?) : Bool
    false
  end
end

private class JointRecoveryPort < Matter::Controller::JointCommissioning::RecoveryPort
  property observed : Array(Matter::Cluster::OperationalCredentials::Tlv::FabricDescriptor)

  def initialize(@observed, @on_read : Proc(Nil)? = nil)
  end

  def fabrics(fabric : Matter::Controller::FabricInfo, node_id : UInt64,
              peer : Socket::IPAddress) : Array(Matter::Cluster::OperationalCredentials::Tlv::FabricDescriptor)
    @on_read.try(&.call)
    @observed
  end
end

private class JointDescriptorIm < Matter::Controller::ImClient
  property groups : Array(Matter::Cluster::JointFabricDatastore::DatastoreGroupInformationEntryStruct)?

  def initialize(client : Matter::Controller::Client)
    super(client)
  end

  def read_attribute(session : Matter::Session::SecureContext, peer : Socket::IPAddress,
                     endpoint_id : UInt16, cluster_id : UInt32, attribute_id : UInt32,
                     fabric_filtered : Bool = true) : Matter::InteractionModel::ReportDataMessage
    value = if cluster_id == Matter::Cluster::JointFabricAdministrator::CLUSTER_ID
              2_u8.to_tlv
            elsif cluster_id == Matter::Cluster::JointFabricDatastore::CLUSTER_ID
              group = Matter::Cluster::JointFabricDatastore::DatastoreGroupInformationEntryStruct
              privilege = Matter::Cluster::JointFabricDatastore::DatastoreAccessControlEntryPrivilegeEnum::Administer
              (@groups || [group.new(1_u64, "Administrators", nil, 0xFFFF_u16, 1_u16, privilege),
                           group.new(2_u64, "Anchor", nil, 0xFFFE_u16, 1_u16, privilege)]).to_tlv
            elsif endpoint_id == 0_u16
              case attribute_id
              when Matter::Cluster::Descriptor::ATTR_PARTS_LIST
                [1_u16].to_tlv
              when Matter::Cluster::Descriptor::ATTR_DEVICE_TYPE_LIST
                [Matter::Cluster::Descriptor::DeviceTypeStruct.new(Matter::DeviceType::ROOT_NODE, 1_u16)].to_tlv
              else
                [Matter::Cluster::Descriptor::CLUSTER_ID].to_tlv
              end
            else
              case attribute_id
              when Matter::Cluster::Descriptor::ATTR_PARTS_LIST
                ([] of UInt16).to_tlv
              when Matter::Cluster::Descriptor::ATTR_DEVICE_TYPE_LIST
                [Matter::Cluster::Descriptor::DeviceTypeStruct.new(Matter::DeviceType::JOINT_FABRIC_ADMINISTRATOR, 1_u16)].to_tlv
              else
                [Matter::Cluster::Descriptor::CLUSTER_ID,
                 Matter::Cluster::JointFabricAdministrator::CLUSTER_ID].to_tlv
              end
            end
    path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint_id, cluster: cluster_id, attribute: attribute_id)
    data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: TLV::Any.from_slice(value))
    Matter::InteractionModel::ReportDataMessage.new(
      attribute_reports: [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)])
  end
end

# The official SDK locates a JFA from a wildcard AdministratorFabricIndex
# report. A participant can expose that path even when Descriptor traversal
# does not enumerate its Administrator endpoint to this fabric.
private class JointSparseDescriptorIm < JointDescriptorIm
  def initialize(client : Matter::Controller::Client, @extra_endpoint : UInt16? = nil,
                 @missing_device_type : Bool = false, @missing_server_cluster : Bool = false,
                 @wildcard_index : UInt8 = 2_u8, @concrete_indices : Array(UInt8) = [2_u8])
    super(client)
  end

  def read_attribute(session : Matter::Session::SecureContext, peer : Socket::IPAddress,
                     endpoint_id : UInt16, cluster_id : UInt32, attribute_id : UInt32,
                     fabric_filtered : Bool = true) : Matter::InteractionModel::ReportDataMessage
    if cluster_id == Matter::Cluster::JointFabricAdministrator::CLUSTER_ID
      path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint_id, cluster: cluster_id, attribute: attribute_id)
      reports = @concrete_indices.map do |index|
        data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: TLV::Any.from_slice(index.to_tlv))
        Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)
      end
      return Matter::InteractionModel::ReportDataMessage.new(attribute_reports: reports)
    end
    if endpoint_id == 1_u16 && cluster_id == Matter::Cluster::Descriptor::CLUSTER_ID
      value = if attribute_id == Matter::Cluster::Descriptor::ATTR_DEVICE_TYPE_LIST && @missing_device_type
                [Matter::Cluster::Descriptor::DeviceTypeStruct.new(Matter::DeviceType::ROOT_NODE, 1_u16)].to_tlv
              elsif attribute_id == Matter::Cluster::Descriptor::ATTR_SERVER_LIST && @missing_server_cluster
                [Matter::Cluster::Descriptor::CLUSTER_ID].to_tlv
              end
      if value
        path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint_id, cluster: cluster_id, attribute: attribute_id)
        data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: TLV::Any.from_slice(value))
        return Matter::InteractionModel::ReportDataMessage.new(
          attribute_reports: [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)])
      end
    end
    if endpoint_id == 0_u16 && cluster_id == Matter::Cluster::Descriptor::CLUSTER_ID &&
       attribute_id == Matter::Cluster::Descriptor::ATTR_PARTS_LIST
      path = Matter::InteractionModel::AttributePath.new(endpoint: 0_u16, cluster: cluster_id, attribute: attribute_id)
      data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: TLV::Any.from_slice(([] of UInt16).to_tlv))
      return Matter::InteractionModel::ReportDataMessage.new(
        attribute_reports: [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)])
    end
    super
  end

  def read(session : Matter::Session::SecureContext, peer : Socket::IPAddress,
           attribute_paths : Array(Matter::InteractionModel::AttributePath) = [] of Matter::InteractionModel::AttributePath,
           event_paths : Array(Matter::InteractionModel::EventPath) = [] of Matter::InteractionModel::EventPath,
           event_filters : Array(Matter::InteractionModel::EventFilterIB)? = nil,
           fabric_filtered : Bool = true) : Matter::InteractionModel::ReportDataMessage
    path = attribute_paths.first?
    if path && path.endpoint.nil? && path.cluster == Matter::Cluster::JointFabricAdministrator::CLUSTER_ID &&
       path.attribute == Matter::Cluster::JointFabricAdministrator::ATTR_ADMINISTRATOR_FABRIC_INDEX
      concrete = Matter::InteractionModel::AttributePath.new(endpoint: 1_u16, cluster: path.cluster, attribute: path.attribute)
      data = Matter::InteractionModel::AttributeDataIB.new(path: concrete, data: TLV::Any.from_slice(@wildcard_index.to_tlv))
      reports = [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)]
      if endpoint = @extra_endpoint
        extra_path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint, cluster: path.cluster, attribute: path.attribute)
        extra_data = Matter::InteractionModel::AttributeDataIB.new(path: extra_path, data: TLV::Any.from_slice(2_u8.to_tlv))
        reports << Matter::InteractionModel::AttributeReportIB.new(attribute_data: extra_data)
      end
      return Matter::InteractionModel::ReportDataMessage.new(
        attribute_reports: reports)
    end
    super
  end
end

# A removed Administrator can remain in Descriptor PartsList with a null
# AdministratorFabricIndex while another Administrator is still active.
private class JointStaleDescriptorIm < JointDescriptorIm
  def read_attribute(session : Matter::Session::SecureContext, peer : Socket::IPAddress,
                     endpoint_id : UInt16, cluster_id : UInt32, attribute_id : UInt32,
                     fabric_filtered : Bool = true) : Matter::InteractionModel::ReportDataMessage
    value = if cluster_id == Matter::Cluster::Descriptor::CLUSTER_ID &&
               endpoint_id == 0_u16 && attribute_id == Matter::Cluster::Descriptor::ATTR_PARTS_LIST
              [1_u16, 2_u16].to_tlv
            elsif cluster_id == Matter::Cluster::JointFabricAdministrator::CLUSTER_ID && endpoint_id == 1_u16
              nil.to_tlv
            end
    if value
      path = Matter::InteractionModel::AttributePath.new(endpoint: endpoint_id, cluster: cluster_id, attribute: attribute_id)
      data = Matter::InteractionModel::AttributeDataIB.new(path: path, data: TLV::Any.from_slice(value))
      return Matter::InteractionModel::ReportDataMessage.new(
        attribute_reports: [Matter::InteractionModel::AttributeReportIB.new(attribute_data: data)])
    end
    super
  end
end

private alias JointAsn1 = Matter::Crypto::MatterCertificate::Asn1

private def joint_root_with_extra_subject(root : Bytes, key : Matter::Crypto::Key,
                                          crypto : Matter::Crypto::CryptoBase) : Bytes
  fields = TLV::Any.from_slice(root).as_structure
  subject = fields[JointAsn1::Field::Subject.value].as_list.dup
  subject << TLV::Any.new("Extended Anchor Root", JointAsn1::Dn::CommonName.value)
  fields[JointAsn1::Field::Subject.value] = TLV::Any.new(subject, JointAsn1::Field::Subject.value)
  fields[JointAsn1::Field::Issuer.value] = TLV::Any.new(subject.dup, JointAsn1::Field::Issuer.value)
  signature = crypto.sign_ecdsa(key, JointAsn1.to_unsigned_asn1(TLV::Any.new(fields, nil)))
  fields[JointAsn1::Field::Signature.value] = TLV::Any.new(signature, JointAsn1::Field::Signature.value)
  TLV::Any.new(fields, nil).to_slice
end

describe Matter::Controller::JointCommissioning do
  crypto = Matter::Crypto::StandardCrypto.new
  root_key = crypto.create_key_pair
  joining_icac_key = crypto.create_key_pair
  fabric_id = 0x1234_u64
  root = Matter::Crypto::MatterCertificate::Builder.root(root_key, 1_u64, Bytes[0x01], crypto)

  it "cross-signs only a CSR from the authenticated joining ICAC key" do
    csr = Matter::Crypto::Pkcs10.create(joining_icac_key, crypto)
    icac = Matter::Controller::JointCommissioning.cross_sign_icac(
      root, root_key, fabric_id, joining_icac_key.public_key, csr, 2_u64, crypto
    )
    parsed = Matter::Crypto::MatterCertificate.from_slice(icac)
    parsed.subject.fabric_id.should eq(fabric_id)
    parsed.subject.icac_id.should eq(2_u64)
    parsed.ec_public_key.should eq(joining_icac_key.public_key)
    Matter::Crypto::MatterCertificate::Validation.verify_signature(icac, root_key.public_key)
    Matter::Crypto::MatterCertificate::Validation.verify_issued_by(icac, root)

    other = crypto.create_key_pair
    expect_raises(Matter::CertificateError) do
      Matter::Controller::JointCommissioning.cross_sign_icac(
        root, root_key, fabric_id, other.public_key, csr, 2_u64, crypto
      )
    end
  end

  it "cross-signs an ICAC under the complete subject DN of an external Anchor root" do
    csr = Matter::Crypto::Pkcs10.create(joining_icac_key, crypto)
    external_root = joint_root_with_extra_subject(root, root_key, crypto)
    Matter::Crypto::MatterCertificate::Validation.verify_root(external_root)
    Matter::Crypto::MatterCertificate::Validation.verify_signature(external_root, root_key.public_key)
    Matter::Crypto::MatterCertificate::Validation.verify_issued_by(external_root, external_root)

    icac = Matter::Controller::JointCommissioning.cross_sign_icac(
      external_root, root_key, fabric_id, joining_icac_key.public_key, csr, 2_u64, crypto)
    Matter::Crypto::MatterCertificate::Validation.verify_issued_by(icac, external_root)
    fields = TLV::Any.from_slice(icac).as_structure
    root_fields = TLV::Any.from_slice(external_root).as_structure
    fields[JointAsn1::Field::Issuer.value].as_list.map(&.to_slice)
      .should eq(root_fields[JointAsn1::Field::Subject.value].as_list.map(&.to_slice))
  end

  it "rejects a modified ICAC CSR signature" do
    csr = Matter::Crypto::Pkcs10.create(joining_icac_key, crypto).dup
    csr[csr.size - 1] ^= 1_u8
    expect_raises(Matter::AuthenticationError) do
      Matter::Crypto::Pkcs10.verify(csr, joining_icac_key.public_key, crypto)
    end
  end

  it "registers an Administrator once and accepts an exact retry" do
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    request = Matter::Cluster::JointFabricDatastore::AddAdminRequest.new(
      9_u64, "Joining Administrator", 0x1234_u16, Bytes[1, 2, 3]
    )
    Matter::Controller::JointCommissioning.add_admin_once(datastore, request)
    Matter::Controller::JointCommissioning.add_admin_once(datastore, request)
    datastore.admin_list.size.should eq(1)
    conflicting = Matter::Cluster::JointFabricDatastore::AddAdminRequest.new(
      9_u64, "Another Administrator", 0x1234_u16, Bytes[1, 2, 3]
    )
    expect_raises(Matter::CommissioningError) do
      Matter::Controller::JointCommissioning.add_admin_once(datastore, conflicting)
    end
  end

  it "requires a unique matching Administrator record before accepting AddAdmin" do
    joint = Matter::Controller::JointCommissioning
    entry = Matter::Cluster::JointFabricDatastore::DatastoreAdministratorInformationEntryStruct
    request = Matter::Cluster::JointFabricDatastore::AddAdminRequest.new(
      9_u64, "Joining Administrator", 0x1234_u16, Bytes[1, 2, 3])
    other = entry.new(10_u64, request.friendly_name, request.vendor_id, request.icac)
    exact = entry.new(request.node_id, request.friendly_name, request.vendor_id, request.icac)
    changed = entry.new(request.node_id, request.friendly_name, request.vendor_id, Bytes[4])
    joint.admin_registered?([other], request).should be_false
    joint.admin_registered?([other, exact], request).should be_true
    expect_raises(Matter::CommissioningError, /conflicting/) do
      joint.admin_registered?([changed], request)
    end
    [[exact, exact], [exact, changed], [changed, exact]].each do |entries|
      expect_raises(Matter::CommissioningError, /duplicate/) do
        joint.admin_registered?(entries, request)
      end
    end
  end

  it "resumes post-commissioning registration after a storage failure" do
    controller_key = crypto.create_key_pair
    fabric = Matter::Controller::FabricInfo.new(
      fabric_id: fabric_id,
      controller_node_id: 5_u64,
      ipk_value: Bytes.new(16),
      root_cert: root,
      root_public_key: root_key.public_key,
      controller_noc: Bytes.empty,
      controller_private_key: controller_key.private_key
    )
    state = Matter::Controller::State.new
    state.install_fabric(fabric)
    state.record_node(fabric_id, Matter::Controller::NodeInfo.new(9_u64), root_key.public_key, 5_u64)
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(
      fabric_id, 5_u64, root_key.public_key, 9_u64, 0x1234_u16, "Joining Administrator", Bytes[1, 2, 3]
    )
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    fail_persist = true
    saved_pending = pending.as(Matter::Controller::JointCommissioning::PendingRegistration?)
    hooks = Matter::Controller::JointCommissioning::CommissionerHooks.new(
      1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16, 2_u64,
      JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _key : Bytes, _cat : UInt32) { Bytes.empty },
      ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        Matter::Controller::JointCommissioning.add_admin_once(datastore, request); nil
      },
      ->(_node : UInt64, _icac : Bytes) {
        raise Matter::CommissioningError.new("storage unavailable") if fail_persist
        nil
      },
      ->(value : Matter::Controller::JointCommissioning::PendingRegistration?) { saved_pending = value; nil },
      pending
    )
    expect_raises(Matter::CommissioningError) { hooks.resume_pending(state) }
    datastore.admin_list.size.should eq(1)
    saved_pending.should_not be_nil
    fail_persist = false
    hooks.resume_pending(state).should be_true
    datastore.admin_list.size.should eq(1)
    saved_pending.should be_nil
    hooks.resume_pending(state).should be_false
  end

  it "discovers the Administrator endpoint and reads its existing fabric index" do
    client = Matter::Controller::Client.new
    im = JointDescriptorIm.new(client)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    endpoint = Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer)
    endpoint.should eq(1_u16)
    Matter::Controller::JointCommissioning.read_administrator_fabric_index(im, session, peer, endpoint).should eq(2_u8)
    Matter::Controller::JointCommissioning.read_joint_cat_versions(im, session, peer, endpoint).should eq({1_u16, 1_u16})
    client.close
  end

  it "requires one valid version per reserved CAT before issuing credentials" do
    client = Matter::Controller::Client.new
    im = JointDescriptorIm.new(client)
    session = Matter::Session::SecureContext.new(1_u16, 2_u16,
      Matter::Session::SessionType::Unicast, Bytes.new(16), Bytes.new(16))
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    group = Matter::Cluster::JointFabricDatastore::DatastoreGroupInformationEntryStruct
    privilege = Matter::Cluster::JointFabricDatastore::DatastoreAccessControlEntryPrivilegeEnum::Administer
    admin = group.new(1_u64, "Administrators", nil, 0xFFFF_u16, 2_u16, privilege)
    anchor = group.new(2_u64, "Anchor", nil, 0xFFFE_u16, 0xFFFE_u16, privilege)
    read = -> { Matter::Controller::JointCommissioning.read_joint_cat_versions(im, session, peer, 1_u16) }
    im.groups = [anchor, admin]
    read.call.should eq({2_u16, 0xFFFE_u16})
    [{admin, anchor}, {anchor, admin}].each do |(target, other)|
      duplicate = group.new(3_u64, "Duplicate", nil, target.group_cat, nil, privilege)
      im.groups = [target, other, duplicate]
      expect_raises(Matter::AuthenticationError) { read.call }
      [nil, 0_u16, UInt16::MAX].each do |version|
        im.groups = [other, group.new(3_u64, "Invalid", nil, target.group_cat, version, privilege)]
        expect_raises(Matter::AuthenticationError) { read.call }
      end
    end
  ensure
    client.try(&.close)
  end

  it "skips a stale Descriptor Administrator with a null fabric index" do
    client = Matter::Controller::Client.new
    im = JointStaleDescriptorIm.new(client)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer).should eq(2_u16)
    expect_raises(Matter::AuthenticationError, /AdministratorFabricIndex is invalid/) do
      Matter::Controller::JointCommissioning.read_administrator_fabric_index(im, session, peer, 1_u16)
    end
    Matter::Controller::JointCommissioning.read_administrator_fabric_index(im, session, peer, 2_u16).should eq(2_u8)
    client.close
  end

  it "uses the exact announced Anchor endpoint rather than another valid Administrator" do
    client = Matter::Controller::Client.new
    im = JointStaleDescriptorIm.new(client)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer).should eq(2_u16)
    expect_raises(Matter::AuthenticationError, /AdministratorFabricIndex is invalid/) do
      Matter::Controller::JointCommissioning.read_announced_administrator_fabric_index(im, session, peer, 1_u16)
    end
    expect_raises(Matter::AuthenticationError, /not a Joint Fabric Administrator/) do
      Matter::Controller::JointCommissioning.read_announced_administrator_fabric_index(im, session, peer, 0_u16)
    end
    Matter::Controller::JointCommissioning.read_announced_administrator_fabric_index(
      im, session, peer, 2_u16).should eq(2_u8)
    client.close
  end

  it "discovers an SDK Administrator from a wildcard JFA attribute when Descriptor traversal misses it" do
    client = Matter::Controller::Client.new
    im = JointSparseDescriptorIm.new(client)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer).should eq(1_u16)
    client.close
  end

  it "rejects reserved or inconsistent Administrator fabric indices" do
    client = Matter::Controller::Client.new
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    conflicting = JointSparseDescriptorIm.new(client, concrete_indices: [2_u8, 3_u8])
    expect_raises(Matter::ProtocolError, /multiple AdministratorFabricIndex reports/) do
      Matter::Controller::JointCommissioning.discover_administrator_endpoint(conflicting, session, peer)
    end
    reserved = JointSparseDescriptorIm.new(client, wildcard_index: 255_u8, concrete_indices: [255_u8])
    expect_raises(Matter::AuthenticationError, /AdministratorFabricIndex is invalid/) do
      Matter::Controller::JointCommissioning.read_administrator_fabric_index(reserved, session, peer, 1_u16)
    end
    [reserved, JointSparseDescriptorIm.new(client, wildcard_index: 3_u8),
     JointSparseDescriptorIm.new(client, wildcard_index: 3_u8, extra_endpoint: 1_u16)].each do |candidate|
      expect_raises(Matter::AuthenticationError, /no Joint Fabric Administrator endpoint/) do
        Matter::Controller::JointCommissioning.discover_administrator_endpoint(candidate, session, peer)
      end
    end
  ensure
    client.try(&.close)
  end

  it "rejects a wildcard Administrator endpoint without the JFA device type" do
    client = Matter::Controller::Client.new
    im = JointSparseDescriptorIm.new(client, missing_device_type: true)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    expect_raises(Matter::AuthenticationError, /no Joint Fabric Administrator endpoint/) do
      Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer)
    end
    client.close
  end

  it "rejects a wildcard Administrator endpoint without the JFA server cluster" do
    client = Matter::Controller::Client.new
    im = JointSparseDescriptorIm.new(client, missing_server_cluster: true)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    expect_raises(Matter::AuthenticationError, /no Joint Fabric Administrator endpoint/) do
      Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer)
    end
    client.close
  end

  it "rejects ambiguous wildcard Administrator endpoints" do
    client = Matter::Controller::Client.new
    im = JointSparseDescriptorIm.new(client, 2_u16)
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16)
    )
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    expect_raises(Matter::AuthenticationError, /no Joint Fabric Administrator endpoint/) do
      Matter::Controller::JointCommissioning.discover_administrator_endpoint(im, session, peer)
    end
    client.close
  end

  it "requires a stored RCAC before outbound Anchor verification" do
    key = crypto.create_key_pair
    noc = Matter::Crypto::MatterCertificate::Builder.node(
      key.public_key, fabric_id, 5_u64, root_key, 1_u64, Bytes[0x09], crypto
    )
    fabric = Matter::Fabric.new(fabric_id: fabric_id, fabric_index: 1_u8,
      node_id: 5_u64, root_public_key: root_key.public_key,
      operational_cert: noc, operational_key: key, ipk: Bytes.new(16))
    expect_raises(Matter::ConfigurationError) do
      Matter::Controller::JointCommissioning.verify_anchor_from_fabric(
        fabric, 9_u64, Socket::IPAddress.new("127.0.0.1", 5540), JointTestTrust.new
      )
    end
  end

  it "accepts only an authenticated Anchor CAT and root-issued Anchor ICAC on outbound CASE" do
    bootstrap = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      fabric_id, 9_u64, 0xFFF1_u16, crypto: crypto)
    anchor = bootstrap.fabric
    session = Matter::Session::SecureContext.new(
      session_id: 1_u16, peer_session_id: 2_u16,
      session_type: Matter::Session::SessionType::Unicast,
      encryption_key: Bytes.new(16), decryption_key: Bytes.new(16),
      case_session: true)
    session.peer_subject_ids = Matter::Crypto::MatterCertificate.subject_ids_from_tlv(anchor.controller_noc)
    session.peer_icac = anchor.intermediate_cert
    Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
      anchor.root_cert, anchor.fabric_id)

    anchor_only_key = crypto.create_key_pair
    anchor_only_noc = bootstrap.issue_noc(anchor.controller_node_id, anchor_only_key.public_key,
      [Matter::DataType::CaseAuthenticatedTag.create(
        Matter::Cluster::JointFabricDatastore::ANCHOR_CAT, 1_u16).value], crypto)
    session.peer_subject_ids = Matter::Crypto::MatterCertificate.subject_ids_from_tlv(anchor_only_noc)
    expect_raises(Matter::AuthenticationError, /Administrator CAT/) do
      Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
        anchor.root_cert, anchor.fabric_id)
    end

    session.peer_subject_ids = [anchor.controller_node_id]
    expect_raises(Matter::AuthenticationError, /Anchor CAT/) do
      Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
        anchor.root_cert, anchor.fabric_id)
    end
    session.peer_subject_ids = Matter::Crypto::MatterCertificate.subject_ids_from_tlv(anchor.controller_noc)
    session.peer_icac = nil
    expect_raises(Matter::AuthenticationError, /Anchor ICAC/) do
      Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
        anchor.root_cert, anchor.fabric_id)
    end

    ordinary_key = crypto.create_key_pair
    ordinary_icac = Matter::Crypto::MatterCertificate::Builder.intermediate(
      ordinary_key.public_key, anchor.fabric_id, 4_u64,
      anchor.certificate_authority_key, 1_u64, Bytes[0x09], crypto,
      issuer_certificate: anchor.root_cert)
    session.peer_icac = ordinary_icac
    expect_raises(Matter::AuthenticationError, /Anchor ICAC/) do
      Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
        anchor.root_cert, anchor.fabric_id)
    end

    session.peer_icac = anchor.intermediate_cert
    other_root = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      fabric_id, 10_u64, 0xFFF1_u16, crypto: crypto).fabric.root_cert
    expect_raises(Matter::AuthenticationError) do
      Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
        other_root, anchor.fabric_id)
    end

    session.peer_icac = Bytes[1, 2, 3]
    expect_raises(Matter::AuthenticationError, /Anchor ICAC/) do
      Matter::Controller::JointCommissioning.verify_anchor_case_peer!(session,
        anchor.root_cert, anchor.fabric_id)
    end
  end

  it "uses a supplied client's source port for outbound Anchor verification without closing it" do
    node_key = crypto.create_key_pair
    noc = Matter::Crypto::MatterCertificate::Builder.node(
      node_key.public_key, fabric_id, 5_u64, root_key, 1_u64, Bytes[0x10], crypto
    )
    fabric = Matter::Fabric.new(fabric_id, 1_u8, 5_u64, root_key.public_key,
      noc, node_key, Bytes.new(16), root_cert: root)
    fixture = Matter::Spec::CounterStoreFixture.new
    lease_store = fixture.store
    client = Matter::Controller::Client.new(counter_lease: lease_store.counter_lease(fabric.node_id))
    listener = UDPSocket.new(Socket::Family::INET6)
    listener.bind("::1", 0)
    listener.read_timeout = 2.seconds
    peer = Socket::IPAddress.new("::1", listener.local_address.port)
    adopted = false
    result = Channel(Exception?).new(1)
    spawn do
      Matter::Controller::JointCommissioning.verify_anchor_from_fabric(
        fabric, 9_u64, peer, JointTestTrust.new,
        timeout: 100.milliseconds, client: client,
        on_verified_session: ->(_session : Matter::Session::SecureContext) { adopted = true }
      )
      result.send(nil)
    rescue ex
      result.send(ex)
    end
    _, sender = listener.receive(Bytes.new(1280))
    sender.port.should eq(client.transport.port)
    result.receive.should be_a(Matter::TimeoutError)
    adopted.should be_false
    client.transport.as(Matter::Transport::UDPTransport).socket.closed?.should be_false
  ensure
    listener.try(&.close)
    client.try(&.close)
    fixture.try(&.close)
  end

  it "bootstraps an Anchor ICAC and Administrator identity with both CATs" do
    bootstrap = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      0x1234_u64, 5_u64, 0xFFF1_u16, crypto: crypto
    )
    fabric = bootstrap.fabric
    icac = fabric.intermediate_cert.as(Bytes)
    String.new(icac).includes?("jf-anchor-icac").should be_true
    Matter::Crypto::MatterCertificate::Validation.verify_chain(
      fabric.controller_noc, icac, fabric.root_public_key
    )
    subjects = Matter::Crypto::MatterCertificate.subject_ids_from_tlv(fabric.controller_noc)
    subjects.should contain(0xFFFF_FFFD_FFFF_0001_u64)
    subjects.should contain(0xFFFF_FFFD_FFFE_0001_u64)
    administrator_key = crypto.create_key_pair
    noc = bootstrap.issue_anchor_administrator_noc(9_u64, administrator_key.public_key, crypto: crypto)
    Matter::Crypto::MatterCertificate::Validation.verify_chain(noc, icac, fabric.root_public_key)
    Matter::Controller::JointCommissioning.require_administrator_cat!(noc, 1_u16)
    expect_raises(Matter::AuthenticationError, /current Administrator CAT/) do
      Matter::Controller::JointCommissioning.require_administrator_cat!(noc, 2_u16)
    end
  end

  it "applies Datastore CAT version bounds to local Anchor identities" do
    joint = Matter::Controller::JointCommissioning
    bootstrap = joint.bootstrap_anchor_fabric(0x1234_u64, 5_u64, 0xFFF1_u16, 0xFFFE_u16, 0xFFFE_u16, crypto: crypto)
    joint.require_administrator_cat!(bootstrap.fabric.controller_noc, 0xFFFE_u16)
    key = crypto.create_key_pair
    [{0_u16, 1_u16}, {1_u16, 0_u16}, {UInt16::MAX, 1_u16}, {1_u16, UInt16::MAX}].each do |admin, anchor|
      expect_raises(Matter::ConfigurationError, /CAT version/) do
        joint.bootstrap_anchor_fabric(0x1234_u64, 5_u64, 0xFFF1_u16, admin, anchor, crypto: crypto)
      end
      expect_raises(Matter::ConfigurationError, /CAT version/) do
        bootstrap.issue_anchor_administrator_noc(9_u64, key.public_key, admin, anchor, crypto: crypto)
      end
    end
  end

  it "accepts an explicitly provisioned IPK without retaining the caller's buffer" do
    ipk = "temporary ipk 01".to_slice.dup
    fabric = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      0x1234_u64, 5_u64, 0xFFF1_u16, crypto: crypto, ipk_value: ipk).fabric
    fabric.ipk_value.should eq(ipk)
    ipk[0] = 0_u8
    fabric.ipk_value[0].should eq('t'.ord.to_u8)
    expect_raises(Matter::ConfigurationError, /IPK must be 16 bytes/) do
      Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
        0x1234_u64, 5_u64, 0xFFF1_u16, crypto: crypto, ipk_value: Bytes[1])
    end
  end

  it "wires persistent registration and an Administrator CAT NOC through the high-level workflow" do
    joint = Matter::Controller::JointCommissioning
    bootstrap = joint.bootstrap_anchor_fabric(0x4567_u64, 5_u64, 0xFFF1_u16, crypto: crypto)
    fabric = bootstrap.fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    state.record_node(fabric.fabric_id, Matter::Controller::NodeInfo.new(9_u64),
      fabric.root_public_key, fabric.controller_node_id)
    store.save(state)
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
      fabric.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes[1, 2, 3])
    key = "#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    workflow = Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
      2_u64, JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        joint.add_admin_once(datastore, request); nil
      },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty })
    workflow.resume_pending.should be_true
    workflow.stored_icac(9_u64).should eq(Bytes[1, 2, 3])
    datastore.admin_list.size.should eq(1)
    workflow.resume_pending.should be_false
    orphan = Matter::Controller::JointCommissioning::PendingRegistration.new(
      fabric.fabric_id, fabric.controller_node_id, fabric.root_public_key,
      11_u64, 0xFFF2_u16, "Unfinished", Bytes[4, 5, 6])
    store.backend.write("joint_commissioning", "pending-#{key}", orphan.to_document)
    expect_raises(Matter::CommissioningError, /still pending/) do
      workflow.commission(12_u64, "invalid manual code")
    end
    store.backend.delete("joint_commissioning", "pending-#{key}")

    registrar_client = Matter::Controller::Client.new
    registrar = Matter::Controller::JointCommissioning::RemoteDatastoreRegistrar.new(
      store, registrar_client, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 5_u64, 1_u16)
    registrar.callback.should be_a(Proc(Matter::Cluster::JointFabricDatastore::AddAdminRequest, Nil))

    joining_key = crypto.create_key_pair
    noc = joint.issue_administrator_noc(fabric, 10_u64, joining_key.public_key, 0xFFFF_0001_u32, crypto)
    Matter::Crypto::MatterCertificate::Validation.verify_chain(noc,
      fabric.intermediate_cert.as(Bytes), fabric.root_public_key)
    Matter::Crypto::MatterCertificate.subject_ids_from_tlv(noc).should contain(0xFFFF_FFFD_FFFF_0001_u64)
    cross_signed = Matter::Crypto::MatterCertificate::Builder.intermediate(
      joining_key.public_key, fabric.fabric_id, 2_u64,
      fabric.certificate_authority_key, 1_u64, Bytes[0x0A], crypto)
    joint.validate_cross_signed_icac(cross_signed, fabric, joining_key.public_key, 2_u64)
    expect_raises(Matter::CertificateError) do
      joint.validate_cross_signed_icac(cross_signed, fabric, joining_key.public_key, 4_u64)
    end
    registrar_client.close
    workflow.close
  end

  it "regenerates colliding Joint Fabric IDs and rejects invalid or locally used IDs before PASE" do
    joint = Matter::Controller::JointCommissioning
    candidates = [9_u64, 0_u64, Matter::DataType::NodeId::JOINT_FABRIC_EXCLUSIVE_MAXIMUM, 11_u64]
    joint.allocate_node_id([9_u64], -> { candidates.shift }).should eq(11_u64)
    expect_raises(Matter::ConfigurationError, /Anchor fabric identity/) do
      joint.bootstrap_anchor_fabric(0x4570_u64,
        Matter::DataType::NodeId::JOINT_FABRIC_EXCLUSIVE_MAXIMUM, 0xFFF1_u16, crypto: crypto)
    end

    fabric = joint.bootstrap_anchor_fabric(0x4570_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    state.record_node(fabric.fabric_id, Matter::Controller::NodeInfo.new(9_u64),
      fabric.root_public_key, fabric.controller_node_id)
    store.save(state)
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    workflow = Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
      2_u64, JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        joint.add_admin_once(datastore, request); nil
      },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty })
    [0_u64, Matter::DataType::NodeId::JOINT_FABRIC_EXCLUSIVE_MAXIMUM,
     UInt64::MAX, fabric.controller_node_id, 9_u64].each do |node_id|
      expect_raises(Matter::CommissioningError, /Joint Fabric Node ID/) do
        workflow.commission(node_id, "invalid manual code")
      end
    end
    workflow.close
  end

  it "fails closed without an Anchor NodeList lookup and rejects a remote same-name collision" do
    joint = Matter::Controller::JointCommissioning
    fabric = joint.bootstrap_anchor_fabric(0x4571_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    store.update(&.install_fabric(fabric))
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    status = Matter::Cluster::JointFabricDatastore::DatastoreStatusEntryStruct.new(
      Matter::Cluster::JointFabricDatastore::DatastoreStateEnum::Pending, 0_u32, 0_u8)
    datastore.node_list = [Matter::Cluster::JointFabricDatastore::DatastoreNodeInformationEntryStruct.new(
      9_u64, "Joining Administrator", status)]
    build_workflow = ->(check : Matter::Controller::JointCommissioning::Workflow::NodeListCheck?) {
      Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
        fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
        2_u64, JointTestTrust.new,
        ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) { nil },
        ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty },
        node_list_check: check)
    }
    missing = build_workflow.call(nil)
    expect_raises(Matter::ConfigurationError, /authenticated Anchor NodeList/) do
      missing.commission(9_u64, "invalid manual code")
    end
    missing.close
    lookup = ->(selected : Matter::Controller::FabricInfo, node_id : UInt64) do
      selected.fabric_id.should eq(fabric.fabric_id)
      if datastore.node_list.any?(&.node_id.==(node_id))
        raise Matter::Controller::DatastoreNodeRegistrar::NodeIdCollision.new("Anchor NodeList already contains Node ID")
      end
      nil
    end
    collided = build_workflow.call(lookup)
    expect_raises(Matter::Controller::DatastoreNodeRegistrar::NodeIdCollision, /already contains/) do
      collided.commission(9_u64, "invalid manual code")
    end
    datastore.node_list.size.should eq(1)
    store.load.pending_datastore_nodes.should be_empty
    collided.close
  end

  it "leaves misplaced or invalid pending registrations untouched before replay" do
    fabric = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      0x4568_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    store.update(&.install_fabric(fabric))
    root = fabric.root_public_key
    key = "pending-#{fabric.fabric_id.to_s(16)}-#{root.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    client = Matter::Controller::Client.new
    [
      {0x4569_u64, 5_u64, root, 9_u64},
      {fabric.fabric_id, 6_u64, root, 9_u64},
      {fabric.fabric_id, 5_u64, Bytes[1], 9_u64},
      {fabric.fabric_id, 5_u64, root, fabric.controller_node_id},
      {fabric.fabric_id, 5_u64, root, Matter::DataType::NodeId::JOINT_FABRIC_EXCLUSIVE_MAXIMUM},
    ].each do |(id, controller, public_key, node)|
      pending = Matter::Controller::JointCommissioning::PendingRegistration.new(
        id, controller, public_key, node, 0xFFF2_u16, "Joining Administrator", Bytes[1, 2, 3],
        "127.0.0.1", 5540, true)
      store.backend.write("joint_commissioning", key, pending.to_document)
      expect_raises(Matter::StorageError, /Pending Joint Commissioning/) do
        Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
          fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
          2_u64, JointTestTrust.new,
          ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
          ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
          ->(_request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) { nil },
          ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty },
          client: client)
      end
      store.backend.read("joint_commissioning", key).should eq(pending.to_document)
      store.load.nodes_for(fabric.fabric_id, root, fabric.controller_node_id).should be_empty
    end
  ensure
    client.try(&.close)
  end

  it "preserves a replacement registration before replay and during AddAdmin" do
    joint = Matter::Controller::JointCommissioning
    fabric = joint.bootstrap_anchor_fabric(0x4568_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    store.save(state)
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
      fabric.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes[1, 2, 3],
      "127.0.0.1", 5540, true)
    key = "#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    replacement = pending
    replacement.icac = Bytes[4, 5, 6]
    registrations = 0
    workflow = Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
      2_u64, JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        registrations += 1
        store.backend.write("joint_commissioning", "pending-#{key}", replacement.to_document)
        nil
      },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty })

    store.backend.write("joint_commissioning", "pending-#{key}", replacement.to_document)
    expect_raises(Matter::CommissioningError, /pending registration changed/) { workflow.resume_pending }
    registrations.should eq(0)
    store.load.nodes.should be_empty
    store.backend.read("joint_commissioning", "pending-#{key}").should eq(replacement.to_document)

    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    expect_raises(Matter::CommissioningError, /pending registration changed/) { workflow.resume_pending }
    registrations.should eq(1)
    workflow.stored_icac(9_u64).should be_nil
    store.backend.read("joint_commissioning", "pending-#{key}").should eq(replacement.to_document)
  ensure
    workflow.try(&.close)
  end

  it "recovers an acknowledged completion when controller node storage failed" do
    joint = Matter::Controller::JointCommissioning
    fabric = joint.bootstrap_anchor_fabric(0x4568_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    store.save(state)
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
      fabric.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes[1, 2, 3],
      "127.0.0.1", 5540, true)
    key = "#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    workflow = Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
      2_u64, JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        joint.add_admin_once(datastore, request); nil
      },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty },
      node_list_check: ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64) {
        raise Matter::CommissioningError.new("Pending retry must not allocate its Node ID again")
      })

    # A retry of the same commissioned Node ID reconciles the saved result
    # and must not reopen PASE or send AddNOC again.
    workflow.commission(9_u64, "invalid manual code")
    store.load.nodes_for(fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id)[9_u64].address.should eq("127.0.0.1")
    datastore.admin_list.size.should eq(1)
    workflow.resume_pending.should be_false
  end

  it "reconciles a deferred Anchor result only with a fresh matching nonce and ICAC" do
    joint = Matter::Controller::JointCommissioning
    fabric = joint.bootstrap_anchor_fabric(0x4569_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    state.add_pending_handoff(Matter::Controller::PendingCommissioningHandoff.new(
      fabric.fabric_id, fabric.root_public_key, fabric.controller_node_id,
      9_u64, "127.0.0.1", 5540, Time.utc.to_unix + 60, "fresh-nonce"))
    store.save(state)
    joiner_key = crypto.create_key_pair
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
      fabric.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes.empty,
      "127.0.0.1", 5540, handoff_nonce: "fresh-nonce",
      joiner_icac_public_key: joiner_key.public_key)
    key = "#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    icac = Matter::Crypto::MatterCertificate::Builder.intermediate(
      joiner_key.public_key, fabric.fabric_id, 2_u64,
      fabric.certificate_authority_key, 1_u64, Bytes[0x0B], crypto)
    original = state.pending_handoffs.first
    changed = Matter::Controller::PendingCommissioningHandoff.new(
      fabric.fabric_id, fabric.root_public_key, fabric.controller_node_id,
      original.node_id, "127.0.0.2", original.port, original.expires_at_unix, original.nonce)
    replace_during_lookup = false
    result_nonce = "wrong-nonce"
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    workflow = Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
      2_u64, JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        joint.add_admin_once(datastore, request); nil
      },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty },
      handoff_result: ->(_nonce : String) {
        if replace_during_lookup
          store.update { |current| current.pending_handoffs[0] = changed }
        end
        Matter::Controller::JointCommissioning::Workflow::HandoffResult.new(result_nonce, icac).as(Matter::Controller::JointCommissioning::Workflow::HandoffResult?)
      })
    other_controller = Matter::Controller::FabricInfo.new(fabric.fabric_id, 6_u64,
      fabric.ipk_value, fabric.root_cert, fabric.root_public_key,
      fabric.controller_noc, fabric.controller_private_key)
    peer = Socket::IPAddress.new(original.address, original.port)
    wrong_peer = Socket::IPAddress.new(original.address, original.port + 1)
    [{other_controller, peer}, {fabric, wrong_peer}].each do |(identity, address)|
      expect_raises(Matter::AuthenticationError, /result identity/) do
        workflow.hooks.reconcile_handoff_result(identity, original.nonce, icac, address)
      end
      expect_raises(Matter::CommissioningError, /pending registration/) do
        workflow.hooks.after_deferred_handoff(identity, original.node_id, address)
      end
      workflow.hooks.pending_matches?(pending).should be_true
      store.backend.read("joint_commissioning", "pending-#{key}").should eq(pending.to_document)
      workflow.stored_icac(original.node_id).should be_nil
      datastore.admin_list.should be_empty
    end
    expect_raises(Matter::AuthenticationError, /nonce mismatch/) { workflow.resume_pending }
    store.load.nodes.should be_empty
    result_nonce = "fresh-nonce"
    replace_during_lookup = true
    expect_raises(Matter::AuthenticationError, /handoff peer/) { workflow.resume_pending }
    store.load.nodes.should be_empty
    store.load.pending_handoffs.first.address.should eq(changed.address)
    store.backend.read("joint_commissioning", "pending-#{key}").should eq(pending.to_document)
    datastore.admin_list.should be_empty
    replace_during_lookup = false
    store.update { |current| current.pending_handoffs[0] = original }
    workflow.resume_pending.should be_true
    store.load.pending_handoffs.should be_empty
    store.load.nodes[9_u64].address.should eq("127.0.0.1")
    datastore.admin_list.first.icac.should eq(icac)
  ensure
    workflow.try(&.close)
  end

  it "preserves a Datastore journal advance during a deferred handoff wait" do
    joint = Matter::Controller::JointCommissioning
    fabric = joint.bootstrap_anchor_fabric(0x456A_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    state.add_pending_handoff(Matter::Controller::PendingCommissioningHandoff.new(
      fabric.fabric_id, fabric.root_public_key, fabric.controller_node_id,
      9_u64, "127.0.0.1", 5540, Time.utc.to_unix + 60, "retry-race-nonce"))
    state.pending_datastore_nodes << Matter::Controller::PendingDatastoreNode.new(
      fabric.fabric_id, fabric.root_public_key.dup, fabric.controller_node_id,
      10_u64, "Lamp", Time.utc.to_unix + 60)
    store.save(state)
    joiner_key = crypto.create_key_pair
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
      fabric.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes.empty,
      "127.0.0.1", 5540, handoff_nonce: "retry-race-nonce",
      joiner_icac_public_key: joiner_key.public_key)
    key = "#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    icac = Matter::Crypto::MatterCertificate::Builder.intermediate(
      joiner_key.public_key, fabric.fabric_id, 2_u64,
      fabric.certificate_authority_key, 1_u64, Bytes[0x0B], crypto)
    entered = Channel(Nil).new
    release = Channel(Nil).new
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    workflow = Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
      fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
      2_u64, JointTestTrust.new,
      ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
      ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
        joint.add_admin_once(datastore, request); nil
      },
      ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty },
      handoff_result: ->(_nonce : String) {
        entered.send(nil)
        release.receive
        Matter::Controller::JointCommissioning::Workflow::HandoffResult.new("retry-race-nonce", icac).as(Matter::Controller::JointCommissioning::Workflow::HandoffResult?)
      })
    finished = Channel(Exception?).new
    spawn do
      workflow.resume_pending
      finished.send(nil)
    rescue ex
      finished.send(ex)
    end
    entered.receive
    store.update do |current|
      entry = current.pending_datastore_nodes.first
      entry.stage = Matter::Controller::PendingDatastoreNode::Stage::Registered
      current.pending_datastore_nodes[0] = entry
    end
    store.load.pending_datastore_nodes.first.stage.should eq(Matter::Controller::PendingDatastoreNode::Stage::Registered)
    release.send(nil)
    if error = finished.receive
      raise error
    end
    store.load.pending_datastore_nodes.first.stage.should eq(Matter::Controller::PendingDatastoreNode::Stage::Registered)
    store.load.nodes[9_u64].address.should eq("127.0.0.1")
  ensure
    workflow.try(&.close)
  end

  it "recovers an acknowledged JFA completion after the original fail-safe deadline" do
    joint = Matter::Controller::JointCommissioning
    fabric = joint.bootstrap_anchor_fabric(0x4570_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    store = Matter::Controller::StateStore.new(Matter::Storage::Memory.new)
    state = store.load
    state.install_fabric(fabric)
    state.add_pending_handoff(Matter::Controller::PendingCommissioningHandoff.new(
      fabric.fabric_id, fabric.root_public_key, fabric.controller_node_id,
      9_u64, "127.0.0.1", 5540, Time.utc.to_unix - 1, "acknowledged-nonce"))
    store.save(state)
    joiner_key = crypto.create_key_pair
    icac = Matter::Crypto::MatterCertificate::Builder.intermediate(
      joiner_key.public_key, fabric.fabric_id, 2_u64,
      fabric.certificate_authority_key, 1_u64, Bytes[0x0C], crypto)
    pending = Matter::Controller::JointCommissioning::PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
      fabric.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", icac,
      "127.0.0.1", 5540, true, "acknowledged-nonce", joiner_key.public_key)
    key = "#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    expect_raises(Matter::AuthenticationError, /deadline/) do
      state.complete_pending_handoff(fabric.fabric_id, fabric.root_public_key,
        fabric.controller_node_id, 9_u64, "acknowledged-nonce")
    end
    expect_raises(Matter::AuthenticationError, /nonce/) do
      state.recover_acknowledged_handoff(fabric.fabric_id, fabric.root_public_key,
        fabric.controller_node_id, 9_u64, "wrong-nonce")
    end
    datastore = Matter::Cluster::JointFabricDatastore.new(Matter::DataType::EndpointNumber.new(1_u16))
    client = Matter::Controller::Client.new
    build_workflow = -> {
      Matter::Controller::JointCommissioning::Workflow.new(store, fabric.fabric_id, fabric.root_public_key,
        fabric.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
        2_u64, JointTestTrust.new,
        ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) {
          joint.add_admin_once(datastore, request); nil
        },
        ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty }, client: client)
    }
    wrong_icac = Matter::Crypto::MatterCertificate::Builder.intermediate(
      crypto.create_key_pair.public_key, fabric.fabric_id, 2_u64,
      fabric.certificate_authority_key, 1_u64, Bytes[0x0D], crypto)
    direct = Matter::Controller::JointCommissioning::PendingRegistration.new(
      fabric.fabric_id, fabric.controller_node_id, fabric.root_public_key, 9_u64,
      0xFFF2_u16, "Joining Administrator", icac, joiner_icac_public_key: joiner_key.public_key)
    direct.validate_saved_icac!(fabric, 2_u64)
    direct.icac = wrong_icac
    expect_raises(Matter::CertificateError) { direct.validate_saved_icac!(fabric, 2_u64) }
    [Bytes.empty, wrong_icac].each do |certificate|
      invalid = pending
      invalid.icac = certificate
      store.backend.write("joint_commissioning", "pending-#{key}", invalid.to_document)
      expect_raises(Matter::CertificateError) { build_workflow.call }
      store.backend.read("joint_commissioning", "pending-#{key}").should eq(invalid.to_document)
      store.load.pending_handoffs.size.should eq(1)
      store.load.nodes.should be_empty
      datastore.admin_list.should be_empty
    end
    store.backend.write("joint_commissioning", "pending-#{key}", pending.to_document)
    workflow = build_workflow.call
    original = state.pending_handoffs.first
    changed = Matter::Controller::PendingCommissioningHandoff.new(
      fabric.fabric_id, fabric.root_public_key, fabric.controller_node_id,
      original.node_id, original.address, original.port + 1, original.expires_at_unix, original.nonce)
    store.update { |current| current.pending_handoffs[0] = changed }
    expect_raises(Matter::AuthenticationError, /handoff peer/) { workflow.resume_pending }
    store.load.nodes.should be_empty
    store.load.pending_handoffs.first.port.should eq(changed.port)
    datastore.admin_list.should be_empty
    store.update { |current| current.pending_handoffs[0] = original }
    workflow.resume_pending.should be_true
    store.load.pending_handoffs.should be_empty
    store.load.nodes[9_u64].address.should eq("127.0.0.1")
    datastore.admin_list.first.icac.should eq(icac)
  ensure
    client.try(&.close)
  end

  it "retries an interrupted AddICAC only after authenticated original-fabric absence proof" do
    joint = Matter::Controller::JointCommissioning
    anchor = joint.bootstrap_anchor_fabric(0x4581_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    original = joint.bootstrap_anchor_fabric(0x4582_u64, 6_u64, 0xFFF2_u16, crypto: crypto).fabric
    path = File.join(Dir.tempdir, "matter-jcm-recovery-#{Random::Secure.hex(6)}.yaml")
    backend = Matter::Storage::YamlFile.new(path)
    store = Matter::Controller::StateStore.new(backend)
    state = store.load
    state.install_fabric(anchor)
    store.save(state)
    make_pending = ->(deadline : Int64?) {
      Matter::Controller::JointCommissioning::PendingRegistration.new(anchor.fabric_id, anchor.controller_node_id,
        anchor.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes[1, 2, 3],
        "127.0.0.1", 5540, fail_safe_deadline_unix: deadline,
        fail_safe_max_seconds: 900_u16,
        original_fabric_id: original.fabric_id, original_root_public_key: original.root_public_key,
        original_node_id: 17_u64)
    }
    key = "#{anchor.fabric_id.to_s(16)}-#{anchor.root_public_key.hexstring}-#{anchor.controller_node_id.to_s(16)}"
    backend.write("joint_commissioning", "pending-#{key}", make_pending.call(Time.utc.to_unix + 60).to_document)
    backend.close

    reopened = Matter::Controller::StateStore.new(Matter::Storage::YamlFile.new(path))
    build_workflow = ->(source : Matter::Controller::StateStore) {
      Matter::Controller::JointCommissioning::Workflow.new(source, anchor.fabric_id, anchor.root_public_key,
        anchor.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
        2_u64, JointTestTrust.new,
        ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) { nil },
        ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty },
        node_list_check: ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64) { nil })
    }
    workflow = build_workflow.call(reopened)
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    descriptor = Matter::Cluster::OperationalCredentials::Tlv::FabricDescriptor
    original_entry = descriptor.new(original.root_public_key, 0xFFF2_u16,
      original.fabric_id, 17_u64, "original", 1_u8)
    anchor_entry = descriptor.new(anchor.root_public_key, 0xFFF1_u16,
      anchor.fabric_id, 9_u64, "anchor", 2_u8)
    expect_raises(Matter::CommissioningError, /still pending/) { workflow.commission(9_u64, "invalid manual code") }
    expect_raises(Matter::CommissioningError, /deadline has not passed/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry]))
    end
    workflow.close
    reopened.backend.write("joint_commissioning", "pending-#{key}", make_pending.call(nil).to_document)
    workflow = build_workflow.call(reopened)
    expect_raises(Matter::CommissioningError, /lacks a durable fail-safe deadline/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry]))
    end
    workflow.close
    original_pending = make_pending.call(Time.utc.to_unix - 1)
    reopened.backend.write("joint_commissioning", "pending-#{key}", original_pending.to_document)
    workflow = build_workflow.call(reopened)
    expect_raises(Matter::AuthenticationError, /differs/) do
      workflow.recover_abandoned_pending(original, 18_u64, peer, JointRecoveryPort.new([original_entry]))
    end
    expect_raises(Matter::AuthenticationError, /Original fabric is absent/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer,
        JointRecoveryPort.new([] of Matter::Cluster::OperationalCredentials::Tlv::FabricDescriptor))
    end
    expect_raises(Matter::CommissioningError, /still present/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry, anchor_entry]))
    end
    invalid_index = descriptor.new(original.root_public_key, 0xFFF2_u16,
      original.fabric_id, 17_u64, "original", 0_u8)
    duplicate_index = descriptor.new(anchor.root_public_key, 0xFFF1_u16,
      0xABCD_u64, 19_u64, "other", original_entry.fabric_index)
    duplicate_identity = descriptor.new(original.root_public_key, 0xFFF2_u16,
      original.fabric_id, 18_u64, "other", 2_u8)
    [[invalid_index], [original_entry, duplicate_index], [original_entry, duplicate_identity]].each do |entries|
      expect_raises(Matter::AuthenticationError, /duplicate fabric/) do
        workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new(entries))
      end
      reopened.backend.read("joint_commissioning", "pending-#{key}").should eq(original_pending.to_document)
      workflow.hooks.pending_matches?(original_pending).should be_true
    end
    replacement = make_pending.call(Time.utc.to_unix - 1)
    replacement.icac = Bytes[8, 9, 10]
    replacing_port = JointRecoveryPort.new([original_entry], -> {
      reopened.backend.write("joint_commissioning", "pending-#{key}", replacement.to_document)
      nil
    })
    expect_raises(Matter::CommissioningError, /changed during recovery/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, replacing_port)
    end
    reopened.backend.read("joint_commissioning", "pending-#{key}").should eq(replacement.to_document)
    reopened.backend.write("joint_commissioning", "pending-#{key}", original_pending.to_document)
    workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry])).should be_true
    reopened.backend.read("joint_commissioning", "pending-#{key}").should be_nil
    expect_raises(ArgumentError, /11 digits/) { workflow.commission(9_u64, "invalid manual code") }
  ensure
    workflow.try(&.close)
    File.delete(path) if path && File.exists?(path)
  end

  it "abandons an expired deferred JCM handoff only with authenticated absence proof" do
    joint = Matter::Controller::JointCommissioning
    anchor = joint.bootstrap_anchor_fabric(0x4583_u64, 5_u64, 0xFFF1_u16, crypto: crypto).fabric
    original = joint.bootstrap_anchor_fabric(0x4584_u64, 6_u64, 0xFFF2_u16, crypto: crypto).fabric
    path = File.join(Dir.tempdir, "matter-deferred-jcm-recovery-#{Random::Secure.hex(6)}.yaml")
    store = Matter::Controller::StateStore.new(Matter::Storage::YamlFile.new(path))
    nonce = "abandoned-handoff"
    state = store.load
    state.install_fabric(anchor)
    state.add_pending_handoff(Matter::Controller::PendingCommissioningHandoff.new(
      anchor.fabric_id, anchor.root_public_key, anchor.controller_node_id,
      9_u64, "127.0.0.1", 5540, Time.utc.to_unix - 1, nonce))
    store.save(state)
    key = "#{anchor.fabric_id.to_s(16)}-#{anchor.root_public_key.hexstring}-#{anchor.controller_node_id.to_s(16)}"
    make_pending = ->(deadline : Int64?) {
      Matter::Controller::JointCommissioning::PendingRegistration.new(anchor.fabric_id, anchor.controller_node_id,
        anchor.root_public_key, 9_u64, 0xFFF2_u16, "Joining Administrator", Bytes.empty,
        "127.0.0.1", 5540, handoff_nonce: nonce,
        fail_safe_deadline_unix: deadline, fail_safe_max_seconds: 900_u16,
        original_fabric_id: original.fabric_id, original_root_public_key: original.root_public_key,
        original_node_id: 17_u64)
    }
    store.backend.write("joint_commissioning", "pending-#{key}", make_pending.call(Time.utc.to_unix - 1).to_document)
    store.backend.close

    reopened = Matter::Controller::StateStore.new(Matter::Storage::YamlFile.new(path))
    build_workflow = -> {
      Matter::Controller::JointCommissioning::Workflow.new(reopened, anchor.fabric_id, anchor.root_public_key,
        anchor.controller_node_id, 1_u8, 1_u16, "Joining Administrator", 1_u16, 1_u16,
        2_u64, JointTestTrust.new,
        ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_request : Matter::Cluster::JointFabricDatastore::AddAdminRequest) { nil },
        ->(_fabric : Matter::Controller::FabricInfo, _node : UInt64, _peer : Socket::IPAddress, _endpoint : UInt16, _key : Bytes, _icac_id : UInt64) { Bytes.empty })
    }
    workflow = build_workflow.call
    peer = Socket::IPAddress.new("127.0.0.1", 5540)
    descriptor = Matter::Cluster::OperationalCredentials::Tlv::FabricDescriptor
    original_entry = descriptor.new(original.root_public_key, 0xFFF2_u16,
      original.fabric_id, 17_u64, "original", 1_u8)
    anchor_entry = descriptor.new(anchor.root_public_key, 0xFFF1_u16,
      anchor.fabric_id, 9_u64, "anchor", 2_u8)
    expect_raises(Matter::CommissioningError, /still present/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry, anchor_entry]))
    end
    reopened.load.pending_handoffs.size.should eq(1)
    expect_raises(Matter::AuthenticationError, /differs/) do
      workflow.recover_abandoned_pending(original, 18_u64, peer, JointRecoveryPort.new([original_entry]))
    end
    replacing_port = JointRecoveryPort.new([original_entry], -> {
      changed = reopened.load
      changed.pending_handoffs[0] = Matter::Controller::PendingCommissioningHandoff.new(
        anchor.fabric_id, anchor.root_public_key, anchor.controller_node_id,
        9_u64, "127.0.0.1", 5540, Time.utc.to_unix - 1, "other-handoff")
      reopened.save(changed)
      nil
    })
    expect_raises(Matter::CommissioningError, /handoff changed during recovery/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, replacing_port)
    end
    reopened.backend.read("joint_commissioning", "pending-#{key}").should_not be_nil
    restored = reopened.load
    restored.pending_handoffs[0] = Matter::Controller::PendingCommissioningHandoff.new(
      anchor.fabric_id, anchor.root_public_key, anchor.controller_node_id,
      9_u64, "127.0.0.1", 5540, Time.utc.to_unix - 1, nonce)
    reopened.save(restored)
    workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry])).should be_true
    reopened.load.pending_handoffs.should be_empty
    reopened.backend.read("joint_commissioning", "pending-#{key}").should be_nil
    workflow.close

    state = reopened.load
    state.add_pending_handoff(Matter::Controller::PendingCommissioningHandoff.new(
      anchor.fabric_id, anchor.root_public_key, anchor.controller_node_id,
      9_u64, "127.0.0.1", 5540, Time.utc.to_unix - 1, nonce))
    reopened.save(state)
    legacy = make_pending.call(nil)
    reopened.backend.write("joint_commissioning", "pending-#{key}", legacy.to_document)
    workflow = build_workflow.call
    expect_raises(Matter::CommissioningError, /lacks a durable fail-safe deadline/) do
      workflow.recover_abandoned_pending(original, 17_u64, peer, JointRecoveryPort.new([original_entry]))
    end
    reopened.load.pending_handoffs.size.should eq(1)
    reopened.backend.read("joint_commissioning", "pending-#{key}").should eq(legacy.to_document)
  ensure
    workflow.try(&.close)
    File.delete(path) if path && File.exists?(path)
  end
end
