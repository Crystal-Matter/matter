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
      private record WindowBinding, administrator : Admin, datastore : Datastore, fabric_index : UInt8

      @window_binding : WindowBinding?
      @active_binding : WindowBinding?

      def active_datastore : Datastore?
        @active_binding.try(&.datastore)
      end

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
        @window_binding = nil
        index = administrator.administrator_fabric_index
        return unless index
        store = bound_datastore(administrator, index)
        @window_binding = WindowBinding.new(administrator, store, index) if store
      end

      def ready_for?(administrator : Admin) : Bool
        fabric_index = administrator.administrator_fabric_index
        return false unless fabric_index
        datastore = bound_datastore(administrator, fabric_index)
        return false unless datastore
        !JointFabricAddNocPolicy.current_versions(datastore).nil?
      end

      def observe_failsafe_arm(session_id : UInt64?, window_fabric_index : UInt8?,
                               joint_window : Bool, case_session : Bool) : Nil
        binding = @window_binding
        reset
        return unless joint_window && session_id
        return if case_session
        @active_session_id = session_id
        if window_fabric_index && binding && binding.fabric_index == window_fabric_index && live?(binding) &&
           JointFabricAddNocPolicy.current_versions(binding.datastore)
          @active_binding = binding
        else
          Log.warn { "Joint Fabric AddNOC guard could not bind the joint window to fabric #{window_fabric_index}" }
        end
      end

      private def live?(binding : WindowBinding) : Bool
        current = bound_datastore(binding.administrator, binding.fabric_index)
        return false unless current
        binding.datastore.same?(current)
      end

      private def bound_datastore(expected : Admin, fabric_index : UInt8) : Datastore?
        return unless @installed
        endpoint = expected.endpoint_id.number
        admins = @administrators.call.select(&.endpoint_id.number.==(endpoint))
        return unless admins.size == 1 && admins.first.administrator_fabric_index == fabric_index
        return unless admins.first.same?(expected)
        datastore = @datastore_at.call(endpoint)
        return unless datastore && datastore.endpoint_id.number == endpoint &&
                      datastore.joint_fabric_index == fabric_index && datastore.access_mode.active?
        datastore
      end

      def reset : Nil
        @active_session_id = nil
        @active_binding = nil
        @window_binding = nil
      end

      private def validate(noc : Bytes, case_admin_subject : UInt64, session_id : UInt64) : NocOutcome?
        return unless @active_session_id == session_id
        binding = @active_binding
        unless binding && live?(binding)
          return NocOutcome.new(NocStatus::InvalidNoc, debug_text: "Joint Fabric Datastore binding is unavailable")
        end
        JointFabricAddNocPolicy.validate(noc, case_admin_subject, binding.datastore)
      end
    end
  end
end
