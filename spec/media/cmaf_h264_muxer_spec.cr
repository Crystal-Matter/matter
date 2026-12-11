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

  it "writes optional host bitrate limits inside the AVC sample entry" do
    bitrate = Matter::Media::CmafBitrate.new(16_000_u32, 256_000_u32, 128_000_u32)
    muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps, bitrate: bitrate)
    initialization = muxer.initialization_segment
    position = String.new(initialization).index("btrt") || raise Matter::ProtocolError.new("CMAF btrt box missing")
    IO::ByteFormat::BigEndian.decode(UInt32, initialization[position - 4, 4]).should eq(20_u32)
    IO::ByteFormat::BigEndian.decode(UInt32, initialization[position + 4, 4]).should eq(bitrate.buffer_size)
    IO::ByteFormat::BigEndian.decode(UInt32, initialization[position + 8, 4]).should eq(bitrate.maximum)
    IO::ByteFormat::BigEndian.decode(UInt32, initialization[position + 12, 4]).should eq(bitrate.average)
    legacy = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps).initialization_segment
    String.new(legacy).includes?("btrt").should be_false
    expect_raises(ArgumentError) { Matter::Media::CmafBitrate.new(0_u32, 256_000_u32, 128_000_u32) }
    expect_raises(ArgumentError) { Matter::Media::CmafBitrate.new(16_000_u32, 128_000_u32, 256_000_u32) }
  end

  it "writes sample timing and sync flags for an IDR followed by dependent pictures" do
    muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps)
    samples = [
      Matter::Media::CmafH264Muxer::Sample.new(30_000_u32, [idr]),
      Matter::Media::CmafH264Muxer::Sample.new(30_000_u32, [Bytes[0x41, 0x01]]),
      Matter::Media::CmafH264Muxer::Sample.new(30_000_u32, [Bytes[0x41, 0x02]]),
    ]
    segment = muxer.media_segment(1_u32, 0_u64, samples)
    trun = String.new(segment).index("trun") || raise Matter::ProtocolError.new("CMAF trun box missing")
    IO::ByteFormat::BigEndian.decode(UInt32, segment[trun + 8, 4]).should eq(3_u32)
    flags = samples.each_index.map do |index|
      IO::ByteFormat::BigEndian.decode(UInt32, segment[trun + 24 + index * 12, 4])
    end.to_a
    flags.should eq([Matter::Media::CmafH264Muxer::SAMPLE_IS_NON_DEPENDENT,
                     Matter::Media::CmafH264Muxer::SAMPLE_IS_DEPENDENT_NON_SYNC,
                     Matter::Media::CmafH264Muxer::SAMPLE_IS_DEPENDENT_NON_SYNC])
  end

  it "writes a host-supplied producer reference time before the movie fragment" do
    muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps)
    reference = Matter::Media::CmafProducerReferenceTime.new(0xE8F07E8080000000_u64, 90_000_u64)
    segment = muxer.media_segment(2_u32, 90_000_u64, 90_000_u32, [idr], reference_time: reference)
    styp_size = IO::ByteFormat::BigEndian.decode(UInt32, segment[0, 4]).to_i
    IO::ByteFormat::BigEndian.decode(UInt32, segment[styp_size, 4]).should eq(32_u32)
    String.new(segment[styp_size + 4, 4]).should eq("prft")
    IO::ByteFormat::BigEndian.decode(UInt32, segment[styp_size + 8, 4]).should eq(0x01000000_u32)
    IO::ByteFormat::BigEndian.decode(UInt32, segment[styp_size + 12, 4]).should eq(Matter::Media::CmafH264Muxer::TRACK_ID)
    IO::ByteFormat::BigEndian.decode(UInt64, segment[styp_size + 16, 8]).should eq(reference.ntp_timestamp)
    IO::ByteFormat::BigEndian.decode(UInt64, segment[styp_size + 24, 8]).should eq(reference.media_time)
    moof_start = styp_size + 32
    moof_size = IO::ByteFormat::BigEndian.decode(UInt32, segment[moof_start, 4]).to_i
    String.new(segment[moof_start + 4, 4]).should eq("moof")
    String.new(segment[moof_start + moof_size + 4, 4]).should eq("mdat")
    trun = String.new(segment).index("trun") || raise Matter::ProtocolError.new("CMAF trun box missing")
    IO::ByteFormat::BigEndian.decode(UInt32, segment[trun + 12, 4]).should eq((moof_size + 8).to_u32)
    legacy = muxer.media_segment(2_u32, 90_000_u64, 90_000_u32, [idr])
    String.new(legacy).includes?("prft").should be_false
  end
end
