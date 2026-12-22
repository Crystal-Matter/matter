#!/usr/bin/env python3
"""Decode Crystal Camera Opus audio with the pinned SDK Camera Controller.

The SDK allocates an audio stream and offers WebRTC over CASE. Its untouched
WebRTC manager forwards received Opus RTP to localhost UDP port 5001, where
GStreamer decodes it to PCM for a sample-energy assertion.
"""

import argparse
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import time
from urllib.request import urlopen

from sdk_camera_controller_media import MEDIA_STATE, SDK_TAG, wait_for_host
from sdk_jfc_switch_smoke import ManagedProcess, SETUP_PIN_PATTERN

NODE_ID = 1


def wait_for_audio(host, decoder, pcm, timeout=90):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if host.process.poll() is not None:
            raise RuntimeError(f"media host exited {host.process.returncode}")
        if decoder.poll() is not None:
            raise RuntimeError(f"GStreamer Opus decoder exited {decoder.returncode}")
        if pcm.exists() and pcm.stat().st_size >= 48000 * 2:
            with urlopen(MEDIA_STATE, timeout=3) as response:
                sessions = json.load(response)
            if len(sessions) == 1:
                session = next(iter(sessions.values()))
                if session["connection"] == "connected" and session["audio_frames"] >= 10:
                    samples = struct.unpack("<48000h", pcm.read_bytes()[:48000 * 2])
                    energy = sum(abs(sample) for sample in samples) // len(samples)
                    if energy >= 500:
                        return energy, session["audio_frames"]
        time.sleep(0.5)
    raise RuntimeError("SDK Controller did not deliver decoded Opus audio samples")


def run(args):
    sdk = args.sdk.resolve()
    camera_binary = args.camera.resolve()
    controller_binary = sdk / "out/linux-x64-camera-controller-debug/chip-camera-controller"
    for binary in (camera_binary, controller_binary):
        if not binary.is_file() or not os.access(binary, os.X_OK):
            raise RuntimeError(f"missing executable: {binary}")
    actual_tag = subprocess.check_output(
        ["git", "-C", str(sdk), "describe", "--tags", "--exact-match", "HEAD"],
        text=True,
    ).strip()
    if actual_tag != SDK_TAG:
        raise RuntimeError(f"expected official SDK {SDK_TAG}, got {actual_tag}")

    logs = args.log_dir.resolve()
    logs.mkdir(parents=True, exist_ok=True)
    camera_state = logs / "camera-state"
    controller_state = logs / "controller-state"
    for directory in (camera_state, controller_state):
        directory.mkdir(exist_ok=True)
    pcm = logs / "audio.pcm"

    processes = []
    decoder = None
    decoder_log = (logs / "decoder.log").open("wb")
    try:
        host = ManagedProcess("media-host", [str(args.media_python.absolute()),
                              str(Path(__file__).with_name("camera_media_host.py"))], logs, logs)
        processes.append(host)
        host.start_background_drain()
        wait_for_host(host)

        decoder = subprocess.Popen([
            "gst-launch-1.0", "-q", "udpsrc", "port=5001",
            "caps=application/x-rtp,media=audio,encoding-name=OPUS,payload=111,clock-rate=48000",
            "!", "rtpopusdepay", "!", "opusdec", "!", "audioconvert", "!",
            "audioresample", "!", "audio/x-raw,format=S16LE,rate=48000,channels=1",
            "!", "filesink", f"location={pcm}",
        ], stdout=decoder_log, stderr=subprocess.STDOUT, start_new_session=True)

        camera = ManagedProcess("camera", [str(camera_binary), "--no-interactive"],
                                camera_state, logs)
        processes.append(camera)
        pin = camera.expect(SETUP_PIN_PATTERN, 60).group(1)
        camera.expect(r"Starting in Commissioning Mode", 60)
        camera.start_background_drain()

        controller = ManagedProcess("sdk-camera-controller",
                                    [str(controller_binary), "--storage-directory",
                                     str(controller_state), "--commissioner-vendor-id", "0xFFF1"],
                                    controller_state, logs)
        processes.append(controller)
        controller.expect(r">>>[ \t]*", 90)
        paired = controller.command(f"pairing onnetwork {NODE_ID} {pin}")
        controller.expect(r"Commissioning complete.*success", 180, paired)
        controller.expect(r">>>[ \t]*", 30, paired)

        allocated = controller.command(
            f"cameraavstreammanagement audio-stream-allocate 3 0 1 48000 64000 16 {NODE_ID} 1"
        )
        # The SDK generic command path logs this response as raw TLV rather
        # than through its generated AudioStreamAllocateResponse field logger.
        audio_id = int(controller.expect(
            r"CommandId = 0x1,[\s\S]*?CommandFields =[\s\S]*?0x0 = (\d+) \(unsigned\)",
            90, allocated,
        ).group(1))
        controller.expect(r">>>[ \t]*", 30, allocated)
        connected = controller.command(f"webrtc connect {NODE_ID} 1")
        controller.expect(r"Attempting to establish WebRTC connection", 30, connected)
        controller.expect(r">>>[ \t]*", 30, connected)
        offered = controller.command(f"webrtc provide-offer 3 --audio-stream-id {audio_id}")
        controller.expect(r"WebRTCProviderClient::HandleProvideOfferResponse", 90, offered)
        controller.expect(r"WebRTCManager::HandleAnswer", 90, offered)
        # Keep the SDK PTY writable while the decoder runs.
        controller.start_background_drain()
        energy, frames = wait_for_audio(host, decoder, pcm)
        print(f"PASS: SDK Camera Controller decoded {frames} synthetic Opus frames "
              f"with mean PCM amplitude {energy}", flush=True)
    finally:
        for process in reversed(processes):
            process.close()
        if decoder is not None:
            decoder.terminate()
            try:
                decoder.wait(timeout=5)
            except subprocess.TimeoutExpired:
                decoder.kill()
                decoder.wait(timeout=5)
        decoder_log.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path, required=True)
    parser.add_argument("--camera", type=Path, required=True)
    parser.add_argument("--media-python", type=Path, required=True)
    parser.add_argument("--log-dir", type=Path, required=True)
    args = parser.parse_args()
    try:
        run(args)
    except (OSError, RuntimeError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
