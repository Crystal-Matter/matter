require "io/memory"
require "./cmaf_bitrate"
require "./cmaf_producer_reference_time"

module Matter
  module Media
    # Writes a single AVC track as CMAF initialization and independent media
    # fragments. The caller supplies encoded NAL units, SPS/PPS, and timestamps;
    # capture and H.264 encoding belong to the host.
    class CmafH264Muxer
      TIMESCALE                    = 90_000_u32
      TRACK_ID                     =      1_u32
      SAMPLE_DESCRIPTION_ID        =      1_u32
      NEXT_TRACK_ID                =      2_u32
      SAMPLE_ENTRY_DATA_REFERENCE  =      1_u16
      AVC_NAL_LENGTH_BYTES         =          4
      MAX_AVC_PARAMETER_SET_BYTES  =     65_535
      MAX_AVC_NAL_BYTES            = UInt32::MAX
      TFHD_DEFAULT_BASE_IS_MOOF    =   0x020000_u32
      TRUN_DATA_OFFSET_AND_SAMPLE  =   0x000701_u32
      SAMPLE_IS_NON_DEPENDENT      = 0x02000000_u32
      SAMPLE_IS_DEPENDENT_NON_SYNC = 0x01010000_u32
      MOVIE_TRACK_ENABLED_FLAGS    =   0x000007_u32
      SELF_CONTAINED_DATA_FLAGS    =   0x000001_u32
      VIDEO_MEDIA_HEADER_FLAGS     =   0x000001_u32
      H264_SPS_NAL_TYPE            =           7_u8
      H264_PPS_NAL_TYPE            =           8_u8
      H264_IDR_NAL_TYPE            =           5_u8
      NAL_TYPE_MASK                =        0x1F_u8
      AVC_CONFIGURATION_VERSION    =           1_u8
      AVC_LENGTH_SIZE_FIELD        =        0xFF_u8
      AVC_SPS_COUNT_FIELD          =        0xE1_u8
      AVC_PPS_COUNT                =           1_u8
      MEDIA_LANGUAGE_UNDEFINED     =     0x55C4_u16
      FIXED_ONE                    = 0x00010000_u32
      MATRIX_BOTTOM_RIGHT          = 0x40000000_u32
      VIDEO_RESOLUTION             = 0x00480000_u32
      VIDEO_DEPTH                  =     0x0018_u16
      VIDEO_PREDEFINED             =     0xFFFF_u16
      MP4_BOX_HEADER_BYTES         =              8
      LAST_SEGMENT_BRAND           = "lmsg"

      getter width : UInt16
      getter height : UInt16

      struct Sample
        getter duration : UInt32
        getter nals : Array(Bytes)

        def initialize(@duration : UInt32, @nals : Array(Bytes)); end
      end

      @sps : Bytes
      @pps : Bytes
      @bitrate : CmafBitrate?

      def initialize(@width : UInt16, @height : UInt16, sps : Bytes, pps : Bytes,
                     *, @bitrate : CmafBitrate? = nil)
        raise ArgumentError.new("CMAF video dimensions must be positive") if width.zero? || height.zero?
        validate_parameter_set(sps, H264_SPS_NAL_TYPE)
        validate_parameter_set(pps, H264_PPS_NAL_TYPE)
        @sps = sps.dup
        @pps = pps.dup
      end

      def initialization_segment : Bytes
        output = IO::Memory.new
        write_box(output, "ftyp") do |io|
          io.write("iso6".to_slice)
          write_u32(io, 0_u32)
          %w[iso6 cmfc mp41].each { |brand| io.write(brand.to_slice) }
        end
        write_box(output, "moov") do |moov|
          write_movie_header(moov)
          write_track(moov)
          write_box(moov, "mvex") do |mvex|
            write_box(mvex, "trex") do |trex|
              write_full_box_header(trex)
              write_u32(trex, TRACK_ID)
              write_u32(trex, SAMPLE_DESCRIPTION_ID)
              3.times { write_u32(trex, 0_u32) }
            end
          end
        end
        output.to_slice.dup
      end

      # Convenience overload for one independently decodable access unit.
      # NAL units omit Annex B start codes; the muxer writes AVCC prefixes.
      def media_segment(sequence : UInt32, decode_time : UInt64, duration : UInt32,
                        nals : Array(Bytes), *, reference_time : CmafProducerReferenceTime? = nil,
                        last_segment : Bool = false) : Bytes
        media_segment(sequence, decode_time, [Sample.new(duration, nals)],
          reference_time: reference_time, last_segment: last_segment)
      end

      # Each sample is one AVC access unit. The first sample must be an IDR;
      # later samples may be dependent pictures in the same CMAF fragment.
      def media_segment(sequence : UInt32, decode_time : UInt64,
                        samples : Array(Sample), *, reference_time : CmafProducerReferenceTime? = nil,
                        last_segment : Bool = false) : Bytes
        raise ArgumentError.new("CMAF fragment sequence must be positive") if sequence.zero?
        raise ArgumentError.new("CMAF fragment needs at least one sample") if samples.empty?
        raise ArgumentError.new("CMAF fragment needs an IDR first sample") unless samples.first.nals.any? { |nal| nal_type(nal) == H264_IDR_NAL_TYPE }
        raise ArgumentError.new("CMAF fragment has too many samples") if samples.size.to_u64 > UInt32::MAX.to_u64
        payload_buffer = IO::Memory.new
        entries = [] of Tuple(UInt32, UInt32, UInt32)
        samples.each do |sample|
          raise ArgumentError.new("CMAF sample duration must be positive") if sample.duration.zero?
          raise ArgumentError.new("CMAF sample needs NAL units") if sample.nals.empty?
          raise ArgumentError.new("CMAF NAL units must be nonempty") if sample.nals.any?(&.empty?)
          sample_start = payload_buffer.size
          sample.nals.each do |nal|
            raise ArgumentError.new("CMAF NAL unit exceeds AVCC length") if nal.size.to_u64 > MAX_AVC_NAL_BYTES.to_u64
            write_u32(payload_buffer, nal.size.to_u32)
            payload_buffer.write(nal)
          end
          sample_size = payload_buffer.size - sample_start
          raise ArgumentError.new("CMAF sample exceeds AVCC length") if sample_size.to_u64 > UInt32::MAX.to_u64
          flags = sample.nals.any? { |nal| nal_type(nal) == H264_IDR_NAL_TYPE } ? SAMPLE_IS_NON_DEPENDENT : SAMPLE_IS_DEPENDENT_NON_SYNC
          entries << {sample.duration, sample_size.to_u32, flags}
        end
        payload = payload_buffer.to_slice
        raise ArgumentError.new("CMAF sample exceeds box capacity") if payload.size.to_u64 > UInt32::MAX.to_u64 - MP4_BOX_HEADER_BYTES
        moof = movie_fragment(sequence, decode_time, entries, 0_u32)
        moof = movie_fragment(sequence, decode_time, entries,
          (moof.size + MP4_BOX_HEADER_BYTES).to_u32)
        output = IO::Memory.new
        write_box(output, "styp") do |io|
          io.write("cmfs".to_slice)
          write_u32(io, 0_u32)
          %w[cmfs iso6].each { |brand| io.write(brand.to_slice) }
          io.write(LAST_SEGMENT_BRAND.to_slice) if last_segment
        end
        reference_time.write_to(output, TRACK_ID) if reference_time
        output.write(moof)
        write_box(output, "mdat", &.write(payload))
        output.to_slice.dup
      end

      private def movie_fragment(sequence : UInt32, decode_time : UInt64,
                                 entries : Array(Tuple(UInt32, UInt32, UInt32)), data_offset : UInt32) : Bytes
        output = IO::Memory.new
        write_box(output, "moof") do |moof|
          write_box(moof, "mfhd") do |mfhd|
            write_full_box_header(mfhd)
            write_u32(mfhd, sequence)
          end
          write_box(moof, "traf") do |traf|
            write_box(traf, "tfhd") do |tfhd|
              write_full_box_header(tfhd, flags: TFHD_DEFAULT_BASE_IS_MOOF)
              write_u32(tfhd, TRACK_ID)
            end
            write_box(traf, "tfdt") do |tfdt|
              write_full_box_header(tfdt, version: 1_u8)
              write_u64(tfdt, decode_time)
            end
            write_box(traf, "trun") do |trun|
              write_full_box_header(trun, flags: TRUN_DATA_OFFSET_AND_SAMPLE)
              write_u32(trun, entries.size.to_u32)
              write_u32(trun, data_offset)
              entries.each do |duration, sample_size, flags|
                write_u32(trun, duration)
                write_u32(trun, sample_size)
                write_u32(trun, flags)
              end
            end
          end
        end
        output.to_slice.dup
      end

      private def write_movie_header(parent : IO::Memory) : Nil
        write_box(parent, "mvhd") do |io|
          write_full_box_header(io)
          2.times { write_u32(io, 0_u32) }
          write_u32(io, TIMESCALE)
          write_u32(io, 0_u32)
          write_u32(io, FIXED_ONE)
          write_u16(io, 0x0100_u16)
          write_u16(io, 0_u16)
          2.times { write_u32(io, 0_u32) }
          write_matrix(io)
          6.times { write_u32(io, 0_u32) }
          write_u32(io, NEXT_TRACK_ID)
        end
      end

      private def write_track(parent : IO::Memory) : Nil
        write_box(parent, "trak") do |trak|
          write_box(trak, "tkhd") do |tkhd|
            write_full_box_header(tkhd, flags: MOVIE_TRACK_ENABLED_FLAGS)
            2.times { write_u32(tkhd, 0_u32) }
            write_u32(tkhd, TRACK_ID)
            4.times { write_u32(tkhd, 0_u32) }
            4.times { write_u16(tkhd, 0_u16) }
            write_matrix(tkhd)
            write_u32(tkhd, width.to_u32 << 16)
            write_u32(tkhd, height.to_u32 << 16)
          end
          write_box(trak, "mdia") do |mdia|
            write_box(mdia, "mdhd") do |mdhd|
              write_full_box_header(mdhd)
              2.times { write_u32(mdhd, 0_u32) }
              write_u32(mdhd, TIMESCALE)
              write_u32(mdhd, 0_u32)
              write_u16(mdhd, MEDIA_LANGUAGE_UNDEFINED)
              write_u16(mdhd, 0_u16)
            end
            write_box(mdia, "hdlr") do |hdlr|
              write_full_box_header(hdlr)
              write_u32(hdlr, 0_u32)
              hdlr.write("vide".to_slice)
              3.times { write_u32(hdlr, 0_u32) }
              hdlr.write("VideoHandler\0".to_slice)
            end
            write_media_info(mdia)
          end
        end
      end

      private def write_media_info(parent : IO::Memory) : Nil
        write_box(parent, "minf") do |minf|
          write_box(minf, "vmhd") do |vmhd|
            write_full_box_header(vmhd, flags: VIDEO_MEDIA_HEADER_FLAGS)
            4.times { write_u16(vmhd, 0_u16) }
          end
          write_box(minf, "dinf") do |dinf|
            write_box(dinf, "dref") do |dref|
              write_full_box_header(dref)
              write_u32(dref, 1_u32)
              write_box(dref, "url ") { |url| write_full_box_header(url, flags: SELF_CONTAINED_DATA_FLAGS) }
            end
          end
          write_box(minf, "stbl") do |stbl|
            write_sample_description(stbl)
            %w[stts stsc].each do |name|
              write_box(stbl, name) do |table|
                write_full_box_header(table)
                write_u32(table, 0_u32)
              end
            end
            write_box(stbl, "stsz") do |stsz|
              write_full_box_header(stsz)
              2.times { write_u32(stsz, 0_u32) }
            end
            write_box(stbl, "stco") do |stco|
              write_full_box_header(stco)
              write_u32(stco, 0_u32)
            end
          end
        end
      end

      private def write_sample_description(parent : IO::Memory) : Nil
        write_box(parent, "stsd") do |stsd|
          write_full_box_header(stsd)
          write_u32(stsd, 1_u32)
          write_box(stsd, "avc1") do |avc1|
            avc1.write(Bytes.new(6, 0_u8))
            write_u16(avc1, SAMPLE_ENTRY_DATA_REFERENCE)
            avc1.write(Bytes.new(16, 0_u8))
            write_u16(avc1, width)
            write_u16(avc1, height)
            2.times { write_u32(avc1, VIDEO_RESOLUTION) }
            write_u32(avc1, 0_u32)
            write_u16(avc1, 1_u16)
            avc1.write(Bytes.new(32, 0_u8))
            write_u16(avc1, VIDEO_DEPTH)
            write_u16(avc1, VIDEO_PREDEFINED)
            write_box(avc1, "avcC") do |configuration|
              configuration.write_byte(AVC_CONFIGURATION_VERSION)
              configuration.write_byte(@sps[1])
              configuration.write_byte(@sps[2])
              configuration.write_byte(@sps[3])
              configuration.write_byte(AVC_LENGTH_SIZE_FIELD)
              configuration.write_byte(AVC_SPS_COUNT_FIELD)
              write_u16(configuration, @sps.size.to_u16)
              configuration.write(@sps)
              configuration.write_byte(AVC_PPS_COUNT)
              write_u16(configuration, @pps.size.to_u16)
              configuration.write(@pps)
            end
            if bitrate = @bitrate
              write_box(avc1, "btrt") do |box|
                write_u32(box, bitrate.buffer_size)
                write_u32(box, bitrate.maximum)
                write_u32(box, bitrate.average)
              end
            end
          end
        end
      end

      private def write_matrix(io : IO::Memory) : Nil
        [FIXED_ONE, 0_u32, 0_u32, 0_u32, FIXED_ONE, 0_u32,
         0_u32, 0_u32, MATRIX_BOTTOM_RIGHT].each { |entry| write_u32(io, entry) }
      end

      private def validate_parameter_set(bytes : Bytes, type : UInt8) : Nil
        if bytes.size < 4 || bytes.size > MAX_AVC_PARAMETER_SET_BYTES || nal_type(bytes) != type
          raise ArgumentError.new("CMAF AVC parameter set is invalid")
        end
      end

      private def nal_type(bytes : Bytes) : UInt8
        return 0_u8 if bytes.empty?
        bytes[0] & NAL_TYPE_MASK
      end

      private def write_box(parent : IO::Memory, type : String, & : IO::Memory ->) : Nil
        payload = IO::Memory.new
        yield payload
        size = payload.size.to_u64 + MP4_BOX_HEADER_BYTES
        raise ArgumentError.new("CMAF box exceeds 32-bit size") if size > UInt32::MAX
        write_u32(parent, size.to_u32)
        parent.write(type.to_slice)
        parent.write(payload.to_slice)
      end

      private def write_full_box_header(io : IO::Memory, version : UInt8 = 0_u8,
                                        flags : UInt32 = 0_u32) : Nil
        io.write_byte(version)
        io.write_byte(((flags >> 16) & 0xFF_u32).to_u8)
        io.write_byte(((flags >> 8) & 0xFF_u32).to_u8)
        io.write_byte((flags & 0xFF_u32).to_u8)
      end

      private def write_u16(io : IO::Memory, value : UInt16) : Nil
        io.write_bytes(value, IO::ByteFormat::BigEndian)
      end

      private def write_u32(io : IO::Memory, value : UInt32) : Nil
        io.write_bytes(value, IO::ByteFormat::BigEndian)
      end

      private def write_u64(io : IO::Memory, value : UInt64) : Nil
        io.write_bytes(value, IO::ByteFormat::BigEndian)
      end
    end
  end
end
