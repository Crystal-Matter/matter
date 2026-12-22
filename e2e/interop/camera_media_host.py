#!/usr/bin/env python3
"""Optional test media host: synthetic H.264/Opus over real ICE/DTLS/SRTP.

The Crystal library owns Matter signaling and session scope. This process owns
the media engine and synthetic frame source used only by the GitHub E2E test.
"""

import asyncio
from fractions import Fraction
import math
import struct
from aiohttp import web
from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription, VideoStreamTrack
from aiortc.rtcrtpsender import RTCRtpSender
from aiortc.sdp import candidate_from_sdp
from av import AudioFrame, VideoFrame

PORT = 18753
WIDTH = 320
HEIGHT = 180
peers = {}


class PatternTrack(VideoStreamTrack):
    def __init__(self, width=WIDTH, height=HEIGHT):
        super().__init__()
        self.frames = 0
        self.width = width
        self.height = height

    async def recv(self):
        pts, time_base = await self.next_timestamp()
        frame = VideoFrame(width=self.width, height=self.height, format="yuv420p")
        luminance = 76 if self.frames % 2 == 0 else 180
        frame.planes[0].update(bytes([luminance]) * (self.width * self.height))
        frame.planes[1].update(bytes([85]) * (self.width * self.height // 4))
        frame.planes[2].update(bytes([255]) * (self.width * self.height // 4))
        frame.pts = pts
        frame.time_base = time_base
        self.frames += 1
        return frame


class ToneTrack(AudioStreamTrack):
    SAMPLE_RATE = 48000
    SAMPLES_PER_FRAME = 960

    def __init__(self):
        super().__init__()
        self.frames = 0

    async def recv(self):
        await asyncio.sleep(self.SAMPLES_PER_FRAME / self.SAMPLE_RATE)
        first_sample = self.frames * self.SAMPLES_PER_FRAME
        samples = [int(10000 * math.sin(2 * math.pi * 440 *
                                       (first_sample + offset) / self.SAMPLE_RATE))
                   for offset in range(self.SAMPLES_PER_FRAME)]
        frame = AudioFrame(format="s16", layout="mono", samples=self.SAMPLES_PER_FRAME)
        frame.planes[0].update(struct.pack("<960h", *samples))
        frame.pts = first_sample
        frame.sample_rate = self.SAMPLE_RATE
        frame.time_base = Fraction(1, self.SAMPLE_RATE)
        self.frames += 1
        return frame


async def offer(request):
    body = await request.json()
    session_id = body["session_id"]
    if session_id in peers:
        raise web.HTTPConflict(text="duplicate session")
    pc = RTCPeerConnection()
    track = PatternTrack()
    sender = pc.addTrack(track)
    transceiver = next(t for t in pc.getTransceivers() if t.sender == sender)
    codecs = [codec for codec in RTCRtpSender.getCapabilities("video").codecs
              if codec.mimeType.lower() == "video/h264"]
    if not codecs:
        raise web.HTTPServiceUnavailable(text="H.264 codec unavailable")
    transceiver.setCodecPreferences(codecs)
    audio_track = None
    if body.get("audio"):
        audio_track = ToneTrack()
        audio_sender = pc.addTrack(audio_track)
        audio_transceiver = next(t for t in pc.getTransceivers() if t.sender == audio_sender)
        audio_codecs = [codec for codec in RTCRtpSender.getCapabilities("audio").codecs
                        if codec.mimeType.lower() == "audio/opus"]
        if not audio_codecs:
            raise web.HTTPServiceUnavailable(text="Opus codec unavailable")
        audio_transceiver.setCodecPreferences(audio_codecs)
    peers[session_id] = (pc, track, audio_track)
    await pc.setLocalDescription(await pc.createOffer())
    return web.json_response({"sdp": pc.localDescription.sdp})


async def answer(request):
    body = await request.json()
    pc, _track, _audio_track = peers[body["session_id"]]
    await pc.setRemoteDescription(RTCSessionDescription(sdp=body["sdp"], type="answer"))
    return web.json_response({"state": pc.connectionState})


async def accept_offer(request):
    """Answer a Matter Requestor's SDP offer with selected camera tracks."""
    body = await request.json()
    session_id = body["session_id"]
    if session_id in peers:
        raise web.HTTPConflict(text="duplicate session")
    video = body.get("video", True)
    audio = body.get("audio", False)
    if not video and not audio:
        raise web.HTTPBadRequest(text="no selected media tracks")
    # The SDK controller and answerer share one runner. Gather local
    # candidates without relying on a public STUN server or NAT hairpinning.
    pc = RTCPeerConnection(configuration=RTCConfiguration(iceServers=[]))

    @pc.on("connectionstatechange")
    def connection_state_changed():
        print(f"Session {session_id}: connection {pc.connectionState}", flush=True)

    @pc.on("iceconnectionstatechange")
    def ice_state_changed():
        print(f"Session {session_id}: ICE {pc.iceConnectionState}", flush=True)

    track = None
    if video:
        track = PatternTrack(width=640, height=480)
        sender = pc.addTrack(track)
        transceiver = next(t for t in pc.getTransceivers() if t.sender == sender)
        codecs = [codec for codec in RTCRtpSender.getCapabilities("video").codecs
                  if codec.mimeType.lower() == "video/h264"]
        if not codecs:
            raise web.HTTPServiceUnavailable(text="H.264 codec unavailable")
        transceiver.setCodecPreferences(codecs)
    audio_track = None
    if audio:
        audio_track = ToneTrack()
        sender = pc.addTrack(audio_track)
        transceiver = next(t for t in pc.getTransceivers() if t.sender == sender)
        codecs = [codec for codec in RTCRtpSender.getCapabilities("audio").codecs
                  if codec.mimeType.lower() == "audio/opus"]
        if not codecs:
            raise web.HTTPServiceUnavailable(text="Opus codec unavailable")
        transceiver.setCodecPreferences(codecs)
    peers[session_id] = (pc, track, audio_track)
    try:
        await pc.setRemoteDescription(RTCSessionDescription(sdp=body["sdp"], type="offer"))
        await pc.setLocalDescription(await pc.createAnswer())
    except Exception:
        peers.pop(session_id, None)
        await pc.close()
        raise
    return web.json_response({"sdp": pc.localDescription.sdp})


async def ice_candidates(request):
    body = await request.json()
    pc, _track, _audio_track = peers[body["session_id"]]
    for item in body["candidates"]:
        value = item["candidate"].removeprefix("a=").removeprefix("candidate:")
        candidate = candidate_from_sdp(value)
        candidate.sdpMid = item.get("sdp_mid") or None
        candidate.sdpMLineIndex = item.get("sdp_m_line_index")
        if candidate.sdpMid is None and candidate.sdpMLineIndex is None:
            candidate.sdpMLineIndex = 0
        print(f"Remote ICE candidate: {candidate.type} {candidate.protocol} "
              f"mid={candidate.sdpMid} index={candidate.sdpMLineIndex}", flush=True)
        await pc.addIceCandidate(candidate)
    return web.json_response({"state": pc.connectionState})


async def end(request):
    session_id = (await request.json())["session_id"]
    entry = peers.pop(session_id, None)
    if entry:
        await entry[0].close()
    return web.json_response({"ended": entry is not None})


async def state(request):
    return web.json_response({str(key): {"connection": pc.connectionState,
                                         "frames": track.frames if track else 0,
                                         "audio_frames": audio.frames if audio else 0}
                              for key, (pc, track, audio) in peers.items()})


async def shutdown(app):
    await asyncio.gather(*(pc.close() for pc, _track, _audio_track in peers.values()))
    peers.clear()


app = web.Application()
app.add_routes([web.post("/offer", offer), web.post("/answer", answer),
                web.post("/accept-offer", accept_offer), web.post("/ice-candidates", ice_candidates),
                web.post("/end", end), web.get("/state", state)])
app.on_shutdown.append(shutdown)

if __name__ == "__main__":
    web.run_app(app, host="127.0.0.1", port=PORT, access_log=None)
