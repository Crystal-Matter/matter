require "../spec_helper"

private alias PushAv = Matter::Cluster::PushAvStreamTransport

private def push_av_options(url : String = "https://host.test/ingest/",
                            metadata_enabled : Bool? = nil) : PushAv::Tlv::TransportOptions
  cmaf = PushAv::Tlv::CmafContainerOptions.new(PushAv::CmafInterface::Interface1, 1000_u16, 500_u16,
    metadata_enabled: metadata_enabled)
  trigger = PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Command, max_pre_roll_len: 0_u16)
  PushAv::Tlv::TransportOptions.new(PushAv::StreamUsage::Recording, 1_u16, url,
    trigger, PushAv::IngestMethod::CmafIngest, PushAv::Tlv::ContainerOptions.new(PushAv::ContainerFormat::Cmaf, cmaf),
    video_streams: [PushAv::Tlv::VideoStream.new("main", 1_u16)])
end

private def push_av_fixture(features : PushAv::Feature = PushAv::Feature::None) : PushAv
  cluster = PushAv.new(feature_map: features)
  cluster.request_is_case_session = true
  cluster.request_fabric_index = 1_u8
  cluster.fabric_installed = ->(fabric : UInt8) { fabric.in?(1_u8..2_u8) }
  cluster.tls_endpoint_exists = ->(fabric : UInt8, id : UInt16) { fabric.in?(1_u8..2_u8) && id == 1_u16 }
  cluster.video_stream_exists = ->(id : UInt16) { id == 1_u16 }
  cluster
end

describe PushAv do
  it "returns InvalidCommand for remaining trigger field-presence violations" do
    base = push_av_options
    control = PushAv::Tlv::MotionTimeControl.new(1_u16, 0_u16, 5_u32, 0_u16)
    zones = [] of PushAv::Tlv::ZoneOptions
    invalid = [
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Command),
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: zones, motion_sensitivity: 1_u8, motion_time_control: control),
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Continuous, max_pre_roll_len: 0_u16),
    ]
    invalid.each do |trigger|
      cluster = push_av_fixture
      options = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        trigger, base.ingest_method, base.container_options, video_streams: base.video_streams)
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
    end

    [
      {push_av_fixture(PushAv::Feature::PerZoneSensitivity), PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: [PushAv::Tlv::ZoneOptions.new(nil, 1_u8)], motion_sensitivity: 1_u8,
        motion_time_control: control, max_pre_roll_len: 0_u16)},
      {push_av_fixture, PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: [PushAv::Tlv::ZoneOptions.new(nil, 1_u8)], motion_sensitivity: 1_u8,
        motion_time_control: control, max_pre_roll_len: 0_u16)},
    ].each do |cluster, trigger|
      options = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        trigger, base.ingest_method, base.container_options, video_streams: base.video_streams)
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
    end
  end

  it "returns ConstraintError for invalid Motion durations and sensitivity" do
    base = push_av_options
    [{0_u16, 5_u32, 1_u8}, {5_u16, 1_u32, 1_u8}, {1_u16, 5_u32, 0_u8}, {1_u16, 5_u32, 11_u8}].each do |initial, maximum, sensitivity|
      cluster = push_av_fixture
      trigger = PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: [] of PushAv::Tlv::ZoneOptions, motion_sensitivity: sensitivity,
        motion_time_control: PushAv::Tlv::MotionTimeControl.new(initial, 0_u16, maximum, 0_u16),
        max_pre_roll_len: 0_u16)
      options = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        trigger, base.ingest_method, base.container_options, video_streams: base.video_streams)
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
      cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
    end

    [0_u8, 11_u8].each do |sensitivity|
      cluster = push_av_fixture(PushAv::Feature::PerZoneSensitivity)
      trigger = PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: [PushAv::Tlv::ZoneOptions.new(nil, sensitivity)],
        motion_time_control: PushAv::Tlv::MotionTimeControl.new(1_u16, 0_u16, 5_u32, 0_u16),
        max_pre_roll_len: 0_u16)
      options = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        trigger, base.ingest_method, base.container_options, video_streams: base.video_streams)
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
      cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
    end

    cluster = push_av_fixture(PushAv::Feature::PerZoneSensitivity)
    missing_zone_sensitivity = PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
      motion_zones: [PushAv::Tlv::ZoneOptions.new(nil)],
      motion_time_control: PushAv::Tlv::MotionTimeControl.new(1_u16, 0_u16, 5_u32, 0_u16),
      max_pre_roll_len: 0_u16)
    options = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
      missing_zone_sensitivity, base.ingest_method, base.container_options, video_streams: base.video_streams)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
      .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
  end

  it "returns InvalidCommand for Motion trigger field-presence violations" do
    cluster = push_av_fixture
    base = push_av_options
    control = PushAv::Tlv::MotionTimeControl.new(1_u16, 0_u16, 5_u32, 0_u16)
    zones = [] of PushAv::Tlv::ZoneOptions
    invalid = [
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_sensitivity: 1_u8, motion_time_control: control, max_pre_roll_len: 0_u16),
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: zones, motion_time_control: control, max_pre_roll_len: 0_u16),
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Motion,
        motion_zones: zones, motion_sensitivity: 1_u8, max_pre_roll_len: 0_u16),
      PushAv::Tlv::TriggerOptions.new(PushAv::TriggerType::Command,
        motion_time_control: control, max_pre_roll_len: 0_u16),
    ]
    invalid.each do |trigger|
      options = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        trigger, base.ingest_method, base.container_options, video_streams: base.video_streams)
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
    end
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end

  it "returns ConstraintError for invalid CMAF segment and chunk durations" do
    cluster = push_av_fixture
    base = push_av_options
    [{499_u16, 100_u16}, {65501_u16, 100_u16}, {1000_u16, 501_u16}].each do |segment, chunk|
      cmaf = PushAv::Tlv::CmafContainerOptions.new(PushAv::CmafInterface::Interface1, segment, chunk)
      invalid = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        base.trigger_options, base.ingest_method,
        PushAv::Tlv::ContainerOptions.new(PushAv::ContainerFormat::Cmaf, cmaf), video_streams: base.video_streams)
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(invalid))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
    end
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end

  it "returns ConstraintError for out-of-range video and audio stream names" do
    cluster = push_av_fixture
    cluster.audio_stream_exists = ->(id : UInt16) { id == 1_u16 }
    base = push_av_options

    ["", "x" * 17].each do |name|
      invalid_video = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        base.trigger_options, base.ingest_method, base.container_options,
        video_streams: [PushAv::Tlv::VideoStream.new(name, 1_u16)])
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(invalid_video))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)

      invalid_audio = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
        base.trigger_options, base.ingest_method, base.container_options,
        audio_streams: [PushAv::Tlv::AudioStream.new(name, 1_u16)])
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(invalid_audio))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
    end
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end

  it "returns ConstraintError for scalar TransportOptions bounds" do
    cluster = push_av_fixture
    base = push_av_options
    invalid_tls = PushAv::Tlv::TransportOptions.new(base.stream_usage, UInt16::MAX, base.url,
      base.trigger_options, base.ingest_method, base.container_options, video_streams: base.video_streams)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(invalid_tls))
      .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options("https://a/")))
      .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options("https://api.example.com/#{"a" * 2000}/")))
      .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::ConstraintError)
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end

  it "requires exactly one legacy or list stream-field representation" do
    cluster = push_av_fixture
    base = push_av_options
    missing = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
      base.trigger_options, base.ingest_method, base.container_options)
    mixed = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id, base.url,
      base.trigger_options, base.ingest_method, base.container_options,
      video_stream_id: 1_u16, video_streams: base.video_streams)

    [missing, mixed].each do |invalid|
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(invalid))
        .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
    end
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty

    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(base))
      .should be_a(PushAv::Tlv::AllocateResponse)
    [missing, mixed].each do |invalid|
      cluster.modify_push_transport(PushAv::Tlv::ModifyRequest.new(0_u16, invalid)).status
        .should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
    end
    cluster.find_transport(PushAv::Tlv::FindRequest.new(0_u16)).as(PushAv::Tlv::FindResponse)
      .transport_configurations.first.transport_options.as(PushAv::Tlv::TransportOptions)
      .video_streams.as(Array(PushAv::Tlv::VideoStream)).size.should eq(1)
  end

  it "rejects MetadataEnabled presence when the Metadata feature is absent" do
    cluster = push_av_fixture
    [false, true].each do |enabled|
      result = cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(
        push_av_options(metadata_enabled: enabled))).as(Matter::InteractionModel::Status)
      result.status.should eq(Matter::InteractionModel::StatusCode::InvalidCommand)
    end
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options))
      .should be_a(PushAv::Tlv::AllocateResponse)

    with_metadata = push_av_fixture(PushAv::Feature::Metadata)
    with_metadata.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(
      push_av_options(metadata_enabled: false))).should be_a(PushAv::Tlv::AllocateResponse)
  end

  it "rejects CMAF ingest URLs with query, fragment, or missing trailing slash" do
    cluster = push_av_fixture
    invalid = [
      "https://host.test/ingest/?bad=query",
      "https://host.test/ingest/#fragment",
      "https://host.test/ingest",
    ]
    invalid.each do |url|
      cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options(url)))
        .as(Matter::InteractionModel::Status).cluster_status.should eq(PushAv::StatusCode::InvalidUrl.value)
    end
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options("https://host.test/ingest/")))
      .should be_a(PushAv::Tlv::AllocateResponse)
  end

  it "declares the mandatory revision-2 attributes, commands, and events" do
    cluster = PushAv.new
    cluster.cluster_revision.should eq(2_u16)
    cluster.attributes.map(&.id.id).should eq([0_u32, 1_u32])
    cluster.commands.map(&.id.id).should eq([0_u32, 2_u32, 3_u32, 4_u32, 5_u32, 6_u32])
    cluster.events.map(&.id.id).should eq([0_u32, 1_u32])
  end

  it "allocates, finds, updates, and removes only on the requesting CASE fabric" do
    cluster = push_av_fixture
    response = cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options))
      .as(PushAv::Tlv::AllocateResponse)
    response.transport_configuration.connection_id.should eq(0_u16)
    response.transport_configuration.transport_options.as(PushAv::Tlv::TransportOptions)
      .video_stream_id.should eq(1_u16)
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).size.should eq(1)
    cluster.request_fabric_index = 2_u8
    cluster.find_transport(PushAv::Tlv::FindRequest.new(0_u16))
      .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::NotFound)
    cluster.deallocate_push_transport(PushAv::Tlv::DeallocateRequest.new(0_u16)).status
      .should eq(Matter::InteractionModel::StatusCode::NotFound)
    cluster.request_fabric_index = 1_u8
    cluster.set_transport_status(PushAv::Tlv::SetStatusRequest.new(0_u16, PushAv::TransportStatus::Inactive)).status
      .should eq(Matter::InteractionModel::StatusCode::Success)
    cluster.deallocate_push_transport(PushAv::Tlv::DeallocateRequest.new(0_u16)).status
      .should eq(Matter::InteractionModel::StatusCode::Success)
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end

  it "persists fabric-owned configuration and erases it when a fabric leaves" do
    cluster = push_av_fixture
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options)).should be_a(PushAv::Tlv::AllocateResponse)
    document = cluster.save_state.as(Matter::Storage::Document)
    restored = push_av_fixture
    restored.restore_state(document)
    restored.find_transport(PushAv::Tlv::FindRequest.new(nil))
      .as(PushAv::Tlv::FindResponse).transport_configurations.size.should eq(1)
    restored.remove_fabric(1_u8)
    restored.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end

  it "requires CASE, rejects missing dependencies, and leaves transport activation to the host" do
    cluster = push_av_fixture
    cluster.request_is_case_session = false
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options))
      .as(Matter::InteractionModel::Status).status.should eq(Matter::InteractionModel::StatusCode::UnsupportedAccess)
    cluster.request_is_case_session = true
    cluster.tls_endpoint_exists = ->(_fabric : UInt8, _id : UInt16) { false }
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options))
      .as(Matter::InteractionModel::Status).cluster_status.should eq(PushAv::StatusCode::InvalidTlsEndpoint.value)
    cluster.tls_endpoint_exists = ->(_fabric : UInt8, _id : UInt16) { true }
    response = cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options))
      .as(PushAv::Tlv::AllocateResponse)
    response.transport_configuration.transport_status.should eq(PushAv::TransportStatus::Inactive)
  end

  it "uses revision-2 TLV field tags, including fabric index and session numbers" do
    options = push_av_options
    options.to_tlv(nil).as_structure.keys.should eq([0_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8, 9_u8])
    PushAv::Tlv::TransportOptions.from_tlv(options.to_tlv(nil)).video_streams.as(Array(PushAv::Tlv::VideoStream)).first.name.should eq("main")
    PushAv::Tlv::FindRequest.new(nil).to_tlv(nil).as_structure.keys.should eq([0_u8])
    configuration = PushAv::Tlv::TransportConfiguration.new(3_u16, PushAv::TransportStatus::Inactive, options, 1_u8)
    configuration.to_tlv(nil).as_structure.keys.should eq([0_u8, 1_u8, 2_u8, 254_u8])
    PushAv::Tlv::TransportConfiguration.from_tlv(configuration.to_tlv(nil)).fabric_index.should eq(1_u8)
    event = PushAv::Tlv::BeginEvent.new(3_u16, PushAv::TriggerType::Command,
      PushAv::ActivationReason::DoorbellPressed, PushAv::ContainerFormat::Cmaf, 23_u64)
    event.to_tlv(nil).as_structure.keys.should eq([0_u8, 1_u8, 2_u8, 3_u8, 4_u8])
    PushAv::Tlv::BeginEvent.from_tlv(event.to_tlv(nil)).cmaf_session_number.should eq(23_u64)
  end

  it "rejects duplicate streams and does not persist rejected changes" do
    cluster = push_av_fixture
    options = push_av_options
    duplicate = PushAv::Tlv::TransportOptions.new(options.stream_usage, options.tls_endpoint_id, options.url,
      options.trigger_options, options.ingest_method, options.container_options,
      video_streams: [PushAv::Tlv::VideoStream.new("one", 1_u16), PushAv::Tlv::VideoStream.new("two", 1_u16)])
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(duplicate))
      .as(Matter::InteractionModel::Status).cluster_status.should eq(PushAv::StatusCode::DuplicateStreamValues.value)
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(options)).should be_a(PushAv::Tlv::AllocateResponse)
    cluster.modify_push_transport(PushAv::Tlv::ModifyRequest.new(0_u16, duplicate))
      .cluster_status.should eq(PushAv::StatusCode::DuplicateStreamValues.value)
    cluster.find_transport(PushAv::Tlv::FindRequest.new(0_u16)).as(PushAv::Tlv::FindResponse)
      .transport_configurations.first.transport_options.as(PushAv::Tlv::TransportOptions)
      .video_streams.as(Array(PushAv::Tlv::VideoStream)).size.should eq(1)
  end

  it "requires host acceptance for activation and emits scoped events only when reported" do
    cluster = push_av_fixture
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options)).should be_a(PushAv::Tlv::AllocateResponse)
    cluster.set_transport_status(PushAv::Tlv::SetStatusRequest.new(0_u16, PushAv::TransportStatus::Active))
      .status.should eq(Matter::InteractionModel::StatusCode::InvalidInState)
    cluster.report_transport_begin(1_u8, 0_u16, PushAv::ActivationReason::UserInitiated, 1_u64).should be_false
    cluster.on_status_change = ->(_fabric : UInt8, _id : UInt16, _status : PushAv::TransportStatus) { true }
    cluster.set_transport_status(PushAv::Tlv::SetStatusRequest.new(0_u16, PushAv::TransportStatus::Active))
      .status.should eq(Matter::InteractionModel::StatusCode::Success)
    control = PushAv::Tlv::MotionTimeControl.new(1_u16, 1_u16, 5_u32, 1_u16)
    cluster.manually_trigger_transport(PushAv::Tlv::ManualTriggerRequest.new(0_u16, PushAv::ActivationReason::DoorbellPressed, control))
      .status.should eq(Matter::InteractionModel::StatusCode::InvalidInState)
    cluster.on_manual_trigger = ->(_fabric : UInt8, _id : UInt16, _reason : PushAv::ActivationReason, _time : PushAv::Tlv::MotionTimeControl?, _metadata : Bytes?) { true }
    cluster.manually_trigger_transport(PushAv::Tlv::ManualTriggerRequest.new(0_u16, PushAv::ActivationReason::DoorbellPressed, control))
      .status.should eq(Matter::InteractionModel::StatusCode::Success)
    cluster.report_transport_begin(2_u8, 0_u16, PushAv::ActivationReason::DoorbellPressed, 5_u64).should be_false
    cluster.report_transport_begin(1_u8, 0_u16, PushAv::ActivationReason::DoorbellPressed, 5_u64).should be_true
    cluster.report_transport_end(1_u8, 0_u16, 5_u64).should be_true
    restored = push_av_fixture
    restored.restore_state(cluster.save_state.as(Matter::Storage::Document))
    restored.find_transport(PushAv::Tlv::FindRequest.new(0_u16)).as(PushAv::Tlv::FindResponse)
      .transport_configurations.first.transport_status.should eq(PushAv::TransportStatus::Inactive)
  end

  it "gives trusted host callbacks a cloned, fabric-scoped connection configuration" do
    cluster = push_av_fixture
    allocation = cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options))
      .as(PushAv::Tlv::AllocateResponse)
    id = allocation.transport_configuration.connection_id

    cluster.transport_configuration_for_host(2_u8, id).should be_nil
    entry = cluster.transport_configuration_for_host(1_u8, id).as(PushAv::Tlv::TransportConfiguration)
    options = entry.transport_options.as(PushAv::Tlv::TransportOptions)
    options.url.should eq("https://host.test/ingest/")
    options.tls_endpoint_id.should eq(1_u16)
    options.video_streams.as(Array(PushAv::Tlv::VideoStream)) << PushAv::Tlv::VideoStream.new("injected", 1_u16)

    fresh = cluster.transport_configuration_for_host(1_u8, id).as(PushAv::Tlv::TransportConfiguration)
    fresh.transport_options.as(PushAv::Tlv::TransportOptions).video_streams
      .as(Array(PushAv::Tlv::VideoStream)).map(&.name).should eq(["main"])
  end

  it "tracks TLS endpoint references for allocation and deallocation" do
    cluster = push_av_fixture
    references = [] of Tuple(UInt8, UInt16, Int8)
    cluster.on_reference_change = ->(fabric : UInt8, endpoint : UInt16, delta : Int8) do
      references << {fabric, endpoint, delta}
      true
    end
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(push_av_options)).should be_a(PushAv::Tlv::AllocateResponse)
    references.should eq([{1_u8, 1_u16, 1_i8}])
    cluster.deallocate_push_transport(PushAv::Tlv::DeallocateRequest.new(0_u16)).status
      .should eq(Matter::InteractionModel::StatusCode::Success)
    references.should eq([{1_u8, 1_u16, 1_i8}, {1_u8, 1_u16, -1_i8}])
  end

  it "rejects invalid URL, unsupported CMAF mode, and unsynchronized expiry time" do
    cluster = push_av_fixture
    options = push_av_options
    invalid_url = PushAv::Tlv::TransportOptions.new(options.stream_usage, options.tls_endpoint_id,
      "http://host.test/ingest", options.trigger_options, options.ingest_method, options.container_options,
      video_streams: options.video_streams)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(invalid_url))
      .as(Matter::InteractionModel::Status).cluster_status.should eq(PushAv::StatusCode::InvalidUrl.value)
    interface2 = PushAv::Tlv::ContainerOptions.new(PushAv::ContainerFormat::Cmaf,
      PushAv::Tlv::CmafContainerOptions.new(PushAv::CmafInterface::Interface2Dash, 1000_u16, 500_u16))
    unsupported = PushAv::Tlv::TransportOptions.new(options.stream_usage, options.tls_endpoint_id,
      options.url, options.trigger_options, options.ingest_method, interface2,
      video_streams: options.video_streams)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(unsupported))
      .as(Matter::InteractionModel::Status).cluster_status.should eq(PushAv::StatusCode::InvalidOptions.value)
    expiring = PushAv::Tlv::TransportOptions.new(options.stream_usage, options.tls_endpoint_id,
      options.url, options.trigger_options, options.ingest_method, options.container_options,
      expiry_time: 100_u32, video_streams: options.video_streams)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(expiring))
      .as(Matter::InteractionModel::Status).cluster_status.should eq(PushAv::StatusCode::InvalidTime.value)
  end

  it "treats ExpiryTime as a durable relative TTL and releases the TLS reference" do
    now = Time.utc
    timers = [] of Proc(Nil)
    cluster = PushAv.new(clock: -> { now }, expiry_timer: ->(_delay : Time::Span, callback : Proc(Nil)) do
      timers << callback
      nil
    end)
    cluster.request_is_case_session = true
    cluster.request_fabric_index = 1_u8
    cluster.tls_endpoint_exists = ->(_fabric : UInt8, _id : UInt16) { true }
    cluster.video_stream_exists = ->(_id : UInt16) { true }
    cluster.time_valid = -> { true }
    references = [] of Int8
    cluster.on_reference_change = ->(_fabric : UInt8, _id : UInt16, delta : Int8) do
      references << delta
      true
    end
    base = push_av_options
    expiring = PushAv::Tlv::TransportOptions.new(base.stream_usage, base.tls_endpoint_id,
      base.url, base.trigger_options, base.ingest_method, base.container_options,
      expiry_time: 10_u32, video_streams: base.video_streams)
    cluster.allocate_push_transport(PushAv::Tlv::AllocateRequest.new(expiring)).should be_a(PushAv::Tlv::AllocateResponse)
    timers.size.should eq(1)
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).size.should eq(1)
    persisted = cluster.save_state.as(Matter::Storage::Document)
    now += 11.seconds
    timers.last.call
    cluster.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
    references.should eq([1_i8, -1_i8])
    restored = PushAv.new(clock: -> { now })
    restored.request_is_case_session = true
    restored.request_fabric_index = 1_u8
    restored.restore_state(persisted)
    restored.current_connections(1_u8).as(Array(PushAv::Tlv::TransportConfiguration)).should be_empty
  end
end
