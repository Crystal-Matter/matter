"""Decode video and audio CMAF uploaded in one Crystal Push AV TLS session."""

import argparse
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import time
from urllib.request import urlopen

AUDIO_PACKET_COUNT = 50
AUDIO_SEGMENT_NUMBER = 1001
HOST_NTP_BASE = 0xE8F07E8080000000
NTP_FRACTION_SCALE = 1 << 32
AUDIO_PACKET_TICKS = 960
AUDIO_TIMESCALE = 48_000


def ogg_packets(data):
    offset = 0
    packet = bytearray()
    while offset < len(data):
        if data[offset : offset + 4] != b"OggS":
            raise RuntimeError("invalid Ogg page")
        segment_count = data[offset + 26]
        lengths = data[offset + 27 : offset + 27 + segment_count]
        payload = offset + 27 + segment_count
        for length in lengths:
            packet.extend(data[payload : payload + length])
            payload += length
            if length < 255:
                yield bytes(packet)
                packet.clear()
        offset = payload
    if packet:
        raise RuntimeError("incomplete Ogg packet")


def split_annex_b(data):
    markers = list(re.finditer(b"\x00\x00\x00\x01|\x00\x00\x01", data))
    for index, marker in enumerate(markers):
        end = markers[index + 1].start() if index + 1 < len(markers) else len(data)
        nal = data[marker.end() : end].rstrip(b"\x00")
        if nal:
            yield nal


def generate_sample(directory):
    h264 = directory / "encoded.h264"
    subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=64x64:rate=3",
         "-frames:v", "3", "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p",
         "-x264-params", "keyint=3:min-keyint=3:scenecut=0:bframes=0", "-f", "h264", str(h264)],
        check=True,
    )
    nals = list(split_annex_b(h264.read_bytes()))
    for name, nal_type in (("sps", 7), ("pps", 8)):
        selected = next((nal for nal in nals if nal[0] & 0x1F == nal_type), None)
        if selected is None:
            raise RuntimeError(f"generated sample has no {name} NAL unit")
        (directory / f"{name}.bin").write_bytes(selected)
    pictures = [nal for nal in nals if nal[0] & 0x1F in (1, 5)]
    if len(pictures) != 3 or [nal[0] & 0x1F for nal in pictures] != [5, 1, 1]:
        raise RuntimeError("expected one IDR and two non-IDR AVC access units")
    for index, nal in enumerate(pictures):
        (directory / f"frame_{index}.bin").write_bytes(nal)
    opus = directory / "tone.opus"
    subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
         "sine=frequency=440:sample_rate=48000:duration=1.1", "-c:a", "libopus",
         "-frame_duration", "20", "-f", "opus", str(opus)],
        check=True,
    )
    packets = list(ogg_packets(opus.read_bytes()))
    if len(packets) < AUDIO_PACKET_COUNT + 2 or not packets[0].startswith(b"OpusHead") \
       or not packets[1].startswith(b"OpusTags"):
        raise RuntimeError("FFmpeg did not generate fifty Opus audio packets")
    (directory / "opus_head.bin").write_bytes(packets[0])
    for index, packet in enumerate(packets[2 : AUDIO_PACKET_COUNT + 2]):
        (directory / f"packet_{index}.bin").write_bytes(packet)


def wait_for_peer(port_file, peer, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if peer.poll() is not None:
            raise RuntimeError(f"independent peer exited with {peer.returncode}")
        if port_file.exists() and port_file.stat().st_size:
            return int(port_file.read_text())
        time.sleep(0.1)
    raise RuntimeError("independent peer did not publish its port")


def verify_uploaded_media(received, directory, interface_1_naming=False):
    base = "/publishing/" if interface_1_naming else "/publishing/session_44/"
    video_initialization = "header.init" if interface_1_naming else "camera1.init"
    audio_initialization = "header.init" if interface_1_naming else "microphone1.init"
    expected_types = {
        f"{base}index.mpd": "application/dash+xml",
        f"{base}camera1/{video_initialization}": "video/mp4",
        f"{base}camera1/segment_1001.m4s": "video/iso.segment",
        f"{base}microphone1/{audio_initialization}": "audio/mp4",
    }
    if interface_1_naming:
        expected_types["/publishing/"] = None
    for number in range(AUDIO_SEGMENT_NUMBER, AUDIO_SEGMENT_NUMBER + AUDIO_PACKET_COUNT):
        expected_types[f"{base}microphone1/segment_{number:04d}.m4s"] = "audio/iso.segment"
    if len(received) != len(expected_types):
        raise RuntimeError(f"expected {len(expected_types)} uploaded CMAF objects, got {len(received)}")
    objects = {entry["path"]: entry for entry in received}
    if set(objects) != set(expected_types):
        raise RuntimeError(f"unexpected CMAF paths: {sorted(objects)}")
    for path, content_type in expected_types.items():
        if objects[path]["content_type"] != content_type:
            raise RuntimeError(f"wrong content type for {path}")

    def has_last_segment_brand(path):
        segment = bytes.fromhex(objects[path]["body"])
        if len(segment) < 16 or segment[4:8] != b"styp":
            raise RuntimeError(f"missing CMAF styp box in {path}")
        size = int.from_bytes(segment[:4], "big")
        if size < 16 or size > len(segment) or (size - 16) % 4:
            raise RuntimeError(f"malformed CMAF styp box in {path}")
        return b"lmsg" in (segment[offset:offset + 4] for offset in range(16, size, 4))

    def verify_prft(path, expected_ntp, expected_media):
        segment = bytes.fromhex(objects[path]["body"])
        if len(segment) < 8 or segment[4:8] != b"styp":
            raise RuntimeError(f"missing styp before prft in {path}")
        styp_size = int.from_bytes(segment[:4], "big")
        has_prft = segment[styp_size + 4:styp_size + 8] == b"prft"
        if not interface_1_naming:
            if has_prft:
                raise RuntimeError(f"SDK-compatible {path} unexpectedly has prft")
            return
        if not has_prft or styp_size + 32 > len(segment) or \
           int.from_bytes(segment[styp_size:styp_size + 4], "big") != 32:
            raise RuntimeError(f"missing version-1 prft before moof in {path}")
        fields = (
            int.from_bytes(segment[styp_size + 8:styp_size + 12], "big"),
            int.from_bytes(segment[styp_size + 12:styp_size + 16], "big"),
            int.from_bytes(segment[styp_size + 16:styp_size + 24], "big"),
            int.from_bytes(segment[styp_size + 24:styp_size + 32], "big"),
        )
        if fields != (0x01000000, 1, expected_ntp, expected_media) or \
           segment[styp_size + 36:styp_size + 40] != b"moof":
            raise RuntimeError(f"wrong prft time, track or placement in {path}: {fields}")

    video_path = f"{base}camera1/segment_1001.m4s"
    verify_prft(video_path, HOST_NTP_BASE, 0)
    if has_last_segment_brand(video_path) != interface_1_naming:
        raise RuntimeError("video final-segment signaling does not match ingest mode")
    final_audio_number = AUDIO_SEGMENT_NUMBER + AUDIO_PACKET_COUNT - 1
    for number in range(AUDIO_SEGMENT_NUMBER, final_audio_number + 1):
        audio_path = f"{base}microphone1/segment_{number:04d}.m4s"
        media_time = (number - AUDIO_SEGMENT_NUMBER) * AUDIO_PACKET_TICKS
        ntp_time = HOST_NTP_BASE + media_time * NTP_FRACTION_SCALE // AUDIO_TIMESCALE
        verify_prft(audio_path, ntp_time, media_time)
        expected_last = interface_1_naming and number == final_audio_number
        if has_last_segment_brand(audio_path) != expected_last:
            raise RuntimeError(f"audio final-segment signaling is wrong for {audio_path}")
    if interface_1_naming:
        first_paths = [entry["path"] for entry in received[:4]]
        expected_first_paths = ["/publishing/", f"{base}index.mpd",
                                f"{base}camera1/header.init", f"{base}microphone1/header.init"]
        if first_paths != expected_first_paths or received[0]["body"] != "":
            raise RuntimeError(f"Interface-1 probe/MPD/track-header order is wrong: {first_paths}")
    import xml.etree.ElementTree as ET
    root = ET.fromstring(bytes.fromhex(objects[f"{base}index.mpd"]["body"]))
    availability_start = root.get("availabilityStartTime")
    if interface_1_naming:
        if availability_start != "1970-01-01T00:00:00Z":
            raise RuntimeError(f"Interface-1 MPD availability start is wrong: {availability_start}")
    elif availability_start is not None:
        raise RuntimeError("SDK-compatible MPD unexpectedly has an availability start")
    ns = {"dash": "urn:mpeg:dash:schema:mpd:2011"}
    sets = root.findall(".//dash:AdaptationSet", ns)
    if len(sets) != 2 or [item.get("contentType") for item in sets] != ["video", "audio"]:
        raise RuntimeError("MPD does not advertise separate video and audio AdaptationSets")
    templates = [item.find(".//dash:SegmentTemplate", ns) for item in sets]
    if interface_1_naming:
        initialization_templates = [item.get("initialization", "") for item in templates]
        media_templates = [item.get("media", "") for item in templates]
        if initialization_templates != ["$RepresentationID$/header.init"] * 2 or \
           media_templates != ["$RepresentationID$/segment_$Number%04d$.m4s"] * 2:
            raise RuntimeError("MPD lacks shared Interface-1 SegmentTemplate paths")
        if any(value.count("$RepresentationID$") != 1 for value in initialization_templates + media_templates) \
           or any(value.count("$Number%04d$") != 1 for value in media_templates):
            raise RuntimeError("MPD has invalid Interface-1 template token counts")
    for adaptation, name, count, duration in ((sets[0], "camera1", 1, 1000),
                                              (sets[1], "microphone1", AUDIO_PACKET_COUNT, 20)):
        representation = adaptation.find("dash:Representation", ns)
        template = adaptation.find(".//dash:SegmentTemplate", ns)
        timeline = adaptation.findall(".//dash:SegmentTimeline/dash:S", ns)
        if representation is None or template is None or len(timeline) != count \
           or any(int(item.get("d", "0")) != duration for item in timeline) \
           or int(template.get("timescale", "0")) != 1000 \
           or int(template.get("startNumber", "0")) != AUDIO_SEGMENT_NUMBER:
            raise RuntimeError(f"invalid {name} MPD timing")
        initialization_reference = template.get("initialization", "").replace("$RepresentationID$", name)
        media_reference = template.get("media", "").replace("$RepresentationID$", name)
        if representation.get("id") != name or initialization_reference != f"{name}/{video_initialization if name == 'camera1' else audio_initialization}" \
           or media_reference != f"{name}/segment_$Number%04d$.m4s":
            raise RuntimeError(f"invalid {name} MPD object references")
        for number in range(AUDIO_SEGMENT_NUMBER, AUDIO_SEGMENT_NUMBER + count):
            media = f"{base}{name}/segment_{number:04d}.m4s"
            if media not in objects:
                raise RuntimeError(f"MPD references missing {name} media segment {number}")
    if sets[1].find("dash:Representation", ns).get("codecs") != "opus":
        raise RuntimeError("MPD does not advertise Opus audio")
    initialization = bytes.fromhex(objects[f"{base}camera1/{video_initialization}"]["body"])
    audio_initialization_bytes = bytes.fromhex(objects[f"{base}microphone1/{audio_initialization}"]["body"])

    def verify_bitrate_box(header, expected, track):
        positions = [index for index in range(len(header)) if header.startswith(b"btrt", index)]
        if not interface_1_naming:
            if positions:
                raise RuntimeError(f"SDK-compatible {track} header unexpectedly has btrt")
            return
        if len(positions) != 1:
            raise RuntimeError(f"Interface-1 {track} header needs one btrt box")
        position = positions[0]
        if position < 4 or position + 16 > len(header) or \
           int.from_bytes(header[position - 4:position], "big") != 20:
            raise RuntimeError(f"malformed {track} btrt box")
        values = tuple(int.from_bytes(header[position + offset:position + offset + 4], "big")
                       for offset in (4, 8, 12))
        if values != expected:
            raise RuntimeError(f"wrong {track} btrt values: {values}")

    verify_bitrate_box(initialization, (16_000, 256_000, 128_000), "video")
    verify_bitrate_box(audio_initialization_bytes, (4_000, 64_000, 32_000), "audio")
    segment = bytes.fromhex(objects[f"{base}camera1/segment_1001.m4s"]["body"])
    stream = directory / "uploaded.mp4"
    stream.write_bytes(initialization + segment)
    result = subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
         "-show_entries", "stream=codec_name,width,height,nb_read_frames", "-of", "json", str(stream)],
        text=True,
    )
    decoded = json.loads(result)["streams"]
    if len(decoded) != 1 or decoded[0].get("codec_name") != "h264" or \
       decoded[0].get("width") != 64 or decoded[0].get("height") != 64 or \
       decoded[0].get("nb_read_frames") != "3":
        raise RuntimeError(f"FFprobe did not decode three uploaded H.264 frames: {decoded}")
    frame_data = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_frames",
         "-show_entries", "frame=best_effort_timestamp,pict_type", "-of", "json", str(stream)],
        text=True,
    ))["frames"]
    if [frame.get("best_effort_timestamp") for frame in frame_data] != [0, 30000, 60000] or \
       [frame.get("pict_type") for frame in frame_data] != ["I", "P", "P"]:
        raise RuntimeError(f"unexpected uploaded CMAF frame timing/types: {frame_data}")
    frame_hashes = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", str(stream), "-frames:v", "3", "-f", "framemd5", "-"],
        text=True,
    )
    frames = [line for line in frame_hashes.splitlines() if line and not line.startswith("#")]
    if len(frames) != 3 or len({line.split(",")[-1].strip() for line in frames}) != 3:
        raise RuntimeError(f"FFmpeg did not decode three changing uploaded frames: {frame_hashes}")
    audio = directory / "uploaded_audio.mp4"
    with audio.open("wb") as output:
        output.write(audio_initialization_bytes)
        for number in range(AUDIO_SEGMENT_NUMBER, AUDIO_SEGMENT_NUMBER + AUDIO_PACKET_COUNT):
            output.write(bytes.fromhex(objects[f"{base}microphone1/segment_{number:04d}.m4s"]["body"]))
    audio_info = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_packets", "-select_streams", "a:0",
         "-show_entries", "stream=codec_name,sample_rate,channels,nb_read_packets", "-of", "json", str(audio)],
        text=True,
    ))["streams"]
    if len(audio_info) != 1 or audio_info[0].get("codec_name") != "opus" \
       or audio_info[0].get("sample_rate") != "48000" \
       or audio_info[0].get("channels") != 1 \
       or audio_info[0].get("nb_read_packets") != str(AUDIO_PACKET_COUNT):
        raise RuntimeError(f"FFprobe did not parse fifty uploaded Opus packets: {audio_info}")
    pcm = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", str(audio), "-f", "s16le", "-ac", "1", "-ar", "48000", "-"],
    )
    samples = [int.from_bytes(pcm[index : index + 2], "little", signed=True)
               for index in range(0, len(pcm), 2)]
    energy = sum(abs(sample) for sample in samples) // max(1, len(samples))
    if not 47_000 <= len(samples) <= 48_000 or energy < 100:
        raise RuntimeError(f"FFmpeg did not decode one second of audible Opus: {len(samples)} samples, energy {energy}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--interface-1-naming", action="store_true")
    args = parser.parse_args()
    directory = args.work_dir.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    generate_sample(directory)
    certificate = directory / "cert.pem"
    key = directory / "key.pem"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
         "-keyout", str(key), "-out", str(certificate), "-subj", "/CN=localhost",
         "-addext", "subjectAltName=IP:127.0.0.1"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
    )
    port_file = directory / "peer-port"
    peer_log = directory / "peer.log"
    with peer_log.open("wb") as output:
        peer_command = ["python3", "e2e/support/cmaf_ingest_peer.py", "--certificate", str(certificate),
                        "--key", str(key), "--port-file", str(port_file)]
        if args.interface_1_naming:
            peer_command.append("--allow-empty-probe")
            peer_command.append("--track-connections")
        peer = subprocess.Popen(
            peer_command,
            stdout=output, stderr=subprocess.STDOUT,
        )
        try:
            port = wait_for_peer(port_file, peer)
            url = f"https://127.0.0.1:{port}/publishing/"
            environment = {
                "PUSH_AV_CMAF_PEER_URL": url,
                "PUSH_AV_CMAF_PEER_CA": str(certificate),
            }
            if args.interface_1_naming:
                environment["PUSH_AV_CMAF_NAMING"] = "dash-if-interface-1"
            subprocess.run(
                ["crystal", "run", "e2e/push_av_av_peer.cr", "--error-trace", "--", str(directory)],
                env={**os.environ, **environment}, check=True,
            )
            context = ssl.create_default_context(cafile=str(certificate))
            with urlopen(f"https://127.0.0.1:{port}/__received", context=context, timeout=10) as response:
                received = json.load(response)
            verify_uploaded_media(received, directory, args.interface_1_naming)
            if args.interface_1_naming:
                with urlopen(f"https://127.0.0.1:{port}/__connections", context=context, timeout=10) as response:
                    connections = json.load(response)
                if [entry["path"] for entry in connections] != [entry["path"] for entry in received]:
                    raise RuntimeError("Interface-1 connection trace lost or reordered CMAF objects")
                control = {entry["source_port"] for entry in connections
                           if entry["path"] in ("/publishing/", "/publishing/index.mpd")}
                video = {entry["source_port"] for entry in connections
                         if entry["path"].startswith("/publishing/camera1/")}
                audio = {entry["source_port"] for entry in connections
                         if entry["path"].startswith("/publishing/microphone1/")}
                if len(control) != 1 or len(video) != 1 or len(audio) != 1 or \
                   len(control | video | audio) != 3:
                    raise RuntimeError(f"Interface-1 tracks did not use separate persistent TLS connections: {connections}")
            print("PASS: independent TLS peer received and decoded one Crystal Push AV H.264/Opus session")
        except Exception:
            if peer_log.exists():
                print(peer_log.read_text(errors="replace"))
            raise
        finally:
            peer.terminate()
            try:
                peer.wait(timeout=5)
            except subprocess.TimeoutExpired:
                peer.kill()
                peer.wait(timeout=5)


if __name__ == "__main__":
    main()
