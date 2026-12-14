#!/usr/bin/env python3
"""Build a standalone non-GL virtio-ramfb snapshot candidate for local testing."""

import argparse
import json
from pathlib import Path
import shlex
import shutil
import subprocess

from qemu_macho import digest, sections

REPO = Path(__file__).resolve().parent.parent
SOURCE_FILE = 'hw/display/virtio-ramfb.c'
SOURCE_SHA = '3310d1ef9a0e59c108b5aa914d3f82b1eea82e48c516de29b4955e261f98e578'
FRAMEBUFFER_STATE = 'virtio-ramfb/framebuffer'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('source', 'build', 'link-receipt', 'reference-app', 'output'):
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--epoxy-include', type=Path)
    args = parser.parse_args()
    build = args.build.resolve(strict=True)
    source = args.source.resolve(strict=True) / SOURCE_FILE
    reference = args.reference_app.resolve(strict=True) / 'Contents'
    native = reference / 'Resources/Native3D'
    qemu = native / 'bin/qemu-system-aarch64'
    out = args.output.resolve()
    if digest(source) != SOURCE_SHA:
        raise ValueError('Different virtio-ramfb source; qualify that runtime separately')
    manifest = json.loads((native / 'runtime.json').read_text())
    if any(digest(native / path) != expected for path, expected in manifest['files'].items()):
        raise ValueError('Reference runtime differs from its manifest')
    receipt = json.loads(args.link_receipt.read_text())
    if receipt['qemu'] != digest(qemu):
        raise ValueError('The link receipt belongs to another QEMU')
    commands = json.loads((build / 'compile_commands.json').read_text())
    compile_entry = next((row for row in commands if (build / row['file']).resolve() == source), None)
    if compile_entry is None:
        raise ValueError('virtio-ramfb was not compiled in the reference build')
    old_object = compile_entry['output']
    link = receipt['link']
    if link.count(old_object) != 1:
        raise ValueError('Unexpected virtio-ramfb build graph in the link receipt')

    out.mkdir(mode=0o700)
    fixture = out / 'Contents'
    runtime = fixture / 'Resources/Native3D'
    (runtime / 'bin').mkdir(parents=True)
    (runtime / 'lib').symlink_to(native / 'lib', target_is_directory=True)
    (fixture / 'Frameworks').symlink_to(reference / 'Frameworks', target_is_directory=True)

    def run(command):
        with (out / 'build.log').open('ab') as log:
            result = subprocess.run(command, cwd=build, stdout=subprocess.PIPE, stderr=log)
            if result.returncode:
                log.write(result.stdout)
        if result.returncode:
            raise RuntimeError(f'{command[0]} failed. See {out / "build.log"}')
        return result.stdout.decode()

    def relink(command, target):
        command = list(command)
        command[command.index('-o') + 1] = target
        run(command)
        for line in run(['otool', '-L', target]).splitlines()[1:]:
            dependency = line.strip().split(' (', 1)[0]
            if dependency.startswith(('/System/', '/usr/lib/', '@executable_path/')):
                continue
            name = Path(dependency).name
            if (runtime / 'lib' / name).is_file():
                replacement = '@loader_path/../lib/' + name
            elif (fixture / 'Frameworks/Runtime/lib' / name).is_file():
                replacement = '@loader_path/../../../Frameworks/Runtime/lib/' + name
            else:
                raise ValueError('Unpackaged dependency: ' + dependency)
            run(['install_name_tool', '-change', dependency, replacement, target])
        run(['codesign', '--force', '--sign', '-', '--entitlements',
             REPO / 'macos/Hypervisor.entitlements', target])

    baseline = out / 'baseline'
    relink(link, baseline)
    if sections(baseline) != sections(qemu):
        raise ValueError('Baseline code and data differ from the installed QEMU')

    patch = REPO / 'memory/qemu/virtio-ramfb-snapshot.patch'
    patched = out / source.name
    shutil.copy2(source, patched)
    run(['patch', '--batch', '--forward', patched, patch])
    command = shlex.split(compile_entry['command'])
    command[command.index(compile_entry['file'])] = str(patched)
    command.insert(1, '-I' + str(source.parent))
    if args.epoxy_include:
        command.insert(1, '-I' + str(args.epoxy_include.resolve(strict=True)))
    obj = out / 'virtio-ramfb.o'
    command[command.index('-o') + 1] = str(obj)
    command[command.index('-MF') + 1] = str(out / 'virtio-ramfb.d')
    run(command)
    link = list(link)
    link[link.index(old_object)] = str(obj)
    candidate = runtime / 'bin/qemu-system-aarch64'
    relink(link, candidate)
    run(['codesign', '--verify', '--strict', candidate])

    state = out / 'vmstate.json'
    run([candidate, '-L', reference / 'Resources/QEMU/share/qemu',
         '-machine', 'virt', '-display', 'none', '-dump-vmstate', state])
    description = json.loads(state.read_text())['virtio-ramfb']['Description']
    if not any(item['name'] == FRAMEBUFFER_STATE and item['version_id'] == 1
               for item in description.get('Subsections', [])):
        raise ValueError('Candidate does not contain framebuffer snapshot state version 1')

    (out / 'receipt.json').write_text(json.dumps({
        'baseQEMU': digest(qemu), 'qemu': digest(candidate),
        'sourceSHA': SOURCE_SHA, 'patchSHA': digest(patch),
        'framebufferState': FRAMEBUFFER_STATE, 'framebufferStateVersion': 1,
        'link': link,
    }, indent=2) + '\n')
    print(candidate)


if __name__ == '__main__':
    main()
