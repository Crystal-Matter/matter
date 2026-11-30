require "../src/matter/media/cmaf_opus_muxer"

directory = ARGV.first? || raise ArgumentError.new("Opus CMAF output directory missing")
opus_head = File.read(File.join(directory, "opus_head.bin")).to_slice.dup
packet = File.read(File.join(directory, "packet.bin")).to_slice.dup

muxer = Matter::Media::CmafOpusMuxer.new(opus_head)
initialization = muxer.initialization_segment
fragment = muxer.media_segment(1_u32, 0_u64, 960_u32, packet)
File.open(File.join(directory, "audio.init"), "w") { |output| output.write(initialization) }
File.open(File.join(directory, "segment_0001.m4s"), "w") { |output| output.write(fragment) }
File.open(File.join(directory, "combined.mp4"), "w") do |output|
  output.write(initialization)
  output.write(fragment)
end
