require "json"
require "../src/matter/media/cmaf_ingest_publisher"
require "../src/matter/cluster/push_av_stream_transport"

alias PushAv = Matter::Cluster::PushAvStreamTransport

HOST_FABRIC_INDEX   =   1_u8
HOST_TLS_ENDPOINT   =  1_u16
HOST_VIDEO_STREAM   =  1_u16
HOST_SESSION_NUMBER = 43_u64

url = ENV.fetch("PUSH_AV_CMAF_PEER_URL")
ca_file = ENV.fetch("PUSH_AV_CMAF_PEER_CA")
uri = URI.parse(url)
context = OpenSSL::SSL::Context::Client.new
context.ca_certificates = ca_file

manifest = %(<MPD type="static"><Period/></MPD>).to_slice
initialization = Bytes[0, 0, 0, 8, 0x66, 0x74, 0x79, 0x70]
segment = Bytes[0, 0, 0, 8, 0x6D, 0x64, 0x61, 0x74]
publisher = Matter::Media::CmafIngestPublisher.new(url, 42_u64, context)
publisher.publish_manifest(manifest)
publisher.publish_initialization("camera1", initialization)
publisher.publish_segment("camera1", 1001_u32, segment)
begin
  publisher.publish_initialization("..", initialization)
  raise Matter::ProtocolError.new("parent track name was accepted")
rescue ArgumentError
end
publisher.close

# The host resolves only its own fabric's allocation and reports Begin/End at
# the points where a real HTTPS peer accepts and completes the upload.
push = PushAv.new
push.request_is_case_session = true
push.request_fabric_index = HOST_FABRIC_INDEX
push.fabric_installed = ->(fabric : UInt8) { fabric == HOST_FABRIC_INDEX }
push.tls_endpoint_exists = ->(fabric : UInt8, id : UInt16) do
  fabric == HOST_FABRIC_INDEX && id == HOST_TLS_ENDPOINT
end
push.video_stream_exists = ->(id : UInt16) { id == HOST_VIDEO_STREAM }
push.on_status_change = ->(_fabric : UInt8, _id : UInt16, _status : PushAv::TransportStatus) { true }
events = [] of Tuple(UInt32, UInt8?)
push.on_event_emitted = ->(_endpoint : UInt16, _cluster : UInt32, event_id : UInt32, _priority : Matter::InteractionModel::EventPriority, _data : TLV::Any, fabric : UInt8?) do
  events << {event_id, fabric}
  nil
end

cmaf = PushAv::Tlv::CmafContainerOptions.new(PushAv::CmafInterface::Interface1, 1000_u16, 500_u16)
trigger = PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Command, max_pre_roll_len: 0_u16)
options = PushAv::Tlv::TransportOptions.new(PushAv::StreamUsage::Recording, HOST_TLS_ENDPOINT,
  url, trigger, PushAv::IngestMethod::CmafIngest,
  PushAv::Tlv::ContainerOptions.new(PushAv::ContainerFormat::Cmaf, cmaf),
  video_streams: [PushAv::Tlv::VideoStream.new("camera1", HOST_VIDEO_STREAM)])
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
  active_publisher = Matter::Media::CmafIngestPublisher.new(allocated.url, HOST_SESSION_NUMBER, context)
  active_publisher.publish_manifest(manifest)
  raise Matter::ProtocolError.new("Push AV Begin was rejected") unless push.report_transport_begin(fabric, id, reason, HOST_SESSION_NUMBER)
  active_publisher.publish_initialization(name, initialization)
  active_publisher.publish_segment(name, 1001_u32, segment)
  raise Matter::ProtocolError.new("Push AV End was rejected") unless push.report_transport_end(fabric, id, HOST_SESSION_NUMBER)
  active_publisher.close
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

host = uri.host || raise Matter::ProtocolError.new("peer URL has no host")
port = uri.port || raise Matter::ProtocolError.new("peer URL has no port")
client = HTTP::Client.new(host, port, tls: context)
response = client.exec("GET", "/__received")
raise Matter::TransportError.new("peer receipt unavailable") unless response.status_code == 200
received = JSON.parse(response.body).as_a
expected = [
  {"path" => "/publishing/session_42/index.mpd", "content_type" => "application/dash+xml", "body" => manifest.hexstring},
  {"path" => "/publishing/session_42/camera1/camera1.init", "content_type" => "video/mp4", "body" => initialization.hexstring},
  {"path" => "/publishing/session_42/camera1/segment_1001.m4s", "content_type" => "video/iso.segment", "body" => segment.hexstring},
  {"path" => "/publishing/session_43/index.mpd", "content_type" => "application/dash+xml", "body" => manifest.hexstring},
  {"path" => "/publishing/session_43/camera1/camera1.init", "content_type" => "video/mp4", "body" => initialization.hexstring},
  {"path" => "/publishing/session_43/camera1/segment_1001.m4s", "content_type" => "video/iso.segment", "body" => segment.hexstring},
]
raise Matter::ProtocolError.new("peer received #{received.to_json}") unless received.to_json == expected.to_json
puts "Independent HTTPS peer received direct and manual-triggered Push AV CMAF uploads with scoped Begin/End"
