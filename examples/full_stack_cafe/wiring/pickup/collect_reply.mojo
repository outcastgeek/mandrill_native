"""Post-commit OTel metric/log emission, cache invalidation, and `MerJsonWritable` reply for `/pickup/collect`."""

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
from ...env import CafeEnv
from ...schemas import CollectOrderResponse
from ..errors import CafeError, on_mer_cafe_mem
from ..http import render_json_dto_response


@fieldwise_init
struct CollectResultCap(Movable, UnsafeAuditedCapture):
    var order_id: Int64
    var username: String
    var item: String
    var note: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[Int64, String, String, String]:
        return (self.order_id, self.username^, self.item^, self.note^)


def _send_collect_ok(
    var cap: CollectResultCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var order_id, uname, item, note = cap^.into_parts()
    return render_json_dto_response(
        CollectOrderResponse(
            String("collected"), order_id, uname^, item^, note^
        ),
        env,
        UInt16(200),
    )


def _after_collect_metric(
    var cap: CollectResultCap, var ignored: NoneType, mut env: CafeEnv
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
    var msg = String("cafe.pickup.collected order_id=") + String(cap.order_id)
    return Otel.log[MerError[CafeError], CafeEnv, on_mer_cafe_mem](
        LogLevel.info, msg, env.memory()
    ).flat_map_once_with_storage[
        CollectResultCap, MerResponse, _send_collect_ok
    ](
        c, cap^
    )


def after_collect_commit(
    var cap: CollectResultCap, var order_id: Int64, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var _, uname, item, note = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    env.app_state().stats.inc_orders_collected()
    _ = env.app_state().dep_cache.invalidate_dependency(
        StringSpan("dep:orders")
    )
    try:
        env.prom_host().inc_counter(
            StringSpan("cafe_pickup_orders_total"),
            StringSpan("Total pickup orders collected via SQL transaction"),
            UInt64(1),
        )
        _ = env.sampler().sample_now()
    except web_err:
        _ = web_err^
    var next_cap = CollectResultCap(order_id, uname^, item^, note^)
    try:
        ref ctrl = env.sql_control_memory()
        var labels = Dict[String, String]()
        labels[String("item")] = next_cap.item.copy()
        var sample = MetricSample(
            MetricDescriptor(
                MetricName(String("cafe.pickup.orders.collected"), ctrl),
                MetricKind.counter,
                MetricDomain.general,
            ),
            MetricLabels(labels^, ctrl),
            MetricValue.counter(UInt64(1)),
        )
        return Otel.record_metric[
            MerError[CafeError], CafeEnv, on_mer_cafe_mem
        ](sample^, env.memory()).flat_map_once_with_storage[
            CollectResultCap, MerResponse, _after_collect_metric
        ](
            c, next_cap^
        )
    except err:
        _ = err
        return _send_collect_ok(next_cap^, NoneType(), env)
