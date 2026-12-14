#!/usr/bin/env python3
"""Verify or package the paired QEMU and renderer checkpoint build."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
QEMU = 'bin/qemu-system-aarch64'
WORKER = 'bin/virgl_render_server'
RENDERER = 'lib/libvirglrenderer.1.dylib'
MEMBERS = (QEMU, WORKER, RENDERER)
RECEIPT = 'neptune-checkpoint-runtime.json'
QEMU_PATCHES = {
    'patchSHA': 'neptune-checkpoint.patch',
    'scanoutPatchSHA': 'neptune-shared-scanout.patch',
    'aliasesPatchSHA': 'neptune-shared-aliases.patch',
    'granulePatchSHA': 'neptune-hvf-ipa-granule.patch',
    'detachedExportsPatchSHA': 'neptune-detached-exports.patch',
    'virglCopyContextPatchSHA': 'neptune-virgl-copy-context.patch',
    'checkpointTracePatchSHA': 'neptune-checkpoint-trace.patch',
    'typedCopyResourcePatchSHA': 'neptune-typed-copy-resources.patch',
    'scanoutExportPatchSHA': 'neptune-checkpoint-scanout-export.patch',
    'limitsPatchSHA': 'neptune-checkpoint-limits.patch',
}


def digest(path):
    with path.open('rb') as file:
        result = hashlib.sha256()
        for data in iter(lambda: file.read(1024 * 1024), b''):
            result.update(data)
    return result.hexdigest()


def load(path):
    return json.loads(path.read_text())


def requirements():
    qemu = load(ROOT / 'memory/qemu/neptune-checkpoint.json')
    renderer = load(ROOT / 'graphics/renderer/restore-drained-ring.json')
    patches = {key: digest(ROOT / 'memory/qemu' / name) for key, name in QEMU_PATCHES.items()}
    renderer_patches = {name: digest(ROOT / 'graphics/renderer' / name) for name in renderer['patches']}
    return qemu, renderer, patches, renderer_patches


def verify(native, manifest):
    if 'neptune_checkpoint' not in manifest:
        if (native / RECEIPT).exists():
            raise ValueError('The checkpoint receipt has no matching runtime capability')
        return False
    qemu, renderer, patches, renderer_patches = requirements()
    receipt = load(native / RECEIPT)
    capability = {
        'qemu_state_version': qemu['stateVersion'], 'renderer_graph_version': qemu['rendererGraphVersion'],
    }
    if (manifest['neptune_checkpoint'] != capability or receipt['schema'] != 1
            or receipt['capability'] != capability or receipt['qemuPatches'] != patches
            or receipt['rendererPatches'] != renderer_patches
            or receipt['shaderFixture'] != renderer['shader_fixture']):
        raise ValueError('The packaged checkpoint runtime differs from the shared patch recipe')
    for member in MEMBERS:
        file = native / member
        if (not file.resolve().is_relative_to(native.resolve()) or
                digest(file) != receipt['files'][member] or receipt['files'][member] != manifest['files'][member]):
            raise ValueError('The packaged checkpoint binary differs: ' + member)
    if not (b'virtio-gpu/neptune\0' in (native / QEMU).read_bytes() and
            b'virgl_renderer_neptune_checkpoint_d3d11_targets\0' in (native / RENDERER).read_bytes()):
        raise ValueError('The runtime lacks the QEMU or renderer checkpoint entry point')
    return True


def package(native, manifest, combined, renderer):
    linked = load(combined / 'receipt.json')
    built = load(renderer / 'receipt.json')
    neptune = linked['neptune']
    if ('neptune_checkpoint' in manifest or linked['baseQEMU'] != manifest['files'][QEMU] or
            any(built['base'][member] != manifest['files'][member] for member in (WORKER, RENDERER))):
        raise ValueError('Package against the exact untouched base runtime used by the build')
    if not linked.get('nvme') or not linked.get('hvfMemory'):
        raise ValueError('The QEMU build must include NVMe and dynamic RAM checkpoint support')
    if neptune['rendererLibrary'] != built['library'] or neptune['rendererServer'] != built['server']:
        raise ValueError('The QEMU build used a different renderer')

    qemu, _, qemu_patches, _ = requirements()
    files = {QEMU: linked['qemu'], WORKER: built['server'], RENDERER: built['library']}
    capability = {
        'qemu_state_version': neptune['stateVersion'], 'renderer_graph_version': built['d3d11_state_version'],
    }
    if (neptune['rendererGraphVersion'] != built['d3d11_state_version'] or
            any(neptune[key] != qemu[key] for key in ('rendererHeader', 'virglProtocolHeader', 'virglHardwareHeader'))):
        raise ValueError('The candidate QEMU and renderer protocol differ')
    package_manifest = {**manifest, 'files': {**manifest['files'], **files},
                        'neptune_checkpoint': capability}
    receipt = {
        'schema': 1, 'capability': capability, 'files': files,
        'qemuPatches': {key: neptune[key] for key in qemu_patches},
        'rendererPatches': built['patches'], 'shaderFixture': built['verified_draw_fixture'],
    }
    with tempfile.TemporaryDirectory(prefix='.checkpoint-', dir=native.parent) as temp:
        stage = Path(temp)
        for member in MEMBERS:
            source = (combined / 'Contents/Resources/Native3D' if member == QEMU
                      else renderer / 'Native3D') / member
            subprocess.run(['codesign', '--verify', '--strict', str(source)], check=True)
            target = stage / member
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target)
        (stage / RECEIPT).write_text(json.dumps(receipt, indent=2) + '\n')
        (stage / 'runtime.json').write_text(json.dumps(package_manifest, indent=2) + '\n')
        verify(stage, package_manifest)
        for member in (*MEMBERS, RECEIPT, 'runtime.json'):
            (stage / member).replace(native / member)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--combined', type=Path, help='rebuild-ramfb-snapshot.py output')
    parser.add_argument('--renderer', type=Path, help='rebuild-neptune-ring.py output')
    args = parser.parse_args()
    if bool(args.combined) != bool(args.renderer):
        parser.error('Packaging requires the QEMU and renderer build receipts')
    app = args.app.resolve(strict=True)
    native = app / 'Contents/Resources/Native3D'
    manifest = load(native / 'runtime.json')
    if args.combined:
        if app.parent == Path('/Applications') or 'Runtimes' in app.parts:
            parser.error('Package into a staged application before signing and installation')
        package(native, manifest, args.combined.resolve(strict=True), args.renderer.resolve(strict=True))
        manifest = load(native / 'runtime.json')
    if verify(native, manifest):
        print('Neptune checkpoint: QEMU, renderer, patches and shader fixture verified')


if __name__ == '__main__':
    main()
