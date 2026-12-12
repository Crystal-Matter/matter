require "../spec_helper"
require "../../src/matter/media/cmaf_dash_manifest"

private alias DashManifest = Matter::Media::CmafDashManifest

describe Matter::Media::CmafDashManifest do
  it "keeps the advertised timeline and object paths tied to the supplied fragments" do
    durations = [1000_u16, 750_u16]
    manifest = DashManifest.new("camera 1", "avc1.42E01E", 128_000_u32,
      640_u16, 480_u16, 1001_u32, durations)
    durations[0] = 500_u16
    xml = manifest.render
    xml.includes?("mediaPresentationDuration=\"PT1.750S\"").should be_true
    xml.includes?("initialization=\"camera%201/camera%201.init\"").should be_true
    xml.includes?("media=\"camera%201/segment_$Number%04d$.m4s\"").should be_true
    xml.includes?("startNumber=\"1001\"").should be_true
    xml.includes?("<S d=\"1000\"/><S d=\"750\"/>").should be_true
  end

  it "rejects malformed or unbounded track descriptions" do
    expect_raises(ArgumentError) do
      DashManifest.new("..", "avc1.42E01E", 128_000_u32, 640_u16, 480_u16, 1_u32, [1000_u16])
    end
    expect_raises(ArgumentError) do
      DashManifest.new("camera", "<invalid>", 128_000_u32, 640_u16, 480_u16, 1_u32, [1000_u16])
    end
    expect_raises(ArgumentError) do
      DashManifest.new("camera", "avc1.42E01E", 128_000_u32, 640_u16, 480_u16, UInt32::MAX, [1000_u16, 1000_u16])
    end
  end

  it "advertises aligned video and Opus segments as distinct adaptation sets" do
    audio_durations = Array.new(50, 20_u16)
    audio = DashManifest::AudioTrack.new("mic 1", 32_000_u32, 1_u8, 1001_u32, audio_durations)
    manifest = DashManifest.new("camera1", "avc1.42E01E", 128_000_u32,
      64_u16, 64_u16, 1001_u32, [1000_u16], audio)
    audio_durations[0] = 1_u16
    xml = manifest.render
    xml.includes?(%(<AdaptationSet id="0" contentType="video" mimeType="video/mp4")).should be_true
    xml.includes?(%(<AdaptationSet id="1" contentType="audio" mimeType="audio/mp4")).should be_true
    xml.includes?(%(Representation id="mic%201" codecs="opus" bandwidth="32000" audioSamplingRate="48000")).should be_true
    xml.includes?(%(initialization="mic%201/mic%201.init")).should be_true
    xml.includes?(%(media="mic%201/segment_$Number%04d$.m4s")).should be_true
    xml.scan(/<S d="20"\/>/).size.should eq(50)
    xml.includes?(%(mediaPresentationDuration="PT1.000S")).should be_true
  end

  it "uses identical DASH-IF Interface-1 templates for video and audio" do
    audio = DashManifest::AudioTrack.new("mic 1", 32_000_u32, 1_u8, 1001_u32, [1000_u16])
    xml = DashManifest.new("camera 1", "avc1.42E01E", 128_000_u32,
      64_u16, 64_u16, 1001_u32, [1000_u16], audio,
      Matter::Media::CmafIngestNaming::DashIfInterface1).render
    xml.scan(/initialization="\$RepresentationID\$\/header\.init"/).size.should eq(2)
    xml.scan(/media="\$RepresentationID\$\/segment_\$Number%04d\$\.m4s"/).size.should eq(2)
    xml.includes?(%(availabilityStartTime="#{DashManifest::UNIX_EPOCH_START}")).should be_true
    xml.includes?(%(<Period start="PT0S">)).should be_true
    xml.includes?(%(Representation id="camera%201")).should be_true
    xml.includes?(%(Representation id="mic%201")).should be_true
  end

  it "keeps the SDK-compatible MPD without Interface-1 availability start" do
    xml = DashManifest.new("camera1", "avc1.42E01E", 128_000_u32,
      64_u16, 64_u16, 1001_u32, [1000_u16]).render
    xml.includes?("availabilityStartTime=").should be_false
  end

  it "rejects audio tracks with mismatched duration or the video track name" do
    audio = DashManifest::AudioTrack.new("microphone", 32_000_u32, 1_u8, 1001_u32, [20_u16])
    expect_raises(ArgumentError) do
      DashManifest.new("camera1", "avc1.42E01E", 128_000_u32,
        64_u16, 64_u16, 1001_u32, [1000_u16], audio)
    end
    same_name = DashManifest::AudioTrack.new("camera1", 32_000_u32, 1_u8, 1001_u32, [1000_u16])
    expect_raises(ArgumentError) do
      DashManifest.new("camera1", "avc1.42E01E", 128_000_u32,
        64_u16, 64_u16, 1001_u32, [1000_u16], same_name)
    end
  end
end
