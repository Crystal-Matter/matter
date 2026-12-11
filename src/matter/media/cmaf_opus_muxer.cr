require "io/memory"
require "./cmaf_bitrate"
require "./cmaf_producer_reference_time"

module Matter
  module Media
    # Writes one Opus audio track as CMAF initialization and media fragments.
    # The host supplies an OpusHead and encoded packets; capture and
    # encoding belong to the host application.
    class CmafOpusMuxer
      TIMESCALE                   = 48_000_u32
      TRACK_ID                    =      1_u32
      SAMPLE_DESCRIPTION_ID       =      1_u32
      NEXT_TRACK_ID               =      2_u32
      SAMPLE_ENTRY_DATA_REFERENCE =      1_u16
      OPUS_HEAD_BYTES             =         19
      OPUS_HEAD_MAGIC             = "OpusHead"
      OPUS_HEAD_VERSION           =           1_u8
      OPUS_HEAD_VERSION_OFFSET    =              8
      OPUS_HEAD_CHANNEL_OFFSET    =              9
      OPUS_HEAD_PRE_SKIP_OFFSET   =             10
      OPUS_HEAD_RATE_OFFSET       =             12
      OPUS_HEAD_GAIN_OFFSET       =             16
      OPUS_HEAD_MAPPING_OFFSET    =             18
      MIN_CHANNEL_COUNT           =           1_u8
      MAX_CHANNEL_COUNT           =           2_u8
      CHANNEL_MAPPING_FAMILY_ZERO =           0_u8
      DOPS_VERSION                =           0_u8
      AUDIO_SAMPLE_SIZE_BITS      =         16_u16
      TFHD_DEFAULT_BASE_IS_MOOF   =   0x020000_u32
      TRUN_DATA_OFFSET_AND_SAMPLE =   0x000301_u32
      MOVIE_TRACK_ENABLED_FLAGS   =   0x000007_u32
      SELF_CONTAINED_DATA_FLAGS   =   0x000001_u32
      MEDIA_LANGUAGE_UNDEFINED    =     0x55C4_u16
      FIXED_ONE                   = 0x00010000_u32
      FULL_VOLUME                 =     0x0100_u16
      MATRIX_BOTTOM_RIGHT         = 0x40000000_u32
      MP4_BOX_HEADER_BYTES        =              8
      LAST_SEGMENT_BRAND          = "lmsg"

      getter channels : UInt8
      getter pre_skip : UInt16
      getter input_sample_rate : UInt32
      getter output_gain : Int16

      @bitrate : CmafBitrate?

      struct Sample
        getter duration : UInt32
        getter packet : Bytes

        def initialize(@duration : UInt32, @packet : Bytes); end
      end

      def initialize(opus_head : Bytes, *, @bitrate : CmafBitrate? = nil)
        unless opus_head.size == OPUS_HEAD_BYTES && opus_head[0, OPUS_HEAD_MAGIC.bytesize] == OPUS_HEAD_MAGIC.to_slice &&
               opus_head[OPUS_HEAD_VERSION_OFFSET] == OPUS_HEAD_VERSION &&
               opus_head[OPUS_HEAD_CHANNEL_OFFSET].in?(MIN_CHANNEL_COUNT..MAX_CHANNEL_COUNT) &&
               opus_head[OPUS_HEAD_MAPPING_OFFSET] == CHANNEL_MAPPING_FAMILY_ZERO
          raise ArgumentError.new("CMAF supports only mono or stereo mapping-family-zero OpusHead")
        end
        @channels = opus_head[OPUS_HEAD_CHANNEL_OFFSET]
        @pre_skip = IO::ByteFormat::LittleEndian.decode(UInt16, opus_head[OPUS_HEAD_PRE_SKIP_OFFSET, 2])
        @input_sample_rate = IO::ByteFormat::LittleEndian.decode(UInt32, opus_head[OPUS_HEAD_RATE_OFFSET, 4])
        @output_gain = IO::ByteFormat::LittleEndian.decode(Int16, opus_head[OPUS_HEAD_GAIN_OFFSET, 2])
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

      # Convenience overload for one Opus packet. Duration is in 48 kHz ticks.
      def media_segment(sequence : UInt32, decode_time : UInt64, duration : UInt32,
                        packet : Bytes, *, reference_time : CmafProducerReferenceTime? = nil,
                        last_segment : Bool = false) : Bytes
        media_segment(sequence, decode_time, [Sample.new(duration, packet)],
          reference_time: reference_time, last_segment: last_segment)
      end

      # Packets are written in decode order with one duration per sample.
      def media_segment(sequence : UInt32, decode_time : UInt64,
                        samples : Array(Sample), *, reference_time : CmafProducerReferenceTime? = nil,
                        last_segment : Bool = false) : Bytes
        raise ArgumentError.new("CMAF fragment sequence must be positive") if sequence.zero?
        raise ArgumentError.new("CMAF fragment needs at least one sample") if samples.empty?
        raise ArgumentError.new("CMAF fragment has too many samples") if samples.size.to_u64 > UInt32::MAX.to_u64
        payload_size = 0_u64
        entries = [] of Tuple(UInt32, UInt32)
        samples.each do |sample|
          raise ArgumentError.new("CMAF sample duration must be positive") if sample.duration.zero?
          raise ArgumentError.new("CMAF Opus packet must be nonempty") if sample.packet.empty?
          packet_size = sample.packet.size.to_u64
          payload_size += packet_size
          raise ArgumentError.new("CMAF Opus packets exceed box capacity") if payload_size > UInt32::MAX.to_u64 - MP4_BOX_HEADER_BYTES
          entries << {sample.duration, packet_size.to_u32}
        end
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
        write_box(output, "mdat") do |mdat|
          samples.each { |sample| mdat.write(sample.packet) }
        end
        output.to_slice.dup
      end

      private def movie_fragment(sequence : UInt32, decode_time : UInt64,
                                 entries : Array(Tuple(UInt32, UInt32)), data_offset : UInt32) : Bytes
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
              entries.each do |duration, sample_size|
                write_u32(trun, duration)
                write_u32(trun, sample_size)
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
          write_u16(io, FULL_VOLUME)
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
            write_u16(tkhd, 0_u16)
            write_u16(tkhd, 0_u16)
            write_u16(tkhd, FULL_VOLUME)
            write_u16(tkhd, 0_u16)
            write_matrix(tkhd)
            2.times { write_u32(tkhd, 0_u32) }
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
              hdlr.write("soun".to_slice)
              3.times { write_u32(hdlr, 0_u32) }
              hdlr.write("SoundHandler\0".to_slice)
            end
            write_media_info(mdia)
          end
        end
      end

      private def write_media_info(parent : IO::Memory) : Nil
        write_box(parent, "minf") do |minf|
          write_box(minf, "smhd") do |smhd|
            write_full_box_header(smhd)
            2.times { write_u16(smhd, 0_u16) }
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
          write_box(stsd, "Opus") do |opus|
            opus.write(Bytes.new(6, 0_u8))
            write_u16(opus, SAMPLE_ENTRY_DATA_REFERENCE)
            write_u16(opus, 0_u16)
            write_u16(opus, 0_u16)
            write_u32(opus, 0_u32)
            write_u16(opus, channels.to_u16)
            write_u16(opus, AUDIO_SAMPLE_SIZE_BITS)
            2.times { write_u16(opus, 0_u16) }
            write_u32(opus, TIMESCALE << 16)
            write_box(opus, "dOps") do |configuration|
              configuration.write_byte(DOPS_VERSION)
              configuration.write_byte(channels)
              write_u16(configuration, pre_skip)
              write_u32(configuration, input_sample_rate)
              write_u16(configuration, output_gain.to_u16!)
              configuration.write_byte(CHANNEL_MAPPING_FAMILY_ZERO)
            end
            if bitrate = @bitrate
              write_box(opus, "btrt") do |box|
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
