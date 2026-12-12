require "../../src/matter/controller"
require "../../examples/support/joint_fabric_administrator_device"
require "json"
require "base64"

module SdkJfcJcmDriver
  extend self

  A_FABRIC_ID               = 0xA100_u64
  A_CONTROLLER_ID           = 0xA101_u64
  A_ANCHOR_ID               = 0xA102_u64
  B_JOINED_ID               = 0xA103_u64
  A_VENDOR_ID               = 0xFFF1_u16
  JFA_ENDPOINT              =      1_u16
  OPERATION_TIMEOUT         = 90.seconds
  SDK_PAA_CERT              = "credentials/development/paa-root-certs/Chip-Test-PAA-FFF1-Cert.der"
  SDK_CD_CERT_GLOB          = "credentials/development/cd-certs/CSA_Matter_CD_Signing_Key_*.cert.der"
  JOINED_ADMIN_FABRIC_INDEX = 2_u8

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

  def setup(state_path : String, root_path : String) : Nil
    bootstrap = Matter::Controller::JointCommissioning.bootstrap_anchor_fabric(
      A_FABRIC_ID, A_CONTROLLER_ID, A_VENDOR_ID)
    store(state_path).save(Matter::Controller::State.new(fabric: bootstrap.fabric,
      commissioner_node_id: A_CONTROLLER_ID))
    File.write(root_path, bootstrap.fabric.root_cert)
    puts "A bootstrap ready"
  end

  def verify_csr(identity_path : String, csr_path : String) : Nil
    identity = JSON.parse(File.read(identity_path))
    icac = Base64.decode(identity["icac_certificate"].as_s)
    csr = File.read(csr_path).to_slice.dup
    key = Matter::Crypto::MatterCertificate.public_key_from_tlv(icac)
    Matter::Crypto::Pkcs10.verify(csr, key)
    puts "SDK CSR signature and commissioned ICAC public key verified"
  end

  def inspect_interrupted(state_path : String) : Nil
    state_store = store(state_path)
    begin
      state = state_store.load
      fabric = state.fabric || raise Matter::ConfigurationError.new("A Anchor fabric is unavailable")
      if state.nodes_for(fabric.fabric_id, fabric.root_public_key,
           fabric.controller_node_id).has_key?(B_JOINED_ID)
        raise Matter::CommissioningError.new("Interrupted JCM recorded B as commissioned")
      end
      handoffs = state.pending_handoffs.select do |entry|
        entry.fabric_id == fabric.fabric_id &&
          entry.root_public_key == fabric.root_public_key &&
          entry.controller_node_id == fabric.controller_node_id &&
          entry.node_id == B_JOINED_ID
      end
      if handoffs.size != 1 || handoffs.first.nonce.empty?
        raise Matter::CommissioningError.new("Interrupted JCM lost its durable pending handoff")
      end

      pending_id = "pending-#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
      pending_document = state_store.backend.read(Matter::Controller::JointCommissioning::Workflow::COLLECTION, pending_id) ||
                         raise Matter::CommissioningError.new("Interrupted JCM lost its durable pending registration")
      pending = Matter::Controller::JointCommissioning::PendingRegistration.from_document(pending_document)
      if pending.fabric_id != fabric.fabric_id ||
         pending.root_public_key != fabric.root_public_key ||
         pending.controller_node_id != fabric.controller_node_id ||
         pending.node_id != B_JOINED_ID ||
         pending.handoff_nonce != handoffs.first.nonce ||
         pending.completion_acknowledged? || pending.icac.size > 0
        raise Matter::CommissioningError.new("Interrupted JCM changed its durable pending registration")
      end
    ensure
      state_store.backend.close if state_store.backend.open?
    end
    puts "PASS: interrupted SDK JFC handoff remains pending without a commissioned B node"
  end

  def inspect_finalization(state_path : String, command_path : String,
                           expected : String) : Nil
    state_store = store(state_path)
    fabric, nonce, key = begin
      state = state_store.load
      fabric = state.fabric || raise Matter::ConfigurationError.new("A Anchor fabric is unavailable")
      handoff = state.pending_handoffs.find(&.node_id.==(B_JOINED_ID)) ||
                raise Matter::CommissioningError.new("JCM pending handoff is unavailable")
      pending_key = pending_jcm_registration(state_store, fabric).joiner_icac_public_key ||
                    raise Matter::CommissioningError.new("JCM pending public key is unavailable")
      {fabric, handoff.nonce, pending_key}
    ensure
      state_store.backend.close if state_store.backend.open?
    end
    result = command(command_path, MatterJointFabricAdministrator::Device::CommandRequest.new(
      "inspect-finalization-result", B_JOINED_ID, fabric_id: fabric.fabric_id,
      root_public_key: fabric.root_public_key, nonce: nonce,
      trusted_icac_public_key_b: key, peer_admin_jfa_endpoint_id: JFA_ENDPOINT))
    case expected
    when "missing"
      unless result.status == "error" && result.certificate.nil? &&
             result.error.to_s.includes?("No acknowledged finalization result matches the request")
        raise Matter::CommissioningError.new("Anchor exposed an unacknowledged JCM result")
      end
    when "acknowledged"
      unless result.status == "ok" && result.nonce == nonce && result.certificate
        raise Matter::CommissioningError.new("Anchor lost the acknowledged JCM result")
      end
    else
      raise Matter::ConfigurationError.new("Unknown finalization expectation")
    end
    puts "PASS: Anchor finalization result is #{expected} for the pending nonce"
  end

  private def pending_jcm_registration(state_store : Matter::Controller::StateStore,
                                       fabric : Matter::Controller::FabricInfo) : Matter::Controller::JointCommissioning::PendingRegistration
    pending_id = "pending-#{fabric.fabric_id.to_s(16)}-#{fabric.root_public_key.hexstring}-#{fabric.controller_node_id.to_s(16)}"
    document = state_store.backend.read(Matter::Controller::JointCommissioning::Workflow::COLLECTION, pending_id) ||
               raise Matter::CommissioningError.new("JCM pending registration is unavailable")
    Matter::Controller::JointCommissioning::PendingRegistration.from_document(document)
  end

  private def command(path : String, request : MatterJointFabricAdministrator::Device::CommandRequest) : MatterJointFabricAdministrator::Device::CommandResult
    File.delete?(path)
    backend = Matter::Storage::YamlFile.new(path)
    backend.open
    begin
      backend.write(MatterJointFabricAdministrator::Device::COMMAND_RPC_COLLECTION,
        "request", request.to_document)
    ensure
      backend.close if backend.open?
    end
    deadline = Time.instant + OPERATION_TIMEOUT
    loop do
      result_store = Matter::Storage::YamlFile.new(path)
      result_store.open
      result = begin
        doc = result_store.read(MatterJointFabricAdministrator::Device::COMMAND_RPC_COLLECTION, "result")
        doc.try { |value| MatterJointFabricAdministrator::Device::CommandResult.from_document(value) }
      ensure
        result_store.close if result_store.open?
      end
      return result if result && result.status != "in-progress"
      raise Matter::TimeoutError.new("JFA command timed out") if Time.instant >= deadline
      sleep 100.milliseconds
    end
  end

  private def exchange(path : String, request : MatterJointFabricAdministrator::Device::AnchorExchangeRequest) : Bytes
    File.delete?(path)
    backend = Matter::Storage::YamlFile.new(path)
    backend.open
    begin
      backend.write(MatterJointFabricAdministrator::Device::JCM_RPC_COLLECTION,
        MatterJointFabricAdministrator::Device::JCM_RPC_REQUEST, request.to_document)
    ensure
      backend.close if backend.open?
    end
    deadline = Time.instant + OPERATION_TIMEOUT
    loop do
      result_store = Matter::Storage::YamlFile.new(path)
      result_store.open
      result = begin
        doc = result_store.read(MatterJointFabricAdministrator::Device::JCM_RPC_COLLECTION,
          MatterJointFabricAdministrator::Device::JCM_RPC_RESULT)
        doc.try { |value| MatterJointFabricAdministrator::Device::AnchorExchangeResult.from_document(value) }
      ensure
        result_store.close if result_store.open?
      end
      if value = result
        return value.certificate.as(Bytes) if value.status == "ok" && value.certificate
        raise Matter::CommissioningError.new("Anchor exchange failed: #{value.error}") if value.status == "error"
      end
      raise Matter::TimeoutError.new("Anchor exchange timed out") if Time.instant >= deadline
      sleep 100.milliseconds
    end
  end

  private def completed_handoff_lookup(client : Matter::Controller::Client,
                                       fabric : Matter::Controller::FabricInfo,
                                       b_peer : Socket::IPAddress,
                                       state_store : Matter::Controller::StateStore,
                                       command_path : String) : Matter::Controller::JointCommissioning::Workflow::HandoffResultLookup
    ->(nonce : String) {
      # Confirm B committed the joined fabric over fresh A-fabric CASE. The
      # cross-ICAC itself comes from A's nonce-scoped, acknowledged result
      # journal through the authenticated private Anchor host channel.
      session = Matter::Controller::Pairing::CasePairing.new.pair(client, b_peer, fabric,
        peer_node_id: B_JOINED_ID, timeout: OPERATION_TIMEOUT)
      im = Matter::Controller::ImClient.new(client, OPERATION_TIMEOUT)
      index = Matter::Controller::JointCommissioning.read_administrator_fabric_index(
        im, session, b_peer, JFA_ENDPOINT)
      unless index == JOINED_ADMIN_FABRIC_INDEX
        raise Matter::AuthenticationError.new("B has not committed the joined Administrator fabric")
      end
      report = im.read_attribute(session: session, peer: b_peer,
        endpoint_id: Matter::Node::ROOT_ENDPOINT_ID,
        cluster_id: Matter::Cluster::OperationalCredentials::CLUSTER_ID,
        attribute_id: Matter::Cluster::OperationalCredentials::ATTR_NOCS)
      data = report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
        .first.attribute_data.as(Matter::InteractionModel::AttributeDataIB).data.as(TLV::Any)
      nocs = Array(Matter::Cluster::OperationalCredentials::Tlv::NOC).from_tlv(data.to_slice)
      unless nocs.any?(&.fabric_index.==(index))
        raise Matter::AuthenticationError.new("B's joined operational credentials are unavailable over CASE")
      end
      state_store.load
      key = pending_jcm_registration(state_store, fabric).joiner_icac_public_key ||
            raise Matter::CommissioningError.new("JCM pending public key is unavailable")
      result = command(command_path, MatterJointFabricAdministrator::Device::CommandRequest.new(
        "inspect-finalization-result", B_JOINED_ID, fabric_id: fabric.fabric_id,
        root_public_key: fabric.root_public_key, nonce: nonce,
        trusted_icac_public_key_b: key, peer_admin_jfa_endpoint_id: JFA_ENDPOINT))
      if result.status == "ok" && result.nonce == nonce && result.certificate
        Matter::Controller::JointCommissioning::Workflow::HandoffResult.new(nonce,
          result.certificate.as(Bytes)).as(Matter::Controller::JointCommissioning::Workflow::HandoffResult?)
      else
        nil.as(Matter::Controller::JointCommissioning::Workflow::HandoffResult?)
      end
    }
  end

  def commission(state_path : String, a_code : String, b_code : String,
                 b_root_path : String, exchange_path : String, command_path : String,
                 result_path : String, a_port : Int32, b_port : Int32,
                 sdk_root : String? = nil) : Nil
    state_store = store(state_path)
    fabric = state_store.load.fabric.as(Matter::Controller::FabricInfo)
    bootstrap_key = fabric.intermediate_private_key ||
                    raise Matter::ConfigurationError.new("A Anchor ICAC private key is unavailable")
    bootstrap = Matter::Controller::JointCommissioning::AnchorBootstrap.new(fabric, bootstrap_key)
    a_peer = Socket::IPAddress.new("127.0.0.1", a_port)
    b_peer = Socket::IPAddress.new(ENV["MATTER_JCM_TEST_B_HOST"]? || "127.0.0.1", b_port)
    client = Matter::Controller::Client.new(counter_lease: state_store.counter_lease(A_CONTROLLER_ID))
    attestation_trust = sdk_root ? sdk_attestation_trust(sdk_root) : Matter::Controller::AttestationTrustStore.matter_test_fixture
    begin
      issuer = ->(fabric_id : UInt64, node_id : UInt64, public_key : Bytes) do
        raise Matter::ConfigurationError.new("Wrong A fabric") unless fabric_id == A_FABRIC_ID
        bootstrap.issue_anchor_administrator_noc(node_id, public_key)
      end
      unless ENV["MATTER_JCM_TEST_SKIP_ANCHOR_COMMISSION"]? == "1"
        Matter::Controller::Commissioning::Commissioner.new(state_store, client,
          timeout: OPERATION_TIMEOUT, certificate_issuer: issuer,
          attestation_verifier: Matter::Controller::DeviceAttestationVerifier.new(attestation_trust)).pairing_code(
          A_ANCHOR_ID, a_code, a_peer)
        puts "A Anchor commissioned"
      end

      trust = if url = ENV["MATTER_JCM_TEST_DCL_GATEWAY_URL"]?
                Matter::Controller::VidVerification::DclOperationalTrustAnchors.new(
                  Matter::Controller::VidVerification::HttpDclSource.new(url))
              else
                b_root = File.read(b_root_path).to_slice.dup
                Matter::Controller::VidVerification::StaticOperationalTrustAnchors.new(
                  {A_VENDOR_ID => [b_root]})
              end
      registrar = Matter::Controller::JointCommissioning::RemoteDatastoreRegistrar.new(
        state_store, client, fabric.fabric_id, fabric.root_public_key,
        fabric.controller_node_id, A_ANCHOR_ID, JFA_ENDPOINT)
      anchor_exchange = ->(selected : Matter::Controller::FabricInfo, node_id : UInt64, peer : Socket::IPAddress, endpoint : UInt16, key : Bytes, icac_id : UInt64) do
        raise Matter::AuthenticationError.new("Wrong JCM Anchor fabric") unless selected.fabric_id == A_FABRIC_ID
        exchange(exchange_path, MatterJointFabricAdministrator::Device::AnchorExchangeRequest.new(
          selected.fabric_id, selected.root_public_key, node_id,
          peer.address, peer.port, endpoint, key, icac_id))
      end
      anchor_finalize = ->(selected : Matter::Controller::FabricInfo, node_id : UInt64, peer : Socket::IPAddress, endpoint : UInt16, key : Bytes, _icac_id : UInt64, nonce : String) do
        raise Matter::AuthenticationError.new("Wrong JCM target") unless selected.fabric_id == A_FABRIC_ID && peer == b_peer
        result = command(command_path, MatterJointFabricAdministrator::Device::CommandRequest.new(
          "finalize-commissioning", node_id, fabric_id: selected.fabric_id,
          root_public_key: selected.root_public_key, nonce: nonce, jcm: true,
          trusted_icac_public_key_b: key, peer_admin_jfa_endpoint_id: endpoint,
          interrupt_after_jcm_add_icac: ENV["MATTER_JCM_TEST_INTERRUPT_AFTER_ADD_ICAC"]? == "1",
          interrupt_after_jcm_commissioning_complete: ENV["MATTER_JCM_TEST_INTERRUPT_AFTER_COMPLETE"]? == "1"))
        unless result.status == "ok" && result.nonce == nonce
          raise Matter::CommissioningError.new("Anchor completion failed: #{result.error}")
        end
        result.certificate || raise Matter::CommissioningError.new("Anchor handoff omitted cross-ICAC")
      end
      consent = ENV["MATTER_JCM_TEST_CONSENT"]? != "deny"
      resuming = ENV["MATTER_JCM_TEST_RESUME_AFTER_COMPLETE"]? == "1"
      handoff_lookup = if resuming
                         completed_handoff_lookup(client, fabric, b_peer, state_store, command_path)
                       end
      workflow = Matter::Controller::JointCommissioning::Workflow.new(
        state_store, fabric.fabric_id, fabric.root_public_key, fabric.controller_node_id,
        1_u8, JFA_ENDPOINT, "SDK-owned joining Administrator", 1_u16, 1_u16, 3_u64, trust,
        ->(_im : Matter::Controller::ImClient, _session : Matter::Session::SecureContext, _peer : Socket::IPAddress, _joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { true },
        ->(_joiner : Matter::Controller::JointCommissioning::VerifiedJoiner) { consent },
        registrar.callback, anchor_exchange, client: client, anchor_finalize: anchor_finalize,
        handoff_result: handoff_lookup,
        node_list_check: registrar.node_list_check,
        attestation_verifier: Matter::Controller::DeviceAttestationVerifier.new(attestation_trust))
      if !consent
        begin
          workflow.commission(B_JOINED_ID, b_code, b_peer, defer_completion: true)
        rescue ex : Matter::CommissioningError
          unless ex.message.to_s.includes?("Joint Commissioning consent denied")
            raise ex
          end
          if state_store.load.nodes.has_key?(B_JOINED_ID)
            raise Matter::CommissioningError.new("Denied joiner was recorded in source controller state")
          end
          puts "PASS: trusted SDK joining Administrator was rejected by explicit consent denial"
          return
        end
        raise Matter::CommissioningError.new("Joint Commissioning succeeded without consent")
      end
      if ENV["MATTER_JCM_TEST_INTERRUPT_AFTER_ADD_ICAC"]? == "1" ||
         ENV["MATTER_JCM_TEST_INTERRUPT_AFTER_COMPLETE"]? == "1"
        post_complete = ENV["MATTER_JCM_TEST_INTERRUPT_AFTER_COMPLETE"]? == "1"
        begin
          workflow.commission(B_JOINED_ID, b_code, b_peer, defer_completion: true)
        rescue ex : Matter::CommissioningError
          expected = post_complete ? "Injected lost JCM result after CommissioningComplete" : "Injected interruption after JCM AddICAC"
          unless ex.message.to_s.includes?(expected)
            raise ex
          end
          pending = workflow.hooks.pending ||
                    raise Matter::CommissioningError.new("Interrupted JCM lost its pending registration")
          if pending.completion_acknowledged? || pending.handoff_nonce.nil?
            raise Matter::CommissioningError.new("Interrupted JCM was marked complete")
          end
          inspect_interrupted(state_path)
          puts post_complete ? "PASS: SDK-backed JCM lost the result after CommissioningComplete" : "PASS: SDK-backed JCM interrupted after AddICAC and before CommissioningComplete"
          return
        end
        raise Matter::CommissioningError.new("JCM completed despite the injected interruption")
      end
      if resuming
        unless workflow.resume_pending
          raise Matter::CommissioningError.new("Completed JCM did not recover its pending handoff")
        end
      else
        workflow.commission(B_JOINED_ID, b_code, b_peer, defer_completion: true)
      end
      cross_icac = workflow.stored_icac(B_JOINED_ID).as(Bytes)
      File.write(result_path, cross_icac)
      puts "B JCM CommissioningComplete acknowledged with cross-ICAC"

      session = Matter::Controller::Pairing::CasePairing.new.pair(client, a_peer, fabric,
        peer_node_id: A_ANCHOR_ID, timeout: OPERATION_TIMEOUT)
      report = Matter::Controller::ImClient.new(client, OPERATION_TIMEOUT).read_attribute(
        session: session, peer: a_peer, endpoint_id: JFA_ENDPOINT,
        cluster_id: Matter::Cluster::JointFabricDatastore::CLUSTER_ID,
        attribute_id: Matter::Cluster::JointFabricDatastore::ATTR_ADMIN_LIST)
      data = report.attribute_reports.as(Array(Matter::InteractionModel::AttributeReportIB))
        .first.attribute_data.as(Matter::InteractionModel::AttributeDataIB).data.as(TLV::Any)
      admins = Array(Matter::Cluster::JointFabricDatastore::DatastoreAdministratorInformationEntryStruct)
        .from_tlv(data.to_slice)
      registered = admins.find(&.node_id.==(B_JOINED_ID)) ||
                   raise Matter::CommissioningError.new("A Datastore omitted B Administrator")
      unless registered.icac == cross_icac
        raise Matter::CertificateError.new("A Datastore cross-ICAC differs from completed handoff")
      end
      puts "A Datastore registered B with the completed cross-ICAC"
    ensure
      client.close
    end
  end

  def probe_dcl(b_code : String, b_port : Int32, gateway_url : String,
                dcl_state_path_or_expected : String) : Nil
    _, pin = Matter::SetupPayload.parse_manual_code(b_code)
    peer = Socket::IPAddress.new(ENV["MATTER_JCM_TEST_B_HOST"]? || "127.0.0.1", b_port)
    client = Matter::Controller::Client.new
    begin
      session = Matter::Controller::Pairing::PasePairing.new.pair(client, peer, pin,
        timeout: OPERATION_TIMEOUT)
      client.register_session(session)
      im = Matter::Controller::ImClient.new(client, OPERATION_TIMEOUT)
      index = Matter::Controller::JointCommissioning.read_administrator_fabric_index(
        im, session, peer, JFA_ENDPOINT)
      modes = if {"deny", "accept"}.includes?(dcl_state_path_or_expected)
                {"existing" => dcl_state_path_or_expected == "accept"}
              else
                {"wrong-vid" => false, "wrong-signer" => false, "removed" => false,
                 "stale" => false, "active" => true}
              end
      modes.each do |mode, expected_accept|
        unless mode == "existing"
          state = JSON.parse(File.read(dcl_state_path_or_expected))
          state.as_h["mode"] = JSON::Any.new(mode)
          next_path = "#{dcl_state_path_or_expected}.next"
          File.write(next_path, state.to_json)
          File.rename(next_path, dcl_state_path_or_expected)
        end
        trust = Matter::Controller::VidVerification::DclOperationalTrustAnchors.new(
          Matter::Controller::VidVerification::HttpDclSource.new(gateway_url))
        begin
          Matter::Controller::JointCommissioning.verify_joiner(im, session, peer, index, trust)
        rescue ex : Matter::AuthenticationError
          raise ex if expected_accept
          puts "PASS: SDK joining Administrator denied by #{mode} DCL record: #{ex.message}"
          next
        end
        raise Matter::AuthenticationError.new("Untrusted SDK joining Administrator passed #{mode} DCL validation") unless expected_accept
        puts "PASS: SDK joining Administrator and VID accepted by test DCL before Joint Commissioning"
      end
    ensure
      client.close
    end
  end
end

case ARGV.shift?
when "setup"
  SdkJfcJcmDriver.setup(ARGV[0], ARGV[1])
when "verify-csr"
  SdkJfcJcmDriver.verify_csr(ARGV[0], ARGV[1])
when "inspect-interrupted"
  SdkJfcJcmDriver.inspect_interrupted(ARGV[0])
when "inspect-finalization"
  SdkJfcJcmDriver.inspect_finalization(ARGV[0], ARGV[1], ARGV[2])
when "commission"
  SdkJfcJcmDriver.commission(ARGV[0], ARGV[1], ARGV[2], ARGV[3], ARGV[4], ARGV[5],
    ARGV[6], ARGV[7].to_i, ARGV[8].to_i, ARGV[9]?)
when "probe-dcl"
  SdkJfcJcmDriver.probe_dcl(ARGV[0], ARGV[1].to_i, ARGV[2], ARGV[3])
else
  STDERR.puts "Usage: sdk_jfc_jcm_driver {setup|verify-csr|inspect-interrupted|inspect-finalization|commission|probe-dcl} ..."
  exit 2
end
