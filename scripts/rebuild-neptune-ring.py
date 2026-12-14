#!/usr/bin/env python3
"""Build and exercise Neptune ring and DXMT target checkpointing in isolation."""

import argparse
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess

from qemu_macho import digest, sections

REPO = Path(__file__).resolve().parent.parent
RENDERER = REPO / 'graphics/renderer'
LIBRARY = 'src/libvirglrenderer.1.dylib'
SERVER = 'server/virgl_render_server'
ARCHIVE = 'src/libvirgl.a'
CHECKPOINT_SYMBOLS = {
    '_virgl_renderer_neptune_restore_drained_ring',
    '_virgl_renderer_neptune_checkpoint_rings',
    '_virgl_renderer_neptune_transfer_texture',
    '_virgl_renderer_neptune_checkpoint_d3d11_targets',
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('source', 'build', 'ninja', 'reference-app', 'dxmt-include',
                   'epoxy-include', 'output'):
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--shader-directory', type=Path,
                        help='Directory with the compiled checkpoint-draw.hlsl fixture')
    args = parser.parse_args()
    source = args.source.resolve(strict=True)
    build = args.build.resolve(strict=True)
    ninja = args.ninja.resolve(strict=True)
    native = args.reference_app.resolve(strict=True) / 'Contents/Resources/Native3D'
    dxmt = args.dxmt_include.resolve(strict=True)
    epoxy = args.epoxy_include.resolve(strict=True)
    out = args.output.resolve()
    if REPO in out.parents:
        raise ValueError('Keep candidate artifacts outside the repository')
    pins = json.loads((RENDERER / 'restore-drained-ring.json').read_text())
    shader_paths = []
    if args.shader_directory:
        for name in ('checkpoint-vs.dxbc', 'checkpoint-ps.dxbc', 'checkpoint-hs.dxbc',
                     'checkpoint-ds.dxbc'):
            path = args.shader_directory.resolve(strict=True) / name
            if digest(path) != pins['shader_fixture'][name]:
                raise ValueError('Different draw fixture bytecode: ' + name)
            shader_paths.append(path)
    for name, expected in pins['sources'].items():
        if digest(source / name) != expected:
            raise ValueError('Reference source differs: ' + name)
    if digest(dxmt / 'dxmt_native.h') != pins['dxmt_native_header']:
        raise ValueError('Reference DXMT header differs')
    runtime = json.loads((native / 'runtime.json').read_text())
    for name in ('bin/virgl_render_server', 'lib/libvirglrenderer.1.dylib',
                 'lib/libepoxy.0.dylib', 'lib/libMoltenVK.dylib', 'lib/libdxmt-native.dylib'):
        if digest(native / name) != runtime['files'][name]:
            raise ValueError('Reference runtime differs: ' + name)

    out.mkdir(mode=0o700)

    def run(command, cwd=build, env=None, timeout=None):
        command = list(map(str, command))
        with (out / 'build.log').open('ab') as log:
            log.write((shlex.join(command) + '\n').encode())
            result = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                                    stderr=log, timeout=timeout)
            log.write(result.stdout)
        if result.returncode:
            raise RuntimeError(f'{command[0]} failed. See {out / "build.log"}')
        return result.stdout.decode()

    link_recipes = {}
    for line in run([ninja, '-C', build, '-t', 'commands', LIBRARY, SERVER]).splitlines():
        command = shlex.split(line)
        if '-o' in command:
            target = command[command.index('-o') + 1]
            if target in (LIBRARY, SERVER):
                link_recipes[target] = command
    if set(link_recipes) != {LIBRARY, SERVER}:
        raise ValueError('Missing reference link recipes')

    def relink(target, output, replacements):
        command = [replacements.get(item, item) for item in link_recipes[target]]
        command[command.index('-o') + 1] = output
        run(command)

    for target, member in [(LIBRARY, 'lib/libvirglrenderer.1.dylib'),
                           (SERVER, 'bin/virgl_render_server')]:
        baseline = out / ('baseline-' + Path(target).name)
        relink(target, baseline, {})
        if sections(baseline) != sections(native / member):
            raise ValueError('Baseline code and data differ: ' + member)

    patches = [RENDERER / name for name in ('restore-drained-ring.patch',
                                             'restore-d3d11-texture.patch', 'capture-neptune-rings.patch',
                                             'checkpoint-d3d11-targets.patch', 'checkpoint-d3d11-draw.patch',
                                             'checkpoint-d3d11-shared.patch', 'checkpoint-d3d11-aliases.patch',
                                             'checkpoint-d3d11-diagnostics.patch', 'checkpoint-d3d11-samplers.patch',
                                             'checkpoint-d3d11-fixed-state.patch', 'checkpoint-d3d11-interfaces.patch',
                                             'checkpoint-d3d11-buffers.patch', 'checkpoint-d3d11-shader-views.patch',
                                             'checkpoint-d3d11-input-layout.patch',
                                             'checkpoint-d3d11-view-diagnostics.patch',
                                             'checkpoint-d3d11-buffer-views.patch', 'checkpoint-d3d11-fences.patch',
                                             'checkpoint-d3d11-alpha-textures.patch',
                                             'checkpoint-d3d11-texture-usage.patch',
                                             'checkpoint-d3d11-tessellation.patch')]
    tree = out / 'source'
    run(['/bin/cp', '-cR', source, tree])
    for patch in patches:
        run(['patch', '-p1', '--forward', '--batch', '-i', patch], cwd=tree)
    layout = tree / 'src/perp-sync/wire1-layout.h'
    text = layout.read_text()
    include = next(line for line in text.splitlines() if line.endswith('/dxmt_native.h>'))
    layout.write_text(text.replace(include, '#include <dxmt_native.h>'))

    def compile_object(entry, source_file, output):
        command = [arg.replace(str(source), str(tree)).replace('../source', str(tree))
                   for arg in shlex.split(entry['command'])]
        command[1:1] = ['-I' + str(epoxy), '-I' + str(dxmt)]
        command[command.index('-c') + 1] = source_file
        command[command.index('-o') + 1] = output
        command[command.index('-MF') + 1] = output.with_suffix('.d')
        run(command)

    units = {name for name in pins['sources'] if name.endswith('.c')}
    commands = json.loads((build / 'compile_commands.json').read_text())
    objects = {}
    probe_recipe = None
    for entry in commands:
        original = (build / entry['file']).resolve()
        if source not in original.parents:
            continue
        name = original.relative_to(source).as_posix()
        if name not in units:
            continue
        units.remove(name)
        obj = out / Path(entry['output']).name
        compile_object(entry, tree / name, obj)
        objects[entry['output']] = obj
        if name == 'src/neptune/npt_ring.c':
            probe_recipe = entry
    if units or probe_recipe is None:
        raise ValueError('Missing compile recipes: ' + ', '.join(sorted(units)))

    archive = out / 'libvirgl.a'
    shutil.copy2(build / ARCHIVE, archive)
    replacements = [obj for entry, obj in objects.items() if entry.startswith(ARCHIVE + '.p/')]
    members = run(['ar', '-t', archive]).splitlines()
    if any(members.count(obj.name) != 1 for obj in replacements):
        raise ValueError('Reference archive does not contain each replacement exactly once')
    run(['ar', '-r', archive, *replacements])
    objects[ARCHIVE] = archive

    candidate = out / 'Native3D'
    (candidate / 'lib').mkdir(parents=True)
    (candidate / 'bin').mkdir()
    lib = candidate / 'lib/libvirglrenderer.1.dylib'
    server = candidate / 'bin/virgl_render_server'
    relink(LIBRARY, lib, objects)
    objects[LIBRARY] = lib
    relink(SERVER, server, objects)
    for name in ('libepoxy.0.dylib', 'libMoltenVK.dylib'):
        (candidate / 'lib' / name).symlink_to(native / 'lib' / name)
    run(['install_name_tool', '-add_rpath', '@loader_path', lib])
    run(['install_name_tool', '-add_rpath', '@loader_path/../lib', server])
    for binary in (lib, server):
        run(['codesign', '--force', '--sign', '-', '--timestamp=none', binary])
        run(['codesign', '--verify', '--strict', binary])
    symbols = {line.split()[-1] for line in run(['nm', '-gU', lib]).splitlines() if line.split()}
    if not CHECKPOINT_SYMBOLS <= symbols:
        raise ValueError('Candidate does not expose the host-only Neptune checkpoint APIs')

    probe = out / 'check-restore-drained-ring'
    obj = out / 'check-restore-drained-ring.o'
    compile_object(probe_recipe, RENDERER / 'check-restore-drained-ring.c', obj)
    run(['cc', obj, lib, '-Wl,-rpath,' + str(candidate / 'lib'), '-o', probe])
    environment = {**os.environ, 'NPT_BACKEND': 'dxmt', 'RENDER_SERVER_EXEC_PATH': str(server),
                   'NPT_D3D11_LIBRARY_PATH': str(native / 'lib/libdxmt-native.dylib'),
                   'NPT_DXGI_LIBRARY_PATH': str(native / 'lib/libdxmt-native.dylib')}
    for prefix, filename in (('', 'ring.state'), ('graph-', 'd3d11.state')):
        for mode in ('save', 'restore'):
            print(run([probe, prefix + mode, out / filename], env=environment, timeout=30).strip())
    if shader_paths:
        draw_environment = {**environment, 'PERP_NEPTUNE_CHECKPOINT_D3D11': '1'}
        image = out / 'draw.state'
        print(run([probe, 'draw-save', image, *shader_paths], env=draw_environment, timeout=30).strip())
        print(run([probe, 'draw-restore', image], env=draw_environment, timeout=30).strip())
    (out / 'receipt.json').write_text(json.dumps({
        'base': {member: digest(native / member) for member in
                 ('lib/libvirglrenderer.1.dylib', 'bin/virgl_render_server')},
        'library': digest(lib), 'server': digest(server),
        'patches': {patch.name: digest(patch) for patch in patches},
        'ring_state_version': pins['ring_state_version'],
        'texture_state_version': pins['texture_state_version'],
        'd3d11_state_version': pins['d3d11_state_version'],
        'verified_draw_fixture': pins['shader_fixture'] if shader_paths else None,
    }, indent=2) + '\n')
    print(candidate)


if __name__ == '__main__':
    main()
