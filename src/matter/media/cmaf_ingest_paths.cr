module Matter
  module Media
    # The SDK camera app uses track-specific names. DASH-IF Interface-1 instead
    # requires one shared SegmentTemplate with a RepresentationID token.
    enum CmafIngestNaming
      SdkCompatible
      DashIfInterface1
    end

    module CmafIngestPaths
      INITIALIZATION_SUFFIX = ".init"
      INITIALIZATION_NAME   = "header.init"
      SEGMENT_PREFIX        = "segment_"
      SEGMENT_SUFFIX        = ".m4s"
      REPRESENTATION_TOKEN  = "$RepresentationID$"
      NUMBER_TOKEN          = "$Number%04d$"
      SEGMENT_DIGITS        = 4

      def self.initialization_path(track : String, naming : CmafIngestNaming) : String
        filename = naming == CmafIngestNaming::DashIfInterface1 ? INITIALIZATION_NAME : "#{track}#{INITIALIZATION_SUFFIX}"
        "#{track}/#{filename}"
      end

      def self.segment_path(track : String, sequence : UInt32) : String
        "#{track}/#{SEGMENT_PREFIX}#{sequence.to_s.rjust(SEGMENT_DIGITS, '0')}#{SEGMENT_SUFFIX}"
      end

      def self.initialization_template(track : String, naming : CmafIngestNaming) : String
        naming == CmafIngestNaming::DashIfInterface1 ? "#{REPRESENTATION_TOKEN}/#{INITIALIZATION_NAME}" : initialization_path(track, naming)
      end

      def self.media_template(track : String, naming : CmafIngestNaming) : String
        prefix = naming == CmafIngestNaming::DashIfInterface1 ? REPRESENTATION_TOKEN : track
        "#{prefix}/#{SEGMENT_PREFIX}#{NUMBER_TOKEN}#{SEGMENT_SUFFIX}"
      end
    end
  end
end
