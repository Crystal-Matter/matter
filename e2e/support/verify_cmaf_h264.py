"""Independent FFmpeg/ffprobe verification of Crystal's AVC CMAF boxes."""

import argparse
import json
from pathlib import Path
import re
import subprocess

from verify_cmaf_prft import verify_prft


def split_annex_b(data):
    markers = list(re.finditer(b"\x00\x00\x00\x01|\x00\x00\x01", data))
    for index, marker in enumerate(markers):
        end = markers[index + 1].start() if index + 1 < len(markers) else len(data)
        nal = data[marker.end() : end].rstrip(b"\x00")
        if nal:
            yield nal


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    directory = args.directory
    directory.mkdir(parents=True, exist_ok=True)
    h264 = directory / "encoded.h264"
    subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=64x64:rate=1",
         "-frames:v", "3", "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p",
         "-x264-params", "keyint=3:min-keyint=3:scenecut=0:bframes=0", "-f", "h264", str(h264)],
        check=True,
    )
    nals = list(split_annex_b(h264.read_bytes()))
    for name, nal_type in (("sps", 7), ("pps", 8), ("idr", 5)):
        selected = next((nal for nal in nals if nal[0] & 0x1F == nal_type), None)
        if selected is None:
            raise RuntimeError(f"generated sample has no {name} NAL unit")
        (directory / f"{name}.bin").write_bytes(selected)
    pictures = [nal for nal in nals if nal[0] & 0x1F in (1, 5)]
    if len(pictures) != 3 or [nal[0] & 0x1F for nal in pictures] != [5, 1, 1]:
        raise RuntimeError("expected one IDR and two non-IDR AVC access units")
    for index, nal in enumerate(pictures):
        (directory / f"frame_{index}.bin").write_bytes(nal)

    subprocess.run(
        ["crystal", "run", "e2e/cmaf_h264_fragment.cr", "--error-trace", "--", str(directory)],
        check=True,
    )
    verify_prft(directory / "segment_0001.m4s", 0xE8F07E8080000000, 0)
    stream = directory / "combined.mp4"
    result = subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
         "-show_entries", "stream=codec_name,width,height,nb_read_frames", "-of", "json", str(stream)],
        text=True,
    )
    decoded = json.loads(result)["streams"]
    if len(decoded) != 1 or decoded[0].get("codec_name") != "h264" or \
       decoded[0].get("width") != 64 or decoded[0].get("height") != 64 or \
       decoded[0].get("nb_read_frames") != "3":
        raise RuntimeError(f"ffprobe did not decode three 64x64 H.264 frames: {decoded}")
    frame_data = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_frames",
         "-show_entries", "frame=best_effort_timestamp,pict_type", "-of", "json", str(stream)],
        text=True,
    ))["frames"]
    if [frame.get("best_effort_timestamp") for frame in frame_data] != [0, 30000, 60000] or \
       [frame.get("pict_type") for frame in frame_data] != ["I", "P", "P"]:
        raise RuntimeError(f"unexpected CMAF frame timing/types: {frame_data}")
    frame_hashes = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", str(stream), "-frames:v", "3", "-f", "framemd5", "-"],
        text=True,
    )
    frames = [line for line in frame_hashes.splitlines() if line and not line.startswith("#")]
    if len(frames) != 3 or len({line.split(",")[-1].strip() for line in frames}) != 3:
        raise RuntimeError(f"FFmpeg did not decode three changing frames: {frame_hashes}")
    print("PASS: independent FFmpeg decoded three changing Crystal CMAF H.264 frames with timestamps")


if __name__ == "__main__":
    main()
