require "../spec_helper"
require "../../src/matter/device"
require "../../src/matter/cluster/identify"
require "../../src/matter/cluster/groups"
require "../../src/matter/cluster/on_off"

private class ProtocolLockDevice < Matter::Device
  identity vendor: "Crystal Matter", product: "Protocol Lock Test",
    vendor_id: 0xFFF1_u16, product_id: 0x8131_u16,
    discriminator: 3846_u16, pin: 20202099_u32,
    device_type: Matter::DeviceType::ON_OFF_LIGHT
  storage :memory

  endpoint 1, device_type: Matter::DeviceType::ON_OFF_LIGHT do
    cluster Matter::Cluster::Identify, identify_type: :none
    cluster Matter::Cluster::Groups
    cluster Matter::Cluster::OnOff, as: :light
  end
end

describe "Device#with_protocol_lock" do
  it "holds inbound protocol work until the block returns" do
    device = ProtocolLockDevice.new
    order = [] of Symbol
    waiting = Channel(Nil).new

    result = device.with_protocol_lock do
      spawn do
        waiting.send(nil)
        device.message_handler.registry.synchronize { order << :protocol }
      end
      waiting.receive
      Fiber.yield
      order << :host
      :published
    end
    Fiber.yield

    result.should eq(:published)
    order.should eq([:host, :protocol])
  ensure
    device.try(&.shutdown!)
  end

  it "is reentrant, so attribute changes and nested calls run inside it" do
    device = ProtocolLockDevice.new
    changes = [] of Bool
    device.light.on_on_off_changed { |value| changes << value }

    device.with_protocol_lock do
      device.light.on_off = true
      device.with_protocol_lock { device.light.on_off = false }
    end

    changes.should eq([true, false])
  ensure
    device.try(&.shutdown!)
  end
end
