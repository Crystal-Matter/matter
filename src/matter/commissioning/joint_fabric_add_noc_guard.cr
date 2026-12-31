require "../cluster/joint_fabric_administrator"
require "../cluster/joint_fabric_datastore"
require "./joint_fabric_add_noc_policy"

module Matter
  module Commissioning
    # Binds a JCM PASE fail-safe to the administering Joint Fabric Datastore.
    # Credential validation reads the live GroupList, so CAT rotations cannot
    # leave a stale permitted version behind.
    class JointFabricAddNocGuard
      alias Admin = Cluster::JointFabricAdministrator
      alias Datastore = Cluster::JointFabricDatastore

      getter active_session_id : UInt64?
      getter active_datastore : Datastore?
      @active_fabric_index : UInt8?
      @window_endpoint_id : UInt16?
      @installed = false

      def initialize(@credentials : CredentialService,
                     @administrators : Proc(Array(Admin)),
                     @datastore_at : Proc(UInt16, Datastore?))
      end

      def install! : Nil
        return if @installed
        @credentials.register_add_noc_guard(->(noc : Bytes, subject : UInt64, session_id : UInt64) {
          validate(noc, subject, session_id)
        })
        @installed = true
        bind_administrators
      end

      def bind_administrators : Nil
        @administrators.call.each do |administrator|
          administrator.jcm_add_noc_guard_ready = -> { ready_for?(administrator) }
          administrator.jcm_window_opened = -> { note_window_opened(administrator) }
        end
      end

      def note_window_opened(administrator : Admin) : Nil
        @window_endpoint_id = administrator.endpoint_id.number
      end

      def ready_for?(administrator : Admin) : Bool
        return false unless @installed
        fabric_index = administrator.administrator_fabric_index
        return false unless fabric_index
        datastore = @datastore_at.call(administrator.endpoint_id.number)
        return false unless datastore && datastore.joint_fabric_index == fabric_index
        return false unless datastore.access_mode.active?
        !JointFabricAddNocPolicy.current_versions(datastore).nil?
      end

      def observe_failsafe_arm(session_id : UInt64?, window_fabric_index : UInt8?,
                               joint_window : Bool, case_session : Bool) : Nil
        window_endpoint_id = @window_endpoint_id
        reset
        return unless joint_window && session_id && window_fabric_index
        return if case_session
        @active_session_id = session_id
        unless window_endpoint_id
          Log.warn { "Joint Fabric AddNOC guard has no endpoint for the open joint window" }
          return
        end
        store = bound_datastore(window_endpoint_id, window_fabric_index)
        @active_datastore = store if store && JointFabricAddNocPolicy.current_versions(store)
        @active_fabric_index = window_fabric_index
        unless @active_datastore
          Log.warn { "Joint Fabric AddNOC guard could not bind endpoint #{window_endpoint_id} to fabric #{window_fabric_index}" }
        end
      end

      private def bound_datastore(endpoint : UInt16, fabric_index : UInt8) : Datastore?
        return unless @installed
        admins = @administrators.call.select(&.endpoint_id.number.==(endpoint))
        return unless admins.size == 1 && admins.first.administrator_fabric_index == fabric_index
        datastore = @datastore_at.call(endpoint)
        return unless datastore && datastore.endpoint_id.number == endpoint &&
                      datastore.joint_fabric_index == fabric_index && datastore.access_mode.active?
        datastore
      end

      def reset : Nil
        @active_session_id = nil
        @active_datastore = nil
        @active_fabric_index = nil
        @window_endpoint_id = nil
      end

      private def validate(noc : Bytes, case_admin_subject : UInt64, session_id : UInt64) : NocOutcome?
        return unless @active_session_id == session_id
        store = @active_datastore
        index = @active_fabric_index
        current = bound_datastore(store.endpoint_id.number, index) if store && index
        unless store && current && store.same?(current)
          return NocOutcome.new(NocStatus::InvalidNoc, debug_text: "Joint Fabric Datastore binding is unavailable")
        end
        JointFabricAddNocPolicy.validate(noc, case_admin_subject, store)
      end
    end
  end
end
