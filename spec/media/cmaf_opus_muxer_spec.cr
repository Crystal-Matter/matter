require "../spec_helper"
require "../../src/matter/media/cmaf_opus_muxer"

describe Matter::Media::CmafOpusMuxer do
  opus_head = Bytes[0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64,
    1, 1, 0x38, 0x01, 0x80, 0xBB, 0, 0, 0, 0, 0]

  it "writes an Opus/dOps initialization and a timed audio fragment" do
    muxer = Matter::Media::CmafOpusMuxer.new(opus_head)
    initialization = muxer.initialization_segment
    String.new(initialization).should contain("Opus")
    String.new(initialization).should contain("dOps")

    fragment = muxer.media_segment(1_u32, 0_u64, 960_u32, Bytes[0xF8, 0xFF, 0xFE])
    styp_size = IO::ByteFormat::BigEndian.decode(UInt32, fragment[0, 4]).to_i
    moof_size = IO::ByteFormat::BigEndian.decode(UInt32, fragment[styp_size, 4]).to_i
    String.new(fragment[styp_size + 4, 4]).should eq("moof")
    String.new(fragment[styp_size + moof_size + 4, 4]).should eq("mdat")
    trun = String.new(fragment).index("trun") || raise Matter::ProtocolError.new("Opus trun missing")
    data_offset = IO::ByteFormat::BigEndian.decode(UInt32, fragment[trun + 12, 4])
    data_offset.should eq((moof_size + 8).to_u32)
  end

  it "rejects an unsupported Opus channel map" do
    invalid_head = opus_head.dup
    invalid_head[18] = 1_u8
    expect_raises(ArgumentError) { Matter::Media::CmafOpusMuxer.new(invalid_head) }
  end

  it "writes multiple timed packets in decode order and preserves the one-packet overload" do
    muxer = Matter::Media::CmafOpusMuxer.new(opus_head)
    packets = [Bytes[0xF8, 0xFF, 0xFE], Bytes[0xF8, 0xFF, 0xFD], Bytes[0xF8, 0xFF, 0xFC]]
    samples = [
      Matter::Media::CmafOpusMuxer::Sample.new(960_u32, packets[0]),
      Matter::Media::CmafOpusMuxer::Sample.new(480_u32, packets[1]),
      Matter::Media::CmafOpusMuxer::Sample.new(960_u32, packets[2]),
    ]
    fragment = muxer.media_segment(2_u32, 960_u64, samples)
    styp_size = IO::ByteFormat::BigEndian.decode(UInt32, fragment[0, 4]).to_i
    moof_size = IO::ByteFormat::BigEndian.decode(UInt32, fragment[styp_size, 4]).to_i
    trun = String.new(fragment).index("trun") || raise Matter::ProtocolError.new("Opus trun missing")
    IO::ByteFormat::BigEndian.decode(UInt32, fragment[trun + 8, 4]).should eq(3_u32)
    IO::ByteFormat::BigEndian.decode(UInt32, fragment[trun + 12, 4]).should eq((moof_size + 8).to_u32)
    samples.each_with_index do |sample, index|
      entry = trun + 16 + index * 8
      IO::ByteFormat::BigEndian.decode(UInt32, fragment[entry, 4]).should eq(sample.duration)
      IO::ByteFormat::BigEndian.decode(UInt32, fragment[entry + 4, 4]).should eq(sample.packet.size.to_u32)
    end
    packet_offset = styp_size + moof_size + 8
    packets.each do |packet|
      fragment[packet_offset, packet.size].should eq(packet)
      packet_offset += packet.size
    end
    muxer.media_segment(2_u32, 960_u64, 960_u32, packets[0]).should eq(
      muxer.media_segment(2_u32, 960_u64, [samples[0]]))
  end

  it "rejects empty and malformed multi-packet fragments" do
    muxer = Matter::Media::CmafOpusMuxer.new(opus_head)
    sample = Matter::Media::CmafOpusMuxer::Sample.new(960_u32, Bytes[0xF8, 0xFF, 0xFE])
    expect_raises(ArgumentError) { muxer.media_segment(1_u32, 0_u64, [] of Matter::Media::CmafOpusMuxer::Sample) }
    expect_raises(ArgumentError) { muxer.media_segment(0_u32, 0_u64, [sample]) }
    expect_raises(ArgumentError) { muxer.media_segment(1_u32, 0_u64, [Matter::Media::CmafOpusMuxer::Sample.new(0_u32, sample.packet)]) }
    expect_raises(ArgumentError) { muxer.media_segment(1_u32, 0_u64, [Matter::Media::CmafOpusMuxer::Sample.new(960_u32, Bytes.empty)]) }
  end
end
