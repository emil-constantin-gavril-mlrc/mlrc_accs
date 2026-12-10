mod framing;
mod tunnel;
mod udp;

#[cfg(target_os = "android")]
mod bt_relay;
#[cfg(windows)]
mod bt_windows;

#[cfg(feature = "usb")]
mod usb;

#[cfg(target_os = "android")]
pub use bt_relay::BtRelayTransport;
#[cfg(windows)]
pub use bt_windows::BtRfcommTransport;
pub use tunnel::{TunnelConfig, TunnelTransport};
pub use udp::{UdpConfig, UdpTransport};

#[cfg(feature = "usb")]
pub use usb::UsbBulkTransport;

use std::time::Duration;

use crate::{BackendError, LinkMetrics};

pub trait Transport: Send {
    fn communication_type(&self) -> crate::CommType;
    fn send(&mut self, frame: &[u8]) -> Result<(), BackendError>;
    fn receive(&mut self) -> Result<Vec<u8>, BackendError>;

    /// Link-quality measurements for the fallback policy. Transports that
    /// cannot measure anything return the default (all zeros).
    fn link_metrics(&self) -> LinkMetrics {
        LinkMetrics::default()
    }
}

#[derive(Clone, Debug)]
pub struct UsbConfig {
    pub vendor_id: u16,
    pub product_id: u16,
    pub interface_number: u8,
    pub endpoint_in: u8,
    pub endpoint_out: u8,
    pub timeout: Duration,
    pub max_frame_bytes: usize,
}

impl Default for UsbConfig {
    fn default() -> Self {
        Self {
            vendor_id: 0,
            product_id: 0,
            interface_number: 0,
            endpoint_in: 0x81,
            endpoint_out: 0x01,
            timeout: Duration::from_secs(2),
            max_frame_bytes: 32 * 1024 * 1024,
        }
    }
}
