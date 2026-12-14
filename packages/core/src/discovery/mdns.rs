use super::DiscoveryState;
use crate::http::client::LsHttpClientV2;
use crate::model::discovery::ProtocolType;
use crate::util::interface::{local_interfaces, InterfaceFilter};
use futures_util::{stream, StreamExt};
use mdns_sd::{IfKind, ScopedIp, ServiceDaemon, ServiceEvent, ServiceInfo};
use std::collections::HashSet;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use tokio::{sync::watch, task::JoinHandle};

const SERVICE_TYPE: &str = "_beam._tcp.local.";

pub(super) struct MdnsDiscovery {
    daemon: ServiceDaemon,
    service: ServiceInfo,
    visible: Mutex<bool>,
    refresh: watch::Sender<()>,
    listener: JoinHandle<()>,
}

pub(super) struct MdnsStop(ServiceDaemon);

impl MdnsStop {
    pub(super) async fn stop(self) {
        if let Ok(status) = self.0.shutdown() {
            let _ = status.recv_async().await;
        }
    }
}

impl MdnsDiscovery {
    pub(super) fn start(
        state: Arc<DiscoveryState>,
        filter: &InterfaceFilter,
    ) -> anyhow::Result<Self> {
        let interfaces = local_interfaces(filter)?;
        let names: HashSet<_> = interfaces
            .v4
            .into_iter()
            .map(|interface| interface.name)
            .chain(interfaces.v6.into_iter().map(|interface| interface.name))
            .collect();

        let name = format!("beam-{}", uuid::Uuid::new_v4().simple());
        let protocol = match state.device.protocol {
            ProtocolType::Http => "http",
            ProtocolType::Https => "https",
        };
        let service = ServiceInfo::new(
            SERVICE_TYPE,
            &name,
            &format!("{name}.local."),
            "",
            state.device.port,
            &[
                ("protocol", protocol),
                ("fingerprint", state.device.fingerprint.as_str()),
            ][..],
        )?
        .enable_addr_auto();
        let daemon = ServiceDaemon::new()?;
        let receiver = match (|| {
            daemon.disable_interface(IfKind::All)?;
            if !names.is_empty() {
                daemon.enable_interface(names.into_iter().map(IfKind::Name).collect::<Vec<_>>())?;
            }
            daemon.browse(SERVICE_TYPE)
        })() {
            Ok(receiver) => receiver,
            Err(error) => {
                let _ = daemon.shutdown();
                return Err(error.into());
            }
        };
        let own_name = service.get_fullname().to_owned();
        let (refresh, mut refresh_rx) = watch::channel(());
        let browser = daemon.clone();
        let listener = tokio::spawn(async move {
            let mut receiver = Some(receiver);
            loop {
                let events = stream::unfold(receiver.take(), |receiver| async {
                    let receiver = receiver?;
                    receiver
                        .recv_async()
                        .await
                        .ok()
                        .map(|event| (event, Some(receiver)))
                })
                .for_each_concurrent(8, |event| {
                    let state = &state;
                    let own_name = &own_name;
                    async move {
                        let ServiceEvent::ServiceResolved(peer) = event else {
                            return;
                        };
                        if peer.get_fullname() != own_name.as_str()
                            && state.answering.load(Ordering::Relaxed)
                        {
                            probe(state, &peer).await;
                        }
                    }
                });
                tokio::select! {
                    result = refresh_rx.changed() => {
                        if result.is_err() {
                            return;
                        }
                    }
                    () = events => {
                        if refresh_rx.changed().await.is_err() {
                            return;
                        }
                    }
                }
                let _ = browser.stop_browse(SERVICE_TYPE);
                receiver = match browser.browse(SERVICE_TYPE) {
                    Ok(receiver) => Some(receiver),
                    Err(error) => {
                        tracing::debug!("Could not refresh Beam mDNS discovery: {error}");
                        None
                    }
                };
            }
        });

        Ok(Self {
            daemon,
            service,
            visible: Mutex::new(false),
            refresh,
            listener,
        })
    }

    pub(super) fn set_visible(&self, visible: bool) {
        let mut current = self.visible.lock().unwrap();
        if *current == visible {
            return;
        }
        let result = if visible {
            self.daemon.register(self.service.clone())
        } else {
            self.daemon
                .unregister(self.service.get_fullname())
                .map(|_| ())
        };
        match result {
            Ok(()) => {
                *current = visible;
                if visible {
                    self.refresh();
                }
            }
            Err(error) => tracing::debug!("Could not update Beam mDNS visibility: {error}"),
        }
    }

    pub(super) fn refresh(&self) {
        self.refresh.send_replace(());
    }

    pub(super) fn stop_handle(&self) -> MdnsStop {
        MdnsStop(self.daemon.clone())
    }
}

impl Drop for MdnsDiscovery {
    fn drop(&mut self) {
        self.listener.abort();
        let _ = self.daemon.shutdown();
    }
}

async fn probe(state: &DiscoveryState, peer: &mdns_sd::ResolvedService) {
    let Some(fingerprint) = peer.get_property_val_str("fingerprint") else {
        return;
    };
    if fingerprint == state.device.fingerprint || peer.get_port() == 0 {
        return;
    }
    let (protocol, expected) = match peer.get_property_val_str("protocol") {
        Some("http") => (ProtocolType::Http, None),
        Some("https") => (ProtocolType::Https, Some(fingerprint.to_owned())),
        _ => return,
    };
    let Ok(client) = LsHttpClientV2::try_new(
        &state.identity.private_key_pem,
        &state.identity.cert_pem,
        expected,
        Some(state.timeout),
    ) else {
        return;
    };

    for address in peer
        .get_addresses()
        .iter()
        .filter(|address| !address.is_loopback())
    {
        let ip = address.to_ip_addr();
        if ip.is_unspecified() || ip.is_multicast() {
            continue;
        }
        let host = match address {
            ScopedIp::V6(address) if address.addr().is_unicast_link_local() => {
                let index = address.scope_id().index;
                if index == 0 {
                    continue;
                }
                format!("{ip}%{index}")
            }
            _ => ip.to_string(),
        };
        let _ = state.probe(&client, &host, peer.get_port(), protocol).await;
    }
}
