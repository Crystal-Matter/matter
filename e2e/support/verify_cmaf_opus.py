"""Independent FFmpeg/FFprobe verification of Crystal's Opus CMAF boxes."""

import argparse
import json
from pathlib import Path
import subprocess

from verify_cmaf_prft import verify_prft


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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    directory = args.directory
    directory.mkdir(parents=True, exist_ok=True)
    opus = directory / "tone.opus"
    subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.2",
         "-c:a", "libopus", "-frame_duration", "20", "-f", "opus", str(opus)],
        check=True,
    )
    packets = list(ogg_packets(opus.read_bytes()))
    if len(packets) < 6 or not packets[0].startswith(b"OpusHead") or not packets[1].startswith(b"OpusTags"):
        raise RuntimeError("FFmpeg did not generate OpusHead, OpusTags and audio")
    (directory / "opus_head.bin").write_bytes(packets[0])
    for index, packet in enumerate(packets[2:6], start=1):
        (directory / f"packet_{index:04}.bin").write_bytes(packet)

    subprocess.run(
        ["crystal", "run", "e2e/cmaf_opus_fragment.cr", "--error-trace", "--", str(directory)],
        check=True,
    )
    verify_prft(directory / "segment_0001.m4s", 0xE8F07E8080000000, 0)
    stream = directory / "combined.mp4"
    result = subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_packets", "-select_streams", "a:0",
         "-show_entries", "stream=codec_name,sample_rate,channels,nb_read_packets", "-of", "json", str(stream)],
        text=True,
    )
    streams = json.loads(result)["streams"]
    if len(streams) != 1 or streams[0].get("codec_name") != "opus" or \
       streams[0].get("sample_rate") != "48000" or streams[0].get("channels") != 1 or \
         streams[0].get("nb_read_packets") != "4":
        raise RuntimeError(f"ffprobe did not parse four Opus packets at 48 kHz: {streams}")
    packet_result = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_packets",
         "-show_entries", "packet=pts,dts,duration", "-of", "json", str(stream)],
        text=True,
    ))["packets"]
    timing = [(int(packet["pts"]), int(packet["dts"])) for packet in packet_result]
    if timing != [(index * 960, index * 960) for index in range(4)]:
        raise RuntimeError(f"ffprobe Opus packet timestamps differ from 48 kHz/20 ms samples: {packet_result}")
    durations = [int(packet["duration"]) for packet in packet_result if "duration" in packet]
    if any(duration != 960 for duration in durations):
        raise RuntimeError(f"ffprobe Opus packet durations differ from 20 ms: {packet_result}")
    pcm = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", str(stream), "-f", "s16le", "-ac", "1", "-ar", "48000", "-"],
    )
    samples = [int.from_bytes(pcm[offset : offset + 2], "little", signed=True)
               for offset in range(0, len(pcm), 2)]
    energy = sum(abs(sample) for sample in samples) // max(1, len(samples))
    if len(samples) < 2500 or energy < 100:
        raise RuntimeError(f"FFmpeg did not decode audible Opus PCM: {len(samples)} samples, energy {energy}")
    print(f"PASS: independent FFmpeg decoded four timed Crystal Opus packets: {len(samples)} samples, energy {energy}")


if __name__ == "__main__":
    main()
