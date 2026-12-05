"""Replay exact captured pixels; diagnostics only, never changes smoke deadlines."""
import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import platform
import shlex
import subprocess
import sys
import tempfile
import time

from PIL import Image
import desktop


def digest_image(image):
    return hashlib.sha256(image.mode.encode() + str(image.size).encode() + image.tobytes()).hexdigest()


def save_image(image, path, encoding):
    if encoding.startswith('png'):
        image.save(path, format='PNG', compress_level=int(encoding[-1]))
    elif encoding == 'bmp':
        # Match screenshots' unknown DPI rather than injecting BMP's default96dpi.
        image.save(path, format='BMP', dpi=(0, 0))
    else:
        raise ValueError(encoding)


def fixture(root, filename):
    paths = list(root.rglob(filename))
    paths = [path for path in paths if path.parent.name == 'kitchen-native-ui']
    if len(paths) != 1:
        raise RuntimeError(f'Expected one kitchen-native-ui/{filename}, found {paths}')
    return paths[0]


def prepare_regions(image):
    started = time.perf_counter()
    regions = list(desktop.ocr_regions(image))
    groups = []
    if regions:
        groups.append((regions[0][2], [regions[0][0]]))
        groups.extend((config, [entry[0] for entry in group])
                      for config, group in itertools.groupby(regions[1:], key=lambda entry: entry[2]))
    return groups, {
        'seconds': time.perf_counter() - started,
        'regions': [{'config': config, 'size': list(region.size), 'mode': region.mode,
                     'sha256': digest_image(region)} for region, _, config, _, _ in regions],
    }


def replay(groups, *, command, tessdata, encoding, timeout, expected, must_be_present):
    started = time.perf_counter()
    deadline = time.monotonic() + timeout
    result = {'encoding': encoding, 'command': command, 'groups': [], 'status': 'running',
              'budgetSeconds': timeout, 'expected': expected, 'expectedPresent': must_be_present}
    texts = []
    try:
        for config, images in groups:
            detail = {'config': config, 'pages': len(images)}
            result['groups'].append(detail)
            with tempfile.TemporaryDirectory(prefix='ocr-replay-') as directory:
                paths = []
                encode_started = time.perf_counter()
                extension = 'bmp' if encoding == 'bmp' else 'png'
                for index, image in enumerate(images):
                    if time.monotonic() >= deadline:
                        raise TimeoutError('Diagnostic budget exhausted while preparing images')
                    path = Path(directory) / f'frame-{index}.{extension}'
                    save_image(image, path, encoding)
                    paths.append(path)
                detail['encodeSeconds'] = time.perf_counter() - encode_started
                detail['encodedBytes'] = sum(path.stat().st_size for path in paths)
                # Every transport variant must preserve all exact source pixels.
                validation_started = time.perf_counter()
                for path, source in zip(paths, images):
                    decoded = Image.open(path)
                    converted = None
                    try:
                        converted = decoded.convert(source.mode)
                        if digest_image(converted) != digest_image(source):
                            raise RuntimeError(f'Encoding changed pixels: {encoding}, {path.name}')
                    finally:
                        if converted is not None:
                            converted.close()
                        # BMP's plugin retains its file on Windows after load;
                        # explicit close also releases that secondary handle.
                        decoded.close()
                detail['pixelValidationSeconds'] = time.perf_counter() - validation_started
                input_path = paths[0]
                if len(paths) > 1:
                    input_path = Path(directory) / 'images.txt'
                    input_path.write_text(''.join(str(path) + '\n' for path in paths), encoding='utf-8')
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('Diagnostic budget exhausted before OCR')
                argv = [command, str(input_path), 'stdout', *shlex.split(config)]
                if tessdata:
                    argv += ['--tessdata-dir', tessdata]
                subprocess_started = time.perf_counter()
                try:
                    output = subprocess.run(argv, capture_output=True, text=True, encoding='utf-8',
                        errors='replace', timeout=remaining,
                        env={**os.environ, 'OMP_THREAD_LIMIT': '1'},
                        creationflags=0x08000000 if sys.platform == 'win32' else 0)
                finally:
                    detail['subprocessSeconds'] = time.perf_counter() - subprocess_started
                if output.returncode:
                    raise RuntimeError(f'Tesseract exited{output.returncode}: {output.stderr[-2048:]}')
                pages = output.stdout.split('\f') if len(paths) > 1 else [output.stdout]
                if len(pages) != len(paths):
                    raise RuntimeError(f'Truncated OCR: {len(pages)} pages for {len(paths)} images')
                detail['texts'] = pages
                detail['normalizedPages'] = [desktop.normalized_text(value) for value in pages]
                detail['stderr'] = output.stderr[-2048:]
                texts.extend(pages)
                if 'firstMatchSeconds' not in result and desktop.normalized_text(expected) in desktop.normalized_text('\n'.join(texts)):
                    result['firstMatchSeconds'] = time.perf_counter() - started
        result['present'] = desktop.normalized_text(expected) in desktop.normalized_text('\n'.join(texts))
        if result['present'] != must_be_present:
            raise RuntimeError('OCR result differs from the inspected source image')
        result.update(status='passed', complete=True, texts=texts,
                      normalizedPages=[desktop.normalized_text(value) for value in texts])
    except (TimeoutError, subprocess.TimeoutExpired) as error:
        result.update(status='timeout', complete=False, error=str(error))
    except Exception as error:
        result.update(status='failed', complete=False, error=str(error))
    finally:
        result['seconds'] = time.perf_counter() - started
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--cold', type=Path, required=True)
    parser.add_argument('--focused', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--timeout', type=float, default=150)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    command = os.environ['SMOKE_TESSERACT']
    native = os.environ.get('SMOKE_NATIVE_TESSERACT')
    tessdata = os.environ.get('SMOKE_TESSDATA_DIR')
    report = {'python': sys.version, 'machine': platform.machine(), 'runnerArch': os.environ.get('RUNNER_ARCH'),
              'runnerName': os.environ.get('RUNNER_NAME'), 'commands': {}, 'fixtures': []}
    for name, executable in [('baseline', command), ('native', native)]:
        if executable:
            version = subprocess.run([executable, '--version'], capture_output=True, text=True, timeout=30)
            report['commands'][name] = {'path': executable, 'version': version.stdout + version.stderr}
    if tessdata:
        trained = Path(tessdata) / 'eng.traineddata'
        report['tessdata'] = {'path': tessdata, 'engSha256': hashlib.sha256(trained.read_bytes()).hexdigest()}
    save = lambda: (args.output / 'replay.json').write_text(json.dumps(report, indent=2), encoding='utf-8')
    specifications = [
        ('cold-absence', fixture(args.cold, '43-absence-check-window.png'), False),
        ('focused-absence', fixture(args.focused, '39-absence-check-window.png'), False),
        ('focused-presence', fixture(args.focused, '30-presence-check-window.png'), True),
    ]
    for index, (name, path, must_be_present) in enumerate(specifications):
        with Image.open(path) as source:
            image = source.copy()
        groups, regions = prepare_regions(image)
        entry = {'name': name, 'path': str(path), 'fileSha256': hashlib.sha256(path.read_bytes()).hexdigest(),
                 'pixelSha256': digest_image(image), 'size': list(image.size), 'regions': regions,
                 'results': [], 'screenshotEncoding': []}
        report['fixtures'].append(entry)
        # Rotate transport order to expose drift; no hidden retries or discarded outcomes.
        encodings = ['png6', 'png1', 'png0', 'bmp']
        encodings = encodings[index:] + encodings[:index]
        for encoding in encodings:
            with tempfile.TemporaryDirectory(prefix='ocr-snapshot-') as directory:
                started = time.perf_counter()
                for copy in range(2):
                    save_image(image, Path(directory) / f'image-{copy}', encoding)
                entry['screenshotEncoding'].append({'encoding': encoding, 'twoImagesSeconds': time.perf_counter() - started})
            result = replay(groups, command=command, tessdata=tessdata, encoding=encoding,
                            timeout=args.timeout, expected='Rendered in a Portal', must_be_present=must_be_present)
            result['engine'] = 'baseline'
            entry['results'].append(result)
            save()
            print(json.dumps({'fixture': name, 'engine': 'baseline', 'encoding': encoding,
                              'status': result['status'], 'seconds': result['seconds']}), flush=True)
        if native:
            result = replay(groups, command=native, tessdata=tessdata, encoding='png6', timeout=args.timeout,
                            expected='Rendered in a Portal', must_be_present=must_be_present)
            result['engine'] = 'native'
            entry['results'].append(result)
            save()
            print(json.dumps({'fixture': name, 'engine': 'native', 'encoding': 'png6',
                              'status': result['status'], 'seconds': result['seconds']}), flush=True)
        baseline = next(result for result in entry['results'] if result['engine'] == 'baseline' and result['encoding'] == 'png6')
        for result in entry['results']:
            result['sameNormalizedPagesAsPng6'] = (result.get('normalizedPages') == baseline.get('normalizedPages')) if result['complete'] and baseline['complete'] else None
        save()
    failures = [result for entry in report['fixtures'] for result in entry['results'] if result['status'] != 'passed']
    report['complete'] = not failures
    save()
    return bool(failures)


if __name__ == '__main__':
    sys.exit(main())
