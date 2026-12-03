require "json"
require "../src/matter"
require "../src/matter/media/cmaf_ingest_publisher"

url = ENV.fetch("PUSH_AV_CMAF_PEER_URL")
context = OpenSSL::SSL::Context::Client.new
context.ca_certificates = ENV.fetch("PUSH_AV_CMAF_PEER_CA")
initialization = Bytes[0, 0, 0, 8, 0x66, 0x74, 0x79, 0x70]
segment = Bytes[0, 0, 0, 8, 0x6D, 0x64, 0x61, 0x74]
publisher = Matter::Media::CmafIngestPublisher.new(url, 42_u64, context)
begin
  publisher.publish_initialization("camera1", initialization)
  publisher.publish_segment("camera1", 1001_u32, segment)
ensure
  publisher.close
end

uri = URI.parse(url)
host = uri.host || raise Matter::ProtocolError.new("peer URL has no host")
port = uri.port || raise Matter::ProtocolError.new("peer URL has no port")
client = HTTP::Client.new(host, port, tls: context)
begin
  response = client.exec("GET", "/__received")
  raise Matter::TransportError.new("peer receipt unavailable") unless response.status_code == 200
  received = JSON.parse(response.body).as_a
  expected = [
    {"path" => "/publishing/session_42/camera1/camera1.init", "content_type" => "video/mp4", "body" => initialization.hexstring},
    {"path" => "/publishing/session_42/camera1/segment_1001.m4s", "content_type" => "video/iso.segment", "body" => segment.hexstring},
    {"path" => "/publishing/session_42/camera1/camera1.init", "content_type" => "video/mp4", "body" => initialization.hexstring},
    {"path" => "/publishing/session_42/camera1/segment_1001.m4s", "content_type" => "video/iso.segment", "body" => segment.hexstring},
  ]
  raise Matter::ProtocolError.new("unexpected CMAF reconnect sequence: #{received.to_json}") unless received.to_json == expected.to_json
ensure
  client.close
end
puts "CMAF ingest reconnected, resent its header and replayed the exact segment"
