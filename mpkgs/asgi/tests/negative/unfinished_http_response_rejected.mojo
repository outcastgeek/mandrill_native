"""Negative Proof #77: abandoning an incomplete HttpResponseHandle or unclosed WebSocketHandle fails compilation."""

from asgi import HttpPhase, HttpResponseHandle, WebSocketHandle, WsPhase


# expected-error: HttpResponseHandle must be completed with send_body(more_body=False), complete_*(), or finish_trailers() before leaving scope
def abandon_started_http_response(
    var h: HttpResponseHandle[HttpPhase.started, False, True],
):
    pass


# expected-error: WebSocketHandle must be closed with close() before leaving scope
def abandon_open_websocket(
    var ws: WebSocketHandle[WsPhase.open],
):
    pass
