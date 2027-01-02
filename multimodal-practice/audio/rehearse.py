#!/usr/bin/env python3
"""AT-01: inert local synthetic speech/virtual-audio/ASR probe; no app or device I/O."""
import argparse
import array
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import tempfile
import time
import wave

# Artificial labels only; never supplied to an application; recognition is observation only.
LABELS = ("hello world", "next item", "go back", "stop")
RATE = 16000
MODEL_ROOT = Path('/usr/share/pocketsphinx/model/en-us')


def run(cmd, *, env=None, timeout=30):
    return sp.run(cmd, text=True, capture_output=True, env=env, timeout=timeout, check=False)


def info_pcm(path):
    with wave.open(str(path), 'rb') as w:
        channels, width, rate, frames = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        samples = array.array('h', w.readframes(frames)) if width == 2 else array.array('h')
    if not samples:
        return {'valid': False, 'frames': frames, 'rate': rate, 'channels': channels}
    return {'valid': channels == 1 and width == 2 and rate == RATE and frames > 0,
            'frames': frames, 'rate': rate, 'channels': channels,
            'peak': max(abs(s) for s in samples),
            'rms': round(math.sqrt(sum(s*s for s in samples) / len(samples)), 1)}


def energy_envelope(path):
    with wave.open(str(path), 'rb') as w:
        samples = array.array('h', w.readframes(w.getnframes()))
    hop = RATE // 50
    return [math.sqrt(sum(x*x for x in samples[i:i+hop])/hop)
            for i in range(0, len(samples)-hop+1, hop)]


def envelope_match(reference, captured):
    # Align energy features through transport latency; ASR is a separate check.
    # This cannot prove sample-by-sample integrity or recognition accuracy.
    a, b = energy_envelope(reference), energy_envelope(captured)
    if not a or not b:
        return 0.0
    na = math.sqrt(sum(x*x for x in a))
    if na == 0:
        return 0.0
    best = 0.0
    for lag in range(-50, 151):
        shifted = [b[i+lag] if 0 <= i+lag < len(b) else 0 for i in range(len(a))]
        nb = math.sqrt(sum(x*x for x in shifted))
        if nb:
            best = max(best, sum(x*y for x,y in zip(a,shifted))/(na*nb))
    return round(min(best, 1.0),4)


def synthesize(root):
    results = []
    for i, label in enumerate(LABELS):
        path = root / f'tts-{i}.wav'
        # A fixed utterance, half a second leading silence and 1.5 s trailing silence.
        r = run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
                 '-f', 'lavfi', '-i', f'flite=text={label}:voice=kal',
                 '-af', 'adelay=500,apad=pad_dur=1.5', '-ac', '1', '-ar', str(RATE),
                 '-c:a', 'pcm_s16le', str(path)])
        observation = info_pcm(path) if r.returncode == 0 else {}
        results.append({'expected': label, 'file': path.name,
                        'status': 'PASS' if observation.get('valid') and observation.get('rms', 0) > 20 else 'FAIL',
                        'exit': r.returncode, 'waveform': observation})
    return results


def stop_child(p):
    if p and p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=3)
        except sp.TimeoutExpired:
            p.kill()
            p.wait(timeout=3)


def capture_stream(root, entries):
    """Use a private Unix socket, one null sink and its monitor, no hardware/no default routing."""
    required = ('pulseaudio', 'pactl', 'paplay', 'parec')
    if not all(shutil.which(x) for x in required):
        return {'status': 'HOLD', 'reason': 'virtual audio CLI prerequisite absent', 'cases': []}
    with tempfile.TemporaryDirectory(prefix='at01-pulse-') as y:
        pdir = Path(y)
        (pdir/'runtime').mkdir(mode=0o700)
        (pdir/'home').mkdir(mode=0o700)
        sock = pdir/'pulse.sock'
        env = os.environ.copy()
        # Never connect to the existing session or default audio device.
        env.update(PULSE_SERVER=f'unix:{sock}', PULSE_RUNTIME_PATH=str(pdir/'runtime'),
                   HOME=str(pdir/'home'), XDG_CONFIG_HOME=str(pdir/'home'),
                   XDG_RUNTIME_DIR=str(pdir/'runtime'))
        env.pop('PULSE_COOKIE', None)
        env.pop('PULSE_CLIENTCONFIG', None)
        cmd = ['pulseaudio', '-nF', '/dev/null', '--daemonize=no', '--exit-idle-time=-1',
               '--use-pid-file=no', '--disable-shm=yes', '--realtime=no', '--high-priority=no',
               '--log-target=stderr', '-L', f'module-native-protocol-unix socket={sock}',
               '-L', f'module-null-sink sink_name=at01 rate={RATE} channels=1']
        server = None
        try:
            with (pdir/'server.log').open('w+b') as log:
                server = sp.Popen(cmd, stdout=log, stderr=log, env=env)
                connected = False
                diagnostic = ''
                for _ in range(25):
                    if server.poll() is not None:
                        break
                    if sock.is_socket():
                        p = run(['pactl', 'info'], env=env, timeout=3)
                        if p.returncode == 0:
                            connected = True
                            break
                        diagnostic = p.stderr.strip().splitlines()[-1] if p.stderr.strip() else ''
                    time.sleep(.15)
                if not connected:
                    log.seek(0)
                    rawlog = log.read().decode('utf-8', 'replace')
                    safe = ('local socket operation not permitted' if 'Operation not permitted' in rawlog
                            else 'private server failed to become ready')
                    return {'status':'HOLD', 'reason':safe, 'client_diagnostic':diagnostic or 'not connected', 'cases': []}
                sinks = run(['pactl', 'list', 'short', 'sinks'], env=env)
                sources = run(['pactl', 'list', 'short', 'sources'], env=env)
                if sinks.returncode or sources.returncode or not any(x.split()[1:2] == ['at01'] for x in sinks.stdout.splitlines()) or not any(x.split()[1:2] == ['at01.monitor'] for x in sources.stdout.splitlines()):
                    return {'status':'HOLD', 'reason':'explicit null sink and monitor not present', 'cases': []}
                cases = []
                for i, entry in enumerate(entries):
                    if entry['status'] != 'PASS':
                        continue
                    rawfile = root/f'captured-{i}.raw'
                    rec = None
                    played = None
                    try:
                        with rawfile.open('wb') as out:
                            rec = sp.Popen(['parec', '--device=at01.monitor', '--raw', f'--rate={RATE}', '--channels=1', '--format=s16le'], env=env, stdout=out, stderr=sp.DEVNULL)
                            time.sleep(.35)
                            played = run(['paplay', '--device=at01', str(root/entry['file'])], env=env, timeout=18)
                            time.sleep(.35)
                    finally:
                        stop_child(rec)
                    pcm = rawfile.read_bytes()
                    rawfile.unlink()
                    dest = root/f'captured-{i}.wav'
                    with wave.open(str(dest),'wb') as w:
                        w.setparams((1,2,RATE,0,'NONE','not compressed'))
                        w.writeframes(pcm[:len(pcm)//2*2])
                    obs = info_pcm(dest)
                    corr = envelope_match(root/entry['file'], dest) if obs['valid'] else 0.0
                    passed = played is not None and played.returncode == 0 and obs['valid'] and obs.get('rms',0) > 20 and corr >= .90
                    cases.append({'expected':entry['expected'],'file':dest.name,'waveform':obs,'energy_envelope_corr':corr,'status':'PASS' if passed else 'FAIL','play_exit':played.returncode if played else None})
                return {'status':'PASS' if len(cases)==len(LABELS) and all(x['status']=='PASS' for x in cases) else 'HOLD', 'cases':cases}
        finally:
            stop_child(server)


def normalize(text):
    return ' '.join(re.findall(r'[a-z]+', text.lower()))


def recognize(root, entries):
    # Debian/Ubuntu model package pocketsphinx-en-us is optional but must be present locally.
    paths = (MODEL_ROOT/'en-us', MODEL_ROOT/'cmudict-en-us.dict', MODEL_ROOT/'en-us.lm.bin')
    if not all(x.exists() for x in paths):
        return {'status':'HOLD', 'reason':'offline PocketSphinx en-us model/dictionary/language model not found', 'cases':[]}
    results = []
    for i, e in enumerate(entries):
        if e['status'] != 'PASS':
            continue
        metadata = root/f'asr-{i}.txt'
        # Explicit model paths only; recognizer output is NEVER dispatched as a command.
        filter_expression = f'asr=rate={RATE}:hmm={paths[0]}:dict={paths[1]}:lm={paths[2]},ametadata=mode=print:key=lavfi.asr.text:file={metadata}'
        r = run(['ffmpeg','-hide_banner','-loglevel','error','-nostdin','-i',str(root/e['file']),'-af',filter_expression,'-f','null','-'],timeout=60)
        raw = metadata.read_text(errors='replace') if metadata.exists() else ''
        observed = ' '.join(x.split('=',1)[1] for x in raw.splitlines() if x.startswith('lavfi.asr.text='))
        matched = r.returncode == 0 and normalize(observed) == normalize(e['expected'])
        results.append({'path':e['file'],'expected':e['expected'],'observed':observed or None,'exit':r.returncode,'decision':'MATCH' if matched else 'ABSTAIN'})
    return {'status':'PASS' if len(results)==len(entries) and results and all(x['decision']=='MATCH' for x in results) else 'HOLD','cases':results}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--receipt', type=Path, default=Path('at01-receipt.json'))
    ap.add_argument('--require-full', action='store_true', help='exit nonzero unless every lane passes')
    args = ap.parse_args()
    if not shutil.which('ffmpeg'):
        receipt={'status':'HOLD','reason':'ffmpeg not found'}
    else:
        with tempfile.TemporaryDirectory(prefix='at01-audio-') as tmp:
            root=Path(tmp)
            ver=run(['ffmpeg','-version']).stdout.splitlines()[0]
            tts=synthesize(root)
            def guarded(stage, *parameters):
                try:
                    return stage(*parameters)
                except (OSError, sp.TimeoutExpired, wave.Error) as e:
                    return {'status':'HOLD','reason':f'{stage.__name__}: {type(e).__name__}', 'cases':[]}
            stream=guarded(capture_stream,root,tts)
            file_asr=guarded(recognize,root,tts)
            stream_asr=guarded(recognize,root,stream.get('cases',[])) if stream['status']=='PASS' else {'status':'HOLD','reason':'virtual stream unqualified','cases':[]}
            ok=all(x['status']=='PASS' for x in tts) and stream['status']=='PASS' and file_asr['status']=='PASS' and stream_asr['status']=='PASS'
            receipt={'status':'PASS' if ok else 'HOLD', 'ffmpeg':ver, 'scope':'fixed synthetic phrases; no app actions, live audio or network', 'tts':tts,'stream':stream,'file_asr':file_asr,'stream_asr':stream_asr}
    args.receipt.parent.mkdir(parents=True,exist_ok=True)
    args.receipt.write_text(json.dumps(receipt,indent=2,sort_keys=True)+'\n')
    print(json.dumps(receipt,indent=2,sort_keys=True))
    return 0 if not args.require_full or receipt['status']=='PASS' else 1

if __name__ == '__main__':
    raise SystemExit(main())
