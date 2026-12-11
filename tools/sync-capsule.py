from argparse import ArgumentParser
from pathlib import Path
import sys

SOURCE = Path(__file__).resolve().parents[1]
FILES = (
    'core/backup/CapsuleBackupCodec.ets',
    'core/backup/CapsuleBackupService.ets',
    'ui/hub/CapsuleBackupPanel.ets',
    'ui/advanced/ChainedProxyCard.ets',
)
TARGETS = {'ArkWeb-Muse': 'com.muse.arkweb', 'ArkWeb-Gemini': 'com.arkweb.gemini'}
MODULE = Path('entry/src/main/ets')


def bytes_without_platform_newlines(path):
    return path.read_bytes().replace(b'\r\n', b'\n')


def main():
    parser = ArgumentParser(description='Sync the shared ArkWeb capsule components.')
    parser.add_argument('--workspace', type=Path, default=SOURCE.parent)
    parser.add_argument('--check', action='store_true', help='Report differences without writing.')
    args = parser.parse_args()
    had_difference = False
    for app, bundle in TARGETS.items():
        project = args.workspace / app
        manifest = project / 'AppScope/app.json5'
        if not manifest.is_file() or bundle not in manifest.read_text(encoding='utf-8'):
            parser.error('project or bundle missing: ' + str(project))
        for relative in FILES:
            origin = SOURCE / MODULE / relative
            target = project / MODULE / relative
            content = bytes_without_platform_newlines(origin)
            if target.is_file() and bytes_without_platform_newlines(target) == content:
                continue
            had_difference = True
            print(app + ': ' + relative)
            if not args.check:
                newline = b'\r\n' if target.is_file() and b'\r\n' in target.read_bytes() else b'\n'
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(content.replace(b'\n', newline))
    return int(args.check and had_difference)


if __name__ == '__main__':
    sys.exit(main())
