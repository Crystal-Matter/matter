require "json"
require "../src/matter"
require "../src/matter/media/cmaf_ingest_publisher"

url = ENV.fetch("PUSH_AV_CMAF_PEER_URL")
context = OpenSSL::SSL::Context::Client.new
context.ca_certificates = ENV.fetch("PUSH_AV_CMAF_PEER_CA")
initialization = Bytes[0, 0, 0, 8, 0x66, 0x74, 0x79, 0x70]
segment = Bytes[0, 0, 0, 8, 0x6D, 0x64, 0x61, 0x74]
manifest = "<MPD/>".to_slice
interface1 = Matter::Media::CmafIngestNaming::DashIfInterface1

[
  {42_u64, interface1, nil},
  {43_u64, interface1, 412},
  {44_u64, interface1, 403},
  {45_u64, Matter::Media::CmafIngestNaming::SdkCompatible, 412},
].each do |session_number, naming, expected_error|
  publishing_url = naming == interface1 ? "#{url}session_#{session_number}/" : url
  publisher = Matter::Media::CmafIngestPublisher.new(publishing_url, session_number, context, naming)
  begin
    publisher.start_interface1_session if naming == interface1
    publisher.publish_manifest(manifest) if naming == interface1
    publisher.publish_initialization("camera1", initialization)
    if expected_error
      begin
        publisher.publish_segment("camera1", 1001_u32, segment)
        raise Matter::ProtocolError.new("session #{session_number} accepted a rejected segment")
      rescue ex : Matter::Media::CmafIngestPublisher::HttpResponseError
        raise ex unless ex.status_code == expected_error
      end
    else
      publisher.publish_segment("camera1", 1001_u32, segment)
    end
  ensure
    publisher.close
  end
end

uri = URI.parse(url)
host = uri.host || raise Matter::ProtocolError.new("peer URL has no host")
port = uri.port || raise Matter::ProtocolError.new("peer URL has no port")
client = HTTP::Client.new(host, port, tls: context)
begin
  response = client.exec("GET", "/__received")
  raise Matter::TransportError.new("peer receipt unavailable") unless response.status_code == 200
  received = JSON.parse(response.body).as_a
  expected = [] of Hash(String, String?)
  {42_u64, 43_u64, 44_u64, 45_u64}.each do |session_number|
    publishing_path = "/publishing/session_#{session_number}/"
    expected << {"path" => publishing_path, "content_type" => nil, "body" => ""} unless session_number == 45_u64
    if session_number != 45_u64
      expected << {"path" => "#{publishing_path}index.mpd", "content_type" => "application/dash+xml", "body" => manifest.hexstring} of String => String?
    end
    base = "/publishing/session_#{session_number}/camera1/"
    header_name = session_number == 45_u64 ? "camera1.init" : "header.init"
    header = {"path" => "#{base}#{header_name}", "content_type" => "video/mp4", "body" => initialization.hexstring} of String => String?
    media = {"path" => "#{base}segment_1001.m4s", "content_type" => "video/iso.segment", "body" => segment.hexstring} of String => String?
    expected << header
    expected << media
    if session_number == 42_u64 || session_number == 43_u64
      expected << header
      expected << media
    end
  end
  raise Matter::ProtocolError.new("unexpected CMAF HTTP recovery sequence: #{received.to_json}") unless received == JSON.parse(expected.to_json).as_a
ensure
  client.close
end
puts "CMAF Interface-1 replayed only 412 segments once; 403 and SDK rejections remained terminal"
