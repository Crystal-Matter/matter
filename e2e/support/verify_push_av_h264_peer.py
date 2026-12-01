"""Decode H.264 CMAF uploaded by Crystal Push AV to an independent TLS peer."""

import argparse
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import time
from urllib.request import urlopen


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


def wait_for_peer(port_file, peer, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if peer.poll() is not None:
            raise RuntimeError(f"independent peer exited with {peer.returncode}")
        if port_file.exists() and port_file.stat().st_size:
            return int(port_file.read_text())
        time.sleep(0.1)
    raise RuntimeError("independent peer did not publish its port")


def verify_uploaded_media(received, directory):
    base = "/publishing/session_44/"
    expected_types = {
        f"{base}index.mpd": "application/dash+xml",
        f"{base}camera1/camera1.init": "video/mp4",
        f"{base}camera1/segment_1001.m4s": "video/iso.segment",
    }
    if len(received) != len(expected_types):
        raise RuntimeError(f"expected three uploaded CMAF objects, got {received}")
    objects = {entry["path"]: entry for entry in received}
    if set(objects) != set(expected_types):
        raise RuntimeError(f"unexpected CMAF paths: {sorted(objects)}")
    for path, content_type in expected_types.items():
        if objects[path]["content_type"] != content_type:
            raise RuntimeError(f"wrong content type for {path}")
    initialization = bytes.fromhex(objects[f"{base}camera1/camera1.init"]["body"])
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", type=Path, required=True)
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
        peer = subprocess.Popen(
            ["python3", "e2e/support/cmaf_ingest_peer.py", "--certificate", str(certificate),
             "--key", str(key), "--port-file", str(port_file)],
            stdout=output, stderr=subprocess.STDOUT,
        )
        try:
            port = wait_for_peer(port_file, peer)
            url = f"https://127.0.0.1:{port}/publishing/"
            environment = {
                "PUSH_AV_CMAF_PEER_URL": url,
                "PUSH_AV_CMAF_PEER_CA": str(certificate),
            }
            subprocess.run(
                ["crystal", "run", "e2e/push_av_h264_peer.cr", "--error-trace", "--", str(directory)],
                env={**os.environ, **environment}, check=True,
            )
            context = ssl.create_default_context(cafile=str(certificate))
            with urlopen(f"https://127.0.0.1:{port}/__received", context=context, timeout=10) as response:
                received = json.load(response)
            verify_uploaded_media(received, directory)
            print("PASS: independent TLS peer received and decoded three changing Crystal Push AV H.264 CMAF frames")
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
