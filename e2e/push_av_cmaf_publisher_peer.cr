require "json"
require "../src/matter"
require "../src/matter/media/cmaf_ingest_publisher"
require "../src/matter/media/cmaf_dash_manifest"

alias PushAv = Matter::Cluster::PushAvStreamTransport
alias TlsCert = Matter::Cluster::TlsCertificateManagement
alias TlsClient = Matter::Cluster::TlsClientManagement

HOST_FABRIC_INDEX   =   1_u8
HOST_VIDEO_STREAM   =  1_u16
HOST_SESSION_NUMBER = 43_u64

url = ENV.fetch("PUSH_AV_CMAF_PEER_URL")
ca_file = ENV.fetch("PUSH_AV_CMAF_PEER_CA")
uri = URI.parse(url)
context = OpenSSL::SSL::Context::Client.new
context.ca_certificates = ca_file

manifest = Matter::Media::CmafDashManifest.new("camera1", "avc1.42E01E", 128_000_u32,
  640_u16, 480_u16, 1001_u32, [1000_u16]).render.to_slice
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
peer_host = uri.host || raise Matter::ProtocolError.new("peer URL has no host")
peer_port = uri.port || raise Matter::ProtocolError.new("peer URL has no port")
endpoint = tls.provision_endpoint(TlsClient::Tlv::ProvisionEndpointRequest.new(peer_host.to_slice, peer_port.to_u16,
  root.caid, nil, nil)).as(TlsClient::Tlv::ProvisionEndpointResponse)
tls_endpoint_id = endpoint.endpoint_id
raise Matter::ProtocolError.new("other fabric obtained Push AV TLS context") if tls.client_context_for_host(2_u8, tls_endpoint_id, url)
raise Matter::ProtocolError.new("different host obtained Push AV TLS context") if tls.client_context_for_host(HOST_FABRIC_INDEX, tls_endpoint_id, "https://wrong.test/publishing/")
host_context = tls.client_context_for_host(HOST_FABRIC_INDEX, tls_endpoint_id, url) ||
               raise Matter::ProtocolError.new("provisioned Push AV TLS context missing")
push.tls_endpoint_exists = ->(fabric : UInt8, id : UInt16) do
  fabric == HOST_FABRIC_INDEX && id == tls_endpoint_id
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
options = PushAv::Tlv::TransportOptions.new(PushAv::StreamUsage::Recording, tls_endpoint_id,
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
  active_publisher = Matter::Media::CmafIngestPublisher.new(allocated.url, HOST_SESSION_NUMBER, host_context)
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
