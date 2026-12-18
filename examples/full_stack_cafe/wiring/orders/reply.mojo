"""Shared post-transaction telemetry, cache invalidation, and `MerJsonWritable` reply for order commands."""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    LogLevel,
    MetricDescriptor,
    MetricDomain,
    MetricKind,
    MetricLabels,
    MetricName,
    MetricSample,
    MetricValue,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_otel import Otel
from mer import MerError, MerResponse
from ...database import OrderTxOutcome, PickupOrder
from ...env import CafeEnv
from ...schemas import OrderRecordResponse
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem
from ..http import render_json_dto_response


@fieldwise_init
struct OrderActionCap(Movable, UnsafeAuditedCapture):
    var action: StaticString
    var http_status: UInt16
    var order: PickupOrder

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[StaticString, UInt16, PickupOrder]:
        return (self.action, self.http_status, self.order^)


def _send_order_json_ok(
    var cap: OrderActionCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var _action, status, order = cap^.into_parts()
    _ = _action
    return render_json_dto_response(OrderRecordResponse(order^), env, status)


def _after_order_metric(
    var cap: OrderActionCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var msg = (
        String("cafe.order.")
        + String(cap.action)
        + " order_id="
        + String(cap.order.id)
        + " status="
        + cap.order.status
    )
    return Otel.log[MerError[CafeError], CafeEnv, on_mer_cafe_mem](
        LogLevel.info, msg, env.memory()
    ).flat_map_once_with_storage[
        OrderActionCap, MerResponse, _send_order_json_ok
    ](
        c, cap^
    )


def after_order_tx_outcome(
    var action: StaticString,
    var outcome: OrderTxOutcome,
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Emit OTel/Prometheus/cache updates on committed order transitions, or fail with exact error code.
    """
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    if not outcome.ok or not outcome.order:
        env.doom_dbsession()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(outcome.http_status, outcome.error_code), c.memory())
    var order = outcome.order.take()
    if order.status == "collected":
        env.app_state().stats.inc_orders_collected()
    _ = env.app_state().dep_cache.invalidate_dependency(
        StringSpan("dep:orders")
    )
    try:
        if action == "placed":
            env.prom_host().inc_counter(
                StringSpan("cafe_orders_placed_total"),
                StringSpan("Total customer coffee orders placed"),
                UInt64(1),
            )
        elif action == "cancelled":
            env.prom_host().inc_counter(
                StringSpan("cafe_orders_cancelled_total"),
                StringSpan("Total customer coffee orders cancelled"),
                UInt64(1),
            )
        elif action == "advanced":
            env.prom_host().inc_counter(
                StringSpan("cafe_orders_advanced_total"),
                StringSpan("Total barista order status advancements"),
                UInt64(1),
            )
        else:
            env.prom_host().inc_counter(
                StringSpan("cafe_pickup_orders_total"),
                StringSpan("Total pickup orders collected via SQL transaction"),
                UInt64(1),
            )
        _ = env.sampler().sample_now()
    except web_err:
        _ = web_err^

    var next_cap = OrderActionCap(action, outcome.http_status, order^)
    try:
        ref ctrl = env.sql_control_memory()
        var labels = Dict[String, String]()
        labels[String("item")] = next_cap.order.item_slug.copy()
        labels[String("action")] = String(action)
        var sample = MetricSample(
            MetricDescriptor(
                MetricName(String("cafe.orders.transitions"), ctrl),
                MetricKind.counter,
                MetricDomain.general,
            ),
            MetricLabels(labels^, ctrl),
            MetricValue.counter(UInt64(1)),
        )
        return Otel.record_metric[
            MerError[CafeError], CafeEnv, on_mer_cafe_mem
        ](sample^, env.memory()).flat_map_once_with_storage[
            OrderActionCap, MerResponse, _after_order_metric
        ](
            c, next_cap^
        )
    except err:
        _ = err
        return _send_order_json_ok(next_cap^, NoneType(), env)
