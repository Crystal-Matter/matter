# Push AV Stream Transport (Matter 1.6)

`Matter::Cluster::PushAvStreamTransport` implements the revision 2 configuration
surface on cluster `0x0555`: `SupportedFormats`, fabric-sensitive
`CurrentConnections`, the six incoming commands, and the Begin/End events.
Connection records use `Storage::Record` and the device persistence backend.
The runtime wires fabric ownership and TLS endpoint references, and erases a
fabric's records when it leaves.

For CMAF ingest, `TransportOptions.URL` is an HTTPS base URL with a nonempty
host and a path ending in `/`. A query or fragment is invalid; allocation
returns the cluster's `InvalidURL` status without creating a connection. The
host media implementation appends its segment paths to this base URL.
The URL must be 13–2000 bytes and `TLSEndpointID` must be at most 65534.
Out-of-range values return Interaction Model `ConstraintError` before endpoint
lookup or URL syntax validation. An in-range endpoint that does not exist still
returns `InvalidTLSEndpoint`.
Revision-2 `VideoStreamName` and `AudioStreamName` values must each be 1–16
bytes. Out-of-range names return Interaction Model `ConstraintError` before
stream lookup; an unknown stream ID with a valid name returns `InvalidStream`.
For supported CMAF Interface-1 options, `SegmentDuration` must be 500–65500
milliseconds and `ChunkDuration` must not exceed half the segment duration.
Out-of-range durations return Interaction Model `ConstraintError`, leaving the
connection catalog unchanged.
Motion triggers require MotionZones, MotionTimeControl, and, without
PerZoneSensitivity, MotionSensitivity. Those fields must be absent for Command
triggers. Missing required or present forbidden fields return Interaction
Model `InvalidCommand`; invalid values are checked separately.
Motion `InitialDuration` must be at least 1 second, `MaxDuration` at least
`InitialDuration`, and non-null global or per-zone sensitivity 1–10. Violations
return Interaction Model `ConstraintError`; a missing required per-zone
sensitivity returns `InvalidCommand`.
`MaxPreRollLen` is required for Command and Motion triggers and forbidden for
Continuous triggers. A missing required or present forbidden field returns
Interaction Model `InvalidCommand`. With PerZoneSensitivity, global
`MotionSensitivity` is forbidden; without it, each zone's `ZoneSensitivity`
is forbidden. These presence violations also return `InvalidCommand`.

Install the cluster beside TLS Certificate Management and TLS Client Management.
The latter is node-scoped on endpoint 0, while Push AV may be on a camera
endpoint. See
`examples/matter_push_av_stream_transport_device.cr` for a configuration-only
fixture.

To accept allocations, the host must supply `video_stream_exists` and/or
`audio_stream_exists` callbacks for real stream IDs. If using Motion triggers,
also supply `zone_exists`. To activate a connection, set `on_status_change`
to start or stop the media transport and return success only after it is ready.
Set `on_manual_trigger` to schedule a manual upload; then call
`report_transport_begin` and `report_transport_end` when the upload actually
starts and ends, passing the real CMAF session number. The cluster does not
open TLS sockets, capture video/audio, generate CMAF segments, or upload data.
Trusted host callbacks can call `transport_configuration_for_host(fabric_index,
connection_id)` to obtain a detached copy of the allocated catalog entry, including
its URL, TLS endpoint ID and stream names. The lookup returns `nil` for another
fabric or a missing connection; it does not borrow the last Matter request's
CASE context. The callback must use the authenticated fabric passed to it.
The optional `Matter::Media::CmafIngestPublisher` host adapter can upload
already-muxed manifest, initialization, and media segment bytes over HTTPS.
`Matter::Media::CmafH264Muxer` can produce a single-track AVC initialization
segment and a fragment containing an IDR sample followed by dependent H.264
samples, each with its own duration, from host-encoded NAL units without a
production FFmpeg dependency. The host must supply SPS/PPS, accurate
dimensions and timestamps, and correctly grouped access units. Its independent
GitHub lane generates H.264 test samples and uses FFprobe and FFmpeg to verify
frame timestamps and decode the resulting fragmented MP4.
`Matter::Media::CmafOpusMuxer` can write a separate single-track Opus
initialization segment and a fragment with one or more individually timed
host-encoded Opus packets. It accepts mono or stereo mapping-family-zero `OpusHead`,
preserves pre-skip and output gain in `dOps`, and uses a 48 kHz media timescale.
Require `matter/media/cmaf_opus_muxer` explicitly. The independent GitHub lane
generates an Opus tone and verifies packet timestamps with FFprobe and audible
PCM decode with FFmpeg. Capture and Opus encoding remain host work.
For DASH-IF CMAF Ingest Interface-1 media, pass an explicit
`Matter::Media::CmafProducerReferenceTime` as `reference_time:` on every H.264
and Opus `media_segment`. Its `ntp_timestamp` is the NTP 1900-epoch 32.32
wall-clock value and `media_time` is in that track's timescale (90 kHz video or
48 kHz Opus). The muxers write a version-1 `prft` before `moof`, as required
for each audio/video segment by Ingest 1.2 section 6.2(21). The host supplies
the synchronized clock-to-media mapping; the muxers do not guess wall time.
Calls without `reference_time:` retain the previous segment bytes for existing
host integrations and do not satisfy that Interface-1 requirement. Independent
GitHub FFprobe/FFmpeg lanes verify the exact box fields and decode the media.
The composed Interface-1 TLS peer also supplies a synchronized reference-time
pair to its video segment and every 20 ms Opus segment. Its independent receiver
checks each uploaded `prft` box's placement, track ID, NTP timestamp and media
time before decoding both streams. The SDK-compatible peer retains the prior
fragment bytes without `prft`.
For DASH-IF Ingest 1.2 §6.2(12), pass a `Matter::Media::CmafBitrate` as
`bitrate:` when constructing either muxer. The host supplies decoder buffer
size in bytes, then maximum and average bitrate in bits per second; the
average must be positive and no greater than the maximum. The muxer writes
these values in a `btrt` box inside its AVC or Opus sample entry. Omitting
`bitrate:` preserves existing initialization bytes. The independent Interface-1
peer verifies both uploaded headers and still decodes both tracks.
`Matter::Media::CmafDashManifest` can render a static DASH MPD for one H.264
track and an optional Opus track. The host supplies each track's actual segment
durations; audio and video must cover the same presentation interval. Require
`matter/media/cmaf_dash_manifest` explicitly. Its relative initialization and
media paths match the publisher's
SDK-style PUT paths by default; the independent HTTPS peer parses the MPD and checks that
the referenced objects arrived. The host supplies encoded media and segment
timing for both tracks.
Require `matter/media/cmaf_ingest_publisher` explicitly, then pass the allocated
publishing-point URL, session number, and an OpenSSL client context. Trusted
host code can obtain that context from the root TLS Client Management cluster
with `client_context_for_host(fabric_index, tls_endpoint_id, publishing_url)`.
The lookup returns `nil` for another fabric, an unknown endpoint, or a URL
whose hostname or port differs from the provisioned destination. It loads only
the selected fabric root into the verification store and adds the optional
client certificate and its key in memory. The private key is never returned to
the host or written to a temporary file. The publisher uses the SDK camera
app's `session_<number>/index.mpd`, `<track>/<track>.init`, and
`<track>/segment_<number>.m4s` PUT paths and video or audio content types. The
caller must only report Begin after media starts and End after the final upload.
This default preserves the pinned Matter 1.6 SDK camera app's path convention.
To opt into DASH-IF CMAF Ingest Interface-1 §6.2(16)(a–c) shared template
naming, pass `Matter::Media::CmafIngestNaming::DashIfInterface1` to both
`CmafDashManifest.new` and `CmafIngestPublisher.new`. The MPD then advertises
identical `initialization="$RepresentationID$/header.init"` and
`media="$RepresentationID$/segment_$Number%04d$.m4s"` templates for all tracks.
It also sets `availabilityStartTime="1970-01-01T00:00:00Z"` and keeps the Period
start at zero for the Interface-1 synchronization recommendation in Ingest 1.2
§6.2(16e). The independent dual-track peer checks the epoch value.
The publisher sends `<track>/header.init` and the matching media objects. The
SDK-compatible default remains available for peers using its literal init paths;
the Interface-1 mode is verified by a separate independent HTTPS peer lane.
In Interface-1 mode, `index.mpd`, track headers, and media are uploaded directly
under the allocated publishing-point URL. The MPD's relative SegmentTemplate
paths resolve to those objects without a BaseURL. The session number remains a
cluster event identifier; it does not add a path component in this mode.
With Interface-1 naming, call `publisher.start_interface1_session` before
publishing the MPD or any track header. It sends an empty PUT to the allocated
publishing-point URL, satisfying the first-request probe in DASH-IF Ingest 1.2
§6.2(1). The adapter rejects media uploads before a successful probe in this
mode. Then publish the MPD and one CMAF header per track before media segments,
as in §6.2(2). The publisher rejects an Interface-1 header before a successful
MPD upload and media before that track's successful header upload. The independent
peer checks rejection without extra PUTs and the accepted upload order. The SDK-compatible
default keeps its existing MPD-first upload flow. The MPD remains at
`session_<number>/index.mpd` only in SDK-compatible mode. Other Interface-1
requirements still need separate conformance work.
The publisher opens a fresh TLS connection after a TCP I/O failure, reuploads the
last successful initialization for the affected track, and retries the exact
failed PUT once. In opt-in Interface-1 mode, an HTTP 412 response to a media
segment also causes that track's cached CMAF header to be retransmitted, followed
by one replay of the same segment PUT. A repeated 412 is returned to the host.
The SDK-compatible default continues to return HTTP rejections without replay.
Other HTTP errors, including 403 authentication or permission failures, and TLS
validation errors are returned to the host without automatic retry. The publisher
retains initialization bytes in memory for recovery; host code must supply updated
credentials before retrying an authentication failure. The host still owns capture, encoding,
broader CMAF muxing, TLS provisioning policy, longer outage recovery and
cluster lifecycle wiring; the configuration-only example does not upload.
The independent HTTPS peer GitHub lane verifies actual bytes, paths, and
content types from this adapter. It also allocates and activates a Push AV
connection, manually triggers a host upload using the detached configuration,
and checks scoped Begin/End reports. A separate integrated GitHub lane uses a
real encoded H.264 access units to produce a Crystal CMAF initialization and
three-sample media segment, uploads them with a Crystal DASH manifest through
the provisioned TLS context, then has FFprobe and FFmpeg verify the I/P/P
picture types, timestamps, and three changing decoded frames at the peer.
The combined-track GitHub lane additionally uploads one second of H.264 and
fifty sequential 20 ms Opus segments in the same fabric-scoped session. Its
independent peer checks both MPD AdaptationSets and all referenced objects,
then FFprobe and FFmpeg parse and decode both tracks. This proves host-supplied
media delivery, not live capture or encoding.
When the host knows a track's final fragment, pass `last_segment: true` to
`CmafH264Muxer#media_segment` or `CmafOpusMuxer#media_segment`. The fragment's
`styp` then carries the `lmsg` brand described in DASH-IF Ingest 1.2 §6.2(19).
The default fragment bytes remain unchanged. The independent dual-track lane
checks `lmsg` only on each Interface-1 track's final fragment and decodes both
tracks after upload. The host remains responsible for deciding when a track ends.
In Interface-1 mode, the publisher keeps a separate HTTPS connection for each
CMAF track, while the initial probe and MPD use a control connection. A network
failure reconnects only the affected track before retransmitting its header.
The independent dual-track peer checks distinct, persistent TLS connections
for video, audio, and control traffic. The SDK-compatible mode retains its
single connection behavior.

An independent HTTPS peer drops the first segment response after accepting its
bytes. The GitHub lane verifies a fresh connection receives the track
initialization and identical segment path and bytes before publication succeeds.
Capture, encoding, continuous fragmentation and full CMAF Ingest conformance
remain outside this test.
Only one reported CMAF session can be active per connection. Repeated Begin,
an End without Begin, and an End with a different session number are rejected.
The Begin reporter accepts the actual `TriggerType` so a Motion transport
started by a manual command emits `Command` with its required ActivationReason;
the existing reporter overload infers this from the supplied reason.
An accepted Inactive or deallocation closes a still-reported session and emits
End with its saved number after the host stop callback succeeds. The host may
report End from that callback; the server will not emit it twice. Session state
is transient and is cleared on restart or fabric removal. Removing a fabric
also calls the host stop callback for active connections before erasing them.
For `Command` triggers, a manual request must include `TimeControl`; `Motion`
triggers use their configured MotionTimeControl when a manual request omits it.
Set `transport_busy` to report a connection already sending; a busy request
returns the Matter `Busy` status without calling the trigger hook. The device
runtime links `privacy_allows` to Camera AV Stream Management when that cluster
is installed, including hard, livestream, and recording privacy controls.
Hosts without that cluster should set `privacy_allows` to their own policy
before enabling manual capture. A denied request returns `InvalidInState`.
The optional Metadata and PerZoneSensitivity feature bits are not enabled by
the example.
`CMAFContainerOptions.MetadataEnabled` must be omitted when the Metadata
feature is absent. An explicitly false value is still present and returns
`InvalidCommand`; a feature-enabled host may set either boolean value.

Allocation starts `Inactive`. `CurrentConnections` omits TransportOptions so
it is safe on transports without Large Message support; `FindTransport`
returns complete options and returns `NotFound` when no connection matches.
All commands require a CASE session and expose only
connections on the caller's fabric. Active status and manual triggering require
host callbacks, so the configuration-only example cannot claim successful
media transmission. Revision 1 explicit stream ID fields are accepted as an
alternative to revision 2 multi-stream lists. Incoming Allocate and Modify
requests must contain a nonempty stream list or a legacy stream ID field, but
not both representations; otherwise they return `InvalidCommand` without
changing the catalog. Responses populate the deprecated IDs from the first
list entry. Revision 1 stream ID fields preserve absent,
explicit Null, and concrete values separately. An explicit Null asks the host
to choose an existing stream through `select_video_stream` or
`select_audio_stream`. The callback receives the fabric index and stream usage;
its selected ID is checked by the corresponding `*_stream_exists` callback,
added to the revision 2 list under the legacy name `video` or `audio`, and
returned as a concrete ID. A missing selector returns InvalidStream without
creating a connection. The cluster does not create or release camera streams
on behalf of the host. Nullable MotionZones and MotionSensitivity are also
preserved on wire and in storage. MotionZones is required for Motion triggers;
MotionSensitivity is required without PerZoneSensitivity, and explicit Null is
valid for both. An optional
`ExpiryTime` is treated as a relative TTL in seconds; the host must attest to
clock validity with `time_valid` before accepting it. When root Time
Synchronization is installed and the host has not supplied its own callback,
the device runtime accepts ExpiryTime only after that cluster has synchronized
UTC. The deadline is saved and expired connections are removed after restart.
Nonzero pre-roll needs a
`pre_roll_valid` host callback tied to the actual stream keyframe interval.
Restored `Active` connections become `Inactive` until the host establishes a
fresh transport.

Official chip-tool E2E covers commissioning, metadata, attributes, unknown
manual trigger and FindTransport commands, and restart of the empty connection
catalog. A separate nonempty catalog test provisions a fabric-scoped TLS
endpoint and allocates a Command-triggered CMAF configuration referencing the
fixture's logical stream ID. It reads and finds the entry, verifies that the
referenced TLS endpoint cannot be removed, checks persistence after restart,
then deallocates and removes the TLS endpoint and root certificate. The official
chip-tool test also rejects malformed CMAF ingest base URLs and accepts a valid
trailing-slash base URL. The logical
stream has no media backend; this test does not send CMAF segments.
The official chip-tool E2E also sets root UTC, allocates a five-second
connection, restarts the device, and observes expiry plus release of the TLS
endpoint reference.
The focused Crystal specs cover
TLV tags, command lifecycle, fabric isolation, persistence, validation, and
host event gating. A camera backend, actual media transport, and certification
suite are still needed before claiming full Push AV transport interoperability.
