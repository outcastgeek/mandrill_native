"""Typed WebSocket effects over application-selected native transports."""
from .transport import WebSocket, WebSocketTransport, HasWebSocketTransport
from .owner import OwnedWebSocket, SocketHandle
from .metadata import (
    WebSocketMetadataCapacity,
    WebSocketMetadataMemory,
    WebSocketTextStorage,
    WebSocketMetadataText,
    WebSocketProtocol,
    WebSocketProtocolError,
    WebSocketProtocols,
)
from .values import (
    WebSocketNativeBytes,
    WebSocketBytes,
    WebSocketText,
    WebSocketMessage,
    WebSocketCloseInfo,
    WebSocketReceive,
    WebSocketFragmentKind,
    WebSocketDataFrame,
    WebSocketFrame,
    WebSocketLimits,
    WebSocketConnectOptions,
)
from .errors import (
    InvalidWebSocketMessage,
    WebSocketOperation,
    WebSocketTransportError,
    WebSocketError,
)
from .memory import WebSocketMemoryCapacity, WebSocketMemory
from .connection import WebSocketConnection
from .lifecycle import WebSocketRelease, WebSocketClose
from .construction import (
    WebSocketResources,
    connect,
    own_socket,
    with_socket,
    with_connection,
    with_socket_map_error,
    with_connection_map_error,
)
