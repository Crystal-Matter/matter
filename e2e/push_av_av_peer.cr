require "../src/matter"
require "../src/matter/media/cmaf_h264_muxer"
require "../src/matter/media/cmaf_opus_muxer"
require "../src/matter/media/cmaf_dash_manifest"
require "../src/matter/media/cmaf_ingest_publisher"

def expect_interface1_order_error(label : String, &)
  yield
  raise Matter::ProtocolError.new("Interface-1 accepted #{label}")
rescue ArgumentError
end

alias PushAv = Matter::Cluster::PushAvStreamTransport
alias TlsCert = Matter::Cluster::TlsCertificateManagement
alias TlsClient = Matter::Cluster::TlsClientManagement

HOST_FABRIC_INDEX    =     1_u8
HOST_VIDEO_STREAM    =    1_u16
HOST_AUDIO_STREAM    =    2_u16
HOST_SESSION_NUMBER  =   44_u64
HOST_SEGMENT_NUMBER  = 1001_u32
VIDEO_TIMESCALE      = Matter::Media::CmafH264Muxer::TIMESCALE
HOST_SAMPLE_DURATION = VIDEO_TIMESCALE // 3_u32
HOST_FRAME_COUNT     =                      3
AUDIO_PACKET_COUNT   =                     50
AUDIO_PACKET_TICKS   =                960_u32
AUDIO_SEGMENT_MS     =                 20_u16
VIDEO_BUFFER_BYTES   =             16_000_u32
VIDEO_MAX_BITRATE    =            256_000_u32
VIDEO_AVG_BITRATE    =            128_000_u32
AUDIO_BUFFER_BYTES   =              4_000_u32
AUDIO_MAX_BITRATE    =             64_000_u32
AUDIO_AVG_BITRATE    =             32_000_u32
HOST_NTP_BASE        = 0xE8F07E8080000000_u64
NTP_FRACTION_SCALE   = 1_u64 << 32

sample_dir = ARGV.first? || raise ArgumentError.new("H.264 sample directory missing")
url = ENV.fetch("PUSH_AV_CMAF_PEER_URL")
ca_file = ENV.fetch("PUSH_AV_CMAF_PEER_CA")
naming = ENV["PUSH_AV_CMAF_NAMING"]? == "dash-if-interface-1" ? Matter::Media::CmafIngestNaming::DashIfInterface1 : Matter::Media::CmafIngestNaming::SdkCompatible
interface1_naming = naming == Matter::Media::CmafIngestNaming::DashIfInterface1
uri = URI.parse(url)
host = uri.host || raise Matter::ProtocolError.new("peer URL has no host")
port = uri.port || raise Matter::ProtocolError.new("peer URL has no port")
sps = File.read(File.join(sample_dir, "sps.bin")).to_slice.dup
pps = File.read(File.join(sample_dir, "pps.bin")).to_slice.dup
frames = (0...HOST_FRAME_COUNT).map do |index|
  File.read(File.join(sample_dir, "frame_#{index}.bin")).to_slice.dup
end
opus_head = File.read(File.join(sample_dir, "opus_head.bin")).to_slice.dup
audio_packets = (0...AUDIO_PACKET_COUNT).map do |index|
  File.read(File.join(sample_dir, "packet_#{index}.bin")).to_slice.dup
end
video_bitrate = if interface1_naming
                  Matter::Media::CmafBitrate.new(VIDEO_BUFFER_BYTES, VIDEO_MAX_BITRATE, VIDEO_AVG_BITRATE)
                end
muxer = Matter::Media::CmafH264Muxer.new(64_u16, 64_u16, sps, pps, bitrate: video_bitrate)
initialization = muxer.initialization_segment
samples = frames.map { |nal| Matter::Media::CmafH264Muxer::Sample.new(HOST_SAMPLE_DURATION, [nal]) }
video_reference = if interface1_naming
                    Matter::Media::CmafProducerReferenceTime.new(HOST_NTP_BASE, 0_u64)
                  end
segment = muxer.media_segment(HOST_SEGMENT_NUMBER, 0_u64, samples,
  reference_time: video_reference,
  last_segment: interface1_naming)
codec = "avc1.#{sps[1, 3].hexstring.upcase}"
audio_bitrate = if interface1_naming
                  Matter::Media::CmafBitrate.new(AUDIO_BUFFER_BYTES, AUDIO_MAX_BITRATE, AUDIO_AVG_BITRATE)
                end
audio_muxer = Matter::Media::CmafOpusMuxer.new(opus_head, bitrate: audio_bitrate)
audio_initialization = audio_muxer.initialization_segment
audio_segments = (0...AUDIO_PACKET_COUNT).map do |index|
  packet = audio_packets[index]
  media_time = index.to_u64 * AUDIO_PACKET_TICKS.to_u64
  reference = if interface1_naming
                ntp_offset = media_time * NTP_FRACTION_SCALE // Matter::Media::CmafOpusMuxer::TIMESCALE.to_u64
                Matter::Media::CmafProducerReferenceTime.new(HOST_NTP_BASE + ntp_offset, media_time)
              end
  audio_muxer.media_segment(HOST_SEGMENT_NUMBER + index.to_u32,
    media_time, AUDIO_PACKET_TICKS, packet, reference_time: reference,
    last_segment: interface1_naming && index == AUDIO_PACKET_COUNT - 1)
end
audio_track = Matter::Media::CmafDashManifest::AudioTrack.new("microphone1", 32_000_u32,
  audio_muxer.channels, HOST_SEGMENT_NUMBER, Array.new(AUDIO_PACKET_COUNT, AUDIO_SEGMENT_MS))
manifest = Matter::Media::CmafDashManifest.new("camera1", codec, 128_000_u32,
  64_u16, 64_u16, HOST_SEGMENT_NUMBER, [1000_u16], audio_track, naming).render.to_slice

certificates = TlsCert.new
certificates.request_is_case_session = true
certificates.request_fabric_index = HOST_FABRIC_INDEX
certificates.fabric_installed = ->(fabric : UInt8) { fabric == HOST_FABRIC_INDEX }
tls = TlsClient.new
tls.request_is_case_session = true
tls.request_fabric_index = HOST_FABRIC_INDEX
tls.fabric_installed = ->(fabric : UInt8) { fabric == HOST_FABRIC_INDEX }
tls.certificate_management = certificates
root_der = OpenSSL::X509::Certificate.from_pem(File.read(ca_file)).to_der
root = certificates.provision_root_certificate(TlsCert::Tlv::ProvisionRootCertificateRequest.new(root_der, nil))
  .as(TlsCert::Tlv::ProvisionRootCertificateResponse)
endpoint = tls.provision_endpoint(TlsClient::Tlv::ProvisionEndpointRequest.new(host.to_slice, port.to_u16,
  root.caid, nil, nil)).as(TlsClient::Tlv::ProvisionEndpointResponse)

push = PushAv.new
push.request_is_case_session = true
push.request_fabric_index = HOST_FABRIC_INDEX
push.fabric_installed = ->(fabric : UInt8) { fabric == HOST_FABRIC_INDEX }
push.tls_endpoint_exists = ->(fabric : UInt8, id : UInt16) do
  fabric == HOST_FABRIC_INDEX && id == endpoint.endpoint_id
end
push.video_stream_exists = ->(id : UInt16) { id == HOST_VIDEO_STREAM }
push.audio_stream_exists = ->(id : UInt16) { id == HOST_AUDIO_STREAM }
push.on_status_change = ->(_fabric : UInt8, _id : UInt16, _status : PushAv::TransportStatus) { true }
events = [] of Tuple(UInt32, UInt8?)
push.on_event_emitted = ->(_endpoint : UInt16, _cluster : UInt32, event_id : UInt32, _priority : Matter::InteractionModel::EventPriority, _data : TLV::Any, fabric : UInt8?) do
  events << {event_id, fabric}
  nil
end
cmaf = PushAv::Tlv::CmafContainerOptions.new(PushAv::CmafInterface::Interface1, 1000_u16, 500_u16)
trigger = PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Command, max_pre_roll_len: 0_u16)
options = PushAv::Tlv::TransportOptions.new(PushAv::StreamUsage::Recording, endpoint.endpoint_id,
  url, trigger, PushAv::IngestMethod::CmafIngest,
  PushAv::Tlv::ContainerOptions.new(PushAv::ContainerFormat::Cmaf, cmaf),
  video_streams: [PushAv::Tlv::VideoStream.new("camera1", HOST_VIDEO_STREAM)],
  audio_streams: [PushAv::Tlv::AudioStream.new("microphone1", HOST_AUDIO_STREAM)])
allocation = push.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
  .as(PushAv::Tlv::AllocateResponse)
connection = allocation.transport_configuration.connection_id
raise Matter::ProtocolError.new("other fabric saw Push AV allocation") if push.transport_configuration_for_host(2_u8, connection)
activation = push.set_transport_status(PushAv::Tlv::SetStatusRequest.new(connection, PushAv::TransportStatus::Active))
raise Matter::ProtocolError.new("Push AV activation failed") unless activation.success?

push.on_manual_trigger = ->(fabric : UInt8, id : UInt16, reason : PushAv::ActivationReason, _control : PushAv::Tlv::MotionTimeControl?, _metadata : Bytes?) do
  entry = push.transport_configuration_for_host(fabric, id) ||
          raise Matter::ProtocolError.new("host could not find its Push AV allocation")
  allocated = entry.transport_options || raise Matter::ProtocolError.new("Push AV allocation lost options")
  name = allocated.video_streams.try(&.first?.try(&.name)) ||
         raise Matter::ProtocolError.new("Push AV allocation has no video stream")
  audio_name = allocated.audio_streams.try(&.first?.try(&.name)) ||
               raise Matter::ProtocolError.new("Push AV allocation has no audio stream")
  context = tls.client_context_for_host(fabric, allocated.tls_endpoint_id, allocated.url) ||
            raise Matter::ProtocolError.new("Push AV TLS context missing")
  publisher = Matter::Media::CmafIngestPublisher.new(allocated.url, HOST_SESSION_NUMBER, context, naming)
  begin
    publisher.start_interface1_session if naming == Matter::Media::CmafIngestNaming::DashIfInterface1
    if naming == Matter::Media::CmafIngestNaming::DashIfInterface1
      expect_interface1_order_error("video header before MPD") do
        publisher.publish_initialization(name, initialization)
      end
      expect_interface1_order_error("video segment before MPD") do
        publisher.publish_segment(name, HOST_SEGMENT_NUMBER, segment)
      end
    end
    publisher.publish_manifest(manifest)
    if naming == Matter::Media::CmafIngestNaming::DashIfInterface1
      expect_interface1_order_error("video segment before video header") do
        publisher.publish_segment(name, HOST_SEGMENT_NUMBER, segment)
      end
      expect_interface1_order_error("audio segment before audio header") do
        publisher.publish_segment(audio_name, HOST_SEGMENT_NUMBER, audio_segments.first,
          Matter::Media::CmafIngestPublisher::TrackKind::Audio)
      end
    end
    publisher.publish_initialization(name, initialization)
    publisher.publish_initialization(audio_name, audio_initialization,
      Matter::Media::CmafIngestPublisher::TrackKind::Audio)
    raise Matter::ProtocolError.new("Push AV Begin was rejected") unless push.report_transport_begin(fabric, id, reason, HOST_SESSION_NUMBER)
    publisher.publish_segment(name, HOST_SEGMENT_NUMBER, segment)
    audio_segments.each_with_index do |audio_segment, index|
      publisher.publish_segment(audio_name, HOST_SEGMENT_NUMBER + index.to_u32, audio_segment,
        Matter::Media::CmafIngestPublisher::TrackKind::Audio)
    end
    raise Matter::ProtocolError.new("Push AV End was rejected") unless push.report_transport_end(fabric, id, HOST_SESSION_NUMBER)
  ensure
    publisher.close
  end
  true
end

control = PushAv::Tlv::MotionTimeControl.new(1_u16, 1_u16, 5_u32, 1_u16)
status = push.manually_trigger_transport(PushAv::Tlv::ManualTriggerRequest.new(connection,
  PushAv::ActivationReason::UserInitiated, control))
raise Matter::ProtocolError.new("Push AV manual trigger failed") unless status.success?
expected_events = [
  {PushAv::EVENT_PUSH_TRANSPORT_BEGIN, HOST_FABRIC_INDEX},
  {PushAv::EVENT_PUSH_TRANSPORT_END, HOST_FABRIC_INDEX},
]
raise Matter::ProtocolError.new("Push AV event sequence mismatch") unless events == expected_events
puts "Crystal Push AV uploaded H.264 and Opus CMAF media to the independent HTTPS peer"
