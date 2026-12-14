require "../registry"

module ChipTool
  module Commands
    # Joint Fabric Datastore inspection and administrator/node/group/key set maintenance.
    # Mutating JCM operations require separate trust and user-consent inputs.
    module JointFabric
      extend self

      alias Administrator = Matter::Cluster::JointFabricAdministrator
      alias Datastore = Matter::Cluster::JointFabricDatastore
      record DatastoreInvocation, command_id : UInt32, fields : Bytes, node_id : UInt64, endpoint_id : UInt16

      def register : Nil
        Registry.register("jointfabricadministrator", "read", "Read AdministratorFabricIndex") do |ctx, args|
          read_administrator(ctx, args)
        end
        Registry.register("jointfabricadministrator", "icaccsr-request", "Request an intermediate CA CSR") do |ctx, args|
          run_icaccsr_request(ctx, args)
        end
        Registry.register("jointfabricdatastore", "read", "Read AnchorRootCA, AnchorNodeID, AnchorVendorID, FriendlyName, Status, AdminList, NodeList, GroupList, GroupKeySetList, NodeKeySetList, NodeACLList, EndpointGroupIDList, EndpointBindingList, or NodeEndpointList") do |ctx, args|
          read_datastore(ctx, args)
        end
        {"add-group", "update-group", "remove-group"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_group_command(ctx, action, args)
          end
        end
        {"add-key-set", "update-key-set", "remove-key-set"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_key_set_command(ctx, action, args)
          end
        end
        {"add-admin", "update-admin", "remove-admin"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_admin_command(ctx, action, args)
          end
        end
        {"add-pending-node", "refresh-node", "update-node", "remove-node"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_node_command(ctx, action, args)
          end
        end
        {"update-endpoint-for-node", "add-group-id-to-endpoint-for-node",
         "remove-group-id-from-endpoint-for-node"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_endpoint_command(ctx, action, args)
          end
        end
        {"add-binding-to-endpoint-for-node", "remove-binding-from-endpoint-for-node"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_binding_command(ctx, action, args)
          end
        end
        {"add-acl-to-node", "remove-acl-from-node"}.each do |action|
          Registry.register("jointfabricdatastore", action, "#{action} on the Joint Fabric Datastore") do |ctx, args|
            run_acl_command(ctx, action, args)
          end
        end
      end

      def read_administrator(ctx : Context, args : Array(String)) : Int32
        parsed = parse_args(args, "jointfabricadministrator read administrator-fabric-index")
        return 2 unless parsed
        attribute, node_id, endpoint_id = parsed
        unless attribute == "administrator-fabric-index"
          STDERR.puts "Unsupported attribute: #{attribute} (supported: administrator-fabric-index)"
          return 2
        end

        value = read_attribute(ctx, node_id, endpoint_id,
          Administrator::CLUSTER_ID, Administrator::ATTR_ADMINISTRATOR_FABRIC_INDEX)
        puts format_administrator_fabric_index(value)
        0
      end

      def read_datastore(ctx : Context, args : Array(String), output : IO = STDOUT) : Int32
        parsed = parse_args(args, "jointfabricdatastore read <anchor-root-ca|anchor-node-id|anchor-vendor-id|friendly-name|status|admin-list|node-list|group-list|group-key-set-list|node-key-set-list|node-acl-list|endpoint-group-id-list|endpoint-binding-list|node-endpoint-list>")
        return 2 unless parsed
        attribute, node_id, endpoint_id = parsed
        attribute_id = case attribute
                       when "anchor-root-ca"         then Datastore::ATTR_ANCHOR_ROOT_CA
                       when "anchor-node-id"         then Datastore::ATTR_ANCHOR_NODE_ID
                       when "anchor-vendor-id"       then Datastore::ATTR_ANCHOR_VENDOR_ID
                       when "friendly-name"          then Datastore::ATTR_FRIENDLY_NAME
                       when "status"                 then Datastore::ATTR_STATUS
                       when "admin-list"             then Datastore::ATTR_ADMIN_LIST
                       when "node-list"              then Datastore::ATTR_NODE_LIST
                       when "group-list"             then Datastore::ATTR_GROUP_LIST
                       when "group-key-set-list"     then Datastore::ATTR_GROUP_KEY_SET_LIST
                       when "node-key-set-list"      then Datastore::ATTR_NODE_KEY_SET_LIST
                       when "node-acl-list"          then Datastore::ATTR_NODE_ACL_LIST
                       when "endpoint-group-id-list" then Datastore::ATTR_ENDPOINT_GROUP_ID_LIST
                       when "endpoint-binding-list"  then Datastore::ATTR_ENDPOINT_BINDING_LIST
                       when "node-endpoint-list"     then Datastore::ATTR_NODE_ENDPOINT_LIST
                       else
                         STDERR.puts "Unsupported attribute: #{attribute} (supported: anchor-root-ca, anchor-node-id, anchor-vendor-id, friendly-name, status, admin-list, node-list, group-list, group-key-set-list, node-key-set-list, node-acl-list, endpoint-group-id-list, endpoint-binding-list, node-endpoint-list)"
                         return 2
                       end

        value = read_attribute(ctx, node_id, endpoint_id, Datastore::CLUSTER_ID, attribute_id)
        output.puts case attribute
        when "anchor-root-ca"         then format_anchor_root_ca(value)
        when "anchor-vendor-id"       then format_anchor_vendor_id(value)
        when "friendly-name"          then format_friendly_name(value)
        when "status"                 then format_status(value)
        when "admin-list"             then format_admin_list(value)
        when "node-list"              then format_node_list(value)
        when "group-list"             then format_group_list(value)
        when "group-key-set-list"     then format_group_key_set_list(value)
        when "node-key-set-list"      then format_node_key_set_list(value)
        when "node-acl-list"          then format_node_acl_list(value)
        when "endpoint-group-id-list" then format_endpoint_group_id_list(value)
        when "endpoint-binding-list"  then format_endpoint_binding_list(value)
        when "node-endpoint-list"     then format_node_endpoint_list(value)
        else                               format_anchor_node_id(value)
        end
        0
      end

      def run_group_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_group_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def run_key_set_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_key_set_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def run_admin_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_admin_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def parse_admin_command(action : String, args : Array(String)) : DatastoreInvocation?
        expected = case action
                   when "add-admin"    then 6
                   when "update-admin" then 5
                   when "remove-admin" then 3
                   else                     0
                   end
        unless expected > 0 && args.size == expected
          fields = case action
                   when "add-admin"    then "<admin-node-id> <friendly-name> <vendor-id> <icac-file>"
                   when "update-admin" then "<admin-node-id> <friendly-name|null> <icac-file|null>"
                   else                     "<admin-node-id>"
                   end
          STDERR.puts "Usage: jointfabricdatastore #{action} #{fields} <node-id> <endpoint-id>"
          return
        end

        admin_node_id = parse_u64(args[0]) || raise ArgumentError.new("invalid admin-node-id: #{args[0]}")
        node_id = parse_u64(args[-2]) || raise ArgumentError.new("invalid node-id: #{args[-2]}")
        endpoint_id = parse_required_u16(args[-1], "endpoint-id")
        case action
        when "add-admin"
          raise ArgumentError.new("add-admin requires a friendly name") if args[1] == "null"
          vendor_id = parse_required_u16(args[2], "vendor-id")
          icac = parse_icac_file(args[3]) || raise ArgumentError.new("add-admin requires an ICAC file")
          request = Datastore::AddAdminRequest.new(admin_node_id, args[1], vendor_id, icac)
          DatastoreInvocation.new(Datastore::CMD_ADD_ADMIN, request.to_slice, node_id, endpoint_id)
        when "update-admin"
          request = Datastore::UpdateAdminRequest.new(admin_node_id, nullable_string(args[1]),
            parse_icac_file(args[2]))
          DatastoreInvocation.new(Datastore::CMD_UPDATE_ADMIN, request.to_slice, node_id, endpoint_id)
        else
          request = Datastore::RemoveAdminRequest.new(admin_node_id)
          DatastoreInvocation.new(Datastore::CMD_REMOVE_ADMIN, request.to_slice, node_id, endpoint_id)
        end
      end

      def run_node_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_node_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def parse_node_command(action : String, args : Array(String)) : DatastoreInvocation?
        expected = case action
                   when "add-pending-node", "update-node" then 4
                   when "refresh-node", "remove-node"     then 3
                   else                                        0
                   end
        unless expected > 0 && args.size == expected
          fields = expected == 4 ? "<target-node-id> <friendly-name>" : "<target-node-id>"
          STDERR.puts "Usage: jointfabricdatastore #{action} #{fields} <datastore-node-id> <endpoint-id>"
          return
        end

        target_node_id = parse_u64(args[0]) || raise ArgumentError.new("invalid target-node-id: #{args[0]}")
        node_id = parse_u64(args[-2]) || raise ArgumentError.new("invalid datastore-node-id: #{args[-2]}")
        endpoint_id = parse_required_u16(args[-1], "endpoint-id")
        case action
        when "add-pending-node"
          raise ArgumentError.new("add-pending-node requires a friendly name") if args[1] == "null"
          request = Datastore::AddPendingNodeRequest.new(target_node_id, args[1])
          DatastoreInvocation.new(Datastore::CMD_ADD_PENDING_NODE, request.to_slice, node_id, endpoint_id)
        when "refresh-node"
          request = Datastore::RefreshNodeRequest.new(target_node_id)
          DatastoreInvocation.new(Datastore::CMD_REFRESH_NODE, request.to_slice, node_id, endpoint_id)
        when "update-node"
          raise ArgumentError.new("update-node requires a friendly name") if args[1] == "null"
          request = Datastore::UpdateNodeRequest.new(target_node_id, args[1])
          DatastoreInvocation.new(Datastore::CMD_UPDATE_NODE, request.to_slice, node_id, endpoint_id)
        else
          request = Datastore::RemoveNodeRequest.new(target_node_id)
          DatastoreInvocation.new(Datastore::CMD_REMOVE_NODE, request.to_slice, node_id, endpoint_id)
        end
      end

      def run_endpoint_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_endpoint_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def parse_endpoint_command(action : String, args : Array(String)) : DatastoreInvocation?
        unless {"update-endpoint-for-node", "add-group-id-to-endpoint-for-node",
                "remove-group-id-from-endpoint-for-node"}.includes?(action) && args.size == 5
          value = action == "update-endpoint-for-node" ? "<friendly-name>" : "<group-id>"
          STDERR.puts "Usage: jointfabricdatastore #{action} <target-node-id> <target-endpoint-id> #{value} <datastore-node-id> <endpoint-id>"
          return
        end

        target_node_id = parse_u64(args[0]) || raise ArgumentError.new("invalid target-node-id: #{args[0]}")
        target_endpoint_id = parse_required_u16(args[1], "target-endpoint-id")
        node_id = parse_u64(args[3]) || raise ArgumentError.new("invalid datastore-node-id: #{args[3]}")
        endpoint_id = parse_required_u16(args[4], "endpoint-id")
        case action
        when "update-endpoint-for-node"
          raise ArgumentError.new("update-endpoint-for-node requires a friendly name") if args[2] == "null"
          request = Datastore::UpdateEndpointForNodeRequest.new(target_endpoint_id, target_node_id, args[2])
          DatastoreInvocation.new(Datastore::CMD_UPDATE_ENDPOINT_FOR_NODE, request.to_slice, node_id, endpoint_id)
        when "add-group-id-to-endpoint-for-node"
          request = Datastore::AddGroupIDToEndpointForNodeRequest.new(target_node_id,
            target_endpoint_id, parse_required_u16(args[2], "group-id"))
          DatastoreInvocation.new(Datastore::CMD_ADD_GROUP_ID_TO_ENDPOINT_FOR_NODE, request.to_slice, node_id, endpoint_id)
        else
          request = Datastore::RemoveGroupIDFromEndpointForNodeRequest.new(target_node_id,
            target_endpoint_id, parse_required_u16(args[2], "group-id"))
          DatastoreInvocation.new(Datastore::CMD_REMOVE_GROUP_ID_FROM_ENDPOINT_FOR_NODE, request.to_slice, node_id, endpoint_id)
        end
      end

      def run_binding_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_binding_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def parse_binding_command(action : String, args : Array(String)) : DatastoreInvocation?
        expected = case action
                   when "add-binding-to-endpoint-for-node"      then 8
                   when "remove-binding-from-endpoint-for-node" then 5
                   else                                              0
                   end
        unless expected > 0 && args.size == expected
          fields = if action == "add-binding-to-endpoint-for-node"
                     "<target-node-id> <target-endpoint-id> <binding-node|null> <binding-group|null> " +
                       "<binding-endpoint|null> <binding-cluster|null>"
                   else
                     "<list-id> <target-node-id> <target-endpoint-id>"
                   end
          STDERR.puts "Usage: jointfabricdatastore #{action} #{fields} <datastore-node-id> <endpoint-id>"
          return
        end

        node_id = parse_u64(args[-2]) || raise ArgumentError.new("invalid datastore-node-id: #{args[-2]}")
        endpoint_id = parse_required_u16(args[-1], "endpoint-id")
        if action == "add-binding-to-endpoint-for-node"
          target_node_id = parse_u64(args[0]) || raise ArgumentError.new("invalid target-node-id: #{args[0]}")
          target_endpoint_id = parse_required_u16(args[1], "target-endpoint-id")
          binding_node = parse_nullable_u64(args[2], "binding-node")
          binding_group = parse_nullable_u16(args[3], "binding-group")
          binding_endpoint = parse_nullable_u16(args[4], "binding-endpoint")
          binding_cluster = parse_nullable_u32(args[5], "binding-cluster")
          unless binding_node.nil? != binding_group.nil?
            raise ArgumentError.new("binding requires exactly one node or group target")
          end
          if binding_node && (binding_endpoint.nil? || !Matter::DataType::NodeId.valid_joint_fabric?(binding_node))
            raise ArgumentError.new("node binding requires a valid node and endpoint")
          end
          if binding_group && (binding_group == Datastore::RESERVED_GROUP_ID || binding_endpoint)
            raise ArgumentError.new("group binding requires a non-reserved group and no endpoint")
          end
          binding = Datastore::DatastoreBindingTargetStruct.new(binding_node,
            binding_group, binding_endpoint, binding_cluster)
          request = Datastore::AddBindingToEndpointForNodeRequest.new(target_node_id,
            target_endpoint_id, binding)
          DatastoreInvocation.new(Datastore::CMD_ADD_BINDING_TO_ENDPOINT_FOR_NODE, request.to_slice, node_id, endpoint_id)
        else
          list_id = parse_required_u16(args[0], "list-id")
          target_node_id = parse_u64(args[1]) || raise ArgumentError.new("invalid target-node-id: #{args[1]}")
          target_endpoint_id = parse_required_u16(args[2], "target-endpoint-id")
          request = Datastore::RemoveBindingFromEndpointForNodeRequest.new(list_id,
            target_endpoint_id, target_node_id)
          DatastoreInvocation.new(Datastore::CMD_REMOVE_BINDING_FROM_ENDPOINT_FOR_NODE, request.to_slice, node_id, endpoint_id)
        end
      end

      def run_acl_command(ctx : Context, action : String, args : Array(String), output : IO = STDOUT) : Int32
        invocation = parse_acl_command(action, args)
        return 2 unless invocation
        invoke_datastore(ctx, invocation, action)
        output.puts "#{action}: OK"
        0
      end

      def parse_acl_command(action : String, args : Array(String)) : DatastoreInvocation?
        expected = case action
                   when "add-acl-to-node"      then 7
                   when "remove-acl-from-node" then 4
                   else                             0
                   end
        unless expected > 0 && args.size == expected
          fields = if action == "add-acl-to-node"
                     "<target-node-id> <privilege> <auth-mode> <subjects> <targets>"
                   else
                     "<list-id> <target-node-id>"
                   end
          STDERR.puts "Usage: jointfabricdatastore #{action} #{fields} <datastore-node-id> <endpoint-id>"
          return
        end

        node_id = parse_u64(args[-2]) || raise ArgumentError.new("invalid datastore-node-id: #{args[-2]}")
        endpoint_id = parse_required_u16(args[-1], "endpoint-id")
        if action == "add-acl-to-node"
          target_node_id = parse_u64(args[0]) || raise ArgumentError.new("invalid target-node-id: #{args[0]}")
          privilege = parse_permission(args[1]) || raise ArgumentError.new("add-acl-to-node requires a privilege")
          auth_mode = parse_acl_auth_mode(args[2])
          acl = Datastore::DatastoreAccessControlEntryStruct.new(privilege, auth_mode,
            parse_acl_subjects(args[3]), parse_acl_targets(args[4]))
          request = Datastore::AddACLToNodeRequest.new(target_node_id, acl)
          DatastoreInvocation.new(Datastore::CMD_ADD_ACL_TO_NODE, request.to_slice, node_id, endpoint_id)
        else
          list_id = parse_required_u16(args[0], "list-id")
          target_node_id = parse_u64(args[1]) || raise ArgumentError.new("invalid target-node-id: #{args[1]}")
          request = Datastore::RemoveACLFromNodeRequest.new(list_id, target_node_id)
          DatastoreInvocation.new(Datastore::CMD_REMOVE_ACL_FROM_NODE, request.to_slice, node_id, endpoint_id)
        end
      end

      private def parse_acl_auth_mode(value : String) : Datastore::DatastoreAccessControlEntryAuthModeEnum
        case value.downcase
        when "pase"  then Datastore::DatastoreAccessControlEntryAuthModeEnum::PASE
        when "case"  then Datastore::DatastoreAccessControlEntryAuthModeEnum::CASE
        when "group" then Datastore::DatastoreAccessControlEntryAuthModeEnum::Group
        else              raise ArgumentError.new("invalid auth-mode: #{value}")
        end
      end

      private def parse_acl_subjects(value : String) : Array(UInt64)?
        return if value == "null"
        return [] of UInt64 if value == "[]"
        value.split(',').map do |subject|
          parse_u64(subject) || raise ArgumentError.new("invalid ACL subject: #{subject}")
        end
      end

      private def parse_acl_targets(value : String) : Array(Datastore::DatastoreAccessControlTargetStruct)?
        return if value == "null"
        return [] of Datastore::DatastoreAccessControlTargetStruct if value == "[]"
        value.split(';').map do |target|
          fields = target.split(':')
          unless fields.size == 3
            raise ArgumentError.new("ACL target requires cluster:endpoint:device-type")
          end
          cluster_id = parse_nullable_u32(fields[0], "ACL target cluster")
          target_endpoint_id = parse_nullable_u16(fields[1], "ACL target endpoint")
          device_type_id = parse_nullable_u32(fields[2], "ACL target device-type")
          unless cluster_id || target_endpoint_id || device_type_id
            raise ArgumentError.new("ACL target requires a cluster, endpoint, or device type")
          end
          Datastore::DatastoreAccessControlTargetStruct.new(cluster_id, target_endpoint_id, device_type_id)
        end
      end

      def parse_key_set_command(action : String, args : Array(String)) : DatastoreInvocation?
        expected = action == "remove-key-set" ? 3 : 10
        unless {"add-key-set", "update-key-set", "remove-key-set"}.includes?(action) && args.size == expected
          fields = action == "remove-key-set" ? "<key-set-id>" : "<key-set-id> <trust-first> <epoch-key-0-file> <epoch-time-0> <epoch-key-1-file|null> <epoch-time-1|null> <epoch-key-2-file|null> <epoch-time-2|null>"
          STDERR.puts "Usage: jointfabricdatastore #{action} #{fields} <node-id> <endpoint-id>"
          return
        end

        key_set_id = parse_required_u16(args[0], "key-set-id")
        node_id = parse_u64(args[-2]) || raise ArgumentError.new("invalid node-id: #{args[-2]}")
        endpoint_id = parse_required_u16(args[-1], "endpoint-id")
        if action == "remove-key-set"
          request = Datastore::RemoveKeySetRequest.new(key_set_id)
          return DatastoreInvocation.new(Datastore::CMD_REMOVE_KEY_SET, request.to_slice, node_id, endpoint_id)
        end

        unless args[1] == "trust-first"
          raise ArgumentError.new("invalid key set security policy: #{args[1]}")
        end
        key0 = parse_epoch_key_file(args[2], "epoch-key-0") ||
               raise ArgumentError.new("epoch-key-0 requires a binary file")
        time0 = parse_nullable_u64(args[3], "epoch-time-0") ||
                raise ArgumentError.new("epoch-time-0 is required")
        raise ArgumentError.new("epoch-time-0 must be positive") if time0 == 0_u64
        key1 = parse_epoch_key_file(args[4], "epoch-key-1")
        time1 = parse_nullable_u64(args[5], "epoch-time-1")
        key2 = parse_epoch_key_file(args[6], "epoch-key-2")
        time2 = parse_nullable_u64(args[7], "epoch-time-2")
        unless key1.nil? == time1.nil? && key2.nil? == time2.nil?
          raise ArgumentError.new("each optional epoch key requires its matching start time")
        end
        raise ArgumentError.new("epoch-key-2 requires epoch-key-1") if key2 && key1.nil?
        raise ArgumentError.new("epoch start times must increase") if (time1 && time1 <= time0) || (time1 && time2 && time2 <= time1)

        key_set = Datastore::DatastoreGroupKeySetStruct.new(key_set_id,
          Datastore::DatastoreGroupKeySecurityPolicyEnum::TrustFirst,
          key0, time0, key1, time1, key2, time2)
        if action == "add-key-set"
          request = Datastore::AddKeySetRequest.new(key_set)
          DatastoreInvocation.new(Datastore::CMD_ADD_KEY_SET, request.to_slice, node_id, endpoint_id)
        else
          request = Datastore::UpdateKeySetRequest.new(key_set)
          DatastoreInvocation.new(Datastore::CMD_UPDATE_KEY_SET, request.to_slice, node_id, endpoint_id)
        end
      end

      def parse_group_command(action : String, args : Array(String)) : DatastoreInvocation?
        expected = action == "remove-group" ? 3 : 8
        unless {"add-group", "update-group", "remove-group"}.includes?(action) && args.size == expected
          fields = case action
                   when "add-group"
                     "<group-id> <friendly-name> <key-set-id|null> <group-cat|null> <group-cat-version|null> <permission>"
                   when "update-group"
                     "<group-id> <friendly-name|null> <key-set-id|null> <group-cat|null> <group-cat-version|null> <permission|null>"
                   else
                     "<group-id>"
                   end
          STDERR.puts "Usage: jointfabricdatastore #{action} #{fields} <node-id> <endpoint-id>"
          return
        end

        group_id = parse_required_u16(args[0], "group-id")
        node_id = parse_u64(args[-2]) || raise ArgumentError.new("invalid node-id: #{args[-2]}")
        endpoint_id = parse_required_u16(args[-1], "endpoint-id")

        case action
        when "add-group"
          raise ArgumentError.new("add-group requires a friendly name") if args[1] == "null"
          permission = parse_permission(args[5]) || raise ArgumentError.new("add-group requires a permission")
          request = Datastore::AddGroupRequest.new(group_id, args[1],
            parse_nullable_u16(args[2], "key-set-id"), parse_nullable_u16(args[3], "group-cat"),
            parse_nullable_u16(args[4], "group-cat-version"), permission)
          DatastoreInvocation.new(Datastore::CMD_ADD_GROUP, request.to_slice, node_id, endpoint_id)
        when "update-group"
          request = Datastore::UpdateGroupRequest.new(group_id, nullable_string(args[1]),
            parse_nullable_u16(args[2], "key-set-id"), parse_nullable_u16(args[3], "group-cat"),
            parse_nullable_u16(args[4], "group-cat-version"), parse_permission(args[5]))
          DatastoreInvocation.new(Datastore::CMD_UPDATE_GROUP, request.to_slice, node_id, endpoint_id)
        else
          request = Datastore::RemoveGroupRequest.new(group_id)
          DatastoreInvocation.new(Datastore::CMD_REMOVE_GROUP, request.to_slice, node_id, endpoint_id)
        end
      end

      private def nullable_string(value : String) : String?
        value == "null" ? nil : value
      end

      private def parse_permission(value : String) : Datastore::DatastoreAccessControlEntryPrivilegeEnum?
        case value.downcase
        when "null"       then nil
        when "view"       then Datastore::DatastoreAccessControlEntryPrivilegeEnum::View
        when "operate"    then Datastore::DatastoreAccessControlEntryPrivilegeEnum::Operate
        when "manage"     then Datastore::DatastoreAccessControlEntryPrivilegeEnum::Manage
        when "administer" then Datastore::DatastoreAccessControlEntryPrivilegeEnum::Administer
        else                   raise ArgumentError.new("invalid permission: #{value}")
        end
      end

      private def parse_required_u16(value : String, name : String) : UInt16
        parsed = if value.starts_with?("0x") || value.starts_with?("0X")
                   value[2..].to_u16?(16)
                 else
                   value.to_u16?
                 end
        parsed || raise ArgumentError.new("invalid #{name}: #{value}")
      end

      private def parse_nullable_u16(value : String, name : String) : UInt16?
        value == "null" ? nil : parse_required_u16(value, name)
      end

      private def parse_nullable_u32(value : String, name : String) : UInt32?
        return if value == "null"
        parsed = if value.starts_with?("0x") || value.starts_with?("0X")
                   value[2..].to_u32?(16)
                 else
                   value.to_u32?
                 end
        parsed || raise ArgumentError.new("invalid #{name}: #{value}")
      end

      private def parse_nullable_u64(value : String, name : String) : UInt64?
        return if value == "null"
        parse_u64(value) || raise ArgumentError.new("invalid #{name}: #{value}")
      end

      private def parse_epoch_key_file(value : String, name : String) : Bytes?
        return if value == "null"
        unless value.starts_with?("@") && value.size > 1
          raise ArgumentError.new("#{name} must be an @path to a binary key file")
        end
        key = File.read(value[1..]).to_slice.dup
        unless key.size == Datastore::EPOCH_KEY_BYTES
          raise ArgumentError.new("#{name} file must contain #{Datastore::EPOCH_KEY_BYTES} bytes")
        end
        key
      end

      private def parse_icac_file(value : String) : Bytes?
        return if value == "null"
        unless value.starts_with?("@") && value.size > 1
          raise ArgumentError.new("icac-file must be an @path to a DER certificate")
        end
        icac = File.read(value[1..]).to_slice.dup
        unless icac.size <= Datastore::MAX_ADMIN_ICAC_BYTES
          raise ArgumentError.new("icac-file exceeds #{Datastore::MAX_ADMIN_ICAC_BYTES} bytes")
        end
        icac
      end

      def run_icaccsr_request(ctx : Context, args : Array(String), output : IO = STDOUT) : Int32
        unless args.size == 2
          STDERR.puts "Usage: jointfabricadministrator icaccsr-request <node-id> <endpoint-id>"
          return 2
        end
        node_id = parse_u64(args[0]) || raise ArgumentError.new("invalid node-id: #{args[0]}")
        endpoint_id = parse_required_u16(args[1], "endpoint-id")
        response = invoke_joint_fabric(ctx, node_id, endpoint_id, Administrator::CLUSTER_ID,
          Administrator::CMD_ICACCSR_REQUEST, Bytes.empty)
        output.puts "ICACCSR: #{decode_icaccsr(response, endpoint_id).hexstring}"
        0
      end

      def decode_icaccsr(response : Matter::InteractionModel::InvokeResponseMessage, endpoint_id : UInt16) : Bytes
        entry = Matter::Controller::ImClient.single_invoke_response!(response, "ICACCSRRequest")
        if status = entry.command_status.try(&.status)
          unless status.status == Matter::InteractionModel::StatusCode::Success.value
            raise Matter::ClusterError.from_wire("ICACCSRRequest failed (status=#{status.status})",
              status.status, status.cluster_status)
          end
          raise Matter::ProtocolError.new("ICACCSRRequest returned success without command data")
        end
        data = entry.command_data || raise Matter::ProtocolError.new("Missing ICACCSRResponse")
        path = data.command_path
        unless path.endpoint == endpoint_id && path.cluster == Administrator::CLUSTER_ID &&
               path.command == Administrator::CMD_ICACCSR_REQUEST_RESPONSE
          raise Matter::ProtocolError.new("Unexpected ICACCSRResponse path #{path}")
        end
        fields = data.command_fields || raise Matter::ProtocolError.new("Missing ICACCSRResponse fields")
        result = Administrator::ICACCSRResponse.from_slice(fields.to_slice)
        unless result.status_code.ok?
          raise Matter::CommissioningError.new("ICACCSRRequest refused (#{result.status_code})")
        end
        csr = result.icaccsr
        raise Matter::ProtocolError.new("Missing ICACCSR") if csr.nil? || csr.empty?
        csr
      end

      private def invoke_datastore(ctx : Context, invocation : DatastoreInvocation, action : String) : Nil
        response = invoke_joint_fabric(ctx, invocation.node_id, invocation.endpoint_id, Datastore::CLUSTER_ID,
          invocation.command_id, invocation.fields)
        entry = Matter::Controller::ImClient.single_invoke_response!(response, action)
        status = entry.command_status.try(&.status) ||
                 raise Matter::ProtocolError.new("#{action} omitted command status")
        unless status.status == Matter::InteractionModel::StatusCode::Success.value
          raise Matter::ClusterError.from_wire("#{action} failed (status=#{status.status})",
            status.status, status.cluster_status)
        end
      end

      private def invoke_joint_fabric(ctx : Context, node_id : UInt64, endpoint_id : UInt16,
                                      cluster_id : UInt32, command_id : UInt32, fields : Bytes) : Matter::InteractionModel::InvokeResponseMessage
        store = ctx.state_store
        state = store.load
        fabric = state.fabric || raise Matter::CommissioningError.new("No controller fabric found; run `pairing code ...` first")
        peer = Matter::Controller::OperationalPeerResolver.new.resolve(state, fabric, node_id, ctx.timeout)

        borrowed_controller = ctx.client
        controller = borrowed_controller || Matter::Controller::Client.new(
          counter_lease: store.counter_lease(state.commissioner_node_id))
        begin
          session = ctx.case_pairing.pair(controller, peer, fabric,
            peer_node_id: node_id, timeout: ctx.timeout)
          store.update do |current|
            current.record_node(fabric.fabric_id, Matter::Controller::NodeInfo.new(node_id,
              Matter::Controller::OperationalPeerResolver.address_hint(peer), peer.port),
              fabric.root_public_key, fabric.controller_node_id)
          end
          Matter::Controller::ImClient.new(controller, ctx.timeout).invoke(
            session: session, peer: peer, endpoint_id: endpoint_id,
            cluster_id: cluster_id, command_id: command_id,
            fields: fields)
        ensure
          controller.close unless borrowed_controller
        end
      end

      def format_administrator_fabric_index(value : TLV::Any) : String
        "AdministratorFabricIndex: #{value.value.nil? ? "null" : value.as_u8.to_s}"
      end

      def format_anchor_node_id(value : TLV::Any) : String
        "AnchorNodeID: 0x#{value.as_u64.to_s(16)}"
      end

      def format_anchor_root_ca(value : TLV::Any) : String
        "AnchorRootCA: 0x#{Bytes.from_tlv(value.to_slice).hexstring}"
      end

      def format_anchor_vendor_id(value : TLV::Any) : String
        "AnchorVendorID: 0x#{UInt16.from_tlv(value.to_slice).to_s(16)}"
      end

      def format_friendly_name(value : TLV::Any) : String
        "FriendlyName: #{String.from_tlv(value.to_slice)}"
      end

      def format_status(value : TLV::Any) : String
        status = Datastore::DatastoreStatusEntryStruct.from_slice(value.to_slice)
        "Status: #{status.state} (updated: #{status.update_timestamp}, failure: #{status.failure_code})"
      end

      def format_admin_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreAdministratorInformationEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "AdminList: " << entries.size << " entries"
          entries.each do |entry|
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", FriendlyName: " << entry.friendly_name
            io << ", VendorID: " << entry.vendor_id
            io << ", ICAC bytes: " << entry.icac.size
          end
        end
      end

      def format_node_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreNodeInformationEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "NodeList: " << entries.size << " entries"
          entries.each do |entry|
            status = entry.commissioning_status_entry
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", FriendlyName: " << entry.friendly_name
            io << ", State: " << status.state
            io << ", FailureCode: " << status.failure_code
          end
        end
      end

      def format_group_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreGroupInformationEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "GroupList: " << entries.size << " entries"
          entries.each do |entry|
            io << '\n' << "  GroupID: 0x" << entry.group_id.to_s(16)
            io << ", FriendlyName: " << entry.friendly_name
            io << ", KeySetID: " << (entry.group_key_set_id.try(&.to_s) || "null")
            io << ", GroupCAT: " << (entry.group_cat.try(&.to_s) || "null")
            io << ", GroupCATVersion: " << (entry.group_cat_version.try(&.to_s) || "null")
            io << ", Permission: " << entry.group_permission
          end
        end
      end

      def format_group_key_set_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreGroupKeySetStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "GroupKeySetList: " << entries.size << " entries"
          entries.each do |entry|
            io << '\n' << "  KeySetID: " << entry.group_key_set_id
            io << ", SecurityPolicy: " << entry.group_key_security_policy
            io << ", EpochKey0 bytes: " << (entry.epoch_key0.try(&.size.to_s) || "null")
            io << ", EpochStartTime0: " << (entry.epoch_start_time0.try(&.to_s) || "null")
            io << ", EpochKey1 bytes: " << (entry.epoch_key1.try(&.size.to_s) || "null")
            io << ", EpochStartTime1: " << (entry.epoch_start_time1.try(&.to_s) || "null")
            io << ", EpochKey2 bytes: " << (entry.epoch_key2.try(&.size.to_s) || "null")
            io << ", EpochStartTime2: " << (entry.epoch_start_time2.try(&.to_s) || "null")
          end
        end
      end

      def format_node_key_set_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreNodeKeySetEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "NodeKeySetList: " << entries.size << " entries"
          entries.each do |entry|
            status = entry.status_entry
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", KeySetID: " << entry.group_key_set_id
            io << ", State: " << status.state
            io << ", Updated: " << status.update_timestamp
            io << ", FailureCode: " << status.failure_code
          end
        end
      end

      def format_node_acl_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreACLEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "NodeACLList: " << entries.size << " entries"
          entries.each do |entry|
            acl = entry.acl_entry
            status = entry.status_entry
            subjects = acl.subjects.try do |values|
              "[#{values.map { |id| "0x#{id.to_s(16)}" }.join(", ")}]"
            end || "null"
            targets = acl.targets.try do |values|
              "[#{values.map { |target| format_acl_target(target) }.join(", ")}]"
            end || "null"
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", ListID: " << entry.list_id
            io << ", Privilege: " << acl.privilege
            io << ", AuthMode: " << acl.auth_mode
            io << ", Subjects: " << subjects
            io << ", Targets: " << targets
            io << ", State: " << status.state
            io << ", Updated: " << status.update_timestamp
            io << ", FailureCode: " << status.failure_code
          end
        end
      end

      private def format_acl_target(target : Datastore::DatastoreAccessControlTargetStruct) : String
        cluster = target.cluster.try { |id| "0x#{id.to_s(16)}" } || "null"
        endpoint = target.endpoint.try(&.to_s) || "null"
        device_type = target.device_type.try { |id| "0x#{id.to_s(16)}" } || "null"
        "{Cluster: #{cluster}, Endpoint: #{endpoint}, DeviceType: #{device_type}}"
      end

      def format_endpoint_group_id_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreEndpointGroupIDEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "EndpointGroupIDList: " << entries.size << " entries"
          entries.each do |entry|
            status = entry.status_entry
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", EndpointID: " << entry.endpoint_id
            io << ", GroupID: 0x" << entry.group_id.to_s(16)
            io << ", State: " << status.state
            io << ", Updated: " << status.update_timestamp
            io << ", FailureCode: " << status.failure_code
          end
        end
      end

      def format_endpoint_binding_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreEndpointBindingEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "EndpointBindingList: " << entries.size << " entries"
          entries.each do |entry|
            binding = entry.binding
            status = entry.status_entry
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", EndpointID: " << entry.endpoint_id
            io << ", ListID: " << entry.list_id
            io << ", TargetNode: " << (binding.node.try { |id| "0x#{id.to_s(16)}" } || "null")
            io << ", TargetGroup: " << (binding.group.try { |id| "0x#{id.to_s(16)}" } || "null")
            io << ", TargetEndpoint: " << (binding.endpoint.try(&.to_s) || "null")
            io << ", TargetCluster: " << (binding.cluster.try { |id| "0x#{id.to_s(16)}" } || "null")
            io << ", State: " << status.state
            io << ", Updated: " << status.update_timestamp
            io << ", FailureCode: " << status.failure_code
          end
        end
      end

      def format_node_endpoint_list(value : TLV::Any) : String
        entries = Array(Datastore::DatastoreEndpointEntryStruct).from_tlv(value.to_slice)
        String.build do |io|
          io << "NodeEndpointList: " << entries.size << " entries"
          entries.each do |entry|
            io << '\n' << "  NodeID: 0x" << entry.node_id.to_s(16)
            io << ", EndpointID: " << entry.endpoint_id
            io << ", FriendlyName: " << entry.friendly_name
          end
        end
      end

      private def parse_args(args : Array(String), usage : String) : {String, UInt64, UInt16}?
        unless args.size == 3
          STDERR.puts "Usage: #{usage} <node-id> <endpoint-id>"
          return
        end

        node_id = parse_u64(args[1]) || raise ArgumentError.new("invalid node-id: #{args[1]}")
        {args[0], node_id, args[2].to_u16}
      end

      private def parse_u64(value : String) : UInt64?
        return if value.empty?
        if value.starts_with?("0x") || value.starts_with?("0X")
          value[2..].to_u64?(16)
        else
          value.to_u64?
        end
      end

      private def read_attribute(ctx : Context, node_id : UInt64, endpoint_id : UInt16,
                                 cluster_id : UInt32, attribute_id : UInt32) : TLV::Any
        store = ctx.state_store
        state = store.load
        fabric = state.fabric || raise Matter::CommissioningError.new("No controller fabric found; run `pairing code ...` first")
        peer = Matter::Controller::OperationalPeerResolver.new.resolve(state, fabric, node_id, ctx.timeout)

        borrowed_controller = ctx.client
        controller = borrowed_controller || Matter::Controller::Client.new(
          counter_lease: store.counter_lease(state.commissioner_node_id))
        begin
          session = ctx.case_pairing.pair(controller, peer, fabric, peer_node_id: node_id, timeout: ctx.timeout)
          store.update do |current|
            current.record_node(fabric.fabric_id, Matter::Controller::NodeInfo.new(node_id,
              Matter::Controller::OperationalPeerResolver.address_hint(peer), peer.port),
              fabric.root_public_key, fabric.controller_node_id)
          end
          report = Matter::Controller::ImClient.new(controller, ctx.timeout).read_attribute(
            session: session, peer: peer, endpoint_id: endpoint_id,
            cluster_id: cluster_id, attribute_id: attribute_id)
          extract_attribute(report, endpoint_id, cluster_id, attribute_id)
        ensure
          controller.close unless borrowed_controller
        end
      end

      def extract_attribute(report : Matter::InteractionModel::ReportDataMessage,
                            endpoint_id : UInt16, cluster_id : UInt32, attribute_id : UInt32) : TLV::Any
        if reports = report.attribute_reports
          reports.each do |entry|
            if data = entry.attribute_data
              path = data.path
              return data.data if path.endpoint == endpoint_id && path.cluster == cluster_id && path.attribute == attribute_id
            end
            if status = entry.attribute_status
              path = status.path
              if path.endpoint == endpoint_id && path.cluster == cluster_id && path.attribute == attribute_id
                raise Matter::ProtocolError.new("Joint Fabric attribute read failed with status #{status.status.status}")
              end
            end
          end
        end
        raise Matter::ProtocolError.new("ReportData missing Joint Fabric attribute")
      end
    end
  end
end
