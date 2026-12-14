#!/usr/bin/env python3
"""Build a QEMU checkpoint candidate with a software display for local testing."""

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


def compile_object(run, commands, link, original, patched, options):
    entry = commands.get(original)
    if entry is None:
        raise ValueError(f'{original} was not compiled in the reference build')
    old_object = entry['output']
    if link.count(old_object) != 1:
        raise ValueError(f'Unexpected build graph for {original}')

    command = shlex.split(entry['command'])
    command[command.index(entry['file'])] = str(patched)
    command[1:1] = options
    obj = patched.with_suffix('.o')
    command[command.index('-o') + 1] = str(obj)
    command[command.index('-MF') + 1] = str(obj.with_suffix('.d'))
    run(command)
    link[link.index(old_object)] = str(obj)
    return obj


def build_nvme(run, commands, link, source, build, out):
    pins = json.loads((REPO / 'memory/qemu/nvme-checkpoint.json').read_text())
    patch = REPO / 'memory/qemu/nvme-checkpoint.patch'
    staged = out / 'nvme'
    for path, expected in pins['sources'].items():
        original = source / path
        if digest(original) != expected:
            raise ValueError(f'Different NVMe source: {original}')
        target = staged / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(original, target)
    run(['patch', '--batch', '--forward', '-p1', '-i', patch], cwd=staged)

    trace = Path('trace/trace-hw_nvme.c')
    trace_source = build / trace
    trace_entry = commands.get(trace_source)
    archive = 'libqemuutil.a'
    if trace_entry is None or trace_entry['output'] in link or link.count(archive) != 1:
        raise ValueError('Unexpected NVMe trace build graph')
    (staged / trace.parent).mkdir()
    for fmt in ('h', 'c'):
        run([build / 'pyvenv/bin/python3', source / 'scripts/tracetool.py',
             '--backend=log', '--group=hw_nvme', '--format=' + fmt,
             staged / 'hw/nvme/trace-events', staged / trace.with_suffix('.' + fmt)])

    options = ['-iquote', str(staged / 'include'), '-iquote', str(staged)]
    for path in pins['sources']:
        relative = Path(path)
        if relative.suffix == '.c':
            compile_object(run, commands, link, source / relative, staged / relative, options)

    # The reference trace object is an archive member. Supply its replacement
    # first so the linker uses the generated event table from the patched source.
    archive_position = link.index(archive)
    trace_link = [trace_entry['output']]
    trace_object = compile_object(
        run, commands, trace_link, trace_source, staged / trace, options)
    link.insert(archive_position, str(trace_object))
    return {**pins, 'patchSHA': digest(patch)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('source', 'build', 'link-receipt', 'reference-app', 'output'):
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--epoxy-include', type=Path)
    parser.add_argument('--with-nvme', action='store_true',
                        help='Include the opt-in Perpendicular NVMe checkpoint backport')
    args = parser.parse_args()
    build = args.build.resolve(strict=True)
    source = args.source.resolve(strict=True)
    framebuffer = source / SOURCE_FILE
    reference = args.reference_app.resolve(strict=True) / 'Contents'
    native = reference / 'Resources/Native3D'
    qemu = native / 'bin/qemu-system-aarch64'
    out = args.output.resolve()
    if digest(framebuffer) != SOURCE_SHA:
        raise ValueError('Different virtio-ramfb source; qualify that runtime separately')
    manifest = json.loads((native / 'runtime.json').read_text())
    if any(digest(native / path) != expected for path, expected in manifest['files'].items()):
        raise ValueError('Reference runtime differs from its manifest')
    receipt = json.loads(args.link_receipt.read_text())
    if receipt['qemu'] != digest(qemu):
        raise ValueError('The link receipt belongs to another QEMU')
    commands = {(build / row['file']).resolve(): row for row in
                json.loads((build / 'compile_commands.json').read_text())}
    link = list(receipt['link'])

    out.mkdir(mode=0o700)
    fixture = out / 'Contents'
    runtime = fixture / 'Resources/Native3D'
    (runtime / 'bin').mkdir(parents=True)
    (runtime / 'lib').symlink_to(native / 'lib', target_is_directory=True)
    (fixture / 'Frameworks').symlink_to(reference / 'Frameworks', target_is_directory=True)

    def run(command, cwd=build):
        with (out / 'build.log').open('ab') as log:
            log.write((shlex.join(map(str, command)) + '\n').encode())
            log.flush()
            result = subprocess.run(command, cwd=cwd, stdout=subprocess.PIPE, stderr=log)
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
    patched = out / framebuffer.name
    shutil.copy2(framebuffer, patched)
    run(['patch', '--batch', '--forward', patched, patch])
    options = ['-I' + str(framebuffer.parent)]
    if args.epoxy_include:
        options.insert(0, '-I' + str(args.epoxy_include.resolve(strict=True)))
    compile_object(run, commands, link, framebuffer, patched, options)
    nvme = build_nvme(run, commands, link, source, build, out) if args.with_nvme else None
    candidate = runtime / 'bin/qemu-system-aarch64'
    relink(link, candidate)
    run(['codesign', '--verify', '--strict', candidate])

    state = out / 'vmstate.json'
    run([candidate, '-L', reference / 'Resources/QEMU/share/qemu',
         '-machine', 'virt', '-display', 'none', '-dump-vmstate', state])
    states = json.loads(state.read_text())
    description = states['virtio-ramfb']['Description']
    if not any(item['name'] == FRAMEBUFFER_STATE and item['version_id'] == 1
               for item in description.get('Subsections', [])):
        raise ValueError('Candidate does not contain framebuffer snapshot state version 1')

    result = {
        'baseQEMU': digest(qemu), 'qemu': digest(candidate),
        'sourceSHA': SOURCE_SHA, 'patchSHA': digest(patch),
        'framebufferState': FRAMEBUFFER_STATE, 'framebufferStateVersion': 1,
        'link': link,
    }
    if nvme:
        nvme_state = states['nvme']
        fields = {item['field'] for item in nvme_state['Description']['Fields']}
        if nvme_state['version_id'] != nvme['stateVersion'] or not {'sq', 'cq', 'namespace'} <= fields:
            raise ValueError('Candidate does not contain the expected NVMe queue and namespace state')
        properties = run([candidate, '-device', 'nvme,help'])
        if nvme['property'] + '=<bool>' not in properties:
            raise ValueError('Candidate does not expose opt-in NVMe checkpoint support')
        result['nvme'] = nvme
    (out / 'receipt.json').write_text(json.dumps(result, indent=2) + '\n')
    print(candidate)


if __name__ == '__main__':
    main()
