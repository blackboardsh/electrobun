"""Public desktop test format. Keep CI-only switches out of user plans."""
import json
from pathlib import Path
import sys
import tempfile

from desktop import inspect_app


def nonempty(value):
    return isinstance(value, str) and bool(value.strip())


def point(value):
    return (isinstance(value, list) and len(value) == 2 and
            all(type(n) in (int, float) and 0 <= n < 1 for n in value))


def desktop_plan(spec, launcher, output):
    if not isinstance(spec, dict) or spec.keys() - {'title', 'readyText', 'actions'}:
        raise ValueError('Expected {title, readyText?, actions}')
    if not nonempty(spec.get('title')) or ('readyText' in spec and not nonempty(spec['readyText'])):
        raise ValueError('title and readyText must be non-empty strings')
    actions = spec.get('actions')
    if not isinstance(actions, list) or not actions:
        raise ValueError('Expected at least one desktop action')
    validators = {'click': nonempty, 'doubleClick': nonempty, 'clickAt': point,
                  'key': nonempty, 'move': point, 'expectText': nonempty,
                  'absentText': nonempty, 'expectOutput': nonempty,
                  'expectChange': lambda value: value is True}
    for index, action in enumerate(actions):
        if not isinstance(action, dict) or not action or action.keys() - validators.keys():
            raise ValueError(f'Invalid desktop action at index {index}')
        inputs = action.keys() & {'click', 'doubleClick', 'clickAt', 'key', 'move'}
        if len(inputs) > 1:
            raise ValueError(f'Use one input per action at index {index}')
        for key, value in action.items():
            if not validators[key](value):
                raise ValueError(f'Invalid {key} at index {index}')
    return dict(spec, name=spec['title'], output=str(output), cwd=str(launcher.parent),
                command=[str(launcher)], ownedWindow=True, startupTimeout=60,
                env={'ELECTROBUN_CONSOLE': '1'})


def main(spec_path, launcher):
    spec = json.loads(Path(spec_path).read_text(encoding='utf-8'))
    root = Path.cwd() / '.hutch' / 'test-results'
    root.mkdir(parents=True, exist_ok=True)
    output = tempfile.mkdtemp(dir=root)
    print(f'Desktop test artifacts in {output}', flush=True)
    inspect_app(desktop_plan(spec, Path(launcher).absolute(), output))
    print(f'Passed {spec["title"]}')


if __name__ == '__main__':
    try:
        main(*sys.argv[1:])
    except (ValueError, AssertionError, RuntimeError) as error:
        raise SystemExit(f'Desktop test failed: {error}')
    except ModuleNotFoundError as error:
        raise SystemExit(f'{error}. Install desktop test dependencies with '
                         f'"{sys.executable}" -m pip install -r "{Path(__file__).with_name("requirements.txt")}"')
