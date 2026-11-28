use std::{
    io::{self, Read, Write},
    net::{Ipv4Addr, SocketAddr, TcpStream},
    time::Duration,
};

use socket2::{Domain, Protocol, Socket, Type};
use ureq::unversioned::transport::{
    Buffers, ConnectionDetails, Connector, LazyBuffers, NextTimeout, Transport,
};

use super::PHONE_PORT;

#[derive(Debug)]
pub(super) struct TailnetConnector(pub Ipv4Addr);

impl Connector for TailnetConnector {
    type Out = TailnetTransport;

    fn connect(
        &self,
        details: &ConnectionDetails,
        _: Option<()>,
    ) -> Result<Option<Self::Out>, ureq::Error> {
        let phone = SocketAddr::from((self.0, PHONE_PORT));
        if details.uri.scheme_str() != Some("http")
            || details.addrs.len() != 1
            || details.addrs.iter().next() != Some(&phone)
        {
            return Err(ureq::Error::HostNotFound);
        }
        let local = tokio::runtime::Handle::try_current()
            .ok()
            .and_then(|runtime| runtime.block_on(crate::discovery::local_phone_address(self.0)))
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "No matching Tailscale iPhone",
                )
            })?;
        let socket = Socket::new(Domain::IPV4, Type::STREAM, Some(Protocol::TCP))?;
        socket.bind_device(Some(b"tailscale0"))?;
        socket.bind(&SocketAddr::from((local, 0)).into())?;
        let timeout = details
            .timeout
            .not_zero()
            .map_or(Duration::from_secs(3), |time| *time);
        socket.connect_timeout(&phone.into(), timeout.min(Duration::from_secs(3)))?;
        let stream = TcpStream::from(socket);
        let buffers = LazyBuffers::new(
            details.config.input_buffer_size(),
            details.config.output_buffer_size(),
        );
        Ok(Some(TailnetTransport { stream, buffers }))
    }
}

pub(super) struct TailnetTransport {
    stream: TcpStream,
    buffers: LazyBuffers,
}

impl std::fmt::Debug for TailnetTransport {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TailnetTransport").finish_non_exhaustive()
    }
}

impl Transport for TailnetTransport {
    fn buffers(&mut self) -> &mut dyn Buffers {
        &mut self.buffers
    }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), ureq::Error> {
        let timeout = timeout.for_write();
        self.stream
            .set_write_timeout(timeout.not_zero().map(|time| *time))?;
        self.stream
            .write_all(&self.buffers.output()[..amount])
            .map_err(|error| io_error(error, timeout))
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, ureq::Error> {
        let timeout = timeout.for_read();
        self.stream
            .set_read_timeout(timeout.not_zero().map(|time| *time))?;
        let read = self
            .stream
            .read(self.buffers.input_append_buf())
            .map_err(|error| io_error(error, timeout))?;
        self.buffers.input_appended(read);
        Ok(read > 0)
    }

    fn is_open(&mut self) -> bool {
        false
    }
}

fn io_error(error: io::Error, timeout: NextTimeout) -> ureq::Error {
    match error.kind() {
        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => ureq::Error::Timeout(timeout.reason),
        _ => error.into(),
    }
}
