require "../cluster/operational_credentials"
require "./state"
require "./im_client"

module Matter
  module Controller
    # Shared by device migration, rollback, Anchor transfer and Administrator removal.
    module JointFabricRemoval
      def self.verify_response!(response : InteractionModel::InvokeResponseMessage, index : UInt8,
                                name : String = "RemoveFabric") : Nil
        entry = ImClient.single_invoke_response!(response, name)
        fields = entry.command_data.try do |command|
          command.command_fields if command.command_path.command == Cluster::OperationalCredentials::CMD_ADD_NOC_RESPONSE
        end
        raise Matter::ProtocolError.new("#{name} omitted response") unless fields
        result = Cluster::OperationalCredentials::Tlv::TlvNocResponse.from_slice(fields.to_slice)
        unless result.status_code.ok?
          raise Matter::CommissioningError.new("#{name} failed: #{result.status_code}")
        end
        unless result.fabric_index == index
          raise Matter::ProtocolError.new("#{name} did not confirm the requested fabric index")
        end
      end

      # A CASE peer must have at least its own fabric. RemoveFabric addresses
      # a local index, while migration identifies fabrics by root and ID.
      def self.validate_fabric_list!(descriptors : Array(Cluster::OperationalCredentials::Tlv::FabricDescriptor)) : Nil
        raise Matter::AuthenticationError.new("Device returned an empty Fabrics list") if descriptors.empty?
        indexes = Set(UInt8).new
        identities = Set(Tuple(UInt64, Bytes)).new
        descriptors.each do |entry|
          unless Fabric::MIN_FABRIC_INDEX <= entry.fabric_index <= Fabric::MAX_FABRIC_INDEX &&
                 indexes.add?(entry.fabric_index)
            raise Matter::AuthenticationError.new("Device reported an invalid or duplicate fabric index")
          end
          unless identities.add?({entry.fabric_id, entry.root_public_key})
            raise Matter::AuthenticationError.new("Device reported a duplicate fabric identity")
          end
        end
      end

      # A separate successful CASE exchange cannot prove that this particular
      # Fabrics report still includes the identity we intend to keep.
      def self.removal_index(descriptors : Array(Cluster::OperationalCredentials::Tlv::FabricDescriptor),
                             survivor : FabricInfo, survivor_node_id : UInt64,
                             target_fabric_id : UInt64, target_root : Bytes, target_node_id : UInt64,
                             *, survivor_index : UInt8? = nil) : UInt8?
        validate_fabric_list!(descriptors)
        if survivor.fabric_id == target_fabric_id && survivor.root_public_key == target_root
          raise Matter::AuthenticationError.new("Removal target is the surviving fabric")
        end
        unless descriptors.any? do |entry|
                 entry.fabric_id == survivor.fabric_id && entry.root_public_key == survivor.root_public_key &&
                 entry.node_id == survivor_node_id && (survivor_index.nil? || entry.fabric_index == survivor_index)
               end
          raise Matter::AuthenticationError.new("Device did not report the surviving CASE fabric identity")
        end
        target_entry = descriptors.find do |entry|
          entry.fabric_id == target_fabric_id && entry.root_public_key == target_root
        end
        return unless target_entry
        unless target_entry.node_id == target_node_id
          raise Matter::AuthenticationError.new("Removal target has a different device Node ID")
        end
        target_entry.fabric_index
      end
    end
  end
end
