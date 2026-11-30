require "../spec_helper"
require "../../src/matter/media/cmaf_h264_muxer"

describe Matter::Media::CmafH264Muxer do
  sps = Bytes[0x67, 0x42, 0x00, 0x1E, 0xE9, 0x01, 0x40]
  pps = Bytes[0x68, 0xCE, 0x06, 0xE2]
  idr = Bytes[0x65, 0x88, 0x84]

  it "writes a movie-extends initialization and a movie-relative AVC fragment" do
    muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps)
    init = muxer.initialization_segment
    String.new(init).should contain("ftyp")
    String.new(init).should contain("moov")
    String.new(init).should contain("mvex")
    String.new(init).should contain("avcC")

    segment = muxer.media_segment(1_u32, 0_u64, Matter::Media::CmafH264Muxer::TIMESCALE, [idr])
    styp_size = IO::ByteFormat::BigEndian.decode(UInt32, segment[0, 4]).to_i
    moof_size = IO::ByteFormat::BigEndian.decode(UInt32, segment[styp_size, 4]).to_i
    String.new(segment[styp_size + 4, 4]).should eq("moof")
    String.new(segment[styp_size + moof_size + 4, 4]).should eq("mdat")
    trun = String.new(segment).index("trun") || raise Matter::ProtocolError.new("CMAF trun box missing")
    data_offset = IO::ByteFormat::BigEndian.decode(UInt32, segment[trun + 12, 4])
    data_offset.should eq((moof_size + 8).to_u32)
  end

  it "rejects fragments without a decodable random-access sample" do
    muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps)
    expect_raises(ArgumentError) do
      muxer.media_segment(1_u32, 0_u64, 90_000_u32, [Bytes[0x41, 0x01]])
    end
  end
end
