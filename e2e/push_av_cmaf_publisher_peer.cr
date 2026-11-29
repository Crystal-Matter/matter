require "json"
require "../src/matter/media/cmaf_ingest_publisher"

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
]
raise Matter::ProtocolError.new("peer received #{received.to_json}") unless received.to_json == expected.to_json
puts "Independent HTTPS peer received manifest, initialization and media segment with expected paths, types and bytes"
