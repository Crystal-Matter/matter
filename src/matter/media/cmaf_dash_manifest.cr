require "uri"

module Matter
  module Media
    # Static DASH MPD for one already-muxed H.264 CMAF track. The host owns
    # capture, encoding, MP4 fragmentation and each segment's duration.
    class CmafDashManifest
      DASH_NAMESPACE = "urn:mpeg:dash:schema:mpd:2011"
      DASH_PROFILE   = "urn:mpeg:dash:profile:isoff-live:2011"
      TIMESCALE_MS   = 1000_u32

      @segment_durations_ms : Array(UInt16)

      def initialize(@track_name : String, @codecs : String, @bandwidth : UInt32,
                     @width : UInt16, @height : UInt16, @first_segment : UInt32,
                     segment_durations_ms : Array(UInt16))
        unless @track_name.bytesize.in?(1..16) && @track_name != "." && @track_name != ".."
          raise ArgumentError.new("CMAF track name must be 1 to 16 bytes and cannot be a path parent")
        end
        unless @codecs.matches?(/\Aavc1\.[0-9A-Fa-f]{6}\z/)
          raise ArgumentError.new("CMAF video codec must be an H.264 avc1 profile")
        end
        raise ArgumentError.new("CMAF video dimensions and bandwidth must be positive") if @width.zero? || @height.zero? || @bandwidth.zero?
        raise ArgumentError.new("CMAF first segment must be positive") if @first_segment.zero?
        raise ArgumentError.new("CMAF requires at least one media segment") if segment_durations_ms.empty?
        raise ArgumentError.new("CMAF segment duration must be positive") if segment_durations_ms.any?(&.zero?)
        if @first_segment.to_u64 + segment_durations_ms.size.to_u64 - 1_u64 > UInt32::MAX.to_u64
          raise ArgumentError.new("CMAF media segment sequence exceeds UInt32")
        end
        @segment_durations_ms = segment_durations_ms.dup
      end

      def render : String
        track = URI.encode_path_segment(@track_name)
        total_ms = @segment_durations_ms.reduce(0_u64) { |sum, segment_duration| sum + segment_duration.to_u64 }
        duration = "PT#{total_ms // TIMESCALE_MS.to_u64}.#{(total_ms % TIMESCALE_MS.to_u64).to_s.rjust(3, '0')}S"
        timeline = @segment_durations_ms.map { |milliseconds| %(<S d="#{milliseconds}"/>) }.join
        [
          %(<?xml version="1.0" encoding="utf-8"?>),
          %(<MPD xmlns="#{DASH_NAMESPACE}" profiles="#{DASH_PROFILE}" type="static" mediaPresentationDuration="#{duration}" minBufferTime="PT1S">),
          %(  <Period start="PT0S">),
          %(    <AdaptationSet id="0" contentType="video" mimeType="video/mp4" segmentAlignment="true" startWithSAP="1">),
          %(      <Representation id="#{track}" codecs="#{@codecs}" bandwidth="#{@bandwidth}" width="#{@width}" height="#{@height}">),
          %(        <SegmentTemplate timescale="#{TIMESCALE_MS}" startNumber="#{@first_segment}" initialization="#{track}/#{track}.init" media="#{track}/segment_$Number%04d$.m4s">),
          %(          <SegmentTimeline>#{timeline}</SegmentTimeline>),
          %(        </SegmentTemplate>),
          %(      </Representation>),
          %(    </AdaptationSet>),
          %(  </Period>),
          %(</MPD>),
        ].join('\n')
      end
    end
  end
end
