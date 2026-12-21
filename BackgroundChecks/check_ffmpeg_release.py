#!/usr/bin/env python3
"""Command-line FFmpeg release checks. No app launch or audio/video playback."""
import argparse
import json
import math
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--tools', type=Path, default=ROOT / 'Trimato/Trimato/Resources/Tools')
    args = parser.parse_args()
    ffmpeg = args.tools / 'ffmpeg'
    ffprobe = args.tools / 'ffprobe'
    pin = re.search(r'^FFMPEG_VERSION="([^"]+)"',
                    (ROOT / 'Trimato/ThirdParty/FFmpeg/build-ffmpeg.sh').read_text(), re.M)[1]

    def run(tool, *arguments):
        result = subprocess.run([str(tool), *arguments], capture_output=True, timeout=90)
        if result.returncode:
            raise RuntimeError(f'{tool.name} failed: {result.stderr.decode(errors="replace")[-2500:]}')
        return result.stdout

    for tool in (ffmpeg, ffprobe):
        assert run(tool, '-version').decode().startswith(f'{tool.name} version {pin} ')
        architectures = subprocess.check_output(['lipo', '-archs', str(tool)], text=True).split()
        assert set(architectures) == {'arm64', 'x86_64'}, architectures
    protocols = run(ffmpeg, '-hide_banner', '-protocols').decode()
    names = {line.strip() for line in protocols.splitlines() if re.fullmatch(r'\s+[a-z0-9_]+', line)}
    assert names == {'file', 'pipe', 'fd'}, names
    assert b'Lesser General Public License' in run(ffmpeg, '-hide_banner', '-L')
    print('PASS: pinned versions, universal architectures, local-only protocols, LGPL build')

    audio = {
        'equalizer': 'bass=g=3,treble=g=-2,equalizer=f=1000:t=q:w=1:g=2,highpass=f=80,lowpass=f=16000',
        'background noise': 'afftdn=nr=12',
        'even volume': 'acompressor=threshold=0.1258925:ratio=3:attack=20:release=250,alimiter=limit=0.891251:level=false:latency=true',
        'loudness': 'loudnorm=I=-16:TP=-1:LRA=11',
        'echo': 'aecho=1:1:250:0.3',
        'deesser': 'deesser=i=0.5:m=0.8:f=0.5',
        'peak limiter': 'aresample=192000,alimiter=limit=0.7079458:level=false:latency=true,aresample=48000',
        'convolution': "asplit=2[d][w];aevalsrc='if(eq(n,0),1,0)':s=48000:d=0.1[i];[w][i]afir=dry=1:wet=1:irnorm=2:irgain=1:irfmt=mono:minp=64:maxp=512[r];[d][r]amix=inputs=2:duration=first:normalize=0:weights='1 0.25'",
        'audio edits': 'atrim=start=0.1:end=0.8,asetpts=PTS-STARTPTS,afade=t=in:d=0.1,afade=t=out:st=0.5:d=0.2',
    }
    for name, graph in audio.items():
        run(ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i', 'sine=frequency=800:sample_rate=48000:duration=1',
            '-af', 'aformat=sample_fmts=fltp,' + graph, '-f', 'null', '-')
    print(f'PASS: {len(audio)} representative audio filter graphs')
    video = {
        'brightness/contrast': "format=yuv420p,lutyuv=y='clip((val-128)*1.2+128+12,0,255)'",
        'color': 'hue=s=1.2,colorbalance=rm=0.1:bm=-0.1:gm=0.1',
        'black and white': 'hue=s=0',
        'sharpen': 'unsharp=5:5:0.5:5:5:0',
        'video noise': 'nlmeans=s=2',
        'crop/rotate/flip': 'crop=iw-4:ih-4:2:2:exact=1,transpose=clock,hflip,vflip',
        'video edits': 'trim=start=0.1:end=0.8,setpts=PTS-STARTPTS,scale=80:60,setsar=1',
    }
    for name, graph in video.items():
        run(ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i', 'testsrc2=size=64x64:rate=10:duration=1',
            '-vf', graph, '-f', 'null', '-')
    print(f'PASS: {len(video)} representative video filter graphs')

    with tempfile.TemporaryDirectory(prefix='trimato-ffmpeg-release-') as folder:
        for codec, suffix in [('pcm_s24le', 'wav'), ('aac', 'm4a'), ('alac', 'm4a'), ('flac', 'flac')]:
            output = Path(folder) / f'{codec}.{suffix}'
            run(ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i', 'sine=frequency=800:sample_rate=48000:duration=1',
                '-c:a', codec, str(output))
            report = json.loads(run(ffprobe, '-v', 'error', '-show_streams', '-show_format', '-of', 'json', str(output)))
            assert report['streams'][0]['codec_name'] == codec
            assert abs(float(report['format']['duration']) - 1) < 0.06
            run(ffmpeg, '-v', 'error', '-nostdin', '-i', str(output), '-f', 'null', '-')
        for codec, suffix in [('mpeg4', 'mp4'), ('prores_ks', 'mov')]:
            output = Path(folder) / f'{codec}.{suffix}'
            run(ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i', 'testsrc2=size=64x64:rate=10:duration=1',
                '-c:v', codec, str(output))
            report = json.loads(run(ffprobe, '-v', 'error', '-show_streams', '-show_format', '-of', 'json', str(output)))
            assert abs(float(report['format']['duration']) - 1) < 0.01
            assert report['streams'][0]['codec_type'] == 'video'
            run(ffmpeg, '-v', 'error', '-nostdin', '-i', str(output), '-f', 'null', '-')
    print('PASS: six software encode/probe/decode round trips and durations')

    levels = []
    for graph in ('anull', 'afftdn=nr=12'):
        raw = run(ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i',
                  'anoisesrc=color=white:amplitude=0.006:sample_rate=48000:duration=3:seed=7',
                  '-af', graph, '-f', 'f32le', 'pipe:1')
        samples = struct.unpack('<' + 'f' * (len(raw) // 4), raw)
        assert len(samples) == 144000
        window = samples[48000:120000]
        levels.append(math.sqrt(sum(v*v for v in window)/len(window)))
    reduction = 20 * math.log10(levels[0]/levels[1])
    assert reduction > 6, reduction
    print(f'PASS: existing quiet-noise reduction behavior ({reduction:.1f} dB); exact sample count preserved')
    print('Not checked: GUI, speech quality, physical Intel execution, hardware encoding, or distribution signing.')


if __name__ == '__main__':
    main()
