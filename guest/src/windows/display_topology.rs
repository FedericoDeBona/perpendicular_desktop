//! Display diagnostics and exact mode and DPI for the single desktop.
//! Reading does not start a graphics device. Applying verifies Windows' result.
use serde::Deserialize;
use serde_json::{Value, json};
use std::{thread, time::Duration};
use windows::Win32::{
    Devices::{Display::*, DeviceAndDriverInstallation::{CM_Get_Device_Interface_PropertyW, CR_SUCCESS},
        Properties::{DEVPKEY_Device_InstanceId, DEVPROP_TYPE_STRING, DEVPROPTYPE}},
    Foundation::{ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS},
};
use windows::core::PCWSTR;

struct Topology {
    paths: Vec<DISPLAYCONFIG_PATH_INFO>,
    modes: Vec<DISPLAYCONFIG_MODE_INFO>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Layout {
    device: String,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    primary: bool,
    #[serde(default)]
    dpi: Option<u32>,
}

impl Topology {
    fn read() -> Result<Self, String> {
        for _ in 0..3 {
            let (mut path_count, mut mode_count) = (0, 0);
            let code = unsafe {
                GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut path_count, &mut mode_count)
            };
            if code != ERROR_SUCCESS {
                return Err(format!("Display configuration size: {}", code.0));
            }
            if path_count == 0 || path_count > 16 || mode_count > 64 {
                return Err("Unsupported active display configuration size".into());
            }
            let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
            let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
            let code = unsafe {
                QueryDisplayConfig(
                    QDC_ONLY_ACTIVE_PATHS,
                    &mut path_count,
                    paths.as_mut_ptr(),
                    &mut mode_count,
                    modes.as_mut_ptr(),
                    None,
                )
            };
            if code == ERROR_INSUFFICIENT_BUFFER {
                continue;
            }
            if code != ERROR_SUCCESS {
                return Err(format!("Read display configuration: {}", code.0));
            }
            paths.truncate(path_count as usize);
            modes.truncate(mode_count as usize);
            return Ok(Self { paths, modes });
        }
        Err("Displays changed repeatedly while reading configuration".into())
    }

    fn source_name(path: &DISPLAYCONFIG_PATH_INFO) -> Result<String, String> {
        let mut name = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
        name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
        name.header.size = size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32;
        name.header.adapterId = path.sourceInfo.adapterId;
        name.header.id = path.sourceInfo.id;
        let code = unsafe { DisplayConfigGetDeviceInfo(&mut name.header) };
        if code != 0 {
            return Err(format!("Read display source name: {code}"));
        }
        let end = name
            .viewGdiDeviceName
            .iter()
            .position(|&x| x == 0)
            .unwrap_or(name.viewGdiDeviceName.len());
        Ok(String::from_utf16_lossy(&name.viewGdiDeviceName[..end]))
    }

    fn source_index(&self, path: &DISPLAYCONFIG_PATH_INFO) -> Result<usize, String> {
        let index = unsafe { path.sourceInfo.Anonymous.modeInfoIdx } as usize;
        let mode = self
            .modes
            .get(index)
            .ok_or("Display source mode is unavailable")?;
        if mode.infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE
            || mode.id != path.sourceInfo.id
            || mode.adapterId != path.sourceInfo.adapterId
        {
            return Err("Display path and source mode do not agree".into());
        }
        Ok(index)
    }

    fn describe(&self) -> Result<Value, String> {
        let mut paths = Vec::new();
        let adapters = super::drivers::adapters()?;
        for path in &self.paths {
            let mode = &self.modes[self.source_index(path)?];
            let source = unsafe { mode.Anonymous.sourceMode };
            let mut name = DISPLAYCONFIG_ADAPTER_NAME::default();
            name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
            name.header.size = size_of::<DISPLAYCONFIG_ADAPTER_NAME>() as u32;
            name.header.adapterId = path.sourceInfo.adapterId;
            let code = unsafe { DisplayConfigGetDeviceInfo(&mut name.header) };
            if code != 0 { return Err(format!("Read display adapter: {code}")); }
            let mut instance = [0u16;1024];
            let mut bytes = (instance.len()*2) as u32;
            let mut kind = DEVPROPTYPE::default();
            let code = unsafe { CM_Get_Device_Interface_PropertyW(PCWSTR(name.adapterDevicePath.as_ptr()),
                &DEVPKEY_Device_InstanceId, &mut kind, Some(instance.as_mut_ptr().cast()), &mut bytes, 0) };
            if code != CR_SUCCESS || kind != DEVPROP_TYPE_STRING || bytes > 2048 || bytes%2 != 0 {
                return Err("Cannot identify display adapter instance".into());
            }
            let instance = String::from_utf16_lossy(&instance[..instance.iter().position(|&c|c==0).unwrap_or(instance.len())]);
            let adapter = adapters.iter().find(|a| a["instance"].as_str().is_some_and(|v| v.eq_ignore_ascii_case(&instance)))
                .ok_or("Display adapter is not in the device inventory")?;
            paths.push(json!({"device":Self::source_name(path)?,"instance":instance,
                "pciAddress":adapter["pciAddress"],"service":adapter["service"],"problem":adapter["problem"],
                "adapterLuid":{"high":path.sourceInfo.adapterId.HighPart,"low":path.sourceInfo.adapterId.LowPart},
                "sourceId":path.sourceInfo.id,"targetId":path.targetInfo.id,
                "targetAvailable":path.targetInfo.targetAvailable.as_bool(),
                "refreshRate":{"numerator":path.targetInfo.refreshRate.Numerator,
                    "denominator":path.targetInfo.refreshRate.Denominator},
                "x":source.position.x,"y":source.position.y,
                "width":source.width,"height":source.height}));
        }
        Ok(json!({"paths":paths,"monitors":super::display::snapshot()}))
    }

    fn set_mode(&mut self, desktop: &Layout, apply: bool) -> Result<(), String> {
        if self.paths.len() != 1 || !desktop.primary || desktop.x != 0 || desktop.y != 0
            || desktop.device.contains('\0')
            || !(640..=4096).contains(&desktop.width) || !(480..=4096).contains(&desktop.height)
            || u64::from(desktop.width) * u64::from(desktop.height) > 8_388_608
        {
            return Err("Expected one primary desktop at the origin with a supported size".into());
        }
        if desktop.dpi.is_some_and(|dpi| ![96,120,144,168,192,216,240,288].contains(&dpi)) {
            return Err("Unsupported display DPI".into());
        }
        let index = self.source_index(&self.paths[0])?;
        let path = &mut self.paths[0];
        if !Self::source_name(path)?.eq_ignore_ascii_case(&desktop.device) {
            return Err("Requested desktop does not match the active display".into());
        }
        let source = unsafe { &mut self.modes[index].Anonymous.sourceMode };
        if source.width != desktop.width || source.height != desktop.height {
            source.width = desktop.width;
            source.height = desktop.height;
            // Windows must find the target timing for this exact source mode.
            path.targetInfo.Anonymous.modeInfoIdx = u32::MAX;
        }
        source.position.x = 0;
        source.position.y = 0;
        if apply { self.apply() } else { Ok(()) }
    }

    fn apply(&self) -> Result<(), String> {
        let common = SDC_USE_SUPPLIED_DISPLAY_CONFIG;
        let code = unsafe {
            SetDisplayConfig(Some(&self.paths), Some(&self.modes), common | SDC_VALIDATE)
        };
        if code != 0 {
            return Err(format!("Validate display configuration: {code}"));
        }
        let code = unsafe {
            SetDisplayConfig(
                Some(&self.paths),
                Some(&self.modes),
                common | SDC_APPLY | SDC_SAVE_TO_DATABASE,
            )
        };
        if code != 0 {
            return Err(format!("Apply display configuration: {code}"));
        }
        Ok(())
    }
}

// Windows Settings uses these two private packets for live per-monitor DPI.
// Bound the ABI/range and verify through the normal monitor API afterwards;
// an unsupported Windows build fails instead of changing registry defaults.
#[repr(C)]
#[derive(Default)]
struct DpiGet { header: DISPLAYCONFIG_DEVICE_INFO_HEADER, minimum: i32, current: i32, maximum: i32 }
#[repr(C)]
struct DpiSet { header: DISPLAYCONFIG_DEVICE_INFO_HEADER, relative: i32 }

fn set_dpi(path: &DISPLAYCONFIG_PATH_INFO, dpi: u32) -> Result<(), String> {
    let scales = [96u32,120,144,168,192,216,240,288,336,384,432,480];
    if size_of::<DpiGet>() != 32 || size_of::<DpiSet>() != 24 { return Err("Unsupported DPI packet ABI".into()); }
    let mut get = DpiGet::default();
    get.header = DISPLAYCONFIG_DEVICE_INFO_HEADER { r#type: DISPLAYCONFIG_DEVICE_INFO_TYPE(-3),
        size: 32, adapterId: path.sourceInfo.adapterId, id: path.sourceInfo.id };
    let code = unsafe { DisplayConfigGetDeviceInfo(&mut get.header) };
    if code != 0 { return Err(format!("Read live display scaling: {code}")); }
    let last = scales.len() as i32 - 1;
    if !(-last..=0).contains(&get.minimum) || !(0..=last + get.minimum).contains(&get.maximum) {
        return Err("Unsupported live DPI range".into());
    }
    let desired = scales.iter().position(|&s|s==dpi).ok_or("Unsupported DPI value")? as i32 + get.minimum;
    if desired < get.minimum || desired > get.maximum { return Err("Requested DPI is outside this monitor's range".into()); }
    // After a mode switch Windows can report a current scale outside the new
    // selectable range. Only the requested setting must be within that range.
    if desired == get.current { return Ok(()); }
    let set = DpiSet { header: DISPLAYCONFIG_DEVICE_INFO_HEADER {r#type:DISPLAYCONFIG_DEVICE_INFO_TYPE(-4),
        size:24,adapterId:path.sourceInfo.adapterId,id:path.sourceInfo.id},relative:desired };
    let code = unsafe { DisplayConfigSetDeviceInfo(&set.header) };
    if code != 0 { return Err(format!("Apply live display scaling: {code}")); }
    Ok(())
}

fn matches(description: &Value, desktop: &Layout, include_dpi: bool) -> bool {
    let Some(displays) = description["monitors"]["displays"].as_array() else { return false };
    let [display] = displays.as_slice() else { return false };
    display["device"].as_str().is_some_and(|name| name.eq_ignore_ascii_case(&desktop.device))
        && display["x"] == 0 && display["y"] == 0 && display["primary"] == true
        && display["width"] == desktop.width && display["height"] == desktop.height
        && (!include_dpi || desktop.dpi.is_none_or(|dpi| display["dpi"] == dpi))
}

pub fn snapshot() -> Result<Value, String> { Topology::read()?.describe() }

pub fn configure(value: &Value) -> Result<Value, String> {
    let [desktop]: [Layout; 1] = serde_json::from_value(value["layout"].clone())
        .map_err(|error| format!("Invalid desktop layout: {error}"))?;
    let mut topology = Topology::read()?;
    let already_matches = matches(&topology.describe()?, &desktop, false);
    topology.set_mode(&desktop, !already_matches)?;
    if let Some(dpi) = desktop.dpi {
        let current = Topology::read()?;
        let path = current.paths.iter()
            .find(|path| Topology::source_name(path).is_ok_and(|name| name.eq_ignore_ascii_case(&desktop.device)))
            .ok_or("Display disappeared during DPI update")?;
        set_dpi(path, dpi)?;
    }
    for _ in 0..15 {
        let description = snapshot()?;
        if matches(&description, &desktop, true) {
            return Ok(description);
        }
        thread::sleep(Duration::from_millis(100));
    }
    Err("Windows did not confirm desktop mode and DPI".into())
}

pub fn run(args: &[String]) -> Result<(), String> {
    if !args.is_empty() {
        return Err("Expected display-topology without arguments".into());
    }
    println!("{}", snapshot()?);
    Ok(())
}
