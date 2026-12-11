module Matter
  module Media
    # Host-supplied decoder buffer size (bytes) and track bitrates (bits/s)
    # for the ISO BMFF btrt sample-entry box.
    struct CmafBitrate
      getter buffer_size : UInt32
      getter maximum : UInt32
      getter average : UInt32

      def initialize(@buffer_size : UInt32, @maximum : UInt32, @average : UInt32)
        if @buffer_size.zero? || @average.zero? || @maximum < @average
          raise ArgumentError.new("CMAF bitrate requires a positive buffer and average no greater than maximum")
        end
      end
    end
  end
end
