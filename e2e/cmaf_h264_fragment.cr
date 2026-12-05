require "../src/matter/media/cmaf_h264_muxer"

directory = ARGV.first? || raise ArgumentError.new("CMAF output directory missing")
sps = File.read(File.join(directory, "sps.bin")).to_slice.dup
pps = File.read(File.join(directory, "pps.bin")).to_slice.dup
frames = (0...3).map { |index| File.read(File.join(directory, "frame_#{index}.bin")).to_slice.dup }

muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps)
initialization = muxer.initialization_segment
samples = frames.map { |nal| Matter::Media::CmafH264Muxer::Sample.new(30_000_u32, [nal]) }
reference = Matter::Media::CmafProducerReferenceTime.new(0xE8F07E8080000000_u64, 0_u64)
fragment = muxer.media_segment(1_u32, 0_u64, samples, reference_time: reference)
File.open(File.join(directory, "camera1.init"), "w") { |output| output.write(initialization) }
File.open(File.join(directory, "segment_0001.m4s"), "w") { |output| output.write(fragment) }
File.open(File.join(directory, "combined.mp4"), "w") do |output|
  output.write(initialization)
  output.write(fragment)
end
