#+build !linux
package skadi

import "core:net"

// macOS gives everybody to one of the sockets that share a port.
@(private)
SHARES_PORTS :: false

@(private)
listen_shared :: proc(at: net.Endpoint) -> (net.TCP_Socket, net.Network_Error) { return net.listen_tcp(at, 1024) }
