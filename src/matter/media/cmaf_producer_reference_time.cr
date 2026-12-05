require "io/memory"

module Matter
  module Media
    # Host-supplied wall-clock/media-time pair for an Interface-1 CMAF prft box.
    # The NTP timestamp uses the 1900 epoch with 32-bit seconds and fractions;
    # media_time uses the muxed track's timescale. The host owns synchronization.
    struct CmafProducerReferenceTime
      BOX_SIZE          = 32_u32
      BOX_TYPE          = "prft"
      VERSION_AND_FLAGS = 0x01000000_u32

      getter ntp_timestamp : UInt64
      getter media_time : UInt64

      def initialize(@ntp_timestamp : UInt64, @media_time : UInt64); end

      def write_to(io : IO::Memory, track_id : UInt32) : Nil
        io.write_bytes(BOX_SIZE, IO::ByteFormat::BigEndian)
        io.write(BOX_TYPE.to_slice)
        io.write_bytes(VERSION_AND_FLAGS, IO::ByteFormat::BigEndian)
        io.write_bytes(track_id, IO::ByteFormat::BigEndian)
        io.write_bytes(@ntp_timestamp, IO::ByteFormat::BigEndian)
        io.write_bytes(@media_time, IO::ByteFormat::BigEndian)
      end
    end
  end
end
