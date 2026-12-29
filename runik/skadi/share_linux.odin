package skadi

import "core:net"
import "core:sys/linux"

@(private)
SHARES_PORTS :: true

// listen_shared is net.listen_tcp for a port that several sockets share: the kernel throws dice for each client. All of them have to say
// so before they are bound.
@(private)
listen_shared :: proc(at: net.Endpoint) -> (socket: net.TCP_Socket, err: net.Network_Error) {
	made := net.create_socket(net.family_from_endpoint(at), .TCP) or_return
	socket = made.(net.TCP_Socket)
	defer if err != nil { net.close(socket) }
	yes := b32(true)
	linux.setsockopt(linux.Fd(socket), linux.SOL_SOCKET, linux.Socket_Option.REUSEADDR, &yes)
	linux.setsockopt(linux.Fd(socket), linux.SOL_SOCKET, linux.Socket_Option.REUSEPORT, &yes)
	net.bind(socket, at) or_return
	if linux.listen(linux.Fd(socket), 1024) != nil { return socket, net.Listen_Error.Unknown }
	return
}
