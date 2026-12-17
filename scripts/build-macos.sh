#!/bin/zsh
set -eu
cd "${0:A:h:h}"
python3 scripts/sign-macos.py --check
app="$PWD/.build/Perpendicular.app"
runtime_app="${PERPENDICULAR_RUNTIME_APP:-/Applications/Perpendicular.app}"
guest="$PWD/guest/target/aarch64-pc-windows-msvc/release/perpendicular-guest.exe"
[[ -f "$guest" ]] || { print -u2 'Build the ARM64 guest first with scripts/build-guest.sh'; exit 1; }
python3 scripts/check-desktop-guest.py "$guest"
zsh scripts/build-guest.sh --bin perpendicular-shared-folders
if [[ "${SKIP_RUNTIME:-0}" != 1 ]]; then
    # Detect a stale payload on another Mac before compiling the frontend.
    python3 scripts/check-cpu-idle-runtime.py --app "$runtime_app"
    python3 scripts/check-memory-runtime.py --app "$runtime_app"
    python3 scripts/check-opengl-payload.py --app "$runtime_app"
    python3 scripts/check-x86-payload.py --app "$runtime_app"
    python3 scripts/check-video-payload.py --app "$runtime_app"
    python3 scripts/neptune-checkpoint-runtime.py --app "$runtime_app"
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Guest"
cp macos/Resources/refresh-hidden-start.ps1 "$app/Contents/Resources/"
cp macos/Info.plist "$app/Contents/Info.plist"
for language in en it; do
    catalog="macos/Resources/$language.lproj"
    destination="$app/Contents/Resources/$language.lproj"
    plutil -lint "$catalog/Localizable.strings" "$catalog/InfoPlist.strings"
    mkdir -p "$destination"
    cp "$catalog/"*.strings "$destination/"
done
# Retain this computer's explicit VM selection when reusing its installed app.
# Only the path is copied; machine settings, disks and credentials stay private.
python3 - "$app/Contents/Info.plist" "$runtime_app/Contents/Info.plist" <<'PY'
import os
from pathlib import Path
import plistlib
import sys
target, reference = map(Path, sys.argv[1:])
directory = os.environ.get('PERPENDICULAR_MACHINE_DIRECTORY')
if directory is None and reference.is_file():
    directory = plistlib.loads(reference.read_bytes()).get('PerpendicularMachineDirectory')
if directory is not None:
    if not isinstance(directory, str) or not Path(directory).is_absolute():
        raise ValueError('The selected Windows machine directory must be an absolute path')
    info = plistlib.loads(target.read_bytes())
    info['PerpendicularMachineDirectory'] = directory
    target.write_bytes(plistlib.dumps(info, sort_keys=False))
PY
xcrun clang -O2 -target arm64-apple-macosx14.0 -c macos/NativeTransport/ndt.c -o .build/native-transport.o
xcrun swiftc -swift-version 6 -O -parse-as-library -target arm64-apple-macosx14.0 \
    -import-objc-header macos/NativeTransport/bridge.h .build/native-transport.o \
    macos/RuntimeStore.swift macos/PipelineTrace.swift macos/NativeGraphics.swift macos/NativeDisplay.swift macos/DesktopConnection.swift macos/DesktopWindow.swift \
    macos/VirtualMachine.swift macos/SharedFolders.swift macos/SambaServer.swift macos/SharedFolderIntegration.swift macos/MachineControl.swift macos/MachineCheckpoint.swift macos/MachineSettings.swift macos/MachineSettingsPanel.swift macos/NetworkSettings.swift macos/NetworkSettingsPanel.swift macos/MemoryUnplugProgress.swift macos/MemoryReleaseBudget.swift macos/MemoryControl.swift macos/GuestBridge.swift macos/MacLocalControl.swift macos/HostDisplay.swift \
    macos/CPUControl.swift macos/WindowRenderer.swift macos/Localization.swift macos/LauncherStatus.swift macos/Launcher.swift macos/QuitSheet.swift macos/App.swift \
    -o "$app/Contents/MacOS/Perpendicular"
cp "$guest" guest/install.ps1 guest/install.cmd "$app/Contents/Resources/Guest/"
cp guest/apply-shared-folders.ps1 guest/configure-shared-folders.ps1 guest/connect-shared-folders.ps1 guest/retire-shared-files.ps1 guest/configure-smb-cache.ps1 guest/install-shared-folders.ps1 "$app/Contents/Resources/Guest/"
zsh scripts/package-app-icon.sh "$app"
if [[ "${SKIP_RUNTIME:-0}" != 1 ]]; then
    python3 scripts/copy-main-runtime.py --from-app "$runtime_app" --to-app "$app"
fi
if [[ "${SKIP_RUNTIME:-0}" == 1 && -d .build/Native3D ]]; then
    # RuntimeStore preserves the running VM's immutable copy. Always refresh
    # the next build; an existing bundle must not silently keep an old renderer.
    rm -rf "$app/Contents/Resources/Native3D"
    cp -R .build/Native3D "$app/Contents/Resources/Native3D"
fi
python3 scripts/check-cpu-idle-runtime.py --app "$app"
python3 scripts/check-memory-runtime.py --app "$app"
python3 scripts/check-opengl-payload.py --app "$app"
python3 scripts/check-x86-payload.py --app "$app"
python3 scripts/check-video-payload.py --app "$app"
python3 scripts/neptune-checkpoint-runtime.py --app "$app"
python3 scripts/prepare-build-dependencies.py --app "$app"
rm -rf "$app/Contents/Resources/Display2D"
python3 scripts/package-network-runtime.py --app "$app"
python3 scripts/sign-macos.py --app "$app"
"$app/Contents/Resources/QEMU/bin/qemu-system-aarch64" --version | head -1
"$app/Contents/Resources/QEMU/bin/swtpm" --version | head -1
print "$app"
