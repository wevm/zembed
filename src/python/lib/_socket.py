"""The `_socket` module for a sandbox without network access, as CPython's C module.

Sockets can be created, configured and closed, and the pure helpers (`inet_*`, `htons` and
the rest) compute as CPython's do. `socketpair` connects two sockets in memory, which event
loops use to wake themselves. Every call that would reach a network, such as `connect`,
`bind`, or a name lookup, raises PermissionError, as a denied grant does.

A pair's state lives in `_pairs` under each end's descriptor, because `socket.socketpair`
detaches both ends and wraps their descriptors in new objects. `select` reads it to report
which ends are ready."""

import errno as _errno

error = OSError
timeout = TimeoutError


class herror(OSError):
    __module__ = "socket"


class gaierror(OSError):
    __module__ = "socket"


has_ipv6 = True
_default_timeout = [None]
_next_fd = [1000]
# The open ends of socket pairs, by descriptor.
_pairs = {}


class _End:
    """One end of a socket pair: bytes sent to it and not yet received, and its shutdowns."""

    __slots__ = ("peer", "inbox", "read_shut", "write_shut")

    def __init__(self, peer):
        self.peer = peer
        self.inbox = bytearray()
        self.read_shut = False
        self.write_shut = False


def _readable(fd):
    """Whether a receive on the pair end `fd` returns at once: data or end of stream."""
    end = _pairs.get(fd)
    if end is None:
        return True
    peer = _pairs.get(end.peer)
    return bool(end.inbox) or end.read_shut or peer is None or peer.write_shut


def _writable(fd):
    end = _pairs.get(fd)
    return end is None or not end.write_shut


def _denied(what):
    return PermissionError(_errno.EACCES, "%s: the sandbox has no network access" % what)


class socket:
    __module__ = "_socket"
    # As CPython's C type, the socket keeps no instance dict and no weak references, so
    # `socket.socket` may add `__weakref__` in its own `__slots__`.
    __slots__ = ("_family", "_type", "_proto", "_fd", "_timeout")

    def __init__(self, family=-1, type=-1, proto=-1, fileno=None):
        self._family = AF_INET if family == -1 else family
        self._type = SOCK_STREAM if type == -1 else type
        self._proto = 0 if proto == -1 else proto
        if fileno is None:
            _next_fd[0] += 1
            fileno = _next_fd[0]
        self._fd = fileno
        self._timeout = _default_timeout[0]

    # Read-only members, as on CPython's C type, so `socket.socket` can wrap them in properties.
    family = property(lambda self: self._family)
    type = property(lambda self: self._type)
    proto = property(lambda self: self._proto)

    def fileno(self):
        return self._fd

    def close(self):
        _pairs.pop(self._fd, None)
        self._fd = -1

    def _end(self, what):
        self._check()
        end = _pairs.get(self._fd)
        if end is None:
            raise _denied(what)
        return end

    def send(self, data, flags=0, /):
        end = self._end("send")
        peer = _pairs.get(end.peer)
        if end.write_shut or peer is None or peer.read_shut:
            raise BrokenPipeError(_errno.EPIPE, "Broken pipe")
        data = memoryview(data).cast("B")
        peer.inbox += data
        return len(data)

    def sendall(self, data, flags=0, /):
        self.send(data, flags)

    def recv(self, bufsize, flags=0, /):
        if bufsize < 0:
            raise ValueError("negative buffersize in recv")
        end = self._end("recv")
        if not end.inbox and not _readable(self._fd):
            if self._timeout == 0.0:
                raise BlockingIOError(_errno.EAGAIN, "Resource temporarily unavailable")
            # Nothing else runs in the sandbox to send, so a wait could never end.
            if self._timeout is not None:
                import time
                time.sleep(self._timeout)
                raise TimeoutError("timed out")
            raise OSError(_errno.EDEADLK, "Resource deadlock avoided")
        data = bytes(end.inbox[:bufsize])
        del end.inbox[:bufsize]
        return data

    def recv_into(self, buffer, nbytes=0, flags=0, /):
        view = memoryview(buffer).cast("B")
        data = self.recv(nbytes or len(view), flags)
        view[:len(data)] = data
        return len(data)

    def shutdown(self, how, /):
        end = self._end("shutdown")
        if how not in (SHUT_RD, SHUT_WR, SHUT_RDWR):
            raise OSError(_errno.EINVAL, "Invalid argument")
        if how != SHUT_WR:
            end.read_shut = True
        if how != SHUT_RD:
            end.write_shut = True

    def getsockname(self):
        self._end("getsockname")
        return ""

    def getpeername(self):
        self._end("getpeername")
        return ""

    def detach(self):
        fd, self._fd = self._fd, -1
        return fd

    @property
    def timeout(self):
        return self._timeout

    def gettimeout(self):
        return self._timeout

    def settimeout(self, value):
        if value is not None:
            value = float(value)
            if value < 0:
                raise ValueError("Timeout value out of range")
        self._timeout = value

    def getblocking(self):
        return self._timeout != 0.0

    def setblocking(self, flag):
        self._timeout = None if flag else 0.0

    def setsockopt(self, level, option, value, optlen=None):
        self._check()

    def getsockopt(self, level, option, buflen=None):
        self._check()
        return b"\0" * buflen if buflen else 0

    def _check(self):
        if self._fd < 0:
            raise OSError(_errno.EBADF, "Bad file descriptor")

    def __repr__(self):
        return "<socket object, fd=%d, family=%d, type=%d, proto=%d>" % (
            self._fd, self.family, self.type, self.proto)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


def _network_method(name):
    def method(self, *args, **kwargs):
        self._check()
        raise _denied(name)
    method.__name__ = name
    return method


for _name in ("bind", "connect", "connect_ex", "listen", "_accept", "recvfrom", "recvfrom_into",
              "recvmsg", "recvmsg_into", "sendmsg", "sendto"):
    setattr(socket, _name, _network_method(_name))

SocketType = socket


def _network_function(name):
    def function(*args, **kwargs):
        if name.startswith("get") and name.endswith(("info", "addr", "name", "name_ex")):
            raise gaierror(-3, "Temporary failure in name resolution")
        raise _denied(name)
    function.__name__ = name
    return function


for _name in ("getaddrinfo", "gethostbyaddr", "gethostbyname", "gethostbyname_ex", "getnameinfo",
              "getservbyname", "getservbyport", "getprotobyname", "sethostname",
              "if_nameindex", "if_nametoindex", "if_indextoname"):
    globals()[_name] = _network_function(_name)


def gethostname():
    return "zembed"


def getdefaulttimeout():
    return _default_timeout[0]


def setdefaulttimeout(value):
    if value is not None:
        value = float(value)
        if value < 0:
            raise ValueError("Timeout value out of range")
    _default_timeout[0] = value


def close(fd):
    pass


def dup(fd):
    _next_fd[0] += 1
    return _next_fd[0]


def htons(x):
    if not 0 <= x < 1 << 16:
        raise OverflowError("htons: Python int too large to convert to C 16-bit unsigned integer")
    return ((x & 0xFF) << 8) | (x >> 8)


ntohs = htons


def htonl(x):
    if not 0 <= x < 1 << 32:
        raise OverflowError("int larger than 32 bits")
    return int.from_bytes(x.to_bytes(4, "big"), "little")


ntohl = htonl


def inet_aton(s):
    parts = s.split(".")
    if not 1 <= len(parts) <= 4 or not all(p for p in parts):
        raise OSError("illegal IP address string passed to inet_aton")
    try:
        nums = [int(p, 0) for p in parts]
    except ValueError:
        raise OSError("illegal IP address string passed to inet_aton") from None
    last = nums.pop()
    if any(not 0 <= n < 256 for n in nums) or not 0 <= last < 1 << (8 * (4 - len(nums))):
        raise OSError("illegal IP address string passed to inet_aton")
    return bytes(nums) + last.to_bytes(4 - len(nums), "big")


def inet_ntoa(b):
    b = bytes(b)
    if len(b) != 4:
        raise OSError("packed IP wrong length for inet_ntoa")
    return "%d.%d.%d.%d" % tuple(b)


def inet_pton(family, s):
    if family == AF_INET:
        parts = s.split(".")
        if len(parts) != 4 or not all(p.isdigit() and int(p) < 256 for p in parts):
            raise OSError("illegal IP address string passed to inet_pton")
        return bytes(int(p) for p in parts)
    if family == AF_INET6:
        import ipaddress
        try:
            return ipaddress.IPv6Address(s).packed
        except ValueError:
            raise OSError("illegal IP address string passed to inet_pton") from None
    raise OSError(_errno.EAFNOSUPPORT, "Address family not supported by protocol")


def inet_ntop(family, b):
    b = bytes(b)
    if family == AF_INET:
        if len(b) != 4:
            raise ValueError("invalid length of packed IP address string")
        return inet_ntoa(b)
    if family == AF_INET6:
        if len(b) != 16:
            raise ValueError("invalid length of packed IP address string")
        import ipaddress
        return str(ipaddress.IPv6Address(b))
    raise ValueError("unknown address family %d" % family)


def CMSG_LEN(length):
    return 16 + length


def CMSG_SPACE(length):
    return 16 + ((length + 7) & ~7)


# Generated from CPython 3.15's `_socket` on x86_64 Linux by gen_socket.py.
AF_ALG = 38
AF_APPLETALK = 5
AF_ASH = 18
AF_ATMPVC = 8
AF_ATMSVC = 20
AF_AX25 = 3
AF_BRIDGE = 7
AF_CAN = 29
AF_DECnet = 12
AF_ECONET = 19
AF_INET = 2
AF_INET6 = 10
AF_IPX = 4
AF_IRDA = 23
AF_KEY = 15
AF_LLC = 26
AF_NETBEUI = 13
AF_NETLINK = 16
AF_NETROM = 6
AF_PACKET = 17
AF_PPPOX = 24
AF_RDS = 21
AF_ROSE = 11
AF_ROUTE = 16
AF_SECURITY = 14
AF_SNA = 22
AF_TIPC = 30
AF_UNIX = 1
AF_UNSPEC = 0
AF_VSOCK = 40
AF_WANPIPE = 25
AF_X25 = 9
AI_ADDRCONFIG = 32
AI_ALL = 16
AI_CANONNAME = 2
AI_NUMERICHOST = 4
AI_NUMERICSERV = 1024
AI_PASSIVE = 1
AI_V4MAPPED = 8
ALG_OP_DECRYPT = 0
ALG_OP_ENCRYPT = 1
ALG_OP_SIGN = 2
ALG_OP_VERIFY = 3
ALG_SET_AEAD_ASSOCLEN = 4
ALG_SET_AEAD_AUTHSIZE = 5
ALG_SET_IV = 2
ALG_SET_KEY = 1
ALG_SET_OP = 3
ALG_SET_PUBKEY = 6
CAN_BCM = 2
CAN_BCM_CAN_FD_FRAME = 2048
CAN_BCM_RX_ANNOUNCE_RESUME = 256
CAN_BCM_RX_CHANGED = 12
CAN_BCM_RX_CHECK_DLC = 64
CAN_BCM_RX_DELETE = 6
CAN_BCM_RX_FILTER_ID = 32
CAN_BCM_RX_NO_AUTOTIMER = 128
CAN_BCM_RX_READ = 7
CAN_BCM_RX_RTR_FRAME = 1024
CAN_BCM_RX_SETUP = 5
CAN_BCM_RX_STATUS = 10
CAN_BCM_RX_TIMEOUT = 11
CAN_BCM_SETTIMER = 1
CAN_BCM_STARTTIMER = 2
CAN_BCM_TX_ANNOUNCE = 8
CAN_BCM_TX_COUNTEVT = 4
CAN_BCM_TX_CP_CAN_ID = 16
CAN_BCM_TX_DELETE = 2
CAN_BCM_TX_EXPIRED = 9
CAN_BCM_TX_READ = 3
CAN_BCM_TX_RESET_MULTI_IDX = 512
CAN_BCM_TX_SEND = 4
CAN_BCM_TX_SETUP = 1
CAN_BCM_TX_STATUS = 8
CAN_EFF_FLAG = 2147483648
CAN_EFF_MASK = 536870911
CAN_ERR_FLAG = 536870912
CAN_ERR_MASK = 536870911
CAN_ISOTP = 6
CAN_ISOTP_CHK_PAD_DATA = 32
CAN_ISOTP_CHK_PAD_LEN = 16
CAN_ISOTP_DEFAULT_EXT_ADDRESS = 0
CAN_ISOTP_DEFAULT_FLAGS = 0
CAN_ISOTP_DEFAULT_FRAME_TXTIME = 50000
CAN_ISOTP_DEFAULT_LL_MTU = 16
CAN_ISOTP_DEFAULT_LL_TX_DL = 8
CAN_ISOTP_DEFAULT_LL_TX_FLAGS = 0
CAN_ISOTP_DEFAULT_PAD_CONTENT = 204
CAN_ISOTP_DEFAULT_RECV_BS = 0
CAN_ISOTP_DEFAULT_RECV_STMIN = 0
CAN_ISOTP_DEFAULT_RECV_WFTMAX = 0
CAN_ISOTP_EXTEND_ADDR = 2
CAN_ISOTP_FORCE_RXSTMIN = 256
CAN_ISOTP_FORCE_TXSTMIN = 128
CAN_ISOTP_HALF_DUPLEX = 64
CAN_ISOTP_LISTEN_MODE = 1
CAN_ISOTP_LL_OPTS = 5
CAN_ISOTP_OPTS = 1
CAN_ISOTP_RECV_FC = 2
CAN_ISOTP_RX_EXT_ADDR = 512
CAN_ISOTP_RX_PADDING = 8
CAN_ISOTP_RX_STMIN = 4
CAN_ISOTP_SF_BROADCAST = 2048
CAN_ISOTP_TX_PADDING = 4
CAN_ISOTP_TX_STMIN = 3
CAN_ISOTP_WAIT_TX_DONE = 1024
CAN_J1939 = 7
CAN_RAW = 1
CAN_RAW_ERR_FILTER = 2
CAN_RAW_FD_FRAMES = 5
CAN_RAW_FILTER = 1
CAN_RAW_JOIN_FILTERS = 6
CAN_RAW_LOOPBACK = 3
CAN_RAW_RECV_OWN_MSGS = 4
CAN_RTR_FLAG = 1073741824
CAN_SFF_MASK = 2047
EAI_ADDRFAMILY = -9
EAI_AGAIN = -3
EAI_BADFLAGS = -1
EAI_FAIL = -4
EAI_FAMILY = -6
EAI_MEMORY = -10
EAI_NODATA = -5
EAI_NONAME = -2
EAI_OVERFLOW = -12
EAI_SERVICE = -8
EAI_SOCKTYPE = -7
EAI_SYSTEM = -11
ETHERTYPE_ARP = 2054
ETHERTYPE_IP = 2048
ETHERTYPE_IPV6 = 34525
ETHERTYPE_VLAN = 33024
ETH_P_ALL = 3
INADDR_ALLHOSTS_GROUP = 3758096385
INADDR_ANY = 0
INADDR_BROADCAST = 4294967295
INADDR_LOOPBACK = 2130706433
INADDR_MAX_LOCAL_GROUP = 3758096639
INADDR_NONE = 4294967295
INADDR_UNSPEC_GROUP = 3758096384
IOCTL_VM_SOCKETS_GET_LOCAL_CID = 1977
IPPORT_RESERVED = 1024
IPPORT_USERRESERVED = 5000
IPPROTO_AH = 51
IPPROTO_DSTOPTS = 60
IPPROTO_EGP = 8
IPPROTO_ESP = 50
IPPROTO_FRAGMENT = 44
IPPROTO_GRE = 47
IPPROTO_HOPOPTS = 0
IPPROTO_ICMP = 1
IPPROTO_ICMPV6 = 58
IPPROTO_IDP = 22
IPPROTO_IGMP = 2
IPPROTO_IP = 0
IPPROTO_IPIP = 4
IPPROTO_IPV6 = 41
IPPROTO_NONE = 59
IPPROTO_PIM = 103
IPPROTO_PUP = 12
IPPROTO_RAW = 255
IPPROTO_ROUTING = 43
IPPROTO_RSVP = 46
IPPROTO_SCTP = 132
IPPROTO_TCP = 6
IPPROTO_TP = 29
IPPROTO_UDP = 17
IPPROTO_UDPLITE = 136
IPV6_CHECKSUM = 7
IPV6_DONTFRAG = 62
IPV6_DSTOPTS = 59
IPV6_HDRINCL = 36
IPV6_HOPLIMIT = 52
IPV6_HOPOPTS = 54
IPV6_JOIN_GROUP = 20
IPV6_LEAVE_GROUP = 21
IPV6_MULTICAST_HOPS = 18
IPV6_MULTICAST_IF = 17
IPV6_MULTICAST_LOOP = 19
IPV6_NEXTHOP = 9
IPV6_PATHMTU = 61
IPV6_PKTINFO = 50
IPV6_RECVDSTOPTS = 58
IPV6_RECVERR = 25
IPV6_RECVHOPLIMIT = 51
IPV6_RECVHOPOPTS = 53
IPV6_RECVPATHMTU = 60
IPV6_RECVPKTINFO = 49
IPV6_RECVRTHDR = 56
IPV6_RECVTCLASS = 66
IPV6_RTHDR = 57
IPV6_RTHDRDSTOPTS = 55
IPV6_RTHDR_TYPE_0 = 0
IPV6_TCLASS = 67
IPV6_UNICAST_HOPS = 16
IPV6_V6ONLY = 26
IP_ADD_MEMBERSHIP = 35
IP_ADD_SOURCE_MEMBERSHIP = 39
IP_BIND_ADDRESS_NO_PORT = 24
IP_BLOCK_SOURCE = 38
IP_DEFAULT_MULTICAST_LOOP = 1
IP_DEFAULT_MULTICAST_TTL = 1
IP_DROP_MEMBERSHIP = 36
IP_DROP_SOURCE_MEMBERSHIP = 40
IP_FREEBIND = 15
IP_HDRINCL = 3
IP_MAX_MEMBERSHIPS = 20
IP_MULTICAST_IF = 32
IP_MULTICAST_LOOP = 34
IP_MULTICAST_TTL = 33
IP_OPTIONS = 4
IP_PKTINFO = 8
IP_RECVERR = 11
IP_RECVOPTS = 6
IP_RECVORIGDSTADDR = 20
IP_RECVRETOPTS = 7
IP_RECVTOS = 13
IP_RECVTTL = 12
IP_RETOPTS = 7
IP_TOS = 1
IP_TRANSPARENT = 19
IP_TTL = 2
IP_UNBLOCK_SOURCE = 37
J1939_EE_INFO_NONE = 0
J1939_EE_INFO_TX_ABORT = 1
J1939_FILTER_MAX = 512
J1939_IDLE_ADDR = 254
J1939_MAX_UNICAST_ADDR = 253
J1939_NLA_BYTES_ACKED = 1
J1939_NLA_PAD = 0
J1939_NO_ADDR = 255
J1939_NO_NAME = 0
J1939_NO_PGN = 262144
J1939_PGN_ADDRESS_CLAIMED = 60928
J1939_PGN_ADDRESS_COMMANDED = 65240
J1939_PGN_MAX = 262143
J1939_PGN_PDU1_MAX = 261888
J1939_PGN_REQUEST = 59904
MSG_CMSG_CLOEXEC = 1073741824
MSG_CONFIRM = 2048
MSG_CTRUNC = 8
MSG_DONTROUTE = 4
MSG_DONTWAIT = 64
MSG_EOR = 128
MSG_ERRQUEUE = 8192
MSG_FASTOPEN = 536870912
MSG_MORE = 32768
MSG_NOSIGNAL = 16384
MSG_OOB = 1
MSG_PEEK = 2
MSG_TRUNC = 32
MSG_WAITALL = 256
NETLINK_CRYPTO = 21
NETLINK_DNRTMSG = 14
NETLINK_FIREWALL = 3
NETLINK_IP6_FW = 13
NETLINK_NFLOG = 5
NETLINK_ROUTE = 0
NETLINK_USERSOCK = 2
NETLINK_XFRM = 6
NI_DGRAM = 16
NI_IDN = 32
NI_MAXHOST = 1025
NI_MAXSERV = 32
NI_NAMEREQD = 8
NI_NOFQDN = 4
NI_NUMERICHOST = 1
NI_NUMERICSERV = 2
PACKET_BROADCAST = 1
PACKET_FASTROUTE = 6
PACKET_HOST = 0
PACKET_LOOPBACK = 5
PACKET_MULTICAST = 2
PACKET_OTHERHOST = 3
PACKET_OUTGOING = 4
PF_CAN = 29
PF_PACKET = 17
PF_RDS = 21
SCM_CREDENTIALS = 2
SCM_J1939_DEST_ADDR = 1
SCM_J1939_DEST_NAME = 2
SCM_J1939_ERRQUEUE = 4
SCM_J1939_PRIO = 3
SCM_RIGHTS = 1
SHUT_RD = 0
SHUT_RDWR = 2
SHUT_WR = 1
SOCK_CLOEXEC = 524288
SOCK_DGRAM = 2
SOCK_NONBLOCK = 2048
SOCK_RAW = 3
SOCK_RDM = 4
SOCK_SEQPACKET = 5
SOCK_STREAM = 1
SOL_ALG = 279
SOL_CAN_BASE = 100
SOL_CAN_ISOTP = 106
SOL_CAN_RAW = 101
SOL_IP = 0
SOL_SOCKET = 1
SOL_TCP = 6
SOL_TIPC = 271
SOL_UDP = 17
SOMAXCONN = 128
SO_ACCEPTCONN = 30
SO_BINDTODEVICE = 25
SO_BINDTOIFINDEX = 62
SO_BROADCAST = 6
SO_DEBUG = 1
SO_DOMAIN = 39
SO_DONTROUTE = 5
SO_ERROR = 4
SO_INCOMING_CPU = 49
SO_J1939_ERRQUEUE = 4
SO_J1939_FILTER = 1
SO_J1939_PROMISC = 2
SO_J1939_SEND_PRIO = 3
SO_KEEPALIVE = 9
SO_LINGER = 13
SO_MARK = 36
SO_OOBINLINE = 10
SO_ORIGINAL_DST = 80
SO_PASSCRED = 16
SO_PASSRIGHTS = 83
SO_PASSSEC = 34
SO_PEERCRED = 17
SO_PEERSEC = 31
SO_PRIORITY = 12
SO_PROTOCOL = 38
SO_RCVBUF = 8
SO_RCVLOWAT = 18
SO_RCVTIMEO = 20
SO_REUSEADDR = 2
SO_REUSEPORT = 15
SO_SNDBUF = 7
SO_SNDLOWAT = 19
SO_SNDTIMEO = 21
SO_TYPE = 3
SO_VM_SOCKETS_BUFFER_MAX_SIZE = 2
SO_VM_SOCKETS_BUFFER_MIN_SIZE = 1
SO_VM_SOCKETS_BUFFER_SIZE = 0
TCP_CONGESTION = 13
TCP_CORK = 3
TCP_DEFER_ACCEPT = 9
TCP_FASTOPEN = 23
TCP_INFO = 11
TCP_KEEPCNT = 6
TCP_KEEPIDLE = 4
TCP_KEEPINTVL = 5
TCP_LINGER2 = 8
TCP_MAXSEG = 2
TCP_MD5SIG = 14
TCP_NODELAY = 1
TCP_QUEUE_SEQ = 21
TCP_QUICKACK = 12
TCP_REPAIR = 19
TCP_REPAIR_OPTIONS = 22
TCP_REPAIR_QUEUE = 20
TCP_SYNCNT = 7
TCP_THIN_DUPACK = 17
TCP_THIN_LINEAR_TIMEOUTS = 16
TCP_TIMESTAMP = 24
TCP_USER_TIMEOUT = 18
TCP_WINDOW_CLAMP = 10
TIPC_ADDR_ID = 3
TIPC_ADDR_NAME = 2
TIPC_ADDR_NAMESEQ = 1
TIPC_CFG_SRV = 0
TIPC_CLUSTER_SCOPE = 2
TIPC_CONN_TIMEOUT = 130
TIPC_CRITICAL_IMPORTANCE = 3
TIPC_DEST_DROPPABLE = 129
TIPC_HIGH_IMPORTANCE = 2
TIPC_IMPORTANCE = 127
TIPC_LOW_IMPORTANCE = 0
TIPC_MEDIUM_IMPORTANCE = 1
TIPC_NODE_SCOPE = 3
TIPC_PUBLISHED = 1
TIPC_SRC_DROPPABLE = 128
TIPC_SUBSCR_TIMEOUT = 3
TIPC_SUB_CANCEL = 4
TIPC_SUB_PORTS = 1
TIPC_SUB_SERVICE = 2
TIPC_TOP_SRV = 1
TIPC_WAIT_FOREVER = -1
TIPC_WITHDRAWN = 2
TIPC_ZONE_SCOPE = 1
UDPLITE_RECV_CSCOV = 11
UDPLITE_SEND_CSCOV = 10
VMADDR_CID_ANY = 4294967295
VMADDR_CID_HOST = 2
VMADDR_CID_LOCAL = 1
VMADDR_PORT_ANY = 4294967295
VM_SOCKETS_INVALID_VERSION = 4294967295
has_ipv6 = 1


def socketpair(family=AF_UNIX, type=SOCK_STREAM, proto=0, /):
    """Two connected sockets whose bytes stay in memory."""
    if family not in (AF_UNIX, AF_INET, AF_INET6):
        raise OSError(_errno.EAFNOSUPPORT, "Address family not supported by protocol")
    a = socket(family, type, proto)
    b = socket(family, type, proto)
    _pairs[a.fileno()] = _End(b.fileno())
    _pairs[b.fileno()] = _End(a.fileno())
    return a, b
