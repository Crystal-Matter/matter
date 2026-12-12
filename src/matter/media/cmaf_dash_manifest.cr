require "uri"
require "./cmaf_ingest_paths"

module Matter
  module Media
    # Static DASH MPD for already-muxed H.264 CMAF and optional Opus tracks. The host owns
    # capture, encoding, MP4 fragmentation and each segment's duration.
    class CmafDashManifest
      DASH_NAMESPACE   = "urn:mpeg:dash:schema:mpd:2011"
      DASH_PROFILE     = "urn:mpeg:dash:profile:isoff-live:2011"
      TIMESCALE_MS     =   1000_u32
      OPUS_SAMPLE_RATE = 48_000_u32
      UNIX_EPOCH_START = "1970-01-01T00:00:00Z"

      class AudioTrack
        getter track_name : String
        getter bandwidth : UInt32
        getter channels : UInt8
        getter first_segment : UInt32

        @segment_durations_ms : Array(UInt16)

        def segment_durations_ms : Array(UInt16)
          @segment_durations_ms.dup
        end

        def initialize(@track_name : String, @bandwidth : UInt32, @channels : UInt8,
                       @first_segment : UInt32, segment_durations_ms : Array(UInt16))
          unless @track_name.bytesize.in?(1..16) && @track_name != "." && @track_name != ".."
            raise ArgumentError.new("CMAF audio track name must be 1 to 16 bytes and cannot be a path parent")
          end
          raise ArgumentError.new("CMAF audio bandwidth must be positive") if @bandwidth.zero?
          raise ArgumentError.new("CMAF audio channels must be mono or stereo") unless @channels.in?(1_u8..2_u8)
          raise ArgumentError.new("CMAF audio first segment must be positive") if @first_segment.zero?
          raise ArgumentError.new("CMAF audio requires at least one media segment") if segment_durations_ms.empty?
          raise ArgumentError.new("CMAF audio segment duration must be positive") if segment_durations_ms.any?(&.zero?)
          if @first_segment.to_u64 + segment_durations_ms.size.to_u64 - 1_u64 > UInt32::MAX.to_u64
            raise ArgumentError.new("CMAF audio segment sequence exceeds UInt32")
          end
          @segment_durations_ms = segment_durations_ms.dup
        end
      end

      @segment_durations_ms : Array(UInt16)

      def initialize(@track_name : String, @codecs : String, @bandwidth : UInt32,
                     @width : UInt16, @height : UInt16, @first_segment : UInt32,
                     segment_durations_ms : Array(UInt16), @audio : AudioTrack? = nil,
                     @naming : CmafIngestNaming = CmafIngestNaming::SdkCompatible)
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
        if audio = @audio
          raise ArgumentError.new("CMAF audio and video track names must differ") if audio.track_name == @track_name
          video_duration = @segment_durations_ms.reduce(0_u64) { |sum, milliseconds| sum + milliseconds.to_u64 }
          audio_duration = audio.segment_durations_ms.reduce(0_u64) { |sum, milliseconds| sum + milliseconds.to_u64 }
          raise ArgumentError.new("CMAF audio and video durations must match") unless audio_duration == video_duration
        end
      end

      def render : String
        track = URI.encode_path_segment(@track_name)
        initialization = CmafIngestPaths.initialization_template(track, @naming)
        media = CmafIngestPaths.media_template(track, @naming)
        total_ms = @segment_durations_ms.reduce(0_u64) { |sum, segment_duration| sum + segment_duration.to_u64 }
        duration = "PT#{total_ms // TIMESCALE_MS.to_u64}.#{(total_ms % TIMESCALE_MS.to_u64).to_s.rjust(3, '0')}S"
        timeline = @segment_durations_ms.map { |milliseconds| %(<S d="#{milliseconds}"/>) }.join
        availability_start = @naming == CmafIngestNaming::DashIfInterface1 ? %( availabilityStartTime="#{UNIX_EPOCH_START}") : ""
        lines = [
          %(<?xml version="1.0" encoding="utf-8"?>),
          %(<MPD xmlns="#{DASH_NAMESPACE}" profiles="#{DASH_PROFILE}" type="static" mediaPresentationDuration="#{duration}" minBufferTime="PT1S"#{availability_start}>),
          %(  <Period start="PT0S">),
          %(    <AdaptationSet id="0" contentType="video" mimeType="video/mp4" segmentAlignment="true" startWithSAP="1">),
          %(      <Representation id="#{track}" codecs="#{@codecs}" bandwidth="#{@bandwidth}" width="#{@width}" height="#{@height}">),
          %(        <SegmentTemplate timescale="#{TIMESCALE_MS}" startNumber="#{@first_segment}" initialization="#{initialization}" media="#{media}">),
          %(          <SegmentTimeline>#{timeline}</SegmentTimeline>),
          %(        </SegmentTemplate>),
          %(      </Representation>),
          %(    </AdaptationSet>),
        ]
        if audio = @audio
          audio_track = URI.encode_path_segment(audio.track_name)
          audio_initialization = CmafIngestPaths.initialization_template(audio_track, @naming)
          audio_media = CmafIngestPaths.media_template(audio_track, @naming)
          audio_timeline = audio.segment_durations_ms.map { |milliseconds| %(<S d="#{milliseconds}"/>) }.join
          lines.concat([
            %(    <AdaptationSet id="1" contentType="audio" mimeType="audio/mp4" segmentAlignment="true" startWithSAP="1">),
            %(      <Representation id="#{audio_track}" codecs="opus" bandwidth="#{audio.bandwidth}" audioSamplingRate="#{OPUS_SAMPLE_RATE}">),
            %(        <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="#{audio.channels}"/>),
            %(        <SegmentTemplate timescale="#{TIMESCALE_MS}" startNumber="#{audio.first_segment}" initialization="#{audio_initialization}" media="#{audio_media}">),
            %(          <SegmentTimeline>#{audio_timeline}</SegmentTimeline>),
            %(        </SegmentTemplate>),
            %(      </Representation>),
            %(    </AdaptationSet>),
          ])
        end
        lines.concat([%(  </Period>), %(</MPD>)])
        lines.join('\n')
      end
    end
  end
end
