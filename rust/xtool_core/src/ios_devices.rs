use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::ptr;
use std::time::Duration;

use serde::Serialize;

use crate::{return_err, return_json};

#[derive(Serialize)]
struct IosDeviceInfo {
    udid: String,
    connection: String,
    name: String,
}

#[derive(Serialize)]
struct IosDevicesResp {
    ok: bool,
    devices: Vec<IosDeviceInfo>,
}

/// Probes connected iOS devices via the `usbmuxd` XML plist protocol (`ListDevices`).
/// Returns `{"ok":true,"devices":[]}` cleanly when `usbmuxd` is not running or no devices are attached.
#[no_mangle]
pub extern "C" fn xtool_ios_devices(
    _spec_ptr: *const u8,
    _spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    match ios_devices_impl() {
        Ok(devices) => return_json(&IosDevicesResp { ok: true, devices }, out_len),
        Err(e) => return_err(&e, out_len),
    }
}

trait ReadWriteStream: Read + Write {}
impl<T: Read + Write> ReadWriteStream for T {}

fn connect_usbmuxd() -> io::Result<Box<dyn ReadWriteStream>> {
    let timeout = Some(Duration::from_secs(2));
    if let Ok(addr) = std::env::var("USBMUXD_SOCKET_ADDRESS") {
        let trimmed = addr.trim();
        if !trimmed.is_empty() {
            #[cfg(unix)]
            if !trimmed.contains(':') {
                let s = std::os::unix::net::UnixStream::connect(trimmed)?;
                let _ = s.set_read_timeout(timeout);
                let _ = s.set_write_timeout(timeout);
                return Ok(Box::new(s));
            }
            let sock_addr: SocketAddr = trimmed.parse().map_err(|e| {
                io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("invalid USBMUXD_SOCKET_ADDRESS '{trimmed}': {e}"),
                )
            })?;
            let s = TcpStream::connect_timeout(&sock_addr, Duration::from_secs(2))?;
            let _ = s.set_read_timeout(timeout);
            let _ = s.set_write_timeout(timeout);
            return Ok(Box::new(s));
        }
    }

    #[cfg(unix)]
    {
        let s = std::os::unix::net::UnixStream::connect("/var/run/usbmuxd")?;
        let _ = s.set_read_timeout(timeout);
        let _ = s.set_write_timeout(timeout);
        Ok(Box::new(s))
    }

    #[cfg(not(unix))]
    {
        let sock_addr = SocketAddr::from(([127, 0, 0, 1], 27015));
        let s = TcpStream::connect_timeout(&sock_addr, Duration::from_secs(2))?;
        let _ = s.set_read_timeout(timeout);
        let _ = s.set_write_timeout(timeout);
        Ok(Box::new(s))
    }
}

fn is_daemon_unavailable(err: &io::Error) -> bool {
    matches!(
        err.kind(),
        io::ErrorKind::NotFound
            | io::ErrorKind::ConnectionRefused
            | io::ErrorKind::PermissionDenied
            | io::ErrorKind::TimedOut
            | io::ErrorKind::AddrNotAvailable
    )
}

fn ios_devices_impl() -> Result<Vec<IosDeviceInfo>, String> {
    let mut stream = match connect_usbmuxd() {
        Ok(s) => s,
        Err(e) if is_daemon_unavailable(&e) => return Ok(Vec::new()),
        Err(e) => return Err(format!("connect usbmuxd: {e}")),
    };

    let mut req = plist::Dictionary::new();
    req.insert("MessageType".into(), plist::Value::String("ListDevices".into()));
    req.insert(
        "ClientVersionString".into(),
        plist::Value::String("xtool_core".into()),
    );
    req.insert("kLibUSBMuxVersion".into(), plist::Value::Integer(3.into()));

    let mut body = Vec::new();
    plist::Value::Dictionary(req)
        .to_writer_xml(&mut body)
        .map_err(|e| format!("encode usbmuxd plist: {e}"))?;

    let total_len = (16 + body.len()) as u32;
    let mut pkt = Vec::with_capacity(total_len as usize);
    pkt.extend_from_slice(&total_len.to_le_bytes());
    pkt.extend_from_slice(&1u32.to_le_bytes()); // XML plist protocol version
    pkt.extend_from_slice(&8u32.to_le_bytes()); // PLIST message type
    pkt.extend_from_slice(&1u32.to_le_bytes()); // tag
    pkt.extend_from_slice(&body);

    stream
        .write_all(&pkt)
        .map_err(|e| format!("write usbmuxd ListDevices: {e}"))?;
    stream
        .flush()
        .map_err(|e| format!("flush usbmuxd ListDevices: {e}"))?;

    let mut hdr = [0u8; 16];
    stream
        .read_exact(&mut hdr)
        .map_err(|e| format!("read usbmuxd response header: {e}"))?;
    let resp_len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
    if !(16..=16 * 1024 * 1024).contains(&resp_len) {
        return Err(format!("invalid usbmuxd response size: {resp_len}"));
    }

    let mut resp_body = vec![0u8; resp_len - 16];
    stream
        .read_exact(&mut resp_body)
        .map_err(|e| format!("read usbmuxd response body: {e}"))?;

    parse_usbmuxd_device_list(&resp_body)
}

fn parse_usbmuxd_device_list(plist_bytes: &[u8]) -> Result<Vec<IosDeviceInfo>, String> {
    let val: plist::Value =
        plist::from_bytes(plist_bytes).map_err(|e| format!("parse usbmuxd plist: {e}"))?;
    let dict = val
        .as_dictionary()
        .ok_or_else(|| "usbmuxd response is not a plist dictionary".to_string())?;
    let Some(plist::Value::Array(list)) = dict.get("DeviceList") else {
        return Ok(Vec::new());
    };

    let mut devices = Vec::new();
    for item in list {
        let Some(entry) = item.as_dictionary() else {
            continue;
        };
        let Some(props) = entry.get("Properties").and_then(|v| v.as_dictionary()) else {
            continue;
        };
        let udid = props
            .get("SerialNumber")
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_string();
        if udid.is_empty() {
            continue;
        }
        let conn = match props
            .get("ConnectionType")
            .and_then(|v| v.as_string())
            .unwrap_or("")
        {
            "USB" => "usb".to_string(),
            "Network" => "network".to_string(),
            other => other.to_ascii_lowercase(),
        };
        let name = props
            .get("DeviceName")
            .or_else(|| props.get("ProductType"))
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_string();
        devices.push(IosDeviceInfo {
            udid,
            connection: conn,
            name,
        });
    }
    Ok(devices)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usbmuxd_plist_parser_and_probe_clean() {
        let sample = br#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>DeviceList</key>
  <array>
    <dict>
      <key>DeviceID</key><integer>1</integer>
      <key>MessageType</key><string>Attached</string>
      <key>Properties</key>
      <dict>
        <key>ConnectionType</key><string>USB</string>
        <key>SerialNumber</key><string>00008130-0011223344556677</string>
        <key>DeviceName</key><string>Test iPhone</string>
      </dict>
    </dict>
    <dict>
      <key>DeviceID</key><integer>2</integer>
      <key>Properties</key>
      <dict>
        <key>ConnectionType</key><string>Network</string>
        <key>SerialNumber</key><string>00008110-AABBCCDDEEFF0011</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>"#;
        let devs = parse_usbmuxd_device_list(sample).unwrap();
        assert_eq!(devs.len(), 2);
        assert_eq!(devs[0].udid, "00008130-0011223344556677");
        assert_eq!(devs[0].connection, "usb");
        assert_eq!(devs[0].name, "Test iPhone");
        assert_eq!(devs[1].connection, "network");

        // Live probe must return Ok (empty or populated) without panicking
        let res = ios_devices_impl().unwrap();
        let json = serde_json::to_string(&IosDevicesResp {
            ok: true,
            devices: res,
        })
        .unwrap();
        assert!(json.contains("\"ok\":true"));
    }
}
