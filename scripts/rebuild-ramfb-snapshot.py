#!/usr/bin/env python3
"""Build a local QEMU candidate for persistent VM checkpoints."""

import argparse
import json
import os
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


def build_hvf_memory(run, link, source, quiesce, out):
    pins = json.loads((REPO / 'memory/qemu/hvf-memory-checkpoint.json').read_text())
    patch = REPO / 'memory/qemu/hvf-memory-checkpoint.patch'
    staged = out / 'hvf-memory'
    originals = {}
    for path, expected in pins['sources'].items():
        original = quiesce / 'source' / path
        if not original.is_file():
            original = source / path
        if digest(original) != expected:
            raise ValueError(f'Different memory quiesce source: {original}')
        target = staged / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(original, target)
        originals[path] = original
    run(['patch', '--batch', '--forward', '-p1', '-i', patch], cwd=staged)

    commands = {}
    for path in quiesce.glob('compile-*.command.json'):
        args = json.loads(path.read_text())
        original = Path(args[args.index('-c') + 1])
        commands[original] = {
            'command': shlex.join(args), 'file': str(original),
            'output': args[args.index('-o') + 1],
        }
    options = ['-iquote', str(staged / 'include'), '-iquote', str(staged / 'hw/virtio')]
    for name in ('hw/virtio/virtio-balloon.c', 'hw/virtio/virtio-mem.c'):
        compile_object(run, commands, link, originals[name], staged / name, options)
    return {**pins, 'patchSHA': digest(patch)}


def build_neptune(run, commands, link, source, installed, runtime, out, args):
    pins = json.loads((REPO / 'memory/qemu/neptune-checkpoint.json').read_text())
    renderer = args.neptune_renderer.resolve(strict=True)
    renderer_pins = json.loads((REPO / 'graphics/renderer/restore-drained-ring.json').read_text())
    receipt = json.loads((renderer / 'receipt.json').read_text())
    patches = ('restore-drained-ring.patch', 'restore-d3d11-texture.patch',
               'capture-neptune-rings.patch', 'checkpoint-d3d11-targets.patch',
               'checkpoint-d3d11-draw.patch', 'checkpoint-d3d11-shared.patch',
               'checkpoint-d3d11-aliases.patch', 'checkpoint-d3d11-diagnostics.patch',
               'checkpoint-d3d11-samplers.patch', 'checkpoint-d3d11-fixed-state.patch',
               'checkpoint-d3d11-interfaces.patch', 'checkpoint-d3d11-buffers.patch',
               'checkpoint-d3d11-shader-views.patch', 'checkpoint-d3d11-input-layout.patch',
               'checkpoint-d3d11-view-diagnostics.patch', 'checkpoint-d3d11-buffer-views.patch',
               'checkpoint-d3d11-fences.patch', 'checkpoint-d3d11-alpha-textures.patch',
               'checkpoint-d3d11-texture-usage.patch', 'checkpoint-d3d11-tessellation.patch')
    expected_patches = {name: digest(REPO / 'graphics/renderer' / name) for name in patches}
    if (receipt['d3d11_state_version'] != pins['rendererGraphVersion'] or
            receipt['verified_draw_fixture'] != renderer_pins['shader_fixture'] or
            receipt['patches'] != expected_patches):
        raise ValueError('The renderer receipt lacks the qualified Neptune draw checkpoint')
    header_dir = renderer / 'source/src'
    generated = args.virgl_generated_include.resolve(strict=True)
    if (digest(header_dir / 'virglrenderer.h') != pins['rendererHeader'] or
            digest(header_dir / 'virgl_protocol.h') != pins['virglProtocolHeader'] or
            digest(header_dir / 'virgl_hw.h') != pins['virglHardwareHeader'] or
            digest(generated / 'virgl-version.h') != pins['rendererVersionHeader']):
        raise ValueError('Neptune renderer headers differ from the qualified ABI')
    for member, key in [('lib/libvirglrenderer.1.dylib', 'library'),
                        ('bin/virgl_render_server', 'server')]:
        path = renderer / 'Native3D' / member
        if digest(path) != receipt[key] or digest(installed / member) != receipt['base'][member]:
            raise ValueError('The candidate and installed renderer do not match the receipt: ' + member)
        run(['codesign', '--verify', '--strict', path])
        target = runtime / member
        if target.is_symlink():
            target.unlink()
        target.symlink_to(path)

    reference_lib = str(installed / 'lib/libvirglrenderer.1.dylib')
    if link.count(reference_lib) != 1:
        raise ValueError('Unexpected VirGL library in the QEMU link receipt')
    link[link.index(reference_lib)] = str(runtime / 'lib/libvirglrenderer.1.dylib')
    patch = REPO / 'memory/qemu/neptune-checkpoint.patch'
    staged = out / 'neptune'
    for name, expected in pins['sources'].items():
        original = source / name
        if digest(original) != expected:
            raise ValueError('Different QEMU graphics source: ' + name)
        target = staged / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(original, target)
    scanout_patch = REPO / 'memory/qemu/neptune-shared-scanout.patch'
    aliases_patch = REPO / 'memory/qemu/neptune-shared-aliases.patch'
    granule_patch = REPO / 'memory/qemu/neptune-hvf-ipa-granule.patch'
    detached_patch = REPO / 'memory/qemu/neptune-detached-exports.patch'
    copy_patch = REPO / 'memory/qemu/neptune-virgl-copy-context.patch'
    trace_patch = REPO / 'memory/qemu/neptune-checkpoint-trace.patch'
    typed_copy_patch = REPO / 'memory/qemu/neptune-typed-copy-resources.patch'
    for delta in (patch, scanout_patch, aliases_patch, granule_patch, detached_patch, copy_patch,
                  trace_patch, typed_copy_patch):
        run(['patch', '--batch', '--forward', '-p1', '-i', delta], cwd=staged)
    options = ['-I' + str(d) for d in (header_dir, generated, args.epoxy_include.resolve(strict=True),
                                       args.egl_include.resolve(strict=True))]
    options += ['-iquote', str(staged / 'hw/display'), '-iquote', str(source / 'hw/display')]
    for name in pins['sources']:
        compile_object(run, commands, link, source / name, staged / name, options)
    return {**pins, 'patchSHA': digest(patch), 'scanoutPatchSHA': digest(scanout_patch),
            'aliasesPatchSHA': digest(aliases_patch), 'granulePatchSHA': digest(granule_patch),
            'detachedExportsPatchSHA': digest(detached_patch),
            'virglCopyContextPatchSHA': digest(copy_patch),
            'checkpointTracePatchSHA': digest(trace_patch),
            'typedCopyResourcePatchSHA': digest(typed_copy_patch),
            'rendererLibrary': receipt['library'],
            'rendererServer': receipt['server']}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('source', 'build', 'link-receipt', 'reference-app', 'output'):
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--epoxy-include', type=Path)
    parser.add_argument('--with-nvme', action='store_true',
                        help='Include the opt-in Perpendicular NVMe checkpoint backport')
    parser.add_argument('--memory-quiesce-build', type=Path,
                        help='Include HVF checkpoints using the retained memory quiesce build')
    parser.add_argument('--neptune-renderer', type=Path,
                        help='Use a qualified rebuild-neptune-ring.py output')
    parser.add_argument('--virgl-generated-include', type=Path)
    parser.add_argument('--egl-include', type=Path)
    args = parser.parse_args()
    if args.neptune_renderer and not all((args.epoxy_include, args.egl_include,
                                         args.virgl_generated_include)):
        parser.error('--neptune-renderer requires --epoxy-include, --egl-include and '
                     '--virgl-generated-include')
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
    runtime_lib = runtime / 'lib'
    if args.neptune_renderer:
        runtime_lib.mkdir()
        for path in (native / 'lib').iterdir():
            (runtime_lib / path.name).symlink_to(path)
    else:
        runtime_lib.symlink_to(native / 'lib', target_is_directory=True)
    (fixture / 'Frameworks').symlink_to(reference / 'Frameworks', target_is_directory=True)

    def run(command, cwd=build, env=None):
        with (out / 'build.log').open('ab') as log:
            log.write((shlex.join(map(str, command)) + '\n').encode())
            log.flush()
            result = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=log)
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
    hvf_memory = None
    if args.memory_quiesce_build:
        hvf_memory = build_hvf_memory(
            run, link, source, args.memory_quiesce_build.resolve(strict=True), out)
    neptune = None
    if args.neptune_renderer:
        neptune = build_neptune(run, commands, link, source, native, runtime, out, args)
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
    if hvf_memory:
        symbols = set(run(['nm', '-j', candidate]).splitlines())
        required = {'_vmstate_perp_balloon_pages', '_perp_virtio_mem_validate_checkpoint'}
        if not required <= symbols:
            raise ValueError('Candidate is missing HVF checkpoint state handlers')
        result['hvfMemory'] = hvf_memory
    if neptune:
        gl_state = out / 'neptune-vmstate.json'
        run([candidate, '-L', reference / 'Resources/QEMU/share/qemu',
             '-machine', 'virt', '-display', 'none', '-dump-vmstate', gl_state],
            env={**os.environ, neptune['environment']: '1'})
        gl_schema = json.loads(gl_state.read_text())['virtio-gpu-gl-device']['Description']
        if (gl_schema['name'] != neptune['stateName'] or
                gl_schema['version_id'] != neptune['stateVersion']):
            raise ValueError('Candidate does not contain the expected Neptune checkpoint state')
        result['neptune'] = neptune
    (out / 'receipt.json').write_text(json.dumps(result, indent=2) + '\n')
    print(candidate)


if __name__ == '__main__':
    main()
