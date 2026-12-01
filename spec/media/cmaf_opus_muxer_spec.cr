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
end
