require "../src/matter/media/cmaf_opus_muxer"

directory = ARGV.first? || raise ArgumentError.new("Opus CMAF output directory missing")
opus_head = File.read(File.join(directory, "opus_head.bin")).to_slice.dup
packet_count = 4
packet_duration = 960_u32
samples = (1..packet_count).map do |number|
  packet = File.read(File.join(directory, "packet_#{number.to_s.rjust(4, '0')}.bin")).to_slice.dup
  Matter::Media::CmafOpusMuxer::Sample.new(packet_duration, packet)
end

muxer = Matter::Media::CmafOpusMuxer.new(opus_head)
initialization = muxer.initialization_segment
reference = Matter::Media::CmafProducerReferenceTime.new(0xE8F07E8080000000_u64, 0_u64)
fragment = muxer.media_segment(1_u32, 0_u64, samples, reference_time: reference)
File.open(File.join(directory, "audio.init"), "w") { |output| output.write(initialization) }
File.open(File.join(directory, "segment_0001.m4s"), "w") { |output| output.write(fragment) }
File.open(File.join(directory, "combined.mp4"), "w") do |output|
  output.write(initialization)
  output.write(fragment)
end
