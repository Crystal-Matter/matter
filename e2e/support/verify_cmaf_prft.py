"""Inspect the top-level producer reference time of a CMAF media segment."""

from pathlib import Path
import struct


def verify_prft(segment: Path, expected_ntp: int, expected_media_time: int):
    data = segment.read_bytes()
    boxes = []
    offset = 0
    while offset < len(data):
        if len(data) - offset < 8:
            raise RuntimeError("truncated top-level CMAF box")
        size, box_type = struct.unpack_from(">I4s", data, offset)
        if size < 8 or offset + size > len(data):
            raise RuntimeError(f"invalid top-level CMAF box {box_type!r} size {size}")
        boxes.append((box_type, data[offset : offset + size]))
        offset += size
    if [box_type for box_type, _ in boxes] != [b"styp", b"prft", b"moof", b"mdat"]:
        raise RuntimeError(f"expected styp/prft/moof/mdat, got {[box_type for box_type, _ in boxes]}")
    prft = boxes[1][1]
    if len(prft) != 32:
        raise RuntimeError(f"expected version-1 prft size 32, got {len(prft)}")
    _, _, version_and_flags, track_id, ntp, media_time = struct.unpack(">I4sIIQQ", prft)
    if (version_and_flags, track_id, ntp, media_time) != (0x01000000, 1, expected_ntp, expected_media_time):
        raise RuntimeError(f"unexpected prft fields: {(version_and_flags, track_id, ntp, media_time)}")
