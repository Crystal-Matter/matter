require "../node"
require "../cluster/joint_fabric_administrator"
require "../cluster/joint_fabric_datastore"
require "../cluster/descriptor"
require "../crypto/certificate_builder"
require "../crypto/certificate_validation"
require "../crypto/pkcs10"
require "./im_client"
require "./vid_verification"
require "./commissioning/commissioner"
require "./pairing/case_pairing"
require "./joint_fabric_peer_authentication"
require "./joint_fabric_removal"

module Matter
  module Controller
    # The cryptographic ICAC exchange in Matter 1.6 Joint Commissioning.
    # The caller must first attest the joining Administrator, verify its
    # Vendor ID, and authenticate its existing ICAC public key. That key is
    # passed here instead of trusting the public key claimed in the CSR.
    module JointCommissioning
      extend self

      CERTIFICATE_SERIAL_BYTES =     8
      BOOTSTRAP_RCAC_ID        = 1_u64
      BOOTSTRAP_ICAC_ID        = 3_u64
      UNSPECIFIED_ICAC_ID      = 0_u64
      BOOTSTRAP_SERIAL_BYTES   =     8

      CAT_VERSIONS = Cluster::JointFabricDatastore::FIRST_GROUP_CAT_VERSION...Cluster::JointFabricDatastore::RESERVED_GROUP_CAT_VERSION

      def cat_subject(identity : UInt16, version : UInt16) : UInt64
        DataType::NodeId.from_case_authenticated_tag(
          DataType::CaseAuthenticatedTag.create(identity, version)).id
      end

      # Allocate against the Datastore NodeList supplied by the caller. A
      # collision requires a fresh random candidate rather than a sequential
      # fallback, which could disclose allocation order.
      def allocate_node_id(node_list_ids : Array(UInt64),
                           candidate : Proc(UInt64) = -> { DataType::NodeId.random_joint_fabric.id }) : UInt64
        loop do
          node_id = candidate.call
          return node_id if DataType::NodeId.valid_joint_fabric?(node_id) && !node_list_ids.includes?(node_id)
        end
      end

      # Persist this together with `fabric` to retain the Anchor ICAC issuer
      # across controller restarts. The root key inside FabricInfo is also used
      # for subsequent ICAC cross signing.
      struct AnchorBootstrap
        include Storage::Record

        getter fabric : FabricInfo
        getter anchor_icac_private_key : Bytes

        def initialize(@fabric, @anchor_icac_private_key)
        end

        def issue_noc(node_id : UInt64, public_key : Bytes,
                      cats : Array(UInt32) = [] of UInt32,
                      crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new) : Bytes
          icac = @fabric.intermediate_cert || raise Matter::ConfigurationError.new("Anchor ICAC is missing")
          issuer = Crypto::Key.new(Crypto::KeyType::EC, Crypto::CurveType::P256)
          issuer.public_bits = Crypto::MatterCertificate.public_key_from_tlv(icac)
          issuer.private_bits = @anchor_icac_private_key
          Crypto::MatterCertificate::Builder.node(public_key: public_key,
            fabric_id: @fabric.fabric_id, node_id: node_id,
            issuer_key: issuer, issuer_rcac_id: BOOTSTRAP_RCAC_ID,
            issuer_icac_id: BOOTSTRAP_ICAC_ID,
            issuer_certificate: icac,
            serial: crypto.random_bytes(BOOTSTRAP_SERIAL_BYTES), crypto: crypto,
            case_authenticated_tags: cats)
        end

        def issue_anchor_administrator_noc(node_id : UInt64, public_key : Bytes,
                                           administrator_cat_version : UInt16 = Cluster::JointFabricDatastore::FIRST_GROUP_CAT_VERSION,
                                           anchor_cat_version : UInt16 = Cluster::JointFabricDatastore::FIRST_GROUP_CAT_VERSION,
                                           crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new) : Bytes
          unless CAT_VERSIONS.includes?(administrator_cat_version) && CAT_VERSIONS.includes?(anchor_cat_version)
            raise Matter::ConfigurationError.new("Invalid Anchor Administrator CAT version")
          end
          issue_noc(node_id, public_key,
            [DataType::CaseAuthenticatedTag.create(Cluster::JointFabricDatastore::ADMINISTRATOR_CAT,
              administrator_cat_version).value,
             DataType::CaseAuthenticatedTag.create(Cluster::JointFabricDatastore::ANCHOR_CAT,
               anchor_cat_version).value], crypto)
        end
      end

      def bootstrap_anchor_fabric(fabric_id : UInt64, controller_node_id : UInt64,
                                  vendor_id : UInt16,
                                  administrator_cat_version : UInt16 = Cluster::JointFabricDatastore::FIRST_GROUP_CAT_VERSION,
                                  anchor_cat_version : UInt16 = Cluster::JointFabricDatastore::FIRST_GROUP_CAT_VERSION,
                                  crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
                                  ipk_value : Bytes? = nil) : AnchorBootstrap
        if fabric_id == Fabric::RESERVED_FABRIC_ID || !DataType::NodeId.valid_joint_fabric?(controller_node_id) ||
           !CAT_VERSIONS.includes?(administrator_cat_version) || !CAT_VERSIONS.includes?(anchor_cat_version)
          raise Matter::ConfigurationError.new("Invalid Anchor fabric identity or CAT version")
        end
        if ipk_value && ipk_value.size != Fabric::IPK_SIZE
          raise Matter::ConfigurationError.new("Anchor fabric IPK must be #{Fabric::IPK_SIZE} bytes")
        end
        root_key = crypto.create_key_pair
        root = Crypto::MatterCertificate::Builder.root(root_key, BOOTSTRAP_RCAC_ID,
          crypto.random_bytes(BOOTSTRAP_SERIAL_BYTES), crypto)
        icac_key = crypto.create_key_pair
        icac = Crypto::MatterCertificate::Builder.intermediate(
          icac_key.public_key, fabric_id, BOOTSTRAP_ICAC_ID, root_key,
          BOOTSTRAP_RCAC_ID, crypto.random_bytes(BOOTSTRAP_SERIAL_BYTES), crypto,
          anchor: true, issuer_certificate: root)
        controller_key = crypto.create_key_pair
        temporary = FabricInfo.new(fabric_id: fabric_id,
          controller_node_id: controller_node_id, ipk_value: ipk_value.try(&.dup) || crypto.random_bytes(Fabric::IPK_SIZE),
          root_cert: root, root_public_key: root_key.public_key,
          controller_noc: Bytes.empty, controller_private_key: controller_key.private_key,
          root_private_key: root_key.private_key, admin_vendor_id: vendor_id,
          intermediate_cert: icac, intermediate_private_key: icac_key.private_key)
        bootstrap = AnchorBootstrap.new(temporary, icac_key.private_key)
        controller_noc = bootstrap.issue_anchor_administrator_noc(controller_node_id,
          controller_key.public_key, administrator_cat_version, anchor_cat_version, crypto)
        fabric = FabricInfo.new(fabric_id: fabric_id,
          controller_node_id: controller_node_id, ipk_value: temporary.ipk_value,
          root_cert: root, root_public_key: root_key.public_key,
          controller_noc: controller_noc, controller_private_key: controller_key.private_key,
          root_private_key: root_key.private_key, admin_vendor_id: vendor_id,
          intermediate_cert: icac, intermediate_private_key: icac_key.private_key,
          ipk_epoch_keys: temporary.ipk_epoch_keys)
        AnchorBootstrap.new(fabric, icac_key.private_key)
      end

      struct PendingRegistration
        include Storage::Record

        getter fabric_id : UInt64
        getter controller_node_id : UInt64
        getter root_public_key : Bytes
        getter node_id : UInt64
        getter vendor_id : UInt16
        getter friendly_name : String
        property icac : Bytes
        property? completion_acknowledged : Bool = false
        getter peer_address : String?
        getter peer_port : Int32?
        getter handoff_nonce : String?
        getter joiner_icac_public_key : Bytes?
        getter fail_safe_deadline_unix : Int64?
        getter fail_safe_max_seconds : UInt16?
        getter original_fabric_id : UInt64?
        getter original_root_public_key : Bytes?
        getter original_node_id : UInt64?

        def initialize(@fabric_id, @controller_node_id, @root_public_key, @node_id,
                       @vendor_id, @friendly_name, @icac,
                       @peer_address : String? = nil, @peer_port : Int32? = nil,
                       @completion_acknowledged : Bool = false,
                       @handoff_nonce : String? = nil,
                       @joiner_icac_public_key : Bytes? = nil,
                       @fail_safe_deadline_unix : Int64? = nil,
                       @fail_safe_max_seconds : UInt16? = nil,
                       @original_fabric_id : UInt64? = nil,
                       @original_root_public_key : Bytes? = nil,
                       @original_node_id : UInt64? = nil)
        end

        def matches_controller?(fabric : FabricInfo) : Bool
          @fabric_id == fabric.fabric_id && @root_public_key == fabric.root_public_key &&
            @controller_node_id == fabric.controller_node_id
        end

        def matches_peer?(peer : Socket::IPAddress) : Bool
          @peer_address == OperationalPeerResolver.address_hint(peer) && @peer_port == peer.port
        end

        def validate_saved_icac!(fabric : FabricInfo, icac_id : UInt64) : Nil
          # Deferred registration is saved before the Anchor returns the ICAC.
          return if @icac.empty? && @handoff_nonce && !completion_acknowledged?
          raise Matter::CertificateError.new("Joint Commissioning registration lacks an ICAC") if @icac.empty?
          if key = @joiner_icac_public_key
            JointCommissioning.validate_cross_signed_icac(@icac, fabric, key, icac_id)
          elsif @handoff_nonce
            # Older direct registrations did not store the joiner key.
            raise Matter::CertificateError.new("Deferred registration lacks authenticated ICAC key")
          end
        end

        def add_admin_request : Cluster::JointFabricDatastore::AddAdminRequest
          Cluster::JointFabricDatastore::AddAdminRequest.new(@node_id, @friendly_name, @vendor_id, @icac)
        end
      end

      # A recovery port must authenticate CASE to the original, independently
      # commissioned fabric and read the device's unfiltered Fabrics list.
      abstract class RecoveryPort
        abstract def fabrics(fabric : FabricInfo, node_id : UInt64,
                             peer : Socket::IPAddress) : Array(Cluster::OperationalCredentials::Tlv::FabricDescriptor)
      end

      class NetworkRecoveryPort < RecoveryPort
        def initialize(@client : Client, @crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
                       @timeout : Time::Span = 15.seconds)
        end

        def fabrics(fabric : FabricInfo, node_id : UInt64,
                    peer : Socket::IPAddress) : Array(Cluster::OperationalCredentials::Tlv::FabricDescriptor)
          session = Pairing::CasePairing.new(@crypto).pair(@client, peer, fabric,
            peer_node_id: node_id, timeout: @timeout)
          report = ImClient.new(@client, @timeout).read_attribute(session, peer, Node::ROOT_ENDPOINT_ID,
            Cluster::OperationalCredentials::CLUSTER_ID,
            Cluster::OperationalCredentials::ATTR_FABRICS, fabric_filtered: false)
          data = report.attribute_reports.try(&.find(&.attribute_data)).try(&.attribute_data).try(&.data) ||
                 raise Matter::ProtocolError.new("OperationalCredentials Fabrics read omitted data")
          Array(Cluster::OperationalCredentials::Tlv::FabricDescriptor).from_tlv(data.to_slice)
        end
      end

      # The application owns the attestation policy, user consent, certificate
      # issuer and persistent Datastore. These callbacks keep those decisions
      # outside the network transcript while making their ordering mandatory.
      # `register_admin` must be idempotent: `resume_pending` invokes it again
      # after an interrupted post-commissioning write. `add_admin_once` provides
      # that behavior for a local Datastore; network adapters must compare the
      # existing record before treating a duplicate as success.
      class CommissionerHooks < Commissioning::Commissioner::Hooks
        alias NocIssuer = Proc(FabricInfo, UInt64, Bytes, UInt32, Bytes)
        alias JoinerDecision = Proc(VerifiedJoiner, Bool)
        alias AttestJoiner = Proc(ImClient, Session::SecureContext, Socket::IPAddress, VerifiedJoiner, Bool)
        alias RegisterAdmin = Proc(Cluster::JointFabricDatastore::AddAdminRequest, Nil)
        alias PersistICAC = Proc(UInt64, Bytes, Nil)
        alias SavePending = Proc(PendingRegistration?, Nil)
        alias AnchorExchange = Proc(FabricInfo, UInt64, Socket::IPAddress, UInt16, Bytes, UInt64, Bytes)
        alias AnchorFinalize = Proc(FabricInfo, UInt64, Socket::IPAddress, UInt16, Bytes, UInt64, String, Bytes)

        @verified_joiner : VerifiedJoiner?
        @pending_node_id : UInt64?
        @pending : PendingRegistration?
        @fail_safe_deadline_unix : Int64?
        @fail_safe_max_seconds : UInt16?

        getter pending : PendingRegistration?

        def initialize(
          @administrator_fabric_index : UInt8,
          @administrator_endpoint : UInt16,
          @administrator_name : String,
          @administrator_cat_version : UInt16,
          @anchor_cat_version : UInt16,
          @icac_id : UInt64,
          @trust : VidVerification::OperationalTrustAnchors,
          @attest : AttestJoiner,
          @consent : JoinerDecision,
          @issue_noc : NocIssuer,
          @register_admin : RegisterAdmin,
          @persist_icac : PersistICAC,
          @save_pending : SavePending,
          initial_pending : PendingRegistration? = nil,
          @crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
          @anchor_exchange : AnchorExchange? = nil,
          @anchor_finalize : AnchorFinalize? = nil,
        )
          @pending = initial_pending
          if !(Fabric::MIN_FABRIC_INDEX <= @administrator_fabric_index <= Fabric::MAX_FABRIC_INDEX) || @icac_id == UNSPECIFIED_ICAC_ID ||
             !CAT_VERSIONS.includes?(@administrator_cat_version) || !CAT_VERSIONS.includes?(@anchor_cat_version)
            raise Matter::ConfigurationError.new("Invalid Joint Commissioning fabric index, CAT version or ICAC ID")
          end
        end

        def supports_deferred_handoff? : Bool
          !@anchor_finalize.nil?
        end

        def record_fail_safe_deadline? : Bool
          true
        end

        def fail_safe_deadline_observed(deadline_unix : Int64, max_seconds : UInt16) : Nil
          @fail_safe_deadline_unix = deadline_unix
          @fail_safe_max_seconds = max_seconds
        end

        def finalize_deferred_handoff(fabric : FabricInfo, node_id : UInt64,
                                      im : ImClient, pase_session : Session::SecureContext,
                                      peer : Socket::IPAddress,
                                      handoff : PendingCommissioningHandoff) : Nil
          joiner = @verified_joiner
          unless joiner && @pending_node_id == node_id &&
                 handoff.fabric_id == fabric.fabric_id && handoff.root_public_key == fabric.root_public_key &&
                 handoff.node_id == node_id
            raise Matter::CommissioningError.new("Joint Commissioning deferred handoff identity is missing")
          end
          finalize = @anchor_finalize || raise Matter::ConfigurationError.new("Anchor finalizer is unavailable")
          pending = PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
            fabric.root_public_key, node_id, joiner.fabric.descriptor.vendor_id,
            @administrator_name, Bytes.empty, OperationalPeerResolver.address_hint(peer), peer.port,
            handoff_nonce: handoff.nonce,
            joiner_icac_public_key: joiner.icac_public_key,
            fail_safe_deadline_unix: @fail_safe_deadline_unix,
            fail_safe_max_seconds: @fail_safe_max_seconds,
            original_fabric_id: joiner.fabric.descriptor.fabric_id,
            original_root_public_key: joiner.fabric.descriptor.root_public_key,
            original_node_id: joiner.fabric.descriptor.node_id)
          @save_pending.call(pending)
          @pending = pending
          icac = finalize.call(fabric, node_id, peer, @administrator_endpoint,
            joiner.icac_public_key, @icac_id, handoff.nonce)
          JointCommissioning.validate_cross_signed_icac(icac, fabric, joiner.icac_public_key, @icac_id)
          pending.icac = icac
          @save_pending.call(pending)
          @pending = pending
        end

        def reconcile_handoff_result(fabric : FabricInfo, nonce : String, icac : Bytes,
                                     peer : Socket::IPAddress) : Nil
          pending = @pending || raise Matter::CommissioningError.new("No deferred Joint Commissioning registration")
          key = pending.joiner_icac_public_key ||
                raise Matter::CommissioningError.new("Deferred registration lacks authenticated ICAC key")
          unless pending.handoff_nonce == nonce && pending.matches_controller?(fabric) && pending.matches_peer?(peer)
            raise Matter::AuthenticationError.new("Deferred Joint Commissioning result identity differs")
          end
          JointCommissioning.validate_cross_signed_icac(icac, fabric, key, @icac_id)
          pending.icac = icac
          @save_pending.call(pending)
          @pending = pending
          complete_acknowledged(fabric, pending.node_id, peer)
        end

        def after_deferred_handoff(fabric : FabricInfo, node_id : UInt64,
                                   peer : Socket::IPAddress) : Nil
          complete_pending(fabric, node_id, peer)
          @verified_joiner = nil
          @pending_node_id = nil
        end

        def prepare_credentials(
          fabric : FabricInfo,
          node_id : UInt64,
          csr_public_key : Bytes,
          im : ImClient,
          pase_session : Session::SecureContext,
          peer : Socket::IPAddress,
        ) : Commissioning::Commissioner::OperationalCredentials
          endpoint = JointCommissioning.discover_administrator_endpoint(im, pase_session, peer)
          unless endpoint == @administrator_endpoint
            raise Matter::AuthenticationError.new("Joining Administrator endpoint differs from Descriptor")
          end
          fabric_index = JointCommissioning.read_administrator_fabric_index(im, pase_session, peer, endpoint)
          unless fabric_index == @administrator_fabric_index
            raise Matter::AuthenticationError.new("Joining Administrator fabric index differs from advertised selection")
          end
          joiner = JointCommissioning.verify_joiner(im, pase_session, peer,
            fabric_index, @trust, @crypto)
          raise Matter::AuthenticationError.new("Joining Administrator attestation failed") unless @attest.call(im, pase_session, peer, joiner)
          raise Matter::CommissioningError.new("Joint Commissioning consent denied") unless @consent.call(joiner)
          admin_version, anchor_version = JointCommissioning.read_joint_cat_versions(im,
            pase_session, peer, endpoint)
          unless admin_version == @administrator_cat_version && anchor_version == @anchor_cat_version
            raise Matter::AuthenticationError.new("Joining Datastore CAT versions differ from selected Joint Fabric versions")
          end
          JointCommissioning.require_administrator_cat!(joiner.fabric.noc.noc, admin_version)
          anchor_subject = JointCommissioning.cat_subject(
            Cluster::JointFabricDatastore::ANCHOR_CAT, @anchor_cat_version)
          unless Crypto::MatterCertificate.subject_ids_from_tlv(fabric.controller_noc).includes?(anchor_subject)
            raise Matter::ConfigurationError.new("Controller NOC lacks the Anchor CAT needed for the ICAC exchange")
          end

          admin_cat = DataType::CaseAuthenticatedTag.create(
            Cluster::JointFabricDatastore::ADMINISTRATOR_CAT, @administrator_cat_version).value
          noc = @issue_noc.call(fabric, node_id, csr_public_key, admin_cat)
          admin_subject = JointCommissioning.cat_subject(
            Cluster::JointFabricDatastore::ADMINISTRATOR_CAT, @administrator_cat_version)
          unless Crypto::MatterCertificate.subject_ids_from_tlv(noc).includes?(admin_subject)
            raise Matter::CertificateError.new("Issued Administrator NOC lacks assigned Administrator CAT")
          end
          @verified_joiner = joiner
          @pending_node_id = node_id
          Commissioning::Commissioner::OperationalCredentials.new(noc, fabric.intermediate_cert,
            fabric.ipk_value, anchor_subject, fabric.admin_vendor_id)
        end

        def before_complete(
          fabric : FabricInfo,
          node_id : UInt64,
          im : ImClient,
          case_session : Session::SecureContext,
          peer : Socket::IPAddress,
        ) : Nil
          joiner = @verified_joiner
          unless joiner && @pending_node_id == node_id
            raise Matter::CommissioningError.new("Joint Commissioning verified joiner state is missing")
          end
          icac = if exchange = @anchor_exchange
                   exchange.call(fabric, node_id, peer, @administrator_endpoint,
                     joiner.icac_public_key, @icac_id)
                 else
                   response = im.invoke(session: case_session, peer: peer,
                     endpoint_id: @administrator_endpoint,
                     cluster_id: Cluster::JointFabricAdministrator::CLUSTER_ID,
                     command_id: Cluster::JointFabricAdministrator::CMD_ANNOUNCE_JOINT_FABRIC_ADMINISTRATOR,
                     fields: Cluster::JointFabricAdministrator::AnnounceJointFabricAdministratorRequest.new(@administrator_endpoint).to_slice)
                   JointCommissioning.assert_status_success(response)
                   JointCommissioning.exchange_icac(im, case_session, peer,
                     @administrator_endpoint, fabric.root_cert, fabric.certificate_authority_key,
                     fabric.fabric_id, joiner.icac_public_key, @icac_id, @crypto)
                 end
          JointCommissioning.validate_cross_signed_icac(icac, fabric, joiner.icac_public_key, @icac_id)
          pending = PendingRegistration.new(fabric.fabric_id, fabric.controller_node_id,
            fabric.root_public_key, node_id, joiner.fabric.descriptor.vendor_id,
            @administrator_name, icac, OperationalPeerResolver.address_hint(peer), peer.port,
            joiner_icac_public_key: joiner.icac_public_key,
            fail_safe_deadline_unix: @fail_safe_deadline_unix,
            fail_safe_max_seconds: @fail_safe_max_seconds,
            original_fabric_id: joiner.fabric.descriptor.fabric_id,
            original_root_public_key: joiner.fabric.descriptor.root_public_key,
            original_node_id: joiner.fabric.descriptor.node_id)
          @save_pending.call(pending)
          @pending = pending
        end

        def after_complete(
          fabric : FabricInfo,
          node_id : UInt64,
          im : ImClient,
          case_session : Session::SecureContext,
          peer : Socket::IPAddress,
        ) : Nil
          unless @verified_joiner && @pending_node_id == node_id
            raise Matter::CommissioningError.new("Completed Joint Commissioning lacks cross-signed ICAC")
          end
          complete_pending(fabric, node_id, peer)
          @verified_joiner = nil
          @pending_node_id = nil
        end

        def complete_acknowledged(fabric : FabricInfo, node_id : UInt64,
                                  peer : Socket::IPAddress) : Nil
          pending = @pending
          unless pending && pending.node_id == node_id && pending.matches_controller?(fabric) &&
                 pending.matches_peer?(peer) && pending.icac.size > 0
            raise Matter::CommissioningError.new("Joint Commissioning completion does not match pending registration")
          end
          pending.completion_acknowledged = true
          @save_pending.call(pending)
          @pending = pending
        end

        # Retry a post-CommissioningComplete Datastore or storage failure after
        # restart. The controller's saved node proves CommissioningComplete was
        # acknowledged; an uncommissioned pending attempt is left untouched.
        def resume_pending(state : State) : Bool
          pending = @pending
          return false unless pending
          fabric = state.fabric_for(pending.fabric_id, pending.root_public_key,
            pending.controller_node_id)
          return false unless pending.completion_acknowledged? ||
                              state.nodes_for(fabric.fabric_id, fabric.root_public_key,
                                fabric.controller_node_id).has_key?(pending.node_id)
          complete_pending(fabric, pending.node_id)
          true
        end

        def pending_matches?(pending : PendingRegistration) : Bool
          current = @pending
          !!(current && !current.completion_acknowledged? &&
            current.to_document == pending.to_document)
        end

        def abandon_pending(pending : PendingRegistration) : Nil
          unless pending_matches?(pending)
            raise Matter::CommissioningError.new("Joint Commissioning pending registration changed during recovery")
          end
          @pending = nil
        end

        private def complete_pending(fabric : FabricInfo, node_id : UInt64, peer : Socket::IPAddress? = nil) : Nil
          pending = @pending
          unless pending && pending.node_id == node_id && pending.matches_controller?(fabric) &&
                 (peer.nil? || pending.matches_peer?(peer))
            raise Matter::CommissioningError.new("Joint Commissioning pending registration does not match controller or peer")
          end
          raise Matter::CertificateError.new("Joint Commissioning registration lacks an ICAC") if pending.icac.empty?
          @register_admin.call(pending.add_admin_request)
          @persist_icac.call(node_id, pending.icac)
          @save_pending.call(nil)
          @pending = nil
        end
      end

      # A controller-facing Joint Commissioning entry point. The selected
      # Anchor fabric and its ICAC signing key must already be installed in
      # StateStore. Trust, attestation, consent and Datastore registration are
      # mandatory application policies; no implicit approval is provided.
      class Workflow
        COLLECTION                       = "joint_commissioning"
        DEFAULT_FAIL_SAFE_EXPIRY_SECONDS = 900_u16
        record HandoffResult, nonce : String, certificate : Bytes
        alias HandoffResultLookup = Proc(String, HandoffResult?)
        alias NodeListCheck = Proc(FabricInfo, UInt64, Nil)

        getter hooks : CommissionerHooks

        def initialize(
          @store : StateStore,
          @fabric_id : UInt64,
          @root_public_key : Bytes,
          @controller_node_id : UInt64,
          administrator_fabric_index : UInt8,
          administrator_endpoint : UInt16,
          @administrator_name : String,
          administrator_cat_version : UInt16,
          anchor_cat_version : UInt16,
          icac_id : UInt64,
          trust : VidVerification::OperationalTrustAnchors,
          attest : CommissionerHooks::AttestJoiner,
          consent : CommissionerHooks::JoinerDecision,
          register_admin : CommissionerHooks::RegisterAdmin,
          anchor_exchange : CommissionerHooks::AnchorExchange,
          @client : Client = Client.new,
          @crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
          anchor_finalize : CommissionerHooks::AnchorFinalize? = nil,
          @handoff_result : HandoffResultLookup? = nil,
          @attestation_verifier : DeviceAttestationVerifier? = nil,
          @datastore_registrar : DatastoreNodeRegistrar? = nil,
          @node_list_check : NodeListCheck? = nil,
          @fail_safe_expiry_seconds : UInt16 = DEFAULT_FAIL_SAFE_EXPIRY_SECONDS,
        )
          fabric = @store.load.fabric_for(@fabric_id, @root_public_key, @controller_node_id)
          validate_anchor_fabric(fabric, anchor_cat_version)
          initial_pending = load_pending
          initial_pending.try(&.validate_saved_icac!(fabric, icac_id))
          @hooks = CommissionerHooks.new(
            administrator_fabric_index, administrator_endpoint, @administrator_name,
            administrator_cat_version, anchor_cat_version, icac_id, trust,
            attest, consent,
            ->(identity : FabricInfo, node_id : UInt64, public_key : Bytes, cat : UInt32) {
              JointCommissioning.issue_administrator_noc(identity, node_id, public_key, cat, @crypto)
            },
            register_admin,
            ->(node_id : UInt64, icac : Bytes) { save_icac(node_id, icac) },
            ->(pending : PendingRegistration?) { save_pending(pending) },
            initial_pending, @crypto, anchor_exchange, anchor_finalize
          )
          @retry_owned = false
          if registrar = @datastore_registrar
            registrar.start_retrying
            @retry_owned = true
          end
        end

        def commission(node_id : UInt64, manual_code : String,
                       peer : Socket::IPAddress? = nil,
                       defer_completion : Bool = false) : Nil
          unless DataType::NodeId.valid_joint_fabric?(node_id)
            raise Matter::CommissioningError.new("Invalid Joint Fabric Node ID")
          end
          state = @store.load
          if node_id == @controller_node_id ||
             (state.nodes_for(@fabric_id, @root_public_key, @controller_node_id).has_key?(node_id) &&
             @hooks.pending.try(&.node_id) != node_id)
            raise Matter::CommissioningError.new("Joint Fabric Node ID is already in use")
          end
          recovering_node_id = @hooks.pending.try(&.node_id)
          recovered = resume_pending
          return if recovered && recovering_node_id == node_id
          if load_pending
            raise Matter::CommissioningError.new("A Joint Commissioning registration is still pending")
          end
          if @store.load.pending_handoffs.any? do |handoff|
               handoff.fabric_id == @fabric_id && handoff.root_public_key == @root_public_key &&
               handoff.controller_node_id == @controller_node_id
             end
            raise Matter::CommissioningError.new("A Joint Commissioning Anchor handoff needs reconciliation")
          end
          unless @datastore_registrar
            check = @node_list_check ||
                    raise Matter::ConfigurationError.new("Joint Commissioning requires an authenticated Anchor NodeList check")
            fabric = state.fabric_for(@fabric_id, @root_public_key, @controller_node_id)
            check.call(fabric, node_id)
          end
          commissioner = Commissioning::Commissioner.new(@store, @client,
            crypto: @crypto, hooks: @hooks, fail_safe_expiry_seconds: @fail_safe_expiry_seconds,
            attestation_verifier: @attestation_verifier,
            datastore_registrar: @datastore_registrar, start_datastore_retry: false)
          commissioner.pairing_code(node_id, manual_code, peer,
            fabric_id: @fabric_id, root_public_key: @root_public_key,
            controller_node_id: @controller_node_id,
            defer_completion: defer_completion,
            friendly_name: @datastore_registrar ? @administrator_name : nil)
        end

        # Replays a registration only after the Commissioner saved the new
        # node, which proves CommissioningComplete was acknowledged.
        def resume_pending : Bool
          state = @store.load
          if pending = @hooks.pending
            require_current_pending!
            fabric = state.fabric_for(pending.fabric_id, pending.root_public_key, pending.controller_node_id)
            if nonce = pending.handoff_nonce
              if !pending.completion_acknowledged?
                handoff = matching_handoff(state, pending)
                return false unless handoff
                result = @handoff_result.try(&.call(nonce))
                return false unless result
                unless result.nonce == nonce
                  raise Matter::AuthenticationError.new("Deferred Joint Commissioning result nonce mismatch")
                end
                # The result lookup can block while another workflow replaces the handoff.
                unless matching_handoff(@store.load, pending).try(&.to_document) == handoff.to_document
                  raise Matter::AuthenticationError.new("Deferred Joint Commissioning handoff changed during lookup")
                end
                address = pending.peer_address || raise Matter::CommissioningError.new("Deferred registration has no peer address")
                port = pending.peer_port || raise Matter::CommissioningError.new("Deferred registration has no peer port")
                @hooks.reconcile_handoff_result(fabric, nonce, result.certificate,
                  Socket::IPAddress.new(address, port))
                pending = @hooks.pending.as(PendingRegistration)
              end
            end
            unless state.nodes_for(fabric.fabric_id, fabric.root_public_key,
                     fabric.controller_node_id).has_key?(pending.node_id)
              return false unless pending.completion_acknowledged?
              state = @store.update do |current|
                unless current.nodes_for(fabric.fabric_id, fabric.root_public_key,
                         fabric.controller_node_id).has_key?(pending.node_id)
                  if nonce = pending.handoff_nonce
                    unless matching_handoff(current, pending)
                      raise Matter::AuthenticationError.new("Acknowledged Joint Commissioning handoff is missing")
                    end
                    current.recover_acknowledged_handoff(fabric.fabric_id, fabric.root_public_key,
                      fabric.controller_node_id, pending.node_id, nonce)
                  else
                    address = pending.peer_address || raise Matter::CommissioningError.new("Acknowledged registration has no peer address")
                    port = pending.peer_port || raise Matter::CommissioningError.new("Acknowledged registration has no peer port")
                    current.record_node(fabric.fabric_id, NodeInfo.new(node_id: pending.node_id,
                      address: address, port: port), fabric.root_public_key, fabric.controller_node_id)
                  end
                end
                current
              end
            end
          end
          recovered = @hooks.resume_pending(state)
          if registrar = @datastore_registrar
            fabric = state.fabric_for(@fabric_id, @root_public_key, @controller_node_id)
            registrar.resume(fabric)
          end
          recovered
        end

        # Explicitly recover an unacknowledged AddICAC or deferred handoff after its cumulative
        # fail-safe deadline. CASE to the joiner's original fabric supplies
        # on-device proof that the original identity remains and the Anchor
        # fabric was not committed. A legacy pending record without a durable
        # deadline or original identity is deliberately left pending.
        def recover_abandoned_pending(original_fabric : FabricInfo,
                                      original_node_id : UInt64,
                                      peer : Socket::IPAddress,
                                      port : RecoveryPort? = nil) : Bool
          # A stale deferred result deadline makes ordinary reconciliation
          # fail. Explicit abandonment instead requires the stronger device
          # rollback proof below; acknowledged completion still resumes.
          before = @hooks.pending
          if before.nil? || before.handoff_nonce.nil? || before.completion_acknowledged?
            return false if resume_pending
          end
          pending = @hooks.pending || return false
          state = @store.load
          fabric = state.fabric_for(pending.fabric_id, pending.root_public_key, pending.controller_node_id)
          if pending.completion_acknowledged? ||
             state.nodes_for(fabric.fabric_id, fabric.root_public_key,
               fabric.controller_node_id).has_key?(pending.node_id)
            raise Matter::CommissioningError.new("Completed Joint Commissioning cannot be abandoned")
          end
          deadline = pending.fail_safe_deadline_unix ||
                     raise Matter::CommissioningError.new("Pending registration lacks a durable fail-safe deadline")
          unless pending.fail_safe_max_seconds.try(&.> 0_u16) && Time.utc.to_unix > deadline
            raise Matter::CommissioningError.new("Joint Commissioning fail-safe deadline has not passed")
          end
          unless pending.original_fabric_id == original_fabric.fabric_id &&
                 pending.original_root_public_key == original_fabric.root_public_key &&
                 pending.original_node_id == original_node_id && pending.matches_peer?(peer)
            raise Matter::AuthenticationError.new("Original fabric or peer differs from pending Joint Commissioning identity")
          end
          handoff = pending.handoff_nonce.try do |nonce|
            state.pending_handoffs.find do |entry|
              entry.fabric_id == pending.fabric_id && entry.root_public_key == pending.root_public_key &&
                entry.controller_node_id == pending.controller_node_id && entry.node_id == pending.node_id &&
                entry.nonce == nonce && entry.address == pending.peer_address && entry.port == pending.peer_port
            end
          end
          if pending.handoff_nonce
            raise Matter::CommissioningError.new("Deferred handoff changed during recovery") unless handoff
            if Time.utc.to_unix <= handoff.expires_at_unix
              raise Matter::CommissioningError.new("Deferred handoff deadline has not passed")
            end
          end
          reader = port || NetworkRecoveryPort.new(@client, @crypto)
          entries = reader.fabrics(original_fabric, original_node_id, peer)
          unless entries.any? do |entry|
                   entry.fabric_id == original_fabric.fabric_id &&
                   entry.root_public_key == original_fabric.root_public_key &&
                   entry.node_id == original_node_id
                 end
            raise Matter::AuthenticationError.new("Original fabric is absent from authenticated device Fabrics")
          end
          JointFabricRemoval.validate_fabric_list!(entries)
          if entries.any? do |entry|
               entry.fabric_id == pending.fabric_id &&
               entry.root_public_key == pending.root_public_key
             end
            raise Matter::CommissioningError.new("Joint Fabric is still present on the device")
          end
          # A second workflow can update the durable record while the CASE
          # read is in flight. Compare the complete record under the backend
          # transaction, then clear memory only after deletion commits.
          backend = opened_backend
          backend.transaction do
            unless @hooks.pending_matches?(pending)
              raise Matter::CommissioningError.new("Joint Commissioning pending registration changed during recovery")
            end
            claim_pending!(backend)
            latest = @store.load
            if latest.nodes_for(fabric.fabric_id, fabric.root_public_key,
                 fabric.controller_node_id).has_key?(pending.node_id)
              raise Matter::CommissioningError.new("Completed Joint Commissioning cannot be abandoned")
            end
            if handoff
              latest.abandon_pending_handoff(handoff)
              @store.save(latest)
            end
            backend.delete(COLLECTION, pending_document_id)
          end
          @hooks.abandon_pending(pending)
          true
        end

        def stored_icac(node_id : UInt64) : Bytes?
          backend = opened_backend
          document = backend.read(COLLECTION, icac_document_id(node_id))
          document.try { |value| value["certificate"]?.as?(Bytes) }
        end

        def close : Nil
          if @retry_owned
            @datastore_registrar.try(&.stop_retrying)
            @retry_owned = false
          end
          @client.close
        end

        private def matching_handoff(state : State, pending : PendingRegistration) : PendingCommissioningHandoff?
          handoff = state.pending_handoffs.find do |entry|
            entry.fabric_id == pending.fabric_id && entry.root_public_key == pending.root_public_key &&
              entry.controller_node_id == pending.controller_node_id && entry.node_id == pending.node_id
          end
          return unless handoff
          unless handoff.nonce == pending.handoff_nonce && handoff.address == pending.peer_address &&
                 handoff.port == pending.peer_port
            raise Matter::AuthenticationError.new("Deferred Joint Commissioning handoff peer or nonce mismatch")
          end
          if !pending.completion_acknowledged? && Time.utc.to_unix > handoff.expires_at_unix
            raise Matter::AuthenticationError.new("Deferred Joint Commissioning result deadline expired")
          end
          handoff
        end

        private def validate_anchor_fabric(fabric : FabricInfo, anchor_cat_version : UInt16) : Nil
          icac = fabric.intermediate_cert || raise Matter::ConfigurationError.new("Anchor fabric has no ICAC")
          unless Crypto::MatterCertificate.anchor_icac?(icac)
            raise Matter::ConfigurationError.new("Selected fabric ICAC is not an Anchor ICAC")
          end
          fabric.intermediate_authority_key
          fabric.certificate_authority_key
          anchor_subject = JointCommissioning.cat_subject(
            Cluster::JointFabricDatastore::ANCHOR_CAT, anchor_cat_version)
          unless Crypto::MatterCertificate.subject_ids_from_tlv(fabric.controller_noc).includes?(anchor_subject)
            raise Matter::ConfigurationError.new("Selected controller NOC lacks the required Anchor CAT")
          end
        end

        private def load_pending(document : Storage::Document? = opened_backend.read(COLLECTION, pending_document_id)) : PendingRegistration?
          return unless document
          pending = PendingRegistration.from_document(document)
          unless pending.fabric_id == @fabric_id && pending.root_public_key == @root_public_key &&
                 pending.controller_node_id == @controller_node_id
            raise Matter::StorageError.new("Pending Joint Commissioning registration does not match the selected Anchor identity")
          end
          unless DataType::NodeId.valid_joint_fabric?(pending.node_id) && pending.node_id != @controller_node_id
            raise Matter::StorageError.new("Pending Joint Commissioning registration has an invalid joining Node ID")
          end
          pending
        end

        # Hooks publish their new snapshot only after the persistence callback
        # succeeds. Compare against the previous snapshot, including the ICAC
        # and acknowledgement, even when the joining Node ID is unchanged.
        private def require_current_pending! : Storage::Document?
          document = opened_backend.read(COLLECTION, pending_document_id)
          unless load_pending(document).try(&.to_document) == @hooks.pending.try(&.to_document)
            raise Matter::CommissioningError.new("Joint Commissioning pending registration changed during recovery")
          end
          document
        end

        # A conditional update of the existing document also locks its SQL row
        # until the enclosing transaction commits the ICAC write or deletion.
        private def claim_pending!(backend : Storage::Backend, replacement : Storage::Document? = nil) : Nil
          current = require_current_pending!
          value = replacement || current
          unless value && backend.compare_and_swap(COLLECTION, pending_document_id, current, value)
            raise Matter::CommissioningError.new("Joint Commissioning pending registration changed during update")
          end
        end

        private def save_pending(pending : PendingRegistration?) : Nil
          backend = opened_backend
          backend.transaction do
            claim_pending!(backend, pending.try(&.to_document))
            backend.delete(COLLECTION, pending_document_id) unless pending
          end
        end

        private def save_icac(node_id : UInt64, icac : Bytes) : Nil
          backend = opened_backend
          backend.transaction do
            claim_pending!(backend)
            backend.write(COLLECTION, icac_document_id(node_id),
              Storage::Document{"certificate" => icac})
          end
        end

        private def opened_backend : Storage::Backend
          backend = @store.backend
          backend.open unless backend.open?
          backend
        end

        private def pending_document_id : String
          "pending-#{fabric_key}"
        end

        private def icac_document_id(node_id : UInt64) : String
          "icac-#{fabric_key}-#{node_id.to_s(16)}"
        end

        private def fabric_key : String
          "#{@fabric_id.to_s(16)}-#{@root_public_key.hexstring}-#{@controller_node_id.to_s(16)}"
        end
      end

      # Idempotent network AddAdmin adapter for a Datastore on an already
      # commissioned Anchor Administrator. It reads first because a retry
      # after a crash may find that the previous AddAdmin succeeded.
      class RemoteDatastoreRegistrar
        def initialize(@store : StateStore, @client : Client,
                       @fabric_id : UInt64, @root_public_key : Bytes,
                       @controller_node_id : UInt64,
                       @anchor_node_id : UInt64, @datastore_endpoint : UInt16,
                       @timeout : Time::Span = 15.seconds,
                       @crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new)
        end

        def callback : CommissionerHooks::RegisterAdmin
          ->(request : Cluster::JointFabricDatastore::AddAdminRequest) { register(request) }
        end

        def node_list_check : Workflow::NodeListCheck
          ->(fabric : FabricInfo, node_id : UInt64) { assert_node_id_available(fabric, node_id) }
        end

        # A CASE-authenticated read is required even if the caller already
        # checked its local StateStore. FriendlyName cannot prove ownership of
        # a NodeList entry allocated by a different Administrator.
        def assert_node_id_available(selected : FabricInfo, node_id : UInt64) : Nil
          unless selected.fabric_id == @fabric_id &&
                 selected.root_public_key == @root_public_key &&
                 selected.controller_node_id == @controller_node_id
            raise Matter::AuthenticationError.new("NodeList check selected another Anchor fabric")
          end
          DatastoreNodeRegistrar::NetworkDelivery.new(@store, @client, @anchor_node_id,
            @datastore_endpoint, @timeout, @crypto).assert_node_id_available(selected, node_id)
        end

        def register(request : Cluster::JointFabricDatastore::AddAdminRequest) : Nil
          state = @store.load
          fabric = state.fabric_for(@fabric_id, @root_public_key, @controller_node_id)
          node = state.nodes_for(@fabric_id, @root_public_key, @controller_node_id)[@anchor_node_id]? ||
                 raise Matter::ConfigurationError.new("Anchor Administrator is absent from controller state")
          address = node.address || raise Matter::ConfigurationError.new("Anchor Administrator address is missing")
          peer = Socket::IPAddress.new(address, node.port)
          session = Pairing::CasePairing.new(@crypto).pair(@client, peer, fabric,
            peer_node_id: @anchor_node_id, timeout: @timeout)
          JointFabricPeerAuthentication.verify_anchor!(session,
            fabric.root_cert, fabric.fabric_id)
          im = ImClient.new(@client, @timeout)
          return if JointCommissioning.admin_registered?(read_admins(im, session, peer), request)

          response = im.invoke(session: session, peer: peer,
            endpoint_id: @datastore_endpoint,
            cluster_id: Cluster::JointFabricDatastore::CLUSTER_ID,
            command_id: Cluster::JointFabricDatastore::CMD_ADD_ADMIN,
            fields: request.to_slice)
          JointCommissioning.assert_status_success(response)
          unless JointCommissioning.admin_registered?(read_admins(im, session, peer), request)
            raise Matter::CommissioningError.new("Datastore AddAdmin succeeded but AdminList omitted the Administrator")
          end
        end

        private def read_admins(im : ImClient, session : Session::SecureContext,
                                peer : Socket::IPAddress) : Array(Cluster::JointFabricDatastore::DatastoreAdministratorInformationEntryStruct)
          report = im.read_attribute(session: session, peer: peer,
            endpoint_id: @datastore_endpoint,
            cluster_id: Cluster::JointFabricDatastore::CLUSTER_ID,
            attribute_id: Cluster::JointFabricDatastore::ATTR_ADMIN_LIST)
          data = report.attribute_reports.try(&.find(&.attribute_data)).try(&.attribute_data).try(&.data)
          raise Matter::ProtocolError.new("Datastore AdminList read omitted data") unless data
          Array(Cluster::JointFabricDatastore::DatastoreAdministratorInformationEntryStruct).from_tlv(data.to_slice)
        end
      end

      def issue_administrator_noc(fabric : FabricInfo, node_id : UInt64,
                                  public_key : Bytes, administrator_cat : UInt32,
                                  crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new) : Bytes
        icac = fabric.intermediate_cert || raise Matter::ConfigurationError.new("Anchor fabric has no ICAC")
        issuer_id = Crypto::MatterCertificate.from_slice(icac).subject.icac_id ||
                    raise Matter::CertificateError.new("Anchor ICAC has no ICAC ID")
        root_id = Crypto::MatterCertificate.from_slice(fabric.root_cert).subject.rcac_id ||
                  raise Matter::CertificateError.new("Anchor root has no RCAC ID")
        Crypto::MatterCertificate::Builder.node(public_key: public_key,
          fabric_id: fabric.fabric_id, node_id: node_id,
          issuer_key: fabric.intermediate_authority_key,
          issuer_rcac_id: root_id, issuer_icac_id: issuer_id,
          issuer_certificate: icac,
          serial: crypto.random_bytes(CERTIFICATE_SERIAL_BYTES), crypto: crypto,
          case_authenticated_tags: [administrator_cat])
      end

      struct VerifiedJoiner
        getter fabric : VidVerification::VerifiedFabric
        getter icac_public_key : Bytes

        def initialize(@fabric, @icac_public_key)
        end
      end

      # This is the mandatory trust gate before issuing a NOC to a joining
      # Administrator. It proves the existing fabric's Vendor ID and ICAC key.
      def verify_joiner(
        im : ImClient,
        pase_session : Session::SecureContext,
        peer : Socket::IPAddress,
        administrator_fabric_index : UInt8,
        trust : VidVerification::OperationalTrustAnchors,
        crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
      ) : VerifiedJoiner
        fabric = VidVerification.verify(im, pase_session, peer, administrator_fabric_index, trust, crypto)
        subjects = Crypto::MatterCertificate.subject_ids_from_tlv(fabric.noc.noc)
        unless subjects.any? do |subject|
                 cat = DataType::NodeId.case_authenticated_tag_from_subject?(subject)
                 cat && cat.identity_value == Cluster::JointFabricDatastore::ADMINISTRATOR_CAT
               end
          raise Matter::AuthenticationError.new("Joining Administrator NOC lacks Administrator CAT")
        end
        icac = fabric.noc.icac || raise Matter::AuthenticationError.new("Joining Administrator has no ICAC")
        VerifiedJoiner.new(fabric, Crypto::MatterCertificate.public_key_from_tlv(icac))
      end

      # A joining node must be an Administrator on its existing fabric at the
      # Datastore's current CAT version. A stale version has been revoked even
      # though it still has the reserved Administrator CAT identifier.
      def require_administrator_cat!(noc : Bytes, version : UInt16) : Nil
        unless CAT_VERSIONS.includes?(version)
          raise Matter::AuthenticationError.new("Joining Administrator NOC lacks the current Administrator CAT")
        end
        subject = cat_subject(Cluster::JointFabricDatastore::ADMINISTRATOR_CAT, version)
        unless Crypto::MatterCertificate.subject_ids_from_tlv(noc).includes?(subject)
          raise Matter::AuthenticationError.new("Joining Administrator NOC lacks the current Administrator CAT")
        end
      end

      def discover_administrator_endpoint(im : ImClient, session : Session::SecureContext,
                                          peer : Socket::IPAddress) : UInt16
        queue = [Node::ROOT_ENDPOINT_ID]
        seen = Set(UInt16).new
        until queue.empty?
          endpoint = queue.shift
          next unless seen.add?(endpoint)
          types = read_descriptor_list(Cluster::Descriptor::DeviceTypeStruct, im, session, peer,
            endpoint, Cluster::Descriptor::ATTR_DEVICE_TYPE_LIST)
          servers = read_descriptor_list(UInt32, im, session, peer,
            endpoint, Cluster::Descriptor::ATTR_SERVER_LIST)
          if types.any?(&.device_type.==(DeviceType::JOINT_FABRIC_ADMINISTRATOR)) &&
             servers.includes?(Cluster::JointFabricAdministrator::CLUSTER_ID)
            return endpoint if optional_administrator_fabric_index(im, session, peer, endpoint)
          end
          queue.concat(read_descriptor_list(UInt16, im, session, peer,
            endpoint, Cluster::Descriptor::ATTR_PARTS_LIST))
        end

        # Some Administrators expose the JFA attribute in a wildcard read even
        # when their Descriptor PartsList does not enumerate the endpoint to
        # this fabric. The official SDK uses that attribute path to locate the
        # service. Require one concrete, non-null endpoint with the mandatory
        # JFA Descriptor composition and re-read its AdministratorFabricIndex.
        path = InteractionModel::AttributePath.new(
          cluster: Cluster::JointFabricAdministrator::CLUSTER_ID,
          attribute: Cluster::JointFabricAdministrator::ATTR_ADMINISTRATOR_FABRIC_INDEX)
        report = im.read(session: session, peer: peer, attribute_paths: [path], fabric_filtered: false)
        candidates = (report.attribute_reports || [] of InteractionModel::AttributeReportIB).compact_map do |entry|
          data = entry.attribute_data
          next unless data && data.path.cluster == path.cluster && data.path.attribute == path.attribute
          next if data.data.header.element_type.null?
          endpoint = data.path.endpoint
          next unless endpoint
          index = UInt8.from_tlv(data.data.to_slice)
          {endpoint, index} if Fabric::MIN_FABRIC_INDEX <= index <= Fabric::MAX_FABRIC_INDEX
        end
        candidates.uniq!
        if candidates.size == 1
          endpoint, expected_index = candidates.first
          types = read_descriptor_list(Cluster::Descriptor::DeviceTypeStruct, im, session, peer,
            endpoint, Cluster::Descriptor::ATTR_DEVICE_TYPE_LIST)
          servers = read_descriptor_list(UInt32, im, session, peer,
            endpoint, Cluster::Descriptor::ATTR_SERVER_LIST)
          if types.any?(&.device_type.==(DeviceType::JOINT_FABRIC_ADMINISTRATOR)) &&
             servers.includes?(Cluster::JointFabricAdministrator::CLUSTER_ID)
            return endpoint if optional_administrator_fabric_index(im, session, peer, endpoint) == expected_index
          end
        end
        raise Matter::AuthenticationError.new("Joining node has no Joint Fabric Administrator endpoint")
      end

      def read_administrator_fabric_index(im : ImClient, session : Session::SecureContext,
                                          peer : Socket::IPAddress, endpoint : UInt16) : UInt8
        optional_administrator_fabric_index(im, session, peer, endpoint) ||
          raise Matter::AuthenticationError.new("AdministratorFabricIndex is invalid")
      end

      private def optional_administrator_fabric_index(im : ImClient, session : Session::SecureContext,
                                                      peer : Socket::IPAddress, endpoint : UInt16) : UInt8?
        report = im.read_attribute(session: session, peer: peer, endpoint_id: endpoint,
          cluster_id: Cluster::JointFabricAdministrator::CLUSTER_ID,
          attribute_id: Cluster::JointFabricAdministrator::ATTR_ADMINISTRATOR_FABRIC_INDEX,
          fabric_filtered: false)
        reports = report.attribute_reports
        if reports && reports.size > 1
          raise Matter::ProtocolError.new("Received multiple AdministratorFabricIndex reports for one endpoint")
        end
        data = reports.try(&.first?).try(&.attribute_data).try(&.data)
        raise Matter::ProtocolError.new("AdministratorFabricIndex read omitted data") unless data
        return if data.header.element_type.null?
        index = UInt8.from_tlv(data.to_slice)
        index if Fabric::MIN_FABRIC_INDEX <= index <= Fabric::MAX_FABRIC_INDEX
      end

      # The joining ecosystem's Datastore declares the versions to use for
      # both reserved Joint Fabric CATs in AddNOC (Core §12.2.5 step 5).
      def read_joint_cat_versions(im : ImClient, session : Session::SecureContext,
                                  peer : Socket::IPAddress, endpoint : UInt16) : {UInt16, UInt16}
        report = im.read_attribute(session: session, peer: peer, endpoint_id: endpoint,
          cluster_id: Cluster::JointFabricDatastore::CLUSTER_ID,
          attribute_id: Cluster::JointFabricDatastore::ATTR_GROUP_LIST,
          fabric_filtered: false)
        data = report.attribute_reports.try(&.find(&.attribute_data)).try(&.attribute_data).try(&.data)
        raise Matter::ProtocolError.new("Joint Fabric Datastore GroupList read omitted data") unless data
        groups = Array(Cluster::JointFabricDatastore::DatastoreGroupInformationEntryStruct).from_tlv(data.to_slice)
        {joint_cat_version(groups, Cluster::JointFabricDatastore::ADMINISTRATOR_CAT),
         joint_cat_version(groups, Cluster::JointFabricDatastore::ANCHOR_CAT)}
      end

      private def joint_cat_version(groups : Array(Cluster::JointFabricDatastore::DatastoreGroupInformationEntryStruct),
                                    cat : UInt16) : UInt16
        matches = groups.select(&.group_cat.==(cat))
        unless matches.size == 1
          raise Matter::AuthenticationError.new("Joining Datastore lacks a unique Joint Fabric CAT entry")
        end
        version = matches.first.group_cat_version
        unless version && CAT_VERSIONS.includes?(version)
          raise Matter::AuthenticationError.new("Joining Datastore has an invalid Joint Fabric CAT version")
        end
        version
      end

      # The joining Administrator performs this independently against the
      # Anchor, using its CASE session on the just-added fabric. The verified
      # original fabric must be the one used by that CASE session.
      def verify_anchor_initiator(im : ImClient, session : Session::SecureContext,
                                  peer : Socket::IPAddress, accessing_root_public_key : Bytes,
                                  accessing_fabric_id : UInt64,
                                  trust : VidVerification::OperationalTrustAnchors,
                                  crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
                                  administrator_endpoint : UInt16? = nil) : VidVerification::VerifiedFabric
        fabric_index = if endpoint = administrator_endpoint
                         read_announced_administrator_fabric_index(im, session, peer, endpoint)
                       else
                         endpoint = discover_administrator_endpoint(im, session, peer)
                         read_administrator_fabric_index(im, session, peer, endpoint)
                       end
        verified = VidVerification.verify(im, session, peer, fabric_index, trust, crypto)
        unless verified.descriptor.root_public_key == accessing_root_public_key &&
               verified.descriptor.fabric_id == accessing_fabric_id
          raise Matter::AuthenticationError.new("Verified Anchor fabric differs from accessing CASE fabric")
        end
        verified
      end

      # JCM step 6 binds the joining Administrator's trust check to the exact
      # endpoint in AnnounceJointFabricAdministrator, not to another JFA
      # endpoint that happens to be discoverable on the same Anchor node.
      def read_announced_administrator_fabric_index(im : ImClient, session : Session::SecureContext,
                                                    peer : Socket::IPAddress, endpoint : UInt16) : UInt8
        types = read_descriptor_list(Cluster::Descriptor::DeviceTypeStruct, im, session, peer,
          endpoint, Cluster::Descriptor::ATTR_DEVICE_TYPE_LIST)
        servers = read_descriptor_list(UInt32, im, session, peer,
          endpoint, Cluster::Descriptor::ATTR_SERVER_LIST)
        unless types.any?(&.device_type.==(DeviceType::JOINT_FABRIC_ADMINISTRATOR)) &&
               servers.includes?(Cluster::JointFabricAdministrator::CLUSTER_ID)
          raise Matter::AuthenticationError.new("Announced endpoint is not a Joint Fabric Administrator")
        end
        read_administrator_fabric_index(im, session, peer, endpoint)
      end

      # CASE pairing verifies the peer NOC through the presented ICAC and
      # records its authenticated CAT subjects and ICAC on the session. Check
      # both Administrator and Anchor roles, then that this issuer is the
      # fabric's root-signed Anchor ICAC before any
      # Joint Fabric Interaction Model request uses the session.
      def verify_anchor_case_peer!(session : Session::SecureContext,
                                   root_certificate : Bytes, fabric_id : UInt64) : Nil
        JointFabricPeerAuthentication.verify_anchor!(session, root_certificate, fabric_id)
      end

      # Joining Administrator adapter. It opens a fresh outbound CASE session
      # using the NOC just installed on the Anchor fabric, then verifies the
      # Anchor Administrator's original fabric Vendor ID and fabric binding.
      def verify_anchor_from_fabric(fabric : Fabric, peer_node_id : UInt64,
                                    peer : Socket::IPAddress,
                                    trust : VidVerification::OperationalTrustAnchors,
                                    timeout : Time::Span = 10.seconds,
                                    crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
                                    client : Client? = nil,
                                    on_verified_session : Proc(Session::SecureContext, Nil)? = nil,
                                    administrator_endpoint : UInt16? = nil) : VidVerification::VerifiedFabric
        root = fabric.root_cert || raise Matter::ConfigurationError.new("Joining fabric has no RCAC")
        identity = FabricInfo.new(fabric_id: fabric.fabric_id,
          controller_node_id: fabric.node_id,
          ipk_value: fabric.ipk,
          root_cert: root,
          root_public_key: fabric.root_public_key,
          controller_noc: fabric.operational_cert,
          controller_private_key: fabric.operational_private_key,
          admin_vendor_id: fabric.vendor_id,
          intermediate_cert: fabric.intermediate_cert,
          ipk_epoch_keys: fabric.ipk_epoch_keys)
        owns_client = client.nil?
        client ||= Client.new(crypto: crypto)
        begin
          session = Pairing::CasePairing.new(crypto).pair(client, peer, identity,
            peer_node_id: peer_node_id, timeout: timeout)
          verify_anchor_case_peer!(session, root, fabric.fabric_id)
          verified = verify_anchor_initiator(ImClient.new(client, timeout), session, peer,
            fabric.root_public_key, fabric.fabric_id, trust, crypto, administrator_endpoint)
          # Retain this CASE session only after the Anchor's operational VID and
          # original-fabric binding have both been verified. A peer may reuse
          # the newest CASE session for its following JCM command.
          if on_verified_session
            session.fabric_index = fabric.fabric_index
            on_verified_session.call(session)
          end
          verified
        ensure
          client.close if owns_client
        end
      end

      private def read_descriptor_list(type : T.class, im : ImClient, session : Session::SecureContext,
                                       peer : Socket::IPAddress, endpoint : UInt16,
                                       attribute_id : UInt32) : Array(T) forall T
        report = im.read_attribute(session: session, peer: peer, endpoint_id: endpoint,
          cluster_id: Cluster::Descriptor::CLUSTER_ID, attribute_id: attribute_id,
          fabric_filtered: false)
        data = report.attribute_reports.try(&.find(&.attribute_data)).try(&.attribute_data).try(&.data)
        raise Matter::ProtocolError.new("Descriptor read omitted attribute #{attribute_id}") unless data
        Array(T).from_tlv(data.to_slice)
      end

      def admin_registered?(admins : Array(Cluster::JointFabricDatastore::DatastoreAdministratorInformationEntryStruct),
                            request : Cluster::JointFabricDatastore::AddAdminRequest) : Bool
        matches = admins.select(&.node_id.==(request.node_id))
        return false if matches.empty?
        if matches.size > 1
          raise Matter::CommissioningError.new("Datastore has duplicate Administrator records for this Node ID")
        end
        existing = matches.first
        unless existing.friendly_name == request.friendly_name &&
               existing.vendor_id == request.vendor_id && existing.icac == request.icac
          raise Matter::CommissioningError.new("Datastore has a conflicting Administrator record")
        end
        true
      end

      # Local Datastore adapter for the resumable completion callback. A retry
      # may find the record already committed if the process stopped between
      # AddAdmin and clearing PendingRegistration.
      def add_admin_once(datastore : Cluster::JointFabricDatastore,
                         request : Cluster::JointFabricDatastore::AddAdminRequest) : Nil
        return if admin_registered?(datastore.admin_list, request)
        outcome = datastore.add_admin(request)
        raise Matter::CommissioningError.new("Datastore AddAdmin failed (#{outcome})") unless outcome.success?
      end

      def cross_sign_icac(
        anchor_root_certificate : Bytes,
        anchor_root_key : Crypto::Key,
        anchor_fabric_id : UInt64,
        joining_icac_public_key : Bytes,
        csr : Bytes,
        icac_id : UInt64,
        crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
      ) : Bytes
        root = Crypto::MatterCertificate.from_slice(anchor_root_certificate)
        unless root.ec_public_key == anchor_root_key.public_key && root.subject.rcac_id &&
               Crypto::MatterCertificate::Validation.certificate_authority?(anchor_root_certificate)
          raise Matter::CertificateError.new("Anchor root signing key and certificate do not match")
        end
        Crypto::MatterCertificate::Validation.verify_signature(anchor_root_certificate, root.ec_public_key)
        Crypto::Pkcs10.verify(csr, joining_icac_public_key, crypto)
        rcac_id = root.subject.rcac_id || raise Matter::CertificateError.new("Anchor root has no RCAC ID")

        icac = Crypto::MatterCertificate::Builder.intermediate(
          public_key: joining_icac_public_key,
          fabric_id: anchor_fabric_id,
          icac_id: icac_id,
          issuer_key: anchor_root_key,
          issuer_rcac_id: rcac_id,
          serial: crypto.random_bytes(CERTIFICATE_SERIAL_BYTES),
          crypto: crypto,
          issuer_certificate: anchor_root_certificate
        )
        Crypto::MatterCertificate::Validation.verify_signature(icac, root.ec_public_key)
        icac
      end

      # Execute the CASE-protected request/response pair after the joining
      # Administrator has received its NOC on the Anchor fabric.
      def exchange_icac(
        im : ImClient,
        session : Session::SecureContext,
        peer : Socket::IPAddress,
        administrator_endpoint : UInt16,
        anchor_root_certificate : Bytes,
        anchor_root_key : Crypto::Key,
        anchor_fabric_id : UInt64,
        verified_joiner : VerifiedJoiner,
        icac_id : UInt64,
        crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
      ) : Bytes
        exchange_icac(im, session, peer, administrator_endpoint, anchor_root_certificate,
          anchor_root_key, anchor_fabric_id, verified_joiner.icac_public_key, icac_id, crypto)
      end

      def exchange_icac(
        im : ImClient,
        session : Session::SecureContext,
        peer : Socket::IPAddress,
        administrator_endpoint : UInt16,
        anchor_root_certificate : Bytes,
        anchor_root_key : Crypto::Key,
        anchor_fabric_id : UInt64,
        icac_public_key : Bytes,
        icac_id : UInt64,
        crypto : Crypto::CryptoBase = Crypto::StandardCrypto.new,
      ) : Bytes
        response = im.invoke(
          session: session,
          peer: peer,
          endpoint_id: administrator_endpoint,
          cluster_id: Cluster::JointFabricAdministrator::CLUSTER_ID,
          command_id: Cluster::JointFabricAdministrator::CMD_ICACCSR_REQUEST
        )
        csr_response = Cluster::JointFabricAdministrator::ICACCSRResponse.from_slice(
          command_fields(response, Cluster::JointFabricAdministrator::CMD_ICACCSR_REQUEST_RESPONSE)
        )
        unless csr_response.status_code.ok? && (csr = csr_response.icaccsr)
          raise Matter::CommissioningError.new("Joining Administrator refused ICAC CSR")
        end

        icac = cross_sign_icac(anchor_root_certificate, anchor_root_key, anchor_fabric_id,
          icac_public_key, csr, icac_id, crypto)
        add_response = im.invoke(
          session: session,
          peer: peer,
          endpoint_id: administrator_endpoint,
          cluster_id: Cluster::JointFabricAdministrator::CLUSTER_ID,
          command_id: Cluster::JointFabricAdministrator::CMD_ADD_ICAC,
          fields: Cluster::JointFabricAdministrator::AddICACRequest.new(icac).to_slice
        )
        add_entry = ImClient.single_invoke_response!(add_response, "AddICAC")
        if status = add_entry.command_status
          if status.command_path.command == Cluster::JointFabricAdministrator::CMD_ADD_ICAC &&
             status.status.status == InteractionModel::StatusCode::Success.value
            raise Matter::ProtocolError.new("Joining Administrator returned IM Success for AddICAC without ICACResponse; cross-signed ICAC is unconfirmed")
          end
        end
        outcome = Cluster::JointFabricAdministrator::ICACResponse.from_slice(
          command_fields(add_response, Cluster::JointFabricAdministrator::CMD_ADD_ICAC_RESPONSE)
        )
        unless outcome.status_code.ok?
          raise Matter::CommissioningError.new("Joining Administrator rejected cross-signed ICAC (#{outcome.status_code})")
        end
        icac
      end

      def validate_cross_signed_icac(icac : Bytes, fabric : FabricInfo,
                                     expected_public_key : Bytes, icac_id : UInt64) : Nil
        certificate = Crypto::MatterCertificate.from_slice(icac)
        unless certificate.ec_public_key == expected_public_key &&
               certificate.subject.fabric_id == fabric.fabric_id &&
               certificate.subject.icac_id == icac_id &&
               Crypto::MatterCertificate::Validation.certificate_authority?(icac)
          raise Matter::CertificateError.new("Anchor exchange returned an ICAC with the wrong identity")
        end
        Crypto::MatterCertificate::Validation.verify_intermediate_profile(icac, fabric.fabric_id)
        Crypto::MatterCertificate::Validation.verify_issued_by(icac, fabric.root_cert)
        Crypto::MatterCertificate::Validation.verify_signature(icac, fabric.root_public_key)
      end

      private def command_fields(response : InteractionModel::InvokeResponseMessage, command_id : UInt32) : Bytes
        ImClient.single_invoke_response!(response, "Joint Fabric Administrator command")
        response.invoke_responses.each do |item|
          if command = item.command_data
            if command.command_path.command == command_id
              fields = command.command_fields
              return fields ? fields.to_slice : Bytes.empty
            end
          end
          if status = item.command_status
            raise Matter::CommissioningError.new("Joint Fabric Administrator command failed (#{status.status.status})")
          end
        end
        raise Matter::ProtocolError.new("Joint Fabric Administrator response missing command #{command_id}")
      end

      def assert_status_success(response : InteractionModel::InvokeResponseMessage) : Nil
        ImClient.single_invoke_response!(response, "Joint Fabric Administrator command")
        response.invoke_responses.each do |item|
          if status = item.command_status
            return if status.status.status == InteractionModel::StatusCode::Success.value
            raise Matter::CommissioningError.new("Joint Fabric Administrator command failed (#{status.status.status})")
          end
        end
        raise Matter::ProtocolError.new("Joint Fabric Administrator returned no command status")
      end
    end
  end
end
