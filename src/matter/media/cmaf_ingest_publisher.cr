require "http/client"
require "uri"
require "../error"
require "./cmaf_ingest_paths"

module Matter
  module Media
    # Uploads already-muxed CMAF Interface-1 data to a Push AV publishing point.
    # Capture, encoding, and fragment muxing belong to the host application.
    class CmafIngestPublisher
      MANIFEST_NAME                     = "index.mpd"
      INITIALIZATION_SUFFIX             = CmafIngestPaths::INITIALIZATION_SUFFIX
      SEGMENT_PREFIX                    = CmafIngestPaths::SEGMENT_PREFIX
      SEGMENT_SUFFIX                    = CmafIngestPaths::SEGMENT_SUFFIX
      MANIFEST_CONTENT_TYPE             = "application/dash+xml"
      INITIALIZATION_CONTENT_TYPE       = "video/mp4"
      SEGMENT_CONTENT_TYPE              = "video/iso.segment"
      AUDIO_INITIALIZATION_CONTENT_TYPE = "audio/mp4"
      AUDIO_SEGMENT_CONTENT_TYPE        = "audio/iso.segment"

      enum TrackKind
        Video
        Audio
      end

      @client : HTTP::Client
      @base_path : String
      @host : String
      @port : Int32
      @tls : OpenSSL::SSL::Context::Client
      @initializations = {} of String => Tuple(String, Bytes)
      @session_started = false

      def initialize(base_url : String, @session_number : UInt64,
                     tls : OpenSSL::SSL::Context::Client,
                     @naming : CmafIngestNaming = CmafIngestNaming::SdkCompatible)
        uri = begin
          URI.parse(base_url)
        rescue ex : URI::Error
          raise ArgumentError.new("CMAF publishing point URL is invalid: #{ex.message}")
        end
        host = uri.host || raise ArgumentError.new("CMAF publishing point requires a host")
        if uri.scheme != "https" || host.empty? || !uri.path.ends_with?("/") ||
           !uri.query.nil? || !uri.fragment.nil? || !uri.user.nil? || !uri.password.nil?
          raise ArgumentError.new("CMAF publishing point must be an HTTPS base URL ending in /")
        end
        @base_path = uri.path
        @host = host
        @port = uri.port || 443
        @tls = tls
        @client = new_client
      end

      def close : Nil
        @client.close
      end

      # DASH-IF Ingest Interface-1 §6.2(1): send an empty first request to the
      # publishing point before the MPD and track headers. The SDK-compatible
      # default does not require this call.
      def start_interface1_session : Nil
        return if @session_started
        path = @base_path
        put(path, nil, Bytes.new(0))
        @session_started = true
      rescue ex : IO::Error | OpenSSL::Error
        raise TransportError.new("CMAF ingest session probe failed for #{path}: #{ex.message}", cause: ex)
      end

      def publish_manifest(data : Bytes) : Nil
        ensure_interface1_started
        upload(MANIFEST_NAME, MANIFEST_CONTENT_TYPE, data)
      end

      def publish_initialization(track : String, data : Bytes, kind : TrackKind = TrackKind::Video) : Nil
        ensure_interface1_started
        name = encoded_track(track)
        content_type = kind.audio? ? AUDIO_INITIALIZATION_CONTENT_TYPE : INITIALIZATION_CONTENT_TYPE
        suffix = CmafIngestPaths.initialization_path(name, @naming)
        @initializations.delete(name)
        upload(suffix, content_type, data)
        @initializations[name] = {content_type, data.dup}
      end

      def publish_segment(track : String, sequence : UInt32, data : Bytes, kind : TrackKind = TrackKind::Video) : Nil
        ensure_interface1_started
        raise ArgumentError.new("CMAF segment sequence must be positive") if sequence.zero?
        name = encoded_track(track)
        content_type = kind.audio? ? AUDIO_SEGMENT_CONTENT_TYPE : SEGMENT_CONTENT_TYPE
        suffix = CmafIngestPaths.segment_path(name, sequence)
        upload(suffix, content_type, data, recovery_header: name)
      end

      private def encoded_track(track : String) : String
        unless track.bytesize.in?(1..16) && track != "." && track != ".."
          raise ArgumentError.new("CMAF track name must be 1 to 16 bytes and cannot be a path parent")
        end
        URI.encode_path_segment(track)
      end

      private def ensure_interface1_started : Nil
        if @naming == CmafIngestNaming::DashIfInterface1 && !@session_started
          raise ArgumentError.new("DASH-IF Interface-1 session must start before CMAF objects are uploaded")
        end
      end

      private def new_client : HTTP::Client
        client = HTTP::Client.new(@host, @port, tls: @tls)
        client.connect_timeout = 10
        client.read_timeout = 30
        client.write_timeout = 30
        client
      end

      private def upload(suffix : String, content_type : String, data : Bytes,
                         recovery_header : String? = nil) : Nil
        path = "#{@base_path}session_#{@session_number}/#{suffix}"
        begin
          put(path, content_type, data)
        rescue IO::Error
          # A response can be lost after the peer accepted the segment. Repeat
          # the same PUT only after opening a new connection and re-sending the
          # track's CMAF header, as required by Interface-1 recovery.
          @client.close
          @client = new_client
          if recovery_header
            header = @initializations[recovery_header]?
            raise TransportError.new("CMAF ingest cannot recover #{path} without its initialization") unless header
            header_type, header_data = header
            header_path = "#{@base_path}session_#{@session_number}/#{CmafIngestPaths.initialization_path(recovery_header, @naming)}"
            put(header_path, header_type, header_data)
          end
          put(path, content_type, data)
        end
      rescue ex : IO::Error | OpenSSL::Error
        raise TransportError.new("CMAF ingest upload failed for #{path}: #{ex.message}", cause: ex)
      end

      private def put(path : String, content_type : String?, data : Bytes) : Nil
        headers = HTTP::Headers.new
        headers["Content-Type"] = content_type if content_type
        response = @client.exec("PUT", path, headers, data)
        return if response.status_code.in?(200..299)
        raise TransportError.new("CMAF ingest rejected #{path} with HTTP #{response.status_code}")
      end
    end
  end
end
