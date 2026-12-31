#!/usr/bin/env python3
"""
Deterministic local fixture server for YouTubeTV tvOS unit tests, Release tests,
XCUIRemote UI tests, and simulator startup/TTFF benchmarks.

Run `python3 Scripts/youtube_fixture_server.py` and wait for the ready message. Requires
Python 3.10+ (standard library) and an ffmpeg on PATH with lavfi, libx264, AAC, MJPEG,
WebVTT and HLS support. Use --media-dir to reuse a private, dedicated media cache.

Provides:
- Account data for 2 isolated test accounts (`acct_a`, `acct_b`), selected by the plain
  `X-Fixture-Account` label. No credentials: the server issues and accepts no tokens.
- Account data routes (/youtube/v3/channels, subscriptions, playlists, playlistItems,
  videos, search), kept in the shape the fixture tests were written against
- Watch history for the signed-in account, in pages of eight (/fixture/history)
- Watch reporting as YouTube takes it: the account's tracking values with a player answer
  (/fixture/player), and the stats server the app reports watches to (/api/stats/playback,
  /api/stats/watchtime). A credited report puts the video first in the account's history and
  sets the place its cards carry. /debug/stats lists every report; POST /debug/watch-tracking
  {"mode": "none"} makes player answers carry no tracking
- Thin Stream Resolver (/v1/resolve/{videoId}) serving real FFmpeg-generated MP4/HLS streams
- Deterministic test progress endpoint (/v1/test-progress) for testing pause, seek,
  exit, relaunch, account isolation, and cross-device resume
- Distinct generated 16:9 artwork thumbnails (/art/{videoId}.jpg)
- Fault/delay/throttle injection (/debug/fault)
- A 10-minute chaptered, timecoded video with storyboard sheets for every video (/debug/playback)
- An HLS stream that carries its own subtitles, for every video (/debug/playback, profile "hls")
- A 720p/1080p HLS stream with separate English and Spanish audio (/media/hls/quality.m3u8)
- A mixed VP9 ladder for HDR switching (/debug/playback, profile "hdr", needs libvpx-vp9)
- Caption tracks for every resolved video (/captions/{trackId}.vtt): English and Spanish from
  the uploader, and English from speech recognition, each with a cue every two seconds
- `--replay <dir>`: an optional local catalog (see Replay), served on `youtubei/v1` with artwork,
  and every video resolving to a 1080p, 5 Mbit/s local stream
- `--network <profile>`: latency, jitter and bandwidth on every response except /debug, /healthz
  and the Lounge stream (NETWORK_PROFILES; change it while running with POST /debug/network)
- `--request-log <file>`: one JSON line per request with its arrival and end times (Unix
  seconds), the delay injected and the bytes sent, joined to the app's `--profile` trace by the
  X-Profile-Request header
"""

from __future__ import annotations

import argparse
import ctypes
import gzip
import hashlib
import json
import os
import queue
import random
import re
import socket
import struct
import subprocess
import tempfile
import threading
import time
import zlib
from contextlib import nullcontext
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlparse

FFMPEG = ["ffmpeg", "-nostdin", "-loglevel", "error"]
LOUNGE_VIDEO_IDS = ("fixture_000", "fixture_004")
# Core only accepts HTTPS thumbnails. ImagePipeline routes this host back to the local fixture.
ARTWORK_BASE = "https://artwork.fixture.invalid"

VIDEOS = {
    "vid_alpine_4k": {
        "id": "vid_alpine_4k",
        "title": "Dolomites Sunrise in 4K HDR — Ridge Trail Documentary",
        "channelId": "UC_cinema_fixture_000001",
        "channelTitle": "Alpine Frame",
        "description": "0:00 Trailhead\n1:30 Ridge Ascent\n5:00 Summit Panorama\nShot on location across the Italian Dolomites.",
        "duration": "PT14M20S",
        "durationSeconds": 860.0,
        "publishedAt": "2026-11-18T14:00:00Z",
        "viewCount": "1420000",
        "rgb": (42, 88, 148),
    },
    "vid_synth_lab": {
        "id": "vid_synth_lab",
        "title": "Inside Analog Tape Delays & Modular Echoes",
        "channelId": "UC_audio_fixture_0000002",
        "channelTitle": "Signal Craft",
        "description": "0:00 Tape Loop Mechanics\n0:06 Spring Reverb\nBuilding warm studio echoes from scratch.",
        "duration": "PT22M45S",
        "durationSeconds": 1365.0,
        "publishedAt": "2026-11-29T18:30:00Z",
        "viewCount": "318400",
        "rgb": (152, 64, 48),
    },
    "vid_tokyo_night": {
        "id": "vid_tokyo_night",
        "title": "Shinjuku After Midnight — Rain Walk & City Soundscape",
        "channelId": "UC_walks_fixture_0000003",
        "channelTitle": "Nocturne Walks",
        "description": "Uninterrupted binaural evening walk through Tokyo.",
        "duration": "PT48M10S",
        "durationSeconds": 2890.0,
        "publishedAt": "2026-12-01T10:15:00Z",
        "viewCount": "894000",
        "rgb": (84, 52, 138),
    },
    "vid_espresso_eng": {
        "id": "vid_espresso_eng",
        "title": "Pressure Profiling Espresso: Why Flow Rate Beats Bar",
        "channelId": "UC_coffee_fixture_000004",
        "channelTitle": "Extraction Lab",
        "description": "Comparing flat 9-bar shots against declining flow curves.",
        "duration": "PT18M05S",
        "durationSeconds": 1085.0,
        "publishedAt": "2026-12-03T12:00:00Z",
        "viewCount": "512000",
        "rgb": (122, 82, 46),
    },
    "vid_swift_tvos": {
        "id": "vid_swift_tvos",
        "title": "Designing 60fps Focus & Liquid Glass Interfaces for Apple TV",
        "channelId": "UC_dev_fixture_000000005",
        "channelTitle": "Living Room UI",
        "description": "Practical lessons from profiling tvOS shelves and custom players.",
        "duration": "PT31M12S",
        "durationSeconds": 1872.0,
        "publishedAt": "2026-12-04T16:00:00Z",
        "viewCount": "96200",
        "rgb": (38, 118, 108),
    },
    "vid_guest_only": {
        "id": "vid_guest_only",
        "title": "Acoustic Fingerstyle Etude in Open D",
        "channelId": "UC_guitar_fixture_000006",
        "channelTitle": "Cedar & Spruce",
        "description": "Solo acoustic piece visible only on Account B.",
        "duration": "PT8M40S",
        "durationSeconds": 520.0,
        "publishedAt": "2026-11-22T09:00:00Z",
        "viewCount": "45100",
        "rgb": (74, 110, 58),
    },
}

ACCOUNTS = {
    "acct_a": {
        "accountId": "acct_a",
        "channelId": "UC_acct_a",
        "title": "Viewer A",
        "likesPlaylist": "LL_acct_a",
        "subscriptions": [
            {"id": VIDEOS["vid_alpine_4k"]["channelId"], "title": "Alpine Frame"},
            {"id": VIDEOS["vid_synth_lab"]["channelId"], "title": "Signal Craft"},
            {"id": VIDEOS["vid_tokyo_night"]["channelId"], "title": "Nocturne Walks"},
            {"id": VIDEOS["vid_swift_tvos"]["channelId"], "title": "Living Room UI"},
        ],
        "playlists": [
            {"id": "PL_weekend", "title": "Weekend Queue", "videos": ["vid_alpine_4k", "vid_tokyo_night", "vid_espresso_eng"]},
            {"id": "PL_audio", "title": "Studio & Sound", "videos": ["vid_synth_lab", "vid_swift_tvos"]},
        ],
        "likes": ["vid_swift_tvos", "vid_espresso_eng", "vid_alpine_4k"],
        # Watch history, most recent first (/fixture/history).
        "history": [
            "vid_tokyo_night", "vid_synth_lab", "vid_rec_03", "vid_alpine_4k", "vid_rec_07",
            "vid_espresso_eng", "vid_rec_01", "vid_swift_tvos", "vid_rec_11", "vid_rec_05",
            "vid_rec_14", "vid_rec_09", "vid_rec_02", "vid_rec_16",
        ],
    },
    "acct_b": {
        "accountId": "acct_b",
        "channelId": "UC_acct_b",
        "title": "Viewer B",
        "likesPlaylist": "LL_acct_b",
        "subscriptions": [
            {"id": VIDEOS["vid_guest_only"]["channelId"], "title": "Cedar & Spruce"},
        ],
        "playlists": [
            {"id": "PL_guest", "title": "Acoustic Sessions", "videos": ["vid_guest_only"]},
        ],
        "likes": ["vid_guest_only"],
    },
}

# The videos each Home topic (public browse ID) lists. `--catalog` adds to them.
TOPIC_VIDEOS = {
    "UCYfdidRxbB8Qhf0Nx7ioOYw": ["vid_alpine_4k", "vid_tokyo_night", "vid_espresso_eng"],
    "UC-9-kyTW8ZkZNDHQJ6FgpwQ": ["vid_synth_lab", "vid_guest_only", "vid_tokyo_night"],
    "UCOpNcN46UbXVtpKMrmU4Abg": ["vid_swift_tvos", "vid_alpine_4k", "vid_synth_lab"],
    "UCtFRv9O2AHqOZjjynzrv-xg": ["vid_espresso_eng", "vid_swift_tvos", "vid_alpine_4k"],
    "UCEgdi0XIXXZ-qJOFPf4JSKw": ["vid_alpine_4k", "vid_swift_tvos", "vid_tokyo_night"],
    "UC4R8DWoMoI7CAwX8_LjQHig": ["vid_tokyo_night", "vid_synth_lab", "vid_espresso_eng"],
}

UPLOADS_BY_PLAYLIST = {
    "UU_cinema_fixture_000001": ["vid_alpine_4k"],
    "UU_audio_fixture_0000002": ["vid_synth_lab"],
    "UU_walks_fixture_0000003": ["vid_tokyo_night"],
    "UU_dev_fixture_000000005": ["vid_swift_tvos", "vid_espresso_eng"],
    "UU_guitar_fixture_000006": ["vid_guest_only"],
}

# Account A's recommendation feed has an initial page and three continuations. Each continuation
# deliberately repeats its first video from the previous page, as live feeds sometimes do.
RECOMMENDATION_IDS = [
    "vid_alpine_4k", "vid_synth_lab", "vid_tokyo_night", "vid_espresso_eng",
    "vid_swift_tvos", "vid_guest_only",
]
for i in range(18):
    vid = f"vid_rec_{i:02d}"
    RECOMMENDATION_IDS.append(vid)
    VIDEOS[vid] = {
        "id": vid,
        "title": f"Recommended {i + 1}: " + (
            "A Journey Through Design, Music, Food, and the Natural World",
            "The Workshop Sessions — Ideas Built for the Living Room",
            "Stories Worth Watching From Creators You Follow",
        )[i % 3],
        "channelId": f"UC_rec_fixture_{i % 8:09d}",
        "channelTitle": (
            "Field Notes", "Made By Hand", "Signal Path", "Open Roads",
            "Good Measure", "Night Window", "Frame By Frame", "Small Hours",
        )[i % 8],
        "description": "Fixture recommendation used to exercise automatic Home pagination.",
        "duration": f"PT{8 + i}M{(i * 17) % 60}S",
        "durationSeconds": float((8 + i) * 60 + (i * 17) % 60),
        "publishedAt": f"2026-12-{1 + i % 8:02d}T12:00:00Z",
        "viewCount": str(25_000 + i * 73_111),
        "rgb": (45 + (i * 29) % 150, 55 + (i * 47) % 140, 70 + (i * 61) % 130),
    }


def history_page(ids: list[str], page: int) -> tuple[list[str], int | None]:
    """Eight videos, then continuations of eight."""
    start = page * 8
    return ids[start : start + 8], page + 1 if start + 8 < len(ids) else None


def recommendation_page(page: int) -> tuple[list[str], int | None]:
    """Eight videos initially, then overlapping continuations with seven new videos each."""
    ids = RECOMMENDATION_IDS + sorted(vid for vid in VIDEOS if vid.startswith("vid_cat_"))
    start = page * 7
    if start >= len(ids):
        return [], None
    page_ids = ids[start : min(start + 8, len(ids))]
    return page_ids, page + 1 if start + 8 < len(ids) else None


def avatar_png(channel_id: str) -> bytes:
    """A square image for one channel, coloured by the channel's ID, so each channel has its own."""
    seed = zlib.crc32(channel_id.encode("utf-8"))
    return make_png(176, 176, (70 + seed % 150, 70 + (seed >> 8) % 150, 70 + (seed >> 16) % 150))


def make_png(width: int, height: int, rgb: tuple[int, int, int]) -> bytes:
    """Generates a valid gradient PNG with zero external Python dependencies."""
    r0, g0, b0 = rgb
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        fy = y / max(1, height - 1)
        for x in range(width):
            fx = x / max(1, width - 1)
            r = min(255, int(r0 * (0.45 + 0.55 * (1 - fy)) + 30 * fx))
            g = min(255, int(g0 * (0.45 + 0.55 * (1 - fy)) + 20 * (1 - fx)))
            b = min(255, int(b0 * (0.45 + 0.55 * (1 - fy)) + 40 * fy))
            raw.extend((r, g, b))

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + chunk(b"IEND", b"")
    )


def ensure_sample_mp4(media_dir: Path) -> Path:
    mp4 = media_dir / "sample.mp4"
    if mp4.exists():
        return mp4
    media_dir.mkdir(parents=True, exist_ok=True)
    cmd = FFMPEG + [
        "-y",
        "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=20",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=20",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "128k",
        "-movflags", "+faststart",
        str(mp4),
    ]
    subprocess.run(cmd, check=True)
    return mp4


class LoungeSession:
    def __init__(self, sid: str, gsid: str, screen_id: str, role: str, name: str, device_id: str = ""):
        self.sid = sid
        self.device_id = device_id
        self.gsid = gsid
        self.screen_id = screen_id
        self.role = role  # "LOUNGE_SCREEN" or "REMOTE_CONTROL"
        self.name = name
        self.aid = 2
        self.queue: queue.Queue = queue.Queue()
        self.closed = False

    def push(self, command: str, payload):
        if self.closed:
            return
        self.aid += 1
        self.queue.put((self.aid, command, payload))

    def close(self):
        self.closed = True
        self.queue.put(None)


def _merged(a: "LoungeSession", b: "LoungeSession") -> bool:
    """Like live YouTube, bindings that share a device `id` are one device: they neither see
    nor relay to each other. The test remote uses the screen ID as its `id`."""
    return a is not b and bool(a.device_id) and a.device_id == b.device_id


def encode_browser_channel_chunk(entries: list) -> bytes:
    """Encodes entries in multi-line Closure BrowserChannel format matching YouTube Lounge."""
    body = "[\n" + ",\n".join(json.dumps(e, separators=(",", ":")) for e in entries) + "\n]\n"
    framed = f"{len(body)}\n{body}"
    return framed.encode("utf-8")


CHAPTER_DEMO_SECONDS = 600
CHAPTER_DEMO_CHAPTERS = [
    ("Cold Open", 0),
    ("Gear Check", 75),
    ("The Long Climb", 190),
    ("Storm Rolls In", 330),
    ("Summit", 455),
    ("Credits", 560),
]
STORYBOARD_SECONDS_PER_FRAME = 5
STORYBOARD_GRID = 5


# The caption tracks of every resolved video: two languages the uploader wrote, and speech
# recognition under the name YouTube gives it. Each cue lasts CAPTION_CUE_SECONDS and says which
# cue it is and when it starts, so a test can tell the track and the moment from the text.
CAPTION_CUE_SECONDS = 2
CAPTION_TRACKS = {
    "en": {"languageCode": "en", "label": "English", "isAutoGenerated": False,
           "text": "Fixture caption {n} at {at}"},
    "es": {"languageCode": "es", "label": "Español", "isAutoGenerated": False,
           "text": "Subtítulo de prueba {n} en {at}"},
    "auto-en": {"languageCode": "en", "label": "English (auto-generated)", "isAutoGenerated": True,
                "text": "fixture auto caption {n} at {at}"},
}


def caption_tracks(base_url: str) -> list[dict]:
    """The `captions` of a resolve reply."""
    return [
        {"id": track_id, "languageCode": t["languageCode"], "label": t["label"],
         "isAutoGenerated": t["isAutoGenerated"], "url": f"{base_url}/captions/{track_id}.vtt"}
        for track_id, t in CAPTION_TRACKS.items()
    ]


def caption_vtt(track_id: str, seconds: int = CHAPTER_DEMO_SECONDS) -> str | None:
    """A track's WebVTT file, long enough for the longest fixture video."""
    track = CAPTION_TRACKS.get(track_id)
    if not track:
        return None

    def stamp(t: int) -> str:
        return f"{t // 3600:02d}:{t % 3600 // 60:02d}:{t % 60:02d}.000"

    blocks = ["WEBVTT"]
    for n, start in enumerate(range(0, seconds, CAPTION_CUE_SECONDS), start=1):
        text = track["text"].format(n=n, at=f"{start // 60}:{start % 60:02d}")
        blocks.append(f"{stamp(start)} --> {stamp(start + CAPTION_CUE_SECONDS)}\n{text}")
    return "\n\n".join(blocks) + "\n"


def clock_frames(seconds: int) -> bytes:
    """One 19x5 grayscale MM:SS frame per second. No system font or drawtext filter needed."""
    digits = {
        "0": "111101101101111", "1": "010110010010111", "2": "111001111100111",
        "3": "111001111001111", "4": "101101111001001", "5": "111100111001111",
        "6": "111100111101111", "7": "111001001001001", "8": "111101111101111",
        "9": "111101111001111", ":": "000010000010000",
    }
    frames = bytearray()
    for t in range(seconds):
        stamp = f"{t // 60:02d}:{t % 60:02d}"
        for row in range(0, 15, 3):
            line = "0".join(digits[c][row:row + 3] for c in stamp)
            frames.extend(255 if bit == "1" else 0 for bit in line)
    return bytes(frames)


def ensure_chapter_demo(media_dir: Path) -> Path:
    """A 10-minute video with its own time burnt into every frame, plus YouTube-style storyboard
    sheets (5x5 frames of 160x90, one every 5 s), so a preview can be checked against its target,
    and YouTube's own 336x188 frame for each chapter."""
    mp4 = media_dir / "chapters.mp4"
    sheets = media_dir / "sb"
    last_chapter = sheets / f"chapter_{CHAPTER_DEMO_CHAPTERS[-1][1]}.jpg"
    if mp4.exists() and (sheets / "M0.jpg").exists() and last_chapter.exists():
        return mp4
    media_dir.mkdir(parents=True, exist_ok=True)
    sheets.mkdir(parents=True, exist_ok=True)
    subprocess.run(FFMPEG + [
        "-y", "-f", "rawvideo", "-pixel_format", "gray", "-video_size", "19x5", "-framerate", "1", "-i", "pipe:0",
        "-f", "lavfi", "-i", f"sine=frequency=330:duration={CHAPTER_DEMO_SECONDS}",
        "-vf", "scale=684:180:flags=neighbor,format=yuv420p,pad=800:320:58:70,pad=1280:720:240:200:0x24507a,fps=30",
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "30", "-g", "60", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart",
        str(mp4),
    ], input=clock_frames(CHAPTER_DEMO_SECONDS), check=True)
    subprocess.run(FFMPEG + [
        "-y", "-i", str(mp4),
        # Frames at exactly 0 s, 5 s, 10 s… (the video runs at 30 frames a second).
        "-vf", f"select='not(mod(n\\,{30 * STORYBOARD_SECONDS_PER_FRAME}))',scale=160:90,"
               f"tile={STORYBOARD_GRID}x{STORYBOARD_GRID}",
        "-fps_mode", "vfr", "-start_number", "0", "-q:v", "4", str(sheets / "M%d.jpg"),
    ], check=True)
    for _, start in CHAPTER_DEMO_CHAPTERS:
        subprocess.run(FFMPEG + [
            "-y", "-ss", str(start), "-i", str(mp4),
            "-frames:v", "1", "-vf", "scale=336:188", "-q:v", "3", str(sheets / f"chapter_{start}.jpg"),
        ], check=True)
    return mp4


HLS_DEMO_SECONDS = 180


def ensure_hls_demo(media_dir: Path, source: Path) -> Path:
    """The first three minutes of the chaptered video as an HLS stream that carries its own English
    subtitles, a cue every two seconds, as YouTube's adaptive streams do. The player reads those
    from the stream; the resolve reply for it lists no caption files."""
    hls = media_dir / "hls"
    if (hls / "master.m3u8").exists():
        finish_hls_demo(hls)
        return hls
    hls.mkdir(parents=True, exist_ok=True)

    def stamp(seconds: int) -> str:
        return f"00:{seconds // 60:02d}:{seconds % 60:02d}.000"

    cues = "".join(
        f"{stamp(at)} --> {stamp(at + 2)}\nStream subtitle {at // 2 + 1} at {at // 60}:{at % 60:02d}\n\n"
        for at in range(0, HLS_DEMO_SECONDS, 2)
    )
    (hls / "source.vtt").write_text("WEBVTT\n\n" + cues)
    subprocess.run(FFMPEG + [
        "-y", "-t", str(HLS_DEMO_SECONDS), "-i", str(source), "-i", str(hls / "source.vtt"),
        "-map", "0:v", "-map", "0:a", "-map", "1:s", "-c:v", "copy", "-c:a", "copy", "-c:s", "webvtt",
        "-f", "hls", "-hls_time", "6", "-hls_playlist_type", "vod",
        "-hls_segment_filename", str(hls / "seg_%v_%03d.ts"), "-master_pl_name", "ffmpeg-master.m3u8",
        "-var_stream_map", "v:0,a:0,s:0,sgroup:subs,name:main", str(hls / "stream_%v.m3u8"),
    ], check=True)
    # Written last, and by hand: the subtitles are offered, not on by default.
    (hls / "master.m3u8").write_text(
        "#EXTM3U\n#EXT-X-VERSION:3\n"
        '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=NO,'
        'URI="stream_main_vtt.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=140000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",SUBTITLES="subs"\n'
        "stream_main.m3u8\n"
    )
    finish_hls_demo(hls)
    return hls


def finish_hls_demo(hls: Path) -> None:
    """What ffmpeg leaves out of the HLS stream, added once to a stream made before as well.

    Each WebVTT segment gets the X-TIMESTAMP-MAP that ties its cue times to the stream's clock.
    ffmpeg starts an MPEG-TS at 1.4 s (126000 ticks) and writes no map, so a player took the
    cues to be on the stream's clock already and showed each 1.4 s early.

    A second master playlist offers the same subtitles as forced ones, the lines a film needs
    whatever the viewer chose (profile "hls-forced")."""
    for segment in hls.glob("stream_main*.vtt"):
        text = segment.read_text()
        if "X-TIMESTAMP-MAP" not in text:
            segment.write_text(text.replace("WEBVTT\n", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\n", 1))
    (hls / "master-forced.m3u8").write_text(
        "#EXTM3U\n#EXT-X-VERSION:3\n"
        '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,'
        'FORCED=YES,URI="stream_main_vtt.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=140000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",SUBTITLES="subs"\n'
        "stream_main.m3u8\n"
    )


def ensure_hls_quality(hls: Path, source: Path) -> None:
    """Two real video sizes on the same clock, with a distinct tone for each language."""
    (hls / "quality.m3u8").write_text(
        "#EXTM3U\n#EXT-X-VERSION:3\n"
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English original",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="quality_en.m3u8"\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Spanish",LANGUAGE="es",DEFAULT=NO,AUTOSELECT=YES,URI="quality_es.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=160000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",AUDIO="audio"\n'
        "quality_720.m3u8\n"
        '#EXT-X-STREAM-INF:BANDWIDTH=240000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="audio"\n'
        "quality_1080.m3u8\n"
    )
    if (hls / "quality_es.m3u8").exists():
        return
    subprocess.run(FFMPEG + [
        "-y", "-t", "24", "-i", str(source),
        "-f", "lavfi", "-i", "sine=frequency=660:duration=24",
        "-map", "0:v", "-map", "0:v", "-map", "0:a", "-map", "1:a",
        "-c:v", "libx264", "-filter:v:1", "scale=1920:1080",
        "-preset", "veryfast", "-crf", "30", "-g", "60", "-sc_threshold", "0",
        "-c:a:0", "copy", "-c:a:1", "aac", "-b:a:1", "64k",
        "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod",
        "-hls_segment_filename", str(hls / "quality_%v_%03d.ts"),
        "-var_stream_map", "v:0,name:720 v:1,name:1080 a:0,name:en a:1,name:es", str(hls / "quality_%v.m3u8"),
    ], check=True)


CATALOG_WORDS = (
    "Restoring a 1968 Land Cruiser Frame-Off|Every Ramen Style Explained in One Bowl|I Built a Cabin With Hand Tools Only"
    "|The Hidden Engineering of Shinkansen Bogies|Lofi Rain Study Session — 3 Hours|Why Cast Iron Beats Nonstick (Tested)"
    "|Speedrunning the Hardest Level Ever Made|Night Dive With Bioluminescent Plankton|A Week Living on a Sailboat in Winter"
    "|Reviewing Every Apple TV Remote Ever|How Glaciers Carve Fjords — Animated|Street Food Tour: Hanoi After Dark"
    "|Building a 6502 Computer on Breadboards, Part 12|Pro Chef Rates Viral Pasta Hacks|The Loudest Cars at Le Mans 2026"
    "|Tiny Apartment Makeover Under $500|Climbing the Matterhorn Hörnli Ridge|Jazz Piano Voicings You Should Know"
).split("|")
CATALOG_CHANNELS = (
    "Overland Garage|Noodle Theory|Timber & Stone|Rail Mechanics|Quiet Hours|Kitchen Lab|Frame Perfect|Deep Blue"
    "|Harbor Life|Remote Archive|Earth Motion|Night Market|Bitwise Bench|Chef Reacts|Pit Lane|Small Spaces"
    "|Alpine Lines|Keys & Chords"
).split("|")


def add_catalog(count: int, media_dir: Path) -> dict[str, bytes]:
    """Adds `count` videos to the Home topics and acct_a's likes, each with its own 1280x720 JPEG
    (about 100 KB, like YouTube's large thumbnails), for scrolling long lists in benchmarks.
    Returns the artwork by video ID."""
    art_dir = media_dir / f"catalog-{count}"
    if not (art_dir / f"{count:04d}.jpg").exists():
        art_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(FFMPEG + [
            "-y",
            "-f", "lavfi", "-i", "gradients=s=1280x720:n=6:speed=0.11:r=2,format=yuv420p",
            "-f", "lavfi", "-i", "mandelbrot=s=1280x720:r=2:start_scale=1.5:end_scale=0.01:inner=period,format=yuv420p",
            "-filter_complex", "[0][1]blend=all_mode=softlight,noise=alls=10:allf=u,hue=H=t*1.3:s=1.3",
            "-frames:v", str(count), "-q:v", "4", str(art_dir / "%04d.jpg"),
        ], check=True)
    topics = list(TOPIC_VIDEOS)
    art: dict[str, bytes] = {}
    for i in range(count):
        vid = f"vid_cat_{i:04d}"
        channel = CATALOG_CHANNELS[i % len(CATALOG_CHANNELS)]
        seconds = 95 + (i * 397) % 3500
        VIDEOS[vid] = {
            "id": vid,
            "title": CATALOG_WORDS[i % len(CATALOG_WORDS)] + ("" if i < len(CATALOG_WORDS) else f" #{i}"),
            "channelId": f"UC_cat_fixture_{i % len(CATALOG_CHANNELS):09d}",
            "channelTitle": channel,
            "description": "Generated for scrolling benchmarks.",
            "duration": f"PT{seconds // 60}M{seconds % 60}S",
            "durationSeconds": float(seconds),
            "publishedAt": f"2026-11-{1 + i % 28:02d}T12:00:00Z",
            "viewCount": str(1200 + (i * 7919) % 4_000_000),
            "rgb": (60, 60, 80),
        }
        TOPIC_VIDEOS[topics[i % len(topics)]].append(vid)
        if i < 60:
            ACCOUNTS["acct_a"]["likes"].append(vid)
        art[vid] = (art_dir / f"{i + 1:04d}.jpg").read_bytes()
    return art



# Round trip and bandwidth of the link to YouTube, and the time YouTube itself takes to answer:
#   rtt_ms         added before every response (request out, first byte back)
#   jitter_ms      mean of an extra, exponentially distributed delay per response
#   down_mbps      one shared downlink for all connections (0: unlimited)
#   handshake_rtts extra round trips on a new connection (TCP + TLS 1.3 to a real HTTPS host)
#   api_ms         YouTube's own time for a youtubei/Data API answer
#   resolve_ms     the stream resolver's time for /v1/resolve
# These are assumptions for a home connection to YouTube's edge, not measurements of one.
NETWORK_PROFILES = {
    "none": dict(rtt_ms=0, jitter_ms=0, down_mbps=0, handshake_rtts=0, api_ms=0, resolve_ms=0),
    "wifi": dict(rtt_ms=15, jitter_ms=4, down_mbps=150, handshake_rtts=2, api_ms=120, resolve_ms=450),
    "cable": dict(rtt_ms=30, jitter_ms=8, down_mbps=50, handshake_rtts=2, api_ms=150, resolve_ms=600),
    "dsl": dict(rtt_ms=55, jitter_ms=15, down_mbps=12, handshake_rtts=2, api_ms=180, resolve_ms=800),
    "congested": dict(rtt_ms=120, jitter_ms=50, down_mbps=4, handshake_rtts=2, api_ms=250, resolve_ms=1200),
    # Outages. offline: open connections are closed and new ones reset as soon as they send a
    # request. blackhole: connections are accepted and requests read, but nothing is sent back
    # (responses already under way stop) until the profile changes, when they carry on.
    "offline": dict(rtt_ms=0, jitter_ms=0, down_mbps=0, handshake_rtts=0, api_ms=0, resolve_ms=0),
    "blackhole": dict(rtt_ms=0, jitter_ms=0, down_mbps=0, handshake_rtts=0, api_ms=0, resolve_ms=0),
}
UNSHAPED_PREFIXES = ("/debug/", "/healthz", "/api/lounge/bc/bind")

# Logs and request counters may contain route labels, never arbitrary paths or query values.
HDR_FILES = {"/media/hlg-tag.mp4", "/media/sdr-tag.mp4", "/media/low-tag.mp4"}
SPLIT_FILES = {"/media/split-video.mp4", "/media/split-audio.mp4"}
FIXED_ROUTES = {
    *HDR_FILES, *SPLIT_FILES,
    "/media/hls/quality_720.m3u8", "/media/hls/quality_1080.m3u8",
    "/media/hls/seg_main_000.ts", "/media/hls/seg_main_010.ts",
    "/healthz", "/fixture/history", "/fixture/recommendations", "/fixture/player", "/fixture/not-interested",
    "/api/stats/playback", "/api/stats/watchtime", "/complete/search", "/v1/test-progress",
    "/youtube/v3/channels", "/youtube/v3/subscriptions", "/youtube/v3/playlists", "/youtube/v3/playlistItems",
    "/youtube/v3/videos", "/youtube/v3/videos/getRating", "/youtube/v3/videos/rate", "/youtube/v3/search",
    "/youtubei/v1/browse", "/youtubei/v1/search", "/youtubei/v1/next", "/youtubei/v1/player",
    "/youtubei/v1/visitor_id", "/watch",
}
ROUTE_PREFIXES = ("/v1/resolve/", "/api/skipSegments/", "/api/lounge/", "/media/hls/", "/media/",
                  "/art/", "/avatar/", "/ytimg/", "/replay/img/", "/captions/", "/sb/", "/debug/")
COUNTED_PAGES = {"/fixture/recommendations?page=0", "/fixture/history?page=1", "/fixture/history?page=3"}


def route_label(path: str) -> str:
    if path in FIXED_ROUTES:
        return path
    for prefix in ROUTE_PREFIXES:
        if path.startswith(prefix):
            return prefix + "*"
    return "other"


def _make_precise_sleep():
    """time.sleep, but on macOS without timer coalescing: on a headless Mac every process's timers
    are coalesced like a background app's, so an 11 ms sleep took about 90 ms. While it sleeps,
    the calling thread takes a real-time (time-constraint) policy, which the kernel never coalesces."""
    try:
        libc = ctypes.CDLL(None)

        class Timebase(ctypes.Structure):
            _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]

        tb = Timebase()
        libc.mach_timebase_info(ctypes.byref(tb))
        ms = 1e6 * tb.denom / tb.numer  # mach absolute time units per millisecond
        realtime = (ctypes.c_uint32 * 4)(int(5 * ms), int(1 * ms), int(2 * ms), 1)
        libc.pthread_self.restype = ctypes.c_void_p
        libc.pthread_mach_thread_np.argtypes = [ctypes.c_void_p]
        libc.pthread_mach_thread_np.restype = ctypes.c_uint32
        set_policy = libc.thread_policy_set
        set_policy.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    except (OSError, AttributeError):
        return time.sleep

    def sleep(seconds: float) -> None:
        if seconds <= 0:
            return
        thread = libc.pthread_mach_thread_np(libc.pthread_self())
        set_policy(thread, 2, realtime, 4)  # THREAD_TIME_CONSTRAINT_POLICY
        try:
            time.sleep(seconds)
        finally:
            set_policy(thread, 1, None, 0)  # THREAD_STANDARD_POLICY

    return sleep


precise_sleep = _make_precise_sleep()


class NetworkShaper:
    """Delays each response by the profile's round trip, jitter and server time, and sends every
    response body through one shared downlink at the profile's bandwidth."""

    def __init__(self, profile: str = "none", seed: int = 1, **overrides):
        self.lock = threading.Lock()
        self.changed = threading.Condition(self.lock)
        self.connections: set[socket.socket] = set()  # open client connections, for offline
        self.seed = seed
        self.set(profile, **overrides)

    def set(self, profile: str, keep: socket.socket | None = None, **overrides) -> dict:
        """Switches profile; `offline` also closes every open connection but `keep`."""
        cfg = dict(NETWORK_PROFILES[profile])
        cfg.update({k: float(v) for k, v in overrides.items() if v is not None and k in cfg})
        with self.lock:
            self.profile = profile
            self.cfg = cfg
            self.rng = random.Random(self.seed)
            self.free_at = 0.0
            self.changed.notify_all()
            doomed = [c for c in self.connections if c is not keep] if profile == "offline" else []
        for conn in doomed:
            reset_connection(conn, close=False)
        return self.describe()

    def wait_out_blackhole(self) -> float:
        """Blocks while the profile is `blackhole`; returns how long, in milliseconds."""
        started = time.monotonic()
        with self.changed:
            while self.profile == "blackhole":
                self.changed.wait(1.0)
        return (time.monotonic() - started) * 1000

    def describe(self) -> dict:
        with self.lock:
            return {"profile": self.profile, **self.cfg}

    def delay_ms(self, new_connection: bool, kind: str) -> float:
        with self.lock:
            c = self.cfg
            jitter = self.rng.expovariate(1 / c["jitter_ms"]) if c["jitter_ms"] else 0.0
        server = c["api_ms"] if kind == "api" else c["resolve_ms"] if kind == "resolve" else 0.0
        return (c["handshake_rtts"] * c["rtt_ms"] if new_connection else 0.0) + c["rtt_ms"] + jitter + server

    def send(self, raw, data: bytes) -> None:
        rate = self.cfg["down_mbps"] * 125_000  # bytes per second
        if not rate and self.profile not in ("blackhole", "offline"):
            raw.write(data)
            return
        step = 16 * 1024
        for offset in range(0, len(data), step):
            chunk = data[offset : offset + step]
            if self.profile == "blackhole":
                self.wait_out_blackhole()
            if self.profile == "offline":
                raise ConnectionResetError("offline")
            rate = self.cfg["down_mbps"] * 125_000  # the profile may have changed meanwhile
            if not rate:
                raw.write(chunk)
                continue
            with self.lock:
                start = max(time.monotonic(), self.free_at)
                self.free_at = start + len(chunk) / rate
                done = self.free_at
            precise_sleep(done - time.monotonic())
            raw.write(chunk)


def reset_connection(conn: socket.socket, close: bool = True) -> None:
    """Drops a connection with a reset rather than a clean close, as a lost network does."""
    try:
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        conn.shutdown(socket.SHUT_RDWR)
        if close:
            conn.close()
    except OSError:
        pass


class ShapedWriter:
    """The handler's `wfile`: counts the bytes of each response and, while `active`, sends them
    through the shaper's downlink."""

    def __init__(self, raw, shaper: NetworkShaper):
        self.raw = raw
        self.shaper = shaper
        self.active = False
        self.count = 0

    def write(self, data) -> int:
        if self.active:
            self.shaper.send(self.raw, bytes(data))
        else:
            self.raw.write(data)
        self.count += len(data)  # only once sent, so an aborted response counts what went out
        return len(data)

    def __getattr__(self, name):
        return getattr(self.raw, name)


def replay_key(endpoint: str, body: dict) -> str:
    """The request key in a replay's index.json."""
    if "continuation" in body:
        return f"{endpoint}|continuation|{body['continuation']}"
    if endpoint == "search":
        return f"search|query|{str(body.get('query', '')).strip().lower()}"
    if endpoint in ("next", "player"):
        return f"{endpoint}|video|{body.get('videoId', '')}"
    return f"browse|{body.get('browseId', '')}|{body.get('params', '')}"


def asset_file(directory: Path, name: str) -> Path:
    """Only serve regular files directly in a fixture directory, never paths or links."""
    if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]{0,254}", name):
        raise FileNotFoundError("Invalid asset name")
    path = directory / name
    if directory.is_symlink() or path.is_symlink() or not path.is_file():
        raise FileNotFoundError("Missing fixture asset")
    return path


class Replay:
    """Optional local catalog. index.json has `meta` and `responses` mapping replay_key strings
    to {"file": "name.json"} entries under responses/. Use {{BASE}} for this server's URL,
    img/ for local artwork and manifest.json for the catalog digest. Unknown requests get a
    deterministic substitute of the same kind; unknown continuations get an empty page."""

    def __init__(self, root: Path):
        index = json.loads(asset_file(root, "index.json").read_text())
        self.root = root
        self.meta = index["meta"]
        self.responses: dict[str, dict] = index["responses"]
        self.digest = hashlib.sha256(asset_file(root, "manifest.json").read_bytes()).hexdigest()[:12]
        keys = sorted(self.responses)
        self.pools = {
            "search": [k for k in keys if k.startswith("search|query|")],
            "channel": [k for k in keys if k.startswith("browse|UC") and not k.endswith("|")],
            "next": [k for k in keys if k.startswith("next|")],
        }
        images = root / "img"
        if images.is_symlink():
            raise ValueError("Replay img/ must not be a symlink")
        self.images = sorted(p.name for p in images.iterdir() if not p.is_symlink() and p.is_file()
                             and p.suffix.lower() in {".jpg", ".jpeg", ".png", ".webp"})
        self.cache: dict[tuple[str, str], tuple[bytes, bytes]] = {}
        self.lock = threading.Lock()

    @staticmethod
    def _pick(pool: list[str], key: str) -> str | None:
        return pool[int(hashlib.sha1(key.encode()).hexdigest(), 16) % len(pool)] if pool else None

    def lookup(self, endpoint: str, body: dict) -> tuple[str, str | None, bool]:
        """(requested key, key served or None for an empty page, substituted)."""
        key = replay_key(endpoint, body)
        if key in self.responses:
            return key, key, False
        if "continuation" in body:
            return key, None, False
        if endpoint == "search":
            pool = self.pools["search"]
        elif endpoint == "next":
            pool = self.pools["next"]
        elif str(body.get("browseId", "")).startswith("UC"):
            videos = f"{key}EgZ2aWRlb3PyBgQKAjoA"
            if videos in self.responses:
                return key, videos, False
            pool = self.pools["channel"]
        else:
            pool = []
        served = self._pick(pool, key)
        return key, served, served is not None

    def body(self, key: str, base: str) -> tuple[bytes, bytes]:
        """The response for `key` with the server's address filled in, plain and gzipped."""
        with self.lock:
            hit = self.cache.get((key, base))
        if hit:
            return hit
        path = asset_file(self.root / "responses", self.responses[key]["file"])
        text = path.read_text().replace("{{BASE}}", base)
        raw = text.encode()
        pair = (raw, gzip.compress(raw, 6))
        with self.lock:
            self.cache[(key, base)] = pair
        return pair

    def image(self, name: str) -> tuple[bytes, bool]:
        """The image's bytes, or a captured stand-in when it was not downloaded."""
        if not re.fullmatch(r"[A-Za-z0-9_-]+\.(?:jpe?g|png|webp)", name, re.IGNORECASE):
            raise FileNotFoundError("Invalid image name")
        selected = name if name in self.images else self._pick(self.images, name)
        if not selected:
            raise FileNotFoundError("No replay images")
        return asset_file(self.root / "img", selected).read_bytes(), selected != name


def ensure_hdr_media(media_dir: Path) -> dict[str, Path]:
    files = {}
    for name, size in (("hlg", "1280x720"), ("sdr", "1280x720"), ("low", "640x360")):
        path = media_dir / f"{name}-tag.mp4"
        files[f"/media/{path.name}"] = path
        if path.exists():
            continue
        hdr = name == "hlg"
        with tempfile.TemporaryDirectory(dir=media_dir) as tmp:
            raw = Path(tmp) / "encoded.mp4"
            subprocess.run(FFMPEG + [
                "-f", "lavfi", "-i", f"color=c=0x24445A:s={size}:r=5:d=32",
                "-f", "lavfi", "-i", "sine=frequency=330:duration=32",
                "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8",
                "-pix_fmt", "yuv420p10le" if hdr else "yuv420p", "-c:a", "aac", str(raw),
            ], check=True)
            # libvpx drops these tags during encoding. Set them when muxing the final file.
            subprocess.run(FFMPEG + [
                "-i", str(raw), "-c", "copy", "-color_primaries", "bt2020" if hdr else "bt709",
                "-color_trc", "arib-std-b67" if hdr else "bt709", "-colorspace", "bt2020nc" if hdr else "bt709",
                "-movflags", "+faststart+write_colr", str(path),
            ], check=True)
    return files


def ensure_replay_media(media_dir: Path) -> Path:
    """60 s of 1080p30 H.264 at about 5 Mbit/s with AAC audio, like a YouTube 1080p stream; the
    noise keeps the encoder from squeezing it below that rate."""
    mp4 = media_dir / "replay-1080p.mp4"
    if mp4.exists():
        return mp4
    media_dir.mkdir(parents=True, exist_ok=True)
    tmp = media_dir / f"replay-1080p.{os.getpid()}.mp4"
    subprocess.run(FFMPEG + [
        "-y",
        "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=60",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=60",
        "-vf", "noise=alls=12:allf=t",
        "-c:v", "libx264", "-preset", "veryfast", "-b:v", "5M", "-maxrate", "6M", "-bufsize", "10M",
        "-g", "60", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart",
        str(tmp),
    ], check=True)
    tmp.rename(mp4)
    return mp4


class FixtureState:
    def __init__(self, port: int, media_dir: Path):
        self.port = port
        self.media_dir = media_dir
        self.sample_mp4 = ensure_sample_mp4(media_dir)
        self.split_media = {}
        for name, track in (("video", "v"), ("audio", "a")):
            path = media_dir / f"split-{name}.mp4"
            if not path.exists():
                subprocess.run(FFMPEG + [
                    "-i", str(self.sample_mp4), "-map", f"0:{track}",
                    "-c", "copy", "-movflags", "+faststart", str(path),
                ], check=True)
            self.split_media[f"/media/{path.name}"] = path
        self.chapter_mp4 = ensure_chapter_demo(media_dir)
        self.hls_dir = ensure_hls_demo(media_dir, self.chapter_mp4)
        ensure_hls_quality(self.hls_dir, self.chapter_mp4)
        # Set by POST /debug/playback: "chapters" resolves every video to the chaptered demo, and
        # "hls" to the HLS stream with its own subtitles.
        self.playback_profile: str | None = None
        # Videos added by --catalog.
        self.catalog = 0
        # Changes the storyboard URLs on every reset, so no sheet comes from an earlier run's cache.
        self.storyboard_nonce = int(time.time() * 1000)
        self.lock = threading.Lock()
        self.art_cache: dict[str, bytes] = {
            vid: make_png(320, 180, info["rgb"]) for vid, info in VIDEOS.items()
        }
        self.progress: dict[str, dict[str, dict]] = {}  # accountId -> videoId -> WatchProgressRecord
        self.progress_events: list[dict] = []
        # Every request to /api/stats, as it arrived, with whether it was credited to an account.
        self.watch_pings: list[dict] = []
        # (accountId, cpn) of each playing a credited "playback" report has started.
        self.watch_started: set[tuple[str, str]] = set()
        # "none": player answers carry no tracking, as when YouTube issues none.
        self.watch_tracking_mode = "ok"
        self.faults: dict[str, dict] = {}
        self.request_counts: dict[str, int] = {}
        self.video_ratings: dict[str, dict[str, str]] = {}
        # SponsorBlock segments served to every video, set by POST /debug/sponsorblock (off by default).
        self.sponsor_segments: list[dict] = []
        self.resolve_calls: list[dict] = []
        # Local Lounge BindChannel (VER=8) relay state
        self.lounge_seq = 0
        self.lounge_screens: dict[str, dict] = {}       # screen_id -> {name, token, rev}
        self.lounge_codes: dict[str, str] = {}          # 12-digit code -> screen_id
        self.lounge_sessions: dict[str, LoungeSession] = {}  # sid -> LoungeSession
        self.lounge_events: list[dict] = []
        # Set by main(): see --replay, --network and --request-log.
        self.replay: Replay | None = None
        self.replay_mp4: Path | None = None
        self.shaper = NetworkShaper()
        self.request_log = None

    def _lounge_devices_json(self, screen_id: str, viewer: "LoungeSession") -> str:
        devices = []
        for sess in self.lounge_sessions.values():
            if sess.screen_id == screen_id and not sess.closed and not _merged(sess, viewer):
                devices.append({"type": sess.role, "name": sess.name, "id": sess.sid})
        return json.dumps(devices, separators=(",", ":"))

    def _find_screen_by_token(self, token: str) -> str | None:
        for sid, info in self.lounge_screens.items():
            if token in info["valid_tokens"]:
                return sid
        return None

    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    @staticmethod
    def watch_tracking(account_id: str, vid: str) -> dict:
        """The values a watch of `vid` is credited to the account by."""
        return {"ei": f"ei-{account_id}-{vid}", "vm": f"vm-{account_id}", "of": "of-fixture"}

    def take_watch_ping(self, kind: str, account_id: str | None, query: dict) -> bool:
        """Records a report to the stats server and, when it is one YouTube would credit, counts
        it: a "playback" report starts the playing and enters the video in the account's history;
        a "watchtime" report for a started playing moves the place reached. Like YouTube's, the
        server answers the same either way."""
        vid = query.get("docid", "")
        cpn = query.get("cpn", "")
        final = query.get("final") == "1"
        with self.lock:
            issued = account_id is not None and all(
                query.get(k) == v for k, v in self.watch_tracking(account_id, vid).items()
            )
            started = (account_id, cpn) in self.watch_started
            credited = bool(issued and cpn and (kind == "playback" or started))
            self.watch_pings.append({"kind": kind, "account": account_id, "credited": credited, "query": query})
            if not credited:
                return False
            if kind == "playback":
                self.watch_started.add((account_id, cpn))
            known = (self.progress.get(account_id) or {}).get(vid) or {}
            duration = float(query.get("len") or known.get("durationSeconds") or 0)
            if final:
                place = duration
            else:
                place = float(query.get("et" if kind == "watchtime" else "cmt") or 0)
            v = VIDEOS.get(vid, {"title": vid, "channelTitle": ""})
            self.progress.setdefault(account_id, {})[vid] = {
                "accountID": account_id,
                "videoID": vid,
                "title": v["title"],
                "channelTitle": v["channelTitle"],
                "thumbnailURL": f"{self.base_url()}/art/{vid}.png",
                "positionSeconds": place,
                "durationSeconds": duration,
                "isCompleted": final,
                "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "origin": "verified_remote_account",
            }
            self.progress_events.append({
                "accountID": account_id, "videoID": vid, "segmentEndSeconds": place,
                "durationSeconds": duration, "isFinal": final, "reason": kind,
            })
            return True

    def video_payload(self, vid: str, account_id: str | None = None) -> dict:
        """`account_id` adds the place YouTube has for the account in the video, as its pages'
        cards carry it: the time to resume at and the share watched."""
        payload = self._video_payload(vid)
        with self.lock:
            place = (self.progress.get(account_id) or {}).get(vid) if account_id else None
        if place and place["durationSeconds"] > 0:
            payload["fixtureWatch"] = {
                "resumeSeconds": place["positionSeconds"],
                "percent": round(100 * place["positionSeconds"] / place["durationSeconds"]),
            }
        return payload

    def _video_payload(self, vid: str) -> dict:
        v = VIDEOS[vid]
        art_url = f"{self.base_url()}/art/{vid}.png"
        return {
            "id": v["id"],
            "snippet": {
                "title": v["title"],
                "channelId": v["channelId"],
                "channelTitle": v["channelTitle"],
                "description": v["description"],
                "publishedAt": v["publishedAt"],
                "thumbnails": {
                    "high": {"url": art_url},
                    "maxres": {"url": art_url},
                },
            },
            "contentDetails": {"duration": v["duration"]},
            "statistics": {"viewCount": v["viewCount"]},
        }


def make_handler(state: FixtureState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            return

        def _valid_screen(self, screen_id, fields):
            info = state.lounge_screens.get(screen_id)
            if (info and info.get("secret") and fields.get("screenIdSecret") == [info["secret"]]
                    and fields.get("enforce_screen_id_secret_validation") == ["true"]):
                return True
            self._json(403, {"error": "invalid_screen_secret"})
            return False

        def _json(self, code: int, obj):
            text = json.dumps(obj)
            if self.path.startswith("/youtubei/v1/"):
                text = text.replace(state.base_url(), ARTWORK_BASE)
            body = text.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_body(self) -> bytes:
            length = int(self.headers.get("Content-Length") or "0")
            return self.rfile.read(length) if length > 0 else b""

        def _account(self):
            # Tests name the account they serve with a plain label. Nothing here is a credential.
            label = (self.headers.get("X-Fixture-Account") or "").strip()
            return ACCOUNTS.get(label)

        def _maybe_fault(self, path: str) -> bool:
            with state.lock:
                f = state.faults.get(path)
            if not f:
                return False
            if f.get("delayMs"):
                time.sleep(f["delayMs"] / 1000.0)
            if f.get("status"):
                self._json(f["status"], f.get("body") or {"code": "injected_fault", "message": "Fault injected"})
                return True
            return False

        def _write_media(self, path: str, data: bytes):
            """Writes media at the `rateKBps` set by /debug/fault for `path`, or at once."""
            with state.lock:
                rate = (state.faults.get(path) or {}).get("rateKBps")
            if not rate:
                self.wfile.write(data)
                return
            step = 16 * 1024
            try:
                for offset in range(0, len(data), step):
                    self.wfile.write(data[offset : offset + step])
                    time.sleep(step / (rate * 1024.0))
            except (BrokenPipeError, ConnectionResetError):
                pass  # The player gave up on this range, as it does after a seek.

        def setup(self):
            super().setup()
            # Without it, each paced chunk waits for the previous one's delayed ACK (Nagle).
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            self.wfile = ShapedWriter(self.wfile, state.shaper)
            self.served_on_connection = 0
            with state.shaper.lock:
                state.shaper.connections.add(self.connection)

        def finish(self):
            with state.shaper.lock:
                state.shaper.connections.discard(self.connection)
            try:
                super().finish()
            except OSError:
                pass  # reset by the offline profile

        def handle(self):
            if state.shaper.profile == "offline" and not self._is_control_connection():
                method, target = self._peek_request_line()
                reset_connection(self.connection)
                if state.request_log:
                    entry = {
                        "w": round(time.time(), 4), "end": round(time.time(), 4),
                        "m": method if method in ("GET", "POST") else "other", "path": route_label(urlparse(target).path),
                        "outage": "offline", "newConn": True, "delayMs": 0, "status": 0, "bytes": 0,
                    }
                    with state.lock:
                        state.request_log.write(json.dumps(entry) + "\n")
                        state.request_log.flush()
                return
            super().handle()

        def _peek_request_line(self) -> tuple[str, str]:
            """The method and target of the first request on this connection, without reading it."""
            try:
                self.connection.settimeout(2)
                head = self.connection.recv(2048, socket.MSG_PEEK)
                self.connection.settimeout(None)
            except OSError:
                return "?", ""
            parts = head.split(b"\r\n", 1)[0].split(b" ")
            return (parts[0].decode("latin-1"), parts[1].decode("latin-1")) if len(parts) > 1 else ("?", "")

        def _is_control_connection(self) -> bool:
            """Whether the first request on this connection is for /debug or /healthz."""
            return self._peek_request_line()[1].startswith(UNSHAPED_PREFIXES)

        def send_response(self, code, message=None):
            self.status = code
            super().send_response(code, message)

        def do_GET(self):
            self._shaped("GET", self._get)

        def do_POST(self):
            self._shaped("POST", self._post)

        def _shaped(self, method: str, handler) -> None:
            """Runs the handler after the network profile's delay, with its response going through
            the profile's downlink, and logs the request to --request-log."""
            path = urlparse(self.path).path
            arrived = time.time()
            self.status = 0
            self.log_extra: dict = {}
            shaped = not path.startswith(UNSHAPED_PREFIXES)
            new_connection = self.served_on_connection == 0
            self.served_on_connection += 1
            delay = 0.0
            if shaped and state.shaper.profile == "offline":
                reset_connection(self.connection)
                self.close_connection = True
                if state.request_log:
                    with state.lock:
                        state.request_log.write(json.dumps({"w": round(arrived, 4), "end": round(time.time(), 4),
                                                            "m": method, "path": route_label(path), "outage": "offline",
                                                            "newConn": new_connection, "delayMs": 0, "status": 0,
                                                            "bytes": 0}) + "\n")
                        state.request_log.flush()
                return
            if shaped and state.shaper.profile == "blackhole":
                self.log_extra["heldMs"] = round(state.shaper.wait_out_blackhole())
            if shaped:
                kind = ("resolve" if path.startswith("/v1/resolve/")
                        else "api" if path.startswith(("/youtubei/", "/youtube/v3/", "/fixture/")) else "static")
                delay = state.shaper.delay_ms(new_connection, kind)
                precise_sleep(delay / 1000)
            self.wfile.active = shaped
            self.wfile.count = 0
            aborted = False
            try:
                handler()
            except FileNotFoundError:
                self._json(404, {"error": "not_found"})
            except (BrokenPipeError, ConnectionResetError):
                aborted = True  # The app cancelled it, as the player does with ranges after a seek.
                self.close_connection = True
            finally:
                self.wfile.active = False
                if state.request_log and shaped:
                    entry = {
                        "w": round(arrived, 4), "end": round(time.time(), 4), "m": method, "path": route_label(path),
                        "id": int(self.headers.get("X-Profile-Request") or 0) or None,
                        "delayMs": round(delay, 1), "newConn": new_connection, "status": self.status,
                        "bytes": self.wfile.count, **self.log_extra,
                    }
                    if aborted:
                        entry["aborted"] = True
                    with state.lock:
                        state.request_log.write(json.dumps(entry) + "\n")
                        state.request_log.flush()

        def _send_bytes(self, data: bytes, content_type: str, extra_headers: dict | None = None) -> None:
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            for k, v in (extra_headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)

        def _replay_youtubei(self, endpoint: str, body: str) -> None:
            req = json.loads(body) if body else {}
            if self._maybe_fault(f"/youtubei/v1/{endpoint}") or (
                req.get("browseId") and self._maybe_fault(f"/youtubei/v1/browse/{req['browseId']}")
            ):
                return
            _, served, substituted = state.replay.lookup(endpoint, req)
            self.log_extra.update(substituted=substituted, empty=served is None)
            raw, gz = state.replay.body(served, ARTWORK_BASE) if served else (b"{}", gzip.compress(b"{}"))
            if "gzip" in (self.headers.get("Accept-Encoding") or ""):
                self._send_bytes(gz, "application/json; charset=utf-8", {"Content-Encoding": "gzip"})
            else:
                self._send_bytes(raw, "application/json; charset=utf-8")

        def _get(self):
            parsed = urlparse(self.path)
            qs = parse_qs(parsed.query)
            route = route_label(parsed.path)
            page = f"{route}?{parsed.query}"
            with state.lock:
                state.request_counts[route] = state.request_counts.get(route, 0) + 1
                # A prepared MPV file can seek to the first audio packet on promotion.
                # Count opens separately from those nonzero byte-range reads.
                if route in HDR_FILES and self.headers.get("Range", "bytes=0-").startswith("bytes=0-"):
                    key = route + "#open"
                    state.request_counts[key] = state.request_counts.get(key, 0) + 1
                if route in SPLIT_FILES:
                    span = self.headers.get("Range", "bytes=0-")
                    if span.startswith("bytes=0-"):
                        key = route + ("#bounded" if re.fullmatch(r"bytes=0-\d+", span) else "#unbounded")
                        state.request_counts[key] = state.request_counts.get(key, 0) + 1
                if page in COUNTED_PAGES:
                    state.request_counts[page] = state.request_counts.get(page, 0) + 1
            # A fault for a path applies to every query; one for `path?query` only to that query.
            if self._maybe_fault(parsed.path) or (parsed.query and self._maybe_fault(f"{parsed.path}?{parsed.query}")):
                return

            if parsed.path == "/healthz":
                # ScrollPerfUITests skips unless Home has a long feed to scroll.
                self._json(200, {"status": "ok", "catalog": state.catalog, "replay": state.replay is not None})
                return

            # Both requests get the same watch page. Only the Short owns its chapters.
            if parsed.path == "/watch" and qs.get("v") in (["short_clip1"], ["plain_clip1"]):
                self._send_bytes(br"""<head><link rel="canonical" href="https://www.youtube.com/shorts/short_clip1">
                <script type="application/ld+json">{"@context":"https://schema.org","@graph":[
                  {"@type":"VideoObject","embedUrl":"https://www.youtube.com/embed/other_clip1","uploadDate":"2020-05-07T09:00:00Z"},
                  {"@type":"VideoObject","url":"https://www.youtube.com/watch?v=third_clip1","uploadDate":"2019-01-03T07:00:00Z"},
                  {"@type":"VideoObject","url":"https://www.youtube.com/watch?v=short_clip1","uploadDate":"2026-11-23T09:00:00Z"}
                ]}</script></head><script>var ytInitialPlayerResponse = {"videoDetails":{
                  "videoId":"short_clip1","lengthSeconds":"120","shortDescription":"0:00 Opening\n0:20 Bridge\n1:15 Finale"
                },"storyboards":{"playerStoryboardSpecRenderer":{
                  "spec":"https://i.ytimg.com/sb/$L/$N.jpg|80#45#60#5#5#2000#M$M#narrow"
                }}};</script><script>var ytInitialData = {"microformat":{"microformatDataRenderer":{
                  "urlCanonical":"https://www.youtube.com/watch?v=third_clip1","publishDate":"2019-01-03T07:00:00Z"
                }}};</script>""", "text/html; charset=utf-8")
                return

            if parsed.path == "/debug/network":
                self._json(200, state.shaper.describe())
                return

            if parsed.path == "/debug/replay":
                if not state.replay:
                    self._json(404, {"error": "not_replaying"})
                    return
                self._json(200, {"digest": state.replay.digest, "meta": state.replay.meta, "media": "/media/replay.mp4"})
                return

            if parsed.path.startswith("/ytimg/"):
                # Artwork the app would have fetched from i.ytimg.com (see ImagePipeline).
                if not state.replay:
                    self._send_bytes(make_png(320, 180, (55, 60, 78)), "image/png")
                    return
                original = "https://i.ytimg.com" + parsed.path[len("/ytimg"):]
                parsed = parsed._replace(path="/replay/img/" + hashlib.sha1(original.encode()).hexdigest()[:20] + ".jpg")

            if parsed.path.startswith("/replay/img/") and state.replay:
                name = parsed.path.removeprefix("/replay/img/")
                data, substituted = state.replay.image(name)
                if substituted:
                    self.log_extra["substituted"] = True
                kind = "image/png" if data.startswith(b"\x89PNG") else "image/webp" if data[8:12] == b"WEBP" else "image/jpeg"
                # i.ytimg.com allows caching for two hours; so does the replay.
                self._send_bytes(data, kind, {"Cache-Control": "public, max-age=7200"})
                return

            if parsed.path == "/debug/requests":
                with state.lock:
                    counts = dict(state.request_counts)
                self._json(200, counts)
                return

            if parsed.path.startswith("/avatar/"):
                self._send_bytes(avatar_png(Path(parsed.path).stem), "image/png")
                return

            if parsed.path.startswith("/art/"):
                vid = parsed.path[len("/art/") :].replace(".png", "")
                png = state.art_cache.get(vid) or make_png(320, 180, (55, 60, 78))
                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg" if png.startswith(b"\xff\xd8") else "image/png")
                self.send_header("Content-Length", str(len(png)))
                self.end_headers()
                self.wfile.write(png)
                return

            if parsed.path.startswith("/captions/"):
                vtt = caption_vtt(Path(parsed.path).stem)
                if vtt is None:
                    self._json(404, {"error": "not_found"})
                    return
                self._send_bytes(vtt.encode("utf-8"), "text/vtt; charset=utf-8")
                return

            if parsed.path.startswith("/sb/"):
                name = parsed.path.removeprefix("/sb/")
                if not re.fullmatch(r"(?:M|chapter_)[0-9]+\.jpg", name):
                    raise FileNotFoundError("Invalid storyboard name")
                self._send_bytes(asset_file(state.media_dir / "sb", name).read_bytes(), "image/jpeg")
                return

            if parsed.path.startswith("/media/hls/"):
                name = parsed.path.removeprefix("/media/hls/")
                file = asset_file(state.hls_dir, name)
                kind = {".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t", ".vtt": "text/vtt"}.get(file.suffix)
                if not kind:
                    raise FileNotFoundError("Invalid HLS extension")
                data = file.read_bytes()
                if name == "quality.m3u8" and qs.get("isolated") == ["1"]:
                    # A fault on this rendition leaves the replacement delivery usable.
                    data = data.replace(b"quality_1080.m3u8", b"quality_1080.m3u8?isolated=1")
                if name == "quality.m3u8" and qs.get("mixed") == ["1"]:
                    # Metadata-only HDR twin. An SDR player must never fetch this URI.
                    data = data.replace(b"#EXT-X-VERSION:3", b"#EXT-X-VERSION:7") + (
                        b'#EXT-X-STREAM-INF:BANDWIDTH=12000000,RESOLUTION=1920x1080,FRAME-RATE=29.97,VIDEO-RANGE=PQ,'
                        b'CODECS="hvc1.2.4.L120.B0,mp4a.40.2",AUDIO="audio"\nquality_hdr.m3u8\n'
                    )
                self._send_bytes(data, kind)
                return

            if parsed.path in state.split_media or parsed.path in ("/media/sample.mp4", "/media/chapters.mp4") or (
                parsed.path == "/media/replay.mp4" and state.replay_mp4
            ):
                file = {
                    **state.split_media,
                    "/media/chapters.mp4": state.chapter_mp4, "/media/replay.mp4": state.replay_mp4,
                }.get(parsed.path, state.sample_mp4)
                data = asset_file(state.media_dir, file.name).read_bytes()
                rng = self.headers.get("Range")
                if rng and rng.startswith("bytes="):
                    start_s, end_s = rng[6:].split("-", 1)
                    start = int(start_s) if start_s else 0
                    end = int(end_s) if end_s else len(data) - 1
                    end = min(end, len(data) - 1)
                    chunk = data[start : end + 1]
                    self.send_response(206)
                    self.send_header("Content-Type", "video/mp4")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                    self.send_header("Content-Length", str(len(chunk)))
                    self.end_headers()
                    self._write_media(parsed.path, chunk)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "video/mp4")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self._write_media(parsed.path, data)
                return

            # YouTube Data API v3 routes
            if parsed.path == "/fixture/recommendations":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                page = int((qs.get("page") or ["0"])[0])
                ids, next_page = recommendation_page(page) if acct["accountId"] == "acct_a" else ([], None)
                self._json(200, {
                    "items": [state.video_payload(vid, acct["accountId"]) for vid in ids],
                    "nextPage": next_page,
                })
                return

            if parsed.path == "/fixture/player":
                # The part of a signed-in TV player answer the app reads for watch reporting. The
                # answer refuses the streams, as YouTube's TV client usually does.
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                vid = (qs.get("videoId") or [""])[0]
                answer = {"playabilityStatus": {"status": "LOGIN_REQUIRED"}}
                with state.lock:
                    issues_tracking = state.watch_tracking_mode != "none"
                if issues_tracking:
                    query = urlencode({"cl": "1", **state.watch_tracking(acct["accountId"], vid), "ns": "yt"})
                    answer["playbackTracking"] = {
                        "videostatsWatchtimeUrl": {"baseUrl": f"https://s.youtube.com/api/stats/watchtime?{query}"},
                    }
                self._json(200, answer)
                return

            if parsed.path in ("/api/stats/playback", "/api/stats/watchtime"):
                acct = self._account()
                state.take_watch_ping(
                    parsed.path.rsplit("/", 1)[1],
                    acct["accountId"] if acct else None,
                    {k: v[0] for k, v in qs.items()},
                )
                self.send_response(204)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

            if parsed.path == "/fixture/history":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                with state.lock:
                    events = [ev for ev in state.progress_events if ev.get("accountID") == acct["accountId"]]
                # What this run played, the latest first, then the account's older history. The
                # plays are the watches the app reported to /api/stats, as YouTube adds them.
                ids = list(dict.fromkeys(ev["videoID"] for ev in reversed(events) if ev["videoID"] in VIDEOS))
                ids += [vid for vid in acct.get("history", []) if vid not in ids]
                page_ids, next_page = history_page(ids, int((qs.get("page") or ["0"])[0]))
                self._json(200, {
                    "items": [state.video_payload(vid, acct["accountId"]) for vid in page_ids],
                    "nextPage": next_page,
                })
                return

            if parsed.path == "/youtube/v3/channels":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                self._json(
                    200,
                    {
                        "items": [
                            {
                                "id": acct["channelId"],
                                "snippet": {
                                    "title": acct["title"],
                                    "customUrl": f"@{acct['accountId']}",
                                    "thumbnails": {"high": {"url": f"{state.base_url()}/avatar/{acct['channelId']}.png"}},
                                },
                                "contentDetails": {"relatedPlaylists": {"likes": acct["likesPlaylist"]}},
                            }
                        ]
                    },
                )
                return

            if parsed.path == "/youtube/v3/subscriptions":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                items = [
                    {
                        "snippet": {
                            "title": ch["title"],
                            "resourceId": {"channelId": ch["id"]},
                            "thumbnails": {"high": {"url": f"{state.base_url()}/avatar/{ch['id']}.png"}},
                        }
                    }
                    for ch in acct["subscriptions"]
                ]
                self._json(200, {"items": items})
                return

            if parsed.path == "/youtube/v3/playlists":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                items = [
                    {
                        "id": pl["id"],
                        "snippet": {
                            "title": pl["title"],
                            "channelTitle": acct["title"],
                            "thumbnails": {"high": {"url": f"{state.base_url()}/art/{pl['videos'][0]}.png"}},
                        },
                        "contentDetails": {"itemCount": len(pl["videos"])},
                    }
                    for pl in acct["playlists"]
                ]
                self._json(200, {"items": items})
                return

            if parsed.path == "/youtube/v3/playlistItems":
                pl_id = (qs.get("playlistId") or [""])[0]
                vids: list[str] = []
                if pl_id in UPLOADS_BY_PLAYLIST:
                    vids = UPLOADS_BY_PLAYLIST[pl_id]
                else:
                    for acct in ACCOUNTS.values():
                        if pl_id == acct["likesPlaylist"]:
                            vids = acct["likes"]
                        for pl in acct["playlists"]:
                            if pl["id"] == pl_id:
                                vids = pl["videos"]
                # Mirror official YouTube Data API v3: HL & WL return empty list!
                if pl_id in ("HL", "WL"):
                    vids = []
                items = [{"contentDetails": {"videoId": v}, "snippet": {"resourceId": {"videoId": v}}} for v in vids]
                self._json(200, {"items": items})
                return

            if parsed.path == "/youtube/v3/videos":
                ids_param = (qs.get("id") or [""])[0]
                ids = [x for x in ids_param.split(",") if x in VIDEOS]
                acct = self._account()
                self._json(200, {"items": [state.video_payload(v, acct["accountId"] if acct else None) for v in ids]})
                return

            if parsed.path == "/youtube/v3/videos/getRating":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                ids = [x for x in ((qs.get("id") or [""])[0]).split(",") if x in VIDEOS]
                with state.lock:
                    ratings = state.video_ratings.get(acct["accountId"], {})
                    items = [{"videoId": v, "rating": ratings.get(v, "none")} for v in ids]
                self._json(200, {"kind": "youtube#videoGetRatingResponse", "items": items})
                return

            # Stands in for Google's suggestion service: the channels and the opening phrases of
            # titles that have a word starting the way the query does, in the service's own
            # reply shape.
            if parsed.path == "/complete/search":
                q = ((qs.get("q") or [""])[0]).strip().lower()
                names = dict.fromkeys(
                    name.replace(": ", " — ").replace(" & ", " — ").split(" — ")[0].lower()
                    for info in VIDEOS.values()
                    for name in (info["channelTitle"], info["title"])
                )
                found = [n for n in names if q and any(w.startswith(q) for w in [n] + n.split())]
                self._json(200, [q, [[n, 0, [512]] for n in found[:14]], {"k": 1}])
                return

            if parsed.path == "/youtube/v3/search":
                q = ((qs.get("q") or [""])[0]).lower()
                matched = [
                    {"id": {"videoId": vid}}
                    for vid, info in VIDEOS.items()
                    if q in info["title"].lower() or q in info["channelTitle"].lower() or not q
                ]
                self._json(200, {"items": matched})
                return

            # Credential-free Stream Resolver
            if parsed.path.startswith("/v1/resolve/"):
                vid = parsed.path[len("/v1/resolve/") :].strip("/")
                has_auth_hdr = "Authorization" in self.headers or "Cookie" in self.headers
                with state.lock:
                    state.resolve_calls.append({"videoId": vid, "hadAuthHeader": has_auth_hdr})
                v = VIDEOS.get(vid)
                if not v and vid in LOUNGE_VIDEO_IDS:
                    v = {"id": vid, "title": f"Fixture Sample ({vid})", "channelTitle": "Sample"}
                if state.replay and state.playback_profile != "chapters":
                    # Every replayed video plays the same local 1080p stream.
                    replay_format = {
                        "id": "replay-1080p", "url": f"{state.base_url()}/media/replay.mp4",
                        "mimeType": "video/mp4", "height": 1080, "fps": 30, "videoCodec": "avc1",
                        "audioCodec": "mp4a", "isHLS": False, "headers": {},
                    }
                    self._json(200, {
                        "videoId": vid, "title": (v or {}).get("title", vid), "durationSeconds": 60.0,
                        "primaryFormat": replay_format, "alternateFormats": [], "captions": [],
                        "chapters": [], "ttlSeconds": 600, "engine": "fixture-replay",
                    })
                    return
                if not v:
                    self._json(404, {"code": "format_unavailable", "message": "Unknown video"})
                    return
                media_url = f"{state.base_url()}/media/sample.mp4"
                if state.playback_profile == "hdr":
                    def picture(name):
                        return {"id": name, "url": f"{state.base_url()}/media/{name}-tag.mp4",
                                "height": 360 if name == "low" else 720, "fps": 5, "mimeType": "video/mp4",
                                "videoCodec": "vp9.2" if name == "hlg" else "vp9", "isHLS": False}
                    self._json(200, {"videoId": vid, "title": v["title"], "durationSeconds": 32,
                                     "primaryFormat": picture("hlg"), "alternateFormats": [picture("sdr"), picture("low")],
                                     "ttlSeconds": 600, "engine": "fixture-resolver"})
                    return
                if state.playback_profile in ("hls", "hls-forced", "hls-quality"):
                    quality = state.playback_profile == "hls-quality"
                    master = {"hls-forced": "master-forced", "hls-quality": "quality"}.get(state.playback_profile, "master")
                    self._json(200, {
                        "videoId": vid,
                        "title": v["title"],
                        "durationSeconds": 24 if quality else float(HLS_DEMO_SECONDS),
                        "primaryFormat": {
                            "id": "fixture-hls",
                            "url": f"{state.base_url()}/media/hls/{master}.m3u8",
                            "mimeType": "application/vnd.apple.mpegurl", "height": 1080 if quality else 720, "fps": 30,
                            "isHLS": True, "headers": {},
                        },
                        "alternateFormats": [],
                        "captions": [],
                        "chapters": [],
                        "ttlSeconds": 600,
                        "engine": "fixture-resolver",
                    })
                    return
                if state.playback_profile == "chapters":
                    media_url = f"{state.base_url()}/media/chapters.mp4"
                    starts = [start for _, start in CHAPTER_DEMO_CHAPTERS] + [CHAPTER_DEMO_SECONDS]
                    frames = CHAPTER_DEMO_SECONDS // STORYBOARD_SECONDS_PER_FRAME
                    g = STORYBOARD_GRID
                    self._json(200, {
                        "videoId": vid,
                        "title": v["title"],
                        "durationSeconds": float(CHAPTER_DEMO_SECONDS),
                        "primaryFormat": {
                            "id": "fixture-chapters-720p", "url": media_url, "mimeType": "video/mp4",
                            "height": 720, "fps": 30, "videoCodec": "avc1", "isHLS": False, "headers": {},
                        },
                        "alternateFormats": [],
                        "captions": caption_tracks(state.base_url()),
                        "chapters": [
                            {"title": title, "startSeconds": float(start), "endSeconds": float(starts[i + 1]),
                             "thumbnailURL": f"{state.base_url()}/sb/chapter_{start}.jpg"}
                            for i, (title, start) in enumerate(CHAPTER_DEMO_CHAPTERS)
                        ],
                        "storyboard": {
                            "level": 0, "width": 160, "height": 90, "count": frames, "columns": g, "rows": g,
                            "durationSeconds": CHAPTER_DEMO_SECONDS, "intervalSeconds": STORYBOARD_SECONDS_PER_FRAME,
                            "sheets": [f"{state.base_url()}/sb/M{i}.jpg?v={vid}&n={state.storyboard_nonce}"
                                       for i in range((frames + g * g - 1) // (g * g))],
                        },
                        "ttlSeconds": 600,
                        "engine": "fixture-resolver",
                    })
                    return
                self._json(
                    200,
                    {
                        "videoId": vid,
                        "title": v["title"],
                        "durationSeconds": 20.0,
                        "primaryFormat": {
                            "id": "fixture-1080p",
                            "url": media_url,
                            "mimeType": "video/mp4",
                            "height": 1080,
                            "fps": 30,
                            "videoCodec": "avc1",
                            "audioCodec": "mp4a",
                            "isHLS": False,
                            "headers": {},
                        },
                        "alternateFormats": [
                            {
                                "id": "fixture-720p",
                                "url": media_url,
                                "mimeType": "video/mp4",
                                "height": 720,
                                "fps": 30,
                                "videoCodec": "avc1",
                                "audioCodec": "mp4a",
                                "isHLS": False,
                                "headers": {},
                            }
                        ],
                        "captions": caption_tracks(state.base_url()),
                        "chapters": [],
                        "ttlSeconds": 600,
                        "engine": "fixture-resolver",
                    },
                )
                return

            if parsed.path == "/v1/test-progress":
                acct_id = (qs.get("accountId") or [""])[0]
                with state.lock:
                    records = list((state.progress.get(acct_id) or {}).values())
                self._json(200, records)
                return

            if parsed.path == "/api/lounge/pairing/generate_screen_id":
                if qs.get("enable_screen_id_secret_generation") != ["true"]:
                    self._json(400, {"error": "screen_secret_required"})
                    return
                with state.lock:
                    state.lounge_seq += 1
                    screen_id = f"fixture_screen_{state.lounge_seq}"
                    secret = f"fixture+{state.lounge_seq}/="
                    tok = f"lt_{screen_id}_1"
                    state.lounge_screens[screen_id] = {
                        "name": "Apple TV",
                        "secret": secret,
                        "token": tok,
                        "valid_tokens": {tok},
                        "rev": 1,
                    }
                self._json(200, {"screenId": screen_id, "screenIdSecret": secret})
                return

            if parsed.path == "/api/lounge/bc/bind":
                sid = (qs.get("SID") or [""])[0]
                with state.lock:
                    sess = state.lounge_sessions.get(sid)
                    if sess and sess.role == "LOUNGE_SCREEN" and not self._valid_screen(sess.screen_id, qs):
                        return
                if not sess or sess.closed:
                    body = b"Unknown SID"
                    self.send_response(400)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return

                self.send_response(200)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True

                def write_chunk(payload_bytes: bytes):
                    self.wfile.write(f"{len(payload_bytes):x}\r\n".encode("ascii"))
                    self.wfile.write(payload_bytes)
                    self.wfile.write(b"\r\n")
                    self.wfile.flush()

                try:
                    write_chunk(encode_browser_channel_chunk([[sess.aid, ["noop"]]]))
                    while not sess.closed:
                        try:
                            item = sess.queue.get(timeout=5.0)
                        except queue.Empty:
                            write_chunk(encode_browser_channel_chunk([[sess.aid, ["noop"]]]))
                            continue
                        if item is None:
                            break
                        aid, cmd, payload = item
                        entry = [aid, [cmd, payload]] if payload is not None else [aid, [cmd]]
                        write_chunk(encode_browser_channel_chunk([entry]))
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass
                return

            if parsed.path.startswith("/api/skipSegments/"):
                prefix = parsed.path[len("/api/skipSegments/") :].strip("/")
                with state.lock:
                    segments = list(state.sponsor_segments)
                ids = [*VIDEOS, *LOUNGE_VIDEO_IDS]
                entries = [
                    {"videoID": vid, "segments": segments}
                    for vid in ids
                    if hashlib.sha256(vid.encode()).hexdigest().startswith(prefix)
                ]
                if not segments or not entries:
                    self._json(404, {"error": "not_found"})
                    return
                self._json(200, entries)
                return

            if parsed.path == "/debug/stats":
                with state.lock:
                    self._json(
                        200,
                        {
                            "resolveCalls": state.resolve_calls,
                            "progressEvents": state.progress_events,
                            "watchPings": state.watch_pings,
                            "loungeEvents": state.lounge_events,
                        },
                    )
                return

            self._json(404, {"error": "not_found"})

        def _post(self):
            parsed = urlparse(self.path)
            body = self._read_body().decode("utf-8", "ignore")
            if not parsed.path.startswith("/debug/"):
                with state.lock:
                    key = f"POST {route_label(parsed.path)}"
                    state.request_counts[key] = state.request_counts.get(key, 0) + 1

            if state.replay and parsed.path in ("/youtubei/v1/browse", "/youtubei/v1/search", "/youtubei/v1/next", "/youtubei/v1/player"):
                self._replay_youtubei(parsed.path.rsplit("/", 1)[1], body)
                return

            if parsed.path == "/fixture/not-interested":
                if not self._account():
                    self._json(401, {"error": "unauthorized"})
                elif not self._maybe_fault(parsed.path):
                    self._json(200, {"processed": bool(parse_qs(parsed.query).get("id"))})
                return

            if parsed.path == "/debug/network":
                cfg = json.loads(body or "{}")
                try:
                    current = state.shaper.set(cfg.get("profile", "none"), keep=self.connection,
                                               **{k: v for k, v in cfg.items() if k != "profile"})
                except KeyError:
                    self._json(400, {"error": "unknown_profile", "profiles": sorted(NETWORK_PROFILES)})
                    return
                self._json(200, current)
                return

            if parsed.path == "/v1/test-progress":
                ev = json.loads(body)
                acct_id = ev["accountID"]
                vid = ev["videoID"]
                v = VIDEOS.get(vid, {"title": vid, "channelTitle": ""})
                rec = {
                    "accountID": acct_id,
                    "videoID": vid,
                    "title": v["title"],
                    "channelTitle": v["channelTitle"],
                    "thumbnailURL": f"{state.base_url()}/art/{vid}.png",
                    "positionSeconds": ev["segmentEndSeconds"],
                    "durationSeconds": ev["durationSeconds"],
                    "isCompleted": ev["isFinal"],
                    "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                    "origin": "verified_remote_account",
                }
                with state.lock:
                    state.progress.setdefault(acct_id, {})[vid] = rec
                    state.progress_events.append(ev)
                self._json(200, {"ok": True})
                return

            if parsed.path == "/youtube/v3/videos/rate":
                acct = self._account()
                if not acct:
                    self._json(401, {"error": "unauthorized"})
                    return
                qs = parse_qs(parsed.query)
                vid = (qs.get("id") or [""])[0]
                rating = (qs.get("rating") or [""])[0]
                if rating not in ("like", "dislike", "none"):
                    self._json(400, {"error": {"code": 400, "errors": [{"reason": "invalidRating"}]}})
                    return
                if vid not in VIDEOS:
                    self._json(404, {"error": {"code": 404, "errors": [{"reason": "videoNotFound"}]}})
                    return
                with state.lock:
                    state.video_ratings.setdefault(acct["accountId"], {})[vid] = rating
                self.send_response(204)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

            if parsed.path == "/debug/fault":
                cfg = json.loads(body)
                with state.lock:
                    if cfg.get("clear"):
                        state.faults.clear()
                    else:
                        state.faults[cfg["path"]] = cfg
                self._json(200, {"ok": True})
                return

            if parsed.path == "/debug/playback":
                cfg = json.loads(body or "{}")
                with state.lock:
                    if cfg.get("profile") == "hdr":
                        state.split_media.update(ensure_hdr_media(state.media_dir))
                    state.playback_profile = cfg.get("profile")
                self._json(200, {"ok": True})
                return

            if parsed.path == "/debug/watch-tracking":
                cfg = json.loads(body or "{}")
                with state.lock:
                    state.watch_tracking_mode = cfg.get("mode") or "ok"
                self._json(200, {"ok": True})
                return

            if parsed.path == "/debug/sponsorblock":
                cfg = json.loads(body or "{}")
                with state.lock:
                    state.sponsor_segments = list(cfg.get("segments") or [])
                self._json(200, {"ok": True})
                return

            if parsed.path == "/api/lounge/pairing/get_lounge_token_batch":
                params = parse_qs(body)
                screen_ids = [s.strip() for s in (params.get("screen_ids") or [""])[0].split(",") if s.strip()]
                screens = []
                exp_ms = int((time.time() + 86400 * 14) * 1000)
                with state.lock:
                    for sid in screen_ids:
                        info = state.lounge_screens.get(sid)
                        if not info:
                            tok = f"lt_{sid}_1"
                            info = {"name": "Apple TV", "token": tok, "valid_tokens": {tok}, "rev": 1}
                            state.lounge_screens[sid] = info
                        else:
                            info["rev"] += 1
                            tok = f"lt_{sid}_{info['rev']}"
                            info["token"] = tok
                            info["valid_tokens"].add(tok)
                        screens.append({
                            "screenId": sid,
                            "name": info["name"],
                            "loungeToken": info["token"],
                            "expiration": exp_ms,
                        })
                self._json(200, {"screens": screens})
                return

            if parsed.path == "/api/lounge/pairing/get_pairing_code":
                params = parse_qs(body)
                screen_id = (params.get("screen_id") or [""])[0]
                token = (params.get("lounge_token") or [""])[0]
                screen_name = (params.get("screen_name") or ["Apple TV"])[0]
                with state.lock:
                    info = state.lounge_screens.get(screen_id)
                    if not info or token not in info["valid_tokens"]:
                        self._json(401, {"error": "invalid_lounge_token"})
                        return
                    if not self._valid_screen(screen_id, params):
                        return
                    info["name"] = screen_name
                    state.lounge_seq += 1
                    code = f"{100000000000 + state.lounge_seq}"
                    state.lounge_codes[code] = screen_id
                raw = code.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return

            if parsed.path == "/api/lounge/pairing/get_screen":
                params = parse_qs(body)
                code = "".join(ch for ch in (params.get("pairing_code") or [""])[0] if ch.isdigit())
                with state.lock:
                    screen_id = state.lounge_codes.get(code)
                    info = state.lounge_screens.get(screen_id) if screen_id else None
                if not screen_id or not info:
                    self._json(404, {"error": "invalid_pairing_code"})
                    return
                self._json(200, {
                    "screen": {
                        "screenId": screen_id,
                        "name": info["name"],
                        "loungeToken": info["token"],
                    }
                })
                return

            if parsed.path == "/api/lounge/bc/bind":
                qs = parse_qs(parsed.query)
                params = parse_qs(body)
                device = (qs.get("device") or ["LOUNGE_SCREEN"])[0]
                token = (qs.get("loungeIdToken") or [""])[0]
                name = (qs.get("name") or ["YouTube Device"])[0]
                count = int((params.get("count") or ["0"])[0])

                if count == 0:
                    with state.lock:
                        # The lounge token names the screen; `id` names the binding device.
                        screen_id = state._find_screen_by_token(token) or ""
                        info = state.lounge_screens.get(screen_id)
                        if not info or (token and token not in info["valid_tokens"]):
                            self._json(401, {"error": "expired_lounge_token"})
                            return
                        if device == "LOUNGE_SCREEN" and not self._valid_screen(screen_id, qs):
                            return
                        state.lounge_seq += 1
                        sid = f"SID_{state.lounge_seq}"
                        gsid = f"GSID_{state.lounge_seq}"
                        # Replace older screen session for same screen_id
                        if device == "LOUNGE_SCREEN":
                            for old in list(state.lounge_sessions.values()):
                                if old.screen_id == screen_id and old.role == "LOUNGE_SCREEN":
                                    old.close()
                                    state.lounge_sessions.pop(old.sid, None)
                        sess = LoungeSession(sid, gsid, screen_id, device, name, (qs.get("id") or [""])[0])
                        state.lounge_sessions[sid] = sess
                        devices_json = state._lounge_devices_json(screen_id, sess)
                        # Notify peers of presence change
                        for peer in list(state.lounge_sessions.values()):
                            if peer.screen_id == screen_id and peer.sid != sid and not peer.closed and not _merged(peer, sess):
                                if device == "REMOTE_CONTROL" and peer.role == "LOUNGE_SCREEN":
                                    peer.push("remoteConnected", {"name": name})
                                peer.push("loungeStatus", {"devices": state._lounge_devices_json(screen_id, peer)})

                    chunk = encode_browser_channel_chunk([
                        [0, ["c", sid, "", 8]],
                        [1, ["S", gsid]],
                        [2, ["loungeStatus", {"devices": devices_json}]],
                    ])
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(chunk)))
                    self.end_headers()
                    self.wfile.write(chunk)
                    return

                sid = (qs.get("SID") or [""])[0]
                cmd = (params.get("req0__sc") or [""])[0]
                payload = {
                    k[len("req0_"):]: vals[0]
                    for k, vals in params.items()
                    if k.startswith("req0_") and k != "req0__sc" and vals
                }
                with state.lock:
                    sender = state.lounge_sessions.get(sid)
                    if not sender or sender.closed:
                        raw = b"Unknown SID"
                        self.send_response(400)
                        self.send_header("Content-Type", "text/plain")
                        self.send_header("Content-Length", str(len(raw)))
                        self.end_headers()
                        self.wfile.write(raw)
                        return
                    if sender.role == "LOUNGE_SCREEN" and not self._valid_screen(sender.screen_id, qs):
                        return
                    state.lounge_events.append({
                        "from": sender.role,
                        "screenId": sender.screen_id,
                        "command": cmd,
                        "payload": payload,
                    })
                    target_role = "REMOTE_CONTROL" if sender.role == "LOUNGE_SCREEN" else "LOUNGE_SCREEN"
                    for peer in list(state.lounge_sessions.values()):
                        if peer.screen_id == sender.screen_id and peer.role == target_role and not peer.closed and not _merged(peer, sender):
                            peer.push(cmd, payload)
                self._json(200, {"ok": True})
                return

            if parsed.path == "/youtubei/v1/visitor_id":
                self._json(200, {"responseContext": {"visitorData": "fixture-visitor"}})
                return

            if parsed.path == "/youtubei/v1/player":
                req = json.loads(body)
                client = req.get("context", {}).get("client", {}).get("clientName")
                if (client and self._maybe_fault(f"{parsed.path}/{client}")) or self._maybe_fault(parsed.path):
                    return
                video = VIDEOS.get(req["videoId"])
                if not video:
                    self._json(404, {"error": "unknown_video"})
                    return
                self._json(200, {
                    "playabilityStatus": {"status": "OK"},
                    "videoDetails": {
                        "videoId": video["id"], "title": video["title"], "shortDescription": video["description"],
                        "author": video["channelTitle"], "channelId": video["channelId"],
                        "lengthSeconds": str(int(video["durationSeconds"])),
                        "thumbnail": {"thumbnails": [{"url": f"{ARTWORK_BASE}/art/{video['id']}.png", "width": 640, "height": 360}]},
                    },
                })
                return

            if parsed.path == "/youtubei/v1/browse":
                req = json.loads(body) if body else {}
                bid = req.get("browseId", "")
                if self._maybe_fault(f"/youtubei/v1/browse/{bid}"):
                    return
                def fmt_clock(secs: float) -> str:
                    t = int(secs)
                    return f"{t // 60}:{t % 60:02d}"

                def video_renderer(vid: str) -> dict:
                    v = VIDEOS[vid]
                    return {
                        "videoRenderer": {
                            "videoId": v["id"],
                            "title": {"runs": [{"text": v["title"]}]},
                            "ownerText": {
                                "runs": [{
                                    "text": v["channelTitle"],
                                    "navigationEndpoint": {"browseEndpoint": {"browseId": v["channelId"]}},
                                }]
                            },
                            "thumbnail": {"thumbnails": [{"url": f"{state.base_url()}/art/{v['id']}.png", "width": 640, "height": 360}]},
                            "lengthText": {"simpleText": fmt_clock(v["durationSeconds"])},
                            "shortViewCountText": {"simpleText": f"{int(v['viewCount']) // 1000}K views"},
                            "publishedTimeText": {"simpleText": "2 days ago"},
                            "descriptionSnippet": {"runs": [{"text": v["description"]}]},
                            # The channel's avatar beside the video, as YouTube's lists carry it.
                            "channelThumbnailSupportedRenderers": {"channelThumbnailWithLinkRenderer": {"thumbnail": {"thumbnails": [
                                {"url": f"{state.base_url()}/avatar/{v['channelId']}.png", "width": 176, "height": 176},
                            ]}}},
                        }
                    }

                def lockup_vm(vid: str) -> dict:
                    v = VIDEOS[vid]
                    return {
                        "lockupViewModel": {
                            "contentId": v["id"],
                            "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                            "rendererContext": {"commandContext": {"onTap": {"innertubeCommand": {"watchEndpoint": {"videoId": v["id"]}}}}},
                            "contentImage": {
                                "thumbnailViewModel": {
                                    "image": {"sources": [{"url": f"{state.base_url()}/art/{v['id']}.png", "width": 720, "height": 404}]},
                                    "overlays": [{"thumbnailBottomOverlayViewModel": {"badges": [{"thumbnailBadgeViewModel": {"text": fmt_clock(v["durationSeconds"])}}]}}],
                                }
                            },
                            "metadata": {
                                "lockupMetadataViewModel": {
                                    "title": {"content": v["title"]},
                                    "image": {
                                        "decoratedAvatarViewModel": {
                                            "a11yLabel": f"Go to channel {v['channelTitle']}",
                                            "rendererContext": {"commandContext": {"onTap": {"innertubeCommand": {"browseEndpoint": {"browseId": v["channelId"]}}}}},
                                        }
                                    },
                                    "metadata": {
                                        "contentMetadataViewModel": {
                                            "metadataRows": [
                                                {"metadataParts": [{"text": {"content": v["channelTitle"]}}]},
                                                {"metadataParts": [
                                                    {"text": {"content": f"{int(v['viewCount']) // 1000}K"}},
                                                    {"text": {"content": "3 days ago"}},
                                                ]},
                                            ]
                                        }
                                    },
                                }
                            },
                        }
                    }

                def video_card(vid: str) -> dict:
                    v = VIDEOS[vid]
                    return {
                        "videoCardRenderer": {
                            "videoId": v["id"],
                            "title": {"runs": [{"text": v["title"]}]},
                            "bylineText": {
                                "runs": [{
                                    "text": v["channelTitle"],
                                    "navigationEndpoint": {"browseEndpoint": {"browseId": v["channelId"]}},
                                }]
                            },
                            "thumbnail": {"thumbnails": [{"url": f"{state.base_url()}/art/{v['id']}.png", "width": 640, "height": 360}]},
                            "lengthText": {"simpleText": fmt_clock(v["durationSeconds"])},
                            "metadataText": {"simpleText": f"{int(v['viewCount']) // 1000}K views"},
                        }
                    }

                if bid in TOPIC_VIDEOS:
                    vids = TOPIC_VIDEOS[bid]
                    if bid == "UC-9-kyTW8ZkZNDHQJ6FgpwQ":
                        items = [lockup_vm(vid) for vid in vids]
                    elif bid == "UCOpNcN46UbXVtpKMrmU4Abg":
                        items = [video_card(vid) for vid in vids]
                    else:
                        items = [video_renderer(vid) for vid in vids]
                    self._json(200, {"contents": {"items": items}})
                    return

                if bid.startswith("VL"):
                    pl_id = bid[2:]
                    vids = []
                    for acct in ACCOUNTS.values():
                        for pl in acct["playlists"]:
                            if pl["id"] == pl_id:
                                vids = pl["videos"]
                    items = [lockup_vm(vid) for vid in (vids or ["vid_alpine_4k", "vid_tokyo_night"])]
                    self._json(200, {"contents": {"items": items}})
                    return

                # Field Notes features one older video on Home. Its Videos tab has two pages.
                if req.get("continuation") == "field-notes-older":
                    self._json(200, {"onResponseReceivedActions": [{"appendContinuationItemsAction": {
                        "continuationItems": [video_renderer("vid_rec_16")]}}]})
                    return
                if bid == VIDEOS["vid_rec_00"]["channelId"]:
                    videos_tab = req.get("params") == "EgZ2aWRlb3PyBgQKAjoA"
                    ids = ["vid_rec_00", "vid_rec_08"] if videos_tab else ["vid_rec_16"]
                    items = [{"richItemRenderer": {"content": video_renderer(vid)}} for vid in ids]
                    if videos_tab:
                        items.append({"continuationItemRenderer": {"continuationEndpoint": {
                            "continuationCommand": {"token": "field-notes-older"}}}})
                    tab = {"title": "Videos" if videos_tab else "Home", "selected": True,
                           "content": {"richGridRenderer": {"contents": items}}}
                    self._json(200, {"contents": {"twoColumnBrowseResultsRenderer": {"tabs": [{"tabRenderer": tab}]}}})
                    return

                # Public Channel browse (UC_*)
                channel_vids = [v for v in VIDEOS.values() if v["channelId"] == bid]
                if not channel_vids:
                    channel_vids = [VIDEOS["vid_alpine_4k"], VIDEOS["vid_swift_tvos"]]
                ch_title = channel_vids[0]["channelTitle"]
                ch_handle = "@" + ch_title.lower().replace(" ", "")
                self._json(200, {
                    "header": {
                        "pageHeaderRenderer": {
                            "content": {
                                "pageHeaderViewModel": {
                                    "title": {"dynamicTextViewModel": {"text": {"content": ch_title}}},
                                    "banner": {"imageBannerViewModel": {"image": {"sources": [{"url": f"{state.base_url()}/art/{channel_vids[0]['id']}.png", "width": 1280, "height": 720}]}}},
                                    "image": {"decoratedAvatarViewModel": {"avatar": {"avatarViewModel": {"image": {"sources": [{"url": f"{state.base_url()}/avatar/{bid}.png", "width": 176, "height": 176}]}}}}},
                                    "description": {"descriptionPreviewViewModel": {"description": {"content": f"Official {ch_title} channel videos and 4K showcases."}}},
                                    "metadata": {
                                        "contentMetadataViewModel": {
                                            "metadataRows": [
                                                {"metadataParts": [{"text": {"content": ch_handle}}, {"text": {"content": "420K subscribers"}}]}
                                            ]
                                        }
                                    },
                                }
                            }
                        }
                    },
                    "contents": {"items": [lockup_vm(v["id"]) for v in channel_vids]},
                })
                return

            if parsed.path == "/youtubei/v1/search":
                if self._maybe_fault(parsed.path):
                    return
                req = json.loads(body) if body else {}
                # Results come 8 at a time, as YouTube's do; the continuation token carries the
                # query and the next page.
                page = 0
                if req.get("continuation"):
                    _, page_text, q = str(req["continuation"]).split(":", 2)
                    page = int(page_text)
                else:
                    q = (req.get("query") or "").lower().strip()
                matched_vids = [
                    v for v in VIDEOS.values()
                    if not q or q in v["title"].lower() or q in v["channelTitle"].lower() or q in v["description"].lower()
                ]
                seen_ch = set()
                ch_renderers = []
                vid_renderers = []
                for v in matched_vids:
                    if v["channelId"] not in seen_ch:
                        seen_ch.add(v["channelId"])
                        ch_renderers.append({
                            "channelRenderer": {
                                "channelId": v["channelId"],
                                "title": {"simpleText": v["channelTitle"]},
                                "thumbnail": {"thumbnails": [{"url": f"{state.base_url()}/avatar/{v['channelId']}.png", "width": 176, "height": 176}]},
                                "subscriberCountText": {"simpleText": "@" + v["channelTitle"].lower().replace(" ", "")},
                                "videoCountText": {"simpleText": "420K subscribers"},
                            }
                        })
                    t = int(v["durationSeconds"])
                    vid_renderers.append({
                        "videoRenderer": {
                            "videoId": v["id"],
                            "title": {"runs": [{"text": v["title"]}]},
                            "ownerText": {
                                "runs": [{
                                    "text": v["channelTitle"],
                                    "navigationEndpoint": {"browseEndpoint": {"browseId": v["channelId"]}},
                                }]
                            },
                            "thumbnail": {"thumbnails": [{"url": f"{state.base_url()}/art/{v['id']}.png", "width": 640, "height": 360}]},
                            "lengthText": {"simpleText": f"{t // 60}:{t % 60:02d}"},
                            "shortViewCountText": {"simpleText": f"{int(v['viewCount']) // 1000}K views"},
                            "publishedTimeText": {"simpleText": "4 days ago"},
                        }
                    })
                start = page * 8
                items = (ch_renderers if page == 0 else []) + vid_renderers[start : start + 8]
                if start + 8 < len(vid_renderers):
                    items.append({"continuationItemRenderer": {"continuationEndpoint": {
                        "continuationCommand": {"token": f"search:{page + 1}:{q}"}}}})
                self._json(200, {"contents": {"items": items}})
                return

            if parsed.path == "/youtubei/v1/next":
                if self._maybe_fault(parsed.path):
                    return
                req = json.loads(body) if body else {}
                vid = req.get("videoId", "vid_alpine_4k")
                v = VIDEOS.get(vid, VIDEOS["vid_alpine_4k"])
                related = [other for other_id, other in VIDEOS.items() if other_id != v["id"]][:8]
                related_items = []
                for r in related:
                    t = int(r["durationSeconds"])
                    related_items.append({
                        "lockupViewModel": {
                            "contentId": r["id"],
                            "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                            "rendererContext": {"commandContext": {"onTap": {"innertubeCommand": {"watchEndpoint": {"videoId": r["id"]}}}}},
                            "contentImage": {
                                "thumbnailViewModel": {
                                    "image": {"sources": [{"url": f"{state.base_url()}/art/{r['id']}.png", "width": 720, "height": 404}]},
                                    "overlays": [{"thumbnailBottomOverlayViewModel": {"badges": [{"thumbnailBadgeViewModel": {"text": f"{t // 60}:{t % 60:02d}"}}]}}],
                                }
                            },
                            "metadata": {
                                "lockupMetadataViewModel": {
                                    "title": {"content": r["title"]},
                                    "image": {
                                        "decoratedAvatarViewModel": {
                                            "a11yLabel": f"Go to channel {r['channelTitle']}",
                                            "rendererContext": {"commandContext": {"onTap": {"innertubeCommand": {"browseEndpoint": {"browseId": r["channelId"]}}}}},
                                        }
                                    },
                                    "metadata": {
                                        "contentMetadataViewModel": {
                                            "metadataRows": [
                                                {"metadataParts": [{"text": {"content": r["channelTitle"]}}]},
                                                {"metadataParts": [{"text": {"content": f"{int(r['viewCount']) // 1000}K"}}, {"text": {"content": "1 week ago"}}]},
                                            ]
                                        }
                                    },
                                }
                            },
                        }
                    })
                self._json(200, {
                    "contents": {
                        "twoColumnWatchNextResults": {
                            "results": {
                                "results": {
                                    "contents": [
                                        {"videoPrimaryInfoRenderer": {"title": {"runs": [{"text": v["title"]}]}}},
                                        {
                                            "videoSecondaryInfoRenderer": {
                                                "attributedDescription": {"content": v["description"]},
                                                "owner": {
                                                    "videoOwnerRenderer": {
                                                        "title": {
                                                            "runs": [{
                                                                "text": v["channelTitle"],
                                                                "navigationEndpoint": {"browseEndpoint": {"browseId": v["channelId"]}},
                                                            }]
                                                        },
                                                        "subscriberCountText": {"simpleText": "420K subscribers"},
                                                        "thumbnail": {"thumbnails": [{"url": f"{state.base_url()}/avatar/{v['channelId']}.png", "width": 176, "height": 176}]},
                                                    }
                                                },
                                            }
                                        },
                                    ]
                                }
                            },
                            "secondaryResults": {"secondaryResults": {"results": related_items}},
                        }
                    }
                })
                return

            if parsed.path == "/debug/lounge/expire-sid":
                cfg = json.loads(body) if body else {}
                target_role = cfg.get("role", "LOUNGE_SCREEN")
                expired = []
                with state.lock:
                    for sid, sess in list(state.lounge_sessions.items()):
                        if sess.role == target_role:
                            sess.close()
                            state.lounge_sessions.pop(sid, None)
                            expired.append(sid)
                self._json(200, {"expired": expired})
                return

            if parsed.path == "/debug/reset":
                with state.lock:
                    state.progress.clear()
                    state.progress_events.clear()
                    state.watch_pings.clear()
                    state.watch_started.clear()
                    state.watch_tracking_mode = "ok"
                    state.faults.clear()
                    state.request_counts.clear()
                    state.video_ratings.clear()
                    state.playback_profile = None
                    state.storyboard_nonce = int(time.time() * 1000)
                    state.sponsor_segments.clear()
                    state.resolve_calls.clear()
                    for sess in state.lounge_sessions.values():
                        sess.close()
                    state.lounge_sessions.clear()
                    state.lounge_screens.clear()
                    state.lounge_codes.clear()
                    state.lounge_events.clear()
                self._json(200, {"ok": True})
                return

            self._json(404, {"error": "not_found"})

    return Handler


class FixtureHTTPServer(ThreadingHTTPServer):
    """The app opens more connections at launch than the stock listen backlog of 5 holds, and the
    overflow is reset. `server_activate()` reads the backlog from the class during construction."""
    request_queue_size = 128
    daemon_threads = True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=44199)
    parser.add_argument("--media-dir", type=Path, help="Reuse a dedicated media cache instead of a fresh temporary directory.")
    parser.add_argument("--catalog", type=int, default=0,
                        help="Add this many videos with large JPEG artwork to the Home topics, for scrolling benchmarks.")
    parser.add_argument("--replay", type=Path,
                        help="Serve a trusted local catalog on the youtubei routes (see Replay for the layout).")
    parser.add_argument("--network", default="none", choices=sorted(NETWORK_PROFILES),
                        help="Latency, jitter and bandwidth profile for every response (default none).")
    for knob in ("rtt_ms", "jitter_ms", "down_mbps", "handshake_rtts", "api_ms", "resolve_ms"):
        parser.add_argument("--" + knob.replace("_", "-"), type=float, help=f"Override the profile's {knob}.")
    parser.add_argument("--seed", type=int, default=1, help="Seed for the jitter, so runs draw the same delays.")
    parser.add_argument("--request-log", type=Path, help="Append one JSON line per request here.")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("--port must be between 1 and 65535")
    if args.catalog < 0:
        parser.error("--catalog cannot be negative")
    if args.media_dir and (args.media_dir.is_symlink() or any(p.is_symlink() for p in args.media_dir.rglob("*"))):
        parser.error("--media-dir must be a dedicated cache without symlinks")
    try:
        subprocess.run(["ffmpeg", "-version"], stdout=subprocess.DEVNULL, check=True)
    except (OSError, subprocess.CalledProcessError):
        parser.error("A working ffmpeg is required on PATH. Check `ffmpeg -version` before starting the fixture.")

    cache = nullcontext(args.media_dir) if args.media_dir else tempfile.TemporaryDirectory(prefix="youtubetv-fixture-")
    with cache as directory:
        serve(args, Path(directory).resolve())


def serve(args, media_dir: Path):
    state = FixtureState(args.port, media_dir)
    if args.catalog:
        state.catalog = args.catalog
        state.art_cache.update(add_catalog(args.catalog, media_dir))
    if args.replay:
        state.replay = Replay(args.replay)
        state.replay_mp4 = ensure_replay_media(media_dir)
    state.shaper = NetworkShaper(args.network, args.seed, **{
        k: getattr(args, k) for k in ("rtt_ms", "jitter_ms", "down_mbps", "handshake_rtts", "api_ms", "resolve_ms")
    })
    if args.request_log:
        args.request_log.parent.mkdir(parents=True, exist_ok=True)
        state.request_log = args.request_log.open("a")
    server = FixtureHTTPServer(("127.0.0.1", args.port), make_handler(state))
    print(f"YouTubeTV fixture server ready at http://127.0.0.1:{args.port}"
          + (f", replay {state.replay.digest}" if state.replay else "")
          + f", network {json.dumps(state.shaper.describe())}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
